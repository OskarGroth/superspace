import AppKit
import SuperspaceCore

/// Thin, strictly lazy on-demand `NSAccessibility` projection for `MetalWorkspaceView`.
///
/// Lives exclusively in `SuperspaceMetal` so `SuperspaceCore` stays 100% AppKit-free.
/// Zero allocations happen on 120Hz render frames: elements are refreshed only when macOS
/// Accessibility clients (VoiceOver, Raycast, TextExpander, Homerow/Vimac, Voice Control,
/// system dictation, or AX UI tests) query the accessibility tree.
final class WorkspaceAccessibilityBridge {
    struct ApprovalSnapshot: Equatable {
        let sessionId: String?
        let requestId: String
        let revision: String?
        let ended: Bool
    }

    weak var hostView: MetalWorkspaceView?

    private var composerElementsBySessionKey: [String: ComposerAccessibilityElement] = [:]
    private var approvalGroupElement: ApprovalCardAccessibilityElement? = nil
    private var approvalGroupSnapshotKey: String? = nil
    private var secondaryFieldElementsById: [SecondaryTextFieldID: SecondaryTextFieldAccessibilityElement] = [:]
    private var orderedSecondaryFields: [SecondaryTextFieldAccessibilityElement] = []
    private var buttonElementsByKey: [String: HitRegionAccessibilityElement] = [:]
    private var buttonElementsByControlKey: [String: HitRegionAccessibilityElement] = [:]
    private var orderedHitTargets: [HitRegionAccessibilityElement] = []
    private var chatBlockElementsByKey: [String: ChatBlockAccessibilityElement] = [:]

    init(hostView: MetalWorkspaceView) {
        self.hostView = hostView
    }

    // MARK: - Helpers

    func currentModalScope(for host: MetalWorkspaceView) -> ActiveNavigationScope {
        KeyboardFocusNavigator.activeScope(state: host.state, commandPalette: host.renderer.commandPalette)
    }

    private func activeComposerElement(for host: MetalWorkspaceView) -> ComposerAccessibilityElement {
        let sid = host.state.activeSessionId
        let epoch = host.state.modalInstanceEpoch
        let key = sid ?? ""
        for (k, elem) in composerElementsBySessionKey where k != key {
            elem.invalidate()
        }
        composerElementsBySessionKey = composerElementsBySessionKey.filter { $0.key == key }
        if let existing = composerElementsBySessionKey[key],
           existing.isValid,
           existing.boundSessionId == sid,
           existing.boundModalEpoch == epoch {
            return existing
        }
        composerElementsBySessionKey[key]?.invalidate()
        let created = ComposerAccessibilityElement(bridge: self, sessionId: sid, modalEpoch: epoch)
        composerElementsBySessionKey[key] = created
        return created
    }

    private func resolveApprovalGroupElement(for pending: PendingRequestModel?, sessionId: String?, modalEpoch: UInt64) -> ApprovalCardAccessibilityElement? {
        guard let pending else {
            approvalGroupElement?.invalidate()
            approvalGroupElement = nil
            approvalGroupSnapshotKey = nil
            return nil
        }
        let snapKey = "\(sessionId ?? ""):\(pending.requestId):\(pending.revision ?? ""):\(pending.ended):\(modalEpoch)"
        if let existing = approvalGroupElement, existing.isValid, approvalGroupSnapshotKey == snapKey {
            return existing
        }
        approvalGroupElement?.invalidate()
        let created = ApprovalCardAccessibilityElement(bridge: self)
        approvalGroupElement = created
        approvalGroupSnapshotKey = snapKey
        return created
    }

    private func isSecondaryFieldAllowed(_ id: SecondaryTextFieldID, in scope: ActiveNavigationScope, host: MetalWorkspaceView) -> Bool {
        switch scope {
        case .newSession:
            return id == .newSessionFolderSearch || id == .newSessionPrompt
        case .pairHost:
            return id == .pairHostURL || id == .pairHostCode
        case .commandPalette:
            // Strictly match live Stage-1 vs Stage-2 state so pre-render queries after Action Panel toggle never mint a stale field under the new epoch!
            return host.renderer.commandPalette.isInActionPanel
                ? (id == .commandPaletteSubAction)
                : (id == .commandPaletteQuery)
        case .settings:
            return id == .settingsSearch
        case .orbQuickMenu:
            return false
        case .documentReview:
            return id == .documentReviewNote
        case .main:
            return id == .findInThread || id == .appWindowFilter || id == .documentReviewNote
        }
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
        guard let host = hostView else { return }
        let key = host.state.activeSessionId ?? ""
        if let elem = composerElementsBySessionKey[key], elem.isValid {
            NSAccessibility.post(element: elem, notification: .valueChanged)
        }
    }

    func postComposerSelectionChanged() {
        guard let host = hostView else { return }
        let key = host.state.activeSessionId ?? ""
        if let elem = composerElementsBySessionKey[key], elem.isValid {
            NSAccessibility.post(element: elem, notification: .selectedTextChanged)
        }
    }

    func postSecondaryFieldValueChanged(_ fieldId: SecondaryTextFieldID) {
        // SECURITY INVARIANT: Never emit valueChanged notifications for secure pairing credentials
        guard fieldId != .pairHostCode else { return }
        if let elem = secondaryFieldElementsById[fieldId], elem.isValid {
            NSAccessibility.post(element: elem, notification: .valueChanged)
        }
    }

    func postSecondaryFieldSelectionChanged(_ fieldId: SecondaryTextFieldID) {
        guard fieldId != .pairHostCode else { return }
        if let elem = secondaryFieldElementsById[fieldId], elem.isValid {
            NSAccessibility.post(element: elem, notification: .selectedTextChanged)
        }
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
        // Refresh cached elements lazily if a scene is available so AX focus always resolves to a live child
        if let scene = host.renderer.lastScene {
            if let fid = host.activeFocusedSecondaryFieldID(),
               isSecondaryFieldAllowed(fid, in: scope, host: host),
               let field = scene.secondaryTextField(fid) {
                let elem = upsertSecondaryFieldElement(for: field, scope: scope, host: host)
                return elem
            }
            if case .control(let controlKey) = host.state.keyboardFocusTarget {
                if let cached = buttonElementsByControlKey[controlKey],
                   validateHitRegionElement(cached, requireEnabled: true) {
                    return cached
                }
                _ = children()
                if let refreshed = buttonElementsByControlKey[controlKey],
                   validateHitRegionElement(refreshed, requireEnabled: true) {
                    return refreshed
                }
            }
            if scope == .main,
               !host.state.voiceModeActive,
               host.state.composerFocused,
               !scene.composerRectPt.isEmpty {
                return activeComposerElement(for: host)
            }
        }
        return host
    }

    private func upsertSecondaryFieldElement(
        for field: RenderedSecondaryTextField,
        scope: ActiveNavigationScope,
        host: MetalWorkspaceView
    ) -> SecondaryTextFieldAccessibilityElement {
        let activeSid = host.state.activeSessionId
        let liveEpoch = host.state.modalInstanceEpoch
        let reviewKey = (field.id == .documentReviewNote) ? host.state.documentReviewFeedbackOpenForKey : nil
        let elem: SecondaryTextFieldAccessibilityElement
        if let existing = secondaryFieldElementsById[field.id],
           existing.isValid,
           existing.boundScope == scope,
           existing.boundSessionId == activeSid,
           existing.boundModalEpoch == liveEpoch,
           existing.boundReviewKey == reviewKey {
            elem = existing
        } else {
            secondaryFieldElementsById[field.id]?.invalidate()
            elem = SecondaryTextFieldAccessibilityElement(
                bridge: self,
                fieldId: field.id,
                boundScope: scope,
                boundSessionId: activeSid,
                boundReviewKey: reviewKey,
                boundModalEpoch: liveEpoch
            )
            secondaryFieldElementsById[field.id] = elem
        }
        elem.update(field: field)
        return elem
    }

