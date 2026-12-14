import Foundation

// MARK: - Command Palette Action & Item Models

/// Semantic action executed when a user confirms an item in the Liquid Glass `⌘K` Command Palette.
public enum PaletteAction: Equatable {
    case selectSession(String)
    case selectArtifact(String)
    case toggleSlot(CompanionSlotKind)
    case newSession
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
    case toggleVoice
    case toggleVoiceMode
    case retryOutbox
    case loadChatStressTest
    case toggleOSPlane
    case toggleAppWindowSlot
    case captureAppWindow(UInt32)
    case requestBlindReview(backend: String)
    case requestCrossModelHandoff(backend: String)
    case forkActiveSession
    case undoArtifactChange(artifactId: String, targetRevision: Int, expectedRevision: Int)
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
    public var query: String = ""
    public var selectedIndex: Int = 0
    public var results: [PaletteItem] = []

    /// Maximum visible items returned by `updateQuery(_:state:)`.
    private static let maxResults = 10

    private struct Candidate {
        let item: PaletteItem
        let keywords: String
        let basePriority: Int
    }

    public init() {}

    // MARK: - Lifecycle

    public func open(state: WorkspaceState) {
        isOpen = true
        query = ""
        selectedIndex = 0
        updateQuery("", state: state)
    }

    public func close() {
        isOpen = false
        query = ""
        selectedIndex = 0
        results = []
    }

    public func toggle(state: WorkspaceState) {
        if isOpen {
            close()
        } else {
            open(state: state)
        }
    }

    // MARK: - Query & Selection

    /// Rebuilds the live candidate list from `WorkspaceState` and ranks matches using
    /// prefix- and word-boundary-boosted fuzzy subsequence scoring, capped to the top 10 results.
    public func updateQuery(_ q: String, state: WorkspaceState) {
        let queryChanged = (q != query)
        let previousSelectedId = selectedItem()?.id
        query = q

        let candidates = buildCandidates(state: state)
        let trimmed = q.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            let sorted = candidates.sorted { lhs, rhs in
                if lhs.basePriority != rhs.basePriority {
                    return lhs.basePriority > rhs.basePriority
                }
                return lhs.item.title.localizedCaseInsensitiveCompare(rhs.item.title) == .orderedAscending
            }
            results = Array(sorted.prefix(Self.maxResults).map(\.item))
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

    /// Moves `selectedIndex` by `delta`, wrapping cleanly around `results.count`.
    public func moveSelection(delta: Int) {
        guard !results.isEmpty else {
            selectedIndex = 0
            return
        }
        let count = results.count
        selectedIndex = ((selectedIndex + delta) % count + count) % count
    }

    public func selectedItem() -> PaletteItem? {
        guard selectedIndex >= 0 && selectedIndex < results.count else { return nil }
        return results[selectedIndex]
    }

    // MARK: - Candidate Registry

    private func buildCandidates(state: WorkspaceState) -> [Candidate] {
        var list: [Candidate] = []
        list.reserveCapacity(
            state.sessions.count +
            CompanionSlotKind.allCases.count +
            state.availableAppWindows.count +
            state.spaceArtifacts.count +
            state.previewStatus.ports.count +
            10
        )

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
        if let active = state.activeSession, (active.reviewOf?.isEmpty != false) {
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
                "⌘P",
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
        ]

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
        case .flow: return "flow focus overview decisions triage queue inbox snooze streams"
        case .diffs: return "git diff changes review hunks patch"
        case .terminal: return "pty shell zsh bash console cli"
        case .surface: return "native surface artifact tier1 blocks"
        case .web: return "preview browser web chromium live iframe"
        case .shader: return "shader metal gpu vivid prism stress"
        case .settings: return "settings preferences appearance backdrop theme host approval"
        case .appWindow: return "app window macos screen capture live stream signal slack messages"
        case .orchestration: return "constellation agents orchestration swarm graph replay cohort goal audit"
        case .swiftui: return "swiftui preview simulator iphone ios macos xcode artifact live"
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
