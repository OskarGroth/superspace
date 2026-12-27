import Foundation
import CoreGraphics
import simd

// MARK: - Scope-Aware Keyboard Focus Navigation (100% AppKit-Free)

/// Active modal or workspace scope for deterministic `Tab` / `Shift+Tab` traversal and Accessibility projection.
public enum ActiveNavigationScope: Equatable, Sendable {
    case newSession
    case pairHost
    case goalLauncher
    case commandPalette
    case orbQuickMenu
    case voiceMode
    case settings
    case documentReview
    case main
}

/// Stable identifier for the currently keyboard-focused control or text field.
public enum KeyboardFocusTarget: Hashable, Sendable {
    case composer
    case secondaryTextField(SecondaryTextFieldID)
    case control(String)

    public var keyString: String {
        switch self {
        case .composer:
            return "composer"
        case .secondaryTextField(let id):
            return "field:\(id.rawValue)"
        case .control(let key):
            return "control:\(key)"
        }
    }
}

/// A single focusable target in the active scope, carrying exact rendered geometry for the focus ring,
/// semantic region/control role, and live `HitAction` for `Space` / `Return` activation.
public struct KeyboardFocusItem {
    public let target: KeyboardFocusTarget
    public let rectPt: CGRect
    public let cornerRadius: Float
    public let action: HitAction?
    public let region: FocusRegion
    public let semantics: ControlSemantics

    public init(
        target: KeyboardFocusTarget,
        rectPt: CGRect,
        cornerRadius: Float,
        action: HitAction?,
        region: FocusRegion = .chatBody,
        semantics: ControlSemantics = .button
    ) {
        self.target = target
        self.rectPt = rectPt
        self.cornerRadius = cornerRadius
        self.action = action
        self.region = region
        self.semantics = semantics
    }
}

/// Pure deterministic keyboard navigation engine shared by `WorkspaceController`, `SceneBuilder`,
/// and `WorkspaceAccessibilityBridge`.
public enum KeyboardFocusNavigator {
    /// Returns `true` when an open Document Review feedback form is backed by a live, non-withdrawn
    /// document artifact at the exact expected revision (zero-allocation substring parsing; never traps navigation on empty snapshots).
    public static func hasLiveDocumentReview(state: WorkspaceState) -> Bool {
        guard let openKey = state.documentReviewFeedbackOpenForKey,
              state.companionSlots.contains(.surface),
              let hashIdx = openKey.firstIndex(of: "#") else {
            return false
        }
        let artId = openKey[..<hashIdx]
        let revSub = openKey[openKey.index(after: hashIdx)...]
        guard !artId.isEmpty, let rev = Int(revSub) else { return false }
        if let sel = state.selectedArtifact, sel.id[...] == artId {
            return sel.kind == "document" && sel.reviewState != "withdrawn" && sel.revision == rev
        }
        for art in state.spaceArtifacts where art.id[...] == artId {
            return art.kind == "document" && art.reviewState != "withdrawn" && art.revision == rev
        }
        return false
    }

    /// Returns the active navigation scope in strict modal priority order.
    public static func activeScope(
        state: WorkspaceState,
        commandPalette: CommandPaletteController
    ) -> ActiveNavigationScope {
        if state.newSessionSheet.isOpen { return .newSession }
        if state.pairHostSheet.isOpen { return .pairHost }
        if state.goalLauncherSheet.isOpen { return .goalLauncher }
        if commandPalette.isOpen { return .commandPalette }
        if state.showOrbQuickMenu { return .orbQuickMenu }
        if state.voiceModeActive { return .voiceMode }
        if state.companionSlots.contains(.settings) && (
            state.focusTarget == .settings
            || state.settingsSearchFocused
            || isKeyboardFocusInSettings(state.keyboardFocusTarget)
            || (state.companionSlots == [.settings]
                && state.focusTarget != .composer
                && !state.composerFocused
                && state.focusTarget != .findBar
                && state.focusTarget != .terminal)
        ) {
            return .settings
        }
        // Derive `.documentReview` strictly from live non-withdrawn review presence so background Composer/Send can never steal input while feedback is open
        if hasLiveDocumentReview(state: state) {
            return .documentReview
        }
        return .main
    }

    public static func isKeyboardFocusInSettings(_ target: KeyboardFocusTarget?) -> Bool {
        guard let target else { return false }
        switch target {
        case .secondaryTextField(.settingsSearch):
            return true
        case .control(let key):
            return key.hasPrefix("settings:") || key == "close-settings"
        default:
            return false
        }
    }

    public static func isKeyboardFocusInDocumentReview(_ target: KeyboardFocusTarget?) -> Bool {
        guard let target else { return false }
        switch target {
        case .secondaryTextField(.documentReviewNote):
            return true
        case .control(let key):
            return key.hasPrefix("doc-review-")
        default:
            return false
        }
    }

    /// Returns `true` when `action` is exclusively a focus wrapper for a text field (exposed as `AXTextField`
    /// rather than `AXButton` and navigated via `.secondaryTextField(...)` / `.composer`).
    public static func isTextFieldFocusAction(_ action: HitAction) -> Bool {
        switch action {
        case .focusComposer,
             .focusAppWindowFilter,
             .focusDocumentReviewNote,
             .settingsSurfaceAction(.focusSettingsSearch),
             .modalSheetAction(.focusNewSessionPrompt),
             .modalSheetAction(.focusNewSessionFolderSearch),
             .modalSheetAction(.focusPairHostURL),
             .modalSheetAction(.focusPairCode),
             .modalSheetAction(.focusGoalObjective),
             .modalSheetAction(.focusGoalCheckCommand),
             .workSurfaceAction(.focusQuickCapture),
             .routineSurfaceAction(.focusComposerField):
            return true
        default:
            return false
        }
    }

    /// Resolves the deterministic base control key for `region`, honoring explicit `region.controlKey`
    /// while excluding full-window scrim backdrops and text-field focus wrappers.
    public static func resolvedBaseControlKey(
        for region: HitRegion,
        windowSizePt: CGSize,
        sessionId: String? = nil
    ) -> String? {
        if isTextFieldFocusAction(region.action) { return nil }
        if let explicitKey = region.controlKey {
            if explicitKey == "modal:scrim" || explicitKey == "orb-quick:scrim" {
                return nil
            }
            return explicitKey
        }
        return baseControlKey(
            for: region.action,
            rectPt: region.rectPt,
            windowSizePt: windowSizePt,
            sessionId: sessionId
        )
    }