    private func isActionAllowed(
        _ action: HitAction,
        in scope: ActiveNavigationScope,
        rectPt: CGRect,
        scene: RenderScene,
        windowBounds: CGRect
    ) -> Bool {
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
            // Geometrically confine AX buttons to the actual popover rect so background capsule `.enterVoiceMode` cannot leak
            let mid = CGPoint(x: rectPt.midX, y: rectPt.midY)
            guard let menuRect = scene.orbQuickMenuRectPt, !menuRect.isEmpty, menuRect.contains(mid) else {
                return false
            }
            switch action {
            case .toggleSlot(.flow), .enterVoiceMode, .toggleFollowProof, .cycleOrbVesselFinish, .openCompanionSettings:
                return true
            case .dismissOrbQuickMenu:
                return !(rectPt.width >= windowBounds.width * 0.85 && rectPt.height >= windowBounds.height * 0.85)
            default:
                return false
            }
        case .documentReview:
            switch action {
            case .submitDocumentReview, .openDocumentReviewFeedback, .cancelDocumentReviewFeedback, .retryDocumentReviewDelivery:
                return true
            default:
                return false
            }
        case .main:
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
        let liveEpoch = host.state.modalInstanceEpoch
        let livePending = host.state.pendingRequests.first
        let windowBounds = host.bounds

        var result: [Any] = []
        var approvalButtons: [HitRegionAccessibilityElement] = []
        var standaloneButtons: [HitRegionAccessibilityElement] = []
        var painterOrderedButtons: [HitRegionAccessibilityElement] = []
        var activeButtonKeys: Set<String> = []
        var keyCollisions: [String: Int] = [:]
        var controlKeyCollisions: [String: Int] = [:]
        var nextButtonsByControlKey: [String: HitRegionAccessibilityElement] = [:]
        let windowSizePt = windowBounds.size

        // 0. Visible Secondary Text Fields (`AXTextField` with `.searchField` / `.secureTextField` subroles)
        var activeFieldIds: Set<SecondaryTextFieldID> = []
        var nextOrderedFields: [SecondaryTextFieldAccessibilityElement] = []
        for field in scene.secondaryTextFields where isSecondaryFieldAllowed(field.id, in: scope, host: host) {
            let elem = upsertSecondaryFieldElement(for: field, scope: scope, host: host)
            activeFieldIds.insert(field.id)
            nextOrderedFields.append(elem)
            result.append(elem)
        }
        orderedSecondaryFields = nextOrderedFields
        for (fid, elem) in secondaryFieldElementsById where !activeFieldIds.contains(fid) {
            elem.invalidate()
        }
        secondaryFieldElementsById = secondaryFieldElementsById.filter { activeFieldIds.contains($0.key) }

        // 1. Active composer (`AXTextArea`) — exposed ONLY when in `.main` scope and not occluded by Voice Mode
        if scope == .main, !host.state.voiceModeActive, !scene.composerRectPt.isEmpty {
            result.append(activeComposerElement(for: host))
        } else {
            for elem in composerElementsBySessionKey.values { elem.invalidate() }
            composerElementsBySessionKey.removeAll()
        }

        let liveApprovalGroup = (scope == .main)
            ? resolveApprovalGroupElement(for: livePending, sessionId: activeSid, modalEpoch: liveEpoch)
            : resolveApprovalGroupElement(for: nil, sessionId: activeSid, modalEpoch: liveEpoch)

        // 2. Collect visible interactive buttons scoped strictly to the active scope
        for region in scene.hitRegions {
            guard isActionAllowed(region.action, in: scope, rectPt: region.rectPt, scene: scene, windowBounds: windowBounds) else {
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

            var uniqueControlKey: String? = nil
            if region.isEnabled,
               KeyboardFocusNavigator.isActionAllowed(region.action, in: scope),
               let baseCK = KeyboardFocusNavigator.baseControlKey(
                   for: region.action,
                   rectPt: region.rectPt,
                   windowSizePt: windowSizePt,
                   sessionId: activeSid
               ) {
                let cOcc = controlKeyCollisions[baseCK, default: 0]
                controlKeyCollisions[baseCK] = cOcc + 1
                uniqueControlKey = (cOcc == 0) ? baseCK : "\(baseCK)#\(cOcc)"
            }

            let elem: HitRegionAccessibilityElement
            if let cached = buttonElementsByKey[uniqueKey],
               cached.isValid,
               cached.sessionId == activeSid,
               cached.modalScope == scope,
               cached.modalEpoch == liveEpoch,
               let cachedAct = cached.action,
               Self.sameHitAction(cachedAct, region.action) {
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
                isEnabled: region.isEnabled,
                sessionId: activeSid,
                modalScope: scope,
                modalEpoch: liveEpoch,
                approvalSnapshot: descriptor.approvalSnapshot,
                controlKey: uniqueControlKey,
                parent: (scope == .main && descriptor.approvalSnapshot != nil) ? (liveApprovalGroup ?? host) : host
            )
            if let ck = uniqueControlKey {
                nextButtonsByControlKey[ck] = elem
            }
            painterOrderedButtons.append(elem)
            if scope == .main && descriptor.approvalSnapshot != nil {
                approvalButtons.append(elem)
            } else {
                standaloneButtons.append(elem)
            }
        }
        orderedHitTargets = painterOrderedButtons
        buttonElementsByControlKey = nextButtonsByControlKey

        // Explicitly invalidate evicted button elements so externally retained AX handles cannot fire stale actions
        for (key, elem) in buttonElementsByKey where !activeButtonKeys.contains(key) {
            elem.invalidate()
        }
        buttonElementsByKey = buttonElementsByKey.filter { activeButtonKeys.contains($0.key) }

        // 3. Active Approval / Question / Plan card (`AXGroup`) — only when in `.main` scope
        if scope == .main, let pending = livePending, let approvalGroup = liveApprovalGroup {
            let cardRect = scene.approvalCardRectPt ?? {
                let union = approvalButtons.reduce(CGRect.null) { acc, btn in acc.union(btn.rectPt) }
                return union.isNull ? scene.chatColumnRectPt : union.insetBy(dx: -14, dy: -14)
            }()
            approvalGroup.update(
                request: pending,
                state: host.state,
                rectPt: cardRect,
                buttonChildren: approvalButtons
            )
            result.append(approvalGroup)
        }

        // 4. Standalone buttons (in front-to-back or reading order)
        result.append(contentsOf: standaloneButtons)

        // 5. Visible chat blocks (`AXStaticText`) — only when chat is visible and in `.main` scope
        var activeBlockKeys: Set<String> = []
        if scope == .main && host.state.expansionSpring.position < 0.5 && host.state.isChatVisible {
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
                if let cached = chatBlockElementsByKey[scopedKey],
                   cached.isValid,
                   cached.boundSessionId == activeSid,
                   cached.boundModalEpoch == liveEpoch {
                    elem = cached
                } else {
                    chatBlockElementsByKey[scopedKey]?.invalidate()
                    elem = ChatBlockAccessibilityElement(
                        bridge: self,
                        identifier: "chat-block-\(blockId)",
                        sessionId: activeSid,
                        modalEpoch: liveEpoch
                    )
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
        // matching `RenderScene.topHitRegion(at:)`, so later-painted overlays (e.g. search clear `×`, attachment remove)
        // always win over underlying controls & text fields.
        for btn in orderedHitTargets.reversed() where btn.isValid && btn.accessibilityFrame().contains(screenPoint) {
            return btn
        }

        // Secondary text fields (`AXTextField` / `AXSearchField` / `AXSecureTextField`)
        for field in orderedSecondaryFields.reversed() where field.isValid && field.accessibilityFrame().contains(screenPoint) {
            return field
        }

        if scope == .main,
           let approvalGroup = approvalGroupElement,
           approvalGroup.isValid,
           approvalGroup.accessibilityFrame().contains(screenPoint) {
            return approvalGroup
        }

        if scope == .main,
           !host.state.voiceModeActive,
           let scene = host.renderer.lastScene,
           !scene.composerRectPt.isEmpty,
           screenRect(forViewRectPt: scene.composerRectPt).contains(screenPoint) {
            return activeComposerElement(for: host)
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

    /// Revalidates that an AX hit-region handle is still live, belongs to the current session, modal epoch, and scope,
    /// matches any live approval snapshot, and still exists in the current `RenderScene`.
    func validateHitRegionElement(
        _ element: HitRegionAccessibilityElement,
        requireEnabled: Bool
    ) -> Bool {
        guard let host = hostView,
              element.isValid,
              let action = element.action else {
            return false
        }
        if requireEnabled && !element.isEnabled {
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
        guard element.modalEpoch == host.state.modalInstanceEpoch else {
            element.invalidate()
            return false
        }

        // Strict snapshot verification for approval/question/plan actions
        if let snap = element.approvalSnapshot {
            guard liveScope == .main,
                  let liveReq = host.state.pendingRequests.first,
                  liveReq.requestId == snap.requestId,
                  liveReq.revision == snap.revision,
                  liveReq.ended == snap.ended,
                  snap.sessionId == host.state.activeSessionId else {
                element.invalidate()
                return false
            }
        }

        // Confirm a matching live region is still rendered in the current scene (and within orb popover when applicable)
        guard let scene = host.renderer.lastScene else {
            element.invalidate()
            return false
        }
        let matching = scene.hitRegions.first { region in
            guard Self.sameHitAction(region.action, action) else { return false }
            if liveScope == .orbQuickMenu {
                let mid = CGPoint(x: region.rectPt.midX, y: region.rectPt.midY)
                guard let menuRect = scene.orbQuickMenuRectPt, !menuRect.isEmpty, menuRect.contains(mid) else { return false }
            }
            return true
        }
        guard let liveRegion = matching else {
            element.invalidate()
            return false
        }
        if requireEnabled && !liveRegion.isEnabled {
            return false
        }
        return true
    }

    /// Revalidates that an AX button press is still live, enabled, belongs to the current session & modal scope,
    /// and (for approval actions) matches the exact rendered request snapshot (`requestId`, `revision`, `ended`).
    func validateAndPerformPress(for element: HitRegionAccessibilityElement) -> Bool {
        guard validateHitRegionElement(element, requireEnabled: true),
              let host = hostView,
              let action = element.action else {
            return false
        }
        host.controller.handle(action: action)
        host.state.markDirty()
        return true
    }

    private func invalidateAllCachedElements() {
        for elem in composerElementsBySessionKey.values { elem.invalidate() }
        composerElementsBySessionKey.removeAll()
        for elem in secondaryFieldElementsById.values { elem.invalidate() }
        secondaryFieldElementsById.removeAll()
        orderedSecondaryFields.removeAll()
        for elem in buttonElementsByKey.values { elem.invalidate() }
        buttonElementsByKey.removeAll()
        buttonElementsByControlKey.removeAll()
        orderedHitTargets.removeAll()
        for elem in chatBlockElementsByKey.values { elem.invalidate() }
        chatBlockElementsByKey.removeAll()
        approvalGroupElement?.invalidate()
        approvalGroupElement = nil
        approvalGroupSnapshotKey = nil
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

        // Secondary text fields are strictly exposed as `AXTextField` / `AXSecureTextField` — NEVER `AXButton`!
        if KeyboardFocusNavigator.isTextFieldFocusAction(action) {
            return nil
        }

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
        case .orchestrationGoalAction(let gid, let act, let rev):
            return ButtonDescriptor(key: "constellation-goal:\(gid):\(act):\(rev)", title: explicit ?? "Goal \(act.capitalized)", approvalSnapshot: nil)
        case .closeOrchestrationSlot:
            return ButtonDescriptor(key: "constellation-close", title: explicit ?? "Close Constellation", approvalSnapshot: nil)
        case .swiftuiSetMode(let mode):
            return ButtonDescriptor(key: "swiftui-mode:\(mode.rawValue)", title: explicit ?? "SwiftUI \(mode.rawValue.capitalized)", approvalSnapshot: nil)
        case .swiftuiApproveAndRun(let aid, let rev, let digest):
            return ButtonDescriptor(key: "swiftui-run:\(aid):\(rev):\(digest)", title: explicit ?? "Run SwiftUI Preview", approvalSnapshot: nil)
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
        case .focusDocumentReviewNote,
             .focusAppWindowFilter:
            return nil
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
        case .focusNewSessionFolderSearch:
            return "Filter Workspaces"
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

// MARK: - Secondary Text Field `AXTextField` / `AXSearchField` / `AXSecureTextField`

final class SecondaryTextFieldAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    let fieldId: SecondaryTextFieldID
    let boundScope: ActiveNavigationScope
    let boundSessionId: String?
    let boundReviewKey: String?
    let boundModalEpoch: UInt64
    private(set) var field: RenderedSecondaryTextField?
    private(set) var isValid: Bool = false

    init(
        bridge: WorkspaceAccessibilityBridge,
        fieldId: SecondaryTextFieldID,
        boundScope: ActiveNavigationScope,
        boundSessionId: String?,
        boundReviewKey: String?,
        boundModalEpoch: UInt64
    ) {
        self.bridge = bridge
        self.fieldId = fieldId
        self.boundScope = boundScope
        self.boundSessionId = boundSessionId
        self.boundReviewKey = boundReviewKey
        self.boundModalEpoch = boundModalEpoch
        super.init()
        setAccessibilityRole(.textField)
        setAccessibilityIdentifier("superspace-field-\(fieldId.rawValue)")
    }

    var isSecure: Bool {
        fieldId == .pairHostCode || field?.kind == .secure
    }

    func update(field: RenderedSecondaryTextField) {
        self.field = field
        self.isValid = true
        setAccessibilityRole(.textField)
        switch field.kind {
        case .search:
            setAccessibilitySubrole(.searchField)
        case .secure:
            setAccessibilitySubrole(.secureTextField)
        case .standard:
            setAccessibilitySubrole(nil)
        }
        setAccessibilityTitle(field.title)
        setAccessibilityLabel(field.title)
        setAccessibilityPlaceholderValue(field.placeholder)
    }

    func invalidate() {
        isValid = false
        field = nil
    }

    /// Revalidates that this AX handle still refers to the exact live field instance (session, review key, modal epoch, and scope).
    private func liveContext() -> (bridge: WorkspaceAccessibilityBridge, host: MetalWorkspaceView, field: RenderedSecondaryTextField)? {
        guard isValid, let bridge, let host = bridge.hostView else { return nil }
        guard bridge.currentModalScope(for: host) == boundScope,
              host.state.activeSessionId == boundSessionId,
              host.state.modalInstanceEpoch == boundModalEpoch else {
            invalidate()
            return nil
        }
        if fieldId == .documentReviewNote && host.state.documentReviewFeedbackOpenForKey != boundReviewKey {
            invalidate()
            return nil
        }
        guard let liveField = host.renderer.lastScene?.secondaryTextField(fieldId) else {
            invalidate()
            return nil
        }
        self.field = liveField
        return (bridge, host, liveField)
    }

    override func accessibilityParent() -> Any? {
        bridge?.hostView
    }

    override func isAccessibilityEnabled() -> Bool {
        guard let ctx = liveContext() else { return false }
        if fieldId == .pairHostURL || fieldId == .pairHostCode {
            return !ctx.host.state.pairHostSheet.isSubmitting
        }
        if fieldId == .newSessionPrompt || fieldId == .newSessionFolderSearch {
            return !ctx.host.state.newSessionSheet.isSubmitting
        }
        return true
    }

    override func accessibilityTitle() -> String? {
        liveContext()?.field.title ?? field?.title
    }

    override func accessibilityLabel() -> String? {
        liveContext()?.field.title ?? field?.title
    }

    override func accessibilityPlaceholderValue() -> String? {
        liveContext()?.field.placeholder ?? field?.placeholder
    }

    override func accessibilityFrame() -> NSRect {
        guard let ctx = liveContext() else { return .zero }
        return ctx.bridge.screenRect(forViewRectPt: ctx.field.frameRectPt)
    }

    override func isAccessibilityFocused() -> Bool {
        guard let ctx = liveContext() else { return false }
        return ctx.host.activeFocusedSecondaryFieldID() == fieldId
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        guard let ctx = liveContext() else { return }
        let host = ctx.host
        if focused {
            guard isAccessibilityEnabled() else { return }
            host.controller.focusSecondaryTextField(fieldId, fromKeyboard: false)
            host.window?.makeFirstResponder(host)
            host.state.markDirty()
        } else if host.activeFocusedSecondaryFieldID() == fieldId {
            switch fieldId {
            case .settingsSearch:
                host.state.settingsSearchFocused = false
            case .appWindowFilter:
                host.state.appWindowFilterFocused = false
            case .documentReviewNote:
                if host.state.focusTarget == .documentReviewNote {
                    host.controller.setFocus(.none)
                }
            default:
                break
            }
            host.state.markDirty()
        }
    }

    override func accessibilityValue() -> Any? {
        // SECURITY INVARIANT: Never expose pairing code/token plaintext via AXValue!
        if isSecure { return "" }
        guard let ctx = liveContext() else { return "" }
        return ctx.host.secondaryEditorSnapshot(for: fieldId).text
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let ctx = liveContext(), let text = value as? String else { return }
        let host = ctx.host
        let bridge = ctx.bridge
        if isSecure {
            guard !host.state.pairHostSheet.isSubmitting else { return }
            host.state.pairHostSheet.codeEditor.setText("", selectEnd: true, recordUndo: false)
            if !text.isEmpty {
                host.state.pairHostSheet.focusedField = .code
                host.state.pairHostSheet.handleInput(text)
            }
            host.state.markDirty()
            return
        }
        if fieldId == .pairHostURL {
            guard !host.state.pairHostSheet.isSubmitting else { return }
            // SECURITY INVARIANT: Route Host URL AX mutations through credential extractor so `#pair-code=` / `#pair=` never stay in plaintext URL field!
            host.state.pairHostSheet.applyHostURLValue(text)
            host.state.markDirty()
            bridge.postSecondaryFieldValueChanged(fieldId)
            bridge.postSecondaryFieldSelectionChanged(fieldId)
            return
        }
        if (fieldId == .newSessionPrompt || fieldId == .newSessionFolderSearch) && host.state.newSessionSheet.isSubmitting {
            return
        }
        let maxLen: Int? = (fieldId == .settingsSearch || fieldId == .appWindowFilter) ? 80 : nil
        let isMultiline = (fieldId == .documentReviewNote || fieldId == .newSessionPrompt)
        host.mutateSecondaryEditor(for: fieldId) { editor in
            if isMultiline {
                editor.setText(text, selectEnd: true, recordUndo: true)
            } else {
                var clean = TextEditorState.sanitizeSingleLine(text, stripNewlines: false)
                if let maxLen, clean.count > maxLen {
                    clean = String(clean.prefix(maxLen))
                }
                editor.setText(clean, selectEnd: true, recordUndo: true)
            }
        }
        bridge.postSecondaryFieldValueChanged(fieldId)
        bridge.postSecondaryFieldSelectionChanged(fieldId)
    }

    override func accessibilitySelectedText() -> String? {
        if isSecure { return "" }
        guard let ctx = liveContext() else { return "" }
        return ctx.host.secondaryEditorSnapshot(for: fieldId).selectedText
    }

    override func setAccessibilitySelectedText(_ selectedText: String?) {
        guard !isSecure, let ctx = liveContext(), let replacement = selectedText else { return }
        let host = ctx.host
        let bridge = ctx.bridge
        if fieldId == .pairHostURL {
            guard !host.state.pairHostSheet.isSubmitting else { return }
            host.state.pairHostSheet.insertHostURLText(replacement, replacementRangeUTF16: nil)
            host.state.markDirty()
            bridge.postSecondaryFieldValueChanged(fieldId)
            bridge.postSecondaryFieldSelectionChanged(fieldId)
            return
        }
        if (fieldId == .newSessionPrompt || fieldId == .newSessionFolderSearch) && host.state.newSessionSheet.isSubmitting {
            return
        }
        let maxLen: Int? = (fieldId == .settingsSearch || fieldId == .appWindowFilter) ? 80 : nil
        let isMultiline = (fieldId == .documentReviewNote || fieldId == .newSessionPrompt)
        host.mutateSecondaryEditor(for: fieldId) { editor in
            if isMultiline {
                editor.insertText(replacement, replacementRangeUTF16: nil)
            } else {
                editor.insertSingleLineText(replacement, replacementRangeUTF16: nil, maxLength: maxLen, stripNewlines: false)
            }
        }
        bridge.postSecondaryFieldValueChanged(fieldId)
        bridge.postSecondaryFieldSelectionChanged(fieldId)
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        if isSecure { return NSRange(location: 0, length: 0) }
        guard let ctx = liveContext() else { return NSRange(location: 0, length: 0) }
        return ctx.host.secondaryEditorSnapshot(for: fieldId).selectedNSRange
    }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard !isSecure, let ctx = liveContext() else { return }
        let host = ctx.host
        let bridge = ctx.bridge
        let ed = host.secondaryEditorSnapshot(for: fieldId)
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: ed.utf16Length) else {
            return
        }
        host.mutateSecondaryEditor(for: fieldId) { editor in
            editor.setSelection(utf16Range: clamped, anchor: clamped.lowerBound)
        }
        bridge.postSecondaryFieldSelectionChanged(fieldId)
    }

    override func accessibilityNumberOfCharacters() -> Int {
        if isSecure { return 0 }
        guard let ctx = liveContext() else { return 0 }
        return ctx.host.secondaryEditorSnapshot(for: fieldId).utf16Length
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        if isSecure { return NSRange(location: 0, length: 0) }
        guard let ctx = liveContext() else { return NSRange(location: 0, length: 0) }
        let host = ctx.host
        let liveField = ctx.field
        let ed = host.secondaryEditorSnapshot(for: fieldId)
        let totalLen = ed.utf16Length
        guard totalLen > 0 else { return NSRange(location: 0, length: 0) }

        if liveField.isMultiline {
            let layout = TextEditorLayout.compute(
                text: ed.text,
                atlas: host.renderer.atlas,
                role: liveField.role,
                fontSizePt: liveField.fontSizePt,
                lineHeightPt: liveField.lineHeightPt,
                maxWidthPt: Float(max(32, liveField.textRectPt.width))
            )
            // Intersect with the clipped visible field rect (`liveField.frameRectPt`) so lines scrolled outside
            // a partially visible container (e.g. scrolled Document Review note) are excluded from visible range!
            let visibleClip = liveField.textRectPt.intersection(liveField.frameRectPt)
            guard !visibleClip.isNull && visibleClip.height >= 1 else {
                return NSRange(location: 0, length: 0)
            }
            let minVisY = Float(visibleClip.minY - liveField.textRectPt.minY)
            let maxVisY = Float(visibleClip.maxY - liveField.textRectPt.minY)
            var firstUTF16: Int?
            var lastUTF16: Int?
            for line in layout.lines {
                let lineTop = line.yPt - liveField.scrollY
                let lineBottom = lineTop + layout.lineHeightPt
                if lineBottom >= minVisY && lineTop <= maxVisY {
                    if firstUTF16 == nil { firstUTF16 = line.utf16Start }
                    lastUTF16 = line.utf16End
                }
            }
            guard let lo = firstUTF16, let hi = lastUTF16, hi >= lo else {
                return NSRange(location: 0, length: 0)
            }
            let clampedLo = max(0, min(totalLen, lo))
            let clampedHi = max(clampedLo, min(totalLen, hi))
            return NSRange(location: clampedLo, length: clampedHi - clampedLo)
        } else {
            let scrollX = ed.singleLineClampedScrollX(
                viewportWidthPt: Float(liveField.textRectPt.width),
                role: liveField.role,
                fontSizePt: liveField.fontSizePt,
                atlas: host.renderer.atlas
            )
            let startX = CGFloat(max(0, scrollX))
            let endX = startX + max(1, liveField.textRectPt.width)
            let rawLo = host.renderer.atlas.characterIndex(in: ed.text, atXPt: startX, role: liveField.role, sizePt: liveField.fontSizePt)
            let rawHi = host.renderer.atlas.characterIndex(in: ed.text, atXPt: endX, role: liveField.role, sizePt: liveField.fontSizePt)
            let lo = max(0, min(totalLen, rawLo))
            let hi = max(lo, min(totalLen, rawHi))
            return NSRange(location: lo, length: hi - lo)
        }
    }

    override func accessibilityString(for range: NSRange) -> String? {
        if isSecure { return nil }
        guard let ctx = liveContext() else { return nil }
        let ed = ctx.host.secondaryEditorSnapshot(for: fieldId)
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: ed.utf16Length) else {
            return nil
        }
        let nsRange = NSRange(location: clamped.lowerBound, length: clamped.upperBound - clamped.lowerBound)
        return ed.substring(forUTF16Range: nsRange)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let ctx = liveContext() else { return .zero }
        let bridge = ctx.bridge
        let host = ctx.host
        let liveField = ctx.field
        if isSecure {
            let rectPt = liveField.caretRectPt.isEmpty ? liveField.frameRectPt : liveField.caretRectPt
            return bridge.screenRect(forViewRectPt: rectPt)
        }
        let ed = host.secondaryEditorSnapshot(for: fieldId)
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: ed.utf16Length) else {
            return .zero
        }
        let nsRange = NSRange(location: clamped.lowerBound, length: clamped.upperBound - clamped.lowerBound)
        if liveField.isMultiline {
            let layout = TextEditorLayout.compute(
                text: ed.text,
                atlas: host.renderer.atlas,
                role: liveField.role,
                fontSizePt: liveField.fontSizePt,
                lineHeightPt: liveField.lineHeightPt,
                maxWidthPt: Float(max(32, liveField.textRectPt.width))
            )
            let visibleClip = liveField.frameRectPt
            if clamped.lowerBound < clamped.upperBound {
                let rects = layout.selectionRectsPt(
                    for: clamped,
                    in: liveField.textRectPt,
                    scrollY: liveField.scrollY,
                    atlas: host.renderer.atlas
                )
                let clippedUnion = rects.reduce(CGRect.null) { acc, r in
                    let clipped = r.intersection(visibleClip)
                    return clipped.isNull ? acc : acc.union(clipped)
                }
                if !clippedUnion.isNull && !clippedUnion.isEmpty {
                    return bridge.screenRect(forViewRectPt: clippedUnion)
                }
                return .zero
            }
            let useTrailing = (clamped.lowerBound == ed.caretUTF16) ? ed.caretTrailingEdgeAffinity : false
            let caret = layout.caretRectPt(
                forUTF16: clamped.lowerBound,
                in: liveField.textRectPt,
                scrollY: liveField.scrollY,
                atlas: host.renderer.atlas,
                preferPreviousLineAtBoundary: useTrailing
            )
            let clippedCaret = caret.intersection(visibleClip)
            guard !clippedCaret.isNull && clippedCaret.height >= 1 else { return .zero }
            return bridge.screenRect(forViewRectPt: clippedCaret)
        } else {
            let scrollX = ed.singleLineClampedScrollX(
                viewportWidthPt: Float(liveField.textRectPt.width),
                role: liveField.role,
                fontSizePt: liveField.fontSizePt,
                atlas: host.renderer.atlas
            )
            let res = TextEditorState.singleLineFirstRectPt(
                text: ed.text,
                forUTF16Range: nsRange,
                in: liveField.textRectPt,
                scrollX: scrollX,
                role: liveField.role,
                fontSizePt: liveField.fontSizePt,
                atlas: host.renderer.atlas
            )
            return bridge.screenRect(forViewRectPt: res.rectPt)
        }
    }
}

// MARK: - Composer `AXTextArea`

private final class ComposerAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    let boundSessionId: String?
    let boundModalEpoch: UInt64
    private(set) var isValid: Bool = true

    init(bridge: WorkspaceAccessibilityBridge, sessionId: String?, modalEpoch: UInt64) {
        self.bridge = bridge
        self.boundSessionId = sessionId
        self.boundModalEpoch = modalEpoch
        super.init()
        setAccessibilityRole(.textArea)
        setAccessibilityIdentifier("superspace-composer")
        setAccessibilityLabel("Message composer")
        setAccessibilityPlaceholderValue("Ask anything…")
    }

    func invalidate() {
        isValid = false
    }

    private func liveContext() -> (bridge: WorkspaceAccessibilityBridge, host: MetalWorkspaceView)? {
        guard isValid, let bridge, let host = bridge.hostView else { return nil }
        guard bridge.currentModalScope(for: host) == .main,
              !host.state.voiceModeActive,
              host.state.activeSessionId == boundSessionId,
              host.state.modalInstanceEpoch == boundModalEpoch else {
            if host.state.activeSessionId != boundSessionId || host.state.modalInstanceEpoch != boundModalEpoch {
                invalidate()
            }
            return nil
        }
        return (bridge, host)
    }

    override func accessibilityParent() -> Any? {
        bridge?.hostView
    }

    override func isAccessibilityEnabled() -> Bool {
        liveContext() != nil
    }

    override func accessibilityFrame() -> NSRect {
        guard let ctx = liveContext(), let scene = ctx.host.renderer.lastScene else { return .zero }
        return ctx.bridge.screenRect(forViewRectPt: scene.composerRectPt)
    }

    override func isAccessibilityFocused() -> Bool {
        guard let ctx = liveContext() else { return false }
        return ctx.host.state.composerFocused
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        guard let ctx = liveContext() else { return }
        if focused {
            ctx.host.controller.setFocus(.composer)
            ctx.host.window?.makeFirstResponder(ctx.host)
            ctx.host.state.markDirty()
        } else if ctx.host.state.composerFocused {
            // Only relinquish focus when the composer actually owns it (never dismiss a newer modal)
            ctx.host.controller.setFocus(.none)
            ctx.host.state.markDirty()
        }
    }

    override func accessibilityValue() -> Any? {
        guard let ctx = liveContext() else { return "" }
        return ctx.host.state.composerEditor.text
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let ctx = liveContext(), let text = value as? String else { return }
        ctx.host.state.composerEditor.setText(text, selectEnd: true, recordUndo: true)
        ctx.host.state.markDirty()
        ctx.bridge.postComposerValueChanged()
        ctx.bridge.postComposerSelectionChanged()
    }

    override func accessibilitySelectedText() -> String? {
        guard let ctx = liveContext() else { return "" }
        return ctx.host.state.composerEditor.selectedText
    }

    override func setAccessibilitySelectedText(_ selectedText: String?) {
        guard let ctx = liveContext(), let replacement = selectedText else { return }
        ctx.host.state.composerEditor.insertText(replacement, replacementRangeUTF16: nil)
        ctx.host.state.markDirty()
        ctx.bridge.postComposerValueChanged()
        ctx.bridge.postComposerSelectionChanged()
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        guard let ctx = liveContext() else { return NSRange(location: 0, length: 0) }
        return ctx.host.state.composerEditor.selectedNSRange
    }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard let ctx = liveContext() else { return }
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: ctx.host.state.composerEditor.utf16Length) else {
            return
        }
        ctx.host.state.composerEditor.setSelection(utf16Range: clamped, anchor: clamped.lowerBound)
        ctx.host.state.markDirty()
        ctx.bridge.postComposerSelectionChanged()
    }

