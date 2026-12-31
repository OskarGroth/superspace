import AppKit
import SuperspaceCore

/// Thin, strictly lazy on-demand semantic `NSAccessibility` projection for `MetalWorkspaceView`.
///
/// Lives exclusively in `SuperspaceMetal` so `SuperspaceCore` stays 100% AppKit-free.
/// Zero allocations happen on 120Hz render frames when no Accessibility client is active.
/// Projects `RenderScene.accessibilitySnapshot` into real macOS semantic containers
/// (`AXSheet`, `AXPopover`, `AXGroup`, `AXScrollArea`, `AXList`) in visual reading order,
/// unifies Composer + Secondary inputs into a single `TextInputAccessibilityElement`,
/// and maps `HitRegion.semantics` to true macOS roles (`AXButton`, `AXCheckBox`/`AXSwitch`,
/// `AXRadioButton`, `AXDisclosureTriangle`, `AXTabButton`, `AXLink`).
final class WorkspaceAccessibilityBridge {
    struct ApprovalSnapshot: Equatable {
        let sessionId: String?
        let requestId: String
        let revision: String?
        let ended: Bool
    }

    weak var hostView: MetalWorkspaceView?

    /// Optional test hook invoked whenever an AX notification is posted (used by `--verify-ax`).
    var onNotificationPosted: ((AnyObject, NSAccessibility.Notification, [NSAccessibility.NotificationUserInfoKey: Any]?) -> Void)?

    private var hasBuiltAXTree: Bool = false

    private var containerElementsById: [String: SemanticContainerAccessibilityElement] = [:]
    private var orderedContainers: [SemanticContainerAccessibilityElement] = []

    private var composerElementsBySessionKey: [String: TextInputAccessibilityElement] = [:]
    private var secondaryFieldElementsById: [SecondaryTextFieldID: TextInputAccessibilityElement] = [:]
    private var orderedTextInputs: [TextInputAccessibilityElement] = []

    private var approvalGroupElement: ApprovalCardAccessibilityElement? = nil
    private var approvalGroupSnapshotKey: String? = nil

    private var buttonElementsByKey: [String: HitRegionAccessibilityElement] = [:]
    private var buttonElementsByControlKey: [String: HitRegionAccessibilityElement] = [:]
    private var orderedHitTargets: [HitRegionAccessibilityElement] = []

    private var staticTextElementsByKey: [String: StaticTextAccessibilityElement] = [:]
    private var orderedStaticTexts: [StaticTextAccessibilityElement] = []

    private var readOnlyTextAreaElementsByKey: [String: ReadOnlyTextAreaAccessibilityElement] = [:]
    private var orderedReadOnlyTextAreas: [ReadOnlyTextAreaAccessibilityElement] = []

    // Notification state tracking
    private struct FocusNotificationKey: Equatable {
        let scope: ActiveNavigationScope
        let sessionId: String?
        let modalEpoch: UInt64
        let targetId: String
    }
    private var lastFocusNotificationKey: FocusNotificationKey? = nil
    private var lastLayoutSignature: String = ""
    private var lastLayoutScope: ActiveNavigationScope? = nil

    init(hostView: MetalWorkspaceView) {
        self.hostView = hostView
        hostView.state.onVoiceOverAnnouncement = { [weak self] msg in
            self?.postAnnouncement(msg)
        }
    }

    // MARK: - Helpers

    func currentModalScope(for host: MetalWorkspaceView) -> ActiveNavigationScope {
        KeyboardFocusNavigator.activeScope(state: host.state, commandPalette: host.renderer.commandPalette)
    }

    private var isAXNotificationActive: Bool {
        hasBuiltAXTree || NSWorkspace.shared.isVoiceOverEnabled || onNotificationPosted != nil
    }

    private func postNotification(
        _ notification: NSAccessibility.Notification,
        element: AnyObject,
        userInfo: [NSAccessibility.NotificationUserInfoKey: Any]? = nil
    ) {
        onNotificationPosted?(element, notification, userInfo)
        if let userInfo {
            NSAccessibility.post(element: element, notification: notification, userInfo: userInfo)
        } else {
            NSAccessibility.post(element: element, notification: notification)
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

    // MARK: - Element Upsert Helpers

    private func activeComposerElement(for host: MetalWorkspaceView, parent: AnyObject?) -> TextInputAccessibilityElement {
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
            existing.setParentElement(parent)
            return existing
        }
        composerElementsBySessionKey[key]?.invalidate()
        let created = TextInputAccessibilityElement(
            bridge: self,
            target: .composer,
            boundScope: .main,
            boundSessionId: sid,
            boundReviewKey: nil,
            boundModalEpoch: epoch
        )
        created.setParentElement(parent)
        composerElementsBySessionKey[key] = created
        return created
    }

    private func upsertSecondaryFieldElement(
        for field: RenderedSecondaryTextField,
        scope: ActiveNavigationScope,
        host: MetalWorkspaceView,
        parent: AnyObject?
    ) -> TextInputAccessibilityElement {
        let activeSid = host.state.activeSessionId
        let liveEpoch = host.state.modalInstanceEpoch
        let reviewKey = (field.id == .documentReviewNote) ? host.state.documentReviewFeedbackOpenForKey : nil
        let elem: TextInputAccessibilityElement
        if let existing = secondaryFieldElementsById[field.id],
           existing.isValid,
           existing.boundScope == scope,
           existing.boundSessionId == activeSid,
           existing.boundModalEpoch == liveEpoch,
           existing.boundReviewKey == reviewKey {
            elem = existing
        } else {
            secondaryFieldElementsById[field.id]?.invalidate()
            elem = TextInputAccessibilityElement(
                bridge: self,
                target: .secondary(field.id),
                boundScope: scope,
                boundSessionId: activeSid,
                boundReviewKey: reviewKey,
                boundModalEpoch: liveEpoch
            )
            secondaryFieldElementsById[field.id] = elem
        }
        elem.update(field: field, parent: parent)
        return elem
    }

    private func resolveApprovalGroupElement(
        for pending: PendingRequestModel?,
        sessionId: String?,
        modalEpoch: UInt64,
        scope: ActiveNavigationScope
    ) -> ApprovalCardAccessibilityElement? {
        guard let pending else {
            approvalGroupElement?.invalidate()
            approvalGroupElement = nil
            approvalGroupSnapshotKey = nil
            return nil
        }
        let snapKey = "\(scope):\(sessionId ?? ""):\(pending.requestId):\(pending.revision ?? ""):\(pending.ended):\(modalEpoch)"
        if let existing = approvalGroupElement, existing.isValid, approvalGroupSnapshotKey == snapKey {
            return existing
        }
        approvalGroupElement?.invalidate()
        let created = ApprovalCardAccessibilityElement(bridge: self)
        approvalGroupElement = created
        approvalGroupSnapshotKey = snapKey
        return created
    }

    // MARK: - AX Notification Dispatch (Epoch-Safe, Real Non-Ignored Targets)

    /// Synchronizes AX focus, layout, and sheet notifications after each rendered frame.
    /// Zero allocations when no Accessibility client has queried the tree and VoiceOver is off.
    func syncNotifications(for scene: RenderScene) {
        guard isAXNotificationActive, let host = hostView else { return }

        let scope = currentModalScope(for: host)
        let activeSid = scene.activeSessionId ?? host.state.activeSessionId
        let epoch = host.state.modalInstanceEpoch

        // 1. Layout & Sheet creation notifications
        let containerSig = scene.accessibilitySnapshot.containers.map { "\($0.id):\($0.label)" }.joined(separator: "|")
        let fieldSig = scene.secondaryTextFields.map(\.id.rawValue).joined(separator: ",")
        let layoutSig = "\(scope):\(epoch):\(activeSid ?? ""):\(containerSig)::\(fieldSig)"
        var rebuiltTree = false
        if layoutSig != lastLayoutSignature {
            let prevScope = lastLayoutScope
            lastLayoutSignature = layoutSig
            lastLayoutScope = scope
            _ = children()
            rebuiltTree = true

            let isSheetScope = (scope == .newSession || scope == .pairHost || scope == .commandPalette)
            let wasSheetScope = (prevScope == .newSession || prevScope == .pairHost || prevScope == .commandPalette)
            if isSheetScope && (!wasSheetScope || prevScope != scope) {
                if let sheetContainer = orderedContainers.first(where: { $0.descriptorRole == .sheet }) {
                    postNotification(.sheetCreated, element: sheetContainer)
                } else if let win = host.window {
                    postNotification(.sheetCreated, element: win)
                }
            }
            if let layoutTarget: AnyObject = host.window ?? orderedContainers.first {
                postNotification(.layoutChanged, element: layoutTarget)
            }
        }

        // 2. Focus change notifications — posted on the ACTUAL resolved non-ignored child element!
        let curTargetId: String = {
            if let fid = host.activeFocusedSecondaryFieldID() { return "field:\(fid.rawValue)" }
            if let kb = host.state.keyboardFocusTarget { return kb.keyString }
            if scope == .main && host.state.composerFocused { return "composer" }
            return "none"
        }()
        let focusKey = FocusNotificationKey(
            scope: scope,
            sessionId: activeSid,
            modalEpoch: epoch,
            targetId: curTargetId
        )
        if focusKey != lastFocusNotificationKey {
            lastFocusNotificationKey = focusKey
            // Ensure bidirectional parent-child tree is current BEFORE posting AXFocusedUIElementChanged!
            if !rebuiltTree || orderedContainers.first?.boundScope != scope || orderedContainers.first?.boundModalEpoch != epoch {
                _ = children()
            }
            if let focusedEl = focusedUIElement() as AnyObject?, focusedEl !== host {
                postNotification(.focusedUIElementChanged, element: focusedEl)
            }
        }
    }

    func postComposerValueChanged() {
        guard isAXNotificationActive, let host = hostView, host.renderer.lastScene != nil else { return }
        let scope = currentModalScope(for: host)
        guard scope == .main, !host.state.voiceModeActive else { return }
        if containerElementsById["container:composer"] == nil
            || orderedContainers.first?.boundScope != scope
            || orderedContainers.first?.boundModalEpoch != host.state.modalInstanceEpoch {
            _ = children()
        }
        let elem = activeComposerElement(for: host, parent: containerElementsById["container:composer"] ?? host)
        if elem.isValid {
            postNotification(.valueChanged, element: elem)
        }
    }

    func postComposerSelectionChanged() {
        guard isAXNotificationActive, let host = hostView, host.renderer.lastScene != nil else { return }
        let scope = currentModalScope(for: host)
        guard scope == .main, !host.state.voiceModeActive else { return }
        if containerElementsById["container:composer"] == nil
            || orderedContainers.first?.boundScope != scope
            || orderedContainers.first?.boundModalEpoch != host.state.modalInstanceEpoch {
            _ = children()
        }
        let elem = activeComposerElement(for: host, parent: containerElementsById["container:composer"] ?? host)
        if elem.isValid {
            postNotification(.selectedTextChanged, element: elem)
        }
    }

    func postSecondaryFieldValueChanged(_ fieldId: SecondaryTextFieldID) {
        // SECURITY INVARIANT: Never emit valueChanged notifications for secure pairing credentials
        guard fieldId != .pairHostCode, isAXNotificationActive, let host = hostView, host.renderer.lastScene != nil else { return }
        let scope = currentModalScope(for: host)
        guard KeyboardFocusNavigator.isSecondaryFieldAllowed(
            fieldId,
            in: scope,
            commandPaletteInActionPanel: host.renderer.commandPalette.isInActionPanel
        ) else { return }
        let elem: TextInputAccessibilityElement?
        if let existing = secondaryFieldElementsById[fieldId],
           existing.isValid,
           existing.boundScope == scope,
           existing.boundModalEpoch == host.state.modalInstanceEpoch {
            elem = existing
        } else if let field = host.renderer.lastScene?.secondaryTextField(fieldId) {
            elem = upsertSecondaryFieldElement(for: field, scope: scope, host: host, parent: containerForField(fieldId, scope: scope))
        } else {
            elem = nil
        }
        if let elem, elem.isValid {
            postNotification(.valueChanged, element: elem)
        }
    }

    func postSecondaryFieldSelectionChanged(_ fieldId: SecondaryTextFieldID) {
        guard fieldId != .pairHostCode, isAXNotificationActive, let host = hostView else { return }
        let scope = currentModalScope(for: host)
        guard KeyboardFocusNavigator.isSecondaryFieldAllowed(
            fieldId,
            in: scope,
            commandPaletteInActionPanel: host.renderer.commandPalette.isInActionPanel
        ) else { return }
        let elem: TextInputAccessibilityElement?
        if let existing = secondaryFieldElementsById[fieldId],
           existing.isValid,
           existing.boundScope == scope,
           existing.boundModalEpoch == host.state.modalInstanceEpoch {
            elem = existing
        } else if let field = host.renderer.lastScene?.secondaryTextField(fieldId) {
            elem = upsertSecondaryFieldElement(for: field, scope: scope, host: host, parent: containerForField(fieldId, scope: scope))
        } else {
            elem = nil
        }
        if let elem, elem.isValid {
            postNotification(.selectedTextChanged, element: elem)
        }
    }

    /// Posts a polite VoiceOver announcement on `NSApp` (NEVER on ignored `MetalWorkspaceView`).
    func postAnnouncement(_ text: String, priority: NSAccessibilityPriorityLevel = .medium) {
        guard NSWorkspace.shared.isVoiceOverEnabled || onNotificationPosted != nil else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
            .announcement: trimmed,
            .priority: priority.rawValue
        ]
        postNotification(.announcementRequested, element: NSApp, userInfo: userInfo)
    }