    /// Returns a deterministic stable key for a focusable `HitRegion`, or `nil` for non-focusable
    /// background/layout/scrim/text-field-wrapper regions.
    /// Compiler-exhaustive over every `HitAction` case so new actions can never silently drop from Tab or AX.
    public static func baseControlKey(
        for action: HitAction,
        rectPt: CGRect,
        windowSizePt: CGSize,
        sessionId: String? = nil
    ) -> String? {
        if isTextFieldFocusAction(action) { return nil }
        let sid = sessionId ?? ""
        switch action {
        case .artifactArea, .focusSlot, .startResizeDivider, .focusTerminal,
             .focusComposer, .focusAppWindowFilter, .focusDocumentReviewNote:
            return nil
        case .modalSheetAction(.dismissSheet):
            if rectPt.width >= windowSizePt.width * 0.85 && rectPt.height >= windowSizePt.height * 0.85 {
                return nil
            }
            return "modal:dismiss"
        case .dismissOrbQuickMenu:
            if rectPt.width >= windowSizePt.width * 0.85 && rectPt.height >= windowSizePt.height * 0.85 {
                return nil
            }
            return "orb-quick:dismiss"
        case .modalSheetAction(let mAct):
            return "modal:\(modalActionKey(mAct))"
        case .settingsSurfaceAction(let sAct):
            return "settings:\(settingsActionKey(sAct))"
        case .closeSettings:
            return "close-settings"
        case .executePaletteItem(let cmd):
            return "palette:\(String(describing: cmd))"
        case .exitPaletteActionPanel:
            return "palette:back"
        case .toggleCommandPalette:
            return "toggle-palette"
        case .selectSession(let sid):
            return "session:\(sid)"
        case .carryOverActiveThread(let sourceSid, let backend, let profile):
            return "carry-over:\(sourceSid):\(backend):\(profile ?? "main")"
        case .selectArtifact(let aid):
            return "artifact:\(aid)"
        case .toggleSidebarSubtree(let rootId):
            return "sidebar-subtree:\(rootId)"
        case .toggleSidebarArtifactsExpanded:
            return "sidebar-artifacts-expand"
        case .promptNewSession:
            return "new-session"
        case .archiveActiveSession:
            return "archive-session:\(sid)"
        case .sendPrompt:
            return "send-prompt:\(sid)"
        case .interruptTurn:
            return "interrupt-turn:\(sid)"
        case .toggleVoice:
            return "toggle-voice"
        case .enterVoiceMode:
            return "enter-voice-mode"
        case .exitVoiceMode:
            return "exit-voice-mode"
        case .toggleDesktopPilotMode:
            return "toggle-desktop-pilot"
        case .exitDesktopPilotMode:
            return "exit-desktop-pilot"
        case .voiceModeToggleMute:
            return "voice-mode-mute"
        case .voiceModeOrbTap:
            return "voice-mode-orb"
        case .openMicrophoneSettings:
            return "open-microphone-settings"
        case .dismissAmbientDialogue:
            return "dismiss-ambient-dialogue"
        case .tapCompanionOrb:
            return "companion-orb"
        case .toggleOrbQuickMenu:
            return "orb-quick-menu-toggle"
        case .cycleOrbVesselFinish:
            return "orb-vessel-cycle"
        case .openCompanionSettings:
            return "orb-companion-settings"
        case .toggleFollowProof:
            return "follow-proof-toggle"
        case .cyclePermissionMode:
            return "perm-mode"
        case .toggleSlot(let kind):
            return "slot:\(kind.rawValue)"
        case .toggleFullscreen:
            return "toggle-fullscreen"
        case .toggleTheme:
            return "toggle-theme"
        case .toggleSettings:
            return "toggle-settings"
        case .promptPairing:
            return "pair-host"
        case .approveRequest(let reqId, let remember, let mode, let rev, let ended):
            return "approve:\(sid):\(reqId):\(rev ?? ""):\(ended):\(remember ?? ""):\(mode ?? "")"
        case .denyRequest(let reqId, let cancel, let rev, let ended):
            return "deny:\(sid):\(reqId):\(rev ?? ""):\(ended):\(cancel ? "cancel" : "deny")"
        case .selectQuestionOption(let reqId, let q, let opt, let rev, let ended):
            return "qopt:\(sid):\(reqId):\(rev ?? ""):\(ended):\(q):\(opt)"
        case .submitQuestionAnswers(let reqId, let rev, let ended):
            return "qsubmit:\(sid):\(reqId):\(rev ?? ""):\(ended)"
        case .submitDocumentReview(let artId, let act, let rev):
            return "doc-review-submit:\(artId):\(act):\(rev)"
        case .openDocumentReviewFeedback(let artId, let rev):
            return "doc-review-open:\(artId):\(rev)"
        case .cancelDocumentReviewFeedback:
            return "doc-review-cancel"
        case .retryDocumentReviewDelivery(let artId, let rev):
            return "doc-review-retry:\(artId):\(rev)"
        case .clearAppWindowFilter:
            return "clear-filter-appwin"
        case .selectAppWindow(let wid):
            return "appwin:\(wid)"
        case .refreshAppWindows:
            return "refresh-appwin"
        case .requestScreenCapturePermission:
            return "req-screen-perm"
        case .focusCapturedApp:
            return "focus-captured-app"
        case .clearSelectedAppWindow:
            return "clear-appwin"
        case .snapCapturedAppWindowToChat:
            return "snap-appwin"
        case .grantCapturedAppWindow:
            return "grant-appwin"
        case .revokeDesktopControl:
            return "revoke-desktop-control"
        case .removePendingAttachment(let id):
            return "rm-attach:\(id)"
        case .scrollToLatest:
            return "scroll-latest"
        case .retryOutbox:
            return "retry-outbox"
        case .refreshDiffs:
            return "refresh-diffs"
        case .selectDiffFile(let path):
            return "diff-file:\(path)"
        case .toggleDiffFilesExpanded:
            return "diff-files-expand"
        case .toggleDiffFileReviewed(let path):
            return "diff-review:\(path)"
        case .stepDiffHunk(let dir):
            return "diff-hunk:\(dir >= 0 ? "next" : "prev")"
        case .jumpToNextUnreviewedDiffFile:
            return "diff-next-unreviewed"
        case .askAgentDiffHunk(let path, let idx):
            return "diff-ask:\(path):\(idx)"
        case .toggleDiffChapter(let chapterId):
            return "diff-chapter:\(chapterId)"
        case .mentionDiffFileInChat(let path):
            return "diff-mention:\(path)"
        case .toggleDiffCollapseUnchanged:
            return "diff-collapse-unchanged"
        case .copyTerminalBlockOutput(let id):
            return "term-copy:\(id)"
        case .askAgentTerminalBlock(let id):
            return "term-ask:\(id)"
        case .setFlowDisplayMode(let mode):
            return "flow-mode:\(mode.rawValue)"
        case .selectFlowItem(let id):
            return "flow-item:\(id)"
        case .snoozeFlowItem(let id, _, _):
            return "flow-snooze:\(id)"
        case .unsnoozeFlowItem(let id):
            return "flow-unsnooze:\(id)"
        case .peekFlowProof(let proof):
            return "flow-peek:\(proof.kind.rawValue):\(proof.sessionId):\(proof.artifactId ?? "")"
        case .closeFlowSlot:
            return "flow-close"
        case .toggleFlowShowSnoozed:
            return "flow-snoozed"
        case .toggleFlowCatchUp:
            return "flow-catchup"
        case .speakFlowCatchUp:
            return "flow-speak-catchup"
        case .selectFlowProjectFilter(let proj):
            return "flow-project:\(proj ?? "all")"
        case .launchFlowBlindAudit(let sid, _):
            return "flow-audit:\(sid)"
        case .resumeFlowGoal(let gid, _):
            return "flow-goal-resume:\(gid)"
        case .continueFlowGoal(let gid, let add, _, _):
            return "flow-goal-continue:\(gid):\(add)"
        case .stopFlowGoal(let gid, _):
            return "flow-goal-stop:\(gid)"
        case .openFlowGoalDiffs(let sid):
            return "flow-goal-diffs:\(sid)"
        case .openFlowGoalConstellation(let sid):
            return "flow-goal-constellation:\(sid)"
        case .acceptPendingPeekOffer:
            return "peek-offer-accept"
        case .dismissPendingPeekOffer:
            return "peek-offer-dismiss"
        case .closeFileViewer:
            return "file-viewer-close"
        case .askAgentFileViewer(let s, let e):
            return "file-ask:\(s):\(e)"
        case .closeOrchestrationSlot:
            return "constellation-close"
        case .toggleOrchestrationReplayPlay:
            return "constellation-play"
        case .selectOrchestrationNode(let nid):
            return "constellation-node:\(nid)"
        case .openOrchestrationThread(let sid):
            return "constellation-open:\(sid)"
        case .selectDecisionOption(let aid, let oid):
            return "decision-opt:\(aid):\(oid)"
        case .submitDecisionChoice(let aid, let oid, let rev):
            return "decision-submit:\(aid):\(oid):\(rev)"
        case .peekComparisonArtifact(let aid):
            return "decision-peek:\(aid)"
        case .setWebPreviewViewportMode(let mode):
            return "web-viewport:\(mode.rawValue)"
        case .snapWebPreviewToChat:
            return "web-snap"
        case .snapSwiftUIPreviewToChat:
            return "swiftui-snap"
        case .activatePreviewPort(let port):
            return "preview-port:\(port)"
        case .shutdownOSR:
            return "shutdown-osr"
        case .toggleDeckFan:
            return "toggle-deck"
        case .toggleSkyCards:
            return "toggle-sky-cards"
        case .stageClipboardContext:
            return "ambient-clipboard"
        case .snapFrontmostExternalApp:
            return "ambient-snap"
        case .toggleSpaceSummon:
            return "toggle-summon"
        case .toggleAmbientAutoTuck:
            return "toggle-autotuck"
        case .setAmbientOrbMode(let mode):
            return "ambient-orb-mode:\(mode.rawValue)"
        case .resetAmbientAnchor:
            return "ambient-anchor-reset"
        case .openReviewForwardPanel:
            return "review-forward-open"
        case .closeReviewForwardPanel:
            return "review-forward-close"
        case .refreshReviewForwardInfo:
            return "review-forward-refresh"
        case .confirmReviewForward(let sid, let tid, let digest, let resume):
            return "review-forward-confirm:\(sid):\(tid):\(digest):\(resume ? "1" : "0")"
        case .toggleReviewFindingSelected(let fid):
            return "review-finding-select:\(fid)"
        case .toggleReviewFindingExpanded(let fid):
            return "review-finding-expand:\(fid)"
        case .toggleReviewSelectAll:
            return "review-finding-select-all"
        case .toggleReviewAllowStale:
            return "review-allow-stale"
        case .toggleReviewShowDismissed:
            return "review-show-dismissed"
        case .setReviewFindingState(let fid, let st):
            return "review-finding-state:\(fid):\(st)"
        case .confirmReviewFixSelected(let sid, let tid, let fids, let resume, let stale):
            return "review-fix-selected:\(sid):\(tid):\(fids.count):\(resume ? "1" : "0"):\(stale ? "1" : "0")"
        case .launchCouncil(let sid):
            return "council-launch:\(sid)"
        case .insertReviewPinsToDraft:
            return "review-pins-insert"
        case .clearReviewPins:
            return "review-pins-clear"
        case .toggleToolExpand(let id):
            return "tool-expand:\(id)"
        case .toggleActivityGroup(let id):
            return "activity-group:\(id)"
        case .toggleOverflowExpand(let id):
            return "overflow-expand:\(id)"
        case .toggleLiveThoughtPreview:
            return "live-thought"
        case .toggleChecklistExpanded:
            return "checklist-expand"
        case .speakEntry(let id, _):
            return "speak:\(id)"
        case .stopSpeaking:
            return "stop-speaking"
        case .openWorkspaceFile(let p):
            return "open-file:\(p)"
        case .openWorkspaceFileAtLine(let p, let l):
            return "open-file:\(p):\(l)"
        case .openURL(let u):
            return "open-url:\(u)"
        case .copyTextWithBadge(_, let badgeId):
            return "copy-badge:\(badgeId)"
        case .copyText(let t):
            return "copy:\(t.prefix(24))"
        case .triggerSurfaceAction(let a, _):
            return "surface:\(a)"
        case .undoArtifactRevision(let aid, let rev, _):
            return "undo-artifact:\(aid):\(rev)"
        case .revertCheckpoint(let turn):
            return "revert:\(turn)"
        case .selectScene(let m):
            return "scene:\(m.rawValue)"
        case .setPresentationMode(let m):
            return "pres-mode:\(m.rawValue)"
        case .voiceModeToggleCaptions:
            return "voice-captions"
        case .voiceModeTogglePeek:
            return "voice-peek"
        case .voiceModeCyclePersona:
            return "voice-persona"
        case .voiceModeOpenFlowItem(let sid, let id):
            return "voice-flow-open:\(sid):\(id)"
        case .voiceModeNextFlowItem:
            return "voice-flow-next"
        case .triggerVoicePulse:
            return "voice-pulse"
        case .swiftuiSetMode(let m):
            return "swiftui-mode:\(m.rawValue)"
        case .swiftuiApproveAndRun(let aid, let rev, let digest):
            return "swiftui-run:\(aid):\(rev):\(digest)"
        case .swiftuiRetryBuild(let k):
            return "swiftui-retry:\(k)"
        case .swiftuiToggleShowSource:
            return "swiftui-code"
        case .swiftuiRefreshProjectPreviews:
            return "swiftui-scan"
        case .swiftuiSelectProjectPreview(let pid):
            return "swiftui-preview:\(pid)"
        case .swiftuiConfirmPackageBuild(let pid):
            return "swiftui-pkg-confirm:\(pid)"
        case .swiftuiClearSelectedProjectPreview:
            return "swiftui-preview-list"
        case .swiftuiRefreshSimulators:
            return "swiftui-sim-refresh"
        case .swiftuiSelectSimulator(let udid):
            return "swiftui-sim:\(udid)"
        case .swiftuiClearSelectedSimulator:
            return "swiftui-sim-list"
        case .swiftuiCaptureSimulatorScreenshot(let udid):
            return "swiftui-sim-shot:\(udid)"
        case .swiftuiSimulatorButton(let name):
            return "swiftui-sim-btn:\(name)"
        case .swiftuiSimulatorToggleAppearance:
            return "swiftui-sim-appearance"
        case .swiftuiGrantSimAccess(let sid, let udid):
            return "swiftui-sim-grant:\(sid):\(udid)"
        case .swiftuiRevokeSimGrant(let gid):
            return "swiftui-sim-revoke:\(gid)"
        case .swiftuiRefreshMacAppTargets:
            return "swiftui-macapp-scan"
        case .swiftuiSelectMacAppTarget(let tid):
            return "swiftui-macapp-target:\(tid)"
        case .buildAndRunMacApp(let pkg, let name):
            return "swiftui-macapp-run:\(pkg):\(name)"
        case .stopMacApp:
            return "swiftui-macapp-stop"
        case .swiftuiSendDiagnosticsToAgent:
            return "swiftui-send-error"
        case .swiftuiCycleAppearanceOverride:
            return "swiftui-appearance"
        case .selectOrchestrationEvent(let eid):
            return "constellation-event:\(eid ?? "close")"
        case .setOrchestrationReplayStep(let step):
            return "constellation-step:\(step.map(String.init) ?? "live")"
        case .orchestrationGoalAction(let gid, let act, let rev):
            return "constellation-goal:\(gid):\(act):\(rev)"
        case .toggleReviewLinePin(let sid, let src, let p, let side, let ln, _):
            return "review-pin:\(sid):\(src.rawValue):\(p):\(side):\(ln)"
        case .checkForUpdates:
            return "update-check"
        case .downloadAvailableUpdate:
            return "update-download"
        case .installReadyUpdate:
            return "update-install"
        case .openUpdateReleaseNotes:
            return "update-notes"
        case .toggleAutoCheckUpdates:
            return "update-auto-check"
        case .toggleCompactDrawer:
            return "compact-drawer-toggle"
        case .closeCompactDrawer:
            return "compact-drawer-close"
        case .selectCompactPosture(let posture):
            return "compact-posture:\(posture.rawValue)"
        case .openQRScanner:
            return "pair-open-qr-scanner"
        case .workSurfaceAction(let wAct):
            return "work:\(workActionKey(wAct))"
        case .routineSurfaceAction(let rAct):
            return "routine:\(routineActionKey(rAct))"
        case .inlineMentionAction(let mAct):
            if case .consumeBackdrop = mAct { return nil }
            return "mention:\(inlineMentionActionKey(mAct))"
        }
    }

