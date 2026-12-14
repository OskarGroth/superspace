import AppKit
import SuperspaceCore

/// Thin, strictly lazy on-demand `NSAccessibility` projection for `MetalWorkspaceView`.
///
/// Lives exclusively in `SuperspaceMetal` so `SuperspaceCore` stays 100% AppKit-free.
/// Zero allocations happen on 120Hz render frames: elements are refreshed only when macOS
/// Accessibility clients (VoiceOver, Raycast, TextExpander, Homerow/Vimac, Voice Control,
/// system dictation, or AX UI tests) query the accessibility tree.
final class WorkspaceAccessibilityBridge {
    enum ActiveModalScope: Equatable {
        case none
        case newSession
        case pairHost
        case commandPalette
        case settings
        case orbQuickMenu
    }

    struct ApprovalSnapshot: Equatable {
        let sessionId: String?
        let requestId: String
        let revision: String?
        let ended: Bool
    }

    weak var hostView: MetalWorkspaceView?

    private lazy var composerElement = ComposerAccessibilityElement(bridge: self)
    private lazy var approvalGroupElement = ApprovalCardAccessibilityElement(bridge: self)
    private var buttonElementsByKey: [String: HitRegionAccessibilityElement] = [:]
    private var orderedHitTargets: [HitRegionAccessibilityElement] = []
    private var chatBlockElementsByKey: [String: ChatBlockAccessibilityElement] = [:]

    init(hostView: MetalWorkspaceView) {
        self.hostView = hostView
    }

    // MARK: - Helpers

    func currentModalScope(for host: MetalWorkspaceView) -> ActiveModalScope {
        if host.state.newSessionSheet.isOpen { return .newSession }
        if host.state.pairHostSheet.isOpen { return .pairHost }
        if host.renderer.commandPalette.isOpen { return .commandPalette }
        if host.state.settingsOpen { return .settings }
        if host.state.showOrbQuickMenu { return .orbQuickMenu }
        return .none
    }

    func screenRect(forViewRectPt rectPt: CGRect) -> NSRect {
        guard let host = hostView, let win = host.window else { return .zero }
        guard !rectPt.isNull, !rectPt.isEmpty else { return .zero }
        let inWindow = host.convert(rectPt, to: nil)
        return win.convertToScreen(inWindow)
    }

    static func clampedRange(_ range: NSRange, utf16Length: Int) -> Range<Int>? {
        guard range.location != NSNotFound, range.location >= 0, range.length >= 0 else { return nil }
        let safeLen = max(0, utf16Length)
        let lo = min(safeLen, range.location)
        let remaining = safeLen - lo
        let clampedLen = min(remaining, range.length)
        return lo..<(lo + clampedLen)
    }

    func postComposerValueChanged() {
        NSAccessibility.post(element: composerElement, notification: .valueChanged)
    }

    func postComposerSelectionChanged() {
        NSAccessibility.post(element: composerElement, notification: .selectedTextChanged)
    }