    // MARK: - Accessibility Tree Queries (Semantic Hierarchy in Visual Reading Order)

    private func focusRegion(for fieldId: SecondaryTextFieldID) -> FocusRegion {
        switch fieldId {
        case .commandPaletteQuery, .commandPaletteSubAction, .newSessionFolderSearch, .newSessionPrompt, .pairHostURL, .pairHostCode, .goalObjective, .goalCheckCommand:
            return .modal
        case .settingsSearch, .settingsNewProfileName, .appWindowFilter, .documentReviewNote, .workQuickCapture,
             .routinePrompt, .routineSchedule, .routineCheckCommand:
            return .slot
        case .findInThread:
            return .chatBody
        }
    }

    private func containerForField(_ fieldId: SecondaryTextFieldID, scope: ActiveNavigationScope) -> AnyObject? {
        let reg = focusRegion(for: fieldId)
        if let c = orderedContainers.first(where: { $0.region == reg }) {
            return c
        }
        return orderedContainers.first ?? hostView
    }

    func focusedUIElement() -> Any? {
        guard let host = hostView else { return nil }
        hasBuiltAXTree = true
        let scope = currentModalScope(for: host)
        let liveEpoch = host.state.modalInstanceEpoch
        if let scene = host.renderer.lastScene {
            let containersStale = orderedContainers.isEmpty
                || orderedContainers.first?.boundScope != scope
                || orderedContainers.first?.boundModalEpoch != liveEpoch
            if let fid = host.activeFocusedSecondaryFieldID(),
               KeyboardFocusNavigator.isSecondaryFieldAllowed(
                fid,
                in: scope,
                commandPaletteInActionPanel: host.renderer.commandPalette.isInActionPanel
               ),
               let field = scene.secondaryTextField(fid) {
                if containersStale || secondaryFieldElementsById[fid] == nil {
                    _ = children()
                }
                let parent = containerForField(fid, scope: scope)
                return upsertSecondaryFieldElement(for: field, scope: scope, host: host, parent: parent)
            }
            if case .control(let controlKey) = host.state.keyboardFocusTarget {
                if !containersStale,
                   let cached = buttonElementsByControlKey[controlKey],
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
                if containersStale || containerElementsById["container:composer"] == nil {
                    _ = children()
                }
                let parent = containerElementsById["container:composer"] ?? host
                return activeComposerElement(for: host, parent: parent)
            }
        }
        return host
    }

