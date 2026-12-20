import AppKit
import SuperspaceCore

/// Extracted & expanded live AppKit `NSAccessibility` + `NSTextInputClient` + `KeyEventRouter`
/// self-verification harness (`--verify-ax`).
extension WorkspaceAccessibilityBridge {
    /// Recursively flattens all descendants under `roots` in exact tree reading order.
    private static func flattenAXTree(_ roots: [Any]) -> [NSAccessibilityElement] {
        var out: [NSAccessibilityElement] = []
        for item in roots {
            if let el = item as? NSAccessibilityElement {
                out.append(el)
                if let kids = el.accessibilityChildren() {
                    out.append(contentsOf: flattenAXTree(kids))
                }
            }
        }
        return out
    }

    /// Runs a comprehensive live AppKit `NSAccessibility` + `NSTextInputClient` + `KeyEventRouter` + Clipboard security audit
    /// across ALL 10 secondary text fields, Composer, semantic containers, true macOS roles, notifications, and security invariants.
    /// Returns failure messages (empty = pass).
    static func verifyAllSecondaryFieldsAndFocus(on host: MetalWorkspaceView) -> [String] {
        var failures: [String] = []
        func check(_ cond: Bool, _ msg: String) {
            if !cond { failures.append(msg) }
        }

        // Capture AX notifications for assertion
        var recordedNotifications: [(element: AnyObject, notification: NSAccessibility.Notification)] = []
        host.accessibilityBridge.onNotificationPosted = { element, notif, _ in
            recordedNotifications.append((element, notif))
        }
        defer { host.accessibilityBridge.onNotificationPosted = nil }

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
            host.accessibilityBridge.syncNotifications(for: scene)
            host.controller.notifySceneLayoutIfNeeded(scene, osrRunning: false, terminalActive: false)
        }

        let state = host.state
        let controller = host.controller
        state.presentationMode = .window
        state.spaceSummonSpring.snap(to: 1.0)
        state.companionSlots = []
        state.snapSpaceSlotTransitions()

        func allDescendants() -> [NSAccessibilityElement] {
            flattenAXTree(host.accessibilityChildren() ?? [])
        }

        func assertNoTextFieldButtons(context: String) {
            for child in allDescendants() {
                if let btn = child as? HitRegionAccessibilityElement,
                   let act = btn.action,
                   KeyboardFocusNavigator.isTextFieldFocusAction(act) {
                    failures.append("[\(context)] Secondary text field leaked as AXButton: \(btn.accessibilityIdentifier() ?? "<unnamed>")")
                }
            }
        }

        func verifyEditableField(
            id: SecondaryTextFieldID,
            expectedRole: NSAccessibility.Role,
            expectedSubrole: NSAccessibility.Subrole?,
            sampleText: String,
            context: String
        ) {
            renderFrame()
            assertNoTextFieldButtons(context: context)
            let flat = allDescendants()
            guard let fieldEl = flat.compactMap({ $0 as? TextInputAccessibilityElement }).first(where: { $0.secondaryFieldId == id }) else {
                failures.append("[\(context)] Missing TextInputAccessibilityElement for \(id.rawValue)")
                return
            }
            check(fieldEl.accessibilityRole() == expectedRole, "[\(context)] Expected \(expectedRole), got \(String(describing: fieldEl.accessibilityRole()))")
            check(fieldEl.accessibilitySubrole() == expectedSubrole, "[\(context)] Expected subrole \(String(describing: expectedSubrole)), got \(String(describing: fieldEl.accessibilitySubrole()))")
            check(!fieldEl.accessibilityFrame().isEmpty, "[\(context)] AXFrame must be non-empty")

            // Focus via AX & verify accessibilityFocusedUIElement returns this exact element
            fieldEl.setAccessibilityFocused(true)
            renderFrame()
            check(fieldEl.isAccessibilityFocused(), "[\(context)] isAccessibilityFocused must be true")
            check((host.accessibilityFocusedUIElement as AnyObject?) === fieldEl, "[\(context)] focusedUIElement() must return exact TextInputAccessibilityElement")

            // AXValue write + read + AXSelectedTextRange write + read + AXBoundsForRange + AXInsertionPointLineNumber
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
            check(fieldEl.accessibilityInsertionPointLineNumber() >= 0, "[\(context)] AXInsertionPointLineNumber must be >= 0")
        }