    /// Posts a polite VoiceOver announcement when macOS VoiceOver is active (strictly zero-cost when off).
    func postAnnouncement(_ text: String, priority: NSAccessibilityPriorityLevel = .medium) {
        guard NSWorkspace.shared.isVoiceOverEnabled,
              let host = hostView else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
            .announcement: trimmed,
            .priority: priority.rawValue
        ]
        NSAccessibility.post(element: host, notification: .announcementRequested, userInfo: userInfo)
    }

    // MARK: - Accessibility Tree Queries (Lazy On-Demand)

    func focusedUIElement() -> Any? {
        guard let host = hostView else { return nil }
        let scope = currentModalScope(for: host)
        if scope == .none,
           !host.state.voiceModeActive,
           host.state.composerFocused,
           let scene = host.renderer.lastScene,
           !scene.composerRectPt.isEmpty {
            return composerElement
        }
        return host
    }

    private func isActionAllowed(_ action: HitAction, in scope: ActiveModalScope, rectPt: CGRect, windowBounds: CGRect) -> Bool {
        switch scope {
        case .newSession, .pairHost:
            guard case .modalSheetAction(let mAct) = action else { return false }
            // Exclude full-window backdrop scrims from button list so they never swallow modal controls
            if mAct == .dismissSheet &&
                rectPt.width >= windowBounds.width * 0.85 &&
                rectPt.height >= windowBounds.height * 0.85 {
                return false
            }
            return true
        case .commandPalette:
            if case .executePaletteItem = action { return true }
            if case .toggleCommandPalette = action { return true }
            if case .exitPaletteActionPanel = action { return true }
            return false
        case .settings:
            if case .settingsSurfaceAction = action { return true }
            if case .closeSettings = action { return true }
            return false
        case .orbQuickMenu:
            switch action {
            case .toggleSlot(.flow), .enterVoiceMode, .toggleFollowProof, .cycleOrbVesselFinish, .openCompanionSettings:
                return true
            case .dismissOrbQuickMenu:
                // Exclude full-window backdrop scrim so it never swallows popover rows
                return !(rectPt.width >= windowBounds.width * 0.85 && rectPt.height >= windowBounds.height * 0.85)
            default:
                return false
            }
        case .none:
            switch action {
            case .modalSheetAction:
                return false
            default:
                return true
            }
        }
    }

    private func isApprovalAction(_ action: HitAction) -> Bool {
        switch action {
        case .approveRequest, .denyRequest, .selectQuestionOption, .submitQuestionAnswers:
            return true
        default:
            return false
        }
    }

    func children() -> [Any] {
        guard let host = hostView, let scene = host.renderer.lastScene else {
            invalidateAllCachedElements()
            return []
        }

        let scope = currentModalScope(for: host)
        let activeSid = scene.activeSessionId ?? host.state.activeSessionId
        let livePending = host.state.pendingRequests.first
        let windowBounds = host.bounds

        var result: [Any] = []
        var approvalButtons: [HitRegionAccessibilityElement] = []
        var standaloneButtons: [HitRegionAccessibilityElement] = []
        var painterOrderedButtons: [HitRegionAccessibilityElement] = []
        var activeButtonKeys: Set<String> = []
        var keyCollisions: [String: Int] = [:]

        // 1. Active composer (`AXTextArea`) — exposed ONLY when no modal/palette/settings/voice sheet occludes it
        if scope == .none, !host.state.voiceModeActive, !scene.composerRectPt.isEmpty {
            result.append(composerElement)
        }

        // 2. Collect visible interactive buttons scoped strictly to the active modal (if any)
        for region in scene.hitRegions {
            guard isActionAllowed(region.action, in: scope, rectPt: region.rectPt, windowBounds: windowBounds) else {
                continue
            }
            guard let descriptor = describeButton(
                for: region,
                state: host.state,
                palette: host.renderer.commandPalette,
                sessionId: activeSid
            ) else { continue }

            let dupIdx = keyCollisions[descriptor.key, default: 0]
            keyCollisions[descriptor.key] = dupIdx + 1
            let uniqueKey = dupIdx == 0 ? descriptor.key : "\(descriptor.key)#\(dupIdx)"
            activeButtonKeys.insert(uniqueKey)

            let elem: HitRegionAccessibilityElement
            if let cached = buttonElementsByKey[uniqueKey],
               cached.isValid,
               cached.sessionId == activeSid,
               cached.modalScope == scope {
                elem = cached
            } else {
                buttonElementsByKey[uniqueKey]?.invalidate()
                elem = HitRegionAccessibilityElement(bridge: self, identifier: uniqueKey)
                buttonElementsByKey[uniqueKey] = elem
            }
            elem.update(
                title: descriptor.title,
                rectPt: region.rectPt,
                action: region.action,
                sessionId: activeSid,
                modalScope: scope,
                approvalSnapshot: descriptor.approvalSnapshot,
                parent: (scope == .none && descriptor.approvalSnapshot != nil) ? approvalGroupElement : host
            )
            painterOrderedButtons.append(elem)
            if scope == .none && descriptor.approvalSnapshot != nil {
                approvalButtons.append(elem)
            } else {
                standaloneButtons.append(elem)
            }
        }
        orderedHitTargets = painterOrderedButtons

        // Explicitly invalidate evicted button elements so externally retained AX handles cannot fire stale actions
        for (key, elem) in buttonElementsByKey where !activeButtonKeys.contains(key) {
            elem.invalidate()
        }
        buttonElementsByKey = buttonElementsByKey.filter { activeButtonKeys.contains($0.key) }

        // 3. Active Approval / Question / Plan card (`AXGroup`) — only when no higher modal is open
        if scope == .none, let pending = livePending {
            let cardRect = scene.approvalCardRectPt ?? {
                let union = approvalButtons.reduce(CGRect.null) { acc, btn in acc.union(btn.rectPt) }
                return union.isNull ? scene.chatColumnRectPt : union.insetBy(dx: -14, dy: -14)
            }()
            approvalGroupElement.update(
                request: pending,
                state: host.state,
                rectPt: cardRect,
                buttonChildren: approvalButtons
            )
            result.append(approvalGroupElement)
        } else {
            approvalGroupElement.invalidate()
        }

        // 4. Standalone buttons (in front-to-back or reading order)
        result.append(contentsOf: standaloneButtons)

        // 5. Visible chat blocks (`AXStaticText`) — only when chat is visible and no modal occludes it
        var activeBlockKeys: Set<String> = []
        if scope == .none && host.state.expansionSpring.position < 0.5 && host.state.isChatVisible {
            var blockOrder: [String] = []
            var blockSlices: [String: [(text: String, blockId: String, trailingJoin: LineJoinSeparator)]] = [:]
            var blockRects: [String: CGRect] = [:]

            for line in host.renderer.selection.lines where line.surface == "chat" {
                let slice = (text: line.text, blockId: line.blockId, trailingJoin: line.trailingJoin)
                if blockSlices[line.blockId] == nil {
                    blockOrder.append(line.blockId)
                    blockSlices[line.blockId] = [slice]
                    blockRects[line.blockId] = line.rectPt
                } else {
                    blockSlices[line.blockId]?.append(slice)
                    blockRects[line.blockId] = (blockRects[line.blockId] ?? line.rectPt).union(line.rectPt)
                }
            }

            for blockId in blockOrder {
                guard let slices = blockSlices[blockId], let rectPt = blockRects[blockId] else { continue }
                let joined = NativeTextSelectionController.joinSelectedSlices(slices)
                guard !joined.isEmpty else { continue }
                let scopedKey = "\(activeSid ?? ""):\(blockId)"
                activeBlockKeys.insert(scopedKey)

                let elem: ChatBlockAccessibilityElement
                if let cached = chatBlockElementsByKey[scopedKey], cached.isValid {
                    elem = cached
                } else {
                    elem = ChatBlockAccessibilityElement(bridge: self, identifier: "chat-block-\(blockId)")
                    chatBlockElementsByKey[scopedKey] = elem
                }
                elem.update(text: joined, rectPt: rectPt)
                result.append(elem)
            }
        }

        for (key, elem) in chatBlockElementsByKey where !activeBlockKeys.contains(key) {
            elem.invalidate()
        }
        chatBlockElementsByKey = chatBlockElementsByKey.filter { activeBlockKeys.contains($0.key) }

        return result
    }

    func hitTest(_ screenPoint: NSPoint) -> Any? {
        guard let host = hostView else { return nil }
        let allChildren = children()
        let scope = currentModalScope(for: host)

        // Exact reverse painter order across ALL interactive buttons (approval + standalone + overlays)
        // matching `RenderScene.topHitRegion(at:)`, so later-painted overlays (e.g. attachment remove)
        // always win over underlying controls.
        for btn in orderedHitTargets.reversed() where btn.isValid && btn.accessibilityFrame().contains(screenPoint) {
            return btn
        }

        if scope == .none,
           approvalGroupElement.isValid,
           approvalGroupElement.accessibilityFrame().contains(screenPoint) {
            return approvalGroupElement
        }

        if scope == .none,
           !host.state.voiceModeActive,
           let scene = host.renderer.lastScene,
           !scene.composerRectPt.isEmpty,
           screenRect(forViewRectPt: scene.composerRectPt).contains(screenPoint) {
            return composerElement
        }

        for child in allChildren.reversed() {
            if let block = child as? ChatBlockAccessibilityElement,
               block.isValid,
               block.accessibilityFrame().contains(screenPoint) {
                return block
            }
        }
        return host
    }

    /// Revalidates that an AX button press is still live, belongs to the current session & modal scope,
    /// and (for approval actions) matches the exact rendered request snapshot (`requestId`, `revision`, `ended`).
    func validateAndPerformPress(for element: HitRegionAccessibilityElement) -> Bool {
        guard let host = hostView,
              element.isValid,
              let action = element.action else {
            return false
        }
        let liveScope = currentModalScope(for: host)
        guard element.modalScope == liveScope else {
            element.invalidate()
            return false
        }
        guard element.sessionId == host.state.activeSessionId else {
            element.invalidate()
            return false
        }

        // Strict snapshot verification for approval/question/plan actions
        if let snap = element.approvalSnapshot {
            guard liveScope == .none,
                  let liveReq = host.state.pendingRequests.first,
                  liveReq.requestId == snap.requestId,
                  liveReq.revision == snap.revision,
                  liveReq.ended == snap.ended,
                  snap.sessionId == host.state.activeSessionId else {
                element.invalidate()
                return false
            }
        }

        // Confirm a matching live region is still rendered in the current scene
        guard let scene = host.renderer.lastScene,
              scene.hitRegions.contains(where: { Self.sameHitAction($0.action, action) }) else {
            element.invalidate()
            return false
        }

        host.controller.handle(action: action)
        host.state.markDirty()
        return true
    }

    private func invalidateAllCachedElements() {
        for elem in buttonElementsByKey.values { elem.invalidate() }
        buttonElementsByKey.removeAll()
        orderedHitTargets.removeAll()
        for elem in chatBlockElementsByKey.values { elem.invalidate() }
        chatBlockElementsByKey.removeAll()
        approvalGroupElement.invalidate()
    }

    // MARK: - Action Labeling & Identity

    private struct ButtonDescriptor {
        let key: String
        let title: String
        let approvalSnapshot: ApprovalSnapshot?
    }

    private func describeButton(
        for region: HitRegion,
        state: WorkspaceState,
        palette: CommandPaletteController,
        sessionId: String?
    ) -> ButtonDescriptor? {
        let sid = sessionId ?? ""
        let action = region.action
        let explicit = region.accessibilityLabel

        switch action {
        case .artifactArea, .focusSlot, .startResizeDivider, .focusComposer, .focusTerminal:
            return nil
        case .copyTerminalBlockOutput(let blockId):
            return ButtonDescriptor(key: "term-copy:\(blockId)", title: explicit ?? "Copy command output", approvalSnapshot: nil)
        case .askAgentTerminalBlock(let blockId):
            return ButtonDescriptor(key: "term-ask:\(blockId)", title: explicit ?? "Ask agent about command", approvalSnapshot: nil)
        case .toggleDiffFilesExpanded:
            return ButtonDescriptor(key: "diff-files-expand:\(sid)", title: explicit ?? "Toggle all changed files", approvalSnapshot: nil)
        case .toggleDiffFileReviewed(let path):
            return ButtonDescriptor(key: "diff-review:\(sid):\(path)", title: explicit ?? "Toggle reviewed for \(path)", approvalSnapshot: nil)
        case .stepDiffHunk(let dir):
            return ButtonDescriptor(key: "diff-hunk-step:\(dir >= 0 ? "next" : "prev")", title: explicit ?? (dir >= 0 ? "Next diff hunk" : "Previous diff hunk"), approvalSnapshot: nil)
        case .jumpToNextUnreviewedDiffFile:
            return ButtonDescriptor(key: "diff-next-unreviewed:\(sid)", title: explicit ?? "Next unreviewed file", approvalSnapshot: nil)
        case .askAgentDiffHunk(let path, let hunkIndex):
            return ButtonDescriptor(key: "diff-ask:\(sid):\(path):\(hunkIndex)", title: explicit ?? "Ask agent about diff hunk", approvalSnapshot: nil)
        case .stageClipboardContext:
            return ButtonDescriptor(key: "ambient-clipboard", title: explicit ?? "Stage clipboard context", approvalSnapshot: nil)
        case .snapFrontmostExternalApp:
            return ButtonDescriptor(key: "ambient-snap-app", title: explicit ?? "Snap frontmost app window", approvalSnapshot: nil)
        case .selectSession(let targetSid):
            let title = explicit ?? (state.sessions.first(where: { $0.id == targetSid })?.title ?? "Session")
            return ButtonDescriptor(key: "session:\(targetSid)", title: "Session: \(title)", approvalSnapshot: nil)
        case .selectArtifact(let aid):
            return ButtonDescriptor(key: "artifact:\(sid):\(aid)", title: explicit ?? "Artifact", approvalSnapshot: nil)
        case .selectScene(let mode):
            return ButtonDescriptor(key: "scene:\(mode.rawValue)", title: explicit ?? "Scene \(mode.rawValue)", approvalSnapshot: nil)
        case .toggleFullscreen:
            let label = explicit ?? (state.expansionSpring.target > 0.5 ? "Exit Fullscreen" : "Fullscreen")
            return ButtonDescriptor(key: "toggle-fullscreen", title: label, approvalSnapshot: nil)
        case .toggleTheme:
            return ButtonDescriptor(key: "toggle-theme", title: explicit ?? "Toggle Theme", approvalSnapshot: nil)
        case .toggleDeckFan:
            return ButtonDescriptor(key: "toggle-deck", title: explicit ?? "Toggle Turn Deck", approvalSnapshot: nil)
        case .toggleSkyCards:
            return ButtonDescriptor(key: "toggle-sky-cards", title: explicit ?? "Toggle Sky Cards", approvalSnapshot: nil)
        case .promptPairing:
            return ButtonDescriptor(key: "pair-host", title: explicit ?? "Pair Host", approvalSnapshot: nil)
        case .sendPrompt:
            return ButtonDescriptor(key: "send-prompt:\(sid)", title: explicit ?? "Send Message", approvalSnapshot: nil)
        case .toggleSlot(let kind):
            return ButtonDescriptor(key: "slot:\(kind.rawValue)", title: explicit ?? "Toggle \(kind.label)", approvalSnapshot: nil)
        case .approveRequest(let reqId, let remember, let mode, let rev, let ended):
            let label: String
            if let explicit {
                label = explicit
            } else if let m = mode {
                label = "Approve (\(permissionModeLabel(m)))"
            } else if remember == "always" {
                label = "Always Allow"
            } else if remember == "session" {
                label = "Allow for Session"
            } else {
                label = "Allow"
            }
            let snap = ApprovalSnapshot(sessionId: sessionId, requestId: reqId, revision: rev, ended: ended)
            let key = "approve:\(sid):\(reqId):\(rev ?? ""):\(ended):\(remember ?? ""):\(mode ?? "")"
            return ButtonDescriptor(key: key, title: label, approvalSnapshot: snap)
        case .denyRequest(let reqId, let cancel, let rev, let ended):
            let label = explicit ?? (ended ? "Dismiss" : (cancel ? "Cancel Turn" : "Deny"))
            let snap = ApprovalSnapshot(sessionId: sessionId, requestId: reqId, revision: rev, ended: ended)
            let key = "deny:\(sid):\(reqId):\(rev ?? ""):\(ended):\(cancel)"
            return ButtonDescriptor(key: key, title: label, approvalSnapshot: snap)
        case .selectQuestionOption(let reqId, let q, let opt, let rev, let ended):
            let snap = ApprovalSnapshot(sessionId: sessionId, requestId: reqId, revision: rev, ended: ended)
            let selected = state.questionDraftAnswers[reqId]?[q] == opt
            let title = explicit ?? (selected ? "\(opt) (Selected)" : opt)
            let key = "qopt:\(sid):\(reqId):\(rev ?? ""):\(ended):\(q):\(opt)"
            return ButtonDescriptor(key: key, title: title, approvalSnapshot: snap)
        case .submitQuestionAnswers(let reqId, let rev, let ended):
            let snap = ApprovalSnapshot(sessionId: sessionId, requestId: reqId, revision: rev, ended: ended)
            let key = "qsubmit:\(sid):\(reqId):\(rev ?? ""):\(ended)"
            return ButtonDescriptor(key: key, title: explicit ?? "Submit Answers", approvalSnapshot: snap)
        case .selectDiffFile(let path):
            return ButtonDescriptor(key: "diff:\(sid):\(path)", title: explicit ?? "Diff: \(path)", approvalSnapshot: nil)
        case .refreshDiffs:
            return ButtonDescriptor(key: "refresh-diffs:\(sid)", title: explicit ?? "Refresh Changes", approvalSnapshot: nil)
        case .cyclePermissionMode:
            let cur = permissionModeLabel(state.activePermissionMode)
            return ButtonDescriptor(key: "perm-mode:\(sid)", title: explicit ?? "Permission Mode: \(cur)", approvalSnapshot: nil)
        case .interruptTurn:
            return ButtonDescriptor(key: "interrupt:\(sid)", title: explicit ?? "Stop Turn", approvalSnapshot: nil)
        case .promptNewSession:
            return ButtonDescriptor(key: "new-session", title: explicit ?? "New Session", approvalSnapshot: nil)
        case .archiveActiveSession:
            return ButtonDescriptor(key: "archive-session:\(sid)", title: explicit ?? "Archive Session", approvalSnapshot: nil)
        case .activatePreviewPort(let port):
            return ButtonDescriptor(key: "preview-port:\(port)", title: explicit ?? "Preview Port \(port)", approvalSnapshot: nil)
        case .triggerSurfaceAction(let act, let label):
            return ButtonDescriptor(key: "surface:\(sid):\(act)", title: explicit ?? label, approvalSnapshot: nil)
        case .copyText(let text):
            let short = text.count > 36 ? String(text.prefix(35)) + "…" : text
            return ButtonDescriptor(key: "copy:\(sid):\(short)", title: explicit ?? "Copy \(short)", approvalSnapshot: nil)
        case .copyTextWithBadge(_, let badgeId):
            return ButtonDescriptor(key: "copy-badge:\(sid):\(badgeId)", title: explicit ?? "Copy", approvalSnapshot: nil)
        case .scrollToLatest:
            return ButtonDescriptor(key: "scroll-latest:\(sid)", title: explicit ?? "Jump to Latest", approvalSnapshot: nil)
        case .speakEntry(let entryId, _):
            return ButtonDescriptor(key: "speak:\(sid):\(entryId)", title: explicit ?? "Speak Reply", approvalSnapshot: nil)
        case .stopSpeaking:
            return ButtonDescriptor(key: "stop-speaking", title: explicit ?? "Stop Speaking", approvalSnapshot: nil)
        case .openURL(let url):
            return ButtonDescriptor(key: "url:\(url)", title: explicit ?? "Open Link", approvalSnapshot: nil)
        case .executePaletteItem(let cmd):
            let label = explicit ?? describePaletteAction(cmd, palette: palette, state: state)
            return ButtonDescriptor(key: "palette:\(cmd)", title: label, approvalSnapshot: nil)
        case .toggleToolExpand(let entryId):
            let expanded = state.expandedToolIds.contains(entryId)
            return ButtonDescriptor(key: "tool:\(sid):\(entryId)", title: explicit ?? (expanded ? "Collapse Tool Details" : "Expand Tool Details"), approvalSnapshot: nil)
        case .toggleActivityGroup(let groupId):
            let expanded = state.expandedActivityGroupIds.contains(groupId)
            return ButtonDescriptor(key: "activity:\(sid):\(groupId)", title: explicit ?? (expanded ? "Collapse Activity Group" : "Expand Activity Group"), approvalSnapshot: nil)
        case .toggleOverflowExpand(let overflowId):
            let expanded = state.expandedOverflowIds.contains(overflowId)
            return ButtonDescriptor(key: "overflow:\(sid):\(overflowId)", title: explicit ?? (expanded ? "Show less" : "Show more"), approvalSnapshot: nil)
        case .toggleLiveThoughtPreview:
            return ButtonDescriptor(key: "toggle-thought:\(sid)", title: explicit ?? "Toggle Live Thought", approvalSnapshot: nil)
        case .toggleChecklistExpanded:
            return ButtonDescriptor(key: "toggle-checklist:\(sid)", title: explicit ?? "Toggle Steps", approvalSnapshot: nil)
        case .revertCheckpoint(let turn):
            return ButtonDescriptor(key: "revert:\(sid):\(turn)", title: explicit ?? "Revert to Checkpoint \(turn)", approvalSnapshot: nil)
        case .toggleVoice:
            return ButtonDescriptor(key: "toggle-voice", title: explicit ?? (state.voiceRecording ? "Stop Voice Recording" : "Start Voice Recording"), approvalSnapshot: nil)
        case .enterVoiceMode:
            return ButtonDescriptor(key: "enter-voice-mode", title: explicit ?? "Start Voice Mode", approvalSnapshot: nil)
        case .exitVoiceMode:
            return ButtonDescriptor(key: "exit-voice-mode", title: explicit ?? "Exit Voice Mode", approvalSnapshot: nil)
        case .voiceModeToggleMute:
            return ButtonDescriptor(key: "voice-mode-mute", title: explicit ?? (state.voiceModeMuted ? "Unmute Microphone" : "Mute Microphone"), approvalSnapshot: nil)
        case .voiceModeOrbTap:
            return ButtonDescriptor(key: "voice-mode-orb", title: explicit ?? (state.isSpeakingReply ? "Interrupt and Listen" : "Living Companion Orb"), approvalSnapshot: nil)
        case .tapCompanionOrb:
            return ButtonDescriptor(key: "companion-orb", title: explicit ?? "Living Glass Companion", approvalSnapshot: nil)
        case .voiceModeToggleCaptions:
            return ButtonDescriptor(key: "voice-mode-captions", title: explicit ?? (state.voiceModeShowCaptions ? "Hide Captions" : "Show Captions"), approvalSnapshot: nil)
        case .voiceModeTogglePeek:
            return ButtonDescriptor(key: "voice-mode-peek", title: explicit ?? (state.voiceModePeekVisible ? "Hide Stage" : "Show Stage"), approvalSnapshot: nil)
        case .voiceModeCyclePersona:
            return ButtonDescriptor(key: "voice-mode-persona", title: explicit ?? "Voice: \(state.voiceReplyPersona.displayName)", approvalSnapshot: nil)
        case .triggerVoicePulse:
            return ButtonDescriptor(key: "voice-pulse", title: explicit ?? "Voice Pulse", approvalSnapshot: nil)
        case .toggleSettings:
            return ButtonDescriptor(key: "toggle-settings", title: explicit ?? "Settings", approvalSnapshot: nil)
        case .closeSettings:
            return ButtonDescriptor(key: "close-settings", title: explicit ?? "Close Settings", approvalSnapshot: nil)
        case .shutdownOSR:
            return ButtonDescriptor(key: "shutdown-osr", title: explicit ?? "Close Web Preview", approvalSnapshot: nil)
        case .modalSheetAction(let act):
            let label = explicit ?? describeModalAction(act, state: state)
            return ButtonDescriptor(key: "modal:\(act)", title: label, approvalSnapshot: nil)
        case .settingsSurfaceAction(let act):
            let label = explicit ?? describeSettingsAction(act, state: state)
            return ButtonDescriptor(key: "settings:\(sid):\(act)", title: label, approvalSnapshot: nil)
        case .removePendingAttachment(let id):
            return ButtonDescriptor(key: "rm-attach:\(id)", title: explicit ?? "Remove Attachment", approvalSnapshot: nil)
        case .retryOutbox:
            return ButtonDescriptor(key: "retry-outbox:\(sid)", title: explicit ?? "Retry Sending", approvalSnapshot: nil)
        case .setPresentationMode(let mode):
            return ButtonDescriptor(key: "pres-mode:\(mode.rawValue)", title: explicit ?? "Presentation Mode: \(mode.rawValue)", approvalSnapshot: nil)
        case .toggleSpaceSummon:
            return ButtonDescriptor(key: "toggle-summon", title: explicit ?? "Toggle Superspace", approvalSnapshot: nil)
        case .toggleAmbientAutoTuck:
            return ButtonDescriptor(key: "toggle-autotuck", title: explicit ?? "Toggle Auto-Tuck", approvalSnapshot: nil)
        case .toggleCommandPalette:
            return ButtonDescriptor(key: "toggle-palette", title: explicit ?? "Command Palette", approvalSnapshot: nil)
        case .exitPaletteActionPanel:
            return ButtonDescriptor(key: "palette-back", title: explicit ?? "Back to Palette Results", approvalSnapshot: nil)
        case .toggleSidebarSubtree(let rootId):
            return ButtonDescriptor(key: "sidebar-subtree:\(rootId)", title: explicit ?? "Toggle Worker Subtree", approvalSnapshot: nil)
        case .toggleSidebarArtifactsExpanded:
            return ButtonDescriptor(key: "sidebar-artifacts-expand", title: explicit ?? (state.sidebarArtifactsExpanded ? "Show Fewer Artifacts" : "Show More Artifacts"), approvalSnapshot: nil)
        case .selectAppWindow(let wid):
            return ButtonDescriptor(key: "appwin:\(wid)", title: explicit ?? "Select App Window", approvalSnapshot: nil)
        case .refreshAppWindows:
            return ButtonDescriptor(key: "refresh-appwin", title: explicit ?? "Refresh App Windows", approvalSnapshot: nil)
        case .requestScreenCapturePermission:
            return ButtonDescriptor(key: "req-screen-perm", title: explicit ?? "Grant Screen Recording Permission", approvalSnapshot: nil)
        case .focusCapturedApp:
            return ButtonDescriptor(key: "focus-captured-app", title: explicit ?? "Focus Captured App", approvalSnapshot: nil)
        case .clearSelectedAppWindow:
            return ButtonDescriptor(key: "clear-appwin", title: explicit ?? "Clear Captured Window", approvalSnapshot: nil)
        case .snapCapturedAppWindowToChat:
            return ButtonDescriptor(key: "snap-appwin", title: explicit ?? "Snap Window to Chat", approvalSnapshot: nil)
        case .focusAppWindowFilter:
            return ButtonDescriptor(key: "filter-appwin", title: explicit ?? "Filter Open Windows", approvalSnapshot: nil)
        case .clearAppWindowFilter:
            return ButtonDescriptor(key: "clear-filter-appwin", title: explicit ?? "Clear Window Filter", approvalSnapshot: nil)
        case .undoArtifactRevision(let aid, let rev, _):
            return ButtonDescriptor(key: "undo-artifact:\(aid):\(rev)", title: explicit ?? "Undo Artifact Change", approvalSnapshot: nil)
        case .selectOrchestrationNode(let nid):
            return ButtonDescriptor(key: "constellation-node:\(nid)", title: explicit ?? "Select Agent Node", approvalSnapshot: nil)
        case .selectOrchestrationEvent(let eid):
            return ButtonDescriptor(key: "constellation-event:\(eid ?? "close")", title: explicit ?? (eid == nil ? "Close Event Inspector" : "Inspect Handoff Event"), approvalSnapshot: nil)
        case .openOrchestrationThread(let sid):
            return ButtonDescriptor(key: "constellation-open:\(sid)", title: explicit ?? "Open Agent Thread", approvalSnapshot: nil)
        case .setOrchestrationReplayStep(let step):
            return ButtonDescriptor(key: "constellation-step:\(step.map(String.init) ?? "live")", title: explicit ?? "Set Replay Step", approvalSnapshot: nil)
        case .toggleOrchestrationReplayPlay:
            return ButtonDescriptor(key: "constellation-play", title: explicit ?? "Toggle Constellation Replay", approvalSnapshot: nil)
        case .orchestrationGoalAction(let gid, let act, _):
            return ButtonDescriptor(key: "constellation-goal:\(gid):\(act)", title: explicit ?? "Goal \(act.capitalized)", approvalSnapshot: nil)
        case .closeOrchestrationSlot:
            return ButtonDescriptor(key: "constellation-close", title: explicit ?? "Close Constellation", approvalSnapshot: nil)
        case .swiftuiSetMode(let mode):
            return ButtonDescriptor(key: "swiftui-mode:\(mode.rawValue)", title: explicit ?? "SwiftUI \(mode.rawValue.capitalized)", approvalSnapshot: nil)
        case .swiftuiApproveAndRun(let aid, let rev, _):
            return ButtonDescriptor(key: "swiftui-run:\(aid):\(rev)", title: explicit ?? "Run SwiftUI Preview", approvalSnapshot: nil)
        case .swiftuiRetryBuild(let key):
            return ButtonDescriptor(key: "swiftui-retry:\(key)", title: explicit ?? "Rebuild SwiftUI Preview", approvalSnapshot: nil)
        case .swiftuiToggleShowSource:
            return ButtonDescriptor(key: "swiftui-code", title: explicit ?? "Toggle SwiftUI Source", approvalSnapshot: nil)
        case .swiftuiRefreshProjectPreviews:
            return ButtonDescriptor(key: "swiftui-scan", title: explicit ?? "Scan SwiftUI Previews", approvalSnapshot: nil)
        case .swiftuiSelectProjectPreview(let pid):
            let item = state.swiftuiProjectPreviews.first(where: { $0.id == pid })
            let label = item.map { "Run Preview \($0.title) (\($0.relativePath):\($0.line))" } ?? "Run Project Preview"
            return ButtonDescriptor(key: "swiftui-preview:\(pid)", title: explicit ?? label, approvalSnapshot: nil)
        case .swiftuiConfirmPackageBuild(let pid):
            let item = state.swiftuiProjectPreviews.first(where: { $0.id == pid })
            let label = item?.buildTargetLabel.map { "Confirm Build for \($0)" } ?? "Confirm Project Build"
            return ButtonDescriptor(key: "swiftui-pkg-confirm:\(pid)", title: explicit ?? label, approvalSnapshot: nil)
        case .swiftuiClearSelectedProjectPreview:
            return ButtonDescriptor(key: "swiftui-preview-list", title: explicit ?? "Back to Previews List", approvalSnapshot: nil)
        case .swiftuiRefreshSimulators:
            return ButtonDescriptor(key: "swiftui-sim-refresh", title: explicit ?? "Refresh iOS Simulators", approvalSnapshot: nil)
        case .swiftuiSelectSimulator(let udid):
            let dev = state.swiftuiSimulators.first(where: { $0.udid == udid })
            let label = dev.map { "\($0.isBooted ? "Attach" : "Boot") \($0.name) (\($0.osVersion))" } ?? "Attach iOS Simulator"
            return ButtonDescriptor(key: "swiftui-sim:\(udid)", title: explicit ?? label, approvalSnapshot: nil)
        case .swiftuiClearSelectedSimulator:
            return ButtonDescriptor(key: "swiftui-sim-list", title: explicit ?? "Choose Simulator Device", approvalSnapshot: nil)
        case .swiftuiCaptureSimulatorScreenshot(let udid):
            return ButtonDescriptor(key: "swiftui-sim-shot:\(udid)", title: explicit ?? "Attach Simulator Screenshot", approvalSnapshot: nil)
        case .swiftuiSimulatorButton(let name):
            return ButtonDescriptor(key: "swiftui-sim-btn:\(name)", title: explicit ?? "Simulator \(name.capitalized) Button", approvalSnapshot: nil)
        case .swiftuiSimulatorToggleAppearance:
            return ButtonDescriptor(key: "swiftui-sim-appearance", title: explicit ?? "Toggle Simulator Appearance", approvalSnapshot: nil)
        case .swiftuiGrantSimAccess(let sid, let udid):
            return ButtonDescriptor(key: "swiftui-sim-grant:\(sid):\(udid)", title: explicit ?? "Allow Agent Simulator Access", approvalSnapshot: nil)
        case .swiftuiRevokeSimGrant(let gid):
            return ButtonDescriptor(key: "swiftui-sim-revoke:\(gid)", title: explicit ?? "Revoke Agent Simulator Access", approvalSnapshot: nil)
        case .swiftuiRefreshMacAppTargets:
            return ButtonDescriptor(key: "swiftui-macapp-scan", title: explicit ?? "Scan SwiftPM Mac Apps", approvalSnapshot: nil)
        case .swiftuiSelectMacAppTarget(let tid):
            return ButtonDescriptor(key: "swiftui-macapp-target:\(tid)", title: explicit ?? "Select SwiftPM Mac App Target", approvalSnapshot: nil)
        case .buildAndRunMacApp(let pkg, let name):
            return ButtonDescriptor(key: "swiftui-macapp-run:\(pkg):\(name)", title: explicit ?? "Build & Run \(name)", approvalSnapshot: nil)
        case .stopMacApp:
            return ButtonDescriptor(key: "swiftui-macapp-stop", title: explicit ?? "Stop Mac App", approvalSnapshot: nil)
        case .swiftuiSendDiagnosticsToAgent:
            return ButtonDescriptor(key: "swiftui-send-error", title: explicit ?? "Send Build Error to Agent", approvalSnapshot: nil)
        case .setFlowDisplayMode(let mode):
            return ButtonDescriptor(key: "flow-mode:\(mode.rawValue)", title: explicit ?? "Flow \(mode.label)", approvalSnapshot: nil)
        case .selectFlowItem(let itemId):
            return ButtonDescriptor(key: "flow-item:\(itemId)", title: explicit ?? "Select Flow Item", approvalSnapshot: nil)
        case .snoozeFlowItem(let itemId, _, _):
            return ButtonDescriptor(key: "flow-snooze:\(itemId)", title: explicit ?? "Snooze 15m", approvalSnapshot: nil)
        case .unsnoozeFlowItem(let itemId):
            return ButtonDescriptor(key: "flow-unsnooze:\(itemId)", title: explicit ?? "Unsnooze", approvalSnapshot: nil)
        case .peekFlowProof(let proof):
            return ButtonDescriptor(key: "flow-peek:\(proof.kind.rawValue):\(proof.sessionId):\(proof.artifactId ?? "")", title: explicit ?? "Peek \(proof.label)", approvalSnapshot: nil)
        case .selectDecisionOption(let aid, let oid):
            return ButtonDescriptor(key: "decision-opt:\(aid):\(oid)", title: explicit ?? "Select Decision Option", approvalSnapshot: nil)
        case .submitDecisionChoice(let aid, let oid, let rev):
            return ButtonDescriptor(key: "decision-submit:\(aid):\(oid):\(rev)", title: explicit ?? "Confirm choice", approvalSnapshot: nil)
        case .peekComparisonArtifact(let aid):
            return ButtonDescriptor(key: "decision-peek:\(aid)", title: explicit ?? "Peek comparison", approvalSnapshot: nil)
        case .acceptPendingPeekOffer:
            return ButtonDescriptor(key: "peek-offer-accept", title: explicit ?? "Peek New Artifact", approvalSnapshot: nil)
        case .dismissPendingPeekOffer:
            return ButtonDescriptor(key: "peek-offer-dismiss", title: explicit ?? "Dismiss Peek Offer", approvalSnapshot: nil)
        case .closeFlowSlot:
            return ButtonDescriptor(key: "flow-close", title: explicit ?? "Close Flow", approvalSnapshot: nil)
        case .toggleFlowShowSnoozed:
            return ButtonDescriptor(key: "flow-toggle-snoozed", title: explicit ?? "Toggle Snoozed Items", approvalSnapshot: nil)
        case .toggleFlowCatchUp:
            return ButtonDescriptor(key: "flow-toggle-catchup", title: explicit ?? "Catch-Up Brief", approvalSnapshot: nil)
        case .speakFlowCatchUp:
            return ButtonDescriptor(key: "flow-speak-catchup", title: explicit ?? "Speak brief", approvalSnapshot: nil)
        case .selectFlowProjectFilter(let proj):
            return ButtonDescriptor(key: "flow-project-filter:\(proj ?? "all")", title: explicit ?? (proj ?? "All"), approvalSnapshot: nil)
        case .launchFlowBlindAudit(let sid, _):
            return ButtonDescriptor(key: "flow-blind-audit:\(sid)", title: explicit ?? "Blind audit", approvalSnapshot: nil)
        case .voiceModeOpenFlowItem(let sid, let itemId):
            return ButtonDescriptor(key: "voice-flow-open:\(sid):\(itemId)", title: explicit ?? "Open", approvalSnapshot: nil)
        case .voiceModeNextFlowItem:
            return ButtonDescriptor(key: "voice-flow-next", title: explicit ?? "Next", approvalSnapshot: nil)
        case .toggleFollowProof:
            return ButtonDescriptor(key: "follow-proof-toggle", title: explicit ?? (state.followProofEnabled ? "Follow Living Proof On" : "Follow Living Proof"), approvalSnapshot: nil)
        case .toggleOrbQuickMenu:
            return ButtonDescriptor(key: "orb-quick-menu-toggle", title: explicit ?? "Companion Quick Actions", approvalSnapshot: nil)
        case .dismissOrbQuickMenu:
            return ButtonDescriptor(key: "orb-quick-menu-dismiss", title: explicit ?? "Dismiss Companion Quick Actions", approvalSnapshot: nil)
        case .cycleOrbVesselFinish:
            return ButtonDescriptor(key: "orb-vessel-cycle", title: explicit ?? "Vessel · \(state.companionVesselFinish.label)", approvalSnapshot: nil)
        case .openCompanionSettings:
            return ButtonDescriptor(key: "orb-companion-settings", title: explicit ?? "Companion Settings", approvalSnapshot: nil)
        case .openWorkspaceFile(let path):
            return ButtonDescriptor(key: "open-file-\(path)", title: explicit ?? "Open \(path)", approvalSnapshot: nil)
        case .openWorkspaceFileAtLine(let path, let line):
            return ButtonDescriptor(key: "open-file-\(path)-\(line)", title: explicit ?? "Open \(path) line \(line)", approvalSnapshot: nil)
        case .askAgentFileViewer(let s, let e):
            return ButtonDescriptor(key: "file-ask-agent-\(s)-\(e)", title: explicit ?? "Ask agent", approvalSnapshot: nil)
        case .closeFileViewer:
            return ButtonDescriptor(key: "file-viewer-close", title: explicit ?? "Close file viewer", approvalSnapshot: nil)
        case .submitDocumentReview(let artId, let act, let rev):
            return ButtonDescriptor(key: "doc-review-\(artId)-\(act)-\(rev)", title: explicit ?? (act == "approve" ? "Proceed" : "Send feedback"), approvalSnapshot: nil)
        case .openDocumentReviewFeedback(let artId, let rev):
            return ButtonDescriptor(key: "doc-review-open-\(artId)-\(rev)", title: explicit ?? "Request changes", approvalSnapshot: nil)
        case .cancelDocumentReviewFeedback:
            return ButtonDescriptor(key: "doc-review-cancel", title: explicit ?? "Cancel", approvalSnapshot: nil)
        case .focusDocumentReviewNote:
            return ButtonDescriptor(key: "doc-review-note", title: explicit ?? "Feedback note", approvalSnapshot: nil)
        case .retryDocumentReviewDelivery(let artId, let rev):
            return ButtonDescriptor(key: "doc-review-retry-\(artId)-\(rev)", title: explicit ?? "Retry delivery", approvalSnapshot: nil)
        case .setWebPreviewViewportMode(let mode):
            return ButtonDescriptor(key: "web-viewport-\(mode.rawValue)", title: explicit ?? "\(mode.label) viewport", approvalSnapshot: nil)
        case .snapWebPreviewToChat:
            return ButtonDescriptor(key: "web-snap-to-chat", title: explicit ?? "Snap to Chat", approvalSnapshot: nil)
        case .snapSwiftUIPreviewToChat:
            return ButtonDescriptor(key: "swiftui-snap-to-chat", title: explicit ?? "Snap to Chat", approvalSnapshot: nil)
        case .openReviewForwardPanel:
            return ButtonDescriptor(key: "review-forward-open", title: explicit ?? "Send findings", approvalSnapshot: nil)
        case .closeReviewForwardPanel:
            return ButtonDescriptor(key: "review-forward-close", title: explicit ?? "Cancel", approvalSnapshot: nil)
        case .refreshReviewForwardInfo:
            return ButtonDescriptor(key: "review-forward-refresh", title: explicit ?? "Refresh", approvalSnapshot: nil)
        case .confirmReviewForward(let sid, let tid, let digest, let resume):
            return ButtonDescriptor(
                key: "review-forward-confirm:\(sid):\(tid):\(digest):\(resume ? "1" : "0")",
                title: explicit ?? "Confirm send findings",
                approvalSnapshot: nil
            )
        case .launchCouncil(let sid):
            return ButtonDescriptor(key: "council-launch:\(sid)", title: explicit ?? "Launch cross-model council", approvalSnapshot: nil)
        case .toggleReviewLinePin(let sid, let source, let path, let lineSide, let lineNumber, _):
            let safePath = ReviewPinModel.sanitizeInline(path, maxChars: 120)
            let sideTag = source == .diff ? (lineSide == "+" ? " added" : (lineSide == "-" ? " removed" : " context")) : ""
            return ButtonDescriptor(
                key: "review-pin:\(sid):\(source.rawValue):\(path):\(lineSide):\(lineNumber)",
                title: explicit ?? "Pin \(safePath)\(sideTag) line \(lineNumber)",
                approvalSnapshot: nil
            )
        case .insertReviewPinsToDraft:
            return ButtonDescriptor(key: "review-pins-insert", title: explicit ?? "Insert pinned lines into draft", approvalSnapshot: nil)
        case .clearReviewPins:
            return ButtonDescriptor(key: "review-pins-clear", title: explicit ?? "Clear pinned review lines", approvalSnapshot: nil)
        case .swiftuiCycleAppearanceOverride:
            return ButtonDescriptor(key: "swiftui-appearance-cycle", title: explicit ?? "Cycle preview appearance", approvalSnapshot: nil)
        }
    }

    private func describeModalAction(_ act: ModalSheetHitAction, state: WorkspaceState) -> String {
        switch act {
        case .dismissSheet: return "Close Sheet"
        case .selectNewSessionFolder(let idx):
            let folders = state.newSessionSheet.folders
            if idx >= 0 && idx < folders.count { return "Folder: \(folders[idx])" }
            return "Select Folder"
        case .cycleNewSessionFolder(let delta):
            return delta < 0 ? "Previous Folder" : "Next Folder"
        case .toggleNewSessionFolderBrowser:
            return "Browse Recent Folders"
        case .toggleNewSessionLocalBrowse:
            return "Browse Local Directories"
        case .navigateLocalDir(let path):
            return "Open Folder \(URL(fileURLWithPath: path).lastPathComponent)"
        case .selectLocalDirAsFolder(let path):
            return "Use Folder \(URL(fileURLWithPath: path).lastPathComponent)"
        case .selectNewSessionBackend(let idx):
            let backends = state.newSessionSheet.backends
            if idx >= 0 && idx < backends.count { return "Backend: \(backends[idx])" }
            return "Select Backend"
        case .selectNewSessionMode(let idx):
            let modes = ["Super", "Auto", "Ask", "Plan"]
            if idx >= 0 && idx < modes.count { return "Permission Mode: \(modes[idx])" }
            return "Select Permission Mode"
        case .focusNewSessionPrompt:
            return "Initial Prompt Field"
        case .submitNewSession:
            return "Start New Session"
        case .focusPairHostURL:
            return "Host URL Field"
        case .focusPairCode:
            return "Pairing Code Field"
        case .submitPairCode:
            return "Connect and Pair Host"
        }
    }

    private func describePaletteAction(_ act: PaletteAction, palette: CommandPaletteController, state: WorkspaceState) -> String {
        if let item = palette.results.first(where: { $0.action == act }) {
            return item.subtitle.isEmpty ? item.title : "\(item.title) — \(item.subtitle)"
        }
        switch act {
        case .selectSession(let sid):
            return "Switch Session: \(state.sessions.first(where: { $0.id == sid })?.title ?? sid)"
        case .selectArtifact(let aid): return "Open Artifact \(aid)"
        case .toggleSlot(let kind): return "Toggle \(kind.label)"
        case .newSession: return "New Session"
        case .toggleFullscreen: return "Toggle Fullscreen"
        case .toggleTheme: return "Toggle Dark / Light Theme"
        case .toggleHud: return "Toggle Telemetry HUD"
        case .openSearch: return "Find in Thread"
        case .promptPairing: return "Pair Host"
        case .cyclePermissionMode: return "Cycle Permission Mode"
        case .interruptTurn: return "Stop Active Turn"
        case .archiveActiveSession: return "Archive Active Session"
        case .refreshDiffs: return "Refresh Changes"
        case .activatePreviewPort(let port): return "Preview Port \(port)"
        case .openSettings: return "Open Settings"
        case .openSettingsCategory(let cat): return "Settings · \(cat.label)"
        case .toggleVoice: return "Toggle Voice"
        case .toggleVoiceMode: return "Voice Mode"
        case .retryOutbox: return "Retry Outbox"
        case .loadChatStressTest: return "Load Chat Stress Test"
        case .toggleOSPlane: return "Toggle OS Space Mode"
        case .toggleAppWindowSlot: return "Toggle Live App Window"
        case .captureAppWindow(let wid): return "Capture App Window \(wid)"
        case .focusAppWindow(let wid): return "Focus App Window \(wid)"
        case .requestBlindReview(let backend): return "Request Blind Review (\(backend))"
        case .requestSessionBlindReview(_, let backend): return "Ask \(backend.capitalized) Blind Review"
        case .openSessionDiffs: return "Peek Changes / Diffs"
        case .openSessionConstellation: return "Open Constellation"
        case .archiveSession: return "Archive Session"
        case .openArtifactFullscreen: return "Open Artifact in Fullscreen"
        case .requestCrossModelHandoff(let backend): return "Handoff to \(backend)"
        case .forkActiveSession: return "Fork Active Session"
        case .undoArtifactChange(_, let rev, _): return "Undo Artifact Change (Rev \(rev))"
        case .openWorkspaceFile(let path): return "Open File \(path)"
        case .launchCouncil: return "Launch cross-model council"
        }
    }

    private func describeSettingsAction(_ act: SettingsSurfaceAction, state: WorkspaceState) -> String {
        switch act {
        case .selectSettingsCategory(let cat):
            return cat == state.selectedSettingsCategory
                ? "Settings Category: \(cat.label) (Selected)"
                : "Settings Category: \(cat.label)"
        case .focusSettingsSearch: return "Search Settings"
        case .clearSettingsSearch: return "Clear Settings Search"
        case .setLightMode(let light): return light ? "Light Theme" : "Dark Theme"
        case .selectCompanionPreset(let preset):
            let active = LivingOrbPreset.matching(
                vessel: state.companionVesselFinish,
                idleStyle: state.companionIdleStyle,
                expressivity: state.companionExpressivity,
                eyeColor: state.companionEyeColor
            ) == preset
            return active
                ? "Companion Preset: \(preset.label) (Selected)"
                : "Companion Preset: \(preset.label)"
        case .setCompanionEyeColor(let color):
            return color == state.companionEyeColor
                ? "Companion Eyes: \(color.label) (Selected)"
                : "Companion Eyes: \(color.label)"
        case .setCompanionVesselFinish(let finish):
            return finish == state.companionVesselFinish
                ? "Companion Vessel Finish: \(finish.label) (Selected)"
                : "Companion Vessel Finish: \(finish.label)"
        case .setCompanionExpressivity(let expr):
            return "Companion Expressivity: \(expr.label)"
        case .setCompanionIdleStyle(let style):
            return "Companion Idle Style: \(style.label)"
        case .setPresentationMode(let mode): return "Presentation Mode: \(mode.label)"
        case .toggleSpaceSummon: return "Toggle OS Space Summon"
        case .toggleAmbientAutoTuck: return "Auto-tuck Floating Orb"
        case .toggleFiveFingerSpaceGesture: return "5-finger Exposé"
        case .setBackdropStyle(let style): return "Backdrop Atmosphere: \(style.label)"
        case .setBackdropEnvironment(let env): return "Backdrop Palette: \(env.label)"
        case .customizeBackdropWithAgent: return "Customize Backdrop with Agent"
        case .resetBackdropDefaults: return "Reset Backdrop Defaults"
        case .setPermissionMode(let mode): return "Active Session Mode: \(permissionModeLabel(mode))"
        case .setVoiceHoldToTalk(let hold): return hold ? "Enable Hold to Talk" : "Disable Hold to Talk"
        case .setVoiceWakePhrase(let phrase): return phrase.map { "Wake Phrase: \($0)" } ?? "Disable Wake Phrase"
        case .setVoiceAutoSend(let auto): return auto ? "Enable Auto-send After Speaking" : "Disable Auto-send After Speaking"
        case .setVoiceReplyMode(let mode): return "Spoken Replies: \(mode.rawValue)"
        case .setVoiceReplyPersona(let persona): return "Voice Persona: \(persona.displayName)"
        case .auditionVoicePersona(let persona): return "Audition Voice: \(persona.displayName)"
        case .openPairing: return "Pair / Switch Host"
        case .toggleSlot(let kind): return "Toggle \(kind.label)"
        case .toggleFullscreen: return "Toggle Fullscreen"
        case .toggleVoice: return "Toggle Voice"
        case .toggleHud: return "Toggle 120Hz HUD"
        case .loadStressTest: return "Load Stress Test (200t)"
        case .shutdownOSR: return "Sleep Chromium OSR"
        case .closeSettingsSlot: return "Close Settings"
        }
    }

    private static func sameHitAction(_ lhs: HitAction, _ rhs: HitAction) -> Bool {
        switch (lhs, rhs) {
        case (.selectSession(let a), .selectSession(let b)): return a == b
        case (.selectArtifact(let a), .selectArtifact(let b)): return a == b
        case (.focusComposer, .focusComposer): return true
        case (.selectScene(let a), .selectScene(let b)): return a == b
        case (.toggleFullscreen, .toggleFullscreen): return true
        case (.toggleTheme, .toggleTheme): return true
        case (.toggleDeckFan, .toggleDeckFan): return true
        case (.toggleSkyCards, .toggleSkyCards): return true
        case (.promptPairing, .promptPairing): return true
        case (.artifactArea, .artifactArea): return true
        case (.sendPrompt, .sendPrompt): return true
        case (.toggleSlot(let a), .toggleSlot(let b)): return a == b
        case (.focusSlot(let a), .focusSlot(let b)): return a == b
        case (.approveRequest(let r1, let m1, let md1, let v1, let e1),
              .approveRequest(let r2, let m2, let md2, let v2, let e2)):
            return r1 == r2 && m1 == m2 && md1 == md2 && v1 == v2 && e1 == e2
        case (.denyRequest(let r1, let c1, let v1, let e1),
              .denyRequest(let r2, let c2, let v2, let e2)):
            return r1 == r2 && c1 == c2 && v1 == v2 && e1 == e2
        case (.selectQuestionOption(let r1, let q1, let o1, let v1, let e1),
              .selectQuestionOption(let r2, let q2, let o2, let v2, let e2)):
            return r1 == r2 && q1 == q2 && o1 == o2 && v1 == v2 && e1 == e2
        case (.submitQuestionAnswers(let r1, let v1, let e1),
              .submitQuestionAnswers(let r2, let v2, let e2)):
            return r1 == r2 && v1 == v2 && e1 == e2
        case (.selectDiffFile(let a), .selectDiffFile(let b)): return a == b
        case (.refreshDiffs, .refreshDiffs): return true
        case (.toggleDiffFilesExpanded, .toggleDiffFilesExpanded): return true
        case (.toggleDiffFileReviewed(let a), .toggleDiffFileReviewed(let b)): return a == b
        case (.stepDiffHunk(let a), .stepDiffHunk(let b)): return a == b
        case (.jumpToNextUnreviewedDiffFile, .jumpToNextUnreviewedDiffFile): return true
        case (.askAgentDiffHunk(let p1, let h1), .askAgentDiffHunk(let p2, let h2)): return p1 == p2 && h1 == h2
        case (.stageClipboardContext, .stageClipboardContext): return true
        case (.snapFrontmostExternalApp, .snapFrontmostExternalApp): return true
        case (.cyclePermissionMode, .cyclePermissionMode): return true
        case (.interruptTurn, .interruptTurn): return true
        case (.promptNewSession, .promptNewSession): return true
        case (.archiveActiveSession, .archiveActiveSession): return true
        case (.activatePreviewPort(let a), .activatePreviewPort(let b)): return a == b
        case (.triggerSurfaceAction(let a1, let l1), .triggerSurfaceAction(let a2, let l2)): return a1 == a2 && l1 == l2
        case (.focusTerminal, .focusTerminal): return true
        case (.copyTerminalBlockOutput(let a), .copyTerminalBlockOutput(let b)): return a == b
        case (.askAgentTerminalBlock(let a), .askAgentTerminalBlock(let b)): return a == b
        case (.copyText(let a), .copyText(let b)): return a == b
        case (.copyTextWithBadge(let t1, let b1), .copyTextWithBadge(let t2, let b2)): return t1 == t2 && b1 == b2
        case (.scrollToLatest, .scrollToLatest): return true
        case (.speakEntry(let e1, let t1), .speakEntry(let e2, let t2)): return e1 == e2 && t1 == t2
        case (.stopSpeaking, .stopSpeaking): return true
        case (.openURL(let a), .openURL(let b)): return a == b
        case (.executePaletteItem(let a), .executePaletteItem(let b)): return a == b
        case (.toggleToolExpand(let a), .toggleToolExpand(let b)): return a == b
        case (.toggleActivityGroup(let a), .toggleActivityGroup(let b)): return a == b
        case (.toggleOverflowExpand(let a), .toggleOverflowExpand(let b)): return a == b
        case (.toggleLiveThoughtPreview, .toggleLiveThoughtPreview): return true
        case (.toggleChecklistExpanded, .toggleChecklistExpanded): return true
        case (.revertCheckpoint(let a), .revertCheckpoint(let b)): return a == b
        case (.toggleVoice, .toggleVoice): return true
        case (.enterVoiceMode, .enterVoiceMode): return true
        case (.exitVoiceMode, .exitVoiceMode): return true
        case (.voiceModeToggleMute, .voiceModeToggleMute): return true
        case (.voiceModeOrbTap, .voiceModeOrbTap): return true
        case (.tapCompanionOrb, .tapCompanionOrb): return true
        case (.voiceModeToggleCaptions, .voiceModeToggleCaptions): return true
        case (.voiceModeTogglePeek, .voiceModeTogglePeek): return true
        case (.voiceModeCyclePersona, .voiceModeCyclePersona): return true
        case (.triggerVoicePulse, .triggerVoicePulse): return true
        case (.toggleSettings, .toggleSettings): return true
        case (.closeSettings, .closeSettings): return true
        case (.shutdownOSR, .shutdownOSR): return true
        case (.startResizeDivider(let a), .startResizeDivider(let b)): return a == b
        case (.modalSheetAction(let a), .modalSheetAction(let b)): return a == b
        case (.settingsSurfaceAction(let a), .settingsSurfaceAction(let b)): return a == b
        case (.removePendingAttachment(let a), .removePendingAttachment(let b)): return a == b
        case (.retryOutbox, .retryOutbox): return true
        case (.setPresentationMode(let a), .setPresentationMode(let b)): return a == b
        case (.toggleSpaceSummon, .toggleSpaceSummon): return true
        case (.toggleAmbientAutoTuck, .toggleAmbientAutoTuck): return true
        case (.toggleCommandPalette, .toggleCommandPalette): return true
        case (.exitPaletteActionPanel, .exitPaletteActionPanel): return true
        case (.toggleSidebarSubtree(let a), .toggleSidebarSubtree(let b)): return a == b
        case (.toggleSidebarArtifactsExpanded, .toggleSidebarArtifactsExpanded): return true
        case (.selectOrchestrationNode(let a), .selectOrchestrationNode(let b)): return a == b
        case (.selectOrchestrationEvent(let a), .selectOrchestrationEvent(let b)): return a == b
        case (.openOrchestrationThread(let a), .openOrchestrationThread(let b)): return a == b
        case (.setOrchestrationReplayStep(let a), .setOrchestrationReplayStep(let b)): return a == b
        case (.toggleOrchestrationReplayPlay, .toggleOrchestrationReplayPlay): return true
        case (.orchestrationGoalAction(let g1, let a1, let r1), .orchestrationGoalAction(let g2, let a2, let r2)):
            return g1 == g2 && a1 == a2 && r1 == r2
        case (.closeOrchestrationSlot, .closeOrchestrationSlot): return true
        case (.selectAppWindow(let a), .selectAppWindow(let b)): return a == b
        case (.refreshAppWindows, .refreshAppWindows): return true
        case (.requestScreenCapturePermission, .requestScreenCapturePermission): return true
        case (.focusCapturedApp, .focusCapturedApp): return true
        case (.clearSelectedAppWindow, .clearSelectedAppWindow): return true
        case (.snapCapturedAppWindowToChat, .snapCapturedAppWindowToChat): return true
        case (.focusAppWindowFilter, .focusAppWindowFilter): return true
        case (.clearAppWindowFilter, .clearAppWindowFilter): return true
        case (.undoArtifactRevision(let a1, let r1, let e1), .undoArtifactRevision(let a2, let r2, let e2)):
            return a1 == a2 && r1 == r2 && e1 == e2
        case (.swiftuiSetMode(let a), .swiftuiSetMode(let b)): return a == b
        case (.swiftuiApproveAndRun(let a1, let r1, let d1), .swiftuiApproveAndRun(let a2, let r2, let d2)):
            return a1 == a2 && r1 == r2 && d1 == d2
        case (.swiftuiRetryBuild(let a), .swiftuiRetryBuild(let b)): return a == b
        case (.swiftuiToggleShowSource, .swiftuiToggleShowSource): return true
        case (.swiftuiRefreshProjectPreviews, .swiftuiRefreshProjectPreviews): return true
        case (.swiftuiSelectProjectPreview(let a), .swiftuiSelectProjectPreview(let b)): return a == b
        case (.swiftuiConfirmPackageBuild(let a), .swiftuiConfirmPackageBuild(let b)): return a == b
        case (.swiftuiClearSelectedProjectPreview, .swiftuiClearSelectedProjectPreview): return true
        case (.swiftuiRefreshSimulators, .swiftuiRefreshSimulators): return true
        case (.swiftuiSelectSimulator(let a), .swiftuiSelectSimulator(let b)): return a == b
        case (.swiftuiClearSelectedSimulator, .swiftuiClearSelectedSimulator): return true
        case (.swiftuiCaptureSimulatorScreenshot(let a), .swiftuiCaptureSimulatorScreenshot(let b)): return a == b
        case (.swiftuiSimulatorButton(let a), .swiftuiSimulatorButton(let b)): return a == b
        case (.swiftuiSimulatorToggleAppearance, .swiftuiSimulatorToggleAppearance): return true
        case (.swiftuiGrantSimAccess(let s1, let u1), .swiftuiGrantSimAccess(let s2, let u2)): return s1 == s2 && u1 == u2
        case (.swiftuiRevokeSimGrant(let a), .swiftuiRevokeSimGrant(let b)): return a == b
        case (.swiftuiRefreshMacAppTargets, .swiftuiRefreshMacAppTargets): return true
        case (.swiftuiSelectMacAppTarget(let a), .swiftuiSelectMacAppTarget(let b)): return a == b
        case (.buildAndRunMacApp(let p1, let n1), .buildAndRunMacApp(let p2, let n2)): return p1 == p2 && n1 == n2
        case (.stopMacApp, .stopMacApp): return true
        case (.swiftuiSendDiagnosticsToAgent, .swiftuiSendDiagnosticsToAgent): return true
        case (.setFlowDisplayMode(let a), .setFlowDisplayMode(let b)): return a == b
        case (.selectFlowItem(let a), .selectFlowItem(let b)): return a == b
        case (.snoozeFlowItem(let a1, let r1, let d1), .snoozeFlowItem(let a2, let r2, let d2)):
            return a1 == a2 && r1 == r2 && d1 == d2
        case (.unsnoozeFlowItem(let a), .unsnoozeFlowItem(let b)): return a == b
        case (.peekFlowProof(let a), .peekFlowProof(let b)): return a == b
        case (.selectDecisionOption(let a1, let o1), .selectDecisionOption(let a2, let o2)):
            return a1 == a2 && o1 == o2
        case (.submitDecisionChoice(let a1, let o1, let r1), .submitDecisionChoice(let a2, let o2, let r2)):
            return a1 == a2 && o1 == o2 && r1 == r2
        case (.peekComparisonArtifact(let a), .peekComparisonArtifact(let b)): return a == b
        case (.acceptPendingPeekOffer, .acceptPendingPeekOffer): return true
        case (.dismissPendingPeekOffer, .dismissPendingPeekOffer): return true
        case (.closeFlowSlot, .closeFlowSlot): return true
        case (.toggleFlowShowSnoozed, .toggleFlowShowSnoozed): return true
        case (.toggleFlowCatchUp, .toggleFlowCatchUp): return true
        case (.speakFlowCatchUp, .speakFlowCatchUp): return true
        case (.selectFlowProjectFilter(let a), .selectFlowProjectFilter(let b)): return a == b
        case (.launchFlowBlindAudit(let s1, let b1), .launchFlowBlindAudit(let s2, let b2)): return s1 == s2 && b1 == b2
        case (.voiceModeOpenFlowItem(let s1, let i1), .voiceModeOpenFlowItem(let s2, let i2)): return s1 == s2 && i1 == i2
        case (.voiceModeNextFlowItem, .voiceModeNextFlowItem): return true
        case (.toggleFollowProof, .toggleFollowProof): return true
        case (.toggleOrbQuickMenu, .toggleOrbQuickMenu): return true
        case (.dismissOrbQuickMenu, .dismissOrbQuickMenu): return true
        case (.cycleOrbVesselFinish, .cycleOrbVesselFinish): return true
        case (.openCompanionSettings, .openCompanionSettings): return true
        case (.openWorkspaceFile(let a), .openWorkspaceFile(let b)): return a == b
        case (.openWorkspaceFileAtLine(let p1, let l1), .openWorkspaceFileAtLine(let p2, let l2)): return p1 == p2 && l1 == l2
        case (.askAgentFileViewer(let s1, let e1), .askAgentFileViewer(let s2, let e2)): return s1 == s2 && e1 == e2
        case (.closeFileViewer, .closeFileViewer): return true
        case (.submitDocumentReview(let a1, let c1, let r1), .submitDocumentReview(let a2, let c2, let r2)):
            return a1 == a2 && c1 == c2 && r1 == r2
        case (.openDocumentReviewFeedback(let a1, let r1), .openDocumentReviewFeedback(let a2, let r2)):
            return a1 == a2 && r1 == r2
        case (.cancelDocumentReviewFeedback, .cancelDocumentReviewFeedback): return true
        case (.focusDocumentReviewNote, .focusDocumentReviewNote): return true
        case (.retryDocumentReviewDelivery(let a1, let r1), .retryDocumentReviewDelivery(let a2, let r2)):
            return a1 == a2 && r1 == r2
        case (.setWebPreviewViewportMode(let a), .setWebPreviewViewportMode(let b)): return a == b
        case (.snapWebPreviewToChat, .snapWebPreviewToChat): return true
        case (.snapSwiftUIPreviewToChat, .snapSwiftUIPreviewToChat): return true
        case (.openReviewForwardPanel, .openReviewForwardPanel): return true
        case (.closeReviewForwardPanel, .closeReviewForwardPanel): return true
        case (.refreshReviewForwardInfo, .refreshReviewForwardInfo): return true
        case (.confirmReviewForward(let s1, let t1, let d1, let r1), .confirmReviewForward(let s2, let t2, let d2, let r2)):
            return s1 == s2 && t1 == t2 && d1 == d2 && r1 == r2
        case (.launchCouncil(let s1), .launchCouncil(let s2)): return s1 == s2
        case (.toggleReviewLinePin(let sid1, let src1, let p1, let side1, let ln1, let sn1), .toggleReviewLinePin(let sid2, let src2, let p2, let side2, let ln2, let sn2)):
            return sid1 == sid2 && src1 == src2 && p1 == p2 && side1 == side2 && ln1 == ln2 && sn1 == sn2
        case (.insertReviewPinsToDraft, .insertReviewPinsToDraft): return true
        case (.clearReviewPins, .clearReviewPins): return true
        case (.swiftuiCycleAppearanceOverride, .swiftuiCycleAppearanceOverride): return true
        default:
            return false
        }
    }
}