    private static func inlineMentionActionKey(_ act: InlineMentionHitAction) -> String {
        switch act {
        case .selectAutocomplete(let handle): return "autocomplete:\(handle.lowercased())"
        case .dismissAutocomplete: return "autocomplete-dismiss"
        case .consumeBackdrop: return "backdrop"
        case .toggleBypass: return "bypass-toggle"
        case .retryFailedDraft: return "failed-retry"
        case .restoreFailedDraft: return "failed-restore"
        case .dismissFailedDraft: return "failed-dismiss"
        case .forward(let mid, _): return "forward:\(mid)"
        case .openThread(let cid): return "open:\(cid)"
        case .dismiss(let mid): return "dismiss:\(mid)"
        }
    }

    private static func routineActionKey(_ act: RoutineSurfaceHitAction) -> String {
        switch act {
        case .toggleComposerOpen: return "composer-toggle"
        case .closeComposer: return "composer-close"
        case .focusComposerField(let f): return "composer-field:\(f.rawValue)"
        case .applySchedulePreset(let p): return "preset:\(p)"
        case .cycleComposerRepo: return "composer-repo"
        case .selectComposerBackend(let b): return "composer-backend:\(b)"
        case .cycleComposerProfile: return "composer-profile"
        case .setComposerSessionMode(let m): return "composer-mode:\(m)"
        case .toggleComposerSkipWhenQuotaTight: return "composer-quota-skip"
        case .submitComposer: return "composer-submit"
        case .toggleExpandRoutine(let rid): return "expand:\(rid)"
        case .toggleRoutineEnabled(let rid, let en, _): return "toggle:\(rid):\(en ? "on" : "off")"
        case .runRoutineNow(let rid): return "run:\(rid)"
        case .editRoutine(let rid): return "edit:\(rid)"
        case .archiveRoutine(let rid, _): return "archive:\(rid)"
        case .dismissRoutineDraft(let rid, _): return "dismiss-draft:\(rid)"
        case .openRoutineRunSession(let sid): return "open-session:\(sid)"
        case .dismissRoutineError(let rid): return "dismiss-err:\(rid ?? "global")"
        case .retryFetchRoutines: return "retry-fetch"
        }
    }

