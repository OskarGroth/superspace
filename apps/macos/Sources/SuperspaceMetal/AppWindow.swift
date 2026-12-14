import AppKit
import Metal
import QuartzCore
import Darwin
import SuperspaceCore

/// Breaks `CADisplayLink`'s strong target retention so `MetalWorkspaceView.deinit` always runs cleanly.
private final class WeakDisplayLinkProxy: NSObject {
    weak var target: MetalWorkspaceView?

    init(target: MetalWorkspaceView) {
        self.target = target
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let target else {
            link.invalidate()
            return
        }
        target.drawFrame(link)
    }
}

/// Native AppKit + Metal view implementing:
/// - 120Hz ProMotion `CADisplayLink` frame loop with true damage-driven **0Hz idle suspension**
/// - Zero-lag two-phase frame pipeline: `prepareScene -> sync NSTextView + OSR/PTY resize -> read-only encode`
/// - Unified `WorkspaceController` action & mutually-exclusive `FocusTarget` coordinator
/// - Strictly on-demand Zero-Copy Chromium GPU `IOSurface -> MTLTexture` lifecycle (0 MB when no `.web` slot is open)
/// - Strictly on-demand Native `forkpty` Terminal PTY with full VT100 keyboard & paste forwarding
/// - Native cross-block text selection & full-document `⌘F` find-in-thread across Chat and Diffs
/// - `NSMagnificationGestureRecognizer` continuous 1:1 trackpad pinch-to-fullscreen
/// - Pure-Metal multi-line `TextEditor` driven directly via `NSTextInputClient` (zero `NSTextView` / AppKit child views)
/// - Floating Liquid Glass modal sheets for 6-digit Tailscale pairing (`⌘P`) and New Session (`⌘N`)
final class MetalWorkspaceView: NSView, NSTextInputClient, WorkspaceHostDelegate {
    let metalLayer = CAMetalLayer()
    let osrBridge: ChromiumOSRBridge
    let appWindowBridge: ScreenCaptureWindowBridge
    let swiftuiBridge: SwiftUIPreviewBridge
    let terminalPTY = LocalTerminalPTY()
    private var swiftuiMouseDownActive: Bool = false
    let renderer: MetalRenderer
    let state: WorkspaceState
    let client: SuperspaceClient
    let controller: WorkspaceController

    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var justWokeFromIdle: Bool = false
    private var lastMagnification: CGFloat = 0
    private var pinchActive: Bool = false
    private var osrMouseDownActive: Bool = false
    private var swiftuiSnapInFlight: Bool = false
    private var osrPressedButton: String = "left"
    private var lastOsrMousePt: (x: Double, y: Double) = (0, 0)
    private var textSelectionDragging: Bool = false
    private var textSelectionPointerDownPt: CGPoint = .zero
    private var textSelectionDidMove: Bool = false
    private var lastTextSelectionDragPt: CGPoint = .zero
    private var pendingInlineClickAction: HitAction? = nil
    private var pendingContextMenuMarkdown: String? = nil
    private var composerSelectionDragging: Bool = false
    private var secondaryFieldSelectionDragging: SecondaryTextFieldID? = nil
    private lazy var accessibilityBridge = WorkspaceAccessibilityBridge(hostView: self)
    private var lastAXComposerFocused: Bool = false
    private var lastAXComposerText: String = ""
    private var lastAXComposerSelection: NSRange = NSRange(location: 0, length: 0)
    private var lastAXFocusedIdentity: String = ""
    private var lastAXSecondaryFieldId: SecondaryTextFieldID? = nil
    private var lastAXSecondaryText: String = ""
    private var lastAXSecondarySelection: NSRange = NSRange(location: 0, length: 0)
    private var lastIMEAnchorRectPt: CGRect = .zero
    private var activeResizeDivider: String? = nil
    private var isWindowLiveResizing: Bool = false
    private var needsSynchronousResizeDraw: Bool = false
    private var lastSynchronousResizeSizePx: (Int, Int) = (0, 0)
    private var lastSynchronousRenderTime: CFTimeInterval = 0
    private var lastCommittedExpansionTarget: Double = 0
    private var lastSyncedArtifactId: String? = nil
    private var lastSyncedVisualKey: (id: String, interactive: Bool, appearance: String, contentHash: String)? = nil
    private var trackingAreaRef: NSTrackingArea?
    private var windowCloseObserver: NSObjectProtocol?
    private var windowOcclusionObserver: NSObjectProtocol?
    private var windowScreenObserver: NSObjectProtocol?
    private var windowMoveObserver: NSObjectProtocol?
    private var windowWillStartLiveResizeObserver: NSObjectProtocol?
    private var windowDidEndLiveResizeObserver: NSObjectProtocol?
    private var windowDidBecomeKeyObserver: NSObjectProtocol?
    private var caretBlinkTimer: Timer?
    private var menuBarHideTimer: Timer?
    private var menuBarClockTimer: Timer?
    private var isWindowOccluded: Bool = false
    private var remoteTerminal: RemoteTerminalClient?
    private var remoteTerminalSessionId: String?
    private var userRequestedPreviewPort: Bool = false
    private let voiceRecorder = NativeVoiceRecorder()
    let realtimeVoice = RealtimeVoiceEngine()
    private enum BriefPlaybackStatus: Equatable {
        case available
        case speaking
        case failed
        case consumed
    }
    private let voiceOutput = VoiceOutputEngine()
    private var savedBriefsBySession: [String: [VoiceBriefEvent]] = [:]
    private var briefPlaybackStatus: [String: BriefPlaybackStatus] = [:]
    private var hydratedBriefSessionId: String? = nil
    private var activeVoiceTurnSessionId: String? = nil
    /// Tracks an explicit user-submitted Voice Mode prompt until `livePhase` enters `working`, so ordinary
    /// user turns (such as Living Orb showcase prompts) are never misclassified as async child wakeups!
    private var voiceModeUserPromptAwaitingStartSessionId: String? = nil
    private var voiceModeSpokenEntryIds: Set<String> = []
    private var voiceModeAutoResumeWorkItem: DispatchWorkItem? = nil
    private var voiceModeFallbackSpeakWorkItem: DispatchWorkItem? = nil
    private var voiceModePendingSendWorkItem: DispatchWorkItem? = nil
    private var voiceModeMinBriefCreatedAtMs: Double = 0
    private var voiceModeActionGen: UInt64 = 0
    private var voiceModeInterruptSessionId: String? = nil
    private var voiceModeInterruptPendingSettlementSessionId: String? = nil
    private var voiceModeInterruptCompletions: [(Bool) -> Void] = []
    private var voiceModePendingSend: (gen: UInt64, sessionId: String, text: String)? = nil
    private var voiceModeUtteranceSessionId: String? = nil
    private var legacyVoiceCaptureSessionId: String? = nil
    private var legacyVoiceTranscribing: Bool = false
    private var voiceModeTurnInterrupted: Bool = false
    private var voiceModeLastPromptWasShowcase: Bool = false
    private var voiceModeStreamExtractor = VoiceStreamingSentenceExtractor()
    private var voiceModeStreamSpokeThisTurn: Bool = false
    private var voiceModeStreamedBlockPrefixes: Set<String> = []
    private var voiceModeSpokenSentencesThisTurn: [String] = []
    private var voiceModeCurrentItemText: String? = nil
    private var voiceModeCurrentItemStartedAt: CFAbsoluteTime = 0
    private var voiceModeInterruptedHeardExcerpt: (sessionId: String, text: String)? = nil
    private var voiceModeLastTTSEndedAt: CFAbsoluteTime = 0
    private var voiceModeApprovalTarget: (sessionId: String, requestId: String, revision: String?)? = nil
    private var voiceModeDecisionTargetAtSpeechStart: VoiceModeCompanionTarget? = nil
    private var voiceModeStreamTurnGen: UInt64 = 0
    private var prevLivePhaseForVoiceMode: String = "idle"
    private var prevLivePhaseForAccessibility: String = "idle"
    private var lastAnnouncedAssistantEntryId: String? = nil
    private var announcedPendingRequestIds: Set<String> = []
    private var pendingBaselineSeenSessions: Set<String> = []
    private let attentionNotifier = AttentionNotifier()
    private let spaceSurfaceController = SpaceSurfaceController()
    private let multitouchGesture = MultitouchSpaceGestureController()
    private var fiveFingerScrubActive: Bool = false
    private var fiveFingerStartSummon: Double = 1.0
    private let localClientDeviceId: String = {
        let key = "dev.superspace.clientDeviceId"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let generated = "mac-\(UUID().uuidString.lowercased().prefix(16))"
        UserDefaults.standard.set(generated, forKey: key)
        return generated
    }()
    private var clientHeartbeatTimer: Timer?
    private var cachedInstalledApps: [String] = []
    private var handledClientActionIds: Set<String> = []
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var globalKeyDownMonitor: Any?
    private var localKeyDownMonitor: Any?
    private var holdToTalkTimer: Timer?
    private var rightOptionHeld: Bool = false
    private var holdToTalkStreamingActive: Bool = false
    private var holdToTalkUsingFallbackRecorder: Bool = false
    private var voiceExpandedAmbientPill: Bool = false

    // Draggable Ambient Floating Orb / Mini Chat Bar / Collapsed Voice Bar state
    private var ambientDragArmed: Bool = false
    private var ambientDragMoved: Bool = false
    private var ambientDragDownPt: CGPoint = .zero
    private var ambientDragCenterOffset: CGPoint = .zero
    private var ambientDragDeferredAction: HitAction? = nil
    private var ambientDragFocusComposerOnTap: Bool = false
    private var ambientSnapGeneration: UInt64 = 0

    private var hasBlockingModalOpen: Bool {
        renderer.commandPalette.isOpen
            || state.settingsOpen
            || state.newSessionSheet.isOpen
            || state.pairHostSheet.isOpen
            || state.voiceModeActive
    }

    private func isAmbientExplicitActionButton(hit: HitRegion?, capsuleRect capRect: CGRect) -> Bool {
        guard let hit else { return false }
        switch hit.action {
        case .sendPrompt, .toggleVoice, .enterVoiceMode, .exitVoiceMode, .voiceModeToggleMute,
             .removePendingAttachment, .toggleSlot, .stageClipboardContext, .snapFrontmostExternalApp:
            return true
        case .toggleSpaceSummon:
            return state.ambientPillSpring.position >= 0.45 && hit.rectPt.midX > capRect.minX + 64
        default:
            return false
        }
    }

    private var isCollapsedAmbientSky: Bool {
        state.presentationMode == .osPlane && state.spaceSummonSpring.position < 0.15
    }

    private enum ActiveIMETarget: Equatable {
        case none
        case secondary(SecondaryTextFieldID)
        case composer
    }
    private var lastIMETarget: ActiveIMETarget? = nil
    /// Injectable pasteboard (`.general` in production; isolated private pasteboard in `--verify-ax`).
    var pasteboardForEditing: NSPasteboard = .general

    // Harness & lifecycle flags
    var inHarnessMode: Bool = false {
        didSet {
            attentionNotifier.suppressNotifications = inHarnessMode
            if inHarnessMode {
                teardownHoldToTalkMonitors()
                realtimeVoice.stopStandbyWake()
                clientHeartbeatTimer?.invalidate()
                clientHeartbeatTimer = nil
                state.affectDirector.shutdown()
            }
        }
    }
    var suppressOverlayComposer: Bool = false
    var isRecordingDemo: Bool = false
    var backingScaleOverride: CGFloat? = nil
    var launchStartTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    var firstFrameReported: Bool = false
    var onFirstFrame: ((Double) -> Void)?
    var onTick: ((MetalWorkspaceView, Int) -> String?)?
    private var frameIndex: Int = 0