// MARK: - Composer `AXTextArea`

private final class ComposerAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?

    init(bridge: WorkspaceAccessibilityBridge) {
        self.bridge = bridge
        super.init()
        setAccessibilityRole(.textArea)
        setAccessibilityIdentifier("superspace-composer")
        setAccessibilityLabel("Message composer")
        setAccessibilityPlaceholderValue("Ask anything…")
    }

    override func accessibilityParent() -> Any? {
        bridge?.hostView
    }

    override func isAccessibilityEnabled() -> Bool {
        guard let bridge, let host = bridge.hostView else { return false }
        return bridge.currentModalScope(for: host) == .none && !host.state.voiceModeActive
    }

    override func accessibilityFrame() -> NSRect {
        guard let bridge, let scene = bridge.hostView?.renderer.lastScene else { return .zero }
        return bridge.screenRect(forViewRectPt: scene.composerRectPt)
    }

    override func isAccessibilityFocused() -> Bool {
        guard let bridge, let host = bridge.hostView else { return false }
        return bridge.currentModalScope(for: host) == .none && host.state.composerFocused
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        guard let bridge, let host = bridge.hostView else { return }
        if focused {
            guard bridge.currentModalScope(for: host) == .none else { return }
            host.controller.setFocus(.composer)
            host.window?.makeFirstResponder(host)
            host.state.markDirty()
        } else if host.state.composerFocused {
            // Only relinquish focus when the composer actually owns it (never dismiss a newer modal)
            host.controller.setFocus(.none)
            host.state.markDirty()
        }
    }

    override func accessibilityValue() -> Any? {
        bridge?.hostView?.state.composerEditor.text ?? ""
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let bridge, let host = bridge.hostView,
              bridge.currentModalScope(for: host) == .none,
              let text = value as? String else { return }
        host.state.composerEditor.setText(text, selectEnd: true, recordUndo: true)
        host.state.markDirty()
        bridge.postComposerValueChanged()
        bridge.postComposerSelectionChanged()
    }

    override func accessibilitySelectedText() -> String? {
        bridge?.hostView?.state.composerEditor.selectedText ?? ""
    }

    override func setAccessibilitySelectedText(_ selectedText: String?) {
        guard let bridge, let host = bridge.hostView,
              bridge.currentModalScope(for: host) == .none,
              let replacement = selectedText else { return }
        host.state.composerEditor.insertText(replacement, replacementRangeUTF16: nil)
        host.state.markDirty()
        bridge.postComposerValueChanged()
        bridge.postComposerSelectionChanged()
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        bridge?.hostView?.state.composerEditor.selectedNSRange ?? NSRange(location: 0, length: 0)
    }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard let bridge, let host = bridge.hostView,
              bridge.currentModalScope(for: host) == .none else { return }
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: host.state.composerEditor.utf16Length) else {
            return
        }
        host.state.composerEditor.setSelection(utf16Range: clamped, anchor: clamped.lowerBound)
        host.state.markDirty()
        bridge.postComposerSelectionChanged()
    }

    override func accessibilityNumberOfCharacters() -> Int {
        bridge?.hostView?.state.composerEditor.utf16Length ?? 0
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        guard let host = bridge?.hostView else { return NSRange(location: 0, length: 0) }
        let totalLen = host.state.composerEditor.utf16Length
        guard totalLen > 0 else { return NSRange(location: 0, length: 0) }
        guard let scene = host.renderer.lastScene,
              let layout = scene.composerLayout,
              !layout.lines.isEmpty else {
            return NSRange(location: 0, length: totalLen)
        }
        let scrollY = host.state.composerEditor.scrollY
        let visibleH = Float(max(1, scene.composerRectPt.height))
        var firstUTF16: Int?
        var lastUTF16: Int?
        for line in layout.lines {
            let lineTop = line.yPt - scrollY
            let lineBottom = lineTop + layout.lineHeightPt
            if lineBottom >= 0 && lineTop <= visibleH {
                if firstUTF16 == nil { firstUTF16 = line.utf16Start }
                lastUTF16 = line.utf16End
            }
        }
        guard let lo = firstUTF16, let hi = lastUTF16, hi >= lo else {
            return NSRange(location: 0, length: totalLen)
        }
        let clampedLo = max(0, min(totalLen, lo))
        let clampedHi = max(clampedLo, min(totalLen, hi))
        return NSRange(location: clampedLo, length: clampedHi - clampedLo)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        guard let host = bridge?.hostView,
              let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: host.state.composerEditor.utf16Length) else {
            return nil
        }
        let nsRange = NSRange(location: clamped.lowerBound, length: clamped.upperBound - clamped.lowerBound)
        return host.state.composerEditor.substring(forUTF16Range: nsRange)
    }

    override func accessibilityLine(for index: Int) -> Int {
        guard let host = bridge?.hostView else {
            return NSNotFound
        }
        let layout = host.resolvedComposerLayout()
        return layout.accessibilityLineIndex(
            forUTF16: index,
            totalUTF16Length: host.state.composerEditor.utf16Length
        )
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        guard let host = bridge?.hostView else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return host.resolvedComposerLayout().utf16Range(forLine: line)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let bridge,
              let host = bridge.hostView,
              let scene = host.renderer.lastScene else {
            return .zero
        }
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: host.state.composerEditor.utf16Length) else {
            return .zero
        }
        let layout = host.resolvedComposerLayout()
        if !scene.composerRectPt.isEmpty {
            if clamped.lowerBound < clamped.upperBound {
                let rects = layout.selectionRectsPt(
                    for: clamped,
                    in: scene.composerRectPt,
                    scrollY: host.state.composerEditor.scrollY,
                    atlas: host.renderer.atlas
                )
                let union = rects.reduce(CGRect.null) { $0.union($1) }
                if !union.isNull {
                    return bridge.screenRect(forViewRectPt: union)
                }
            }
            let caretRectPt = layout.caretRectPt(
                forUTF16: clamped.lowerBound,
                in: scene.composerRectPt,
                scrollY: host.state.composerEditor.scrollY,
                atlas: host.renderer.atlas
            )
            return bridge.screenRect(forViewRectPt: caretRectPt)
        }
        return bridge.screenRect(forViewRectPt: scene.composerCaretRectPt)
    }
}