    override func accessibilityNumberOfCharacters() -> Int {
        guard let ctx = liveContext() else { return 0 }
        return ctx.host.state.composerEditor.utf16Length
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        guard let ctx = liveContext() else { return NSRange(location: 0, length: 0) }
        let host = ctx.host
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
        guard let ctx = liveContext(),
              let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: ctx.host.state.composerEditor.utf16Length) else {
            return nil
        }
        let nsRange = NSRange(location: clamped.lowerBound, length: clamped.upperBound - clamped.lowerBound)
        return ctx.host.state.composerEditor.substring(forUTF16Range: nsRange)
    }

    override func accessibilityLine(for index: Int) -> Int {
        guard let ctx = liveContext() else {
            return NSNotFound
        }
        let layout = ctx.host.resolvedComposerLayout()
        return layout.accessibilityLineIndex(
            forUTF16: index,
            totalUTF16Length: ctx.host.state.composerEditor.utf16Length
        )
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        guard let ctx = liveContext() else {
            return NSRange(location: NSNotFound, length: 0)
        }
        return ctx.host.resolvedComposerLayout().utf16Range(forLine: line)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let ctx = liveContext(),
              let scene = ctx.host.renderer.lastScene else {
            return .zero
        }
        let host = ctx.host
        let bridge = ctx.bridge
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
            let useTrailing = (clamped.lowerBound == host.state.composerEditor.caretUTF16)
                ? host.state.composerEditor.caretTrailingEdgeAffinity
                : false
            let caretRectPt = layout.caretRectPt(
                forUTF16: clamped.lowerBound,
                in: scene.composerRectPt,
                scrollY: host.state.composerEditor.scrollY,
                atlas: host.renderer.atlas,
                preferPreviousLineAtBoundary: useTrailing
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
    private var summaryLabel: String = ""
    private var boundSessionId: String? = nil
    private var boundRequestId: String? = nil
    private var boundRevision: String? = nil
    private var boundEnded: Bool = false
    private var boundModalEpoch: UInt64 = 0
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
        summaryLabel = ""
        boundRequestId = nil
        rectPt = .zero
    }

    private func isLive() -> Bool {
        guard isValid, let bridge, let host = bridge.hostView, let reqId = boundRequestId else { return false }
        guard bridge.currentModalScope(for: host) == .main,
              host.state.activeSessionId == boundSessionId,
              host.state.modalInstanceEpoch == boundModalEpoch,
              let liveReq = host.state.pendingRequests.first,
              liveReq.requestId == reqId,
              liveReq.revision == boundRevision,
              liveReq.ended == boundEnded else {
            invalidate()
            return false
        }
        return true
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
        self.boundSessionId = state.activeSessionId
        self.boundRequestId = request.requestId
        self.boundRevision = request.revision
        self.boundEnded = request.ended
        self.boundModalEpoch = state.modalInstanceEpoch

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
        isLive() ? summaryLabel : ""
    }

    override func accessibilityFrame() -> NSRect {
        guard isLive() else { return .zero }
        return bridge?.screenRect(forViewRectPt: rectPt) ?? .zero
    }

    override func accessibilityChildren() -> [Any]? {
        isLive() ? buttonChildren : []
    }
}