    private static func workActionKey(_ act: WorkSurfaceHitAction) -> String {
        switch act {
        case .setGrouping(let mode): return "group:\(mode.rawValue)"
        case .toggleShowDone: return "show-done"
        case .toggleCollapseRunning: return "collapse-running"
        case .toggleUnlinkedSessions: return "unlinked-sessions"
        case .toggleQuickCaptureOpen: return "capture-toggle"
        case .closeQuickCapture: return "capture-close"
        case .setQuickCaptureKind(let k): return "capture-kind:\(k.rawValue)"
        case .focusQuickCapture: return "quick-capture"
        case .toggleQuickCaptureStartGoal: return "capture-goal"
        case .toggleQuickCaptureWorktree: return "capture-worktree"
        case .submitQuickCapture: return "capture-submit"
        case .cycleMilestonesRepoFilter: return "milestones-repo-filter"
        case .toggleActiveMilestoneCollapsed(let mid): return "milestone-collapse:\(mid)"
        case .toggleQuietMilestoneExpanded(let mid): return "milestone-quiet:\(mid)"
        case .toggleNowRunningExpanded: return "now-running"
        case .openNowTriageFlowItem(let fid): return "now-triage:\(fid)"
        case .closeNowTriageFlowItem: return "now-triage-close"
        case .dismissBriefWhisper(let sig): return "brief-dismiss:\(sig)"
        case .selectWorkItem(let wid): return "row:\(wid)"
        case .openWorkDetail(let wid): return "detail:\(wid)"
        case .closeWorkDetail: return "back"
        case .peekWorkProof(let wid, let proof): return "peek:\(wid):\(proof.kind.rawValue)"
        case .markWorkDone(let wid, _): return "done:\(wid)"
        case .reopenWorkItem(let wid, _): return "reopen:\(wid)"
        case .snoozeWorkItem(let wid, _, _): return "snooze:\(wid)"
        case .unsnoozeWorkItem(let wid, _): return "unsnooze:\(wid)"
        case .archiveWorkItem(let wid, _): return "archive:\(wid)"
        case .openGoalLauncherForWork(let wid, _): return "goal:\(wid)"
        case .requestLandWorktree(let wid, _): return "land-req:\(wid)"
        case .confirmLandWorktree(let wid, _): return "land-confirm:\(wid)"
        case .cancelLandWorktree: return "land-cancel"
        case .toggleDetailExecutionHistory: return "detail-exec-history"
        case .promoteUnlinkedSession(let sid, _): return "promote:\(sid)"
        case .openWorkBranchDiffs(let sid): return "branch-diffs:\(sid)"
        case .dismissWorkError(let wid): return "dismiss-err:\(wid)"
        case .undoWorkMutation: return "undo-toast"
        case .dismissWorkUndoToast: return "dismiss-undo-toast"
        case .toggleProjectCollapsed(let project): return "project-collapse:\(project)"
        case .toggleCompletedSubItems(let wid): return "completed-subs:\(wid)"
        }
    }