        // 0. Semantic Container Hierarchy & Visual Reading Order (Chat BEFORE Composer!)
        state.activeSessionId = "ax-order-1"
        state.entries = [
            ChatEntry(id: "e1", kind: "user", text: "Hello Superspace", toolName: nil, isError: false),
            ChatEntry(id: "e2", kind: "assistant", text: "Welcome to the semantic AX tree.", toolName: nil, isError: false)
        ]
        renderFrame()
        let mainContainers = (host.accessibilityChildren() ?? []).compactMap { $0 as? SemanticContainerAccessibilityElement }
        let chatIdx = mainContainers.firstIndex(where: { $0.region == .chatBody })
        let composerIdx = mainContainers.firstIndex(where: { $0.region == .composer })
        check(chatIdx != nil && composerIdx != nil, "[ReadingOrder] Expected both chatBody and composer semantic containers")
        if let ci = chatIdx, let compi = composerIdx {
            check(ci < compi, "[ReadingOrder] Chat Stream (idx \(ci)) MUST precede Composer (idx \(compi)) in AX reading order")
        }
        check(mainContainers.first(where: { $0.region == .chatBody })?.accessibilityRole() == .scrollArea, "[ReadingOrder] Chat Stream must expose AXScrollArea")
        let sidebarCont = mainContainers.first(where: { $0.region == .sidebar })
        check(sidebarCont == nil || sidebarCont?.accessibilityRole() == .list, "[ReadingOrder] Sidebar must expose AXList")

        // 1. Command Palette query + Stage-2 sub-action filter + AXSheet container & sheetCreated notification
        recordedNotifications.removeAll()
        controller.toggleCommandPalette()
        verifyEditableField(id: .commandPaletteQuery, expectedRole: .textField, expectedSubrole: .searchField, sampleText: "settings", context: "CommandPalette.query")
        let paletteRoot = (host.accessibilityChildren() ?? []).compactMap { $0 as? SemanticContainerAccessibilityElement }
        check(paletteRoot.first?.accessibilityRole() == .sheet, "[CommandPalette] Modal root must be AXSheet")
        check(recordedNotifications.contains(where: { $0.notification == .sheetCreated }), "[Notifications] Opening Command Palette must post AXSheetCreated")
        check(recordedNotifications.contains(where: { $0.notification == .layoutChanged }), "[Notifications] Opening Command Palette must post AXLayoutChanged")
        controller.updateCommandPaletteQuery("")
        if let firstActionableIdx = host.renderer.commandPalette.results.firstIndex(where: { host.renderer.commandPalette.supportsActionPanel(for: $0) }) {
            host.renderer.commandPalette.selectedIndex = firstActionableIdx
            if controller.enterCommandPaletteActionPanel() {
                verifyEditableField(id: .commandPaletteSubAction, expectedRole: .textField, expectedSubrole: .searchField, sampleText: "open", context: "CommandPalette.subAction")
            }
        }
        controller.setFocus(.none)

