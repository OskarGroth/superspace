import Foundation

enum ArtifactSceneMode: Int, CaseIterable {
    case vivid = 0
    case white = 1
    case dark = 2
    case quad = 3
    case webOSR = 4
    case nativeSurface = 5

    var label: String {
        switch self {
        case .vivid: return "Vivid Prism"
        case .white: return "Stark White"
        case .dark: return "Obsidian Void"
        case .quad: return "Quad Stress"
        case .webOSR: return "Live Web · IOSurface"
        case .nativeSurface: return "Native Surface"
        }
    }

    var shortLabel: String {
        switch self {
        case .vivid: return "Vivid"
        case .white: return "White"
        case .dark: return "Dark"
        case .quad: return "Quad"
        case .webOSR: return "Web"
        case .nativeSurface: return "Surface"
        }
    }

    /// True if this mode continuously animates a procedural GPU shader every frame.
    var isContinuouslyAnimatedShader: Bool {
        switch self {
        case .vivid, .white, .dark, .quad: return true
        case .webOSR, .nativeSurface: return false
        }
    }
}

// MARK: - Multi-Slot Living Canvas

enum CompanionSlotKind: String, CaseIterable, Equatable {
    case diffs
    case terminal
    case surface
    case web
    case shader

    var label: String {
        switch self {
        case .diffs: return "Changes"
        case .terminal: return "Terminal"
        case .surface: return "Surface"
        case .web: return "Preview"
        case .shader: return "Shaders"
        }
    }

    var shortLabel: String {
        switch self {
        case .diffs: return "Changes"
        case .terminal: return "Terminal"
        case .surface: return "Surface"
        case .web: return "Preview"
        case .shader: return "Shaders"
        }
    }
}

// MARK: - Pending Approval / Question / Plan Models (Matches shared/types.ts PendingRequest)

struct PendingQuestionOption: Equatable {
    let label: String
    let description: String?
}

struct PendingQuestion: Equatable {
    let question: String
    let header: String?
    let multiSelect: Bool
    let options: [PendingQuestionOption]
}

struct PendingRequestModel: Identifiable, Equatable {
    let id: String
    let requestId: String
    let kind: String // "permission", "question", "plan"
    let toolName: String
    let title: String?
    let description: String?
    let blockedPath: String?
    let decisionReason: String?
    let defaultToNo: Bool
    let suppressAlwaysAllowRule: Bool
    let canCancelTurn: Bool
    let ended: Bool
    let revision: String?
    let plan: String?
    let sessionRule: String?
    let alwaysRule: String?
    let inputSummary: String
    let questions: [PendingQuestion]

    init(
        id: String? = nil,
        requestId: String,
        kind: String,
        toolName: String,
        title: String? = nil,
        description: String? = nil,
        blockedPath: String? = nil,
        decisionReason: String? = nil,
        defaultToNo: Bool = false,
        suppressAlwaysAllowRule: Bool = false,
        canCancelTurn: Bool = false,
        ended: Bool = false,
        revision: String? = nil,
        plan: String? = nil,
        sessionRule: String? = nil,
        alwaysRule: String? = nil,
        inputSummary: String = "",
        questions: [PendingQuestion] = []
    ) {
        self.id = id ?? requestId
        self.requestId = requestId
        self.kind = kind
        self.toolName = toolName
        self.title = title
        self.description = description
        self.blockedPath = blockedPath
        self.decisionReason = decisionReason
        self.defaultToNo = defaultToNo
        self.suppressAlwaysAllowRule = suppressAlwaysAllowRule
        self.canCancelTurn = canCancelTurn
        self.ended = ended
        self.revision = revision
        self.plan = plan
        self.sessionRule = sessionRule
        self.alwaysRule = alwaysRule
        self.inputSummary = inputSummary
        self.questions = questions
    }
}

// MARK: - Git Diff / Changes Models (Matches GET /api/sessions/:id/changes)

struct DiffHunkModel: Equatable {
    let oldStart: Int
    let oldLines: Int
    let newStart: Int
    let newLines: Int
    let lines: [String]
}

struct ChangedFileModel: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let oldPath: String?
    let status: String
    let hunks: [DiffHunkModel]
    let added: Int
    let removed: Int
    let binary: Bool
    let tier: String?
}

struct SessionChangesModel: Equatable {
    let git: Bool
    let branch: String?
    let files: [ChangedFileModel]
    let note: String?
}

// MARK: - Live Preview & Session Options Models

struct DetectedPortModel: Identifiable, Equatable {
    var id: Int { port }
    let port: Int
    let command: String
    let sessionTitle: String?
}

struct PreviewStatusModel: Equatable {
    let enabled: Bool
    let activePort: Int?
    let origin: String?
    let ports: [DetectedPortModel]
}

struct BackendOptionModel: Identifiable, Equatable {
    let id: String
    let ready: Bool
    let reason: String?
}

struct StartOptionsModel: Equatable {
    let folders: [String]
    let backends: [BackendOptionModel]
}