    private static func modalActionKey(_ act: ModalSheetHitAction) -> String {
        switch act {
        case .dismissSheet: return "dismiss"
        case .selectNewSessionFolder(let i): return "ns-folder-\(i)"
        case .cycleNewSessionFolder(let d): return "ns-cycle-\(d)"
        case .toggleNewSessionFolderBrowser: return "ns-browse"
        case .focusNewSessionFolderSearch: return "ns-folder-search"
        case .toggleNewSessionLocalBrowse: return "ns-local-browse"
        case .navigateLocalDir(let p): return "ns-nav-\(p)"
        case .selectLocalDirAsFolder(let p): return "ns-use-\(p)"
        case .selectNewSessionBackend(let i): return "ns-backend-\(i)"
        case .selectNewSessionProfile(let name): return "ns-profile-\(name)"
        case .refreshNewSessionOptions: return "ns-refresh-options"
        case .openProfileLogin(let p, let b): return "ns-open-login-\(b)-\(p)"
        case .copyProfileLoginCommand: return "ns-copy-login"
        case .selectNewSessionMode(let i): return "ns-mode-\(i)"
        case .focusNewSessionPrompt: return "ns-prompt"
        case .submitNewSession: return "ns-submit"
        case .focusPairHostURL: return "pair-url"
        case .focusPairCode: return "pair-code"
        case .submitPairCode: return "pair-submit"
        case .focusGoalObjective: return "goal-objective"
        case .focusGoalCheckCommand: return "goal-check"
        case .selectGoalTurnBudget(let i): return "goal-turns-\(i)"
        case .selectGoalVerifyBackend(let i): return "goal-verify-\(i)"
        case .submitGoalLauncher: return "goal-submit"
        case .openNewSessionFromGoalLauncher: return "goal-new-session"
        }
    }

    private static func settingsActionKey(_ act: SettingsSurfaceAction) -> String {
        switch act {
        case .selectSettingsCategory(let c): return "cat:\(c.rawValue)"
        case .focusSettingsSearch: return "search"
        case .clearSettingsSearch: return "clear-search"
        case .setLightMode(let l): return "theme:\(l ? "light" : "dark")"
        case .setPaletteContrast(let c): return "contrast:\(c.rawValue)"
        case .selectCompanionPreset(let p): return "preset:\(p.rawValue)"
        case .setCompanionEyeColor(let c): return "eye:\(c.rawValue)"
        case .setCompanionVesselFinish(let f): return "vessel:\(f.rawValue)"
        case .setCompanionExpressivity(let e): return "expr:\(e.rawValue)"
        case .setCompanionIdleStyle(let s): return "idle:\(s.rawValue)"
        case .setPresentationMode(let m): return "pres:\(m.rawValue)"
        case .toggleSpaceSummon: return "summon"
        case .toggleAmbientAutoTuck: return "autotuck"
        case .setAmbientOrbMode(let m): return "orb-mode:\(m.rawValue)"
        case .toggleFiveFingerSpaceGesture: return "five-finger"
        case .setBackdropStyle(let s): return "bg-style:\(s.rawValue)"
        case .setBackdropEnvironment(let e): return "bg-env:\(e.rawValue)"
        case .customizeBackdropWithAgent: return "bg-custom"
        case .resetBackdropDefaults: return "bg-reset"
        case .setPermissionMode(let m): return "perm:\(m)"
        case .setVoiceHoldToTalk(let b): return "voice-htt:\(b)"
        case .setVoiceWakePhrase(let p): return "voice-wake:\(p ?? "off")"
        case .setVoiceAutoSend(let b): return "voice-auto:\(b)"
        case .setVoiceReplyMode(let m): return "voice-reply:\(m.rawValue)"
        case .setVoiceReplyPersona(let p): return "voice-persona:\(p.rawValue)"
        case .auditionVoicePersona(let p): return "voice-audition:\(p.rawValue)"
        case .openPairing: return "open-pairing"
        case .openDesktopPermissions: return "open-desktop-permissions"
        case .setAllowDesktopMode(let enabled): return "desktop-mode:\(enabled)"
        case .setMLXPointerEnabled(let enabled): return "mlx-pointer:\(enabled)"
        case .toggleSlot(let k): return "slot:\(k.rawValue)"
        case .toggleFullscreen: return "fullscreen"
        case .toggleVoice: return "voice"
        case .toggleHud: return "hud"
        case .loadStressTest: return "stress"
        case .shutdownOSR: return "osr-sleep"
        case .closeSettingsSlot: return "close"
        case .checkForUpdates: return "update-check"
        case .downloadAvailableUpdate: return "update-download"
        case .installReadyUpdate: return "update-install"
        case .openUpdateReleaseNotes: return "update-notes"
        case .toggleAutoCheckUpdates: return "update-auto-check"
        case .toggleParkPreferences: return "debug-park-prefs"
        case .selectSettingsNewProfileBackend(let b): return "settings-profile-backend:\(b)"
        case .focusSettingsNewProfileName: return "settings-profile-name"
        case .submitSettingsNewProfile: return "settings-profile-submit"
        case .openSettingsProfileLogin(let n, let b): return "settings-profile-login:\(b):\(n)"
        case .refreshProfilesAndQuota: return "settings-refresh-quota"
        }
    }

    public static func isActionAllowed(_ action: HitAction, in scope: ActiveNavigationScope) -> Bool {
        switch scope {
        case .newSession, .goalLauncher:
            if case .modalSheetAction = action { return true }
            return false
        case .pairHost:
            if case .modalSheetAction = action { return true }
            if case .openQRScanner = action { return true }
            return false
        case .commandPalette:
            switch action {
            case .executePaletteItem, .exitPaletteActionPanel, .toggleCommandPalette:
                return true
            default:
                return false
            }
        case .orbQuickMenu:
            switch action {
            case .toggleSlot(.flow), .enterVoiceMode, .toggleFollowProof, .cycleOrbVesselFinish, .openCompanionSettings:
                return true
            default:
                return false
            }
        case .voiceMode:
            switch action {
            case .voiceModeOrbTap,
                 .voiceModeToggleMute,
                 .exitVoiceMode,
                 .voiceModeToggleCaptions,
                 .voiceModeTogglePeek,
                 .voiceModeCyclePersona,
                 .triggerVoicePulse,
                 .openMicrophoneSettings,
                 .dismissAmbientDialogue,
                 .toggleDeckFan,
                 .voiceModeOpenFlowItem,
                 .voiceModeNextFlowItem,
                 .snoozeFlowItem,
                 .submitDecisionChoice,
                 .approveRequest,
                 .denyRequest,
                 .selectQuestionOption,
                 .submitQuestionAnswers,
                 .toggleSpaceSummon:
                return true
            default:
                return false
            }
        case .settings:
            switch action {
            case .settingsSurfaceAction, .closeSettings:
                return true
            default:
                return false
            }
        case .documentReview:
            switch action {
            case .submitDocumentReview, .cancelDocumentReviewFeedback, .retryDocumentReviewDelivery:
                return true
            default:
                return false
            }
        case .main:
            switch action {
            case .executePaletteItem(.toggleHud):
                return true
            case .modalSheetAction, .executePaletteItem, .exitPaletteActionPanel, .dismissOrbQuickMenu:
                return false
            default:
                return true
            }
        }
    }

    /// Single source of truth for whether a rendered `HitRegion` is interactive in `scope`,
    /// centralizing scrim filtering and orb-popover geometric confinement for both Tab navigation and AX projection.
    public static func isRegionAllowed(
        _ region: HitRegion,
        in scope: ActiveNavigationScope,
        scene: RenderScene,
        windowSizePt: CGSize
    ) -> Bool {
        if region.controlKey == "modal:scrim" || region.controlKey == "orb-quick:scrim" {
            return false
        }
        if case .modalSheetAction(.dismissSheet) = region.action,
           region.rectPt.width >= windowSizePt.width * 0.85 && region.rectPt.height >= windowSizePt.height * 0.85 {
            return false
        }
        if case .dismissOrbQuickMenu = region.action,
           region.rectPt.width >= windowSizePt.width * 0.85 && region.rectPt.height >= windowSizePt.height * 0.85 {
            return false
        }
        if scope == .voiceMode && region.region == .slot {
            // Allow controls inside a visibly peeked companion slot beside Voice Mode
            return true
        }
        guard isActionAllowed(region.action, in: scope) else { return false }
        if scope == .orbQuickMenu {
            guard let orbRect = scene.orbQuickMenuRectPt, !orbRect.isEmpty else { return false }
            let mid = CGPoint(x: region.rectPt.midX, y: region.rectPt.midY)
            guard orbRect.insetBy(dx: -2, dy: -2).contains(mid) else { return false }
        }
        return true
    }

