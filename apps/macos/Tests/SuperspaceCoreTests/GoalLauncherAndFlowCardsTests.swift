import XCTest
import Metal
import CoreGraphics
@testable import SuperspaceCore

final class GoalLauncherAndFlowCardsTests: XCTestCase {

    private final class StubWebProvider: WebTextureProvider {
        var latestTexture: MTLTexture? = nil
        var isAvailable: Bool = false
        var isRunning: Bool = false
        var frameCount: UInt64 = 0
        var statusNote: String = ""
    }

    private final class StubTerminalProvider: TerminalSurfaceProvider {
        let emulator: TerminalEmulator
        var isRunning: Bool = false
        var title: String = "Terminal"

        init(cols: Int = 80, rows: Int = 24, maxScrollback: Int = 200) {
            self.emulator = TerminalEmulator(cols: cols, rows: rows, maxScrollback: maxScrollback)
        }

        func snapshot() -> TerminalSnapshot { emulator.snapshot() }
        func resize(cols: Int, rows: Int) { emulator.resize(cols: cols, rows: rows) }
    }

    // MARK: - 1. Goal API JSON Serialization & Decoding

    func testCreateGoalPayloadSerialization() throws {
        let offPayload = SuperspaceClient.buildCreateGoalPayload(
            objective: "  Ship Goal Launcher & Flow verdict cards  ",
            checkCommand: "   ",
            maxTurns: 10,
            verifyBackend: .off,
            clientId: "native-goal-0123456789abcdef"
        )
        let offData = try XCTUnwrap(SuperspaceClient.encodeGoalPayloadJSON(offPayload))
        let offObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: offData) as? [String: Any])
        XCTAssertEqual(offObj["objective"] as? String, "Ship Goal Launcher & Flow verdict cards")
        XCTAssertNil(offObj["checkCommand"], "Blank checkCommand must be omitted")
        XCTAssertEqual(offObj["maxTurns"] as? Int, 10)
        XCTAssertNil(offObj["verifyBackend"], "verifyBackend must be omitted when Off")
        XCTAssertEqual(offObj["clientId"] as? String, "native-goal-0123456789abcdef")

        let autoPayload = SuperspaceClient.buildCreateGoalPayload(
            objective: "Harden auth refresh",
            checkCommand: "swift test -Xswiftc -warnings-as-errors",
            maxTurns: 20,
            verifyBackend: .auto,
            clientId: "native-goal-fedcba9876543210"
        )
        let autoData = try XCTUnwrap(SuperspaceClient.encodeGoalPayloadJSON(autoPayload))
        let autoObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: autoData) as? [String: Any])
        XCTAssertEqual(autoObj["checkCommand"] as? String, "swift test -Xswiftc -warnings-as-errors")
        XCTAssertEqual(autoObj["maxTurns"] as? Int, 20)
        XCTAssertEqual(autoObj["verifyBackend"] as? String, "auto")

        for (choice, expected) in [
            (GoalVerifyBackendChoice.claude, "claude"),
            (.codex, "codex"),
            (.antigravity, "antigravity")
        ] {
            let p = SuperspaceClient.buildCreateGoalPayload(
                objective: "Verify \(expected)",
                maxTurns: 5,
                verifyBackend: choice,
                clientId: "native-goal-1111222233334444"
            )
            XCTAssertEqual(p["verifyBackend"] as? String, expected)
        }
    }

    func testUpdateGoalPayloadExplicitNullVsOmitted() throws {
        // 1. Omitted fields must NOT appear in JSON
        let turnsOnly = SuperspaceClient.buildUpdateGoalPayload(
            verifyBackend: .omit,
            checkCommand: .omit,
            addTurns: 5,
            expectedRevision: 4
        )
        let turnsData = try XCTUnwrap(SuperspaceClient.encodeGoalPayloadJSON(turnsOnly))
        let turnsJSON = try XCTUnwrap(String(data: turnsData, encoding: .utf8))
        XCTAssertFalse(turnsJSON.contains("verifyBackend"), "Omitted verifyBackend must not be serialized")
        XCTAssertFalse(turnsJSON.contains("checkCommand"), "Omitted checkCommand must not be serialized")
        XCTAssertTrue(turnsJSON.contains("\"addTurns\":5"))
        XCTAssertTrue(turnsJSON.contains("\"expectedRevision\":4"))

        // 2. Explicit `.clear` MUST serialize as `"verifyBackend":null` and `"checkCommand":null`
        let clearPayload = SuperspaceClient.buildUpdateGoalPayload(
            verifyBackend: .clear,
            checkCommand: .clear,
            expectedRevision: 7
        )
        let clearData = try XCTUnwrap(SuperspaceClient.encodeGoalPayloadJSON(clearPayload))
        let clearJSON = try XCTUnwrap(String(data: clearData, encoding: .utf8))
        XCTAssertTrue(clearJSON.contains("\"verifyBackend\":null"), "Explicit clear must serialize verifyBackend: null, got: \(clearJSON)")
        XCTAssertTrue(clearJSON.contains("\"checkCommand\":null"), "Explicit clear must serialize checkCommand: null, got: \(clearJSON)")

        let clearObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: clearData) as? [String: Any])
        XCTAssertTrue(clearObj["verifyBackend"] is NSNull)
        XCTAssertTrue(clearObj["checkCommand"] is NSNull)

        // 3. `.set(.off)` must also serialize as explicit `null`, never `"off"`
        let setOffPayload = SuperspaceClient.buildUpdateGoalPayload(verifyBackend: .set(.off))
        let setOffData = try XCTUnwrap(SuperspaceClient.encodeGoalPayloadJSON(setOffPayload))
        let setOffJSON = try XCTUnwrap(String(data: setOffData, encoding: .utf8))
        XCTAssertEqual(setOffJSON, "{\"verifyBackend\":null}")

        // 4. `.set(.codex)` and non-empty checkCommand
        let setCodexPayload = SuperspaceClient.buildUpdateGoalPayload(
            verifyBackend: .set(.codex),
            checkCommand: .set("npm test")
        )
        let setCodexData = try XCTUnwrap(SuperspaceClient.encodeGoalPayloadJSON(setCodexPayload))
        let setCodexObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: setCodexData) as? [String: Any])
        XCTAssertEqual(setCodexObj["verifyBackend"] as? String, "codex")
        XCTAssertEqual(setCodexObj["checkCommand"] as? String, "npm test")
    }

    func testGoalRecordModelDecoding() throws {
        let json = """
        {
          "id": "goal-abc123",
          "sessionId": "sess-1",
          "spaceId": "main",
          "objective": "Verify Metal Goal cards",
          "verification": "",
          "constraints": "",
          "checkCommand": "swift test",
          "status": "met",
          "maxTurns": 10,
          "turnsUsed": 4,
          "maxWallMs": 3600000,
          "verifyBackend": "auto",
          "resolvedVerifyBackend": "codex",
          "verifyRoundsUsed": 1,
          "maxVerifyRounds": 2,
          "lastCheck": {
            "command": "swift test",
            "exitCode": 0,
            "passed": true,
            "timedOut": false,
            "durationMs": 4200,
            "diffDigest": "sha256:abc",
            "outputTail": "Executed 92 tests, with 0 failures",
            "ranAt": 1760000000000
          },
          "stagnantTurns": 0,
          "revision": 6,
          "summary": "All tests pass and blind reviewer approved.",
          "createdBy": "human",
          "createdAt": 1760000000000,
          "updatedAt": 1760000010000,
          "completedAt": 1760000010000,
          "audits": [
            {
              "id": "audit-1",
              "goalId": "goal-abc123",
              "round": 1,
              "auditorSessionId": "sess-aud-1",
              "backend": "codex",
              "status": "approved",
              "verdictExcerpt": "Clean diff, zero regressions.",
              "createdAt": 1760000005000,
              "settledAt": 1760000009000
            }
          ]
        }
        """
        let model = try JSONDecoder().decode(GoalRecordModel.self, from: Data(json.utf8))
        XCTAssertEqual(model.id, "goal-abc123")
        XCTAssertEqual(model.status, "met")
        XCTAssertEqual(model.revision, 6)
        XCTAssertEqual(model.lastCheck?.passed, true)
        XCTAssertEqual(model.audits.first?.backend, "codex")
        XCTAssertEqual(model.audits.first?.status, "approved")
    }

    // MARK: - 2. Goal Launcher State, Validation & ⌘G / Palette Routing

    func testGoalLauncherStateDefaultsAndValidation() {
        let session = SessionItem(
            id: "sess-builder",
            title: "Refactor auth middleware",
            projectName: "superspace",
            cwd: "/Users/oskar/superspace",
            backend: "claude",
            status: "idle",
            attention: nil,
            outcome: nil,
            glance: nil,
            lastActivity: 1_760_000_000_000,
            pendingCount: 0
        )

        var sheet = GoalLauncherSheetState()
        sheet.reset(activeSession: session)
        XCTAssertEqual(sheet.turnBudgets, [5, 10, 20])
        XCTAssertEqual(sheet.selectedMaxTurns, 10, "Default turn budget must be 10")
        XCTAssertEqual(sheet.selectedVerifyBackend, .off, "Default blind reviewer must be Off")
        XCTAssertEqual(sheet.verifyChoices.map(\.displayLabel), ["Off", "Auto", "Claude", "Codex", "Gemini"])
        XCTAssertFalse(sheet.canSubmit, "Empty objective must disable launch")

        // Entering an objective enables submission
        sheet.objectiveText = "Ensure token refresh handles 401 cleanly"
        XCTAssertTrue(sheet.canSubmit)
        XCTAssertNil(sheet.validationBlocker)

        // Picking same backend family as builder blocks submission calmly
        sheet.selectVerifyBackend(at: 2) // Claude
        XCTAssertEqual(sheet.selectedVerifyBackend, .claude)
        XCTAssertFalse(sheet.canSubmit)
        XCTAssertNotNil(sheet.validationBlocker)

        // Switching to Auto or Codex re-enables submission
        sheet.selectVerifyBackend(at: 1) // Auto
        XCTAssertEqual(sheet.selectedVerifyBackend, .auto)
        XCTAssertTrue(sheet.canSubmit)

        sheet.selectVerifyBackend(at: 3) // Codex
        XCTAssertEqual(sheet.selectedVerifyBackend, .codex)
        XCTAssertTrue(sheet.canSubmit)

        sheet.selectTurnBudget(at: 2) // 20 turns
        XCTAssertEqual(sheet.selectedMaxTurns, 20)

        // No active session blocks submission with calm hint
        sheet.reset(activeSession: nil)
        sheet.objectiveText = "Run full test sweep"
        XCTAssertFalse(sheet.canSubmit)
        XCTAssertEqual(sheet.targetSubtitle, "No active thread")
        XCTAssertNotNil(sheet.validationBlocker)

        // Read-only review session blocks submission
        let reviewSession = SessionItem(
            id: "sess-review",
            title: "Blind review",
            projectName: "superspace",
            cwd: "/Users/oskar/superspace",
            backend: "codex",
            status: "idle",
            attention: nil,
            outcome: nil,
            glance: nil,
            lastActivity: 1_760_000_000_000,
            pendingCount: 0,
            reviewOf: "sess-builder"
        )
        sheet.reset(activeSession: reviewSession)
        sheet.objectiveText = "Audit"
        XCTAssertFalse(sheet.canSubmit)
        XCTAssertNotNil(sheet.validationBlocker)
    }

    func testCmdGRoutingAndCommandPaletteEntry() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        state.sessions = [
            SessionItem(
                id: "sess-1",
                title: "Build Goal UI",
                projectName: "superspace",
                cwd: "/Users/oskar/superspace",
                backend: "claude",
                status: "idle",
                attention: nil,
                outcome: nil,
                glance: nil,
                lastActivity: 1_760_000_000_000,
                pendingCount: 0
            )
        ]
        state.activeSessionId = "sess-1"
        let controller = WorkspaceController(state: state)

        // 1. ⌘G opens Goal Launcher when Find bar is closed
        let cmdG = KeyEvent(keyCode: 5, characters: "g", charactersIgnoringModifiers: "g", modifiers: [.command])
        let res = KeyEventRouter.route(event: cmdG, controller: controller, scene: nil)
        XCTAssertEqual(res, .handled(resetCaret: true))
        XCTAssertTrue(state.goalLauncherSheet.isOpen)
        XCTAssertEqual(state.focusTarget, .goalLauncherSheet)
        XCTAssertEqual(
            KeyboardFocusNavigator.activeScope(state: state, commandPalette: controller.commandPalette),
            .goalLauncher
        )
        XCTAssertEqual(state.goalLauncherSheet.targetSessionId, "sess-1")

        // 2. Shift+Return inserts newline in objective; plain Return submits
        let shiftRet = KeyEvent(keyCode: KeyEventRouter.keyReturn, characters: "\r", charactersIgnoringModifiers: "\r", modifiers: [.shift])
        XCTAssertEqual(KeyEventRouter.route(event: shiftRet, controller: controller, scene: nil), .handled(resetCaret: true))
        XCTAssertEqual(state.goalLauncherSheet.objectiveText, "\n")

        let plainRet = KeyEvent(keyCode: KeyEventRouter.keyReturn, characters: "\r", charactersIgnoringModifiers: "\r", modifiers: [])
        XCTAssertEqual(KeyEventRouter.route(event: plainRet, controller: controller, scene: nil), .submitGoalLauncherSheet)

        // 3. Escape dismisses Goal Launcher cleanly
        let esc = KeyEvent(keyCode: KeyEventRouter.keyEscape)
        XCTAssertEqual(KeyEventRouter.route(event: esc, controller: controller, scene: nil), .handled(resetCaret: false))
        XCTAssertFalse(state.goalLauncherSheet.isOpen)

        // 4. ⌘G while Find-in-Thread is open must NOT hijack to Goal Launcher
        controller.selection.searchOpen = true
        let findNextRes = KeyEventRouter.route(event: cmdG, controller: controller, scene: nil)
        XCTAssertEqual(findNextRes, .handled(resetCaret: false))
        XCTAssertFalse(state.goalLauncherSheet.isOpen)
        controller.selection.searchOpen = false

        // 5. Command Palette lists "Start Goal…" and executes `.openGoalLauncher`
        controller.commandPalette.open(state: state)
        controller.commandPalette.updateQuery("Start Goal", state: state)
        let match = controller.commandPalette.results.first { $0.action == .openGoalLauncher }
        XCTAssertNotNil(match, "Command Palette must include Start Goal…")
        XCTAssertEqual(match?.title, "Start Goal…")
        XCTAssertEqual(match?.shortcut, "⌘G")
        controller.executePaletteCommand(.openGoalLauncher)
        XCTAssertTrue(state.goalLauncherSheet.isOpen)
        XCTAssertFalse(controller.commandPalette.isOpen)
    }

    // MARK: - 3. Flow Goal Card Presentation, Layout, Trust Boundary & Hit-Testing

    private func makeSampleGoalFlowItems() -> [FlowItemModel] {
        let verified = FlowItemModel(
            id: "goal:goal-verified",
            kind: .goal,
            sessionId: "sess-verified",
            sessionTitle: "Fix token refresh & add unit tests",
            projectName: "superspace",
            backend: "claude",
            revision: "6",
            title: "Verified: Fix token refresh & add unit tests",
            summary: "All 92 unit tests pass and blind reviewer confirmed zero regressions.",
            createdAt: 1_760_000_200_000,
            goalId: "goal-verified",
            goalRevision: 6,
            goalStatus: "met",
            goalVerified: true,
            goalCheckPassed: true,
            goalCheckCommand: "swift test -Xswiftc -warnings-as-errors",
            goalCheckOutput: "Executed 92 tests, with 0 failures in 1.42s",
            goalAuditVerdict: "approved",
            goalAuditBackend: "codex",
            goalProgress: "Turn 4/10 · verified",
            goalCanResume: false
        )

        let blocked = FlowItemModel(
            id: "goal:goal-blocked",
            kind: .goal,
            sessionId: "sess-blocked",
            sessionTitle: "Migrate Tailscale pairing endpoint",
            projectName: "superspace",
            backend: "codex",
            revision: "3",
            title: "Goal blocked: Migrate Tailscale pairing endpoint",
            summary: "Needs your choice between keeping legacy 6-digit code compatibility or requiring 32-hex QR links only.",
            createdAt: 1_760_000_180_000,
            goalId: "goal-blocked",
            goalRevision: 3,
            goalStatus: "needs_human",
            goalVerified: false,
            goalProgress: "Turn 3/10 · blocked",
            goalCanResume: true
        )

        let exhausted = FlowItemModel(
            id: "goal:goal-exhausted",
            kind: .goal,
            sessionId: "sess-exhausted",
            sessionTitle: "Optimize Kawase blur shader registers",
            projectName: "superspace",
            backend: "antigravity",
            revision: "11",
            title: "Goal budget reached: Optimize Kawase blur shader registers",
            summary: "Turn 10/10 · Reduced ALU pressure by 18%; one remaining half-float clamp failure on Light Opal.",
            createdAt: 1_760_000_150_000,
            goalId: "goal-exhausted",
            goalRevision: 11,
            goalStatus: "exhausted",
            goalVerified: false,
            goalCheckPassed: false,
            goalCheckCommand: "swift test --filter MetalShaderTests",
            goalCheckOutput: "testLightOpalHalfFloatClamp failed: delta 0.014 > 0.004",
            goalProgress: "Turn 10/10",
            goalCanResume: true
        )

        return [verified, blocked, exhausted]
    }

    func testGoalCardPresentationClassifiesAllStatesHonestly() {
        let items = makeSampleGoalFlowItems()

        let verifiedPres = FlowSurfaceView.goalCardPresentation(for: items[0])
        XCTAssertEqual(verifiedPres.tone, .verified)
        XCTAssertEqual(verifiedPres.stateLabel, "Verified")
        XCTAssertEqual(verifiedPres.cleanTitle, "Fix token refresh & add unit tests")
        XCTAssertEqual(verifiedPres.checkSummary, "Check passed · swift test -Xswiftc -warnings-as-errors")
        XCTAssertEqual(verifiedPres.auditSummary, "Approved by Codex")

        let blockedPres = FlowSurfaceView.goalCardPresentation(for: items[1])
        XCTAssertEqual(blockedPres.tone, .blocked)
        XCTAssertEqual(blockedPres.stateLabel, "Blocked")
        XCTAssertEqual(blockedPres.cleanTitle, "Migrate Tailscale pairing endpoint")

        let exhaustedPres = FlowSurfaceView.goalCardPresentation(for: items[2])
        XCTAssertEqual(exhaustedPres.tone, .exhausted)
        XCTAssertEqual(exhaustedPres.stateLabel, "Budget reached")
        XCTAssertEqual(exhaustedPres.checkSummary, "Check failed · swift test --filter MetalShaderTests")

        // Unverified completed Goal MUST say "Completed", never "Verified"
        let completedUnverified = FlowItemModel(
            id: "goal:goal-comp",
            kind: .goal,
            sessionId: "sess-c",
            sessionTitle: "Docs update",
            projectName: "superspace",
            revision: "2",
            title: "Completed: Update architecture docs",
            summary: "Updated diagrams and links.",
            createdAt: 1_760_000_100_000,
            goalId: "goal-comp",
            goalRevision: 2,
            goalStatus: "met",
            goalVerified: false,
            goalProgress: "Turn 2/5"
        )
        let compPres = FlowSurfaceView.goalCardPresentation(for: completedUnverified)
        XCTAssertEqual(compPres.tone, .completed)
        XCTAssertEqual(compPres.stateLabel, "Completed")

        let pausedItem = FlowItemModel(
            id: "goal:goal-paused",
            kind: .goal,
            sessionId: "sess-p",
            sessionTitle: "Paused work",
            projectName: "superspace",
            revision: "2",
            title: "Goal paused: Run overnight sweep",
            summary: "Paused by user.",
            createdAt: 1_760_000_090_000,
            goalId: "goal-paused",
            goalRevision: 2,
            goalStatus: "paused",
            goalVerified: false,
            goalProgress: "Turn 2/20"
        )
        let pausedPres = FlowSurfaceView.goalCardPresentation(for: pausedItem)
        XCTAssertEqual(pausedPres.tone, .paused)
        XCTAssertEqual(pausedPres.stateLabel, "Paused")
    }

    func testFlowGoalCardsHitTestingAndApprovalTrustBoundary() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let goalItems = makeSampleGoalFlowItems()
        state.sessions = [
            SessionItem(id: "sess-verified", title: "Fix token refresh & add unit tests", projectName: "superspace", cwd: "/tmp", backend: "claude", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 1, pendingCount: 0),
            SessionItem(id: "sess-blocked", title: "Migrate Tailscale pairing endpoint", projectName: "superspace", cwd: "/tmp", backend: "codex", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 1, pendingCount: 0),
            SessionItem(id: "sess-exhausted", title: "Optimize Kawase blur shader registers", projectName: "superspace", cwd: "/tmp", backend: "antigravity", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 1, pendingCount: 0)
        ]
        state.activeSessionId = "sess-verified"
        state.companionSlots = [.flow]
        state.flowDisplayMode = .overview
        state.flowSnapshot = FlowSnapshotModel(
            generatedAt: 1_760_000_210_000,
            focus: goalItems[1],
            decisions: goalItems,
            snoozed: [],
            streams: [],
            outcomes: [],
            workingCount: 1,
            needsYouCount: 0,
            openDecisionCount: 0,
            goalsWaitingCount: 3,
            digest: nil
        )
        state.snapSpaceSlotTransitions()

        _ = renderer.renderToTexture(state: state, sizePt: CGSize(width: 1440, height: 900), backingScale: 2.0)
        let scene = try XCTUnwrap(renderer.lastScene)

        // Trust boundary: Goal cards MUST NEVER emit approval or deny actions
        for hit in scene.hitRegions {
            if case .approveRequest = hit.action {
                XCTFail("Goal cards must NEVER register approveRequest hit regions")
            }
            if case .denyRequest = hit.action {
                XCTFail("Goal cards must NEVER register denyRequest hit regions")
            }
        }

        // Verified Goal actions: Diffs, Constellation, Open Thread
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .openFlowGoalDiffs(sessionId: "sess-verified") }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .openFlowGoalConstellation(sessionId: "sess-verified") }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .selectSession("sess-verified") }))

        // Blocked Goal actions: Resume, Continue +5 (shouldChainResume: true), Stop, Open Thread
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .resumeFlowGoal(goalId: "goal-blocked", expectedRevision: 3) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .continueFlowGoal(goalId: "goal-blocked", addTurns: 5, expectedRevision: 3, shouldChainResume: true) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .stopFlowGoal(goalId: "goal-blocked", expectedRevision: 3) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .selectSession("sess-blocked") }))

        // Budget reached (exhausted) Goal actions: Continue +5 (shouldChainResume: false), Open Thread (NO Resume, NO Stop!)
        XCTAssertFalse(scene.hitRegions.contains(where: { $0.action == .resumeFlowGoal(goalId: "goal-exhausted", expectedRevision: 11) }))
        XCTAssertFalse(scene.hitRegions.contains(where: { $0.action == .stopFlowGoal(goalId: "goal-exhausted", expectedRevision: 11) }), "Exhausted card must NOT expose Stop")
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .continueFlowGoal(goalId: "goal-exhausted", addTurns: 5, expectedRevision: 11, shouldChainResume: false) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .selectSession("sess-exhausted") }))

        // Verify controller dispatches Diffs & Constellation cleanly
        let controller = WorkspaceController(state: state)
        controller.handle(action: .openFlowGoalDiffs(sessionId: "sess-verified"))
        XCTAssertEqual(state.activeSessionId, "sess-verified")
        XCTAssertTrue(state.companionSlots.contains(.diffs))

        controller.handle(action: .openFlowGoalConstellation(sessionId: "sess-verified"))
        XCTAssertTrue(state.companionSlots.contains(.orchestration))
    }

    func testGoalLauncherSceneLayoutAndHitTesting() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let session = SessionItem(
            id: "sess-goal",
            title: "Native macOS Goal UI",
            projectName: "superspace",
            cwd: "/Users/oskar/superspace",
            backend: "claude",
            status: "idle",
            attention: nil,
            outcome: nil,
            glance: nil,
            lastActivity: 1_760_000_000_000,
            pendingCount: 0
        )
        state.sessions = [session]
        state.activeSessionId = session.id
        let controller = WorkspaceController(state: state)
        controller.openGoalLauncherSheet()
        state.goalLauncherSheet.objectiveText = "Implement Goal Launcher & Flow cards"
        state.goalLauncherSheet.checkCommandText = "swift test -Xswiftc -warnings-as-errors"
        state.goalLauncherSheet.selectVerifyBackend(at: 1) // Auto

        _ = renderer.renderToTexture(state: state, sizePt: CGSize(width: 1440, height: 900), backingScale: 2.0)
        let scene = try XCTUnwrap(renderer.lastScene)

        XCTAssertNotNil(scene.secondaryTextField(.goalObjective))
        XCTAssertNotNil(scene.secondaryTextField(.goalCheckCommand))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .modalSheetAction(.selectGoalTurnBudget(0)) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .modalSheetAction(.selectGoalTurnBudget(1)) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .modalSheetAction(.selectGoalTurnBudget(2)) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .modalSheetAction(.selectGoalVerifyBackend(0)) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .modalSheetAction(.selectGoalVerifyBackend(4)) }))
        XCTAssertTrue(scene.hitRegions.contains(where: { $0.action == .modalSheetAction(.submitGoalLauncher) && $0.isEnabled }))

        // Clicking turn budget / reviewer segments updates state cleanly
        controller.handle(action: .modalSheetAction(.selectGoalTurnBudget(2)))
        XCTAssertEqual(state.goalLauncherSheet.selectedMaxTurns, 20)
        controller.handle(action: .modalSheetAction(.selectGoalVerifyBackend(3)))
        XCTAssertEqual(state.goalLauncherSheet.selectedVerifyBackend, .codex)
    }

    // MARK: - 3B. Astra Audit Hardening Regression Tests

    func testGoalLauncherDraftClearedOnCancelExactSessionMatchAndOversizedCheckRejected() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        state.sessions = [
            SessionItem(id: "sess-first", title: "First thread", projectName: "superspace", cwd: "/tmp", backend: "claude", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 1, pendingCount: 0)
        ]
        // Exact session match (#4): nil activeSessionId must NEVER fall back to sessions.first
        state.activeSessionId = nil
        let controller = WorkspaceController(state: state)
        controller.openGoalLauncherSheet()
        XCTAssertNil(state.goalLauncherSheet.targetSessionId, "Must not fall back to sessions.first when activeSessionId is nil")
        XCTAssertFalse(state.goalLauncherSheet.canSubmit)

        // Exact match with unmatched activeSessionId also returns nil
        state.activeSessionId = "sess-nonexistent"
        controller.openGoalLauncherSheet()
        XCTAssertNil(state.goalLauncherSheet.targetSessionId)

        // Valid active session + oversized checkCommand (> 500 UTF-16 chars) rejected visibly without silent truncation (#5)
        state.activeSessionId = "sess-first"
        controller.openGoalLauncherSheet()
        XCTAssertEqual(state.goalLauncherSheet.targetSessionId, "sess-first")
        let hugeCmd = String(repeating: "a", count: 520)
        state.goalLauncherSheet.objectiveText = "Run verification"
        state.goalLauncherSheet.checkCommandText = hugeCmd
        XCTAssertEqual(state.goalLauncherSheet.checkCommandText.utf16.count, 520, "Draft must never be silently truncated")
        XCTAssertTrue(state.goalLauncherSheet.checkCommandExceedsLimit)
        XCTAssertFalse(state.goalLauncherSheet.canSubmit)
        XCTAssertNotNil(state.goalLauncherSheet.validationBlocker)

        // Dismiss/cancel clears objective, checkCommand, and error state (#2)
        state.goalLauncherSheet.errorMessage = "Transient error"
        controller.dismissActiveOverlay()
        XCTAssertFalse(state.goalLauncherSheet.isOpen)
        XCTAssertEqual(state.goalLauncherSheet.objectiveText, "")
        XCTAssertEqual(state.goalLauncherSheet.checkCommandText, "")
        XCTAssertNil(state.goalLauncherSheet.errorMessage)

        // Closed submit is a safe no-op (#2)
        state.goalLauncherSheet.objectiveText = "Ghost submit"
        controller.submitGoalLauncherSheet()
        XCTAssertFalse(state.goalLauncherSheet.isSubmitting)
        XCTAssertNil(state.goalLauncherSheet.errorMessage)
    }

    func testContinueExtendConcurrencyGuardAndActualBudgetFormatting() throws {
        func makeGoal(status: String, revision: Int, maxTurns: Int) throws -> GoalRecordModel {
            let json = """
            {
              "id": "g-1", "sessionId": "s-1", "spaceId": "main",
              "objective": "Test", "verification": "", "constraints": "",
              "status": "\(status)", "maxTurns": \(maxTurns), "turnsUsed": 5, "maxWallMs": 3600000,
              "verifyRoundsUsed": 0, "maxVerifyRounds": 1, "stagnantTurns": 0,
              "revision": \(revision), "createdBy": "human", "createdAt": 1, "updatedAt": 2, "audits": []
            }
            """
            return try JSONDecoder().decode(GoalRecordModel.self, from: Data(json.utf8))
        }

        // Exact +1 revision on paused/needs_human with shouldChainResume == true chains resume
        let pausedNext = try makeGoal(status: "paused", revision: 4, maxTurns: 15)
        XCTAssertTrue(SuperspaceClient.shouldChainResumeAfterExtend(shouldChainResume: true, expectedRevision: 3, updatedGoal: pausedNext))

        // Concurrent human pause bumped revision to +2: MUST NOT override with resume!
        let concurrentPause = try makeGoal(status: "paused", revision: 5, maxTurns: 15)
        XCTAssertFalse(SuperspaceClient.shouldChainResumeAfterExtend(shouldChainResume: true, expectedRevision: 3, updatedGoal: concurrentPause))

        // Exhausted card (`shouldChainResume == false`): NEVER chains resume
        XCTAssertFalse(SuperspaceClient.shouldChainResumeAfterExtend(shouldChainResume: false, expectedRevision: 3, updatedGoal: pausedNext))

        // Actual host budget formatting reports clamped maxTurns (e.g. 50)
        let clampedGoal = try makeGoal(status: "active", revision: 4, maxTurns: 50)
        XCTAssertEqual(
            SuperspaceClient.formatExtendedTurnsStatus(goal: clampedGoal, requestedAddTurns: 5, resumed: false),
            "Budget extended to 50 turns"
        )
    }

    func testMissingGoalRevisionDisablesMutationsAndFocusProofAndSnoozePreserveMetadata() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)

        // 1. Missing `goalRevision` must emit zero lifecycle mutation hit regions (#8)
        let noRevBlocked = FlowItemModel(
            id: "goal:no-rev",
            kind: .goal,
            sessionId: "sess-1",
            sessionTitle: "Blocked without revision",
            projectName: "superspace",
            revision: "1",
            title: "Goal blocked: Missing revision",
            summary: "Waiting for host refresh.",
            createdAt: 1,
            goalId: "no-rev",
            goalRevision: nil,
            goalStatus: "needs_human",
            goalVerified: false,
            proof: FlowProofRefModel(kind: .artifact, label: "Benchmark", sessionId: "sess-1", artifactId: "art-1", artifactKind: "surface")
        )
        state.companionSlots = [.flow]
        state.flowDisplayMode = .focus
        state.flowSnapshot = FlowSnapshotModel(
            generatedAt: 100,
            focus: noRevBlocked,
            decisions: [noRevBlocked],
            snoozed: [],
            streams: [],
            outcomes: [],
            workingCount: 0,
            needsYouCount: 0,
            openDecisionCount: 0,
            goalsWaitingCount: 1
        )
        state.snapSpaceSlotTransitions()

        _ = renderer.renderToTexture(state: state, sizePt: CGSize(width: 1440, height: 900), backingScale: 2.0)
        let scene = try XCTUnwrap(renderer.lastScene)
        XCTAssertFalse(scene.hitRegions.contains(where: {
            switch $0.action {
            case .resumeFlowGoal, .continueFlowGoal, .stopFlowGoal: return true
            default: return false
            }
        }), "Nil goalRevision must never register lifecycle mutation hit regions")
        // Proof Peek action is preserved in Focus mode (#13)
        XCTAssertTrue(scene.hitRegions.contains(where: {
            if case .peekFlowProof(let p) = $0.action { return p.artifactId == "art-1" }
            return false
        }), "Goal card with item.proof must keep Peek proof action in Focus mode")

        // 2. Optimistic snooze & unsnooze preserves all Goal metadata (#12)
        let richGoal = makeSampleGoalFlowItems()[0]
        state.flowSnapshot = FlowSnapshotModel(
            generatedAt: 200,
            focus: richGoal,
            decisions: [richGoal],
            snoozed: [],
            streams: [],
            outcomes: [],
            workingCount: 0,
            needsYouCount: 0,
            openDecisionCount: 0,
            goalsWaitingCount: 1
        )
        let controller = WorkspaceController(state: state)
        controller.handle(action: .snoozeFlowItem(itemId: richGoal.id, revision: richGoal.revision, durationMs: 900_000))
        let snoozed = try XCTUnwrap(state.flowSnapshot?.snoozed.first)
        XCTAssertEqual(snoozed.goalId, richGoal.goalId)
        XCTAssertEqual(snoozed.goalRevision, richGoal.goalRevision)
        XCTAssertEqual(snoozed.goalStatus, richGoal.goalStatus)
        XCTAssertEqual(snoozed.goalVerified, richGoal.goalVerified)
        XCTAssertEqual(snoozed.goalCheckCommand, richGoal.goalCheckCommand)
        XCTAssertEqual(snoozed.goalAuditVerdict, richGoal.goalAuditVerdict)
        XCTAssertEqual(state.flowSnapshot?.goalsWaitingCount, 0)

        controller.handle(action: .unsnoozeFlowItem(richGoal.id))
        let restored = try XCTUnwrap(state.flowSnapshot?.decisions.first)
        XCTAssertEqual(restored.goalId, richGoal.goalId)
        XCTAssertEqual(restored.goalRevision, richGoal.goalRevision)
        XCTAssertEqual(restored.goalStatus, richGoal.goalStatus)
        XCTAssertEqual(restored.goalVerified, richGoal.goalVerified)
        XCTAssertEqual(restored.goalCheckCommand, richGoal.goalCheckCommand)
        XCTAssertEqual(restored.goalAuditVerdict, richGoal.goalAuditVerdict)
        XCTAssertEqual(state.flowSnapshot?.goalsWaitingCount, 1)
    }

    func testManualWheelScrollPreservedDuringPassiveRenderAndResetOnEdit() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.beginFrame(scale: 2.0, light: 0.0)

        var editor = TextEditorState(text: (1...12).map { "Line \($0) of a long autonomous Goal objective" }.joined(separator: "\n"))
        // Caret is at bottom; simulate wheel scroll up to top
        editor.scrollY = 0
        editor.manualScrollY = true

        let vp = CGRect(x: 0, y: 0, width: 320, height: 60)
        let res1 = TextEditorRenderer.render(
            ctx: ctx, editor: editor, viewportRectPt: vp,
            placeholder: "", placeholderColor: .zero, focused: true, caretBlinkVisible: true
        )
        XCTAssertEqual(res1.clampedScrollY, 0, accuracy: 0.5, "Passive render must preserve manual wheel scrollY")

        // Editing resets manualScrollY so caret becomes visible again
        editor.insertText("!")
        XCTAssertFalse(editor.manualScrollY)
        let res2 = TextEditorRenderer.render(
            ctx: ctx, editor: editor, viewportRectPt: vp,
            placeholder: "", placeholderColor: .zero, focused: true, caretBlinkVisible: true
        )
        XCTAssertGreaterThan(res2.clampedScrollY, 10, "Typing must scroll back to reveal caret")
    }

    func testAutoPresentArtifactRespectsOpenGoalLauncherSheet() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        state.sessions = [
            SessionItem(id: "sess-1", title: "Work", projectName: "superspace", cwd: "/tmp", backend: "claude", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 1, pendingCount: 0)
        ]
        state.activeSessionId = "sess-1"
        state.companionSlots = []
        state.goalLauncherSheet.reset(activeSession: state.sessions[0])
        state.goalLauncherSheet.isOpen = true

        let art = SpaceArtifact(
            id: "art-bg",
            kind: "document",
            title: "Background report",
            content: "# Hello",
            sessionId: "sess-1",
            updatedAt: 100,
            surfacePayload: nil
        )
        state.applySpaceSnapshot([art], autoPresentArtifactId: "art-bg", sourceSessionId: "sess-1")
        XCTAssertTrue(state.companionSlots.isEmpty, "Open Goal Launcher must not be hijacked by background artifacts")
        XCTAssertEqual(state.pendingPeekOffer?.artifactId, "art-bg")
    }

    func testFlowSnapshotDecodesUnknownFutureProofKindGracefully() throws {
        let json = """
        {
          "generatedAt": 1760000120000,
          "decisions": [
            {
              "id": "goal:g1",
              "kind": "goal",
              "sessionId": "sess-1",
              "sessionTitle": "Work",
              "projectName": "superspace",
              "revision": "1",
              "title": "Ship feature",
              "summary": "Ready",
              "createdAt": 1760000110000,
              "workId": "work-1",
              "proof": {
                "kind": "future_proof_v2",
                "label": "Video walkthrough",
                "sessionId": "sess-1"
              }
            }
          ],
          "snoozed": [],
          "streams": [],
          "outcomes": [],
          "workingCount": 0,
          "needsYouCount": 0,
          "openDecisionCount": 0,
          "goalsWaitingCount": 1,
          "workItems": [
            {
              "id": "work-1",
              "spaceId": "default",
              "projectName": "superspace",
              "title": "Ship feature",
              "status": "review",
              "derivedState": "review",
              "needsYouCount": 0,
              "working": false,
              "proofs": [
                { "kind": "future_work_proof", "label": "Benchmark" }
              ],
              "proof": {
                "kind": "future_proof_v3",
                "label": "Trace",
                "sessionId": "sess-1"
              },
              "dependsOn": [],
              "revision": 2,
              "createdAt": 1760000100000,
              "updatedAt": 1760000115000,
              "subItems": [],
              "links": []
            }
          ],
          "unlinkedActiveSessions": [],
          "runningWorkCount": 0
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let snap = try XCTUnwrap(SuperspaceClient.parseFlowSnapshot(data))
        XCTAssertEqual(snap.decisions.count, 1)
        XCTAssertEqual(snap.decisions[0].proof?.kind, .unknown("future_proof_v2"))
        XCTAssertEqual(snap.decisions[0].proof?.kind.rawValue, "future_proof_v2")
        XCTAssertEqual(snap.workItems.count, 1)
        XCTAssertEqual(snap.workItems[0].proof?.kind, .unknown("future_proof_v3"))
        XCTAssertEqual(snap.workItems[0].proofs.first?.kind, "future_work_proof")
    }

    // MARK: - 4. Headless Retina (2x) GPU Screenshot Verification

    func testRenderGoalLauncherAndFlowGoalCardsRetinaScreenshots() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let desktopSize = CGSize(width: 1440, height: 900)
        let outDir = ProcessInfo.processInfo.environment["SUPERSPACE_CAPTURE_GOAL_DIR"]
        if let outDir, !outDir.isEmpty {
            try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        }

        func makeBaseState(light: Bool) -> WorkspaceState {
            let s = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            s.sessions = [
                SessionItem(
                    id: "sess-verified",
                    title: "Fix token refresh & add unit tests",
                    projectName: "superspace",
                    cwd: "/Users/oskar/superspace",
                    backend: "claude",
                    status: "idle",
                    attention: nil,
                    outcome: "Verified by swift test + Codex blind audit",
                    glance: nil,
                    lastActivity: 1_760_000_200_000,
                    pendingCount: 0
                ),
                SessionItem(
                    id: "sess-blocked",
                    title: "Migrate Tailscale pairing endpoint",
                    projectName: "superspace",
                    cwd: "/Users/oskar/superspace",
                    backend: "codex",
                    status: "waiting",
                    attention: nil,
                    outcome: nil,
                    glance: nil,
                    lastActivity: 1_760_000_180_000,
                    pendingCount: 0
                ),
                SessionItem(
                    id: "sess-exhausted",
                    title: "Optimize Kawase blur shader registers",
                    projectName: "superspace",
                    cwd: "/Users/oskar/superspace",
                    backend: "antigravity",
                    status: "idle",
                    attention: nil,
                    outcome: nil,
                    glance: nil,
                    lastActivity: 1_760_000_150_000,
                    pendingCount: 0
                )
            ]
            s.activeSessionId = "sess-verified"
            s.setLightMode(light, immediate: true)
            s.menuBarRevealSpring.snap(to: 0.0)
            s.spaceSummonSpring.snap(to: 1.0)
            s.ambientPillSpring.snap(to: 1.0)
            s.elapsedTime = 4.2
            s.caretBlinkVisible = true
            s.snapSpaceSlotTransitions()
            return s
        }

        let goalItems = makeSampleGoalFlowItems()
        let flowStreams: [FlowStreamModel] = [
            FlowStreamModel(
                sessionId: "sess-worker",
                title: "Web Solid 2 Goal bar parity",
                projectName: "superspace",
                backend: "claude",
                state: .working,
                summary: "Wiring live Goal status pill & Flow cards on the Solid 2 surface.",
                ephemeralStep: "Running npm run typecheck",
                workerCount: 2,
                activeWorkers: 1,
                lastActivity: 1_760_000_190_000
            )
        ]

        let themes: [(suffix: String, light: Bool)] = [("dark", false), ("light", true)]
        for t in themes {
            // 1. Goal Launcher Modal (Dark Obsidian & Light Opal)
            do {
                let s = makeBaseState(light: t.light)
                s.companionSlots = []
                s.goalLauncherSheet.reset(activeSession: s.activeSession)
                s.goalLauncherSheet.isOpen = true
                s.goalLauncherSheet.objectiveText = "Implement native Goal verification loop and verify zero regressions across Dark Obsidian and Light Opal."
                s.goalLauncherSheet.checkCommandText = "swift test -Xswiftc -warnings-as-errors"
                s.goalLauncherSheet.selectTurnBudget(at: 1) // 10 turns
                s.goalLauncherSheet.selectVerifyBackend(at: 1) // Auto
                s.focusTarget = .goalLauncherSheet
                s.snapSpaceSlotTransitions()

                let path = outDir.map { "\($0)/goal-launcher-\(t.suffix).png" }
                let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
                XCTAssertNotNil(tex)
            }

            // 2. Flow Surface with Verified, Blocked, and Budget Reached Goal Cards (Dark Obsidian & Light Opal)
            do {
                let s = makeBaseState(light: t.light)
                s.companionSlots = [.flow]
                s.flowDisplayMode = .overview
                s.flowSnapshot = FlowSnapshotModel(
                    generatedAt: 1_760_000_210_000,
                    focus: goalItems[1],
                    decisions: goalItems,
                    snoozed: [],
                    streams: flowStreams,
                    outcomes: [],
                    workingCount: 1,
                    needsYouCount: 0,
                    openDecisionCount: 0,
                    goalsWaitingCount: goalItems.count,
                    digest: nil
                )
                s.snapSpaceSlotTransitions()

                let path = outDir.map { "\($0)/flow-goal-cards-\(t.suffix).png" }
                let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
                XCTAssertNotNil(tex)
            }
        }
    }
}