// MARK: - Approval Card `AXGroup`

private final class ApprovalCardAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private var rectPt: CGRect = .zero
    private var buttonChildren: [HitRegionAccessibilityElement] = []
    private var summaryLabel: String = "Approval request"
    private(set) var isValid: Bool = false

    init(bridge: WorkspaceAccessibilityBridge) {
        self.bridge = bridge
        super.init()
        setAccessibilityRole(.group)
        setAccessibilityRoleDescription("approval request")
        setAccessibilityIdentifier("superspace-approval-card")
    }

    func invalidate() {
        isValid = false
        buttonChildren = []
        rectPt = .zero
    }

    func update(
        request: PendingRequestModel,
        state: WorkspaceState,
        rectPt: CGRect,
        buttonChildren: [HitRegionAccessibilityElement]
    ) {
        self.isValid = true
        self.rectPt = rectPt
        self.buttonChildren = buttonChildren

        // Include ALL user-relevant safety context (never expose silent `revision`!)
        var parts: [String] = []
        let header = ApprovalCardView.formattedHeaderTitle(for: request)
        if !header.isEmpty { parts.append(header) }
        if request.ended {
            parts.append("Ended — can only dismiss")
        }
        if let mcp = request.mcpBadge, !mcp.isEmpty {
            parts.append(request.mcpUntrusted ? "Untrusted MCP: \(mcp)" : "MCP: \(mcp)")
        }
        if let net = request.networkBadge, !net.isEmpty {
            parts.append("Network: \(net)")
        }
        if let path = request.blockedPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            parts.append("Path: \(path)")
        }
        if let cwd = (request.inputCwd ?? state.activeSessionCwd)?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            parts.append("Folder: \(cwd)")
        }
        if let reason = request.decisionReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            parts.append("Reason: \(reason)")
        }
        if let desc = request.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            parts.append(desc)
        }
        let cmd = request.inputSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cmd.isEmpty && request.kind != "plan" {
            parts.append("Command: \(cmd)")
        }
        if request.kind == "plan", let plan = request.plan?.trimmingCharacters(in: .whitespacesAndNewlines), !plan.isEmpty {
            let cleanPlan = MarkdownParser.cleanInlineMarkdown(plan)
            parts.append("Plan: \(cleanPlan)")
        }
        if request.kind == "question" && !request.questions.isEmpty {
            let answers = state.questionDraftAnswers[request.requestId] ?? [:]
            for q in request.questions {
                let chosen = answers[q.question] ?? "Unselected"
                parts.append("Question: \(q.question) (Selected: \(chosen))")
            }
        }
        summaryLabel = parts.isEmpty ? "Approval request" : parts.joined(separator: ". ")
    }

    func hitTestButton(at screenPoint: NSPoint) -> HitRegionAccessibilityElement? {
        guard isValid else { return nil }
        for btn in buttonChildren.reversed() where btn.isValid && btn.accessibilityFrame().contains(screenPoint) {
            return btn
        }
        return nil
    }

    override func accessibilityParent() -> Any? {
        bridge?.hostView
    }

    override func accessibilityLabel() -> String? {
        summaryLabel
    }

    override func accessibilityFrame() -> NSRect {
        guard isValid else { return .zero }
        return bridge?.screenRect(forViewRectPt: rectPt) ?? .zero
    }

    override func accessibilityChildren() -> [Any]? {
        isValid ? buttonChildren : []
    }
}