    public static func isSecondaryFieldAllowed(
        _ id: SecondaryTextFieldID,
        in scope: ActiveNavigationScope,
        commandPaletteInActionPanel: Bool? = nil
    ) -> Bool {
        switch scope {
        case .newSession:
            return id == .newSessionFolderSearch || id == .newSessionPrompt
        case .pairHost:
            return id == .pairHostURL || id == .pairHostCode
        case .goalLauncher:
            return id == .goalObjective || id == .goalCheckCommand
        case .commandPalette:
            if let inActionPanel = commandPaletteInActionPanel {
                return inActionPanel ? (id == .commandPaletteSubAction) : (id == .commandPaletteQuery)
            }
            return id == .commandPaletteQuery || id == .commandPaletteSubAction
        case .orbQuickMenu, .voiceMode:
            return false
        case .settings:
            return id == .settingsSearch || id == .settingsNewProfileName
        case .documentReview:
            return id == .documentReviewNote
        case .main:
            return id == .findInThread || id == .appWindowFilter || id == .documentReviewNote || id == .workQuickCapture || id == .routinePrompt || id == .routineSchedule || id == .routineCheckCommand
        }
    }

    /// Builds the exact deterministic list of focusable items in the active scope from the latest rendered scene.
    public static func focusableItems(
        in scene: RenderScene,
        state: WorkspaceState,
        commandPalette: CommandPaletteController
    ) -> [KeyboardFocusItem] {
        let scope = activeScope(state: state, commandPalette: commandPalette)
        let windowSizePt = CGSize(
            width: CGFloat(scene.windowSizePx.width) / CGFloat(max(1, scene.scale)),
            height: CGFloat(scene.windowSizePx.height) / CGFloat(max(1, scene.scale))
        )

        // Collect deduplicated scoped hit-region controls (strictly enabled & confined to active scope)
        let activeSid = scene.activeSessionId ?? state.activeSessionId
        var scopedControls: [KeyboardFocusItem] = []
        var keyCounts: [String: Int] = [:]
        for region in scene.hitRegions {
            guard region.isEnabled else { continue }
            guard isRegionAllowed(region, in: scope, scene: scene, windowSizePt: windowSizePt) else { continue }
            guard let baseKey = resolvedBaseControlKey(
                for: region,
                windowSizePt: windowSizePt,
                sessionId: activeSid
            ) else {
                continue
            }
            let occ = keyCounts[baseKey, default: 0]
            keyCounts[baseKey] = occ + 1
            let uniqueKey = occ == 0 ? baseKey : "\(baseKey)#\(occ)"
            let radius: Float = min(12, Float(min(region.rectPt.width, region.rectPt.height)) * 0.28)
            scopedControls.append(KeyboardFocusItem(
                target: .control(uniqueKey),
                rectPt: region.rectPt,
                cornerRadius: max(6, radius),
                action: region.action,
                region: region.region,
                semantics: region.semantics
            ))
        }

        let scopedFields = scene.secondaryTextFields.filter { field in
            guard isSecondaryFieldAllowed(
                field.id,
                in: scope,
                commandPaletteInActionPanel: commandPalette.isInActionPanel
            ) else { return false }
            if (field.id == .pairHostURL || field.id == .pairHostCode) && state.pairHostSheet.isSubmitting {
                return false
            }
            if (field.id == .newSessionPrompt || field.id == .newSessionFolderSearch) && state.newSessionSheet.isSubmitting {
                return false
            }
            if (field.id == .goalObjective || field.id == .goalCheckCommand) && state.goalLauncherSheet.isSubmitting {
                return false
            }
            return true
        }
        func fieldRegion(_ id: SecondaryTextFieldID) -> FocusRegion {
            switch id {
            case .newSessionFolderSearch, .newSessionPrompt, .pairHostURL, .pairHostCode,
                 .goalObjective, .goalCheckCommand,
                 .commandPaletteQuery, .commandPaletteSubAction:
                return .modal
            case .settingsSearch, .settingsNewProfileName, .appWindowFilter, .documentReviewNote, .workQuickCapture,
                 .routinePrompt, .routineSchedule, .routineCheckCommand:
                return .slot
            case .findInThread:
                return .chatHeader
            }
        }
        func fieldItem(_ id: SecondaryTextFieldID, radius: Float = 10) -> KeyboardFocusItem? {
            guard let f = scopedFields.first(where: { $0.id == id }) else { return nil }
            return KeyboardFocusItem(
                target: .secondaryTextField(f.id),
                rectPt: f.frameRectPt,
                cornerRadius: radius,
                action: nil,
                region: fieldRegion(f.id),
                semantics: .button
            )
        }

        switch scope {
        case .newSession:
            var ordered: [KeyboardFocusItem] = []
            // 1. Folder search field (if open)
            if let fSearch = fieldItem(.newSessionFolderSearch, radius: 9) {
                ordered.append(fSearch)
            }
            // 2. Non-footer, non-close controls in vertical/horizontal order (Browse, folder chips/rows, Backend, Mode)
            let closeBtn = scopedControls.first { $0.target == .control("modal:close") || $0.target == .control("modal:dismiss") }
            let cancelBtn = scopedControls.first { $0.target == .control("modal:cancel") || $0.target == .control("modal:dismiss#1") }
            let submitBtn = scopedControls.first { $0.target == .control("modal:ns-submit") }
            let footerAndCloseTargets: Set<KeyboardFocusTarget> = Set([closeBtn?.target, cancelBtn?.target, submitBtn?.target].compactMap { $0 })
            let middleControls = scopedControls.filter { !footerAndCloseTargets.contains($0.target) }
            ordered.append(contentsOf: middleControls)
            // 3. Prompt text field
            if let promptField = fieldItem(.newSessionPrompt, radius: 10) {
                ordered.append(promptField)
            }
            // 4. Footer CTAs then top-right Close ×
            if let cancelBtn { ordered.append(cancelBtn) }
            if let submitBtn { ordered.append(submitBtn) }
            if let closeBtn { ordered.append(closeBtn) }
            return ordered

        case .pairHost:
            var ordered: [KeyboardFocusItem] = []
            if let urlField = fieldItem(.pairHostURL, radius: 9) { ordered.append(urlField) }
            if let codeField = fieldItem(.pairHostCode, radius: 11) { ordered.append(codeField) }
            let closeBtn = scopedControls.first { $0.target == .control("modal:close") || $0.target == .control("modal:dismiss") }
            let cancelBtn = scopedControls.first { $0.target == .control("modal:cancel") || $0.target == .control("modal:dismiss#1") }
            let submitBtn = scopedControls.first { $0.target == .control("modal:pair-submit") }
            if let cancelBtn { ordered.append(cancelBtn) }
            if let submitBtn { ordered.append(submitBtn) }
            if let closeBtn { ordered.append(closeBtn) }
            return ordered

        case .goalLauncher:
            var ordered: [KeyboardFocusItem] = []
            if let objField = fieldItem(.goalObjective, radius: 10) { ordered.append(objField) }
            if let checkField = fieldItem(.goalCheckCommand, radius: 9) { ordered.append(checkField) }
            let closeBtn = scopedControls.first { $0.target == .control("modal:close") || $0.target == .control("modal:dismiss") }
            let cancelBtn = scopedControls.first { $0.target == .control("modal:cancel") || $0.target == .control("modal:dismiss#1") }
            let submitBtn = scopedControls.first { $0.target == .control("modal:goal-submit") }
            let newSessionBtn = scopedControls.first { $0.target == .control("modal:goal-new-session") }
            let footerAndCloseTargets: Set<KeyboardFocusTarget> = Set([closeBtn?.target, cancelBtn?.target, submitBtn?.target, newSessionBtn?.target].compactMap { $0 })
            let middleControls = scopedControls.filter { !footerAndCloseTargets.contains($0.target) }
            ordered.append(contentsOf: middleControls)
            if let newSessionBtn { ordered.append(newSessionBtn) }
            if let cancelBtn { ordered.append(cancelBtn) }
            if let submitBtn { ordered.append(submitBtn) }
            if let closeBtn { ordered.append(closeBtn) }
            return ordered

        case .commandPalette:
            var ordered: [KeyboardFocusItem] = []
            if let subField = fieldItem(.commandPaletteSubAction, radius: 10) {
                ordered.append(subField)
            } else if let qField = fieldItem(.commandPaletteQuery, radius: 10) {
                ordered.append(qField)
            }
            ordered.append(contentsOf: scopedControls)
            return ordered

        case .orbQuickMenu:
            return scopedControls.sorted { $0.rectPt.minY < $1.rectPt.minY }

        case .voiceMode:
            return scopedControls.sorted { lhs, rhs in
                if abs(lhs.rectPt.minY - rhs.rectPt.minY) > 8 { return lhs.rectPt.minY < rhs.rectPt.minY }
                return lhs.rectPt.minX < rhs.rectPt.minX
            }

        case .settings:
            var ordered: [KeyboardFocusItem] = []
            // 1. Search field + clear button
            if let searchField = fieldItem(.settingsSearch, radius: 9) {
                ordered.append(searchField)
            }
            let clearBtn = scopedControls.first { $0.target == .control("settings:clear-search") }
            if let clearBtn { ordered.append(clearBtn) }
            // 2. Category rail items
            let railItems = scopedControls.filter {
                if case .control(let k) = $0.target { return k.hasPrefix("settings:cat:") }
                return false
            }
            ordered.append(contentsOf: railItems)
            // 3. Visible setting controls
            let closeBtns = scopedControls.filter {
                $0.target == .control("settings:close") || $0.target == .control("close-settings")
            }
            let bodyControls = scopedControls.filter { item in
                guard case .control(let k) = item.target else { return false }
                return k != "settings:clear-search"
                    && !k.hasPrefix("settings:cat:")
                    && k != "settings:close"
                    && k != "close-settings"
            }
            ordered.append(contentsOf: bodyControls)
            // 4. Done / Close
            ordered.append(contentsOf: closeBtns)
            return ordered

        case .documentReview:
            var ordered: [KeyboardFocusItem] = []
            if let noteField = fieldItem(.documentReviewNote, radius: 10) {
                ordered.append(noteField)
            }
            ordered.append(contentsOf: scopedControls)
            return ordered

        case .main:
            var ordered: [KeyboardFocusItem] = []
            // 1. Find-in-Thread bar (if open)
            if let findField = fieldItem(.findInThread, radius: 14) {
                ordered.append(findField)
            }

            // Explicit region-based partitioning (zero pixel heuristics!)
            var sidebarControls: [KeyboardFocusItem] = []
            var chatControls: [KeyboardFocusItem] = []
            var approvalControls: [KeyboardFocusItem] = []
            var capsuleControls: [KeyboardFocusItem] = []
            var slotControls: [KeyboardFocusItem] = []
            var topBarControls: [KeyboardFocusItem] = []

            for item in scopedControls {
                switch item.region {
                case .approval:
                    approvalControls.append(item)
                case .composer:
                    capsuleControls.append(item)
                case .topBar:
                    topBarControls.append(item)
                case .sidebar:
                    sidebarControls.append(item)
                case .chatHeader, .chatBody:
                    if let act = item.action, isApprovalHitAction(act) {
                        approvalControls.append(item)
                    } else {
                        chatControls.append(item)
                    }
                case .slot, .modal, .popover, .voiceMode:
                    slotControls.append(item)
                }
            }

            // 2. Sidebar controls (top to bottom)
            ordered.append(contentsOf: sidebarControls.sorted { lhs, rhs in
                if abs(lhs.rectPt.minY - rhs.rectPt.minY) > 4 { return lhs.rectPt.minY < rhs.rectPt.minY }
                return lhs.rectPt.minX < rhs.rectPt.minX
            })

            // 3. Chat header + inline chat controls
            ordered.append(contentsOf: chatControls)

            // 4. Approval card buttons
            ordered.append(contentsOf: approvalControls)

            // 5. Composer + Capsule controls
            if !state.voiceModeActive && !scene.composerRectPt.isEmpty {
                let compRect = scene.capsuleRectPt.isEmpty ? scene.composerRectPt : scene.composerRectPt.insetBy(dx: -4, dy: -2)
                ordered.append(KeyboardFocusItem(
                    target: .composer,
                    rectPt: compRect,
                    cornerRadius: 10,
                    action: .focusComposer,
                    region: .composer,
                    semantics: .button
                ))
            }
            ordered.append(contentsOf: capsuleControls.sorted { $0.rectPt.minX < $1.rectPt.minX })

            // 6. Active slot secondary text fields (Work Quick Capture, Routine Composer, AppWindow filter, Document Review note) + slot controls
            if let workCap = fieldItem(.workQuickCapture, radius: 10) {
                ordered.append(workCap)
            }
            if let rPrompt = fieldItem(.routinePrompt, radius: 10) {
                ordered.append(rPrompt)
            }
            if let rSched = fieldItem(.routineSchedule, radius: 10) {
                ordered.append(rSched)
            }
            if let rCheck = fieldItem(.routineCheckCommand, radius: 10) {
                ordered.append(rCheck)
            }
            if let appFilter = fieldItem(.appWindowFilter, radius: 10) {
                ordered.append(appFilter)
            }
            if let docNote = fieldItem(.documentReviewNote, radius: 10) {
                ordered.append(docNote)
            }
            ordered.append(contentsOf: slotControls)

            // 7. Top bar controls (left to right)
            ordered.append(contentsOf: topBarControls.sorted { $0.rectPt.minX < $1.rectPt.minX })
            return ordered
        }
    }

