import XCTest
import CoreGraphics
import Metal
@testable import SuperspaceCore

final class EmbodiedDesktopActivationTests: XCTestCase {

    // MARK: - 1. Desktop Grant Badge Formatting, Expiry & Status Parsing

    func testFormattedDesktopGrantBadgeAndAutoExpiry() {
        let state = WorkspaceState(hostURL: URL(string: "http://localhost:4317")!, demoMode: false)
        let nowMs: Int64 = 1_700_000_000_000

        // Inactive -> nil
        XCTAssertNil(state.formattedDesktopGrantBadge(nowMs: nowMs))

        // App posture with 14m remaining -> "App 14m"
        state.applyDesktopGrant(
            DesktopGrantInfo(
                id: "grant-app-1",
                sessionId: "sess-1",
                deviceId: "mac-local",
                posture: "app",
                appName: "Safari",
                bundleId: "com.apple.Safari",
                pid: 4242,
                windowId: 101,
                expiresAtMs: nowMs + 14 * 60_000
            ),
            nowMs: nowMs
        )
        XCTAssertTrue(state.desktopControlActive)
        XCTAssertEqual(state.activeDesktopGrantId, "grant-app-1")
        XCTAssertEqual(state.activeDesktopGrantAppName, "Safari")
        XCTAssertEqual(state.activeDesktopGrantPosture, "app")
        XCTAssertEqual(state.formattedDesktopGrantBadge(nowMs: nowMs), "App 14m")

        // Sub-minute remaining clamps cleanly to 1m
        XCTAssertEqual(state.formattedDesktopGrantBadge(nowMs: nowMs + 13 * 60_000 + 45_000), "App 1m")

        // Exact expiry & past expiry auto-return nil
        XCTAssertNil(state.formattedDesktopGrantBadge(nowMs: nowMs + 14 * 60_000))
        XCTAssertNil(state.formattedDesktopGrantBadge(nowMs: nowMs + 15 * 60_000))

        // expireDesktopGrantIfNeeded clears active fields once expired
        XCTAssertFalse(state.expireDesktopGrantIfNeeded(nowMs: nowMs + 10 * 60_000))
        XCTAssertTrue(state.desktopControlActive)
        XCTAssertTrue(state.expireDesktopGrantIfNeeded(nowMs: nowMs + 14 * 60_000))
        XCTAssertFalse(state.desktopControlActive)
        XCTAssertNil(state.activeDesktopGrantId)
        XCTAssertNil(state.activeDesktopGrantExpiresAtMs)
        XCTAssertNil(state.activeDesktopGrantAppName)
        XCTAssertNil(state.activeDesktopGrantPosture)

        // Desktop posture -> "Desktop 12m"
        state.applyDesktopGrant(
            DesktopGrantInfo(
                id: "grant-desk-1",
                sessionId: "sess-1",
                deviceId: "mac-local",
                posture: "desktop",
                appName: "Desktop",
                expiresAtMs: nowMs + 12 * 60_000
            ),
            nowMs: nowMs
        )
        XCTAssertEqual(state.formattedDesktopGrantBadge(nowMs: nowMs), "Desktop 12m")

        // Guide posture -> "Guide 15m"
        state.applyDesktopGrant(
            DesktopGrantInfo(
                id: "grant-guide-1",
                sessionId: "sess-1",
                deviceId: "mac-local",
                posture: "guide",
                appName: "Figma",
                expiresAtMs: nowMs + 15 * 60_000
            ),
            nowMs: nowMs
        )
        XCTAssertEqual(state.formattedDesktopGrantBadge(nowMs: nowMs), "Guide 15m")

        // Applying an already-expired grant clears state cleanly
        state.applyDesktopGrant(
            DesktopGrantInfo(
                id: "grant-stale",
                sessionId: "sess-1",
                deviceId: "mac-local",
                posture: "app",
                appName: "Safari",
                expiresAtMs: nowMs - 1_000
            ),
            nowMs: nowMs
        )
        XCTAssertFalse(state.desktopControlActive)
        XCTAssertNil(state.activeDesktopGrantId)
    }