// MARK: - Visible Hit Region `AXButton`

final class HitRegionAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private weak var parentElement: AnyObject?
    private(set) var rectPt: CGRect = .zero
    private var title: String = ""
    private(set) var action: HitAction?
    private(set) var sessionId: String?
    private(set) var modalScope: WorkspaceAccessibilityBridge.ActiveModalScope = .none
    private(set) var approvalSnapshot: WorkspaceAccessibilityBridge.ApprovalSnapshot?
    private(set) var isValid: Bool = false

    init(bridge: WorkspaceAccessibilityBridge, identifier: String) {
        self.bridge = bridge
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityIdentifier(identifier)
    }

    func update(
        title: String,
        rectPt: CGRect,
        action: HitAction,
        sessionId: String?,
        modalScope: WorkspaceAccessibilityBridge.ActiveModalScope,
        approvalSnapshot: WorkspaceAccessibilityBridge.ApprovalSnapshot?,
        parent: AnyObject?
    ) {
        self.title = title
        self.rectPt = rectPt
        self.action = action
        self.sessionId = sessionId
        self.modalScope = modalScope
        self.approvalSnapshot = approvalSnapshot
        self.parentElement = parent
        self.isValid = true
    }

    func invalidate() {
        self.isValid = false
        self.action = nil
        self.approvalSnapshot = nil
        self.rectPt = .zero
    }

    override func accessibilityParent() -> Any? {
        parentElement ?? bridge?.hostView
    }

    override func isAccessibilityEnabled() -> Bool {
        isValid
    }

    override func accessibilityTitle() -> String? {
        title
    }

    override func accessibilityLabel() -> String? {
        title
    }

    override func accessibilityFrame() -> NSRect {
        guard isValid else { return .zero }
        return bridge?.screenRect(forViewRectPt: rectPt) ?? .zero
    }

    override func accessibilityPerformPress() -> Bool {
        bridge?.validateAndPerformPress(for: self) ?? false
    }
}

// MARK: - Visible Chat Block `AXStaticText`

private final class ChatBlockAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private var text: String = ""
    private var rectPt: CGRect = .zero
    private(set) var isValid: Bool = false

    init(bridge: WorkspaceAccessibilityBridge, identifier: String) {
        self.bridge = bridge
        super.init()
        setAccessibilityRole(.staticText)
        setAccessibilityIdentifier(identifier)
    }

    func update(text: String, rectPt: CGRect) {
        self.text = text
        self.rectPt = rectPt
        self.isValid = true
    }

    func invalidate() {
        self.isValid = false
        self.rectPt = .zero
    }

    override func accessibilityParent() -> Any? {
        bridge?.hostView
    }

    override func accessibilityValue() -> Any? {
        text
    }

    override func accessibilityLabel() -> String? {
        text
    }

    override func accessibilityFrame() -> NSRect {
        guard isValid else { return .zero }
        return bridge?.screenRect(forViewRectPt: rectPt) ?? .zero
    }
}