        // 2. Settings search + true AX roles (AXSwitch / AXRadioButton / AXTabButton) + AXStaticText headers + selector gating
        controller.toggleSettingsSheet()
        state.selectedSettingsCategory = .voice
        state.snapSpaceSlotTransitions()
        verifyEditableField(id: .settingsSearch, expectedRole: .textField, expectedSubrole: .searchField, sampleText: "voice", context: "Settings.search")
        state.settingsSearchQuery = ""
        renderFrame()
        let settingsFlat = allDescendants()
        let hasSettingsTab = settingsFlat.compactMap { $0 as? HitRegionAccessibilityElement }.contains {
            $0.accessibilityRole() == .radioButton && $0.accessibilitySubrole() == NSAccessibility.Subrole(rawValue: "AXTabButton")
        }
        let hasSettingsRadio = settingsFlat.compactMap { $0 as? HitRegionAccessibilityElement }.contains {
            $0.accessibilityRole() == .radioButton && $0.accessibilitySubrole() == nil
        }
        let settingsSwitch = settingsFlat.compactMap { $0 as? HitRegionAccessibilityElement }.first {
            $0.accessibilityRole() == .checkBox && $0.accessibilitySubrole() == .switch
        }
        let settingsPlainBtn = settingsFlat.compactMap { $0 as? HitRegionAccessibilityElement }.first {
            $0.accessibilityRole() == .button
        }
        let hasSettingsHeading = settingsFlat.compactMap { $0 as? StaticTextAccessibilityElement }.contains { el in
            guard el.isHeading else { return false }
            if #available(macOS 26.0, *) {
                return el.accessibilityRole() == NSAccessibility.Role(rawValue: "AXHeading")
            }
            return el.accessibilityRole() == .staticText && el.accessibilityRoleDescription() == "heading"
        }
        check(hasSettingsTab, "[Settings.Roles] Category rail must expose AXTabButton roles")
        check(hasSettingsRadio, "[Settings.Roles] Segmented/option controls must expose AXRadioButton roles")
        check(settingsSwitch != nil, "[Settings.Roles] Voice toggles must expose AXSwitch role")
        if let sw = settingsSwitch {
            check(sw.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityValue)), "[Settings.SelectorGate] AXSwitch must allow accessibilityValue")
            check(!sw.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.isAccessibilityDisclosed)), "[Settings.SelectorGate] AXSwitch must NOT allow isAccessibilityDisclosed")
        }
        if let btn = settingsPlainBtn {
            check(!btn.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.isAccessibilityDisclosed)), "[Settings.SelectorGate] Plain AXButton must NOT advertise isAccessibilityDisclosed")
            check(!btn.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityValue)), "[Settings.SelectorGate] Plain AXButton must NOT advertise accessibilityValue")
        }
        check(hasSettingsHeading, "[Settings.StaticText] Settings must expose heading AXStaticText elements")
        controller.handle(action: .closeSettings)
        state.snapSpaceSlotTransitions()

        // 3. Find-in-Thread: bidirectional parent-child consistency + modalInstanceEpoch invalidation on reopen!
        controller.toggleFindBar()
        verifyEditableField(id: .findInThread, expectedRole: .textField, expectedSubrole: .searchField, sampleText: "hello", context: "FindInThread")
        let capturedFindEl = host.accessibilityFocusedUIElement as? TextInputAccessibilityElement
        if let findEl = capturedFindEl, let parentCont = findEl.accessibilityParent() as? SemanticContainerAccessibilityElement {
            let parentKids = (parentCont.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
            check(parentKids.contains(where: { $0 === findEl }), "[FindInThread.Bidirectional] Parent container's accessibilityChildren() must contain focused Find element")
            let topRoots = (host.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityElement }
            check(topRoots.contains(where: { $0 === parentCont }), "[FindInThread.Bidirectional] Host accessibilityChildren() must contain Find element's parent container")
        } else {
            failures.append("[FindInThread.Bidirectional] Focused Find element must have a SemanticContainerAccessibilityElement parent")
        }
        controller.dismissActiveOverlay()
        renderFrame()
        // Reopen Find -> retained handle from prior open MUST be invalidated by modalInstanceEpoch bump!
        controller.toggleFindBar()
        renderFrame()
        if let staleFind = capturedFindEl {
            staleFind.setAccessibilityValue("stale-injection")
            check(host.renderer.selection.searchEditor.text != "stale-injection", "[FindInThread.ReopenEpoch] Stale Find handle from prior open must NOT mutate reopened Find bar")
        }
        controller.dismissActiveOverlay()
        renderFrame()

        // 4. App Window filter (including focusing from Composer keeps retained AX handle valid)
        controller.setFocus(.composer)
        state.companionSlots = [.appWindow]
        state.selectedAppWindowID = nil
        state.snapSpaceSlotTransitions()
        verifyEditableField(id: .appWindowFilter, expectedRole: .textField, expectedSubrole: .searchField, sampleText: "Safari", context: "AppWindow.filter")
        state.companionSlots = []
        state.snapSpaceSlotTransitions()

        // 5. Document Review feedback note (`AXTextArea`!) + disabled CTA `AXEnabled == false` + scope isolation + Cancel releasing focus
        let docArt = SpaceArtifact(
            id: "ax-doc-1",
            kind: "document",
            title: "Spec Plan",
            content: "# Plan\nReview me",
            sessionId: state.activeSessionId ?? "ax-order-1",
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
        renderFrame()
        // Empty note -> Send feedback CTA MUST exist in AX tree with AXEnabled == false!
        let emptyDocFlat = allDescendants()
        if let disabledSendBtn = emptyDocFlat.compactMap({ $0 as? HitRegionAccessibilityElement }).first(where: {
            if case .submitDocumentReview(_, let act, _) = $0.action { return act == "changes_requested" }
            return false
        }) {
            check(!disabledSendBtn.isAccessibilityEnabled(), "[DocumentReview.disabledCTA] Empty feedback Send button must report AXEnabled == false")
        } else {
            failures.append("[DocumentReview.disabledCTA] Disabled 'Send feedback' CTA must still be emitted in AX tree")
        }

        verifyEditableField(id: .documentReviewNote, expectedRole: .textArea, expectedSubrole: nil, sampleText: "Please refine section 2", context: "DocumentReview.note")
        let docReviewFlat = allDescendants()
        let leakedComposerInDocReview = docReviewFlat.compactMap { $0 as? TextInputAccessibilityElement }.contains { $0.target == .composer }
        check(!leakedComposerInDocReview, "[DocumentReview] Background Composer AXTextArea must NOT leak into AX tree while Document Review scope is active")
        let leakedSendInDocReview = docReviewFlat.compactMap { $0 as? HitRegionAccessibilityElement }.contains {
            if case .sendPrompt = $0.action { return true }
            return false
        }
        check(!leakedSendInDocReview, "[DocumentReview] Background Send button must NOT leak into AX tree while Document Review scope is active")
        if let cancelBtn = docReviewFlat.compactMap({ $0 as? HitRegionAccessibilityElement }).first(where: {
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

        // 6. New Session prompt (`AXTextArea`!) + folder search + modal error AXStaticText + disclosure triangle
        controller.openNewSessionSheet()
        state.newSessionSheet.errorMessage = "Enter a prompt to start the session"
        renderFrame()
        let nsErrFlat = allDescendants()
        check(
            nsErrFlat.compactMap({ $0 as? StaticTextAccessibilityElement }).contains(where: { $0.isError && ($0.accessibilityValue() as? String)?.contains("Enter a prompt") == true }),
            "[NewSession.ErrorStaticText] Modal error message must be exposed as AXStaticText"
        )
        if let disc = nsErrFlat.compactMap({ $0 as? HitRegionAccessibilityElement }).first(where: { $0.accessibilityRole() == .disclosureTriangle }) {
            check(disc.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.isAccessibilityDisclosed)), "[NewSession.Disclosure] AXDisclosureTriangle must allow isAccessibilityDisclosed")
        } else {
            failures.append("[NewSession.Disclosure] Browse folder toggle must expose AXDisclosureTriangle")
        }
        verifyEditableField(id: .newSessionPrompt, expectedRole: .textArea, expectedSubrole: nil, sampleText: "Implement keyboard nav", context: "NewSession.prompt")
        state.newSessionSheet.toggleFolderBrowser()
        verifyEditableField(id: .newSessionFolderSearch, expectedRole: .textField, expectedSubrole: .searchField, sampleText: "superspace", context: "NewSession.folderSearch")
        controller.setFocus(.none)

        // 7. Pair Host URL + SECURE Pair Code (AXSecureTextField + zero leakage + copy/cut/IME blocked + credential extraction + disabled submit!)
        controller.openPairHostSheet()
        state.pairHostSheet.reset(hostURL: "https://mac.tailnet.ts.net")
        state.pairHostSheet.isOpen = true
        state.pairHostSheet.focusedField = .hostURL
        state.focusTarget = .pairHostSheet
        verifyEditableField(id: .pairHostURL, expectedRole: .textField, expectedSubrole: nil, sampleText: "https://studio.tailnet.ts.net", context: "PairHost.url")

        state.pairHostSheet.focusedField = .code
        state.pairHostSheet.handleInput("123")
        state.pairHostSheet.focusedField = .hostURL
        renderFrame()
        let partialPairFlat = allDescendants()
        if let submitBtn = partialPairFlat.compactMap({ $0 as? HitRegionAccessibilityElement }).first(where: {
            if case .modalSheetAction(.submitPairCode) = $0.action { return true }
            return false
        }) {
            check(!submitBtn.isAccessibilityEnabled(), "[PairHost.disabledSubmit] Submit button must report isAccessibilityEnabled() == false when code is incomplete")
            check(!submitBtn.accessibilityPerformPress(), "[PairHost.disabledSubmit] Disabled submit button must refuse accessibilityPerformPress")
        }
        state.pairHostSheet.clearSecretImmediately()

        let axToken32 = String(repeating: "ef", count: 16)
        if let urlEl = partialPairFlat.compactMap({ $0 as? TextInputAccessibilityElement }).first(where: { $0.secondaryFieldId == .pairHostURL }) {
            urlEl.setAccessibilityValue("https://studio.tailnet.ts.net#pair-code=\(axToken32)")
            renderFrame()
            check((urlEl.accessibilityValue() as? String) == "https://studio.tailnet.ts.net", "[PairHost.urlCredentialExtraction] AXValue must strip #pair-code= from URL field")
            check(state.pairHostSheet.parsedPairToken == axToken32, "[PairHost.urlCredentialExtraction] Extracted 32-hex token must populate codeEditor")
            state.pairHostSheet.clearSecretImmediately()
        }

        state.pairHostSheet.focusedField = .code
        state.pairHostSheet.handleInput("482913")
        renderFrame()
        assertNoTextFieldButtons(context: "PairHost.code")
        let pairFlat = allDescendants()
        var capturedPairCancelBtn: HitRegionAccessibilityElement? = nil
        var capturedCodeEl: TextInputAccessibilityElement? = nil
        if let codeEl = pairFlat.compactMap({ $0 as? TextInputAccessibilityElement }).first(where: { $0.secondaryFieldId == .pairHostCode }) {
            capturedCodeEl = codeEl
            check(codeEl.accessibilityRole() == .textField, "[PairHost.code] Expected AXTextField")
            check(codeEl.accessibilitySubrole() == .secureTextField, "[PairHost.code] Expected AXSecureTextField subrole")
            check((codeEl.accessibilityValue() as? String) == "", "[PairHost.code] SECURITY LEAK: AXValue must be empty")
            check(codeEl.accessibilitySelectedText() == "", "[PairHost.code] SECURITY LEAK: AXSelectedText must be empty")
            check(codeEl.accessibilityString(for: NSRange(location: 0, length: 6)) == nil, "[PairHost.code] SECURITY LEAK: AXStringForRange must be nil")
            check(codeEl.accessibilityNumberOfCharacters() == 0, "[PairHost.code] SECURITY LEAK: AXNumberOfCharacters must be 0")
            check(!codeEl.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.setAccessibilitySelectedText(_:))), "[PairHost.code] SECURITY: setAccessibilitySelectedText selector must be disallowed")
            check((host.accessibilityFocusedUIElement as AnyObject?) === codeEl, "[PairHost.code] focusedUIElement() must return secure pairCode element")
            // SECURITY: AXBoundsForRange on secure pairHostCode must return full field frame (NOT caretRectPt side-channel!)
            let codeFrame = codeEl.accessibilityFrame()
            let codeBoundsForRange = codeEl.accessibilityFrame(for: NSRange(location: 0, length: 0))
            check(abs(codeBoundsForRange.width - codeFrame.width) < 1.5 && abs(codeBoundsForRange.minX - codeFrame.minX) < 1.5, "[PairHost.code] SECURITY: AXBoundsForRange must return full secure field frame, never caretRectPt")

            host.setMarkedText("99", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
            check(!host.hasMarkedText(), "[PairHost.code] SECURITY: IME marked text must be bypassed on pairCode")
            check(state.pairHostSheet.codeDigits == "482913", "[PairHost.code] IME setMarkedText must not alter codeDigits")
            check(host.attributedSubstring(forProposedRange: NSRange(location: 0, length: 6), actualRange: nil) == nil, "[PairHost.code] SECURITY: NSTextInputClient attributedSubstring must return nil")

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
            failures.append("[PairHost.code] Missing TextInputAccessibilityElement for pairHostCode")
        }

        if let pairScene = host.renderer.lastScene {
            controller.stepKeyboardFocus(direction: 1, in: pairScene)
            renderFrame()
            let focusedObj = host.accessibilityFocusedUIElement
            check(focusedObj is HitRegionAccessibilityElement, "[PairHost.TabToButton] Expected HitRegionAccessibilityElement, got \(String(describing: focusedObj))")
            capturedPairCancelBtn = focusedObj as? HitRegionAccessibilityElement
        }
        controller.setFocus(.none)
        renderFrame()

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

        // 8. Composer AXTextArea focus + notification target check + stale-session handle isolation
        recordedNotifications.removeAll()
        state.activeSessionId = "ax-session-a"
        controller.setFocus(.composer)
        renderFrame()
        if let focusedEl = host.accessibilityFocusedUIElement as? TextInputAccessibilityElement {
            check(focusedEl.accessibilityRole() == .textArea, "[Composer] Expected AXTextArea")
            // Assert .focusedUIElementChanged was posted on a REAL non-ignored child element, NEVER on ignored MetalWorkspaceView!
            let focusNotifs = recordedNotifications.filter { $0.notification == .focusedUIElementChanged }
            check(focusNotifs.contains(where: { $0.element === focusedEl }), "[Notifications] AXFocusedUIElementChanged must fire on resolved non-ignored Composer element")
            check(!focusNotifs.contains(where: { $0.element === host }), "[Notifications] AXFocusedUIElementChanged must NEVER fire on ignored MetalWorkspaceView")

            focusedEl.setAccessibilityValue("Draft for A")
            check(state.composerEditor.text == "Draft for A", "[Composer] AXValue write failed")
            state.activeSessionId = "ax-session-b"
            state.composerEditor.setText("Draft for B", selectEnd: true, recordUndo: false)
            renderFrame()
            focusedEl.setAccessibilityValue("Injected into B")
            check(state.composerEditor.text == "Draft for B", "[Composer.SessionIsolation] Stale Composer handle from session A must NOT mutate session B")
        } else {
            failures.append("[Composer] focusedUIElement() did not return composer AXTextArea")
        }

        // 9. Announcement target check: must fire on NSApp, NEVER on ignored MetalWorkspaceView!
        recordedNotifications.removeAll()
        host.accessibilityBridge.postAnnouncement("Test announcement")
        let annNotifs = recordedNotifications.filter { $0.notification == .announcementRequested }
        check(annNotifs.contains(where: { $0.element === NSApp }), "[Notifications] AXAnnouncementRequested must target NSApp")
        check(!annNotifs.contains(where: { $0.element === host }), "[Notifications] AXAnnouncementRequested must NEVER target ignored MetalWorkspaceView")

        // 10. Voice Mode blocks paste & validateMenuItem + extractMarkedClauses overflow guard + KeyEventRouter checks
        state.composerEditor.reset(text: "")
        controller.handle(action: .enterVoiceMode)
        renderFrame()
        let vmPB = NSPasteboard.withUniqueName()
        vmPB.clearContents()
        vmPB.setString("voice-mode-secret-paste", forType: .string)
        host.pasteboardForEditing = vmPB
        let pasteMenuItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        check(!host.validateMenuItem(pasteMenuItem), "[VoiceMode.Paste] validateMenuItem must disable Paste while Voice Mode is active")
        host.paste(nil)
        check(state.composerEditor.text.isEmpty, "[VoiceMode.Paste] SECURITY: Paste while Voice Mode is active must NEVER mutate hidden Composer")
        host.pasteboardForEditing = .general
        vmPB.releaseGlobally()
        controller.handle(action: .exitVoiceMode)
        renderFrame()

        // Overflow safety on malformed IME selectedRange in extractMarkedClauses
        let multiClauseAttr = NSMutableAttributedString(string: "かんじあ")
        multiClauseAttr.addAttribute(.markedClauseSegment, value: 0, range: NSRange(location: 0, length: 2))
        multiClauseAttr.addAttribute(.markedClauseSegment, value: 1, range: NSRange(location: 2, length: 2))
        let safeClauses = MetalWorkspaceView.extractMarkedClauses(from: multiClauseAttr, selectedRange: NSRange(location: Int.max - 1, length: 2))
        check(safeClauses.count == 2, "[IME.OverflowGuard] extractMarkedClauses must clamp malformed NSRange without trapping")

        // Third-party CJK IME invariant: selectedRange() must NEVER return NSNotFound even when no editor is active
        state.showOrbQuickMenu = true
        renderFrame()
        let inactiveSel = host.selectedRange()
        check(inactiveSel.location != NSNotFound && inactiveSel.location == 0 && inactiveSel.length == 0, "[IME.CJK] selectedRange() must return {0, 0} rather than NSNotFound when no editor is active (got \(inactiveSel))")
        let orbMenuFlat = allDescendants()
        let orbMenuItem = orbMenuFlat.compactMap { $0 as? HitRegionAccessibilityElement }.first {
            $0.accessibilityRole() == .menuItem
        }
        check(orbMenuItem != nil, "[OrbMenu.Roles] Orb Quick Menu must expose AXMenuItem rows")
        if let mi = orbMenuItem {
            check(mi.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.isAccessibilitySelected)), "[OrbMenu.SelectorGate] AXMenuItem must allow isAccessibilitySelected")
            check(!mi.isAccessibilitySelectorAllowed(#selector(NSAccessibilityElement.accessibilityMinValue)), "[OrbMenu.SelectorGate] AXMenuItem must NOT allow accessibilityMinValue")
        }
        state.showOrbQuickMenu = false

        controller.setFocus(.none)
        renderFrame()

        // Phase 1.6 performKeyEquivalent: Superspace-owned ⌘K claims event; system ⌘H & unrecognized ⌘B pass through; non-Command passes through.
        let winNum = host.window?.windowNumber ?? 0
        if let cmdK = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: winNum, context: nil,
            characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40
        ) {
            let claimed = host.performKeyEquivalent(with: cmdK)
            check(claimed && host.renderer.commandPalette.isOpen, "[KeyEquiv] performKeyEquivalent must claim ⌘K and open Command Palette")
            host.renderer.commandPalette.close()
        }
        if let cmdH = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: winNum, context: nil,
            characters: "h", charactersIgnoringModifiers: "h", isARepeat: false, keyCode: 4
        ) {
            let claimedH = host.performKeyEquivalent(with: cmdH)
            check(!claimedH, "[KeyEquiv] performKeyEquivalent must pass through macOS system shortcut ⌘H")
        }
        if let cmdB = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 0, windowNumber: winNum, context: nil,
            characters: "b", charactersIgnoringModifiers: "b", isARepeat: false, keyCode: 11
        ) {
            let claimedB = host.performKeyEquivalent(with: cmdB)
            check(!claimedB, "[KeyEquiv] performKeyEquivalent must pass through unrecognized ⌘B instead of swallowing it")
        }
        if let plainA = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: winNum, context: nil,
            characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
        ) {
            check(!host.performKeyEquivalent(with: plainA), "[KeyEquiv] performKeyEquivalent must ignore non-Command key events")
        }

        // Phase 1.6 IME cancelOperation: restores pre-composition draft without committing preedit or clearing composer!
        controller.setFocus(.composer)
        state.composerEditor.reset(text: "draft ")
        state.composerEditor.setMarkedText("にほん", selectedRangeUTF16: NSRange(location: 3, length: 0), replacementRangeUTF16: nil)
        host.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        check(!state.composerEditor.hasMarkedText && state.composerEditor.text == "draft ", "[IME.CancelOp] cancelOperation during active preedit must restore exact pre-composition draft")
        state.composerEditor.reset(text: "")
        controller.setFocus(.none)
        renderFrame()
        if let mainScene = host.renderer.lastScene {
            let downRes = KeyEventRouter.route(
                event: KeyEvent(keyCode: KeyEventRouter.keyDown),
                controller: controller,
                scene: mainScene
            )
            check(downRes == .handled(resetCaret: false) && !state.composerFocused, "[KeyRouter] Down arrow must NEVER hijack focus into Composer")

            let f2Res = KeyEventRouter.route(
                event: KeyEvent(keyCode: KeyEventRouter.keyF2, modifiers: [.control]),
                controller: controller,
                scene: mainScene
            )
            check(f2Res == .handled(resetCaret: true) && state.menuBarKeyboardPinned, "[KeyRouter] Ctrl+F2 must pin Top Bar for keyboard navigation")
            state.clearKeyboardFocus()
        }

        // 11. Offline isolation check — verify zero network requests were scheduled during --verify-ax
        check(host.client.scheduledNetworkRequestCount == 0, "[OfflineVerifyAX] Expected 0 scheduled network requests, got \(host.client.scheduledNetworkRequestCount)")

        return failures
    }
}