    func children() -> [Any] {
        guard let host = hostView, let scene = host.renderer.lastScene else {
            invalidateAllCachedElements()
            return []
        }
        hasBuiltAXTree = true

        let scope = currentModalScope(for: host)
        let activeSid = scene.activeSessionId ?? host.state.activeSessionId
        let liveEpoch = host.state.modalInstanceEpoch
        let livePending = host.state.pendingRequests.first
        let windowSizePt = host.bounds.size
        let snapshot = scene.accessibilitySnapshot
        let paletteInActionPanel = host.renderer.commandPalette.isInActionPanel

        // 1. Upsert semantic containers in exact visual reading order from `AccessibilitySnapshot`
        var activeContainerIds: Set<String> = []
        var nextContainers: [SemanticContainerAccessibilityElement] = []
        var containerByRegion: [FocusRegion: SemanticContainerAccessibilityElement] = [:]
        var bucketChildren: [String: [Any]] = [:]

        for desc in snapshot.containers {
            activeContainerIds.insert(desc.id)
            let cont: SemanticContainerAccessibilityElement
            if let existing = containerElementsById[desc.id],
               existing.isValid,
               existing.boundScope == scope,
               existing.boundModalEpoch == liveEpoch {
                cont = existing
            } else {
                containerElementsById[desc.id]?.invalidate()
                cont = SemanticContainerAccessibilityElement(
                    bridge: self,
                    descriptor: desc,
                    boundScope: scope,
                    boundModalEpoch: liveEpoch
                )
                containerElementsById[desc.id] = cont
            }
            cont.update(descriptor: desc, children: [])
            nextContainers.append(cont)
            if containerByRegion[desc.region] == nil {
                containerByRegion[desc.region] = cont
            }
            bucketChildren[desc.id] = []
        }
        for (cid, elem) in containerElementsById where !activeContainerIds.contains(cid) {
            elem.invalidate()
        }
        containerElementsById = containerElementsById.filter { activeContainerIds.contains($0.key) }
        orderedContainers = nextContainers

        func owningContainer(for region: FocusRegion) -> SemanticContainerAccessibilityElement? {
            containerByRegion[region] ?? nextContainers.first
        }

        var uncontainedFallback: [Any] = []
        func appendToContainer(region: FocusRegion, element: Any) {
            if let cont = owningContainer(for: region) {
                bucketChildren[cont.descriptorId, default: []].append(element)
            } else {
                uncontainedFallback.append(element)
            }
        }

        // 2. Static Texts emitted by views (modal titles/errors, settings headings/labels, diffs, file viewer, native surface, flow, voice mode)
        var activeStaticKeys: Set<String> = []
        var nextStaticTexts: [StaticTextAccessibilityElement] = []
        let allowedStaticRegions = Set(snapshot.containers.map(\.region))

        for st in snapshot.staticTexts where allowedStaticRegions.contains(st.region) {
            let scopedKey = "\(scope):\(activeSid ?? ""):\(st.id)"
            activeStaticKeys.insert(scopedKey)
            let parent: AnyObject = owningContainer(for: st.region) ?? host
            let elem: StaticTextAccessibilityElement
            if let cached = staticTextElementsByKey[scopedKey],
               cached.isValid,
               cached.boundScope == scope,
               cached.boundSessionId == activeSid,
               cached.boundModalEpoch == liveEpoch {
                elem = cached
            } else {
                staticTextElementsByKey[scopedKey]?.invalidate()
                elem = StaticTextAccessibilityElement(
                    bridge: self,
                    identifier: st.id,
                    boundScope: scope,
                    boundSessionId: activeSid,
                    boundModalEpoch: liveEpoch
                )
                staticTextElementsByKey[scopedKey] = elem
            }
            elem.update(text: st.text, rectPt: st.rectPt, isHeading: st.isHeading, isError: st.isError, parent: parent)
            nextStaticTexts.append(elem)
            appendToContainer(region: st.region, element: elem)
        }

        // 2B. Visible Chat, Diff & File selectable text blocks (`AXStaticText`)
        if scope == .main {
            let surfacesToProject: [(surface: String, region: FocusRegion)] = {
                var out: [(String, FocusRegion)] = []
                if host.state.expansionSpring.position < 0.5 && host.state.isChatVisible {
                    out.append(("chat", .chatBody))
                }
                if host.state.companionSlots.contains(.diffs) {
                    out.append(("diff", .slot))
                }
                if host.state.companionSlots.contains(.fileViewer) {
                    out.append(("file", .slot))
                }
                return out
            }()

            for (surfaceName, region) in surfacesToProject {
                var blockOrder: [String] = []
                var blockSlices: [String: [(text: String, blockId: String, trailingJoin: LineJoinSeparator)]] = [:]
                var blockRects: [String: CGRect] = [:]

                for line in host.renderer.selection.lines where line.surface == surfaceName {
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

                let parent: AnyObject = owningContainer(for: region) ?? host
                for blockId in blockOrder {
                    guard let slices = blockSlices[blockId], let rectPt = blockRects[blockId] else { continue }
                    let joined = NativeTextSelectionController.joinSelectedSlices(slices)
                    guard !joined.isEmpty else { continue }
                    let scopedKey = "\(surfaceName)-block:\(activeSid ?? ""):\(blockId)"
                    activeStaticKeys.insert(scopedKey)

                    let elem: StaticTextAccessibilityElement
                    if let cached = staticTextElementsByKey[scopedKey],
                       cached.isValid,
                       cached.boundScope == scope,
                       cached.boundSessionId == activeSid,
                       cached.boundModalEpoch == liveEpoch {
                        elem = cached
                    } else {
                        staticTextElementsByKey[scopedKey]?.invalidate()
                        elem = StaticTextAccessibilityElement(
                            bridge: self,
                            identifier: "\(surfaceName)-block-\(blockId)",
                            boundScope: scope,
                            boundSessionId: activeSid,
                            boundModalEpoch: liveEpoch
                        )
                        staticTextElementsByKey[scopedKey] = elem
                    }
                    elem.update(text: joined, rectPt: rectPt, isHeading: false, isError: false, parent: parent)
                    nextStaticTexts.append(elem)
                    appendToContainer(region: region, element: elem)
                }
            }
        }
        for (k, elem) in staticTextElementsByKey where !activeStaticKeys.contains(k) {
            elem.invalidate()
        }
        staticTextElementsByKey = staticTextElementsByKey.filter { activeStaticKeys.contains($0.key) }
        orderedStaticTexts = nextStaticTexts

        // 2C. Read-only text areas (e.g. Terminal PTY visible screen snapshot)
        var activeROKeys: Set<String> = []
        var nextROAreas: [ReadOnlyTextAreaAccessibilityElement] = []
        for ro in snapshot.readOnlyTextAreas where allowedStaticRegions.contains(ro.region) {
            let scopedKey = "\(scope):\(activeSid ?? ""):\(ro.id)"
            activeROKeys.insert(scopedKey)
            let parent: AnyObject = owningContainer(for: ro.region) ?? host
            let elem: ReadOnlyTextAreaAccessibilityElement
            if let cached = readOnlyTextAreaElementsByKey[scopedKey],
               cached.isValid,
               cached.boundScope == scope,
               cached.boundSessionId == activeSid,
               cached.boundModalEpoch == liveEpoch {
                elem = cached
            } else {
                readOnlyTextAreaElementsByKey[scopedKey]?.invalidate()
                elem = ReadOnlyTextAreaAccessibilityElement(
                    bridge: self,
                    identifier: ro.id,
                    boundScope: scope,
                    boundSessionId: activeSid,
                    boundModalEpoch: liveEpoch
                )
                readOnlyTextAreaElementsByKey[scopedKey] = elem
            }
            elem.update(label: ro.label, text: ro.text, rectPt: ro.rectPt, parent: parent)
            nextROAreas.append(elem)
            appendToContainer(region: ro.region, element: elem)
        }
        for (k, elem) in readOnlyTextAreaElementsByKey where !activeROKeys.contains(k) {
            elem.invalidate()
        }
        readOnlyTextAreaElementsByKey = readOnlyTextAreaElementsByKey.filter { activeROKeys.contains($0.key) }
        orderedReadOnlyTextAreas = nextROAreas

        // 3. Secondary Text Fields (`TextInputAccessibilityElement` — `.textArea` for multiline, `.searchField`/`.secureTextField`/`.textField` otherwise)
        var activeFieldIds: Set<SecondaryTextFieldID> = []
        var nextTextInputs: [TextInputAccessibilityElement] = []
        for field in scene.secondaryTextFields where KeyboardFocusNavigator.isSecondaryFieldAllowed(
            field.id,
            in: scope,
            commandPaletteInActionPanel: paletteInActionPanel
        ) {
            let reg = focusRegion(for: field.id)
            let parent: AnyObject = owningContainer(for: reg) ?? host
            let elem = upsertSecondaryFieldElement(for: field, scope: scope, host: host, parent: parent)
            activeFieldIds.insert(field.id)
            nextTextInputs.append(elem)
            appendToContainer(region: reg, element: elem)
        }
        for (fid, elem) in secondaryFieldElementsById where !activeFieldIds.contains(fid) {
            elem.invalidate()
        }
        secondaryFieldElementsById = secondaryFieldElementsById.filter { activeFieldIds.contains($0.key) }

        // 4. Active Composer (`TextInputAccessibilityElement` with `.textArea`) inside Composer container (strictly AFTER Chat Stream!)
        if scope == .main, !host.state.voiceModeActive, !scene.composerRectPt.isEmpty {
            let parent: AnyObject = owningContainer(for: .composer) ?? host
            let compElem = activeComposerElement(for: host, parent: parent)
            nextTextInputs.append(compElem)
            appendToContainer(region: .composer, element: compElem)
        } else {
            for elem in composerElementsBySessionKey.values { elem.invalidate() }
            composerElementsBySessionKey.removeAll()
        }
        orderedTextInputs = nextTextInputs

        // 5. Interactive Controls (`HitRegionAccessibilityElement` with true macOS AX roles)
        let approvalScopeAllowed = (scope == .main || scope == .voiceMode)
        let liveApprovalGroup = approvalScopeAllowed
            ? resolveApprovalGroupElement(for: livePending, sessionId: activeSid, modalEpoch: liveEpoch, scope: scope)
            : resolveApprovalGroupElement(for: nil, sessionId: activeSid, modalEpoch: liveEpoch, scope: scope)

        var approvalButtons: [HitRegionAccessibilityElement] = []
        var painterOrderedButtons: [HitRegionAccessibilityElement] = []
        var activeButtonKeys: Set<String> = []
        var keyCollisions: [String: Int] = [:]
        var controlKeyCollisions: [String: Int] = [:]
        var nextButtonsByControlKey: [String: HitRegionAccessibilityElement] = [:]

        for (regionIdx, region) in scene.hitRegions.enumerated() {
            // Single source of truth: delegate scope filtering to KeyboardFocusNavigator!
            guard KeyboardFocusNavigator.isRegionAllowed(region, in: scope, scene: scene, windowSizePt: windowSizePt) else {
                continue
            }
            let effectiveRectPt = region.effectiveClickableRectPt
            guard effectiveRectPt.width > 0.5 && effectiveRectPt.height > 0.5 else {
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
               let baseCK = KeyboardFocusNavigator.resolvedBaseControlKey(
                   for: region,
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
               cached.action == region.action {
                elem = cached
            } else {
                buttonElementsByKey[uniqueKey]?.invalidate()
                elem = HitRegionAccessibilityElement(bridge: self, identifier: uniqueKey)
                buttonElementsByKey[uniqueKey] = elem
            }

            let isApprovalBtn = approvalScopeAllowed && descriptor.approvalSnapshot != nil
            if isApprovalBtn && liveApprovalGroup == nil {
                continue
            }
            let parentObj: AnyObject = isApprovalBtn
                ? (liveApprovalGroup ?? owningContainer(for: .approval) ?? host)
                : (owningContainer(for: region.region) ?? host)

            elem.update(
                title: descriptor.title,
                rectPt: effectiveRectPt,
                action: region.action,
                semantics: region.semantics,
                region: region.region,
                isEnabled: region.isEnabled,
                sessionId: activeSid,
                modalScope: scope,
                modalEpoch: liveEpoch,
                approvalSnapshot: descriptor.approvalSnapshot,
                controlKey: uniqueControlKey,
                zOrder: region.zOrder ?? regionIdx,
                parent: parentObj
            )
            if let ck = uniqueControlKey {
                nextButtonsByControlKey[ck] = elem
            }
            painterOrderedButtons.append(elem)
            if isApprovalBtn {
                approvalButtons.append(elem)
            } else {
                appendToContainer(region: region.region, element: elem)
            }
        }
        orderedHitTargets = painterOrderedButtons
        buttonElementsByControlKey = nextButtonsByControlKey

        for (key, elem) in buttonElementsByKey where !activeButtonKeys.contains(key) {
            elem.invalidate()
        }
        buttonElementsByKey = buttonElementsByKey.filter { activeButtonKeys.contains($0.key) }

        // 6. Attach Approval Card `AXGroup` inside its `.approval` container
        if approvalScopeAllowed, let pending = livePending, let approvalGroup = liveApprovalGroup {
            let cardRect = scene.approvalCardRectPt ?? {
                let union = approvalButtons.reduce(CGRect.null) { acc, btn in acc.union(btn.rectPt) }
                return union.isNull ? scene.chatColumnRectPt : union.insetBy(dx: -14, dy: -14)
            }()
            let approvalParent: AnyObject = owningContainer(for: .approval) ?? host
            approvalGroup.update(
                request: pending,
                state: host.state,
                rectPt: cardRect,
                buttonChildren: approvalButtons,
                scope: scope,
                parent: approvalParent
            )
            appendToContainer(region: .approval, element: approvalGroup)
        }

        // 7. Finalize containers in exact reading order (skipping empty non-sheet/non-popover containers,
        //    and invalidating/evicting omitted containers so `hitTest(_:)` NEVER returns an orphan!)
        var result: [Any] = []
        var emittedContainers: [SemanticContainerAccessibilityElement] = []
        var emittedIds: Set<String> = []
        for cont in nextContainers {
            let kids = bucketChildren[cont.descriptorId] ?? []
            if !kids.isEmpty || cont.descriptorRole == .sheet || cont.descriptorRole == .popover {
                cont.update(descriptor: cont.descriptor, children: kids)
                result.append(cont)
                emittedContainers.append(cont)
                emittedIds.insert(cont.descriptorId)
            } else {
                cont.invalidate()
            }
        }
        containerElementsById = containerElementsById.filter { emittedIds.contains($0.key) }
        orderedContainers = emittedContainers
        result.append(contentsOf: uncontainedFallback)
        return result
    }

    func hitTest(_ screenPoint: NSPoint) -> Any? {
        guard let host = hostView else { return nil }
        _ = children()
        let scope = currentModalScope(for: host)

        // P0 #1: Strict AX hit-test occlusion for foreground mention autocomplete popover & whisper/recovery strip.
        // Never allow AX hit-testing on popup/strip padding or background to fall through to approval cards or chat controls!
        if let scene = host.renderer.lastScene {
            if let popRectPt = scene.mentionPopupRectPt, !popRectPt.isEmpty {
                let popScreenRect = screenRect(forViewRectPt: popRectPt)
                if popScreenRect.contains(screenPoint) {
                    var winningPopoverBtn: HitRegionAccessibilityElement? = nil
                    var winningZ = Int.min
                    var winningIdx = -1
                    for (idx, btn) in orderedHitTargets.enumerated()
                        where btn.isValid && btn.region == .popover && btn.accessibilityFrame().contains(screenPoint) {
                        let z = btn.zOrder
                        if winningPopoverBtn == nil || z > winningZ || (z == winningZ && idx > winningIdx) {
                            winningPopoverBtn = btn
                            winningZ = z
                            winningIdx = idx
                        }
                    }
                    if let winningPopoverBtn { return winningPopoverBtn }
                    if let popCont = containerElementsById["container:popover:mention-autocomplete"], popCont.isValid {
                        return popCont
                    }
                    return host
                }
            }
            if let whisperRectPt = scene.mentionWhisperRectPt, !whisperRectPt.isEmpty {
                let whisperScreenRect = screenRect(forViewRectPt: whisperRectPt)
                if whisperScreenRect.contains(screenPoint) {
                    var winningStripBtn: HitRegionAccessibilityElement? = nil
                    var winningZ = Int.min
                    var winningIdx = -1
                    for (idx, btn) in orderedHitTargets.enumerated()
                        where btn.isValid && btn.region == .composer && btn.accessibilityFrame().contains(screenPoint) {
                        let z = btn.zOrder
                        if winningStripBtn == nil || z > winningZ || (z == winningZ && idx > winningIdx) {
                            winningStripBtn = btn
                            winningZ = z
                            winningIdx = idx
                        }
                    }
                    if let winningStripBtn { return winningStripBtn }
                    if let compCont = containerElementsById["container:composer"], compCont.isValid {
                        return compCont
                    }
                    return host
                }
            }
        }

        // Exact z-order + painter-order winner matching `RenderScene.topHitRegion(at:)`
        var winningBtn: HitRegionAccessibilityElement? = nil
        var winningZ = Int.min
        var winningIdx = -1
        for (idx, btn) in orderedHitTargets.enumerated() where btn.isValid && btn.accessibilityFrame().contains(screenPoint) {
            let z = btn.zOrder
            if winningBtn == nil || z > winningZ || (z == winningZ && idx > winningIdx) {
                winningBtn = btn
                winningZ = z
                winningIdx = idx
            }
        }
        if let winningBtn {
            return winningBtn
        }

        // Text inputs (secondary fields + composer)
        for field in orderedTextInputs.reversed() where field.isValid && field.accessibilityFrame().contains(screenPoint) {
            return field
        }

        if (scope == .main || scope == .voiceMode),
           let approvalGroup = approvalGroupElement,
           approvalGroup.isValid,
           approvalGroup.accessibilityFrame().contains(screenPoint) {
            return approvalGroup
        }

        for ro in orderedReadOnlyTextAreas.reversed() where ro.isValid && ro.accessibilityFrame().contains(screenPoint) {
            return ro
        }

        for st in orderedStaticTexts.reversed() where st.isValid && st.accessibilityFrame().contains(screenPoint) {
            return st
        }

        for cont in orderedContainers.reversed() where cont.isValid && cont.accessibilityFrame().contains(screenPoint) {
            return cont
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

        if let snap = element.approvalSnapshot {
            guard (liveScope == .main || liveScope == .voiceMode),
                  let liveReq = host.state.pendingRequests.first,
                  liveReq.requestId == snap.requestId,
                  liveReq.revision == snap.revision,
                  liveReq.ended == snap.ended,
                  snap.sessionId == host.state.activeSessionId else {
                element.invalidate()
                return false
            }
        }

        guard let scene = host.renderer.lastScene else {
            element.invalidate()
            return false
        }
        let windowSizePt = host.bounds.size
        let matching = scene.hitRegions.first { region in
            guard region.action == action else { return false }
            guard KeyboardFocusNavigator.isRegionAllowed(region, in: liveScope, scene: scene, windowSizePt: windowSizePt) else {
                return false
            }
            if let rck = region.controlKey, let eck = element.controlKey {
                let baseEck = eck.components(separatedBy: "#").first ?? eck
                guard rck == eck || rck == baseEck else { return false }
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

    /// Invalidates all cached accessibility elements and resets notification diffing state
    /// when presented scene geometry is cleared fail-closed (e.g. after an unrecoverable GPU error).
    func clearPresentedAccessibilityState() {
        invalidateAllCachedElements()
        lastLayoutSignature = ""
        lastLayoutScope = nil
        lastFocusNotificationKey = nil
        if isAXNotificationActive, let host = hostView {
            let target: AnyObject = host.window ?? host
            postNotification(.layoutChanged, element: target)
        }
    }

    private func invalidateAllCachedElements() {
        for elem in containerElementsById.values { elem.invalidate() }
        containerElementsById.removeAll()
        orderedContainers.removeAll()
        for elem in composerElementsBySessionKey.values { elem.invalidate() }
        composerElementsBySessionKey.removeAll()
        for elem in secondaryFieldElementsById.values { elem.invalidate() }
        secondaryFieldElementsById.removeAll()
        orderedTextInputs.removeAll()
        for elem in buttonElementsByKey.values { elem.invalidate() }
        buttonElementsByKey.removeAll()
        buttonElementsByControlKey.removeAll()
        orderedHitTargets.removeAll()
        for elem in staticTextElementsByKey.values { elem.invalidate() }
        staticTextElementsByKey.removeAll()
        orderedStaticTexts.removeAll()
        for elem in readOnlyTextAreaElementsByKey.values { elem.invalidate() }
        readOnlyTextAreaElementsByKey.removeAll()
        orderedReadOnlyTextAreas.removeAll()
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

        // Secondary text fields are strictly exposed as `TextInputAccessibilityElement` — NEVER `AXButton`!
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
        case .toggleDiffChapter(let chapterId):
            return ButtonDescriptor(key: "diff-chapter:\(sid):\(chapterId)", title: explicit ?? "Toggle diff chapter \(chapterId)", approvalSnapshot: nil)
        case .mentionDiffFileInChat(let path):
            return ButtonDescriptor(key: "diff-mention:\(sid):\(path)", title: explicit ?? "Mention \(path) in chat", approvalSnapshot: nil)
        case .toggleDiffCollapseUnchanged:
            return ButtonDescriptor(key: "diff-collapse-unchanged:\(sid)", title: explicit ?? "Toggle unchanged diff lines", approvalSnapshot: nil)
        case .stageClipboardContext:
            return ButtonDescriptor(key: "ambient-clipboard", title: explicit ?? "Stage clipboard context", approvalSnapshot: nil)
        case .snapFrontmostExternalApp:
            return ButtonDescriptor(key: "ambient-snap-app", title: explicit ?? "Snap frontmost app window", approvalSnapshot: nil)
        case .revokeDesktopControl:
            return ButtonDescriptor(key: "revoke-desktop-control", title: explicit ?? "Stop and revoke desktop control", approvalSnapshot: nil)
        case .selectSession(let targetSid):
            let title = explicit ?? (state.sessions.first(where: { $0.id == targetSid })?.title ?? "Session")
            return ButtonDescriptor(key: "session:\(targetSid)", title: "Session: \(title)", approvalSnapshot: nil)
        case .carryOverActiveThread(let sourceSid, let backend, let profile):
            let label = explicit ?? "Continue thread in \(backend)\(profile.map { " (\($0))" } ?? "")"
            return ButtonDescriptor(key: "carry-over:\(sourceSid):\(backend):\(profile ?? "main")", title: label, approvalSnapshot: nil)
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
            let title = explicit ?? opt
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
        case .toggleDesktopPilotMode:
            return ButtonDescriptor(key: "toggle-desktop-pilot", title: explicit ?? (state.desktopPilotActive ? "Exit Desktop Pilot" : "Start Desktop Pilot"), approvalSnapshot: nil)
        case .exitDesktopPilotMode:
            return ButtonDescriptor(key: "exit-desktop-pilot", title: explicit ?? "Exit Desktop Pilot", approvalSnapshot: nil)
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
        case .openMicrophoneSettings:
            return ButtonDescriptor(key: "open-microphone-settings", title: explicit ?? "Open Settings", approvalSnapshot: nil)
        case .dismissAmbientDialogue:
            return ButtonDescriptor(key: "dismiss-ambient-dialogue", title: explicit ?? "Dismiss Dialogue", approvalSnapshot: nil)
        case .toggleSettings:
            return ButtonDescriptor(key: "toggle-settings", title: explicit ?? "Settings", approvalSnapshot: nil)
        case .closeSettings:
            return ButtonDescriptor(key: "close-settings", title: explicit ?? "Close Settings", approvalSnapshot: nil)
        case .shutdownOSR:
            return ButtonDescriptor(key: "shutdown-osr", title: explicit ?? "Close Web Preview", approvalSnapshot: nil)
        case .modalSheetAction(let act):
            let label = explicit ?? describeModalAction(act, state: state)
            let key = region.controlKey ?? "modal:\(act)"
            return ButtonDescriptor(key: key, title: label, approvalSnapshot: nil)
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
        case .setAmbientOrbMode(let mode):
            return ButtonDescriptor(key: "ambient-orb-mode:\(mode.rawValue)", title: explicit ?? "Floating Desktop Orb: \(mode.label)", approvalSnapshot: nil)
        case .resetAmbientAnchor:
            return ButtonDescriptor(key: "ambient-anchor-reset", title: explicit ?? "Reset Orb Position", approvalSnapshot: nil)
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
        case .grantCapturedAppWindow:
            return ButtonDescriptor(key: "grant-appwin", title: explicit ?? "Let Ari help", approvalSnapshot: nil)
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
        case .resumeFlowGoal(let gid, _):
            return ButtonDescriptor(key: "flow-goal-resume:\(gid)", title: explicit ?? "Resume Goal", approvalSnapshot: nil)
        case .continueFlowGoal(let gid, let add, _, _):
            return ButtonDescriptor(key: "flow-goal-continue:\(gid):\(add)", title: explicit ?? "Continue +\(add)", approvalSnapshot: nil)
        case .stopFlowGoal(let gid, _):
            return ButtonDescriptor(key: "flow-goal-stop:\(gid)", title: explicit ?? "Stop Goal", approvalSnapshot: nil)
        case .openFlowGoalDiffs(let sid):
            return ButtonDescriptor(key: "flow-goal-diffs:\(sid)", title: explicit ?? "Open Goal Diffs", approvalSnapshot: nil)
        case .openFlowGoalConstellation(let sid):
            return ButtonDescriptor(key: "flow-goal-constellation:\(sid)", title: explicit ?? "Open Goal Constellation", approvalSnapshot: nil)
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
        case .focusDocumentReviewNote, .focusAppWindowFilter:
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
        case .toggleReviewFindingSelected(let fid):
            return ButtonDescriptor(key: "review-finding-select:\(fid)", title: explicit ?? "Toggle finding selection", approvalSnapshot: nil)
        case .toggleReviewFindingExpanded(let fid):
            return ButtonDescriptor(key: "review-finding-expand:\(fid)", title: explicit ?? "Expand finding details", approvalSnapshot: nil)
        case .toggleReviewSelectAll:
            return ButtonDescriptor(key: "review-finding-select-all", title: explicit ?? "Select all findings", approvalSnapshot: nil)
        case .toggleReviewAllowStale:
            return ButtonDescriptor(key: "review-allow-stale", title: explicit ?? "Send anyway despite stale review", approvalSnapshot: nil)
        case .toggleReviewShowDismissed:
            return ButtonDescriptor(key: "review-show-dismissed", title: explicit ?? "Toggle dismissed findings", approvalSnapshot: nil)
        case .setReviewFindingState(let fid, let st):
            return ButtonDescriptor(key: "review-finding-state:\(fid):\(st)", title: explicit ?? (st == "dismissed" ? "Dismiss finding" : "Restore finding"), approvalSnapshot: nil)
        case .confirmReviewFixSelected(let sid, let tid, let fids, let resume, let stale):
            return ButtonDescriptor(key: "review-fix-selected:\(sid):\(tid):\(fids.count):\(resume ? "1" : "0"):\(stale ? "1" : "0")", title: explicit ?? "Fix selected (\(fids.count))", approvalSnapshot: nil)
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
        case .checkForUpdates:
            return ButtonDescriptor(key: "update-check", title: explicit ?? "Check for Updates", approvalSnapshot: nil)
        case .downloadAvailableUpdate:
            return ButtonDescriptor(key: "update-download", title: explicit ?? "Download Update", approvalSnapshot: nil)
        case .installReadyUpdate:
            return ButtonDescriptor(key: "update-install", title: explicit ?? "Restart to Update", approvalSnapshot: nil)
        case .openUpdateReleaseNotes:
            return ButtonDescriptor(key: "update-notes", title: explicit ?? "Release Notes", approvalSnapshot: nil)
        case .toggleAutoCheckUpdates:
            return ButtonDescriptor(key: "update-auto-check", title: explicit ?? "Check for Updates Automatically", approvalSnapshot: nil)
        case .toggleCompactDrawer:
            return ButtonDescriptor(key: "compact-drawer-toggle", title: explicit ?? "Threads", approvalSnapshot: nil)
        case .closeCompactDrawer:
            return ButtonDescriptor(key: "compact-drawer-close", title: explicit ?? "Close Threads", approvalSnapshot: nil)
        case .selectCompactPosture(let posture):
            return ButtonDescriptor(key: "compact-posture:\(posture.rawValue)", title: explicit ?? posture.label, approvalSnapshot: nil)
        case .openQRScanner:
            return ButtonDescriptor(key: "pair-open-qr-scanner", title: explicit ?? "Scan QR", approvalSnapshot: nil)
        case .workSurfaceAction(let wAct):
            if case .focusQuickCapture = wAct { return nil }
            let key = KeyboardFocusNavigator.baseControlKey(for: action, rectPt: .zero, windowSizePt: .zero) ?? "work-action"
            return ButtonDescriptor(key: key, title: explicit ?? "Work action", approvalSnapshot: nil)
        case .routineSurfaceAction(let rAct):
            if case .focusComposerField = rAct { return nil }
            let key = KeyboardFocusNavigator.baseControlKey(for: action, rectPt: .zero, windowSizePt: .zero) ?? "routine-action"
            return ButtonDescriptor(key: key, title: explicit ?? "Routine action", approvalSnapshot: nil)
        case .inlineMentionAction(let mAct):
            if case .consumeBackdrop = mAct { return nil }
            let key = KeyboardFocusNavigator.baseControlKey(for: action, rectPt: .zero, windowSizePt: .zero) ?? "inline-mention-action"
            let fallbackTitle: String = {
                switch mAct {
                case .selectAutocomplete(let h): return "Mention \(h)"
                case .dismissAutocomplete: return "Dismiss mention menu"
                case .consumeBackdrop: return ""
                case .toggleBypass: return "Toggle inline mention bypass"
                case .retryFailedDraft: return "Retry failed mention"
                case .restoreFailedDraft: return "Restore failed mention draft"
                case .dismissFailedDraft: return "Dismiss failed mention notice"
                case .forward(_, let allowResume): return allowResume ? "Resume and send reply" : "Send reply to thread"
                case .openThread: return "Open mention thread"
                case .dismiss: return "Dismiss mention"
                }
            }()
            return ButtonDescriptor(key: key, title: explicit ?? fallbackTitle, approvalSnapshot: nil)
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
            if idx >= 0 && idx < backends.count { return "Backend: \(backends[idx].label)" }
            return "Select Backend"
        case .selectNewSessionProfile(let name):
            if let p = state.newSessionSheet.profiles.first(where: { $0.name == name }) {
                return "Profile: \(p.displayLabel)"
            }
            return "Profile: \(name)"
        case .refreshNewSessionOptions:
            return "Check login readiness again"
        case .openProfileLogin(let name, _):
            return "Open login in Terminal for \(name)"
        case .copyProfileLoginCommand:
            return "Copy login command"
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
        case .focusGoalObjective:
            return "Goal Objective Field"
        case .focusGoalCheckCommand:
            return "Verification Check Field"
        case .selectGoalTurnBudget(let idx):
            let budgets = state.goalLauncherSheet.turnBudgets
            if idx >= 0 && idx < budgets.count { return "Turn Budget: \(budgets[idx]) turns" }
            return "Select Turn Budget"
        case .selectGoalVerifyBackend(let idx):
            let choices = state.goalLauncherSheet.verifyChoices
            if idx >= 0 && idx < choices.count { return "Blind Reviewer: \(choices[idx].displayLabel)" }
            return "Select Blind Reviewer"
        case .submitGoalLauncher:
            return "Start Goal"
        case .openNewSessionFromGoalLauncher:
            return "New Session"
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
        case .openGoalLauncher: return "Start Goal"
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
        case .toggleDesktopPilotMode: return "Desktop Pilot"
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
        case .checkForUpdates: return "Check for Updates"
        case .toggleDesktopInk: return state.desktopInkDrawingActive ? "Cancel Liquid Ink" : "Draw Liquid Ink"
        case .grantFrontmostExternalApp: return "Grant Frontmost App to Ari"
        case .openDesktopPermissionsCoach: return "Desktop Permissions"
        case .triggerDesktopEmergencyStop: return "Stop Desktop Control"
        case .openFlowWork: return "Flow · Work"
        case .openFlowRoutines: return "Tasks · Routines"
        case .newRoutine: return "New Routine"
        case .openWorkItem(let wid):
            let title = state.effectiveFlowSnapshot.flatMap { state.findWorkItem(id: wid, in: $0)?.title } ?? wid
            return "Open Work: \(title)"
        case .peekWorkItemProof: return "Peek Proof"
        case .startWorkItemGoalInWorktree: return "Start Goal in Worktree"
        case .toggleWorkItemDone(_, let markDone, _): return markDone ? "Mark Done" : "Reopen"
        case .toggleWorkItemSnooze(_, let snooze, _): return snooze ? "Snooze" : "Unsnooze"
        case .archiveWorkItemFromPalette: return "Archive Work Item"
        }
    }

    private func describeSettingsAction(_ act: SettingsSurfaceAction, state: WorkspaceState) -> String {
        switch act {
        case .selectSettingsCategory(let cat): return "Settings Category: \(cat.label)"
        case .focusSettingsSearch: return "Search Settings"
        case .clearSettingsSearch: return "Clear Settings Search"
        case .setLightMode(let light): return light ? "Light Theme" : "Dark Theme"
        case .setPaletteContrast(let c): return "Contrast: \(c.label)"
        case .selectCompanionPreset(let preset): return "Companion Preset: \(preset.label)"
        case .setCompanionEyeColor(let color): return "Companion Eyes: \(color.label)"
        case .setCompanionVesselFinish(let finish): return "Companion Vessel Finish: \(finish.label)"
        case .setCompanionExpressivity(let expr): return "Companion Expressivity: \(expr.label)"
        case .setCompanionIdleStyle(let style): return "Companion Idle Style: \(style.label)"
        case .setPresentationMode(let mode): return "Presentation Mode: \(mode.label)"
        case .toggleSpaceSummon: return "Toggle OS Space Summon"
        case .toggleAmbientAutoTuck: return "Auto-tuck Floating Orb"
        case .setAmbientOrbMode(let mode): return "Floating Desktop Orb: \(mode.label)"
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
        case .openDesktopPermissions: return "Desktop Permissions…"
        case .setAllowDesktopMode(let enabled): return enabled ? "Enable Desktop Mode" : "Disable Desktop Mode"
        case .setMLXPointerEnabled(let enabled): return enabled ? "Enable Local MLX Pointer" : "Disable Local MLX Pointer"
        case .toggleSlot(let kind): return "Toggle \(kind.label)"
        case .toggleFullscreen: return "Toggle Fullscreen"
        case .toggleVoice: return "Toggle Voice"
        case .toggleHud: return "Toggle 120Hz HUD"
        case .loadStressTest: return "Load Stress Test (200t)"
        case .shutdownOSR: return "Sleep Chromium OSR"
        case .closeSettingsSlot: return "Close Settings"
        case .checkForUpdates: return "Check for Updates"
        case .downloadAvailableUpdate: return "Download Update"
        case .installReadyUpdate: return "Restart to Update"
        case .openUpdateReleaseNotes: return "Release Notes"
        case .toggleAutoCheckUpdates: return "Check for Updates Automatically"
        case .toggleParkPreferences: return state.preferencesParked ? "Unpark Preferences" : "Park Preferences"
        case .selectSettingsNewProfileBackend(let b): return "Profile backend: \(b)"
        case .focusSettingsNewProfileName: return "New profile name"
        case .submitSettingsNewProfile: return "Create profile"
        case .openSettingsProfileLogin(let name, _): return "Open login in Terminal for \(name)"
        case .refreshProfilesAndQuota: return "Refresh quota usage"
        }
    }
}

// MARK: - Semantic Container Element (`AXSheet` / `AXPopover` / `AXGroup` / `AXScrollArea` / `AXList`)

final class SemanticContainerAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private(set) var descriptor: AXContainerDescriptor
    let boundScope: ActiveNavigationScope
    let boundModalEpoch: UInt64
    private var childElements: [Any] = []
    private(set) var isValid: Bool = true

    var descriptorId: String { descriptor.id }
    var descriptorRole: AXContainerRole { descriptor.role }
    var region: FocusRegion { descriptor.region }

    init(
        bridge: WorkspaceAccessibilityBridge,
        descriptor: AXContainerDescriptor,
        boundScope: ActiveNavigationScope,
        boundModalEpoch: UInt64
    ) {
        self.bridge = bridge
        self.descriptor = descriptor
        self.boundScope = boundScope
        self.boundModalEpoch = boundModalEpoch
        super.init()
        applyDescriptor(descriptor)
    }

    private func applyDescriptor(_ desc: AXContainerDescriptor) {
        self.descriptor = desc
        setAccessibilityIdentifier(desc.id)
        setAccessibilityLabel(desc.label)
        switch desc.role {
        case .sheet: setAccessibilityRole(.sheet)
        case .popover: setAccessibilityRole(.popover)
        case .group: setAccessibilityRole(.group)
        case .scrollArea: setAccessibilityRole(.scrollArea)
        case .list: setAccessibilityRole(.list)
        case .menu: setAccessibilityRole(.menu)
        case .table: setAccessibilityRole(.table)
        case .row: setAccessibilityRole(.row)
        case .cell: setAccessibilityRole(.cell)
        }
    }

    func update(descriptor: AXContainerDescriptor, children: [Any]) {
        applyDescriptor(descriptor)
        self.childElements = children
        self.isValid = true
    }

    func invalidate() {
        self.isValid = false
        self.childElements = []
    }

    override func accessibilityParent() -> Any? {
        bridge?.hostView
    }

    override func accessibilityLabel() -> String? {
        isValid ? descriptor.label : ""
    }

    override func accessibilityFrame() -> NSRect {
        guard isValid, let bridge else { return .zero }
        return bridge.screenRect(forViewRectPt: descriptor.rectPt)
    }

    override func accessibilityChildren() -> [Any]? {
        isValid ? childElements : []
    }
}

// MARK: - Unified Text Input Element (`AXTextArea` / `AXTextField` / `AXSearchField` / `AXSecureTextField`)

final class TextInputAccessibilityElement: NSAccessibilityElement {
    enum Target: Equatable {
        case composer
        case secondary(SecondaryTextFieldID)
    }

    private weak var bridge: WorkspaceAccessibilityBridge?
    private weak var parentElement: AnyObject?
    let target: Target
    let boundScope: ActiveNavigationScope
    let boundSessionId: String?
    let boundReviewKey: String?
    let boundModalEpoch: UInt64
    private(set) var field: RenderedSecondaryTextField?
    private(set) var isValid: Bool = true

    var secondaryFieldId: SecondaryTextFieldID? {
        if case .secondary(let fid) = target { return fid }
        return nil
    }

    var isSecure: Bool {
        if case .secondary(let fid) = target {
            return fid == .pairHostCode || field?.kind == .secure
        }
        return false
    }

    var isMultiline: Bool {
        switch target {
        case .composer: return true
        case .secondary(let fid):
            return field?.isMultiline ?? (fid == .documentReviewNote || fid == .newSessionPrompt)
        }
    }

    init(
        bridge: WorkspaceAccessibilityBridge,
        target: Target,
        boundScope: ActiveNavigationScope,
        boundSessionId: String?,
        boundReviewKey: String?,
        boundModalEpoch: UInt64
    ) {
        self.bridge = bridge
        self.target = target
        self.boundScope = boundScope
        self.boundSessionId = boundSessionId
        self.boundReviewKey = boundReviewKey
        self.boundModalEpoch = boundModalEpoch
        super.init()
        switch target {
        case .composer:
            setAccessibilityRole(.textArea)
            setAccessibilityIdentifier("superspace-composer")
            setAccessibilityLabel("Message composer")
            setAccessibilityPlaceholderValue("Ask anything…")
        case .secondary(let fid):
            let multi = (fid == .documentReviewNote || fid == .newSessionPrompt)
            setAccessibilityRole(multi ? .textArea : .textField)
            setAccessibilityIdentifier("superspace-field-\(fid.rawValue)")
        }
    }

    func setParentElement(_ parent: AnyObject?) {
        self.parentElement = parent
    }

    func update(field: RenderedSecondaryTextField, parent: AnyObject?) {
        self.field = field
        self.parentElement = parent
        self.isValid = true
        setAccessibilityRole(field.isMultiline ? .textArea : .textField)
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

    private struct LiveContext {
        let bridge: WorkspaceAccessibilityBridge
        let host: MetalWorkspaceView
        let field: RenderedSecondaryTextField?
        let editor: TextEditorState
    }

    private func liveContext() -> LiveContext? {
        guard isValid, let bridge, let host = bridge.hostView else { return nil }
        guard bridge.currentModalScope(for: host) == boundScope,
              host.state.activeSessionId == boundSessionId,
              host.state.modalInstanceEpoch == boundModalEpoch else {
            if host.state.activeSessionId != boundSessionId || host.state.modalInstanceEpoch != boundModalEpoch {
                invalidate()
            }
            return nil
        }

        switch target {
        case .composer:
            guard !host.state.voiceModeActive else { return nil }
            return LiveContext(bridge: bridge, host: host, field: nil, editor: host.state.composerEditor)
        case .secondary(let fid):
            if fid == .documentReviewNote && host.state.documentReviewFeedbackOpenForKey != boundReviewKey {
                invalidate()
                return nil
            }
            guard let liveField = host.renderer.lastScene?.secondaryTextField(fid) else {
                invalidate()
                return nil
            }
            self.field = liveField
            return LiveContext(bridge: bridge, host: host, field: liveField, editor: host.secondaryEditorSnapshot(for: fid))
        }
    }

    private func resolvedLayout(in ctx: LiveContext) -> TextEditorLayout? {
        switch target {
        case .composer:
            return ctx.host.resolvedComposerLayout()
        case .secondary:
            guard let liveField = ctx.field, liveField.isMultiline else { return nil }
            return ctx.host.resolvedSecondaryLayout(for: liveField, text: ctx.editor.text)
        }
    }

    // SECURITY INVARIANT: Block writable/readable selection/text selectors on secure `pairHostCode`
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if isSecure {
            if selector == #selector(NSAccessibilityElement.setAccessibilitySelectedText(_:))
                || selector == #selector(NSAccessibilityElement.setAccessibilitySelectedTextRange(_:))
                || selector == #selector(NSAccessibilityElement.accessibilityString(for:)) {
                return false
            }
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityParent() -> Any? {
        parentElement ?? bridge?.hostView
    }

    override func isAccessibilityEnabled() -> Bool {
        guard let ctx = liveContext() else { return false }
        switch target {
        case .composer:
            return true
        case .secondary(let fid):
            if fid == .pairHostURL || fid == .pairHostCode {
                return !ctx.host.state.pairHostSheet.isSubmitting
            }
            if fid == .newSessionPrompt || fid == .newSessionFolderSearch {
                return !ctx.host.state.newSessionSheet.isSubmitting
            }
            return true
        }
    }

    override func accessibilityTitle() -> String? {
        switch target {
        case .composer: return "Message composer"
        case .secondary: return liveContext()?.field?.title ?? field?.title
        }
    }

    override func accessibilityLabel() -> String? {
        switch target {
        case .composer: return "Message composer"
        case .secondary: return liveContext()?.field?.title ?? field?.title
        }
    }

    override func accessibilityPlaceholderValue() -> String? {
        switch target {
        case .composer: return "Ask anything…"
        case .secondary: return liveContext()?.field?.placeholder ?? field?.placeholder
        }
    }

    override func accessibilityFrame() -> NSRect {
        guard let ctx = liveContext() else { return .zero }
        switch target {
        case .composer:
            guard let scene = ctx.host.renderer.lastScene else { return .zero }
            return ctx.bridge.screenRect(forViewRectPt: scene.composerRectPt)
        case .secondary:
            guard let f = ctx.field else { return .zero }
            return ctx.bridge.screenRect(forViewRectPt: f.frameRectPt)
        }
    }

    override func isAccessibilityFocused() -> Bool {
        guard let ctx = liveContext() else { return false }
        switch target {
        case .composer: return ctx.host.state.composerFocused && ctx.host.activeFocusedSecondaryFieldID() == nil
        case .secondary(let fid): return ctx.host.activeFocusedSecondaryFieldID() == fid
        }
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        guard let ctx = liveContext() else { return }
        let host = ctx.host
        switch target {
        case .composer:
            if focused {
                host.controller.setFocus(.composer)
                host.window?.makeFirstResponder(host)
                host.state.markDirty()
            } else if host.state.composerFocused {
                host.controller.setFocus(.none)
                host.state.markDirty()
            }
        case .secondary(let fid):
            if focused {
                guard isAccessibilityEnabled() else { return }
                host.controller.focusSecondaryTextField(fid, fromKeyboard: false)
                host.window?.makeFirstResponder(host)
                host.state.markDirty()
            } else if host.activeFocusedSecondaryFieldID() == fid {
                switch fid {
                case .settingsSearch: host.state.settingsSearchFocused = false
                case .settingsNewProfileName: host.state.settingsNewProfileFocused = false
                case .appWindowFilter: host.state.appWindowFilterFocused = false
                case .workQuickCapture: host.state.workQuickCaptureFocused = false
                case .routinePrompt, .routineSchedule, .routineCheckCommand: host.state.routineComposer.focusedField = nil
                case .documentReviewNote:
                    if host.state.focusTarget == .documentReviewNote {
                        host.controller.setFocus(.none)
                    }
                default: break
                }
                host.state.markDirty()
            }
        }
    }

    override func accessibilityValue() -> Any? {
        if isSecure { return "" }
        guard let ctx = liveContext() else { return "" }
        return ctx.editor.text
    }

    override func setAccessibilityValue(_ value: Any?) {
        guard let ctx = liveContext(), let text = value as? String else { return }
        let host = ctx.host
        let bridge = ctx.bridge
        switch target {
        case .composer:
            host.discardIMEIfNeeded()
            host.state.composerEditor.setText(text, selectEnd: true, recordUndo: true)
            host.state.markDirty()
            bridge.postComposerValueChanged()
            bridge.postComposerSelectionChanged()
        case .secondary(let fid):
            host.discardIMEIfNeeded()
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
            if fid == .pairHostURL {
                guard !host.state.pairHostSheet.isSubmitting else { return }
                // SECURITY INVARIANT: Route Host URL AX writes through credential extractor
                host.state.pairHostSheet.applyHostURLValue(text)
                host.state.markDirty()
                bridge.postSecondaryFieldValueChanged(fid)
                bridge.postSecondaryFieldSelectionChanged(fid)
                return
            }
            if (fid == .newSessionPrompt || fid == .newSessionFolderSearch) && host.state.newSessionSheet.isSubmitting {
                return
            }
            let maxLen = host.secondaryMaxLength(for: fid)
            let multi = host.isSecondaryFieldMultiline(fid)
            host.mutateSecondaryEditor(for: fid) { editor in
                if multi {
                    editor.setText(text, selectEnd: true, recordUndo: true)
                } else {
                    var clean = TextEditorState.sanitizeSingleLine(text, stripNewlines: false)
                    if let maxLen, clean.count > maxLen {
                        clean = String(clean.prefix(maxLen))
                    }
                    editor.setText(clean, selectEnd: true, recordUndo: true)
                }
            }
            bridge.postSecondaryFieldValueChanged(fid)
            bridge.postSecondaryFieldSelectionChanged(fid)
        }
    }

    override func accessibilitySelectedText() -> String? {
        if isSecure { return "" }
        guard let ctx = liveContext() else { return "" }
        return ctx.editor.selectedText
    }

    override func setAccessibilitySelectedText(_ selectedText: String?) {
        guard !isSecure, let ctx = liveContext(), let replacement = selectedText else { return }
        let host = ctx.host
        let bridge = ctx.bridge
        host.discardIMEIfNeeded()
        switch target {
        case .composer:
            host.state.composerEditor.insertText(replacement, replacementRangeUTF16: nil)
            host.state.markDirty()
            bridge.postComposerValueChanged()
            bridge.postComposerSelectionChanged()
        case .secondary(let fid):
            if fid == .pairHostURL {
                guard !host.state.pairHostSheet.isSubmitting else { return }
                host.state.pairHostSheet.insertHostURLText(replacement, replacementRangeUTF16: nil)
                host.state.markDirty()
                bridge.postSecondaryFieldValueChanged(fid)
                bridge.postSecondaryFieldSelectionChanged(fid)
                return
            }
            if (fid == .newSessionPrompt || fid == .newSessionFolderSearch) && host.state.newSessionSheet.isSubmitting {
                return
            }
            let maxLen = host.secondaryMaxLength(for: fid)
            let multi = host.isSecondaryFieldMultiline(fid)
            host.mutateSecondaryEditor(for: fid) { editor in
                if multi {
                    editor.insertText(replacement, replacementRangeUTF16: nil)
                } else {
                    editor.insertSingleLineText(replacement, replacementRangeUTF16: nil, maxLength: maxLen, stripNewlines: false)
                }
            }
            bridge.postSecondaryFieldValueChanged(fid)
            bridge.postSecondaryFieldSelectionChanged(fid)
        }
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        if isSecure { return NSRange(location: 0, length: 0) }
        guard let ctx = liveContext() else { return NSRange(location: 0, length: 0) }
        return ctx.editor.selectedNSRange
    }

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        guard !isSecure, let ctx = liveContext() else { return }
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: ctx.editor.utf16Length) else { return }
        switch target {
        case .composer:
            ctx.host.state.composerEditor.setSelection(utf16Range: clamped, anchor: clamped.lowerBound)
            ctx.host.state.markDirty()
            ctx.bridge.postComposerSelectionChanged()
        case .secondary(let fid):
            ctx.host.mutateSecondaryEditor(for: fid) { $0.setSelection(utf16Range: clamped, anchor: clamped.lowerBound) }
            ctx.bridge.postSecondaryFieldSelectionChanged(fid)
        }
    }

    override func accessibilityNumberOfCharacters() -> Int {
        if isSecure { return 0 }
        guard let ctx = liveContext() else { return 0 }
        return ctx.editor.utf16Length
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        if isSecure { return NSRange(location: 0, length: 0) }
        guard let ctx = liveContext() else { return NSRange(location: 0, length: 0) }
        let totalLen = ctx.editor.utf16Length
        guard totalLen > 0 else { return NSRange(location: 0, length: 0) }

        if let layout = resolvedLayout(in: ctx) {
            let textRect: CGRect
            let clipRect: CGRect
            let scrollY: Float
            switch target {
            case .composer:
                guard let scene = ctx.host.renderer.lastScene else { return NSRange(location: 0, length: totalLen) }
                textRect = scene.composerRectPt
                clipRect = scene.composerRectPt
                scrollY = ctx.editor.scrollY
            case .secondary:
                guard let f = ctx.field else { return NSRange(location: 0, length: 0) }
                textRect = f.textRectPt
                clipRect = f.frameRectPt
                scrollY = f.scrollY
            }
            let visibleClip = textRect.intersection(clipRect)
            guard !visibleClip.isNull && visibleClip.height >= 1 else {
                return NSRange(location: 0, length: 0)
            }
            let minVisY = Float(visibleClip.minY - textRect.minY)
            let maxVisY = Float(visibleClip.maxY - textRect.minY)
            var firstUTF16: Int?
            var lastUTF16: Int?
            for line in layout.lines {
                let lineTop = line.yPt - scrollY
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
        } else if let f = ctx.field {
            let scrollX = ctx.editor.singleLineClampedScrollX(
                viewportWidthPt: Float(f.textRectPt.width),
                role: f.role,
                fontSizePt: f.fontSizePt,
                atlas: ctx.host.renderer.atlas
            )
            let startX = CGFloat(max(0, scrollX))
            let endX = startX + max(1, f.textRectPt.width)
            let rawLo = ctx.host.renderer.atlas.characterIndex(in: ctx.editor.text, atXPt: startX, role: f.role, sizePt: f.fontSizePt)
            let rawHi = ctx.host.renderer.atlas.characterIndex(in: ctx.editor.text, atXPt: endX, role: f.role, sizePt: f.fontSizePt)
            let lo = ctx.editor.snappedUTF16(max(0, min(totalLen, rawLo)))
            let hi = ctx.editor.snappedUTF16(max(lo, min(totalLen, rawHi)))
            return NSRange(location: lo, length: hi - lo)
        }
        return NSRange(location: 0, length: totalLen)
    }

    override func accessibilityInsertionPointLineNumber() -> Int {
        if isSecure { return 0 }
        guard let ctx = liveContext() else { return 0 }
        guard let layout = resolvedLayout(in: ctx) else { return 0 }
        let idx = layout.accessibilityLineIndex(forUTF16: ctx.editor.caretUTF16, totalUTF16Length: ctx.editor.utf16Length)
        return idx == NSNotFound ? 0 : idx
    }

    override func accessibilityLine(for index: Int) -> Int {
        if isSecure { return NSNotFound }
        guard let ctx = liveContext() else { return NSNotFound }
        if let layout = resolvedLayout(in: ctx) {
            return layout.accessibilityLineIndex(forUTF16: index, totalUTF16Length: ctx.editor.utf16Length)
        }
        return (index >= 0 && index <= ctx.editor.utf16Length) ? 0 : NSNotFound
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        if isSecure { return NSRange(location: NSNotFound, length: 0) }
        guard let ctx = liveContext() else { return NSRange(location: NSNotFound, length: 0) }
        if let layout = resolvedLayout(in: ctx) {
            return layout.utf16Range(forLine: line)
        }
        return line == 0 ? NSRange(location: 0, length: ctx.editor.utf16Length) : NSRange(location: NSNotFound, length: 0)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        if isSecure { return nil }
        guard let ctx = liveContext() else { return nil }
        return ctx.editor.substring(forUTF16Range: range)
    }

    override func accessibilityRange(for point: NSPoint) -> NSRange {
        if isSecure { return NSRange(location: NSNotFound, length: 0) }
        guard point.x.isFinite && point.y.isFinite else {
            return NSRange(location: NSNotFound, length: 0)
        }
        guard let ctx = liveContext(), let win = ctx.host.window else {
            return NSRange(location: NSNotFound, length: 0)
        }
        let inWindow = win.convertPoint(fromScreen: point)
        let inView = ctx.host.convert(inWindow, from: nil)

        if let layout = resolvedLayout(in: ctx) {
            let textRect: CGRect
            let scrollY: Float
            switch target {
            case .composer:
                guard let scene = ctx.host.renderer.lastScene else { return NSRange(location: NSNotFound, length: 0) }
                textRect = scene.composerRectPt
                scrollY = ctx.editor.scrollY
            case .secondary:
                guard let f = ctx.field else { return NSRange(location: NSNotFound, length: 0) }
                textRect = f.textRectPt
                scrollY = f.scrollY
            }
            let off = layout.utf16Offset(at: inView, in: textRect, scrollY: scrollY, atlas: ctx.host.renderer.atlas)
            return NSRange(location: off, length: 0)
        } else if let f = ctx.field {
            let localX = (inView.x - f.textRectPt.minX) + CGFloat(f.scrollX)
            let rawOff = ctx.host.renderer.atlas.characterIndex(in: ctx.editor.text, atXPt: localX, role: f.role, sizePt: f.fontSizePt)
            let off = ctx.editor.snappedUTF16(rawOff)
            return NSRange(location: off, length: 0)
        }
        return NSRange(location: NSNotFound, length: 0)
    }

    override func accessibilityFrame(for range: NSRange) -> NSRect {
        guard let ctx = liveContext() else { return .zero }
        if isSecure {
            // SECURITY INVARIANT: Return the full secure field frame (NEVER caretRectPt) so AXBoundsForRange
            // cannot leak the number of typed pairing digits via caret X offset!
            guard let f = ctx.field else { return .zero }
            return ctx.bridge.screenRect(forViewRectPt: f.frameRectPt)
        }
        guard let clamped = WorkspaceAccessibilityBridge.clampedRange(range, utf16Length: ctx.editor.utf16Length) else {
            return .zero
        }

        if let layout = resolvedLayout(in: ctx) {
            let textRect: CGRect
            let visibleClip: CGRect
            let scrollY: Float
            switch target {
            case .composer:
                guard let scene = ctx.host.renderer.lastScene, !scene.composerRectPt.isEmpty else { return .zero }
                textRect = scene.composerRectPt
                visibleClip = scene.composerRectPt
                scrollY = ctx.editor.scrollY
            case .secondary:
                guard let f = ctx.field else { return .zero }
                textRect = f.textRectPt
                visibleClip = f.frameRectPt
                scrollY = f.scrollY
            }
            if clamped.lowerBound < clamped.upperBound {
                let rects = layout.selectionRectsPt(
                    for: clamped,
                    in: textRect,
                    scrollY: scrollY,
                    atlas: ctx.host.renderer.atlas
                )
                let clippedUnion = rects.reduce(CGRect.null) { acc, r in
                    let clipped = r.intersection(visibleClip)
                    return clipped.isNull ? acc : acc.union(clipped)
                }
                if !clippedUnion.isNull && !clippedUnion.isEmpty {
                    return ctx.bridge.screenRect(forViewRectPt: clippedUnion)
                }
                return .zero
            }
            let useTrailing = (clamped.lowerBound == ctx.editor.caretUTF16) ? ctx.editor.caretTrailingEdgeAffinity : false
            let caret = layout.caretRectPt(
                forUTF16: clamped.lowerBound,
                in: textRect,
                scrollY: scrollY,
                atlas: ctx.host.renderer.atlas,
                preferPreviousLineAtBoundary: useTrailing
            )
            let clippedCaret = caret.intersection(visibleClip)
            guard !clippedCaret.isNull && clippedCaret.height >= 1 else { return .zero }
            return ctx.bridge.screenRect(forViewRectPt: clippedCaret)
        } else if let f = ctx.field {
            let nsRange = NSRange(location: clamped.lowerBound, length: clamped.upperBound - clamped.lowerBound)
            let scrollX = ctx.editor.singleLineClampedScrollX(
                viewportWidthPt: Float(f.textRectPt.width),
                role: f.role,
                fontSizePt: f.fontSizePt,
                atlas: ctx.host.renderer.atlas
            )
            let res = TextEditorState.singleLineFirstRectPt(
                text: ctx.editor.text,
                forUTF16Range: nsRange,
                in: f.textRectPt,
                scrollX: scrollX,
                role: f.role,
                fontSizePt: f.fontSizePt,
                atlas: ctx.host.renderer.atlas
            )
            return ctx.bridge.screenRect(forViewRectPt: res.rectPt)
        }
        return .zero
    }

    override func accessibilityPerformConfirm() -> Bool {
        guard let ctx = liveContext(), isAccessibilityEnabled() else { return false }
        let host = ctx.host
        switch target {
        case .composer:
            host.submitComposer()
            return true
        case .secondary(let fid):
            switch fid {
            case .commandPaletteQuery, .commandPaletteSubAction:
                if let item = host.renderer.commandPalette.selectedItem() {
                    host.controller.executePaletteCommand(item.action)
                    return true
                }
                return false
            case .findInThread:
                host.controller.nextFindMatch()
                return true
            case .newSessionFolderSearch:
                host.state.newSessionSheet.commitHighlightedFolder()
                host.state.markDirty()
                return true
            case .newSessionPrompt:
                host.handleModalSheetAction(.submitNewSession)
                return true
            case .pairHostURL, .pairHostCode:
                host.handleModalSheetAction(.submitPairCode)
                return true
            case .goalObjective, .goalCheckCommand:
                host.handleModalSheetAction(.submitGoalLauncher)
                return true
            case .documentReviewNote:
                guard host.state.documentReviewSubmittingKey == nil else { return false }
                if let revTarget = host.activeDocumentReviewNoteTarget() {
                    host.controller.handle(action: .submitDocumentReview(
                        artifactId: revTarget.artifactId,
                        action: "changes_requested",
                        expectedRevision: revTarget.revision
                    ))
                    return true
                }
                return false
            case .settingsSearch:
                host.state.settingsSearchFocused = false
                host.state.markDirty()
                return true
            case .settingsNewProfileName:
                host.controller.handle(action: .settingsSurfaceAction(.submitSettingsNewProfile))
                return true
            case .appWindowFilter:
                host.state.appWindowFilterFocused = false
                host.state.markDirty()
                return true
            case .workQuickCapture:
                host.controller.handle(action: .workSurfaceAction(.submitQuickCapture))
                return true
            case .routinePrompt, .routineSchedule, .routineCheckCommand:
                host.controller.handle(action: .routineSurfaceAction(.submitComposer))
                return true
            }
        }
    }
}

// MARK: - Approval Card `AXGroup`

final class ApprovalCardAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private weak var parentElement: AnyObject?
    private var rectPt: CGRect = .zero
    private var buttonChildren: [HitRegionAccessibilityElement] = []
    private var summaryLabel: String = ""
    private var boundSessionId: String? = nil
    private var boundRequestId: String? = nil
    private var boundRevision: String? = nil
    private var boundEnded: Bool = false
    private var boundModalEpoch: UInt64 = 0
    private var boundScope: ActiveNavigationScope = .main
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
        guard bridge.currentModalScope(for: host) == boundScope,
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
        buttonChildren: [HitRegionAccessibilityElement],
        scope: ActiveNavigationScope,
        parent: AnyObject?
    ) {
        self.isValid = true
        self.rectPt = rectPt
        self.buttonChildren = buttonChildren
        self.parentElement = parent
        self.boundSessionId = state.activeSessionId
        self.boundRequestId = request.requestId
        self.boundRevision = request.revision
        self.boundEnded = request.ended
        self.boundModalEpoch = state.modalInstanceEpoch
        self.boundScope = scope

        var parts: [String] = []
        let header = ApprovalCardView.formattedHeaderTitle(for: request)
        if !header.isEmpty { parts.append(header) }
        if request.ended { parts.append("Ended — can only dismiss") }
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
            parts.append("Plan: \(MarkdownParser.cleanInlineMarkdown(plan))")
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

    override func accessibilityParent() -> Any? {
        parentElement ?? bridge?.hostView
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

// MARK: - Interactive Control Element (`AXButton`, `AXCheckBox`/`AXSwitch`, `AXRadioButton`, `AXDisclosureTriangle`, `AXTabButton`, `AXLink`)

final class HitRegionAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private weak var parentElement: AnyObject?
    private(set) var rectPt: CGRect = .zero
    private var title: String = ""
    private(set) var action: HitAction?
    private(set) var semantics: ControlSemantics = .button
    private(set) var region: FocusRegion = .chatBody
    private(set) var isEnabled: Bool = true
    private(set) var sessionId: String?
    private(set) var modalScope: ActiveNavigationScope = .main
    private(set) var modalEpoch: UInt64 = 0
    private(set) var approvalSnapshot: WorkspaceAccessibilityBridge.ApprovalSnapshot?
    private(set) var controlKey: String?
    private(set) var zOrder: Int = 0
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
        semantics: ControlSemantics,
        region: FocusRegion,
        isEnabled: Bool,
        sessionId: String?,
        modalScope: ActiveNavigationScope,
        modalEpoch: UInt64,
        approvalSnapshot: WorkspaceAccessibilityBridge.ApprovalSnapshot?,
        controlKey: String? = nil,
        zOrder: Int = 0,
        parent: AnyObject?
    ) {
        self.title = title
        self.rectPt = rectPt
        self.action = action
        self.semantics = semantics
        self.region = region
        self.isEnabled = isEnabled
        self.sessionId = sessionId
        self.modalScope = modalScope
        self.modalEpoch = modalEpoch
        self.approvalSnapshot = approvalSnapshot
        self.controlKey = controlKey
        self.zOrder = zOrder
        self.parentElement = parent
        self.isValid = true

        switch semantics {
        case .button:
            setAccessibilityRole(.button)
            setAccessibilitySubrole(nil)
        case .switchToggle:
            setAccessibilityRole(.checkBox)
            setAccessibilitySubrole(.switch)
        case .radioOption:
            setAccessibilityRole(.radioButton)
            setAccessibilitySubrole(nil)
        case .disclosure(let expanded):
            setAccessibilityRole(.disclosureTriangle)
            setAccessibilitySubrole(nil)
            setAccessibilityDisclosed(expanded)
        case .tab:
            setAccessibilityRole(.radioButton)
            setAccessibilitySubrole(NSAccessibility.Subrole(rawValue: "AXTabButton"))
        case .link:
            setAccessibilityRole(.link)
            setAccessibilitySubrole(nil)
        case .slider:
            setAccessibilityRole(.slider)
            setAccessibilitySubrole(nil)
        case .popUpButton:
            setAccessibilityRole(.popUpButton)
            setAccessibilitySubrole(nil)
        case .menuItem(let checked):
            setAccessibilityRole(.menuItem)
            setAccessibilitySubrole(nil)
            setAccessibilitySelected(checked)
        case .progressIndicator:
            setAccessibilityRole(.progressIndicator)
            setAccessibilitySubrole(nil)
        case .image:
            setAccessibilityRole(.image)
            setAccessibilitySubrole(nil)
        }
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

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(NSAccessibilityElement.isAccessibilityDisclosed) {
            if case .disclosure = semantics { return true }
            return false
        }
        if selector == #selector(NSAccessibilityElement.accessibilityMinValue)
            || selector == #selector(NSAccessibilityElement.accessibilityMaxValue) {
            switch semantics {
            case .slider, .progressIndicator:
                return true
            default:
                return false
            }
        }
        if selector == #selector(NSAccessibilityElement.accessibilityValue) {
            switch semantics {
            case .switchToggle, .radioOption, .disclosure, .tab, .slider, .popUpButton, .progressIndicator:
                return true
            case .button, .link, .menuItem, .image:
                return false
            }
        }
        if selector == #selector(NSAccessibilityElement.isAccessibilitySelected) {
            if case .menuItem = semantics { return true }
            return false
        }
        if selector == #selector(NSAccessibilityElement.accessibilityPerformPress) {
            switch semantics {
            case .image, .progressIndicator:
                return false
            default:
                return true
            }
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func isAccessibilitySelected() -> Bool {
        guard bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false else { return false }
        if case .menuItem(let checked) = semantics { return checked }
        return false
    }

    override func accessibilityValue() -> Any? {
        guard bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false else { return nil }
        switch semantics {
        case .switchToggle(let isOn): return NSNumber(value: isOn ? 1 : 0)
        case .radioOption(let selected, _): return NSNumber(value: selected ? 1 : 0)
        case .disclosure(let expanded): return NSNumber(value: expanded ? 1 : 0)
        case .tab(let selected, _): return NSNumber(value: selected ? 1 : 0)
        case .slider(let value, _, _): return NSNumber(value: value)
        case .popUpButton(let selectedValue): return selectedValue
        case .progressIndicator(let value, _, _): return NSNumber(value: value)
        case .button, .link, .menuItem, .image: return nil
        }
    }

    override func accessibilityMinValue() -> Any? {
        guard bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false else { return nil }
        switch semantics {
        case .slider(_, let minVal, _), .progressIndicator(_, let minVal, _):
            return NSNumber(value: minVal)
        default:
            return nil
        }
    }

    override func accessibilityMaxValue() -> Any? {
        guard bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false else { return nil }
        switch semantics {
        case .slider(_, _, let maxVal), .progressIndicator(_, _, let maxVal):
            return NSNumber(value: maxVal)
        default:
            return nil
        }
    }

    override func isAccessibilityDisclosed() -> Bool {
        guard bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false else { return false }
        if case .disclosure(let expanded) = semantics { return expanded }
        return false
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
            host.controller.focusKeyboardControl(controlKey, action: action, region: region)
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
        guard bridge?.validateHitRegionElement(self, requireEnabled: false) ?? false else { return .zero }
        return bridge?.screenRect(forViewRectPt: rectPt) ?? .zero
    }

    override func accessibilityPerformPress() -> Bool {
        bridge?.validateAndPerformPress(for: self) ?? false
    }
}

// MARK: - Static Text Element (`AXStaticText` for Modal Titles/Errors, Settings, Diffs, Files, Surfaces, Flow, Chat)

final class StaticTextAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private weak var parentElement: AnyObject?
    let boundScope: ActiveNavigationScope
    let boundSessionId: String?
    let boundModalEpoch: UInt64
    private var text: String = ""
    private var rectPt: CGRect = .zero
    private(set) var isHeading: Bool = false
    private(set) var isError: Bool = false
    private(set) var isValid: Bool = false

    init(
        bridge: WorkspaceAccessibilityBridge,
        identifier: String,
        boundScope: ActiveNavigationScope,
        boundSessionId: String?,
        boundModalEpoch: UInt64
    ) {
        self.bridge = bridge
        self.boundScope = boundScope
        self.boundSessionId = boundSessionId
        self.boundModalEpoch = boundModalEpoch
        super.init()
        setAccessibilityRole(.staticText)
        setAccessibilityIdentifier(identifier)
    }

    func update(text: String, rectPt: CGRect, isHeading: Bool, isError: Bool, parent: AnyObject?) {
        self.text = text
        self.rectPt = rectPt
        self.isHeading = isHeading
        self.isError = isError
        self.parentElement = parent
        self.isValid = true
        if isError {
            setAccessibilityRole(.staticText)
            setAccessibilityRoleDescription("error message")
        } else if isHeading {
            if #available(macOS 26.0, *) {
                setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
            } else {
                setAccessibilityRole(.staticText)
            }
            setAccessibilityRoleDescription("heading")
        } else {
            setAccessibilityRole(.staticText)
            setAccessibilityRoleDescription(nil)
        }
    }