    func testParseDesktopStatusAndGrantResponses() throws {
        let nowMs: Int64 = 1_700_000_000_000
        let statusJSON = """
        {
          "connected": true,
          "grants": [
            {
              "id": "g-guide",
              "sessionId": "s-1",
              "deviceId": "mac-1",
              "posture": "guide",
              "appName": "Safari",
              "expiresAt": \(nowMs + 15 * 60_000)
            },
            {
              "id": "g-app",
              "sessionId": "s-1",
              "deviceId": "mac-1",
              "posture": "app",
              "appName": "Figma",
              "bundleId": "com.figma.Desktop",
              "pid": 882,
              "windowId": 4096,
              "expiresAt": \(nowMs + 10 * 60_000)
            },
            {
              "id": "g-expired",
              "sessionId": "s-1",
              "deviceId": "mac-1",
              "posture": "desktop",
              "appName": "Desktop",
              "expiresAt": \(nowMs - 5_000)
            }
          ]
        }
        """.data(using: .utf8)!

        let parsed = try XCTUnwrap(SuperspaceClient.parseDesktopStatusResponse(statusJSON))
        XCTAssertTrue(parsed.connected)
        XCTAssertEqual(parsed.grants.count, 3)

        // Prefers active "app" over active "guide", ignoring expired "desktop"
        let primary = try XCTUnwrap(parsed.primaryActiveGrant(forDeviceId: "mac-1", preferredSessionId: "s-1", nowMs: nowMs))
        XCTAssertEqual(primary.id, "g-app")
        XCTAssertEqual(primary.posture, "app")
        XCTAssertEqual(primary.appName, "Figma")
        XCTAssertEqual(primary.pid, 882)
        XCTAssertEqual(primary.windowId, 4096)

        // Strictly isolates by deviceId: another Mac's grant never activates local control
        XCTAssertNil(parsed.primaryActiveGrant(forDeviceId: "mac-other", preferredSessionId: "s-1", nowMs: nowMs))

        // Background-session grant on THIS Mac stays surfaced when user switches to another session
        let backgroundOnSameMac = try XCTUnwrap(
            parsed.primaryActiveGrant(forDeviceId: "mac-1", preferredSessionId: "s-other-session", nowMs: nowMs)
        )
        XCTAssertEqual(backgroundOnSameMac.id, "g-app")

        let singleGrantJSON = """
        {
          "grant": {
            "id": "g-created",
            "sessionId": "s-1",
            "deviceId": "mac-1",
            "posture": "app",
            "appName": "Notes",
            "bundleId": "com.apple.Notes",
            "pid": 310,
            "windowId": 99,
            "expiresAt": \(nowMs + 900_000)
          }
        }
        """.data(using: .utf8)!
        let created = try XCTUnwrap(SuperspaceClient.parseDesktopGrantResponse(singleGrantJSON))
        XCTAssertEqual(created.id, "g-created")
        XCTAssertEqual(created.appName, "Notes")
        XCTAssertEqual(created.windowId, 99)
    }

    // MARK: - 2. .appWindow Stage Hover Ribbon (Dark Obsidian + Light Opal)

    func testAppWindowRibbonRendersLetAriHelpWhenInactiveAndBadgePlusStopWhenActiveInBothThemes() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal device available")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let nowMs: Int64 = 1_700_000_000_000

        let captured = CapturedAppWindowInfo(
            windowID: 777,
            pid: 5150,
            appName: "Figma",
            bundleID: "com.figma.Desktop",
            windowTitle: "Design System",
            widthPt: 1200,
            heightPt: 800
        )

