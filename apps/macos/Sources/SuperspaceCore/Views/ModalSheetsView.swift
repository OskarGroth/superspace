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
    public var profiles: [ProfileOptionModel]
    public var selectedProfileIndexByBackend: [String: Int]
    public var missingSelectedProfileNameByBackend: [String: String]
    public var missingProfileNoticeByBackend: [String: String]
    public var selectedProfileIndex: Int {
        get { selectedProfileIndexByBackend[selectedBackendId.lowercased()] ?? 0 }
        set { selectedProfileIndexByBackend[selectedBackendId.lowercased()] = newValue }
    }
    public var missingSelectedProfileName: String? {
        get { missingSelectedProfileNameByBackend[selectedBackendId.lowercased()] }
        set { missingSelectedProfileNameByBackend[selectedBackendId.lowercased()] = newValue }
    }
    public var missingProfileNotice: String? {
        get { missingProfileNoticeByBackend[selectedBackendId.lowercased()] }
        set { missingProfileNoticeByBackend[selectedBackendId.lowercased()] = newValue }
    }
    public var backendReadinessById: [String: BackendOptionModel]
    public var modes: [(label: String, id: String)]
    public var selectedModeIndex: Int
    public var promptEditor: TextEditorState
    public var promptText: String {
        get { promptEditor.text }
        set {
            if newValue != promptEditor.text {
                promptEditor.setText(newValue, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var errorMessage: String?
    public var isSubmitting: Bool
    public var folderBrowserOpen: Bool
    public var folderSearchEditor: TextEditorState
    public var folderSearchQuery: String {
        get { folderSearchEditor.text }
        set {
            let clean = TextEditorState.sanitizeSingleLine(newValue)
            if clean != folderSearchEditor.text {
                folderSearchEditor.setText(clean, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var folderScrollY: Float
    public var folderListViewportH: Float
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
        profiles: [ProfileOptionModel] = [],
        selectedProfileIndex: Int = 0,
        backendReadinessById: [String: BackendOptionModel] = [:],
        modes: [(label: String, id: String)] = NewSessionSheetState.defaultModes,
        selectedModeIndex: Int = 0,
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
        self.profiles = profiles
        let initialBackend = (!backends.isEmpty ? backends[max(0, min(backends.count - 1, selectedBackendIndex))].id : "claude").lowercased()
        self.selectedProfileIndexByBackend = [initialBackend: selectedProfileIndex]
        self.missingSelectedProfileNameByBackend = [:]
        self.missingProfileNoticeByBackend = [:]
        self.backendReadinessById = backendReadinessById
        self.modes = modes
        self.selectedModeIndex = selectedModeIndex
        self.promptEditor = TextEditorState(text: promptText)
        self.errorMessage = errorMessage
        self.isSubmitting = isSubmitting
        self.folderBrowserOpen = folderBrowserOpen
        self.folderSearchEditor = TextEditorState(text: TextEditorState.sanitizeSingleLine(folderSearchQuery))
        self.folderScrollY = folderScrollY
        self.folderListViewportH = 168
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
        guard !modes.isEmpty else { return "super" }
        let idx = max(0, min(modes.count - 1, selectedModeIndex))
        return modes[idx].id
    }

    /// Profiles matching the currently selected backend (`claude` or `codex`; empty for `antigravity`).
    public var profilesForSelectedBackend: [ProfileOptionModel] {
        let bid = selectedBackendId.lowercased()
        guard ProfileOptionModel.backendSupportsNamedProfiles(bid) else { return [] }
        return profiles.filter { $0.normalizedBackend == bid }
    }

    public var selectedProfile: ProfileOptionModel? {
        guard missingSelectedProfileName == nil else { return nil }
        let activeProfiles = profilesForSelectedBackend
        guard !activeProfiles.isEmpty else { return nil }
        let rawIdx = selectedProfileIndex
        guard rawIdx >= 0 else { return nil }
        let idx = min(activeProfiles.count - 1, rawIdx)
        return activeProfiles[idx]
    }

    /// Canonical submission validation shared identically by macOS and iOS (including hardware/software Return).
    /// Returns an actionable error string when submission must be blocked (empty prompt, missing profile, or unready backend/profile).
    public func validateForSubmission() -> String? {
        let prompt = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        if prompt.isEmpty {
            return "Enter a prompt to start the session"
        }
        if let blocker = selectedReadinessBlocker {
            return blocker.message
        }
        return nil
    }

    public var selectedProfileName: String? {
        selectedProfile?.name
    }

    /// Returns an actionable readiness blocker when the currently selected backend or Claude/Codex profile is not logged in / ready.
    public var selectedReadinessBlocker: (message: String, loginCommand: String?, profileName: String?, backend: String)? {
        let bid = selectedBackendId.lowercased()
        if ProfileOptionModel.backendSupportsNamedProfiles(bid), let missing = missingProfileNotice, !missing.isEmpty {
            return (missing, nil, nil, bid)
        }
        if ProfileOptionModel.backendSupportsNamedProfiles(bid), let prof = selectedProfile, !prof.ready {
            let reason = prof.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
            let msg = (reason?.isEmpty == false) ? reason! : "\(prof.displayLabel) isn't logged in"
            return (msg, prof.login, prof.name, prof.normalizedBackend)
        }
        if let backendOpt = backendReadinessById[selectedBackendId], !backendOpt.ready {
            let reason = backendOpt.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = backends.first(where: { $0.id == selectedBackendId })?.label ?? selectedBackendId
            let msg = (reason?.isEmpty == false) ? reason! : "\(label) isn't ready on this host"
            return (msg, nil, nil, bid)
        }
        return nil
    }

    public var canSubmit: Bool {
        !isSubmitting
            && selectedReadinessBlocker == nil
            && !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        let clean = TextEditorState.sanitizeSingleLine(next)
        if clean != folderSearchEditor.text {
            folderSearchEditor.setText(clean, selectEnd: true, recordUndo: false)
        }
        folderHighlightIndex = 0
        folderScrollY = 0
    }

    public mutating func noteFolderSearchEdited() {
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
        let listH: Float = max(30, folderListViewportH)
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
        let listH: Float = max(30, folderListViewportH)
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
        // Keep `missingSelectedProfileName` / `missingProfileNotice` intact so clicking Claude again
        // or switching away and back never silently clears a disappeared Claude profile warning.
        errorMessage = nil
    }

    public mutating func selectProfile(at index: Int) {
        let activeProfiles = profilesForSelectedBackend
        guard !activeProfiles.isEmpty else {
            selectedProfileIndex = 0
            return
        }
        selectedProfileIndex = max(0, min(activeProfiles.count - 1, index))
        missingSelectedProfileName = nil
        missingProfileNotice = nil
        errorMessage = nil
    }

    /// Selects a Claude or Codex profile by stable name for the currently selected backend
    /// (immune to background refresh reordering/removal).
    /// Returns false without clearing any missing-profile warning if that profile no longer exists.
    @discardableResult
    public mutating func selectProfile(named name: String) -> Bool {
        let activeProfiles = profilesForSelectedBackend
        guard let idx = activeProfiles.firstIndex(where: { $0.name == name }) else {
            return false
        }
        selectedProfileIndex = idx
        missingSelectedProfileName = nil
        missingProfileNotice = nil
        errorMessage = nil
        return true
    }

    public mutating func syncHostReadiness(backends hostBackends: [BackendOptionModel], profiles hostProfiles: [ProfileOptionModel]) {
        var map: [String: BackendOptionModel] = [:]
        for b in hostBackends { map[b.id] = b }
        self.backendReadinessById = map
        let hadTypedPrompt = !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        // Preserve each profile-supporting backend's intended profile name across refreshes & backend switches.
        var previousIntendedByBackend: [String: String] = [:]
        for bid in ["claude", "codex"] {
            let oldList = profiles.filter { $0.normalizedBackend == bid }
            var currentName: String? = nil
            if !oldList.isEmpty {
                let rawIdx = selectedProfileIndexByBackend[bid] ?? 0
                let idx = max(0, min(oldList.count - 1, rawIdx))
                currentName = oldList[idx].name
            }
            if let intended = missingSelectedProfileNameByBackend[bid] ?? currentName {
                previousIntendedByBackend[bid] = intended
            }
        }

        self.profiles = hostProfiles

        for bid in ["claude", "codex"] {
            let nextList = hostProfiles.filter { $0.normalizedBackend == bid }
            let intendedName = previousIntendedByBackend[bid]
            let wasAlreadyMissing = missingSelectedProfileNameByBackend[bid] != nil
            if let intendedName, let matchIdx = nextList.firstIndex(where: { $0.name == intendedName }) {
                selectedProfileIndexByBackend[bid] = matchIdx
                missingSelectedProfileNameByBackend.removeValue(forKey: bid)
                missingProfileNoticeByBackend.removeValue(forKey: bid)
            } else if let intendedName, (hadTypedPrompt || wasAlreadyMissing) {
                // Never silently reset to index 0 (Main) — preserve the missing-profile block cleanly!
                selectedProfileIndexByBackend[bid] = -1
                missingSelectedProfileNameByBackend[bid] = intendedName
                missingProfileNoticeByBackend[bid] = nextList.isEmpty
                    ? "Profile '\(intendedName)' is no longer available — refresh or switch backend to continue"
                    : "Profile '\(intendedName)' is no longer available — pick a profile to continue"
            } else if let readyIdx = nextList.firstIndex(where: \.ready) {
                selectedProfileIndexByBackend[bid] = readyIdx
                missingSelectedProfileNameByBackend.removeValue(forKey: bid)
                missingProfileNoticeByBackend.removeValue(forKey: bid)
            } else {
                selectedProfileIndexByBackend[bid] = 0
                missingSelectedProfileNameByBackend.removeValue(forKey: bid)
                missingProfileNoticeByBackend.removeValue(forKey: bid)
            }
        }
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
        promptEditor.insertText(text)
        errorMessage = nil
    }

    public mutating func backspacePrompt() {
        guard !promptEditor.isEmpty else { return }
        promptEditor.apply(.deleteBackward)
        errorMessage = nil
    }

    public mutating func reset(
        folders rawFolders: [String],
        activeCwd: String? = nil,
        backends hostBackends: [BackendOptionModel] = [],
        profiles hostProfiles: [ProfileOptionModel] = []
    ) {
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
        self.missingSelectedProfileNameByBackend.removeAll()
        self.missingProfileNoticeByBackend.removeAll()
        self.promptEditor.reset(text: "")
        self.syncHostReadiness(backends: hostBackends, profiles: hostProfiles)

        if modes.isEmpty {
            self.modes = Self.defaultModes
        }
        self.selectedModeIndex = max(0, min(modes.count - 1, selectedModeIndex))

        self.errorMessage = nil
        self.isSubmitting = false
        self.folderBrowserOpen = false
        self.folderSearchEditor.reset(text: "")
        self.folderScrollY = 0
        self.folderListViewportH = 168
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
    public var hostURLEditor: TextEditorState
    public var hostURLText: String {
        get { hostURLEditor.text }
        set {
            let clean = TextEditorState.sanitizeSingleLine(newValue, stripNewlines: true)
            if clean != hostURLEditor.text {
                hostURLEditor.setText(clean, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var codeEditor: TextEditorState
    public var codeDigits: String {
        get { codeEditor.text }
        set {
            if newValue != codeEditor.text {
                codeEditor.setText(newValue, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var focusedField: FocusedField {
        didSet {
            if focusedField != .hostURL {
                pendingPairFragmentActive = false
                pendingPairFragmentBuffer = ""
            }
        }
    }
    public var statusMessage: String?
    public var isError: Bool
    public var isSubmitting: Bool
    /// Private transient buffer for incremental/split `#pair=` / `#pair-code=` entry so partial secret fragments
    /// NEVER remain in `hostURLEditor`, `AXValue`, undo history, or `CoreTextAtlas`.
    private var pendingPairFragmentActive: Bool = false
    private var pendingPairFragmentBuffer: String = ""
    private var pendingPairTargetLength: Int = 32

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
        self.hostURLEditor = TextEditorState(text: TextEditorState.sanitizeSingleLine(hostURLText, stripNewlines: true))
        var secureEditor = TextEditorState(text: Self.sanitizeInitialSecret(codeDigits))
        secureEditor.undoDisabled = true
        secureEditor.killRingDisabled = true
        self.codeEditor = secureEditor
        self.focusedField = focusedField
        self.statusMessage = statusMessage
        self.isError = isError
        self.isSubmitting = isSubmitting
    }

    public static func == (lhs: PairHostSheetState, rhs: PairHostSheetState) -> Bool {
        lhs.isOpen == rhs.isOpen
            && lhs.hostURLText == rhs.hostURLText
            && lhs.codeDigits == rhs.codeDigits
            && lhs.focusedField == rhs.focusedField
            && lhs.statusMessage == rhs.statusMessage
            && lhs.isError == rhs.isError
            && lhs.isSubmitting == rhs.isSubmitting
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

        // 1. `#pair-code=<32hex>` or `pair-code=<32hex>` link (extracts origin + 32-hex token; wipes URL undo history!)
        if let token = Self.extractPairToken(from: trimmed) {
            if let origin = Self.extractOrigin(from: trimmed) {
                hostURLEditor.reset(text: origin)
            } else if Self.hasExplicitHostPrefix(in: trimmed) {
                hostURLEditor.reset(text: "")
            } else {
                hostURLEditor.clearUndoHistory()
            }
            pendingPairFragmentActive = false
            pendingPairFragmentBuffer = ""
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            codeEditor.reset(text: token)
            clearErrorIfNeeded()
            return
        }

        // 2. `#pair=<64hex>` link or standalone 64-hex install key (wipes URL undo history!)
        if let key = Self.extractDirectKey(from: trimmed) {
            if let origin = Self.extractOrigin(from: trimmed) {
                hostURLEditor.reset(text: origin)
            } else if Self.hasExplicitHostPrefix(in: trimmed) {
                hostURLEditor.reset(text: "")
            } else {
                hostURLEditor.clearUndoHistory()
            }
            pendingPairFragmentActive = false
            pendingPairFragmentBuffer = ""
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            codeEditor.reset(text: key)
            clearErrorIfNeeded()
            return
        }

        // 3. Standalone 32-hex token (e.g., copied directly from a QR token)
        if trimmed.count == Self.pairTokenLength && Self.isASCIIHex(trimmed) {
            pendingPairFragmentActive = false
            pendingPairFragmentBuffer = ""
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            codeEditor.reset(text: trimmed.lowercased())
            hostURLEditor.clearUndoHistory()
            clearErrorIfNeeded()
            return
        }

        // 4. Focused Host URL field — route through credential-checking pre-commit path so split pastes/typing
        //    NEVER store credentials in hostURLEditor or its undo stack!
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
                applyHostURLValue(trimmedClean)
            } else {
                insertHostURLText(cleaned, replacementRangeUTF16: nil)
            }
            return
        }

        // 5. Focused Code field: 6-digit numeric entry (supports mid-string insertion & selection replace; undo disabled!)
        let digits = input.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return }
        pendingPairFragmentActive = false
        pendingPairFragmentBuffer = ""
        codeEditor.undoDisabled = true
        codeEditor.killRingDisabled = true
        if codeDigits.count > Self.maxCodeLength || !codeDigits.allSatisfy({ $0.isASCII && $0.isNumber }) {
            codeEditor.reset(text: String(digits.prefix(Self.maxCodeLength)))
        } else {
            codeEditor.insertSingleLineText(digits, maxLength: Self.maxCodeLength, stripNewlines: true)
        }
        clearErrorIfNeeded()
    }

    /// Computes the proposed resulting string of applying `inserted` to `hostURLEditor` without mutating state.
    private func proposedHostURLAfterInserting(_ inserted: String, replacementRangeUTF16: NSRange?) -> String {
        let sanitized = TextEditorState.sanitizeSingleLine(inserted, stripNewlines: true)
        var probe = hostURLEditor
        probe.undoDisabled = true
        probe.insertSingleLineText(sanitized, replacementRangeUTF16: replacementRangeUTF16, stripNewlines: true)
        return probe.text
    }

    /// Extracts an embedded credential (or immediately scrubs any partial `#pair=` / `#pair-code=` fragment)
    /// from `raw` so plaintext credential fragments NEVER remain in `hostURLEditor`, `AXValue`, undo history, or `CoreTextAtlas`.
    private mutating func extractEmbeddedCredentialIfPresent(from raw: String) -> Bool {
        let normalized = TextEditorState.sanitizeSingleLine(raw, stripNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let token = Self.extractPairToken(from: normalized) {
            if let origin = Self.extractOrigin(from: normalized) {
                hostURLEditor.reset(text: origin)
            } else {
                hostURLEditor.reset(text: "")
            }
            pendingPairFragmentActive = false
            pendingPairFragmentBuffer = ""
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            codeEditor.reset(text: token)
            clearErrorIfNeeded()
            return true
        }
        if let key = Self.extractDirectKey(from: normalized) {
            if let origin = Self.extractOrigin(from: normalized) {
                hostURLEditor.reset(text: origin)
            } else {
                hostURLEditor.reset(text: "")
            }
            pendingPairFragmentActive = false
            pendingPairFragmentBuffer = ""
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            codeEditor.reset(text: key)
            clearErrorIfNeeded()
            return true
        }
        if normalized.count == Self.pairTokenLength && Self.isASCIIHex(normalized) {
            // Wipe ANY split-token prefix from hostURLEditor unless a scrubbed origin was already staged for `#pair-code=`
            let preservedOrigin = pendingPairFragmentActive ? Self.extractOrigin(from: hostURLEditor.text) : nil
            hostURLEditor.reset(text: preservedOrigin ?? "")
            pendingPairFragmentActive = false
            pendingPairFragmentBuffer = ""
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            codeEditor.reset(text: normalized.lowercased())
            clearErrorIfNeeded()
            return true
        }
        // SECURITY INVARIANT: Scrub ANY partial `#pair=` / `#pair-code=` (or `?`/`&`) credential fragment immediately
        // so 1..63-char secret prefixes NEVER remain in `hostURLText`, AXValue, undo history, or glyph atlas,
        // AND wipe any previously loaded credential so an older host's token can NEVER be submitted to a new host!
        if let partial = Self.extractPartialPairFragment(from: normalized) {
            let cleanHost = Self.extractOrigin(from: normalized) ?? partial.cleanPrefix
            hostURLEditor.reset(text: cleanHost)
            let compactTail = partial.tail.filter { !$0.isWhitespace }.lowercased()
            let leadingHex = String(compactTail.prefix(while: { c in
                c.isASCII && (c.isNumber || ("a"..."f").contains(c))
            }))
            let remainder = compactTail.dropFirst(leadingHex.count)
            let hasBoundaryTerminator = remainder.first.map { $0 == "&" || $0 == "#" || $0 == "?" } ?? false
            let isCompleteToken = leadingHex.count == Self.pairTokenLength && partial.targetLength == Self.pairTokenLength && (remainder.isEmpty || hasBoundaryTerminator)
            let isCompleteDirectKey = leadingHex.count == Self.directKeyLength && (remainder.isEmpty || hasBoundaryTerminator)
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            if isCompleteToken || isCompleteDirectKey {
                pendingPairFragmentActive = false
                pendingPairFragmentBuffer = ""
                codeEditor.reset(text: leadingHex)
            } else {
                // Always clear any prior credential when starting a new partial `#pair=`/`#pair-code=` link!
                codeEditor.reset(text: "")
                if remainder.isEmpty && leadingHex.count < partial.targetLength {
                    pendingPairFragmentActive = true
                    pendingPairTargetLength = partial.targetLength
                    pendingPairFragmentBuffer = leadingHex
                } else {
                    pendingPairFragmentActive = false
                    pendingPairFragmentBuffer = ""
                }
            }
            clearErrorIfNeeded()
            return true
        }
        return false
    }

    /// Strips any embedded `#pair=` / `#pair-code=` / query credentials from a host URL string so launch args
    /// or placeholders can NEVER disclose credentials in plaintext rendering or AX.
    public static func sanitizeHostOrigin(_ rawURL: String) -> String {
        let clean = TextEditorState.sanitizeSingleLine(rawURL, stripNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let origin = extractOrigin(from: clean) {
            return origin
        }
        if containsEmbeddedCredential(clean) {
            return ""
        }
        if let hashIdx = clean.firstIndex(of: "#") {
            return String(clean[..<hashIdx])
        }
        return clean
    }

    /// Credential-safe full replacement for `hostURLEditor` (used by AX `setAccessibilityValue`, paste, and direct setters).
    /// Normalizes newlines and extracts `#pair-code=` / `#pair=` / standalone 32/64-hex secrets BEFORE committing
    /// so secrets NEVER enter `hostURLEditor` or its undo history!
    public mutating func applyHostURLValue(_ value: String) {
        guard !isSubmitting else { return }
        let clean = TextEditorState.sanitizeSingleLine(value, stripNewlines: true)
        if extractEmbeddedCredentialIfPresent(from: clean) {
            return
        }
        pendingPairFragmentActive = false
        pendingPairFragmentBuffer = ""
        hostURLEditor.setText(clean, selectEnd: true, recordUndo: true)
        clearErrorIfNeeded()
    }

    /// Credential-safe incremental insertion for `hostURLEditor` (used by `NSTextInputClient.insertText`, paste, and AX `setAccessibilitySelectedText`).
    /// Inspects the normalized proposed string BEFORE mutating `hostURLEditor` so split-paste/typed credentials NEVER enter undo history
    /// and a bare 32-hex fragment pasted after `https://b.ts.net/#pair-code=` preserves origin B instead of wiping host!
    public mutating func insertHostURLText(_ inserted: String, replacementRangeUTF16: NSRange? = nil) {
        guard !isSubmitting else { return }
        let cleanInserted = TextEditorState.sanitizeSingleLine(inserted, stripNewlines: true)
        if Self.extractOrigin(from: cleanInserted) != nil && extractEmbeddedCredentialIfPresent(from: cleanInserted) {
            return
        }
        // Complete an active scrubbed partial `#pair=` / `#pair-code=` fragment seamlessly without touching `hostURLEditor`.
        // Also safely handles standalone 32/64-hex pastes and query/fragment suffixes (`&x=1`) without leaking hex tokens into `hostURLEditor`.
        if pendingPairFragmentActive {
            let compact = cleanInserted.filter { !$0.isWhitespace }.lowercased()
            // Standalone complete 32-hex or 64-hex credential when a stale partial buffer wouldn't complete to target length
            if (compact.count == Self.pairTokenLength || compact.count == Self.directKeyLength)
                && Self.isASCIIHex(compact)
                && (pendingPairFragmentBuffer.isEmpty
                    || (pendingPairFragmentBuffer.count + compact.count != pendingPairTargetLength
                        && pendingPairFragmentBuffer.count + compact.count != Self.directKeyLength))
            {
                pendingPairFragmentActive = false
                pendingPairFragmentBuffer = ""
                codeEditor.undoDisabled = true
                codeEditor.killRingDisabled = true
                codeEditor.reset(text: compact)
                clearErrorIfNeeded()
                return
            }
            let leadingHex = String(compact.prefix(while: { c in
                c.isASCII && (c.isNumber || ("a"..."f").contains(c))
            }))
            let suffix = compact.dropFirst(leadingHex.count)
            let suffixIsDelimiter = suffix.first.map { $0 == "&" || $0 == "#" || $0 == "?" } ?? false
            if !leadingHex.isEmpty && (suffix.isEmpty || suffixIsDelimiter) {
                let combined = pendingPairFragmentBuffer + leadingHex
                if combined.count == pendingPairTargetLength
                    || (pendingPairTargetLength == Self.directKeyLength && combined.count == Self.directKeyLength)
                {
                    pendingPairFragmentActive = false
                    pendingPairFragmentBuffer = ""
                    codeEditor.undoDisabled = true
                    codeEditor.killRingDisabled = true
                    codeEditor.reset(text: combined)
                    clearErrorIfNeeded()
                    return
                } else if !suffix.isEmpty || combined.count > pendingPairTargetLength {
                    // Terminator reached with wrong length or overflow: discard secret fragment cleanly (NEVER leak to hostURLEditor!)
                    pendingPairFragmentActive = false
                    pendingPairFragmentBuffer = ""
                    clearErrorIfNeeded()
                    return
                } else {
                    pendingPairFragmentBuffer = combined
                    clearErrorIfNeeded()
                    return
                }
            } else {
                pendingPairFragmentActive = false
                pendingPairFragmentBuffer = ""
            }
        }
        let proposed = proposedHostURLAfterInserting(cleanInserted, replacementRangeUTF16: replacementRangeUTF16)
        if extractEmbeddedCredentialIfPresent(from: proposed) {
            return
        }
        if extractEmbeddedCredentialIfPresent(from: cleanInserted) {
            return
        }
        hostURLEditor.insertSingleLineText(cleanInserted, replacementRangeUTF16: replacementRangeUTF16, stripNewlines: true)
        clearErrorIfNeeded()
    }

    /// Credential-safe IME preedit for `hostURLEditor`: blocks credential-bearing preedit from reaching `hostURLEditor` / CoreText / AX / IME queries!
    public mutating func setHostURLMarkedText(
        _ marked: String,
        selectedRangeUTF16: NSRange,
        replacementRangeUTF16: NSRange? = nil,
        clauses: [MarkedClauseSpan] = []
    ) {
        guard !isSubmitting else { return }
        let cleanMarked = TextEditorState.sanitizeSingleLine(marked, stripNewlines: true)
        if Self.extractOrigin(from: cleanMarked) != nil && extractEmbeddedCredentialIfPresent(from: cleanMarked) {
            return
        }
        let proposed = proposedHostURLAfterInserting(cleanMarked, replacementRangeUTF16: replacementRangeUTF16)
        if extractEmbeddedCredentialIfPresent(from: proposed) {
            return
        }
        if extractEmbeddedCredentialIfPresent(from: cleanMarked) {
            return
        }
        pendingPairFragmentActive = false
        pendingPairFragmentBuffer = ""
        hostURLEditor.setSingleLineMarkedText(
            cleanMarked,
            selectedRangeUTF16: selectedRangeUTF16,
            replacementRangeUTF16: replacementRangeUTF16,
            clauses: clauses
        )
        clearErrorIfNeeded()
    }

    /// Credential-safe cut for `hostURLEditor`: checks whether cutting selection assembles a hidden credential in the remainder!
    public mutating func cutHostURLSelectedText() -> String? {
        guard !isSubmitting else { return nil }
        var probe = hostURLEditor
        probe.undoDisabled = true
        let cut = probe.cutSelectedText()
        if extractEmbeddedCredentialIfPresent(from: probe.text) {
            return cut
        }
        let actualCut = hostURLEditor.cutSelectedText()
        if actualCut != nil {
            clearErrorIfNeeded()
        }
        return actualCut
    }

    public static func containsEmbeddedCredential(_ text: String) -> Bool {
        let clean = TextEditorState.sanitizeSingleLine(text, stripNewlines: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if extractPairToken(from: clean) != nil { return true }
        if extractDirectKey(from: clean) != nil { return true }
        if clean.count == pairTokenLength && isASCIIHex(clean) { return true }
        return false
    }

    /// Immediately wipes the pairing credential and all undo/redo history from memory (including URL undo history).
    public mutating func clearSecretImmediately() {
        pendingPairFragmentActive = false
        pendingPairFragmentBuffer = ""
        codeEditor.undoDisabled = true
        codeEditor.killRingDisabled = true
        codeEditor.reset(text: "")
        hostURLEditor.clearUndoHistory()
    }

    /// Backward-compatible alias delegating to `handleInput(_:)`.
    public mutating func appendCharacter(_ input: String) {
        handleInput(input)
    }

    /// Deletes one character from the focused field (or clears an entire pasted 32/64-hex credential at once).
    public mutating func handleBackspace() {
        applyCommand(.deleteBackward)
    }

    /// Applies a `TextEditorCommand` (cursor movement, selection, delete, undo/redo) to the focused Pair Host field.
    /// Secure `codeEditor` clears pasted 32/64-hex tokens atomically on delete and never leaks plaintext via IME/clipboard.
    public mutating func applyCommand(_ command: TextEditorCommand) {
        guard !isSubmitting else { return }
        switch focusedField {
        case .hostURL:
            // Probe mutation first so deletion/cut/undo/yank that assembles a credential NEVER enters plaintext storage or undo history!
            // NOTE: Keep `probe.killRingDisabled = false` so `.yank` executes during the screening probe!
            var probe = hostURLEditor
            probe.undoDisabled = true
            probe.killRingDisabled = false
            probe.applySingleLine(command)
            if extractEmbeddedCredentialIfPresent(from: probe.text) {
                return
            }
            let prev = hostURLEditor.text
            hostURLEditor.applySingleLine(command)
            if hostURLEditor.text != prev {
                pendingPairFragmentActive = false
                pendingPairFragmentBuffer = ""
                clearErrorIfNeeded()
            }
        case .code:
            // SECURITY INVARIANT: Never allow Undo/Redo to resurrect cleared pairing secrets!
            if command == .undo || command == .redo {
                return
            }
            codeEditor.undoDisabled = true
            codeEditor.killRingDisabled = true
            let isTokenMode = codeDigits.count > Self.maxCodeLength
                || !codeDigits.allSatisfy({ $0.isASCII && $0.isNumber })
            switch command {
            case .deleteBackward, .deleteForward, .deleteWordBackward, .deleteWordForward,
                 .deleteToBeginningOfLine, .deleteToEndOfLine:
                if isTokenMode {
                    codeEditor.reset(text: "")
                    clearErrorIfNeeded()
                    return
                }
            default:
                break
            }
            let prev = codeEditor.text
            codeEditor.applySingleLine(command)
            if codeEditor.text != prev {
                clearErrorIfNeeded()
            }
        }
    }

    /// Maps a pointer click inside the 6-cell secure pairing code strip to exact UTF-16 caret / selection offsets.
    public mutating func handleCodePointerDown(
        at pointPt: CGPoint,
        in rectPt: CGRect,
        clickCount: Int,
        shiftHeld: Bool
    ) {
        let isDigitCells = codeDigits.count <= Self.maxCodeLength
            && codeDigits.allSatisfy { $0.isASCII && $0.isNumber }
        guard isDigitCells, rectPt.width > 1 else {
            if clickCount >= 2 {
                codeEditor.applySingleLine(.selectAll)
            }
            return
        }
        if clickCount >= 2 {
            codeEditor.applySingleLine(.selectAll)
            return
        }
        let targetOffset = Self.digitCellUTF16Offset(atX: pointPt.x, in: rectPt, digitCount: codeDigits.count)
        if shiftHeld {
            let anchor = codeEditor.selectionAnchorUTF16
            let lo = min(anchor, targetOffset)
            let hi = max(anchor, targetOffset)
            codeEditor.setSelection(utf16Range: lo..<hi, anchor: anchor)
        } else {
            codeEditor.setSelection(utf16Range: targetOffset..<targetOffset, anchor: targetOffset)
        }
    }

    public mutating func handleCodePointerDrag(to pointPt: CGPoint, in rectPt: CGRect) {
        let isDigitCells = codeDigits.count <= Self.maxCodeLength
            && codeDigits.allSatisfy { $0.isASCII && $0.isNumber }
        guard isDigitCells, rectPt.width > 1 else { return }
        let targetOffset = Self.digitCellUTF16Offset(atX: pointPt.x, in: rectPt, digitCount: codeDigits.count)
        let anchor = codeEditor.selectionAnchorUTF16
        let lo = min(anchor, targetOffset)
        let hi = max(anchor, targetOffset)
        codeEditor.setSelection(utf16Range: lo..<hi, anchor: anchor)
    }

    /// Computes exact per-cell rectangles matching `ModalSheetsView.renderPairHostSheet` (including 8pt cell gaps and 14pt center gap).
    public static func digitCellRects(in stripRectPt: CGRect) -> [CGRect] {
        let cellCount = Self.maxCodeLength
        let cellGap: CGFloat = 8
        let midGroupGap: CGFloat = 14
        let totalGaps = cellGap * 4 + midGroupGap
        let cellW = max(8, (stripRectPt.width - totalGaps) / CGFloat(cellCount))
        var rects: [CGRect] = []
        rects.reserveCapacity(cellCount)
        var curX = stripRectPt.minX
        for i in 0..<cellCount {
            if i == 3 {
                curX += midGroupGap - cellGap
            }
            rects.append(CGRect(x: curX, y: stripRectPt.minY, width: cellW, height: stripRectPt.height))
            curX += cellW + cellGap
        }
        return rects
    }

    private static func digitCellUTF16Offset(atX x: CGFloat, in rectPt: CGRect, digitCount: Int) -> Int {
        let count = max(0, min(Self.maxCodeLength, digitCount))
        guard count > 0 else { return 0 }
        let cells = digitCellRects(in: rectPt)
        for (i, cell) in cells.enumerated() {
            if i >= count { return count }
            if x < cell.midX {
                return i
            }
        }
        return count
    }

    /// Backward-compatible alias delegating to `handleBackspace()`.
    public mutating func backspace() {
        handleBackspace()
    }

    public mutating func toggleFocusedField() {
        focusedField = (focusedField == .code) ? .hostURL : .code
    }

    public mutating func reset(hostURL: String = "") {
        pendingPairFragmentActive = false
        pendingPairFragmentBuffer = ""
        hostURLEditor.reset(text: Self.sanitizeHostOrigin(hostURL))
        codeEditor.undoDisabled = true
        codeEditor.killRingDisabled = true
        codeEditor.reset(text: "")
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
        options: [.caseInsensitive]
    )
    private static let directKeyParamRegex = try? NSRegularExpression(
        pattern: #"(?:^|[#?&])pair=([0-9a-fA-F]{64})(?:$|[^0-9a-fA-F])"#,
        options: [.caseInsensitive]
    )
    private static let partialPairParamRegex = try? NSRegularExpression(
        pattern: #"(?:^|[#?&])(pair-code|pair)=([^\r\n]*)"#,
        options: [.caseInsensitive]
    )
    private static let standaloneKeyRegex = try? NSRegularExpression(
        pattern: #"(?:^|[^0-9a-fA-F])([0-9a-fA-F]{64})(?:$|[^0-9a-fA-F])"#,
        options: []
    )

    private static func extractPartialPairFragment(from text: String) -> (cleanPrefix: String, targetLength: Int, tail: String)? {
        guard let regex = partialPairParamRegex else { return nil }
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: full),
              match.numberOfRanges > 2,
              let fullRange = Range(match.range, in: text),
              let keyRange = Range(match.range(at: 1), in: text),
              let valRange = Range(match.range(at: 2), in: text) else {
            return nil
        }
        let prefix = String(text[..<fullRange.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = text[keyRange].lowercased()
        let targetLen = (key == "pair-code") ? pairTokenLength : directKeyLength
        let tail = String(text[valRange])
        return (cleanPrefix: prefix, targetLength: targetLen, tail: tail)
    }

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

    public static func extractPairToken(from text: String) -> String? {
        firstCapture(pairCodeRegex, in: text)
    }

    public static func extractDirectKey(from text: String) -> String? {
        if let param = firstCapture(directKeyParamRegex, in: text) {
            return param
        }
        if text.count == directKeyLength && isASCIIHex(text) {
            return text.lowercased()
        }
        return firstCapture(standaloneKeyRegex, in: text)
    }

    private static func hasExplicitHostPrefix(in text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sepIdx = trimmed.firstIndex(where: { $0 == "#" || $0 == "?" }) else {
            return false
        }
        let prefix = String(trimmed[..<sepIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !prefix.isEmpty else { return false }
        let lower = prefix.lowercased()
        if lower.hasPrefix("pair-code=") || lower.hasPrefix("pair=") { return false }
        return true
    }

    private static func extractOrigin(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://") {
            guard let url = URL(string: trimmed),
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
        // Also recognize scheme-less host prefixes before `#`/`?` (e.g., `b.tailnet.ts.net/#pair-code=<32hex>`
        // or `localhost:4317/#pair-code=<32hex>`) so pasting them into either field NEVER silently keeps the previous host.
        guard let sepIdx = trimmed.firstIndex(where: { $0 == "#" || $0 == "?" }) else {
            return nil
        }
        let rawPrefix = String(trimmed[..<sepIdx]).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rawPrefix.isEmpty,
              !rawPrefix.contains(where: { $0.isWhitespace }) else {
            return nil
        }
        let lower = rawPrefix.lowercased()
        if lower.hasPrefix("pair-code=") || lower.hasPrefix("pair=") { return nil }
        guard lower.contains(".") || lower.contains(":") || lower == "localhost" else { return nil }
        let defaultScheme = (lower == "localhost" || lower.hasPrefix("localhost:") || lower == "127.0.0.1" || lower.hasPrefix("127.0.0.1:"))
            ? "http"
            : "https"
        guard let url = URL(string: "\(defaultScheme)://\(rawPrefix)"),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if let port = url.port {
            return "\(defaultScheme)://\(host):\(port)"
        }
        return "\(defaultScheme)://\(host)"
    }
}

/// State for the pure-Metal Floating Liquid Glass "Start Goal" launcher sheet (`⌘G`).
public struct GoalLauncherSheetState: Equatable, Sendable {
    public enum FocusedField: Equatable, Sendable {
        case objective
        case checkCommand
    }

    public static let defaultTurnBudgets: [Int] = [5, 10, 20]
    public static let defaultVerifyChoices: [GoalVerifyBackendChoice] = GoalVerifyBackendChoice.orderedChoices
    public static let maxCheckCommandUTF16Length: Int = 500

    public var isOpen: Bool
    public var targetSessionId: String?
    public var targetSessionTitle: String
    public var targetSessionProject: String
    public var targetSessionBackend: String?
    public var targetSessionIsReadOnlyReview: Bool
    /// Optional Work Ledger item pre-bound to this Goal launcher (`POST /api/work/:id/goal`).
    public var targetWorkId: String?
    public var targetWorkTitle: String
    public var targetWorkProject: String
    public var targetWorkCreateWorktree: Bool
    public var objectiveEditor: TextEditorState
    public var objectiveText: String {
        get { objectiveEditor.text }
        set {
            if newValue != objectiveEditor.text {
                objectiveEditor.setText(newValue, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var checkCommandEditor: TextEditorState
    public var checkCommandText: String {
        get { checkCommandEditor.text }
        set {
            let clean = TextEditorState.sanitizeSingleLine(newValue, stripNewlines: true)
            if clean != checkCommandEditor.text {
                checkCommandEditor.setText(clean, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var focusedField: FocusedField
    public var turnBudgets: [Int]
    public var selectedTurnBudgetIndex: Int
    public var verifyChoices: [GoalVerifyBackendChoice]
    public var selectedVerifyIndex: Int
    public var errorMessage: String?
    public var isSubmitting: Bool

    public init(
        isOpen: Bool = false,
        targetSessionId: String? = nil,
        targetSessionTitle: String = "",
        targetSessionProject: String = "",
        targetSessionBackend: String? = nil,
        targetSessionIsReadOnlyReview: Bool = false,
        targetWorkId: String? = nil,
        targetWorkTitle: String = "",
        targetWorkProject: String = "",
        targetWorkCreateWorktree: Bool = true,
        objectiveText: String = "",
        checkCommandText: String = "",
        focusedField: FocusedField = .objective,
        turnBudgets: [Int] = GoalLauncherSheetState.defaultTurnBudgets,
        selectedTurnBudgetIndex: Int = 1,
        verifyChoices: [GoalVerifyBackendChoice] = GoalLauncherSheetState.defaultVerifyChoices,
        selectedVerifyIndex: Int = 0,
        errorMessage: String? = nil,
        isSubmitting: Bool = false
    ) {
        self.isOpen = isOpen
        self.targetSessionId = targetSessionId
        self.targetSessionTitle = targetSessionTitle
        self.targetSessionProject = targetSessionProject
        self.targetSessionBackend = targetSessionBackend
        self.targetSessionIsReadOnlyReview = targetSessionIsReadOnlyReview
        self.targetWorkId = targetWorkId
        self.targetWorkTitle = targetWorkTitle
        self.targetWorkProject = targetWorkProject
        self.targetWorkCreateWorktree = targetWorkCreateWorktree
        self.objectiveEditor = TextEditorState(text: objectiveText)
        self.checkCommandEditor = TextEditorState(text: TextEditorState.sanitizeSingleLine(checkCommandText, stripNewlines: true))
        self.focusedField = focusedField
        self.turnBudgets = turnBudgets.isEmpty ? Self.defaultTurnBudgets : turnBudgets
        self.selectedTurnBudgetIndex = max(0, min((turnBudgets.isEmpty ? Self.defaultTurnBudgets.count : turnBudgets.count) - 1, selectedTurnBudgetIndex))
        self.verifyChoices = verifyChoices.isEmpty ? Self.defaultVerifyChoices : verifyChoices
        self.selectedVerifyIndex = max(0, min((verifyChoices.isEmpty ? Self.defaultVerifyChoices.count : verifyChoices.count) - 1, selectedVerifyIndex))
        self.errorMessage = errorMessage
        self.isSubmitting = isSubmitting
    }

    public static func == (lhs: GoalLauncherSheetState, rhs: GoalLauncherSheetState) -> Bool {
        lhs.isOpen == rhs.isOpen
            && lhs.targetSessionId == rhs.targetSessionId
            && lhs.targetSessionTitle == rhs.targetSessionTitle
            && lhs.targetSessionProject == rhs.targetSessionProject
            && lhs.targetSessionBackend == rhs.targetSessionBackend
            && lhs.targetSessionIsReadOnlyReview == rhs.targetSessionIsReadOnlyReview
            && lhs.targetWorkId == rhs.targetWorkId
            && lhs.targetWorkTitle == rhs.targetWorkTitle
            && lhs.targetWorkProject == rhs.targetWorkProject
            && lhs.targetWorkCreateWorktree == rhs.targetWorkCreateWorktree
            && lhs.objectiveText == rhs.objectiveText
            && lhs.checkCommandText == rhs.checkCommandText
            && lhs.focusedField == rhs.focusedField
            && lhs.turnBudgets == rhs.turnBudgets
            && lhs.selectedTurnBudgetIndex == rhs.selectedTurnBudgetIndex
            && lhs.verifyChoices == rhs.verifyChoices
            && lhs.selectedVerifyIndex == rhs.selectedVerifyIndex
            && lhs.errorMessage == rhs.errorMessage
            && lhs.isSubmitting == rhs.isSubmitting
    }

    public var selectedMaxTurns: Int {
        guard !turnBudgets.isEmpty else { return 10 }
        let idx = max(0, min(turnBudgets.count - 1, selectedTurnBudgetIndex))
        return turnBudgets[idx]
    }

    public var selectedVerifyBackend: GoalVerifyBackendChoice {
        guard !verifyChoices.isEmpty else { return .off }
        let idx = max(0, min(verifyChoices.count - 1, selectedVerifyIndex))
        return verifyChoices[idx]
    }

    public var trimmedCheckCommand: String? {
        let trimmed = checkCommandText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var targetSubtitle: String {
        if let wid = targetWorkId, !wid.isEmpty {
            let proj = targetWorkProject.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = targetWorkCreateWorktree ? "New worktree" : "Work item"
            if !proj.isEmpty {
                return "\(proj) · \(suffix)"
            }
            return suffix
        }
        guard let sid = targetSessionId, !sid.isEmpty else {
            return "No active thread"
        }
        let proj = targetSessionProject.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = targetSessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !proj.isEmpty && !title.isEmpty {
            return "\(proj) · \(title)"
        }
        return title.isEmpty ? (proj.isEmpty ? "Active thread" : proj) : title
    }

    public var checkCommandExceedsLimit: Bool {
        guard let cmd = trimmedCheckCommand else { return false }
        return cmd.utf16.count > Self.maxCheckCommandUTF16Length
    }

    public var validationBlocker: String? {
        let hasBoundWork = (targetWorkId?.isEmpty == false)
        if !hasBoundWork {
            guard let sid = targetSessionId, !sid.isEmpty else {
                return "Open or start a thread first to launch a Goal."
            }
            if targetSessionIsReadOnlyReview {
                return "Review threads are read-only — switch to a builder thread."
            }
        }
        if let cmd = trimmedCheckCommand, cmd.utf16.count > Self.maxCheckCommandUTF16Length {
            return "Verification command must be \(Self.maxCheckCommandUTF16Length) characters or fewer (\(cmd.utf16.count)/\(Self.maxCheckCommandUTF16Length))."
        }
        if let builder = targetSessionBackend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !builder.isEmpty,
           let chosen = selectedVerifyBackend.wireValue,
           chosen != "auto",
           chosen == builder {
            let builderLabel = GoalVerifyBackendChoice(wireValue: builder).displayLabel
            return "Pick a different family than \(builderLabel), or choose Auto."
        }
        return nil
    }

    public var canSubmit: Bool {
        !isSubmitting
            && validationBlocker == nil
            && !objectiveText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public mutating func selectTurnBudget(at index: Int) {
        guard !turnBudgets.isEmpty else {
            selectedTurnBudgetIndex = 0
            return
        }
        selectedTurnBudgetIndex = max(0, min(turnBudgets.count - 1, index))
        errorMessage = nil
    }

    public mutating func selectVerifyBackend(at index: Int) {
        guard !verifyChoices.isEmpty else {
            selectedVerifyIndex = 0
            return
        }
        selectedVerifyIndex = max(0, min(verifyChoices.count - 1, index))
        errorMessage = nil
    }

    public mutating func clearDraft() {
        self.objectiveEditor.reset(text: "")
        self.checkCommandEditor.reset(text: "")
        self.focusedField = .objective
        self.errorMessage = nil
        self.isSubmitting = false
    }

    public mutating func reset(activeSession: SessionItem?) {
        self.targetSessionId = activeSession?.id
        self.targetSessionTitle = activeSession?.title ?? ""
        self.targetSessionProject = activeSession?.projectName ?? ""
        self.targetSessionBackend = activeSession?.backend
        self.targetSessionIsReadOnlyReview = (activeSession?.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        self.targetWorkId = nil
        self.targetWorkTitle = ""
        self.targetWorkProject = ""
        self.targetWorkCreateWorktree = true
        self.objectiveEditor.reset(text: "")
        self.checkCommandEditor.reset(text: "")
        self.focusedField = .objective
        self.turnBudgets = Self.defaultTurnBudgets
        self.selectedTurnBudgetIndex = 1 // 10 turns default
        self.verifyChoices = Self.defaultVerifyChoices
        self.selectedVerifyIndex = 0 // Off default
        self.errorMessage = nil
        self.isSubmitting = false
    }

    public mutating func resetForWorkItem(_ item: FlowWorkItemModel, createWorktree: Bool = true) {
        let resolvedBuilderBackend: String = {
            let trimmed = item.backend?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            return trimmed.isEmpty ? "claude" : trimmed
        }()
        self.targetSessionId = item.sessionId
        self.targetSessionTitle = item.title
        self.targetSessionProject = item.projectName
        self.targetSessionBackend = resolvedBuilderBackend
        self.targetSessionIsReadOnlyReview = false
        self.targetWorkId = item.id
        self.targetWorkTitle = item.title
        self.targetWorkProject = item.projectName
        self.targetWorkCreateWorktree = createWorktree
        self.objectiveEditor.reset(text: item.title)
        self.checkCommandEditor.reset(text: item.goalCheckCommand ?? "")
        self.focusedField = .objective
        self.turnBudgets = Self.defaultTurnBudgets
        self.selectedTurnBudgetIndex = 1 // 10 turns default
        self.verifyChoices = Self.defaultVerifyChoices
        self.selectedVerifyIndex = 1 // Auto verifier default for work Goals
        self.errorMessage = nil
        self.isSubmitting = false
    }
}

// MARK: - Modal Sheet Hit Actions & Regions

public enum ModalSheetHitAction: Equatable, Sendable {
    case dismissSheet
    case selectNewSessionFolder(Int)
    case cycleNewSessionFolder(Int)
    case toggleNewSessionFolderBrowser
    case focusNewSessionFolderSearch
    case toggleNewSessionLocalBrowse
    case navigateLocalDir(String)
    case selectLocalDirAsFolder(String)
    case selectNewSessionBackend(Int)
    case selectNewSessionProfile(String)
    case refreshNewSessionOptions
    case openProfileLogin(name: String, backend: String)
    case copyProfileLoginCommand(String)
    case selectNewSessionMode(Int)
    case focusNewSessionPrompt
    case submitNewSession
    case focusPairHostURL
    case focusPairCode
    case submitPairCode
    case focusGoalObjective
    case focusGoalCheckCommand
    case selectGoalTurnBudget(Int)
    case selectGoalVerifyBackend(Int)
    case submitGoalLauncher
    case openNewSessionFromGoalLauncher
}

public struct ModalSheetHitRegion: Equatable, Sendable {
    public let rectPt: CGRect
    public let action: ModalSheetHitAction
    public let isEnabled: Bool
    public let controlKey: String?
    public let accessibilityLabel: String?
    public let semantics: ControlSemantics

    public init(
        rectPt: CGRect,
        action: ModalSheetHitAction,
        isEnabled: Bool = true,
        controlKey: String? = nil,
        accessibilityLabel: String? = nil,
        semantics: ControlSemantics = .button
    ) {
        self.rectPt = rectPt
        self.action = action
        self.isEnabled = isEnabled
        self.controlKey = controlKey
        self.accessibilityLabel = accessibilityLabel
        self.semantics = semantics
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
        windowH: Float,
        caretBlinkVisible: Bool = true,
        promptFocused: Bool? = nil,
        folderSearchFocused: Bool? = nil,
        safeTopInset: Float = 0,
        bottomKeyboardInset: Float = 0
    ) -> (hitRegions: [ModalSheetHitRegion], promptFieldRectPt: CGRect?, folderListViewportH: Float) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        var hits: [ModalSheetHitRegion] = []
        hits.reserveCapacity(24)

        // 1. Sheet geometry — measure exact wrapped profile rows first, then size dynamically to windowH.
        let isCompactPhone = windowW < 680
        let sheetW: Float = isCompactPhone ? max(280, min(540, windowW - 24)) : min(540, max(364, windowW - 72))
        let padX: Float = isCompactPhone ? 18 : 22
        let innerW = sheetW - padX * 2
        let hasError = !(sheet.errorMessage ?? "").isEmpty
        let subtitle: String? = hostLabel.isEmpty ? nil : hostLabel

        // Keep profile row visible for Claude & Codex when >1 profile exists OR when a prior profile disappeared.
        let activeBackendProfiles = sheet.profilesForSelectedBackend
        let showProfileRow = (ProfileOptionModel.backendSupportsNamedProfiles(sheet.selectedBackendId)
            && (activeBackendProfiles.count > 1 || (sheet.missingSelectedProfileName != nil && !activeBackendProfiles.isEmpty)))
        let readinessBlocker = sheet.selectedReadinessBlocker

        // Pre-measure exact multi-row chip placement using `UIPrimitives.drawQuietChip`'s exact 11.5pt metrics.
        struct ProfileChipSlot {
            let index: Int
            let name: String
            let xOffset: Float
            let yOffset: Float
            let maxW: Float
            let label: String
        }
        func layoutProfileChips(rowStep: Float, chipH: Float) -> (slots: [ProfileChipSlot], height: Float) {
            guard showProfileRow else { return ([], 0) }
            if activeBackendProfiles.count <= 4 { return ([], 32) }
            var slots: [ProfileChipSlot] = []
            slots.reserveCapacity(activeBackendProfiles.count)
            var px: Float = 0
            var py: Float = 2
            var rows = 1
            for (idx, p) in activeBackendProfiles.enumerated() {
                let chipLabel = p.ready ? p.displayLabel : "\(p.displayLabel)!"
                let isSelected = (idx == sheet.selectedProfileIndex && sheet.missingSelectedProfileName == nil)
                let role: FontRole = isSelected ? .semibold : .medium
                let fitted = atlas.truncateSingleLine(text: chipLabel, role: role, sizePt: 11.5, maxWidthPt: CGFloat(116 - 20))
                let textW = Float(atlas.measureWidth(text: fitted, role: role, sizePt: 11.5))
                let chipW = min(116, max(24, textW + 20))
                if px > 0 && (px + chipW) > innerW {
                    px = 0
                    py += rowStep
                    rows += 1
                }
                let availW = min(116, max(24, innerW - px))
                let actualW = min(availW, chipW)
                slots.append(ProfileChipSlot(index: idx, name: p.name, xOffset: px, yOffset: py, maxW: availW, label: chipLabel))
                px += actualW + 6
            }
            let totalH = Float(rows) * chipH + Float(max(0, rows - 1)) * max(2, rowStep - chipH) + 2
            return (slots, totalH)
        }

        let spaciousProfileLayout = layoutProfileChips(rowStep: 28, chipH: 24)

        // Compute spacious height first; switch to compact / tight-compact layout whenever height exceeds available window height.
        let effectiveWindowH: Float = max(320, windowH - safeTopInset - bottomKeyboardInset)
        let maxSheetH: Float = max(320, effectiveWindowH - 24)
        let spaciousHeaderH: Float = subtitle != nil ? 62 : 52
        let spaciousFolderBlockH: Float = 20 + 34 + (sheet.folderBrowserOpen ? (8 + 196) : (sheet.folders.count > 1 ? 32 : 0))
        let spaciousReadinessH: Float = (readinessBlocker != nil) ? ((readinessBlocker?.loginCommand != nil) ? 54 : 28) : 0
        let spaciousSheetH: Float = spaciousHeaderH + 14
            + spaciousFolderBlockH + 14
            + (20 + 32) + 14
            + (showProfileRow ? (20 + spaciousProfileLayout.height + 14) : 0)
            + (readinessBlocker != nil ? (spaciousReadinessH + 14) : 0)
            + (20 + 32) + 14
            + (20 + 74 + 12)
            + (hasError ? 20 : 0)
            + 54
        let compactForHeight = spaciousSheetH > maxSheetH

        // Measure standard compact height to determine if tight-compact density is needed (e.g., 4+ profile rows + Browse + login + error at 540pt).
        let compactProfileLayout = layoutProfileChips(rowStep: 26, chipH: 24)
        let stdCompactHeaderH: Float = subtitle != nil ? 50 : 38
        let stdCompactFixedH: Float = stdCompactHeaderH + 6
            + (16 + 26 + (sheet.folderBrowserOpen ? 6 : 0)) + 5
            + (16 + 28) + 5
            + (showProfileRow ? (16 + ((activeBackendProfiles.count <= 4) ? 28 : compactProfileLayout.height) + 5) : 0)
            + (readinessBlocker != nil ? (((readinessBlocker?.loginCommand != nil) ? 40 : 24) + 5) : 0)
            + (16 + 28) + 5
            + (16 + 5)
            + (hasError ? 16 : 0)
            + 40
        let minFlexNeeded: Float = sheet.folderBrowserOpen ? (28 + 54) : 30
        let tightCompact = compactForHeight && (stdCompactFixedH + minFlexNeeded > maxSheetH)

        let hasQuickFolderChips = sheet.folders.count > 1 && !compactForHeight
        let headerH: Float = subtitle != nil ? (compactForHeight ? 50 : 62) : (compactForHeight ? 38 : 52)
        let bodyPadTop: Float = tightCompact ? 4 : (compactForHeight ? 6 : 14)
        let labelH: Float = tightCompact ? 14 : (compactForHeight ? 16 : 20)
        let folderBarH: Float = tightCompact ? 24 : (compactForHeight ? 26 : 34)
        let sectionGap: Float = tightCompact ? 4 : (compactForHeight ? 5 : 14)
        let segH: Float = tightCompact ? 24 : (compactForHeight ? 28 : 32)
        let backendBlockH: Float = labelH + segH
        let activeProfileLayout = compactForHeight ? compactProfileLayout : spaciousProfileLayout
        let wrappedProfileSlots = activeProfileLayout.slots
        let profileContentH: Float = showProfileRow ? ((activeBackendProfiles.count <= 4) ? segH : activeProfileLayout.height) : 0
        let profileBlockH: Float = showProfileRow ? (labelH + profileContentH) : 0
        let readinessBlockH: Float = (readinessBlocker != nil)
            ? ((readinessBlocker?.loginCommand != nil) ? (tightCompact ? 36 : (compactForHeight ? 40 : 54)) : (compactForHeight ? 22 : 28))
            : 0
        let modeBlockH: Float = labelH + segH
        let promptPadBot: Float = tightCompact ? 4 : (compactForHeight ? 5 : 12)
        let errorBlockH: Float = hasError ? (tightCompact ? 14 : (compactForHeight ? 16 : 20)) : 0
        let footerH: Float = tightCompact ? 36 : (compactForHeight ? 40 : 54)

        let folderBoxGap: Float = tightCompact ? 4 : (compactForHeight ? 6 : 8)
        let fixedWithoutFlexH: Float = headerH
            + bodyPadTop
            + (labelH + folderBarH + (sheet.folderBrowserOpen ? folderBoxGap : (hasQuickFolderChips ? 32 : 0))) + sectionGap
            + backendBlockH + sectionGap
            + (showProfileRow ? (profileBlockH + sectionGap) : 0)
            + (readinessBlocker != nil ? (readinessBlockH + sectionGap) : 0)
            + modeBlockH + sectionGap
            + (labelH + promptPadBot)
            + errorBlockH
            + footerH

        let flexBudget: Float = max(24, maxSheetH - fixedWithoutFlexH)
        let browserListH: Float
        let promptWellH: Float
        if !compactForHeight {
            browserListH = sheet.folderBrowserOpen ? 196 : 0
            promptWellH = 74
        } else if sheet.folderBrowserOpen {
            // Split remaining budget cleanly between prompt well and scrollable folder browser.
            let desiredPrompt: Float = min(42, max(24, flexBudget * 0.32))
            promptWellH = min(desiredPrompt, max(24, flexBudget - 44))
            browserListH = min(196, max(44, flexBudget - promptWellH))
        } else {
            browserListH = 0
            promptWellH = min(74, max(26, flexBudget))
        }

        let folderBlockH: Float = labelH + folderBarH + (sheet.folderBrowserOpen ? (folderBoxGap + browserListH) : (hasQuickFolderChips ? 32 : 0))
        let promptBlockH: Float = labelH + promptWellH + promptPadBot

        let sheetH: Float = headerH
            + bodyPadTop
            + folderBlockH + sectionGap
            + backendBlockH + sectionGap
            + (showProfileRow ? (profileBlockH + sectionGap) : 0)
            + (readinessBlocker != nil ? (readinessBlockH + sectionGap) : 0)
            + modeBlockH + sectionGap
            + promptBlockH
            + errorBlockH
            + footerH

        // Explicitly clamp sheetY inside visible window height above any software keyboard and below Dynamic Island.
        let minSheetY: Float = safeTopInset > 0 ? max(16, safeTopInset + 10) : 12
        let maxBottomY: Float = windowH - max(12, bottomKeyboardInset + 12)
        let availH = max(sheetH, maxBottomY - minSheetY)
        let explicitSheetY: Float = max(minSheetY, min(maxBottomY - sheetH, minSheetY + (availH - sheetH) * 0.44))

        // 2. Canonical Liquid Glass modal chrome (zero [⌘N] badge, zero bright host pill)
        let chrome = UIPrimitives.drawModalChrome(
            ctx: ctx,
            windowW: windowW,
            windowH: windowH,
            sheetW: sheetW,
            sheetH: sheetH,
            sheetY: explicitSheetY,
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
            action: .dismissSheet,
            controlKey: "modal:scrim"
        ))
        hits.append(ModalSheetHitRegion(rectPt: sheetBounds, action: .focusNewSessionPrompt))
        hits.append(ModalSheetHitRegion(
            rectPt: chrome.closeRect,
            action: .dismissSheet,
            controlKey: "modal:close",
            accessibilityLabel: "Close New Session"
        ))
        ctx.addAXStaticText(
            id: "modal-ns-title",
            region: .modal,
            text: subtitle.map { "New Session · \($0)" } ?? "New Session",
            rectPt: CGRect(x: CGFloat(sheetX + 22), y: CGFloat(sheetY + 14), width: CGFloat(sheetW - 72), height: CGFloat(max(18, headerH - 20))),
            isHeading: true
        )

        let innerX = sheetX + padX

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
        cy += labelH

        let browseBtnW: Float = 66
        let folderBarW = innerW - browseBtnW - 6
        let folderBarRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(folderBarW), height: CGFloat(folderBarH))
        let isFolderSearchActive = sheet.folderBrowserOpen && !sheet.browsingLocalDisk
        let isFolderSearchFocused = folderSearchFocused ?? isFolderSearchActive
        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: innerX, y: cy, w: folderBarW, h: folderBarH,
            focused: isFolderSearchFocused, radius: 9, clipPx: sheetClip
        )

        if isFolderSearchActive {
            let searchTextRect = CGRect(
                x: CGFloat(innerX + 11),
                y: CGFloat(cy + 6),
                width: CGFloat(max(60, folderBarW - 22)),
                height: CGFloat(max(16, folderBarH - 12))
            )
            let searchPlaceholder = "Filter \(sheet.folders.count) workspaces…"
            let sr = TextEditorRenderer.renderSingleLine(
                ctx: ctx,
                editor: sheet.folderSearchEditor,
                textRectPt: searchTextRect,
                placeholder: searchPlaceholder,
                placeholderColor: pal.skyTextMuted,
                placeholderOpacity: 0.62,
                textColor: pal.skyTextPrimary,
                textOpacity: 0.96,
                focused: isFolderSearchFocused,
                caretBlinkVisible: caretBlinkVisible,
                role: .regular,
                fontSizePt: 12.2,
                outerClipPx: sheetClip
            )
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: .newSessionFolderSearch,
                kind: .search,
                title: "Filter Workspaces",
                placeholder: searchPlaceholder,
                frameRectPt: folderBarRect,
                textRectPt: searchTextRect,
                caretRectPt: sr.caretRectPt,
                role: .regular,
                fontSizePt: 12.2,
                lineHeightPt: 16.0,
                isMultiline: false,
                scrollX: sr.clampedScrollX,
                scrollY: 0
            ))
            hits.append(ModalSheetHitRegion(rectPt: folderBarRect, action: .focusNewSessionFolderSearch))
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
            hits.append(ModalSheetHitRegion(
                rectPt: folderBarRect,
                action: .toggleNewSessionFolderBrowser,
                controlKey: "modal:ns-folder-bar",
                accessibilityLabel: "Workspace folder: \(displayPath)",
                semantics: .disclosure(expanded: sheet.folderBrowserOpen)
            ))
        }

        let browseX = innerX + folderBarW + 6
        let browseRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: sheet.folderBrowserOpen ? "Done" : "Browse",
            x: browseX, y: cy, w: browseBtnW, h: folderBarH,
            tone: .neutral,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(
            rectPt: browseRect,
            action: .toggleNewSessionFolderBrowser,
            controlKey: "modal:ns-browse",
            accessibilityLabel: sheet.folderBrowserOpen ? "Done browsing folders" : "Browse workspaces",
            semantics: .disclosure(expanded: sheet.folderBrowserOpen)
        ))

        var renderedFolderListH: Float = 168
        if sheet.folderBrowserOpen {
            // Inline pure-Metal Directory & Workspace Browser (works over Tailscale & localhost)
            let boxY = cy + folderBarH + folderBoxGap
            let boxH = browserListH
            let headerStripH: Float = compactForHeight ? 24 : 28
            let headerBtnY: Float = boxY + (compactForHeight ? 2 : 4)
            let listY = boxY + headerStripH
            let listH = max(24, boxH - headerStripH)
            renderedFolderListH = listH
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
                        x: rux, y: headerBtnY, w: useW, h: 20,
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
                            x: rux, y: headerBtnY, w: upW, h: 20,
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
                    x: rux, y: headerBtnY, w: localW, h: 20,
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
                let rowHoverFill = mixColor(SIMD4<Float>(1, 1, 1, 0.095), SIMD4<Float>(0.07, 0.07, 0.08, 0.075), pal.light)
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
        } else if hasQuickFolderChips {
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
                hits.append(ModalSheetHitRegion(
                    rectPt: chipRect,
                    action: .selectNewSessionFolder(idx),
                    accessibilityLabel: "Folder: \(folderShortName(raw))",
                    semantics: .radioOption(selected: isSelected, groupId: "ns-folder-chips")
                ))
                chipX += Float(chipRect.width) + 6
            }
        }

        cy = sheetY + headerH + bodyPadTop + folderBlockH + sectionGap

        // 4. Backend segmented control
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Backend", x: innerX, y: cy, clipPx: sheetClip)
        cy += labelH

        let backendRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: sheet.backends.map(\.label),
            selectedIndex: sheet.selectedBackendIndex,
            amberIndex: nil,
            x: innerX,
            y: cy,
            w: innerW,
            h: segH,
            clipPx: sheetClip
        )
        for (idx, rect) in backendRects.enumerated() {
            let label = idx < sheet.backends.count ? sheet.backends[idx].label : "Backend"
            hits.append(ModalSheetHitRegion(
                rectPt: rect,
                action: .selectNewSessionBackend(idx),
                accessibilityLabel: "Backend: \(label)",
                semantics: .radioOption(selected: idx == sheet.selectedBackendIndex, groupId: "ns-backend")
            ))
        }

        cy += segH + sectionGap

        // 4b. Claude & Codex Profile selector (shown only when >1 profile is configured for the active backend)
        if showProfileRow {
            UIPrimitives.drawFieldLabel(ctx: ctx, text: "Profile", x: innerX, y: cy, clipPx: sheetClip)
            cy += labelH
            let profileLabels = activeBackendProfiles.map { p -> String in
                p.ready ? p.displayLabel : "\(p.displayLabel) · login"
            }
            if activeBackendProfiles.count <= 4 {
                let visualSelIdx = sheet.missingSelectedProfileName != nil
                    ? -1
                    : max(0, min(activeBackendProfiles.count - 1, sheet.selectedProfileIndex))
                let profRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: profileLabels,
                    selectedIndex: visualSelIdx,
                    amberIndex: nil,
                    x: innerX,
                    y: cy,
                    w: innerW,
                    h: segH,
                    clipPx: sheetClip
                )
                for (idx, rect) in profRects.enumerated() where idx < activeBackendProfiles.count {
                    let p = activeBackendProfiles[idx]
                    hits.append(ModalSheetHitRegion(
                        rectPt: rect,
                        action: .selectNewSessionProfile(p.name),
                        controlKey: "modal:ns-profile-\(p.normalizedBackend)-\(p.name)",
                        accessibilityLabel: "Profile: \(p.displayLabel)\(p.ready ? "" : " (not logged in)")",
                        semantics: .radioOption(selected: idx == sheet.selectedProfileIndex && sheet.missingSelectedProfileName == nil, groupId: "ns-profile")
                    ))
                }
            } else {
                // Multi-row chip wrap using exact pre-measured coordinates so every profile is reachable and never overflows sheetH
                for slot in wrappedProfileSlots where slot.index < activeBackendProfiles.count {
                    let p = activeBackendProfiles[slot.index]
                    let isSelected = (slot.index == sheet.selectedProfileIndex && sheet.missingSelectedProfileName == nil)
                    let chipRect = UIPrimitives.drawQuietChip(
                        ctx: ctx,
                        label: slot.label,
                        x: innerX + slot.xOffset,
                        y: cy + slot.yOffset,
                        maxW: slot.maxW,
                        selected: isSelected,
                        amberAccent: !p.ready,
                        clipPx: sheetClip
                    )
                    hits.append(ModalSheetHitRegion(
                        rectPt: chipRect,
                        action: .selectNewSessionProfile(slot.name),
                        controlKey: "modal:ns-profile-\(p.normalizedBackend)-\(p.name)",
                        accessibilityLabel: "Profile: \(p.displayLabel)\(p.ready ? "" : " (not logged in)")",
                        semantics: .radioOption(selected: isSelected, groupId: "ns-profile")
                    ))
                }
            }
            cy += profileContentH + sectionGap
        }

        // 4c. Inline readiness / login strip when selected profile or backend is not ready
        if let blocker = readinessBlocker {
            let isRemoteHost = hostLabel.hasSuffix(".ts.net")
            let stripH = readinessBlockH
            ctx.addSolidRect(
                x: innerX, y: cy, w: innerW, h: stripH,
                radius: 9,
                fill: SIMD4<Float>(0.98, 0.64, 0.14, 0.12),
                border: .zero, borderWidth: 0,
                opacity: 1.0,
                clipPx: sheetClip
            )
            let checkW: Float = 78
            let checkRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: "Check again",
                x: innerX + innerW - checkW - 6,
                y: cy + 4,
                w: checkW,
                h: 22,
                tone: .neutral,
                clipPx: sheetClip
            )
            hits.append(ModalSheetHitRegion(
                rectPt: checkRect,
                action: .refreshNewSessionOptions,
                controlKey: "modal:ns-check-readiness",
                accessibilityLabel: "Check login readiness again"
            ))
            var rightEdge = innerX + innerW - checkW - 12
            if let loginCmd = blocker.loginCommand, !loginCmd.isEmpty {
                if !isRemoteHost, let profName = blocker.profileName {
                    let loginW: Float = 76
                    rightEdge -= loginW
                    let loginRect = UIPrimitives.drawQuietButton(
                        ctx: ctx,
                        label: "Open login",
                        x: rightEdge,
                        y: cy + 4,
                        w: loginW,
                        h: 22,
                        tone: .amber,
                        clipPx: sheetClip
                    )
                    hits.append(ModalSheetHitRegion(
                        rectPt: loginRect,
                        action: .openProfileLogin(name: profName, backend: blocker.backend),
                        controlKey: "modal:ns-open-login",
                        accessibilityLabel: "Open login in Terminal for \(profName)"
                    ))
                    rightEdge -= 6
                } else {
                    let copyW: Float = 68
                    rightEdge -= copyW
                    let copyRect = UIPrimitives.drawQuietButton(
                        ctx: ctx,
                        label: "Copy cmd",
                        x: rightEdge,
                        y: cy + 4,
                        w: copyW,
                        h: 22,
                        tone: .amber,
                        clipPx: sheetClip
                    )
                    hits.append(ModalSheetHitRegion(
                        rectPt: copyRect,
                        action: .copyProfileLoginCommand(loginCmd),
                        controlKey: "modal:ns-copy-login",
                        accessibilityLabel: "Copy login command"
                    ))
                    rightEdge -= 6
                }
            }
            let msgMaxW = max(60, rightEdge - (innerX + 10))
            ctx.drawLine(
                atlas.truncateSingleLine(text: blocker.message, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(msgMaxW)),
                x: innerX + 10, y: cy + 8,
                role: .medium, sizePt: 11.0,
                color: pal.warnAmber, opacity: 0.96, clipPx: sheetClip
            )
            ctx.addAXStaticText(
                id: "modal-ns-readiness",
                region: .modal,
                text: blocker.loginCommand.map { "\(blocker.message). Run: \($0)" } ?? blocker.message,
                rectPt: CGRect(x: CGFloat(innerX + 10), y: CGFloat(cy), width: CGFloat(max(60, innerW - 20)), height: CGFloat(stripH)),
                isHeading: false
            )
            if let loginCmd = blocker.loginCommand, !loginCmd.isEmpty {
                ctx.drawLine(
                    atlas.truncateSingleLine(text: loginCmd, role: .mono, sizePt: 10.2, maxWidthPt: CGFloat(max(60, innerW - 20))),
                    x: innerX + 10, y: cy + (compactForHeight ? 27 : 31),
                    role: .mono, sizePt: 10.2,
                    color: pal.skyTextMuted, opacity: 0.86, clipPx: sheetClip
                )
            }
            cy += stripH + sectionGap
        }

        // 5. Mode segmented control (Super lifts with subtle warm amber; Auto / Ask / Plan in monochrome)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Mode", x: innerX, y: cy, clipPx: sheetClip)
        cy += labelH

        let superIndex = sheet.modes.firstIndex(where: { $0.id == "super" })
        let modeRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: sheet.modes.map(\.label),
            selectedIndex: sheet.selectedModeIndex,
            amberIndex: superIndex,
            x: innerX,
            y: cy,
            w: innerW,
            h: segH,
            clipPx: sheetClip
        )
        for (idx, rect) in modeRects.enumerated() {
            let label = idx < sheet.modes.count ? sheet.modes[idx].label : "Mode"
            hits.append(ModalSheetHitRegion(
                rectPt: rect,
                action: .selectNewSessionMode(idx),
                accessibilityLabel: "Permission Mode: \(label)",
                semantics: .radioOption(selected: idx == sheet.selectedModeIndex, groupId: "ns-mode")
            ))
        }

        cy += segH + sectionGap

        // 6. Prompt text well (real TextEditorState with cursor movement, selection, IME & scroll)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Prompt", x: innerX, y: cy, clipPx: sheetClip)
        cy += labelH

        let promptRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(promptWellH))
        let isPromptFocused = promptFocused ?? (!sheet.isSubmitting && !sheet.folderBrowserOpen)

        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: innerX, y: cy, w: innerW, h: promptWellH,
            focused: isPromptFocused, radius: 10, clipPx: sheetClip
        )

        let promptInnerRect = CGRect(
            x: CGFloat(innerX + 12),
            y: CGFloat(cy + 10),
            width: CGFloat(max(60, innerW - 24)),
            height: CGFloat(max(18, promptWellH - 20))
        )
        let promptPlaceholder = "What should the agent work on?"
        let promptRender = TextEditorRenderer.render(
            ctx: ctx,
            editor: sheet.promptEditor,
            viewportRectPt: promptInnerRect,
            placeholder: promptPlaceholder,
            placeholderColor: pal.skyTextMuted,
            placeholderOpacity: 0.60,
            textColor: pal.skyTextPrimary,
            textOpacity: 0.98,
            focused: isPromptFocused && !sheet.isSubmitting,
            caretBlinkVisible: caretBlinkVisible,
            role: .regular,
            fontSizePt: 13.5,
            lineHeightPt: 18.0,
            outerClipPx: sheetClip
        )
        ctx.secondaryTextFields.append(RenderedSecondaryTextField(
            id: .newSessionPrompt,
            kind: .standard,
            title: "Initial Prompt",
            placeholder: promptPlaceholder,
            frameRectPt: promptRect,
            textRectPt: promptInnerRect,
            caretRectPt: promptRender.caretRectPt,
            role: .regular,
            fontSizePt: 13.5,
            lineHeightPt: 18.0,
            isMultiline: true,
            scrollX: 0,
            scrollY: promptRender.clampedScrollY,
            layout: promptRender.layout
        ))
        hits.append(ModalSheetHitRegion(rectPt: promptRect, action: .focusNewSessionPrompt))

        cy += promptWellH + promptPadBot

        // 7. Optional inline validation / submission error
        if let err = sheet.errorMessage, !err.isEmpty {
            let truncErr = atlas.truncateSingleLine(text: err, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(innerW))
            ctx.drawLine(
                truncErr,
                x: innerX + 2, y: cy,
                role: .medium, sizePt: 11.2,
                color: pal.badRose, opacity: 0.96, clipPx: sheetClip
            )
            ctx.addAXStaticText(
                id: "modal-ns-error",
                region: .modal,
                text: err,
                rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: 18),
                isError: true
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
        hits.append(ModalSheetHitRegion(
            rectPt: cancelRect,
            action: .dismissSheet,
            controlKey: "modal:cancel",
            accessibilityLabel: "Cancel"
        ))

        let ctaRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: ctaLabel,
            x: ctaX, y: btnY, w: ctaW, h: btnH,
            enabled: sheet.canSubmit,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(
            rectPt: ctaRect,
            action: .submitNewSession,
            isEnabled: sheet.canSubmit,
            controlKey: "modal:ns-submit",
            accessibilityLabel: ctaLabel
        ))

        return (hitRegions: hits, promptFieldRectPt: promptRect, folderListViewportH: renderedFolderListH)
    }

    /// Renders the centered Floating Liquid Glass "Pair Host" sheet (Host URL + 6-digit code / pair link / key)
    /// and returns its hit regions plus the active input rect in points.
    public static func renderPairHostSheet(
        ctx: RenderContext,
        sheet: PairHostSheetState,
        hostURLString: String,
        elapsedTime: Double,
        windowW: Float,
        windowH: Float,
        caretBlinkVisible: Bool = true,
        textFieldFocused: Bool = true,
        safeTopInset: Float = 0,
        bottomKeyboardInset: Float = 0,
        showScanQRButton: Bool = false
    ) -> (hitRegions: [ModalSheetHitRegion], promptFieldRectPt: CGRect?, scanQRButtonRectPt: CGRect?) {
        let pal = ctx.pal
        let atlas = ctx.atlas

        var hits: [ModalSheetHitRegion] = []
        hits.reserveCapacity(14)

        // 1. Sheet geometry
        let isCompactPhone = windowW < 680
        let hasStatus = !(sheet.statusMessage ?? "").isEmpty
        let sheetW: Float = isCompactPhone ? max(280, min(476, windowW - 24)) : min(476, max(356, windowW - 72))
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
            safeTopInset: safeTopInset,
            bottomKeyboardInset: bottomKeyboardInset,
            title: "Pair Host",
            subtitle: nil
        )
        let sheetX = chrome.sheetX
        let sheetY = chrome.sheetY
        let sheetClip = chrome.sheetClip
        let sheetBounds = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))

        hits.append(ModalSheetHitRegion(
            rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
            action: .dismissSheet,
            controlKey: "modal:scrim"
        ))
        hits.append(ModalSheetHitRegion(
            rectPt: sheetBounds,
            action: sheet.focusedField == .hostURL ? .focusPairHostURL : .focusPairCode
        ))
        hits.append(ModalSheetHitRegion(
            rectPt: chrome.closeRect,
            action: .dismissSheet,
            controlKey: "modal:close",
            accessibilityLabel: "Close Pair Host"
        ))
        ctx.addAXStaticText(
            id: "modal-pair-title",
            region: .modal,
            text: "Pair Host",
            rectPt: CGRect(x: CGFloat(sheetX + 22), y: CGFloat(sheetY + 14), width: CGFloat(sheetW - 72), height: 26),
            isHeading: true
        )

        let padX: Float = 22
        let innerX = sheetX + padX
        let innerW = sheetW - padX * 2

        let errorBorder = SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.68)
        let caretAlpha: Float = caretBlinkVisible ? 0.92 : 0.0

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
        let hostFocused = (textFieldFocused && sheet.focusedField == .hostURL && !sheet.isSubmitting)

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

        let hostTextRect = CGRect(
            x: CGFloat(innerX + 12),
            y: CGFloat(cy + 8),
            width: CGFloat(max(60, innerW - 24)),
            height: CGFloat(max(16, hostWellH - 16))
        )
        let safePlaceholderOrigin = PairHostSheetState.sanitizeHostOrigin(hostURLString)
        let hostPlaceholder = safePlaceholderOrigin.isEmpty ? "https://my-mac.tailnet.ts.net" : safePlaceholderOrigin
        let hostRender = TextEditorRenderer.renderSingleLine(
            ctx: ctx,
            editor: sheet.hostURLEditor,
            textRectPt: hostTextRect,
            placeholder: hostPlaceholder,
            placeholderColor: pal.skyTextMuted,
            placeholderOpacity: 0.62,
            textColor: pal.skyTextPrimary,
            textOpacity: 0.98,
            focused: hostFocused,
            caretBlinkVisible: caretBlinkVisible,
            role: .mono,
            fontSizePt: 11.8,
            outerClipPx: sheetClip
        )
        ctx.secondaryTextFields.append(RenderedSecondaryTextField(
            id: .pairHostURL,
            kind: .standard,
            title: "Host URL",
            placeholder: hostPlaceholder,
            frameRectPt: hostWellRect,
            textRectPt: hostTextRect,
            caretRectPt: hostRender.caretRectPt,
            role: .mono,
            fontSizePt: 11.8,
            lineHeightPt: 16.0,
            isMultiline: false,
            scrollX: hostRender.clampedScrollX,
            scrollY: 0
        ))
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
        ctx.addAXStaticText(
            id: "modal-pair-hint",
            region: .modal,
            text: "Paste a #pair-code link to auto-fill both. Tailscale .ts.net or localhost.",
            rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: 16)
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

        let codeFocused = (textFieldFocused && sheet.focusedField == .code && !sheet.isSubmitting)
        let isDigitCellsMode = sheet.codeDigits.count <= PairHostSheetState.maxCodeLength
            && sheet.codeDigits.allSatisfy { $0.isASCII && $0.isNumber }

        let activeMonoBorder = mixColor(
            SIMD4<Float>(1, 1, 1, 0.28),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.24),
            pal.light
        )
        let codeSectionRect: CGRect
        var codeCaretRect: CGRect = .zero

        if isDigitCellsMode {
            // Six sculpted monochrome secure bullet cells (`• • •  ·  • • •`, strictly masked — never plaintext!)
            let cellCount = PairHostSheetState.maxCodeLength
            let cellGap: Float = 8
            let midGroupGap: Float = 14
            let maxTotalW = innerW - 8
            let cellW = min(50, floor((maxTotalW - cellGap * 4 - midGroupGap) / Float(cellCount)))
            let totalCellsW = cellW * Float(cellCount) + cellGap * 4 + midGroupGap
            let cellsStartX = sheetX + (sheetW - totalCellsW) * 0.5
            let cellsY = cy
            codeSectionRect = CGRect(
                x: CGFloat(cellsStartX),
                y: CGFloat(cellsY),
                width: CGFloat(totalCellsW),
                height: CGFloat(codeH)
            )
            let cellRects = PairHostSheetState.digitCellRects(in: codeSectionRect)

            let digitCount = min(cellCount, sheet.codeDigits.count)
            let caretPos = max(0, min(digitCount, sheet.codeEditor.caretUTF16))
            let selRange = sheet.codeEditor.selectionUTF16
            let hasCodeSelection = sheet.codeEditor.hasSelection
            let activeCellIndex = min(caretPos, cellCount - 1)

            let emptyCellFill = mixColor(SIMD4<Float>(1, 1, 1, 0.048), SIMD4<Float>(0.07, 0.07, 0.08, 0.052), pal.light)
            let activeCellFill = mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(1, 1, 1, 0.88), pal.light)
            let filledCellFill = mixColor(SIMD4<Float>(1, 1, 1, 0.115), SIMD4<Float>(1, 1, 1, 0.94), pal.light)
            let selectedCellFill = mixColor(SIMD4<Float>(1, 1, 1, 0.24), SIMD4<Float>(0.10, 0.16, 0.28, 0.18), pal.light)

            let bulletGlyph = "•"
            let bulletW = Float(atlas.measureWidth(text: bulletGlyph, role: .monoMedium, sizePt: 22.0))

            for i in 0..<cellRects.count {
                let cRect = cellRects[i]
                let curX = Float(cRect.minX)
                let curW = Float(cRect.width)
                if i == 3, i - 1 >= 0 {
                    let prevMaxX = Float(cellRects[i - 1].maxX)
                    let dotX = prevMaxX + (curX - prevMaxX) * 0.5 - 2
                    ctx.addSolidRect(
                        x: dotX, y: cellsY + codeH * 0.5 - 2, w: 4, h: 4, radius: 2,
                        fill: pal.skyTextMuted, opacity: 0.34, clipPx: sheetClip
                    )
                }

                let isFilled = i < digitCount
                let isSelectedCell = codeFocused && hasCodeSelection && isFilled && selRange.contains(i)
                let isActive = codeFocused && !hasCodeSelection && (
                    i == activeCellIndex
                    || (digitCount == cellCount && i == cellCount - 1 && sheet.isError)
                )

                let cellFill: SIMD4<Float> = isSelectedCell
                    ? selectedCellFill
                    : (isFilled ? filledCellFill : (isActive ? activeCellFill : emptyCellFill))
                let cellBorder: SIMD4<Float> = (sheet.isError && codeFocused)
                    ? errorBorder
                    : (isActive ? activeMonoBorder : .zero)
                let borderW: Float = (isActive || (sheet.isError && codeFocused)) ? 0.7 : 0.0

                ctx.addSolidRect(
                    x: curX, y: cellsY, w: curW, h: codeH, radius: 11,
                    fill: cellFill, border: cellBorder, borderWidth: borderW,
                    opacity: 1.0, clipPx: sheetClip
                )

                if isFilled {
                    // SECURITY INVARIANT: Strictly masked with bullet glyph — never pass plaintext digits to CoreTextAtlas!
                    ctx.drawLine(
                        bulletGlyph,
                        x: curX + (curW - bulletW) * 0.5,
                        y: cellsY + 14.5,
                        role: .monoMedium, sizePt: 22.0,
                        color: pal.skyTextPrimary, opacity: 1.0, clipPx: sheetClip
                    )
                    if codeFocused && !hasCodeSelection && caretPos == i {
                        let cx = curX + 6
                        codeCaretRect = CGRect(x: CGFloat(cx), y: CGFloat(cellsY + 16), width: 1.6, height: 22)
                        if caretAlpha > 0.01 {
                            ctx.addSolidRect(
                                x: cx, y: cellsY + 16, w: 1.6, h: 22, radius: 0.8,
                                fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: sheetClip
                            )
                        }
                    } else if codeFocused && !hasCodeSelection && caretPos == cellCount && i == cellCount - 1 {
                        let cx = curX + curW - 7.6
                        codeCaretRect = CGRect(x: CGFloat(cx), y: CGFloat(cellsY + 16), width: 1.6, height: 22)
                        if caretAlpha > 0.01 {
                            ctx.addSolidRect(
                                x: cx, y: cellsY + 16, w: 1.6, h: 22, radius: 0.8,
                                fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: sheetClip
                            )
                        }
                    }
                } else if codeFocused && !hasCodeSelection && i == caretPos {
                    let cx = curX + (curW - 1.6) * 0.5
                    codeCaretRect = CGRect(x: CGFloat(cx), y: CGFloat(cellsY + 16), width: 1.6, height: 22)
                    if caretAlpha > 0.01 {
                        ctx.addSolidRect(
                            x: cx,
                            y: cellsY + 16,
                            w: 1.6, h: 22, radius: 0.8,
                            fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: sheetClip
                        )
                    }
                } else {
                    ctx.addSolidRect(
                        x: curX + (curW - 10) * 0.5,
                        y: cellsY + codeH - 13,
                        w: 10, h: 1.5, radius: 0.75,
                        fill: pal.skyTextMuted, opacity: 0.24, clipPx: sheetClip
                    )
                }
            }
            if codeCaretRect.isEmpty {
                codeCaretRect = CGRect(x: codeSectionRect.minX + 8, y: codeSectionRect.minY + 16, width: 1.6, height: 22)
            }
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: .pairHostCode,
                kind: .secure,
                title: "Pairing Code",
                placeholder: "6-digit code or pair link",
                frameRectPt: codeSectionRect,
                textRectPt: codeSectionRect,
                caretRectPt: codeCaretRect,
                role: .monoMedium,
                fontSizePt: 22.0,
                lineHeightPt: 24.0,
                isMultiline: false,
                scrollX: 0,
                scrollY: 0
            ))
            hits.append(ModalSheetHitRegion(rectPt: codeSectionRect, action: .focusPairCode))
        } else {
            // Sleek single token pill for pasted 32-hex pair tokens or 64-hex install keys (100% masked with bullets!)
            codeSectionRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(codeH))
            let tokenFill = mixColor(
                SIMD4<Float>(pal.goodGreen.x, pal.goodGreen.y, pal.goodGreen.z, 0.14),
                SIMD4<Float>(pal.goodGreen.x, pal.goodGreen.y, pal.goodGreen.z, 0.10),
                pal.light
            )
            let tokenBorder = sheet.isError
                ? errorBorder
                : (codeFocused ? activeMonoBorder : .zero)

            ctx.addSolidRect(
                x: innerX, y: cy, w: innerW, h: codeH, radius: 11,
                fill: tokenFill, border: tokenBorder, borderWidth: (codeFocused || sheet.isError) ? 0.7 : 0.0,
                opacity: 1.0, clipPx: sheetClip
            )

            let badgeTitle: String
            if sheet.parsedPairToken != nil {
                badgeTitle = "Pair token ready"
            } else if sheet.parsedDirectKey != nil {
                badgeTitle = "Install key ready"
            } else {
                badgeTitle = "Credential ready"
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

            // SECURITY INVARIANT: Pure bullet masking — never render prefix/suffix plaintext bytes on screen!
            let masked = "••••••••••••••••  ·  ⌫ to clear"
            let truncMasked = atlas.truncateSingleLine(
                text: masked, role: .mono, sizePt: 10.4, maxWidthPt: CGFloat(max(60, innerW - 42))
            )
            ctx.drawLine(
                truncMasked,
                x: innerX + 28, y: cy + 30.5,
                role: .mono, sizePt: 10.4,
                color: pal.skyTextMuted, opacity: 0.84, clipPx: sheetClip
            )
            codeCaretRect = CGRect(x: CGFloat(innerX + 28), y: CGFloat(cy + 14), width: 1.6, height: 22)
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: .pairHostCode,
                kind: .secure,
                title: "Pairing Code",
                placeholder: "6-digit code or pair link",
                frameRectPt: codeSectionRect,
                textRectPt: codeSectionRect,
                caretRectPt: codeCaretRect,
                role: .mono,
                fontSizePt: 12.0,
                lineHeightPt: 18.0,
                isMultiline: false,
                scrollX: 0,
                scrollY: 0
            ))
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
            ctx.addAXStaticText(
                id: "modal-pair-status",
                region: .modal,
                text: msg,
                rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(cy + codeH + 10), width: CGFloat(innerW), height: 18),
                isError: sheet.isError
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

        var scanQRHitRect: CGRect? = nil
        if showScanQRButton {
            let qrW: Float = 76
            if innerX + qrW + 8 <= cancelX {
                let qrRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: "Scan QR",
                    x: innerX, y: btnY, w: qrW, h: btnH,
                    tone: .neutral,
                    clipPx: sheetClip
                )
                scanQRHitRect = qrRect.insetBy(dx: -2, dy: -6)
            }
        }

        let cancelRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Cancel",
            x: cancelX, y: btnY, w: cancelW, h: btnH,
            tone: .neutral,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(
            rectPt: cancelRect,
            action: .dismissSheet,
            controlKey: "modal:cancel",
            accessibilityLabel: "Cancel"
        ))

        // Single source of truth for CTA enabled state (P2-6): matches `submitPairHostSheet()` validation!
        let ctaReady = sheet.canSubmit
        let ctaRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: ctaLabel,
            x: ctaX, y: btnY, w: ctaW, h: btnH,
            enabled: ctaReady,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(
            rectPt: ctaRect,
            action: .submitPairCode,
            isEnabled: ctaReady,
            controlKey: "modal:pair-submit",
            accessibilityLabel: ctaLabel
        ))

        let activeRect = sheet.focusedField == .hostURL ? hostWellRect : codeSectionRect
        return (hitRegions: hits, promptFieldRectPt: activeRect, scanQRButtonRectPt: scanQRHitRect)
    }

    /// Renders the centered Floating Liquid Glass "Start Goal" launcher sheet (`⌘G`)
    /// using canonical `UIPrimitives` controls across Dark Obsidian and Light Opal themes.
    public static func renderGoalLauncherSheet(
        ctx: RenderContext,
        sheet: GoalLauncherSheetState,
        elapsedTime: Double,
        windowW: Float,
        windowH: Float,
        caretBlinkVisible: Bool = true,
        objectiveFocused: Bool? = nil,
        checkCommandFocused: Bool? = nil,
        safeTopInset: Float = 0,
        bottomKeyboardInset: Float = 0
    ) -> (hitRegions: [ModalSheetHitRegion], promptFieldRectPt: CGRect?) {
        let pal = ctx.pal
        let atlas = ctx.atlas

        var hits: [ModalSheetHitRegion] = []
        hits.reserveCapacity(20)

        let isCompactPhone = windowW < 680
        let sheetW: Float = isCompactPhone ? max(280, min(520, windowW - 24)) : min(520, max(368, windowW - 72))
        let padX: Float = isCompactPhone ? 18 : 22
        let innerW = sheetW - padX * 2

        let statusText: String? = {
            if let err = sheet.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                return err
            }
            if let blocker = sheet.validationBlocker?.trimmingCharacters(in: .whitespacesAndNewlines), !blocker.isEmpty {
                return blocker
            }
            return nil
        }()
        let statusIsError = !(sheet.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || sheet.checkCommandExceedsLimit
        let hasStatus = (statusText != nil)

        let effectiveWindowH: Float = max(340, windowH - safeTopInset - bottomKeyboardInset)
        let maxSheetH: Float = max(340, effectiveWindowH - 24)
        let spaciousH: Float = 62 + 16 + (20 + 78) + 14 + (20 + 36) + 14 + (20 + 32) + 14 + (20 + 32) + (hasStatus ? 26 : 0) + 16 + 54
        let compact = spaciousH > maxSheetH

        let headerH: Float = compact ? 54 : 62
        let bodyPadTop: Float = compact ? 10 : 16
        let labelH: Float = compact ? 18 : 20
        let objWellH: Float = compact ? 58 : 78
        let checkWellH: Float = compact ? 32 : 36
        let segH: Float = compact ? 28 : 32
        let sectionGap: Float = compact ? 10 : 14
        let statusBlockH: Float = hasStatus ? (compact ? 22 : 26) : 0
        let bodyPadBottom: Float = compact ? 10 : 16
        let footerH: Float = compact ? 46 : 54

        let sheetH: Float = headerH
            + bodyPadTop
            + (labelH + objWellH) + sectionGap
            + (labelH + checkWellH) + sectionGap
            + (labelH + segH) + sectionGap
            + (labelH + segH)
            + statusBlockH
            + bodyPadBottom
            + footerH

        let chrome = UIPrimitives.drawModalChrome(
            ctx: ctx,
            windowW: windowW,
            windowH: windowH,
            sheetW: sheetW,
            sheetH: sheetH,
            safeTopInset: safeTopInset,
            bottomKeyboardInset: bottomKeyboardInset,
            title: "Start Goal",
            subtitle: sheet.targetSubtitle
        )
        let sheetX = chrome.sheetX
        let sheetY = chrome.sheetY
        let sheetClip = chrome.sheetClip
        let sheetBounds = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))

        hits.append(ModalSheetHitRegion(
            rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
            action: .dismissSheet,
            controlKey: "modal:scrim"
        ))
        hits.append(ModalSheetHitRegion(
            rectPt: sheetBounds,
            action: sheet.focusedField == .checkCommand ? .focusGoalCheckCommand : .focusGoalObjective
        ))
        hits.append(ModalSheetHitRegion(
            rectPt: chrome.closeRect,
            action: .dismissSheet,
            controlKey: "modal:close",
            accessibilityLabel: "Close Start Goal"
        ))
        ctx.addAXStaticText(
            id: "modal-goal-title",
            region: .modal,
            text: "Start Goal",
            rectPt: CGRect(x: CGFloat(sheetX + padX), y: CGFloat(sheetY + 14), width: CGFloat(sheetW - 72), height: 26),
            isHeading: true
        )

        let innerX = sheetX + padX
        ctx.addSolidRect(
            x: sheetX + 18, y: sheetY + headerH, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip
        )

        var cy = sheetY + headerH + bodyPadTop

        // 1. Objective (multiline TextEditor)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Objective", x: innerX, y: cy, clipPx: sheetClip)
        cy += labelH

        let objRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(objWellH))
        let isObjFocused = objectiveFocused ?? (!sheet.isSubmitting && sheet.focusedField == .objective)
        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: innerX, y: cy, w: innerW, h: objWellH,
            focused: isObjFocused, radius: 10, clipPx: sheetClip
        )
        let objInnerRect = CGRect(
            x: CGFloat(innerX + 12),
            y: CGFloat(cy + 9),
            width: CGFloat(max(60, innerW - 24)),
            height: CGFloat(max(18, objWellH - 18))
        )
        let objPlaceholder = "What should this thread accomplish autonomously?"
        let objRender = TextEditorRenderer.render(
            ctx: ctx,
            editor: sheet.objectiveEditor,
            viewportRectPt: objInnerRect,
            placeholder: objPlaceholder,
            placeholderColor: pal.skyTextMuted,
            placeholderOpacity: 0.60,
            textColor: pal.skyTextPrimary,
            textOpacity: 0.98,
            focused: isObjFocused && !sheet.isSubmitting,
            caretBlinkVisible: caretBlinkVisible,
            role: .regular,
            fontSizePt: 13.0,
            lineHeightPt: 17.8,
            outerClipPx: sheetClip
        )
        ctx.secondaryTextFields.append(RenderedSecondaryTextField(
            id: .goalObjective,
            kind: .standard,
            title: "Objective",
            placeholder: objPlaceholder,
            frameRectPt: objRect,
            textRectPt: objInnerRect,
            caretRectPt: objRender.caretRectPt,
            role: .regular,
            fontSizePt: 13.0,
            lineHeightPt: 17.8,
            isMultiline: true,
            scrollX: 0,
            scrollY: objRender.clampedScrollY,
            layout: objRender.layout
        ))
        hits.append(ModalSheetHitRegion(rectPt: objRect, action: .focusGoalObjective))
        cy += objWellH + sectionGap

        // 2. Verification check (optional host-run shell command)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Verification check", x: innerX, y: cy, clipPx: sheetClip)
        let optHint = "Optional host command"
        let optHintW = Float(atlas.measureWidth(text: optHint, role: .regular, sizePt: 10.2))
        ctx.drawLine(
            optHint,
            x: innerX + innerW - optHintW, y: cy + 1,
            role: .regular, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.62, clipPx: sheetClip
        )
        cy += labelH

        let checkRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(checkWellH))
        let isCheckFocused = checkCommandFocused ?? (!sheet.isSubmitting && sheet.focusedField == .checkCommand)
        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: innerX, y: cy, w: innerW, h: checkWellH,
            focused: isCheckFocused, radius: 9, clipPx: sheetClip
        )
        let checkInnerRect = CGRect(
            x: CGFloat(innerX + 12),
            y: CGFloat(cy + max(6, (checkWellH - 16) * 0.5)),
            width: CGFloat(max(60, innerW - 24)),
            height: 16
        )
        let checkPlaceholder = "npm test or swift test"
        let checkRender = TextEditorRenderer.renderSingleLine(
            ctx: ctx,
            editor: sheet.checkCommandEditor,
            textRectPt: checkInnerRect,
            placeholder: checkPlaceholder,
            placeholderColor: pal.skyTextMuted,
            placeholderOpacity: 0.60,
            textColor: pal.skyTextPrimary,
            textOpacity: 0.98,
            focused: isCheckFocused && !sheet.isSubmitting,
            caretBlinkVisible: caretBlinkVisible,
            role: .mono,
            fontSizePt: 11.8,
            outerClipPx: sheetClip
        )
        ctx.secondaryTextFields.append(RenderedSecondaryTextField(
            id: .goalCheckCommand,
            kind: .standard,
            title: "Verification check",
            placeholder: checkPlaceholder,
            frameRectPt: checkRect,
            textRectPt: checkInnerRect,
            caretRectPt: checkRender.caretRectPt,
            role: .mono,
            fontSizePt: 11.8,
            lineHeightPt: 16.0,
            isMultiline: false,
            scrollX: checkRender.clampedScrollX,
            scrollY: 0
        ))
        hits.append(ModalSheetHitRegion(rectPt: checkRect, action: .focusGoalCheckCommand))
        cy += checkWellH + sectionGap

        // 3. Turn budget segmented selector (`5`, `10`, `20` turns)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Turn budget", x: innerX, y: cy, clipPx: sheetClip)
        cy += labelH

        let turnLabels = sheet.turnBudgets.map { "\($0) turns" }
        let turnRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: turnLabels,
            selectedIndex: sheet.selectedTurnBudgetIndex,
            amberIndex: nil,
            x: innerX, y: cy, w: innerW, h: segH,
            clipPx: sheetClip
        )
        for (idx, rect) in turnRects.enumerated() {
            hits.append(ModalSheetHitRegion(
                rectPt: rect,
                action: .selectGoalTurnBudget(idx),
                isEnabled: !sheet.isSubmitting,
                controlKey: "modal:goal-turns:\(idx)",
                accessibilityLabel: "Turn budget \(turnLabels[idx])",
                semantics: .radioOption(selected: idx == sheet.selectedTurnBudgetIndex, groupId: "goal-turns")
            ))
        }
        cy += segH + sectionGap

        // 4. Blind reviewer fluid segmented selector (`Off`, `Auto`, `Claude`, `Codex`, `Gemini`)
        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Blind reviewer", x: innerX, y: cy, clipPx: sheetClip)
        let verifyHint = "Cross-family audit"
        let verifyHintW = Float(atlas.measureWidth(text: verifyHint, role: .regular, sizePt: 10.2))
        ctx.drawLine(
            verifyHint,
            x: innerX + innerW - verifyHintW, y: cy + 1,
            role: .regular, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.62, clipPx: sheetClip
        )
        cy += labelH

        let verifyLabels = sheet.verifyChoices.map(\.displayLabel)
        let verifyRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: verifyLabels,
            selectedIndex: sheet.selectedVerifyIndex,
            amberIndex: nil,
            x: innerX, y: cy, w: innerW, h: segH,
            clipPx: sheetClip
        )
        for (idx, rect) in verifyRects.enumerated() {
            hits.append(ModalSheetHitRegion(
                rectPt: rect,
                action: .selectGoalVerifyBackend(idx),
                isEnabled: !sheet.isSubmitting,
                controlKey: "modal:goal-verify:\(idx)",
                accessibilityLabel: "Blind reviewer \(verifyLabels[idx])",
                semantics: .radioOption(selected: idx == sheet.selectedVerifyIndex, groupId: "goal-verify")
            ))
        }
        cy += segH

        // 5. Optional inline status / validation guidance (strictly rose for error, neutral muted for hint — never decorative amber)
        if let msg = statusText {
            cy += compact ? 8 : 10
            let fitted = atlas.truncateSingleLine(text: msg, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(innerW))
            ctx.drawLine(
                fitted,
                x: innerX + 2, y: cy,
                role: .medium, sizePt: 11.2,
                color: statusIsError ? pal.badRose : pal.skyTextMuted,
                opacity: statusIsError ? 0.96 : 0.88,
                clipPx: sheetClip
            )
            ctx.addAXStaticText(
                id: "modal-goal-status",
                region: .modal,
                text: msg,
                rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: 18),
                isError: statusIsError
            )
        }

        // 6. Clean footer: optional "New Session" helper when no thread is active + Cancel + Primary monochrome CTA
        let footerY = sheetY + sheetH - footerH
        ctx.addSolidRect(
            x: sheetX + 18, y: footerY, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 0.90, clipPx: sheetClip
        )

        let btnH: Float = 30
        let btnY = footerY + (footerH - btnH) * 0.5

        if sheet.targetSessionId == nil || sheet.targetSessionId?.isEmpty == true {
            let nsLabel = "New Session"
            let nsW = max(96, Float(atlas.measureWidth(text: nsLabel, role: .medium, sizePt: 12)) + 22)
            let nsRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: nsLabel,
                x: innerX, y: btnY, w: nsW, h: btnH,
                tone: .neutral,
                clipPx: sheetClip
            )
            hits.append(ModalSheetHitRegion(
                rectPt: nsRect,
                action: .openNewSessionFromGoalLauncher,
                controlKey: "modal:goal-new-session",
                accessibilityLabel: "Start New Session"
            ))
        }

        let ctaLabel = sheet.isSubmitting ? "Starting…" : "Start Goal"
        let ctaW = max(98, Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12)) + 28)
        let cancelW: Float = 76
        let ctaX = innerX + innerW - ctaW
        let cancelX = ctaX - cancelW - 8

        let cancelRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Cancel",
            x: cancelX, y: btnY, w: cancelW, h: btnH,
            tone: .neutral,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(
            rectPt: cancelRect,
            action: .dismissSheet,
            controlKey: "modal:cancel",
            accessibilityLabel: "Cancel"
        ))

        let ctaReady = sheet.canSubmit
        let ctaRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: ctaLabel,
            x: ctaX, y: btnY, w: ctaW, h: btnH,
            enabled: ctaReady,
            clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(
            rectPt: ctaRect,
            action: .submitGoalLauncher,
            isEnabled: ctaReady,
            controlKey: "modal:goal-submit",
            accessibilityLabel: ctaLabel
        ))

        let activeRect = sheet.focusedField == .checkCommand ? checkRect : objRect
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