    func invalidate() {
        self.isValid = false
        self.text = ""
        self.rectPt = .zero
    }

    private func isLive() -> Bool {
        guard isValid, let bridge, let host = bridge.hostView else { return false }
        guard bridge.currentModalScope(for: host) == boundScope,
              host.state.activeSessionId == boundSessionId,
              host.state.modalInstanceEpoch == boundModalEpoch else {
            invalidate()
            return false
        }
        return true
    }

    override func accessibilityParent() -> Any? {
        parentElement ?? bridge?.hostView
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

// MARK: - Read-Only Text Area Element (`AXTextArea` for Terminal PTY Visible Screen)

final class ReadOnlyTextAreaAccessibilityElement: NSAccessibilityElement {
    private weak var bridge: WorkspaceAccessibilityBridge?
    private weak var parentElement: AnyObject?
    let boundScope: ActiveNavigationScope
    let boundSessionId: String?
    let boundModalEpoch: UInt64
    private var labelText: String = "Terminal Output"
    private var text: String = ""
    private var rectPt: CGRect = .zero
    private(set) var isValid: Bool = false

    init(
        bridge: WorkspaceAccessibilityBridge,
        identifier: String,
        boundScope: ActiveNavigationScope,
        boundSessionId: String?,
        boundModalEpoch: UInt64
    ) {
        self.bridge = bridge
        self.boundScope = boundScope
        self.boundSessionId = boundSessionId
        self.boundModalEpoch = boundModalEpoch
        super.init()
        setAccessibilityRole(.textArea)
        setAccessibilityIdentifier(identifier)
    }

    func update(label: String, text: String, rectPt: CGRect, parent: AnyObject?) {
        self.labelText = label
        self.text = text
        self.rectPt = rectPt
        self.parentElement = parent
        self.isValid = true
    }

    func invalidate() {
        self.isValid = false
        self.text = ""
        self.rectPt = .zero
    }

    private func isLive() -> Bool {
        guard isValid, let bridge, let host = bridge.hostView else { return false }
        guard bridge.currentModalScope(for: host) == boundScope,
              host.state.activeSessionId == boundSessionId,
              host.state.modalInstanceEpoch == boundModalEpoch else {
            invalidate()
            return false
        }
        return true
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if selector == #selector(NSAccessibilityElement.setAccessibilityValue(_:))
            || selector == #selector(NSAccessibilityElement.setAccessibilitySelectedText(_:)) {
            return false
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    override func accessibilityParent() -> Any? {
        parentElement ?? bridge?.hostView
    }

    override func accessibilityLabel() -> String? {
        isLive() ? labelText : ""
    }

    private func resolvedText() -> String {
        if !text.isEmpty { return text }
        guard accessibilityIdentifier() == "terminal-output",
              let host = bridge?.hostView,
              let snap = host.controller.terminalProvider?.snapshot(),
              !snap.lines.isEmpty else {
            return ""
        }
        let clampedScroll = max(0, min(snap.scrollbackCount, host.state.terminalScrollLines))
        let totalLines = snap.lines.count
        let visibleRowCount = max(1, snap.rows)
        let endIdx = max(0, totalLines - clampedScroll)
        let startIdx = max(0, endIdx - visibleRowCount)
        guard endIdx > startIdx else { return "" }
        var rowStrings: [String] = []
        rowStrings.reserveCapacity(endIdx - startIdx)
        for lineIdx in startIdx..<endIdx {
            let rowCells = snap.lines[lineIdx]
            var s = ""
            s.reserveCapacity(min(rowCells.count, snap.cols))
            for col in 0..<min(rowCells.count, snap.cols) {
                s.append(rowCells[col].char)
            }
            while s.last == " " { s.removeLast() }
            rowStrings.append(s)
        }
        while rowStrings.last?.isEmpty == true { rowStrings.removeLast() }
        return rowStrings.joined(separator: "\n")
    }

    override func accessibilityValue() -> Any? {
        isLive() ? resolvedText() : ""
    }

    override func accessibilityNumberOfCharacters() -> Int {
        isLive() ? resolvedText().utf16.count : 0
    }

    override func accessibilityFrame() -> NSRect {
        guard isLive() else { return .zero }
        return bridge?.screenRect(forViewRectPt: rectPt) ?? .zero
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard isLive(),
              let host = bridge?.hostView,
              let lastBlock = host.controller.terminalProvider?.snapshot().commandBlocks.last else {
            return nil
        }
        _ = lastBlock
        let copyAction = NSAccessibilityCustomAction(name: "Copy last command output") { [weak self] in
            guard let self, self.isLive(), let host = self.bridge?.hostView else { return false }
            let ok = host.controller.copyLatestTerminalBlockOutput()
            host.state.markDirty()
            return ok
        }
        let askAction = NSAccessibilityCustomAction(name: "Ask agent about last command") { [weak self] in
            guard let self, self.isLive(), let host = self.bridge?.hostView else { return false }
            let ok = host.controller.askAgentAboutLatestTerminalBlock()
            host.state.markDirty()
            return ok
        }
        return [copyAction, askAction]
    }
}
