import AppKit
import AVFoundation
import LocalAuthentication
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
    let appUpdater = NativeAppUpdater()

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
    var secondaryFieldSelectionDragging: SecondaryTextFieldID? = nil
    lazy var accessibilityBridge = WorkspaceAccessibilityBridge(hostView: self)
    private var lastAXComposerFocused: Bool = false
    private let gpuErrorRecoveryTracker = LiveGPUErrorRecoveryTracker()
    private var lastAXComposerText: String = ""
    private var lastAXComposerSelection: NSRange = NSRange(location: 0, length: 0)
    private var lastAXSecondaryFieldId: SecondaryTextFieldID? = nil
    private var lastAXSecondaryText: String = ""
    private var lastAXSecondarySelection: NSRange = NSRange(location: 0, length: 0)
    private var lastIMEAnchorRectPt: CGRect = .zero
    private var activeResizeDivider: String? = nil
    private var isWindowLiveResizing: Bool = false
    private var hasActivated: Bool = false
    private var needsSynchronousResizeDraw: Bool = false
    private var syncPresentRestoreGen: UInt64 = 0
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
    private var windowDidResignKeyObserver: NSObjectProtocol?
    private var accessibilityDisplayOptionsObserver: NSObjectProtocol?
    private var windowWillMiniaturizeObserver: NSObjectProtocol?
    private var windowDidDeminiaturizeObserver: NSObjectProtocol?
    private var caretBlinkTimer: Timer?
    private var caretBlinkStartTime: CFTimeInterval = CACurrentMediaTime()
    private let caretBlinkSettleSeconds: CFTimeInterval = 10.6
    private var appNapActivityToken: NSObjectProtocol?
    private var idleReclaimWorkItem: DispatchWorkItem?
    private var pendingDrawableDrainSkip: Bool = false
    private var isRenderingFrame: Bool = false
    private var needsImmediateColdWakeSubmit: Bool = false
    private var menuBarHideTimer: Timer?
    private var menuBarClockTimer: Timer?
    private var isWindowOccluded: Bool = false
    var remoteTerminal: RemoteTerminalClient?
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
    private let sessionAutoTitler = SessionAutoTitler()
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
    private var legacyVoiceCaptureWasVoiceMode: Bool = false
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
    private let desktopInterruptGuard = DesktopInterruptGuard()
    private let desktopFastCU = DesktopFastCUClient()
    private let desktopPilotVoice = DesktopPilotVoiceEngine()
    private var desktopPilotCommitTask: Task<Void, Never>? = nil
    private var desktopPilotSessionGen: UInt64 = 0
    private let desktopLocalMotorContextGate = DesktopLocalMotorContextGate()
    private var desktopLocalMotorGen: UInt64 = 0
    private let desktopCalloutOverlay = DesktopCalloutOverlayWindow()
    private let desktopAriCursor = DesktopAriCursorWindow()
    private let desktopInkOverlay = DesktopInkOverlayWindow()
    private let desktopInkObserver = DesktopObserver()
    private let desktopClockLogger = DesktopClockLogger()
    private let desktopSelfImmunityLock = NSLock()
    private var cachedDesktopSelfImmunitySnapshot = DesktopSelfImmunitySnapshot(
        ownPid: ProcessInfo.processInfo.processIdentifier,
        ambientInteractiveRectsPt: [],
        approvalCardRectsPt: [],
        visibleStandardWindowFramePt: nil
    )
    private var desktopBridgeClient: DesktopBridgeClient?
    private var permissionCoachWindow: PermissionCoachWindow?
    private var desktopGrantSyncTimer: Timer?
    private var desktopGrantSyncGeneration: UInt64 = 0
    private var desktopGrantEmergencyEpoch: UInt64 = 0
    private var desktopInkCaptureGeneration: UInt64 = 0
    private var lastSyncedDesktopGrantSessionId: String? = nil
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
    private var isMovingOverlayAcrossDisplays: Bool = false
    private var ambientMagneticSnapTracker = AmbientMagneticSnapTracker()
    private var trackpadSwipeBackRecognizer = TrackpadSwipeBackRecognizer()
    private var scrollAxisLock = ScrollAxisLockTracker()
    private var forceTouchLatch = ForceTouchStageLatch()
    private var forceTouchTargetWorkId: String? = nil
    private var forceTouchPressedWorkRowHadDetailBefore: Bool = false

    var hasBlockingModalOpen: Bool {
        renderer.commandPalette.isOpen
            || state.newSessionSheet.isOpen
            || state.pairHostSheet.isOpen
            || state.goalLauncherSheet.isOpen
            || state.voiceModeActive
    }

    private func isAmbientExplicitActionButton(hit: HitRegion?, capsuleRect capRect: CGRect) -> Bool {
        guard let hit else { return false }
        switch hit.action {
        case .sendPrompt, .toggleVoice, .enterVoiceMode, .exitVoiceMode, .voiceModeToggleMute,
             .toggleDesktopPilotMode, .exitDesktopPilotMode,
             .openMicrophoneSettings, .dismissAmbientDialogue, .toggleDeckFan, .toggleSkyCards,
             .removePendingAttachment, .toggleSlot, .stageClipboardContext, .snapFrontmostExternalApp:
            return true
        case .toggleSpaceSummon:
            let midPt = CGPoint(x: hit.rectPt.midX, y: hit.rectPt.midY)
            if !capRect.contains(midPt) {
                return true
            }
            return state.ambientPillSpring.position >= 0.45 && hit.rectPt.midX > capRect.minX + 64
        default:
            return false
        }
    }

    private var isCollapsedAmbientSky: Bool {
        state.presentationMode == .osPlane && state.spaceSummonSpring.position < 0.15
    }

    enum ActiveIMETarget: Equatable {
        case none
        case secondary(SecondaryTextFieldID)
        case composer
    }
    var lastIMETarget: ActiveIMETarget? = nil
    /// Injectable pasteboard (`.general` in production; isolated private pasteboard in `--verify-ax`).
    var pasteboardForEditing: NSPasteboard = .general

    // Harness & lifecycle flags
    var inHarnessMode: Bool = false {
        didSet {
            attentionNotifier.suppressNotifications = inHarnessMode
            if inHarnessMode {
                desktopBridgeClient?.stop()
                desktopInterruptGuard.stop()
                desktopCalloutOverlay.setSuppressPresentation(true)
                desktopAriCursor.setSuppressPresentation(true)
                desktopInkOverlay.setSuppressPresentation(true)
                permissionCoachWindow?.close()
                permissionCoachWindow = nil
                teardownHoldToTalkMonitors()
                realtimeVoice.stopStandbyWake()
                clientHeartbeatTimer?.invalidate()
                clientHeartbeatTimer = nil
                appUpdater.syncAutoCheckSchedule(enabled: false, inHarnessMode: true)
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
        guard let queue = MetalRenderer.preferredCommandQueue(for: device) else {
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
        // Keep 2 drawables at rest (saves an extra full-res Retina IOSurface: ~15–45 MB),
        // dynamically latching to 3 during live resize so `presentsWithTransaction = true` never stalls `nextDrawable()`.
        metalLayer.maximumDrawableCount = 2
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

        // Enable Stage 2 Force Touch deep-click events (`pressureChange(with:)`) for Work row Proof Peek
        pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryDeepClick)

        registerForDraggedTypes(AttachmentDropHelper.supportedDragTypes)

        // Wire macOS Dock badge & privacy-safe local approval notifications
        attentionNotifier.suppressNotifications = inHarnessMode
        state.appVersionString = appUpdater.currentVersionString
        state.appBuildNumber = appUpdater.currentBuildNumber
        appUpdater.onStatusChanged = { [weak self] newStatus in
            guard let self else { return }
            guard self.state.updateStatus != newStatus else { return }
            self.state.updateStatus = newStatus
            self.state.markDirty()
        }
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
            if self.state.activeSessionId != self.lastSyncedDesktopGrantSessionId {
                self.lastSyncedDesktopGrantSessionId = self.state.activeSessionId
                self.syncDesktopGrantStatus()
            }
        }

        // Frame presentation & GPU telemetry are recorded lock-free in `renderer.timingRing`
        // and drained on the main thread during `renderSingleFrame` (zero per-frame DispatchQueue.main.async wakeups).
        renderer.atlas.symbolRasterizer = { name, pointSize, role, scale in
            let weight: NSFont.Weight = {
                switch role {
                case .regular, .italic, .mono: return .regular
                case .medium, .monoMedium: return .medium
                case .semibold: return .semibold
                case .bold: return .bold
                }
            }()
            let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
                return nil
            }
            let sz = img.size
            let pxW = max(1, Int((sz.width * scale).rounded(.up)))
            let pxH = max(1, Int((sz.height * scale).rounded(.up)))
            let rect = CGRect(x: 0, y: 0, width: CGFloat(pxW) / scale, height: CGFloat(pxH) / scale)
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: pxW * 4,
                bitsPerPixel: 32
            )
            guard let rep else { return nil }
            rep.size = rect.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            NSGraphicsContext.restoreGraphicsState()
            return rep.cgImage
        }

        // Wire submission-aware live GPU completion & error recovery so a failed command buffer
        // never leaves invisible interactive hit-testing or accessibility geometry active at 0 Hz,
        // never rolls back into a mismatched session/modal, and halts automatic retries on exhaustion.
        renderer.onLiveSubmissionCompleted = { [weak self] submissionID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let completion = self.gpuErrorRecoveryTracker.recordCompleted(
                    submissionID: submissionID,
                    currentSessionId: self.state.activeSessionId,
                    currentModalEpoch: self.state.modalInstanceEpoch
                )
                if completion.shouldPublishConfirmedScene, let confirmed = completion.confirmedScene {
                    self.applyPresentedSceneGeometry(confirmed)
                }
            }
        }
        renderer.onCommandBufferError = { [weak self] submissionID, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let decision = self.gpuErrorRecoveryTracker.recordError(
                    submissionID: submissionID,
                    currentSessionId: self.state.activeSessionId,
                    currentModalEpoch: self.state.modalInstanceEpoch
                )
                if decision.isRetryExhausted {
                    self.displayLink?.isPaused = true
                    self.state.isDisplaySuspended = true
                }
                if decision.shouldRollbackPublishedScene {
                    self.applyPresentedSceneGeometry(decision.rollbackScene)
                }
                if decision.shouldRetry && !self.isWindowOccluded {
                    self.requestRender()
                }
            }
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
        client.onAutoTitleCandidate = { [weak self] sessionId, firstPrompt, initialTitleSnapshot, expectedHostGen in
            guard let self, self.client.currentHostSwitchGen == expectedHostGen else { return }
            self.sessionAutoTitler.scheduleAutoTitle(
                sessionId: sessionId,
                firstPrompt: firstPrompt,
                initialTitleSnapshot: initialTitleSnapshot,
                currentTitleProvider: { [weak self] in
                    guard let self, self.client.currentHostSwitchGen == expectedHostGen else {
                        return .abort
                    }
                    return .title(self.state.sessions.first(where: { $0.id == sessionId })?.title)
                },
                onTitle: { [weak self] sid, cleanTitle in
                    guard let self, self.client.currentHostSwitchGen == expectedHostGen else { return }
                    self.client.renameSession(sessionId: sid, title: cleanTitle, expectedHostGen: expectedHostGen)
                }
            )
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
        state.onGrantCapturedAppWindow = { [weak self] in
            self?.grantCapturedAppWindow()
        }
        state.onSyncDesktopGrantStatus = { [weak self] in
            guard let self else { return }
            self.lastSyncedDesktopGrantSessionId = self.state.activeSessionId
            self.syncDesktopGrantStatus()
        }
        state.onRevokeDesktopControl = { [weak self] in
            guard let self else { return }
            self.desktopGrantEmergencyEpoch &+= 1
            self.desktopGrantSyncGeneration &+= 1
            self.desktopInterruptGuard.setHasAnyActiveGrant(false)
            self.desktopBridgeClient?.executor.setHasActiveDesktopGrant(false)
            self.syncDesktopGrantStatusTimer()
            self.desktopInterruptGuard.triggerEmergencyStop(reason: "ui_revoke")
        }
        state.onDesktopSettingsChanged = { [weak self] enabled in
            guard let self else { return }
            self.desktopBridgeClient?.executor.setAllowDesktopMode(enabled)
            self.desktopBridgeClient?.setMLXPointerConfig(
                enabled: self.state.mlxPointerEnabled,
                url: self.state.mlxPointerURL
            )
        }
        desktopInterruptGuard.onPhysicalYield = { [weak self] _, _ in
            guard let self else { return }
            self.state.composerStatusNote = "Yielded to your cursor"
            self.state.composerStatusExpiry = self.state.elapsedTime + 2.2
            self.state.markDirty()
            self.requestRender()
        }
        desktopInterruptGuard.hostOriginProvider = { [weak self] in
            let url = self?.client.baseURL ?? URL(string: "http://localhost:4317")!
            return DesktopBridgeHostBinding.normalizedOrigin(url)
        }
        desktopInterruptGuard.onEmergencyStop = { [weak self] reason, token in
            guard let self else { return }
            self.desktopGrantEmergencyEpoch &+= 1
            self.desktopGrantSyncGeneration &+= 1
            self.state.clearDesktopGrantState()
            if self.state.desktopPilotActive {
                self.exitDesktopPilotMode(statusNote: "Emergency stop (Esc×2)")
            }
            self.desktopInterruptGuard.setDesktopPilotActive(false)
            self.cancelLocalMotorTask()
            self.desktopInterruptGuard.setHasAnyActiveGrant(false)
            self.desktopBridgeClient?.executor.setHasActiveDesktopGrant(false)
            self.syncDesktopGrantStatusTimer()
            self.desktopInkOverlay.clear(animated: false)
            self.desktopAriCursor.hide(animated: false)
            self.state.markDirty()
            self.requestRender()
            if !self.inHarnessMode {
                let executor = self.desktopBridgeClient?.executor
                let stopToken = token ?? executor?.suspendForEmergencyStop(
                    hostOrigin: DesktopBridgeHostBinding.normalizedOrigin(self.client.baseURL)
                )
                self.client.triggerDesktopEmergencyStop(
                    reason: reason,
                    expectedHostOrigin: stopToken?.hostOrigin
                ) { ok in
                    guard let stopToken else { return }
                    executor?.recordHostEmergencyStopResult(
                        ok: ok,
                        stopGen: stopToken.stopGen,
                        hostOrigin: stopToken.hostOrigin
                    )
                }
            }
        }
        client.onHostURLChanged = { [weak self] newURL in
            guard let self else { return }
            self.desktopGrantEmergencyEpoch &+= 1
            self.desktopGrantSyncGeneration &+= 1
            self.state.clearDesktopGrantState()
            self.cancelLocalMotorTask()
            self.desktopInterruptGuard.setHasAnyActiveGrant(false)
            self.desktopBridgeClient?.executor.setHasActiveDesktopGrant(false)
            self.lastSyncedDesktopGrantSessionId = nil
            self.syncDesktopGrantStatusTimer()
            self.desktopInkOverlay.clear(animated: false)
            self.desktopAriCursor.hide(animated: false)
            self.desktopBridgeClient?.rebindForHostChange(newHostURL: newURL)
        }
        desktopInkOverlay.onDrawingModeChanged = { [weak self] active in
            guard let self else { return }
            if self.state.desktopInkDrawingActive != active {
                self.state.desktopInkDrawingActive = active
                self.state.markDirty()
                self.requestRender()
            }
        }
        desktopInkOverlay.onStrokeCompleted = { [weak self] snapshot, pointsGlobalPt, boundsGlobalPt in
            self?.handleDesktopInkStrokeCompleted(
                snapshot: snapshot,
                pointsGlobalPt: pointsGlobalPt,
                boundsGlobalPt: boundsGlobalPt
            )
        }
        let desktopBridge = DesktopBridgeClient(
            deviceId: self.localClientDeviceId,
            explicitStateDir: client.stateDir,
            hostURLProvider: { [weak self] in
                self?.client.baseURL ?? URL(string: "http://localhost:4317")!
            },
            selfImmunityProvider: { [weak self] in
                self?.currentDesktopSelfImmunitySnapshot() ?? DesktopSelfImmunitySnapshot(
                    ownPid: ProcessInfo.processInfo.processIdentifier,
                    ambientInteractiveRectsPt: [],
                    approvalCardRectsPt: [],
                    visibleStandardWindowFramePt: nil
                )
            },
            interruptGuard: self.desktopInterruptGuard,
            calloutOverlay: self.desktopCalloutOverlay,
            ariCursor: self.desktopAriCursor,
            inkOverlay: self.desktopInkOverlay,
            clockLogger: self.desktopClockLogger
        )
        desktopBridge.executor.setAllowDesktopMode(self.state.allowDesktopMode)
        desktopBridge.setMLXPointerConfig(
            enabled: self.state.mlxPointerEnabled,
            url: self.state.mlxPointerURL
        )
        desktopBridge.secretProvider = { [weak self] in
            self?.client.currentVerifiedSecret()
        }
        desktopBridge.onConnectionChanged = { [weak self] connected in
            guard let self, connected, !self.inHarnessMode else { return }
            self.desktopBridgeClient?.executor.setAllowDesktopMode(self.state.allowDesktopMode)
            self.desktopBridgeClient?.setMLXPointerConfig(
                enabled: self.state.mlxPointerEnabled,
                url: self.state.mlxPointerURL
            )
            // Sync host-owned desktop settings FROM the host on connect instead of overwriting them!
            // Explicit user toggles in Settings still push via `client.updateDesktopSettings(...)`.
            self.syncDesktopSettingsFromHost()
            self.syncDesktopGrantStatus()
        }
        desktopBridge.onRequestGrantStatusSync = { [weak self] in
            self?.syncDesktopGrantStatus()
        }
        desktopBridge.liveRunnerTargetProvider = { [weak self] in
            guard let self else { return nil }
            guard self.swiftuiBridge.liveMacAppRunner.buildPhase == .running,
                  let pid = self.swiftuiBridge.liveMacAppRunner.runningPID,
                  pid > 0 else {
                return nil
            }
            let captured = self.swiftuiBridge.liveMacAppRunner.captureBridge.capturedWindow
            let appName = captured?.appName
                ?? NSRunningApplication(processIdentifier: pid)?.localizedName
                ?? "Mac App"
            return DesktopLiveRunnerTarget(
                pid: pid,
                appName: appName,
                windowId: captured?.windowID,
                windowTitle: captured?.windowTitle
            )
        }
        desktopBridge.onDesktopActivity = { [weak self] _, appName, posture in
            guard let self, !self.inHarnessMode else { return }
            self.state.desktopControlActive = true
            self.state.activeDesktopGrantAppName = appName
            self.state.activeDesktopGrantPosture = posture
            self.state.activeDesktopGrantSummary = "\(appName) · \(posture)"
            self.desktopInterruptGuard.setHasAnyActiveGrant(true)
            self.desktopBridgeClient?.executor.setHasActiveDesktopGrant(posture.lowercased() == "desktop")
            self.syncDesktopGrantStatusTimer()
            self.syncDesktopGrantStatus()
            self.state.markDirty()
            self.requestRender()
        }
        self.desktopBridgeClient = desktopBridge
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
                            || self.state.goalLauncherSheet.isOpen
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
        voiceRecorder.onCaptureReady = { [weak self] in
            guard let self else { return }
            self.state.voiceCaptureActive = true
            self.state.voiceModeErrorMessage = nil
            self.state.voiceModeNeedsMicPermission = false
            if self.state.voiceModeActive {
                self.state.voiceModeSetupStatus = "Tap orb when done speaking"
            } else {
                self.state.voiceModeSetupStatus = nil
            }
            self.state.markDirty()
            self.requestRender()
        }
        voiceRecorder.onStateChange = { [weak self] recording, note in
            guard let self else { return }
            let wasRecording = self.state.voiceRecording
            self.state.voiceRecording = recording
            self.state.voiceListeningMode = recording ? .streaming : .idle
            if recording && !wasRecording {
                self.state.voiceCaptureActive = false
                self.state.voiceModeErrorMessage = nil
                self.state.voiceModeNeedsMicPermission = false
                if self.state.voiceModeActive {
                    self.state.voiceModeSetupStatus = "Connecting…"
                }
            }
            if !recording {
                self.state.voiceCaptureActive = false
                self.state.voiceAudioLevel = 0
                self.holdToTalkUsingFallbackRecorder = false
                if self.state.voiceModeActive {
                    self.state.voiceModeSetupStatus = (note == "Transcribing…") ? "Transcribing…" : nil
                }
            }
            if let note, !note.isEmpty {
                self.state.composerStatusNote = note
                self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
            } else if !recording && (self.state.composerStatusNote == "Listening…" || self.state.composerStatusNote == "Connecting…") {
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
        realtimeVoice.onCaptureReady = { [weak self] in
            guard let self else { return }
            self.state.voiceCaptureActive = true
            self.state.voiceModeSetupStatus = nil
            self.state.voiceModeErrorMessage = nil
            self.state.voiceModeNeedsMicPermission = false
            self.state.syncAmbientPillSpring()
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onCaptureLost = { [weak self] in
            guard let self else { return }
            self.state.voiceCaptureActive = false
            if self.state.voiceModeActive && self.state.voiceModeErrorMessage == nil {
                self.state.voiceModeSetupStatus = "Connecting…"
            }
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onError = { [weak self] message, isMicDenied in
            guard let self else { return }
            self.state.voiceCaptureActive = false
            self.state.voiceModeSetupStatus = nil
            if self.state.voiceModeActive {
                self.state.voiceModeErrorMessage = message
                self.state.voiceModeNeedsMicPermission = isMicDenied
            }
            self.state.composerStatusNote = message
            self.state.composerStatusExpiry = self.state.elapsedTime + 3.5
            self.state.syncAmbientPillSpring()
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onModeChange = { [weak self] mode in
            guard let self else { return }
            let wasStreaming = (self.state.voiceListeningMode == .streaming)
            self.state.voiceListeningMode = mode
            self.state.voiceRecording = (mode == .streaming)
            if mode == .streaming && !wasStreaming {
                self.state.voiceCaptureActive = false
                self.state.voiceModeErrorMessage = nil
                self.state.voiceModeNeedsMicPermission = false
            }
            if mode == .streaming && !wasStreaming && !self.inHarnessMode
                && (self.state.desktopControlActive || self.desktopInkOverlay.isDrawingModeActive) {
                // Freeze exact deictic pointer + AX target ONLY when Desktop control or Ink is active!
                _ = self.desktopInkOverlay.freezeDeicticSnapshotNow()
            }
            if mode != .streaming {
                self.state.voiceCaptureActive = false
                self.state.voiceModeSetupStatus = nil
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
        desktopFastCU.onMidSpeechExecuted = { [weak self] summary, elapsedMs in
            guard let self, self.state.desktopPilotActive else { return }
            let ms = Int(elapsedMs.rounded())
            self.state.desktopPilotLiveText = ""
            self.state.desktopPilotLiveGuess = ""
            self.state.composerStatusNote = "⚡ \(summary) · \(ms) ms"
            self.state.composerStatusExpiry = self.state.elapsedTime + 2.2
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            self.state.syncAmbientPillSpring()
            self.state.markDirty()
            self.requestRender()
        }
        desktopFastCU.onTargetClicked = { [weak self] rect, _ in
            guard let self, self.state.desktopPilotActive else { return }
            let activeBounds: CGRect = {
                var count: UInt32 = 0
                var displays = [CGDirectDisplayID](repeating: 0, count: 16)
                if CGGetActiveDisplayList(16, &displays, &count) == .success {
                    let pt = CGPoint(x: rect.midX, y: rect.midY)
                    for i in 0..<Int(count) {
                        let b = CGDisplayBounds(displays[i])
                        if b.contains(pt) { return b }
                    }
                }
                return CGDisplayBounds(CGMainDisplayID())
            }()
            _ = self.desktopCalloutOverlay.showGlobalCallout(
                kind: .ring,
                x: rect.midX,
                y: rect.midY,
                w: max(30, min(rect.width + 12, 240)),
                h: max(26, min(rect.height + 12, 160)),
                boundingFrame: activeBounds,
                label: nil,
                ttlSec: 0.45
            )
            if let tick = NSSound(named: NSSound.Name("Tink")) {
                tick.volume = 0.14
                tick.play()
            }
        }
        // Dedicated single-purpose Desktop Pilot voice pipeline (100% isolated from Ari Voice Mode & RealtimeVoiceEngine!)
        desktopPilotVoice.onAudioLevel = { [weak self] level in
            guard let self, self.state.desktopPilotActive else { return }
            self.state.voiceAudioLevel = level
            self.state.markDirty()
            self.requestRender()
        }
        desktopPilotVoice.onCaptureReady = { [weak self] in
            guard let self, self.state.desktopPilotActive else { return }
            self.state.voiceRecording = true
            self.state.voiceCaptureActive = true
            self.state.syncAmbientPillSpring()
            self.state.markDirty()
            self.requestRender()
        }
        desktopPilotVoice.onError = { [weak self] message in
            guard let self, self.state.desktopPilotActive else { return }
            DesktopFastCUClient.logPilot("voice_error msg=\(message)")
            self.exitDesktopPilotMode(statusNote: message)
        }
        desktopPilotVoice.onPartialTranscript = { [weak self] utteranceId, partial in
            guard let self, self.state.desktopPilotActive else { return }
            self.state.desktopPilotLiveText = partial
            if VoicePilotEndpointingPolicy.shouldExitPilot(transcript: partial, isFinalCommit: false) {
                self.exitDesktopPilotMode()
                return
            }
            if !partial.isEmpty, let bridge = self.desktopBridgeClient {
                let hostBaseURL = self.client.baseURL
                let hostPairingKey = self.client.currentVerifiedSecret()
                let imm = self.currentDesktopSelfImmunitySnapshot()
                let pilotGate = self.desktopLocalMotorContextGate
                let pilotGen = self.desktopPilotSessionGen
                self.syncLocalMotorContextGate()
                self.desktopFastCU.handleStreamingTranscript(
                    utteranceId: utteranceId,
                    partial,
                    inspector: bridge.inspector,
                    executor: bridge.executor,
                    deviceId: bridge.deviceId,
                    selfImmunity: imm,
                    hostBaseURL: hostBaseURL,
                    hostPairingKey: hostPairingKey,
                    isStillArmed: { pilotGate.isDesktopPilotArmed(generation: pilotGen) }
                )
            }
            self.state.markDirty()
            self.requestRender()
        }
        desktopPilotVoice.onCommitTranscript = { [weak self] utteranceId, text in
            guard let self, self.state.desktopPilotActive else { return }
            self.handlePilotCommittedUtterance(utteranceId: utteranceId, text: text)
        }
        realtimeVoice.onLiveTranscript = { [weak self] finalText, volatileText in
            guard let self else { return }
            self.state.voiceLiveFinalText = finalText
            self.state.voiceLiveVolatileText = volatileText
            let combined = [finalText, volatileText]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")

            // <30ms local voice reflex: unconditionally trip emergency stop on "stop" / "abort" / "cancel desktop"
            // whenever desktop control is active or any synthetic inputs are in flight/held!
            if self.state.desktopControlActive || (self.desktopBridgeClient?.executor.shouldMonitorPhysicalYield == true) {
                if DesktopLocalReflexMatcher.match(combined) == .emergencyStop {
                    self.desktopInterruptGuard.triggerEmergencyStop(reason: "voice_reflex_stop")
                    self.state.composerStatusNote = "Desktop control stopped"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 2.4
                }
            }
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onStatusChange = { [weak self] note in
            guard let self else { return }
            if let note, !note.isEmpty {
                if self.state.voiceModeActive && !self.state.voiceCaptureActive && self.state.voiceModeErrorMessage == nil {
                    self.state.voiceModeSetupStatus = note
                }
                self.state.composerStatusNote = note
                self.state.composerStatusExpiry = self.state.elapsedTime + 2.5
            } else {
                if self.state.voiceModeActive {
                    self.state.voiceModeSetupStatus = nil
                }
                if self.state.composerStatusNote == "Preparing on-device voice model…"
                    || self.state.composerStatusNote == "Allow Microphone access…"
                    || self.state.composerStatusNote == "Connecting…" {
                    self.state.composerStatusNote = nil
                }
            }
            self.state.markDirty()
            self.requestRender()
        }
        realtimeVoice.onWakeTriggered = { [weak self] trailingPrompt in
            guard let self else { return }
            // SECURITY (P1-5): Never dismiss active modal sheets, Command Palette, Settings, or Document Review on wake phrase!
            let scope = KeyboardFocusNavigator.activeScope(state: self.state, commandPalette: self.renderer.commandPalette)
            guard scope == .main, !self.state.voiceModeActive else { return }
            if !self.inHarnessMode && (self.state.desktopControlActive || self.desktopInkOverlay.isDrawingModeActive) {
                _ = self.desktopInkOverlay.freezeDeicticSnapshotNow()
            }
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
        realtimeVoice.onCommitTranscript = { [weak self] text, autoSendEligible, originatedInVoiceMode in
            guard let self else { return }
            self.handleRealtimeVoiceCommit(
                text: text,
                autoSendEligible: autoSendEligible,
                originatedInVoiceMode: originatedInVoiceMode
            )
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
        voiceOutput.onPlaybackAECModeChanged = { [weak self] usingSharedAEC in
            self?.realtimeVoice.setTTSUsingSharedAEC(usingSharedAEC)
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
                    self.state.voiceModeLastSpokenText = MarkdownParser.cleanInlineMarkdown(
                        LivingOrbSpeechCueParser.stripInlineTags(text)
                    )
                }
            } else {
                self.voiceModeLastTTSEndedAt = CFAbsoluteTimeGetCurrent()
                self.state.speakingAudioLevel = 0
                self.state.skyOrbAnimator.clearSyncedSpeechCue()
                if self.state.voiceModeActive && !self.state.voiceModeMuted
                    && self.state.livePhase != "working" && self.state.livePhase != "starting" {
                    self.scheduleVoiceModeAutoResume(delay: 0.32)
                }
            }
            self.realtimeVoice.setTTSPlaybackActive(
                isSpeaking,
                spokenText: spokenText,
                usingSharedAEC: isSpeaking ? self.voiceOutput.isUsingSharedAECEngine : nil
            )
            self.state.markDirty()
            self.requestRender()
        }
        voiceOutput.onSpokenTextResolved = { [weak self] actualSpoken in
            guard let self else { return }
            let clean = MarkdownParser.cleanInlineMarkdown(
                LivingOrbSpeechCueParser.stripInlineTags(actualSpoken)
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                self.state.voiceModeLastSpokenText = clean
            }
            if self.voiceOutput.isSpeaking {
                self.realtimeVoice.setTTSPlaybackActive(
                    true,
                    spokenText: actualSpoken,
                    usingSharedAEC: self.voiceOutput.isUsingSharedAECEngine
                )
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
            case .goalObjective, .goalCheckCommand:
                return !state.goalLauncherSheet.isSubmitting
            default:
                return true
            }
        }
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette)
        guard scope == .main else { return false }
        if let scene = renderer.lastScene, scene.composerRectPt.isEmpty { return false }
        return state.composerFocused && !state.composerEditor.hasSelection && !hasBlockingModalOpen && !state.showOrbQuickMenu
    }

    private func activeCaretLastEditWallTime() -> TimeInterval {
        if let fid = activeFocusedSecondaryFieldID() {
            return secondaryEditorSnapshot(for: fid).lastEditWallTime
        }
        return state.composerEditor.lastEditWallTime
    }

    private func isCaretBlinkSettled() -> Bool {
        let sinceEdit = CFAbsoluteTimeGetCurrent() - activeCaretLastEditWallTime()
        let sinceFocus = CACurrentMediaTime() - caretBlinkStartTime
        return min(sinceEdit, sinceFocus) >= caretBlinkSettleSeconds
    }

    private func ensureCaretBlinkTimerState() {
        if hasVisibleBlinkingCaret() && !isCaretBlinkSettled() {
            if caretBlinkTimer == nil && !inHarnessMode {
                armCaretBlinkTimer()
            }
        } else {
            if caretBlinkTimer != nil {
                caretBlinkTimer?.invalidate()
                caretBlinkTimer = nil
            }
            if !state.caretBlinkVisible {
                state.caretBlinkVisible = true
                if isRenderingFrame {
                    // Boundary race: settle elapsed mid-frame after scene build; keep displayLink awake 1 more frame to present solid caret.
                    state.markDirty()
                }
            }
        }
    }

    func resetCaretBlinkTimer() {
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        caretBlinkStartTime = CACurrentMediaTime()
        state.caretBlinkVisible = true
        guard hasVisibleBlinkingCaret(), !inHarnessMode else { return }
        armCaretBlinkTimer()
    }

    private func armCaretBlinkTimer() {
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        caretBlinkTimer = Timer.scheduledTimer(withTimeInterval: 0.56, repeats: true) { [weak self] _ in
            guard let self else { return }
            guard self.hasVisibleBlinkingCaret() else {
                self.caretBlinkTimer?.invalidate()
                self.caretBlinkTimer = nil
                self.state.caretBlinkVisible = true
                return
            }
            let lastEditTime = self.activeCaretLastEditWallTime()
            let sinceEdit = CFAbsoluteTimeGetCurrent() - lastEditTime
            let sinceFocus = CACurrentMediaTime() - self.caretBlinkStartTime
            if min(sinceEdit, sinceFocus) >= self.caretBlinkSettleSeconds {
                // Settle solid-visible and stop waking Metal so Apple's AGX driver releases its ~193 MB idle heap!
                self.caretBlinkTimer?.invalidate()
                self.caretBlinkTimer = nil
                if !self.state.caretBlinkVisible {
                    self.state.caretBlinkVisible = true
                    self.requestRender()
                }
                return
            }
            if sinceEdit < 0.50 {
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
        discardIMEIfNeeded()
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

        // Route valid leading `@Handle <question>` prompts (when not bypassed) to inline cross-model mentions
        // without interrupting the active parent session.
        if controller.trySubmitComposerAsInlineMention(fromVoice: fromVoice) {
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
        if state.presentationMode == .osPlane && !state.isSummonedTarget {
            state.ambientDialogueOpen = true
            state.skyCardsVisible = true
            state.skyCardsSpring.animate(to: 1.0)
            state.syncAmbientPillSpring()
        }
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

    func didDismissFloatingOverlay() {
        guard !inHarnessMode,
              state.presentationMode == .osPlane,
              !state.isSummonedTarget,
              !state.ambientDialogueOpen,
              !state.voiceModeActive,
              !state.composerFocused,
              !hasBlockingModalOpen else {
            return
        }
        spaceSurfaceController.yieldFocusToPreviousAppIfNeeded()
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

    func toggleDesktopPilotMode() {
        if state.desktopPilotActive {
            exitDesktopPilotMode()
        } else {
            enterDesktopPilotMode()
        }
    }

    func enterDesktopPilotMode() {
        guard !state.desktopPilotActive else { return }
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            state.composerStatusNote = "Grant Accessibility in System Settings to use Pilot"
            state.composerStatusExpiry = state.elapsedTime + 3.2
            state.markDirty()
            requestRender()
            return
        }
        guard let bridge = desktopBridgeClient else {
            state.composerStatusNote = "Desktop bridge not ready yet"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.markDirty()
            requestRender()
            return
        }

        // Cleanly yield Ari Voice Mode so Dedicated Pilot Mode owns the mic exclusively with zero Ari competition!
        if state.voiceModeActive {
            controller.handle(action: .exitVoiceMode)
        }
        desktopPilotVoice.stop()
        desktopPilotCommitTask?.cancel()
        desktopPilotCommitTask = nil
        realtimeVoice.stopStandbyWake()
        realtimeVoice.cancelStreaming()
        voiceOutput.stop(fadeMs: 25)
        desktopFastCU.resetUtteranceCursor()
        desktopFastCU.clearCooldownAndCache()
        DesktopInstalledAppScanner.shared.prewarmInBackground()

        // Skydive posture: float cleanly over the desktop in the Ambient Pill and yield app focus
        // back to the window behind the pill so Safari/Chrome/Finder is immediately frontmost!
        if state.presentationMode != .osPlane {
            controller.handle(action: .setPresentationMode(.osPlane))
        }
        if state.isSummonedTarget {
            controller.handle(action: .toggleSpaceSummon)
        }
        NSApp.deactivate()

        desktopPilotSessionGen &+= 1
        state.desktopPilotActive = true
        state.desktopPilotLiveText = ""
        state.desktopPilotLiveGuess = ""
        bridge.executor.clearStalePhysicalYieldFlag()
        desktopInterruptGuard.setDesktopPilotActive(true)
        syncLocalMotorContextGate()
        DesktopFastCUClient.logPilot("enter_pilot gen=\(desktopPilotSessionGen)", containsTranscript: false)

        let started = desktopPilotVoice.start(vocabulary: buildPilotVoiceVocabulary())
        if started {
            state.composerStatusNote = "Pilot · listening"
            state.composerStatusExpiry = state.elapsedTime + 1.8
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            // Preflight health check + delayed pre-warm (after NSApp.deactivate yields focus to target app!)
            let hostBaseURL = client.baseURL
            let hostPairingKey = client.currentVerifiedSecret()
            let inspector = bridge.inspector
            let deviceId = bridge.deviceId
            let fastCU = desktopFastCU
            Task.detached(priority: .userInitiated) { [weak self] in
                let health = await fastCU.preflightHealth(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey)
                switch health {
                case .failure(let err):
                    await MainActor.run { [weak self] in
                        guard let self, self.state.desktopPilotActive else { return }
                        self.state.composerStatusNote = err.userSummary
                        self.state.composerStatusExpiry = self.state.elapsedTime + 4.5
                        self.state.syncAmbientPillSpring()
                        self.state.markDirty()
                        self.requestRender()
                    }
                case .success:
                    // Give macOS 150ms to finish focus transfer after NSApp.deactivate() before caching screen!
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if case .success(let backend) = fastCU.resolvedBackend(hostBaseURL: hostBaseURL, hostPairingKey: hostPairingKey) {
                        let apps = DesktopInstalledAppScanner.shared.snapshot()
                        _ = await fastCU.ensureFreshScreen(
                            backend: backend,
                            inspector: inspector,
                            deviceId: deviceId,
                            installedApps: apps
                        )
                    }
                }
            }
        } else {
            desktopPilotSessionGen &+= 1
            state.desktopPilotActive = false
            desktopInterruptGuard.setDesktopPilotActive(false)
            syncLocalMotorContextGate()
            state.composerStatusNote = "On-device SpeechAnalyzer unavailable for Pilot"
            state.composerStatusExpiry = state.elapsedTime + 3.0
        }
        state.syncAmbientPillSpring()
        state.markDirty()
        requestRender()
    }

    /// Satisfies zero-argument `WorkspaceHostDelegate.exitDesktopPilotMode()` protocol requirement directly
    /// (Swift does not dispatch protocol calls to methods with default parameters!).
    func exitDesktopPilotMode() {
        exitDesktopPilotMode(statusNote: "Pilot stopped")
    }

    func exitDesktopPilotMode(statusNote: String) {
        guard state.desktopPilotActive || desktopPilotVoice.isRunning else { return }
        desktopPilotSessionGen &+= 1
        desktopPilotVoice.stop()
        desktopPilotCommitTask?.cancel()
        desktopPilotCommitTask = nil
        desktopFastCU.resetUtteranceCursor()
        state.desktopPilotActive = false
        desktopInterruptGuard.setDesktopPilotActive(false)
        state.desktopPilotLiveText = ""
        state.desktopPilotLiveGuess = ""
        state.voiceRecording = false
        state.voiceCaptureActive = false
        state.voiceAudioLevel = 0
        state.composerStatusNote = statusNote
        state.composerStatusExpiry = state.elapsedTime + 2.4
        syncLocalMotorContextGate()
        syncWakeWordStandby()
        state.syncAmbientPillSpring()
        state.markDirty()
        requestRender()
    }

    /// Dedicated clean desktop-command vocabulary for Apple `SpeechAnalyzer` in Pilot Mode
    /// (intentionally omits git branches and code filenames so spoken Mac commands aren't polluted).
    private func buildPilotVoiceVocabulary() -> [String] {
        let pilotTerms = [
            "Safari", "Finder", "Chrome", "Google Chrome", "Calculator", "Activity Monitor",
            "Terminal", "Notes", "Mail", "Calendar", "Slack", "Spotify", "Linear", "Cursor", "Ghostty",
            "Backdrop", "Signal", "Library",
            "First tab", "Second tab", "Third tab", "Fourth tab", "Fifth tab", "Last tab",
            "Next tab", "Previous tab", "New tab", "Close tab", "Reload page",
            "First item", "Second item", "Third item", "Select",
            "Type", "Write", "Enter", "Return", "Press enter", "Escape", "Tab", "Backspace",
            "Cursor to center", "Center cursor", "Volume up", "Volume down", "Mute",
            "Brightness up", "Brightness down", "Scroll down", "Scroll up", "Zoom in", "Zoom out",
            "Settings", "Preferences", "Minimize", "Hide", "Full screen", "Close window", "New window",
            "Mission Control", "Spotlight", "Dark mode", "Undo", "Redo", "Copy", "Paste", "Save",
            "Exit pilot", "Stop pilot", "Ask Ari"
        ]
        let appNames = DesktopInstalledAppScanner.shared.snapshot().prefix(40).map(\.name)
        var vocab: [String] = []
        var seen = Set<String>()
        for term in pilotTerms + appNames {
            let low = term.lowercased()
            if seen.insert(low).inserted {
                vocab.append(term)
            }
        }
        return vocab
    }

    /// Serial FIFO handler for utterance-scoped Pilot commits (zero concurrent commits, honest typed errors, zero Ari chat spam!).
    private func handlePilotCommittedUtterance(utteranceId: UInt64, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        state.desktopPilotLiveText = ""
        state.desktopPilotLiveGuess = ""
        guard !trimmed.isEmpty else {
            state.markDirty()
            requestRender()
            return
        }
        DesktopFastCUClient.logPilot("commit_received utt=\(utteranceId) words=\(trimmed)")
        if VoicePilotEndpointingPolicy.shouldExitPilot(transcript: trimmed, isFinalCommit: true) {
            exitDesktopPilotMode()
            return
        }
        let low = trimmed.lowercased()
        for wake in ["ask ari ", "hey ari ", "tell ari "] {
            if low.hasPrefix(wake) {
                let prompt = String(trimmed.dropFirst(wake.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !prompt.isEmpty {
                    // Send directly without overwriting composer draft or submitting unrelated pending attachments!
                    let sent = client.sendMessage(text: prompt, attachments: [], voicePrompt: true)
                    state.composerStatusNote = sent ? "Sent to Ari" : "Could not send to Ari"
                    state.composerStatusExpiry = state.elapsedTime + 2.2
                    state.markDirty()
                    requestRender()
                }
                return
            }
        }
        guard let bridge = desktopBridgeClient else { return }
        let hostBaseURL = client.baseURL
        let hostPairingKey = client.currentVerifiedSecret()
        let imm = currentDesktopSelfImmunitySnapshot()
        let inspector = bridge.inspector
        let observer = bridge.observer
        let executor = bridge.executor
        let deviceId = bridge.deviceId
        let fastCU = desktopFastCU
        let pilotGate = desktopLocalMotorContextGate
        let pilotGen = desktopPilotSessionGen
        syncLocalMotorContextGate()

        // Chain strictly behind any previous Pilot commit task so rapid back-to-back utterances execute in exact FIFO order!
        let priorTask = desktopPilotCommitTask
        desktopPilotCommitTask = Task { [weak self] in
            if let priorTask {
                _ = await priorTask.value
            }
            guard !Task.isCancelled, pilotGate.isDesktopPilotArmed(generation: pilotGen) else { return }
            let outcome = await fastCU.handleCommittedUtterance(
                utteranceId: utteranceId,
                trimmed,
                inspector: inspector,
                observer: observer,
                executor: executor,
                deviceId: deviceId,
                selfImmunity: imm,
                hostBaseURL: hostBaseURL,
                hostPairingKey: hostPairingKey,
                isContextStillCurrent: { pilotGate.isDesktopPilotArmed(generation: pilotGen) }
            )
            await MainActor.run { [weak self] in
                guard let self, self.state.desktopPilotActive, self.desktopPilotSessionGen == pilotGen else { return }
                switch outcome {
                case .executed(let summary, let elapsedMs, _):
                    let ms = Int(elapsedMs.rounded())
                    self.state.composerStatusNote = "⚡ \(summary) · \(ms) ms"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 2.2
                    NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                case .alreadyExecutedMidSpeech(let summary):
                    self.state.composerStatusNote = "⚡ \(summary)"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 1.8
                case .abstainedNone:
                    break
                case .requiresApproval(let reason):
                    // Never hijack composer or spam an active chat thread — surface confirmation notice cleanly in pill!
                    self.state.composerStatusNote = "Confirm required: \(reason)"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.5
                case .transportError(let err):
                    self.state.composerStatusNote = err.userSummary
                    self.state.composerStatusExpiry = self.state.elapsedTime + 4.0
                case .executionFailed(let reason):
                    self.state.composerStatusNote = "Blocked · \(reason.prefix(34))"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.0
                case .handoffToFrontier(let remainder, let reason):
                    DesktopFastCUClient.logPilot("commit_handoff utt=\(utteranceId) words=\(trimmed) reason=\(reason)")
                    let label = remainder.isEmpty ? trimmed : remainder
                    self.state.composerStatusNote = "No control · \"\(label.prefix(26))\""
                    self.state.composerStatusExpiry = self.state.elapsedTime + 2.2
                }
                self.state.syncAmbientPillSpring()
                self.state.markDirty()
                self.requestRender()
            }
        }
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
        state.voiceCaptureActive = false
        state.voiceModeSetupStatus = nil
        state.voiceModeErrorMessage = nil
        state.voiceModeNeedsMicPermission = false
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
        // Keep Voice Mode floating over the desktop when started from collapsed Ambient Sky (Skydive-style)!
        // Users who want full-screen Voice Mode can click `Space` anytime.
        guard !inHarnessMode else {
            state.syncAmbientPillSpring()
            state.markDirty()
            requestRender()
            return
        }
        state.voiceModeSetupStatus = "Connecting…"
        // Start continuous full-duplex listening immediately (even if a query is already running so user can speak to interrupt!)
        if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
            if !voiceOutput.isSpeaking && !legacyVoiceTranscribing {
                toggleLegacyVoiceDictation()
            }
        }
        state.syncAmbientPillSpring()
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
        state.voiceCaptureActive = false
        state.voiceModeSetupStatus = nil
        state.voiceModeErrorMessage = nil
        state.voiceModeNeedsMicPermission = false
        syncWakeWordStandby()
        state.syncAmbientPillSpring()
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
        // If Voice Mode stopped on a capture error, tapping the mic button retries cleanly instead of muting!
        if state.voiceModeErrorMessage != nil && realtimeVoice.mode != .streaming && !voiceRecorder.isRecording {
            state.voiceModeMuted = false
            state.voiceCaptureActive = false
            state.voiceModeErrorMessage = nil
            state.voiceModeNeedsMicPermission = false
            state.voiceModeSetupStatus = "Connecting…"
            if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                if !voiceRecorder.isRecording && !legacyVoiceTranscribing {
                    toggleLegacyVoiceDictation()
                }
            }
            state.syncAmbientPillSpring()
            state.markDirty()
            requestRender()
            return
        }
        if !state.voiceModeMuted {
            state.voiceModeMuted = true
            state.voiceCaptureActive = false
            state.voiceModeSetupStatus = nil
            if realtimeVoice.mode == .streaming {
                // Always finalize & commit on mute so a short query spoken right before muting
                // (even before the first transcript callback hits main) is NEVER discarded!
                // Empty silence commits cleanly as a no-op.
                realtimeVoice.stopAndCommit()
            } else if voiceRecorder.isRecording {
                // Stop & finalize legacy fallback recorder (result routes to Voice Mode commit)
                toggleLegacyVoiceDictation()
            }
            state.syncAmbientPillSpring()
            state.markDirty()
            requestRender()
            return
        }
        state.voiceModeMuted = false
        state.voiceCaptureActive = false
        state.voiceModeErrorMessage = nil
        state.voiceModeNeedsMicPermission = false
        state.voiceModeSetupStatus = "Connecting…"
        if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
            if !voiceRecorder.isRecording {
                toggleLegacyVoiceDictation()
            }
        }
        state.syncAmbientPillSpring()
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
        if state.voiceModeMuted || state.voiceModeErrorMessage != nil {
            state.voiceModeMuted = false
            state.voiceCaptureActive = false
            state.voiceModeErrorMessage = nil
            state.voiceModeNeedsMicPermission = false
            state.voiceModeSetupStatus = "Connecting…"
            if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                if !voiceRecorder.isRecording {
                    toggleLegacyVoiceDictation()
                }
            }
        } else if realtimeVoice.mode == .streaming {
            state.voiceModeMuted = true
            state.voiceCaptureActive = false
            state.voiceModeSetupStatus = nil
            realtimeVoice.stopAndCommit()
        } else if voiceRecorder.isRecording {
            // Legacy push-to-finish Whisper fallback: tapping the orb finishes & submits the spoken utterance cleanly.
            state.voiceModeSetupStatus = "Transcribing…"
            toggleLegacyVoiceDictation()
        } else {
            state.voiceModeMuted = false
            state.voiceCaptureActive = false
            state.voiceModeSetupStatus = "Connecting…"
            if !startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                toggleLegacyVoiceDictation()
            }
        }
        state.syncAmbientPillSpring()
        state.markDirty()
        requestRender()
    }

    /// Invoked the millisecond real non-echo user speech starts during continuous Voice Mode:
    /// cuts TTS playback in <20ms, cancels non-essential timers, invalidates stale briefs, and
    /// interrupts any ongoing agent turn (unless an actionable approval/question is waiting!).
    /// Preserves any already-committed `voiceModePendingSend` until a replacement utterance actually commits.
    private func handleVoiceModeBargeIn() {
        guard state.voiceModeActive else { return }
        if !inHarnessMode && (state.desktopControlActive || desktopInkOverlay.isDrawingModeActive) {
            _ = desktopInkOverlay.freezeDeicticSnapshotNow()
        }
        voiceModeAutoResumeWorkItem?.cancel()
        voiceModeAutoResumeWorkItem = nil
        voiceModeFallbackSpeakWorkItem?.cancel()
        voiceModeFallbackSpeakWorkItem = nil
        cancelLocalMotorTask()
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

    /// Voice Mode fast local CUA is armed by default whenever `Allow Desktop Mode` is enabled AND
    /// macOS Accessibility permission is granted (or when an explicit desktop grant is active).
    /// All safety invariants (`DesktopLocalRiskGate`, `DesktopTargetDenylist`, `IsSecureEventInputEnabled`,
    /// `DesktopSelfImmunity`, `Double-Esc`, and physical yield) remain unconditionally enforced.
    private var isLocalFastMotorArmed: Bool {
        state.desktopPilotActive || state.desktopControlActive || (state.allowDesktopMode && DesktopAXInspector.isAccessibilityTrusted())
    }

    private func syncLocalMotorContextGate() {
        desktopLocalMotorContextGate.update(
            generation: desktopLocalMotorGen,
            activeSessionId: state.activeSessionId,
            voiceModeActive: state.voiceModeActive,
            voiceModeActionGen: voiceModeActionGen,
            desktopControlActive: isLocalFastMotorArmed,
            desktopPilotActive: state.desktopPilotActive,
            pilotSessionGeneration: desktopPilotSessionGen,
            pendingRequestCount: state.pendingRequests.count + state.livePendingCount
        )
    }

    private func cancelLocalMotorTask() {
        desktopLocalMotorGen &+= 1
        desktopFastCU.resetUtteranceCursor()
        syncLocalMotorContextGate()
    }

    private func cancelVoiceModeTimers() {
        cancelLocalMotorTask()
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
                  self.state.voiceModeErrorMessage == nil,
                  !self.state.voiceModeNeedsMicPermission,
                  self.realtimeVoice.mode != .streaming,
                  !self.voiceRecorder.isRecording else { return }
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
        if state.presentationMode == .osPlane && !state.isSummonedTarget {
            state.ambientDialogueOpen = true
            state.skyCardsVisible = true
            state.skyCardsSpring.animate(to: 1.0)
            state.syncAmbientPillSpring()
        }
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
            realtimeVoice.setTTSPlaybackActive(true, spokenText: firstText, usingSharedAEC: voiceOutput.isUsingSharedAECEngine)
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
                self.realtimeVoice.setTTSPlaybackActive(true, spokenText: item.text, usingSharedAEC: self.voiceOutput.isUsingSharedAECEngine)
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
                realtimeVoice.setTTSPlaybackActive(true, spokenText: firstText, usingSharedAEC: voiceOutput.isUsingSharedAECEngine)
            }
            voiceOutput.speakSequence(
                items: items,
                entryId: entryId,
                voice: state.voiceReplyPersona,
                using: client,
                onItemStart: { [weak self] _, item in
                    guard let self else { return }
                    self.state.voiceModeLastSpokenText = item.text
                    self.realtimeVoice.setTTSPlaybackActive(true, spokenText: item.text, usingSharedAEC: self.voiceOutput.isUsingSharedAECEngine)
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

    func checkForUpdates() {
        appUpdater.checkForUpdates(manual: true)
    }

    func downloadAvailableUpdate() {
        appUpdater.downloadAvailableUpdate()
    }

    func installReadyUpdate() {
        appUpdater.installReadyUpdate()
    }

    func syncAutoCheckUpdatesPreference() {
        appUpdater.syncAutoCheckSchedule(enabled: state.autoCheckUpdates, inHarnessMode: inHarnessMode)
    }

    func openDesktopPermissionsCoach() {
        guard !inHarnessMode else { return }
        let coach: PermissionCoachWindow
        if let existing = permissionCoachWindow {
            coach = existing
        } else {
            let created = PermissionCoachWindow()
            created.onPermissionsChanged = { [weak self] _ in
                guard let self else { return }
                _ = self.desktopInterruptGuard.installTapIfPermitted()
                _ = self.multitouchGesture.installGestureSuppressionTapIfPermitted()
                self.desktopBridgeClient?.pushCapabilitiesIfChanged()
            }
            created.onPanelVisibilityChanged = { [weak self] windowNumber, visible in
                guard let self else { return }
                if visible {
                    self.spaceSurfaceController.registerAuxiliaryOverlayWindow(windowNumber)
                } else {
                    self.spaceSurfaceController.unregisterAuxiliaryOverlayWindow(windowNumber)
                }
            }
            created.onWillOpenSystemSettings = { [weak self] in
                guard let self else { return }
                // Collapse OS Space to Ambient Sky so System Settings + docked Permission Coach sit side-by-side in full view.
                if self.state.presentationMode == .osPlane && self.state.isSummonedTarget {
                    self.controller.handle(action: .toggleSpaceSummon)
                }
            }
            permissionCoachWindow = created
            coach = created
        }
        coach.show(lightMode: state.lightModeTarget)
    }

    func openMicrophoneSettings() {
        guard !inHarnessMode else { return }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if granted {
                    self.state.voiceModeErrorMessage = nil
                    self.state.voiceModeNeedsMicPermission = false
                    if self.state.voiceModeActive && !self.state.voiceModeMuted {
                        self.state.voiceCaptureActive = false
                        self.state.voiceModeSetupStatus = "Connecting…"
                        if !self.startRealtimeVoiceStreaming(autoCommitOnSilence: true, continuousMode: true) {
                            if !self.voiceRecorder.isRecording && !self.legacyVoiceTranscribing {
                                self.toggleLegacyVoiceDictation()
                            }
                        }
                    }
                    self.state.syncAmbientPillSpring()
                    self.state.markDirty()
                    self.requestRender()
                    return
                }
                if self.state.presentationMode == .osPlane && self.state.isSummonedTarget {
                    self.controller.handle(action: .toggleSpaceSummon)
                }
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    func toggleDesktopInk() {
        guard !inHarnessMode else { return }
        let armed = desktopInkOverlay.toggleDrawingMode()
        state.desktopInkDrawingActive = armed
        if !armed {
            desktopInkOverlay.clear(animated: true)
        }
        if state.composerStatusNote == "Draw on screen · Esc to cancel" {
            state.composerStatusNote = nil
        }
        state.markDirty()
        requestRender()
    }

    private func cancelDesktopInkDrawing() {
        guard desktopInkOverlay.isDrawingModeActive || state.desktopInkDrawingActive else { return }
        desktopInkOverlay.clear(animated: true)
        state.desktopInkDrawingActive = false
        state.composerStatusNote = "Liquid Ink cancelled"
        state.composerStatusExpiry = state.elapsedTime + 1.8
        state.markDirty()
        requestRender()
    }

    func grantFrontmostExternalApp() {
        guard !inHarnessMode else { return }
        guard let sessionId = state.activeSessionId, !sessionId.isEmpty else {
            state.composerStatusNote = "Select an active session first"
            state.composerStatusExpiry = state.elapsedTime + 2.6
            state.markDirty()
            requestRender()
            return
        }
        guard let target = resolveFrontmostExternalAppTarget() else {
            state.composerStatusNote = "Switch to an app first, then grant it to Ari"
            state.composerStatusExpiry = state.elapsedTime + 2.8
            state.markDirty()
            requestRender()
            return
        }
        if let denial = DesktopTargetDenylist.denialReason(bundleId: target.bundleId, appName: target.appName) {
            state.composerStatusNote = denial
            state.composerStatusExpiry = state.elapsedTime + 3.4
            state.markDirty()
            requestRender()
            return
        }
        issueDesktopAppGrant(
            sessionId: sessionId,
            appName: target.appName,
            bundleId: target.bundleId,
            pid: target.pid,
            windowId: target.windowId
        )
    }

    private func grantCapturedAppWindow() {
        guard !inHarnessMode else { return }
        guard let sessionId = state.activeSessionId, !sessionId.isEmpty else {
            state.composerStatusNote = "Select an active session first"
            state.composerStatusExpiry = state.elapsedTime + 2.6
            state.markDirty()
            requestRender()
            return
        }
        guard let win = state.capturedAppWindow else {
            state.composerStatusNote = "Capture a window first"
            state.composerStatusExpiry = state.elapsedTime + 2.4
            state.markDirty()
            requestRender()
            return
        }
        if let denial = DesktopTargetDenylist.denialReason(bundleId: win.bundleID, appName: win.appName) {
            state.composerStatusNote = denial
            state.composerStatusExpiry = state.elapsedTime + 3.4
            state.markDirty()
            requestRender()
            return
        }
        issueDesktopAppGrant(
            sessionId: sessionId,
            appName: win.appName,
            bundleId: win.bundleID.isEmpty ? nil : win.bundleID,
            pid: win.pid,
            windowId: win.windowID
        )
    }

    private func issueDesktopAppGrant(
        sessionId: String,
        appName: String,
        bundleId: String?,
        pid: Int32,
        windowId: UInt32?
    ) {
        let expectedOrigin = DesktopBridgeHostBinding.normalizedOrigin(client.baseURL)
        let emergencyEpoch = desktopGrantEmergencyEpoch
        client.createDesktopGrant(
            sessionId: sessionId,
            deviceId: localClientDeviceId,
            posture: "app",
            appName: appName,
            bundleId: bundleId,
            pid: pid,
            windowId: windowId,
            ttlMs: 15 * 60 * 1000,
            expectedHostOrigin: expectedOrigin
        ) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let hostUnchanged = (DesktopBridgeHostBinding.normalizedOrigin(self.client.baseURL) == expectedOrigin)
                // If an emergency stop fired while this grant creation was in flight, immediately
                // revoke any late-arriving grant on the host and never activate local control.
                if self.desktopGrantEmergencyEpoch != emergencyEpoch {
                    if case .success = result, hostUnchanged {
                        self.client.triggerDesktopEmergencyStop(
                            reason: "post_stop_grant_race",
                            expectedHostOrigin: expectedOrigin
                        )
                    }
                    return
                }
                guard hostUnchanged else { return }
                switch result {
                case .success(let grant):
                    self.state.applyDesktopGrant(grant)
                    self.state.composerStatusNote = "Ari can help in \(appName) (15m)"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.2
                    self.syncDesktopGrantStatusTimer()
                    self.syncDesktopGrantStatus()
                case .failure(let err):
                    if self.state.activeSessionId == sessionId {
                        self.state.composerStatusNote = err.localizedDescription
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.4
                    }
                }
                self.state.markDirty()
                self.requestRender()
            }
        }
    }

    private func resolveFrontmostExternalAppTarget() -> (pid: Int32, appName: String, bundleId: String?, windowId: UInt32?)? {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let ownBundle = Bundle.main.bundleIdentifier?.lowercased()

        func isOwnApp(_ app: NSRunningApplication) -> Bool {
            if app.processIdentifier == ownPid { return true }
            if let ownBundle, !ownBundle.isEmpty, app.bundleIdentifier?.lowercased() == ownBundle {
                return true
            }
            return false
        }

        // Fail closed: strictly consider only the actual frontmost external app or the most
        // recently active external app before summoning Superspace — never an arbitrary background app.
        let candidate: NSRunningApplication? = {
            if let front = NSWorkspace.shared.frontmostApplication, !isOwnApp(front), !front.isTerminated {
                return front
            }
            if let prevPid = spaceSurfaceController.lastExternalFrontmostPID,
               prevPid > 0,
               prevPid != ownPid,
               let prev = NSRunningApplication(processIdentifier: prevPid),
               !prev.isTerminated,
               !isOwnApp(prev) {
                return prev
            }
            return nil
        }()

        guard let app = candidate, app.processIdentifier > 0 else { return nil }
        let appName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !appName.isEmpty else { return nil }
        let bundleId = app.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = app.processIdentifier
        let windowId = Self.frontmostOnScreenWindowID(forPID: pid)
        return (pid: pid, appName: appName, bundleId: (bundleId?.isEmpty == false) ? bundleId : nil, windowId: windowId)
    }

    private static func frontmostOnScreenWindowID(forPID pid: Int32) -> UInt32? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            guard layer == 0 else { continue }
            if let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value, wid > 0 {
                return wid
            }
        }
        return nil
    }

    /// Synchronizes active desktop grants for THIS Mac (`localClientDeviceId`) across all sessions
    /// from `GET /api/desktop/status` (so background-session grants never hide Stop controls, while
    /// grants belonging to other Macs never activate local reflexes) and manages the lightweight 5s
    /// Syncs host-owned Embodied Desktop settings (`allowDesktopMode`, `mlxPointerEnabled`, `mlxPointerURL`)
    /// FROM the host on connect so launching the app never overwrites the host's persisted settings.
    private func syncDesktopSettingsFromHost() {
        guard !inHarnessMode else { return }
        let expectedOrigin = DesktopBridgeHostBinding.normalizedOrigin(client.baseURL)
        let capturedMutationGen = state.desktopSettingsMutationGen
        client.fetchDesktopSettings(expectedHostOrigin: expectedOrigin) { [weak self] settings in
            DispatchQueue.main.async { [weak self] in
                guard let self, let settings else { return }
                guard DesktopBridgeHostBinding.normalizedOrigin(self.client.baseURL) == expectedOrigin else { return }
                // Discard stale in-flight GET if the user explicitly toggled a Desktop setting locally.
                guard self.state.desktopSettingsMutationGen == capturedMutationGen else { return }
                self.state.allowDesktopMode = settings.allowDesktopMode
                self.state.mlxPointerEnabled = settings.mlxPointerEnabled
                self.state.mlxPointerURL = settings.mlxPointerURL ?? ""
                self.desktopBridgeClient?.executor.setAllowDesktopMode(settings.allowDesktopMode)
                self.desktopBridgeClient?.setMLXPointerConfig(
                    enabled: settings.mlxPointerEnabled,
                    url: self.state.mlxPointerURL
                )
                self.state.markDirty()
                self.requestRender()
            }
        }
    }

    /// refresh timer strictly while a desktop grant is active (0Hz idle when inactive).
    private func syncDesktopGrantStatus() {
        guard !inHarnessMode else { return }
        if state.expireDesktopGrantIfNeeded() {
            desktopInterruptGuard.setHasAnyActiveGrant(state.desktopControlActive)
            desktopBridgeClient?.executor.setHasActiveDesktopGrant(
                state.desktopControlActive && state.activeDesktopGrantPosture?.lowercased() == "desktop"
            )
            syncDesktopGrantStatusTimer()
            state.markDirty()
            requestRender()
        }
        desktopGrantSyncGeneration &+= 1
        let syncGen = desktopGrantSyncGeneration
        let emergencyEpoch = desktopGrantEmergencyEpoch
        let expectedOrigin = DesktopBridgeHostBinding.normalizedOrigin(client.baseURL)
        let localDeviceId = localClientDeviceId
        client.fetchDesktopStatus(sessionId: nil, expectedHostOrigin: expectedOrigin) { [weak self] status in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.desktopGrantSyncGeneration == syncGen,
                      self.desktopGrantEmergencyEpoch == emergencyEpoch,
                      DesktopBridgeHostBinding.normalizedOrigin(self.client.baseURL) == expectedOrigin else {
                    return
                }
                guard let status else { return }
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
                let primary = status.primaryActiveGrant(
                    forDeviceId: localDeviceId,
                    preferredSessionId: self.state.activeSessionId,
                    nowMs: nowMs
                )
                let prevActive = self.state.desktopControlActive
                let prevId = self.state.activeDesktopGrantId
                let prevExpiry = self.state.activeDesktopGrantExpiresAtMs
                let prevPosture = self.state.activeDesktopGrantPosture

                self.state.applyDesktopGrant(primary, nowMs: nowMs)
                self.desktopInterruptGuard.setHasAnyActiveGrant(self.state.desktopControlActive)
                let hasDesktopGrant = self.state.desktopControlActive
                    && self.state.activeDesktopGrantPosture?.lowercased() == "desktop"
                self.desktopBridgeClient?.executor.setHasActiveDesktopGrant(hasDesktopGrant)
                self.syncDesktopGrantStatusTimer()

                if prevActive != self.state.desktopControlActive
                    || prevId != self.state.activeDesktopGrantId
                    || prevExpiry != self.state.activeDesktopGrantExpiresAtMs
                    || prevPosture != self.state.activeDesktopGrantPosture {
                    self.state.markDirty()
                    self.requestRender()
                }
            }
        }
    }

    /// Starts a 5s status timer ONLY while `state.desktopControlActive` is true; invalidates it
    /// immediately when inactive so 0Hz idle sleep is never broken.
    private func syncDesktopGrantStatusTimer() {
        guard !inHarnessMode && state.desktopControlActive else {
            desktopGrantSyncTimer?.invalidate()
            desktopGrantSyncTimer = nil
            return
        }
        guard desktopGrantSyncTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.state.desktopControlActive {
                self.syncDesktopGrantStatusTimer()
                return
            }
            self.syncDesktopGrantStatus()
        }
        timer.tolerance = 0.5
        desktopGrantSyncTimer = timer
    }

    private func currentOrbCenterGlobalQuartzPt() -> CGPoint {
        let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        let primaryHeight = primaryScreen?.frame.height ?? (window?.frame.maxY ?? 900)
        guard let win = window else {
            return CGPoint(x: (primaryScreen?.frame.midX ?? 600), y: primaryHeight - 64)
        }
        let winFrame = win.frame
        let winTopLeftCG = CGPoint(x: winFrame.minX, y: primaryHeight - winFrame.maxY)
        let localOrbPt: CGPoint = state.lastSkyOrbCenterPt
            ?? renderer.lastScene.map { CGPoint(x: $0.capsuleRectPt.minX + 22, y: $0.capsuleRectPt.midY) }
            ?? CGPoint(x: bounds.midX, y: max(40, bounds.height - 48))
        return CGPoint(x: winTopLeftCG.x + localOrbPt.x, y: winTopLeftCG.y + localOrbPt.y)
    }

    private func handleDesktopInkStrokeCompleted(
        snapshot: DesktopDeicticSnapshot,
        pointsGlobalPt: [CGPoint],
        boundsGlobalPt: CGRect
    ) {
        guard !inHarnessMode else { return }
        state.desktopInkDrawingActive = false
        desktopInkOverlay.setDrawingModeActive(false)

        let orbTargetPt = currentOrbCenterGlobalQuartzPt()
        desktopInkOverlay.absorbIntoOrb(targetOrbCenterGlobalPt: orbTargetPt)

        desktopInkCaptureGeneration &+= 1
        let captureGen = desktopInkCaptureGeneration
        let initiatingSessionId = state.activeSessionId
        let initiatingHostOrigin = client.originString
        let lightMode = state.lightModeTarget
        let observer = desktopInkObserver

        Task { [weak self] in
            let pngData = await observer.captureInkRegionPNG(
                strokeBoundsGlobalPt: boundsGlobalPt,
                strokePointsGlobalPt: pointsGlobalPt,
                lightMode: lightMode
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard self.desktopInkCaptureGeneration == captureGen,
                      self.state.activeSessionId == initiatingSessionId,
                      self.client.originString == initiatingHostOrigin else {
                    return
                }
                if let pngData, !pngData.isEmpty {
                    let safeBase = (snapshot.appName ?? "ink")
                        .lowercased()
                        .replacingOccurrences(of: "[^a-z0-9._-]+", with: "-", options: .regularExpression)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                    let fileName = (safeBase.isEmpty ? "liquid-ink" : "\(safeBase)-ink") + ".png"
                    switch AttachmentValidator.validateAndCreate(
                        name: fileName,
                        mimeType: "image/png",
                        data: pngData,
                        existing: self.state.pendingAttachments
                    ) {
                    case .success(let att):
                        self.addPendingAttachments([att], error: nil)
                        self.state.composerStatusNote = DesktopInkCropGeometry.statusNote(for: snapshot)
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.6
                    case .failure(let err):
                        self.state.composerStatusNote = err.localizedDescription
                        self.state.composerStatusExpiry = self.state.elapsedTime + 3.2
                    }
                } else if !CGPreflightScreenCaptureAccess() {
                    self.state.composerStatusNote = "Allow Screen Recording to attach Liquid Ink crops"
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.6
                } else {
                    self.state.composerStatusNote = DesktopInkCropGeometry.statusNote(for: snapshot)
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.2
                }

                // Bloom & focus the compact ambient composer bar so Oskar can immediately type or speak.
                if self.state.presentationMode == .osPlane && !self.state.isSummonedTarget {
                    self.state.ambientPointerHovering = true
                    self.state.syncAmbientPillSpring()
                }
                if !self.hasBlockingModalOpen {
                    self.controller.setFocus(.composer)
                }
                self.state.markDirty()
                self.requestRender()
            }
        }
    }

    func confirmBiometricApproval(reason: String, completion: @escaping (Bool) -> Void) {
        if inHarnessMode {
            completion(true)
            return
        }
        let context = LAContext()
        var authError: NSError?
        let policy: LAPolicy
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometricsOrWatch, error: &authError) {
            policy = .deviceOwnerAuthenticationWithBiometricsOrWatch
        } else if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) {
            policy = .deviceOwnerAuthentication
        } else {
            completion(false)
            return
        }
        final class CallbackBox: @unchecked Sendable {
            let fn: (Bool) -> Void
            init(_ fn: @escaping (Bool) -> Void) { self.fn = fn }
        }
        let box = CallbackBox(completion)
        context.evaluatePolicy(policy, localizedReason: reason) { success, _ in
            DispatchQueue.main.async {
                box.fn(success)
            }
        }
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

    func tryPasteAttachmentsFromGeneralPasteboard() -> Bool {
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
        if let resignObs = windowDidResignKeyObserver {
            NotificationCenter.default.removeObserver(resignObs)
            windowDidResignKeyObserver = nil
        }
        if let a11yObs = accessibilityDisplayOptionsObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(a11yObs)
            accessibilityDisplayOptionsObserver = nil
        }
        if let minObs = windowWillMiniaturizeObserver {
            NotificationCenter.default.removeObserver(minObs)
            windowWillMiniaturizeObserver = nil
        }
        if let deminObs = windowDidDeminiaturizeObserver {
            NotificationCenter.default.removeObserver(deminObs)
            windowDidDeminiaturizeObserver = nil
        }
        isWindowLiveResizing = false
        needsSynchronousResizeDraw = false
        pendingDrawableDrainSkip = false
        metalLayer.presentsWithTransaction = false
        metalLayer.maximumDrawableCount = 2

        guard let win = window else {
            spaceSurfaceController.detachWindow()
            caretBlinkTimer?.invalidate()
            caretBlinkTimer = nil
            cancelIdleMemoryReclaim()
            endAppNapOptOut()
            renderer.enterIdleMemoryReclaim()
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
            onInkHotkey: { [weak self] in
                guard let self, !self.inHarnessMode else { return }
                self.toggleDesktopInk()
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
                self.pendingDrawableDrainSkip = false
                self.renderer.timingRing.resetPresentedBaseline()
                self.ensureCaretBlinkTimerState()
                self.cancelIdleMemoryReclaim()
                self.endAppNapOptOut()
                self.renderer.enterIdleMemoryReclaim()
            } else {
                self.beginAppNapOptOutIfNeeded()
                self.ensureCaretBlinkTimerState()
                self.requestRender()
            }
        }

        windowWillMiniaturizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willMiniaturizeNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.inHarnessMode else { return }
            self.displayLink?.isPaused = true
            self.state.isDisplaySuspended = true
            self.pendingDrawableDrainSkip = false
            self.renderer.timingRing.resetPresentedBaseline()
            self.caretBlinkTimer?.invalidate()
            self.caretBlinkTimer = nil
            self.cancelIdleMemoryReclaim()
            self.endAppNapOptOut()
            self.renderer.enterIdleMemoryReclaim()
        }

        windowDidDeminiaturizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gpuErrorRecoveryTracker.resetRetryBudgetForRecovery()
                self.beginAppNapOptOutIfNeeded()
                self.caretBlinkStartTime = CACurrentMediaTime()
                self.ensureCaretBlinkTimerState()
                self.requestRender()
            }
        }

        windowDidBecomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.gpuErrorRecoveryTracker.resetRetryBudgetForRecovery()
                self.caretBlinkStartTime = CACurrentMediaTime()
                self.ensureCaretBlinkTimerState()
                self.requestRender()
            }
        }

        windowDidResignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.caretBlinkTimer?.invalidate()
            self.caretBlinkTimer = nil
            self.state.caretBlinkVisible = false
            self.state.pressedPointPt = nil
            self.state.markDirty()
            self.requestRender()
        }

        state.reduceMotionEnabled = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        state.reduceTransparencyEnabled = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        state.increaseContrastEnabled = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        accessibilityDisplayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.state.reduceMotionEnabled = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            self.state.reduceTransparencyEnabled = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            self.state.increaseContrastEnabled = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            self.state.markDirty()
            self.requestRender()
        }

        windowScreenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification,
            object: win,
            queue: .main
        ) { [weak self] _ in
            guard let self, let currentWindow = self.window else { return }
            if let displayKey = SpaceSurfaceController.displayKey(for: currentWindow.screen ?? NSScreen.main) {
                self.state.setActiveDisplayKey(displayKey, restoreSavedAnchor: !self.state.isDraggingAmbientCapsule)
            }
            if !self.isMovingOverlayAcrossDisplays {
                self.startDisplayLink()
                self.refreshDesktopSelfImmunityCacheOnMain()
            }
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
            self?.refreshDesktopSelfImmunityCacheOnMain()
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
        beginAppNapOptOutIfNeeded()
        startDisplayLink()
        startMenuBarClockTimer()
    }

    private func beginAppNapOptOutIfNeeded() {
        guard !inHarnessMode, appNapActivityToken == nil else { return }
        appNapActivityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Superspace 120Hz interactive Metal UI"
        )
    }

    private func endAppNapOptOut() {
        if let token = appNapActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            appNapActivityToken = nil
        }
    }

    private func cancelIdleMemoryReclaim() {
        idleReclaimWorkItem?.cancel()
        idleReclaimWorkItem = nil
    }

    private func scheduleIdleMemoryReclaim() {
        guard !inHarnessMode else { return }
        idleReclaimWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.state.isDisplaySuspended, self.displayLink?.isPaused == true else { return }
            self.endAppNapOptOut()
            self.renderer.enterIdleMemoryReclaim()
        }
        idleReclaimWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    override func viewDidHide() {
        super.viewDidHide()
        guard !inHarnessMode else { return }
        displayLink?.isPaused = true
        state.isDisplaySuspended = true
        pendingDrawableDrainSkip = false
        renderer.timingRing.resetPresentedBaseline()
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        cancelIdleMemoryReclaim()
        endAppNapOptOut()
        renderer.enterIdleMemoryReclaim()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        beginAppNapOptOutIfNeeded()
        requestRender()
    }

    /// Completes OS Space / DisplayLink activation cleanly AFTER `NSWindow` is ordered on screen.
    func activateAfterLaunch() {
        spaceSurfaceController.sync(state: state, scene: renderer.lastScene, inHarnessMode: inHarnessMode)
        refreshDesktopSelfImmunityCacheOnMain()
        if displayLink == nil {
            startDisplayLink()
        } else {
            displayLink?.isPaused = false
            state.isDisplaySuspended = false
        }
        state.markDirty()
        requestRender()
        if !inHarnessMode && !hasActivated {
            hasActivated = true
            state.affectDirector.prewarm()
            syncHoldToTalkMonitors()
            syncWakeWordStandby()
            syncFiveFingerGestureController()
            startClientDeviceHeartbeatLoop()
            desktopInterruptGuard.start()
            desktopBridgeClient?.start()
            appUpdater.cleanupPreviousBackupIfHealthy()
            appUpdater.syncAutoCheckSchedule(enabled: state.autoCheckUpdates, inHarnessMode: inHarnessMode)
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
    private func syncMetalLayerGeometry(preferredScale: CGFloat? = nil) -> (sizePt: CGSize, scale: CGFloat, pxW: Int, pxH: Int) {
        let validPreferredScale = preferredScale.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let scale = backingScaleOverride ?? validPreferredScale ?? window?.backingScaleFactor ?? metalLayer.contentsScale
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
        state.isLiveResizing = true
        cancelIdleMemoryReclaim()
        if !inHarnessMode {
            metalLayer.maximumDrawableCount = 3
            metalLayer.presentsWithTransaction = true
        }
    }

    private func endLiveResize() {
        let wasResizing = isWindowLiveResizing || metalLayer.presentsWithTransaction
        isWindowLiveResizing = false
        state.isLiveResizing = false
        metalLayer.presentsWithTransaction = false
        metalLayer.maximumDrawableCount = 2
        guard wasResizing else { return }
        syncMetalLayerGeometry()
        renderer.trimOversizedTargets(
            currentPxW: max(4, Int(metalLayer.drawableSize.width.rounded())),
            currentPxH: max(4, Int(metalLayer.drawableSize.height.rounded()))
        )
        renderer.timingRing.resetPresentedBaseline()
        preSizeOSRForTargetLayout(immediate: true)
        syncAppWindowTargetSize()
        let chatH = chatViewportHeightPt()
        if chatH > 40 {
            let prewarm = renderer.chatVirtualizer.prewarmAroundViewport(
                viewportHeight: chatH,
                scrollYFromBottom: Float(state.threadScrollY),
                overscan: 640
            )
            if let anchored = prewarm.anchoredScrollY {
                state.threadScrollY = Double(anchored)
                state.scrollSpring.snap(to: Double(anchored))
            }
        }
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

    /// Atomically synchronizes `contentsScale` + `drawableSize` and presents a matching-scale
    /// drawable inside the exact same `CATransaction` so WindowServer never composites an
    /// old-scale IOSurface at the new `contentsScale` (eliminating the 1-frame 2x/0.5x flash
    /// when dragging across mixed-DPI displays).
    @discardableResult
    private func presentScaleChangeAtomically(
        now: CFTimeInterval = CACurrentMediaTime(),
        preferredScale: CGFloat? = nil
    ) -> Bool {
        cancelIdleMemoryReclaim()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if metalLayer.maximumDrawableCount < 3 {
            metalLayer.maximumDrawableCount = 3
        }
        metalLayer.presentsWithTransaction = true
        syncMetalLayerGeometry(preferredScale: preferredScale)
        let presented = renderSingleFrame(now: now, synchronousTransaction: true, preferredScale: preferredScale)
        CATransaction.commit()
        syncPresentRestoreGen &+= 1
        let restoreGen = syncPresentRestoreGen
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.syncPresentRestoreGen == restoreGen,
                  !self.isWindowLiveResizing,
                  !self.inLiveResize else { return }
            self.metalLayer.presentsWithTransaction = false
            self.metalLayer.maximumDrawableCount = 2
        }
        return presented
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard window != nil else { return }
        if !inHarnessMode && !isMovingOverlayAcrossDisplays && bounds.width >= 1 && bounds.height >= 1 {
            let presented = presentScaleChangeAtomically()
            if presented {
                needsSynchronousResizeDraw = false
            } else {
                needsSynchronousResizeDraw = true
                needsDisplay = true
            }
        } else {
            syncMetalLayerGeometry()
        }
        preSizeOSRForTargetLayout(immediate: true)
        syncAppWindowTargetSize()
        invalidateIMECoordinatesIfComposing()
        state.markDirty()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let oldSize = frame.size
        super.setFrameSize(newSize)
        let targetScale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        let scaleChanged = abs(metalLayer.contentsScale - targetScale) > 0.0001
        if scaleChanged && !inHarnessMode && !isMovingOverlayAcrossDisplays && window != nil && newSize.width >= 1 && newSize.height >= 1 {
            _ = presentScaleChangeAtomically()
        } else {
            syncMetalLayerGeometry()
        }
        let sizeChanged = abs(newSize.width - oldSize.width) > 0.01 || abs(newSize.height - oldSize.height) > 0.01
        if sizeChanged && !scaleChanged && !inHarnessMode && !isMovingOverlayAcrossDisplays && window != nil && newSize.width >= 1 && newSize.height >= 1 {
            needsSynchronousResizeDraw = true
            needsDisplay = true
        }
        if sizeChanged {
            invalidateIMECoordinatesIfComposing()
        }
        let resizingLive = isWindowLiveResizing || inLiveResize
        preSizeOSRForTargetLayout(immediate: !resizingLive)
        syncAppWindowTargetSize()
        if !isMovingOverlayAcrossDisplays {
            refreshDesktopSelfImmunityCacheOnMain()
        }
        state.markDirty()
    }

    override func layout() {
        super.layout()
        let targetScale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        let scaleChanged = abs(metalLayer.contentsScale - targetScale) > 0.0001
        if scaleChanged && !inHarnessMode && !isMovingOverlayAcrossDisplays && window != nil && bounds.width >= 1 && bounds.height >= 1 {
            _ = presentScaleChangeAtomically()
        } else {
            syncMetalLayerGeometry()
        }
    }

    override func updateLayer() {
        guard !inHarnessMode, window != nil, bounds.width >= 1, bounds.height >= 1 else { return }
        let resizingLive = isWindowLiveResizing || inLiveResize
        guard resizingLive || needsSynchronousResizeDraw else { return }
        needsSynchronousResizeDraw = false
        _ = presentScaleChangeAtomically()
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

    @discardableResult
    private func refreshDesktopSelfImmunityCacheOnMain(scene explicitScene: RenderScene? = nil) -> DesktopSelfImmunitySnapshot {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let snapshot: DesktopSelfImmunitySnapshot
        if let win = self.window, win.isVisible {
            let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
            let primaryMaxY = primaryScreen?.frame.maxY ?? win.frame.maxY
            let winFrame = win.frame
            let winTopLeftCG = CGPoint(x: winFrame.minX, y: primaryMaxY - winFrame.maxY)

            func viewTopLeftToCGScreen(_ rectPt: CGRect) -> CGRect {
                CGRect(
                    x: winTopLeftCG.x + rectPt.origin.x,
                    y: winTopLeftCG.y + rectPt.origin.y,
                    width: rectPt.size.width,
                    height: rectPt.size.height
                )
            }

            let scene = explicitScene ?? self.renderer.lastScene
            let ambientCG = (scene?.ambientInteractiveRectsPt ?? []).map(viewTopLeftToCGScreen)
            let approvalCG: [CGRect] = scene?.approvalCardRectPt.map { [viewTopLeftToCGScreen($0)] } ?? []
            // Only protect the standard `.window` frame; NEVER block full `.osPlane` `screen.frame`.
            let standardFrameCG: CGRect? = (self.state.presentationMode == .window)
                ? CGRect(origin: winTopLeftCG, size: winFrame.size)
                : nil

            snapshot = DesktopSelfImmunitySnapshot(
                ownPid: ownPid,
                ambientInteractiveRectsPt: ambientCG,
                approvalCardRectsPt: approvalCG,
                visibleStandardWindowFramePt: standardFrameCG
            )
        } else {
            snapshot = DesktopSelfImmunitySnapshot(
                ownPid: ownPid,
                ambientInteractiveRectsPt: [],
                approvalCardRectsPt: [],
                visibleStandardWindowFramePt: nil
            )
        }
        desktopSelfImmunityLock.withLock {
            cachedDesktopSelfImmunitySnapshot = snapshot
        }
        return snapshot
    }

    /// Returns Superspace's latest self-immunity geometry in `<1µs` off-main using the lock-protected
    /// render/window cache — NEVER calls `DispatchQueue.main.sync` during paced pointer moves/drags!
    private func currentDesktopSelfImmunitySnapshot() -> DesktopSelfImmunitySnapshot {
        if Thread.isMainThread {
            return refreshDesktopSelfImmunityCacheOnMain()
        }
        return desktopSelfImmunityLock.withLock { cachedDesktopSelfImmunitySnapshot }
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
        if let resignObs = windowDidResignKeyObserver {
            NotificationCenter.default.removeObserver(resignObs)
            windowDidResignKeyObserver = nil
        }
        if let a11yObs = accessibilityDisplayOptionsObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(a11yObs)
            accessibilityDisplayOptionsObserver = nil
        }
        if let minObs = windowWillMiniaturizeObserver {
            NotificationCenter.default.removeObserver(minObs)
            windowWillMiniaturizeObserver = nil
        }
        if let deminObs = windowDidDeminiaturizeObserver {
            NotificationCenter.default.removeObserver(deminObs)
            windowDidDeminiaturizeObserver = nil
        }
        isWindowLiveResizing = false
        needsSynchronousResizeDraw = false
        pendingDrawableDrainSkip = false
        metalLayer.presentsWithTransaction = false
        metalLayer.maximumDrawableCount = 2
        caretBlinkTimer?.invalidate()
        caretBlinkTimer = nil
        cancelIdleMemoryReclaim()
        endAppNapOptOut()
        renderer.enterIdleMemoryReclaim()
        menuBarHideTimer?.invalidate()
        menuBarHideTimer = nil
        menuBarClockTimer?.invalidate()
        menuBarClockTimer = nil
        clientHeartbeatTimer?.invalidate()
        clientHeartbeatTimer = nil
        desktopGrantSyncTimer?.invalidate()
        desktopGrantSyncTimer = nil
        desktopBridgeClient?.stop()
        desktopInterruptGuard.stop()
        desktopCalloutOverlay.dismissAll(animated: false)
        desktopAriCursor.hide(animated: false)
        desktopInkOverlay.clear(animated: false)
        permissionCoachWindow?.close()
        permissionCoachWindow = nil
        appUpdater.shutdown()
        spaceSurfaceController.shutdown()
        stopDisplayLink()
        attentionNotifier.clearBadge()
        teardownHoldToTalkMonitors()
        cancelVoiceModeTimers()
        desktopPilotSessionGen &+= 1
        desktopPilotVoice.stop()
        desktopPilotCommitTask?.cancel()
        desktopPilotCommitTask = nil
        desktopFastCU.resetUtteranceCursor()
        state.desktopPilotActive = false
        desktopInterruptGuard.setDesktopPilotActive(false)
        syncLocalMotorContextGate()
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

    private var isHiddenOrOccludedForSuspension: Bool {
        guard !inHarnessMode else { return false }
        if isHiddenOrHasHiddenAncestor { return true }
        guard let win = window else { return true }
        if win.isMiniaturized { return true }
        let isOSSpaceOverlay = (state.presentationMode == .osPlane)
        return isWindowOccluded && !isOSSpaceOverlay
    }

    /// Wakes the 120Hz ProMotion `CADisplayLink` in `<1ms` whenever user input, SSE state,
    /// PTY output, resize, or a new Chromium `IOSurface` frame arrives.
    /// When `immediateWake` is `true` after waking from `0Hz` idle, submits one frame immediately
    /// instead of waiting up to one full vsync for the next `CADisplayLink` callback.
    /// Unified interactive geometry publication/clear path across normal frames, recovery completions,
    /// rollbacks, and fail-closed GPU error clears so hit-testing, SwiftUI preview sizing, click-through
    /// rects, desktop self-immunity, and accessibility state stay 100% consistent.
    private func applyPresentedSceneGeometry(_ scene: RenderScene?) {
        if let scene {
            renderer.commitPresentedScene(scene)
            if state.companionSlots.contains(.swiftui) {
                syncSwiftUISizeAndAppearance()
            }
            spaceSurfaceController.sync(state: state, scene: scene, inHarnessMode: inHarnessMode)
            _ = refreshDesktopSelfImmunityCacheOnMain(scene: scene)
            accessibilityBridge.syncNotifications(for: scene)
        } else {
            renderer.clearPresentedScene()
            spaceSurfaceController.sync(state: state, scene: nil, inHarnessMode: inHarnessMode)
            _ = refreshDesktopSelfImmunityCacheOnMain(scene: nil)
            accessibilityBridge.clearPresentedAccessibilityState()
        }
    }

    func requestRender(immediateWake: Bool = false) {
        let wake = { [weak self] in
            guard let self else { return }
            self.syncLocalMotorContextGate()
            // Do not undo idle reclamation or reacquire latency-critical App Nap exemption
            // when background PTY/SSE updates arrive while the window is hidden, occluded, miniaturized,
            // or paused after exhausting live GPU error retries.
            if self.isHiddenOrOccludedForSuspension || (self.gpuErrorRecoveryTracker.isRetryExhausted && !self.inHarnessMode) {
                return
            }
            self.cancelIdleMemoryReclaim()
            self.beginAppNapOptOutIfNeeded()
            guard let link = self.displayLink else {
                if self.window != nil {
                    self.startDisplayLink()
                }
                return
            }
            if link.isPaused {
                link.isPaused = false
                self.state.isDisplaySuspended = false
                self.pendingDrawableDrainSkip = false
                self.lastFrameTimestamp = CACurrentMediaTime()
                self.justWokeFromIdle = true
                self.needsImmediateColdWakeSubmit = true
            }
            if immediateWake && self.needsImmediateColdWakeSubmit
                && self.window != nil
                && !self.isRenderingFrame
                && !self.isWindowLiveResizing
                && !self.inLiveResize
                && !self.metalLayer.presentsWithTransaction
                && !self.inHarnessMode
                && self.bounds.width >= 1 && self.bounds.height >= 1 {
                self.needsImmediateColdWakeSubmit = false
                _ = self.renderSingleFrame(now: CACurrentMediaTime(), synchronousTransaction: false)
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
        needsImmediateColdWakeSubmit = false
        if pendingDrawableDrainSkip {
            pendingDrawableDrainSkip = false
            return
        }
        let now = CACurrentMediaTime()
        let targetScale = backingScaleOverride ?? window?.backingScaleFactor ?? metalLayer.contentsScale
        let scaleChanged = abs(metalLayer.contentsScale - targetScale) > 0.0001
        if scaleChanged && !inHarnessMode && bounds.width >= 1 && bounds.height >= 1 {
            _ = presentScaleChangeAtomically(now: now)
            return
        }
        let geom = syncMetalLayerGeometry()
        // If `viewDidChangeBackingProperties()` or `updateLayer()` just presented an exact synchronous
        // transaction frame for this pixel size, skip a redundant duplicate encode on the same tick.
        if !inHarnessMode && onTick == nil
            && lastSynchronousResizeSizePx == (geom.pxW, geom.pxH)
            && (now - lastSynchronousRenderTime) < 0.008 {
            return
        }
        _ = renderSingleFrame(now: now, synchronousTransaction: metalLayer.presentsWithTransaction)
    }

    @discardableResult
    private func renderSingleFrame(
        now: CFTimeInterval,
        synchronousTransaction: Bool,
        preferredScale: CGFloat? = nil
    ) -> Bool {
        guard !isRenderingFrame else { return false }
        // Halt CPU scene prep & automatic GPU submissions immediately once persistent command buffer
        // errors exhaust the retry budget until a deliberate recovery trigger resets the budget.
        if gpuErrorRecoveryTracker.isRetryExhausted && !inHarnessMode {
            displayLink?.isPaused = true
            state.isDisplaySuspended = true
            return false
        }
        isRenderingFrame = true
        defer { isRenderingFrame = false }
        renderer.beginFrame()
        renderer.timingRing.drainPendingMetrics(
            onInterval: { state.recordPresentedInterval($0) },
            onGpuTime: { state.recordGpuTime($0) }
        )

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

        let geom = syncMetalLayerGeometry(preferredScale: preferredScale)
        let sizePt = geom.sizePt
        let scale = geom.scale

        // Settle caret visibility BEFORE building scene geometry so a settling frame never suspends
        // to 0 Hz with a hidden caret stuck on screen.
        ensureCaretBlinkTimerState()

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
            selectionDragUpdatePt: didAutoScrollSelection ? lastTextSelectionDragPt : nil,
            publishScene: false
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
                selectionDragUpdatePt: didAutoScrollSelection ? lastTextSelectionDragPt : nil,
                publishScene: false
            )
        }
        if didAutoScrollSelection {
            renderer.selection.updateSelection(at: lastTextSelectionDragPt, atlas: renderer.atlas)
        }

        // Sync layout-derived scroll bounds & pure-Metal composer metrics BEFORE GPU encode.
        // Strictly defer `commitPresentedScene`, AX notifications, interactive geometry publication
        // (`spaceSurfaceController`, desktop self-immunity), and SwiftUI preview sizing until `presented == true`
        // so skipped frames never cause ghost-click, click-through, or AX desync (ZeroKit v0.3.0).
        state.applyScrollMetrics(from: scene)
        let curFocusedSecondary = activeFocusedSecondaryFieldID()
        ensureCaretBlinkTimerState()
        if state.composerFocused != lastAXComposerFocused {
            lastAXComposerFocused = state.composerFocused
            state.noteComposerFocusChanged(focused: state.composerFocused)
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
        desktopCalloutOverlay.setLightMode(state.lightModeTarget)
        desktopAriCursor.setLightMode(state.lightModeTarget)
        desktopInkOverlay.setLightMode(state.lightModeTarget)
        permissionCoachWindow?.setLightMode(state.lightModeTarget)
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
        let expectedVsyncMs: Double = {
            if let screen = window?.screen ?? NSScreen.main {
                let maxFps = max(60, screen.maximumFramesPerSecond)
                return 1000.0 / Double(maxFps)
            }
            return 8.333
        }()
        let willSuspendTo0Hz = !inHarnessMode && !pinchActive && !isWindowLiveResizing && !inLiveResize && !didAutoScrollSelection && state.canSuspendTo0Hz
        var drawableWaitMs: Double = 0
        let presented: Bool = autoreleasepool {
            let tDrawable0 = CACurrentMediaTime()
            guard let drawable = metalLayer.nextDrawable() else { return false }
            drawableWaitMs = (CACurrentMediaTime() - tDrawable0) * 1000.0
            return renderer.encode(
                scene: scene,
                state: state,
                drawable: drawable,
                captureToPNGPath: capturePath,
                appWindowProvider: appWindowBridge,
                presentsWithTransaction: synchronousTransaction,
                drawableWaitMs: drawableWaitMs,
                expectedVsyncMs: expectedVsyncMs,
                isIdleFinalFrame: willSuspendTo0Hz
            )
        }

        if presented {
            let deferPublish = gpuErrorRecoveryTracker.shouldDeferUnconfirmedScenePublication
            gpuErrorRecoveryTracker.recordSubmitted(
                submissionID: renderer.lastSubmittedZeroKitSubmissionID,
                scene: scene,
                modalEpoch: state.modalInstanceEpoch,
                deferredPublication: deferPublish
            )
            if !deferPublish {
                applyPresentedSceneGeometry(scene)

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
            }
        } else {
            // Keep dirty so the next vsync retries presentation instead of stalling on a stale frame.
            state.markDirty()
        }

        // Drawable-queue drain recovery: if `nextDrawable()` stalled > 0.5*vsync while frame work
        // was fast (< 0.7*vsync), skip 1 display-link tick to drain the 2-drawable queue immediately.
        if presented && !synchronousTransaction && !inHarnessMode {
            let vsyncMs: Double = {
                if let screen = window?.screen ?? NSScreen.main, screen.maximumFramesPerSecond > 0 {
                    return 1000.0 / Double(screen.maximumFramesPerSecond)
                }
                return 8.333
            }()
            let gpuSnap = renderer.latestGpuTimingSnapshot()
            let frameWorkMs = renderer.lastCpuEncodeMs + (gpuSnap.valid ? gpuSnap.gpuMs : 0.0)
            if drawableWaitMs > (0.5 * vsyncMs) && frameWorkMs < (0.7 * vsyncMs) {
                pendingDrawableDrainSkip = true
            }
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

        // True damage-driven 0Hz idle suspension when settled and calm (strictly gated on `presented == true`).
        if presented && willSuspendTo0Hz {
            displayLink?.isPaused = true
            state.isDisplaySuspended = true
            pendingDrawableDrainSkip = false
            state.idleSuspensionCount += 1
            scheduleIdleMemoryReclaim()
        }
        return presented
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
        if state.pressedPointPt != nil {
            state.pressedPointPt = nil
            state.markDirty()
        }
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

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        isCollapsedAmbientSky ? true : super.acceptsFirstMouse(for: event)
    }

    override func mouseDragged(with event: NSEvent) {
        if hasMarkedText(), inputContext?.handleEvent(event) == true {
            return
        }
        state.noteUserInput()
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if state.pressedPointPt != nil {
            state.pressedPointPt = pt
        }
        if ambientDragArmed {
            if !ambientDragMoved && hypot(pt.x - ambientDragDownPt.x, pt.y - ambientDragDownPt.y) >= 4.5 {
                ambientDragMoved = true
                ambientDragDeferredAction = nil
                ambientDragFocusComposerOnTap = false
                if state.ambientOrbMode != .alwaysBar {
                    state.isRepositioningAmbientOrb = true
                    state.ambientPointerHovering = false
                    if state.composerFocused && state.composerEditor.isEmpty {
                        controller.setFocus(.none)
                    }
                    ambientDragCenterOffset = .zero
                    state.syncAmbientPillSpring()
                }
                NSCursor.closedHand.set()
            }
            if ambientDragMoved {
                var targetScreenForMove: NSScreen? = nil
                var activeFrameAppKit: CGRect = window?.screen?.frame ?? window?.frame ?? bounds
                var activeVisibleFrameAppKit: CGRect = window?.screen?.visibleFrame ?? activeFrameAppKit
                var activeSafeArea = state.safeArea
                var localPt = pt

                if let win = self.window, !inHarnessMode, state.presentationMode == .osPlane {
                    let globalPt = NSEvent.mouseLocation
                    let resolvedScreens = SpaceSurfaceController.resolveScreenDescriptors(from: NSScreen.screens)
                    if !resolvedScreens.isEmpty {
                        let screenSpace = DesktopScreenSpace(screens: resolvedScreens.map(\.descriptor))
                        let currentDisplayKey = SpaceSurfaceController.displayKey(for: win.screen) ?? state.activeDisplayKey
                        if let dragTarget = screenSpace.resolveAmbientDragTarget(
                            globalAppKitPt: globalPt,
                            currentScreenID: currentDisplayKey.isEmpty ? nil : currentDisplayKey
                        ),
                           let matched = resolvedScreens.first(where: { $0.descriptor.id == dragTarget.screen.id }) {
                            let targetScreen = matched.screen
                            activeFrameAppKit = targetScreen.frame
                            activeVisibleFrameAppKit = targetScreen.visibleFrame
                            localPt = dragTarget.localFlippedPoint
                            if dragTarget.didCrossDisplay || !win.frame.equalTo(targetScreen.frame) {
                                targetScreenForMove = targetScreen
                                activeSafeArea = SpaceSurfaceController.computeSafeArea(
                                    for: targetScreen,
                                    windowFrame: targetScreen.frame
                                )
                            }
                        } else {
                            localPt = DesktopScreenSpace.appKitPointToFlippedLocal(globalPt, in: win.frame)
                        }
                    } else {
                        localPt = DesktopScreenSpace.appKitPointToFlippedLocal(globalPt, in: win.frame)
                    }
                }

                let viewportSize = activeFrameAppKit.size
                let dragCapSize: CGSize = (state.ambientOrbMode != .alwaysBar)
                    ? CGSize(width: 44, height: 44)
                    : CGSize(
                        width: min(320, max(44, viewportSize.width - 48)),
                        height: renderer.lastScene?.capsuleRectPt.height ?? 44
                    )
                let snapResult = ambientMagneticSnapTracker.update(
                    localFlippedPt: localPt,
                    screenFrame: activeFrameAppKit,
                    visibleFrame: activeVisibleFrameAppKit,
                    capsuleSize: dragCapSize,
                    centerOffset: ambientDragCenterOffset,
                    safeAreaTop: CGFloat(activeSafeArea.top),
                    safeAreaBottom: CGFloat(activeSafeArea.bottom),
                    now: CACurrentMediaTime()
                )
                let anchor = snapResult.normalizedAnchor
                if snapResult.shouldTriggerHaptic && !inHarnessMode {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
                // Update live anchor WITHOUT mutating `ambientOrbPositionsByDisplay` mid-drag
                // so crossing Display A -> Display B never clobbers Display A's saved position.
                state.setLiveAmbientAnchor(normX: anchor.x, normY: anchor.y)

                if let targetScreen = targetScreenForMove, let win = self.window {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    isMovingOverlayAcrossDisplays = true
                    let moved = spaceSurfaceController.moveOverlayToScreen(targetScreen, window: win, state: state)
                    isMovingOverlayAcrossDisplays = false
                    if moved {
                        let presented = presentScaleChangeAtomically(preferredScale: targetScreen.backingScaleFactor)
                        if !presented {
                            syncMetalLayerGeometry(preferredScale: targetScreen.backingScaleFactor)
                        }
                    }
                    CATransaction.commit()
                    if moved {
                        startDisplayLink()
                        refreshDesktopSelfImmunityCacheOnMain()
                    }
                }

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
        if hasMarkedText(), inputContext?.handleEvent(event) == true {
            return
        }
        defer {
            if needsImmediateColdWakeSubmit {
                requestRender(immediateWake: true)
            }
        }
        discardIMEIfNeeded()
        state.noteUserInput()
        caretBlinkStartTime = CACurrentMediaTime()
        state.clearKeyboardFocus()
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        state.pressedPointPt = pt

        // Modal sheets (`⌘N` / `⌘P` / `⌘G`) capture all clicks until dismissed
        if state.newSessionSheet.isOpen || state.pairHostSheet.isOpen || state.goalLauncherSheet.isOpen {
            if let region = topHitRegion(at: pt), case .modalSheetAction(let action) = region.action {
                guard region.isEnabled else { return }
                if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: region.action) {
                    return
                }
                handleModalSheetAction(action)
            } else {
                controller.dismissActiveOverlay()
            }
            return
        }

        let paletteRect = renderer.lastScene?.commandPaletteRectPt ?? .zero

        // Collapsed Ambient Floating Sky: allow dragging the floating orb, mini chat bar, or collapsed Voice Mode bar
        // anywhere across the desktop while preserving crisp single-tap clicks (summon / orb tap / focus composer).
        if isCollapsedAmbientSky,
           !renderer.commandPalette.isOpen,
           let capRect = renderer.lastScene?.capsuleRectPt,
           capRect.insetBy(dx: -8, dy: -8).contains(pt) {
            spaceSurfaceController.capturePreviousAppForFloatingOverlay()
            let region = topHitRegion(at: pt)
            let isExplicitButton = isAmbientExplicitActionButton(hit: region, capsuleRect: capRect)
            let isEditingExistingDraft: Bool = {
                guard let region, case .focusComposer = region.action else { return false }
                return !state.voiceModeActive && !state.composerEditor.isEmpty
            }()
            if !isExplicitButton && !isEditingExistingDraft {
                spaceSurfaceController.cancelPendingAmbientHoverIntent(suppressUntilExit: false)
                ambientMagneticSnapTracker.reset()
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

        let docReviewActive = KeyboardFocusNavigator.activeScope(state: state, commandPalette: renderer.commandPalette) == .documentReview
        if let scene = renderer.lastScene {
            // Dismiss live `@` mention autocomplete popover cleanly when clicking outside both the popup and composer capsule.
            if state.isMentionPopupEffectivelyVisible {
                let inPopup = scene.mentionPopupRectPt?.contains(pt) ?? false
                let inComposer = scene.capsuleRectPt.contains(pt) || scene.composerRectPt.contains(pt)
                if !inPopup && !inComposer {
                    controller.dismissMentionPopup()
                }
            }
            switch scene.resolveScopedClick(
                at: pt,
                commandPaletteOpen: renderer.commandPalette.isOpen,
                documentReviewActive: docReviewActive
            ) {
            case .interceptedByOverlay(_, let dismissesOverlay):
                if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: nil) {
                    return
                }
                if dismissesOverlay {
                    controller.dismissActiveOverlay()
                }
                return

            case .none:
                break

            case .hit(_, let region):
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
                    return
                }

                guard region.isEnabled else { return }

                if docReviewActive {
                    if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: region.action) {
                        return
                    }
                    pendingInlineClickAction = nil
                    controller.handle(action: region.action)
                    return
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
                    composerSelectionDragging = true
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
            case .resumeFlowGoal, .continueFlowGoal, .stopFlowGoal:
                pendingInlineClickAction = nil
                guard event.clickCount <= 1 else { return }
                updatePreviewIntent(forAction: region.action)
                controller.handle(action: region.action)
                return
            case .workSurfaceAction(let workAct) where workAct.isMutatingAction:
                pendingInlineClickAction = nil
                guard event.clickCount <= 1 else { return }
                updatePreviewIntent(forAction: region.action)
                controller.handle(action: region.action)
                return
            case .workSurfaceAction(.openWorkDetail(let wid)),
                 .workSurfaceAction(.selectWorkItem(let wid)):
                pendingInlineClickAction = nil
                forceTouchTargetWorkId = wid
                forceTouchPressedWorkRowHadDetailBefore = (state.activeWorkDetailId != nil)
                updatePreviewIntent(forAction: region.action)
                controller.handle(action: region.action)
                return
            default:
                pendingInlineClickAction = nil
                updatePreviewIntent(forAction: region.action)
                controller.handle(action: region.action)
                return
            }
            }
        }

        if renderer.commandPalette.isOpen {
            if handleSecondaryTextFieldClickIfHit(at: pt, event: event, regionAction: nil) {
                return
            }
            if !paletteRect.contains(pt) {
                controller.dismissActiveOverlay()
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
        state.pressedPointPt = nil
        if hasMarkedText(), inputContext?.handleEvent(event) == true {
            return
        }
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        forceTouchLatch.reset()
        forceTouchTargetWorkId = nil
        forceTouchPressedWorkRowHadDetailBefore = false
        if ambientDragArmed {
            let didMove = ambientDragMoved
            let deferredAction = ambientDragDeferredAction
            let focusComposer = ambientDragFocusComposerOnTap
            ambientDragArmed = false
            ambientDragMoved = false
            ambientDragDeferredAction = nil
            ambientDragFocusComposerOnTap = false
            ambientMagneticSnapTracker.reset()
            state.isDraggingAmbientCapsule = false
            state.isRepositioningAmbientOrb = false
            NSCursor.arrow.set()
            if didMove {
                if let win = self.window,
                   let finalDisplayKey = SpaceSurfaceController.displayKey(for: win.screen ?? NSScreen.main) {
                    state.setActiveDisplayKey(finalDisplayKey, restoreSavedAnchor: false)
                }
                if let nx = state.ambientAnchorNormX, let ny = state.ambientAnchorNormY {
                    state.commitAmbientAnchor(normX: nx, normY: ny)
                } else if !state.activeDisplayKey.isEmpty {
                    state.lastAmbientDisplayKey = state.activeDisplayKey
                }
                spaceSurfaceController.cancelPendingAmbientHoverIntent(suppressUntilExit: true)
                state.syncAmbientPillSpring()
                state.currentPreferences.save(to: controller.preferencesURL)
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
        if isCollapsedAmbientSky,
           !renderer.commandPalette.isOpen,
           let capRect = renderer.lastScene?.capsuleRectPt,
           capRect.insetBy(dx: -8, dy: -8).contains(pt) {
            spaceSurfaceController.cancelPendingAmbientHoverIntent(suppressUntilExit: false)
            presentAmbientOrbContextMenu(event: event)
            return
        }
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
           !state.goalLauncherSheet.isOpen,
           !renderer.commandPalette.isOpen,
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

    private func presentAmbientOrbContextMenu(event: NSEvent) {
        let menu = NSMenu(title: "Floating Desktop Orb")
        menu.autoenablesItems = false

        if state.desktopControlActive {
            let stopTitle = state.formattedDesktopGrantBadge().map { "Stop Desktop Control (\($0))" } ?? "Stop Desktop Control"
            let stopDesktopItem = NSMenuItem(title: stopTitle, action: #selector(contextMenuStopDesktopControl(_:)), keyEquivalent: "")
            stopDesktopItem.target = self
            menu.addItem(stopDesktopItem)
            menu.addItem(.separator())
        }

        let openSpaceItem = NSMenuItem(title: "Open Space", action: #selector(contextMenuOpenSpace(_:)), keyEquivalent: "")
        openSpaceItem.target = self
        menu.addItem(openSpaceItem)

        let pilotTitle = state.desktopPilotActive ? "Exit Desktop Pilot" : "Start Desktop Pilot"
        let pilotItem = NSMenuItem(title: pilotTitle, action: #selector(contextMenuToggleDesktopPilot(_:)), keyEquivalent: "")
        pilotItem.target = self
        pilotItem.state = state.desktopPilotActive ? .on : .off
        menu.addItem(pilotItem)

        menu.addItem(.separator())

        let drawInkItem = NSMenuItem(title: "Draw Liquid Ink", action: #selector(contextMenuToggleDesktopInk(_:)), keyEquivalent: "")
        drawInkItem.target = self
        drawInkItem.state = desktopInkOverlay.isDrawingModeActive ? .on : .off
        menu.addItem(drawInkItem)

        let grantFrontmostItem = NSMenuItem(title: "Grant Frontmost App (15m)", action: #selector(contextMenuGrantFrontmostApp(_:)), keyEquivalent: "")
        grantFrontmostItem.target = self
        grantFrontmostItem.isEnabled = (state.activeSessionId?.isEmpty == false)
        menu.addItem(grantFrontmostItem)

        let permissionsItem = NSMenuItem(title: "Desktop Permissions…", action: #selector(contextMenuOpenDesktopPermissions(_:)), keyEquivalent: "")
        permissionsItem.target = self
        menu.addItem(permissionsItem)

        menu.addItem(.separator())

        let orbOnlyItem = NSMenuItem(title: "Orb Only", action: #selector(contextMenuSetAmbientOrbOnly(_:)), keyEquivalent: "")
        orbOnlyItem.target = self
        orbOnlyItem.state = (state.ambientOrbMode == .orbOnly) ? .on : .off
        menu.addItem(orbOnlyItem)

        let autoTuckItem = NSMenuItem(title: "Auto-Tuck Bar", action: #selector(contextMenuSetAmbientAutoTuck(_:)), keyEquivalent: "")
        autoTuckItem.target = self
        autoTuckItem.state = (state.ambientOrbMode == .autoTuck) ? .on : .off
        menu.addItem(autoTuckItem)

        let alwaysBarItem = NSMenuItem(title: "Always Show Bar", action: #selector(contextMenuSetAmbientAlwaysBar(_:)), keyEquivalent: "")
        alwaysBarItem.target = self
        alwaysBarItem.state = (state.ambientOrbMode == .alwaysBar) ? .on : .off
        menu.addItem(alwaysBarItem)

        menu.addItem(.separator())

        let clipboardItem = NSMenuItem(title: "Stage Clipboard", action: #selector(contextMenuStageClipboard(_:)), keyEquivalent: "")
        clipboardItem.target = self
        menu.addItem(clipboardItem)

        let snapAppItem = NSMenuItem(title: "Snap Frontmost App", action: #selector(contextMenuSnapFrontmostApp(_:)), keyEquivalent: "")
        snapAppItem.target = self
        menu.addItem(snapAppItem)

        menu.addItem(.separator())

        let resetItem = NSMenuItem(title: "Reset Position", action: #selector(contextMenuResetAmbientAnchor(_:)), keyEquivalent: "")
        resetItem.target = self
        resetItem.isEnabled = (state.ambientAnchorNormX != nil || state.ambientAnchorNormY != nil)
        menu.addItem(resetItem)

        spaceSurfaceController.setAmbientContextMenuOpen(true)
        defer { spaceSurfaceController.setAmbientContextMenuOpen(false) }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func contextMenuOpenSpace(_ sender: Any?) {
        controller.handle(action: .toggleSpaceSummon)
        requestRender()
    }

    @objc private func contextMenuToggleDesktopPilot(_ sender: Any?) {
        controller.handle(action: .toggleDesktopPilotMode)
        requestRender()
    }

    @objc private func contextMenuStopDesktopControl(_ sender: Any?) {
        controller.handle(action: .revokeDesktopControl)
        requestRender()
    }

    @objc private func contextMenuToggleDesktopInk(_ sender: Any?) {
        toggleDesktopInk()
    }

    @objc private func contextMenuGrantFrontmostApp(_ sender: Any?) {
        grantFrontmostExternalApp()
    }

    @objc private func contextMenuOpenDesktopPermissions(_ sender: Any?) {
        openDesktopPermissionsCoach()
    }

    @objc private func contextMenuSetAmbientOrbOnly(_ sender: Any?) {
        spaceSurfaceController.cancelPendingAmbientHoverIntent(suppressUntilExit: false)
        controller.handle(action: .setAmbientOrbMode(.orbOnly))
        requestRender()
    }

    @objc private func contextMenuSetAmbientAutoTuck(_ sender: Any?) {
        controller.handle(action: .setAmbientOrbMode(.autoTuck))
        requestRender()
    }

    @objc private func contextMenuSetAmbientAlwaysBar(_ sender: Any?) {
        controller.handle(action: .setAmbientOrbMode(.alwaysBar))
        requestRender()
    }

    @objc private func contextMenuStageClipboard(_ sender: Any?) {
        controller.handle(action: .stageClipboardContext)
        requestRender()
    }

    @objc private func contextMenuSnapFrontmostApp(_ sender: Any?) {
        controller.handle(action: .snapFrontmostExternalApp)
        requestRender()
    }

    @objc private func contextMenuResetAmbientAnchor(_ sender: Any?) {
        controller.handle(action: .resetAmbientAnchor)
        requestRender()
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
        defer {
            if needsImmediateColdWakeSubmit {
                requestRender(immediateWake: true)
            }
        }
        state.noteUserInput()
        state.markDirty()
        let pt = convert(event.locationInWindow, from: nil)
        if state.isMentionPopupEffectivelyVisible,
           state.mentionPopupMaxScrollY > 0.5,
           let popRect = renderer.lastScene?.mentionPopupRectPt,
           popRect.contains(pt) {
            let dy = Float(event.hasPreciseScrollingDeltas ? -event.scrollingDeltaY : -event.scrollingDeltaY * 14.0)
            state.mentionPopupScrollY = max(0, min(state.mentionPopupMaxScrollY, state.mentionPopupScrollY + dy))
            state.markDirty()
            requestRender()
            return
        }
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

        // Scroll multiline secondary text fields (`.newSessionPrompt`, `.goalObjective`, and `.documentReviewNote`)
        if let scene = renderer.lastScene {
            for fieldId in [SecondaryTextFieldID.newSessionPrompt, SecondaryTextFieldID.goalObjective, SecondaryTextFieldID.documentReviewNote] {
                if let field = scene.secondaryTextField(fieldId),
                   field.isMultiline,
                   field.frameRectPt.contains(pt) {
                    let snap = secondaryEditorSnapshot(for: fieldId)
                    let layout = resolvedSecondaryLayout(for: field, text: snap.text)
                    if layout.totalHeightPt > Float(field.textRectPt.height) + 1 {
                        let delta = -Float(event.scrollingDeltaY) * Float(scrollScale)
                        let maxScroll = max(0, layout.totalHeightPt - Float(field.textRectPt.height))
                        mutateSecondaryEditor(for: fieldId) { ed in
                            ed.scrollY = max(0, min(maxScroll, ed.scrollY + delta))
                            ed.manualScrollY = true
                        }
                        invalidateIMECoordinatesIfComposing()
                        return
                    }
                }
            }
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

        // Two-finger fluid horizontal trackpad swipe-back from WorkDetailView or a Flow-owned peeked proof
        // (strictly gated at horizontal scroll origin and never hijacking horizontally scrollable terminals/web/canvas/diffs).
        let scrollGesturePhase: TrackpadScrollGesturePhase = {
            if event.phase.contains(.began) { return .began }
            if event.phase.contains(.changed) { return .changed }
            if event.phase.contains(.ended) { return .ended }
            if event.phase.contains(.cancelled) { return .cancelled }
            return .none
        }()
        if trackpadSwipeBackRecognizer.processScroll(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
            hasPreciseDeltas: isPrecise,
            phase: scrollGesturePhase,
            isMomentum: !event.momentumPhase.isEmpty,
            isEligibleSurface: isSwipeBackEligible(at: pt),
            horizontalScrollOriginX: 0
        ) {
            if controller.unwindWorkOrProofNavigation() {
                if !inHarnessMode {
                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                }
                state.markDirty()
                requestRender()
                return
            }
        }

        // Dominant-axis trackpad scroll lock (ZeroKit Phase 2): suppresses orthogonal vertical
        // jitter during horizontal swipes across 1D pure-Metal scroll panes while preserving
        // native 2D panning inside embedded `.web` and `.swiftui` slots.
        let axisFiltered = scrollAxisLock.filter(
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            hasPreciseDeltas: isPrecise,
            phase: scrollGesturePhase,
            isMomentum: !event.momentumPhase.isEmpty
        )
        let lockedDeltaY = axisFiltered.deltaY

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
                guard abs(lockedDeltaY) > 0.001 else { return }
                let delta = -lockedDeltaY * scrollScale
                if state.flowDisplayMode == .routines {
                    applyScrollDelta(delta, precise: isPrecise, spring: &state.routinesScrollSpring, currentValue: &state.routinesScrollY, maxScroll: state.routinesMaxScrollY)
                    state.routinesScrollActivityTime = state.elapsedTime
                } else {
                    applyScrollDelta(delta, precise: isPrecise, spring: &state.flowScrollSpring, currentValue: &state.flowScrollY, maxScroll: state.flowMaxScrollY)
                    state.flowScrollActivityTime = state.elapsedTime
                }
                return

            case .diffs:
                guard abs(lockedDeltaY) > 0.001 else { return }
                let delta = -lockedDeltaY * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.diffScrollSpring, currentValue: &state.diffScrollY, maxScroll: state.diffMaxScrollY)
                state.diffScrollActivityTime = state.elapsedTime
                return

            case .fileViewer:
                guard abs(lockedDeltaY) > 0.001 else { return }
                let delta = -lockedDeltaY * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.fileViewerScrollSpring, currentValue: &state.fileViewerScrollY, maxScroll: state.fileViewerMaxScrollY)
                state.fileViewerScrollActivityTime = state.elapsedTime
                return

            case .surface:
                guard abs(lockedDeltaY) > 0.001 else { return }
                let delta = -lockedDeltaY * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.artifactScrollSpring, currentValue: &state.artifactScrollY, maxScroll: state.artifactMaxScrollY)
                state.surfaceScrollActivityTime = state.elapsedTime
                return

            case .terminal:
                guard abs(lockedDeltaY) > 0.001 else { return }
                let linesDelta = Int((lockedDeltaY * (isPrecise ? 0.25 : 2.0)).rounded())
                if linesDelta != 0 {
                    let maxScroll = terminalPTY.snapshot().scrollbackCount
                    state.terminalScrollLines = max(0, min(maxScroll, state.terminalScrollLines + linesDelta))
                }
                return

            case .shader:
                return

            case .settings:
                guard abs(lockedDeltaY) > 0.001 else { return }
                let delta = -lockedDeltaY * scrollScale
                applyScrollDelta(delta, precise: isPrecise, spring: &state.settingsScrollSpring, currentValue: &state.settingsScrollY, maxScroll: state.settingsMaxScrollY)
                state.settingsScrollActivityTime = state.elapsedTime
                return

            case .orchestration:
                guard abs(lockedDeltaY) > 0.001 else { return }
                let delta = -lockedDeltaY * scrollScale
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
                    guard abs(lockedDeltaY) > 0.001 else { return }
                    let delta = -lockedDeltaY * scrollScale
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
                    guard abs(lockedDeltaY) > 0.001 else { return }
                    let delta = -Float(lockedDeltaY) * Float(scrollScale)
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
        guard abs(lockedDeltaY) > 0.001 else { return }
        if state.expansionSpring.position < 0.5,
           let scene = renderer.lastScene,
           pt.x >= 0 && pt.x < CGFloat(scene.sidebarWidthPt) {
            let delta = -lockedDeltaY * scrollScale
            applyScrollDelta(delta, precise: isPrecise, spring: &state.sidebarScrollSpring, currentValue: &state.sidebarScrollY, maxScroll: state.sidebarMaxScrollY)
            state.sidebarScrollActivityTime = state.elapsedTime
            return
        }

        // Direct 1:1 trackpad scroll (or crisp critically-damped wheel scroll) + lazy `/api/sessions/:id/earlier` pagination
        if state.expansionSpring.position < 0.5 {
            if state.scrollReviewForwardChecklist(deltaY: -Float(lockedDeltaY) * Float(scrollScale), at: pt) {
                return
            }
            let delta = lockedDeltaY * scrollScale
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

    private func isSwipeBackEligible(at pt: CGPoint) -> Bool {
        guard !hasBlockingModalOpen,
              !renderer.commandPalette.isOpen,
              !state.voiceModeActive,
              !state.showOrbQuickMenu,
              controller.canUnwindWorkOrProofNavigation else {
            return false
        }
        if let scene = renderer.lastScene, scene.capsuleRectPt.contains(pt) {
            return false
        }
        guard let hit = slotKindAndRect(at: pt) else {
            return false
        }
        switch hit.kind {
        case .flow:
            return true
        case .surface, .fileViewer, .orchestration, .diffs:
            // Only unwind when this slot is the active Flow-owned peeked proof
            // (Diffs/Surface/FileViewer/Orchestration have no horizontal scroll; origin is always 0).
            return state.flowPeekedSlotKind == hit.kind
        case .terminal, .web, .swiftui, .appWindow, .shader, .settings:
            // Never steal horizontal gestures from bounded foreign viewports, terminals, or canvases.
            return false
        }
    }

    override func swipe(with event: NSEvent) {
        // In AppKit `swipe(with:)`, a discrete rightward swipe reports `deltaX < 0`.
        guard event.deltaX < 0 else {
            super.swipe(with: event)
            return
        }
        let pt = convert(event.locationInWindow, from: nil)
        guard isSwipeBackEligible(at: pt), controller.unwindWorkOrProofNavigation() else {
            super.swipe(with: event)
            return
        }
        if !inHarnessMode {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        state.markDirty()
        requestRender()
    }

    override func pressureChange(with event: NSEvent) {
        if event.stage <= 0 {
            forceTouchLatch.reset()
            forceTouchTargetWorkId = nil
            forceTouchPressedWorkRowHadDetailBefore = false
            super.pressureChange(with: event)
            return
        }

        // Capture target Work row strictly at Stage 1 (if not already captured by Stage 1 `mouseDown`),
        // NEVER re-hit-testing a mutated Detail hit map at Stage 2.
        if event.stage == 1 && forceTouchTargetWorkId == nil {
            let pt = convert(event.locationInWindow, from: nil)
            if let region = topHitRegion(at: pt) {
                switch region.action {
                case .workSurfaceAction(.openWorkDetail(let wid)),
                     .workSurfaceAction(.selectWorkItem(let wid)):
                    forceTouchTargetWorkId = wid
                    forceTouchPressedWorkRowHadDetailBefore = (state.activeWorkDetailId != nil)
                default:
                    break
                }
            }
        }

        guard forceTouchLatch.update(stage: event.stage) else {
            super.pressureChange(with: event)
            return
        }
        guard !hasBlockingModalOpen,
              !renderer.commandPalette.isOpen,
              !state.voiceModeActive,
              !state.showOrbQuickMenu else {
            return
        }
        guard let workId = forceTouchTargetWorkId, !workId.isEmpty else { return }

        // If Stage 1 mouseDown just opened WorkDetailView on this same press, unwind it cleanly
        // when the item has a live proof so Force Touch lands directly in instant 120Hz Space Proof Peek.
        if !forceTouchPressedWorkRowHadDetailBefore,
           state.activeWorkDetailId == workId,
           let snap = state.effectiveFlowSnapshot,
           let item = state.findWorkItem(id: workId, in: snap),
           WorkspaceController.primaryProofRef(for: item) != nil {
            controller.closeWorkDetail()
        }

        if controller.peekProofForWorkItem(workId: workId) {
            if !inHarnessMode {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            state.markDirty()
            requestRender()
        }
    }

    // MARK: - Realtime On-Device Voice, Wake Phrase & Global Hold-to-Talk (`Right ⌥`)

    private func buildVoiceContextVocabulary() -> [String] {
        let projectName = state.activeSession?.projectName
        let branch = state.sessionChanges?.branch
        let changedFiles = state.sessionChanges?.files.map(\.path) ?? []
        var vocab = WakePhraseMatcher.buildContextVocabulary(
            projectName: projectName,
            branch: branch,
            changedFiles: changedFiles,
            wakePhrase: state.wakePhrase
        )
        if state.desktopPilotActive || state.desktopControlActive {
            let pilotTerms = [
                "Safari", "Finder", "Chrome", "Google Chrome", "Calculator", "Activity Monitor",
                "Terminal", "Notes", "Mail", "Calendar", "Slack", "Spotify", "Linear", "Cursor",
                "First tab", "Second tab", "Third tab", "Last tab", "Next tab", "Previous tab",
                "New tab", "Close tab", "Reload page", "Cursor to center", "Center cursor",
                "Volume up", "Volume down", "Mute", "Brightness up", "Brightness down",
                "Scroll down", "Scroll up", "Zoom in", "Zoom out", "Preferences",
                "Mission Control", "Spotlight", "Dark mode", "Exit pilot", "Stop pilot", "Ask Ari"
            ]
            let appNames = DesktopInstalledAppScanner.shared.snapshot().prefix(30).map(\.name)
            var seen = Set(vocab.map { $0.lowercased() })
            for term in pilotTerms + appNames {
                let low = term.lowercased()
                if seen.insert(low).inserted {
                    vocab.append(term)
                }
            }
        }
        return vocab
    }

    private func syncWakeWordStandby() {
        guard !inHarnessMode else { return }
        // Never arm passive wake-word standby while dedicated Voice Mode owns microphone mute/unmute state
        if state.voiceModeActive || state.desktopPilotActive {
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
        globalKeyDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let isEscape = (event.keyCode == 53)
            DispatchQueue.main.async {
                guard let self else { return }
                self.cancelHoldToTalkArmTimer()
                if isEscape && self.desktopInkOverlay.isDrawingModeActive {
                    self.cancelDesktopInkDrawing()
                }
            }
        }
        localKeyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            self.cancelHoldToTalkArmTimer()
            if event.keyCode == 53 && self.desktopInkOverlay.isDrawingModeActive {
                self.cancelDesktopInkDrawing()
                return nil
            }
            if !self.spaceSurfaceController.isInkHotKeyRegistered && event.keyCode == 34 {
                let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                if mods == [.option, .shift] {
                    self.toggleDesktopInk()
                    return nil
                }
            }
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
            realtimeVoice.setTTSPlaybackActive(true, spokenText: brief.text, usingSharedAEC: voiceOutput.isUsingSharedAECEngine)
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

        if state.voiceModeActive && !state.voiceModeMuted && state.pendingRequests.isEmpty
            && !voiceOutput.isSpeaking && realtimeVoice.mode != .streaming && !voiceRecorder.isRecording {
            scheduleVoiceModeAutoResume(delay: 0.25)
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
                            self.realtimeVoice.setTTSPlaybackActive(true, spokenText: caption, usingSharedAEC: self.voiceOutput.isUsingSharedAECEngine)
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
            realtimeVoice.setTTSPlaybackActive(true, spokenText: cue, usingSharedAEC: voiceOutput.isUsingSharedAECEngine)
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

    /// Executes deterministic `<30ms` local Swift reflexes (`stop` / `scroll down` / `open <AppName>`)
    /// without waiting for an LLM turn:
    /// - `.emergencyStop` is ALWAYS 100% unconditional and trips `DesktopEmergencyStopMachine` immediately.
    /// - `.scroll` requires active desktop control, `!IsSecureEventInputEnabled()`, and verifies the
    ///   actual window beneath the pointer against `DesktopSelfImmunity` and `DesktopTargetDenylist`.
    /// - `.openApp` requires active desktop control, `!IsSecureEventInputEnabled()`, and verifies the
    ///   resolved app's bundle ID & display name against `DesktopTargetDenylist` before launching.
    private func handleDesktopLocalReflexIfMatched(_ transcript: String) -> Bool {
        guard let reflex = DesktopLocalReflexMatcher.match(transcript) else {
            return false
        }
        switch reflex {
        case .emergencyStop:
            // 100% unconditional: always trip DesktopEmergencyStopMachine immediately!
            desktopInterruptGuard.triggerEmergencyStop(reason: "voice_reflex_stop")
            state.composerStatusNote = "Desktop control stopped"
            state.composerStatusExpiry = state.elapsedTime + 2.4
            return true

        case .scroll(let deltaY):
            // Non-emergency reflexes run ONLY in dedicated Voice Mode so ordinary composer dictation
            // ("um scroll down") is never hijacked from the text composer!
            guard state.voiceModeActive && state.desktopControlActive else { return false }
            guard !DesktopAXInspector.isSecureEventInputActive() else { return false }
            guard let cursorPt = CGEvent(source: nil)?.location else { return false }
            let imm = currentDesktopSelfImmunitySnapshot()
            let probeExternalPid: Int32 = (imm.ownPid == 1) ? 2 : 1
            if DesktopSelfImmunity.isPointBlockedBySuperspace(
                pointPt: cursorPt,
                ownPid: imm.ownPid,
                targetPid: probeExternalPid,
                ambientInteractiveRectsPt: imm.ambientInteractiveRectsPt,
                approvalCardRectsPt: imm.approvalCardRectsPt,
                visibleStandardWindowFramePt: imm.visibleStandardWindowFramePt
            ) {
                return false
            }
            if let owner = DesktopActionExecutor.windowOwnerAtGlobalPoint(cursorPt, ownPid: imm.ownPid, selfImmunity: imm) {
                if owner.pid == imm.ownPid || DesktopTargetDenylist.isDenied(bundleId: owner.bundleId, appName: owner.appName) {
                    return false
                }
            } else if let front = NSWorkspace.shared.frontmostApplication,
                      front.processIdentifier == imm.ownPid
                        || DesktopTargetDenylist.isDenied(bundleId: front.bundleIdentifier, appName: front.localizedName) {
                return false
            }
            if let ev = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 1,
                wheel1: Int32(clamping: Int(deltaY.rounded())),
                wheel2: 0,
                wheel3: 0
            ) {
                ev.location = cursorPt
                ev.post(tap: .cghidEventTap)
            }
            state.composerStatusNote = deltaY < 0 ? "Scrolled down" : "Scrolled up"
            state.composerStatusExpiry = state.elapsedTime + 1.6
            return true

        case .openApp(let name):
            // Non-emergency reflexes run ONLY in dedicated Voice Mode so ordinary composer dictation is preserved.
            guard state.voiceModeActive && state.desktopControlActive else { return false }
            guard !DesktopAXInspector.isSecureEventInputActive() else { return false }
            guard !DesktopTargetDenylist.isDenied(bundleId: nil, appName: name) else {
                return false
            }
            let targetLower = name.lowercased()
            // 1. Check already-running regular apps first (verifying resolved bundle ID against denylist)
            if let running = NSWorkspace.shared.runningApplications.first(where: { app in
                app.activationPolicy == .regular && (app.localizedName?.lowercased() == targetLower)
            }) {
                guard let bundleId = running.bundleIdentifier, !bundleId.isEmpty,
                      !DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: running.localizedName) else {
                    return false
                }
                _ = running.activate()
                state.composerStatusNote = "Opened \(running.localizedName ?? name)"
                state.composerStatusExpiry = state.elapsedTime + 2.0
                return true
            }
            // 2. Check standard macOS application directories, verifying bundle ID & CFBundleName against denylist!
            let appDirs = [
                "/Applications",
                "/System/Applications",
                NSHomeDirectory() + "/Applications"
            ]
            for dir in appDirs {
                let candidate = URL(fileURLWithPath: dir, isDirectory: true)
                    .appendingPathComponent("\(name).app", isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    guard let bundle = Bundle(url: candidate),
                          let bundleId = bundle.bundleIdentifier, !bundleId.isEmpty else {
                        return false
                    }
                    let bundleDisplayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                        ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                        ?? name
                    guard !DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: bundleDisplayName),
                          !DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: name) else {
                        return false
                    }
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    NSWorkspace.shared.openApplication(at: candidate, configuration: config, completionHandler: nil)
                    state.composerStatusNote = "Opening \(name)"
                    state.composerStatusExpiry = state.elapsedTime + 2.0
                    return true
                }
            }
            return false
        }
    }

    private func retireQueuedVoiceModeFrontierSend() {
        voiceModeActionGen &+= 1
        voiceModeFallbackSpeakWorkItem?.cancel()
        voiceModeFallbackSpeakWorkItem = nil
        voiceModePendingSendWorkItem?.cancel()
        voiceModePendingSendWorkItem = nil
        voiceModePendingSend = nil
        state.voiceModePendingPromptCaption = nil
        voiceOutput.stop(fadeMs: 20)
        state.voiceModeLastSpokenText = nil
        voiceModeMinBriefCreatedAtMs = Date().timeIntervalSince1970 * 1000.0
        syncLocalMotorContextGate()
    }

    private func handleRealtimeVoiceCommit(text: String, autoSendEligible: Bool, originatedInVoiceMode: Bool) {
        state.voiceLiveFinalText = ""
        state.voiceLiveVolatileText = ""
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // Strict capture-origin isolation: a realtime or legacy composer dictation that started
        // outside Voice Mode MUST NEVER cross into Voice Mode / desktop routing if Voice Mode was
        // entered mid-commit, and vice versa!
        if originatedInVoiceMode != state.voiceModeActive {
            state.markDirty()
            requestRender()
            return
        }

        if trimmed.isEmpty {
            if state.voiceModeActive {
                if !state.voiceModeMuted {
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

        // Phase 3 <30ms local Swift desktop reflexes (zero LLM round-trip).
        // When handled in Voice Mode, immediately retire any older queued frontier prompt so a
        // replacement local reflex (`scroll down` / `open Safari` / `stop`) never lets the old
        // prompt flush when the previous turn settles!
        if handleDesktopLocalReflexIfMatched(trimmed) {
            if state.voiceModeActive {
                retireQueuedVoiceModeFrontierSend()
                cancelLocalMotorTask()
                if !state.voiceModeMuted && realtimeVoice.mode != .streaming {
                    scheduleVoiceModeAutoResume(delay: 0.25)
                }
            }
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

        // Safe read-only Ari Work Brief voice navigation ("show me the first one", "open the diff", "back to work").
        // HARD SECURITY INVARIANT: Strictly read-only UI navigation — NEVER approves, lands, launches, or mutates state.
        // Recognized navigation commands whose target is unavailable return `.unavailable(message)` and are consumed
        // cleanly here so they NEVER fall through to send an agent prompt or deny a pending approval!
        if state.voiceModeActive, let navOutcome = controller.handleAriWorkVoiceNavigation(trimmed) {
            voiceOutput.stop(fadeMs: 20)
            switch navOutcome {
            case .unavailable(let message):
                state.voiceModeLastSpokenText = message
                state.composerStatusNote = message
                state.composerStatusExpiry = state.elapsedTime + 2.8
                if let speak = state.onSpeakVoicePulse {
                    speak(message)
                } else {
                    state.onTriggerVoicePulse?(message)
                }
            case .openedWorkDetail, .peekedWorkProof, .showedWorkSurface, .closedWorkDetail:
                if !state.voiceModeMuted && realtimeVoice.mode != .streaming {
                    scheduleVoiceModeAutoResume(delay: 0.25)
                }
            }
            requestRender()
            return
        }

        // Safe Voice Pulse hands-free navigation/triage commands ("brief me", "show proof", "snooze", "open thread").
        // HARD SECURITY INVARIANT: Voice Pulse commands NEVER approve, deny, or resolve runtime approvals or decisions.
        if state.voiceModeActive, let pulseCmd = VoicePulseCommand.parse(trimmed) {
            voiceOutput.stop(fadeMs: 20)
            _ = controller.handleVoicePulseCommand(pulseCmd)
            requestRender()
            return
        }

        // HARD SECURITY INVARIANT: While a runtime approval/question/plan request is pending in Voice Mode,
        // NEVER auto-approve by voice! Fail-closed handling:
        // - `.approvalAttempt`: keep the card open, remind user to tap Allow on screen, keep listening.
        // - `.decline`: fail-closed deny immediately via `answerRequest(behavior: "deny", message: ...)`.
        // - `.followUpMessage`: fail-closed deny WITH the user's exact utterance as feedback so the agent
        //   unblocks and answers their question/redirect immediately without ever executing the unapproved action!
        if state.voiceModeActive, let pending = state.pendingRequests.first {
            let capturedTarget = voiceModeApprovalTarget
            voiceModeApprovalTarget = nil
            let sid = state.activeSessionId ?? ""
            let matchesSpeechStartCard: Bool = {
                guard let target = capturedTarget else { return false }
                return target.sessionId == sid
                    && target.requestId == pending.requestId
                    && target.revision == pending.revision
            }()
            if !matchesSpeechStartCard {
                // Speech started before this approval card appeared (or while a different card/revision was visible):
                // never auto-deny a newly arrived card from unrelated mid-sentence speech!
                state.composerStatusNote = "Tap Allow or Deny on screen"
                state.composerStatusExpiry = state.elapsedTime + 3.5
            } else if pending.kind == "question" {
                // Multi-option question cards must be answered explicitly on screen, never auto-denied by arbitrary speech.
                state.composerStatusNote = "Tap an option on screen"
                state.composerStatusExpiry = state.elapsedTime + 3.5
            } else if pending.ended {
                switch VoicePendingApprovalClassifier.classify(trimmed) {
                case .decline:
                    voiceOutput.stop(fadeMs: 20)
                    if !sid.isEmpty {
                        client.answerRequest(
                            sessionId: sid,
                            requestId: pending.requestId,
                            behavior: "deny",
                            message: "Declined by user via voice",
                            expectedRevision: pending.revision,
                            ended: true
                        )
                    }
                    state.composerStatusNote = "Dismissed"
                    state.composerStatusExpiry = state.elapsedTime + 2.5
                case .approvalAttempt, .followUpMessage:
                    state.composerStatusNote = "Request ended — tap Dismiss"
                    state.composerStatusExpiry = state.elapsedTime + 3.0
                }
            } else {
                switch VoicePendingApprovalClassifier.classify(trimmed) {
                case .approvalAttempt:
                    state.composerStatusNote = "Tap Allow on screen to confirm"
                    state.composerStatusExpiry = state.elapsedTime + 3.5
                case .decline:
                    voiceOutput.stop(fadeMs: 20)
                    if !sid.isEmpty {
                        client.answerRequest(
                            sessionId: sid,
                            requestId: pending.requestId,
                            behavior: "deny",
                            message: "Declined by user via voice",
                            expectedRevision: pending.revision,
                            ended: false
                        )
                    }
                    state.composerStatusNote = "Declined"
                    state.composerStatusExpiry = state.elapsedTime + 2.5
                case .followUpMessage(let userReply):
                    voiceOutput.stop(fadeMs: 20)
                    if !sid.isEmpty {
                        client.answerRequest(
                            sessionId: sid,
                            requestId: pending.requestId,
                            behavior: "deny",
                            message: "User replied instead of approving: \(userReply)",
                            expectedRevision: pending.revision,
                            ended: false
                        )
                    }
                    if state.presentationMode == .osPlane && !state.isSummonedTarget {
                        state.ambientDialogueOpen = true
                        state.skyCardsVisible = true
                        state.skyCardsSpring.animate(to: 1.0)
                        state.syncAmbientPillSpring()
                    }
                    state.composerStatusNote = "Sent reply to Ari"
                    state.composerStatusExpiry = state.elapsedTime + 2.5
                }
            }
            if !state.voiceModeMuted && realtimeVoice.mode != .streaming {
                scheduleVoiceModeAutoResume(delay: 0.25)
            }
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
            cancelLocalMotorTask()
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
                if !state.voiceModeMuted {
                    scheduleVoiceModeAutoResume(delay: 0.30)
                }
            }
            state.markDirty()
            requestRender()
            return
        }

        // Dedicated Voice Mode path: never silently dump speech into the hidden chat composer!
        // Ordinary push-to-talk composer dictation (`!state.voiceModeActive`) bypasses the
        // local desktop motor completely and continues straight to the composer contract below.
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

            // Dedicated Ari Voice Mode: always route cleanly to Ari without competing against
            // Dedicated Desktop Pilot Mode (`Pilot` / ⌥⌘P).
            retireQueuedVoiceModeFrontierSend()
            dispatchVoiceModeFrontierUtterance(trimmed, targetSessionId: targetSid)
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
            // Normal Ari dictation goes straight to Ari (Dedicated Desktop Pilot Mode owns FastCU + Earlybird-29M).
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

    private func dispatchVoiceModeFrontierUtterance(_ trimmed: String, targetSessionId targetSid: String) {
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
            if state.presentationMode == .osPlane && !state.isSummonedTarget {
                state.ambientDialogueOpen = true
                state.skyCardsVisible = true
                state.skyCardsSpring.animate(to: 1.0)
                state.syncAmbientPillSpring()
            }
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
            // Starting a fresh legacy capture: bind session, capture mode & approval card identity now so
            // mid-upload switches never misroute a composer recording into Voice Mode!
            if state.voiceModeActive && voiceOutput.isSpeaking {
                return
            }
            legacyVoiceCaptureSessionId = state.activeSessionId
            legacyVoiceCaptureWasVoiceMode = state.voiceModeActive
            if state.voiceModeActive, let sid = state.activeSessionId, let pending = state.pendingRequests.first {
                voiceModeApprovalTarget = (sessionId: sid, requestId: pending.requestId, revision: pending.revision)
            } else {
                voiceModeApprovalTarget = nil
            }
        } else {
            legacyVoiceTranscribing = true
        }
        let capturedSessionId = legacyVoiceCaptureSessionId
        let capturedWasVoiceMode = legacyVoiceCaptureWasVoiceMode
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
                    if capturedWasVoiceMode {
                        guard self.state.voiceModeActive else { return }
                        if let captured = capturedSessionId,
                           let current = self.state.activeSessionId,
                           captured != current {
                            if !self.state.voiceModeMuted {
                                self.scheduleVoiceModeAutoResume(delay: 0.25)
                            }
                            return
                        }
                        self.voiceModeUtteranceSessionId = capturedSessionId ?? self.state.activeSessionId
                        self.handleRealtimeVoiceCommit(text: trimmed, autoSendEligible: true, originatedInVoiceMode: true)
                        return
                    }
                    // Recording originated in ordinary composer dictation mode — never reinterpret as Voice Mode!
                    guard !self.state.voiceModeActive else { return }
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
                    let isMicDenied: Bool = {
                        if case .microphoneDenied = err as? VoiceRecorderError { return true }
                        let auth = AVCaptureDevice.authorizationStatus(for: .audio)
                        return auth == .denied || auth == .restricted
                    }()
                    let isCancelled: Bool = {
                        if case .cancelled = err as? VoiceRecorderError { return true }
                        return false
                    }()
                    self.state.voiceCaptureActive = false
                    self.state.voiceModeSetupStatus = nil
                    self.state.composerStatusNote = msg
                    self.state.composerStatusExpiry = self.state.elapsedTime + 3.5
                    if self.state.voiceModeActive && !isCancelled {
                        // Never trigger a 450ms infinite retry storm on permission denial or capture failure!
                        self.state.voiceModeErrorMessage = msg
                        self.state.voiceModeNeedsMicPermission = isMicDenied
                    }
                    self.state.syncAmbientPillSpring()
                    self.state.markDirty()
                    self.requestRender()
                }
            }
        }
    }

    func handleEscapeAction() {
        let res = KeyEventRouter.routeEscape(controller: controller, env: buildKeyRoutingEnvironment())
        executeKeyRouteResult(res, event: nil)
    }

    func handleModalSheetAction(_ action: ModalSheetHitAction) {
        switch action {
        case .dismissSheet:
            controller.dismissActiveOverlay()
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
        case .selectNewSessionProfile(let name):
            _ = state.newSessionSheet.selectProfile(named: name)
            state.markDirty()
        case .refreshNewSessionOptions:
            client.fetchStartOptions()
            client.fetchQuota()
            state.composerStatusNote = "Checking account readiness…"
            state.composerStatusExpiry = state.elapsedTime + 2.0
            state.markDirty()
        case .openProfileLogin(let name, let backend):
            let loginEpoch = state.modalInstanceEpoch
            let pinnedHostGen = client.currentHostSwitchGen
            Task { [weak self] in
                guard let self else { return }
                let res = await self.client.openProfileLogin(name: name, backend: backend, expectedHostGen: pinnedHostGen)
                DispatchQueue.main.async {
                    guard self.state.modalInstanceEpoch == loginEpoch,
                          self.client.currentHostSwitchGen == pinnedHostGen else { return }
                    if !res.ok {
                        self.state.newSessionSheet.errorMessage = res.message
                    }
                    self.state.markDirty()
                }
            }
        case .copyProfileLoginCommand(let cmd):
            copyToClipboard(cmd)
            state.composerStatusNote = "Copied login command"
            state.composerStatusExpiry = state.elapsedTime + 2.5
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
        case .focusGoalObjective:
            controller.focusSecondaryTextField(.goalObjective, fromKeyboard: false)
            resetCaretBlinkTimer()
        case .focusGoalCheckCommand:
            controller.focusSecondaryTextField(.goalCheckCommand, fromKeyboard: false)
            resetCaretBlinkTimer()
        case .selectGoalTurnBudget(let idx):
            state.goalLauncherSheet.selectTurnBudget(at: idx)
            state.markDirty()
        case .selectGoalVerifyBackend(let idx):
            state.goalLauncherSheet.selectVerifyBackend(at: idx)
            state.markDirty()
        case .submitGoalLauncher:
            controller.submitGoalLauncherSheet()
        case .openNewSessionFromGoalLauncher:
            controller.openNewSessionSheet()
        }
    }

    private func submitNewSessionSheet() {
        discardIMEIfNeeded()
        guard !state.newSessionSheet.isSubmitting else { return }
        if let validationError = state.newSessionSheet.validateForSubmission() {
            state.newSessionSheet.errorMessage = validationError
            state.markDirty()
            return
        }
        let prompt = state.newSessionSheet.promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cwd = state.newSessionSheet.selectedFolder.isEmpty
            ? FileManager.default.currentDirectoryPath
            : state.newSessionSheet.selectedFolder
        let backend = state.newSessionSheet.selectedBackendId
        let profile = state.newSessionSheet.selectedProfileName
        let mode = state.newSessionSheet.selectedModeId

        let submitEpoch = state.modalInstanceEpoch
        let pinnedHostGen = client.currentHostSwitchGen
        state.newSessionSheet.isSubmitting = true
        state.newSessionSheet.errorMessage = nil
        state.markDirty()

        Task { [weak self] in
            guard let self else { return }
            let result = await self.client.createSessionResult(
                cwd: cwd,
                backend: backend,
                prompt: prompt,
                permissionMode: mode,
                profile: profile,
                expectedHostGen: pinnedHostGen
            )
            DispatchQueue.main.async {
                guard self.state.modalInstanceEpoch == submitEpoch,
                      self.client.currentHostSwitchGen == pinnedHostGen else { return }
                self.state.newSessionSheet.isSubmitting = false
                if result.ok {
                    self.state.newSessionSheet.promptText = ""
                    self.state.newSessionSheet.errorMessage = nil
                    self.controller.dismissActiveOverlay()
                } else {
                    self.state.newSessionSheet.errorMessage = result.message
                }
                self.state.markDirty()
            }
        }
    }

    private func submitPairHostSheet() {
        discardIMEIfNeeded()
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
                    self.controller.dismissActiveOverlay()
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
    func activeDocumentReviewNoteTarget() -> (artifactId: String, revision: Int)? {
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

    // MARK: - Thin AppKit Adapter for Pure-Swift `KeyEventRouter`

    func buildKeyRoutingEnvironment() -> KeyRoutingEnvironment {
        let swiftUIRunning: Bool = {
            guard swiftuiBridge.buildPhase == .running,
                  let expectedKey = state.expectedSwiftUIRunKey else {
                return false
            }
            return swiftuiBridge.activeRunKey == expectedKey
        }()
        return KeyRoutingEnvironment(
            isVoiceRecordingActive: realtimeVoice.mode == .streaming || voiceRecorder.isRecording,
            isVoiceOutputSpeaking: voiceOutput.isSpeaking,
            isOSRRunning: osrBridge.isRunning,
            isSwiftUIRunning: swiftUIRunning,
            hasMarkedText: hasMarkedText(),
            activeFocusedSecondaryField: activeFocusedSecondaryFieldID(),
            activeDocumentReviewTarget: activeDocumentReviewNoteTarget()
        )
    }

    private static func translateKeyEvent(_ event: NSEvent) -> KeyEvent {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var mods: KeyModifiers = []
        if flags.contains(.shift) { mods.insert(.shift) }
        if flags.contains(.control) { mods.insert(.control) }
        if flags.contains(.option) { mods.insert(.option) }
        if flags.contains(.command) { mods.insert(.command) }
        return KeyEvent(
            keyCode: event.keyCode,
            characters: event.characters ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "",
            modifiers: mods,
            isRepeat: event.isARepeat
        )
    }

    /// Native macOS `⌘`-shortcut routing via `performKeyEquivalent(with:)`:
    /// - Never intercepts non-Command keys (preserves dead keys, Option diacritics, and CJK IME composition).
    /// - Never steals Command shortcuts from embedded non-self responders (`NSTextView` / child `NSView`s).
    /// - Lets system menu shortcuts (`⌘H`, `⌘⌥H`, `⌘M`, `⌘W`) fall through to `super.performKeyEquivalent`.
    /// - Discards stale CJK IME marked text if a Command shortcut switches focus away from the active text input.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        if let fr = window?.firstResponder, fr !== self, fr !== window {
            if let v = fr as? NSView, v.isDescendant(of: self) {
                return super.performKeyEquivalent(with: event)
            }
            if fr is NSTextView {
                return super.performKeyEquivalent(with: event)
            }
        }
        let keyEvent = Self.translateKeyEvent(event)
        if KeyEventRouter.isSystemMenuPassThroughCommand(keyEvent) {
            return super.performKeyEquivalent(with: event)
        }

        let prevFocus = state.focusTarget
        let prevSecondary = activeFocusedSecondaryFieldID()
        let hadMarked = hasMarkedText()

        let res = KeyEventRouter.route(
            event: keyEvent,
            controller: controller,
            scene: renderer.lastScene,
            env: buildKeyRoutingEnvironment()
        )
        guard res != .unhandled else {
            return super.performKeyEquivalent(with: event)
        }

        state.noteUserInput()
        caretBlinkStartTime = CACurrentMediaTime()
        state.markDirty()
        executeKeyRouteResult(res, event: event)

        let nextSecondary = activeFocusedSecondaryFieldID()
        if hadMarked && (prevFocus != state.focusTarget || prevSecondary != nextSecondary) {
            // Discard any stale AppKit IME session cleanly without touching the newly focused destination editor.
            inputContext?.discardMarkedText()
            if prevSecondary == nil && state.composerEditor.hasMarkedText {
                state.composerEditor.cancelMarkedText()
            }
        }
        if needsImmediateColdWakeSubmit {
            requestRender(immediateWake: true)
        } else {
            requestRender()
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        defer {
            if needsImmediateColdWakeSubmit {
                requestRender(immediateWake: true)
            }
        }
        state.noteUserInput()
        caretBlinkStartTime = CACurrentMediaTime()
        state.markDirty()

        // Active CJK/dead-key IME composition: Escape cancels marked text FIRST before closing modals or blurring focus.
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == KeyEventRouter.keyEscape
            && !mods.contains(.command) && !mods.contains(.control) && !mods.contains(.option)
            && hasMarkedText() {
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
            return
        }

        let keyEvent = Self.translateKeyEvent(event)
        let res = KeyEventRouter.route(
            event: keyEvent,
            controller: controller,
            scene: renderer.lastScene,
            env: buildKeyRoutingEnvironment()
        )
        executeKeyRouteResult(res, event: event)
    }

    func executeKeyRouteResult(_ result: KeyRouteResult, event: NSEvent?) {
        switch result {
        case .handled(let resetCaret):
            if resetCaret {
                resetCaretBlinkTimer()
            }
            state.markDirty()
        case .terminateApp:
            NSApp.terminate(nil)
        case .interpretTextInput(let target):
            guard let event else { return }
            switch target {
            case .composer:
                syncIMETarget(.composer)
            case .secondary(let fid):
                syncIMETarget(.secondary(fid))
            }
            interpretKeyEvents([event])
            resetCaretBlinkTimer()
            state.markDirty()
        case .handleSecurePairCode:
            guard let event else { return }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            handleSecurePairCodeKeyDown(event, flags: flags, chars: event.charactersIgnoringModifiers ?? "")
        case .performEditAction(let action):
            switch action {
            case .copy: copy(nil)
            case .cut: cut(nil)
            case .paste: paste(nil)
            case .selectAll: selectAll(nil)
            case .undo: undo(nil)
            case .redo: redo(nil)
            }
        case .executePaletteSelection(let cmd):
            updatePreviewIntent(forPaletteCommand: cmd)
            controller.executePaletteCommand(cmd)
        case .submitComposer:
            submitComposer()
        case .submitNewSessionSheet:
            submitNewSessionSheet()
        case .submitPairHostSheet:
            submitPairHostSheet()
        case .submitGoalLauncherSheet:
            controller.submitGoalLauncherSheet()
        case .forwardToTerminal:
            guard let event else { return }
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
        case .forwardToWebOSR:
            guard let event else { return }
            forwardKeyEventToOSR(event)
        case .forwardToSwiftUI:
            guard let event else { return }
            swiftuiBridge.sendKeyDown(
                chars: event.characters ?? "",
                keyCode: event.keyCode,
                modifiers: UInt(event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
            )
        case .cancelVoiceRecording:
            if realtimeVoice.mode == .streaming {
                holdToTalkStreamingActive = false
                realtimeVoice.cancelStreaming()
            } else if voiceRecorder.isRecording {
                holdToTalkStreamingActive = false
                holdToTalkUsingFallbackRecorder = false
                voiceRecorder.cancel()
            }
            state.composerStatusNote = "Cancelled"
            state.composerStatusExpiry = state.elapsedTime + 2.5
            state.markDirty()
            requestRender()
        case .stopVoiceOutput:
            voiceOutput.stop(fadeMs: 25)
        case .unhandled:
            break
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
        discardIMEIfNeeded()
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