// MARK: - Visible Hit Region `AXButton`

final class HitRegionAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private weak var parentElement: AnyObject?
    private(set) var rectPt: CGRect = .zero
    private var title: String = ""
    private(set) var action: HitAction?
    private(set) var isEnabled: Bool = true
    private(set) var sessionId: String?
    private(set) var modalScope: ActiveNavigationScope = .main
    private(set) var modalEpoch: UInt64 = 0
    private(set) var approvalSnapshot: WorkspaceAccessibilityBridge.ApprovalSnapshot?
    private(set) var controlKey: String?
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
        isEnabled: Bool,
        sessionId: String?,
        modalScope: ActiveNavigationScope,
        modalEpoch: UInt64,
        approvalSnapshot: WorkspaceAccessibilityBridge.ApprovalSnapshot?,
        controlKey: String? = nil,
        parent: AnyObject?
    ) {
        self.title = title
        self.rectPt = rectPt
        self.action = action
        self.isEnabled = isEnabled
        self.sessionId = sessionId
        self.modalScope = modalScope
        self.modalEpoch = modalEpoch
        self.approvalSnapshot = approvalSnapshot
        self.controlKey = controlKey
        self.parentElement = parent
        self.isValid = true
    }

    func invalidate() {
        self.isValid = false
        self.isEnabled = false
        self.action = nil
        self.approvalSnapshot = nil
        self.controlKey = nil
        self.rectPt = .zero
    }

    override func accessibilityParent() -> Any? {
        parentElement ?? bridge?.hostView
    }

    override func isAccessibilityEnabled() -> Bool {
        bridge?.validateHitRegionElement(self, requireEnabled: true) ?? false
    }

    override func isAccessibilityFocused() -> Bool {
        guard let bridge,
              bridge.validateHitRegionElement(self, requireEnabled: true),
              let controlKey,
              let host = bridge.hostView else { return false }
        return host.state.keyboardFocusTarget == .control(controlKey)
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        guard let bridge,
              let controlKey,
              let host = bridge.hostView else { return }
        if focused {
            guard bridge.validateHitRegionElement(self, requireEnabled: true) else { return }
            host.controller.focusKeyboardControl(controlKey, action: action)
            host.window?.makeFirstResponder(host)
            host.state.markDirty()
        } else if bridge.validateHitRegionElement(self, requireEnabled: false),
                  host.state.keyboardFocusTarget == .control(controlKey) {
            host.state.clearKeyboardFocus()
        }
    }

    override func accessibilityTitle() -> String? {
        (bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false) ? title : ""
    }

    override func accessibilityLabel() -> String? {
        (bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false) ? title : ""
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
    let boundSessionId: String?
    let boundModalEpoch: UInt64
    private var text: String = ""
    private var rectPt: CGRect = .zero
    private(set) var isValid: Bool = false

    init(bridge: WorkspaceAccessibilityBridge, identifier: String, sessionId: String?, modalEpoch: UInt64) {
        self.bridge = bridge
        self.boundSessionId = sessionId
        self.boundModalEpoch = modalEpoch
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
        self.text = ""
        self.rectPt = .zero
    }

    private func isLive() -> Bool {
        guard isValid, let bridge, let host = bridge.hostView else { return false }
        guard bridge.currentModalScope(for: host) == .main,
              host.state.activeSessionId == boundSessionId,
              host.state.modalInstanceEpoch == boundModalEpoch,
              host.state.isChatVisible,
              host.state.expansionSpring.position < 0.5 else {
            invalidate()
            return false
        }
        return true
    }

    override func accessibilityParent() -> Any? {
        bridge?.hostView
    }

    override func accessibilityValue() -> Any? {
        isLive() ? text : ""
    }

    override func accessibilityLabel() -> String? {
        isLive() ? text : ""
    }

    override func accessibilityFrame() -> NSRect {
        guard isLive() else { return .zero }
        return bridge?.screenRect(forViewRectPt: rectPt) ?? .zero
    }
}