// MARK: - Tier-1 Native Surface Artifact Schema (Matches shared/types.ts)

struct NativeSurfaceMetric: Equatable {
    let label: String
    let value: String
    let delta: String?
    let tone: String
}

struct NativeSurfaceBar: Equatable {
    let label: String
    let value: Double
    let maxVal: Double
    let display: String
    let tone: String
}

struct NativeSurfaceStep: Equatable {
    let title: String
    let detail: String?
    let status: String // done, active, pending, blocked
}

struct NativeSurfaceKv: Equatable {
    let key: String
    let value: String
    let mono: Bool
}

struct NativeSurfaceCompareRow: Equatable {
    let label: String
    let cells: [String]
}

enum NativeSurfaceBlock: Equatable {
    case metrics(title: String?, items: [NativeSurfaceMetric])
    case bars(title: String?, items: [NativeSurfaceBar])
    case steps(title: String?, items: [NativeSurfaceStep])
    case kv(title: String?, items: [NativeSurfaceKv])
    case compare(title: String?, columns: [String], rows: [NativeSurfaceCompareRow])
    case callout(title: String?, body: String, tone: String)
    case code(title: String?, language: String, lines: [String])
    case actions(title: String?, items: [(label: String, action: String, tone: String)])

    static func == (lhs: NativeSurfaceBlock, rhs: NativeSurfaceBlock) -> Bool {
        switch (lhs, rhs) {
        case let (.metrics(t1, i1), .metrics(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.bars(t1, i1), .bars(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.steps(t1, i1), .steps(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.kv(t1, i1), .kv(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.compare(t1, c1, r1), .compare(t2, c2, r2)):
            return t1 == t2 && c1 == c2 && r1 == r2
        case let (.callout(t1, b1, n1), .callout(t2, b2, n2)):
            return t1 == t2 && b1 == b2 && n1 == n2
        case let (.code(t1, l1, s1), .code(t2, l2, s2)):
            return t1 == t2 && l1 == l2 && s1 == s2
        case let (.actions(t1, a1), .actions(t2, a2)):
            guard t1 == t2 && a1.count == a2.count else { return false }
            return zip(a1, a2).allSatisfy {
                $0.label == $1.label && $0.action == $1.action && $0.tone == $1.tone
            }
        default:
            return false
        }
    }
}

struct NativeSurfacePayload: Equatable {
    let subtitle: String?
    let blocks: [NativeSurfaceBlock]
}

struct SpaceArtifact: Identifiable, Equatable {
    let id: String
    let kind: String // "surface", "document", "visual", "preview", "decision", "diff"
    let title: String
    let content: String
    let sessionId: String?
    let updatedAt: Double
    let surfacePayload: NativeSurfacePayload?
}

struct SessionItem: Identifiable, Equatable {
    let id: String
    let title: String
    let projectName: String
    let cwd: String
    let backend: String      // "claude", "codex", "antigravity"
    let status: String       // "working", "waiting", "idle", "not-running"
    let attention: String?
    let outcome: String?
    let glance: String?
    let lastActivity: Double
    let pendingCount: Int

    init(
        id: String,
        title: String,
        projectName: String,
        cwd: String = "",
        backend: String,
        status: String,
        attention: String?,
        outcome: String?,
        glance: String?,
        lastActivity: Double,
        pendingCount: Int
    ) {
        self.id = id
        self.title = title
        self.projectName = projectName
        self.cwd = cwd
        self.backend = backend
        self.status = status
        self.attention = attention
        self.outcome = outcome
        self.glance = glance
        self.lastActivity = lastActivity
        self.pendingCount = pendingCount
    }

    var backendBadge: String {
        switch backend {
        case "codex": return "Codex"
        case "antigravity": return "Gemini"
        default: return "Claude"
        }
    }
}

struct ChatEntry: Identifiable, Equatable {
    let id: String
    let kind: String // "user", "assistant", "tool", "thinking", "notice"
    let text: String
    let toolName: String?
    let isError: Bool
}

struct SkyTurnCardModel: Equatable {
    let id: String
    let prompt: String
    let reply: String
    let tools: [String]
    let streaming: Bool
}

/// Hit-testable interactive UI regions emitted by the Metal layout pass each frame.
enum HitAction {
    case selectSession(String)
    case selectArtifact(String)
    case focusComposer
    case selectScene(ArtifactSceneMode)
    case toggleFullscreen
    case toggleTheme
    case toggleDeckFan
    case toggleSkyCards
    case promptPairing
    case artifactArea
    case sendPrompt

    // Multi-slot & interactive session actions
    case toggleSlot(CompanionSlotKind)
    case focusSlot(Int)
    case approveRequest(requestId: String, remember: String?, mode: String?, revision: String?, ended: Bool)
    case denyRequest(requestId: String, cancel: Bool, revision: String?, ended: Bool)
    case selectQuestionOption(requestId: String, question: String, option: String)
    case submitQuestionAnswers(requestId: String, revision: String?, ended: Bool)
    case selectDiffFile(String)
    case refreshDiffs
    case cyclePermissionMode
    case interruptTurn
    case promptNewSession
    case archiveActiveSession
    case activatePreviewPort(Int)
    case triggerSurfaceAction(action: String, label: String)
    case focusTerminal
    case copyText(String)
    case openURL(String)
    case executePaletteItem(PaletteAction)
}

struct HitRegion {
    let rectPt: CGRect // top-left origin in points
    let action: HitAction
}

/// Complete reactive state for the 120Hz native Metal workspace.
final class WorkspaceState: @unchecked Sendable {
    // Connection & data
    var hostURL: URL
    var connected: Bool = false
    var paired: Bool = false
    var statusLabel: String = "Connecting…"
    var needsPairing: Bool = false

    var sessions: [SessionItem] = []
    var activeSessionId: String? = nil
    var activeSessionCwd: String? = nil
    var currentStreamId: String? = nil
    var earlierCursor: String? = nil
    var loadingEarlier: Bool = false
    var entries: [ChatEntry] = []
    var livePartialText: String? = nil
    var livePhase: String = "idle"
    var livePendingCount: Int = 0
    var activeToolNames: [String] = []

    // Live Pending Requests, Permission Mode, Diffs, Terminal, Options & Previews
    var pendingRequests: [PendingRequestModel] = []
    var questionDraftAnswers: [String: [String: String]] = [:] // requestId -> [question: selectedLabel]
    var activePermissionMode: String = "default"
    var sessionChanges: SessionChangesModel? = nil
    var selectedDiffFilePath: String? = nil
    var diffScrollY: Double = 0
    var diffMaxScrollY: Double = 0
    var diffScrollSpring = Spring1D.apple(response: 0.22, dampingFraction: 0.96, initial: 0.0)
    var terminalScrollLines: Int = 0
    var terminalFocused: Bool = false
    var previewStatus: PreviewStatusModel = PreviewStatusModel(enabled: false, activePort: nil, origin: nil, ports: [])
    var startOptions: StartOptionsModel = StartOptionsModel(folders: [], backends: [])

    // Multi-Slot Living Canvas state (1 or 2 simultaneous companion slots beside Chat)
    var companionSlots: [CompanionSlotKind] = [.surface]
    var activeFullscreenSlotIndex: Int = 0
    var currentSlotRectsPt: [CGRect] = []

    // Real Space artifacts fetched from GET /api/spaces?space=main (+ inline superspace-ui visuals)
    var spaceArtifacts: [SpaceArtifact] = []
    var selectedArtifactId: String? = nil
    var inlineVisualHTML: (title: String, html: String)? = nil

    // Composer text input state (synced with native multi-line AppKit NSTextView overlay)
    var composerText: String = ""
    var markedText: String = ""
    var composerFocused: Bool = false
    var composerHeightPt: CGFloat = 44
    var composerStatusNote: String? = nil
    var composerStatusExpiry: Double = 0
    var currentCapsuleRectPt: CGRect = .zero
    var currentComposerInputRectPt: CGRect = .zero

    // Visual & interaction state
    var sceneMode: ArtifactSceneMode = .nativeSurface
    var lightModeTarget: Bool = false
    var skyCardsVisible: Bool = true
    var skyDeckFanned: Bool = false
    var showHud: Bool = false

    // Scroll offsets (in points, 0 = pinned to bottom of thread)
    var threadScrollY: Double = 0
    var threadMaxScrollY: Double = 0
    var artifactScrollY: Double = 0
    var artifactMaxScrollY: Double = 0

    // === 120Hz Velocity-Preserving Spring Bank ===
    /// 0.0 = Split Workspace, 1.0 = Full-Bleed Artifact + Sky Overlay
    var expansionSpring = Spring1D.apple(response: 0.38, dampingFraction: 0.84, initial: 0.0)
    /// 0.0 = Dark Obsidian, 1.0 = Light Nordic Daylight
    var themeSpring = Spring1D.apple(response: 0.45, dampingFraction: 0.94, initial: 0.0)
    /// 0.0 = Sky deck tucked (peeking back card), 1.0 = Fanned open
    var deckFanSpring = Spring1D.apple(response: 0.34, dampingFraction: 0.80, initial: 0.0)
    /// 0.0 = Sky cards collapsed to capsule, 1.0 = Cards expanded
    var skyCardsSpring = Spring1D.apple(response: 0.32, dampingFraction: 0.84, initial: 1.0)
    /// Smoothly tracks chat thread scroll velocity / momentum
    var scrollSpring = Spring1D.apple(response: 0.22, dampingFraction: 0.96, initial: 0.0)
    /// Smoothly tracks native artifact scroll momentum
    var artifactScrollSpring = Spring1D.apple(response: 0.22, dampingFraction: 0.96, initial: 0.0)

    // Latest hit regions rebuilt during layout
    var hitRegions: [HitRegion] = []
    var currentArtifactRectPt: CGRect = .zero

    // Monotonic clock & idle-suspension hooks
    var elapsedTime: Double = 0
    var lastActivityWallTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    var isDisplaySuspended: Bool = false
    var idleSuspensionCount: Int = 0
    var onNeedsDisplay: (() -> Void)?
    var onWebContentChanged: (() -> Void)?

    // Chromium OSR status
    var osrAvailable: Bool = false
    var osrFramesReceived: UInt64 = 0
    var osrStatusNote: String = ""

    // Frame telemetry (for live HUD & benchmark report)
    var lastFrameIntervalMs: Double = 8.33
    var lastPresentedIntervalMs: Double = 8.33
    var lastGpuTimeMs: Double = 1.0
    var recentFrameIntervalsMs: [Double] = []
    var recentPresentedIntervalsMs: [Double] = []
    var recentGpuTimesMs: [Double] = []

    init(hostURL: URL) {
        self.hostURL = hostURL
        self.recentFrameIntervalsMs.reserveCapacity(1024)
        self.recentPresentedIntervalsMs.reserveCapacity(1024)
        self.recentGpuTimesMs.reserveCapacity(1024)
    }

    func markDirty() {
        lastActivityWallTime = CFAbsoluteTimeGetCurrent()
        onNeedsDisplay?()
    }

    var hasWebSlotOpen: Bool {
        companionSlots.contains(.web)
    }

    func toggleCompanionSlot(_ kind: CompanionSlotKind) {
        let hadWeb = hasWebSlotOpen
        if let idx = companionSlots.firstIndex(of: kind) {
            if companionSlots.count > 1 {
                companionSlots.remove(at: idx)
            }
        } else if companionSlots.count < 2 {
            companionSlots.append(kind)
        } else {
            companionSlots[1] = kind
        }
        activeFullscreenSlotIndex = max(0, min(activeFullscreenSlotIndex, max(0, companionSlots.count - 1)))

        if kind == .web && hasWebSlotOpen {
            sceneMode = .webOSR
        } else if kind == .shader && companionSlots.contains(.shader) && !sceneMode.isContinuouslyAnimatedShader {
            sceneMode = .vivid
        } else if kind == .surface && companionSlots.contains(.surface) && !hasWebSlotOpen && !companionSlots.contains(.shader) {
            sceneMode = .nativeSurface
        }

        if hadWeb != hasWebSlotOpen || (kind == .web && hasWebSlotOpen) {
            onWebContentChanged?()
        }
        markDirty()
    }

    func setPrimarySlot(_ kind: CompanionSlotKind) {
        let hadWeb = hasWebSlotOpen
        companionSlots = [kind]
        activeFullscreenSlotIndex = 0
        switch kind {
        case .web:
            sceneMode = .webOSR
        case .surface:
            sceneMode = .nativeSurface
        case .shader:
            if !sceneMode.isContinuouslyAnimatedShader {
                sceneMode = .vivid
            }
        case .diffs, .terminal:
            if sceneMode.isContinuouslyAnimatedShader {
                sceneMode = .nativeSurface
            }
        }
        if hadWeb != hasWebSlotOpen || kind == .web {
            onWebContentChanged?()
        }
        markDirty()
    }

    func selectQuestionOption(requestId: String, question: String, option: String) {
        var draft = questionDraftAnswers[requestId] ?? [:]
        let isMulti = pendingRequests
            .first(where: { $0.requestId == requestId })?
            .questions
            .first(where: { $0.question == question })?
            .multiSelect ?? false
        if isMulti {
            var current = (draft[question] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if let existingIdx = current.firstIndex(of: option) {
                current.remove(at: existingIdx)
            } else {
                current.append(option)
            }
            draft[question] = current.joined(separator: ", ")
        } else {
            draft[question] = option
        }
        questionDraftAnswers[requestId] = draft
        markDirty()
    }

    var allSpringsSettled: Bool {
        expansionSpring.isSettled &&
        themeSpring.isSettled &&
        deckFanSpring.isSettled &&
        skyCardsSpring.isSettled &&
        scrollSpring.isSettled &&
        artifactScrollSpring.isSettled &&
        diffScrollSpring.isSettled
    }

    /// Returns true if the compositor can safely enter true 0Hz idle suspension right now.
    var canSuspendTo0Hz: Bool {
        if !allSpringsSettled { return false }
        if livePhase == "working" { return false }
        if composerStatusNote != nil && elapsedTime < composerStatusExpiry {
            return false
        }
        // Keep animating only when a continuous GPU shader slot is actually visible
        if companionSlots.contains(.shader) && sceneMode.isContinuouslyAnimatedShader {
            return false
        }
        // Require a brief calm settle window after last user input (1.2s)
        let sinceActivity = CFAbsoluteTimeGetCurrent() - lastActivityWallTime
        return sinceActivity >= 1.2
    }

    var activeSession: SessionItem? {
        if let id = activeSessionId, let found = sessions.first(where: { $0.id == id }) {
            return found
        }
        return sessions.first
    }

    var selectedArtifact: SpaceArtifact? {
        if let id = selectedArtifactId, let found = spaceArtifacts.first(where: { $0.id == id }) {
            return found
        }
        return spaceArtifacts.first(where: { $0.kind == "surface" || $0.kind == "document" }) ?? spaceArtifacts.first
    }

    var isFullscreenTarget: Bool {
        expansionSpring.target > 0.5
    }

    func toggleFullscreen() {
        let next = expansionSpring.target < 0.5 ? 1.0 : 0.0
        expansionSpring.animate(to: next)
        if next > 0.5 {
            skyCardsVisible = true
            skyCardsSpring.animate(to: 1.0)
        } else {
            skyDeckFanned = false
            deckFanSpring.animate(to: 0.0)
        }
        markDirty()
    }

    func setFullscreen(_ full: Bool, immediate: Bool = false) {
        let target = full ? 1.0 : 0.0
        if immediate {
            expansionSpring.snap(to: target)
        } else {
            expansionSpring.animate(to: target)
        }
        if !full {
            skyDeckFanned = false
            if immediate { deckFanSpring.snap(to: 0.0) } else { deckFanSpring.animate(to: 0.0) }
        }
        markDirty()
    }

    func toggleTheme() {
        lightModeTarget.toggle()
        themeSpring.animate(to: lightModeTarget ? 1.0 : 0.0)
        markDirty()
    }

    func setLightMode(_ light: Bool, immediate: Bool = false) {
        lightModeTarget = light
        if immediate {
            themeSpring.snap(to: light ? 1.0 : 0.0)
        } else {
            themeSpring.animate(to: light ? 1.0 : 0.0)
        }
        markDirty()
    }

    func toggleDeckFan() {
        skyDeckFanned.toggle()
        deckFanSpring.animate(to: skyDeckFanned ? 1.0 : 0.0)
        markDirty()
    }

    func toggleSkyCards() {
        skyCardsVisible.toggle()
        skyCardsSpring.animate(to: skyCardsVisible ? 1.0 : 0.0)
        if !skyCardsVisible {
            skyDeckFanned = false
            deckFanSpring.animate(to: 0.0)
        }
        markDirty()
    }

    func selectScene(_ mode: ArtifactSceneMode) {
        let hadWeb = hasWebSlotOpen
        sceneMode = mode
        switch mode {
        case .webOSR:
            if !companionSlots.contains(.web) {
                if companionSlots.isEmpty {
                    companionSlots = [.web]
                } else {
                    companionSlots[0] = .web
                }
            }
        case .nativeSurface:
            if !companionSlots.contains(.surface) {
                if companionSlots.isEmpty {
                    companionSlots = [.surface]
                } else {
                    companionSlots[0] = .surface
                }
            }
        case .vivid, .white, .dark, .quad:
            if !companionSlots.contains(.shader) {
                if companionSlots.isEmpty {
                    companionSlots = [.shader]
                } else {
                    companionSlots[0] = .shader
                }
            }
        }
        if hadWeb != hasWebSlotOpen || mode == .webOSR {
            onWebContentChanged?()
        }
        markDirty()
    }

    func selectArtifact(_ id: String) {
        let hadWeb = hasWebSlotOpen
        selectedArtifactId = id
        artifactScrollSpring.snap(to: 0)
        artifactScrollY = 0
        if let art = spaceArtifacts.first(where: { $0.id == id }) {
            if art.kind == "visual" || art.kind == "preview" {
                sceneMode = .webOSR
                if !companionSlots.contains(.web) {
                    if companionSlots.isEmpty {
                        companionSlots = [.web]
                    } else {
                        companionSlots[0] = .web
                    }
                }
                onWebContentChanged?()
            } else {
                sceneMode = .nativeSurface
                if !companionSlots.contains(.surface) {
                    if companionSlots.isEmpty {
                        companionSlots = [.surface]
                    } else {
                        companionSlots[0] = .surface
                    }
                }
                if hadWeb != hasWebSlotOpen {
                    onWebContentChanged?()
                }
            }
        }
        markDirty()
    }

    func stepSprings(dt: Double) {
        elapsedTime += dt
        expansionSpring.step(dt: dt)
        themeSpring.step(dt: dt)
        deckFanSpring.step(dt: dt)
        skyCardsSpring.step(dt: dt)
        scrollSpring.step(dt: dt)
        artifactScrollSpring.step(dt: dt)
        diffScrollSpring.step(dt: dt)
        threadScrollY = max(0, min(threadMaxScrollY, scrollSpring.position))
        artifactScrollY = max(0, min(artifactMaxScrollY, artifactScrollSpring.position))
        diffScrollY = max(0, min(diffMaxScrollY, diffScrollSpring.position))
    }

    /// Extracts the latest 1–2 turns for the Wallet-style Sky Turn Card Deck.
    func skyTurnCards() -> [SkyTurnCardModel] {
        var turns: [SkyTurnCardModel] = []
        var currentPrompt: String? = nil
        var currentReplyParts: [String] = []
        var currentTools: [String] = []
        var currentId = "turn-0"

        for entry in entries {
            if entry.kind == "user" {
                if let p = currentPrompt {
                    turns.append(SkyTurnCardModel(
                        id: currentId,
                        prompt: p,
                        reply: currentReplyParts.joined(separator: "\n\n"),
                        tools: currentTools,
                        streaming: false
                    ))
                }
                currentPrompt = entry.text
                currentReplyParts = []
                currentTools = []
                currentId = entry.id
            } else if entry.kind == "assistant" {
                currentReplyParts.append(entry.text)
            } else if entry.kind == "tool", let tName = entry.toolName {
                if !currentTools.contains(tName) {
                    currentTools.append(tName)
                }
            }
        }

        let liveStreaming = (livePartialText != nil && !(livePartialText ?? "").isEmpty) || livePhase == "working"
        if let p = currentPrompt {
            var reply = currentReplyParts.joined(separator: "\n\n")
            if let partial = livePartialText, !partial.isEmpty {
                reply = reply.isEmpty ? partial : "\(reply)\n\n\(partial)"
            } else if reply.isEmpty && livePhase == "working" {
                reply = activeSession?.glance ?? "Thinking & inspecting workspace…"
            }
            let mergedTools = Array(Set(currentTools + activeToolNames)).sorted()
            turns.append(SkyTurnCardModel(
                id: currentId,
                prompt: p,
                reply: MarkdownParser.cleanInlineMarkdown(reply),
                tools: mergedTools,
                streaming: liveStreaming
            ))
        } else if let s = activeSession {
            turns.append(SkyTurnCardModel(
                id: s.id,
                prompt: s.title,
                reply: MarkdownParser.cleanInlineMarkdown(livePartialText ?? s.outcome ?? s.glance ?? "Connected to Superspace session."),
                tools: activeToolNames,
                streaming: liveStreaming
            ))
        }

        if turns.isEmpty {
            return [
                SkyTurnCardModel(
                    id: "demo-prev",
                    prompt: "Audit 120Hz frame pacing and Chromium IOSurface bridge",
                    reply: "Dual-Kawase quarter-res blur + hardware dfdx Contours cut GPU frame time below 2.5ms p99 while sampling real Chromium GPU pixels.",
                    tools: ["Metal", "IOSurface"],
                    streaming: false
                ),
                SkyTurnCardModel(
                    id: "demo-front",
                    prompt: "Pinch the artifact tile or press ⌘↵ to test live Sky morph",
                    reply: "Sky Smoke dynamically clamps real framebuffer luminance behind floating cards — even over live interactive Chromium HTML/DOM pixels.",
                    tools: ["ChromiumOSR", "SkyGlass"],
                    streaming: false
                )
            ]
        }

        return Array(turns.suffix(2))
    }

    func recordTelemetry(frameIntervalMs: Double, gpuMs: Double) {
        lastFrameIntervalMs = frameIntervalMs
        recentFrameIntervalsMs.append(frameIntervalMs)
        if recentFrameIntervalsMs.count > 720 {
            recentFrameIntervalsMs.removeFirst(recentFrameIntervalsMs.count - 720)
        }
        if gpuMs > 0 {
            lastGpuTimeMs = gpuMs
        }
    }

    func recordPresentedInterval(_ ms: Double) {
        guard ms > 1.0 && ms < 200.0 else { return }
        lastPresentedIntervalMs = ms
        recentPresentedIntervalsMs.append(ms)
        if recentPresentedIntervalsMs.count > 720 {
            recentPresentedIntervalsMs.removeFirst(recentPresentedIntervalsMs.count - 720)
        }
    }

    /// Built-in Tier-1 Native Surface payload displayed when the connected Space has no `surface` artifacts yet.
    static let defaultNativeSurface = SpaceArtifact(
        id: "builtin-surface",
        kind: "surface",
        title: "Superspace Metal Compositor · Live Telemetry",
        content: "",
        sessionId: nil,
        updatedAt: 0,
        surfacePayload: NativeSurfacePayload(
            subtitle: "Zero-DOM Tier-1 Surface rendered natively via Metal + CoreText",
            blocks: [
                .metrics(title: "Frame Budget (120Hz ProMotion)", items: [
                    NativeSurfaceMetric(label: "Target Budget", value: "8.33 ms", delta: "120 Hz", tone: "accent"),
                    NativeSurfaceMetric(label: "Web Bridge", value: "IOSurface", delta: "On-demand 0 MB", tone: "good"),
                    NativeSurfaceMetric(label: "Idle Power", value: "0 Hz", delta: "Damage-driven", tone: "good")
                ]),
                .bars(title: "Pipeline Pass Breakdown", items: [
                    NativeSurfaceBar(label: "Pass 0A · Contours (30Hz cached, dfdx)", value: 0.35, maxVal: 2.5, display: "~0.35 ms", tone: "accent"),
                    NativeSurfaceBar(label: "Pass 0B · Squircle / IOSurface Tile", value: 0.28, maxVal: 2.5, display: "~0.28 ms", tone: "good"),
                    NativeSurfaceBar(label: "Pass 1–2 · Kawase Half→Quarter→Eighth", value: 0.42, maxVal: 2.5, display: "~0.42 ms", tone: "accent"),
                    NativeSurfaceBar(label: "Pass 3 · Z-Layered Sky Glass + Text", value: 0.38, maxVal: 2.5, display: "~0.38 ms", tone: "good")
                ]),
                .compare(title: "Rendering Architecture Comparison", columns: ["Blur Over Web", "Idle Hz", "Pinch Morph"], rows: [
                    NativeSurfaceCompareRow(label: "Electron DOM", cells: ["OOPIF Wall", "15-60 Hz", "FLIP Transform"]),
                    NativeSurfaceCompareRow(label: "WKWebView", cells: ["CALayerHost Wall", "0 Hz", "Remount Flash"]),
                    NativeSurfaceCompareRow(label: "Metal + OSR", cells: ["Real IOSurface", "0 Hz", "120Hz SDF Spring"])
                ]),
                .steps(title: "Prototype Verification Gates", items: [
                    NativeSurfaceStep(title: "Cut GPU p99 below 2.5ms + 0Hz idle suspension", detail: "Scissored Kawase bands, dfdx Contours, tight artifact quad", status: "done"),
                    NativeSurfaceStep(title: "Zero-copy Chromium GPU IOSurface -> MTLTexture", detail: "On-demand Mach port IPC + real Sky Smoke blur over live HTML/DOM", status: "done"),
                    NativeSurfaceStep(title: "Native Markdown chat + Diffs + Terminal PTY", detail: "Syntax highlighting, VT100 forkpty, cross-block selection, ⌘F", status: "done")
                ]),
                .code(title: "Scissored Dual-Kawase Glass Pass", language: "swift", lines: [
                    "if !glassBandsPx.isEmpty {",
                    "    encodeBlurPass(cmdBuf: cmdBuf, pipeline: kawaseDownPipeline,",
                    "                   src: sceneTex, dst: blurHalf, bandsPx: glassBandsPx)",
                    "}"
                ]),
                .actions(title: "Quick Actions", items: [
                    (label: "Run Latency Audit", action: "Run full 120Hz frame pacing audit", tone: "accent"),
                    (label: "Open Diffs", action: "Review uncommitted git diff hunks", tone: "good"),
                    (label: "Inspect Memory", action: "Report RSS with Chromium OSR asleep", tone: "neutral")
                ]),
                .callout(title: "Try it live", body: "Toggle Preview to interact with live Chromium HTML/JS rendered inside Metal, then pinch outward or press ⌘↵ to float Sky Smoke glass directly over the live webpage.", tone: "accent")
            ]
        )
    )

    static let offlineSyntheticChanges = SessionChangesModel(
        git: true,
        branch: "feat/macos-native-flagship",
        files: [
            ChangedFileModel(
                path: "apps/macos/Sources/SuperspaceMetal/ChromiumOSRBridge.swift",
                oldPath: nil,
                status: "modified",
                hunks: [
                    DiffHunkModel(
                        oldStart: 148,
                        oldLines: 7,
                        newStart: 148,
                        newLines: 12,
                        lines: [
                            "     var isRunning: Bool {",
                            "         lock.lock()",
                            "         defer { lock.unlock() }",
                            "         return running",
                            "     }",
                            "+    func ensureStarted(widthPt: Int, heightPt: Int) {",
                            "+        cancelIdleShutdown()",
                            "+        if isRunning { updateViewportSize(widthPt: widthPt, heightPt: heightPt); return }",
                            "+        start(initialWidthPt: widthPt, initialHeightPt: heightPt)",
                            "+    }",
                            "-    // Previously started eagerly at app launch (~120 MB idle RAM)",
                            "     func start(initialWidthPt: Int = 820, initialHeightPt: Int = 760) {"
                        ]
                    )
                ],
                added: 5,
                removed: 1,
                binary: false,
                tier: "auto"
            ),
            ChangedFileModel(
                path: "server/preview.ts",
                oldPath: nil,
                status: "modified",
                hunks: [
                    DiffHunkModel(
                        oldStart: 798,
                        oldLines: 6,
                        newStart: 798,
                        newLines: 8,
                        lines: [
                            "   /** Cryptographically unique per-activation loopback host. */",
                            "   private activeLocalHost(): string | undefined {",
                            "-    return this.activeTarget ? `127.0.0.1:${this.boundLocalPort}` : undefined;",
                            "+    if (!this.activeTarget || !this.boundLocalPort) return undefined;",
                            "+    return `p${this.activeTarget.token}.localhost:${this.boundLocalPort}`;",
                            "+  }",
                            "   }"
                        ]
                    )
                ],
                added: 3,
                removed: 1,
                binary: false,
                tier: "auto"
            )
        ],
        note: nil
    )

    func populateOfflineFallbackIfEmpty() {
        guard sessions.isEmpty else { return }
        let defaultCwd = FileManager.default.currentDirectoryPath
        sessions = [
            SessionItem(
                id: "offline-1",
                title: "Cross-model latency audit",
                projectName: "acme-app",
                cwd: defaultCwd,
                backend: "claude",
                status: "idle",
                attention: nil,
                outcome: "Spawned Codex benchmark worker and Gemini visual reviewer.",
                glance: nil,
                lastActivity: Date().timeIntervalSince1970 * 1000,
                pendingCount: 0
            ),
            SessionItem(
                id: "offline-2",
                title: "Archive old orders migration",
                projectName: "acme-app",
                cwd: defaultCwd,
                backend: "claude",
                status: "waiting",
                attention: "approval",
                outcome: "Migration ready; awaiting explicit approval before applying.",
                glance: nil,
                lastActivity: Date().timeIntervalSince1970 * 1000 - 120_000,
                pendingCount: 1
            ),
            SessionItem(
                id: "offline-3",
                title: "Backend p50/p99 visual & audit",
                projectName: "acme-app",
                cwd: defaultCwd,
                backend: "antigravity",
                status: "idle",
                attention: nil,
                outcome: "Verified all three backends pass Seatbelt & deny-rule guards.",
                glance: nil,
                lastActivity: Date().timeIntervalSince1970 * 1000 - 300_000,
                pendingCount: 0
            )
        ]
        activeSessionId = "offline-1"
        activeSessionCwd = defaultCwd
        entries = [
            ChatEntry(
                id: "o1",
                kind: "user",
                text: "Coordinate a cross-model latency audit and verify the Metal IOSurface web compositor.",
                toolName: nil,
                isError: false
            ),
            ChatEntry(
                id: "o2",
                kind: "tool",
                text: "TodoWrite · 3 steps tracked",
                toolName: "TodoWrite",
                isError: false
            ),
            ChatEntry(
                id: "o3",
                kind: "assistant",
                text: """
                ## Cross-Model Audit Summary
                Verified all three backends and benchmarked the native Metal shell:

                - **Claude SDK**: 1.4 ms median WAL commit (`deny-rules` active)
                - **Codex App-Server**: 1.8 ms median (`Seatbelt` sandboxed)
                - **Antigravity ACP**: 1.6 ms median with host MCP bridge

                ```swift
                let tex = device.makeTexture(descriptor: desc, iosurface: ioSurface, plane: 0)
                // Zero-copy Chromium GPU -> Metal Pass 0B -> Kawase Blur -> Sky Smoke
                ```
                """,
                toolName: nil,
                isError: false
            ),
            ChatEntry(
                id: "o4",
                kind: "user",
                text: "Pinch into the live Chromium artifact and confirm Sky Smoke clamps pure white DOM pixels.",
                toolName: nil,
                isError: false
            ),
            ChatEntry(
                id: "o5",
                kind: "tool",
                text: "ChromiumOSR · Mach port IOSurface bound",
                toolName: "ChromiumOSR",
                isError: false
            ),
            ChatEntry(
                id: "o6",
                kind: "assistant",
                text: "Pinch outward on the right tile (or press `⌘↵`) to morph at 120Hz into fullscreen Sky mode over live Chromium HTML/CSS/JS. Press `1–6` to switch between Live Web, Native Surface, and GPU stress scenes.",
                toolName: nil,
                isError: false
            )
        ]
        if spaceArtifacts.isEmpty {
            spaceArtifacts = [Self.defaultNativeSurface]
            selectedArtifactId = Self.defaultNativeSurface.id
        }
        if sessionChanges == nil {
            sessionChanges = Self.offlineSyntheticChanges
            selectedDiffFilePath = Self.offlineSyntheticChanges.files.first?.path
        }
        if CommandLine.arguments.contains("--demo-approval") && pendingRequests.isEmpty {
            pendingRequests = [
                PendingRequestModel(
                    requestId: "demo-req-1",
                    kind: "permission",
                    toolName: "Bash",
                    title: "Run database archival migration script",
                    description: "Applies the pending archival migration against the local staging database.",
                    blockedPath: nil,
                    decisionReason: "Shell execution requires explicit approval",
                    defaultToNo: true,
                    suppressAlwaysAllowRule: true,
                    canCancelTurn: true,
                    ended: false,
                    revision: "demo-rev-1",
                    plan: nil,
                    sessionRule: nil,
                    alwaysRule: nil,
                    inputSummary: "npm run migrate -- --apply",
                    questions: []
                )
            ]
            livePendingCount = pendingRequests.count
        }
        markDirty()
    }
}