    init(frame: NSRect, device: MTLDevice, state: WorkspaceState, client: SuperspaceClient) throws {
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "MetalWorkspaceView", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create MTLCommandQueue"])
        }
        let osr = ChromiumOSRBridge(device: device, commandQueue: queue)
        self.osrBridge = osr
        let appBridge = ScreenCaptureWindowBridge(device: device)
        self.appWindowBridge = appBridge
        let swBridge = SwiftUIPreviewBridge(device: device, commandQueue: queue)
        self.swiftuiBridge = swBridge
        let metalRenderer = try MetalRenderer(
            device: device,
            commandQueue: queue,
            webProvider: osr,
            terminalProvider: self.terminalPTY,
            appWindowProvider: appBridge,
            swiftuiProvider: swBridge
        )
        self.renderer = metalRenderer
        self.state = state
        self.client = client
        self.controller = WorkspaceController(
            state: state,
            client: client,
            selection: metalRenderer.selection,
            commandPalette: metalRenderer.commandPalette,
            chatVirtualizer: metalRenderer.chatVirtualizer,
            terminalProvider: self.terminalPTY
        )
        super.init(frame: frame)
        self.controller.hostDelegate = self

        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
        // Disable implicit Core Animation property animations so resize frames snap atomically with zero wobble.
        metalLayer.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "contents": NSNull(),
            "contentsScale": NSNull(),
            "contentsGravity": NSNull(),
            "drawableSize": NSNull(),
            "isOpaque": NSNull()
        ]
        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        layerContentsPlacement = .topLeft

        // Continuous trackpad pinch gesture (1:1 tracking with preserved spring momentum)
        let pinch = NSMagnificationGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(pinch)

        registerForDraggedTypes(AttachmentDropHelper.supportedDragTypes)

        // Wire macOS Dock badge & privacy-safe local approval notifications
        attentionNotifier.suppressNotifications = inHarnessMode
        attentionNotifier.onActivateSession = { [weak self] sessionId in
            guard let self else { return }
            self.window?.makeKeyAndOrderFront(nil)
            if let sid = sessionId, !sid.isEmpty {
                self.controller.handle(action: .selectSession(sid))
            }
            self.state.markDirty()
        }
        client.onAttentionChanged = { [weak self] in
            guard let self else { return }
            self.attentionNotifier.updateAttention(
                sessions: self.state.sessions,
                activePendingCount: self.state.pendingRequests.count,
                activeSessionId: self.state.activeSessionId
            )
        }

        // Wire GPU presentation & completion telemetry callbacks cleanly outside `encode`
        renderer.onFramePresented = { [weak self] intervalMs in
            self?.state.recordPresentedInterval(intervalMs)
        }
        renderer.onGpuCompleted = { [weak self] gpuMs in
            self?.state.recordGpuTime(gpuMs)
        }

        // Wire lazy authenticated inline chat image texture fetching
        renderer.onRequestSessionImage = { [weak self] sessionId, imageKey in
            guard let self, !sessionId.isEmpty, !imageKey.isEmpty else { return }
            let cacheKey = "\(sessionId)/\(imageKey)"
            guard self.renderer.imageCache.markFetchInFlight(cacheKey) else { return }
            Task { [weak self] in
                guard let self else { return }
                defer { self.renderer.imageCache.finishFetch(cacheKey) }
                if let data = await self.client.fetchSessionImage(sessionId: sessionId, imageKey: imageKey) {
                    self.renderer.imageCache.insertImageData(data, forKey: cacheKey, maxDimension: 1024)
                    DispatchQueue.main.async {
                        self.state.markDirty()
                    }
                }
            }
        }

        // Wire reactive damage-driven wake hooks
        state.onNeedsDisplay = { [weak self] in
            self?.syncActiveSessionVoiceState()
            self?.requestRender()
        }
        state.onWebContentChanged = { [weak self] in
            guard let self else { return }
            let apply = { [weak self] in
                guard let self else { return }
                if let art = self.state.selectedArtifact,
                   (art.kind == "visual" || art.kind == "preview"),
                   self.lastSyncedArtifactId != art.id {
                    self.userRequestedPreviewPort = false
                }
                self.syncOSRLifecycle()
                self.state.markDirty()
                self.requestRender()
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
        state.onArtifactPresented = { [weak self] art in
            guard let self else { return }
            let apply = { [weak self] in
                guard let self else { return }
                if art.kind == "visual" || art.kind == "preview" {
                    self.userRequestedPreviewPort = false
                }
                self.syncOSRLifecycle()
                self.state.markDirty()
                self.requestRender()
            }
            if Thread.isMainThread {
                apply()
            } else {
                DispatchQueue.main.async(execute: apply)
            }
        }
        client.onPreviewOriginActivated = { [weak self] origin in
            guard let self else { return }
            self.userRequestedPreviewPort = true
            if let url = URL(string: origin) {
                self.selectPreviewURL(url)
            } else {
                self.syncOSRLifecycle()
            }
        }
        client.clientDeviceId = self.localClientDeviceId
        client.onSessionsConnected = { [weak self] in
            self?.pushClientDeviceHeartbeat(refreshInstalledApps: true)
        }
        client.onClientAction = { [weak self] event in
            self?.handleRemoteClientAction(event)
        }
        client.onVoiceBrief = { [weak self] brief in
            self?.handleCommittedVoiceBrief(brief)
        }
        client.onLiveStateUpdated = { [weak self] sessionId, isBaseline in
            self?.handleLiveStateUpdated(sessionId: sessionId, isBaseline: isBaseline)
        }
        client.onAssistantEntriesAppended = { [weak self] sessionId, newAssistants in
            self?.handleVoiceModeAssistantEntriesAppended(sessionId: sessionId, newAssistants: newAssistants)
        }
        voiceOutput.sharedAECNodesProvider = { [weak self] in
            self?.realtimeVoice.currentSharedAECPlaybackNodes()
        }
        realtimeVoice.onSharedAudioEngineWillTeardown = { [weak self] in
            self?.voiceOutput.handleSharedEngineWillTeardown()
        }
        realtimeVoice.onAcousticSoftDuckChanged = { [weak self] ducked in
            self?.voiceOutput.setAcousticSoftDuck(ducked)
        }
        osrBridge.onNewFrame = { [weak self] in
            guard let self else { return }
            if self.state.hasWebSlotOpen {
                self.requestRender()
            }
        }
        state.appWindowPermissionGranted = appBridge.permissionGranted
        appWindowBridge.onFrameAvailable = { [weak self] in
            guard let self else { return }
            if self.state.hasAppWindowSlotOpen {
                self.requestRender()
            }
        }
        appWindowBridge.onStateChanged = { [weak self] in
            guard let self else { return }
            self.state.appWindowPermissionGranted = self.appWindowBridge.permissionGranted
            if let captured = self.appWindowBridge.capturedWindow {
                self.state.capturedAppWindow = captured
                self.state.selectedAppWindowID = captured.windowID
            } else if !self.appWindowBridge.isCapturing {
                self.state.capturedAppWindow = nil
            }
            self.state.markDirty()
            self.requestRender()
            self.pushClientDeviceHeartbeat(refreshInstalledApps: false)
        }
        swiftuiBridge.onFrameAvailable = { [weak self] in
            guard let self else { return }
            if self.state.companionSlots.contains(.swiftui) {
                self.requestRender()
            }
        }
        swiftuiBridge.onStateChanged = { [weak self] in
            guard let self else { return }
            self.controller.notifySwiftUIBuildPhaseChanged(self.swiftuiBridge.buildPhase)
            self.requestRender()
        }
        swiftuiBridge.liveMacAppRunner.onStateChanged = { [weak self] phase, pid, note, diags, rawErr in
            guard let self else { return }
            self.state.macAppRunningPID = pid
            self.state.macAppStatusNote = note
            self.state.macAppBuildDiagnostics = diags
            self.state.macAppRawErrorOutput = rawErr
            self.controller.notifyMacAppBuildPhaseChanged(phase)
            self.requestRender()
        }
        state.swiftuiIsRemoteHost = client.isTailnetHost
        state.onSwiftUISlotClosed = { [weak self] in
            guard let self else { return }
            self.swiftuiBridge.stopAll(clearTexture: false)
            self.state.macAppBuildPhase = .idle
            self.state.macAppRunningPID = nil
        }
        state.onSwiftUISessionChanged = { [weak self] in
            guard let self else { return }
            if self.state.swiftuiPreviewMode == .projectPreview || self.state.swiftuiPreviewMode == .macApp {
                self.swiftuiBridge.stopAll(clearTexture: true)
                self.state.macAppBuildPhase = .idle
                self.state.macAppRunningPID = nil
            }
        }
        client.onSpaceArtifactsUpdated = { [weak self] autoPresentId in
            guard let self else { return }
            self.state.swiftuiIsRemoteHost = self.client.isTailnetHost
            // Never auto-compile or auto-execute agent-authored SwiftUI on snapshot refreshes.
            if let art = self.state.activeSwiftUIArtifact,
               autoPresentId == art.id,
               !self.state.isSwiftUIArtifactApproved(art) {
                self.swiftuiBridge.setAwaitingApproval(title: art.title, revision: art.revision)
            }
            // Auto-peek visual/SwiftUI/document/surface artifacts beside the Living Glass Orb when in Voice Mode!
            if autoPresentId != nil && self.state.voiceModeActive && self.state.hasPeekableCompanionSlot {
                self.state.voiceModePeekVisible = true
                self.state.syncVoiceModePeekSpring()
                self.state.markDirty()
                self.requestRender()
            }
            // Opt-in Follow Living Proof: smoothly follow newly presented artifacts without clobbering when OFF.
            if self.state.followProofEnabled,
               let aid = autoPresentId, !aid.isEmpty,
               let art = self.state.resolvedSpaceArtifact(id: aid) {
                let kind: ProofSignalKind = (art.kind == "swiftui") ? .swiftuiPreview : .artifact
                self.controller.onProofSignalArrived(
                    kind: kind,
                    label: art.title,
                    artifactId: art.id,
                    sessionId: art.sessionId,
                    revisionKey: "rev:\(art.revision)"
                )
                self.requestRender()
            }
        }
        client.onSessionChangesUpdated = { [weak self] sid, changes in
            guard let self else { return }
            guard self.state.followProofEnabled, !changes.files.isEmpty else { return }
            let noun = changes.files.count == 1 ? "changed file" : "changed files"
            let diffSig = changes.files.map { "\($0.path):\($0.added):\($0.removed)" }.joined(separator: ",")
            self.controller.onProofSignalArrived(
                kind: .diffs,
                label: "\(changes.files.count) \(noun)",
                sessionId: sid,
                revisionKey: "diffs:\(diffSig)"
            )
            self.requestRender()
        }
        state.onRefreshAppWindows = { [weak self] in
            guard let self else { return }
            self.appWindowBridge.refreshAvailableWindows { [weak self] windows, granted in
                guard let self else { return }
                self.state.availableAppWindows = windows
                self.state.appWindowPermissionGranted = granted
                self.state.markDirty()
                self.requestRender()
            }
        }
        state.onSelectAppWindow = { [weak self] windowID in
            guard let self else { return }
            let targetSize = self.targetAppWindowSlotSizePt()
                ?? CGSize(width: max(480, self.bounds.width * 0.50), height: max(360, self.bounds.height - 60))
            let scale = self.backingScaleOverride ?? self.window?.backingScaleFactor ?? self.metalLayer.contentsScale
            self.state.selectedAppWindowID = windowID
            self.appWindowBridge.startCapture(windowID: windowID, targetSizePt: targetSize, scale: scale) { [weak self] captured in
                guard let self else { return }
                self.state.capturedAppWindow = captured
                self.state.selectedAppWindowID = captured?.windowID
                self.state.appWindowPermissionGranted = self.appWindowBridge.permissionGranted
                self.state.markDirty()
                self.requestRender()
            }
            self.state.markDirty()
            self.requestRender()
        }
        state.onFocusAppWindowOnly = { [weak self] windowID in
            guard let self else { return }
            if let info = self.state.availableAppWindows.first(where: { $0.windowID == windowID }),
               let app = NSRunningApplication(processIdentifier: info.pid) {
                app.activate(options: [])
            }
        }
        state.onRequestScreenCapturePermission = { [weak self] in
            guard let self else { return }
            self.appWindowBridge.requestPermission()
            self.state.appWindowPermissionGranted = self.appWindowBridge.permissionGranted
            self.state.markDirty()
            self.requestRender()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self else { return }
                if self.appWindowBridge.refreshPermissionState() {
                    self.state.onRefreshAppWindows?()
                } else {
                    self.state.appWindowPermissionGranted = false
                    self.state.markDirty()
                    self.requestRender()
                }
            }
        }
        state.onFocusCapturedApp = { [weak self] in
            self?.appWindowBridge.focusCapturedApp()
        }
        state.onStopAppWindowCapture = { [weak self] in
            guard let self else { return }
            self.appWindowBridge.stopCapture()
            self.state.capturedAppWindow = nil
            self.state.selectedAppWindowID = nil
            self.state.markDirty()
            self.requestRender()
        }
        state.onSnapWebPreviewToChat = { [weak self] in
            guard let self else { return }
            let initiatingSessionId = self.state.activeSessionId
            let initiatingHostOrigin = self.client.originString
            let bridge = self.osrBridge
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let png = bridge.captureCurrentFramePNG()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    // Session & host guard: never stage a snapshot into a switched session or different host.
                    guard self.state.activeSessionId == initiatingSessionId,
                          self.client.originString == initiatingHostOrigin else {
                        return
                    }
                    guard let png, !png.isEmpty else {
                        self.state.composerStatusNote = "No live web preview frame available"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.6
                        self.state.markDirty()
                        self.requestRender()
                        return
                    }
                    let suffix = (self.state.webPreviewViewportMode == .iphone) ? "iphone" : "desktop"
                    let fileName = "web-preview-\(suffix).png"
                    switch AttachmentValidator.validateAndCreate(
                        name: fileName,
                        mimeType: "image/png",
                        data: png,
                        existing: self.state.pendingAttachments
                    ) {
                    case .success(let att):
                        self.state.pendingAttachments.append(att)
                        if att.isImage {
                            self.renderer.imageCache.insertImageData(att.rawData, forKey: "pending/\(att.id)", maxDimension: 128)
                        }
                        self.state.composerStatusNote = "Snapped Web Preview"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.8
                        self.controller.setFocus(.composer)
                    case .failure(let err):
                        self.state.composerStatusNote = err.localizedDescription
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                    }
                    self.state.markDirty()
                    self.requestRender()
                }
            }
        }
        state.onSnapSwiftUIPreviewToChat = { [weak self] in
            guard let self else { return }
            guard !self.swiftuiSnapInFlight else { return }
            let expectedRunKey = self.state.expectedSwiftUIRunKey
            guard let expectedRunKey,
                  self.swiftuiBridge.buildPhase == .running,
                  self.swiftuiBridge.activeRunKey == expectedRunKey else {
                self.state.composerStatusNote = "No live SwiftUI preview frame available"
                self.state.composerStatusExpiry = self.state.elapsedTime + 2.6
                self.state.markDirty()
                self.requestRender()
                return
            }
            let initiatingSessionId = self.state.activeSessionId
            let initiatingHostOrigin = self.client.originString
            let previewMode = self.state.swiftuiPreviewMode
            let bridge = self.swiftuiBridge
            self.swiftuiSnapInFlight = true
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let png = bridge.captureCurrentPreviewPNG(expectedRunKey: expectedRunKey)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.swiftuiSnapInFlight = false
                    // Session, host, and preview identity guard: never stage a snapshot into a switched session,
                    // different host, or superseded/failed preview run.
                    guard self.state.activeSessionId == initiatingSessionId,
                          self.client.originString == initiatingHostOrigin,
                          self.state.expectedSwiftUIRunKey == expectedRunKey,
                          self.swiftuiBridge.buildPhase == .running else {
                        return
                    }
                    guard let png, !png.isEmpty else {
                        self.state.composerStatusNote = "No live SwiftUI preview frame available"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.6
                        self.state.markDirty()
                        self.requestRender()
                        return
                    }
                    let fileName: String = {
                        switch previewMode {
                        case .projectPreview: return "swiftui-preview.png"
                        case .artifact: return "swiftui-artifact.png"
                        case .macApp: return "mac-app-preview.png"
                        case .simulator: return "simulator-preview.png"
                        }
                    }()
                    switch AttachmentValidator.validateAndCreate(
                        name: fileName,
                        mimeType: "image/png",
                        data: png,
                        existing: self.state.pendingAttachments
                    ) {
                    case .success(let att):
                        self.state.pendingAttachments.append(att)
                        if att.isImage {
                            self.renderer.imageCache.insertImageData(att.rawData, forKey: "pending/\(att.id)", maxDimension: 128)
                        }
                        self.state.composerStatusNote = "Snapped SwiftUI Preview"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.8
                        // Preserve newer modal/palette/voice focus if the user opened one while capture ran.
                        let modalOwnsFocus = self.state.newSessionSheet.isOpen
                            || self.state.pairHostSheet.isOpen
                            || self.renderer.commandPalette.isOpen
                            || self.state.voiceModeActive
                            || self.state.showOrbQuickMenu
                        if !modalOwnsFocus {
                            self.controller.setFocus(.composer)
                        }
                    case .failure(let err):
                        self.state.composerStatusNote = err.localizedDescription
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                    }
                    self.state.markDirty()
                    self.requestRender()
                }
            }
        }
        client.onSessionFilesUpdated = { [weak self] in
            guard let self else { return }
            if self.renderer.commandPalette.isOpen && self.renderer.commandPalette.isFileMode {
                self.renderer.commandPalette.updateQuery(self.renderer.commandPalette.query, state: self.state)
                self.state.markDirty()
                self.requestRender()
            }
        }
        state.onSnapCapturedAppWindow = { [weak self] in
            guard let self else { return }
            let rawApp = self.state.capturedAppWindow?.appName ?? "window"
            let initSessionId = self.state.activeSessionId
            let initOrigin = self.client.originString
            let bridge = self.appWindowBridge
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let png = bridge.captureCurrentFramePNG()
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    // Never stage a delayed capture into a different session or host!
                    guard self.state.activeSessionId == initSessionId,
                          self.client.originString == initOrigin else {
                        return
                    }
                    guard let png, !png.isEmpty else {
                        self.state.composerStatusNote = "No live window frame available"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.6
                        self.state.markDirty()
                        self.requestRender()
                        return
                    }
                    let safeBase = rawApp
                        .lowercased()
                        .replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                    let fileName = (safeBase.isEmpty ? "window" : safeBase) + "-snapshot.png"
                    switch AttachmentValidator.validateAndCreate(
                        name: fileName,
                        mimeType: "image/png",
                        data: png,
                        existing: self.state.pendingAttachments
                    ) {
                    case .success(let att):
                        self.state.pendingAttachments.append(att)
                        if att.isImage {
                            self.renderer.imageCache.insertImageData(att.rawData, forKey: "pending/\(att.id)", maxDimension: 128)
                        }
                        self.state.composerStatusNote = "Window snapshot attached"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.8
                        self.controller.setFocus(.composer)
                    case .failure(let err):
                        self.state.composerStatusNote = err.localizedDescription
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                    }
                    self.state.markDirty()
                    self.requestRender()
                }
            }
        }
        controller.onStageClipboardContext = { [weak self] in
            guard let self else { return }
            let pb = NSPasteboard.general
            // Strict image-or-text extraction ONLY for Ambient Clipboard (explicitly ignores copied Finder file URLs
            // so a copied 20 MiB PDF or large file never bypasses the 8,000-char text staging cap!).
            var rawImageData: Data? = nil
            var imageMime = "image/png"
            var imageExt = "png"
            if let png = pb.data(forType: .png), !png.isEmpty {
                rawImageData = png
            } else if let tiff = pb.data(forType: .tiff), !tiff.isEmpty,
                      let rep = NSBitmapImageRep(data: tiff),
                      let converted = rep.representation(using: .png, properties: [:]) {
                rawImageData = converted
            } else if let jpeg = pb.data(forType: NSPasteboard.PasteboardType("public.jpeg")), !jpeg.isEmpty {
                rawImageData = jpeg
                imageMime = "image/jpeg"
                imageExt = "jpg"
            }

            if let imgData = rawImageData {
                let res = AttachmentValidator.validateAndCreate(
                    name: "clipboard.\(imageExt)",
                    mimeType: imageMime,
                    data: imgData,
                    existing: self.state.pendingAttachments
                )
                switch res {
                case .success(let att):
                    self.addPendingAttachments([att], error: nil)
                    self.state.ambientPointerHovering = true
                    self.state.syncAmbientPillSpring()
                    self.state.composerStatusNote = "Staged clipboard image"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 2.6
                    if !self.hasBlockingModalOpen {
                        self.controller.setFocus(.composer)
                    }
                case .failure(let err):
                    self.state.composerStatusNote = err.localizedDescription
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.2
                    self.state.markDirty()
                }
                self.requestRender()
                return
            }

            // Ignore pure Finder file URL pastes (which also put filenames on `.string` in some apps) unless plain text exists without file URLs.
            let hasFileURL = (pb.types?.contains(.fileURL) == true)
            if !hasFileURL, let text = pb.string(forType: .string) {
                _ = self.controller.stageClipboardText(text)
            } else if hasFileURL {
                self.state.composerStatusNote = "Copy text or an image (drag files into chat to attach)"
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.2
                self.state.markDirty()
            } else {
                self.state.composerStatusNote = "Clipboard is empty"
                self.state.composerStatusExpiry = self.state.elapsedTime + 2.4
                self.state.markDirty()
            }
            self.requestRender()
        }
        controller.onSnapFrontmostExternalApp = { [weak self] in
            guard let self else { return }
            self.ambientSnapGeneration &+= 1
            let snapGen = self.ambientSnapGeneration
            let initiatingSessionId = self.state.activeSessionId
            let initiatingHostURL = self.state.hostURL
            let preferredPID = self.spaceSurfaceController.lastExternalFrontmostPID
            self.appWindowBridge.captureFrontmostExternalWindowPNG(preferredPID: preferredPID) { [weak self] result in
                guard let self else { return }
                // Discard stale async completions if session, host, or a newer snap superseded this request.
                guard self.ambientSnapGeneration == snapGen,
                      self.state.activeSessionId == initiatingSessionId,
                      self.state.hostURL == initiatingHostURL else {
                    return
                }
                switch result {
                case .success(let payload):
                    let safeBase = payload.appName
                        .lowercased()
                        .replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                    let fileName = (safeBase.isEmpty ? "app" : safeBase) + "-snap.png"
                    switch AttachmentValidator.validateAndCreate(
                        name: fileName,
                        mimeType: "image/png",
                        data: payload.pngData,
                        existing: self.state.pendingAttachments
                    ) {
                    case .success(let att):
                        self.state.pendingAttachments.append(att)
                        if att.isImage {
                            self.renderer.imageCache.insertImageData(att.rawData, forKey: "pending/\(att.id)", maxDimension: 128)
                        }
                        self.state.ambientPointerHovering = true
                        self.state.syncAmbientPillSpring()
                        self.state.composerStatusNote = "Snapped \(payload.appName)"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.8
                        if !self.hasBlockingModalOpen {
                            self.controller.setFocus(.composer)
                        }
                    case .failure(let err):
                        self.state.composerStatusNote = err.localizedDescription
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.2
                    }
                case .failure(let err):
                    self.state.composerStatusNote = err.localizedDescription
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.6
                }
                self.state.markDirty()
                self.requestRender()
            }
        }
        terminalPTY.onOutput = { [weak self] in
            self?.requestRender()
        }
        voiceRecorder.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.state.voiceAudioLevel = level
            self.requestRender()
        }
        voiceRecorder.onStateChange = { [weak self] recording, note in
            guard let self else { return }
            self.state.voiceRecording = recording
            self.state.voiceListeningMode = recording ? .streaming : .idle
            if !recording {
                self.state.voiceAudioLevel = 0
                self.holdToTalkUsingFallbackRecorder = false
            }
            if let note, !note.isEmpty {
                self.state.composerStatusNote = note
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
            } else if !recording && self.state.composerStatusNote == "Listening…" {
                self.state.composerStatusNote = nil
            }
            self.state.syncAmbientPillSpring()
            self.state.markDirty()
            self.requestRender()
        }

        // Wire macOS 26+ native SpeechAnalyzer realtime streaming + local wake-phrase engine
        realtimeVoice.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.state.voiceAudioLevel = level
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onModeChange = { [weak self] mode in
            guard let self else { return }
            self.state.voiceListeningMode = mode
            self.state.voiceRecording = (mode == .streaming)
            if mode != .streaming {
                self.state.voiceAudioLevel = 0
                if self.voiceExpandedAmbientPill {
                    self.voiceExpandedAmbientPill = false
                    self.state.ambientPointerHovering = false
                }
            }
            self.state.syncAmbientPillSpring()
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onLiveTranscript = { [weak self] finalText, volatileText in
            guard let self else { return }
            self.state.voiceLiveFinalText = finalText
            self.state.voiceLiveVolatileText = volatileText
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onStatusChange = { [weak self] note in
            guard let self else { return }
            if let note, !note.isEmpty {
                self.state.composerStatusNote = note
                self.state.composerStatusExpiry = self.state.elapsedTime + 2.5
            } else if self.state.composerStatusNote == "Preparing on-device voice model…"
                        || self.state.composerStatusNote == "Allow Microphone access…" {
                self.state.composerStatusNote = nil
            }
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onWakeTriggered = { [weak self] trailingPrompt in
            guard let self else { return }
            // SECURITY (P1-5): Never dismiss active modal sheets, Command Palette, Settings, or Document Review on wake phrase!
            let scope = KeyboardFocusNavigator.activeScope(state: self.state, commandPalette: self.renderer.commandPalette)
            guard scope == .main, !self.state.voiceModeActive else { return }
            self.voiceOutput.stop(fadeMs: 25)
            if self.state.presentationMode == .osPlane && !self.state.isSummonedTarget {
                self.voiceExpandedAmbientPill = true
                self.state.ambientPointerHovering = true
                self.state.syncAmbientPillSpring()
            } else {
                self.controller.setFocus(.composer)
            }
            self.state.voiceLiveFinalText = ""
            self.state.voiceLiveVolatileText = trailingPrompt
            self.state.composerStatusNote = "Listening…"
            self.state.composerStatusExpiry = self.state.elapsedTime + 2.5
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onCommitTranscript = { [weak self] text, autoSendEligible in
            guard let self else { return }
            self.handleRealtimeVoiceCommit(text: text, autoSendEligible: autoSendEligible)
        }
        realtimeVoice.onVoiceBargeIn = { [weak self] in
            guard let self else { return }
            self.handleVoiceModeBargeIn()
        }
        realtimeVoice.onFallbackRequired = { [weak self] _ in
            guard let self, !self.inHarnessMode else { return }
            let wasHoldToTalk = self.holdToTalkStreamingActive
            self.holdToTalkUsingFallbackRecorder = wasHoldToTalk
            self.toggleLegacyVoiceDictation()
        }
        state.onVoicePreferencesChanged = { [weak self] in
            guard let self, !self.inHarnessMode else { return }
            self.syncWakeWordStandby()
            self.syncHoldToTalkMonitors()
        }
        state.onGesturePreferencesChanged = { [weak self] in
            guard let self, !self.inHarnessMode else { return }
            self.syncFiveFingerGestureController()
        }
        multitouchGesture.onGestureEvent = { [weak self] event in
            self?.handleFiveFingerGesture(event)
        }
        state.onSpeakEntry = { [weak self] entryId, text in
            guard let self, !self.inHarnessMode else { return }
            let sid = self.state.activeSessionId
            let matchedBrief: VoiceBriefEvent? = sid.flatMap { sessionId in
                SuperspaceClient.matchBrief(
                    forEntryId: entryId,
                    in: self.state.entries,
                    briefs: self.savedBriefsBySession[sessionId] ?? []
                )
            }
            if let savedBrief = matchedBrief {
                self.briefPlaybackStatus[savedBrief.id] = .speaking
                self.state.composerStatusNote = "Speaking brief"
                self.state.composerStatusExpiry = self.state.elapsedTime + 2.2
                self.speakAssistantTextWithSyncedCues(
                    text: savedBrief.text,
                    entryId: entryId,
                    sanitize: false,
                    summaryMode: false,
                    preferShowcasing: false,
                    completion: { [weak self] succeeded in
                        guard let self else { return }
                        self.briefPlaybackStatus[savedBrief.id] = succeeded ? .consumed : .failed
                    }
                )
            } else {
                self.state.composerStatusNote = "Reading message text"
                self.state.composerStatusExpiry = self.state.elapsedTime + 2.2
                self.speakAssistantTextWithSyncedCues(
                    text: text,
                    entryId: entryId,
                    sanitize: true,
                    summaryMode: false,
                    preferShowcasing: false
                )
            }
        }
        state.onStopSpeaking = { [weak self] in
            self?.voiceOutput.stop(fadeMs: 25)
        }
        state.onAuditionVoicePersona = { [weak self] persona in
            guard let self, !self.inHarnessMode else { return }
            let sample = "Hi, I'm \(persona.displayName). Ready when you are."
            self.voiceOutput.speak(
                text: sample,
                entryId: "audition-\(persona.rawValue)",
                voice: persona,
                sanitize: false,
                summaryMode: false,
                using: self.client
            )
        }
        state.onTriggerVoicePulse = { [weak self] brief in
            guard let self, !self.inHarnessMode else { return }
            let trimmed = brief.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            self.voiceOutput.speak(
                text: trimmed,
                entryId: "voice-pulse-\(Int(Date().timeIntervalSince1970 * 1000))",
                voice: self.state.voiceReplyPersona,
                sanitize: false,
                summaryMode: false,
                using: self.client
            )
        }
        voiceOutput.onSpeakingStateChanged = { [weak self] isSpeaking, entryId, spokenText in
            guard let self else { return }
            self.state.isSpeakingReply = isSpeaking
            self.state.speakingEntryId = isSpeaking ? entryId : nil
            if isSpeaking {
                // Never let legacy fallback recorder capture assistant TTS playback (echo safety)
                if self.voiceRecorder.isRecording {
                    self.voiceRecorder.cancel()
                    self.legacyVoiceCaptureSessionId = nil
                }
                if let text = spokenText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    self.state.voiceModeLastSpokenText = LivingOrbSpeechCueParser.stripInlineTags(text)
                }
            } else {
                self.voiceModeLastTTSEndedAt = CFAbsoluteTimeGetCurrent()
                self.state.speakingAudioLevel = 0
                self.state.skyOrbAnimator.clearSyncedSpeechCue()
                if self.state.voiceModeActive && !self.state.voiceModeMuted
                    && self.state.livePhase != "working" && self.state.livePhase != "starting"
                    && self.state.pendingRequests.isEmpty {
                    self.scheduleVoiceModeAutoResume(delay: 0.32)
                }
            }
            self.realtimeVoice.setTTSPlaybackActive(isSpeaking, spokenText: spokenText)
            self.state.markDirty()
            self.requestRender()
        }
        voiceOutput.onSpokenTextResolved = { [weak self] actualSpoken in
            guard let self else { return }
            let clean = actualSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                self.state.voiceModeLastSpokenText = clean
            }
            if self.voiceOutput.isSpeaking {
                self.realtimeVoice.setTTSPlaybackActive(true, spokenText: actualSpoken)
            }
            self.state.markDirty()
            self.requestRender()
        }
        voiceOutput.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.state.speakingAudioLevel = level
            if self.state.isSpeakingReply {
                self.requestRender()
            }
        }
        voiceOutput.onStatusNote = { [weak self] note in
            guard let self else { return }
            self.state.composerStatusNote = note
            self.state.composerStatusExpiry = self.state.elapsedTime + 3.2
            self.state.markDirty()
            self.requestRender()
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    deinit {
        shutdown()
    }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    // MARK: - Pure-Metal Caret Blink & WorkspaceHostDelegate Platform Hooks

    /// Returns `true` ONLY when a live blinking insertion caret is visibly drawn on screen
    /// (never for active text selections, 32/64-hex token badges, submitting modals, offscreen fields, or inactive/occluded windows).
    private func hasVisibleBlinkingCaret() -> Bool {
        guard !isWindowOccluded else { return false }
        if let win = window, !win.isKeyWindow { return false }
        if let fid = activeFocusedSecondaryFieldID() {
            if let scene = renderer.lastScene {
                guard let rf = scene.secondaryTextField(fid),
                      !rf.frameRectPt.isEmpty,
                      !rf.caretRectPt.isEmpty else { return false }
            }
            let snap = secondaryEditorSnapshot(for: fid)
            if snap.hasSelection { return false }
            switch fid {
            case .pairHostCode:
                if state.pairHostSheet.isSubmitting { return false }
                let isDigitCells = state.pairHostSheet.codeDigits.count <= PairHostSheetState.maxCodeLength
                    && state.pairHostSheet.codeDigits.allSatisfy { $0.isASCII && $0.isNumber }
                return isDigitCells
            case .pairHostURL:
                return !state.pairHostSheet.isSubmitting
            case .newSessionPrompt, .newSessionFolderSearch:
                return !state.newSessionSheet.isSubmitting
            default:
                return true
            }
        }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard scope == .main else { return false }
        if let scene = renderer.lastScene, scene.composerRectPt.isEmpty { return false }
        return state.composerFocused && !state.composerEditor.hasSelection && !hasBlockingModalOpen && !state.showOrbQuickMenu
    }

    private func ensureCaretBlinkTimerState() {
        if hasVisibleBlinkingCaret() {
            if caretBlinkTimer == nil && !inHarnessMode {
                resetCaretBlinkTimer()
            }
        } else if caretBlinkTimer != nil {
            caretBlinkTimer?.invalidate()
            caretBlinkTimer = nil
            state.caretBlinkVisible = true
        }
    }

    private func resetCaretBlinkTimer() {
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        state.caretBlinkVisible = true
        guard hasVisibleBlinkingCaret(), !inHarnessMode else { return }
        caretBlinkTimer = Timer.scheduledTimer(withTimeInterval: 0.56, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.hasVisibleBlinkingCaret() else {
                self.caretBlinkTimer?.invalidate()
                self.caretBlinkTimer = nil
                self.state.caretBlinkVisible = true
                return
            }
            let activeSecondary = self.activeFocusedSecondaryFieldID()
            let lastEditTime: TimeInterval = {
                if let fid = activeSecondary {
                    return self.secondaryEditorSnapshot(for: fid).lastEditWallTime
                }
                return self.state.composerEditor.lastEditWallTime
            }()
            if CFAbsoluteTimeGetCurrent() - lastEditTime < 0.50 {
                if !self.state.caretBlinkVisible {
                    self.state.caretBlinkVisible = true
                    self.requestRender()
                }
                return
            }
            self.state.caretBlinkVisible.toggle()
            self.requestRender()
        }
    }

    func focusComposer() {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
        state.composerFocused = true
        resetCaretBlinkTimer()
        state.markDirty()
    }

    func blurComposer() {
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        state.caretBlinkVisible = true
        state.composerEditor.unmarkText()
        if state.focusTarget == .composer {
            state.focusTarget = .none
        }
        state.markDirty()
    }

    func submitComposer() {
        _ = submitComposer(fromVoice: false)
    }

    @discardableResult
    private func submitComposer(fromVoice: Bool) -> Bool {
        // SECURITY (P1-4 / P1-5): NEVER submit Composer while Voice Mode, a modal sheet, Command Palette,
        // Orb Quick Menu, Settings, or Document Review owns input!
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard scope == .main, !state.voiceModeActive else { return false }
        state.composerEditor.unmarkText()
        let payload = state.composerEditor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = state.pendingAttachments
        guard !payload.isEmpty || !attachments.isEmpty else { return false }

        // Never allow untrusted repository snippets / review drafts to trigger native app actions.
        let hasStructuredRepoDraft = state.composerContainsRepoCode
            || payload.contains("Review notes:\n- `")
            || payload.contains("```")
        if attachments.isEmpty && !hasStructuredRepoDraft && handleAppWindowIntentIfMatched(for: payload) {
            state.composerEditor.clear()
            state.composerContainsRepoCode = false
            state.composerHeightPt = 44
            resetCaretBlinkTimer()
            state.markDirty()
            requestRender()
            return true
        }

        guard client.sendMessage(text: payload, attachments: attachments, voicePrompt: fromVoice) else {
            // Durable enqueue failed or host has no active session — keep draft, undo stack, and attachments intact.
            state.markDirty()
            return false
        }
        if let reaction = LivingOrbReflex.reaction(forUserPrompt: payload) {
            state.triggerSkyOrbReaction(reaction)
        } else {
            state.evaluateAffect(text: payload, trigger: .userPrompt)
        }
        if fromVoice, let sid = state.activeSessionId {
            activeVoiceTurnSessionId = sid
        }
        for att in attachments {
            renderer.imageCache.remove(forKey: "pending/\(att.id)")
        }
        state.composerEditor.clear()
        state.composerContainsRepoCode = false
        state.composerHeightPt = 44
        resetCaretBlinkTimer()
        state.markDirty()
        return true
    }

    /// Detects explicit voice/chat macOS app intents (e.g. `"open Signal"` or `"tell Alex on Signal ..."`),
    /// immediately bringing the live macOS app window onto the Space stage via ScreenCaptureKit.
    /// Returns `true` for pure open intents so we skip an unnecessary LLM roundtrip.
    @discardableResult
    private func handleAppWindowIntentIfMatched(for prompt: String) -> Bool {
        guard let match = AppWindowIntentMatcher.match(
            prompt: prompt,
            availableWindows: state.availableAppWindows
        ) else {
            return false
        }

        if !inHarnessMode && state.presentationMode == .osPlane && !state.isSummonedTarget {
            controller.handle(action: .toggleSpaceSummon)
        }

        let hadWeb = state.hasWebSlotOpen
        if !state.companionSlots.contains(.appWindow) {
            if state.companionSlots.isEmpty || (state.companionSlots == [.surface] && state.selectedArtifact == nil) {
                state.setPrimarySlot(.appWindow)
            } else if state.companionSlots.count < 2 {
                state.toggleCompanionSlot(.appWindow)
            } else {
                state.setPrimarySlot(.appWindow)
            }
        }
        if let appIdx = state.companionSlots.firstIndex(of: .appWindow) {
            state.activeFullscreenSlotIndex = appIdx
        }
        if hadWeb != state.hasWebSlotOpen {
            state.onWebContentChanged?()
        }
        syncOSRLifecycle()
        syncTerminalLifecycle()

        let targetSize = targetAppWindowSlotSizePt()
            ?? CGSize(width: max(480, bounds.width * 0.50), height: max(360, bounds.height - 60))
        let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale

        let hasPermission = appWindowBridge.refreshPermissionState()
        state.appWindowPermissionGranted = hasPermission

        if !hasPermission {
            appWindowBridge.requestPermission()
            state.composerStatusNote = "Allow Screen Recording to stream \(match.appName) in Space"
            state.composerStatusExpiry = state.elapsedTime + 3.8
        } else if let win = match.window {
            state.selectedAppWindowID = win.windowID
            state.capturedAppWindow = win
            appWindowBridge.startCapture(windowID: win.windowID, targetSizePt: targetSize, scale: scale) { [weak self] captured in
                guard let self else { return }
                self.state.capturedAppWindow = captured
                self.state.selectedAppWindowID = captured?.windowID
                self.state.appWindowPermissionGranted = self.appWindowBridge.permissionGranted
                self.state.markDirty()
                self.requestRender()
            }
            state.composerStatusNote = "Opened \(match.appName) in Space"
            state.composerStatusExpiry = state.elapsedTime + 3.0
        } else {
            appWindowBridge.openAppByName(match.appName, targetSizePt: targetSize, scale: scale) { [weak self] captured in
                guard let self else { return }
                self.state.availableAppWindows = self.appWindowBridge.availableWindowsSnapshot
                self.state.capturedAppWindow = captured
                self.state.selectedAppWindowID = captured?.windowID
                self.state.appWindowPermissionGranted = self.appWindowBridge.permissionGranted
                self.state.markDirty()
                self.requestRender()
            }
            state.composerStatusNote = "Opened \(match.appName) in Space"
            state.composerStatusExpiry = state.elapsedTime + 3.0
        }

        state.markDirty()
        requestRender()
        return match.isPureOpenIntent
    }

    // MARK: - Host <-> Client Mac Device Presence & Remote Present Relay

    private func startClientDeviceHeartbeatLoop() {
        guard !inHarnessMode else { return }
        pushClientDeviceHeartbeat(refreshInstalledApps: true)
        if clientHeartbeatTimer == nil {
            let timer = Timer(timeInterval: 30.0, repeats: true) { [weak self] _ in
                self?.pushClientDeviceHeartbeat(refreshInstalledApps: false)
            }
            RunLoop.main.add(timer, forMode: .common)
            clientHeartbeatTimer = timer
        }
    }

    private func pushClientDeviceHeartbeat(refreshInstalledApps: Bool) {
        guard !inHarnessMode else { return }
        let deviceId = localClientDeviceId
        let deviceName = Host.current().localizedName ?? "Mac"
        let screenPerm = appWindowBridge.refreshPermissionState()
        let activeApp = appWindowBridge.isCapturing ? appWindowBridge.capturedWindow?.appName : nil

        var openSet = Set<String>(ScreenCaptureWindowBridge.listRunningRegularAppNames())
        for win in appWindowBridge.availableWindowsSnapshot where !win.appName.isEmpty {
            openSet.insert(win.appName)
        }
        let openApps = openSet.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }

        if refreshInstalledApps || cachedInstalledApps.isEmpty {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let scanned = ScreenCaptureWindowBridge.listInstalledAppNames()
                DispatchQueue.main.async {
                    guard let self, !self.inHarnessMode else { return }
                    self.cachedInstalledApps = scanned
                    self.client.sendClientHeartbeat(
                        deviceId: deviceId,
                        deviceName: deviceName,
                        canCaptureWindows: true,
                        screenRecordingGranted: screenPerm,
                        openApps: openApps,
                        installedApps: scanned,
                        activeApp: activeApp
                    )
                }
            }
        } else {
            client.sendClientHeartbeat(
                deviceId: deviceId,
                deviceName: deviceName,
                canCaptureWindows: true,
                screenRecordingGranted: screenPerm,
                openApps: openApps,
                installedApps: cachedInstalledApps,
                activeApp: activeApp
            )
        }
    }

    /// Executes a host-relayed `present_client_app` action from a remote agent (e.g. running on Mac Studio)
    /// locally on this MacBook Pro using ScreenCaptureKit, then posts the result back to the host.
    /// Strictly visual presentation only — never synthesizes clicks, typing, or message sends.
    private func handleRemoteClientAction(_ event: ClientActionEvent) {
        guard !inHarnessMode else { return }
        guard event.deviceId == localClientDeviceId else { return }
        guard event.action == "present_app" else { return }
        guard handledClientActionIds.insert(event.actionId).inserted else { return }
        if handledClientActionIds.count > 128 {
            handledClientActionIds.removeAll()
            handledClientActionIds.insert(event.actionId)
        }

        if state.presentationMode == .osPlane && !state.isSummonedTarget {
            controller.handle(action: .toggleSpaceSummon)
        }

        let hadWeb = state.hasWebSlotOpen
        if !state.companionSlots.contains(.appWindow) {
            if state.companionSlots.isEmpty || (state.companionSlots == [.surface] && state.selectedArtifact == nil) {
                state.setPrimarySlot(.appWindow)
            } else if state.companionSlots.count < 2 {
                state.toggleCompanionSlot(.appWindow)
            } else {
                state.setPrimarySlot(.appWindow)
            }
        }
        if let appIdx = state.companionSlots.firstIndex(of: .appWindow) {
            state.activeFullscreenSlotIndex = appIdx
        }
        if hadWeb != state.hasWebSlotOpen {
            state.onWebContentChanged?()
        }
        syncOSRLifecycle()
        syncTerminalLifecycle()

        let targetSize = targetAppWindowSlotSizePt()
            ?? CGSize(width: max(480, bounds.width * 0.50), height: max(360, bounds.height - 60))
        let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale

        let hasPermission = appWindowBridge.refreshPermissionState()
        state.appWindowPermissionGranted = hasPermission

        if !hasPermission {
            appWindowBridge.requestPermission()
            state.composerStatusNote = "Allow Screen Recording to stream \(event.appName) in Space"
            state.composerStatusExpiry = state.elapsedTime + 4.0
            state.markDirty()
            requestRender()
            client.sendClientActionResult(
                actionId: event.actionId,
                ok: true,
                status: "permission_required",
                appName: event.appName
            )
            return
        }

        state.composerStatusNote = "Opening \(event.appName) in Space…"
        state.composerStatusExpiry = state.elapsedTime + 3.0
        state.markDirty()
        requestRender()

        appWindowBridge.openAppByName(event.appName, targetSizePt: targetSize, scale: scale) { [weak self] captured in
            guard let self else { return }
            self.state.availableAppWindows = self.appWindowBridge.availableWindowsSnapshot
            self.state.appWindowPermissionGranted = self.appWindowBridge.permissionGranted

            if let captured {
                self.state.capturedAppWindow = captured
                self.state.selectedAppWindowID = captured.windowID
                if event.focus {
                    self.appWindowBridge.focusCapturedApp()
                }
                self.state.composerStatusNote = "Presented \(captured.appName) in Space"
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                self.state.markDirty()
                self.requestRender()
                self.pushClientDeviceHeartbeat(refreshInstalledApps: false)
                self.client.sendClientActionResult(
                    actionId: event.actionId,
                    ok: true,
                    status: "presented",
                    appName: captured.appName
                )
            } else {
                let installed = ScreenCaptureWindowBridge.resolveInstalledAppURL(named: event.appName) != nil
                let status = installed ? "error" : "not_found"
                let errMsg = installed
                    ? (self.appWindowBridge.statusNote.isEmpty ? "Launched \(event.appName), but no capturable window appeared." : self.appWindowBridge.statusNote)
                    : "\(event.appName) is not installed on \(Host.current().localizedName ?? "this Mac")."
                self.state.composerStatusNote = errMsg
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.8
                self.state.markDirty()
                self.requestRender()
                self.client.sendClientActionResult(
                    actionId: event.actionId,
                    ok: false,
                    status: status,
                    appName: event.appName,
                    error: errMsg
                )
            }
        }
    }

    func prefillComposer(_ text: String) {
        state.composerEditor.setText(text, selectEnd: true, recordUndo: true)
        controller.setFocus(.composer)
        resetCaretBlinkTimer()
        state.markDirty()
    }

    func syncPresentationMode(summoning: Bool) {
        let wantOpaque = (state.presentationMode == .window) || (state.spaceSummonSpring.position >= 0.995)
        if metalLayer.isOpaque != wantOpaque {
            metalLayer.isOpaque = wantOpaque
        }
        if state.presentationMode == .osPlane {
            if summoning {
                spaceSurfaceController.willSummonOSPlane()
            } else {
                controller.setFocus(.none)
                spaceSurfaceController.didCollapseToAmbientSky()
            }
        }
        spaceSurfaceController.sync(state: state, scene: renderer.lastScene, inHarnessMode: inHarnessMode)
        state.markDirty()
        requestRender()
        if !inHarnessMode {
            syncHoldToTalkMonitors()
            syncWakeWordStandby()
            syncFiveFingerGestureController()
        }
    }

    func copyToClipboard(_ text: String) {
        pasteboardForEditing.clearContents()
        pasteboardForEditing.setString(text, forType: .string)
    }

    func openExternalURL(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func toggleVoiceRecording() {
        toggleVoiceDictation()
    }

    func enterVoiceMode() {
        voiceModeActionGen &+= 1
        cancelVoiceModeTimers()
        voiceOutput.stop(fadeMs: 25)
        // Suspend passive wake-word standby while dedicated Voice Mode owns the microphone
        realtimeVoice.stopStandbyWake()
        if voiceRecorder.isRecording {
            voiceRecorder.cancel()
        }
        state.voiceLiveFinalText = ""
        state.voiceLiveVolatileText = ""
        state.voiceModeLastSpokenText = nil
        state.voiceModePendingPromptCaption = nil
        state.voiceModeMuted = false
        voiceModeInterruptSessionId = nil
        voiceModeInterruptPendingSettlementSessionId = nil
        voiceModeInterruptCompletions.removeAll(keepingCapacity: true)
        voiceModePendingSend = nil
        voiceModeUtteranceSessionId = state.activeSessionId
        legacyVoiceCaptureSessionId = nil
        voiceModeTurnInterrupted = false
        voiceModeLastPromptWasShowcase = false
        voiceModeInterruptedHeardExcerpt = nil
        voiceModeApprovalTarget = nil
        resetVoiceModeStreamingTTS()
        voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0
        prevLivePhaseForVoiceMode = state.livePhase
        // Mark pre-existing assistant entries as already read so entering Voice Mode never replays old history
        for e in state.entries where e.kind == "assistant" {
            voiceModeSpokenEntryIds.insert(e.id)
        }
        if !inHarnessMode && state.presentationMode == .osPlane && !state.isSummonedTarget {
            controller.handle(action: .toggleSpaceSummon)
        }
        guard !inHarnessMode else {
            state.markDirty()
            requestRender()
            return
        }
        // Start continuous full-duplex listening immediately (even if a query is already running so user can speak to interrupt!)
        if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
            if !voiceOutput.isSpeaking && !legacyVoiceTranscribing {
                toggleLegacyVoiceDictation()
            }
        }
        state.markDirty()
        requestRender()
    }

    func exitVoiceMode() {
        voiceModeActionGen &+= 1
        cancelVoiceModeTimers()
        voiceModeInterruptSessionId = nil
        voiceModeInterruptPendingSettlementSessionId = nil
        voiceModeInterruptCompletions.removeAll(keepingCapacity: true)
        voiceModePendingSend = nil
        state.voiceModePendingPromptCaption = nil
        voiceModeUtteranceSessionId = nil
        legacyVoiceCaptureSessionId = nil
        voiceModeTurnInterrupted = false
        voiceModeLastPromptWasShowcase = false
        voiceModeInterruptedHeardExcerpt = nil
        voiceModeApprovalTarget = nil
        resetVoiceModeStreamingTTS()
        state.skyOrbAnimator.clearChoreography()
        if realtimeVoice.mode == .streaming {
            realtimeVoice.cancelStreaming()
        }
        if voiceRecorder.isRecording {
            voiceRecorder.cancel()
        }
        voiceOutput.stop(fadeMs: 40)
        state.voiceLiveFinalText = ""
        state.voiceLiveVolatileText = ""
        syncWakeWordStandby()
        state.markDirty()
        requestRender()
    }

    func toggleVoiceModeMute() {
        cancelVoiceModeTimers()
        if voiceOutput.isSpeaking {
            // Instant manual barge-in: capture what was actually heard aloud before cutting speech,
            // suppress remaining streamed sentences for this turn, interrupt any ongoing working turn, & listen!
            captureInterruptedHeardExcerptIfSpeaking()
            voiceOutput.stop(fadeMs: 20)
            resetVoiceModeStreamingTTS()
            state.skyOrbAnimator.clearChoreography()
            state.voiceModeLastSpokenText = nil
            voiceModeTurnInterrupted = true
            if state.pendingRequests.isEmpty && state.livePendingCount == 0,
               (state.livePhase == "working" || state.livePhase == "starting"),
               let sid = state.activeSessionId, !sid.isEmpty {
                interruptOngoingVoiceModeTurn(sessionId: sid)
            }
            state.voiceModeMuted = false
            voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0
            if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                if !voiceRecorder.isRecording && !legacyVoiceTranscribing {
                    toggleLegacyVoiceDictation()
                }
            }
            state.markDirty()
            requestRender()
            return
        }
        if !state.voiceModeMuted {
            state.voiceModeMuted = true
            if realtimeVoice.mode == .streaming {
                // Always finalize & commit on mute so a short query spoken right before muting
                // (even before the first transcript callback hits main) is NEVER discarded!
                // Empty silence commits cleanly as a no-op.
                realtimeVoice.stopAndCommit()
            } else if voiceRecorder.isRecording {
                // Stop & finalize legacy fallback recorder (result routes to Voice Mode commit)
                toggleLegacyVoiceDictation()
            }
            state.markDirty()
            requestRender()
            return
        }
        state.voiceModeMuted = false
        if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
            if !voiceRecorder.isRecording {
                toggleLegacyVoiceDictation()
            }
        }
        state.markDirty()
        requestRender()
    }

    func performCompanionHaptic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }

    func handleVoiceModeOrbTap() {
        cancelVoiceModeTimers()
        if voiceOutput.isSpeaking {
            // Manual orb-tap barge-in: capture actually heard text, stop speaking, interrupt active turn, & listen
            captureInterruptedHeardExcerptIfSpeaking()
            voiceOutput.stop(fadeMs: 20)
            resetVoiceModeStreamingTTS()
            state.skyOrbAnimator.clearChoreography()
            state.voiceModeLastSpokenText = nil
            voiceModeTurnInterrupted = true
            if state.pendingRequests.isEmpty && state.livePendingCount == 0,
               (state.livePhase == "working" || state.livePhase == "starting"),
               let sid = state.activeSessionId, !sid.isEmpty {
                interruptOngoingVoiceModeTurn(sessionId: sid)
            }
            state.voiceModeMuted = false
            voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0
            if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                if !voiceRecorder.isRecording && !legacyVoiceTranscribing {
                    toggleLegacyVoiceDictation()
                }
            }
            state.markDirty()
            requestRender()
            return
        }
        if realtimeVoice.mode == .streaming && state.hasLiveVoiceTranscript {
            // Immediate send without waiting for silence timeout; keep continuous mic hot
            realtimeVoice.commitContinuousUtteranceNow()
            state.markDirty()
            requestRender()
            return
        }
        if (state.livePhase == "working" || state.livePhase == "starting") && state.pendingRequests.isEmpty {
            // Explicitly interrupt ongoing query and keep mic hot for the next spoken prompt
            if let sid = state.activeSessionId, !sid.isEmpty {
                interruptOngoingVoiceModeTurn(sessionId: sid)
            }
            state.voiceModeMuted = false
            _ = startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true)
            state.markDirty()
            requestRender()
            return
        }
        if state.voiceModeMuted {
            state.voiceModeMuted = false
            if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                if !voiceRecorder.isRecording {
                    toggleLegacyVoiceDictation()
                }
            }
        } else if realtimeVoice.mode == .streaming {
            state.voiceModeMuted = true
            realtimeVoice.stopAndCommit()
        } else if voiceRecorder.isRecording {
            state.voiceModeMuted = true
            toggleLegacyVoiceDictation()
        } else {
            state.voiceModeMuted = false
            if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                toggleLegacyVoiceDictation()
            }
        }
        state.markDirty()
        requestRender()
    }

    /// Invoked the millisecond real non-echo user speech starts during continuous Voice Mode:
    /// cuts TTS playback in <20ms, cancels non-essential timers, invalidates stale briefs, and
    /// interrupts any ongoing agent turn (unless an actionable approval/question is waiting!).
    /// Preserves any already-committed `voiceModePendingSend` until a replacement utterance actually commits.
    private func handleVoiceModeBargeIn() {
        guard state.voiceModeActive else { return }
        voiceModeAutoResumeWorkItem?.cancel()
        voiceModeAutoResumeWorkItem = nil
        voiceModeFallbackSpeakWorkItem?.cancel()
        voiceModeFallbackSpeakWorkItem = nil
        voiceModeUtteranceSessionId = state.activeSessionId
        voiceModeDecisionTargetAtSpeechStart = state.lastVoiceModeVisibleDecisionTarget
        if let sid = state.activeSessionId, let pending = state.pendingRequests.first {
            voiceModeApprovalTarget = (sessionId: sid, requestId: pending.requestId, revision: pending.revision)
        } else {
            voiceModeApprovalTarget = nil
        }
        voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0
        if voiceOutput.isSpeaking {
            captureInterruptedHeardExcerptIfSpeaking()
        }
        resetVoiceModeStreamingTTS()
        state.skyOrbAnimator.clearChoreography()
        if voiceOutput.isSpeaking {
            voiceOutput.stop(fadeMs: 20)
        }
        state.voiceModeLastSpokenText = nil
        // Defer server-side session interruption until speech is classified as a replacement prompt
        // (so Voice Pulse read-only commands like "brief me" or "show proof" NEVER kill a working agent!).
        state.markDirty()
        requestRender()
    }

    /// Coalesces concurrent interrupts for the same active session so rapid speech + commit
    /// never fires duplicate HTTP interrupts or races on a single shared boolean.
    private func interruptOngoingVoiceModeTurn(sessionId sid: String, completion: ((Bool) -> Void)? = nil) {
        // Re-check approval safety right before issuing an interrupt (prevents canceling newly arrived approvals)
        guard state.pendingRequests.isEmpty && state.livePendingCount == 0 else {
            completion?(false)
            return
        }
        voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0
        voiceModeTurnInterrupted = true
        voiceModeFallbackSpeakWorkItem?.cancel()
        voiceModeFallbackSpeakWorkItem = nil

        if voiceModeInterruptSessionId == sid {
            if let completion {
                voiceModeInterruptCompletions.append(completion)
            }
            return
        }
        // HTTP interrupt already succeeded for this session and we are awaiting SSE idle settlement
        if voiceModeInterruptPendingSettlementSessionId == sid {
            completion?(true)
            return
        }
        let superseded = voiceModeInterruptCompletions
        voiceModeInterruptSessionId = sid
        voiceModeInterruptPendingSettlementSessionId = sid
        if let completion {
            voiceModeInterruptCompletions = [completion]
        } else {
            voiceModeInterruptCompletions.removeAll(keepingCapacity: true)
        }
        for cb in superseded {
            cb(false)
        }
        client.interruptSession(sessionId: sid) { [weak self] ok in
            guard let self, self.voiceModeInterruptSessionId == sid else { return }
            let callbacks = self.voiceModeInterruptCompletions
            self.voiceModeInterruptSessionId = nil
            self.voiceModeInterruptCompletions.removeAll(keepingCapacity: true)
            if !ok {
                self.voiceModeInterruptPendingSettlementSessionId = nil
            }
            for cb in callbacks {
                cb(ok)
            }
        }
    }

    private func cancelVoiceModeTimers() {
        voiceModeAutoResumeWorkItem?.cancel()
        voiceModeAutoResumeWorkItem = nil
        voiceModeFallbackSpeakWorkItem?.cancel()
        voiceModeFallbackSpeakWorkItem = nil
        voiceModePendingSendWorkItem?.cancel()
        voiceModePendingSendWorkItem = nil
    }

    private func scheduleVoiceModeAutoResume(delay: TimeInterval) {
        voiceModeAutoResumeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  !self.inHarnessMode,
                  self.state.voiceModeActive,
                  !self.state.voiceModeMuted,
                  self.realtimeVoice.mode != .streaming,
                  !self.voiceRecorder.isRecording,
                  self.state.pendingRequests.isEmpty else { return }
            self.voiceModeUtteranceSessionId = self.state.activeSessionId
            if !self.startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                if !self.voiceOutput.isSpeaking && !self.legacyVoiceTranscribing {
                    self.toggleLegacyVoiceDictation()
                }
            }
            self.state.markDirty()
            self.requestRender()
        }
        voiceModeAutoResumeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func flushPendingVoiceModeSendIfMatching(expectedGen: UInt64) {
        guard let pending = voiceModePendingSend,
              pending.gen == expectedGen,
              pending.gen == voiceModeActionGen,
              state.voiceModeActive,
              state.activeSessionId == pending.sessionId else { return }
        // Re-check approval safety before flushing a queued voice send!
        guard state.pendingRequests.isEmpty && state.livePendingCount == 0 else {
            voiceModePendingSend = nil
            state.voiceModePendingPromptCaption = nil
            voiceModePendingSendWorkItem?.cancel()
            voiceModePendingSendWorkItem = nil
            state.composerStatusNote = "Resolve the pending request first"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.markDirty()
            requestRender()
            return
        }
        voiceModePendingSend = nil
        state.voiceModePendingPromptCaption = nil
        voiceModePendingSendWorkItem?.cancel()
        voiceModePendingSendWorkItem = nil
        // Mark any partial assistant replies from the interrupted turn as consumed so fallback TTS never speaks them
        for e in state.entries where e.kind == "assistant" {
            voiceModeSpokenEntryIds.insert(e.id)
        }
        submitVoiceModePrompt(pending.text, targetSessionId: pending.sessionId)
    }

    private func submitVoiceModePrompt(_ text: String, targetSessionId: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        voiceModeTurnInterrupted = false
        voiceModeInterruptPendingSettlementSessionId = nil
        voiceModeLastPromptWasShowcase = LivingOrbReflex.isShowcaseRequest(trimmed)
        resetVoiceModeStreamingTTS()
        voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0
        if handleAppWindowIntentIfMatched(for: trimmed) {
            state.markDirty()
            requestRender()
            return
        }
        let heardExcerpt: String? = {
            guard let captured = voiceModeInterruptedHeardExcerpt,
                  captured.sessionId == targetSessionId else { return nil }
            return captured.text
        }()
        voiceModeInterruptedHeardExcerpt = nil
        voiceModeApprovalTarget = nil
        // Preserve any typed draft & attachments in the regular chat composer (`clearComposer: false`)
        guard client.sendMessage(
            text: trimmed,
            attachments: [],
            voicePrompt: true,
            voiceMode: true,
            interruptedAfterSpoken: heardExcerpt,
            clearComposer: false,
            targetSessionId: targetSessionId
        ) else {
            state.markDirty()
            requestRender()
            return
        }
        if let reaction = LivingOrbReflex.reaction(forUserPrompt: trimmed) {
            state.triggerSkyOrbReaction(reaction)
        } else {
            state.evaluateAffect(text: trimmed, trigger: .userPrompt)
        }
        activeVoiceTurnSessionId = targetSessionId
        voiceModeUserPromptAwaitingStartSessionId = targetSessionId
        state.markDirty()
        requestRender()
    }

    private func captureInterruptedHeardExcerptIfSpeaking() {
        guard let sid = state.activeSessionId, !sid.isEmpty else { return }
        var heard = voiceModeSpokenSentencesThisTurn
        // Only include the currently playing item if its audio has actually played >= 0.25s (never pre-synthesis seed text!)
        if let cur = voiceModeCurrentItemText,
           voiceModeCurrentItemStartedAt > 0,
           (CFAbsoluteTimeGetCurrent() - voiceModeCurrentItemStartedAt) >= 0.25 {
            heard.append(cur)
        }
        let joined = heard.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { return }
        let excerpt = joined.count > 180 ? String(joined.suffix(180)) : joined
        voiceModeInterruptedHeardExcerpt = (sessionId: sid, text: excerpt)
    }

    private func resetVoiceModeStreamingTTS() {
        voiceModeStreamExtractor.reset()
        voiceModeStreamSpokeThisTurn = false
        voiceModeStreamedBlockPrefixes.removeAll(keepingCapacity: true)
        voiceModeSpokenSentencesThisTurn.removeAll(keepingCapacity: true)
        voiceModeCurrentItemText = nil
        voiceModeCurrentItemStartedAt = 0
        voiceModeStreamTurnGen &+= 1
    }

    /// Streams newly completed assistant sentences immediately into `VoiceOutputEngine` while the LLM is
    /// still generating, attaching real-time audio-locked Living Glass Orb cues to each spoken beat.
    private func enqueueVoiceModeStreamedSentences(_ sentences: [String], entryId: String?) {
        guard !sentences.isEmpty, state.voiceModeActive, !inHarnessMode else { return }
        let preferShowcase = voiceModeLastPromptWasShowcase
        var items: [VoiceOutputEngine.SpeechSequenceItem] = []
        for sentence in sentences {
            let parsed = LivingOrbSpeechCueParser.parse(from: sentence, preferShowcasing: preferShowcase)
            if !parsed.segments.isEmpty {
                for seg in parsed.segments {
                    items.append(VoiceOutputEngine.SpeechSequenceItem(
                        text: seg.spokenText,
                        cue: seg.cue,
                        sanitize: false
                    ))
                }
            } else {
                let clean = LivingOrbSpeechCueParser.stripInlineTags(sentence)
                if !clean.isEmpty {
                    items.append(VoiceOutputEngine.SpeechSequenceItem(
                        text: clean,
                        cue: nil,
                        sanitize: false
                    ))
                }
            }
        }
        guard !items.isEmpty else { return }

        let streamGen = voiceModeStreamTurnGen
        if !voiceModeStreamSpokeThisTurn, let firstText = items.first?.text, !firstText.isEmpty {
            state.voiceModeLastSpokenText = firstText
            realtimeVoice.setTTSPlaybackActive(true, spokenText: firstText)
        }
        voiceModeStreamSpokeThisTurn = true
        voiceModeFallbackSpeakWorkItem?.cancel()
        voiceModeFallbackSpeakWorkItem = nil

        voiceOutput.enqueueStreamingItems(
            items,
            entryId: entryId,
            voice: state.voiceReplyPersona,
            using: client,
            onItemStart: { [weak self] _, item in
                guard let self, self.voiceModeStreamTurnGen == streamGen else { return }
                let now = CFAbsoluteTimeGetCurrent()
                if let prev = self.voiceModeCurrentItemText, self.voiceModeCurrentItemStartedAt > 0 {
                    self.voiceModeSpokenSentencesThisTurn.append(prev)
                    if self.voiceModeSpokenSentencesThisTurn.count > 24 {
                        self.voiceModeSpokenSentencesThisTurn.removeFirst(self.voiceModeSpokenSentencesThisTurn.count - 24)
                    }
                }
                self.voiceModeCurrentItemText = item.text
                self.voiceModeCurrentItemStartedAt = now
                self.state.voiceModeLastSpokenText = item.text
                self.realtimeVoice.setTTSPlaybackActive(true, spokenText: item.text)
                if let cue = item.cue {
                    self.state.skyOrbAnimator.setSyncedSpeechCue(cue)
                } else if !self.voiceModeLastPromptWasShowcase {
                    self.state.skyOrbAnimator.clearSyncedSpeechCue()
                }
                self.state.markDirty()
                self.requestRender()
            },
            completion: { [weak self] _ in
                guard let self, self.voiceModeStreamTurnGen == streamGen else { return }
                self.state.skyOrbAnimator.clearSyncedSpeechCue()
                if self.state.livePhase == "idle" {
                    self.voiceModeLastPromptWasShowcase = false
                }
                self.state.markDirty()
                self.requestRender()
            }
        )
    }

    /// Flushes any unspoken tail sentences immediately as finalized assistant entries arrive over SSE.
    private func handleVoiceModeAssistantEntriesAppended(sessionId: String, newAssistants: [ChatEntry]) {
        guard !inHarnessMode,
              state.voiceModeActive,
              sessionId == state.activeSessionId,
              !voiceModeTurnInterrupted,
              voiceModePendingSend == nil,
              state.pendingRequests.isEmpty,
              !state.hasLiveVoiceTranscript else { return }

        for entry in newAssistants {
            guard !voiceModeSpokenEntryIds.contains(entry.id) else { continue }
            voiceModeSpokenEntryIds.insert(entry.id)
            let trimmed = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let blockPrefix = String(trimmed.prefix(32))

            if voiceModeStreamExtractor.matchesActiveBlock(trimmed) {
                // Finalization of the currently active streaming block: flush only its unspoken tail & reset!
                let remaining = voiceModeStreamExtractor.flushTail(from: trimmed)
                voiceModeStreamExtractor.reset()
                voiceModeStreamedBlockPrefixes.insert(blockPrefix)
                if !remaining.isEmpty {
                    enqueueVoiceModeStreamedSentences(remaining, entryId: entry.id)
                }
            } else if !voiceModeStreamedBlockPrefixes.contains(blockPrefix) {
                // Unstreamed block (e.g. short complete entry emitted without livePartialText, or late-arriving block):
                // speak via a local extractor WITHOUT disturbing an active newer block's streaming cursor!
                var localExtractor = VoiceStreamingSentenceExtractor()
                let sentences = localExtractor.flushTail(from: trimmed)
                voiceModeStreamedBlockPrefixes.insert(blockPrefix)
                if !sentences.isEmpty {
                    enqueueVoiceModeStreamedSentences(sentences, entryId: entry.id)
                }
            }
        }
    }

    /// Speaks assistant text, automatically using real-time audio-locked orb cue synchronization
    /// whenever the reply contains inline `[orb:...]` tags or walks through multiple Living Glass
    /// modes / Companion face emotes.
    private func speakAssistantTextWithSyncedCues(
        text: String,
        entryId: String?,
        sanitize: Bool,
        summaryMode: Bool,
        preferShowcasing: Bool,
        completion: (@MainActor @Sendable (Bool) -> Void)? = nil
    ) {
        let parsed = LivingOrbSpeechCueParser.parse(from: text, preferShowcasing: preferShowcasing)
        if parsed.shouldUseSyncedPlayback {
            let items = parsed.segments.map { seg in
                VoiceOutputEngine.SpeechSequenceItem(
                    text: seg.spokenText,
                    cue: seg.cue,
                    sanitize: false
                )
            }
            if let firstText = items.first?.text, !firstText.isEmpty {
                state.voiceModeLastSpokenText = firstText
                realtimeVoice.setTTSPlaybackActive(true, spokenText: firstText)
            }
            voiceOutput.speakSequence(
                items: items,
                entryId: entryId,
                voice: state.voiceReplyPersona,
                using: client,
                onItemStart: { [weak self] _, item in
                    guard let self else { return }
                    self.state.voiceModeLastSpokenText = item.text
                    self.realtimeVoice.setTTSPlaybackActive(true, spokenText: item.text)
                    if let cue = item.cue {
                        self.state.skyOrbAnimator.setSyncedSpeechCue(cue)
                    }
                    self.state.markDirty()
                    self.requestRender()
                },
                completion: { [weak self] succeeded in
                    if let self {
                        self.state.skyOrbAnimator.clearSyncedSpeechCue()
                        self.voiceModeLastPromptWasShowcase = false
                        self.state.markDirty()
                        self.requestRender()
                    }
                    completion?(succeeded)
                }
            )
            return
        }

        let cleanText = LivingOrbSpeechCueParser.stripInlineTags(text)
        voiceOutput.speak(
            text: cleanText,
            entryId: entryId,
            voice: state.voiceReplyPersona,
            sanitize: sanitize,
            summaryMode: summaryMode,
            using: client,
            completion: completion
        )
    }

    func shutdownOSR() {
        // Non-blocking teardown when the user explicitly toggles OSR off.
        osrBridge.stop()
    }

    func runActiveSwiftUIPreview() {
        syncSwiftUISizeAndAppearance()
        switch state.swiftuiPreviewMode {
        case .artifact:
            guard let art = state.activeSwiftUIArtifact, state.isSwiftUIArtifactApproved(art) else { return }
            let digest = SwiftUISourceExtractor.contentDigest(art.content)
            let runKey = SwiftUISourceExtractor.artifactRunKey(artifactId: art.id, revision: art.revision, contentDigest: digest)
            swiftuiBridge.compileAndRunMacOS(runKey: runKey, source: art.content, title: art.title)
        case .projectPreview:
            if let pid = state.selectedSwiftUIProjectPreviewId,
               state.swiftuiPendingPackageBuildPreviewId != pid {
                selectSwiftUIProjectPreview(pid, confirmedPackageBuild: true)
            }
        case .simulator:
            if let udid = state.selectedSimulatorUDID {
                selectSwiftUISimulator(udid)
            }
        case .macApp:
            // Strict human-authorization gate: Mac App targets ONLY build/run via explicit `.buildAndRunMacApp` clicks.
            break
        }
    }

    func selectSwiftUIProjectPreview(_ id: String, confirmedPackageBuild: Bool) {
        guard let item = state.swiftuiProjectPreviews.first(where: { $0.id == id }) else { return }
        if item.platformHint == .ios {
            swiftuiBridge.stopAll(clearTexture: true)
            return
        }

        // Gate Xcode schemes and SwiftPM targets behind explicit human confirmation on BOTH local and remote hosts.
        if item.requiresProjectBuildConfirmation &&
            (!confirmedPackageBuild || !state.isSwiftPMTargetApproved(for: item)) {
            state.swiftuiPendingPackageBuildPreviewId = id
            swiftuiBridge.stopAll(clearTexture: true)
            state.markDirty()
            return
        }

        // Remote Tailscale host:
        // - For multi-module Xcode workspaces/projects or SwiftPM targets: compile & stream live interactive
        //   Retina frames from the paired host Mac where the repository and build caches live!
        // - For standalone `.swift` files with no project/package: fetch source and compile locally in Seatbelt.
        if client.isTailnetHost {
            state.swiftuiIsRemoteHost = true
            guard let sid = state.activeSessionId else { return }
            syncSwiftUISizeAndAppearance()
            let runKey = SwiftUISourceExtractor.projectPreviewRunKey(workspaceKey: sid, previewId: item.id)
            if item.requiresProjectBuildConfirmation {
                let buildKind = item.isXcodeBuildTarget ? "xcode" : "swiftpm"
                let container = item.xcodeWorkspace ?? item.xcodeProject ?? item.packageRoot
                let scheme = item.xcodeScheme ?? item.moduleName
                swiftuiBridge.startRemoteHostPreview(
                    runKey: runKey,
                    client: client,
                    sessionId: sid,
                    previewId: item.id,
                    title: item.title,
                    expectedBuildKind: buildKind,
                    expectedContainer: container,
                    expectedScheme: scheme,
                    targetLabel: item.buildTargetLabel
                )
                return
            }
            client.fetchSwiftUIPreviewSource(sessionId: sid, relativePath: item.relativePath) { [weak self] src in
                guard let self,
                      self.state.activeSessionId == sid,
                      self.state.selectedSwiftUIProjectPreviewId == item.id else { return }
                guard let src, !src.isEmpty else {
                    self.state.composerStatusNote = "Could not fetch \(item.relativePath) from host"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.5
                    self.state.markDirty()
                    return
                }
                self.swiftuiBridge.compileAndRunMacOS(
                    runKey: runKey,
                    source: src,
                    title: item.title,
                    previewIndex: item.previewIndex,
                    declarationKind: item.kind,
                    declarationName: item.declarationName
                )
            }
            return
        }

        // Revalidate workspace boundary locally using O_NOFOLLOW_ANY + F_GETPATH before reading any file.
        guard let workspaceRoot = state.activeSessionCwd, !workspaceRoot.isEmpty,
              let (src, validatedRoot, validatedPkgRoot) = Self.readBoundedLocalSwiftFile(
                  filePath: item.filePath,
                  packageRoot: item.packageRoot,
                  withinWorkspace: workspaceRoot
              ) else {
            state.composerStatusNote = "Blocked: \(item.relativePath) is outside the active workspace or unreadable"
            state.composerStatusExpiry = state.elapsedTime + 3.5
            state.markDirty()
            return
        }

        // Verify affirmative approval against the FINAL canonical resolved target paths (post-symlink resolution!)
        let rootPrefix = validatedRoot.hasSuffix("/") ? validatedRoot : (validatedRoot + "/")
        var validatedXcodeWs: String? = nil
        if let ws = item.xcodeWorkspace, !ws.isEmpty {
            let wsReal = URL(fileURLWithPath: ws).resolvingSymlinksInPath().path
            guard wsReal == validatedRoot || wsReal.hasPrefix(rootPrefix) else {
                state.composerStatusNote = "Blocked: .xcworkspace escapes active workspace"
                state.composerStatusExpiry = state.elapsedTime + 3.5
                state.markDirty()
                return
            }
            validatedXcodeWs = wsReal
        }
        var validatedXcodeProj: String? = nil
        if let proj = item.xcodeProject, !proj.isEmpty {
            let projReal = URL(fileURLWithPath: proj).resolvingSymlinksInPath().path
            guard projReal == validatedRoot || projReal.hasPrefix(rootPrefix) else {
                state.composerStatusNote = "Blocked: .xcodeproj escapes active workspace"
                state.composerStatusExpiry = state.elapsedTime + 3.5
                state.markDirty()
                return
            }
            validatedXcodeProj = projReal
        }
        let hostOrigin = state.hostURL.absoluteString
        if let container = validatedXcodeWs ?? validatedXcodeProj {
            let scheme = item.xcodeScheme ?? item.buildTargetLabel ?? ""
            let canonicalKey = WorkspaceState.xcodeTargetApprovalKey(hostOrigin: hostOrigin, containerPath: container, scheme: scheme)
            guard confirmedPackageBuild && state.approvedSwiftPMPackageTargets.contains(canonicalKey) else {
                state.swiftuiPendingPackageBuildPreviewId = id
                swiftuiBridge.stopAll(clearTexture: true)
                state.markDirty()
                return
            }
        } else if let canonicalPkg = validatedPkgRoot, let mod = item.moduleName, !mod.isEmpty {
            let canonicalApprovalKey = WorkspaceState.swiftpmTargetApprovalKey(hostOrigin: hostOrigin, packageRoot: canonicalPkg, moduleName: mod)
            guard confirmedPackageBuild && state.approvedSwiftPMPackageTargets.contains(canonicalApprovalKey) else {
                state.swiftuiPendingPackageBuildPreviewId = id
                swiftuiBridge.stopAll(clearTexture: true)
                state.markDirty()
                return
            }
        }

        syncSwiftUISizeAndAppearance()
        let wsKey = state.activeSessionId ?? validatedRoot
        let runKey = SwiftUISourceExtractor.projectPreviewRunKey(workspaceKey: wsKey, previewId: item.id)
        swiftuiBridge.compileAndRunMacOS(
            runKey: runKey,
            source: src,
            title: item.title,
            previewIndex: item.previewIndex,
            declarationKind: item.kind,
            declarationName: item.declarationName,
            workspaceRoot: validatedRoot,
            packageRoot: validatedPkgRoot,
            moduleName: item.moduleName,
            xcodeWorkspace: validatedXcodeWs,
            xcodeProject: validatedXcodeProj,
            xcodeScheme: item.xcodeScheme,
            xcodeTarget: item.xcodeTarget
        )
    }

    /// Revalidates regular-file status, size cap (<= 1 MiB), symlink safety (`O_NOFOLLOW_ANY`),
    /// and opened-descriptor canonical path containment (`F_GETPATH`) within `workspaceRoot`.
    private static func readBoundedLocalSwiftFile(
        filePath: String,
        packageRoot: String?,
        withinWorkspace workspaceRoot: String
    ) -> (source: String, validatedWorkspaceRoot: String, validatedPackageRoot: String?)? {
        let rootReal = URL(fileURLWithPath: workspaceRoot).resolvingSymlinksInPath().path
        let fileReal = URL(fileURLWithPath: filePath).resolvingSymlinksInPath().path
        let rootPrefix = rootReal.hasSuffix("/") ? rootReal : (rootReal + "/")
        guard fileReal == rootReal || fileReal.hasPrefix(rootPrefix) else { return nil }

        // O_NOFOLLOW_ANY (0x20000000 on Darwin) rejects symlinks in ANY path component, preventing TOCTOU symlink swaps.
        let noFollowAny: Int32 = 0x20000000
        let fd = Darwin.open(fileReal, O_RDONLY | noFollowAny)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= 1024 * 1024 else {
            return nil
        }

        // Verify the opened descriptor's kernel-resolved path still resides strictly inside `rootReal`.
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &pathBuf) != -1 else { return nil }
        let openedPath = String(cString: pathBuf)
        guard openedPath == rootReal || openedPath.hasPrefix(rootPrefix) else { return nil }

        var validatedPkg: String? = nil
        if let pkg = packageRoot, !pkg.isEmpty {
            let pkgReal = URL(fileURLWithPath: pkg).resolvingSymlinksInPath().path
            guard pkgReal == rootReal || pkgReal.hasPrefix(rootPrefix) else { return nil }
            validatedPkg = pkgReal
        }

        var data = Data(count: Int(st.st_size))
        let ok: Bool = data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var total = 0
            while total < rawBuf.count {
                let n = Darwin.read(fd, base.advanced(by: total), rawBuf.count - total)
                if n > 0 { total += n }
                else if n == 0 { break }
                else if errno == EINTR { continue }
                else { return false }
            }
            return total == rawBuf.count
        }
        guard ok, let src = String(data: data, encoding: .utf8) else { return nil }
        return (src, rootReal, validatedPkg)
    }

    func refreshLocalSwiftUISimulators() {
        if client.isTailnetHost {
            client.fetchSwiftUISimulators()
            return
        }
        swiftuiBridge.listLocalSimulators { [weak self] sims in
            guard let self else { return }
            self.state.swiftuiSimulators = sims
            self.state.markDirty()
        }
    }

    func selectSwiftUISimulator(_ udid: String) {
        syncSwiftUISizeAndAppearance()
        let dev = state.swiftuiSimulators.first(where: { $0.udid == udid })
        let name = dev?.name ?? "iOS Simulator"
        let osVer = dev?.osVersion ?? ""
        let runKey = SwiftUISourceExtractor.simulatorRunKey(udid: udid)
        if client.isTailnetHost {
            swiftuiBridge.startRemoteSimulatorStream(
                runKey: runKey,
                client: client,
                udid: udid,
                deviceName: name
            )
            return
        }
        swiftuiBridge.attachSimulatorCapture(runKey: runKey, udid: udid, deviceName: name, osVersion: osVer)
    }

    func sendSwiftUISimulatorButton(_ name: String) {
        swiftuiBridge.sendSimulatorButton(name)
    }

    func setSwiftUISimulatorAppearance(lightMode: Bool) {
        swiftuiBridge.updateAppearance(lightMode: lightMode, force: true)
    }

    func buildAndRunMacApp(packageDir: String, targetName: String) {
        let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        let sizePt = renderer.lastScene?.swiftuiTextureViewportRectPt?.size
            ?? renderer.lastScene?.swiftuiSlotRectPt?.size
            ?? CGSize(width: max(480, bounds.width * 0.48), height: max(360, bounds.height - 96))
        swiftuiBridge.liveMacAppRunner.buildAndRun(
            packageDir: packageDir,
            targetName: targetName,
            workspaceRoot: state.activeSessionCwd,
            targetSizePt: sizePt,
            scale: scale
        )
    }

    func stopMacApp() {
        swiftuiBridge.liveMacAppRunner.stop()
    }

    func stopSwiftUIPreview() {
        swiftuiBridge.stopAll(clearTexture: true)
    }

    func captureSwiftUISimulatorScreenshot(_ udid: String) {
        let initSessionId = state.activeSessionId
        let handleShot: (Data?) -> Void = { [weak self] data in
            guard let self else { return }
            // Bind delayed screenshot completion to the initiating session & simulator selection!
            guard self.state.activeSessionId == initSessionId,
                  self.state.selectedSimulatorUDID == udid else { return }
            guard let png = data, !png.isEmpty else {
                self.state.composerStatusNote = "Could not capture Simulator screenshot"
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                self.state.markDirty()
                return
            }
            let devName = self.state.swiftuiSimulators.first(where: { $0.udid == udid })?.name ?? "Simulator"
            let safeName = devName.replacingOccurrences(of: " ", with: "-").lowercased() + ".png"
            switch AttachmentValidator.validateAndCreate(
                name: safeName,
                mimeType: "image/png",
                data: png,
                existing: self.state.pendingAttachments
            ) {
            case .success(let att):
                self.state.pendingAttachments.append(att)
                if att.isImage {
                    self.renderer.imageCache.insertImageData(att.rawData, forKey: "pending/\(att.id)", maxDimension: 128)
                }
                self.state.composerStatusNote = "Attached \(devName) frame to composer"
                self.state.composerStatusExpiry = self.state.elapsedTime + 2.8
                self.controller.setFocus(.composer)
            case .failure(let err):
                self.state.composerStatusNote = err.localizedDescription
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
            }
            self.state.markDirty()
        }
        if client.isTailnetHost {
            client.captureRemoteSimulatorScreenshot(udid: udid, completion: handleShot)
        } else {
            swiftuiBridge.captureSimulatorScreenshot(udid: udid, completion: handleShot)
        }
    }

    func sendSwiftUIDiagnosticsToAgent() {
        let diags: [SwiftUICompileDiagnostic]
        let fallbackNote: String
        let targetTitle: String
        switch state.swiftuiPreviewMode {
        case .artifact:
            diags = swiftuiBridge.diagnostics
            fallbackNote = swiftuiBridge.statusNote
            targetTitle = state.activeSwiftUIArtifact?.title ?? "SwiftUI Artifact"
        case .projectPreview:
            diags = swiftuiBridge.diagnostics
            fallbackNote = swiftuiBridge.statusNote
            targetTitle = state.swiftuiProjectPreviews.first(where: { $0.id == state.selectedSwiftUIProjectPreviewId })?.title ?? "SwiftUI Preview"
        case .simulator:
            diags = swiftuiBridge.diagnostics
            fallbackNote = swiftuiBridge.statusNote
            targetTitle = state.swiftuiSimulators.first(where: { $0.udid == state.selectedSimulatorUDID })?.name ?? "iOS Simulator"
        case .macApp:
            diags = state.macAppBuildDiagnostics
            fallbackNote = state.macAppRawErrorOutput.isEmpty ? state.macAppStatusNote : state.macAppRawErrorOutput
            targetTitle = state.selectedMacAppTarget?.name ?? "Mac App"
        }
        let lines = diags.prefix(6).map { "Line \($0.line):\($0.column) [\($0.severity)]: \($0.message)" }
        let body = lines.isEmpty ? fallbackNote : lines.joined(separator: "\n")
        let prompt = "Fix this Swift build error in \(targetTitle):\n```\n\(body)\n```"
        prefillComposer(prompt)
    }

    private func syncSwiftUISizeAndAppearance() {
        let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        if let vp = renderer.lastScene?.swiftuiTextureViewportRectPt ?? renderer.lastScene?.swiftuiSlotRectPt {
            swiftuiBridge.updateViewport(sizePt: vp.size, scale: scale)
        }
        swiftuiBridge.updateAppearance(lightMode: state.effectiveSwiftUIPreviewLightMode)
    }

    func selectPreviewURL(_ url: URL) {
        userRequestedPreviewPort = true
        syncOSRLifecycle()
        if osrBridge.isRunning {
            osrBridge.loadURL(url.absoluteString, contentKey: "preview:\(url.absoluteString)")
        }
    }

    func notifyWebSlotResized(_ size: CGSize) {
        let scale = Double(backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale)
        let slotsAnimating = state.slotPresenceSprings.values.contains { !$0.isSettled }
        let settleNow = !isWindowLiveResizing && activeResizeDivider == nil && !pinchActive && !slotsAnimating && state.expansionSpring.isSettled
        osrBridge.updateViewportSize(
            widthPt: Int(size.width.rounded()),
            heightPt: Int(size.height.rounded()),
            scale: scale,
            immediate: settleNow
        )
    }

    func notifyTerminalGridResized(cols: Int, rows: Int) {
        terminalPTY.resize(cols: cols, rows: rows)
        if client.isTailnetHost {
            remoteTerminal?.resize(cols: cols, rows: rows)
        }
    }

    func resetTerminalSession() {
        state.terminalScrollLines = 0
        if client.isTailnetHost {
            remoteTerminal?.close()
            remoteTerminalSessionId = nil
            renderer.isRemoteTerminalConnected = false
            renderer.remoteTerminalStatusLabel = nil
            terminalPTY.emulator.reset()
            if state.companionSlots.contains(.terminal) {
                DispatchQueue.main.async { [weak self] in
                    self?.syncTerminalLifecycle()
                }
            }
        } else if terminalPTY.isRunning {
            let cwd = state.activeSessionCwd ?? NSHomeDirectory()
            terminalPTY.restart(cwd: cwd)
        } else {
            terminalPTY.emulator.reset()
        }
    }

    func openPairingSheet() {
        window?.makeFirstResponder(self)
    }

    func openNewSessionSheet() {
        window?.makeFirstResponder(self)
    }

    func startResizeDivider(_ divider: String) {
        activeResizeDivider = divider
        NSCursor.resizeLeftRight.set()
    }

    func removePendingAttachment(id: String) {
        renderer.imageCache.remove(forKey: "pending/\(id)")
    }

    func insertChatImageData(_ data: Data, sessionId: String, imageKey: String) {
        renderer.imageCache.insertImageData(data, forKey: "\(sessionId)/\(imageKey)", maxDimension: 1024)
        state.markDirty()
    }

    func makeWorkspaceFirstResponder() {
        if window?.firstResponder !== self {
            window?.makeFirstResponder(self)
        }
    }

    func chatViewportHeightPt() -> Float {
        let colH = Float(renderer.lastScene?.chatColumnRectPt.height ?? bounds.height)
        return max(80, colH - Float(state.composerHeightPt) - 88)
    }

    // MARK: - Multimodal Attachments (Paste & Drag-and-Drop)

    private func addPendingAttachments(_ added: [PendingAttachment], error: String?) {
        if !added.isEmpty {
            state.pendingAttachments.append(contentsOf: added)
            for att in added where att.isImage {
                renderer.imageCache.insertImageData(att.rawData, forKey: "pending/\(att.id)", maxDimension: 128)
            }
        }
        if let err = error, !err.isEmpty {
            state.composerStatusNote = err
            state.composerStatusExpiry = state.elapsedTime + 3.8
        } else if !added.isEmpty {
            state.composerStatusNote = added.count == 1
                ? "Attached \(added[0].name)"
                : "Attached \(added.count) files"
            state.composerStatusExpiry = state.elapsedTime + 2.5
        }
        state.markDirty()
    }

    private func tryPasteAttachmentsFromGeneralPasteboard() -> Bool {
        let res = AttachmentDropHelper.extractFromPasteboard(NSPasteboard.general, existing: state.pendingAttachments)
        if !res.added.isEmpty || res.error != nil {
            addPendingAttachments(res.added, error: res.error)
            return true
        }
        return false
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if sender.draggingPasteboard.availableType(from: AttachmentDropHelper.supportedDragTypes) != nil {
            return .copy
        }
        return []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let res = AttachmentDropHelper.extractFromDraggingInfo(sender, existing: state.pendingAttachments)
        if !res.added.isEmpty || res.error != nil {
            addPendingAttachments(res.added, error: res.error)
        }
        return !res.added.isEmpty
    }

    // MARK: - View Lifecycle & Strictly On-Demand OSR / Terminal PTY

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            windowCloseObserver = nil
        }
        if let occ = windowOcclusionObserver {
            NotificationCenter.default.removeObserver(occ)
            windowOcclusionObserver = nil
        }
        if let scr = windowScreenObserver {
            NotificationCenter.default.removeObserver(scr)
            windowScreenObserver = nil
        }
        if let mv = windowMoveObserver {
            NotificationCenter.default.removeObserver(mv)
            windowMoveObserver = nil
        }
        if let startResize = windowWillStartLiveResizeObserver {
            NotificationCenter.default.removeObserver(startResize)
            windowWillStartLiveResizeObserver = nil
        }
        if let endResize = windowDidEndLiveResizeObserver {
            NotificationCenter.default.removeObserver(endResize)
            windowDidEndLiveResizeObserver = nil
        }
        if let keyObs = windowDidBecomeKeyObserver {
            NotificationCenter.default.removeObserver(keyObs)
            windowDidBecomeKeyObserver = nil
        }
        isWindowLiveResizing = false
        needsSynchronousResizeDraw = false
        metalLayer.presentsWithTransaction = false

        guard let win = window else {
            spaceSurfaceController.detachWindow()
            caretBlinkTimer?.invalidate()
            caretBlinkTimer = nil
            menuBarHideTimer?.invalidate()
            menuBarHideTimer = nil
            menuBarClockTimer?.invalidate()
            menuBarClockTimer = nil
            stopDisplayLink()
            teardownHoldToTalkMonitors()
            realtimeVoice.shutdown()
            voiceRecorder.cancel()
            osrBridge.stop()
            appWindowBridge.stopCapture()
            swiftuiBridge.stopAll(clearTexture: false)
            terminalPTY.stop()
            remoteTerminal?.stop()
            remoteTerminal = nil
            remoteTerminalSessionId = nil
            renderer.isRemoteTerminalConnected = false
            renderer.remoteTerminalStatusLabel = nil
            return
        }

        syncMetalLayerGeometry()
        win.makeFirstResponder(self)
        isWindowOccluded = !win.occlusionState.contains(.visible)
        metalLayer.isOpaque = (state.presentationMode == .window)

        spaceSurfaceController.attach(
            window: win,
            contentView: self,
            onGlobalHotkey: { [weak self] in
                guard let self, !self.inHarnessMode else { return }
                self.controller.handle(action: .toggleSpaceSummon)
            },
            onPendingTransitionCompleted: { [weak self] in
                guard let self, !self.inHarnessMode else { return }
                self.syncPresentationMode(summoning: self.state.isSummonedTarget)
            },
            onFullScreenExitFailed: { [weak self] in
                guard let self, !self.inHarnessMode else { return }
                if self.state.presentationMode == .osPlane {
                    self.controller.handle(action: .setPresentationMode(.window))
                }
            }
        )
        if let displayKey = SpaceSurfaceController.displayKey(for: win.screen ?? NSScreen.main) {
            state.setActiveDisplayKey(displayKey)
        }

        // Strictly on-demand: do NOT eagerly boot Chromium OSR or PTY unless those slots are open!
        syncOSRLifecycle()
        syncTerminalLifecycle()

        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            self?.shutdown()
        }

        windowOcclusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            guard let self, let w = self.window else { return }
            let occluded = !w.occlusionState.contains(.visible)
            self.isWindowOccluded = occluded
            // Never pause CADisplayLink on a SkyLight SLSSpace overlay (WindowServer can report
            // !visible for custom SLSSpace windows even while frontmost on screen).
            let isOSSpaceOverlay = (self.state.presentationMode == .osPlane)
            if occluded && !self.inHarnessMode && !isOSSpaceOverlay {
                self.displayLink?.isPaused = true
                self.state.isDisplaySuspended = true
                self.ensureCaretBlinkTimerState()
            } else {
                self.ensureCaretBlinkTimerState()
                self.requestRender()
            }
        }

        windowDidBecomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.ensureCaretBlinkTimerState()
            self.requestRender()
        }

        windowScreenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            guard let self, let currentWindow = self.window else { return }
            if let displayKey = SpaceSurfaceController.displayKey(for: currentWindow.screen ?? NSScreen.main) {
                self.state.setActiveDisplayKey(displayKey)
            }
            self.startDisplayLink()
            self.preSizeOSRForTargetLayout(immediate: true)
            self.syncAppWindowTargetSize()
            self.invalidateIMECoordinatesIfComposing()
            self.state.markDirty()
        }

        windowMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            self?.invalidateIMECoordinatesIfComposing()
        }

        windowWillStartLiveResizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willStartLiveResizeNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            self?.beginLiveResize()
        }

        windowDidEndLiveResizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didEndLiveResizeNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            self?.endLiveResize()
        }

        lastCommittedExpansionTarget = state.expansionSpring.target
        startDisplayLink()
        startMenuBarClockTimer()
    }

    /// Completes OS Space / DisplayLink activation cleanly AFTER `NSWindow` is ordered on screen.
    func activateAfterLaunch() {
        spaceSurfaceController.sync(state: state, scene: renderer.lastScene, inHarnessMode: inHarnessMode)
        if displayLink == nil {
            startDisplayLink()
        } else {
            displayLink?.isPaused = false
            state.isDisplaySuspended = false
        }
        state.markDirty()
        requestRender()
        if !inHarnessMode {
            state.affectDirector.prewarm()
            syncHoldToTalkMonitors()
            syncWakeWordStandby()
            syncFiveFingerGestureController()
            startClientDeviceHeartbeatLoop()
            // Quietly pre-populate capturable macOS windows ONLY if permission is already granted
            // (never triggers an unsolicited macOS Screen Recording prompt on launch).
            if CGPreflightScreenCaptureAccess() {
                state.appWindowPermissionGranted = true
                state.onRefreshAppWindows?()
            } else {
                state.appWindowPermissionGranted = false
            }
        }
    }

    private func startMenuBarClockTimer() {
        menuBarClockTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            self?.state.refreshMenuBarClock()
        }
        timer.tolerance = 2.0
        menuBarClockTimer = timer
    }

    @discardableResult
    private func syncMetalLayerGeometry() -> (sizePt: CGSize, scale: CGFloat, pxW: Int, pxH: Int) {
        let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        let sizePt = bounds.size
        let pxW = max(4, Int((sizePt.width * scale).rounded()))
        let pxH = max(4, Int((sizePt.height * scale).rounded()))
        let needsScale = abs(metalLayer.contentsScale - scale) > 0.0001
        let needsSize = Int(metalLayer.drawableSize.width) != pxW || Int(metalLayer.drawableSize.height) != pxH
        if needsScale || needsSize {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if needsScale {
                metalLayer.contentsScale = scale
            }
            if needsSize {
                metalLayer.drawableSize = CGSize(width: pxW, height: pxH)
            }
            CATransaction.commit()
        }
        return (sizePt, scale, pxW, pxH)
    }

    private func beginLiveResize() {
        guard !isWindowLiveResizing else { return }
        isWindowLiveResizing = true
        if !inHarnessMode {
            metalLayer.presentsWithTransaction = true
        }
    }

    private func endLiveResize() {
        let wasResizing = isWindowLiveResizing || metalLayer.presentsWithTransaction
        isWindowLiveResizing = false
        metalLayer.presentsWithTransaction = false
        guard wasResizing else { return }
        syncMetalLayerGeometry()
        preSizeOSRForTargetLayout(immediate: true)
        syncAppWindowTargetSize()
        state.markDirty()
        requestRender()
    }

    override func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        beginLiveResize()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        endLiveResize()
    }

    private func invalidateIMECoordinatesIfComposing() {
        guard hasMarkedText() else { return }
        inputContext?.invalidateCharacterCoordinates()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if window != nil {
            syncMetalLayerGeometry()
            if !inHarnessMode && bounds.width >= 1 && bounds.height >= 1 {
                needsSynchronousResizeDraw = true
                needsDisplay = true
            }
            preSizeOSRForTargetLayout(immediate: true)
            syncAppWindowTargetSize()
            invalidateIMECoordinatesIfComposing()
            state.markDirty()
            requestRender()
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        syncMetalLayerGeometry()
        let sizeChanged = abs(newSize.width - oldSize.width) > 0.01 || abs(newSize.height - oldSize.height) > 0.01
        if sizeChanged && !inHarnessMode && window != nil && newSize.width >= 1 && newSize.height >= 1 {
            needsSynchronousResizeDraw = true
            needsDisplay = true
        }
        if sizeChanged {
            invalidateIMECoordinatesIfComposing()
        }
        let resizingLive = isWindowLiveResizing || inLiveResize
        preSizeOSRForTargetLayout(immediate: !resizingLive)
        syncAppWindowTargetSize()
        state.markDirty()
    }

    override func layout() {
        super.layout()
        syncMetalLayerGeometry()
    }

    override func updateLayer() {
        guard !inHarnessMode, window != nil, bounds.width >= 1, bounds.height >= 1 else { return }
        let resizingLive = isWindowLiveResizing || inLiveResize
        guard resizingLive || needsSynchronousResizeDraw else { return }
        needsSynchronousResizeDraw = false
        let prevTransaction = metalLayer.presentsWithTransaction
        if !prevTransaction {
            metalLayer.presentsWithTransaction = true
        }
        renderSingleFrame(now: CACurrentMediaTime(), synchronousTransaction: true)
        if !resizingLive && !prevTransaction {
            metalLayer.presentsWithTransaction = false
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    func shutdown() {
        state.affectDirector.shutdown()
        multitouchGesture.stop(restoreSystemGestures: !inHarnessMode)
        if let obs = windowCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            windowCloseObserver = nil
        }
        if let occ = windowOcclusionObserver {
            NotificationCenter.default.removeObserver(occ)
            windowOcclusionObserver = nil
        }
        if let scr = windowScreenObserver {
            NotificationCenter.default.removeObserver(scr)
            windowScreenObserver = nil
        }
        if let mv = windowMoveObserver {
            NotificationCenter.default.removeObserver(mv)
            windowMoveObserver = nil
        }
        if let startResize = windowWillStartLiveResizeObserver {
            NotificationCenter.default.removeObserver(startResize)
            windowWillStartLiveResizeObserver = nil
        }
        if let endResize = windowDidEndLiveResizeObserver {
            NotificationCenter.default.removeObserver(endResize)
            windowDidEndLiveResizeObserver = nil
        }
        if let keyObs = windowDidBecomeKeyObserver {
            NotificationCenter.default.removeObserver(keyObs)
            windowDidBecomeKeyObserver = nil
        }
        isWindowLiveResizing = false
        needsSynchronousResizeDraw = false
        metalLayer.presentsWithTransaction = false
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        menuBarHideTimer?.invalidate()
        menuBarHideTimer = nil
        menuBarClockTimer?.invalidate()
        menuBarClockTimer = nil
        clientHeartbeatTimer?.invalidate()
        clientHeartbeatTimer = nil
        spaceSurfaceController.shutdown()
        stopDisplayLink()
        attentionNotifier.clearBadge()
        teardownHoldToTalkMonitors()
        cancelVoiceModeTimers()
        realtimeVoice.shutdown()
        voiceOutput.stop(fadeMs: 0)
        voiceRecorder.cancel()
        osrBridge.stopForProcessExit()
        swiftuiBridge.stopAll(clearTexture: true)
        appWindowBridge.stopCapture()
        terminalPTY.stop()
        remoteTerminal?.stop()
        remoteTerminal = nil
        remoteTerminalSessionId = nil
        renderer.isRemoteTerminalConnected = false
        renderer.remoteTerminalStatusLabel = nil
    }

    private func targetSlotSizePt(for targetKind: CompanionSlotKind) -> CGSize? {
        let slots: [CompanionSlotKind] = state.companionSlots.isEmpty ? [.surface] : Array(state.companionSlots.prefix(2))
        guard let slotIdx = slots.firstIndex(of: targetKind) else { return nil }

        let W = Float(max(1, bounds.width))
        let H = Float(max(1, bounds.height))
        let fsIdx = max(0, min(state.activeFullscreenSlotIndex, slots.count - 1))

        if state.expansionSpring.target >= 0.5 && fsIdx == slotIdx {
            return CGSize(width: CGFloat(W), height: CGFloat(H))
        }

        let totalPresence = Float(slots.count)
        let effectiveSlotReserve: Float = 260 + min(1.0, max(0.0, totalPresence - 1.0)) * 220
        let sidebarW = max(168, min(state.sidebarWidthPt, W * 0.28))
        let remainingW = max(520, W - sidebarW)
        let ratio = max(0.26, min(0.62, state.chatSplitRatio))
        let chatTargetW = max(290, min(remainingW - effectiveSlotReserve, remainingW * ratio))

        let safeTopPt: Float = max(0, state.safeArea.top)
        let safeBottomPt: Float = max(0, state.safeArea.bottom)
        let hasNotchBand = (state.safeArea.top >= 24 && state.safeArea.topCutoutRectPt.width > 20)
        let nonNotchMenuPush: Float = hasNotchBand ? 0.0 : (Float(clamp01(state.menuBarRevealSpring.target)) * 30.0)

        var companionBoxes: [LayoutBox] = []
        companionBoxes.reserveCapacity(slots.count)
        for i in 0..<slots.count {
            companionBoxes.append(LayoutBox(
                id: "slot-\(i)",
                minWidth: 210,
                flexGrow: 1.0,
                flexShrink: 1.0
            ))
        }

        let rootBox = LayoutBox(
            id: "root",
            axis: .horizontal,
            gap: 0,
            align: .stretch,
            children: [
                LayoutBox(id: "sidebar", width: sidebarW, minWidth: 168, flexGrow: 0, flexShrink: 0),
                LayoutBox(
                    id: "chat",
                    width: chatTargetW,
                    minWidth: 290,
                    maxWidth: max(320, remainingW - 260),
                    flexGrow: 0,
                    flexShrink: 1.0
                ),
                LayoutBox(
                    id: "companions",
                    axis: .horizontal,
                    gap: 12,
                    padding: EdgeInsets(top: 14 + safeTopPt + nonNotchMenuPush, right: 14, bottom: 14 + safeBottomPt, left: 10),
                    align: .stretch,
                    minWidth: 250,
                    flexGrow: 1.0,
                    flexShrink: 1.0,
                    children: companionBoxes
                )
            ]
        )
        let resolved = FlexLayout.compute(rootBox, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)))
        if let rect = resolved.rect(for: "slot-\(slotIdx)") {
            return CGSize(width: max(200, rect.width), height: max(200, rect.height))
        }
        return targetKind == .web
            ? renderer.lastScene?.webSlotRectPt?.size
            : renderer.lastScene?.appWindowSlotRectPt?.size
    }

    /// Computes the exact settled `.web` viewport size in points for the committed layout target
    /// (`bounds.size` when fullscreen target is committed, or settled FlexLayout split rect otherwise).
    /// Enables Frame-0 Target-Size Pre-Sizing so Chromium reflows asynchronously during the ~250ms
    /// spring flight instead of waiting ~1s for `expansionSpring.isSettled`.
    private func targetWebSlotSizePt() -> CGSize? {
        guard let raw = targetSlotSizePt(for: .web) else { return nil }
        if state.webPreviewViewportMode == .iphone {
            return CGSize(
                width: min(WebPreviewViewportMode.iPhoneViewportWidthPt, raw.width),
                height: raw.height
            )
        }
        return raw
    }

    private func targetAppWindowSlotSizePt() -> CGSize? {
        targetSlotSizePt(for: .appWindow)
    }

    private func syncAppWindowTargetSize() {
        if state.companionSlots.contains(.swiftui) {
            syncSwiftUISizeAndAppearance()
        }
        guard appWindowBridge.isCapturing, state.hasAppWindowSlotOpen, let targetSize = targetAppWindowSlotSizePt() else { return }
        let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        appWindowBridge.updateTargetSize(widthPt: targetSize.width, heightPt: targetSize.height, scale: scale)
    }

    private func preSizeOSRForTargetLayout(immediate: Bool) {
        guard osrBridge.isRunning, state.hasWebSlotOpen, let targetSize = targetWebSlotSizePt() else { return }
        let scale = Double(backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale)
        osrBridge.updateViewportSize(
            widthPt: Int(targetSize.width.rounded()),
            heightPt: Int(targetSize.height.rounded()),
            scale: scale,
            immediate: immediate
        )
    }

    /// Starts Chromium OSR lazily ONLY when a `.web` companion slot is open; schedules 20s idle teardown otherwise.
    func syncOSRLifecycle() {
        if state.hasWebSlotOpen {
            let targetSize = targetWebSlotSizePt() ?? renderer.lastScene?.webSlotRectPt?.size
            let initW = max(320, Int((targetSize?.width ?? bounds.width * 0.50).rounded()))
            let initH = max(280, Int((targetSize?.height ?? (bounds.height - 60)).rounded()))
            let scale = Double(backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale)
            osrBridge.ensureStarted(widthPt: initW, heightPt: initH, scale: scale)
            syncWebContent()
        } else {
            state.webSlotFocused = false
            osrBridge.scheduleIdleShutdown(afterSeconds: 20.0)
        }
    }

    /// Starts either the zero-latency local `forkpty` shell (localhost) or a host-owned remote
    /// Tailscale PTY (`RemoteTerminalClient` over `https://*.ts.net`) lazily ONLY when `.terminal` is open.
    func syncTerminalLifecycle() {
        if state.companionSlots.contains(.terminal) {
            if client.isTailnetHost {
                if terminalPTY.isRunning {
                    terminalPTY.stop()
                }
                if remoteTerminal == nil {
                    let apiClient = self.client
                    if let remote = try? RemoteTerminalClient(
                        baseURL: apiClient.baseURL,
                        keyProvider: { [weak apiClient] in apiClient?.currentVerifiedSecret() }
                    ) {
                        remote.onOutput = { [weak self] data in
                            self?.terminalPTY.feedRemoteOutput(data)
                        }
                        remote.onStateChange = { [weak self] label in
                            guard let self else { return }
                            self.renderer.isRemoteTerminalConnected = self.remoteTerminal?.isConnected ?? false
                            self.renderer.remoteTerminalStatusLabel = label
                            self.state.markDirty()
                        }
                        self.remoteTerminal = remote
                    }
                }
                let desiredSid = state.activeSessionId
                if remoteTerminalSessionId != desiredSid || remoteTerminal?.activeTerminalId == nil {
                    let grid = controller.currentTerminalGridSize
                    remoteTerminalSessionId = desiredSid
                    remoteTerminal?.open(sessionId: desiredSid, cols: grid.cols, rows: grid.rows)
                }
            } else {
                if let remote = remoteTerminal {
                    remote.stop()
                    remoteTerminal = nil
                    remoteTerminalSessionId = nil
                    renderer.isRemoteTerminalConnected = false
                    renderer.remoteTerminalStatusLabel = nil
                }
                if !terminalPTY.isRunning {
                    let cwd = state.activeSessionCwd ?? NSHomeDirectory()
                    terminalPTY.start(cwd: cwd)
                }
            }
        } else {
            state.terminalFocused = false
            if let remote = remoteTerminal {
                remote.close()
                remoteTerminalSessionId = nil
                renderer.isRemoteTerminalConnected = false
                renderer.remoteTerminalStatusLabel = nil
            }
        }
    }

    private func updatePreviewIntent(forAction action: HitAction) {
        switch action {
        case .activatePreviewPort:
            userRequestedPreviewPort = true
        case .selectArtifact(let aid):
            if let art = state.spaceArtifacts.first(where: { $0.id == aid }),
               (art.kind == "visual" || art.kind == "preview") {
                userRequestedPreviewPort = false
            }
        default:
            break
        }
    }

    private func updatePreviewIntent(forPaletteCommand cmd: PaletteCommandID) {
        switch cmd {
        case .activatePreviewPort:
            userRequestedPreviewPort = true
        case .selectArtifact(let aid), .openArtifactFullscreen(let aid):
            if let art = state.spaceArtifacts.first(where: { $0.id == aid }),
               (art.kind == "visual" || art.kind == "preview") {
                userRequestedPreviewPort = false
            }
        default:
            break
        }
    }

    private static func fnv1a64(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(hash, radix: 16)
    }

    func syncWebContent() {
        guard osrBridge.isRunning else { return }
        let light = state.lightModeTarget

        // 1. Explicit user-requested live preview port takes top priority while active
        if userRequestedPreviewPort,
           let origin = state.previewStatus.origin, !origin.isEmpty,
           state.previewStatus.activePort != nil {
            osrBridge.loadURL(origin, contentKey: "preview:\(origin)")
            return
        }

        // 2. Selected "visual" HTML/Canvas/SVG Space artifact (shared visual-sandbox.mjs contract; ignores title/timestamp churn)
        if let art = state.selectedArtifact, art.kind == "visual" {
            lastSyncedArtifactId = art.id
            let contentHash = Self.fnv1a64(art.content)
            let appTag = art.appearance ?? "auto"
            let policyKey = "artifact:\(art.id):\(art.interactive ? 1 : 0)"
            let themeKey = (art.appearance == "custom") ? "custom" : (light ? "1" : "0")
            let contentKey = "\(policyKey):\(appTag):\(contentHash):\(themeKey)"
            let sameVisualContent = (
                lastSyncedVisualKey?.id == art.id &&
                lastSyncedVisualKey?.interactive == art.interactive &&
                lastSyncedVisualKey?.appearance == appTag &&
                lastSyncedVisualKey?.contentHash == contentHash
            )
            // Theme-only toggle on an interactive `system` visual updates CSS vars live without reloading JS state!
            if sameVisualContent && art.interactive && art.appearance != "custom" {
                if osrBridge.updateVisualTheme(lightMode: light, artifactPolicyKey: policyKey, contentKey: contentKey) {
                    return
                }
            }
            lastSyncedVisualKey = (art.id, art.interactive, appTag, contentHash)
            osrBridge.loadVisual(
                rawHtml: art.content,
                interactive: art.interactive,
                appearance: art.appearance,
                lightMode: light,
                artifactPolicyKey: policyKey,
                contentKey: contentKey
            )
            return
        }
        lastSyncedVisualKey = nil

        // 3. Selected "preview" Space artifact
        if let art = state.selectedArtifact, art.kind == "preview" {
            lastSyncedArtifactId = art.id
            let trimmedURL = art.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedURL.hasPrefix("http://") || trimmedURL.hasPrefix("https://") {
                osrBridge.loadURL(trimmedURL, contentKey: "preview-art:\(art.id):\(trimmedURL)")
                return
            } else if let origin = state.previewStatus.origin, !origin.isEmpty, state.previewStatus.activePort != nil {
                osrBridge.loadURL(origin, contentKey: "preview:\(origin)")
                return
            }
        }

        // 4. Active live preview dev server origin
        if let origin = state.previewStatus.origin, !origin.isEmpty, state.previewStatus.activePort != nil {
            osrBridge.loadURL(origin, contentKey: "preview:\(origin)")
            return
        }

        // 5. Latest inline visual HTML block from the active chat thread (strictly static)
        if let vis = state.inlineVisualHTML {
            let contentHash = Self.fnv1a64(vis.html)
            osrBridge.loadVisual(
                rawHtml: vis.html,
                interactive: false,
                appearance: nil,
                lightMode: light,
                contentKey: "inline:\(vis.html.count):\(contentHash):\(light ? 1 : 0)"
            )
            return
        }

        // 6. Built-in calm static fallback surface
        osrBridge.loadHTML(
            ChromiumOSRBridge.builtInInteractiveHTML,
            contentKey: "builtin-live-web-stress",
            interactive: true
        )
    }

    private func webSlotRectPt() -> CGRect? {
        renderer.lastScene?.webSlotRectPt
    }

    private func slotKindAndRect(at pt: CGPoint) -> (index: Int, kind: CompanionSlotKind, rect: CGRect)? {
        renderer.lastScene?.slotKindAndRect(
            at: pt,
            slots: state.companionSlots,
            activeFullscreenSlotIndex: state.activeFullscreenSlotIndex
        )
    }

    // MARK: - 120Hz ProMotion DisplayLink & True Damage-Driven 0Hz Idle Suspension

    func startDisplayLink() {
        stopDisplayLink()
        let proxy = WeakDisplayLinkProxy(target: self)
        let link = self.displayLink(target: proxy, selector: #selector(WeakDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
        state.isDisplaySuspended = false
        lastFrameTimestamp = CACurrentMediaTime()
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    /// Wakes the 120Hz ProMotion `CADisplayLink` in `<1ms` whenever user input, SSE state,
    /// PTY output, resize, or a new Chromium `IOSurface` frame arrives.
    func requestRender() {
        let wake = { [weak self] in
            guard let self else { return }
            guard let link = self.displayLink else {
                if self.window != nil {
                    self.startDisplayLink()
                }
                return
            }
            if link.isPaused {
                link.isPaused = false
                self.state.isDisplaySuspended = false
                self.lastFrameTimestamp = CACurrentMediaTime()
                self.justWokeFromIdle = true
            }
        }
        if Thread.isMainThread {
            wake()
        } else {
            DispatchQueue.main.async(execute: wake)
        }
    }

    /// Zero-lag two-phase 120Hz frame loop:
    /// 1. Synchronize `CAMetalLayer` geometry + safe-area insets BEFORE scene layout.
    /// 2. `renderer.prepareScene(...)` builds the immutable `RenderScene` (pure CPU, 0 state writes).
    /// 3. Apply scroll metrics, AX notifications, and debounced OSR / PTY resize notifications outside GPU encoding.
    /// 4. `renderer.encode(scene: ...)` submits read-only Metal commands (transaction-synchronized during resize).
    func drawFrame(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let geom = syncMetalLayerGeometry()
        // If `updateLayer()` just presented an exact synchronous resize frame inside AppKit's resize
        // `CATransaction` for this exact pixel size, skip a redundant duplicate encode on the same tick
        // without perturbing `lastFrameTimestamp`.
        if !inHarnessMode && onTick == nil && (inLiveResize || isWindowLiveResizing)
            && lastSynchronousResizeSizePx == (geom.pxW, geom.pxH)
            && (now - lastSynchronousRenderTime) < 0.006 {
            return
        }
        renderSingleFrame(now: now, synchronousTransaction: metalLayer.presentsWithTransaction)
    }

    private func renderSingleFrame(now: CFTimeInterval, synchronousTransaction: Bool) {
        let rawDt = lastFrameTimestamp > 0 ? max(0.0, now - lastFrameTimestamp) : (1.0 / 120.0)
        if now > lastFrameTimestamp {
            lastFrameTimestamp = now
        }

        let clampedDt = isRecordingDemo ? (1.0 / 60.0) : max(0.001, min(0.05, rawDt))
        if frameIndex > 2 && !justWokeFromIdle && !synchronousTransaction && rawDt > 0.0005 {
            state.recordTelemetry(frameIntervalMs: rawDt * 1000.0, gpuMs: state.lastGpuTimeMs)
        }
        justWokeFromIdle = false

        state.stepSprings(dt: clampedDt)

        let didAutoScrollSelection = stepTextSelectionAutoScroll(dt: clampedDt)

        // Target-Size Pre-Sizing on Frame 0: the instant `expansionSpring.target` commits to fullscreen
        // or split (via pinch release, `⌘↩`, double-click, or Escape), immediately resize Chromium to
        // the exact final target viewport so it reflows asynchronously during the ~250ms spring flight!
        if !state.expansionSpring.isGestureDriven {
            let committedTarget = state.expansionSpring.target
            if abs(committedTarget - lastCommittedExpansionTarget) > 0.01 {
                lastCommittedExpansionTarget = committedTarget
                preSizeOSRForTargetLayout(immediate: true)
                syncAppWindowTargetSize()
            }
        }

        let capturePath = onTick?(self, frameIndex)

        // Update web provider status snapshot & hardware safe area BEFORE pure `prepareScene`
        // so window resizes/moves across a MacBook Pro notch never lag by a frame.
        state.osrAvailable = osrBridge.isAvailable
        state.osrFramesReceived = osrBridge.frameCount
        state.osrStatusNote = osrBridge.statusNote
        spaceSurfaceController.syncSafeAreaIfNeeded(state: state, inHarnessMode: inHarnessMode)

        let geom = syncMetalLayerGeometry()
        let sizePt = geom.sizePt
        let scale = geom.scale

        // Phase 1: Pure CPU scene preparation (100% pure-Metal composer — zero AppKit overlay!)
        // Pass `selectionDragUpdatePt` as a pure read-only highlight preview while keeping `SceneBuilder`
        // strictly non-mutating, then commit the persistent selection focus cleanly after `prepareScene`.
        var scene = renderer.prepareScene(
            state: state,
            windowW: Float(sizePt.width),
            windowH: Float(sizePt.height),
            scale: Float(scale),
            useNativeOverlayComposer: false,
            appWindowProvider: appWindowBridge,
            selectionDragUpdatePt: didAutoScrollSelection ? lastTextSelectionDragPt : nil
        )
        // Bounded 1-pass reflow convergence when resizing or wrapping changes multi-line composer height,
        // so the capsule & chat viewport never present a 1-frame stale height.
        if abs(state.composerHeightPt - scene.composerDesiredHeightPt) > 0.5 {
            state.composerHeightPt = scene.composerDesiredHeightPt
            scene = renderer.prepareScene(
                state: state,
                windowW: Float(sizePt.width),
                windowH: Float(sizePt.height),
                scale: Float(scale),
                useNativeOverlayComposer: false,
                appWindowProvider: appWindowBridge,
                selectionDragUpdatePt: didAutoScrollSelection ? lastTextSelectionDragPt : nil
            )
        }
        if state.companionSlots.contains(.swiftui) {
            syncSwiftUISizeAndAppearance()
        }
        if didAutoScrollSelection {
            renderer.selection.updateSelection(at: lastTextSelectionDragPt, atlas: renderer.atlas)
        }

        // Sync layout-derived scroll bounds, pure-Metal composer metrics & OS Space / Ambient click-through BEFORE GPU encode
        state.applyScrollMetrics(from: scene)
        let curFocusedSecondary = activeFocusedSecondaryFieldID()
        let curAXFocusId: String = {
            if let fid = curFocusedSecondary { return "field:\(fid.rawValue)" }
            if let kb = state.keyboardFocusTarget { return kb.keyString }
            if state.composerFocused { return "composer" }
            return "host"
        }()
        if curAXFocusId != lastAXFocusedIdentity {
            lastAXFocusedIdentity = curAXFocusId
            NSAccessibility.post(element: self, notification: .focusedUIElementChanged)
        }
        ensureCaretBlinkTimerState()
        if state.composerFocused != lastAXComposerFocused {
            lastAXComposerFocused = state.composerFocused
            state.noteComposerFocusChanged(focused: state.composerFocused)
        }
        let curComposerText = state.composerEditor.text
        if curComposerText != lastAXComposerText {
            let prevComposerText = lastAXComposerText
            lastAXComposerText = curComposerText
            accessibilityBridge.postComposerValueChanged()
            state.noteComposerTyping(
                text: curComposerText,
                caretUTF16: state.composerEditor.selectedNSRange.location,
                previousText: prevComposerText
            )
        }
        let curComposerSel = state.composerEditor.selectedNSRange
        if curComposerSel != lastAXComposerSelection {
            lastAXComposerSelection = curComposerSel
            accessibilityBridge.postComposerSelectionChanged()
        }
        // Lightweight secondary field AX notifications (strictly never leak plaintext for secure pairHostCode!)
        if let fid = curFocusedSecondary, fid != .pairHostCode {
            let snap = secondaryEditorSnapshot(for: fid)
            if lastAXSecondaryFieldId != fid {
                lastAXSecondaryFieldId = fid
                lastAXSecondaryText = snap.text
                lastAXSecondarySelection = snap.selectedNSRange
            } else {
                if snap.text != lastAXSecondaryText {
                    lastAXSecondaryText = snap.text
                    accessibilityBridge.postSecondaryFieldValueChanged(fid)
                }
                let sel = snap.selectedNSRange
                if sel != lastAXSecondarySelection {
                    lastAXSecondarySelection = sel
                    accessibilityBridge.postSecondaryFieldSelectionChanged(fid)
                }
            }
        } else if lastAXSecondaryFieldId != nil {
            lastAXSecondaryFieldId = nil
            lastAXSecondaryText = ""
            lastAXSecondarySelection = NSRange(location: 0, length: 0)
        }
        // Invalidate IME candidate window coordinates if active marked field rect moved (scroll / layout shift)
        if hasMarkedText() {
            let curAnchorRect: CGRect = {
                if let fid = curFocusedSecondary, let f = scene.secondaryTextField(fid) {
                    return f.caretRectPt
                }
                return scene.composerCaretRectPt
            }()
            if abs(curAnchorRect.minX - lastIMEAnchorRectPt.minX) > 0.5
                || abs(curAnchorRect.minY - lastIMEAnchorRectPt.minY) > 0.5 {
                lastIMEAnchorRectPt = curAnchorRect
                inputContext?.invalidateCharacterCoordinates()
            }
        }
        let wantOpaque = (state.presentationMode == .window) || (state.spaceSummonSpring.position >= 0.995)
        if metalLayer.isOpaque != wantOpaque {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.isOpaque = wantOpaque
            CATransaction.commit()
        }
        spaceSurfaceController.sync(state: state, scene: scene, inHarnessMode: inHarnessMode)
        if !inHarnessMode && state.presentationMode == .osPlane && !fiveFingerScrubActive {
            multitouchGesture.updateSummonPosition(Float(state.spaceSummonSpring.position))
        }

        // Dispatch debounced OSR / PTY resize notifications cleanly outside GPU encoding
        controller.notifySceneLayoutIfNeeded(
            scene,
            osrRunning: osrBridge.isRunning,
            terminalActive: terminalPTY.isRunning || renderer.isRemoteTerminalConnected
        )

        // Phase 2: Read-only GPU command encoding
        let presented: Bool = autoreleasepool {
            guard let drawable = metalLayer.nextDrawable() else { return false }
            return renderer.encode(
                scene: scene,
                state: state,
                drawable: drawable,
                captureToPNGPath: capturePath,
                appWindowProvider: appWindowBridge,
                presentsWithTransaction: synchronousTransaction
            )
        }

        if presented && synchronousTransaction {
            lastSynchronousResizeSizePx = (geom.pxW, geom.pxH)
            lastSynchronousRenderTime = CACurrentMediaTime()
        }

        if presented && !firstFrameReported {
            firstFrameReported = true
            let coldMs = (CFAbsoluteTimeGetCurrent() - launchStartTime) * 1000.0
            onFirstFrame?(coldMs)
        }
        frameIndex += 1

        // True damage-driven 0Hz idle suspension when settled and calm
        // Keep displayLink awake during active live resize, pinch, or moving edge auto-scroll.
        if !inHarnessMode && !pinchActive && !isWindowLiveResizing && !inLiveResize && !didAutoScrollSelection && state.canSuspendTo0Hz {
            displayLink?.isPaused = true
            state.isDisplaySuspended = true
            state.idleSuspensionCount += 1
        }
    }

    /// Smoothly auto-scrolls the chat thread at 120Hz when actively dragging a text selection
    /// near/beyond the exact top or bottom edge of the chat thread viewport.
    private func stepTextSelectionAutoScroll(dt: Double) -> Bool {
        guard textSelectionDragging,
              textSelectionDidMove,
              renderer.selection.isDragging,
              renderer.selection.activeSurface == "chat",
              state.expansionSpring.position < 0.5,
              let scene = renderer.lastScene else {
            return false
        }
        let viewport = scene.chatThreadViewportRectPt
        guard viewport.width > 1, viewport.height > 1 else { return false }

        let threadTop = viewport.minY
        let threadBottom = viewport.maxY
        let edgeZone: CGFloat = min(34.0, viewport.height * 0.22)

        var scrollDelta: Double = 0
        if lastTextSelectionDragPt.y < threadTop + edgeZone {
            let overshoot = min(160.0, Double((threadTop + edgeZone) - lastTextSelectionDragPt.y))
            let normalized = overshoot / max(1.0, Double(edgeZone))
            let speedPtPerSec = 140.0 + normalized * normalized * 180.0
            scrollDelta = min(1400.0, speedPtPerSec) * dt
        } else if lastTextSelectionDragPt.y > threadBottom - edgeZone {
            let overshoot = min(160.0, Double(lastTextSelectionDragPt.y - (threadBottom - edgeZone)))
            let normalized = overshoot / max(1.0, Double(edgeZone))
            let speedPtPerSec = 140.0 + normalized * normalized * 180.0
            scrollDelta = -min(1400.0, speedPtPerSec) * dt
        }

        guard abs(scrollDelta) > 0.01 else { return false }

        // Evaluate earlier-history pagination even if already clamped at current `threadMaxScrollY`
        if scrollDelta > 0 &&
            state.threadMaxScrollY > 0 &&
            state.threadScrollY >= state.threadMaxScrollY - 120 &&
            state.earlierCursor != nil &&
            !state.loadingEarlier {
            client.loadEarlierEntries()
        }

        guard state.threadMaxScrollY > 0 else { return false }
        let nextY = max(0.0, min(state.threadMaxScrollY, state.threadScrollY + scrollDelta))
        guard abs(nextY - state.threadScrollY) > 0.01 else { return false }

        state.threadScrollY = nextY
        state.scrollSpring.snap(to: nextY)
        state.chatScrollActivityTime = state.elapsedTime
        state.markDirty()
        return true
    }

    // MARK: - Continuous Trackpad Pinch Gesture (`NSMagnificationGestureRecognizer`)

    @objc private func handlePinch(_ rec: NSMagnificationGestureRecognizer) {
        state.noteUserInput()
        state.markDirty()
        let loc = rec.location(in: self)
        let now = CACurrentMediaTime()

        switch rec.state {
        case .began:
            if state.companionSlots.isEmpty && state.expansionSpring.position < 0.05 {
                pinchActive = false
            } else if let hitSlot = slotKindAndRect(at: loc), state.expansionSpring.position < 0.15 {
                state.activeFullscreenSlotIndex = hitSlot.index
                pinchActive = true
                lastMagnification = rec.magnification
                state.expansionSpring.beginGesture(timestamp: now)
            } else if (renderer.lastScene?.activeArtifactRectPt.contains(loc) == true) || state.expansionSpring.position > 0.15 {
                pinchActive = true
                lastMagnification = rec.magnification
                state.expansionSpring.beginGesture(timestamp: now)
            } else {
                pinchActive = false
            }
        case .changed:
            guard pinchActive else { return }
            let delta = Double(rec.magnification - lastMagnification) * 1.65
            lastMagnification = rec.magnification
            state.expansionSpring.trackGesture(delta: delta, timestamp: now)
            // Keep the live Chromium IOSurface steady at 120Hz during the active pinch (no mid-gesture
            // reflow/zoom-snap judder). One exact resize fires immediately on `.ended` as the spring lands.
            if appWindowBridge.isCapturing, let appRect = renderer.lastScene?.appWindowSlotRectPt {
                let scale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
                appWindowBridge.updateTargetSize(widthPt: appRect.width, heightPt: appRect.height, scale: scale)
            }
        case .ended, .cancelled:
            guard pinchActive else { return }
            pinchActive = false
            let chosen = state.expansionSpring.endGesture(snapTargets: (0.0, 1.0), velocityProjectionSec: 0.14)
            lastCommittedExpansionTarget = chosen
            // Target-Size Pre-Sizing: immediately resize Chromium to exact final fullscreen/split viewport
            // on frame 0 of commit so it finishes reflowing right as the ~250ms spring lands!
            preSizeOSRForTargetLayout(immediate: true)
            syncAppWindowTargetSize()
            if chosen > 0.5 {
                state.skyCardsVisible = true
                state.skyCardsSpring.animate(to: 1.0)
            } else {
                state.skyDeckFanned = false
                state.deckFanSpring.animate(to: 0.0)
            }
        default:
            break
        }
    }

    // MARK: - Pointer, Text Selection, Terminal & Chromium OSR Forwarding

    private func osrModifiers(from flags: NSEvent.ModifierFlags, pressedButton: String? = nil) -> [String] {
        let clean = flags.intersection(.deviceIndependentFlagsMask)
        var mods: [String] = []
        if clean.contains(.shift) { mods.append("shift") }
        if clean.contains(.control) { mods.append("control") }
        if clean.contains(.option) { mods.append("alt") }
        if clean.contains(.command) { mods.append("meta") }
        if let btn = pressedButton {
            switch btn {
            case "right": mods.append("rightButtonDown")
            case "middle": mods.append("middleButtonDown")
            default: mods.append("leftButtonDown")
            }
        }
        return mods
    }

    private func clampedOSRPoint(for pt: CGPoint, in webRect: CGRect) -> (x: Double, y: Double) {
        let x = max(0.0, min(Double(webRect.width), Double(pt.x - webRect.origin.x)))
        let y = max(0.0, min(Double(webRect.height), Double(pt.y - webRect.origin.y)))
        return (x, y)
    }

    private func topHitRegion(at pt: CGPoint) -> HitRegion? {
        renderer.lastScene?.topHitRegion(at: pt)
    }

    private func updateFloatingResizeHandles(at pt: CGPoint?, dragging: String?) {
        let winH = Double(max(200, bounds.height))
        let midY = winH * 0.5
        let clampedY = pt.map { max(72.0, min(winH - 72.0, Double($0.y))) } ?? midY

        var hovered: String? = dragging
        if hovered == nil, let pt, pt.y >= 46 {
            let sDist: CGFloat? = renderer.lastScene?.sidebarTrackXPt.map { abs(pt.x - CGFloat($0)) }
            let cDist: CGFloat? = renderer.lastScene?.chatTrackXPt.map { abs(pt.x - CGFloat($0)) }
            if let sd = sDist, sd <= 24, (cDist == nil || sd <= cDist!) {
                hovered = "sidebar"
            } else if let cd = cDist, cd <= 24 {
                hovered = "chat"
            }
        }

        let prevHovered = state.hoverResizeDivider
        state.hoverResizeDivider = hovered

        if hovered == "sidebar" {
            state.sidebarHandleFocusSpring.animate(to: 1.0)
            state.sidebarHandleYSpring.animate(to: clampedY)
        } else {
            state.sidebarHandleFocusSpring.animate(to: 0.0)
            state.sidebarHandleYSpring.animate(to: midY)
        }

        if hovered == "chat" {
            state.chatHandleFocusSpring.animate(to: 1.0)
            state.chatHandleYSpring.animate(to: clampedY)
        } else {
            state.chatHandleFocusSpring.animate(to: 0.0)
            state.chatHandleYSpring.animate(to: midY)
        }

        if hovered != nil || prevHovered != nil || dragging != nil {
            state.markDirty()
        }
    }

    private func updateVisionMenuBarHover(at pt: CGPoint?) {
        guard !inHarnessMode else { return }
        if activeResizeDivider != nil || textSelectionDragging || composerSelectionDragging || secondaryFieldSelectionDragging != nil || !state.isSummonedTarget {
            menuBarHideTimer?.invalidate()
            menuBarHideTimer = nil
            if state.menuBarPointerHovering {
                state.menuBarPointerHovering = false
                state.syncMenuBarSpring()
            }
            return
        }

        let topInset = CGFloat(max(0, state.safeArea.top))
        let triggerY = max(24.0, topInset > 0 ? topInset : 24.0)
        let keepOpenY = max(48.0, topInset + 22.0)

        let wantsHover: Bool
        if let pt {
            if state.menuBarPointerHovering || state.menuBarRevealSpring.position > 0.25 {
                wantsHover = pt.y >= 0 && pt.y <= keepOpenY
            } else {
                wantsHover = pt.y >= 0 && pt.y <= triggerY
            }
        } else {
            wantsHover = false
        }

        if wantsHover {
            menuBarHideTimer?.invalidate()
            menuBarHideTimer = nil
            if !state.menuBarPointerHovering {
                state.menuBarPointerHovering = true
                state.syncMenuBarSpring()
            }
        } else if state.menuBarPointerHovering && menuBarHideTimer == nil {
            menuBarHideTimer = Timer.scheduledTimer(withTimeInterval: 0.32, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.menuBarHideTimer = nil
                if self.state.menuBarPointerHovering {
                    self.state.menuBarPointerHovering = false
                    self.state.syncMenuBarSpring()
                }
            }
        }
    }

    override func mouseMoved(with event: NSEvent) {
        state.noteUserInput()
        let pt = convert(event.locationInWindow, from: nil)
        state.hoverPointPt = pt
        requestRender()

        state.updateSkyOrbPointer(at: pt)
        updateVisionMenuBarHover(at: pt)
        updateFloatingResizeHandles(at: pt, dragging: activeResizeDivider)

        if activeResizeDivider == nil && !ambientDragArmed {
            if let hit = topHitRegion(at: pt), case .startResizeDivider = hit.action {
                NSCursor.resizeLeftRight.set()
            } else if isCollapsedAmbientSky,
                      let capRect = renderer.lastScene?.capsuleRectPt,
                      capRect.insetBy(dx: -4, dy: -4).contains(pt) {
                let hit = topHitRegion(at: pt)
                let isExplicitActionButton = isAmbientExplicitActionButton(hit: hit, capsuleRect: capRect)
                if isExplicitActionButton {
                    NSCursor.arrow.set()
                } else if let hit, case .focusComposer = hit.action, !state.voiceModeActive, !state.composerEditor.isEmpty {
                    NSCursor.iBeam.set()
                } else {
                    NSCursor.openHand.set()
                }
            } else {
                NSCursor.arrow.set()
            }
        }

        if let webRect = webSlotRectPt(), webRect.contains(pt) {
            if let hit = topHitRegion(at: pt) {
                switch hit.action {
                case .artifactArea, .focusSlot:
                    let rel = clampedOSRPoint(for: pt, in: webRect)
                    let dx = rel.x - lastOsrMousePt.0
                    let dy = rel.y - lastOsrMousePt.1
                    lastOsrMousePt = rel
                    osrBridge.sendMouseMove(
                        xPt: rel.x,
                        yPt: rel.y,
                        modifiers: osrModifiers(from: event.modifierFlags),
                        movementX: dx,
                        movementY: dy
                    )
                default:
                    break
                }
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        let hadHover = (state.hoverPointPt != nil)
        state.hoverPointPt = nil
        state.updateSkyOrbPointer(at: nil)
        updateVisionMenuBarHover(at: nil)
        updateFloatingResizeHandles(at: nil, dragging: activeResizeDivider)
        if activeResizeDivider == nil {
            NSCursor.arrow.set()
        }
        if hadHover {
            state.markDirty()
            requestRender()
        }
    }

    override func mouseDragged(with event: NSEvent) {
        state.noteUserInput()
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if ambientDragArmed {
            if !ambientDragMoved && hypot(pt.x - ambientDragDownPt.x, pt.y - ambientDragDownPt.y) >= 4.5 {
                ambientDragMoved = true
                ambientDragDeferredAction = nil
                ambientDragFocusComposerOnTap = false
                NSCursor.closedHand.set()
            }
            if ambientDragMoved {
                let W = max(1.0, bounds.width)
                let H = max(1.0, bounds.height)
                let capSize = renderer.lastScene?.capsuleRectPt.size ?? CGSize(width: 44, height: 44)
                let edgePad: CGFloat = 16
                let minCenterX = edgePad + capSize.width * 0.5
                let maxCenterX = max(minCenterX, W - edgePad - capSize.width * 0.5)
                let minCenterY = max(edgePad, CGFloat(state.safeArea.top) + 12) + capSize.height * 0.5
                let maxCenterY = max(minCenterY, H - max(edgePad, CGFloat(state.safeArea.bottom) + 12) - capSize.height * 0.5)
                let desiredCenterX = max(minCenterX, min(maxCenterX, pt.x - ambientDragCenterOffset.x))
                let desiredCenterY = max(minCenterY, min(maxCenterY, pt.y - ambientDragCenterOffset.y))
                state.commitAmbientAnchor(normX: Double(desiredCenterX / W), normY: Double(desiredCenterY / H))
                state.markDirty()
                requestRender()
            }
            return
        }
        if swiftuiMouseDownActive,
           let swRect = renderer.lastScene?.swiftuiTextureViewportRectPt,
           swRect.width > 1, swRect.height > 1 {
            let nx = max(0.0, min(1.0, (pt.x - swRect.origin.x) / swRect.width))
            let ny = max(0.0, min(1.0, (pt.y - swRect.origin.y) / swRect.height))
            swiftuiBridge.sendMouse(type: "mouseDragged", normalizedX: nx, normalizedY: ny, clickCount: 1, button: 0)
            return
        }
        if let divider = activeResizeDivider {
            NSCursor.resizeLeftRight.set()
            let W = Float(max(400, bounds.width))
            if divider == "sidebar" {
                state.sidebarWidthPt = max(168, min(Float(pt.x), W * 0.28))
            } else if divider == "chat" {
                let sidebarW = max(168, min(state.sidebarWidthPt, W * 0.28))
                let remainingW = max(520, W - sidebarW)
                let desiredChatW = Float(pt.x) - sidebarW
                state.chatSplitRatio = max(0.26, min(0.62, desiredChatW / remainingW))
            }
            updateFloatingResizeHandles(at: pt, dragging: divider)
            preSizeOSRForTargetLayout(immediate: false)
            syncAppWindowTargetSize()
            return
        }
        if let dragFieldId = secondaryFieldSelectionDragging {
            if let field = renderer.lastScene?.secondaryTextField(dragFieldId) {
                handleSecondaryFieldPointerDrag(field: field, to: pt)
                resetCaretBlinkTimer()
                state.markDirty()
            }
            return
        }
        if composerSelectionDragging {
            if let scene = renderer.lastScene, let layout = scene.composerLayout {
                state.composerEditor.handlePointerDrag(
                    to: pt,
                    in: scene.composerRectPt,
                    layout: layout,
                    atlas: renderer.atlas
                )
                resetCaretBlinkTimer()
                state.markDirty()
            }
            return
        }
        if textSelectionDragging {
            lastTextSelectionDragPt = pt
            if !textSelectionDidMove {
                let dist = hypot(pt.x - textSelectionPointerDownPt.x, pt.y - textSelectionPointerDownPt.y)
                if dist >= 4.0 {
                    textSelectionDidMove = true
                }
            }
            renderer.selection.updateSelection(at: pt, atlas: renderer.atlas)
            requestRender()
            return
        }
        if osrMouseDownActive, let webRect = webSlotRectPt() {
            // Forward EVERY drag event even when the cursor moves outside the slot edge (clamped cleanly
            // to [0, width] x [0, height]) with `leftButtonDown` in modifiers so `<input type="range">`
            // sliders, text selection drags, and HTML5 canvas pointer drags never drop!
            let rel = clampedOSRPoint(for: pt, in: webRect)
            let dx = rel.x - lastOsrMousePt.0
            let dy = rel.y - lastOsrMousePt.1
            lastOsrMousePt = rel
            osrBridge.sendMouseMove(
                xPt: rel.x,
                yPt: rel.y,
                modifiers: osrModifiers(from: event.modifierFlags, pressedButton: osrPressedButton),
                movementX: dx,
                movementY: dy
            )
        }
    }

    override func mouseDown(with event: NSEvent) {
        state.noteUserInput()
        state.clearKeyboardFocus()
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)

        // Modal sheets (`⌘N` / `⌘P`) capture all clicks until dismissed
        if state.newSessionSheet.isOpen || state.pairHostSheet.isOpen {
            if let region = topHitRegion(at: pt), case .modalSheetAction(let action) = region.action {
                guard region.isEnabled else { return }
                if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: region.action) {
                    return
                }
                handleModalSheetAction(action)
            } else {
                controller.setFocus(.none)
            }
            return
        }

        let paletteRect = renderer.lastScene?.commandPaletteRectPt ?? .zero
        let settingsRect = renderer.lastScene?.settingsSheetRectPt ?? .zero

        // Collapsed Ambient Floating Sky: allow dragging the floating orb, mini chat bar, or collapsed Voice Mode bar
        // anywhere across the desktop while preserving crisp single-tap clicks (summon / orb tap / focus composer).
        if isCollapsedAmbientSky,
           !renderer.commandPalette.isOpen,
           !state.settingsOpen,
           let capRect = renderer.lastScene?.capsuleRectPt,
           capRect.insetBy(dx: -8, dy: -8).contains(pt) {
            let region = topHitRegion(at: pt)
            let isExplicitButton = isAmbientExplicitActionButton(hit: region, capsuleRect: capRect)
            let isEditingExistingDraft: Bool = {
                guard let region, case .focusComposer = region.action else { return false }
                return !state.voiceModeActive && !state.composerEditor.isEmpty
            }()
            if !isExplicitButton && !isEditingExistingDraft {
                ambientDragArmed = true
                ambientDragMoved = false
                ambientDragDownPt = pt
                ambientDragCenterOffset = CGPoint(x: pt.x - capRect.midX, y: pt.y - capRect.midY)
                ambientDragDeferredAction = nil
                ambientDragFocusComposerOnTap = false
                if let region {
                    switch region.action {
                    case .toggleSpaceSummon, .voiceModeOrbTap:
                        ambientDragDeferredAction = region.action
                    case .focusComposer:
                        if state.voiceModeActive {
                            ambientDragDeferredAction = .voiceModeOrbTap
                        } else {
                            ambientDragFocusComposerOnTap = true
                        }
                    default:
                        break
                    }
                }
                state.isDraggingAmbientCapsule = true
                return
            }
        }

        if let region = topHitRegion(at: pt) {
            // While `⌘K` Command Palette is open, allow clicking inside search bar, executing palette items, breadcrumb back, or dismissing outside
            if renderer.commandPalette.isOpen {
                if case .executePaletteItem(let cmd) = region.action {
                    updatePreviewIntent(forPaletteCommand: cmd)
                    controller.executePaletteCommand(cmd)
                    return
                }
                if case .exitPaletteActionPanel = region.action {
                    controller.handle(action: .exitPaletteActionPanel)
                    return
                }
                if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: nil) {
                    return
                }
                if !paletteRect.contains(pt) {
                    controller.setFocus(.none)
                }
                return
            }

            // While `⌘,` Settings Sheet is open, clicks outside dismiss it cleanly
            if state.settingsOpen && !settingsRect.contains(pt) {
                controller.setFocus(.none)
                return
            }

            // While Document Review feedback form is open, block clicks to background Composer / Send / non-review controls
            if KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette) == .documentReview {
                if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: region.action) {
                    return
                }
                switch region.action {
                case .submitDocumentReview, .openDocumentReviewFeedback, .cancelDocumentReviewFeedback, .retryDocumentReviewDelivery:
                    pendingInlineClickAction = nil
                    controller.handle(action: region.action)
                    return
                default:
                    return
                }
            }

            // Check if the hit region is a secondary text field focus well (click-to-caret / double-click / drag-select)
            if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: region.action) {
                return
            }

            // Platform-specific pointer interactions (OSR forwarding, drag-selection, frameless window drag)
            switch region.action {
            case .focusComposer:
                controller.setFocus(.composer)
                if let scene = renderer.lastScene, let layout = scene.composerLayout {
                    let shiftHeld = event.modifierFlags.contains(.shift)
                    state.composerEditor.handlePointerDown(
                        at: pt,
                        in: scene.composerRectPt,
                        clickCount: event.clickCount,
                        shiftHeld: shiftHeld,
                        layout: layout,
                        atlas: renderer.atlas
                    )
                    composerSelectionDragging = (event.clickCount == 1)
                    resetCaretBlinkTimer()
                    state.markDirty()
                }
                return
            case .focusSlot(let idx):
                handleSlotPointerDown(slotIndex: idx, pt: pt, event: event)
                return
            case .artifactArea:
                handleArtifactAreaPointerDown(pt: pt, event: event)
                return
            case .copyText, .openURL:
                // Inline chat file chips & links overlap selectable text: arm selection first so
                // dragging across a chip/link selects text with segment geometry, and fire the click
                // action on mouseUp only when the pointer did not drag.
                if event.clickCount == 1,
                   renderer.selection.beginSelection(at: pt, clickCount: 1, atlas: renderer.atlas) {
                    controller.setFocus(.none)
                    pendingInlineClickAction = region.action
                    textSelectionDragging = renderer.selection.isDragging
                    textSelectionPointerDownPt = pt
                    textSelectionDidMove = false
                    lastTextSelectionDragPt = pt
                    window?.makeFirstResponder(self)
                    return
                }
                pendingInlineClickAction = nil
                updatePreviewIntent(forAction: region.action)
                controller.handle(action: region.action)
                return
            case .tapCompanionOrb:
                pendingInlineClickAction = nil
                let normOffset = state.normalizedOrbPokeOffset(forPointerPoint: pt)
                controller.handleTapCompanionOrb(atNormalizedOffset: normOffset)
                return
            default:
                pendingInlineClickAction = nil
                updatePreviewIntent(forAction: region.action)
                controller.handle(action: region.action)
                return
            }
        }

        if renderer.commandPalette.isOpen {
            if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: nil) {
                return
            }
            if !paletteRect.contains(pt) {
                controller.setFocus(.none)
            }
            return
        }

        if state.settingsOpen {
            if !settingsRect.contains(pt) {
                controller.setFocus(.none)
            }
            return
        }

        // Check Find-in-Thread or any other rendered secondary text field without an underlying button hit region
        if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: nil) {
            return
        }

        // Check native text selection in Chat / Diffs
        if renderer.selection.beginSelection(at: pt, clickCount: event.clickCount, atlas: renderer.atlas) {
            if let diffRect = renderer.lastScene?.diffsSlotRectPt, diffRect.contains(pt) {
                controller.setFocus(.diffs)
            } else {
                controller.setFocus(.none)
            }
            textSelectionDragging = renderer.selection.isDragging
            textSelectionPointerDownPt = pt
            textSelectionDidMove = false
            lastTextSelectionDragPt = pt
            window?.makeFirstResponder(self)
            return
        }

        controller.setFocus(.none)
        renderer.selection.clearSelection()
        if state.presentationMode == .window && pt.y < 42 {
            window?.performDrag(with: event)
        }
    }

    private func handleSlotPointerDown(slotIndex idx: Int, pt: CGPoint, event: NSEvent) {
        if idx >= 0 && idx < state.companionSlots.count {
            state.activeFullscreenSlotIndex = idx
            let kind = state.companionSlots[idx]
            if kind == .web, let webRect = webSlotRectPt() {
                guard webRect.contains(pt) else {
                    controller.setFocus(.none)
                    return
                }
                controller.setFocus(.webPreview)
                if state.presentationMode == .window && pt.y < 36 && state.expansionSpring.position > 0.5 && event.clickCount == 1 {
                    window?.performDrag(with: event)
                    return
                }
                osrMouseDownActive = true
                osrPressedButton = "left"
                let rel = clampedOSRPoint(for: pt, in: webRect)
                lastOsrMousePt = rel
                osrBridge.sendMouseDown(
                    xPt: rel.x,
                    yPt: rel.y,
                    clickCount: max(1, event.clickCount),
                    button: "left",
                    modifiers: osrModifiers(from: event.modifierFlags, pressedButton: "left")
                )
                return
            }
            if kind == .swiftui,
               let swRect = renderer.lastScene?.swiftuiTextureViewportRectPt,
               swRect.contains(pt),
               swRect.width > 1, swRect.height > 1 {
                controller.setFocus(.swiftuiPreview)
                swiftuiMouseDownActive = true
                let nx = max(0.0, min(1.0, (pt.x - swRect.origin.x) / swRect.width))
                let ny = max(0.0, min(1.0, (pt.y - swRect.origin.y) / swRect.height))
                swiftuiBridge.sendMouse(type: "mouseDown", normalizedX: nx, normalizedY: ny, clickCount: max(1, event.clickCount), button: 0)
                return
            }
            if kind == .appWindow, appWindowBridge.isCapturing,
               let appRect = renderer.lastScene?.appWindowSlotRectPt,
               appRect.width > 1, appRect.height > 1 {
                controller.setFocus(.none)
                if state.presentationMode == .window && pt.y < 36 && state.expansionSpring.position > 0.5 && event.clickCount == 1 {
                    window?.performDrag(with: event)
                    return
                }
                let nx = max(0.0, min(1.0, (pt.x - appRect.origin.x) / appRect.width))
                let ny = max(0.0, min(1.0, (pt.y - appRect.origin.y) / appRect.height))
                appWindowBridge.forwardClick(normalizedX: nx, normalizedY: ny, doubleClick: event.clickCount >= 2)
                return
            }
            if kind == .diffs {
                controller.setFocus(.diffs)
                if renderer.selection.beginSelection(at: pt, clickCount: event.clickCount, atlas: renderer.atlas) {
                    textSelectionDragging = renderer.selection.isDragging
                    textSelectionPointerDownPt = pt
                    textSelectionDidMove = false
                    lastTextSelectionDragPt = pt
                    window?.makeFirstResponder(self)
                    return
                }
                if event.clickCount == 2 {
                    controller.handle(action: .toggleFullscreen)
                }
                return
            }
        }
        controller.setFocus(.none)
        if event.clickCount == 2 {
            controller.handle(action: .toggleFullscreen)
            return
        }
        if state.presentationMode == .window && pt.y < 40 {
            window?.performDrag(with: event)
        }
    }

    private func handleArtifactAreaPointerDown(pt: CGPoint, event: NSEvent) {
        // Allow dragging frameless window from top titlebar strip while fullscreen (window mode only)
        if state.presentationMode == .window && pt.y < 36 && state.expansionSpring.position > 0.5 && event.clickCount == 1 {
            controller.setFocus(.none)
            window?.performDrag(with: event)
            return
        }
        if let appRect = renderer.lastScene?.approvalCardRectPt, appRect.contains(pt) {
            return
        }
        if let hitSlot = slotKindAndRect(at: pt) {
            state.activeFullscreenSlotIndex = hitSlot.index
            if hitSlot.kind == .web {
                guard let webRect = webSlotRectPt(), webRect.contains(pt) else {
                    controller.setFocus(.none)
                    return
                }
                controller.setFocus(.webPreview)
                osrMouseDownActive = true
                osrPressedButton = "left"
                let rel = clampedOSRPoint(for: pt, in: webRect)
                lastOsrMousePt = rel
                osrBridge.sendMouseDown(
                    xPt: rel.x,
                    yPt: rel.y,
                    clickCount: max(1, event.clickCount),
                    button: "left",
                    modifiers: osrModifiers(from: event.modifierFlags, pressedButton: "left")
                )
                return
            }
            if hitSlot.kind == .swiftui,
               let swRect = renderer.lastScene?.swiftuiTextureViewportRectPt,
               swRect.contains(pt),
               swRect.width > 1, swRect.height > 1 {
                controller.setFocus(.swiftuiPreview)
                swiftuiMouseDownActive = true
                let nx = max(0.0, min(1.0, (pt.x - swRect.origin.x) / swRect.width))
                let ny = max(0.0, min(1.0, (pt.y - swRect.origin.y) / swRect.height))
                swiftuiBridge.sendMouse(type: "mouseDown", normalizedX: nx, normalizedY: ny, clickCount: max(1, event.clickCount), button: 0)
                return
            }
            if hitSlot.kind == .appWindow, appWindowBridge.isCapturing,
               hitSlot.rect.width > 1, hitSlot.rect.height > 1 {
                controller.setFocus(.none)
                let appRect = renderer.lastScene?.appWindowSlotRectPt ?? hitSlot.rect
                let nx = max(0.0, min(1.0, (pt.x - appRect.origin.x) / max(1, appRect.width)))
                let ny = max(0.0, min(1.0, (pt.y - appRect.origin.y) / max(1, appRect.height)))
                appWindowBridge.forwardClick(normalizedX: nx, normalizedY: ny, doubleClick: event.clickCount >= 2)
                return
            }
            if hitSlot.kind == .diffs {
                controller.setFocus(.diffs)
                if renderer.selection.beginSelection(at: pt, clickCount: event.clickCount, atlas: renderer.atlas) {
                    textSelectionDragging = renderer.selection.isDragging
                    textSelectionPointerDownPt = pt
                    textSelectionDidMove = false
                    lastTextSelectionDragPt = pt
                    window?.makeFirstResponder(self)
                    return
                }
                if event.clickCount == 2 {
                    controller.handle(action: .toggleFullscreen)
                }
                return
            }
        }
        controller.setFocus(.none)
        if event.clickCount == 2 {
            controller.handle(action: .toggleFullscreen)
            return
        }
        if state.presentationMode == .window && pt.y < 40 {
            window?.performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if ambientDragArmed {
            let didMove = ambientDragMoved
            let deferredAction = ambientDragDeferredAction
            let focusComposer = ambientDragFocusComposerOnTap
            ambientDragArmed = false
            ambientDragMoved = false
            ambientDragDeferredAction = nil
            ambientDragFocusComposerOnTap = false
            state.isDraggingAmbientCapsule = false
            NSCursor.arrow.set()
            if didMove {
                state.currentPreferences.save()
            } else if let action = deferredAction {
                updatePreviewIntent(forAction: action)
                controller.handle(action: action)
            } else if focusComposer {
                controller.setFocus(.composer)
                if let scene = renderer.lastScene, let layout = scene.composerLayout {
                    state.composerEditor.handlePointerDown(
                        at: pt,
                        in: scene.composerRectPt,
                        clickCount: max(1, event.clickCount),
                        shiftHeld: event.modifierFlags.contains(.shift),
                        layout: layout,
                        atlas: renderer.atlas
                    )
                    resetCaretBlinkTimer()
                    state.markDirty()
                }
            }
            return
        }
        if activeResizeDivider != nil {
            activeResizeDivider = nil
            state.activeResizeDivider = nil
            NSCursor.arrow.set()
            updateFloatingResizeHandles(at: pt, dragging: nil)
            // Snap Chromium immediately to exact 1pt dimensions on divider release
            preSizeOSRForTargetLayout(immediate: true)
            syncAppWindowTargetSize()
        }
        if secondaryFieldSelectionDragging != nil {
            secondaryFieldSelectionDragging = nil
        }
        if composerSelectionDragging {
            composerSelectionDragging = false
        }
        if textSelectionDragging {
            let moved = textSelectionDidMove
            let deferredClick = pendingInlineClickAction
            pendingInlineClickAction = nil
            renderer.selection.endSelection()
            textSelectionDragging = false
            textSelectionDidMove = false
            if !moved, !renderer.selection.hasSelection, let action = deferredClick {
                renderer.selection.clearSelection()
                updatePreviewIntent(forAction: action)
                controller.handle(action: action)
            }
        } else if let deferredClick = pendingInlineClickAction {
            pendingInlineClickAction = nil
            updatePreviewIntent(forAction: deferredClick)
            controller.handle(action: deferredClick)
        }
        if swiftuiMouseDownActive {
            swiftuiMouseDownActive = false
            if let swRect = renderer.lastScene?.swiftuiTextureViewportRectPt, swRect.width > 1, swRect.height > 1 {
                let nx = max(0.0, min(1.0, (pt.x - swRect.origin.x) / swRect.width))
                let ny = max(0.0, min(1.0, (pt.y - swRect.origin.y) / swRect.height))
                swiftuiBridge.sendMouse(type: "mouseUp", normalizedX: nx, normalizedY: ny, clickCount: max(1, event.clickCount), button: 0)
            }
        }
        if osrMouseDownActive {
            osrMouseDownActive = false
            let rel: (x: Double, y: Double)
            if let webRect = webSlotRectPt() {
                rel = clampedOSRPoint(for: pt, in: webRect)
            } else {
                rel = lastOsrMousePt
            }
            lastOsrMousePt = rel
            osrBridge.sendMouseUp(
                xPt: rel.x,
                yPt: rel.y,
                clickCount: max(1, event.clickCount),
                button: osrPressedButton,
                modifiers: osrModifiers(from: event.modifierFlags)
            )
            osrPressedButton = "left"
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        state.noteUserInput()
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if let webRect = webSlotRectPt(), webRect.contains(pt),
           let hit = topHitRegion(at: pt) {
            switch hit.action {
            case .artifactArea, .focusSlot:
                controller.setFocus(.webPreview)
                osrMouseDownActive = true
                osrPressedButton = "right"
                let rel = clampedOSRPoint(for: pt, in: webRect)
                lastOsrMousePt = rel
                osrBridge.sendMouseDown(
                    xPt: rel.x,
                    yPt: rel.y,
                    clickCount: max(1, event.clickCount),
                    button: "right",
                    modifiers: osrModifiers(from: event.modifierFlags, pressedButton: "right")
                )
                return
            default:
                break
            }
        }
        if state.showOrbQuickMenu {
            controller.handle(action: .dismissOrbQuickMenu)
            return
        }
        if state.expansionSpring.position < 0.5,
           !state.newSessionSheet.isOpen,
           !state.pairHostSheet.isOpen,
           !renderer.commandPalette.isOpen,
           !state.settingsOpen,
           let scene = renderer.lastScene,
           scene.chatColumnRectPt.contains(pt),
           !scene.capsuleRectPt.contains(pt) {
            presentChatContextMenu(at: pt, event: event)
            return
        }
        super.rightMouseDown(with: event)
    }

    private func presentChatContextMenu(at pt: CGPoint, event: NSEvent) {
        if textSelectionDragging {
            renderer.selection.endSelection()
            textSelectionDragging = false
            textSelectionDidMove = false
        }
        let clickedLine = renderer.selection.line(at: pt)
        let hasChatSelection = renderer.selection.hasSelection && (renderer.selection.activeSurface == "chat")
        // Require an unambiguous chat line under the right-click pointer (never pull an unrelated selection)
        let turnMd: String? = {
            guard let line = clickedLine, line.surface == "chat" else { return nil }
            return renderer.chatVirtualizer.turnMarkdown(forBlockId: line.blockId)
        }()
        pendingContextMenuMarkdown = turnMd

        let menu = NSMenu(title: "Chat")
        menu.autoenablesItems = false

        let copyItem = NSMenuItem(title: "Copy", action: #selector(contextMenuCopySelection(_:)), keyEquivalent: "")
        copyItem.target = self
        copyItem.isEnabled = hasChatSelection
        menu.addItem(copyItem)

        let copyTurnItem = NSMenuItem(title: "Copy Turn as Markdown", action: #selector(contextMenuCopyTurnMarkdown(_:)), keyEquivalent: "")
        copyTurnItem.target = self
        copyTurnItem.isEnabled = (turnMd?.isEmpty == false)
        menu.addItem(copyTurnItem)

        menu.addItem(.separator())

        let selectAllItem = NSMenuItem(title: "Select All", action: #selector(contextMenuSelectAllChat(_:)), keyEquivalent: "")
        selectAllItem.target = self
        selectAllItem.isEnabled = !state.entries.isEmpty || (state.livePartialText?.isEmpty == false)
        menu.addItem(selectAllItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
        pendingContextMenuMarkdown = nil
    }

    @objc private func contextMenuCopySelection(_ sender: Any?) {
        guard renderer.selection.activeSurface == "chat", renderer.selection.hasSelection else { return }
        let text = renderer.selection.selectedText()
        guard !text.isEmpty else { return }
        copyToClipboard(text)
    }

    @objc private func contextMenuCopyTurnMarkdown(_ sender: Any?) {
        guard let md = pendingContextMenuMarkdown, !md.isEmpty else { return }
        copyToClipboard(md)
    }

    @objc private func contextMenuSelectAllChat(_ sender: Any?) {
        controller.setFocus(.none)
        renderer.selection.selectAll(
            inSurface: "chat",
            activeSessionId: state.activeSessionId,
            isChatVisible: state.expansionSpring.position < 0.5
        )
        state.markDirty()
    }

    override func rightMouseDragged(with event: NSEvent) {
        if osrMouseDownActive && osrPressedButton == "right", let webRect = webSlotRectPt() {
            state.markDirty()
            let pt = convert(event.locationInWindow, from: nil)
            let rel = clampedOSRPoint(for: pt, in: webRect)
            let dx = rel.x - lastOsrMousePt.0
            let dy = rel.y - lastOsrMousePt.1
            lastOsrMousePt = rel
            osrBridge.sendMouseMove(
                xPt: rel.x,
                yPt: rel.y,
                modifiers: osrModifiers(from: event.modifierFlags, pressedButton: "right"),
                movementX: dx,
                movementY: dy
            )
            return
        }
        super.rightMouseDragged(with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        if osrMouseDownActive && osrPressedButton == "right" {
            state.markDirty()
            let pt = convert(event.locationInWindow, from: nil)
            osrMouseDownActive = false
            let rel = webSlotRectPt().map { clampedOSRPoint(for: pt, in: $0) } ?? lastOsrMousePt
            lastOsrMousePt = rel
            osrBridge.sendMouseUp(
                xPt: rel.x,
                yPt: rel.y,
                clickCount: max(1, event.clickCount),
                button: "right",
                modifiers: osrModifiers(from: event.modifierFlags)
            )
            osrPressedButton = "left"
            return
        }
        super.rightMouseUp(with: event)
    }

    private func applyScrollDelta(
        _ delta: Double,
        precise: Bool,
        spring: inout Spring1D,
        currentValue: inout Double,
        maxScroll: Double
    ) {
        if precise {
            // macOS trackpads already provide 120Hz pixel-exact deltas + native inertial momentum;
            // apply 1:1 immediately with zero spring lag.
            let next = max(0, min(maxScroll, spring.position + delta))
            spring.snap(to: next)
            currentValue = next
        } else {
            let nextTarget = max(0, min(maxScroll, spring.target + delta))
            spring.animate(to: nextTarget)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        state.noteUserInput()
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        let isPrecise = event.hasPreciseScrollingDeltas
        let scrollScale: Double = isPrecise ? 1.0 : 18.0

        // Cmd + vertical scroll acts as an accessible continuous pinch-zoom fallback
        if event.modifierFlags.contains(.command) && (slotKindAndRect(at: pt) != nil || renderer.lastScene?.activeArtifactRectPt.contains(pt) == true) {
            let now = CACurrentMediaTime()
            if event.phase == .began {
                state.expansionSpring.beginGesture(timestamp: now)
            }
            let dy = Double(event.scrollingDeltaY) * (isPrecise ? 0.004 : 0.04)
            state.expansionSpring.trackGesture(delta: dy, timestamp: now)
            if event.phase == .ended || event.phase == .cancelled || event.phase == [] {
                let chosen = state.expansionSpring.endGesture()
                lastCommittedExpansionTarget = chosen
                preSizeOSRForTargetLayout(immediate: true)
                syncAppWindowTargetSize()
            }
            return
        }

        // Scroll inline New Session directory browser when open
        if state.newSessionSheet.isOpen && state.newSessionSheet.folderBrowserOpen {
            let delta = -Float(event.scrollingDeltaY) * Float(scrollScale)
            state.newSessionSheet.scrollFolderBrowser(deltaY: delta)
            state.markDirty()
            return
        }

        // Scroll multi-line pure-Metal composer when hovering inside capsule
        if let scene = renderer.lastScene,
           scene.capsuleRectPt.contains(pt),
           let layout = scene.composerLayout,
           layout.totalHeightPt > Float(scene.composerRectPt.height) + 1 {
            let delta = -Float(event.scrollingDeltaY) * Float(scrollScale)
            let maxScroll = max(0, layout.totalHeightPt - Float(scene.composerRectPt.height))
            let nextScroll = max(0, min(maxScroll, state.composerEditor.scrollY + delta))
            if abs(nextScroll - state.composerEditor.scrollY) > 0.01 {
                state.composerEditor.scrollY = nextScroll
                invalidateIMECoordinatesIfComposing()
            }
            state.markDirty()
            return
        }

        if state.showOrbQuickMenu {
            return
        }
        // Route scroll wheel to the exact hovered companion slot
        if let hit = slotKindAndRect(at: pt) {
            switch hit.kind {
            case .web:
                guard let webRect = renderer.lastScene?.webSlotRectPt, webRect.contains(pt) else {
                    return
                }
                let rel = clampedOSRPoint(for: pt, in: webRect)
                osrBridge.sendMouseWheel(
                    xPt: rel.x,
                    yPt: rel.y,
                    deltaX: Double(event.scrollingDeltaX) * scrollScale,
                    deltaY: Double(event.scrollingDeltaY) * scrollScale,
                    modifiers: osrModifiers(from: event.modifierFlags)
                )
                return

            case .flow:
                let delta = -Double(event.scrollingDeltaY) * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.flowScrollSpring, currentValue: &state.flowScrollY, maxScroll: state.flowMaxScrollY)
                state.flowScrollActivityTime = state.elapsedTime
                return

            case .diffs:
                let delta = -Double(event.scrollingDeltaY) * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.diffScrollSpring, currentValue: &state.diffScrollY, maxScroll: state.diffMaxScrollY)
                state.diffScrollActivityTime = state.elapsedTime
                return

            case .fileViewer:
                let delta = -Double(event.scrollingDeltaY) * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.fileViewerScrollSpring, currentValue: &state.fileViewerScrollY, maxScroll: state.fileViewerMaxScrollY)
                state.fileViewerScrollActivityTime = state.elapsedTime
                return

            case .surface:
                let delta = -Double(event.scrollingDeltaY) * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.artifactScrollSpring, currentValue: &state.artifactScrollY, maxScroll: state.artifactMaxScrollY)
                state.surfaceScrollActivityTime = state.elapsedTime
                return

            case .terminal:
                let linesDelta = Int((event.scrollingDeltaY * (isPrecise ? 0.25 : 2.0)).rounded())
                if linesDelta != 0 {
                    let maxScroll = terminalPTY.snapshot().scrollbackCount
                    state.terminalScrollLines = max(0, min(maxScroll, state.terminalScrollLines + linesDelta))
                }
                return

            case .shader:
                return

            case .settings:
                let delta = -Double(event.scrollingDeltaY) * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.settingsScrollSpring, currentValue: &state.settingsScrollY, maxScroll: state.settingsMaxScrollY)
                state.settingsScrollActivityTime = state.elapsedTime
                return

            case .orchestration:
                let delta = -Double(event.scrollingDeltaY) * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.orchestrationScrollSpring, currentValue: &state.orchestrationScrollY, maxScroll: state.orchestrationMaxScrollY)
                return

            case .swiftui:
                if let swRect = renderer.lastScene?.swiftuiTextureViewportRectPt,
                   swRect.contains(pt),
                   swRect.width > 1, swRect.height > 1 {
                    let nx = max(0.0, min(1.0, (pt.x - swRect.origin.x) / swRect.width))
                    let ny = max(0.0, min(1.0, (pt.y - swRect.origin.y) / swRect.height))
                    swiftuiBridge.sendScroll(
                        normalizedX: nx,
                        normalizedY: ny,
                        dx: CGFloat(Double(event.scrollingDeltaX) * scrollScale),
                        dy: CGFloat(Double(event.scrollingDeltaY) * scrollScale)
                    )
                } else {
                    let delta = -Double(event.scrollingDeltaY) * scrollScale
                    state.swiftuiScrollY = max(0, min(state.swiftuiMaxScrollY, state.swiftuiScrollY + delta))
                    state.markDirty()
                }
                return

            case .appWindow:
                if appWindowBridge.isCapturing {
                    let appRect = renderer.lastScene?.appWindowSlotRectPt ?? hit.rect
                    let nx = max(0.0, min(1.0, (pt.x - appRect.origin.x) / max(1, appRect.width)))
                    let ny = max(0.0, min(1.0, (pt.y - appRect.origin.y) / max(1, appRect.height)))
                    appWindowBridge.forwardScroll(
                        normalizedX: nx,
                        normalizedY: ny,
                        deltaY: CGFloat(Double(event.scrollingDeltaY) * scrollScale)
                    )
                } else {
                    let delta = -Float(event.scrollingDeltaY) * Float(scrollScale)
                    state.appWindowScrollY = max(0, min(state.appWindowMaxScrollY, state.appWindowScrollY + delta))
                    state.markDirty()
                }
                return
            }
        }

        // Route scroll wheel to the Lineage Sidebar when hovering left of the chat column
        if state.showOrbQuickMenu {
            controller.handle(action: .dismissOrbQuickMenu)
            return
        }
        if state.expansionSpring.position < 0.5,
           let scene = renderer.lastScene,
           pt.x >= 0 && pt.x < CGFloat(scene.sidebarWidthPt) {
            let delta = -Double(event.scrollingDeltaY) * scrollScale
            applyScrollDelta(delta, precise: isPrecise, spring: &state.sidebarScrollSpring, currentValue: &state.sidebarScrollY, maxScroll: state.sidebarMaxScrollY)
            state.sidebarScrollActivityTime = state.elapsedTime
            return
        }

        // Direct 1:1 trackpad scroll (or crisp critically-damped wheel scroll) + lazy `/api/sessions/:id/earlier` pagination
        if state.expansionSpring.position < 0.5 {
            let delta = Double(event.scrollingDeltaY) * scrollScale
            applyScrollDelta(delta, precise: isPrecise, spring: &state.scrollSpring, currentValue: &state.threadScrollY, maxScroll: state.threadMaxScrollY)
            state.chatScrollActivityTime = state.elapsedTime
            if state.threadMaxScrollY > 0 &&
                state.scrollSpring.target >= state.threadMaxScrollY - 120 &&
                state.earlierCursor != nil &&
                !state.loadingEarlier {
                client.loadEarlierEntries()
            }
        }
    }

    // MARK: - Keyboard Shortcuts & Native Sheets

    @discardableResult
    private func handleGlobalCommandShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command) else { return false }

        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
        let activeScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)

        // Isolate blocking modals/popovers/review forms: never execute background global shortcuts (`⌘R`, `⌘T`, `⌘D`, etc.) behind them!
        switch activeScope {
        case .newSession, .pairHost, .orbQuickMenu, .documentReview:
            if chars == "q" && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
                NSApp.terminate(nil)
                return true
            }
            return false
        case .commandPalette:
            if chars == "q" && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
                NSApp.terminate(nil)
                return true
            }
            if chars == "k" {
                if controller.commandPalette.isInActionPanel {
                    _ = controller.exitCommandPaletteActionPanel()
                } else if controller.enterCommandPaletteActionPanel() {
                    resetCaretBlinkTimer()
                } else {
                    controller.toggleCommandPalette()
                }
                return true
            }
            return false
        case .settings:
            // Isolate Settings scope: only allow ⌘Q (quit), ⌘, (close Settings), and ⌘F (focus Settings search)
            // so background shortcuts like ⌘R (retry outbox), ⌘T, ⌘D never fire behind Settings!
            if chars == "q" && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
                NSApp.terminate(nil)
                return true
            }
            if chars == "," && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
                controller.toggleSettingsSheet()
                return true
            }
            if chars == "f" && !flags.contains(.shift) && !flags.contains(.option) && !flags.contains(.control) {
                controller.focusSettingsSearch()
                return true
            }
            return false
        case .main:
            break
        }

        // Ghostty-style `⌘↑` / `⌘↓` semantic prompt navigation when Terminal slot is focused
        if state.terminalFocused
            && state.companionSlots.contains(.terminal)
            && !state.newSessionSheet.isOpen
            && !state.pairHostSheet.isOpen
            && !renderer.commandPalette.isOpen
            && !flags.contains(.shift)
            && !flags.contains(.option)
            && !flags.contains(.control) {
            if event.keyCode == 126 { // ⌘↑ previous semantic prompt
                controller.jumpTerminalPrompt(direction: -1)
                return true
            }
            if event.keyCode == 125 { // ⌘↓ next semantic prompt
                controller.jumpTerminalPrompt(direction: 1)
                return true
            }
        }

        switch chars {
        case "\r":
            controller.handle(action: .toggleFullscreen)
            return true
        case ",":
            controller.toggleSettingsSheet()
            return true
        case "v" where flags.contains(.option):
            controller.handle(action: state.voiceModeActive ? .exitVoiceMode : .enterVoiceMode)
            return true
        case "v" where flags.contains(.shift):
            controller.handle(action: .toggleVoice)
            return true
        case "k":
            if controller.commandPalette.isOpen {
                if controller.commandPalette.isInActionPanel {
                    _ = controller.exitCommandPaletteActionPanel()
                } else if controller.enterCommandPaletteActionPanel() {
                    resetCaretBlinkTimer()
                } else {
                    controller.toggleCommandPalette()
                }
            } else {
                controller.toggleCommandPalette()
            }
            return true
        case "f" where flags.contains(.shift):
            guard !state.newSessionSheet.isOpen,
                  !state.pairHostSheet.isOpen,
                  !renderer.commandPalette.isOpen,
                  !state.settingsOpen,
                  !state.companionSlots.contains(.settings),
                  !state.voiceModeActive else {
                return false
            }
            controller.handle(action: .toggleFollowProof)
            return true
        case "f":
            // Never steal ⌘F from active modals or an already-open thread Find bar
            if !state.newSessionSheet.isOpen
                && !state.pairHostSheet.isOpen
                && !renderer.commandPalette.isOpen
                && !renderer.selection.searchOpen
                && state.companionSlots.contains(.settings)
                && !state.composerFocused
                && !state.terminalFocused {
                controller.focusSettingsSearch()
            } else if state.isChatVisible {
                controller.toggleFindBar()
            }
            return true
        case "g" where renderer.selection.searchOpen:
            if flags.contains(.shift) {
                controller.prevFindMatch()
            } else {
                controller.nextFindMatch()
            }
            return true
        case "n":
            controller.openNewSessionSheet()
            return true
        case "r":
            controller.handle(action: .retryOutbox)
            controller.handle(action: .refreshDiffs)
            return true
        case "t":
            controller.handle(action: .toggleSlot(.terminal))
            if state.companionSlots.contains(.terminal) {
                controller.setFocus(.terminal)
            }
            return true
        case "1":
            guard !controller.commandPalette.isOpen,
                  !state.newSessionSheet.isOpen,
                  !state.pairHostSheet.isOpen,
                  !state.voiceModeActive else {
                return false
            }
            controller.handle(action: .toggleSlot(.flow))
            return true
        case "2":
            guard !controller.commandPalette.isOpen,
                  !state.newSessionSheet.isOpen,
                  !state.pairHostSheet.isOpen,
                  !state.voiceModeActive,
                  !state.terminalFocused,
                  !state.webSlotFocused,
                  state.focusTarget != .swiftuiPreview,
                  state.focusTarget != .findBar,
                  state.focusTarget != .documentReviewNote,
                  !state.settingsSearchFocused else {
                return false
            }
            controller.handle(action: .toggleSlot(.orchestration))
            return true
        case "[" where flags.contains(.shift), "{" where flags.contains(.shift):
            guard !controller.commandPalette.isOpen,
                  !state.newSessionSheet.isOpen,
                  !state.pairHostSheet.isOpen,
                  !state.voiceModeActive,
                  !state.terminalFocused,
                  !state.webSlotFocused,
                  state.focusTarget != .swiftuiPreview,
                  state.focusTarget != .findBar,
                  state.focusTarget != .documentReviewNote,
                  !state.settingsSearchFocused else {
                return false
            }
            return controller.stepRootSession(direction: -1)
        case "]" where flags.contains(.shift), "}" where flags.contains(.shift):
            guard !controller.commandPalette.isOpen,
                  !state.newSessionSheet.isOpen,
                  !state.pairHostSheet.isOpen,
                  !state.voiceModeActive,
                  !state.terminalFocused,
                  !state.webSlotFocused,
                  state.focusTarget != .swiftuiPreview,
                  state.focusTarget != .findBar,
                  state.focusTarget != .documentReviewNote,
                  !state.settingsSearchFocused else {
                return false
            }
            return controller.stepRootSession(direction: 1)
        case "d":
            controller.handle(action: .toggleSlot(.diffs))
            return true
        case "l" where flags.contains(.shift):
            controller.handle(action: .toggleTheme)
            return true
        case "h" where flags.contains(.shift), "i":
            controller.executePaletteCommand(.toggleHud)
            return true
        case "p" where flags.contains(.shift):
            controller.handle(action: .toggleSlot(.swiftui))
            return true
        case "p":
            guard !state.newSessionSheet.isOpen,
                  !state.pairHostSheet.isOpen,
                  !state.voiceModeActive else {
                return false
            }
            controller.openFilePicker()
            return true
        case "q":
            NSApp.terminate(nil)
            return true
        default:
            return false
        }
    }

    // MARK: - Realtime On-Device Voice, Wake Phrase & Global Hold-to-Talk (`Right ⌥`)

    private func buildVoiceContextVocabulary() -> [String] {
        let projectName = state.activeSession?.projectName
        let branch = state.sessionChanges?.branch
        let changedFiles = state.sessionChanges?.files.map(\.path) ?? []
        return WakePhraseMatcher.buildContextVocabulary(
            projectName: projectName,
            branch: branch,
            changedFiles: changedFiles,
            wakePhrase: state.wakePhrase
        )
    }

    private func syncWakeWordStandby() {
        guard !inHarnessMode else { return }
        // Never arm passive wake-word standby while dedicated Voice Mode owns microphone mute/unmute state
        if state.voiceModeActive {
            realtimeVoice.stopStandbyWake()
            return
        }
        if state.wakeWordEnabled && realtimeVoice.isNativeSpeechAvailable {
            realtimeVoice.startStandbyWake(
                phrase: state.wakePhrase,
                vocabulary: buildVoiceContextVocabulary()
            )
        } else {
            realtimeVoice.stopStandbyWake()
        }
    }

    private func syncHoldToTalkMonitors() {
        guard !inHarnessMode else {
            teardownHoldToTalkMonitors()
            return
        }
        if state.voiceHoldToTalkEnabled {
            installHoldToTalkMonitors()
        } else {
            teardownHoldToTalkMonitors()
        }
    }

    private func syncFiveFingerGestureController() {
        guard !inHarnessMode else {
            multitouchGesture.stop(restoreSystemGestures: false)
            return
        }
        let summonPos: Float = (state.presentationMode == .osPlane)
            ? Float(state.spaceSummonSpring.position)
            : 0.0
        multitouchGesture.updateSummonPosition(summonPos)
        multitouchGesture.setEnabled(state.fiveFingerSpaceGesture, manageSystemGestures: true)
    }

    private func handleFiveFingerGesture(_ event: FiveFingerGestureEvent) {
        guard !inHarnessMode, state.fiveFingerSpaceGesture else { return }
        switch event {
        case .none:
            return

        case .began:
            if state.presentationMode == .osPlane {
                fiveFingerScrubActive = true
                fiveFingerStartSummon = state.spaceSummonSpring.target
                state.spaceSummonSpring.beginGesture(timestamp: CACurrentMediaTime())
            }

        case .changed(let progress, _):
            if state.presentationMode == .osPlane {
                if !fiveFingerScrubActive {
                    fiveFingerScrubActive = true
                    fiveFingerStartSummon = state.spaceSummonSpring.target
                    // Bring window onto the pointer's display immediately as OS blur starts melting in
                    if fiveFingerStartSummon < 0.5 && progress > 0.015 {
                        spaceSurfaceController.willSummonOSPlane()
                    }
                    state.spaceSummonSpring.beginGesture(timestamp: CACurrentMediaTime())
                }
                let clamped = Double(max(0.0, min(1.0, progress)))
                let delta = clamped - state.spaceSummonSpring.position
                state.spaceSummonSpring.trackGesture(delta: delta, timestamp: CACurrentMediaTime())
                state.syncAmbientPillSpring(immediate: false)
                state.markDirty()
                requestRender()
            }

        case .ended(let shouldSummon, let impulseVel):
            let wasScrubbing = fiveFingerScrubActive
            fiveFingerScrubActive = false

            if state.presentationMode == .window {
                // Pinch IN from Window mode -> promote cleanly into summoned OS Space
                if shouldSummon {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    controller.handle(action: .setPresentationMode(.osPlane))
                    multitouchGesture.updateSummonPosition(1.0)
                }
                return
            }

            // Already in OS Space mode: commit pinch-IN (summon) or spread-OUT (exit to macOS Desktop + Ambient Orb)
            let alreadyAtTarget = !wasScrubbing && ((shouldSummon && state.spaceSummonSpring.target > 0.5)
                || (!shouldSummon && state.spaceSummonSpring.target < 0.5))
            if alreadyAtTarget {
                multitouchGesture.updateSummonPosition(shouldSummon ? 1.0 : 0.0)
                return
            }

            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            if wasScrubbing {
                _ = state.spaceSummonSpring.endGesture()
            }
            let target: Double = shouldSummon ? 1.0 : 0.0
            state.spaceSummonSpring.animate(to: target, impulseVelocity: Double(impulseVel))
            state.syncAmbientPillSpring(immediate: false)
            multitouchGesture.updateSummonPosition(Float(target))
            syncPresentationMode(summoning: shouldSummon)

        case .cancelled:
            guard fiveFingerScrubActive else { return }
            fiveFingerScrubActive = false
            _ = state.spaceSummonSpring.endGesture()
            state.spaceSummonSpring.animate(to: fiveFingerStartSummon)
            state.syncAmbientPillSpring(immediate: false)
            let summon = fiveFingerStartSummon > 0.5
            multitouchGesture.updateSummonPosition(Float(fiveFingerStartSummon))
            syncPresentationMode(summoning: summon)
        }
    }

    private func installHoldToTalkMonitors() {
        guard globalFlagsMonitor == nil && localFlagsMonitor == nil else { return }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            DispatchQueue.main.async {
                self?.handleHoldToTalkFlagsChanged(event)
            }
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleHoldToTalkFlagsChanged(event)
            return event
        }
        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            DispatchQueue.main.async {
                self?.cancelHoldToTalkArmTimer()
            }
        }
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.cancelHoldToTalkArmTimer()
            return event
        }
    }

    private func teardownHoldToTalkMonitors() {
        cancelHoldToTalkArmTimer()
        rightOptionHeld = false
        holdToTalkStreamingActive = false
        holdToTalkUsingFallbackRecorder = false
        if let m = globalFlagsMonitor {
            NSEvent.removeMonitor(m)
            globalFlagsMonitor = nil
        }
        if let m = localFlagsMonitor {
            NSEvent.removeMonitor(m)
            localFlagsMonitor = nil
        }
        if let m = globalKeyDownMonitor {
            NSEvent.removeMonitor(m)
            globalKeyDownMonitor = nil
        }
        if let m = localKeyDownMonitor {
            NSEvent.removeMonitor(m)
            localKeyDownMonitor = nil
        }
    }

    private func cancelHoldToTalkArmTimer() {
        holdToTalkTimer?.invalidate()
        holdToTalkTimer = nil
    }

    private func handleHoldToTalkFlagsChanged(_ event: NSEvent) {
        guard state.voiceHoldToTalkEnabled, !inHarnessMode else {
            cancelHoldToTalkArmTimer()
            return
        }

        // Right Option key (`kVK_RightOption` = 61 / 0x3D) + IOKit `NX_DEVICERALTKEYMASK` (0x40)
        let rightOptionKeyCode: UInt16 = 61
        let rightOptionMask = NSEvent.ModifierFlags(rawValue: 0x0000_0040)
        let flags = event.modifierFlags
        let otherMods = flags.intersection([.command, .control, .shift])

        // If another modifier is pressed while arming, cancel so shortcuts never trigger dictation.
        if !otherMods.isEmpty {
            cancelHoldToTalkArmTimer()
            return
        }

        let isRightOptionEvent = (event.keyCode == rightOptionKeyCode)
        let rightOptionDown = flags.contains(rightOptionMask)
            || (isRightOptionEvent && flags.contains(.option) && !flags.contains(NSEvent.ModifierFlags(rawValue: 0x0000_0020)))

        if isRightOptionEvent && rightOptionDown {
            guard !rightOptionHeld else { return }
            rightOptionHeld = true
            cancelHoldToTalkArmTimer()
            // 180ms hold debounce ensures quick Option taps & diacritics (e.g. Swedish ⌥+2 `@`) never trigger voice.
            holdToTalkTimer = Timer.scheduledTimer(withTimeInterval: 0.18, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.holdToTalkTimer = nil
                guard self.rightOptionHeld, self.state.voiceHoldToTalkEnabled, !self.inHarnessMode else { return }
                self.beginHoldToTalkStreaming()
            }
            return
        }

        // Right Option released (or all Option keys released)
        let releasedRightOption = (isRightOptionEvent && !rightOptionDown) || !flags.contains(.option)
        if releasedRightOption {
            rightOptionHeld = false
            cancelHoldToTalkArmTimer()
            if holdToTalkStreamingActive {
                holdToTalkStreamingActive = false
                if holdToTalkUsingFallbackRecorder {
                    holdToTalkUsingFallbackRecorder = false
                    if voiceRecorder.isRecording {
                        toggleLegacyVoiceDictation()
                    }
                } else if realtimeVoice.mode == .streaming {
                    realtimeVoice.stopAndCommit()
                }
            }
        }
    }

    private func beginHoldToTalkStreaming() {
        // SECURITY (P1-5): Never dismiss active modal sheets / pairing credentials / document review via hold-to-talk!
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard scope == .main else { return }
        holdToTalkStreamingActive = true
        if state.presentationMode == .osPlane && !state.isSummonedTarget {
            voiceExpandedAmbientPill = true
            state.ambientPointerHovering = true
            state.syncAmbientPillSpring()
            state.markDirty()
            requestRender()
        } else {
            controller.setFocus(.composer)
        }

        if !startRealtimeVoiceStreaming(autoCommitOnSilence: false) {
            holdToTalkUsingFallbackRecorder = true
            toggleLegacyVoiceDictation()
        }
    }

    @discardableResult
    private func startRealtimeVoiceStreaming(autoCommitOnSilence: Bool, continuousMode: Bool = false) -> Bool {
        if !continuousMode {
            voiceOutput.stop(fadeMs: 25)
        }
        guard realtimeVoice.isNativeSpeechAvailable else { return false }
        return realtimeVoice.startStreaming(
            vocabulary: buildVoiceContextVocabulary(),
            autoCommitOnSilence: autoCommitOnSilence,
            continuousMode: continuousMode
        )
    }

    /// Hydrates historical briefs for the newly selected session strictly for manual `Speak` (never auto-plays on switch/reconnect).
    private func syncActiveSessionVoiceState() {
        guard !inHarnessMode, let sid = state.activeSessionId, !sid.isEmpty else { return }
        guard hydratedBriefSessionId != sid else { return }
        hydratedBriefSessionId = sid
        pendingBaselineSeenSessions.remove(sid)
        Task { [weak self] in
            guard let self else { return }
            let fetched = await self.client.fetchSessionBriefs(sessionId: sid)
            await MainActor.run {
                // Server returns newest-first; store chronologically so `.last` is the latest committed brief.
                let ordered = Array(fetched.reversed().suffix(20))
                var merged = self.savedBriefsBySession[sid] ?? []
                for b in ordered {
                    if !merged.contains(where: { $0.id == b.id }) {
                        merged.append(b)
                    }
                    if self.briefPlaybackStatus[b.id] == nil {
                        self.briefPlaybackStatus[b.id] = .available
                    }
                }
                merged.sort { $0.createdAt < $1.createdAt }
                if merged.count > 20 {
                    merged = Array(merged.suffix(20))
                }
                self.savedBriefsBySession[sid] = merged
            }
        }
    }

    /// Handles a host-committed `voice_brief` SSE event emitted strictly on clean turn completion.
    private func handleCommittedVoiceBrief(_ brief: VoiceBriefEvent) {
        var list = savedBriefsBySession[brief.sessionId] ?? []
        if let idx = list.firstIndex(where: { $0.id == brief.id }) {
            list[idx] = brief
        } else {
            list.append(brief)
        }
        list.sort { $0.createdAt < $1.createdAt }
        if list.count > 20 {
            list = Array(list.suffix(20))
        }
        savedBriefsBySession[brief.sessionId] = list

        if activeVoiceTurnSessionId == brief.sessionId {
            activeVoiceTurnSessionId = nil
        }

        // Prevent duplicate playback for an already speaking or consumed brief.
        if let existing = briefPlaybackStatus[brief.id], existing == .speaking || existing == .consumed {
            return
        }
        if briefPlaybackStatus[brief.id] == nil {
            briefPlaybackStatus[brief.id] = .available
        }

        let isVoiceModeForSession = state.voiceModeActive && (brief.sessionId == state.activeSessionId)
        guard !inHarnessMode, (state.voiceReplyMode != .off || isVoiceModeForSession) else { return }

        // Strict single designated playback device: untargeted or foreign-device briefs never auto-play.
        guard let target = brief.targetDeviceId, !target.isEmpty, target == localClientDeviceId else {
            return
        }

        let eligible: Bool
        if isVoiceModeForSession {
            eligible = true
        } else {
            switch state.voiceReplyMode {
            case .off:
                eligible = false
            case .voiceTurns:
                eligible = brief.voiceRequested
            case .always:
                eligible = (brief.sessionId == state.activeSessionId)
            }
        }
        guard eligible else { return }

        if isVoiceModeForSession {
            // If real-time sentence-by-sentence streaming already voiced this turn's reply, mark brief consumed without double-speaking!
            if voiceModeStreamSpokeThisTurn {
                briefPlaybackStatus[brief.id] = .consumed
                return
            }
            // Drop stale briefs from interrupted prior turns, and never talk over active user speech
            if brief.createdAt < voiceModeMinBriefCreatedAtMs || state.hasLiveVoiceTranscript {
                return
            }
            voiceModeFallbackSpeakWorkItem?.cancel()
            voiceModeFallbackSpeakWorkItem = nil
            state.voiceModeLastSpokenText = brief.text
            // Seed echo-guard words before playback starts (0ms echo protection on built-in speakers)
            realtimeVoice.setTTSPlaybackActive(true, spokenText: brief.text)
        }
        briefPlaybackStatus[brief.id] = .speaking
        // Match only via strict turn-interval + digest lookup (never speculatively bind to an earlier entry if transcript B is still in flight).
        let matchedEntry: ChatEntry? = (brief.sessionId == state.activeSessionId)
            ? state.entries.last(where: { entry in
                entry.kind == "assistant"
                    && SuperspaceClient.matchBrief(forEntryId: entry.id, in: state.entries, briefs: [brief])?.id == brief.id
            })
            : nil
        let entryId = matchedEntry?.id
        if let entryId {
            voiceModeSpokenEntryIds.insert(entryId)
        }

        // If the user asked for a mode/emote walkthrough and the full assistant message contains the
        // multi-cue tour (while `submit_brief` only wrote a short summary), speak the full synced tour!
        let briefParsed = LivingOrbSpeechCueParser.parse(from: brief.text, preferShowcasing: voiceModeLastPromptWasShowcase)
        let fullWalkthroughCandidate: String? = {
            guard isVoiceModeForSession, !briefParsed.shouldUseSyncedPlayback else { return nil }
            let candidateEntry = matchedEntry ?? state.entries.last(where: { $0.kind == "assistant" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            guard let text = candidateEntry?.text else { return nil }
            let fullParsed = LivingOrbSpeechCueParser.parse(from: text, preferShowcasing: voiceModeLastPromptWasShowcase)
            return fullParsed.shouldUseSyncedPlayback ? text : nil
        }()

        let textToSpeak = fullWalkthroughCandidate ?? brief.text
        let needsSanitize = (fullWalkthroughCandidate != nil)
        speakAssistantTextWithSyncedCues(
            text: textToSpeak,
            entryId: entryId,
            sanitize: needsSanitize,
            summaryMode: false,
            preferShowcasing: voiceModeLastPromptWasShowcase,
            completion: { [weak self] succeeded in
                guard let self else { return }
                // Only mark consumed when audio actually completed; failed synthesis stays manually replayable.
                self.briefPlaybackStatus[brief.id] = succeeded ? .consumed : .failed
            }
        )
    }

    /// Announces newly arrived host-owned pending approvals/questions/plans with a short factual cue.
    /// Never reads untrusted agent text or tool payloads, and never replays pre-existing requests on connect/reconnect.
    private func handleLiveStateUpdated(sessionId: String, isBaseline: Bool) {
        guard !inHarnessMode, sessionId == state.activeSessionId else { return }

        let currentIds = Set(state.pendingRequests.map(\.id))
        if isBaseline || !pendingBaselineSeenSessions.contains(sessionId) {
            pendingBaselineSeenSessions.insert(sessionId)
            announcedPendingRequestIds.formUnion(currentIds)
            prevLivePhaseForAccessibility = state.livePhase
            lastAnnouncedAssistantEntryId = state.entries.last(where: { $0.kind == "assistant" })?.id
            if state.livePhase != "working" && state.pendingRequests.isEmpty && activeVoiceTurnSessionId == sessionId {
                activeVoiceTurnSessionId = nil
            }
            return
        }

        let newlyArrived = state.pendingRequests.filter { !$0.ended && !announcedPendingRequestIds.contains($0.id) }
        announcedPendingRequestIds.formUnion(currentIds)
        if announcedPendingRequestIds.count > 512 {
            announcedPendingRequestIds = currentIds
        }

        // Subtle VoiceOver announcements using strictly bounded, trusted static templates
        // (never reads untrusted tool/request text aloud; strictly zero-cost when VoiceOver is off).
        let prevAXPhase = prevLivePhaseForAccessibility
        prevLivePhaseForAccessibility = state.livePhase
        if let firstReq = newlyArrived.first {
            let promptMsg: String
            switch firstReq.kind {
            case "question": promptMsg = "Agent has a question"
            case "plan": promptMsg = "Plan ready for review"
            default: promptMsg = "Approval required"
            }
            accessibilityBridge.postAnnouncement(promptMsg, priority: .high)
        } else if (prevAXPhase == "working" || prevAXPhase == "starting")
                    && state.livePhase == "idle"
                    && state.pendingRequests.isEmpty {
            let latestAssistant = state.entries.last(where: {
                $0.kind == "assistant" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
            if let latestAssistant, latestAssistant.id != lastAnnouncedAssistantEntryId {
                lastAnnouncedAssistantEntryId = latestAssistant.id
                accessibilityBridge.postAnnouncement("Response ready", priority: .medium)
            } else if let lastEntry = state.entries.last, lastEntry.kind == "notice" && lastEntry.isError {
                accessibilityBridge.postAnnouncement("Agent turn failed", priority: .medium)
            }
        }

        if state.livePhase != "working" && state.pendingRequests.isEmpty && activeVoiceTurnSessionId == sessionId {
            activeVoiceTurnSessionId = nil
        }

        // Dedicated Voice Mode turn-completion & async child-wakeup handling:
        let prevPhase = prevLivePhaseForVoiceMode
        prevLivePhaseForVoiceMode = state.livePhase
        if state.voiceModeActive,
           prevPhase == "idle",
           (state.livePhase == "working" || state.livePhase == "starting") {
            if voiceModeUserPromptAwaitingStartSessionId == sessionId {
                // Ordinary user voice prompt transitioning into `working` — preserve `voiceModeLastPromptWasShowcase`!
                voiceModeUserPromptAwaitingStartSessionId = nil
            } else if voiceModePendingSend == nil,
                      voiceModeInterruptPendingSettlementSessionId == nil {
                // Async child worker / council completed and woke up the parent session: reset streaming TTS
                // dedupe state cleanly (even if prior narration is finishing) so the synthesized verdict plays!
                voiceModeTurnInterrupted = false
                voiceModeLastPromptWasShowcase = false
                resetVoiceModeStreamingTTS()
            }
        }

        // Dedicated Voice Mode real-time sentence-by-sentence streaming TTS (sub-second Time-To-First-Audio!)
        if state.voiceModeActive,
           (state.livePhase == "working" || state.livePhase == "starting"),
           !voiceModeTurnInterrupted,
           voiceModePendingSend == nil,
           state.pendingRequests.isEmpty,
           !state.hasLiveVoiceTranscript,
           let partial = state.livePartialText,
           !partial.isEmpty {
            let trimmedPartial = partial.trimmingCharacters(in: .whitespacesAndNewlines)
            let readySentences = voiceModeStreamExtractor.extractReadySentences(from: partial)
            if !readySentences.isEmpty {
                if !trimmedPartial.isEmpty {
                    voiceModeStreamedBlockPrefixes.insert(String(trimmedPartial.prefix(32)))
                }
                enqueueVoiceModeStreamedSentences(readySentences, entryId: nil)
            }
        }

        if state.livePhase == "idle", voiceModeInterruptPendingSettlementSessionId == sessionId {
            voiceModeInterruptPendingSettlementSessionId = nil
        }
        if state.voiceModeActive,
           state.livePhase == "idle",
           let pending = voiceModePendingSend,
           pending.sessionId == sessionId {
            // Confirmed turn settlement after interrupt — flush the queued voice query immediately!
            flushPendingVoiceModeSendIfMatching(expectedGen: pending.gen)
        } else if state.voiceModeActive,
                  (prevPhase == "working" || prevPhase == "starting"),
                  state.livePhase == "idle",
                  state.pendingRequests.isEmpty {
            if voiceModeTurnInterrupted {
                // Deliberately interrupted turn settled: mark any partial assistant entries as consumed
                // so fallback TTS NEVER speaks a half-finished interrupted reply!
                for e in state.entries where e.kind == "assistant" {
                    voiceModeSpokenEntryIds.insert(e.id)
                }
                voiceModeTurnInterrupted = false
            } else {
                voiceModeFallbackSpeakWorkItem?.cancel()
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self,
                          !self.inHarnessMode,
                          self.state.voiceModeActive,
                          self.state.activeSessionId == sessionId,
                          self.state.livePhase == "idle",
                          !self.voiceModeTurnInterrupted,
                          self.voiceModePendingSend == nil,
                          self.state.pendingRequests.isEmpty,
                          !self.state.hasLiveVoiceTranscript,
                          !self.voiceOutput.isSpeaking else { return }
                    if let latest = self.state.entries.last(where: { $0.kind == "assistant" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                       !self.voiceModeSpokenEntryIds.contains(latest.id) {
                        self.voiceModeSpokenEntryIds.insert(latest.id)
                        let caption = VoiceModeView.sanitizeCaptionText(latest.text)
                        if !caption.isEmpty {
                            self.state.voiceModeLastSpokenText = caption
                            self.realtimeVoice.setTTSPlaybackActive(true, spokenText: caption)
                        }
                        let preferShowcase = self.voiceModeLastPromptWasShowcase
                        self.speakAssistantTextWithSyncedCues(
                            text: latest.text,
                            entryId: latest.id,
                            sanitize: true,
                            summaryMode: !preferShowcase,
                            preferShowcasing: preferShowcase
                        )
                        self.state.markDirty()
                        self.requestRender()
                    } else if !self.state.voiceModeMuted {
                        self.scheduleVoiceModeAutoResume(delay: 0.25)
                    }
                }
                voiceModeFallbackSpeakWorkItem = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: fallback)
            }
        }

        guard let firstNew = newlyArrived.first else { return }
        // Strict single designated playback device: require an explicit, matching host-designated device.
        guard let hostDevice = state.activeSessionDeviceId,
              !hostDevice.isEmpty,
              hostDevice == localClientDeviceId else {
            return
        }

        let voiceEligible = state.voiceModeActive
            || (state.voiceReplyMode == .always)
            || (state.voiceReplyMode == .voiceTurns && activeVoiceTurnSessionId == sessionId)
        guard voiceEligible else { return }

        // Strictly host-verified factual cue (NEVER reads untrusted tool payloads and NEVER speaks
        // approval command words like "allow" aloud so speaker playback can never self-approve!)
        let cue: String
        switch firstNew.kind {
        case "permission":
            if state.voiceModeActive {
                let safeTool = firstNew.toolName
                    .replacingOccurrences(of: "mcp__superspace__", with: "")
                    .replacingOccurrences(of: "_", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let label = safeTool.isEmpty ? "an action" : String(safeTool.prefix(40))
                cue = firstNew.defaultToNo
                    ? "Sensitive permission needed for \(label). Click on screen to confirm."
                    : "Permission needed for \(label). Ready for your decision."
            } else {
                cue = "A permission request needs your approval."
            }
        case "question":
            if state.voiceModeActive, let firstQ = firstNew.questions.first, !firstQ.options.isEmpty {
                let count = min(4, firstQ.options.count)
                cue = "The agent has a question with \(count) choices on screen."
            } else {
                cue = "The agent has a question for you."
            }
        case "plan":
            cue = "A plan is ready for your review."
        default:
            cue = "An item needs your attention."
        }
        if state.voiceModeActive {
            realtimeVoice.setTTSPlaybackActive(true, spokenText: cue)
        }
        voiceOutput.speak(
            text: cue,
            entryId: nil,
            voice: state.voiceReplyPersona,
            sanitize: false,
            summaryMode: false,
            using: client
        )
    }

    private func handleRealtimeVoiceCommit(text: String, autoSendEligible: Bool) {
        state.voiceLiveFinalText = ""
        state.voiceLiveVolatileText = ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            if state.voiceModeActive {
                if !state.voiceModeMuted && state.pendingRequests.isEmpty {
                    scheduleVoiceModeAutoResume(delay: 0.25)
                }
                state.markDirty()
                requestRender()
                return
            }
            state.composerStatusNote = "No speech detected"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.markDirty()
            requestRender()
            return
        }

        // Safe hands-free voice approval / multiple-choice selection when a host-owned request is pending in Voice Mode.
        // Security invariants:
        // 1. Validate exact session AND exact `(requestId, revision)` captured when the user started speaking.
        // Directly resolve non-privileged Voice Mode Decision Cards by voice ("option 1", "choose recommended", "snooze", "next decision").
        // Security invariants:
        // 1. Strictly gated on zero pending runtime approvals so privileged approvals are never touched by voice.
        // 2. Strictly bound to the EXACT decision target (id, artifactId, artifactRevision) captured visibly at speech onset
        //    AND still visibly rendered now — mid-utterance decision switches or withdrawals fail closed.
        if state.voiceModeActive,
           state.pendingRequests.isEmpty && state.livePendingCount == 0,
           let onsetTarget = voiceModeDecisionTargetAtSpeechStart,
           let currentVisible = state.lastVoiceModeVisibleDecisionTarget,
           onsetTarget.id == currentVisible.id,
           onsetTarget.artifactId == currentVisible.artifactId,
           onsetTarget.artifactRevision == currentVisible.artifactRevision,
           let decisionAction = VoiceModeView.matchSpokenDecisionCommand(transcript: trimmed, target: onsetTarget) {
            voiceModeDecisionTargetAtSpeechStart = nil
            voiceOutput.stop(fadeMs: 20)
            controller.handle(action: decisionAction)
            if !state.voiceModeMuted && realtimeVoice.mode != .streaming {
                scheduleVoiceModeAutoResume(delay: 0.25)
            }
            state.markDirty()
            requestRender()
            return
        }
        voiceModeDecisionTargetAtSpeechStart = nil

        // Safe Voice Pulse hands-free navigation/triage commands ("brief me", "show proof", "snooze", "open thread").
        // HARD SECURITY INVARIANT: Voice Pulse commands NEVER approve, deny, or resolve runtime approvals or decisions.
        if state.voiceModeActive, let pulseCmd = VoicePulseCommand.parse(trimmed) {
            voiceOutput.stop(fadeMs: 20)
            _ = controller.handleVoicePulseCommand(pulseCmd)
            requestRender()
            return
        }

        // HARD SECURITY INVARIANT: While a runtime approval/question/plan request is pending in Voice Mode,
        // NEVER execute approval automatically by voice — keep the visual approval card visible and require an explicit human tap!
        if state.voiceModeActive, state.pendingRequests.first != nil {
            voiceModeApprovalTarget = nil
            state.composerStatusNote = "Tap Allow or Deny on screen to confirm"
            state.composerStatusExpiry = state.elapsedTime + 3.0
            state.markDirty()
            requestRender()
            return
        }

        if state.voiceModeActive && VoicePulseCommand.isDisallowedApprovalUtterance(trimmed) && state.flowNeedsYouCount > 0 {
            if !state.companionSlots.contains(.flow) {
                controller.handle(action: .toggleSlot(.flow))
            }
            if state.hasPeekableCompanionSlot {
                state.voiceModePeekVisible = true
                state.syncVoiceModePeekSpring()
            }
            state.composerStatusNote = "Tap Allow on screen to confirm"
            state.composerStatusExpiry = state.elapsedTime + 3.0
            state.markDirty()
            requestRender()
            return
        }

        if WakePhraseMatcher.isCancelPhrase(trimmed) {
            state.composerStatusNote = "Cancelled"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            if state.voiceModeActive {
                voiceModeActionGen &+= 1
                cancelVoiceModeTimers()
                voiceModePendingSend = nil
                state.voiceModePendingPromptCaption = nil
                voiceOutput.stop(fadeMs: 20)
                state.skyOrbAnimator.clearChoreography()
                if state.pendingRequests.isEmpty && (state.livePhase == "working" || state.livePhase == "starting"),
                   let sid = state.activeSessionId, !sid.isEmpty {
                    interruptOngoingVoiceModeTurn(sessionId: sid)
                }
                if !state.voiceModeMuted && state.pendingRequests.isEmpty {
                    scheduleVoiceModeAutoResume(delay: 0.30)
                }
            }
            state.markDirty()
            requestRender()
            return
        }

        // Dedicated Voice Mode path: never silently dump speech into the hidden chat composer!
        if state.voiceModeActive {
            guard state.pendingRequests.isEmpty && state.livePendingCount == 0 else {
                state.composerStatusNote = "Resolve the pending request first"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                state.markDirty()
                requestRender()
                return
            }
            let capturedSid = voiceModeUtteranceSessionId ?? state.activeSessionId
            voiceModeUtteranceSessionId = state.activeSessionId
            guard let targetSid = capturedSid, !targetSid.isEmpty else {
                state.composerStatusNote = "No active session"
                state.composerStatusExpiry = state.elapsedTime + 2.5
                state.markDirty()
                requestRender()
                return
            }
            // If user switched sessions mid-utterance, never leak speech into the wrong session!
            if let currentSid = state.activeSessionId, currentSid != targetSid {
                state.composerStatusNote = "Session changed — voice prompt discarded"
                state.composerStatusExpiry = state.elapsedTime + 2.2
                state.markDirty()
                requestRender()
                return
            }

            voiceModeActionGen &+= 1
            let sendGen = voiceModeActionGen
            voiceModeFallbackSpeakWorkItem?.cancel()
            voiceModeFallbackSpeakWorkItem = nil
            voiceModePendingSendWorkItem?.cancel()
            voiceModePendingSendWorkItem = nil
            voiceOutput.stop(fadeMs: 20)
            state.voiceModeLastSpokenText = nil
            voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0

            let needsInterrupt = (
                state.livePhase == "working"
                    || state.livePhase == "starting"
                    || voiceModeInterruptSessionId == targetSid
                    || voiceModeInterruptPendingSettlementSessionId == targetSid
            )
            if needsInterrupt {
                voiceModePendingSend = (gen: sendGen, sessionId: targetSid, text: trimmed)
                state.voiceModePendingPromptCaption = trimmed
                interruptOngoingVoiceModeTurn(sessionId: targetSid) { [weak self] ok in
                    guard let self,
                          self.voiceModeActionGen == sendGen,
                          self.voiceModePendingSend?.gen == sendGen else { return }
                    guard ok else {
                        self.voiceModePendingSend = nil
                        self.state.voiceModePendingPromptCaption = nil
                        self.state.composerStatusNote = "Could not interrupt previous turn"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 2.5
                        self.state.markDirty()
                        self.requestRender()
                        return
                    }
                    // If host already settled to idle before this callback, flush immediately;
                    // otherwise wait briefly for SSE idle settlement (with a 0.45s safety cap).
                    if self.state.livePhase == "idle" {
                        self.flushPendingVoiceModeSendIfMatching(expectedGen: sendGen)
                    } else {
                        let fallbackWork = DispatchWorkItem { [weak self] in
                            self?.flushPendingVoiceModeSendIfMatching(expectedGen: sendGen)
                        }
                        self.voiceModePendingSendWorkItem = fallbackWork
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: fallbackWork)
                    }
                }
            } else {
                voiceModePendingSend = nil
                state.voiceModePendingPromptCaption = nil
                submitVoiceModePrompt(trimmed, targetSessionId: targetSid)
            }

            if !state.voiceModeMuted && realtimeVoice.mode != .streaming {
                scheduleVoiceModeAutoResume(delay: 0.20)
            }
            state.markDirty()
            requestRender()
            return
        }

        // SECURITY (P1-5): Never mutate Composer or dismiss active modals/review sheets when delayed dictation arrives!
        let voiceCommitScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard voiceCommitScope == .main else { return }

        let existingTrimmed = state.composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        // P0 privacy guard: NEVER auto-send voice dictation when staged screenshots/clipboard attachments exist!
        let shouldAutoSend = autoSendEligible
            && state.voiceAutoSend
            && existingTrimmed.isEmpty
            && state.pendingAttachments.isEmpty
            && state.pendingRequests.isEmpty

        if shouldAutoSend {
            state.composerEditor.setText(trimmed, selectEnd: true, recordUndo: true)
            let noteBeforeSubmit = state.composerStatusNote
            if submitComposer(fromVoice: true) {
                if state.composerStatusNote == noteBeforeSubmit || state.composerStatusNote == nil {
                    state.composerStatusNote = "Sent voice prompt"
                    state.composerStatusExpiry = state.elapsedTime + 2.5
                }
            }
            state.syncAmbientPillSpring()
            state.markDirty()
            requestRender()
        } else {
            let existing = state.composerText
            if existing.isEmpty {
                state.composerEditor.setText(trimmed, selectEnd: true, recordUndo: true)
            } else if existing.hasSuffix(" ") || existing.hasSuffix("\n") {
                state.composerEditor.setText(existing + trimmed, selectEnd: true, recordUndo: true)
            } else {
                state.composerEditor.setText(existing + " " + trimmed, selectEnd: true, recordUndo: true)
            }
            if state.presentationMode == .window || state.isSummonedTarget {
                controller.setFocus(.composer)
                resetCaretBlinkTimer()
            }
            state.composerStatusNote = "Transcribed voice"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.syncAmbientPillSpring()
            state.markDirty()
            requestRender()
        }
    }

    private func toggleVoiceDictation() {
        if realtimeVoice.mode == .streaming {
            realtimeVoice.stopAndCommit()
            return
        }
        if voiceRecorder.isRecording {
            toggleLegacyVoiceDictation()
            return
        }
        if realtimeVoice.isNativeSpeechAvailable {
            if state.presentationMode == .osPlane && !state.isSummonedTarget {
                voiceExpandedAmbientPill = true
                state.ambientPointerHovering = true
                state.syncAmbientPillSpring()
            }
            if startRealtimeVoiceStreaming(autoCommitOnSilence: false) {
                return
            }
        }
        toggleLegacyVoiceDictation()
    }

    private func toggleLegacyVoiceDictation() {
        let apiClient = self.client
        let hint = state.activeSession?.title
        let wasRecording = voiceRecorder.isRecording
        if !wasRecording {
            // Starting a fresh legacy capture: bind session identity now so mid-upload switches never misroute!
            if state.voiceModeActive && voiceOutput.isSpeaking {
                return
            }
            legacyVoiceCaptureSessionId = state.activeSessionId
        } else {
            legacyVoiceTranscribing = true
        }
        let capturedSessionId = legacyVoiceCaptureSessionId
        voiceRecorder.toggleRecording(
            baseURL: apiClient.baseURL,
            keyProvider: { [weak apiClient] in apiClient?.currentVerifiedSecret() },
            hint: hint
        ) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.legacyVoiceTranscribing = false
                switch result {
                case .success(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if self.state.voiceModeActive {
                        if let captured = capturedSessionId,
                           let current = self.state.activeSessionId,
                           captured != current {
                            if !self.state.voiceModeMuted && self.state.pendingRequests.isEmpty {
                                self.scheduleVoiceModeAutoResume(delay: 0.25)
                            }
                            return
                        }
                        self.voiceModeUtteranceSessionId = capturedSessionId ?? self.state.activeSessionId
                        self.handleRealtimeVoiceCommit(text: trimmed, autoSendEligible: true)
                        return
                    }
                    guard !trimmed.isEmpty else {
                        self.state.composerStatusNote = "No speech detected"
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                        self.state.markDirty()
                        return
                    }
                    // SECURITY (P1-5): Never dismiss an active modal/review sheet when delayed legacy dictation returns!
                    let legacyScope = KeyboardFocusNavigator.activeScope(state: self.state, commandPalette: self.renderer.commandPalette)
                    guard legacyScope == .main else { return }
                    let existing = self.state.composerText
                    if existing.isEmpty {
                        self.state.composerEditor.setText(trimmed, selectEnd: true, recordUndo: true)
                    } else if existing.hasSuffix(" ") || existing.hasSuffix("\n") {
                        self.state.composerEditor.setText(existing + trimmed, selectEnd: true, recordUndo: true)
                    } else {
                        self.state.composerEditor.setText(existing + " " + trimmed, selectEnd: true, recordUndo: true)
                    }
                    self.controller.setFocus(.composer)
                    self.resetCaretBlinkTimer()
                    self.state.composerStatusNote = "Transcribed voice"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 2.5
                    self.state.markDirty()

                case .failure(let err):
                    let msg = err.localizedDescription.isEmpty ? "Voice dictation unavailable" : err.localizedDescription
                    self.state.composerStatusNote = msg
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.5
                    if self.state.voiceModeActive && !self.state.voiceModeMuted && self.state.pendingRequests.isEmpty {
                        self.scheduleVoiceModeAutoResume(delay: 0.45)
                    }
                    self.state.markDirty()
                }
            }
        }
    }

    private func handleEscapeAction() {
        if realtimeVoice.mode == .streaming {
            holdToTalkStreamingActive = false
            realtimeVoice.cancelStreaming()
            state.composerStatusNote = "Cancelled"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.markDirty()
            requestRender()
            return
        }
        if voiceRecorder.isRecording {
            holdToTalkStreamingActive = false
            holdToTalkUsingFallbackRecorder = false
            voiceRecorder.cancel()
            state.composerStatusNote = "Cancelled"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.markDirty()
            requestRender()
            return
        }
        if state.newSessionSheet.isOpen || state.pairHostSheet.isOpen ||
            renderer.commandPalette.isOpen || state.settingsOpen || renderer.selection.searchOpen {
            controller.setFocus(.none)
            return
        }
        if state.composerFocused {
            if state.composerEditor.hasMarkedText {
                state.composerEditor.unmarkText()
                resetCaretBlinkTimer()
                state.markDirty()
            } else if !state.composerEditor.isEmpty {
                state.composerEditor.clear()
                state.composerHeightPt = 44
                resetCaretBlinkTimer()
                state.markDirty()
            } else {
                controller.setFocus(.none)
            }
        } else if state.expansionSpring.target > 0.5 {
            state.setFullscreen(false)
        } else if renderer.selection.hasSelection {
            renderer.selection.clearSelection()
            state.markDirty()
        } else if controller.handleFlowKeyCommand(.escape) {
            return
        } else if state.presentationMode == .osPlane && state.isSummonedTarget {
            controller.handle(action: .toggleSpaceSummon)
        }
    }

    func handleModalSheetAction(_ action: ModalSheetHitAction) {
        switch action {
        case .dismissSheet:
            controller.setFocus(.none)
        case .selectNewSessionFolder(let idx):
            state.newSessionSheet.selectFolder(at: idx)
            state.markDirty()
        case .cycleNewSessionFolder(let delta):
            state.newSessionSheet.cycleFolder(delta: delta)
            state.markDirty()
        case .toggleNewSessionFolderBrowser:
            state.newSessionSheet.toggleFolderBrowser()
            window?.makeFirstResponder(self)
            resetCaretBlinkTimer()
            state.markDirty()
        case .focusNewSessionFolderSearch:
            controller.focusSecondaryTextField(.newSessionFolderSearch, fromKeyboard: false)
            resetCaretBlinkTimer()
        case .toggleNewSessionLocalBrowse:
            if state.newSessionSheet.browsingLocalDisk {
                state.newSessionSheet.browsingLocalDisk = false
                state.newSessionSheet.folderScrollY = 0
                state.newSessionSheet.folderHighlightIndex = 0
            } else {
                let startDir = state.newSessionSheet.selectedFolder.isEmpty
                    ? NSHomeDirectory()
                    : state.newSessionSheet.selectedFolder
                state.newSessionSheet.navigateLocalDirectory(startDir)
            }
            state.markDirty()
        case .navigateLocalDir(let path):
            state.newSessionSheet.navigateLocalDirectory(path)
            state.markDirty()
        case .selectLocalDirAsFolder(let path):
            state.newSessionSheet.selectLocalDirectoryAsFolder(path)
            state.markDirty()
        case .selectNewSessionBackend(let idx):
            state.newSessionSheet.selectBackend(at: idx)
            state.markDirty()
        case .selectNewSessionMode(let idx):
            state.newSessionSheet.selectMode(at: idx)
            state.markDirty()
        case .focusNewSessionPrompt:
            if state.newSessionSheet.folderBrowserOpen {
                state.newSessionSheet.folderBrowserOpen = false
            }
            window?.makeFirstResponder(self)
            state.markDirty()
        case .submitNewSession:
            submitNewSessionSheet()
        case .focusPairHostURL:
            state.pairHostSheet.focusedField = .hostURL
            window?.makeFirstResponder(self)
            state.markDirty()
        case .focusPairCode:
            state.pairHostSheet.focusedField = .code
            window?.makeFirstResponder(self)
            state.markDirty()
        case .submitPairCode:
            submitPairHostSheet()
        }
    }

    private func submitNewSessionSheet() {
        guard !state.newSessionSheet.isSubmitting else { return }
        let prompt = state.newSessionSheet.promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            state.newSessionSheet.errorMessage = "Enter a prompt to start the session"
            state.markDirty()
            return
        }
        let cwd = state.newSessionSheet.selectedFolder.isEmpty
            ? FileManager.default.currentDirectoryPath
            : state.newSessionSheet.selectedFolder
        let backend = state.newSessionSheet.selectedBackendId
        let mode = state.newSessionSheet.selectedModeId

        let submitEpoch = state.modalInstanceEpoch
        state.newSessionSheet.isSubmitting = true
        state.newSessionSheet.errorMessage = nil
        state.markDirty()

        Task { [weak self] in
            guard let self else { return }
            let result = await self.client.createSessionResult(
                cwd: cwd,
                backend: backend,
                prompt: prompt,
                permissionMode: mode
            )
            DispatchQueue.main.async {
                guard self.state.modalInstanceEpoch == submitEpoch else { return }
                self.state.newSessionSheet.isSubmitting = false
                if result.ok {
                    self.state.newSessionSheet.promptText = ""
                    self.state.newSessionSheet.errorMessage = nil
                    self.controller.setFocus(.none)
                } else {
                    self.state.newSessionSheet.errorMessage = result.message
                }
                self.state.markDirty()
            }
        }
    }

    private func submitPairHostSheet() {
        guard !state.pairHostSheet.isSubmitting else { return }
        guard state.pairHostSheet.canSubmit else {
            state.pairHostSheet.statusMessage = "Enter a valid host URL (localhost or *.ts.net) and 6-digit code / pair link"
            state.pairHostSheet.isError = true
            state.markDirty()
            return
        }
        let targetHost = state.pairHostSheet.hostURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = state.pairHostSheet.codeDigits
        let submitEpoch = state.modalInstanceEpoch
        // SECURITY INVARIANT: Immediately wipe pairing secret & undo history from editor state on submit
        // so failed or in-flight pairing attempts never leave plaintext credentials or undo recovery behind.
        state.pairHostSheet.clearSecretImmediately()
        state.pairHostSheet.isSubmitting = true
        state.pairHostSheet.statusMessage = secret.isEmpty ? "Connecting…" : "Pairing…"
        state.pairHostSheet.isError = false
        resetCaretBlinkTimer()
        state.markDirty()

        Task { [weak self] in
            guard let self else { return }
            let result = await self.client.switchHostAndPair(hostURLString: targetHost, secretInput: secret)
            DispatchQueue.main.async {
                guard self.state.modalInstanceEpoch == submitEpoch else { return }
                self.state.pairHostSheet.isSubmitting = false
                if result.ok {
                    self.state.pairHostSheet.reset(hostURL: self.state.hostURL.absoluteString)
                    self.controller.setFocus(.none)
                    self.state.composerStatusNote = result.message
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.5
                } else {
                    self.state.pairHostSheet.statusMessage = result.message
                    self.state.pairHostSheet.isError = true
                }
                self.state.markDirty()
            }
        }
    }

    // MARK: - Keyboard Dispatch (Search, Selection, Terminal PTY, Web OSR, Composer)

    /// Returns the live `(artifactId, revision)` target when the inline Document Review feedback editor
    /// is actively focused and still backed by a visible, non-withdrawn document artifact at that exact revision.
    /// Automatically clears stale focus if the surface closed, artifact changed, revision bumped, or was withdrawn.
    private func activeDocumentReviewNoteTarget() -> (artifactId: String, revision: Int)? {
        guard state.focusTarget == .documentReviewNote else { return nil }
        guard !state.newSessionSheet.isOpen,
              !state.pairHostSheet.isOpen,
              !renderer.commandPalette.isOpen,
              !state.voiceModeActive,
              !state.showOrbQuickMenu,
              state.companionSlots.contains(.surface),
              let openKey = state.documentReviewFeedbackOpenForKey else {
            controller.setFocus(.none)
            return nil
        }
        let parts = openKey.split(separator: "#", maxSplits: 1)
        guard parts.count == 2, let rev = Int(parts[1]) else {
            state.documentReviewFeedbackOpenForKey = nil
            controller.setFocus(.none)
            return nil
        }
        let artId = String(parts[0])
        if let activeArt = state.selectedArtifact ?? state.spaceArtifacts.first(where: { $0.id == artId }) {
            guard activeArt.id == artId,
                  activeArt.kind == "document",
                  activeArt.reviewState != "withdrawn",
                  activeArt.revision == rev else {
                state.documentReviewFeedbackOpenForKey = nil
                controller.setFocus(.none)
                return nil
            }
        }
        return (artId, rev)
    }

    // MARK: - Unified Secondary Text Field Accessors, Pointer Editing & Keyboard Dispatch

    /// Returns the currently focused secondary text field allowed in the active navigation scope
    /// (nil when Composer, Terminal, Orb Quick Menu, or a non-text keyboard-focused button/toggle owns focus).
    func activeFocusedSecondaryFieldID() -> SecondaryTextFieldID? {
        if case .control = state.keyboardFocusTarget {
            return nil
        }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if scope == .orbQuickMenu {
            return nil
        }
        let candidate: SecondaryTextFieldID? = {
            if activeDocumentReviewNoteTarget() != nil {
                return .documentReviewNote
            }
            if state.newSessionSheet.isOpen {
                if state.newSessionSheet.folderBrowserOpen {
                    return state.newSessionSheet.browsingLocalDisk ? nil : .newSessionFolderSearch
                }
                return .newSessionPrompt
            }
            if state.pairHostSheet.isOpen {
                return (state.pairHostSheet.focusedField == .hostURL) ? .pairHostURL : .pairHostCode
            }
            if renderer.commandPalette.isOpen {
                return renderer.commandPalette.isInActionPanel ? .commandPaletteSubAction : .commandPaletteQuery
            }
            if state.companionSlots.contains(.settings) && state.settingsSearchFocused {
                return .settingsSearch
            }
            if state.companionSlots.contains(.appWindow) && state.selectedAppWindowID == nil && state.appWindowFilterFocused {
                return .appWindowFilter
            }
            if renderer.selection.searchOpen && (state.focusTarget == .findBar || !state.composerFocused) {
                return .findInThread
            }
            return nil
        }()
        guard let fid = candidate,
              KeyboardFocusNavigator.isSecondaryFieldAllowed(fid, in: scope) else {
            return nil
        }
        return fid
    }

    func secondaryEditorSnapshot(for id: SecondaryTextFieldID) -> TextEditorState {
        switch id {
        case .commandPaletteQuery: return renderer.commandPalette.queryEditor
        case .commandPaletteSubAction: return renderer.commandPalette.subActionQueryEditor
        case .settingsSearch: return state.settingsSearchEditor
        case .findInThread: return renderer.selection.searchEditor
        case .appWindowFilter: return state.appWindowFilterEditor
        case .documentReviewNote: return state.documentReviewNoteEditor
        case .newSessionFolderSearch: return state.newSessionSheet.folderSearchEditor
        case .newSessionPrompt: return state.newSessionSheet.promptEditor
        case .pairHostURL: return state.pairHostSheet.hostURLEditor
        case .pairHostCode: return state.pairHostSheet.codeEditor
        }
    }

    private func secondaryMaxLength(for id: SecondaryTextFieldID) -> Int? {
        switch id {
        case .settingsSearch, .appWindowFilter: return 80
        case .pairHostCode: return PairHostSheetState.maxCodeLength
        default: return nil
        }
    }

    private func isSecondaryFieldMultiline(_ id: SecondaryTextFieldID) -> Bool {
        id == .documentReviewNote || id == .newSessionPrompt
    }

    func mutateSecondaryEditor(for id: SecondaryTextFieldID, _ body: (inout TextEditorState) -> Void) {
        switch id {
        case .commandPaletteQuery:
            let prev = renderer.commandPalette.queryEditor.text
            body(&renderer.commandPalette.queryEditor)
            if renderer.commandPalette.queryEditor.text != prev {
                controller.syncCommandPaletteQueryFromEditor()
            }
        case .commandPaletteSubAction:
            let prev = renderer.commandPalette.subActionQueryEditor.text
            body(&renderer.commandPalette.subActionQueryEditor)
            if renderer.commandPalette.subActionQueryEditor.text != prev {
                renderer.commandPalette.refreshSubActionResults()
            }
        case .settingsSearch:
            let prev = state.settingsSearchEditor.text
            body(&state.settingsSearchEditor)
            if state.settingsSearchEditor.text != prev {
                state.settingsScrollSpring.snap(to: 0)
                state.settingsScrollY = 0
            }
        case .findInThread:
            let prev = renderer.selection.searchEditor.text
            body(&renderer.selection.searchEditor)
            if renderer.selection.searchEditor.text != prev {
                controller.refreshFindMatches()
            }
        case .appWindowFilter:
            let prev = state.appWindowFilterEditor.text
            body(&state.appWindowFilterEditor)
            if state.appWindowFilterEditor.text != prev {
                state.appWindowScrollY = 0
            }
        case .documentReviewNote:
            body(&state.documentReviewNoteEditor)
        case .newSessionFolderSearch:
            guard !state.newSessionSheet.isSubmitting else { return }
            let prev = state.newSessionSheet.folderSearchEditor.text
            body(&state.newSessionSheet.folderSearchEditor)
            if state.newSessionSheet.folderSearchEditor.text != prev {
                state.newSessionSheet.noteFolderSearchEdited()
            }
        case .newSessionPrompt:
            guard !state.newSessionSheet.isSubmitting else { return }
            let prev = state.newSessionSheet.promptEditor.text
            body(&state.newSessionSheet.promptEditor)
            if state.newSessionSheet.promptEditor.text != prev {
                state.newSessionSheet.errorMessage = nil
            }
        case .pairHostURL:
            guard !state.pairHostSheet.isSubmitting else { return }
            let prev = state.pairHostSheet.hostURLEditor.text
            body(&state.pairHostSheet.hostURLEditor)
            if state.pairHostSheet.hostURLEditor.text != prev && state.pairHostSheet.isError {
                state.pairHostSheet.isError = false
                state.pairHostSheet.statusMessage = nil
            }
        case .pairHostCode:
            guard !state.pairHostSheet.isSubmitting else { return }
            let prev = state.pairHostSheet.codeEditor.text
            body(&state.pairHostSheet.codeEditor)
            if state.pairHostSheet.codeEditor.text != prev && state.pairHostSheet.isError {
                state.pairHostSheet.isError = false
                state.pairHostSheet.statusMessage = nil
            }
        }
        resetCaretBlinkTimer()
        state.markDirty()
    }

    /// Click-to-caret, double-click word-select, and drag-select initiation for EVERY secondary text field.
    private func handleSecondaryTextFieldClickIfHit(
        at pt: CGPoint,
        event: NSEvent,
        regionAction: HitAction?
    ) -> Bool {
        if let action = regionAction, !KeyboardFocusNavigator.isTextFieldFocusAction(action) {
            return false
        }
        guard let scene = renderer.lastScene else { return false }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard let field = scene.secondaryTextFields.reversed().first(where: {
            KeyboardFocusNavigator.isSecondaryFieldAllowed($0.id, in: scope) && $0.frameRectPt.contains(pt)
        }) else {
            return false
        }

        controller.focusSecondaryTextField(field.id, fromKeyboard: false)
        let shiftHeld = event.modifierFlags.contains(.shift)
        let clickCount = max(1, event.clickCount)

        if field.id == .pairHostCode {
            state.pairHostSheet.handleCodePointerDown(at: pt, in: field.textRectPt, clickCount: clickCount, shiftHeld: shiftHeld)
        } else if field.isMultiline {
            let snap = secondaryEditorSnapshot(for: field.id)
            let layout = TextEditorLayout.compute(
                text: snap.text,
                atlas: renderer.atlas,
                role: field.role,
                fontSizePt: field.fontSizePt,
                lineHeightPt: field.lineHeightPt,
                maxWidthPt: Float(max(32, field.textRectPt.width))
            )
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handlePointerDown(
                    at: pt,
                    in: field.textRectPt,
                    clickCount: clickCount,
                    shiftHeld: shiftHeld,
                    layout: layout,
                    atlas: renderer.atlas
                )
            }
        } else {
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handleSingleLinePointerDown(
                    at: pt,
                    in: field.textRectPt,
                    scrollX: field.scrollX,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    clickCount: clickCount,
                    shiftHeld: shiftHeld,
                    atlas: renderer.atlas
                )
            }
        }

        secondaryFieldSelectionDragging = (clickCount == 1) ? field.id : nil
        resetCaretBlinkTimer()
        state.markDirty()
        return true
    }

    private func handleSecondaryFieldPointerDrag(field: RenderedSecondaryTextField, to pt: CGPoint) {
        if field.id == .pairHostCode {
            state.pairHostSheet.handleCodePointerDrag(to: pt, in: field.textRectPt)
            return
        }
        if field.isMultiline {
            let snap = secondaryEditorSnapshot(for: field.id)
            let layout = TextEditorLayout.compute(
                text: snap.text,
                atlas: renderer.atlas,
                role: field.role,
                fontSizePt: field.fontSizePt,
                lineHeightPt: field.lineHeightPt,
                maxWidthPt: Float(max(32, field.textRectPt.width))
            )
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handlePointerDrag(to: pt, in: field.textRectPt, layout: layout, atlas: renderer.atlas)
            }
        } else {
            mutateSecondaryEditor(for: field.id) { editor in
                editor.handleSingleLinePointerDrag(
                    to: pt,
                    in: field.textRectPt,
                    scrollX: field.scrollX,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    atlas: renderer.atlas
                )
            }
        }
    }

    /// Direct, IME-bypassing keyboard handler for the secure `pairHostCode` field.
    /// Supports full cursor movement, word/line jumps, selection, Backspace/Forward Delete, and numeric typing
    /// while NEVER routing plaintext credentials through `NSTextInputClient` preedit or `CoreTextAtlas`.
    private func handleSecurePairCodeKeyDown(_ event: NSEvent, flags: NSEvent.ModifierFlags, chars: String) {
        let shift = flags.contains(.shift)
        let option = flags.contains(.option)
        let command = flags.contains(.command)
        let control = flags.contains(.control)

        // Ctrl+A / Ctrl+E / Ctrl+B / Ctrl+F / Ctrl+D / Ctrl+H / Ctrl+K
        if control && !command && !option {
            switch chars.lowercased() {
            case "a":
                state.pairHostSheet.applyCommand(shift ? .moveToBeginningOfLineAndModifySelection : .moveToBeginningOfLine)
            case "e":
                state.pairHostSheet.applyCommand(shift ? .moveToEndOfLineAndModifySelection : .moveToEndOfLine)
            case "b":
                state.pairHostSheet.applyCommand(shift ? .moveLeftAndModifySelection : .moveLeft)
            case "f":
                state.pairHostSheet.applyCommand(shift ? .moveRightAndModifySelection : .moveRight)
            case "h":
                state.pairHostSheet.applyCommand(.deleteBackward)
            case "d":
                state.pairHostSheet.applyCommand(.deleteForward)
            case "k":
                state.pairHostSheet.applyCommand(.deleteToEndOfLine)
            default:
                break
            }
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        switch event.keyCode {
        case 123: // Left Arrow
            if command {
                state.pairHostSheet.applyCommand(shift ? .moveToBeginningOfLineAndModifySelection : .moveToBeginningOfLine)
            } else if option {
                state.pairHostSheet.applyCommand(shift ? .moveWordLeftAndModifySelection : .moveWordLeft)
            } else {
                state.pairHostSheet.applyCommand(shift ? .moveLeftAndModifySelection : .moveLeft)
            }
        case 124: // Right Arrow
            if command {
                state.pairHostSheet.applyCommand(shift ? .moveToEndOfLineAndModifySelection : .moveToEndOfLine)
            } else if option {
                state.pairHostSheet.applyCommand(shift ? .moveWordRightAndModifySelection : .moveWordRight)
            } else {
                state.pairHostSheet.applyCommand(shift ? .moveRightAndModifySelection : .moveRight)
            }
        case 115: // Home
            state.pairHostSheet.applyCommand(shift ? .moveToBeginningOfLineAndModifySelection : .moveToBeginningOfLine)
        case 119: // End
            state.pairHostSheet.applyCommand(shift ? .moveToEndOfLineAndModifySelection : .moveToEndOfLine)
        case 51: // Backspace
            if command {
                state.pairHostSheet.applyCommand(.deleteToBeginningOfLine)
            } else if option {
                state.pairHostSheet.applyCommand(.deleteWordBackward)
            } else {
                state.pairHostSheet.applyCommand(.deleteBackward)
            }
        case 117: // Forward Delete (`fn+Delete`)
            if option {
                state.pairHostSheet.applyCommand(.deleteWordForward)
            } else {
                state.pairHostSheet.applyCommand(.deleteForward)
            }
        default:
            if !command && !control,
               let typed = event.characters, !typed.isEmpty,
               typed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && ($0.value < 0xF700 || $0.value > 0xF8FF) }) {
                state.pairHostSheet.handleInput(typed)
            }
        }
        resetCaretBlinkTimer()
        state.markDirty()
    }

    override func keyDown(with event: NSEvent) {
        state.noteUserInput()
        state.markDirty()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let meaningfulMods = flags.intersection([.command, .control, .option, .shift])
        let noMeaningfulMods = meaningfulMods.isEmpty
        let chars = event.charactersIgnoringModifiers ?? ""

        // 0. Terminal PTY focused: forward normal Tab/Shift+Tab/Esc to PTY; `Ctrl+Tab` / `Ctrl+Shift+Tab` escapes cleanly!
        if state.terminalFocused
            && state.companionSlots.contains(.terminal)
            && !hasBlockingModalOpen
            && !state.showOrbQuickMenu
            && activeDocumentReviewNoteTarget() == nil {
            if event.keyCode == 48 && flags.contains(.control) && !flags.contains(.command) {
                controller.setFocus(.none)
                if let scene = renderer.lastScene {
                    controller.stepKeyboardFocus(direction: flags.contains(.shift) ? -1 : 1, in: scene)
                }
                resetCaretBlinkTimer()
                return
            }
        }

        // Isolate focused Native Document Review feedback note editor AHEAD of global shortcuts
        // so ⌘Return submits feedback (never toggles fullscreen), ⌘V pastes into the note (never composer),
        // and global ⌘K / ⌘P / etc. never steal keystrokes while editing review feedback.
        if activeFocusedSecondaryFieldID() == .documentReviewNote,
           let reviewTarget = activeDocumentReviewNoteTarget() {
            syncIMETarget(.secondary(.documentReviewNote))
            let composing = state.documentReviewNoteEditor.hasMarkedText
            if !composing && event.keyCode == 53 { // Escape cancels feedback editor
                controller.handle(action: .cancelDocumentReviewFeedback)
                return
            }
            if !composing && event.keyCode == 48 && !flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option) {
                if let scene = renderer.lastScene {
                    controller.stepKeyboardFocus(direction: flags.contains(.shift) ? -1 : 1, in: scene)
                    resetCaretBlinkTimer()
                }
                return
            }
            if flags.contains(.command) {
                let lower = chars.lowercased()
                if event.keyCode == 36 || event.keyCode == 76 || lower == "\r" {
                    controller.handle(action: .submitDocumentReview(
                        artifactId: reviewTarget.artifactId,
                        action: "changes_requested",
                        expectedRevision: reviewTarget.revision
                    ))
                    return
                }
                if lower == "v" { paste(nil); return }
                if lower == "c" { copy(nil); return }
                if lower == "x" { cut(nil); return }
                if lower == "a" { selectAll(nil); return }
                if lower == "z" {
                    if flags.contains(.shift) { redo(nil) } else { undo(nil) }
                    return
                }
                if event.keyCode == 123 || event.keyCode == 124 || event.keyCode == 125 || event.keyCode == 126 || event.keyCode == 51 {
                    interpretKeyEvents([event])
                    resetCaretBlinkTimer()
                    state.markDirty()
                    return
                }
                // Consume all other Cmd shortcuts while focused inside the feedback editor
                return
            }
            if !composing && (event.keyCode == 36 || event.keyCode == 76) { // Return submits unless Shift/Option held (newline)
                if !flags.contains(.shift) && !flags.contains(.option) {
                    controller.handle(action: .submitDocumentReview(
                        artifactId: reviewTarget.artifactId,
                        action: "changes_requested",
                        expectedRevision: reviewTarget.revision
                    ))
                    return
                }
                state.documentReviewNoteEditor.insertText("\n")
                resetCaretBlinkTimer()
                state.markDirty()
                return
            }
            // Route through macOS Text Input System (`NSTextInputClient`) for full IME, dead keys, accents & editing!
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        // Standard Cmd+Arrows / Cmd+Backspace editing keys inside ANY focused text field MUST reach the editor
        // instead of falling through to global command shortcuts!
        if flags.contains(.command) {
            let editingNavOrDelete = (event.keyCode == 123 || event.keyCode == 124 || event.keyCode == 125 || event.keyCode == 126 || event.keyCode == 51)
            if editingNavOrDelete {
                if let fid = activeFocusedSecondaryFieldID() {
                    if fid == .pairHostCode {
                        handleSecurePairCodeKeyDown(event, flags: flags, chars: chars)
                    } else {
                        syncIMETarget(.secondary(fid))
                        interpretKeyEvents([event])
                        resetCaretBlinkTimer()
                        state.markDirty()
                    }
                    return
                }
                if state.composerFocused && !hasBlockingModalOpen {
                    syncIMETarget(.composer)
                    interpretKeyEvents([event])
                    resetCaretBlinkTimer()
                    state.markDirty()
                    return
                }
            }
            if handleGlobalCommandShortcut(event) {
                return
            }
            let lower = chars.lowercased()
            if lower == "c" { copy(nil); return }
            if lower == "x" { cut(nil); return }
            if lower == "v" { paste(nil); return }
            if lower == "a" { selectAll(nil); return }
            if lower == "z" {
                if flags.contains(.shift) { redo(nil) } else { undo(nil) }
                return
            }
            return
        }

        // Universal `Tab` / `Shift+Tab` scope-aware keyboard navigation (except PTY / Web OSR / SwiftUI preview / active IME)
        if event.keyCode == 48
            && !flags.contains(.command)
            && !flags.contains(.control)
            && !flags.contains(.option)
            && !hasMarkedText() {
            let foreignViewportFocused = !hasBlockingModalOpen
                && !state.showOrbQuickMenu
                && (state.terminalFocused || state.webSlotFocused || state.swiftuiSlotFocused)
            if !foreignViewportFocused, let scene = renderer.lastScene {
                controller.stepKeyboardFocus(direction: flags.contains(.shift) ? -1 : 1, in: scene)
                resetCaretBlinkTimer()
                return
            }
        }

        // Keyboard-focused non-text control activation (`Space`, `Return`, `↑`/`↓`, `Esc`)
        if case .control = state.keyboardFocusTarget, let scene = renderer.lastScene {
            let activeScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
            if event.keyCode == 53 { // Escape
                if state.showOrbQuickMenu {
                    controller.handle(action: .dismissOrbQuickMenu)
                } else if state.newSessionSheet.isOpen || state.pairHostSheet.isOpen {
                    controller.setFocus(.none)
                } else if renderer.commandPalette.isOpen {
                    if !controller.exitCommandPaletteActionPanel() {
                        controller.setFocus(.none)
                    }
                } else if activeScope == .documentReview {
                    controller.handle(action: .cancelDocumentReviewFeedback)
                } else {
                    state.clearKeyboardFocus()
                }
                return
            }
            if (event.keyCode == 49 || event.keyCode == 36 || event.keyCode == 76) && noMeaningfulMods {
                if controller.activateKeyboardFocus(in: scene) {
                    resetCaretBlinkTimer()
                    return
                }
                // SECURITY (P1-6): If the previously focused control disappeared, clear stale focus and consume
                // Space/Return rather than falling through to unintended Composer submission!
                state.clearKeyboardFocus()
                state.markDirty()
                return
            }
            if renderer.commandPalette.isOpen && noMeaningfulMods {
                if event.keyCode == 124 && !renderer.commandPalette.isInActionPanel {
                    if controller.enterCommandPaletteActionPanel() {
                        resetCaretBlinkTimer()
                        return
                    }
                } else if event.keyCode == 123 && renderer.commandPalette.isInActionPanel {
                    if controller.exitCommandPaletteActionPanel() {
                        resetCaretBlinkTimer()
                        return
                    }
                }
            }
            if (event.keyCode == 125 || event.keyCode == 126) && noMeaningfulMods {
                let delta = (event.keyCode == 125) ? 1 : -1
                if renderer.commandPalette.isOpen {
                    renderer.commandPalette.moveSelection(delta: delta)
                    if let selItem = renderer.commandPalette.selectedItem() {
                        let key = "palette:\(String(describing: selItem.action))"
                        state.keyboardFocusTarget = .control(key)
                    }
                    state.markDirty()
                    return
                }
                if controller.stepDirectionalKeyboardFocus(delta: delta, in: scene) {
                    return
                }
            }
            // In modals/palette/orbQuickMenu/documentReview, consume stray keys so background composer/shortcuts never fire!
            if state.showOrbQuickMenu
                || state.newSessionSheet.isOpen
                || state.pairHostSheet.isOpen
                || renderer.commandPalette.isOpen
                || activeScope == .documentReview {
                return
            }
        }

        if state.showOrbQuickMenu
            && !state.newSessionSheet.isOpen && !state.pairHostSheet.isOpen && !renderer.commandPalette.isOpen {
            if event.keyCode == 53 {
                controller.handle(action: .dismissOrbQuickMenu)
            } else if (event.keyCode == 125 || event.keyCode == 126), let scene = renderer.lastScene {
                controller.stepDirectionalKeyboardFocus(delta: event.keyCode == 125 ? 1 : -1, in: scene)
            }
            return
        }

        if event.keyCode == 53 && state.voiceModeActive
            && !state.newSessionSheet.isOpen && !state.pairHostSheet.isOpen && !renderer.commandPalette.isOpen {
            controller.handle(action: .exitVoiceMode)
            return
        }

        if event.keyCode == 49 && state.voiceModeActive
            && !state.newSessionSheet.isOpen && !state.pairHostSheet.isOpen && !renderer.commandPalette.isOpen
            && flags.isEmpty {
            controller.handle(action: .voiceModeOrbTap)
            return
        }

        if event.keyCode == 53 && voiceOutput.isSpeaking {
            voiceOutput.stop(fadeMs: 25)
            return
        }

        // 0A. Active Floating Liquid Glass "New Session" sheet (`⌘N`)
        if state.newSessionSheet.isOpen {
            let fieldId: SecondaryTextFieldID = (state.newSessionSheet.folderBrowserOpen && !state.newSessionSheet.browsingLocalDisk)
                ? .newSessionFolderSearch
                : .newSessionPrompt
            syncIMETarget(.secondary(fieldId))
            let composing = secondaryEditorSnapshot(for: fieldId).hasMarkedText
            if state.newSessionSheet.folderBrowserOpen {
                if !composing {
                    if event.keyCode == 53 { // Escape closes just the folder browser
                        state.newSessionSheet.folderBrowserOpen = false
                        state.markDirty()
                        return
                    }
                    if event.keyCode == 125 { // Down arrow
                        state.newSessionSheet.stepFolderHighlight(delta: 1)
                        state.markDirty()
                        return
                    }
                    if event.keyCode == 126 { // Up arrow
                        state.newSessionSheet.stepFolderHighlight(delta: -1)
                        state.markDirty()
                        return
                    }
                    if event.keyCode == 36 || event.keyCode == 76 { // Enter commits highlighted folder
                        state.newSessionSheet.commitHighlightedFolder()
                        state.markDirty()
                        return
                    }
                }
                if !state.newSessionSheet.browsingLocalDisk {
                    interpretKeyEvents([event])
                    resetCaretBlinkTimer()
                    state.markDirty()
                }
                return
            }
            if !composing {
                if event.keyCode == 53 { // Escape
                    controller.setFocus(.none)
                    return
                }
                if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter submits unless Shift/Option held (newline)
                    if flags.contains(.shift) || flags.contains(.option) {
                        mutateSecondaryEditor(for: .newSessionPrompt) { $0.apply(.insertNewline) }
                    } else {
                        submitNewSessionSheet()
                    }
                    return
                }
            }
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        // 0B. Active Floating Liquid Glass "Pair Host" sheet (`⌘P`: Host URL + secure Pairing Code)
        if state.pairHostSheet.isOpen {
            let isHostURLField = (state.pairHostSheet.focusedField == .hostURL)
            let fieldId: SecondaryTextFieldID = isHostURLField ? .pairHostURL : .pairHostCode
            syncIMETarget(.secondary(fieldId))
            let composing = isHostURLField && state.pairHostSheet.hostURLEditor.hasMarkedText
            if !composing {
                if event.keyCode == 53 { // Escape
                    controller.setFocus(.none)
                    return
                }
                if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                    submitPairHostSheet()
                    return
                }
            }
            if isHostURLField {
                if !state.pairHostSheet.isSubmitting {
                    interpretKeyEvents([event])
                    resetCaretBlinkTimer()
                    state.markDirty()
                }
            } else {
                handleSecurePairCodeKeyDown(event, flags: flags, chars: chars)
            }
            return
        }

        // 0. Active Liquid Glass `⌘K` Command Palette (2-stage Raycast Action Panel) typing & navigation
        if renderer.commandPalette.isOpen {
            let fieldId: SecondaryTextFieldID = renderer.commandPalette.isInActionPanel ? .commandPaletteSubAction : .commandPaletteQuery
            syncIMETarget(.secondary(fieldId))
            let editor = secondaryEditorSnapshot(for: fieldId)
            let composing = editor.hasMarkedText
            if !composing {
                if event.keyCode == 53 { // Escape pops Stage-2 Action Panel before closing palette
                    if !controller.exitCommandPaletteActionPanel() {
                        controller.setFocus(.none)
                    }
                    return
                }
                if event.keyCode == 124 && noMeaningfulMods {
                    // Enter Stage-2 Action Panel ONLY when caret is at end of query with no selection and item supports it;
                    // otherwise let Right Arrow move the cursor inside the query!
                    if !renderer.commandPalette.isInActionPanel,
                       !editor.hasSelection,
                       editor.caretUTF16 == editor.utf16Length,
                       let sel = renderer.commandPalette.selectedItem(),
                       renderer.commandPalette.supportsActionPanel(for: sel),
                       controller.enterCommandPaletteActionPanel() {
                        resetCaretBlinkTimer()
                        return
                    }
                }
                if event.keyCode == 123 && noMeaningfulMods {
                    // Exit Stage-2 Action Panel ONLY when caret is at start of sub-action query with no selection;
                    // otherwise let Left Arrow move the cursor inside the query!
                    if renderer.commandPalette.isInActionPanel,
                       !editor.hasSelection,
                       editor.caretUTF16 == 0,
                       controller.exitCommandPaletteActionPanel() {
                        resetCaretBlinkTimer()
                        return
                    }
                }
                if event.keyCode == 126 && noMeaningfulMods { // Up Arrow
                    renderer.commandPalette.moveSelection(delta: -1)
                    state.markDirty()
                    return
                }
                if event.keyCode == 125 && noMeaningfulMods { // Down Arrow
                    renderer.commandPalette.moveSelection(delta: 1)
                    state.markDirty()
                    return
                }
                if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                    if let item = renderer.commandPalette.selectedItem() {
                        updatePreviewIntent(forPaletteCommand: item.action)
                        controller.executePaletteCommand(item.action)
                    } else {
                        controller.setFocus(.none)
                    }
                    return
                }
            }
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        // 0C. Active Settings instant `⌘F` search bar typing
        if state.companionSlots.contains(.settings) && state.settingsSearchFocused {
            syncIMETarget(.secondary(.settingsSearch))
            let composing = state.settingsSearchEditor.hasMarkedText
            if !composing {
                if event.keyCode == 53 { // Escape clears query or exits search focus
                    if !state.settingsSearchQuery.isEmpty {
                        state.settingsSearchQuery = ""
                        state.settingsScrollSpring.snap(to: 0)
                        state.settingsScrollY = 0
                    } else {
                        state.settingsSearchFocused = false
                        state.clearKeyboardFocus()
                        if state.focusTarget == .settings {
                            controller.setFocus(.none)
                        }
                    }
                    state.markDirty()
                    return
                }
                if event.keyCode == 36 || event.keyCode == 76 { // Return finishes typing while keeping filtered rows visible
                    state.settingsSearchFocused = false
                    state.markDirty()
                    return
                }
            }
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        // 0C2. Settings scope without search focused: ↑/↓ navigates Settings categories cleanly, Esc closes Settings,
        //      and stray Return/printable keys stay inside Settings rather than falling through to background Composer!
        if KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette) == .settings {
            if event.keyCode == 53 {
                controller.handle(action: .closeSettings)
                return
            }
            if (event.keyCode == 125 || event.keyCode == 126) && noMeaningfulMods, let scene = renderer.lastScene {
                if controller.stepDirectionalKeyboardFocus(delta: event.keyCode == 125 ? 1 : -1, in: scene) {
                    return
                }
            }
            return
        }

        // 0D. Active AppWindow picker search filter typing
        if state.companionSlots.contains(.appWindow) && state.selectedAppWindowID == nil && state.appWindowFilterFocused {
            syncIMETarget(.secondary(.appWindowFilter))
            let composing = state.appWindowFilterEditor.hasMarkedText
            if !composing {
                if event.keyCode == 53 { // Escape clears query or exits filter focus
                    if !state.appWindowFilterQuery.isEmpty {
                        state.appWindowFilterQuery = ""
                        state.appWindowScrollY = 0
                    } else {
                        state.appWindowFilterFocused = false
                        state.clearKeyboardFocus()
                    }
                    state.markDirty()
                    return
                }
                if event.keyCode == 36 || event.keyCode == 76 { // Return finishes typing while keeping filtered rows visible
                    state.appWindowFilterFocused = false
                    state.markDirty()
                    return
                }
            }
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        // 1. Active `⌘F` Find-in-Thread search bar typing (full-document + visible match sync!)
        if renderer.selection.searchOpen && !state.composerFocused {
            syncIMETarget(.secondary(.findInThread))
            let composing = renderer.selection.searchEditor.hasMarkedText
            if !composing {
                if event.keyCode == 53 { // Escape closes search
                    handleEscapeAction()
                    return
                }
                if event.keyCode == 36 || event.keyCode == 76 { // Enter / Shift+Enter cycles matches
                    controller.stepFindMatch(delta: flags.contains(.shift) ? -1 : 1)
                    return
                }
            }
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        // 2. Native / Remote Tailscale Terminal PTY focused keyboard forwarding (including Tab, Escape, arrows, Ctrl+C/D/Z!)
        if state.terminalFocused && state.companionSlots.contains(.terminal) {
            if let data = LocalTerminalPTY.encodeKeyEvent(
                keyCode: event.keyCode,
                characters: event.characters,
                modifiers: event.modifierFlags
            ) {
                state.terminalScrollLines = 0
                if client.isTailnetHost {
                    remoteTerminal?.sendInput(data)
                } else {
                    terminalPTY.writeBytes(data)
                }
            }
            return
        }

        // 3. Chromium OSR `.web` slot focused keyboard forwarding
        if state.webSlotFocused && state.hasWebSlotOpen && osrBridge.isRunning {
            if event.keyCode == 53 {
                controller.setFocus(.none)
                handleEscapeAction()
                return
            }
            forwardKeyEventToOSR(event)
            return
        }

        // 3B. Live SwiftUI Preview / Simulator viewport focused keyboard forwarding
        if state.swiftuiSlotFocused && state.companionSlots.contains(.swiftui) && swiftuiBridge.buildPhase == .running,
           let expectedKey = state.expectedSwiftUIRunKey,
           swiftuiBridge.activeRunKey == expectedKey {
            if event.keyCode == 53 {
                controller.setFocus(.none)
                handleEscapeAction()
                return
            }
            swiftuiBridge.sendKeyDown(
                chars: event.characters ?? "",
                keyCode: event.keyCode,
                modifiers: UInt(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
            )
            return
        }

        // 3C. Adaptive Flow Surface keyboard velocity (`J`/`↓`, `K`/`↑`, `Space`, `H`, `Return`, `Esc`)
        // Active ONLY when `.flow` is open and neither composer nor command palette nor modal text field is focused.
        if state.companionSlots.contains(.flow)
            && state.focusTarget == .none
            && !flags.contains(.command)
            && !flags.contains(.control)
            && !flags.contains(.option) {
            let lowerChar = chars.lowercased()
            let flowCmd: FlowKeyCommand? = {
                if event.keyCode == 53 { return .escape }
                if event.keyCode == 125 || lowerChar == "j" { return .nextItem }
                if event.keyCode == 126 || lowerChar == "k" { return .prevItem }
                if event.keyCode == 49 { return .peekProof }
                if lowerChar == "h" { return .snooze }
                if event.keyCode == 36 || event.keyCode == 76 { return .openThread }
                return nil
            }()
            if let cmd = flowCmd, controller.handleFlowKeyCommand(cmd) {
                return
            }
        }

        // 3D. Changes / Diffs keyboard velocity (`]` next hunk, `[` prev hunk, `n` next unreviewed file)
        // Active ONLY when `.diffs` is open & focused and NO text editor, search input, or modal sheet is active.
        if state.companionSlots.contains(.diffs)
            && state.focusTarget == .diffs
            && !flags.contains(.command)
            && !flags.contains(.control)
            && !flags.contains(.option) {
            if event.keyCode == 53 {
                controller.setFocus(.none)
                return
            }
            let diffCmd: DiffsKeyCommand? = {
                if chars == "]" { return .nextHunk }
                if chars == "[" { return .prevHunk }
                if chars.lowercased() == "n" { return .nextUnreviewedFile }
                return nil
            }()
            if let cmd = diffCmd, controller.handleDiffsKeyCommand(cmd) {
                return
            }
        }

        // 4. Pure-Metal Composer active or printable typing auto-focuses composer via `NSTextInputClient`
        //    ONLY when in `.main` scope and NOT in Voice Mode (never behind modals, Settings, Orb Quick Menu, Voice Mode, or Document Review!)
        if !flags.contains(.command),
           !state.voiceModeActive,
           KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette) == .main {
            syncIMETarget(.composer)
            if !state.composerFocused {
                if event.keyCode == 53 {
                    handleEscapeAction()
                    return
                }
                guard !flags.contains(.control) else { return }
                controller.setFocus(.composer)
            }
            // Return / Enter submits unless Shift/Option held (newline) or IME composition is active
            if !state.composerEditor.hasMarkedText && (event.keyCode == 36 || event.keyCode == 76) {
                if flags.contains(.shift) || flags.contains(.option) {
                    state.composerEditor.apply(.insertNewline, layout: renderer.lastScene?.composerLayout, atlas: renderer.atlas)
                    resetCaretBlinkTimer()
                    state.markDirty()
                    return
                }
                submitComposer()
                return
            }
            if !state.composerEditor.hasMarkedText && event.keyCode == 53 {
                handleEscapeAction()
                return
            }
            // Route through macOS Text Input System (`NSTextInputClient`): full IME, dead keys, Swedish `åäö`, emoji picker, Emacs bindings!
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        if event.keyCode == 53 {
            handleEscapeAction()
            return
        }
    }

    // MARK: - Standard macOS Edit Menu Actions (Zero NSTextView!)

    @objc func copy(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            // SECURITY INVARIANT: Never copy pairing credentials/codes to the clipboard!
            guard fid != .pairHostCode else { return }
            let ed = secondaryEditorSnapshot(for: fid)
            let toCopy = ed.hasSelection ? ed.selectedText : ed.text
            if !toCopy.isEmpty {
                copyToClipboard(toCopy)
            }
            return
        }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if scope != .main {
            // Never copy background composer/thread content while a modal, Settings, popover, or review scope owns input!
            return
        }
        let toCopy: String
        if state.composerFocused && state.composerEditor.hasSelection {
            toCopy = state.composerEditor.selectedText
        } else if renderer.selection.hasSelection {
            toCopy = renderer.selection.selectedText()
        } else if state.terminalFocused {
            let snap = terminalPTY.snapshot()
            let startR = max(0, snap.lines.count - snap.rows)
            toCopy = terminalPTY.plainText(startRow: startR, endRow: max(startR, snap.lines.count - 1))
        } else {
            toCopy = state.composerText.isEmpty ? (state.entries.last?.text ?? "") : state.composerText
        }
        if !toCopy.isEmpty {
            copyToClipboard(toCopy)
        }
    }

    @objc func cut(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            // SECURITY INVARIANT: Never cut pairing credentials/codes to the clipboard!
            guard fid != .pairHostCode else { return }
            if fid == .pairHostURL {
                if let cut = state.pairHostSheet.cutHostURLSelectedText(), !cut.isEmpty {
                    copyToClipboard(cut)
                }
                resetCaretBlinkTimer()
                state.markDirty()
                return
            }
            var cutOut: String? = nil
            mutateSecondaryEditor(for: fid) { ed in
                cutOut = ed.cutSelectedText()
            }
            if let cut = cutOut, !cut.isEmpty {
                copyToClipboard(cut)
            }
            return
        }
        let cutScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard cutScope == .main, state.composerFocused else { return }
        if let cut = state.composerEditor.cutSelectedText(), !cut.isEmpty {
            copyToClipboard(cut)
            resetCaretBlinkTimer()
            state.markDirty()
        }
    }

    @objc func paste(_ sender: Any?) {
        let pasteStr = pasteboardForEditing.string(forType: .string) ?? ""
        if let fid = activeFocusedSecondaryFieldID() {
            guard !pasteStr.isEmpty else { return }
            switch fid {
            case .pairHostURL:
                state.pairHostSheet.insertHostURLText(pasteStr, replacementRangeUTF16: nil)
                resetCaretBlinkTimer()
                state.markDirty()
            case .pairHostCode:
                state.pairHostSheet.handleInput(pasteStr)
                resetCaretBlinkTimer()
                state.markDirty()
            case .documentReviewNote, .newSessionPrompt:
                mutateSecondaryEditor(for: fid) { $0.paste(pasteStr) }
            default:
                let maxLen = secondaryMaxLength(for: fid)
                mutateSecondaryEditor(for: fid) { $0.insertSingleLineText(pasteStr, maxLength: maxLen) }
            }
            return
        }
        // SECURITY INVARIANT (P0): NEVER fall through to Composer paste when a blocking modal, popover, or
        // document-review form owns input (even if a modal button like Cancel currently holds keyboard focus!).
        let activeScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if hasBlockingModalOpen || state.showOrbQuickMenu || activeScope == .documentReview || activeScope == .settings {
            return
        }
        if state.terminalFocused {
            if !pasteStr.isEmpty {
                if client.isTailnetHost {
                    if let data = pasteStr.data(using: .utf8) {
                        remoteTerminal?.sendInput(data)
                    }
                } else {
                    terminalPTY.write(pasteStr)
                }
                state.terminalScrollLines = 0
            }
            return
        }
        if state.webSlotFocused && osrBridge.isRunning {
            if !pasteStr.isEmpty {
                osrBridge.sendPaste(pasteStr)
            }
            return
        }
        if tryPasteAttachmentsFromGeneralPasteboard() {
            return
        }
        if !pasteStr.isEmpty {
            controller.setFocus(.composer)
            state.composerEditor.paste(pasteStr)
            resetCaretBlinkTimer()
            state.markDirty()
        }
    }

    @objc override func selectAll(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            if fid == .pairHostCode || fid == .pairHostURL {
                state.pairHostSheet.applyCommand(.selectAll)
                resetCaretBlinkTimer()
                state.markDirty()
            } else {
                mutateSecondaryEditor(for: fid) { $0.apply(.selectAll) }
            }
            return
        }
        let selectAllScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if selectAllScope != .main {
            return
        }
        if state.composerFocused {
            state.composerEditor.apply(.selectAll, layout: renderer.lastScene?.composerLayout, atlas: renderer.atlas)
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }
        if !state.terminalFocused && !renderer.selection.searchOpen {
            let isChatVisible = state.isChatVisible
            let surface = renderer.selection.activeSurface ?? (isChatVisible ? "chat" : "diff")
            renderer.selection.selectAll(
                inSurface: surface,
                activeSessionId: state.activeSessionId,
                isChatVisible: isChatVisible
            )
            state.markDirty()
        }
    }

    @objc func undo(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            if fid == .pairHostCode || fid == .pairHostURL {
                state.pairHostSheet.applyCommand(.undo)
                resetCaretBlinkTimer()
                state.markDirty()
            } else {
                mutateSecondaryEditor(for: fid) { $0.apply(.undo) }
            }
            return
        }
        let undoScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard undoScope == .main, state.composerFocused else { return }
        state.composerEditor.apply(.undo, layout: renderer.lastScene?.composerLayout, atlas: renderer.atlas)
        resetCaretBlinkTimer()
        state.markDirty()
    }

    @objc func redo(_ sender: Any?) {
        if let fid = activeFocusedSecondaryFieldID() {
            if fid == .pairHostCode || fid == .pairHostURL {
                state.pairHostSheet.applyCommand(.redo)
                resetCaretBlinkTimer()
                state.markDirty()
            } else {
                mutateSecondaryEditor(for: fid) { $0.apply(.redo) }
            }
            return
        }
        let redoScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard redoScope == .main, state.composerFocused else { return }
        state.composerEditor.apply(.redo, layout: renderer.lastScene?.composerLayout, atlas: renderer.atlas)
        resetCaretBlinkTimer()
        state.markDirty()
    }

    // MARK: - NSTextInputClient (Native macOS IME, Dead Keys, Accents, Emoji Picker & Dictation Across All Pure-Metal Inputs)

    private func activeIMETarget() -> ActiveIMETarget {
        if let fid = activeFocusedSecondaryFieldID() {
            return .secondary(fid)
        }
        if case .control = state.keyboardFocusTarget {
            return .none
        }
        let activeScope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        if activeScope != .main || hasBlockingModalOpen || state.showOrbQuickMenu {
            return .none
        }
        return .composer
    }

    private func syncIMETarget(_ target: ActiveIMETarget) {
        if lastIMETarget != target {
            if let prev = lastIMETarget {
                switch prev {
                case .none:
                    break
                case .composer:
                    if state.composerEditor.hasMarkedText {
                        state.composerEditor.unmarkText()
                        inputContext?.discardMarkedText()
                    }
                case .secondary(let prevId) where prevId != .pairHostCode:
                    if secondaryEditorSnapshot(for: prevId).hasMarkedText {
                        mutateSecondaryEditor(for: prevId) { $0.unmarkText() }
                        inputContext?.discardMarkedText()
                    }
                case .secondary:
                    break
                }
            }
            lastIMETarget = target
        }
    }

    /// Returns a guaranteed up-to-date `TextEditorLayout` for the main composer, validating BOTH exact
    /// source text and layout width so equal-length replacements never return stale geometry.
    func resolvedComposerLayout() -> TextEditorLayout {
        let maxW = Float(max(32, renderer.lastScene?.composerRectPt.width ?? 320))
        if let layout = renderer.lastScene?.composerLayout,
           layout.sourceText == state.composerEditor.text,
           abs(layout.maxWidthPt - maxW) < 0.5 {
            return layout
        }
        return TextEditorLayout.compute(
            text: state.composerEditor.text,
            atlas: renderer.atlas,
            role: .regular,
            fontSizePt: 13.5,
            lineHeightPt: 18.5,
            maxWidthPt: maxW
        )
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        let plain: String
        if let s = string as? String {
            plain = s
        } else if let attr = string as? NSAttributedString {
            plain = attr.string
        } else {
            return
        }
        let target = activeIMETarget()
        syncIMETarget(target)
        let rr: NSRange? = (replacementRange.location == NSNotFound) ? nil : replacementRange

        switch target {
        case .none:
            return
        case .composer:
            guard !plain.isEmpty || state.composerEditor.hasMarkedText || (rr.map { $0.length > 0 } ?? false) else { return }
            if !state.composerFocused {
                controller.setFocus(.composer)
            }
            state.composerEditor.insertText(plain, replacementRangeUTF16: rr)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(.pairHostCode):
            // Secure credential field: accept committed input atomically via PairHostSheetState only.
            guard !plain.isEmpty, !state.pairHostSheet.isSubmitting else { return }
            state.pairHostSheet.handleInput(plain)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(.pairHostURL):
            guard !state.pairHostSheet.isSubmitting else { return }
            guard !plain.isEmpty || state.pairHostSheet.hostURLEditor.hasMarkedText || (rr.map { $0.length > 0 } ?? false) else { return }
            state.pairHostSheet.insertHostURLText(plain, replacementRangeUTF16: rr)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(let fid):
            let snap = secondaryEditorSnapshot(for: fid)
            guard !plain.isEmpty || snap.hasMarkedText || (rr.map { $0.length > 0 } ?? false) else { return }
            if isSecondaryFieldMultiline(fid) {
                mutateSecondaryEditor(for: fid) {
                    $0.insertText(plain, replacementRangeUTF16: rr)
                }
            } else {
                let maxLen = secondaryMaxLength(for: fid)
                mutateSecondaryEditor(for: fid) {
                    $0.insertSingleLineText(plain, replacementRangeUTF16: rr, maxLength: maxLen)
                }
            }
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let plain: String
        if let s = string as? String {
            plain = s
        } else if let attr = string as? NSAttributedString {
            plain = attr.string
        } else {
            plain = ""
        }
        let target = activeIMETarget()
        syncIMETarget(target)
        let rr: NSRange? = (replacementRange.location == NSNotFound) ? nil : replacementRange

        switch target {
        case .none:
            return
        case .composer:
            if !state.composerFocused {
                controller.setFocus(.composer)
            }
            state.composerEditor.setMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(.pairHostCode):
            // SECURITY INVARIANT: Never write IME preedit/marked text into secure pairing credentials!
            break

        case .secondary(.pairHostURL):
            // SECURITY INVARIANT: Route Host URL preedit through credential extractor so `#pair-code=` / `#pair=` never sit in plaintext preedit!
            state.pairHostSheet.setHostURLMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr)
            resetCaretBlinkTimer()
            state.markDirty()

        case .secondary(let fid):
            if isSecondaryFieldMultiline(fid) {
                mutateSecondaryEditor(for: fid) {
                    $0.setMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr)
                }
            } else {
                let maxLen = secondaryMaxLength(for: fid)
                mutateSecondaryEditor(for: fid) {
                    $0.setSingleLineMarkedText(plain, selectedRangeUTF16: selectedRange, replacementRangeUTF16: rr, maxLength: maxLen)
                }
            }
        }
    }

    func unmarkText() {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            return
        case .composer:
            state.composerEditor.unmarkText()
            resetCaretBlinkTimer()
            state.markDirty()
        case .secondary(.pairHostCode):
            break
        case .secondary(let fid):
            mutateSecondaryEditor(for: fid) { $0.unmarkText() }
        }
    }

    func selectedRange() -> NSRange {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            return NSRange(location: NSNotFound, length: 0)
        case .composer:
            return state.composerEditor.selectedNSRange
        case .secondary(.pairHostCode):
            return NSRange(location: 0, length: 0)
        case .secondary(let fid):
            return secondaryEditorSnapshot(for: fid).selectedNSRange
        }
    }

    func markedRange() -> NSRange {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            return NSRange(location: NSNotFound, length: 0)
        case .composer:
            return state.composerEditor.markedNSRange
        case .secondary(.pairHostCode):
            return NSRange(location: NSNotFound, length: 0)
        case .secondary(let fid):
            return secondaryEditorSnapshot(for: fid).markedNSRange
        }
    }

    func hasMarkedText() -> Bool {
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            return false
        case .composer:
            return state.composerEditor.hasMarkedText
        case .secondary(.pairHostCode):
            return false
        case .secondary(let fid):
            return secondaryEditorSnapshot(for: fid).hasMarkedText
        }
    }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard range.location != NSNotFound else { return nil }
        let target = activeIMETarget()
        syncIMETarget(target)
        switch target {
        case .none:
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        case .composer:
            guard let clampedRange = TextEditorState.clampedUTF16Range(range, utf16Length: state.composerEditor.utf16Length) else {
                return nil
            }
            let clamped = NSRange(location: clampedRange.lowerBound, length: clampedRange.count)
            actualRange?.pointee = clamped
            guard let sub = state.composerEditor.substring(forUTF16Range: clamped) else { return nil }
            return NSAttributedString(string: sub)
        case .secondary(.pairHostCode):
            // SECURITY INVARIANT: Never expose pairing tokens/keys to surrounding-text queries.
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return nil
        case .secondary(let fid):
            let ed = secondaryEditorSnapshot(for: fid)
            guard let clampedRange = TextEditorState.clampedUTF16Range(range, utf16Length: ed.utf16Length) else {
                return nil
            }
            let clamped = NSRange(location: clampedRange.lowerBound, length: clampedRange.count)
            actualRange?.pointee = clamped
            guard let sub = ed.substring(forUTF16Range: clamped) else { return nil }
            return NSAttributedString(string: sub)
        }
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] {
        []
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let win = window, let scene = renderer.lastScene else {
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return .zero
        }
        let target = activeIMETarget()
        syncIMETarget(target)

        switch target {
        case .none:
            actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
            return .zero
        case .composer:
            guard !scene.composerRectPt.isEmpty else {
                actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
                return .zero
            }
            let layout = resolvedComposerLayout()
            let res = layout.firstLineRectAndRangePt(
                forUTF16Range: range,
                in: scene.composerRectPt,
                scrollY: state.composerEditor.scrollY,
                totalUTF16Length: state.composerEditor.utf16Length,
                atlas: renderer.atlas,
                preferPreviousLineAtBoundary: state.composerEditor.caretTrailingEdgeAffinity
            )
            actualRange?.pointee = res.actualRange
            let inWindow = convert(res.rectPt, to: nil)
            return win.convertToScreen(inWindow)

        case .secondary(.pairHostCode):
            // Anchor geometrically without ever passing plaintext credentials to CoreTextAtlas.
            guard let field = scene.secondaryTextField(.pairHostCode), !field.frameRectPt.isEmpty else {
                actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
                return .zero
            }
            actualRange?.pointee = NSRange(location: 0, length: 0)
            let rectPt = field.caretRectPt.isEmpty ? field.frameRectPt : field.caretRectPt
            let inWindow = convert(rectPt, to: nil)
            return win.convertToScreen(inWindow)

        case .secondary(let fid):
            guard let field = scene.secondaryTextField(fid), !field.textRectPt.isEmpty else {
                actualRange?.pointee = NSRange(location: NSNotFound, length: 0)
                return .zero
            }
            let ed = secondaryEditorSnapshot(for: fid)
            if field.isMultiline {
                let layout = TextEditorLayout.compute(
                    text: ed.text,
                    atlas: renderer.atlas,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    lineHeightPt: field.lineHeightPt,
                    maxWidthPt: Float(max(32, field.textRectPt.width))
                )
                let res = layout.firstLineRectAndRangePt(
                    forUTF16Range: range,
                    in: field.textRectPt,
                    scrollY: field.scrollY,
                    totalUTF16Length: ed.utf16Length,
                    atlas: renderer.atlas,
                    preferPreviousLineAtBoundary: ed.caretTrailingEdgeAffinity
                )
                actualRange?.pointee = res.actualRange
                let inWindow = convert(res.rectPt, to: nil)
                return win.convertToScreen(inWindow)
            } else {
                let scrollX = ed.singleLineClampedScrollX(
                    viewportWidthPt: Float(field.textRectPt.width),
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    atlas: renderer.atlas
                )
                let res = TextEditorState.singleLineFirstRectPt(
                    text: ed.text,
                    forUTF16Range: range,
                    in: field.textRectPt,
                    scrollX: scrollX,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    atlas: renderer.atlas
                )
                actualRange?.pointee = res.actualRange
                let inWindow = convert(res.rectPt, to: nil)
                return win.convertToScreen(inWindow)
            }
        }
    }

    func characterIndex(for point: NSPoint) -> Int {
        guard let win = window, let scene = renderer.lastScene else { return NSNotFound }
        let inWindow = win.convertPoint(fromScreen: point)
        let inView = convert(inWindow, from: nil)
        let target = activeIMETarget()
        syncIMETarget(target)

        switch target {
        case .none:
            return NSNotFound
        case .composer:
            guard !scene.composerRectPt.isEmpty, scene.composerRectPt.insetBy(dx: -4, dy: -4).contains(inView) else {
                return NSNotFound
            }
            let layout = resolvedComposerLayout()
            return layout.utf16Offset(
                at: inView,
                in: scene.composerRectPt,
                scrollY: state.composerEditor.scrollY,
                atlas: renderer.atlas
            )
        case .secondary(.pairHostCode):
            return NSNotFound
        case .secondary(let fid):
            guard let field = scene.secondaryTextField(fid),
                  field.frameRectPt.insetBy(dx: -6, dy: -6).contains(inView) else {
                return NSNotFound
            }
            let ed = secondaryEditorSnapshot(for: fid)
            if field.isMultiline {
                let layout = TextEditorLayout.compute(
                    text: ed.text,
                    atlas: renderer.atlas,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    lineHeightPt: field.lineHeightPt,
                    maxWidthPt: Float(max(32, field.textRectPt.width))
                )
                return layout.utf16Offset(at: inView, in: field.textRectPt, scrollY: field.scrollY, atlas: renderer.atlas)
            } else {
                let localX = (inView.x - field.textRectPt.minX) + CGFloat(field.scrollX)
                return renderer.atlas.characterIndex(in: ed.text, atXPt: localX, role: field.role, sizePt: field.fontSizePt)
            }
        }
    }

    override func doCommand(by selector: Selector) {
        let target = activeIMETarget()
        syncIMETarget(target)

        let cmd: TextEditorCommand?
        switch selector {
        case #selector(NSResponder.moveLeft(_:)): cmd = .moveLeft
        case #selector(NSResponder.moveRight(_:)): cmd = .moveRight
        case #selector(NSResponder.moveUp(_:)): cmd = .moveUp
        case #selector(NSResponder.moveDown(_:)): cmd = .moveDown
        case #selector(NSResponder.moveLeftAndModifySelection(_:)): cmd = .moveLeftAndModifySelection
        case #selector(NSResponder.moveRightAndModifySelection(_:)): cmd = .moveRightAndModifySelection
        case #selector(NSResponder.moveUpAndModifySelection(_:)): cmd = .moveUpAndModifySelection
        case #selector(NSResponder.moveDownAndModifySelection(_:)): cmd = .moveDownAndModifySelection
        case #selector(NSResponder.moveWordLeft(_:)), #selector(NSResponder.moveWordBackward(_:)): cmd = .moveWordLeft
        case #selector(NSResponder.moveWordRight(_:)), #selector(NSResponder.moveWordForward(_:)): cmd = .moveWordRight
        case #selector(NSResponder.moveWordLeftAndModifySelection(_:)), #selector(NSResponder.moveWordBackwardAndModifySelection(_:)): cmd = .moveWordLeftAndModifySelection
        case #selector(NSResponder.moveWordRightAndModifySelection(_:)), #selector(NSResponder.moveWordForwardAndModifySelection(_:)): cmd = .moveWordRightAndModifySelection
        case #selector(NSResponder.moveToBeginningOfLine(_:)), #selector(NSResponder.moveToLeftEndOfLine(_:)): cmd = .moveToBeginningOfLine
        case #selector(NSResponder.moveToEndOfLine(_:)), #selector(NSResponder.moveToRightEndOfLine(_:)): cmd = .moveToEndOfLine
        case #selector(NSResponder.moveToBeginningOfLineAndModifySelection(_:)), #selector(NSResponder.moveToLeftEndOfLineAndModifySelection(_:)): cmd = .moveToBeginningOfLineAndModifySelection
        case #selector(NSResponder.moveToEndOfLineAndModifySelection(_:)), #selector(NSResponder.moveToRightEndOfLineAndModifySelection(_:)): cmd = .moveToEndOfLineAndModifySelection
        case #selector(NSResponder.moveToBeginningOfParagraph(_:)): cmd = .moveToBeginningOfParagraph
        case #selector(NSResponder.moveToEndOfParagraph(_:)): cmd = .moveToEndOfParagraph
        case #selector(NSResponder.moveToBeginningOfParagraphAndModifySelection(_:)): cmd = .moveToBeginningOfParagraphAndModifySelection
        case #selector(NSResponder.moveToEndOfParagraphAndModifySelection(_:)): cmd = .moveToEndOfParagraphAndModifySelection
        case #selector(NSResponder.moveToBeginningOfDocument(_:)): cmd = .moveToBeginningOfDocument
        case #selector(NSResponder.moveToEndOfDocument(_:)): cmd = .moveToEndOfDocument
        case #selector(NSResponder.moveToBeginningOfDocumentAndModifySelection(_:)): cmd = .moveToBeginningOfDocumentAndModifySelection
        case #selector(NSResponder.moveToEndOfDocumentAndModifySelection(_:)): cmd = .moveToEndOfDocumentAndModifySelection
        case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteBackwardByDecomposingPreviousCharacter(_:)): cmd = .deleteBackward
        case #selector(NSResponder.deleteForward(_:)): cmd = .deleteForward
        case #selector(NSResponder.deleteWordBackward(_:)): cmd = .deleteWordBackward
        case #selector(NSResponder.deleteWordForward(_:)): cmd = .deleteWordForward
        case #selector(NSResponder.deleteToBeginningOfLine(_:)), #selector(NSResponder.deleteToBeginningOfParagraph(_:)): cmd = .deleteToBeginningOfLine
        case #selector(NSResponder.deleteToEndOfLine(_:)), #selector(NSResponder.deleteToEndOfParagraph(_:)): cmd = .deleteToEndOfLine
        case #selector(NSResponder.selectAll(_:)): cmd = .selectAll
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)): cmd = .insertNewline
        case #selector(NSResponder.cancelOperation(_:)):
            if case .composer = target {
                handleEscapeAction()
            } else if case .secondary(let fid) = target, fid != .pairHostCode {
                mutateSecondaryEditor(for: fid) { $0.unmarkText() }
            }
            return
        default:
            cmd = nil
        }

        guard let cmd else { return }

        switch target {
        case .none:
            return
        case .composer:
            let layout = resolvedComposerLayout()
            state.composerEditor.apply(cmd, layout: layout, atlas: renderer.atlas)
            resetCaretBlinkTimer()
            state.markDirty()
        case .secondary(.pairHostCode), .secondary(.pairHostURL):
            state.pairHostSheet.applyCommand(cmd)
            resetCaretBlinkTimer()
            state.markDirty()
        case .secondary(let fid):
            if isSecondaryFieldMultiline(fid), let field = renderer.lastScene?.secondaryTextField(fid) {
                let snap = secondaryEditorSnapshot(for: fid)
                let layout = TextEditorLayout.compute(
                    text: snap.text,
                    atlas: renderer.atlas,
                    role: field.role,
                    fontSizePt: field.fontSizePt,
                    lineHeightPt: field.lineHeightPt,
                    maxWidthPt: Float(max(32, field.textRectPt.width))
                )
                mutateSecondaryEditor(for: fid) { $0.apply(cmd, layout: layout, atlas: renderer.atlas) }
            } else if isSecondaryFieldMultiline(fid) {
                mutateSecondaryEditor(for: fid) { $0.apply(cmd) }
            } else {
                mutateSecondaryEditor(for: fid) { $0.applySingleLine(cmd) }
            }
        }
    }

    private func forwardKeyEventToOSR(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: [String] = []
        if flags.contains(.shift) { mods.append("shift") }
        if flags.contains(.control) { mods.append("control") }
        if flags.contains(.option) { mods.append("alt") }
        if flags.contains(.command) { mods.append("meta") }

        let keyCodeStr: String
        switch event.keyCode {
        case 36, 76: keyCodeStr = "Return"
        case 48: keyCodeStr = "Tab"
        case 51: keyCodeStr = "Backspace"
        case 117: keyCodeStr = "Delete"
        case 123: keyCodeStr = "Left"
        case 124: keyCodeStr = "Right"
        case 125: keyCodeStr = "Down"
        case 126: keyCodeStr = "Up"
        case 115: keyCodeStr = "Home"
        case 119: keyCodeStr = "End"
        case 116: keyCodeStr = "PageUp"
        case 121: keyCodeStr = "PageDown"
        default:
            keyCodeStr = event.characters ?? ""
        }
        guard !keyCodeStr.isEmpty else { return }

        osrBridge.sendKeyEvent(type: "keyDown", keyCode: keyCodeStr, modifiers: mods)
        if let chars = event.characters, !chars.isEmpty,
           chars.unicodeScalars.allSatisfy({ $0.value >= 0x20 && ($0.value < 0xF700 || $0.value > 0xF8FF) }),
           !flags.contains(.control) && !flags.contains(.command) {
            osrBridge.sendKeyEvent(type: "char", keyCode: chars, modifiers: mods)
        }
        osrBridge.sendKeyEvent(type: "keyUp", keyCode: keyCodeStr, modifiers: mods)
    }

    // MARK: - Thin Lazy `NSAccessibility` Bridge (VoiceOver, Raycast, TextExpander, Homerow, Dictation)

    override func resignFirstResponder() -> Bool {
        if let fid = activeFocusedSecondaryFieldID(), fid != .pairHostCode,
           secondaryEditorSnapshot(for: fid).hasMarkedText {
            mutateSecondaryEditor(for: fid) { $0.unmarkText() }
            inputContext?.discardMarkedText()
        }
        if state.composerEditor.hasMarkedText {
            state.composerEditor.unmarkText()
            inputContext?.discardMarkedText()
        }
        secondaryFieldSelectionDragging = nil
        if textSelectionDragging {
            renderer.selection.endSelection()
            textSelectionDragging = false
            textSelectionDidMove = false
        }
        pendingInlineClickAction = nil
        return super.resignFirstResponder()
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .group
    }

    override func accessibilityLabel() -> String? {
        "Superspace Workspace"
    }

    override func accessibilityChildren() -> [Any]? {
        accessibilityBridge.children()
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        accessibilityBridge.hitTest(point)
    }

    override var accessibilityFocusedUIElement: Any? {
        accessibilityBridge.focusedUIElement()
    }
}