// MARK: - Live AppKit / NSAccessibility Self-Verification (`--verify-ax`)

extension WorkspaceAccessibilityBridge {
    /// Runs a comprehensive live AppKit `NSAccessibility` + `NSTextInputClient` + Clipboard security audit
    /// across ALL 10 secondary text fields, Composer, and keyboard-focused buttons. Returns failure messages (empty = pass).
    static func verifyAllSecondaryFieldsAndFocus(on host: MetalWorkspaceView) -> [String] {
        var failures: [String] = []
        func check(_ cond: Bool, _ msg: String) {
            if !cond { failures.append(msg) }
        }
        func renderFrame() {
            let sz = host.bounds.size
            let scale = host.window?.backingScaleFactor ?? 2.0
            let scene = host.renderer.prepareScene(
                state: host.state,
                windowW: Float(max(800, sz.width)),
                windowH: Float(max(600, sz.height)),
                scale: Float(scale),
                useNativeOverlayComposer: false,
                appWindowProvider: host.appWindowBridge,
                selectionDragUpdatePt: nil
            )
            host.state.applyScrollMetrics(from: scene)
            host.controller.notifySceneLayoutIfNeeded(scene, osrRunning: false, terminalActive: false)
        }

        let state = host.state
        let controller = host.controller
        state.presentationMode = .window
        state.spaceSummonSpring.snap(to: 1.0)
        state.companionSlots = []
        state.snapSpaceSlotTransitions()

        func assertNoTextFieldButtons(context: String) {
            let kids = host.accessibilityChildren() ?? []
            for child in kids {
                if let btn = child as? HitRegionAccessibilityElement,
                   let act = btn.action,
                   KeyboardFocusNavigator.isTextFieldFocusAction(act) {
                    failures.append("[\(context)] Secondary text field leaked as AXButton: \(btn.accessibilityIdentifier() ?? "<unnamed>")")
                }
            }
        }

        func verifyEditableField(
            id: SecondaryTextFieldID,
            expectedSubrole: NSAccessibility.Subrole?,
            sampleText: String,
            context: String
        ) {
            renderFrame()
            assertNoTextFieldButtons(context: context)
            let kids = host.accessibilityChildren() ?? []
            guard let fieldEl = kids.compactMap({ $0 as? SecondaryTextFieldAccessibilityElement }).first(where: { $0.fieldId == id }) else {
                failures.append("[\(context)] Missing SecondaryTextFieldAccessibilityElement for \(id.rawValue)")
                return
            }
            check(fieldEl.accessibilityRole() == .textField, "[\(context)] Expected AXTextField, got \(String(describing: fieldEl.accessibilityRole()))")
            check(fieldEl.accessibilitySubrole() == expectedSubrole, "[\(context)] Expected subrole \(String(describing: expectedSubrole)), got \(String(describing: fieldEl.accessibilitySubrole()))")
            check(!fieldEl.accessibilityFrame().isEmpty, "[\(context)] AXFrame must be non-empty")

            // Focus via AX & verify accessibilityFocusedUIElement returns this exact element
            fieldEl.setAccessibilityFocused(true)
            renderFrame()
            check(fieldEl.isAccessibilityFocused(), "[\(context)] isAccessibilityFocused must be true")
            check((host.accessibilityFocusedUIElement as AnyObject?) === fieldEl, "[\(context)] focusedUIElement() must return exact SecondaryTextFieldAccessibilityElement")

            // AXValue write + read + AXSelectedTextRange write + read + AXBoundsForRange
            fieldEl.setAccessibilityValue(sampleText)
            renderFrame()
            check((fieldEl.accessibilityValue() as? String) == sampleText, "[\(context)] AXValue mismatch: \(String(describing: fieldEl.accessibilityValue()))")
            check(fieldEl.accessibilityNumberOfCharacters() == sampleText.utf16.count, "[\(context)] AXNumberOfCharacters mismatch")
            let selRange = NSRange(location: 1, length: min(3, max(0, sampleText.utf16.count - 1)))
            fieldEl.setAccessibilitySelectedTextRange(selRange)
            check(fieldEl.accessibilitySelectedTextRange() == selRange, "[\(context)] AXSelectedTextRange did not update")
            let expectedSub = (sampleText as NSString).substring(with: selRange)
            check(fieldEl.accessibilitySelectedText() == expectedSub, "[\(context)] AXSelectedText mismatch")
            let boundsRect = fieldEl.accessibilityFrame(for: selRange)
            check(!boundsRect.isEmpty, "[\(context)] AXBoundsForRange must be non-empty screen rect")
        }

        // 1. Command Palette query + Stage-2 sub-action filter
        controller.toggleCommandPalette()
        verifyEditableField(id: .commandPaletteQuery, expectedSubrole: .searchField, sampleText: "settings", context: "CommandPalette.query")
        controller.updateCommandPaletteQuery("")
        if let firstActionableIdx = host.renderer.commandPalette.results.firstIndex(where: { host.renderer.commandPalette.supportsActionPanel(for: $0) }) {
            host.renderer.commandPalette.selectedIndex = firstActionableIdx
            if host.renderer.commandPalette.enterActionPanel() {
                verifyEditableField(id: .commandPaletteSubAction, expectedSubrole: .searchField, sampleText: "open", context: "CommandPalette.subAction")
            }
        }
        controller.setFocus(.none)

        // 2. Settings search
        controller.toggleSettingsSheet()
        state.snapSpaceSlotTransitions()
        verifyEditableField(id: .settingsSearch, expectedSubrole: .searchField, sampleText: "theme", context: "Settings.search")
        controller.handle(action: .closeSettings)
        state.snapSpaceSlotTransitions()

        // 3. Find-in-Thread
        controller.toggleFindBar()
        verifyEditableField(id: .findInThread, expectedSubrole: .searchField, sampleText: "hello", context: "FindInThread")
        controller.setFocus(.none)

        // 4. App Window filter (including P2-3: focusing from Composer keeps the retained AX handle valid!)
        controller.setFocus(.composer)
        state.companionSlots = [.appWindow]
        state.selectedAppWindowID = nil
        state.snapSpaceSlotTransitions()
        verifyEditableField(id: .appWindowFilter, expectedSubrole: .searchField, sampleText: "Safari", context: "AppWindow.filter")
        state.companionSlots = []
        state.snapSpaceSlotTransitions()

        // 5. Document Review feedback note + scope isolation + P1-4 AX-focused Cancel releasing editor focus
        let docArt = SpaceArtifact(
            id: "ax-doc-1",
            kind: "document",
            title: "Spec Plan",
            content: "# Plan\nReview me",
            sessionId: state.activeSessionId ?? "demo-1",
            updatedAt: Date().timeIntervalSince1970 * 1000.0,
            surfacePayload: nil,
            revision: 1,
            reviewState: "review",
            requestFeedback: true
        )
        state.spaceArtifacts = [docArt]
        state.selectedArtifactId = docArt.id
        state.companionSlots = [.surface]
        state.snapSpaceSlotTransitions()
        controller.handle(action: .openDocumentReviewFeedback(artifactId: docArt.id, revision: 1))
        verifyEditableField(id: .documentReviewNote, expectedSubrole: nil, sampleText: "Please refine section 2", context: "DocumentReview.note")
        let docReviewKids = host.accessibilityChildren() ?? []
        let leakedComposerInDocReview = docReviewKids.contains { ($0 as? NSAccessibilityElement)?.accessibilityRole() == .textArea }
        check(!leakedComposerInDocReview, "[DocumentReview] Background Composer AXTextArea must NOT leak into AX tree while Document Review scope is active")
        let leakedSendInDocReview = docReviewKids.compactMap { $0 as? HitRegionAccessibilityElement }.contains {
            if case .sendPrompt = $0.action { return true }
            return false
        }
        check(!leakedSendInDocReview, "[DocumentReview] Background Send button must NOT leak into AX tree while Document Review scope is active")
        if let cancelBtn = docReviewKids.compactMap({ $0 as? HitRegionAccessibilityElement }).first(where: {
            if case .cancelDocumentReviewFeedback = $0.action { return true }
            return false
        }) {
            cancelBtn.setAccessibilityFocused(true)
            renderFrame()
            check(host.activeFocusedSecondaryFieldID() == nil, "[DocumentReview.AXCancelFocus] Focusing Cancel via AX must release documentReviewNote editing focus")
            check((host.accessibilityFocusedUIElement as AnyObject?) === cancelBtn, "[DocumentReview.AXCancelFocus] focusedUIElement() must return Cancel button")
        }
        controller.handle(action: .cancelDocumentReviewFeedback)
        state.companionSlots = []
        state.snapSpaceSlotTransitions()

        // 6. New Session prompt + folder search
        controller.openNewSessionSheet()
        verifyEditableField(id: .newSessionPrompt, expectedSubrole: nil, sampleText: "Implement keyboard nav", context: "NewSession.prompt")
        state.newSessionSheet.toggleFolderBrowser()
        verifyEditableField(id: .newSessionFolderSearch, expectedSubrole: .searchField, sampleText: "superspace", context: "NewSession.folderSearch")
        controller.setFocus(.none)

        // 7. Pair Host URL + SECURE Pair Code (AXSecureTextField + zero leakage + copy/cut/IME blocked + credential extraction + disabled submit!)
        controller.openPairHostSheet()
        state.pairHostSheet.reset(hostURL: "https://mac.tailnet.ts.net")
        state.pairHostSheet.isOpen = true
        state.pairHostSheet.focusedField = .hostURL
        state.focusTarget = .pairHostSheet
        verifyEditableField(id: .pairHostURL, expectedSubrole: nil, sampleText: "https://studio.tailnet.ts.net", context: "PairHost.url")

        // Verify disabled submit button when pairing code is incomplete (3 of 6 digits)
        state.pairHostSheet.focusedField = .code
        state.pairHostSheet.handleInput("123")
        state.pairHostSheet.focusedField = .hostURL
        renderFrame()
        let partialPairKids = host.accessibilityChildren() ?? []
        if let submitBtn = partialPairKids.compactMap({ $0 as? HitRegionAccessibilityElement }).first(where: {
            if case .modalSheetAction(.submitPairCode) = $0.action { return true }
            return false
        }) {
            check(!submitBtn.isAccessibilityEnabled(), "[PairHost.disabledSubmit] Submit button must report isAccessibilityEnabled() == false when code is incomplete")
            check(!submitBtn.accessibilityPerformPress(), "[PairHost.disabledSubmit] Disabled submit button must refuse accessibilityPerformPress")
        }
        state.pairHostSheet.clearSecretImmediately()

        // SECURITY (P1-2): Writing `#pair-code=<32hex>` into Pair Host URL via AXValue must strip credential into codeEditor!
        let axToken32 = String(repeating: "ef", count: 16)
        if let urlEl = partialPairKids.compactMap({ $0 as? SecondaryTextFieldAccessibilityElement }).first(where: { $0.fieldId == .pairHostURL }) {
            urlEl.setAccessibilityValue("https://studio.tailnet.ts.net#pair-code=\(axToken32)")
            renderFrame()
            check((urlEl.accessibilityValue() as? String) == "https://studio.tailnet.ts.net", "[PairHost.urlCredentialExtraction] AXValue must strip #pair-code= from URL field, got \(String(describing: urlEl.accessibilityValue()))")
            check(state.pairHostSheet.parsedPairToken == axToken32, "[PairHost.urlCredentialExtraction] Extracted 32-hex token must populate codeEditor")
            state.pairHostSheet.clearSecretImmediately()
        }

        state.pairHostSheet.focusedField = .code
        state.pairHostSheet.handleInput("482913")
        renderFrame()
        assertNoTextFieldButtons(context: "PairHost.code")
        let pairKids = host.accessibilityChildren() ?? []
        var capturedPairCancelBtn: HitRegionAccessibilityElement? = nil
        var capturedCodeEl: SecondaryTextFieldAccessibilityElement? = nil
        if let codeEl = pairKids.compactMap({ $0 as? SecondaryTextFieldAccessibilityElement }).first(where: { $0.fieldId == .pairHostCode }) {
            capturedCodeEl = codeEl
            check(codeEl.accessibilityRole() == .textField, "[PairHost.code] Expected AXTextField")
            check(codeEl.accessibilitySubrole() == .secureTextField, "[PairHost.code] Expected AXSecureTextField subrole")
            check((codeEl.accessibilityValue() as? String) == "", "[PairHost.code] SECURITY LEAK: AXValue must be empty, got \(String(describing: codeEl.accessibilityValue()))")
            check(codeEl.accessibilitySelectedText() == "", "[PairHost.code] SECURITY LEAK: AXSelectedText must be empty")
            check(codeEl.accessibilityString(for: NSRange(location: 0, length: 6)) == nil, "[PairHost.code] SECURITY LEAK: AXStringForRange must be nil")
            check(codeEl.accessibilityNumberOfCharacters() == 0, "[PairHost.code] SECURITY LEAK: AXNumberOfCharacters must be 0")
            check((host.accessibilityFocusedUIElement as AnyObject?) === codeEl, "[PairHost.code] focusedUIElement() must return secure pairCode element")

            // IME preedit bypass check
            host.setMarkedText("99", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            check(!host.hasMarkedText(), "[PairHost.code] SECURITY: IME marked text must be bypassed on pairCode")
            check(state.pairHostSheet.codeDigits == "482913", "[PairHost.code] IME setMarkedText must not alter codeDigits")
            check(host.attributedSubstring(forProposedRange: NSRange(location: 0, length: 6), actualRange: nil) == nil, "[PairHost.code] SECURITY: NSTextInputClient attributedSubstring must return nil")

            // Isolated pasteboard Copy/Cut block check (NEVER mutates NSPasteboard.general!)
            let isolatedPB = NSPasteboard.withUniqueName()
            host.pasteboardForEditing = isolatedPB
            defer {
                host.pasteboardForEditing = .general
                isolatedPB.releaseGlobally()
            }
            let sentinel = "superspace-ax-sentinel-\(UUID().uuidString)"
            isolatedPB.clearContents()
            isolatedPB.setString(sentinel, forType: .string)
            host.selectAll(nil)
            host.copy(nil)
            check(isolatedPB.string(forType: .string) == sentinel, "[PairHost.code] SECURITY: Copy must NOT write pairCode to clipboard")
            host.cut(nil)
            check(isolatedPB.string(forType: .string) == sentinel, "[PairHost.code] SECURITY: Cut must NOT write pairCode to clipboard")
            check(state.pairHostSheet.codeDigits == "482913", "[PairHost.code] SECURITY: Cut must NOT mutate pairCode")
        } else {
            failures.append("[PairHost.code] Missing SecondaryTextFieldAccessibilityElement for pairHostCode")
        }

        // Tabbing to Cancel button in Pair Host sheet makes focusedUIElement() return that HitRegionAccessibilityElement
        if let pairScene = host.renderer.lastScene {
            controller.stepKeyboardFocus(direction: 1, in: pairScene) // code -> Cancel
            renderFrame()
            let focusedObj = host.accessibilityFocusedUIElement
            check(focusedObj is HitRegionAccessibilityElement, "[PairHost.TabToButton] Expected HitRegionAccessibilityElement, got \(String(describing: focusedObj))")
            capturedPairCancelBtn = focusedObj as? HitRegionAccessibilityElement
        }
        controller.setFocus(.none)
        renderFrame()

        // SECURITY (P1-5 / P1-6): Retained stale modal handles must refuse focus/mutation after modal closes & reopens
        if let staleBtn = capturedPairCancelBtn {
            staleBtn.setAccessibilityFocused(true)
            check(state.keyboardFocusTarget == nil, "[StaleModalHandle] Stale HitRegionAccessibilityElement must NOT steal keyboardFocusTarget after modal close")
            check(!staleBtn.accessibilityPerformPress(), "[StaleModalHandle] Stale HitRegionAccessibilityElement must refuse accessibilityPerformPress")
        }
        if let staleCodeEl = capturedCodeEl {
            controller.openPairHostSheet()
            renderFrame()
            staleCodeEl.setAccessibilityValue("999999")
            check(state.pairHostSheet.codeDigits.isEmpty, "[StaleFieldHandle] Stale PairCode handle from prior modal epoch must NOT mutate reopened sheet")
            controller.setFocus(.none)
            renderFrame()
        }

        // 8. Composer AXTextArea focus + stale-session handle isolation check
        state.activeSessionId = "ax-session-a"
        controller.setFocus(.composer)
        renderFrame()
        if let focusedEl = host.accessibilityFocusedUIElement as? NSAccessibilityElement {
            check(focusedEl.accessibilityRole() == .textArea, "[Composer] Expected AXTextArea, got \(String(describing: focusedEl.accessibilityRole()))")
            focusedEl.setAccessibilityValue("Draft for A")
            check(state.composerEditor.text == "Draft for A", "[Composer] AXValue write failed")
            // Switch active session and verify old composer AX handle cannot mutate session B!
            state.activeSessionId = "ax-session-b"
            state.composerEditor.setText("Draft for B", selectEnd: true, recordUndo: false)
            renderFrame()
            focusedEl.setAccessibilityValue("Injected into B")
            check(state.composerEditor.text == "Draft for B", "[Composer.SessionIsolation] Stale Composer handle from session A must NOT mutate session B")
        } else {
            failures.append("[Composer] focusedUIElement() did not return composer AXTextArea")
        }

        // 9. P1-7: Offline isolation check — verify zero network requests were scheduled during --verify-ax
        check(host.client.scheduledNetworkRequestCount == 0, "[OfflineVerifyAX] Expected 0 scheduled network requests, got \(host.client.scheduledNetworkRequestCount)")

        return failures
    }
}