        for light: Float in [0.0, 1.0] {
            let themeName = light == 0.0 ? "Dark Obsidian" : "Light Opal"

            // Case A: Inactive desktop control + active session -> shows "Let Ari help", no "Stop"
            let stateInactive = WorkspaceState(hostURL: URL(string: "http://localhost:4317")!, demoMode: false)
            stateInactive.activeSessionId = "sess-42"
            stateInactive.capturedAppWindow = captured
            stateInactive.desktopControlActive = false

            let ctxInactive = RenderContext(atlas: atlas, selection: selection)
            ctxInactive.beginFrame(scale: 2.0, light: light)
            ctxInactive.activeLayer = .skyTop

            let resInactive = AppWindowSlotView.renderCapturedWindowRibbon(
                ctx: ctxInactive,
                state: stateInactive,
                startX: 140,
                maxX: 980,
                textY: 9,
                hitH: 32,
                easeAlpha: 1.0,
                canHit: true,
                nowMs: nowMs
            )
            XCTAssertTrue(resInactive.renderedLabels.contains("Switch"), themeName)
            XCTAssertTrue(resInactive.renderedLabels.contains("Focus"), themeName)
            XCTAssertTrue(resInactive.renderedLabels.contains("Snap to Chat"), themeName)
            XCTAssertTrue(resInactive.renderedLabels.contains("Let Ari help"), themeName)
            XCTAssertFalse(resInactive.renderedLabels.contains("Stop"), themeName)
            XCTAssertNil(resInactive.renderedGrantBadge, themeName)
            XCTAssertTrue(
                ctxInactive.hitRegions.contains(where: { $0.action == HitAction.grantCapturedAppWindow }),
                "Expected .grantCapturedAppWindow hit region in \(themeName)"
            )
            XCTAssertFalse(
                ctxInactive.hitRegions.contains(where: { $0.action == HitAction.revokeDesktopControl }),
                "Unexpected .revokeDesktopControl hit region when inactive in \(themeName)"
            )
            XCTAssertTrue(
                ctxInactive.layerUI[RenderLayer.skyTop.rawValue].allSatisfy { $0.params0.y == 0 },
                "All ribbon pills must remain borderless (borderWidth == 0) in \(themeName)"
            )

            // Case B: Active desktop control -> shows "App 14m" badge + "Stop", no "Let Ari help"
            let stateActive = WorkspaceState(hostURL: URL(string: "http://localhost:4317")!, demoMode: false)
            stateActive.activeSessionId = "sess-42"
            stateActive.capturedAppWindow = captured
            stateActive.applyDesktopGrant(
                DesktopGrantInfo(
                    id: "g-1",
                    sessionId: "sess-42",
                    deviceId: "mac-1",
                    posture: "app",
                    appName: "Figma",
                    bundleId: "com.figma.Desktop",
                    pid: 5150,
                    windowId: 777,
                    expiresAtMs: nowMs + 14 * 60_000
                ),
                nowMs: nowMs
            )

            let ctxActive = RenderContext(atlas: atlas, selection: selection)
            ctxActive.beginFrame(scale: 2.0, light: light)
            ctxActive.activeLayer = .skyTop

            let resActive = AppWindowSlotView.renderCapturedWindowRibbon(
                ctx: ctxActive,
                state: stateActive,
                startX: 140,
                maxX: 980,
                textY: 9,
                hitH: 32,
                easeAlpha: 1.0,
                canHit: true,
                nowMs: nowMs
            )
            XCTAssertEqual(resActive.renderedGrantBadge, "App 14m", themeName)
            XCTAssertTrue(resActive.renderedLabels.contains("App 14m"), themeName)
            XCTAssertTrue(resActive.renderedLabels.contains("Stop"), themeName)
            XCTAssertFalse(resActive.renderedLabels.contains("Let Ari help"), themeName)
            XCTAssertTrue(
                ctxActive.hitRegions.contains(where: { $0.action == HitAction.revokeDesktopControl }),
                "Expected .revokeDesktopControl hit region in \(themeName)"
            )
            XCTAssertFalse(
                ctxActive.hitRegions.contains(where: { $0.action == HitAction.grantCapturedAppWindow }),
                "Unexpected .grantCapturedAppWindow hit region when active in \(themeName)"
            )
            XCTAssertTrue(
                ctxActive.layerUI[RenderLayer.skyTop.rawValue].allSatisfy { $0.params0.y == 0 },
                "All active ribbon pills must remain borderless in \(themeName)"
            )

            // Case C: No active session & inactive -> no "Let Ari help"
            let stateNoSession = WorkspaceState(hostURL: URL(string: "http://localhost:4317")!, demoMode: false)
            stateNoSession.activeSessionId = nil
            stateNoSession.capturedAppWindow = captured
            let ctxNoSess = RenderContext(atlas: atlas, selection: selection)
            ctxNoSess.beginFrame(scale: 2.0, light: light)
            ctxNoSess.activeLayer = .skyTop
            let resNoSess = AppWindowSlotView.renderCapturedWindowRibbon(
                ctx: ctxNoSess,
                state: stateNoSession,
                startX: 140,
                maxX: 980,
                textY: 9,
                hitH: 32,
                easeAlpha: 1.0,
                canHit: true,
                nowMs: nowMs
            )
            XCTAssertFalse(resNoSess.renderedLabels.contains("Let Ari help"), themeName)
        }
    }

    // MARK: - 3. Command Palette Embodied Desktop Commands & Dispatch

    private final class MockDesktopHostDelegate: WorkspaceHostDelegate {
        var toggleInkCount = 0
        var grantFrontmostCount = 0
        var openPermissionsCount = 0

        func focusComposer() {}
        func blurComposer() {}
        func copyToClipboard(_ text: String) {}
        func openExternalURL(_ url: URL) {}
        func toggleVoiceRecording() {}
        func syncOSRLifecycle() {}
        func shutdownOSR() {}
        func selectPreviewURL(_ url: URL) {}
        func notifyWebSlotResized(_ size: CGSize) {}
        func notifyTerminalGridResized(cols: Int, rows: Int) {}
        func resetTerminalSession() {}
        func openPairingSheet() {}
        func openNewSessionSheet() {}

        func toggleDesktopInk() { toggleInkCount += 1 }
        func grantFrontmostExternalApp() { grantFrontmostCount += 1 }
        func openDesktopPermissionsCoach() { openPermissionsCount += 1 }
    }

    func testCommandPaletteContainsEmbodiedDesktopCommandsAndDispatchesCleanly() {
        let state = WorkspaceState(hostURL: URL(string: "http://localhost:4317")!, demoMode: false)
        let palette = CommandPaletteController()
        let selection = NativeTextSelectionController()
        let controller = WorkspaceController(state: state, client: nil, selection: selection, commandPalette: palette)
        let host = MockDesktopHostDelegate()
        controller.hostDelegate = host

        var revokeCalls = 0
        var grantCapturedCalls = 0
        state.onRevokeDesktopControl = { revokeCalls += 1 }
        state.onGrantCapturedAppWindow = { grantCapturedCalls += 1 }

        // Inactive: Draw Liquid Ink, Grant Frontmost App to Ari, Desktop Permissions are present;
        // Stop Desktop Control is NOT shown while inactive.
        palette.updateQuery("liquid ink", state: state)
        XCTAssertTrue(palette.results.contains(where: { $0.action == .toggleDesktopInk && $0.title == "Draw Liquid Ink" }))

        palette.updateQuery("grant frontmost", state: state)
        XCTAssertTrue(palette.results.contains(where: { $0.action == .grantFrontmostExternalApp && $0.title == "Grant Frontmost App to Ari" }))

        palette.updateQuery("desktop permissions", state: state)
        XCTAssertTrue(palette.results.contains(where: { $0.action == .openDesktopPermissionsCoach && $0.title == "Desktop Permissions" }))

        palette.updateQuery("stop desktop control", state: state)
        XCTAssertFalse(palette.results.contains(where: { $0.action == .triggerDesktopEmergencyStop }))

        // Active desktop control -> Stop Desktop Control surfaces
        state.desktopControlActive = true
        state.activeDesktopGrantPosture = "app"
        state.activeDesktopGrantExpiresAtMs = Int64(Date().timeIntervalSince1970 * 1000.0) + 600_000
        palette.updateQuery("stop desktop control", state: state)
        XCTAssertTrue(palette.results.contains(where: { $0.action == .triggerDesktopEmergencyStop && $0.title == "Stop Desktop Control" }))

        // Dispatch each command cleanly through WorkspaceController
        controller.executePaletteCommand(.toggleDesktopInk)
        controller.executePaletteCommand(.grantFrontmostExternalApp)
        controller.executePaletteCommand(.openDesktopPermissionsCoach)
        controller.executePaletteCommand(.triggerDesktopEmergencyStop)
        controller.handle(action: .grantCapturedAppWindow)

        XCTAssertEqual(host.toggleInkCount, 1)
        XCTAssertEqual(host.grantFrontmostCount, 1)
        XCTAssertEqual(host.openPermissionsCount, 1)
        XCTAssertEqual(revokeCalls, 1)
        XCTAssertEqual(grantCapturedCalls, 1)
        XCTAssertFalse(state.desktopControlActive)
        XCTAssertNil(state.activeDesktopGrantId)
    }

    // MARK: - 4. Human-Readable Desktop Tool Receipts in Chat

    func testDesktopToolReceiptFormatterAndMcpPrefixStripping() throws {
        // desktop_targets (bare and mcp__superspace__ prefixed)
        let rTargets = try XCTUnwrap(DesktopToolReceiptFormatter.format(toolName: "desktop_targets", input: nil))
        XCTAssertEqual(rTargets.displayText, "Inspected available apps")
        let rTargetsMcp = try XCTUnwrap(DesktopToolReceiptFormatter.format(toolName: "mcp__superspace__desktop_targets", input: [:]))
        XCTAssertEqual(rTargetsMcp.displayText, "Inspected available apps")

        // desktop_request_grant
        let rGrantApp = try XCTUnwrap(DesktopToolReceiptFormatter.format(
            toolName: "mcp__superspace__desktop_request_grant",
            input: ["posture": "app", "appName": "Safari"]
        ))
        XCTAssertEqual(rGrantApp.displayText, "Requested App access for Safari")

        let rGrantDesktop = try XCTUnwrap(DesktopToolReceiptFormatter.format(
            toolName: "desktop_request_grant",
            input: ["posture": "desktop"]
        ))
        XCTAssertEqual(rGrantDesktop.displayText, "Requested Desktop access")

        let rGrantFallback = try XCTUnwrap(DesktopToolReceiptFormatter.format(
            toolName: "desktop_request_grant",
            input: nil
        ))
        XCTAssertEqual(rGrantFallback.displayText, "Requested Desktop access")

        // desktop_observe
        let rObserveDefault = try XCTUnwrap(DesktopToolReceiptFormatter.format(toolName: "desktop_observe", input: ["grantId": "g-1"]))
        XCTAssertEqual(rObserveDefault.displayText, "Observed window")
        let rObserveApp = try XCTUnwrap(DesktopToolReceiptFormatter.format(toolName: "mcp__superspace__desktop_observe", input: ["appName": "Figma"]))
        XCTAssertEqual(rObserveApp.displayText, "Observed Figma")

        // desktop_point
        let rPoint = try XCTUnwrap(DesktopToolReceiptFormatter.format(
            toolName: "mcp__superspace__desktop_point",
            input: ["instruction": "Save button"]
        ))
        XCTAssertEqual(rPoint.displayText, "Located \"Save button\"")

        // desktop_act joins action summaries and never dumps JSON
        let actInput: [String: Any] = [
            "grantId": "g-1",
            "actions": [
                ["kind": "click", "x": 100, "y": 200, "summary": "Clicked Save"],
                ["kind": "type", "text": "hello", "summary": "Typed query"]
            ]
        ]
        let rAct = try XCTUnwrap(DesktopToolReceiptFormatter.format(toolName: "mcp__superspace__desktop_act", input: actInput))
        XCTAssertEqual(rAct.displayText, "Clicked Save · Typed query")
        XCTAssertEqual(rAct.verb, "Clicked")
        XCTAssertEqual(rAct.target, "Save · Typed query")
        XCTAssertFalse(rAct.displayText.contains("{"))
        XCTAssertFalse(rAct.displayText.contains("["))

        // Truncates cleanly at 120 chars
        let longActInput: [String: Any] = [
            "actions": [
                ["kind": "click", "summary": "Clicked the primary checkout confirmation button inside the modal dialog"],
                ["kind": "type", "summary": "Typed the complete shipping address into the recipient street field"],
                ["kind": "press", "summary": "Pressed Return to confirm the order"]
            ]
        ]
        let rLongAct = try XCTUnwrap(DesktopToolReceiptFormatter.format(toolName: "desktop_act", input: longActInput))
        XCTAssertLessThanOrEqual(rLongAct.displayText.count, 120)
        XCTAssertTrue(rLongAct.displayText.hasSuffix("…"))

        // Never impersonates external MCP servers
        XCTAssertNil(DesktopToolReceiptFormatter.format(toolName: "mcp__thirdparty__desktop_act", input: actInput))

        // SuperspaceClient.summarizeToolUse & formatToolInputSummary integrate cleanly
        let clientSummary = SuperspaceClient.summarizeToolUse(
            name: "mcp__superspace__desktop_act",
            input: actInput,
            mcpServer: "superspace",
            hostTool: "desktop_act"
        )
        XCTAssertEqual(clientSummary.displayText, "Clicked Save · Typed query")

        let inputDrawer = SuperspaceClient.formatToolInputSummary(actInput) ?? ""
        XCTAssertTrue(inputDrawer.contains("Clicked Save · Typed query"))
        XCTAssertFalse(inputDrawer.contains("[2 items]"))
    }

    // MARK: - 5. Liquid Ink Crop Rect Padding & Clamping Math

    func testDesktopInkCropGeometryPaddingMinSizeAndScreenClamping() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

        // Tiny stroke in center enforces minimum 320x220pt centered on stroke
        let tinyStroke = CGRect(x: 700, y: 440, width: 20, height: 20)
        let tinyCrop = DesktopInkCropGeometry.computePaddedCropRect(
            strokeBoundsGlobalPt: tinyStroke,
            screenBoundsGlobalPt: screen
        )
        XCTAssertEqual(tinyCrop.width, 320, accuracy: 0.01)
        XCTAssertEqual(tinyCrop.height, 220, accuracy: 0.01)
        XCTAssertEqual(tinyCrop.midX, tinyStroke.midX, accuracy: 0.01)
        XCTAssertEqual(tinyCrop.midY, tinyStroke.midY, accuracy: 0.01)
        XCTAssertTrue(screen.contains(tinyCrop))

        // Larger stroke expands by +96pt on all 4 sides
        let medStroke = CGRect(x: 400, y: 300, width: 260, height: 140)
        let medCrop = DesktopInkCropGeometry.computePaddedCropRect(
            strokeBoundsGlobalPt: medStroke,
            screenBoundsGlobalPt: screen
        )
        XCTAssertEqual(medCrop.width, 260 + 192, accuracy: 0.01)
        XCTAssertEqual(medCrop.height, 140 + 192, accuracy: 0.01)
        XCTAssertEqual(medCrop.midX, medStroke.midX, accuracy: 0.01)
        XCTAssertEqual(medCrop.midY, medStroke.midY, accuracy: 0.01)
        XCTAssertTrue(screen.contains(medCrop))

        // Top-left corner stroke clamps origin to (0, 0) while keeping min size 320x220
        let topLeftStroke = CGRect(x: 10, y: 12, width: 30, height: 24)
        let topLeftCrop = DesktopInkCropGeometry.computePaddedCropRect(
            strokeBoundsGlobalPt: topLeftStroke,
            screenBoundsGlobalPt: screen
        )
        XCTAssertEqual(topLeftCrop.minX, 0, accuracy: 0.01)
        XCTAssertEqual(topLeftCrop.minY, 0, accuracy: 0.01)
        XCTAssertEqual(topLeftCrop.width, 320, accuracy: 0.01)
        XCTAssertEqual(topLeftCrop.height, 220, accuracy: 0.01)
        XCTAssertTrue(screen.contains(topLeftCrop))

        // Bottom-right corner stroke clamps strictly within screen bounds
        let bottomRightStroke = CGRect(x: 1410, y: 880, width: 20, height: 15)
        let bottomRightCrop = DesktopInkCropGeometry.computePaddedCropRect(
            strokeBoundsGlobalPt: bottomRightStroke,
            screenBoundsGlobalPt: screen
        )
        XCTAssertEqual(bottomRightCrop.maxX, 1440, accuracy: 0.01)
        XCTAssertEqual(bottomRightCrop.maxY, 900, accuracy: 0.01)
        XCTAssertTrue(screen.contains(bottomRightCrop))

        // Multi-display negative origin clamps strictly within secondary display
        let leftDisplay = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let leftStroke = CGRect(x: -1910, y: 50, width: 40, height: 40)
        let leftCrop = DesktopInkCropGeometry.computePaddedCropRect(
            strokeBoundsGlobalPt: leftStroke,
            screenBoundsGlobalPt: leftDisplay
        )
        XCTAssertEqual(leftCrop.minX, -1920, accuracy: 0.01)
        XCTAssertEqual(leftCrop.minY, 0, accuracy: 0.01)
        XCTAssertTrue(leftDisplay.contains(leftCrop))

        // Deictic status note formatting (including secure-field redaction)
        let richSnap = DesktopDeicticSnapshot(
            capturedAtMs: 1,
            pointerGlobalPt: CGPoint(x: 100, y: 100),
            appName: "Safari",
            elementRole: "AXButton",
            elementTitle: "Checkout"
        )
        XCTAssertEqual(DesktopInkCropGeometry.statusNote(for: richSnap), "Pointed at Checkout in Safari")

        let redactedSnap = DesktopDeicticSnapshot(
            capturedAtMs: 1,
            pointerGlobalPt: CGPoint(x: 100, y: 100),
            appName: "Safari",
            elementRole: "AXSecureTextField",
            elementTitle: "[redacted]"
        )
        XCTAssertEqual(DesktopInkCropGeometry.statusNote(for: redactedSnap), "Pointed in Safari")

        let emptySnap = DesktopDeicticSnapshot(capturedAtMs: 1, pointerGlobalPt: .zero)
        XCTAssertEqual(DesktopInkCropGeometry.statusNote(for: emptySnap), "Ink attached to Ari")

        // 5K Studio Display (2560x1440 @ 2x = 5120x2880) preserves exact 16:9 aspect ratio at 4096px cap
        let dims5K = DesktopInkCropGeometry.proportionalCaptureDimensions(
            frameSizePt: CGSize(width: 2560, height: 1440),
            backingScale: 2.0,
            maxEdgePx: 4096
        )
        XCTAssertEqual(dims5K.width, 4096)
        XCTAssertEqual(dims5K.height, 2304)

        // Standard 1440x900 @ 2x stays native 2880x1800
        let dimsMBP = DesktopInkCropGeometry.proportionalCaptureDimensions(
            frameSizePt: CGSize(width: 1440, height: 900),
            backingScale: 2.0,
            maxEdgePx: 4096
        )
        XCTAssertEqual(dimsMBP.width, 2880)
        XCTAssertEqual(dimsMBP.height, 1800)

        // Discarding a short stray click never pollutes combinedBoundsGlobalPt
        var ink = DesktopInkState()
        _ = ink.beginStroke(at: CGPoint(x: 10, y: 10), timestampMs: 1)
        ink.discardActiveStroke()
        XCTAssertTrue(ink.isEmpty)
        XCTAssertNil(ink.combinedBoundsGlobalPt)
    }
}