/// Frameless macOS `NSWindow` with native `hiddenInset` traffic lights and zero HTML/Electron chrome.
final class FramelessSuperspaceWindow: NSWindow {
    init(contentRect: NSRect, startInOSPlane: Bool = false) {
        let initialMask: NSWindow.StyleMask = startInOSPlane
            ? [.borderless]
            : [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let initialRect: NSRect = {
            if startInOSPlane, let screen = NSScreen.main ?? NSScreen.screens.first {
                return screen.frame
            }
            return contentRect
        }()
        super.init(
            contentRect: initialRect,
            styleMask: initialMask,
            backing: .buffered,
            defer: false
        )
        title = "Superspace"
        acceptsMouseMovedEvents = true
        minSize = NSSize(width: 860, height: 540)
        tabbingMode = .disallowed
        isReleasedWhenClosed = false
        if startInOSPlane {
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            isMovable = false
            isMovableByWindowBackground = false
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        } else {
            titleVisibility = .hidden
            titlebarAppearsTransparent = true
            isOpaque = true
            backgroundColor = NSColor(calibratedRed: 0.031, green: 0.032, blue: 0.036, alpha: 1.0)
            center()
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Live macOS Mach Memory Introspection

struct MemoryStatsMB {
    let rssMB: Double
    let physFootprintMB: Double
}

func currentProcessMemoryMB() -> MemoryStatsMB {
    var vmInfo = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride)
    let kerr = withUnsafeMutablePointer(to: &vmInfo) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    if kerr == KERN_SUCCESS {
        let rss = Double(vmInfo.resident_size) / (1024.0 * 1024.0)
        let phys = Double(vmInfo.phys_footprint) / (1024.0 * 1024.0)
        return MemoryStatsMB(rssMB: rss, physFootprintMB: phys)
    }
    return MemoryStatsMB(rssMB: 0, physFootprintMB: 0)
}
