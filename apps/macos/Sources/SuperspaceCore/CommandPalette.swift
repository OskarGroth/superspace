import Foundation

// MARK: - Command Palette Action & Item Models

/// Semantic action executed when a user confirms an item in the Liquid Glass `⌘K` Command Palette.
public enum PaletteAction: Equatable {
    case selectSession(String)
    case selectArtifact(String)
    case toggleSlot(CompanionSlotKind)
    case newSession
    case openGoalLauncher
    case toggleFullscreen
    case toggleTheme
    case toggleHud
    case openSearch
    case promptPairing
    case cyclePermissionMode
    case interruptTurn
    case archiveActiveSession
    case refreshDiffs
    case activatePreviewPort(Int)
    case openSettings
    case openSettingsCategory(SettingsCategory)
    case toggleVoice
    case toggleVoiceMode
    case toggleDesktopPilotMode
    case retryOutbox
    case loadChatStressTest
    case toggleOSPlane
    case toggleAppWindowSlot
    case captureAppWindow(UInt32)
    case focusAppWindow(UInt32)
    case requestBlindReview(backend: String)
    case requestSessionBlindReview(sessionId: String, backend: String)
    case openSessionDiffs(String)
    case openSessionConstellation(String)
    case archiveSession(String)
    case openArtifactFullscreen(String)
    case requestCrossModelHandoff(backend: String)
    case forkActiveSession
    case undoArtifactChange(artifactId: String, targetRevision: Int, expectedRevision: Int)
    case openWorkspaceFile(String)
    case launchCouncil(sessionId: String)
    case checkForUpdates
    case toggleDesktopInk
    case grantFrontmostExternalApp
    case openDesktopPermissionsCoach
    case triggerDesktopEmergencyStop
    case openFlowWork
    case openFlowRoutines
    case newRoutine
    case openWorkItem(String)
    case peekWorkItemProof(String)
    case startWorkItemGoalInWorktree(String)
    case toggleWorkItemDone(workId: String, markDone: Bool, expectedRevision: Int)
    case toggleWorkItemSnooze(workId: String, snooze: Bool, expectedRevision: Int)
    case archiveWorkItemFromPalette(workId: String, expectedRevision: Int)
}

public typealias PaletteCommandID = PaletteAction

/// Single displayable row in the `⌘K` Command Palette results list.
public struct PaletteItem: Identifiable, Equatable {
    public let id: String
    public let title: String
    public let subtitle: String
    /// One of `"Session"`, `"Surface"`, `"Artifact"`, `"Preview"`, or `"Command"`.
    public let category: String
    public let shortcut: String?
    public let action: PaletteAction

    public init(id: String, title: String, subtitle: String, category: String, shortcut: String?, action: PaletteAction) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.category = category
        self.shortcut = shortcut
        self.action = action
    }
}

// MARK: - Command Palette Controller & Fuzzy Search Engine