    private static func isApprovalHitAction(_ action: HitAction) -> Bool {
        switch action {
        case .approveRequest, .denyRequest, .selectQuestionOption, .submitQuestionAnswers:
            return true
        default:
            return false
        }
    }

    /// Infers the currently active `KeyboardFocusTarget` when `state.keyboardFocusTarget == nil`
    /// so pressing `Tab` from an already-focused text field steps immediately to the next control.
    public static func inferredCurrentTarget(
        state: WorkspaceState,
        commandPalette: CommandPaletteController,
        selection: NativeTextSelectionController
    ) -> KeyboardFocusTarget? {
        if let explicit = state.keyboardFocusTarget { return explicit }
        if state.newSessionSheet.isOpen {
            if state.newSessionSheet.folderBrowserOpen && !state.newSessionSheet.browsingLocalDisk {
                return .secondaryTextField(.newSessionFolderSearch)
            }
            return .secondaryTextField(.newSessionPrompt)
        }
        if state.pairHostSheet.isOpen {
            return state.pairHostSheet.focusedField == .hostURL
                ? .secondaryTextField(.pairHostURL)
                : .secondaryTextField(.pairHostCode)
        }
        if state.goalLauncherSheet.isOpen {
            return state.goalLauncherSheet.focusedField == .checkCommand
                ? .secondaryTextField(.goalCheckCommand)
                : .secondaryTextField(.goalObjective)
        }
        if commandPalette.isOpen {
            return commandPalette.isInActionPanel
                ? .secondaryTextField(.commandPaletteSubAction)
                : .secondaryTextField(.commandPaletteQuery)
        }
        if state.settingsSearchFocused && state.companionSlots.contains(.settings) {
            return .secondaryTextField(.settingsSearch)
        }
        if state.focusTarget == .documentReviewNote && state.documentReviewFeedbackOpenForKey != nil {
            return .secondaryTextField(.documentReviewNote)
        }
        if state.workQuickCaptureOpen && state.workQuickCaptureFocused && state.companionSlots.contains(.flow) && state.activeWorkDetailId == nil && state.activeNowTriageFlowItemId == nil {
            return .secondaryTextField(.workQuickCapture)
        }
        if state.isRoutinesTabActive && state.routineComposer.isOpen,
           let rField = state.routineComposer.focusedField {
            return .secondaryTextField(rField.secondaryFieldID)
        }
        if state.appWindowFilterFocused && state.companionSlots.contains(.appWindow) && state.selectedAppWindowID == nil {
            return .secondaryTextField(.appWindowFilter)
        }
        if selection.searchOpen && (state.focusTarget == .findBar || !state.composerFocused) {
            return .secondaryTextField(.findInThread)
        }
        if state.composerFocused {
            return .composer
        }
        return nil
    }

