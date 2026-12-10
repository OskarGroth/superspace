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
    let backend: String      // "claude", "codex", "antigravity"
    let status: String       // "working", "waiting", "idle", "not-running"
    let attention: String?
    let outcome: String?
    let glance: String?
    let lastActivity: Double
    let pendingCount: Int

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
    var entries: [ChatEntry] = []
    var livePartialText: String? = nil
    var livePhase: String = "idle"
    var livePendingCount: Int = 0
    var activeToolNames: [String] = []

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
    var sceneMode: ArtifactSceneMode = .webOSR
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

    var allSpringsSettled: Bool {
        expansionSpring.isSettled &&
        themeSpring.isSettled &&
        deckFanSpring.isSettled &&
        skyCardsSpring.isSettled &&
        scrollSpring.isSettled &&
        artifactScrollSpring.isSettled
    }

    /// Returns true if the compositor can safely enter true 0Hz idle suspension right now.
    var canSuspendTo0Hz: Bool {
        if !allSpringsSettled { return false }
        if livePhase == "working" { return false }
        if let expiry = composerStatusExpiry as Double?, composerStatusNote != nil, elapsedTime < expiry {
            return false
        }
        // Keep animating if a continuous GPU stress shader is visible
        if sceneMode.isContinuouslyAnimatedShader { return false }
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
        sceneMode = mode
        if mode == .webOSR {
            onWebContentChanged?()
        }
        markDirty()
    }

    func selectArtifact(_ id: String) {
        selectedArtifactId = id
        artifactScrollSpring.snap(to: 0)
        artifactScrollY = 0
        if let art = spaceArtifacts.first(where: { $0.id == id }) {
            if art.kind == "visual" || art.kind == "preview" {
                sceneMode = .webOSR
                onWebContentChanged?()
            } else {
                sceneMode = .nativeSurface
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
        threadScrollY = max(0, min(threadMaxScrollY, scrollSpring.position))
        artifactScrollY = max(0, min(artifactMaxScrollY, artifactScrollSpring.position))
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
                    NativeSurfaceMetric(label: "Web Bridge", value: "IOSurface", delta: "0-copy Mach", tone: "good"),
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
                    NativeSurfaceStep(title: "Cut GPU p99 below 2.5ms + 0Hz idle suspension", detail: "dfdx Contours, tight artifact quad, 1/4→1/8 Kawase pyramid", status: "done"),
                    NativeSurfaceStep(title: "Zero-copy Chromium GPU IOSurface -> MTLTexture", detail: "Mach port IPC + real Sky Smoke blur over live HTML/DOM", status: "done"),
                    NativeSurfaceStep(title: "Native Markdown chat + AppKit multi-line composer", detail: "Headings, fenced code blocks, IME, selection, Undo", status: "done")
                ]),
                .callout(title: "Try it live", body: "Switch to Web (5) to interact with live Chromium HTML/JS rendered inside Metal, then pinch outward or press ⌘↵ to float Sky Smoke glass directly over the live webpage.", tone: "accent")
            ]
        )
    )

    func populateOfflineFallbackIfEmpty() {
        guard sessions.isEmpty else { return }
        sessions = [
            SessionItem(
                id: "offline-1",
                title: "Cross-model latency audit",
                projectName: "acme-app",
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
        markDirty()
    }
}