/// Fast, zero-dependency fuzzy search and action registry for the Liquid Glass `⌘K` Command Palette.
public final class CommandPaletteController {
    public var isOpen: Bool = false
    public var isFileMode: Bool = false
    public var queryEditor = TextEditorState()
    public var query: String {
        get { queryEditor.text }
        set {
            let clean = TextEditorState.sanitizeSingleLine(newValue)
            if clean != queryEditor.text {
                queryEditor.setText(clean, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var selectedIndex: Int = 0
    public var results: [PaletteItem] = []

    /// Raycast-style Stage-2 contextual Action Panel state (`⌘K` or `→` while open).
    public var subActionContext: (parentItem: PaletteItem, actions: [PaletteItem])? = nil
    public var subActionQueryEditor = TextEditorState()
    public var subActionQuery: String {
        get { subActionQueryEditor.text }
        set {
            let clean = TextEditorState.sanitizeSingleLine(newValue)
            if clean != subActionQueryEditor.text {
                subActionQueryEditor.setText(clean, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var subActionSelectedIndex: Int = 0
    public private(set) var filteredSubActions: [PaletteItem] = []

    public var isInActionPanel: Bool { subActionContext != nil }

    /// Maximum visible items returned by `updateQuery(_:state:)`.
    private static let maxResults = 10
    private var lastCapturedAppWindowID: UInt32 = 0
    private var workItemsById: [String: FlowWorkItemModel] = [:]
    private var lastFilteredQuery: String = ""
    private var lastFilteredSubActionQuery: String = ""

    private struct Candidate {
        let item: PaletteItem
        let keywords: String
        let basePriority: Int
    }

    public init() {}

    // MARK: - Lifecycle

    public func open(state: WorkspaceState) {
        isOpen = true
        isFileMode = false
        queryEditor.reset(text: "")
        lastFilteredQuery = ""
        selectedIndex = 0
        subActionContext = nil
        subActionQueryEditor.reset(text: "")
        lastFilteredSubActionQuery = ""
        subActionSelectedIndex = 0
        filteredSubActions = []
        updateQuery("", state: state)
    }

    /// Opens the palette in Quick File Picker (`⌘P`) mode, fuzzy-filtering `state.sessionFiles`.
    public func openFilePicker(state: WorkspaceState) {
        isOpen = true
        isFileMode = true
        queryEditor.reset(text: "")
        lastFilteredQuery = ""
        selectedIndex = 0
        subActionContext = nil
        subActionQueryEditor.reset(text: "")
        lastFilteredSubActionQuery = ""
        subActionSelectedIndex = 0
        filteredSubActions = []
        updateQuery("", state: state)
    }

    public func close() {
        isOpen = false
        isFileMode = false
        queryEditor.reset(text: "")
        lastFilteredQuery = ""
        selectedIndex = 0
        results = []
        subActionContext = nil
        subActionQueryEditor.reset(text: "")
        lastFilteredSubActionQuery = ""
        subActionSelectedIndex = 0
        filteredSubActions = []
    }

    public func toggle(state: WorkspaceState) {
        if isOpen {
            close()
        } else {
            open(state: state)
        }
    }

    // MARK: - Stage-2 Contextual Action Panel

    /// Returns `true` if `item` exposes contextual secondary actions in the Stage-2 Action Panel.
    public func supportsActionPanel(for item: PaletteItem) -> Bool {
        switch item.action {
        case .selectSession, .selectArtifact, .toggleSlot(.appWindow), .toggleAppWindowSlot, .captureAppWindow, .openWorkItem:
            return true
        default:
            return false
        }
    }

    /// Enters the Stage-2 Contextual Action Panel for the currently highlighted root item.
    /// Returns `false` cleanly if already in the Action Panel or if the highlighted item has no secondary actions.
    @discardableResult
    public func enterActionPanel() -> Bool {
        guard subActionContext == nil else { return false }
        guard selectedIndex >= 0 && selectedIndex < results.count else { return false }
        let parent = results[selectedIndex]
        let actions = buildSecondaryActions(for: parent)
        guard !actions.isEmpty else { return false }
        subActionContext = (parentItem: parent, actions: actions)
        subActionQueryEditor.reset(text: "")
        lastFilteredSubActionQuery = ""
        subActionSelectedIndex = 0
        filteredSubActions = actions
        return true
    }

    /// Exits the Stage-2 Contextual Action Panel, restoring the exact root results and selection.
    @discardableResult
    public func exitActionPanel() -> Bool {
        guard subActionContext != nil else { return false }
        subActionContext = nil
        subActionQueryEditor.reset(text: "")
        lastFilteredSubActionQuery = ""
        subActionSelectedIndex = 0
        filteredSubActions = []
        return true
    }

    /// Re-filters Stage-2 sub-actions from the current `subActionQueryEditor.text` without disturbing caret/selection.
    public func refreshSubActionResults() {
        updateSubActionQuery(subActionQueryEditor.text)
    }

    /// Fuzzy-filters the active Stage-2 Action Panel actions live while preserving root query & selection.
    public func updateSubActionQuery(_ q: String) {
        guard let ctx = subActionContext else { return }
        let clean = TextEditorState.sanitizeSingleLine(q)
        let changed = (clean != lastFilteredSubActionQuery)
        let prevSelectedId = (subActionSelectedIndex >= 0 && subActionSelectedIndex < filteredSubActions.count)
            ? filteredSubActions[subActionSelectedIndex].id
            : nil
        if clean != subActionQueryEditor.text {
            subActionQueryEditor.setText(clean, selectEnd: true, recordUndo: false)
        }
        lastFilteredSubActionQuery = clean

        let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            filteredSubActions = ctx.actions
        } else {
            let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            var scored: [(item: PaletteItem, score: Int, order: Int)] = []
            scored.reserveCapacity(ctx.actions.count)
            for (idx, item) in ctx.actions.enumerated() {
                var total = 0
                var matchedAll = true
                for token in tokens {
                    let tScore = Self.fuzzyScore(query: token, target: item.title).map { $0 * 3 + 120 }
                    let sScore = Self.fuzzyScore(query: token, target: item.subtitle).map { $0 * 2 + 40 }
                    let cScore = Self.fuzzyScore(query: token, target: item.category).map { $0 * 2 + 20 }
                    if let best = [tScore, sScore, cScore].compactMap({ $0 }).max() {
                        total += best
                    } else {
                        matchedAll = false
                        break
                    }
                }
                guard matchedAll else { continue }
                if let direct = Self.fuzzyScore(query: trimmed, target: item.title) {
                    total += direct * 2 + 160
                }
                scored.append((item, total, idx))
            }
            scored.sort { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.order < rhs.order
            }
            filteredSubActions = scored.map(\.item)
        }

        if filteredSubActions.isEmpty {
            subActionSelectedIndex = 0
        } else if changed {
            subActionSelectedIndex = 0
        } else if let prevId = prevSelectedId,
                  let preservedIdx = filteredSubActions.firstIndex(where: { $0.id == prevId }) {
            subActionSelectedIndex = preservedIdx
        } else {
            subActionSelectedIndex = max(0, min(subActionSelectedIndex, filteredSubActions.count - 1))
        }
    }

    private func buildSecondaryActions(for parent: PaletteItem) -> [PaletteItem] {
        switch parent.action {
        case .selectSession(let sid):
            return [
                PaletteItem(
                    id: "sub:session:\(sid):open",
                    title: "Open thread",
                    subtitle: "Switch active workspace to \(parent.title)",
                    category: "Action",
                    shortcut: nil,
                    action: .selectSession(sid)
                ),
                PaletteItem(
                    id: "sub:session:\(sid):codex-review",
                    title: "Ask Codex blind review",
                    subtitle: "Launch read-only second opinion on this thread",
                    category: "Action",
                    shortcut: nil,
                    action: .requestSessionBlindReview(sessionId: sid, backend: "codex")
                ),
                PaletteItem(
                    id: "sub:session:\(sid):diffs",
                    title: "Peek Changes / Diffs",
                    subtitle: "Open uncommitted git diffs for this thread",
                    category: "Action",
                    shortcut: nil,
                    action: .openSessionDiffs(sid)
                ),
                PaletteItem(
                    id: "sub:session:\(sid):constellation",
                    title: "Open Constellation",
                    subtitle: "Inspect live agent orbs and handoff stream",
                    category: "Action",
                    shortcut: nil,
                    action: .openSessionConstellation(sid)
                ),
                PaletteItem(
                    id: "sub:session:\(sid):archive",
                    title: "Archive session",
                    subtitle: "Archive and hide this thread from the sidebar",
                    category: "Action",
                    shortcut: nil,
                    action: .archiveSession(sid)
                ),
            ]

        case .selectArtifact(let aid):
            return [
                PaletteItem(
                    id: "sub:artifact:\(aid):peek",
                    title: "Peek on stage",
                    subtitle: "Open \(parent.title) beside chat",
                    category: "Action",
                    shortcut: nil,
                    action: .selectArtifact(aid)
                ),
                PaletteItem(
                    id: "sub:artifact:\(aid):fullscreen",
                    title: "Open in Fullscreen",
                    subtitle: "Expand \(parent.title) into Fullscreen Sky",
                    category: "Action",
                    shortcut: nil,
                    action: .openArtifactFullscreen(aid)
                ),
            ]

        case .captureAppWindow(let wid):
            return [
                PaletteItem(
                    id: "sub:app:\(wid):embed",
                    title: "Embed in Space",
                    subtitle: "Stream \(parent.title) live inside Superspace",
                    category: "Action",
                    shortcut: nil,
                    action: .captureAppWindow(wid)
                ),
                PaletteItem(
                    id: "sub:app:\(wid):focus",
                    title: "Focus app",
                    subtitle: "Bring \(parent.title) to the foreground on macOS",
                    category: "Action",
                    shortcut: nil,
                    action: .focusAppWindow(wid)
                ),
            ]

        case .toggleSlot(.appWindow), .toggleAppWindowSlot:
            return [
                PaletteItem(
                    id: "sub:app-slot:embed",
                    title: "Embed in Space",
                    subtitle: "Open the live macOS App Window surface in Space",
                    category: "Action",
                    shortcut: nil,
                    action: .toggleAppWindowSlot
                ),
                PaletteItem(
                    id: "sub:app-slot:focus",
                    title: "Focus app",
                    subtitle: "Bring the captured macOS app to the foreground",
                    category: "Action",
                    shortcut: nil,
                    action: .focusAppWindow(lastCapturedAppWindowID)
                ),
            ]

        case .openWorkItem(let wid):
            let workItem = workItemsById[wid]
            let isTerminal = workItem.map { WorkspaceState.isTerminalWorkItem($0) } ?? false
            let isSnoozed = workItem?.snoozedUntil != nil
            let rev = workItem?.revision ?? 0
            let hasProof = workItem.flatMap { WorkspaceController.primaryProofRef(for: $0) } != nil
            let canStartGoalInWorktree: Bool = {
                guard let w = workItem, w.archivedAt == nil, !isTerminal, !w.isMilestone else { return false }
                let hasUnmetDeps = !(w.blockingDependencies ?? []).isEmpty
                if hasUnmetDeps { return false }
                let gs = w.goalStatus?.lowercased() ?? ""
                let hasActiveGoal = (w.goalId?.isEmpty == false) && (gs == "active" || gs == "verifying" || gs == "paused" || gs == "needs_human")
                let hasClaimedDelegate = (w.delegateThread?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    || (w.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                return !hasActiveGoal && !hasClaimedDelegate
            }()

            var actions: [PaletteItem] = [
                PaletteItem(
                    id: "sub:work:\(wid):open",
                    title: "Open Detail",
                    subtitle: "Inspect proofs, blockers, and execution history for \(parent.title)",
                    category: "Action",
                    shortcut: "↵",
                    action: .openWorkItem(wid)
                )
            ]
            if hasProof {
                actions.append(PaletteItem(
                    id: "sub:work:\(wid):peek-proof",
                    title: "Peek Proof",
                    subtitle: "Open primary diff, artifact, or preview beside Work",
                    category: "Action",
                    shortcut: "Space",
                    action: .peekWorkItemProof(wid)
                ))
            }
            if canStartGoalInWorktree {
                actions.append(PaletteItem(
                    id: "sub:work:\(wid):start-goal",
                    title: "Start Goal in Worktree",
                    subtitle: "Launch an autonomous Goal in an isolated git worktree",
                    category: "Action",
                    shortcut: nil,
                    action: .startWorkItemGoalInWorktree(wid)
                ))
            }
            actions.append(PaletteItem(
                id: "sub:work:\(wid):toggle-done",
                title: isTerminal ? "Reopen" : "Mark Done",
                subtitle: isTerminal ? "Move work item back to active" : "Complete work item with 1-click Undo",
                category: "Action",
                shortcut: nil,
                action: .toggleWorkItemDone(workId: wid, markDone: !isTerminal, expectedRevision: rev)
            ))
            if !isTerminal || isSnoozed {
                actions.append(PaletteItem(
                    id: "sub:work:\(wid):toggle-snooze",
                    title: isSnoozed ? "Unsnooze" : "Snooze",
                    subtitle: isSnoozed ? "Bring work item back immediately" : "Snooze work item for 15 minutes",
                    category: "Action",
                    shortcut: "H",
                    action: .toggleWorkItemSnooze(workId: wid, snooze: !isSnoozed, expectedRevision: rev)
                ))
            }
            actions.append(PaletteItem(
                id: "sub:work:\(wid):archive",
                title: "Archive",
                subtitle: "Hide work item without deleting history",
                category: "Action",
                shortcut: nil,
                action: .archiveWorkItemFromPalette(workId: wid, expectedRevision: rev)
            ))
            return actions

        default:
            return []
        }
    }

    // MARK: - Query & Selection

    /// Re-filters root palette results from `queryEditor.text` without disturbing caret/selection.
    public func refreshQueryResults(state: WorkspaceState) {
        updateQuery(queryEditor.text, state: state)
    }

    /// Rebuilds the live candidate list from `WorkspaceState` and ranks matches using
    /// prefix- and word-boundary-boosted fuzzy subsequence scoring, capped to the top 10 results.
    public func updateQuery(_ q: String, state: WorkspaceState) {
        lastCapturedAppWindowID = state.capturedAppWindow?.windowID ?? state.selectedAppWindowID ?? 0
        let clean = TextEditorState.sanitizeSingleLine(q)
        let queryChanged = (clean != lastFilteredQuery)
        let previousSelectedId = (selectedIndex >= 0 && selectedIndex < results.count) ? results[selectedIndex].id : nil
        if clean != queryEditor.text {
            queryEditor.setText(clean, selectEnd: true, recordUndo: false)
        }
        lastFilteredQuery = clean

        let candidates = isFileMode ? buildFileCandidates(state: state) : buildCandidates(state: state)
        let trimmed = clean.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            if isFileMode {
                results = Array(candidates.prefix(Self.maxResults).map(\.item))
            } else {
                let sorted = candidates.sorted { lhs, rhs in
                    if lhs.basePriority != rhs.basePriority {
                        return lhs.basePriority > rhs.basePriority
                    }
                    return lhs.item.title.localizedCaseInsensitiveCompare(rhs.item.title) == .orderedAscending
                }
                results = Array(sorted.prefix(Self.maxResults).map(\.item))
            }
        } else {
            let tokens = trimmed
                .split(whereSeparator: { $0.isWhitespace })
                .map { String($0) }

            var scored: [(item: PaletteItem, score: Int, priority: Int)] = []
            scored.reserveCapacity(candidates.count)

            for cand in candidates {
                if let totalScore = scoreCandidate(cand, fullQuery: trimmed, tokens: tokens) {
                    scored.append((cand.item, totalScore, cand.basePriority))
                }
            }

            scored.sort { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score > rhs.score
                }
                if lhs.priority != rhs.priority {
                    return lhs.priority > rhs.priority
                }
                return lhs.item.title.localizedCaseInsensitiveCompare(rhs.item.title) == .orderedAscending
            }

            results = Array(scored.prefix(Self.maxResults).map(\.item))
        }

        if results.isEmpty {
            selectedIndex = 0
        } else if queryChanged {
            selectedIndex = 0
        } else if let prevId = previousSelectedId,
                  let preservedIdx = results.firstIndex(where: { $0.id == prevId }) {
            selectedIndex = preservedIdx
        } else {
            selectedIndex = max(0, min(selectedIndex, results.count - 1))
        }
    }

    /// Moves selection by `delta`, wrapping cleanly around the active stage (`filteredSubActions` or `results`).
    public func moveSelection(delta: Int) {
        if isInActionPanel {
            guard !filteredSubActions.isEmpty else {
                subActionSelectedIndex = 0
                return
            }
            let count = filteredSubActions.count
            subActionSelectedIndex = ((subActionSelectedIndex + delta) % count + count) % count
            return
        }
        guard !results.isEmpty else {
            selectedIndex = 0
            return
        }
        let count = results.count
        selectedIndex = ((selectedIndex + delta) % count + count) % count
    }

    public func selectedItem() -> PaletteItem? {
        if isInActionPanel {
            guard subActionSelectedIndex >= 0 && subActionSelectedIndex < filteredSubActions.count else { return nil }
            return filteredSubActions[subActionSelectedIndex]
        }
        guard selectedIndex >= 0 && selectedIndex < results.count else { return nil }
        return results[selectedIndex]
    }

    // MARK: - Candidate Registry

    private func buildFileCandidates(state: WorkspaceState) -> [Candidate] {
        var list: [Candidate] = []
        list.reserveCapacity(state.sessionFiles.count)
        for (idx, rawPath) in state.sessionFiles.enumerated() {
            guard !rawPath.isEmpty,
                  !rawPath.contains("\n"),
                  !rawPath.contains("\r"),
                  !rawPath.contains("\0") else { continue }
            let path = rawPath
            let nsPath = path as NSString
            let leaf = nsPath.lastPathComponent
            let dir = nsPath.deletingLastPathComponent
            let subtitle = dir.isEmpty ? "Workspace root" : dir
            let item = PaletteItem(
                id: "file:\(path)",
                title: leaf.isEmpty ? path : leaf,
                subtitle: subtitle,
                category: "File",
                shortcut: nil,
                action: .openWorkspaceFile(path)
            )
            // Preserve server ranking order when query is empty, while letting fuzzy matcher score path + leaf.
            list.append(Candidate(
                item: item,
                keywords: "\(path) \(leaf)",
                basePriority: max(1, 10_000 - idx)
            ))
        }
        return list
    }

    private func buildCandidates(state: WorkspaceState) -> [Candidate] {
        var list: [Candidate] = []
        workItemsById.removeAll(keepingCapacity: true)
        list.reserveCapacity(
            state.sessions.count +
            CompanionSlotKind.allCases.count +
            state.availableAppWindows.count +
            state.spaceArtifacts.count +
            state.previewStatus.ports.count +
            20
        )

        // 1B. Canonical Work Ledger Items (`Flow: Work`, with Stage-2 Action Panel support)
        if let snap = state.effectiveFlowSnapshot {
            let layout = state.buildWorkProjectionLayout(in: snap)
            var orderedWork: [FlowWorkItemModel] = []
            var seenWorkIds = Set<String>()
            func appendWorkAndSubs(_ item: FlowWorkItemModel) {
                if seenWorkIds.insert(item.id).inserted {
                    orderedWork.append(item)
                }
                for sub in item.subItems where seenWorkIds.insert(sub.id).inserted {
                    if state.workShowDone || !WorkspaceState.isTerminalWorkItem(sub) {
                        orderedWork.append(sub)
                    }
                }
            }
            for group in layout.groups {
                for item in group.items {
                    appendWorkAndSubs(item)
                }
            }
            for item in layout.runningItems {
                appendWorkAndSubs(item)
            }
            if state.workShowDone {
                for item in layout.doneItems {
                    appendWorkAndSubs(item)
                }
            }

            for (idx, w) in orderedWork.enumerated() {
                workItemsById[w.id] = w
                let statusLabel = WorkDetailView.statusLabel(for: w)
                let proj = w.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
                let shortId = String(w.id.prefix(8))
                var subParts: [String] = [statusLabel]
                if !proj.isEmpty { subParts.append(proj) }
                if w.snoozedUntil != nil { subParts.append("Snoozed") }

                let ds = w.derivedState.lowercased()
                let st = w.status.lowercased()
                let basePriority: Int = {
                    if w.needsYouCount > 0 || ds == "needs_you" { return 93 - min(idx, 6) }
                    if ds == "blocked" || st == "blocked" { return 90 - min(idx, 6) }
                    if ds == "review" || w.hasUnlandedWorktree == true || (w.verified == true && !w.working && !WorkspaceState.isTerminalWorkItem(w)) {
                        return 88 - min(idx, 8)
                    }
                    if ds == "active" || (st == "active" && !w.working) { return 78 - min(idx, 10) }
                    if ds == "pending" || st == "pending" { return 72 - min(idx, 10) }
                    if WorkspaceState.isBackgroundRunningWorkItem(w) { return 68 - min(idx, 10) }
                    return 54 - min(idx, 10)
                }()

                let item = PaletteItem(
                    id: "work:\(w.id)",
                    title: w.title.isEmpty ? "Untitled work" : w.title,
                    subtitle: subParts.joined(separator: " · "),
                    category: "Work",
                    shortcut: nil,
                    action: .openWorkItem(w.id)
                )
                let keywords = "\(w.id) \(shortId) \(proj) \(w.status) \(w.derivedState) \(statusLabel) work task item"
                list.append(Candidate(item: item, keywords: keywords, basePriority: basePriority))
            }
        }

        // 1. Live Sessions
        for (idx, session) in state.sessions.enumerated() {
            let isActive = (session.id == state.activeSessionId)
            var parts: [String] = [session.backendBadge, session.projectName]
            if isActive {
                parts.append("Active")
            } else if session.pendingCount > 0 {
                parts.append("\(session.pendingCount) pending")
            } else if session.status == "working" {
                parts.append("Working")
            } else if session.status == "waiting" {
                parts.append("Waiting")
            }
            let item = PaletteItem(
                id: "session:\(session.id)",
                title: session.title.isEmpty ? "Untitled Session" : session.title,
                subtitle: parts.joined(separator: " · "),
                category: "Session",
                shortcut: nil,
                action: .selectSession(session.id)
            )
            // Boost active / working / recent sessions when query is empty
            let recencyBonus = max(0, 20 - idx * 3)
            let stateBonus = session.pendingCount > 0 ? 15 : (session.status == "working" ? 10 : (isActive ? 8 : 0))
            let keywords = "\(session.backend) \(session.backendBadge) \(session.projectName) \(session.status) \(session.cwd)"
            list.append(Candidate(item: item, keywords: keywords, basePriority: 80 + recencyBonus + stateBonus))
        }

        // 2. Companion Canvas Surfaces (`CompanionSlotKind`)
        for (idx, slot) in CompanionSlotKind.allCases.enumerated() {
            let isVisible = state.companionSlots.contains(slot)
            let title = (slot == .appWindow)
                ? "App Window · Bring live macOS app into Space"
                : "Toggle \(slot.label)"
            let subtitle: String
            if slot == .appWindow {
                subtitle = isVisible
                    ? "Visible on canvas · toggle off"
                    : "Stream a live macOS window inside your Space"
            } else {
                subtitle = isVisible
                    ? "Visible on canvas · toggle off"
                    : "Open \(slot.label.lowercased()) surface beside chat"
            }
            let action: PaletteAction = (slot == .appWindow) ? .toggleAppWindowSlot : .toggleSlot(slot)
            let item = PaletteItem(
                id: "surface:\(slot.rawValue)",
                title: title,
                subtitle: subtitle,
                category: "Surface",
                shortcut: nil,
                action: action
            )
            list.append(Candidate(
                item: item,
                keywords: keywordsForSlot(slot),
                basePriority: 70 - idx
            ))
        }

        // 2B. Live macOS App Windows (`ScreenCaptureKit`)
        for (idx, win) in state.availableAppWindows.enumerated() {
            let isCaptured = (state.capturedAppWindow?.windowID == win.windowID || state.selectedAppWindowID == win.windowID)
            let item = PaletteItem(
                id: "appWindow:\(win.windowID)",
                title: win.appName,
                subtitle: win.windowTitle,
                category: "App",
                shortcut: nil,
                action: .captureAppWindow(win.windowID)
            )
            let keywords = "\(win.appName) \(win.windowTitle) \(win.bundleID) app window macos live"
            list.append(Candidate(
                item: item,
                keywords: keywords,
                basePriority: (isCaptured ? 76 : 64) - min(idx, 12)
            ))
        }

        // 3. Space Artifacts
        for (idx, artifact) in state.spaceArtifacts.enumerated() {
            let isSelected = (artifact.id == state.selectedArtifactId)
            let kindLabel = artifact.kind.prefix(1).uppercased() + artifact.kind.dropFirst()
            let subtitle = isSelected ? "\(kindLabel) · Active" : kindLabel
            let item = PaletteItem(
                id: "artifact:\(artifact.id)",
                title: artifact.title.isEmpty ? "Artifact" : artifact.title,
                subtitle: subtitle,
                category: "Artifact",
                shortcut: nil,
                action: .selectArtifact(artifact.id)
            )
            list.append(Candidate(
                item: item,
                keywords: "\(artifact.kind) artifact space",
                basePriority: 52 - min(idx, 12)
            ))
        }

        // 4. Detected Preview Ports
        for (idx, detected) in state.previewStatus.ports.enumerated() {
            let isActive = (state.previewStatus.activePort == detected.port)
            var parts: [String] = [detected.command]
            if let title = detected.sessionTitle, !title.isEmpty {
                parts.append(title)
            }
            if isActive {
                parts.append("Active")
            }
            let item = PaletteItem(
                id: "preview:\(detected.port)",
                title: "Preview localhost:\(detected.port)",
                subtitle: parts.joined(separator: " · "),
                category: "Preview",
                shortcut: nil,
                action: .activatePreviewPort(detected.port)
            )
            let keywords = "\(detected.port) \(detected.command) \(detected.sessionTitle ?? "") port dev server web"
            list.append(Candidate(
                item: item,
                keywords: keywords,
                basePriority: (isActive ? 74 : 62) - min(idx, 10)
            ))
        }

        // 5. Cross-Model Orchestration Commands (when an active non-review session exists)
        var orchCommands: [(id: String, title: String, subtitle: String, shortcut: String?, action: PaletteAction, keywords: String, priority: Int)] = []
        if let active = state.activeSession, (active.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false) {
            let councilItem = PaletteItem(
                id: "cmd:council:\(active.id)",
                title: "Launch cross-model council",
                subtitle: "Spawn blind auditors across other signed-in model families",
                category: "Agents",
                shortcut: nil,
                action: .launchCouncil(sessionId: active.id)
            )
            list.append(Candidate(
                item: councilItem,
                keywords: "council blind audit second opinion cross model review",
                basePriority: 84
            ))
            let allBackends: [(id: String, label: String)] = [
                ("claude", "Claude"),
                ("codex", "Codex"),
                ("antigravity", "Gemini"),
            ]
            let otherBackends = allBackends.filter { b in
                guard b.id != active.backend else { return false }
                if let opt = state.startOptions.backends.first(where: { $0.id == b.id }) {
                    return opt.ready
                }
                return true
            }
            for (idx, b) in otherBackends.enumerated() {
                orchCommands.append((
                    "cmd:review:\(b.id)",
                    "Request Blind Second Opinion · \(b.label)",
                    "Launch read-only blind audit with \(b.label)",
                    nil,
                    .requestBlindReview(backend: b.id),
                    "review second opinion audit blind cross-model verify \(b.id) \(b.label)",
                    82 - idx
                ))
                orchCommands.append((
                    "cmd:handoff:\(b.id)",
                    "Cross-Model Handoff · \(b.label)",
                    "Continue this thread seamlessly on \(b.label)",
                    nil,
                    .requestCrossModelHandoff(backend: b.id),
                    "handoff transfer switch continue cross-model \(b.id) \(b.label)",
                    79 - idx
                ))
            }
            if active.backend == "claude" {
                orchCommands.append((
                    "cmd:fork-session",
                    "Fork Session",
                    "Create a branched copy of “\(active.title)”",
                    nil,
                    .forkActiveSession,
                    "fork branch copy duplicate session",
                    77
                ))
            }
        }
        if let selArt = state.selectedArtifact,
           (selArt.kind == "visual" || selArt.kind == "document" || selArt.kind == "surface"),
           let prevRev = selArt.previousRevision, prevRev >= 1 {
            orchCommands.append((
                "cmd:undo-artifact:\(selArt.id):\(prevRev):\(selArt.revision)",
                "Undo Artifact Change",
                "Restore “\(selArt.title)” to revision \(prevRev)",
                nil,
                .undoArtifactChange(artifactId: selArt.id, targetRevision: prevRev, expectedRevision: selArt.revision),
                "undo revert restore artifact revision history previous",
                80
            ))
        }

        // 5B. Settings Deep Links (`Settings · <Category>`)
        let settingsDeepLinks: [(category: SettingsCategory, subtitle: String, keywords: String, priority: Int)] = [
            (.general, "Space presentation mode, gestures, and active session policy", "settings general space window presentation mode gesture session permission", 74),
            (.appearance, "Dark Obsidian / Light Opal theme, contrast, backdrop atmosphere, and palettes", "settings appearance theme contrast dark light obsidian opal backdrop aurora void palette", 73),
            (.companion, "Living Glass Orb eyes, vessel finish, expressivity, and idle style", "settings companion orb eyes vessel bronze mercury quartz expressivity idle style", 72),
            (.voice, "Hold-to-talk, wake phrase, auto-send, spoken replies, and persona", "settings voice ari jarvis alba marius wake phrase hold to talk dictation persona", 71),
            (.host, "Tailscale host pairing, connection status, and local-first privacy", "settings safety host tailscale pair connection privacy local", 70),
            (.advanced, "120Hz telemetry HUD, Chromium OSR lifecycle, and stress test", "settings advanced hud 120hz fps chromium osr stress test diagnostics", 69),
        ]
        for entry in settingsDeepLinks {
            let item = PaletteItem(
                id: "settings:\(entry.category.rawValue)",
                title: "Settings · \(entry.category.label)",
                subtitle: entry.subtitle,
                category: "Settings",
                shortcut: nil,
                action: .openSettingsCategory(entry.category)
            )
            list.append(Candidate(item: item, keywords: entry.keywords, basePriority: entry.priority))
        }

        // 6. Core Workspace Commands
        let commands: [(id: String, title: String, subtitle: String, shortcut: String?, action: PaletteAction, keywords: String, priority: Int)] = orchCommands + [
            (
                "cmd:new-session",
                "New Session",
                "Start a new agent session on localhost or Tailscale",
                "⌘N",
                .newSession,
                "create start agent claude codex gemini prompt",
                95
            ),
            (
                "cmd:flow-work",
                "Tasks · Milestones",
                "Jump straight to Tasks & Milestones",
                nil,
                .openFlowWork,
                "tasks milestones now flow work ledger items inbox overview queue",
                86
            ),
            (
                "cmd:flow-routines",
                "Tasks · Routines",
                "View and manage scheduled background routines",
                nil,
                .openFlowRoutines,
                "tasks routines schedule cron recurring background automation jobs",
                86
            ),
            (
                "cmd:new-routine",
                "New Routine",
                "Schedule a recurring background agent check",
                nil,
                .newRoutine,
                "new routine create schedule cron recurring background automation",
                85
            ),
            (
                "cmd:start-goal",
                "Start Goal…",
                "Launch an autonomous Goal with optional check command & blind reviewer",
                "⌘G",
                .openGoalLauncher,
                "goal autonomous verify check budget turns blind reviewer audit",
                94
            ),
            (
                "cmd:toggle-os-plane",
                state.presentationMode == .osPlane ? "Switch to Standard Window" : "Enter OS Space Mode",
                "Summonable full-bleed OS surface + Ambient Floating Sky over macOS",
                "⌥Space",
                .toggleOSPlane,
                "space plane overlay summon ambient sky macos fullscreen window",
                90
            ),
            (
                "cmd:toggle-fullscreen",
                state.isFullscreenTarget ? "Exit Fullscreen Sky" : "Toggle Fullscreen Sky",
                "Morph smoothly between split workspace and fullscreen Sky",
                "⌘↵",
                .toggleFullscreen,
                "fullscreen expand zoom sky stage focus",
                88
            ),
            (
                "cmd:open-search",
                "Find in Thread",
                "Search messages, tool calls, and code blocks",
                "⌘F",
                .openSearch,
                "find search filter grep thread chat",
                84
            ),
            (
                "cmd:refresh-diffs",
                "Refresh Git Changes",
                "Reload uncommitted git diffs for the active session",
                "⌘R",
                .refreshDiffs,
                "git diff changes reload status hunks",
                76
            ),
            (
                "cmd:retry-outbox",
                "Retry Failed Messages",
                "Retry any unsent outbox messages in the active session",
                "⌘R",
                .retryOutbox,
                "retry resend outbox failed message send queue",
                66
            ),
            (
                "cmd:cycle-permission",
                "Cycle Permission Mode",
                "Current mode: \(state.activePermissionMode)",
                "⇧⇥",
                .cyclePermissionMode,
                "permission approval mode plan default acceptEdits",
                73
            ),
            (
                "cmd:toggle-theme",
                state.lightModeTarget ? "Switch to Obsidian Dark" : "Switch to Nordic Daylight",
                "Animate workspace theme between obsidian dark and daylight",
                "⌘⇧L",
                .toggleTheme,
                "theme dark light appearance color mode",
                68
            ),
            (
                "cmd:interrupt-turn",
                "Interrupt Active Turn",
                state.livePhase == "working" ? "Stop the running agent turn immediately" : "Send interrupt signal to active session",
                "⎋",
                .interruptTurn,
                "stop cancel abort interrupt halt turn",
                state.livePhase == "working" ? 92 : 60
            ),
            (
                "cmd:prompt-pairing",
                "Pair Host",
                state.paired ? "Connected · enter a 6-digit code to re-pair" : "Enter 6-digit Tailscale host pairing code",
                nil,
                .promptPairing,
                "pair tailscale connect host key auth",
                state.needsPairing ? 96 : 58
            ),
            (
                "cmd:toggle-hud",
                state.showHud ? "Hide Performance HUD" : "Show Performance HUD",
                "Toggle 120Hz frame pacing and GPU telemetry overlay",
                "⌘⇧H",
                .toggleHud,
                "hud fps performance telemetry metal gpu debug",
                55
            ),
            (
                "cmd:stress-chat-200",
                "Load Chat Stress Test (200 Turns)",
                "Synthetic 200-turn thread · inline pills, 56-line code blocks, tools & images",
                nil,
                .loadChatStressTest,
                "stress test chat benchmark 200 turns scroll virtualizer inline",
                64
            ),
            (
                "cmd:open-settings",
                "Open Settings",
                "Configure host connection, theme, voice, and Chromium OSR",
                "⌘,",
                .openSettings,
                "settings preferences config host theme osr voice",
                82
            ),
            (
                "cmd:check-for-updates",
                "Check for Updates",
                "Check for signed Superspace macOS releases",
                nil,
                .checkForUpdates,
                "update updates upgrade version release sparkle self update",
                70
            ),
            (
                "cmd:toggle-desktop-ink",
                state.desktopInkDrawingActive ? "Cancel Liquid Ink" : "Draw Liquid Ink",
                state.desktopInkDrawingActive ? "Exit freehand screen ink drawing mode" : "Circle or point on screen to attach context to Ari",
                nil,
                .toggleDesktopInk,
                "liquid ink draw circle point annotate screen desktop ari",
                state.desktopInkDrawingActive ? 97 : 80
            ),
            (
                "cmd:grant-frontmost-app",
                "Grant Frontmost App to Ari",
                "Allow Ari to inspect and help in the active macOS app for 15m",
                nil,
                .grantFrontmostExternalApp,
                "grant desktop control allow ari help frontmost app macos 15m",
                79
            ),
            (
                "cmd:desktop-permissions",
                "Desktop Permissions",
                "Inspect Screen Recording, Accessibility, and Automation permissions",
                nil,
                .openDesktopPermissionsCoach,
                "desktop permissions coach accessibility screen recording automation",
                71
            ),
            (
                "cmd:toggle-desktop-pilot",
                state.desktopPilotActive ? "Exit Desktop Pilot" : "Start Desktop Pilot",
                state.desktopPilotActive ? "Stop hands-free Mac voice control" : "Dedicated Skydive-style voice Mac control (Apple Speech + FastCU 2B, zero Ari chat spam)",
                "⌥⌘P",
                .toggleDesktopPilotMode,
                "pilot skydive desktop control earlybird fastcu voice hands free mac",
                state.desktopPilotActive ? 99 : 91
            ),
            (
                "cmd:toggle-voice-mode",
                state.voiceModeActive ? "Exit Voice Mode" : "Start Voice Mode",
                state.voiceModeActive ? "Return to full workspace thread" : "Dedicated hands-free conversation with the Living Glass Orb",
                "⌥⌘V",
                .toggleVoiceMode,
                "voice mode live orb talk conversation chatgpt ari companion hands free",
                state.voiceModeActive ? 98 : 88
            ),
            (
                "cmd:toggle-voice",
                state.voiceRecording ? "Stop Voice Dictation" : "Start Voice Dictation",
                state.voiceRecording ? "Stop live microphone dictation" : "Dictate prompt directly into the Sky capsule",
                "⌘⇧V",
                .toggleVoice,
                "voice mic microphone dictate speech record audio",
                state.voiceRecording ? 94 : 78
            ),
            (
                "cmd:archive-session",
                "Archive Active Session",
                "Archive and hide the currently selected session",
                nil,
                .archiveActiveSession,
                "archive remove hide close session",
                48
            )
        ] + (state.desktopControlActive ? [
            (
                "cmd:stop-desktop-control",
                "Stop Desktop Control",
                state.formattedDesktopGrantBadge().map { "Revoke active desktop grant (\($0)) immediately" } ?? "Immediately revoke all active Embodied Desktop grants",
                nil,
                .triggerDesktopEmergencyStop,
                "stop revoke cancel emergency desktop control ari grant",
                99
            )
        ] : [])

        for cmd in commands {
            let item = PaletteItem(
                id: cmd.id,
                title: cmd.title,
                subtitle: cmd.subtitle,
                category: "Command",
                shortcut: cmd.shortcut,
                action: cmd.action
            )
            list.append(Candidate(item: item, keywords: cmd.keywords, basePriority: cmd.priority))
        }

        return list
    }

    private func keywordsForSlot(_ slot: CompanionSlotKind) -> String {
        switch slot {
        case .flow: return "tasks now milestones flow focus overview decisions triage queue inbox snooze streams"
        case .diffs: return "git diff changes review hunks patch"
        case .terminal: return "pty shell zsh bash console cli"
        case .surface: return "native surface artifact tier1 blocks"
        case .web: return "preview browser web chromium live iframe"
        case .shader: return "shader metal gpu vivid prism stress"
        case .settings: return "settings preferences appearance backdrop theme host approval"
        case .appWindow: return "app window macos screen capture live stream signal slack messages"
        case .orchestration: return "constellation agents orchestration swarm graph replay cohort goal audit"
        case .swiftui: return "swiftui preview simulator iphone ios macos xcode artifact live"
        case .fileViewer: return "file viewer code reader source workspace preview inspect"
        }
    }

    // MARK: - Fuzzy Subsequence Matcher

    private func scoreCandidate(_ cand: Candidate, fullQuery: String, tokens: [String]) -> Int? {
        var total = 0

        for token in tokens {
            let titleScore = Self.fuzzyScore(query: token, target: cand.item.title).map { $0 * 3 + 120 }
            let subtitleScore = Self.fuzzyScore(query: token, target: cand.item.subtitle).map { $0 * 2 + 40 }
            let categoryScore = Self.fuzzyScore(query: token, target: cand.item.category).map { $0 * 2 + 20 }
            let keywordScore = Self.fuzzyScore(query: token, target: cand.keywords)

            guard let best = [titleScore, subtitleScore, categoryScore, keywordScore].compactMap({ $0 }).max() else {
                return nil
            }
            total += best
        }

        // Extra boost when the entire query matches the title directly (strongest user signal).
        if let directTitle = Self.fuzzyScore(query: fullQuery, target: cand.item.title) {
            total += directTitle * 2 + 160
        }

        return total
    }

    /// Crisp fuzzy subsequence scorer boosting exact, prefix, contiguous, and word-boundary matches.
    /// Returns `nil` if `query` is not a case-insensitive subsequence of `target`.
    public static func fuzzyScore(query: String, target: String) -> Int? {
        let qChars = Array(query.lowercased())
        guard !qChars.isEmpty else { return 0 }

        let origChars = Array(target)
        let tChars = origChars.map { $0.lowercased().first ?? $0 }
        guard qChars.count <= tChars.count else { return nil }

        // Fast exact / prefix checks
        if qChars == tChars {
            return 600 + qChars.count * 20
        }

        var qi = 0
        var score = 0
        var consecutive = 0
        var prevMatchIndex = -1
        var firstMatchIndex = -1

        for ti in 0..<tChars.count {
            guard qi < qChars.count else { break }
            if tChars[ti] == qChars[qi] {
                if firstMatchIndex < 0 {
                    firstMatchIndex = ti
                }

                // Base character match
                score += 18

                // Consecutive streak bonus
                if prevMatchIndex >= 0 && ti == prevMatchIndex + 1 {
                    consecutive += 1
                    score += 22 + min(consecutive * 4, 24)
                } else {
                    consecutive = 0
                    if prevMatchIndex >= 0 {
                        let gap = ti - prevMatchIndex - 1
                        score -= min(gap * 2, 18)
                    }
                }

                // Word-boundary & camelCase transition boost
                if ti == 0 {
                    score += 42
                } else {
                    let prevOrig = origChars[ti - 1]
                    let currOrig = origChars[ti]
                    if isBoundarySeparator(prevOrig) {
                        score += 34
                    } else if prevOrig.isLowercase && currOrig.isUppercase {
                        score += 28
                    }
                }

                prevMatchIndex = ti
                qi += 1
            }
        }

        guard qi == qChars.count else { return nil }

        // Prefix match boost
        if firstMatchIndex == 0 && prevMatchIndex == qChars.count - 1 {
            score += 220
        } else if firstMatchIndex == 0 {
            score += 75
        }

        // Contiguous substring match boost (anywhere in target)
        if prevMatchIndex - firstMatchIndex + 1 == qChars.count {
            score += 90
        }

        // Prefer earlier matches and tighter titles on near-ties
        score -= min(firstMatchIndex * 2, 30)
        score -= min(tChars.count - qChars.count, 40)

        return score
    }

    private static func isBoundarySeparator(_ ch: Character) -> Bool {
        ch == " " || ch == "-" || ch == "_" || ch == "/" || ch == "." || ch == ":" || ch == "·"
    }
}