    /// Zero-allocation lookup of the rendered focus-ring geometry for `target` in `scene`.
    /// Avoids rebuilding `focusableItems` arrays/dictionaries/sorts on 120Hz animation frames.
    private static func findFocusRingGeometry(
        for target: KeyboardFocusTarget,
        in scene: RenderScene,
        state: WorkspaceState,
        commandPalette: CommandPaletteController
    ) -> (rectPt: CGRect, cornerRadius: Float)? {
        let scope = activeScope(state: state, commandPalette: commandPalette)
        switch target {
        case .composer:
            guard scope == .main, !state.voiceModeActive, !scene.composerRectPt.isEmpty else { return nil }
            return (scene.composerRectPt, 14.0)

        case .secondaryTextField(let fieldId):
            guard isSecondaryFieldAllowed(fieldId, in: scope) else { return nil }
            if (fieldId == .pairHostURL || fieldId == .pairHostCode) && state.pairHostSheet.isSubmitting { return nil }
            if (fieldId == .newSessionPrompt || fieldId == .newSessionFolderSearch) && state.newSessionSheet.isSubmitting { return nil }
            if (fieldId == .goalObjective || fieldId == .goalCheckCommand) && state.goalLauncherSheet.isSubmitting { return nil }
            for field in scene.secondaryTextFields where field.id == fieldId {
                let radius: Float
                switch fieldId {
                case .newSessionFolderSearch, .pairHostURL, .goalCheckCommand: radius = 9
                case .pairHostCode: radius = 11
                default: radius = 10
                }
                return (field.frameRectPt, radius)
            }
            return nil

        case .control(let targetKey):
            let windowSizePt = CGSize(
                width: CGFloat(scene.windowSizePx.width) / CGFloat(max(1, scene.scale)),
                height: CGFloat(scene.windowSizePx.height) / CGFloat(max(1, scene.scale))
            )
            let activeSid = scene.activeSessionId ?? state.activeSessionId
            // Split optional `#N` duplicate occurrence suffix without allocating collections
            let desiredBase: Substring
            let desiredOcc: Int
            if let hashIdx = targetKey.lastIndex(of: "#"),
               let parsedOcc = Int(targetKey[targetKey.index(after: hashIdx)...]),
               parsedOcc > 0 {
                desiredBase = targetKey[..<hashIdx]
                desiredOcc = parsedOcc
            } else {
                desiredBase = targetKey[...]
                desiredOcc = 0
            }
            var matchedOcc = 0
            for region in scene.hitRegions {
                guard region.isEnabled else { continue }
                guard isRegionAllowed(region, in: scope, scene: scene, windowSizePt: windowSizePt) else { continue }
                guard let baseKey = resolvedBaseControlKey(
                    for: region,
                    windowSizePt: windowSizePt,
                    sessionId: activeSid
                ) else {
                    continue
                }
                if baseKey[...] == desiredBase {
                    if matchedOcc == desiredOcc {
                        let radius: Float = max(6, min(12, Float(min(region.rectPt.width, region.rectPt.height)) * 0.28))
                        return (region.rectPt, radius)
                    }
                    matchedOcc += 1
                }
            }
            return nil
        }
    }

    /// Renders a crisp, understated monochrome keyboard focus ring (`1.5pt` neutral outline, zero amber)
    /// strictly when `state.keyboardFocusTarget != nil`. Zero-collection-allocation hot path; preserves 0Hz idle suspension.
    public static func renderFocusRingIfActive(
        ctx: RenderContext,
        scene: RenderScene,
        state: WorkspaceState,
        commandPalette: CommandPaletteController
    ) {
        guard let target = state.keyboardFocusTarget else { return }
        guard let focused = findFocusRingGeometry(for: target, in: scene, state: state, commandPalette: commandPalette),
              !focused.rectPt.isNull,
              focused.rectPt.width >= 2,
              focused.rectPt.height >= 2 else {
            return
        }
        let prevLayer = ctx.activeLayer
        ctx.activeLayer = .skyTop
        let pal = ctx.pal
        let r = focused.rectPt.insetBy(dx: -1.5, dy: -1.5)
        let outerHalo = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.14),
            SIMD4<Float>(0.07, 0.08, 0.11, 0.12),
            pal.light
        )
        let ringStroke = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.58),
            SIMD4<Float>(0.07, 0.08, 0.11, 0.54),
            pal.light
        )
        // Soft whisper outer halo + crisp 1.5pt neutral monochrome outline (zero amber!)
        ctx.addSolidRect(
            x: Float(r.minX) - 1.5,
            y: Float(r.minY) - 1.5,
            w: Float(r.width) + 3.0,
            h: Float(r.height) + 3.0,
            radius: focused.cornerRadius + 3.0,
            fill: .zero,
            border: outerHalo,
            borderWidth: 1.5,
            opacity: 1.0
        )
        ctx.addSolidRect(
            x: Float(r.minX),
            y: Float(r.minY),
            w: Float(r.width),
            h: Float(r.height),
            radius: focused.cornerRadius + 1.5,
            fill: .zero,
            border: ringStroke,
            borderWidth: 1.5,
            opacity: 1.0
        )
        ctx.activeLayer = prevLayer
    }
}
