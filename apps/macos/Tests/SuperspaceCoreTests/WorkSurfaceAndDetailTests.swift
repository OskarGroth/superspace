import XCTest
import Metal
@testable import SuperspaceCore

final class WorkSurfaceAndDetailTests: XCTestCase {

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

    // MARK: - Sample Fixture Helpers

    private func makeRichWorkSnapshot() -> FlowSnapshotModel {
        let subDone = FlowWorkItemModel(
            id: "work-sub-atlas",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "work-ready-1",
            title: "Verify glyph atlas alpha premultiplication on Light Opal",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 3,
            shippedAt: 1_760_000_050_000,
            shippedBy: "human",
            createdAt: 1_760_000_010_000,
            updatedAt: 1_760_000_050_000
        )
        let subActive = FlowWorkItemModel(
            id: "work-sub-keys",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "work-ready-1",
            title: "Bind stable workId keyboard grammar (J/K/Space/Return/H/Esc)",
            status: "active",
            derivedState: "review",
            verified: true,
            sessionId: "sess-metal-1",
            revision: 2,
            createdAt: 1_760_000_020_000,
            updatedAt: 1_760_000_090_000
        )

        let readyItem = FlowWorkItemModel(
            id: "work-ready-1",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Half-float shader precision & Light Opal contrast parity",
            description: "Eliminate dark banding across the 4-pass Dual-Kawase blur pyramid while holding crisp monochrome legibility in Light Opal.",
            status: "active",
            derivedState: "review",
            verified: true,
            sessionId: "sess-metal-1",
            delegateThread: "sess-metal-1",
            backend: "codex",
            goalId: "goal-metal-1",
            goalRevision: 4,
            goalStatus: "met",
            goalCheckPassed: true,
            goalCheckCommand: "swift test -Xswiftc -warnings-as-errors",
            goalCheckOutput: "Executed 412 tests, with 0 failures in 1.84s",
            goalAuditVerdict: "approved",
            goalAuditBackend: "claude",
            goalProgress: "Turn 4/10 · verified",
            hasUnlandedWorktree: true,
            worktreePath: "/Users/oskar/superspace/.superspace/worktrees/metal-precision",
            proofs: [
                FlowWorkProofModel(
                    kind: "uncommittedChanges",
                    label: "Shader & Metal pass diff",
                    sessionId: "sess-metal-1",
                    target: "4 files · +128 -42"
                ),
                FlowWorkProofModel(
                    kind: "artifact",
                    label: "Cache invalidation benchmark",
                    sessionId: "sess-sync-2",
                    artifactId: SuperspaceClient.demoComparisonArtifactId,
                    artifactKind: "surface"
                )
            ],
            proof: FlowProofRefModel(
                kind: .diffs,
                label: "Shader diff",
                sessionId: "sess-metal-1"
            ),
            outcomeNote: "All 8 shader passes verified with zero regression; branch ready to fast-forward onto main.",
            revision: 5,
            createdAt: 1_760_000_000_000,
            updatedAt: 1_760_000_118_000,
            subItems: [subDone, subActive],
            links: [
                WorkLinkModel(workId: "work-ready-1", kind: "session", target: "sess-metal-1", role: "builder"),
                WorkLinkModel(workId: "work-ready-1", kind: "worktree", target: "/Users/oskar/superspace/.superspace/worktrees/metal-precision", role: "builder")
            ]
        )

        let blockedItem = FlowWorkItemModel(
            id: "work-blocked-2",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Sync worker cache invalidation strategy",
            description: "Choose between SQLite WAL change-feed and hybrid reconnect ETag polling across 1,400 local sessions.",
            status: "blocked",
            derivedState: "needs_you",
            needsYouCount: 1,
            sessionId: "sess-sync-2",
            delegateThread: "sess-sync-2",
            backend: "claude",
            goalId: "goal-sync-2",
            goalRevision: 2,
            goalStatus: "needs_human",
            goalProgress: "Turn 3/10 · waiting",
            goalCanResume: true,
            proofs: [
                FlowWorkProofModel(
                    kind: "artifact",
                    label: "Cache invalidation benchmark",
                    sessionId: "sess-sync-2",
                    artifactId: SuperspaceClient.demoComparisonArtifactId,
                    artifactKind: "surface"
                )
            ],
            proof: FlowProofRefModel(
                kind: .artifact,
                label: "Benchmark comparison",
                sessionId: "sess-sync-2",
                artifactId: SuperspaceClient.demoComparisonArtifactId,
                artifactKind: "surface"
            ),
            blockedNote: "Waiting on your architecture call between WAL stream and hybrid ETag fallback.",
            revision: 3,
            createdAt: 1_760_000_030_000,
            updatedAt: 1_760_000_120_000
        )

        let runningItem = FlowWorkItemModel(
            id: "work-running-3",
            projectKey: "/Users/oskar/superspace-ios",
            projectName: "superspace-ios",
            title: "Pure-Metal iPhone gesture physics & Dynamic Island clearance",
            status: "active",
            derivedState: "working",
            working: true,
            sessionId: "sess-ios-3",
            delegateThread: "sess-ios-3",
            backend: "antigravity",
            goalId: "goal-ios-3",
            goalRevision: 1,
            goalStatus: "active",
            goalProgress: "Turn 2/10",
            proof: FlowProofRefModel(
                kind: .constellation,
                label: "Agent constellation",
                sessionId: "sess-ios-3"
            ),
            revision: 2,
            createdAt: 1_760_000_040_000,
            updatedAt: 1_760_000_115_000
        )

        let pendingItem = FlowWorkItemModel(
            id: "work-pending-4",
            projectKey: "/Users/oskar/superspace-ios",
            projectName: "superspace-ios",
            title: "Stream live word-level captions in Voice Mode",
            description: "Display calm synchronized live captions underneath the Living Companion Orb during spoken replies.",
            status: "pending",
            derivedState: "pending",
            revision: 1,
            createdAt: 1_760_000_045_000,
            updatedAt: 1_760_000_045_000
        )

        let doneItem = FlowWorkItemModel(
            id: "work-done-5",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Suppress accidental macOS Exposé on 5-finger Space gesture",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 4,
            shippedAt: 1_760_000_010_000,
            shippedBy: "human",
            createdAt: 1_759_999_000_000,
            updatedAt: 1_760_000_010_000
        )

        let unlinked = [
            FlowUnlinkedSessionModel(
                sessionId: "sess-unlinked-1",
                title: "Explore Metal command buffer pooling",
                projectName: "superspace",
                backend: "claude",
                status: "idle",
                lastActivity: 1_760_000_080_000,
                summary: "Benchmarked triple-buffered ring pools on M4 Max."
            )
        ]

        return FlowSnapshotModel(
            generatedAt: 1_760_000_120_000,
            focus: nil,
            decisions: [],
            snoozed: [],
            streams: [],
            outcomes: [],
            workingCount: 1,
            needsYouCount: 1,
            openDecisionCount: 0,
            goalsWaitingCount: 0,
            workItems: [blockedItem, readyItem, runningItem, pendingItem, doneItem],
            unlinkedActiveSessions: unlinked,
            runningWorkCount: 1,
            digest: nil
        )
    }

    // MARK: - 1. Work Client API Payload Encoding & Decoding

    func testWorkClientPayloadEncodingIncludesExpectedRevisionAndOperationId() throws {
        // 1. POST /api/work (Quick Capture + startGoal + createWorktree)
        let createPayload = SuperspaceClient.buildCreateWorkPayload(
            title: "  Ship Work surface  ",
            projectKey: "/Users/oskar/superspace",
            cwd: "/Users/oskar/superspace",
            description: "Proof-first work detail",
            parentId: "work-parent-1",
            startGoal: true,
            createWorktree: true,
            operationId: "op-create-1234"
        )
        let createData = try XCTUnwrap(SuperspaceClient.encodeWorkPayloadJSON(createPayload))
        let createObj = try XCTUnwrap(JSONSerialization.jsonObject(with: createData) as? [String: Any])
        XCTAssertEqual(createObj["title"] as? String, "Ship Work surface")
        XCTAssertEqual(createObj["operationId"] as? String, "op-create-1234")
        XCTAssertEqual(createObj["projectKey"] as? String, "/Users/oskar/superspace")
        XCTAssertEqual(createObj["parentId"] as? String, "work-parent-1")
        XCTAssertEqual(createObj["createWorktree"] as? Bool, true)
        let startGoalObj = try XCTUnwrap(createObj["startGoal"] as? [String: Any])
        XCTAssertEqual(startGoalObj["objective"] as? String, "Ship Work surface")
        XCTAssertEqual(startGoalObj["createWorktree"] as? Bool, true)

        // Auto-generated operationId when omitted
        let autoOpPayload = SuperspaceClient.buildCreateWorkPayload(title: "Quick task")
        let opId = try XCTUnwrap(autoOpPayload["operationId"] as? String)
        XCTAssertTrue(opId.hasPrefix("native-work-create-"))
        XCTAssertGreaterThanOrEqual(opId.count, 20)

        // 2. PATCH /api/work/:id — ALWAYS encodes expectedRevision + operationId + snooze duration
        let nowMs: Double = 1_760_000_000_000
        let patchPayload = SuperspaceClient.buildUpdateWorkPayload(
            status: "done",
            title: "Updated title",
            snoozeUntil: nowMs + 900_000,
            expectedRevision: 7,
            operationId: "op-patch-7",
            nowMs: nowMs
        )
        let patchData = try XCTUnwrap(SuperspaceClient.encodeWorkPayloadJSON(patchPayload))
        let patchObj = try XCTUnwrap(JSONSerialization.jsonObject(with: patchData) as? [String: Any])
        XCTAssertEqual(patchObj["expectedRevision"] as? Int, 7)
        XCTAssertEqual(patchObj["operationId"] as? String, "op-patch-7")
        XCTAssertEqual(patchObj["status"] as? String, "done")
        XCTAssertEqual(patchObj["title"] as? String, "Updated title")
        let snoozeObj = try XCTUnwrap(patchObj["snooze"] as? [String: Any])
        XCTAssertEqual(snoozeObj["durationMs"] as? Int, 900_000)

        // Clear snooze (`snoozeUntil: 0` -> `snooze: false`)
        let unsnoozePayload = SuperspaceClient.buildUpdateWorkPayload(
            snoozeUntil: 0,
            expectedRevision: 8,
            operationId: "op-unsnooze-8"
        )
        XCTAssertEqual(unsnoozePayload["expectedRevision"] as? Int, 8)
        XCTAssertEqual(unsnoozePayload["snooze"] as? Bool, false)

        // 3. POST /api/work/:id/promote-session
        let promotePayload = SuperspaceClient.buildPromoteSessionPayload(title: "Promoted work", operationId: "op-promote-1")
        XCTAssertEqual(promotePayload["title"] as? String, "Promoted work")
        XCTAssertEqual(promotePayload["operationId"] as? String, "op-promote-1")

        // 4. POST /api/work/:id/goal
        let goalPayload = SuperspaceClient.buildLaunchGoalOnWorkPayload(
            objective: "Run full audit",
            checkCommand: "swift test",
            maxTurns: 10,
            verifyBackend: .codex,
            createWorktree: true,
            operationId: "op-goal-99"
        )
        XCTAssertEqual(goalPayload["objective"] as? String, "Run full audit")
        XCTAssertEqual(goalPayload["checkCommand"] as? String, "swift test")
        XCTAssertEqual(goalPayload["maxTurns"] as? Int, 10)
        XCTAssertEqual(goalPayload["verifyBackend"] as? String, "codex")
        XCTAssertEqual(goalPayload["createWorktree"] as? Bool, true)
        XCTAssertEqual(goalPayload["operationId"] as? String, "op-goal-99")
        XCTAssertEqual(goalPayload["clientId"] as? String, "op-goal-99")

        // 5. POST /api/work/:id/archive
        let archivePayload = SuperspaceClient.buildArchiveWorkPayload(expectedRevision: 5, operationId: "op-arch-5")
        XCTAssertEqual(archivePayload["expectedRevision"] as? Int, 5)
        XCTAssertEqual(archivePayload["operationId"] as? String, "op-arch-5")

        // 6. Decode GET /api/work & GET /api/sessions/:id/finish/preview responses
        let workListJSON = Data("""
        {
          "generatedAt": 1760000120000,
          "workItems": [
            { "id": "w-1", "title": "Fix Metal blur", "status": "active", "derivedState": "review", "revision": 3, "verified": true }
          ],
          "unlinkedActiveSessions": [
            { "sessionId": "s-9", "title": "Scratch chat", "projectName": "superspace", "status": "idle", "lastActivity": 1760000100000 }
          ],
          "runningWorkCount": 2
        }
        """.utf8)
        let decodedList = try JSONDecoder().decode(WorkListResponseModel.self, from: workListJSON)
        XCTAssertEqual(decodedList.workItems.count, 1)
        XCTAssertEqual(decodedList.workItems[0].id, "w-1")
        XCTAssertEqual(decodedList.workItems[0].revision, 3)
        XCTAssertEqual(decodedList.unlinkedActiveSessions.count, 1)
        XCTAssertEqual(decodedList.runningWorkCount, 2)

        let finishJSON = Data("""
        {
          "canFastForward": true,
          "baseBranch": "main",
          "baseOid": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "sourceBranch": "superspace/abc123",
          "sourceOid": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "ahead": 2,
          "behind": 0,
          "mainRoot": "/Users/oskar/superspace",
          "mainClean": true,
          "sourceClean": true,
          "commits": [],
          "canRemoveWorktree": true
        }
        """.utf8)
        let decodedFinish = try JSONDecoder().decode(FinishPreviewModel.self, from: finishJSON)
        XCTAssertTrue(decodedFinish.canFastForward)
        XCTAssertEqual(decodedFinish.baseBranch, "main")
        XCTAssertEqual(decodedFinish.ahead, 2)
    }

    // MARK: - 2. Grouping (Status | Project), Collapsed Running Band & Quiet Row Invariants

    func testWorkSurfaceGroupingAndCollapsedRunningBandDefaults() throws {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        let snap = makeRichWorkSnapshot()

        XCTAssertEqual(FlowDisplayMode.now.label, "Now")
        XCTAssertEqual(FlowDisplayMode.work.label, "Milestones")
        XCTAssertTrue(state.collapseRunningWork, "Running work must collapse into a calm band by default")
        XCTAssertFalse(state.workShowDone, "Done work must be hidden by default")
        XCTAssertFalse(state.workUnlinkedSessionsExpanded, "Other active sessions must be collapsed by default")

        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(snap)

        // Default Status grouping: Needs you -> Ready to review -> Up next (Running collapsed, Done hidden)
        let statusLayout = state.buildWorkProjectionLayout(in: snap)
        XCTAssertEqual(statusLayout.groups.map(\.title), ["Needs you", "Ready to review", "Up next"])
        XCTAssertEqual(statusLayout.runningItems.map(\.id), ["work-running-3"])
        XCTAssertTrue(statusLayout.doneItems.isEmpty)

        // Navigable workIds strictly use workIds (never session IDs!) and exclude collapsed running items
        let collapsedIds = state.navigableWorkIds(in: snap)
        XCTAssertEqual(collapsedIds, [
            "work-blocked-2",
            "work-ready-1",
            "work-sub-atlas",
            "work-sub-keys",
            "work-pending-4"
        ])
        XCTAssertFalse(collapsedIds.contains("work-running-3"))
        XCTAssertFalse(collapsedIds.contains("sess-metal-1"))

        // Expanding running band adds work-running-3 to navigable workIds
        controller.handle(action: .workSurfaceAction(.toggleCollapseRunning))
        XCTAssertFalse(state.collapseRunningWork)
        XCTAssertTrue(state.navigableWorkIds(in: snap).contains("work-running-3"))

        // Switching grouping to Project groups cleanly by canonical project name while preserving stable workId selection
        state.selectedWorkId = "work-ready-1"
        controller.handle(action: .workSurfaceAction(.setGrouping(.project)))
        XCTAssertEqual(state.workGroupingMode, .project)
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")
        let projectLayout = state.buildWorkProjectionLayout(in: snap)
        XCTAssertEqual(projectLayout.groups.map(\.title), ["superspace", "superspace-ios"])

        // Toggling Show done surfaces Done items
        controller.handle(action: .workSurfaceAction(.toggleShowDone))
        XCTAssertTrue(state.workShowDone)
        let withDoneLayout = state.buildWorkProjectionLayout(in: snap)
        XCTAssertEqual(withDoneLayout.doneItems.map(\.id), ["work-done-5"])
        XCTAssertTrue(state.navigableWorkIds(in: snap).contains("work-done-5"))

        // Verify quiet status glyphs & single trailing monochrome signals
        XCTAssertTrue(WorkSurfaceView.statusGlyph(for: snap.workItems[0]).isAmber)
        XCTAssertEqual(WorkSurfaceView.statusGlyph(for: snap.workItems[0]).glyph, "●")
        XCTAssertEqual(WorkSurfaceView.trailingSignal(for: snap.workItems[0]), "Waiting")
        XCTAssertEqual(WorkSurfaceView.statusGlyph(for: snap.workItems[1]).glyph, "◎")
        XCTAssertEqual(WorkSurfaceView.trailingSignal(for: snap.workItems[1]), "2 proofs")
        XCTAssertEqual(WorkSurfaceView.statusGlyph(for: snap.workItems[2]).glyph, "◐")
        XCTAssertEqual(WorkSurfaceView.statusGlyph(for: snap.workItems[3]).glyph, "○")
        XCTAssertEqual(WorkSurfaceView.statusGlyph(for: snap.workItems[4]).glyph, "✓")
    }

    // MARK: - 3. Stable workId Keyboard Grammar (J/K/↑/↓, Space Proof Peek, Return Detail, H Snooze, Esc Unwind)

    func testWorkSurfaceKeyboardGrammarAndStableWorkIdNavigation() throws {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        let snap = makeRichWorkSnapshot()

        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(snap)
        XCTAssertEqual(state.selectedWorkId, "work-blocked-2")

        // J / Down steps through stable workIds
        XCTAssertTrue(controller.handleFlowKeyCommand(.nextItem))
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")

        // K / Up steps back cleanly
        XCTAssertTrue(controller.handleFlowKeyCommand(.prevItem))
        XCTAssertEqual(state.selectedWorkId, "work-blocked-2")
        XCTAssertTrue(controller.handleFlowKeyCommand(.nextItem))
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")

        // Space triggers Live 120Hz Proof Peek beside Work; mutating selection & scroll during Peek still restores both on Esc!
        state.flowScrollY = 142
        state.flowMaxScrollY = 600
        XCTAssertTrue(controller.handleFlowKeyCommand(.peekProof))
        XCTAssertEqual(state.companionSlots, [.flow, .diffs])
        XCTAssertEqual(state.flowPeekedSlotKind, .diffs)
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")
        // Mutate both selection and scroll while Peek is open (P2 #13)
        state.selectedWorkId = "work-pending-4"
        state.flowScrollY = 380

        // First Esc dismisses Peek cleanly restoring EXACT pre-Peek selection & scroll!
        XCTAssertTrue(controller.handleFlowKeyCommand(.escape))
        XCTAssertEqual(state.companionSlots, [.flow])
        XCTAssertNil(state.flowPeekedSlotKind)
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")
        XCTAssertEqual(state.flowScrollY, 142, accuracy: 0.1)

        // Return opens full-canvas WorkDetailView for selected workId and saves scroll offset
        XCTAssertTrue(controller.handleFlowKeyCommand(.openThread))
        XCTAssertEqual(state.activeWorkDetailId, "work-ready-1")
        XCTAssertEqual(state.workDetailSavedScrollY, 142, accuracy: 0.1)
        XCTAssertEqual(state.flowScrollY, 0, accuracy: 0.1)
        XCTAssertFalse(state.workDetailExecutionExpanded, "Execution history must default to collapsed")

        // Space inside WorkDetailView also peeks proof; Esc closes Peek first, then next Esc returns to Work list restoring scroll!
        XCTAssertTrue(controller.handleFlowKeyCommand(.peekProof))
        XCTAssertEqual(state.flowPeekedSlotKind, .diffs)
        XCTAssertTrue(controller.handleFlowKeyCommand(.escape))
        XCTAssertNil(state.flowPeekedSlotKind)
        XCTAssertEqual(state.activeWorkDetailId, "work-ready-1")

        XCTAssertTrue(controller.handleFlowKeyCommand(.escape))
        XCTAssertNil(state.activeWorkDetailId)
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")
        XCTAssertEqual(state.flowScrollY, 142, accuracy: 0.1)

        // H snoozes selected actionable work item
        XCTAssertTrue(controller.handleFlowKeyCommand(.snooze))
        XCTAssertTrue(state.composerStatusNote?.contains("Snoozed") == true)

        // Quick Capture typing isolation: J/K/Space/H must NEVER hijack focus or navigate while Quick Capture is focused
        controller.handle(action: .workSurfaceAction(.focusQuickCapture))
        XCTAssertTrue(state.workQuickCaptureFocused)
        let jEvent = KeyEvent(keyCode: 38, characters: "j", charactersIgnoringModifiers: "j")
        let routeRes = KeyEventRouter.route(event: jEvent, controller: controller, scene: nil)
        XCTAssertEqual(routeRes, .interpretTextInput(.secondary(.workQuickCapture)))
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")

        // Esc in empty Quick Capture blurs cleanly
        let escEvent = KeyEvent(keyCode: KeyEventRouter.keyEscape)
        XCTAssertEqual(KeyEventRouter.route(event: escEvent, controller: controller, scene: nil), .handled(resetCaret: false))
        XCTAssertFalse(state.workQuickCaptureFocused)
    }

    // MARK: - 4. WorkDetailView Proof-First Ordering, Header Hygiene & Action Contracts

    func testWorkDetailProofFirstOrderingAndHeaderHygiene() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let snap = makeRichWorkSnapshot()
        let readyItem = snap.workItems[1]
        let blockedItem = snap.workItems[0]
        let pendingItem = snap.workItems[3]

        // Proof-First section ordering invariant
        XCTAssertEqual(WorkDetailView.orderedSections(for: readyItem), [.proof, .subItems, .executionHistory])
        XCTAssertEqual(WorkDetailView.orderedSections(for: blockedItem), [.proof, .blockers, .executionHistory])
        XCTAssertEqual(WorkDetailView.orderedSections(for: pendingItem), [.proof])

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(snap)

        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)

        // 1. Render Milestones list: verify Follow is HIDDEN, Quick Capture is hidden by default until `+` is pressed, & ZERO mutating row buttons exist
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 1000, height: 800), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertFalse(ctx.hitRegions.contains(where: { $0.action == .toggleFollowProof }), "Follow toggle MUST be hidden in calm Tasks header")
        XCTAssertFalse(ctx.secondaryTextFields.contains(where: { $0.id == .workQuickCapture }), "Quick Capture must be hidden by default until `+` or `C` opens it")
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.toggleQuickCaptureOpen) }), "Calm header must expose quiet `+` capture button")
        for hit in ctx.hitRegions {
            if case .workSurfaceAction(let wAct) = hit.action {
                switch wAct {
                case .markWorkDone, .archiveWorkItem, .requestLandWorktree, .confirmLandWorktree:
                    XCTFail("Work list rows must NEVER expose trailing mutating buttons: \(wAct)")
                default:
                    break
                }
            }
        }

        // Opening Quick Capture registers the secondary text field cleanly
        controller.handle(action: .workSurfaceAction(.toggleQuickCaptureOpen))
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 1000, height: 800), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertTrue(ctx.secondaryTextFields.contains(where: { $0.id == .workQuickCapture }), "Quick Capture text field must be registered when unfolded")
        controller.handle(action: .workSurfaceAction(.closeQuickCapture))

        // Verify `Now` stays calm with zero Follow header clutter
        state.flowDisplayMode = .focus
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 1000, height: 800), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertFalse(ctx.hitRegions.contains(where: { $0.action == .toggleFollowProof }), "ADHD-Calm Now header must stay ultra-minimal without Follow pill")

        // 2. Render WorkDetailView for unlanded worktree item: verify Land to Branch, Mark Done (with exact revision), Snooze, Archive
        state.flowDisplayMode = .work
        controller.openWorkDetail(workId: readyItem.id)
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 1000, height: 900), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.closeWorkDetail) }))
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.requestLandWorktree(workId: readyItem.id, sessionId: "sess-metal-1")) }))
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.markWorkDone(workId: readyItem.id, expectedRevision: 5)) }))
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.archiveWorkItem(workId: readyItem.id, expectedRevision: 5)) }))
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.toggleDetailExecutionHistory) }))

        // 3. Pending item opens Goal Launcher pre-bound to workId + worktree
        controller.openWorkDetail(workId: pendingItem.id)
        controller.handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: pendingItem.id, createWorktree: true)))
        XCTAssertTrue(state.goalLauncherSheet.isOpen)
        XCTAssertEqual(state.goalLauncherSheet.targetWorkId, pendingItem.id)
        XCTAssertTrue(state.goalLauncherSheet.targetWorkCreateWorktree)
        XCTAssertEqual(state.goalLauncherSheet.targetSessionBackend, "claude", "Fresh worktree builder backend must default to claude consistently with host")
        XCTAssertEqual(state.goalLauncherSheet.objectiveText, pendingItem.title)
        XCTAssertNil(state.goalLauncherSheet.validationBlocker, "Work-bound Goal Launcher must allow launching without a pre-existing session")
        XCTAssertTrue(state.goalLauncherSheet.canSubmit)
    }

    // MARK: - 5. Audit Regression Coverage (All P1s & Key P2s)

    func testQuickCaptureStableOperationIdRetryUTF16LimitAndSubmittingLock() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work

        // P1 #1: Identical draft retries reuse the exact same operationId
        let op1 = controller.resolveQuickCaptureOperationId(title: "Ship fix", startGoal: true, createWorktree: true, cwd: "/repo")
        let op2 = controller.resolveQuickCaptureOperationId(title: "Ship fix", startGoal: true, createWorktree: true, cwd: "/repo")
        XCTAssertEqual(op1, op2, "Retrying the same Quick Capture draft must reuse the same operationId")

        // Editing draft or toggling mode mints a new operationId
        let op3 = controller.resolveQuickCaptureOperationId(title: "Ship fix v2", startGoal: true, createWorktree: true, cwd: "/repo")
        XCTAssertNotEqual(op1, op3)
        let op4 = controller.resolveQuickCaptureOperationId(title: "Ship fix v2", startGoal: false, createWorktree: false, cwd: "/repo")
        XCTAssertNotEqual(op3, op4)

        // P2 #16: UTF-16 code unit limit (81 astral emoji = 162 UTF-16 units > 160 limit)
        let overUTF16 = String(repeating: "🚀", count: 81)
        XCTAssertEqual(overUTF16.count, 81)
        XCTAssertEqual(overUTF16.utf16.count, 162)
        state.workQuickCaptureText = overUTF16
        XCTAssertTrue(state.workQuickCaptureExceedsUTF16Limit)
        controller.handle(action: .workSurfaceAction(.submitQuickCapture))
        XCTAssertNotNil(state.workQuickCaptureError, "Over-160 UTF-16 title must fail validation with inline error")

        // P1 #8: Submitting state blocks refocusing Quick Capture
        state.workQuickCaptureText = "Valid task"
        state.workQuickCaptureSubmitting = true
        state.workQuickCaptureFocused = false
        controller.focusSecondaryTextField(.workQuickCapture, fromKeyboard: false)
        XCTAssertFalse(state.workQuickCaptureFocused, "Quick Capture must not accept focus while submitting")
    }

    func testShowDoneLiveMergeHostSwitchResetAndUnfinishedChildPromotion() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)

        // P1 #3: Show Done supplements done items without ever freezing live Flow items
        let staleCachedActive = FlowWorkItemModel(id: "w-live", title: "Old title", status: "pending", derivedState: "pending", revision: 1)
        let cachedDone = FlowWorkItemModel(id: "w-done-old", title: "Completed task", status: "done", derivedState: "done", revision: 4)
        let freshLiveActive = FlowWorkItemModel(id: "w-live", title: "Fresh live title", status: "blocked", derivedState: "needs_you", needsYouCount: 1, revision: 3)
        let brandNewItem = FlowWorkItemModel(id: "w-new", title: "Brand new item", status: "active", derivedState: "review", revision: 1)

        state.workShowDone = true
        state.workItemsWithDone = [staleCachedActive, cachedDone]
        let liveSnap = FlowSnapshotModel(generatedAt: 200, workItems: [freshLiveActive, brandNewItem])
        let merged = state.effectiveWorkItems(in: liveSnap)
        XCTAssertEqual(merged.first(where: { $0.id == "w-live" })?.title, "Fresh live title")
        XCTAssertEqual(merged.first(where: { $0.id == "w-live" })?.revision, 3)
        XCTAssertTrue(merged.contains(where: { $0.id == "w-new" }), "New live Flow items must appear immediately when Show Done is ON")
        XCTAssertTrue(merged.contains(where: { $0.id == "w-done-old" }), "Cached done items must still appear when Show Done is ON")

        // P1 #5: Unfinished children under a completed parent are promoted when Show Done is OFF
        let openChild = FlowWorkItemModel(id: "w-child-open", parentId: "w-parent-done", title: "Still open child", status: "active", derivedState: "review", revision: 2)
        let doneChild = FlowWorkItemModel(id: "w-child-done", parentId: "w-parent-done", title: "Done child", status: "done", derivedState: "done", revision: 2)
        let doneParent = FlowWorkItemModel(id: "w-parent-done", title: "Done parent", status: "done", derivedState: "done", revision: 5, subItems: [openChild, doneChild])
        state.workShowDone = false
        let childSnap = FlowSnapshotModel(generatedAt: 300, workItems: [doneParent])
        let layout = state.buildWorkProjectionLayout(in: childSnap)
        XCTAssertTrue(layout.doneItems.isEmpty)
        XCTAssertTrue(layout.groups.flatMap(\.items).contains(where: { $0.id == "w-child-open" }), "Unfinished child of terminal parent must be promoted to top-level")
        XCTAssertFalse(layout.groups.flatMap(\.items).contains(where: { $0.id == "w-child-done" }))

        // P1 #4: Host switch wipes ALL Work state cleanly
        state.workShowDone = true
        state.selectedWorkId = "w-live"
        state.activeWorkDetailId = "w-live"
        state.workQuickCaptureText = "Draft for host A"
        state.workQuickCaptureSubmitting = true
        state.pendingQuickCaptureOperationId = "op-host-a"
        state.workActionInFlightIds.insert("w-live")
        state.workErrorsById["w-live"] = "Error on host A"
        let prevLandGen = state.workLandPreviewRequestGen
        state.resetWorkStateForHostSwitch()
        XCTAssertNil(state.workItemsWithDone)
        XCTAssertFalse(state.workShowDone)
        XCTAssertNil(state.selectedWorkId)
        XCTAssertNil(state.activeWorkDetailId)
        XCTAssertEqual(state.workQuickCaptureText, "")
        XCTAssertFalse(state.workQuickCaptureSubmitting)
        XCTAssertNil(state.pendingQuickCaptureOperationId)
        XCTAssertTrue(state.workActionInFlightIds.isEmpty)
        XCTAssertTrue(state.workErrorsById.isEmpty)
        XCTAssertGreaterThan(state.workLandPreviewRequestGen, prevLandGen)
    }

    func testCommitAndPullRequestProofRoutingComposerBlurFocusRestorationAndNarrowDetailWrap() throws {
        // P1 #6: Commit proofs map to .branchDiffs; PR proofs validate http(s) URLs and never fall through to .diffs
        let commitProof = FlowWorkProofModel(kind: "commits", label: "3 commits ahead", sessionId: "sess-wt-1")
        let mappedCommit = WorkspaceController.proofRef(from: commitProof, fallbackSessionId: nil)
        XCTAssertEqual(mappedCommit?.kind, .branchDiffs)

        let prProof = FlowWorkProofModel(kind: "pullRequest", label: "PR #46", sessionId: "sess-wt-1", target: "https://github.com/OskarGroth/superspace/pull/46")
        let mappedPR = WorkspaceController.proofRef(from: prProof, fallbackSessionId: nil)
        XCTAssertEqual(mappedPR?.kind, .pullRequest)
        XCTAssertEqual(mappedPR?.url, "https://github.com/OskarGroth/superspace/pull/46")

        let badPR = FlowWorkProofModel(kind: "pullRequest", label: "Bad PR", sessionId: "sess-wt-1", target: "javascript:alert(1)")
        XCTAssertNil(WorkspaceController.proofRef(from: badPR, fallbackSessionId: "sess-wt-1"), "Unsafe PR URLs must be rejected and never fall back to working-tree diffs")

        let unknownProof = FlowWorkProofModel(kind: "customUnknown", label: "Other", sessionId: "sess-wt-1")
        XCTAssertNil(WorkspaceController.proofRef(from: unknownProof, fallbackSessionId: "sess-wt-1"))

        // P1 #7: Opening Work Detail releases Composer focus so Return/Esc belong to Work Detail, not Composer draft
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        let snap = makeRichWorkSnapshot()
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(snap)
        state.composerEditor.setText("Unsent draft", selectEnd: true, recordUndo: false)
        controller.setFocus(.composer)
        XCTAssertTrue(state.composerFocused)

        controller.openWorkDetail(workId: "work-ready-1")
        XCTAssertFalse(state.composerFocused, "Opening Work Detail must blur Composer so Esc/Return cannot affect Composer draft")
        XCTAssertEqual(state.composerEditor.text, "Unsent draft")
        let escRes = KeyEventRouter.route(event: KeyEvent(keyCode: KeyEventRouter.keyEscape), controller: controller, scene: nil)
        XCTAssertEqual(escRes, .handled(resetCaret: false))
        XCTAssertNil(state.activeWorkDetailId, "Esc must unwind Work Detail instead of clearing Composer draft")
        XCTAssertEqual(state.composerEditor.text, "Unsent draft")

        // P2 #12: Command Palette focus restoration preserves workQuickCaptureFocused
        controller.focusSecondaryTextField(.workQuickCapture, fromKeyboard: false)
        XCTAssertTrue(state.workQuickCaptureFocused)
        controller.handle(action: .toggleCommandPalette)
        XCTAssertTrue(controller.commandPalette.isOpen)
        XCTAssertFalse(state.workQuickCaptureFocused)
        controller.dismissActiveOverlay()
        XCTAssertTrue(state.workQuickCaptureFocused, "Dismissing Command Palette must restore Quick Capture focus")
        state.workQuickCaptureFocused = false

        // P1 #2: Mutating Work actions are flagged for double-click suppression
        XCTAssertTrue(WorkSurfaceHitAction.markWorkDone(workId: "w1", expectedRevision: 1).isMutatingAction)
        XCTAssertTrue(WorkSurfaceHitAction.reopenWorkItem(workId: "w1", expectedRevision: 1).isMutatingAction)
        XCTAssertTrue(WorkSurfaceHitAction.confirmLandWorktree(workId: "w1", sessionId: "s1").isMutatingAction)
        XCTAssertFalse(WorkSurfaceHitAction.openWorkDetail("w1").isMutatingAction)

        // P2 #15: Builder backend is explicitly serialized in launchGoalOnWorkPayload
        let goalBody = SuperspaceClient.buildLaunchGoalOnWorkPayload(objective: "Ship", backend: "codex", verifyBackend: .claude, createWorktree: true, operationId: "op-b1")
        XCTAssertEqual(goalBody["backend"] as? String, "codex")
        XCTAssertEqual(goalBody["verifyBackend"] as? String, "claude")

        // GPU render checks: P2 #17 (narrow Detail wrap), P2 #18 (large list culling), P2 #14 (J/K auto-scroll), P2 #19 (Brief suppressed in Detail)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)

        // P2 #17 + #19: Narrow 240pt WorkDetailView with blocked item & flowCatchUpExpanded == true
        let snapWithDigest = FlowSnapshotModel(
            generatedAt: 1_760_000_120_000,
            workItems: snap.workItems,
            digest: FlowDigestModel(readyCount: 1, distinctProjects: ["superspace"], highlights: [
                FlowDigestHighlightModel(id: "h1", kind: "ready", sessionId: "s1", projectName: "superspace", title: "Digest", summary: "Summary")
            ], spokenBrief: "Brief")
        )
        state.applyFlowSnapshot(snapWithDigest)
        state.flowCatchUpExpanded = true
        controller.openWorkDetail(workId: "work-blocked-2")
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 240, height: 760), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertFalse(ctx.hitRegions.contains(where: { $0.action == .speakFlowCatchUp }), "Expanded Brief card must NOT render inside WorkDetailView")
        let continueHit = ctx.hitRegions.first(where: {
            if case .continueFlowGoal = $0.action { return true }
            return false
        })
        XCTAssertNotNil(continueHit, "Continue +5 must remain visible and hittable in 240pt narrow WorkDetailView")
        if let rect = continueHit?.rectPt {
            XCTAssertLessThanOrEqual(rect.maxX, 240.0, "Wrapped blocker action must not overflow narrow 240pt container")
        }
        controller.closeWorkDetail()

        // P2 #18 + #14: Large 120-item Work list culls offscreen glyphs while recording all 120 row frames for J/K auto-reveal
        let manyItems: [FlowWorkItemModel] = (0..<120).map { idx in
            FlowWorkItemModel(id: "w-bulk-\(idx)", projectName: "superspace", title: "Work item number \(idx) with enough text to shape glyphs", status: "pending", derivedState: "pending", revision: 1)
        }
        let bulkSnap = FlowSnapshotModel(generatedAt: 1_760_000_500_000, workItems: manyItems)
        state.applyFlowSnapshot(bulkSnap)
        state.flowCatchUpExpanded = false
        state.flowScrollY = 0
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        let maxScroll = FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 800, height: 500), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        state.flowMaxScrollY = maxScroll
        XCTAssertEqual(state.workRowFramesById.count, 120, "All 120 row Y spans must be recorded for auto-reveal scrolling")
        let emittedAXRows = ctx.axStaticTexts.filter { $0.id.hasPrefix("work:row:") }.count
        XCTAssertLessThan(emittedAXRows, 25, "Viewport culling must skip offscreen Work rows before glyph & AX emission")

        // Jumping to offscreen bottom row via J/K auto-scrolls the Flow viewport to reveal it
        state.selectedWorkId = "w-bulk-0"
        XCTAssertTrue(controller.handleFlowKeyCommand(.prevItem)) // wraps to w-bulk-119 at bottom!
        XCTAssertEqual(state.selectedWorkId, "w-bulk-119")
        XCTAssertGreaterThan(state.flowScrollY, 1000, "J/K selecting an offscreen bottom row must auto-scroll viewport to reveal it")
    }

    // MARK: - 5. Headless Retina (2x, 2880x1800) Metal GPU Screenshot Verification (Dark Obsidian & Light Opal)

    func testWorkSurfaceAndDetailHeadlessRetinaMetalScreenshots() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available for offscreen screenshot capture")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let desktopSize = CGSize(width: 1440, height: 900) // 2x -> 2880x1800 Retina!
        let outDir = ProcessInfo.processInfo.environment["SUPERSPACE_WORK_SCREENSHOT_DIR"]
        if let outDir {
            try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        }

        let snap = makeRichWorkSnapshot()

        func makeBaseState(light: Bool) -> WorkspaceState {
            let s = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            s.connected = true
            s.sessions = [
                SessionItem(id: "sess-metal-1", title: "Half-float shader precision", projectName: "superspace", cwd: "/Users/oskar/superspace", backend: "codex", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: 1_760_000_118_000, pendingCount: 0),
                SessionItem(id: "sess-sync-2", title: "Sync worker cache invalidation", projectName: "superspace", cwd: "/Users/oskar/superspace", backend: "claude", status: "waiting", attention: "question", outcome: nil, glance: nil, lastActivity: 1_760_000_120_000, pendingCount: 1),
                SessionItem(id: "sess-ios-3", title: "Pure-Metal iPhone gesture physics", projectName: "superspace-ios", cwd: "/Users/oskar/superspace-ios", backend: "antigravity", status: "working", attention: nil, outcome: nil, glance: nil, lastActivity: 1_760_000_115_000, pendingCount: 0)
            ]
            s.activeSessionId = "sess-metal-1"
            s.setLightMode(light, immediate: true)
            s.menuBarRevealSpring.snap(to: 0.0)
            s.spaceSummonSpring.snap(to: 1.0)
            s.ambientPillSpring.snap(to: 1.0)
            s.elapsedTime = 4.2
            s.caretBlinkVisible = true
            s.companionSlots = [.flow]
            s.flowDisplayMode = .work
            s.applyFlowSnapshot(snap)
            s.snapSpaceSlotTransitions()
            return s
        }

        let themes: [(suffix: String, light: Bool)] = [("dark", false), ("light", true)]
        for t in themes {
            // 1. Flow: Work list (Ready to Review, Blocked/Needs you, Sub-items, Collapsed Running band, Quick Capture, Other Active Sessions)
            do {
                let s = makeBaseState(light: t.light)
                s.selectedWorkId = "work-ready-1"
                s.collapseRunningWork = true
                s.workUnlinkedSessionsExpanded = false
                s.snapSpaceSlotTransitions()

                let path = outDir.map { "\($0)/macos-work-list-\(t.suffix).png" }
                let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
                XCTAssertNotNil(tex)
                XCTAssertEqual(tex?.width, 2880)
                XCTAssertEqual(tex?.height, 1800)
            }

            // 2. Full-canvas Proof-First WorkDetailView (Verified check + audit receipt, Proofs, Land/Mark Done/Snooze/Archive, Sub-items, Collapsed Execution History)
            do {
                let s = makeBaseState(light: t.light)
                s.activeWorkDetailId = "work-ready-1"
                s.workDetailExecutionExpanded = false
                s.snapSpaceSlotTransitions()

                let path = outDir.map { "\($0)/macos-work-detail-\(t.suffix).png" }
                let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
                XCTAssertNotNil(tex)
                XCTAssertEqual(tex?.width, 2880)
                XCTAssertEqual(tex?.height, 1800)
            }
        }
    }

    // MARK: - Pass-2 P1 Audit Regressions

    func testSpacePeekPrioritizesTypedCommitAndUnlandedWorktreeProofsOverGenericDiffs() {
        // 1. Host sends generic `proof: .diffs` alongside typed `commits` proof on a clean worktree.
        // Space Peek MUST resolve to `.branchDiffs` so committed changes do not appear empty!
        let itemWithCommitAndGenericDiff = FlowWorkItemModel(
            id: "w-commit-peek",
            projectName: "superspace",
            title: "Committed worktree branch",
            status: "review",
            derivedState: "review",
            sessionId: "sess-wt-1",
            hasUnlandedWorktree: true,
            proofs: [
                FlowWorkProofModel(kind: "commits", label: "Worktree branch", sessionId: "sess-wt-1", target: "/tmp/wt-1")
            ],
            proof: FlowProofRefModel(kind: .diffs, label: "Changes", sessionId: "sess-wt-1")
        )
        let resolved1 = WorkspaceController.primaryProofRef(for: itemWithCommitAndGenericDiff)
        XCTAssertEqual(resolved1?.kind, .branchDiffs)
        XCTAssertEqual(resolved1?.sessionId, "sess-wt-1")

        // 2. Host sends generic `proof: .diffs` with `hasUnlandedWorktree == true` and no `uncommittedChanges` proof.
        let itemUnlandedCleanWorktree = FlowWorkItemModel(
            id: "w-unlanded-clean",
            projectName: "superspace",
            title: "Clean unlanded worktree",
            status: "review",
            derivedState: "review",
            sessionId: "sess-wt-2",
            hasUnlandedWorktree: true,
            proofs: [],
            proof: FlowProofRefModel(kind: .diffs, label: "Changes", sessionId: "sess-wt-2")
        )
        let resolved2 = WorkspaceController.primaryProofRef(for: itemUnlandedCleanWorktree)
        XCTAssertEqual(resolved2?.kind, .branchDiffs)
        XCTAssertEqual(resolved2?.sessionId, "sess-wt-2")

        // 3. Rich non-diff `item.proof` (e.g. `.artifact`) remains highest priority.
        let itemWithArtifact = FlowWorkItemModel(
            id: "w-artifact",
            projectName: "superspace",
            title: "Interactive artifact",
            status: "review",
            derivedState: "review",
            sessionId: "sess-art-1",
            proofs: [
                FlowWorkProofModel(kind: "commits", label: "Worktree branch", sessionId: "sess-art-1")
            ],
            proof: FlowProofRefModel(kind: .artifact, label: "Spec", sessionId: "sess-art-1", artifactId: "art-9", artifactKind: "doc")
        )
        XCTAssertEqual(WorkspaceController.primaryProofRef(for: itemWithArtifact)?.kind, .artifact)

        // 4. Plain dirty working tree with `uncommittedChanges` only still peeks `.diffs`.
        let itemDirtyOnly = FlowWorkItemModel(
            id: "w-dirty-only",
            projectName: "superspace",
            title: "Uncommitted WIP",
            status: "active",
            derivedState: "active",
            sessionId: "sess-dirty-1",
            hasUnlandedWorktree: nil,
            proofs: [
                FlowWorkProofModel(kind: "uncommittedChanges", label: "Uncommitted changes", sessionId: "sess-dirty-1")
            ],
            proof: FlowProofRefModel(kind: .diffs, label: "Changes", sessionId: "sess-dirty-1")
        )
        XCTAssertEqual(WorkspaceController.primaryProofRef(for: itemDirtyOnly)?.kind, .diffs)
    }

    func testSessionDiffSourceAndRequestGenerationRejectStaleResponses() throws {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let client = try SuperspaceClient(baseURL: URL(string: "http://127.0.0.1:4317")!, stateDir: nil, state: state, offlineOnly: true)
        state.activeSessionId = "sess-race-1"

        // Issue a working-tree fetch, then immediately supersede it with a branch diff fetch (same race as Space Peek).
        client.fetchChanges(sessionId: "sess-race-1")
        let workingTreeGen = state.sessionChangesRequestGen
        XCTAssertEqual(state.sessionChangesSource, .workingTree)
        XCTAssertGreaterThan(workingTreeGen, 0)

        client.fetchBranchDiff(sessionId: "sess-race-1")
        let branchGen = state.sessionChangesRequestGen
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertGreaterThan(branchGen, workingTreeGen)

        // Late working-tree response MUST be rejected; current branch response MUST be accepted.
        XCTAssertFalse(state.shouldApplySessionChangesResponse(sessionId: "sess-race-1", source: .workingTree, requestGen: workingTreeGen))
        XCTAssertFalse(state.shouldApplySessionChangesResponse(sessionId: "sess-race-1", source: .workingTree, requestGen: branchGen))
        XCTAssertTrue(state.shouldApplySessionChangesResponse(sessionId: "sess-race-1", source: .branch, requestGen: branchGen))
        XCTAssertFalse(state.shouldApplySessionChangesResponse(sessionId: "sess-other", source: .branch, requestGen: branchGen))

        // Host switch resets source to `.workingTree` and invalidates prior generation.
        state.resetWorkStateForHostSwitch()
        XCTAssertEqual(state.sessionChangesSource, .workingTree)
        XCTAssertGreaterThan(state.sessionChangesRequestGen, branchGen)
        XCTAssertFalse(state.shouldApplySessionChangesResponse(sessionId: "sess-race-1", source: .branch, requestGen: branchGen))
    }

    func testBranchDiffLazyFileURLAndActiveDiffSourceRouting() throws {
        let base = URL(string: "http://127.0.0.1:4317")!
        let fullBranchURL = SuperspaceClient.branchDiffURL(baseURL: base, sessionId: "sess/1")
        XCTAssertEqual(fullBranchURL?.absoluteString, "http://127.0.0.1:4317/api/sessions/sess%2F1/branch")

        let fileBranchURL = SuperspaceClient.branchDiffURL(baseURL: base, sessionId: "sess-1", file: "Sources/App.swift")
        XCTAssertEqual(fileBranchURL?.path, "/api/sessions/sess-1/branch")
        let comps = fileBranchURL.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        XCTAssertEqual(comps?.queryItems?.first(where: { $0.name == "file" })?.value, "Sources/App.swift")

        // When viewing a branch diff, lazy hunk loads (`selectDiffFile`, `stepDiffHunk`, `jumpToNextUnreviewedDiffFile`)
        // and `refreshDiffs` MUST stay on `.branch` rather than calling `/changes` and switching to `.workingTree`.
        let state = WorkspaceState(hostURL: base)
        let client = try SuperspaceClient(baseURL: base, stateDir: nil, state: state, offlineOnly: true)
        let controller = WorkspaceController(state: state, client: client)
        state.activeSessionId = "sess-branch-lazy"
        state.companionSlots = [.diffs]
        client.fetchBranchDiff(sessionId: "sess-branch-lazy")
        XCTAssertEqual(state.sessionChangesSource, .branch)
        let loadedBranchChanges = SessionChangesModel(
            git: true,
            branch: "feat/work vs main",
            files: [
                ChangedFileModel(
                    path: "Sources/A.swift",
                    oldPath: nil,
                    status: "M",
                    hunks: [
                        DiffHunkModel(oldStart: 1, oldLines: 2, newStart: 1, newLines: 3, lines: ["+hello"])
                    ],
                    added: 10,
                    removed: 2,
                    binary: false,
                    tier: "inline"
                ),
                ChangedFileModel(
                    path: "Sources/B.swift",
                    oldPath: nil,
                    status: "M",
                    hunks: [],
                    added: 800,
                    removed: 100,
                    binary: false,
                    tier: "on-demand"
                )
            ],
            note: nil
        )
        client.applyFetchedSessionChangesOnMain(
            loadedBranchChanges,
            sessionId: "sess-branch-lazy",
            file: nil,
            source: .branch,
            requestGen: state.sessionChangesRequestGen,
            hostGen: client.currentHostSwitchGen
        )
        XCTAssertEqual(state.sessionChangesLoadedSource, .branch)
        state.selectedDiffFilePath = "Sources/A.swift"

        // 1. Selecting an on-demand file with empty hunks routes to branch diff (`.branch`), NOT `.workingTree`.
        let genBeforeSelect = state.sessionChangesRequestGen
        controller.handle(action: .selectDiffFile("Sources/B.swift"))
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertGreaterThan(state.sessionChangesRequestGen, genBeforeSelect)

        // 2. Refreshing diffs while on branch diff keeps `.branch`.
        let genBeforeRefresh = state.sessionChangesRequestGen
        controller.handle(action: .refreshDiffs)
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertGreaterThan(state.sessionChangesRequestGen, genBeforeRefresh)

        // 3. Stepping into an on-demand file via `stepDiffHunk` keeps `.branch`.
        state.selectedDiffFilePath = "Sources/A.swift"
        state.activeDiffHunkIndex = 0
        let genBeforeStep = state.sessionChangesRequestGen
        XCTAssertTrue(controller.stepDiffHunk(direction: 1))
        XCTAssertEqual(state.selectedDiffFilePath, "Sources/B.swift")
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertGreaterThan(state.sessionChangesRequestGen, genBeforeStep)

        // 4. Jumping to next unreviewed file with empty hunks keeps `.branch`.
        state.selectedDiffFilePath = "Sources/A.swift"
        let genBeforeJump = state.sessionChangesRequestGen
        XCTAssertTrue(controller.jumpToNextUnreviewedDiffFile())
        XCTAssertEqual(state.selectedDiffFilePath, "Sources/B.swift")
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertGreaterThan(state.sessionChangesRequestGen, genBeforeJump)
    }

    func testEscapeDuringQuickCaptureSubmissionPreservesDraftAndRetryOperationId() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.activeWorkDetailId = nil
        state.workQuickCaptureFocused = true
        state.workQuickCaptureText = "Ship Pass-2 branch diff guard"
        state.pendingQuickCaptureOperationId = "op-stable-retry-123"
        state.pendingQuickCaptureSignature = "sig-stable-retry-123"
        state.workQuickCaptureSubmitting = true

        let escEvent = KeyEvent(keyCode: 53)
        let result = KeyEventRouter.route(event: escEvent, controller: controller, scene: nil)
        if case .handled = result {
            // Expected
        } else {
            XCTFail("Expected Escape during Quick Capture submission to be handled")
        }

        // Draft and retry operationId MUST stay intact so retry after a lost response reuses host idempotency.
        XCTAssertEqual(state.workQuickCaptureText, "Ship Pass-2 branch diff guard")
        XCTAssertEqual(state.pendingQuickCaptureOperationId, "op-stable-retry-123")
        XCTAssertEqual(state.pendingQuickCaptureSignature, "sig-stable-retry-123")
        XCTAssertFalse(state.workQuickCaptureFocused)

        // Toggling Goal / Worktree chips while submitting is also blocked so retry operationId is preserved.
        controller.handle(action: .workSurfaceAction(.toggleQuickCaptureStartGoal))
        controller.handle(action: .workSurfaceAction(.toggleQuickCaptureWorktree))
        XCTAssertFalse(state.workQuickCaptureStartGoal)
        XCTAssertFalse(state.workQuickCaptureCreateWorktree)
        XCTAssertEqual(state.pendingQuickCaptureOperationId, "op-stable-retry-123")
    }

    // MARK: - Pass-3 P1 Audit Regressions

    func testSwitchingDiffSourceClearsStaleChangesAndBlocksMismatchedSingleFileMerge() throws {
        let base = URL(string: "http://127.0.0.1:4317")!
        let state = WorkspaceState(hostURL: base)
        let client = try SuperspaceClient(baseURL: base, stateDir: nil, state: state, offlineOnly: true)
        state.activeSessionId = "sess-mix-1"

        // 1. Load a full working-tree diff first.
        client.fetchChanges(sessionId: "sess-mix-1")
        let wtGen = state.sessionChangesRequestGen
        let wtChanges = SessionChangesModel(
            git: true,
            branch: "main",
            files: [
                ChangedFileModel(path: "Sources/Dirty.swift", oldPath: nil, status: "M", hunks: [], added: 600, removed: 10, binary: false, tier: "on-demand")
            ],
            note: nil
        )
        client.applyFetchedSessionChangesOnMain(
            wtChanges,
            sessionId: "sess-mix-1",
            file: nil,
            source: .workingTree,
            requestGen: wtGen,
            hostGen: client.currentHostSwitchGen
        )
        XCTAssertEqual(state.sessionChangesLoadedSource, .workingTree)
        XCTAssertEqual(state.selectedDiffFilePath, "Sources/Dirty.swift")
        XCTAssertEqual(state.sessionChanges?.files.count, 1)

        // 2. Switching to a full branch diff immediately clears stale working-tree changes & selection.
        client.fetchBranchDiff(sessionId: "sess-mix-1")
        let branchFullGen = state.sessionChangesRequestGen
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertNil(state.sessionChanges)
        XCTAssertNil(state.sessionChangesLoadedSource)
        XCTAssertNil(state.selectedDiffFilePath)

        // 3. A single-file lazy fetch issued while the full branch fetch is still pending MUST NOT
        // supersede the pending full fetch generation.
        client.fetchBranchDiff(sessionId: "sess-mix-1", file: "Sources/Dirty.swift")
        XCTAssertEqual(state.sessionChangesRequestGen, branchFullGen)

        // 4. Even if working-tree changes were somehow still present, a single-file `.branch` response
        // MUST NOT merge into `.workingTree` files.
        state.sessionChanges = wtChanges
        state.sessionChangesLoadedSource = .workingTree
        let singleFileBranchPayload = SessionChangesModel(
            git: true,
            branch: "feat vs main",
            files: [
                ChangedFileModel(
                    path: "Sources/Dirty.swift",
                    oldPath: nil,
                    status: "M",
                    hunks: [DiffHunkModel(oldStart: 1, oldLines: 1, newStart: 1, newLines: 2, lines: ["+branch line"])],
                    added: 1,
                    removed: 0,
                    binary: false,
                    tier: "inline"
                )
            ],
            note: nil
        )
        client.applyFetchedSessionChangesOnMain(
            singleFileBranchPayload,
            sessionId: "sess-mix-1",
            file: "Sources/Dirty.swift",
            source: .branch,
            requestGen: branchFullGen,
            hostGen: client.currentHostSwitchGen
        )
        XCTAssertTrue(state.sessionChanges?.files.first?.hunks.isEmpty == true, "Single-file branch payload must never merge into working-tree files")
    }

    func testDirtyWorktreePrioritizesUncommittedChangesOverZeroCommitBranchProof() {
        // Host emits `commits` for any linked worktree even with 0 commits ahead.
        // When `uncommittedChanges` is also present, Space Peek MUST route to `.diffs` so uncommitted edits are visible!
        let dirtyWorktreeItem = FlowWorkItemModel(
            id: "w-dirty-wt",
            projectName: "superspace",
            title: "Dirty linked worktree (0 commits ahead)",
            status: "active",
            derivedState: "active",
            sessionId: "sess-dirty-wt",
            hasUnlandedWorktree: true,
            proofs: [
                FlowWorkProofModel(kind: "commits", label: "Worktree branch", sessionId: "sess-dirty-wt", target: "/tmp/wt-dirty"),
                FlowWorkProofModel(kind: "uncommittedChanges", label: "Uncommitted changes", sessionId: "sess-dirty-wt")
            ],
            proof: FlowProofRefModel(kind: .diffs, label: "Changes", sessionId: "sess-dirty-wt")
        )
        let resolvedDirty = WorkspaceController.primaryProofRef(for: dirtyWorktreeItem)
        XCTAssertEqual(resolvedDirty?.kind, .diffs)
        XCTAssertEqual(resolvedDirty?.sessionId, "sess-dirty-wt")

        // Once committed (clean working tree, no `uncommittedChanges`), Space Peek routes to `.branchDiffs`.
        let cleanCommittedWorktreeItem = FlowWorkItemModel(
            id: "w-clean-wt",
            projectName: "superspace",
            title: "Clean committed linked worktree",
            status: "review",
            derivedState: "review",
            sessionId: "sess-clean-wt",
            hasUnlandedWorktree: true,
            proofs: [
                FlowWorkProofModel(kind: "commits", label: "Worktree branch", sessionId: "sess-clean-wt", target: "/tmp/wt-clean")
            ],
            proof: FlowProofRefModel(kind: .diffs, label: "Changes", sessionId: "sess-clean-wt")
        )
        let resolvedClean = WorkspaceController.primaryProofRef(for: cleanCommittedWorktreeItem)
        XCTAssertEqual(resolvedClean?.kind, .branchDiffs)
        XCTAssertEqual(resolvedClean?.sessionId, "sess-clean-wt")
    }

    func testStaleCheckpointRevertDoesNotInvalidateNewSessionsActiveBranchDiff() throws {
        let base = URL(string: "http://127.0.0.1:4317")!
        let state = WorkspaceState(hostURL: base)
        let client = try SuperspaceClient(baseURL: base, stateDir: nil, state: state, offlineOnly: true)
        let initialHostGen = client.currentHostSwitchGen

        // User switched to `sess-new` and opened a branch diff while `sess-old` revert was in flight.
        state.activeSessionId = "sess-new"
        client.fetchBranchDiff(sessionId: "sess-new")
        let newSessionBranchGen = state.sessionChangesRequestGen
        XCTAssertEqual(state.sessionChangesSource, .branch)

        // Stale revert completion for `sess-old` MUST NOT invalidate `sess-new`'s branch diff or reset its source.
        client.refreshAfterCheckpointRevertOnMain(sessionId: "sess-old", expectedHostGen: initialHostGen)
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertEqual(state.sessionChangesRequestGen, newSessionBranchGen)

        // Stale host generation MUST also be ignored even for the same session ID.
        client.refreshAfterCheckpointRevertOnMain(sessionId: "sess-new", expectedHostGen: initialHostGen &+ 99)
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertEqual(state.sessionChangesRequestGen, newSessionBranchGen)

        // Matching active session + host generation refreshes while preserving `.branch` source!
        client.refreshAfterCheckpointRevertOnMain(sessionId: "sess-new", expectedHostGen: initialHostGen)
        XCTAssertEqual(state.sessionChangesSource, .branch)
        XCTAssertGreaterThan(state.sessionChangesRequestGen, newSessionBranchGen)
    }

    // MARK: - 6. Wave 2B Touch-First Compact Phone (iOS) Work Surface & Remote Proof Fallbacks

    func testCompactPhoneWorkListTouchTargetsZeroTrailingButtonsAndNoKeycaps() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        state.supportsLocalDesktopPreviews = false
        state.isCompactPhoneLayout = true
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.workQuickCaptureOpen = true
        state.workQuickCaptureFocused = true
        state.workQuickCaptureText = "Ship iOS Work polish"

        let snap = makeRichWorkSnapshot()
        state.applyFlowSnapshot(snap)

        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)

        // Portrait 390pt compact iPhone layout
        let portraitRect = CGRect(x: 0, y: 0, width: 390, height: 760)
        ctx.beginFrame(scale: 3.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: portraitRect,
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: true
        )

        // 1. Borderless `Now | Milestones` header hit targets >= 44pt & non-overlapping
        let focusTab = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .setFlowDisplayMode(.focus) }))
        let workTab = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .setFlowDisplayMode(.work) }))
        XCTAssertGreaterThanOrEqual(focusTab.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(workTab.rectPt.height, 44.0)
        XCTAssertFalse(focusTab.rectPt.intersects(workTab.rectPt))
        XCTAssertLessThanOrEqual(workTab.rectPt.maxX, 390.0)

        // 2. ZERO `[Status | Project]` pill bar & ZERO header `Show done` switch; quiet bottom `Completed · N ▸` disclosure >= 44pt!
        XCTAssertFalse(ctx.hitRegions.contains(where: {
            if case .workSurfaceAction(.setGrouping) = $0.action { return true }
            return false
        }), "Status | Project segmented pill bar must be eliminated in calm Tasks redesign")
        let showDoneToggle = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.toggleShowDone) }))
        XCTAssertGreaterThanOrEqual(showDoneToggle.rectPt.height, 44.0)
        XCTAssertLessThanOrEqual(showDoneToggle.rectPt.maxX, 390.0)

        // 3. Quick Capture well + Add + `Run as Goal` + `Worktree` pills >= 44pt touch targets
        let qcWell = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.focusQuickCapture) }))
        let qcAdd = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.submitQuickCapture) }))
        let qcGoal = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.toggleQuickCaptureStartGoal) }))
        let qcWt = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.toggleQuickCaptureWorktree) }))
        XCTAssertGreaterThanOrEqual(qcWell.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(qcAdd.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(qcGoal.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(qcWt.rectPt.height, 44.0)
        XCTAssertFalse(qcGoal.rectPt.intersects(qcWt.rectPt))
        XCTAssertLessThanOrEqual(qcWt.rectPt.maxX, 390.0)

        // 4. Compact Work rows >= 52pt tall, ZERO trailing mutating buttons, ZERO overlapping trailing Peek targets!
        let rowHits = ctx.hitRegions.filter {
            if case .workSurfaceAction(.openWorkDetail) = $0.action { return true }
            return false
        }
        XCTAssertGreaterThanOrEqual(rowHits.count, 3)
        for rowHit in rowHits {
            XCTAssertGreaterThanOrEqual(rowHit.rectPt.height, 52.0, "Every compact iOS Work row must be >= 52pt tall")
            XCTAssertLessThanOrEqual(rowHit.rectPt.maxX, 390.0)
        }
        for hit in ctx.hitRegions {
            if case .peekFlowProof = hit.action {
                XCTFail("Compact iOS Work rows must NOT register competing trailing Peek hit regions over 390pt rows")
            }
            if case .workSurfaceAction(let wAct) = hit.action {
                switch wAct {
                case .markWorkDone, .archiveWorkItem, .requestLandWorktree, .confirmLandWorktree, .snoozeWorkItem:
                    XCTFail("Compact iOS Work rows must NEVER render trailing mutating button clusters: \(wAct)")
                default:
                    break
                }
            }
        }

        // 5. Quiet bottom `Completed · N ▸` disclosure >= 44pt, and NO leaked `Other active sessions` footer in Milestones
        let completedBand = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.toggleShowDone) }))
        XCTAssertGreaterThanOrEqual(completedBand.rectPt.height, 44.0)
        XCTAssertNil(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.toggleUnlinkedSessions) }),
                     "Milestones must end cleanly at Completed · N without leaking Other active sessions footer")

        // 6. Zero desktop shortcut keycap hints on compact iOS
        let forbiddenKeycaps = ["⌘", "[J]", "[K]", "[Space]", "↵", "⎋"]
        for ax in ctx.axStaticTexts {
            for keycap in forbiddenKeycaps {
                XCTAssertFalse(ax.text.contains(keycap), "Compact iOS must never show desktop keycap hint \(keycap) in \(ax.text)")
            }
        }

        // 7. Landscape iPhone (W=640, H=390, supportsLocalDesktopPreviews=false) retains >= 44pt touch targets
        state.isCompactPhoneLayout = false
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 3.0, light: 1.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 640, height: 390),
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: false
        )
        let landscapeFocus = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .setFlowDisplayMode(.focus) }))
        let landscapeMilestones = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .setFlowDisplayMode(.milestones) }))
        XCTAssertGreaterThanOrEqual(landscapeFocus.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(landscapeMilestones.rectPt.height, 44.0)

        // 8. Relative time helper sanity
        XCTAssertEqual(WorkSurfaceView.formatCompactRelativeTime(updatedAtMs: 1_760_000_110_000, referenceNowMs: 1_760_000_120_000), "now")
        XCTAssertEqual(WorkSurfaceView.formatCompactRelativeTime(updatedAtMs: 1_760_000_000_000, referenceNowMs: 1_760_000_120_000), "2m")
        XCTAssertEqual(WorkSurfaceView.formatCompactRelativeTime(updatedAtMs: 1_760_000_000_000, referenceNowMs: 1_760_007_200_000), "2h")
        XCTAssertEqual(WorkSurfaceView.formatCompactRelativeTime(updatedAtMs: 1_760_000_000_000, referenceNowMs: 1_760_259_200_000), "3d")
    }

    func testCompactPhoneWorkDetailTouchTargetsRemoteProofFallbacksAndZeroKeycaps() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        state.supportsLocalDesktopPreviews = false
        state.isCompactPhoneLayout = true
        let controller = WorkspaceController(state: state)

        let sub1 = FlowWorkItemModel(
            id: "w-ios-sub-1",
            projectName: "superspace",
            parentId: "w-ios-detail",
            title: "Verify remote PR link scheme guard",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 2
        )
        let detailItem = FlowWorkItemModel(
            id: "w-ios-detail",
            projectName: "superspace",
            title: "Ship Pure-Metal iOS Work surface with remote-friendly proofs",
            description: "Ensure Mac-only live previews show a calm Available on Mac state while diffs, PRs, and artifacts stay actionable.",
            status: "blocked",
            derivedState: "needs_you",
            verified: true,
            needsYouCount: 1,
            sessionId: "sess-ios-detail",
            backend: "codex",
            goalId: "goal-ios-detail",
            goalRevision: 3,
            goalStatus: "needs_human",
            goalCheckPassed: true,
            goalCheckCommand: "swift test -Xswiftc -warnings-as-errors",
            goalCheckOutput: "Executed 420 tests, 0 failures",
            goalAuditVerdict: "approved",
            goalAuditBackend: "claude",
            goalProgress: "Turn 3/8 · waiting",
            goalCanResume: true,
            hasUnlandedWorktree: true,
            worktreePath: "/Users/oskar/superspace/.superspace/worktrees/ios-work",
            proofs: [
                FlowWorkProofModel(kind: "commits", label: "Worktree branch diff", sessionId: "sess-ios-detail", target: "3 commits · +214 -48"),
                FlowWorkProofModel(kind: "pullRequest", label: "PR #47 — iOS Work surface", sessionId: "sess-ios-detail", target: "https://github.com/OskarGroth/superspace/pull/47"),
                FlowWorkProofModel(kind: "artifact", label: "Architecture checklist", sessionId: "sess-ios-detail", artifactId: SuperspaceClient.demoComparisonArtifactId, artifactKind: "surface"),
                FlowWorkProofModel(kind: "swiftui", label: "WorkRow #Preview", sessionId: "sess-ios-detail", target: "WorkRowPreview.swift"),
                FlowWorkProofModel(kind: "simulator", label: "iPhone 18 Pro CoreSimulator", sessionId: "sess-ios-detail", target: "Booted"),
                FlowWorkProofModel(kind: "preview", label: "Local Vite dev server", sessionId: "sess-ios-detail", port: 5173, target: "localhost:5173")
            ],
            blockedNote: "Ready for your final review before fast-forwarding to main.",
            revision: 6,
            subItems: [sub1]
        )

        let snap = FlowSnapshotModel(generatedAt: 1_760_000_120_000, workItems: [detailItem])
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.spaceArtifacts = [
            SpaceArtifact(
                id: SuperspaceClient.demoComparisonArtifactId,
                kind: "surface",
                title: "Architecture checklist",
                content: "{\"blocks\":[]}",
                sessionId: "sess-ios-detail",
                updatedAt: 1_760_000_120_000,
                surfacePayload: nil,
                revision: 1
            )
        ]
        state.applyFlowSnapshot(snap)
        controller.openWorkDetail(workId: detailItem.id)

        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)

        // Render tall viewport so all Detail sections (Proof, Actions, Blockers, Sub-items, Execution History) are visible
        ctx.beginFrame(scale: 3.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 390, height: 1400),
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: true
        )

        // 1. `← Work` back button >= 44pt height
        let backHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.closeWorkDetail) }))
        XCTAssertGreaterThanOrEqual(backHit.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(backHit.rectPt.width, 84.0)

        // 2. Remote-friendly proofs remain actionable (`Open Diffs`, `Open PR`, `View` surface artifact)
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.openWorkBranchDiffs(sessionId: "sess-ios-detail")) }))
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .openURL("https://github.com/OskarGroth/superspace/pull/47") }))
        XCTAssertTrue(ctx.hitRegions.contains(where: {
            if case .workSurfaceAction(.peekWorkProof(workId: "w-ios-detail", proof: let p)) = $0.action {
                return p.kind == .artifact
            }
            return false
        }))

        // 3. Mac-only live proofs (`swiftui`, `simulator`, `preview`) emit calm "Available on Mac" state & ZERO dead Peek hit regions!
        let macOnlyAX = ctx.axStaticTexts.filter { $0.id.hasPrefix("work-detail:proof-mac-only:") }
        XCTAssertEqual(macOnlyAX.count, 3, "All 3 Mac-only live proofs must render an honest Available on Mac state")
        for ax in macOnlyAX {
            XCTAssertTrue(ax.text.contains("Available on Mac"))
        }
        for hit in ctx.hitRegions {
            if case .workSurfaceAction(.peekWorkProof(_, let proof)) = hit.action {
                XCTAssertFalse(
                    WorkDetailView.isMacOnlyLiveProof(rawKind: proof.kind.rawValue, artifactKind: proof.artifactKind, proofRef: proof),
                    "Mac-only proof \(proof.kind) must NEVER emit a dead Peek button on iOS"
                )
            }
        }

        // 4. Direct controller guard: peeking a Mac-only proof on iOS does NOT open a blank `.swiftui` or `.web` slot
        let swiftUIRef = FlowProofRefModel(kind: .swiftui, label: "WorkRow #Preview", sessionId: "sess-ios-detail")
        controller.handle(action: .workSurfaceAction(.peekWorkProof(workId: detailItem.id, proof: swiftUIRef)))
        XCTAssertFalse(state.companionSlots.contains(.swiftui), "iOS must never push a dead blank SwiftUI preview slot")
        XCTAssertTrue(state.composerStatusNote?.lowercased().contains("available on mac") == true)

        let simRef = FlowProofRefModel(kind: .simulator, label: "CoreSimulator", sessionId: "sess-ios-detail")
        controller.handle(action: .workSurfaceAction(.peekWorkProof(workId: detailItem.id, proof: simRef)))
        XCTAssertFalse(state.companionSlots.contains(.swiftui))

        let webRef = FlowProofRefModel(kind: .preview, label: "Local preview", sessionId: "sess-ios-detail", port: 5173)
        controller.handle(action: .workSurfaceAction(.peekWorkProof(workId: detailItem.id, proof: webRef)))
        XCTAssertFalse(state.companionSlots.contains(.web), "iOS must never push a dead blank Chromium OSR web slot")

        // 5. Action bar, blocker actions, sub-items (>= 52pt), and Execution History band (>= 44pt) all meet touch sizes
        let landHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.requestLandWorktree(workId: detailItem.id, sessionId: "sess-ios-detail")) }))
        let doneHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.markWorkDone(workId: detailItem.id, expectedRevision: 6)) }))
        let subHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.openWorkDetail("w-ios-sub-1")) }))
        let execHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.toggleDetailExecutionHistory) }))
        XCTAssertGreaterThanOrEqual(landHit.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(doneHit.rectPt.height, 44.0)
        XCTAssertGreaterThanOrEqual(subHit.rectPt.height, 52.0)
        XCTAssertGreaterThanOrEqual(execHit.rectPt.height, 44.0)

        // 6. SceneBuilder hides the Sky Capsule while Quick Capture is focused on 390pt compact phone so keyboard clearance stays clean
        controller.closeWorkDetail()
        state.workQuickCaptureFocused = true
        state.keyboardHeightPt = 302
        state.safeArea = SafeAreaInsets(top: 59, left: 0, bottom: 34, right: 0)
        let webStub = StubWebProvider()
        let termStub = StubTerminalProvider()
        let imgCache = ChatImageTextureCache(device: device)
        let scene = SceneBuilder.build(
            ctx: ctx,
            state: state,
            chatVirtualizer: ChatVirtualizer(),
            commandPalette: CommandPaletteController(),
            webProvider: webStub,
            terminalProvider: termStub,
            imageCache: imgCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 390,
            windowH: 844,
            scale: 3.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        XCTAssertFalse(
            scene.hitRegions.contains(where: { $0.action == .focusComposer }),
            "Compact phone should hide Sky Capsule composer while Quick Capture is actively focused above the software keyboard"
        )
        if let flowRect = scene.flowSlotRectPt {
            XCTAssertLessThanOrEqual(flowRect.maxY, CGFloat(844 - 302), "Flow/Work viewport must clear software keyboard completely")
        } else {
            XCTFail("Expected flowSlotRectPt to be present")
        }
    }

    func testAstraAuditRegressionsForIOSWorkSurfaceAndDetail() throws {
        // Visual Polish: raw UUID artifact titles format compactly, PR URLs format as `PR #N · org/repo`
        XCTAssertEqual(
            WorkDetailView.formattedProofTitle(rawKind: "artifact", rawLabel: "f0dc041b-6c86-4ef4-a016-7568a4891234", kindTag: "Artifact"),
            "Artifact · f0dc041b"
        )
        XCTAssertEqual(
            WorkDetailView.formattedProofTitle(rawKind: "pullRequest", rawLabel: "https://github.com/OskarGroth/superspace/pull/48", kindTag: "Pull request"),
            "PR #48 · OskarGroth/superspace"
        )

        // P2 #8: Multiline paste preserves exact UTF-16 caret position (`a|bc` + paste `x\ny` -> `axy|bc`)
        let paste1 = TextEditorState.sanitizeSingleLinePreservingRanges(
            "ax\nybc",
            stripNewlines: true,
            selectionUTF16: NSRange(location: 4, length: 0)
        )
        XCTAssertEqual(paste1.text, "axybc")
        XCTAssertEqual(paste1.selectionUTF16, NSRange(location: 3, length: 0))

        let pasteCRLF = TextEditorState.sanitizeSingleLinePreservingRanges(
            "a\r\nb\nc",
            stripNewlines: true,
            selectionUTF16: NSRange(location: 3, length: 2),
            markedRangeUTF16: NSRange(location: 3, length: 3)
        )
        XCTAssertEqual(pasteCRLF.text, "abc")
        XCTAssertEqual(pasteCRLF.selectionUTF16, NSRange(location: 1, length: 1))
        XCTAssertEqual(pasteCRLF.markedRangeUTF16, NSRange(location: 1, length: 2))

        // P2 #9: Live IME marked composition syncs into TextEditorState so Metal renders it visibly
        var qcEditor = TextEditorState()
        qcEditor.syncFromPlatformTextWithMarkedRange(
            "Add にほんご",
            selectedRangeUTF16: NSRange(location: 8, length: 0),
            markedRangeUTF16: NSRange(location: 4, length: 4),
            recordUndo: false
        )
        XCTAssertEqual(qcEditor.text, "Add にほんご")
        XCTAssertEqual(qcEditor.markedRangeUTF16, 4..<8)
        XCTAssertEqual(qcEditor.markedTextString, "にほんご")
        qcEditor.syncFromPlatformTextWithMarkedRange(
            "Add 日本語",
            selectedRangeUTF16: NSRange(location: 7, length: 0),
            markedRangeUTF16: nil,
            recordUndo: true
        )
        XCTAssertNil(qcEditor.markedRangeUTF16)
        XCTAssertEqual(qcEditor.text, "Add 日本語")

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        state.supportsLocalDesktopPreviews = false
        state.isCompactPhoneLayout = true
        let controller = WorkspaceController(state: state)

        // P1 #1: Stale Land-to-Branch preview is invalidated when workItem.sessionId changes on refresh,
        // and confirmLandWorktree strictly rejects mismatched sessionId!
        let itemSessA = FlowWorkItemModel(
            id: "w-land-1",
            projectName: "superspace",
            title: "Land test worktree",
            status: "active",
            derivedState: "review",
            sessionId: "sess-A",
            hasUnlandedWorktree: true,
            proofs: [
                FlowWorkProofModel(kind: "uncommittedChanges", label: "Working diff", sessionId: "sess-A"),
                FlowWorkProofModel(kind: "artifact", label: "README.md", sessionId: "sess-A", artifactId: "art-file-1", artifactKind: "file"),
                FlowWorkProofModel(kind: "file", label: "Sources/App.swift", sessionId: "sess-A", target: "Sources/App.swift")
            ],
            revision: 2
        )
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(FlowSnapshotModel(generatedAt: 100, workItems: [itemSessA]))
        controller.openWorkDetail(workId: "w-land-1")
        state.workDetailFinishConfirmOpen = true
        state.workDetailFinishPreviewWorkId = "w-land-1"
        state.workDetailFinishPreviewSessionId = "sess-A"
        state.workDetailFinishPreview = FinishPreviewModel(
            canFastForward: true,
            reason: nil,
            baseBranch: "main",
            baseOid: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            sourceBranch: "wt-a",
            sourceOid: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            ahead: 1,
            behind: 0,
            mainRoot: "/repo",
            mainClean: true,
            sourceClean: true,
            commits: [],
            canRemoveWorktree: true
        )
        let prevLandGen = state.workLandPreviewRequestGen

        // Confirming with mismatched sessionId ("sess-B") must be rejected!
        controller.handle(action: .workSurfaceAction(.confirmLandWorktree(workId: "w-land-1", sessionId: "sess-B")))
        XCTAssertFalse(state.workDetailLandingInFlight, "Confirming Land with a mismatched sessionId must fail closed")

        // Fresh snapshot reassigns w-land-1 to sess-B -> preview MUST invalidate immediately!
        let itemSessB = FlowWorkItemModel(
            id: "w-land-1",
            projectName: "superspace",
            title: "Land test worktree",
            status: "active",
            derivedState: "review",
            sessionId: "sess-B",
            hasUnlandedWorktree: true,
            proofs: itemSessA.proofs,
            revision: 3
        )
        state.applyFlowSnapshot(FlowSnapshotModel(generatedAt: 200, workItems: [itemSessB]))
        XCTAssertNil(state.workDetailFinishPreview, "Reassigning work item's sessionId must invalidate cached Land preview")
        XCTAssertNil(state.workDetailFinishPreviewSessionId)
        XCTAssertGreaterThan(state.workLandPreviewRequestGen, prevLandGen)

        // P1 #3: File proofs NEVER route into `.surface` and NEVER render a broken `View` button!
        let fileProofRef = FlowProofRefModel(kind: .artifact, label: "README.md", sessionId: "sess-B", artifactId: "art-file-1", artifactKind: "file")
        XCTAssertFalse(WorkDetailView.canRenderArtifactInNativeSurface(rawKind: "artifact", artifactKind: "file", proofRef: fileProofRef, state: state))
        XCTAssertFalse(WorkDetailView.canRenderArtifactInNativeSurface(rawKind: "file", artifactKind: nil, proofRef: nil, state: state))
        controller.handle(action: .workSurfaceAction(.peekWorkProof(workId: "w-land-1", proof: fileProofRef)))
        XCTAssertFalse(state.companionSlots.contains(.surface), "File artifact proofs must NEVER open .surface showing an unrelated artifact")

        // P2 #5 & P2 #4: Uncommitted-change proof preserves Flow + WorkDetail unwind stack, and
        // `unwindWorkOrProofNavigation()` works cleanly even when keyboard focus moved to `.diffs`!
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)
        state.workDetailFinishConfirmOpen = false
        ctx.beginFrame(scale: 3.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 390, height: 800), isFullscreenSlot: true, expClamped: 0, alpha: 1.0, isCompactPhone: true)

        // File proof must NOT emit any View hit region
        XCTAssertFalse(ctx.hitRegions.contains(where: {
            if case .workSurfaceAction(.peekWorkProof(_, let p)) = $0.action {
                return p.artifactId == "art-file-1"
            }
            return false
        }), "File proof must not expose a View button that routes to .surface")

        // Uncommitted changes proof must route through `peekWorkProof(.diffs)` (NOT `.openFlowGoalDiffs`!)
        let workingDiffHit = try XCTUnwrap(ctx.hitRegions.first(where: {
            if case .workSurfaceAction(.peekWorkProof(workId: "w-land-1", proof: let p)) = $0.action {
                return p.kind == .diffs
            }
            return false
        }))
        controller.handle(action: workingDiffHit.action)
        XCTAssertEqual(state.companionSlots, [.flow, .diffs], "Opening uncommitted changes from WorkDetail must keep .flow alive")
        XCTAssertEqual(state.flowPeekedSlotKind, .diffs)
        XCTAssertEqual(state.activeWorkDetailId, "w-land-1")

        // Simulate user interacting with a diff file (sets focusTarget = .diffs)
        state.focusTarget = .diffs
        XCTAssertTrue(controller.unwindWorkOrProofNavigation(), "Edge-swipe unwind must work even when focusTarget == .diffs")
        XCTAssertEqual(state.focusTarget, .none)
        XCTAssertEqual(state.companionSlots, [.flow])
        XCTAssertNil(state.flowPeekedSlotKind)
        XCTAssertEqual(state.activeWorkDetailId, "w-land-1", "First unwind returns cleanly to WorkDetailView")

        // Second unwind closes WorkDetailView -> Work list
        XCTAssertTrue(controller.unwindWorkOrProofNavigation())
        XCTAssertNil(state.activeWorkDetailId)

        // P2 #7: Quick Capture reveal scrolls accurately when Brief is expanded above Quick Capture
        state.workQuickCaptureFocused = true
        state.workQuickCaptureFrameY = (minY: 260, maxY: 360)
        state.workViewportHeightPt = 280
        state.flowMaxScrollY = 520
        state.flowScrollY = 0
        controller.revealQuickCaptureInViewport()
        XCTAssertGreaterThan(state.flowScrollY, 200, "Focusing Quick Capture below an expanded Brief must scroll it into view above the keyboard")
        XCTAssertLessThanOrEqual(state.flowScrollY, 260)

        // P1 #2 & P2 #10: Client tracks monotonic applied generations for Flow and Show Done fetches
        let client = try SuperspaceClient(baseURL: URL(string: "http://127.0.0.1:4317")!, stateDir: nil, state: state, offlineOnly: true)
        XCTAssertEqual(client.lastAppliedFlowFetchGen, 0)
        XCTAssertEqual(client.lastAppliedWorkWithDoneFetchGen, 0)

        // Pass-2 P1 #1: macOS (`supportsLocalDesktopPreviews == true`) keeps SwiftUI & visual/preview artifact proofs actionable (`Peek`)!
        let macState = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        macState.supportsLocalDesktopPreviews = true
        macState.isCompactPhoneLayout = false
        let macSwiftUIRef = FlowProofRefModel(kind: .swiftui, label: "Card #Preview", sessionId: "s-mac", artifactId: "art-sw-1", artifactKind: "swiftui")
        let macVisualRef = FlowProofRefModel(kind: .artifact, label: "Live UI", sessionId: "s-mac", artifactId: "art-vis-1", artifactKind: "visual")
        let macFileRef = FlowProofRefModel(kind: .artifact, label: "Notes.txt", sessionId: "s-mac", artifactId: "art-file-mac", artifactKind: "file")
        XCTAssertTrue(WorkDetailView.canPreviewArtifactProof(rawKind: "artifact", artifactKind: "swiftui", proofRef: macSwiftUIRef, sessionId: "s-mac", state: macState))
        XCTAssertTrue(WorkDetailView.canPreviewArtifactProof(rawKind: "artifact", artifactKind: "visual", proofRef: macVisualRef, sessionId: "s-mac", state: macState))
        XCTAssertFalse(WorkDetailView.canPreviewArtifactProof(rawKind: "artifact", artifactKind: "file", proofRef: macFileRef, sessionId: "s-mac", state: macState))

        // Pass-2 P1 #2: Missing native artifactId MUST NOT open `.surface` or fall back to an unrelated artifact!
        let unrelatedArt = SpaceArtifact(
            id: "art-unrelated-doc",
            kind: "document",
            title: "Unrelated doc",
            content: "# Unrelated",
            sessionId: "s-other",
            updatedAt: 100,
            surfacePayload: nil,
            revision: 1
        )
        macState.spaceArtifacts = [unrelatedArt]
        macState.selectedArtifactId = unrelatedArt.id
        macState.companionSlots = [.flow]
        let macCtrl = WorkspaceController(state: macState)
        let missingDocRef = FlowProofRefModel(kind: .artifact, label: "Missing doc", sessionId: "s-mac", artifactId: "art-missing-999", artifactKind: "document")
        XCTAssertFalse(WorkDetailView.canPreviewArtifactProof(rawKind: "artifact", artifactKind: "document", proofRef: missingDocRef, sessionId: "s-mac", state: macState))
        macCtrl.handle(action: .workSurfaceAction(.peekWorkProof(workId: "w-1", proof: missingDocRef)))
        XCTAssertFalse(macState.companionSlots.contains(.surface), "Missing artifactId must NEVER open .surface falling back to an unrelated artifact")
        XCTAssertEqual(macState.selectedArtifactId, unrelatedArt.id)
    }

    // MARK: - PR #52: Work Altitude, Live Presence, Stuck Clarity & Headless Retina Screenshots

    private func makeWorkAltitudeSnapshot() -> FlowSnapshotModel {
        let doneSub1 = FlowWorkItemModel(
            id: "w-alt-sub-1",
            projectName: "superspace",
            parentId: "w-alt-ready",
            title: "Verify Dark Obsidian Dual-Kawase passes",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 2,
            updatedAt: 1_760_000_060_000
        )
        let doneSub2 = FlowWorkItemModel(
            id: "w-alt-sub-2",
            projectName: "superspace",
            parentId: "w-alt-ready",
            title: "Verify Light Opal contrast parity",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 2,
            updatedAt: 1_760_000_070_000
        )

        let needsYou = FlowWorkItemModel(
            id: "w-alt-needs",
            projectName: "superspace",
            title: "Approve production SQLite WAL migration",
            status: "active",
            derivedState: "needs_you",
            needsYouCount: 1,
            sessionId: "sess-alt-needs",
            backend: "claude",
            blockedNote: "Waiting on your confirmation before running migration on live store.",
            revision: 3,
            updatedAt: 1_760_000_120_000
        )

        let depTarget = FlowWorkItemModel(
            id: "w-alt-dep-target",
            projectName: "superspace",
            title: "Calibrate OKLCH contrast tokens",
            status: "review",
            derivedState: "review",
            verified: true,
            sessionId: "sess-alt-dep",
            proofs: [FlowWorkProofModel(kind: "commits", label: "Contrast PR", sessionId: "sess-alt-dep")],
            revision: 4,
            updatedAt: 1_760_000_110_000
        )

        let stuckDep = FlowWorkItemModel(
            id: "w-alt-stuck-1",
            projectName: "superspace",
            title: "Fix Metal glyph atlas gamma drift",
            status: "blocked",
            derivedState: "blocked",
            stuck: true,
            stuckReason: "Check failed",
            blockingDependencies: [
                FlowWorkBlockingDependencyModel(id: "w-alt-dep-target", title: "Calibrate OKLCH contrast tokens", status: "review"),
                FlowWorkBlockingDependencyModel(id: "w-alt-ios-stuck", title: "Audit iOS gesture edge-swipe recovery", status: "blocked")
            ],
            sessionId: "sess-alt-stuck",
            backend: "codex",
            goalId: "goal-alt-stuck",
            goalRevision: 2,
            goalStatus: "exhausted",
            goalCheckPassed: false,
            goalCheckCommand: "swift test -Xswiftc -warnings-as-errors",
            dependsOn: ["w-alt-dep-target", "w-alt-ios-stuck"],
            revision: 5,
            updatedAt: 1_760_000_115_000
        )

        let readyCompletedMilestone = FlowWorkItemModel(
            id: "w-alt-ready",
            projectName: "superspace",
            title: "Half-float shader precision & Light Opal parity",
            status: "review",
            derivedState: "review",
            verified: true,
            sessionId: "sess-alt-ready",
            hasUnlandedWorktree: true,
            proofs: [FlowWorkProofModel(kind: "uncommittedChanges", label: "Shader diff", sessionId: "sess-alt-ready")],
            revision: 6,
            updatedAt: 1_760_000_105_000,
            subItems: [doneSub1, doneSub2]
        )

        let runningFleet = FlowWorkItemModel(
            id: "w-alt-run-1",
            projectName: "superspace",
            title: "Cross-model verification sweep on Flow surface",
            status: "active",
            derivedState: "working",
            working: true,
            ephemeralStep: "Auditing PR #52 diff and Swift tests…",
            activeBackends: ["claude", "codex"],
            activeWorkerCount: 3,
            sessionId: "sess-alt-run-1",
            backend: "claude",
            revision: 2,
            updatedAt: 1_760_000_119_000
        )

        let iosStuck = FlowWorkItemModel(
            id: "w-alt-ios-stuck",
            projectName: "superspace-ios",
            title: "Audit iOS gesture edge-swipe recovery",
            status: "blocked",
            derivedState: "blocked",
            stuck: true,
            stuckReason: "Audit requested changes",
            sessionId: "sess-alt-ios-stuck",
            backend: "codex",
            revision: 3,
            updatedAt: 1_760_000_108_000
        )

        let iosRunning = FlowWorkItemModel(
            id: "w-alt-ios-run",
            projectName: "superspace-ios",
            title: "Dynamic Island safe-area touch calibration",
            status: "active",
            derivedState: "working",
            working: true,
            ephemeralStep: "Running iOS Simulator build verification…",
            activeBackends: ["codex"],
            activeWorkerCount: 1,
            sessionId: "sess-alt-ios-run",
            backend: "codex",
            revision: 2,
            updatedAt: 1_760_000_118_000
        )

        let healthyQuiet = FlowWorkItemModel(
            id: "w-alt-quiet-1",
            projectName: "docs-site",
            title: "Document Tailscale Serve zero-relay setup",
            status: "pending",
            derivedState: "pending",
            revision: 1,
            updatedAt: 1_760_000_040_000
        )

        let healthyDone = FlowWorkItemModel(
            id: "w-alt-quiet-done",
            projectName: "docs-site",
            title: "Publish Solid 2 migration notes",
            status: "done",
            derivedState: "done",
            revision: 2,
            shippedAt: 1_760_000_020_000,
            updatedAt: 1_760_000_020_000
        )

        return FlowSnapshotModel(
            generatedAt: 1_760_000_120_000,
            workingCount: 2,
            needsYouCount: 1,
            workItems: [
                needsYou,
                stuckDep,
                iosStuck,
                readyCompletedMilestone,
                depTarget,
                runningFleet,
                iosRunning,
                healthyQuiet,
                healthyDone
            ],
            runningWorkCount: 2
        )
    }

    func testWorkAltitudeDecodingStuckGroupingPresenceCollapseAndDependencyJump() throws {
        // 1. Additive Codable decoding (both rich new fields and legacy host payload omitting them)
        let richJSON = Data("""
        {
          "id": "w-dec-1",
          "title": "Run fleet checks",
          "status": "active",
          "derivedState": "working",
          "working": true,
          "ephemeralStep": "Running Swift tests",
          "activeBackends": ["claude", "codex"],
          "activeWorkerCount": 3,
          "stuck": false,
          "blockingDependencies": [
            { "id": "w-dep-a", "title": "Core schema", "status": "active" }
          ],
          "revision": 4
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(FlowWorkItemModel.self, from: richJSON)
        XCTAssertEqual(decoded.ephemeralStep, "Running Swift tests")
        XCTAssertEqual(decoded.activeBackends, ["claude", "codex"])
        XCTAssertEqual(decoded.activeWorkerCount, 3)
        XCTAssertEqual(decoded.stuck, false)
        XCTAssertEqual(decoded.blockingDependencies?.count, 1)
        XCTAssertEqual(decoded.blockingDependencies?.first?.id, "w-dep-a")

        let legacyJSON = Data("""
        { "id": "w-legacy", "title": "Legacy host item", "status": "pending", "derivedState": "pending", "revision": 1 }
        """.utf8)
        let decodedLegacy = try JSONDecoder().decode(FlowWorkItemModel.self, from: legacyJSON)
        XCTAssertNil(decodedLegacy.ephemeralStep)
        XCTAssertNil(decodedLegacy.activeBackends)
        XCTAssertNil(decodedLegacy.activeWorkerCount)
        XCTAssertNil(decodedLegacy.stuck)
        XCTAssertNil(decodedLegacy.stuckReason)
        XCTAssertNil(decodedLegacy.blockingDependencies)

        // 2. Contrast check: muted coral Stuck accent holds >= 4.5:1 in BOTH Dark Obsidian and Light Opal
        func contrastRatio(_ fg: SIMD4<Float>, over bg: SIMD3<Float>) -> Float {
            func lin(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            let a = max(0, min(1, fg.w))
            let comp = SIMD3<Float>(fg.x * a + bg.x * (1 - a), fg.y * a + bg.y * (1 - a), fg.z * a + bg.z * (1 - a))
            let l1 = 0.2126 * lin(comp.x) + 0.7152 * lin(comp.y) + 0.0722 * lin(comp.z)
            let l2 = 0.2126 * lin(bg.x) + 0.7152 * lin(bg.y) + 0.0722 * lin(bg.z)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }
        let darkCoral = WorkSurfaceView.stuckCoralColor(pal: ThemePalette.make(light: 0.0))
        let lightCoral = WorkSurfaceView.stuckCoralColor(pal: ThemePalette.make(light: 1.0))
        XCTAssertGreaterThanOrEqual(contrastRatio(darkCoral, over: SIMD3<Float>(0.055, 0.055, 0.062)), 4.5)
        XCTAssertGreaterThanOrEqual(contrastRatio(lightCoral, over: SIMD3<Float>(0.955, 0.957, 0.965)), 4.5)

        // 3. Live presence formatting (zero hardcoded model roles; vanishes when idle)
        XCTAssertEqual(
            WorkspaceState.formatWorkLivePresence(FlowWorkItemModel(
                id: "p1", title: "T", working: true, ephemeralStep: "Running Swift tests…", activeBackends: ["codex"]
            )),
            "Codex · Running Swift tests…"
        )
        XCTAssertEqual(
            WorkspaceState.formatWorkLivePresence(FlowWorkItemModel(
                id: "p2", title: "T", working: true, ephemeralStep: "Auditing PR…", activeBackends: ["claude"], activeWorkerCount: 3
            )),
            "Claude + 2 workers · Auditing PR…"
        )
        XCTAssertNil(
            WorkspaceState.formatWorkLivePresence(FlowWorkItemModel(
                id: "p3", title: "T", working: false, ephemeralStep: "Must vanish", activeBackends: ["codex"]
            ))
        )

        // 4. Status grouping order: Needs you -> Stuck -> Ready to review -> Up next (with Stuck coral distinct from Needs you amber)
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        let snap = makeWorkAltitudeSnapshot()
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(snap)

        let statusLayout = state.buildWorkProjectionLayout(in: snap)
        XCTAssertEqual(statusLayout.groups.map(\.title), ["Needs you", "Stuck", "Ready to review", "Up next"])
        XCTAssertEqual(statusLayout.groups[0].tone, .amber)
        XCTAssertEqual(statusLayout.groups[1].tone, .coral)

        let needsGlyph = WorkSurfaceView.statusGlyph(for: snap.workItems[0])
        XCTAssertTrue(needsGlyph.isAmber)
        XCTAssertFalse(needsGlyph.isStuckCoral)

        let stuckGlyph = WorkSurfaceView.statusGlyph(for: snap.workItems[1])
        XCTAssertTrue(stuckGlyph.isStuckCoral)
        XCTAssertFalse(stuckGlyph.isAmber)
        XCTAssertEqual(WorkSurfaceView.trailingSignal(for: snap.workItems[1]), "Check failed")

        // 5. Auto-collapsed completed milestone (`2/2 ✓`) hides done subs from J/K until expanded!
        let navBeforeExpand = state.navigableWorkIds(in: snap)
        XCTAssertTrue(navBeforeExpand.contains("w-alt-ready"))
        XCTAssertFalse(navBeforeExpand.contains("w-alt-sub-1"), "Completed milestone sub-items must auto-collapse by default")
        controller.handle(action: .workSurfaceAction(.toggleCompletedSubItems(workId: "w-alt-ready")))
        let navAfterExpand = state.navigableWorkIds(in: snap)
        XCTAssertTrue(navAfterExpand.contains("w-alt-sub-1"))
        XCTAssertTrue(navAfterExpand.contains("w-alt-sub-2"))

        // 6. Project Altitude Headers: rollups, active backends, exception counts, collapse/expand, and host-switch reset
        controller.handle(action: .workSurfaceAction(.setGrouping(.project)))
        let projectLayout = state.buildWorkProjectionLayout(in: snap)
        let ssGroup = try XCTUnwrap(projectLayout.groups.first(where: { $0.title == "superspace" }))
        let ssAlt = try XCTUnwrap(ssGroup.projectAltitude)
        XCTAssertEqual(ssAlt.doneCount, 2)
        XCTAssertEqual(ssAlt.totalCount, 6) // needsYou + stuckDep + 2 done subs + depTarget + runningFleet
        XCTAssertEqual(ssAlt.activeBackends, ["claude", "codex"])
        XCTAssertEqual(ssAlt.needsYouCount, 1)
        XCTAssertEqual(ssAlt.stuckCount, 1)

        let docsGroup = try XCTUnwrap(projectLayout.groups.first(where: { $0.title == "docs-site" }))
        let docsAlt = try XCTUnwrap(docsGroup.projectAltitude)
        XCTAssertEqual(docsAlt.doneCount, 1)
        XCTAssertEqual(docsAlt.totalCount, 2)
        XCTAssertTrue(docsAlt.activeBackends.isEmpty)
        XCTAssertEqual(docsAlt.needsYouCount, 0)
        XCTAssertEqual(docsAlt.stuckCount, 0)

        controller.handle(action: .workSurfaceAction(.toggleProjectCollapsed("superspace")))
        XCTAssertTrue(state.collapsedWorkProjectNames.contains("superspace"))
        XCTAssertFalse(state.navigableWorkIds(in: snap).contains("w-alt-needs"))
        XCTAssertTrue(state.navigableWorkIds(in: snap).contains("w-alt-quiet-1"))

        state.resetWorkStateForHostSwitch()
        XCTAssertTrue(state.collapsedWorkProjectNames.isEmpty)
        XCTAssertTrue(state.expandedCompletedMilestoneIds.isEmpty)

        // 7. Render WorkSurfaceView & WorkDetailView: verify clickable `↳ Waiting on:` whisper & `390pt` compact touch targets!
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        state.workGroupingMode = .status
        state.applyFlowSnapshot(snap)

        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 780, height: 900),
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0
        )
        let depJumpHit = try XCTUnwrap(ctx.hitRegions.first(where: {
            $0.accessibilityLabel == "Waiting on Calibrate OKLCH contrast tokens"
        }))
        XCTAssertEqual(depJumpHit.action, .workSurfaceAction(.openWorkDetail("w-alt-dep-target")))

        // Clicking the dependency whisper jumps straight to WorkDetailView for the blocking item!
        controller.handle(action: depJumpHit.action)
        XCTAssertEqual(state.activeWorkDetailId, "w-alt-dep-target")

        // Opening WorkDetailView for the stuck item renders clickable `Waiting on` links inside Blockers/Stuck section
        controller.openWorkDetail(workId: "w-alt-stuck-1")
        ctx.hitRegions.removeAll()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 780, height: 1200),
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0
        )
        let detailDepHit = try XCTUnwrap(ctx.hitRegions.first(where: {
            $0.accessibilityLabel == "Open blocking work item Calibrate OKLCH contrast tokens"
        }))
        XCTAssertEqual(detailDepHit.action, .workSurfaceAction(.openWorkDetail("w-alt-dep-target")))

        // 8. Compact 390pt iPhone parity: dependency whisper >= 44pt touch target!
        controller.closeWorkDetail(popToRoot: true)
        state.supportsLocalDesktopPreviews = false
        state.isCompactPhoneLayout = true
        ctx.hitRegions.removeAll()
        ctx.beginFrame(scale: 3.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 390, height: 1200),
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: true
        )
        let phoneDepHit = try XCTUnwrap(ctx.hitRegions.first(where: {
            $0.accessibilityLabel == "Waiting on Calibrate OKLCH contrast tokens"
        }))
        XCTAssertGreaterThanOrEqual(phoneDepHit.rectPt.height, 44.0)
    }

    func testWorkAltitudeHeadlessRetinaMetalScreenshots() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available for offscreen screenshot capture")
        }
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let desktopSize = CGSize(width: 1440, height: 900) // 2x -> 2880x1800 Retina!
        let outDir = ProcessInfo.processInfo.environment["SUPERSPACE_WORK_ALTITUDE_SCREENSHOT_DIR"]
        if let outDir {
            try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        }

        let snap = makeWorkAltitudeSnapshot()

        func makeState(grouping: WorkGroupingMode, light: Bool) -> WorkspaceState {
            let s = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            s.connected = true
            s.sessions = [
                SessionItem(id: "sess-alt-needs", title: "Approve production SQLite WAL migration", projectName: "superspace", cwd: "/Users/oskar/superspace", backend: "claude", status: "waiting", attention: "approval", outcome: nil, glance: nil, lastActivity: 1_760_000_120_000, pendingCount: 1),
                SessionItem(id: "sess-alt-run-1", title: "Cross-model verification sweep", projectName: "superspace", cwd: "/Users/oskar/superspace", backend: "claude", status: "working", attention: nil, outcome: nil, glance: "Auditing PR #52 diff and Swift tests…", lastActivity: 1_760_000_119_000, pendingCount: 0),
                SessionItem(id: "sess-alt-ios-run", title: "Dynamic Island touch calibration", projectName: "superspace-ios", cwd: "/Users/oskar/superspace-ios", backend: "codex", status: "working", attention: nil, outcome: nil, glance: "Running iOS Simulator build verification…", lastActivity: 1_760_000_118_000, pendingCount: 0)
            ]
            s.activeSessionId = "sess-alt-needs"
            s.setLightMode(light, immediate: true)
            s.menuBarRevealSpring.snap(to: 0.0)
            s.spaceSummonSpring.snap(to: 1.0)
            s.ambientPillSpring.snap(to: 1.0)
            s.elapsedTime = 4.2
            s.caretBlinkVisible = true
            s.companionSlots = [.flow]
            s.flowDisplayMode = .work
            s.workGroupingMode = grouping
            s.collapseRunningWork = false
            s.applyFlowSnapshot(snap)
            s.selectedWorkId = "w-alt-stuck-1"
            s.snapSpaceSlotTransitions()
            return s
        }

        let captures: [(name: String, grouping: WorkGroupingMode, light: Bool)] = [
            ("work-altitude-status-dark.png", .status, false),
            ("work-altitude-status-light.png", .status, true),
            ("work-altitude-project-dark.png", .project, false),
            ("work-altitude-project-light.png", .project, true)
        ]

        for c in captures {
            let s = makeState(grouping: c.grouping, light: c.light)
            let path = outDir.map { "\($0)/\(c.name)" }
            let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
            XCTAssertNotNil(tex)
            XCTAssertEqual(tex?.width, 2880)
            XCTAssertEqual(tex?.height, 1800)
        }
    }

    func testPR52AuditRegressionsAllNineFindings() throws {
        let now: Double = 1_760_000_500_000

        // P1 #1: Archived non-done dependency decodes `archived: true`, stays blocking, and is non-clickable in WorkSurfaceView & WorkDetailView
        let archivedDepJSON = """
        {
          "id": "w-dep-arch-target",
          "spaceId": "default",
          "projectName": "Superspace",
          "title": "Blocked by archived dep",
          "status": "pending",
          "derivedState": "pending",
          "stuck": true,
          "stuckReason": "Blocked by dependency",
          "blockingDependencies": [
            { "id": "w-arch-blocker", "title": "Archived schema work", "status": "active", "archived": true }
          ],
          "proofs": [],
          "dependsOn": ["w-arch-blocker"],
          "revision": 1,
          "createdAt": 1760000000000,
          "updatedAt": 1760000100000,
          "subItems": [],
          "links": []
        }
        """
        let decodedArchItem = try JSONDecoder().decode(FlowWorkItemModel.self, from: Data(archivedDepJSON.utf8))
        XCTAssertEqual(decodedArchItem.blockingDependencies?.first?.archived, true)

        let hostURL = URL(string: "http://127.0.0.1:4317")!
        let surfaceState = WorkspaceState(hostURL: hostURL, demoMode: false)
        surfaceState.flowSnapshot = FlowSnapshotModel(generatedAt: now, workItems: [decodedArchItem])
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.beginFrame(scale: 2.0, light: 0.0)
        WorkSurfaceView.render(
            ctx: ctx,
            state: surfaceState,
            snapshot: surfaceState.flowSnapshot!,
            x: 24,
            bodyTopY: 40,
            bodyH: 620,
            width: 872,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 1840, 1400),
            hitClipRect: CGRect(x: 0, y: 0, width: 920, height: 700),
            canHit: true
        )
        XCTAssertFalse(
            ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.openWorkDetail("w-arch-blocker")) }),
            "Archived blocking dependency must NOT emit a clickable openWorkDetail hit target in WorkSurfaceView"
        )
        ctx.hitRegions.removeAll()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        WorkDetailView.render(
            ctx: ctx,
            state: surfaceState,
            item: decodedArchItem,
            x: 24,
            bodyTopY: 40,
            width: 872,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 1840, 1400),
            hitClipRect: CGRect(x: 0, y: 0, width: 920, height: 700),
            canHit: true
        )
        XCTAssertFalse(
            ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.openWorkDetail("w-arch-blocker")) }),
            "Archived blocking dependency must NOT emit a clickable openWorkDetail hit target in WorkDetailView"
        )

        // P1 #2: Jumping to a dependency in a collapsed project expands it & closing Detail reconciles selection;
        // keyboard H / Space / Return NEVER targets a hidden item in a collapsed project!
        let ctrlState = WorkspaceState(hostURL: hostURL, demoMode: false)
        let ctrl = WorkspaceController(state: ctrlState)
        ctrl.state.companionSlots = [.flow]
        ctrl.state.flowDisplayMode = .work
        ctrl.state.workGroupingMode = .project
        let itemInA = FlowWorkItemModel(
            id: "w-proj-a",
            spaceId: "default",
            projectName: "ProjectA",
            title: "Task in A",
            status: "active",
            derivedState: "active",
            revision: 1,
            updatedAt: now - 100
        )
        let itemInB = FlowWorkItemModel(
            id: "w-proj-b",
            spaceId: "default",
            projectName: "ProjectB",
            title: "Hidden dep in B",
            status: "active",
            derivedState: "active",
            sessionId: "s-b",
            proofs: [FlowWorkProofModel(kind: "diffs", label: "Diffs", sessionId: "s-b")],
            revision: 2,
            updatedAt: now - 200
        )
        ctrl.state.flowSnapshot = FlowSnapshotModel(generatedAt: now, workItems: [itemInA, itemInB])
        ctrl.state.collapsedWorkProjectNames = ["ProjectB"]
        XCTAssertEqual(ctrl.state.navigableWorkIds(in: ctrl.state.flowSnapshot!), ["w-proj-a"])

        // Jump to dependency inside collapsed ProjectB -> expands ProjectB cleanly
        ctrl.openWorkDetail(workId: "w-proj-b")
        XCTAssertFalse(ctrl.state.collapsedWorkProjectNames.contains("ProjectB"))
        ctrl.closeWorkDetail()
        XCTAssertEqual(ctrl.state.selectedWorkId, "w-proj-b")

        // Force a hidden selection (filtered out by repo filter in Milestones) and confirm H / Space / Return do NOT fire on invisible item!
        ctrl.state.workSelectedRepoFilter = "ProjectA"
        ctrl.state.selectedWorkId = "w-proj-b"
        XCTAssertTrue(ctrl.handleFlowKeyCommand(.snooze))
        XCTAssertNil(ctrl.state.optimisticWorkOverridesById["w-proj-b"], "Pressing H must NEVER snooze a hidden work item")
        XCTAssertTrue(ctrl.handleFlowKeyCommand(.openThread))
        XCTAssertNil(ctrl.state.activeWorkDetailId, "Pressing Return must NEVER open Detail for a hidden work item")
        XCTAssertTrue(ctrl.handleFlowKeyCommand(.peekProof))
        XCTAssertNil(ctrl.state.flowPeekedSlotKind, "Pressing Space must NEVER peek proof for a hidden work item")

        // P1 #3 & P2 #8: Working parent with a stuck child MUST stay in foreground (not collapsed into runningItems),
        // and Running in background count matches layout.runningItems.count (never inflated by snapshot.runningWorkCount!)
        let parentRunningWithStuckChild = FlowWorkItemModel(
            id: "w-parent-run",
            spaceId: "default",
            projectName: "Superspace",
            title: "Working parent with stuck child",
            status: "active",
            derivedState: "working",
            working: true,
            subItems: [
                FlowWorkItemModel(
                    id: "w-child-stuck",
                    spaceId: "default",
                    projectName: "Superspace",
                    parentId: "w-parent-run",
                    title: "Stuck child",
                    status: "blocked",
                    derivedState: "blocked",
                    stuck: true,
                    stuckReason: "Check failed"
                )
            ]
        )
        let quietBgItem = FlowWorkItemModel(
            id: "w-bg-only",
            spaceId: "default",
            projectName: "Superspace",
            title: "Quiet background worker",
            status: "active",
            derivedState: "working",
            working: true
        )
        let bgState = WorkspaceState(hostURL: hostURL, demoMode: false)
        bgState.workGroupingMode = .status
        let bgSnap = FlowSnapshotModel(
            generatedAt: now,
            workItems: [parentRunningWithStuckChild, quietBgItem],
            runningWorkCount: 5
        )
        let bgLayout = bgState.buildWorkProjectionLayout(in: bgSnap)
        XCTAssertEqual(bgLayout.runningItems.map(\.id), ["w-bg-only"])
        XCTAssertTrue(bgLayout.groups.flatMap(\.items).contains(where: { $0.id == "w-parent-run" }))

        // P2 #4: Snoozed blocker shows neutral "Snoozed" (never coral "Stuck" or amber "Waiting on you")
        let snoozedBlocker = FlowWorkItemModel(
            id: "w-snoozed-blk",
            spaceId: "default",
            projectName: "Superspace",
            title: "Snoozed blocked work",
            status: "blocked",
            derivedState: "blocked",
            snoozedUntil: now + 600_000
        )
        let snoozedGlyph = WorkSurfaceView.statusGlyph(for: snoozedBlocker, referenceNowMs: now)
        XCTAssertFalse(snoozedGlyph.isAmber)
        XCTAssertFalse(snoozedGlyph.isStuckCoral)
        XCTAssertTrue(snoozedGlyph.isMuted)
        XCTAssertEqual(WorkDetailView.statusLabel(for: snoozedBlocker, referenceNowMs: now), "Snoozed")

        // P2 #6: Promoted open blocked child of a canceled parent MUST be counted in Project Altitude rollup & stuckCount
        let canceledParent = FlowWorkItemModel(
            id: "w-canceled-parent",
            spaceId: "default",
            projectName: "Alpha",
            title: "Canceled parent",
            status: "canceled",
            derivedState: "canceled",
            subItems: [
                FlowWorkItemModel(
                    id: "w-promoted-child",
                    spaceId: "default",
                    projectName: "Alpha",
                    parentId: "w-canceled-parent",
                    title: "Promoted stuck child",
                    status: "blocked",
                    derivedState: "blocked",
                    stuck: true,
                    stuckReason: "Check failed"
                )
            ]
        )
        let doneAlpha = FlowWorkItemModel(
            id: "w-alpha-done",
            spaceId: "default",
            projectName: "Alpha",
            title: "Done alpha task",
            status: "done",
            derivedState: "done"
        )
        let projState = WorkspaceState(hostURL: hostURL, demoMode: false)
        projState.workGroupingMode = .project
        let projSnap = FlowSnapshotModel(generatedAt: now, workItems: [canceledParent, doneAlpha])
        let projLayout = projState.buildWorkProjectionLayout(in: projSnap)
        let alphaGroup = projLayout.groups.first(where: { $0.title == "Alpha" })
        XCTAssertEqual(alphaGroup?.projectAltitude?.doneCount, 1)
        XCTAssertEqual(alphaGroup?.projectAltitude?.totalCount, 2)
        XCTAssertEqual(alphaGroup?.projectAltitude?.stuckCount, 1)

        // P2 #7: Optimistic blocker done removes it & clears stuck; optimistic archive marks it `archived: true`
        let optState = WorkspaceState(hostURL: hostURL, demoMode: false)
        let bDone = FlowWorkItemModel(id: "w-b1", spaceId: "default", projectName: "Superspace", title: "B1", status: "active", derivedState: "active")
        let bArch = FlowWorkItemModel(id: "w-b2", spaceId: "default", projectName: "Superspace", title: "B2", status: "active", derivedState: "active")
        let dDone = FlowWorkItemModel(
            id: "w-d1",
            spaceId: "default",
            projectName: "Superspace",
            title: "Dep on B1",
            status: "pending",
            derivedState: "pending",
            stuck: true,
            stuckReason: "Blocked by dependency",
            blockingDependencies: [FlowWorkBlockingDependencyModel(id: "w-b1", title: "B1", status: "active")]
        )
        let dArch = FlowWorkItemModel(
            id: "w-d2",
            spaceId: "default",
            projectName: "Superspace",
            title: "Dep on B2",
            status: "pending",
            derivedState: "pending",
            stuck: true,
            stuckReason: "Blocked by dependency",
            blockingDependencies: [FlowWorkBlockingDependencyModel(id: "w-b2", title: "B2", status: "active")]
        )
        optState.optimisticWorkOverridesById["w-b1"] = WorkspaceState.OptimisticWorkOverride(status: "done", derivedState: "done", snoozeUntilMs: nil, archived: false, baseRevision: 1, seq: 1)
        optState.optimisticWorkOverridesById["w-b2"] = WorkspaceState.OptimisticWorkOverride(status: nil, derivedState: nil, snoozeUntilMs: nil, archived: true, baseRevision: 1, seq: 2)
        let overlaid = optState.applyingOptimisticOverrides(to: [bDone, bArch, dDone, dArch])
        let outD1 = overlaid.first(where: { $0.id == "w-d1" })
        XCTAssertNil(outD1?.blockingDependencies)
        XCTAssertNil(outD1?.stuck)
        XCTAssertNil(outD1?.stuckReason)
        let outD2 = overlaid.first(where: { $0.id == "w-d2" })
        XCTAssertEqual(outD2?.stuck, true)
        XCTAssertEqual(outD2?.blockingDependencies?.first?.archived, true)

        // P2 #9: quietReadableInk achieves >= 4.5:1 WCAG AA contrast in BOTH Dark Obsidian and Light Opal
        func linearChannel(_ c: Float) -> Float {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ rgb: SIMD3<Float>) -> Float {
            0.2126 * linearChannel(rgb.x) + 0.7152 * linearChannel(rgb.y) + 0.0722 * linearChannel(rgb.z)
        }
        func contrastRatio(fg: SIMD4<Float>, bg: SIMD3<Float>) -> Float {
            let a = max(0, min(1, fg.w))
            let blended = SIMD3<Float>(
                fg.x * a + bg.x * (1 - a),
                fg.y * a + bg.y * (1 - a),
                fg.z * a + bg.z * (1 - a)
            )
            let l1 = luminance(blended)
            let l2 = luminance(bg)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }
        let darkQuiet = WorkSurfaceView.quietReadableInk(pal: ThemePalette.resolve(lightMode: 0))
        let lightQuiet = WorkSurfaceView.quietReadableInk(pal: ThemePalette.resolve(lightMode: 1))
        let darkBg = SIMD3<Float>(0.055, 0.055, 0.062)
        let lightBg = SIMD3<Float>(0.955, 0.957, 0.965)
        XCTAssertGreaterThanOrEqual(contrastRatio(fg: darkQuiet, bg: darkBg), 4.5, "Dark Obsidian quietReadableInk must meet WCAG AA >= 4.5:1")
        XCTAssertGreaterThanOrEqual(contrastRatio(fg: lightQuiet, bg: lightBg), 4.5, "Light Opal quietReadableInk must meet WCAG AA >= 4.5:1")
    }

    // MARK: - PR 2: Visual Craft, Project Locality, Detail Back-Stack, Light Opal & iPhone 18 Pro Polish

    func testProjectLocalityCanonicalKeyDisambiguationAndDeterministicChildUrgency() throws {
        let now: Double = 1_760_000_500_000
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)

        // Two distinct repos sharing basename `app` -> must disambiguate to `foo/app` and `bar/app`
        let fooForeground = FlowWorkItemModel(
            id: "w-foo-fg",
            projectKey: "/Users/oskar/foo/app",
            projectName: "app",
            title: "Ship foo checkout flow",
            status: "review",
            derivedState: "review",
            verified: true,
            revision: 2,
            updatedAt: now - 100
        )
        let fooRunning = FlowWorkItemModel(
            id: "w-foo-run",
            projectKey: "/Users/oskar/foo/app",
            projectName: "app",
            title: "Run foo integration suite",
            status: "active",
            derivedState: "working",
            working: true,
            ephemeralStep: "Running tests…",
            activeBackends: ["codex"],
            revision: 1,
            updatedAt: now - 50
        )
        let barRunningOnly = FlowWorkItemModel(
            id: "w-bar-run",
            projectKey: "/Users/oskar/bar/app",
            projectName: "app",
            title: "Audit bar API latency",
            status: "active",
            derivedState: "working",
            working: true,
            activeBackends: ["claude"],
            revision: 1,
            updatedAt: now - 40
        )
        // Parent with a child that needs_you -> must roll up into Needs you in Status view!
        let parentWithNeedsYouChild = FlowWorkItemModel(
            id: "w-parent-esc",
            projectKey: "/Users/oskar/foo/app",
            projectName: "app",
            title: "Parent with waiting child",
            status: "active",
            derivedState: "working",
            working: true,
            revision: 2,
            updatedAt: now - 10,
            subItems: [
                FlowWorkItemModel(
                    id: "w-child-ny",
                    projectKey: "/Users/oskar/foo/app",
                    projectName: "app",
                    parentId: "w-parent-esc",
                    title: "Approve migration",
                    status: "blocked",
                    derivedState: "needs_you",
                    needsYouCount: 1,
                    revision: 1,
                    updatedAt: now - 5
                )
            ]
        )

        let snap = FlowSnapshotModel(
            generatedAt: now,
            workingCount: 2,
            workItems: [fooForeground, fooRunning, barRunningOnly, parentWithNeedsYouChild],
            runningWorkCount: 2
        )
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(snap)

        // 1. Status view: child needs_you rolls parent up into "Needs you"; global running drawer holds background running items
        state.workGroupingMode = .status
        let statusLayout = state.buildWorkProjectionLayout(in: snap)
        XCTAssertEqual(statusLayout.groups.first?.title, "Needs you")
        XCTAssertEqual(statusLayout.groups.first?.items.map(\.id), ["w-parent-esc"])
        XCTAssertEqual(statusLayout.runningItems.map(\.id), ["w-bar-run", "w-foo-run"])

        // 2. Project view: canonical projectKey disambiguates `foo/app` vs `bar/app`, and keeps running items LOCAL inside each project!
        state.workGroupingMode = .project
        let projectLayout = state.buildWorkProjectionLayout(in: snap)
        XCTAssertTrue(projectLayout.runningItems.isEmpty, "Project grouping must NOT exile running items to a detached global drawer")
        XCTAssertEqual(projectLayout.groups.map(\.title), ["foo/app", "bar/app"])

        let fooGroup = try XCTUnwrap(projectLayout.groups.first(where: { $0.title == "foo/app" }))
        XCTAssertEqual(fooGroup.projectAltitude?.projectKey, "/Users/oskar/foo/app")
        XCTAssertEqual(fooGroup.items.map(\.id), ["w-parent-esc", "w-foo-fg"])
        XCTAssertEqual(fooGroup.runningItems.map(\.id), ["w-foo-run"])

        let barGroup = try XCTUnwrap(projectLayout.groups.first(where: { $0.title == "bar/app" }))
        XCTAssertEqual(barGroup.projectAltitude?.projectKey, "/Users/oskar/bar/app")
        XCTAssertTrue(barGroup.items.isEmpty)
        XCTAssertEqual(barGroup.runningItems.map(\.id), ["w-bar-run"])

        // Per-project running sub-band toggle controls navigableWorkIds cleanly per project
        XCTAssertFalse(state.navigableWorkIds(in: snap).contains("w-foo-run"))
        controller.handle(action: .workSurfaceAction(.toggleProjectRunning("/Users/oskar/foo/app")))
        XCTAssertTrue(state.navigableWorkIds(in: snap).contains("w-foo-run"))
        XCTAssertFalse(state.navigableWorkIds(in: snap).contains("w-bar-run"))
    }

    func testQuickCaptureRepoPillDetailBackStackRunningParityGoalEligibilityAndFocusEmptyLink() throws {
        let now: Double = 1_760_000_600_000
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.startOptions = StartOptionsModel(
            folders: ["/Users/oskar/superspace", "/Users/oskar/superspace-ios"],
            backends: []
        )
        state.sessions = [
            SessionItem(
                id: "s-active",
                title: "iOS Work",
                projectName: "superspace-ios",
                cwd: "/Users/oskar/superspace-ios",
                backend: "claude",
                status: "idle",
                attention: nil,
                outcome: nil,
                glance: nil,
                lastActivity: now,
                pendingCount: 0
            )
        ]
        state.activeSessionId = "s-active"

        // 1. Quick Capture repo pill defaults to active session's repo and cycles cleanly through known repos
        XCTAssertEqual(state.resolvedQuickCaptureRepo()?.path, "/Users/oskar/superspace-ios")
        XCTAssertEqual(state.resolvedQuickCaptureRepo()?.label, "superspace-ios")
        controller.handle(action: .workSurfaceAction(.cycleQuickCaptureRepo))
        XCTAssertEqual(state.resolvedQuickCaptureRepo()?.path, "/Users/oskar/superspace")
        XCTAssertEqual(state.resolvedQuickCaptureRepo()?.label, "superspace")

        // Offline Quick Capture submission tags the new work item with the explicitly chosen repo!
        let baseSnap = makeWorkAltitudeSnapshot()
        state.applyFlowSnapshot(baseSnap)
        state.workQuickCaptureText = "Add repo-scoped capture test"
        controller.handle(action: .workSurfaceAction(.submitQuickCapture))
        let created = try XCTUnwrap(state.flowSnapshot?.workItems.first(where: { $0.title == "Add repo-scoped capture test" }))
        XCTAssertEqual(created.projectKey, "/Users/oskar/superspace")
        XCTAssertEqual(created.projectName, "superspace")

        // 2. Work Detail back-stack unwinds through dependency & sub-item hops cleanly before returning to list
        state.applyFlowSnapshot(baseSnap)
        state.flowScrollY = 128
        controller.openWorkDetail(workId: "w-alt-stuck-1")
        XCTAssertEqual(state.activeWorkDetailId, "w-alt-stuck-1")
        XCTAssertTrue(state.workDetailBackStack.isEmpty)

        // Drill into blocking dependency -> pushes stuck parent onto back-stack
        controller.openWorkDetail(workId: "w-alt-dep-target")
        XCTAssertEqual(state.activeWorkDetailId, "w-alt-dep-target")
        XCTAssertEqual(state.workDetailBackStack, ["w-alt-stuck-1"])

        // Drill one more hop -> pushes dep-target
        controller.openWorkDetail(workId: "w-alt-ready")
        XCTAssertEqual(state.workDetailBackStack, ["w-alt-stuck-1", "w-alt-dep-target"])

        // First Esc pops back to w-alt-dep-target (NOT all the way to the list!)
        XCTAssertTrue(controller.handleFlowKeyCommand(.escape))
        XCTAssertEqual(state.activeWorkDetailId, "w-alt-dep-target")
        XCTAssertEqual(state.workDetailBackStack, ["w-alt-stuck-1"])

        // iOS unwind pops back to w-alt-stuck-1
        XCTAssertTrue(controller.unwindWorkOrProofNavigation())
        XCTAssertEqual(state.activeWorkDetailId, "w-alt-stuck-1")
        XCTAssertTrue(state.workDetailBackStack.isEmpty)

        // Final Esc returns to Work list restoring exact scroll offset!
        XCTAssertTrue(controller.handleFlowKeyCommand(.escape))
        XCTAssertNil(state.activeWorkDetailId)
        XCTAssertEqual(state.flowScrollY, 128, accuracy: 0.1)

        // 3. Running-vs-Ready parity: live working item with unlanded worktree MUST show "Running" & `◐`
        let runningWithWorktree = FlowWorkItemModel(
            id: "w-run-wt",
            projectName: "superspace",
            title: "Active worker on branch",
            status: "active",
            derivedState: "working",
            working: true,
            sessionId: "sess-wt-run",
            hasUnlandedWorktree: true,
            revision: 3
        )
        XCTAssertEqual(WorkDetailView.statusLabel(for: runningWithWorktree, referenceNowMs: now), "Running")
        XCTAssertEqual(WorkSurfaceView.statusGlyph(for: runningWithWorktree, referenceNowMs: now).glyph, "◐")

        // 4. Goal-launch eligibility parity:
        //    - Unmet blockingDependencies -> NO Start Goal action & controller rejects openGoalLauncherForWork
        //    - Existing delegateThread/sessionId with no active Goal -> offers "Start Goal" (`createWorktree: false`)
        let blockedByDep = FlowWorkItemModel(
            id: "w-dep-blk",
            projectName: "superspace",
            title: "Blocked by schema PR",
            status: "pending",
            derivedState: "pending",
            stuck: true,
            blockingDependencies: [FlowWorkBlockingDependencyModel(id: "w-alt-dep-target", title: "Schema PR", status: "active")],
            revision: 1
        )
        let claimedDelegate = FlowWorkItemModel(
            id: "w-claimed-1",
            projectName: "superspace",
            title: "Claimed thread without goal",
            status: "active",
            derivedState: "active",
            sessionId: "sess-claimed-1",
            delegateThread: "sess-claimed-1",
            revision: 2
        )
        let paritySnap = FlowSnapshotModel(generatedAt: now, workItems: [blockedByDep, claimedDelegate])
        state.applyFlowSnapshot(paritySnap)

        controller.handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: blockedByDep.id, createWorktree: true)))
        XCTAssertFalse(state.goalLauncherSheet.isOpen, "Item with unmet blockingDependencies must NOT launch Goal")

        controller.handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: claimedDelegate.id, createWorktree: true)))
        XCTAssertTrue(state.goalLauncherSheet.isOpen)
        XCTAssertFalse(state.goalLauncherSheet.targetWorkCreateWorktree, "Item with existing delegate must launch Goal on existing thread (createWorktree: false)")
        state.goalLauncherSheet.isOpen = false

        // 5. `Now` view directly surfaces ready-to-review & root-stuck tasks in a flat actionable list (no extra Work-link click required!)
        let emptyCopy = FlowSurfaceView.focusEmptyStateCopy(in: baseSnap, state: state)
        XCTAssertTrue(emptyCopy.headline.hasPrefix("No decisions waiting"))
        XCTAssertEqual(emptyCopy.workLink, "2 ready to review · 2 stuck in Work →")

        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        state.applyFlowSnapshot(baseSnap)
        state.flowDisplayMode = .now
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 800, height: 600), isFullscreenSlot: true, expClamped: 0, alpha: 1.0)
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .setFlowDisplayMode(.milestones) }))
        XCTAssertTrue(ctx.hitRegions.contains(where: {
            if case .workSurfaceAction(.openWorkDetail) = $0.action { return true }
            return false
        }), "Now view surfaces ready & root-stuck concrete tasks directly for 1-click open")
    }

    func testIPhoneCompactChromeTwoLineTitlesAboveTheFoldCTARawUUIDFilterAndCalmSkyCapsule() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let now: Double = 1_760_000_700_000
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.supportsLocalDesktopPreviews = false
        state.isCompactPhoneLayout = true
        state.paired = true
        state.connected = true
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work

        // 1. Calm Sky Capsule suppresses debug `"Paired with 127.0.0.1"` on iOS when paired & idle!
        state.composerStatusNote = "Paired with 127.0.0.1"
        state.composerStatusExpiry = state.elapsedTime + 3.5
        XCTAssertNil(state.composerStatusNote, "iOS/compact phone must never show debug 'Paired with <ip>' in Sky Capsule")
        state.sessions = [
            SessionItem(id: "s-1", title: "Main", projectName: "superspace", cwd: "/Users/oskar/superspace", backend: "claude", status: "idle", attention: nil, outcome: nil, glance: nil, lastActivity: now, pendingCount: 0)
        ]
        state.activeSessionId = "s-1"
        state.entries = [ChatEntry(id: "e-1", kind: "assistant", text: "Ready", toolName: nil, isError: false)]
        XCTAssertEqual(SkyOverlayView.resolvedComposerPlaceholder(state: state, ambientBlend: 0), "Ask Ari…")

        // 2. Compact phone 2-line wrapped titles + unified dependency containment + inline `▸ 2/2 ✓` pill + >= 104pt bottom clearance
        let shortItem = FlowWorkItemModel(id: "w-short", projectName: "superspace", title: "Short title", status: "pending", derivedState: "pending", revision: 1, updatedAt: now - 10)
        let longItem = FlowWorkItemModel(
            id: "w-long",
            projectName: "superspace",
            title: "Eliminate Dual-Kawase banding across Dark Obsidian and Light Opal metal shader passes on Retina",
            status: "blocked",
            derivedState: "blocked",
            stuck: true,
            stuckReason: "Check failed",
            blockingDependencies: [FlowWorkBlockingDependencyModel(id: "w-short", title: "Short title", status: "pending")],
            revision: 2,
            updatedAt: now - 5
        )
        let snap = FlowSnapshotModel(generatedAt: now, workItems: [longItem, shortItem])
        state.applyFlowSnapshot(snap)

        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.beginFrame(scale: 3.0, light: 0.0)
        let listContentH = WorkSurfaceView.render(
            ctx: ctx,
            state: state,
            snapshot: snap,
            x: 14,
            bodyTopY: 44,
            bodyH: 640,
            width: 362,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 1170, 2532),
            hitClipRect: CGRect(x: 0, y: 0, width: 390, height: 844),
            canHit: true,
            isCompactPhone: true
        )
        let shortFrame = try XCTUnwrap(state.workRowFramesById["w-short"])
        let longFrame = try XCTUnwrap(state.workRowFramesById["w-long"])
        XCTAssertGreaterThanOrEqual(shortFrame.maxY - shortFrame.minY, 54, "Compact phone calm row must stay >= 54pt tall")
        XCTAssertGreaterThanOrEqual(longFrame.maxY - longFrame.minY, 118, "2-line title + contained 44pt dependency whisper must expand row frame cleanly")
        XCTAssertGreaterThanOrEqual(listContentH - shortFrame.maxY, 104, "Compact phone Work list must include >= 104pt bottom clearance above Sky Capsule")

        // 3. Compact phone WorkDetail: primary CTA hoisted ABOVE Proofs list + raw-UUID unactionable artifact omitted + >= 104pt bottom clearance!
        let detailWithUUIDProof = FlowWorkItemModel(
            id: "w-ios-cta",
            projectName: "superspace",
            title: "Verify above-the-fold CTA and UUID proof filtering",
            status: "review",
            derivedState: "review",
            verified: true,
            sessionId: "sess-cta",
            goalCheckPassed: true,
            goalCheckCommand: "swift test -Xswiftc -warnings-as-errors",
            hasUnlandedWorktree: true,
            proofs: [
                FlowWorkProofModel(kind: "artifact", label: "f0dc041b-6c86-4ef4-a016-7568a4891234", sessionId: "sess-cta", artifactId: "f0dc041b-6c86-4ef4-a016-7568a4891234", artifactKind: "document"),
                FlowWorkProofModel(kind: "commits", label: "Worktree branch diff", sessionId: "sess-cta", target: "2 commits · +90 -12")
            ],
            revision: 4,
            updatedAt: now
        )
        let detailSnap = FlowSnapshotModel(generatedAt: now, workItems: [detailWithUUIDProof])
        state.applyFlowSnapshot(detailSnap)
        controller.openWorkDetail(workId: detailWithUUIDProof.id)

        ctx.clearFrameLists()
        ctx.beginFrame(scale: 3.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 390, height: 844),
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: true
        )
        // Compact phone collapses Flow's [Focus | Work] header when inside WorkDetail so back button starts right at the top
        let backHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.closeWorkDetail) }))
        XCTAssertLessThan(backHit.rectPt.minY, 20.0, "WorkDetail on compact phone must collapse redundant Flow header")

        let landHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.requestLandWorktree(workId: "w-ios-cta", sessionId: "sess-cta")) }))
        let diffProofHit = try XCTUnwrap(ctx.hitRegions.first(where: { $0.action == .workSurfaceAction(.openWorkBranchDiffs(sessionId: "sess-cta")) }))
        XCTAssertLessThan(landHit.rectPt.minY, diffProofHit.rectPt.minY, "Compact phone MUST hoist primary CTA cleanly ABOVE the Proofs list")
        XCTAssertFalse(ctx.hitRegions.contains(where: {
            if case .workSurfaceAction(.peekWorkProof(_, let p)) = $0.action {
                return p.artifactId == "f0dc041b-6c86-4ef4-a016-7568a4891234"
            }
            return false
        }), "Unactionable raw-UUID artifact proof must be omitted on compact phone")

        // Desktop Diff proof row shows ONE clear `Peek` action (never redundant side-by-side `Open Diffs` fork)
        state.supportsLocalDesktopPreviews = true
        state.isCompactPhoneLayout = false
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 900, height: 800),
            isFullscreenSlot: true,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: false
        )
        let desktopPeekDiffs = ctx.hitRegions.filter {
            if case .workSurfaceAction(.peekWorkProof(workId: "w-ios-cta", _)) = $0.action { return true }
            return false
        }
        let desktopExtraOpenDiffs = ctx.hitRegions.filter {
            if case .workSurfaceAction(.openWorkBranchDiffs) = $0.action { return true }
            if case .openFlowGoalDiffs = $0.action { return true }
            return false
        }
        XCTAssertEqual(desktopPeekDiffs.count, 1)
        XCTAssertTrue(desktopExtraOpenDiffs.isEmpty, "Desktop diff proof rows must show ONE clear Peek action without redundant Open Diffs fork")
    }

    func testPR54AstraAuditAllFourteenRegressions() throws {
        let now: Double = 1_760_000_900_000
        let hostURL = URL(string: "http://127.0.0.1:4317")!

        // P1 #3 & P2 #11: Host switch clears newSessionSheet.folders + explicit repo path; removed explicit repo falls back cleanly
        let hostState = WorkspaceState(hostURL: hostURL, demoMode: false)
        hostState.newSessionSheet.folders = ["/Users/hostA/secret-repo"]
        hostState.workQuickCaptureRepoPath = "/Users/hostA/secret-repo"
        XCTAssertEqual(hostState.resolvedQuickCaptureRepo()?.path, "/Users/hostA/secret-repo")
        hostState.resetWorkStateForHostSwitch()
        XCTAssertTrue(hostState.newSessionSheet.folders.isEmpty, "Host switch must clear newSessionSheet.folders to prevent cross-host path leakage")
        XCTAssertNil(hostState.workQuickCaptureRepoPath)
        XCTAssertTrue(hostState.quickCaptureRepoOptions().isEmpty)

        // P2 #11: Removed explicit repo falls back immediately to valid host option & prunes on applyFlowSnapshot
        hostState.startOptions = StartOptionsModel(folders: ["/Users/hostB/alpha", "/Users/hostB/beta"], backends: [])
        hostState.workQuickCaptureRepoPath = "/Users/hostB/deleted-repo"
        XCTAssertEqual(hostState.resolvedQuickCaptureRepo()?.path, "/Users/hostB/alpha")
        hostState.applyFlowSnapshot(FlowSnapshotModel(generatedAt: now, workItems: []))
        XCTAssertNil(hostState.workQuickCaptureRepoPath, "Stale removed explicit repo must be pruned cleanly on snapshot refresh")

        // P2 #5: Deep >8-segment duplicate basenames disambiguate cleanly without capping at 8 segments
        let deepA = "/orgA/s1/s2/s3/s4/s5/s6/s7/s8/s9/app"
        let deepB = "/orgB/s1/s2/s3/s4/s5/s6/s7/s8/s9/app"
        let deepLabels = WorkspaceState.disambiguatedProjectLabels(keysAndBaseNames: [
            (key: deepA, baseName: "app"),
            (key: deepB, baseName: "app")
        ])
        XCTAssertNotEqual(deepLabels[deepA], deepLabels[deepB], "Deep colliding paths (>8 segments) must produce genuinely unique labels")
        XCTAssertTrue(deepLabels[deepA]?.contains("orgA") == true)
        XCTAssertTrue(deepLabels[deepB]?.contains("orgB") == true)

        // P2 #6: Cross-project child nested under visible parent aligns rollup/exceptions/backends with parent's rendered section!
        let crossChild = FlowWorkItemModel(
            id: "w-cross-child",
            projectKey: "/Users/oskar/child-only-repo",
            projectName: "child-only-repo",
            parentId: "w-cross-parent",
            title: "Child running in other repo",
            status: "blocked",
            derivedState: "blocked",
            working: true,
            activeBackends: ["codex"],
            stuck: true,
            stuckReason: "Check failed",
            revision: 1,
            updatedAt: now
        )
        let crossParent = FlowWorkItemModel(
            id: "w-cross-parent",
            projectKey: "/Users/oskar/parent-repo",
            projectName: "parent-repo",
            title: "Parent task",
            status: "active",
            derivedState: "active",
            revision: 1,
            updatedAt: now,
            subItems: [crossChild]
        )
        let crossState = WorkspaceState(hostURL: hostURL, demoMode: false)
        crossState.workGroupingMode = .project
        let crossLayout = crossState.buildWorkProjectionLayout(in: FlowSnapshotModel(generatedAt: now, workItems: [crossParent]))
        XCTAssertEqual(crossLayout.groups.map(\.title), ["parent-repo"])
        XCTAssertEqual(crossLayout.groups[0].projectAltitude?.totalCount, 1)
        XCTAssertEqual(crossLayout.groups[0].projectAltitude?.stuckCount, 1)
        XCTAssertEqual(crossLayout.groups[0].projectAltitude?.activeBackends, ["codex"])

        // P1 #4: `sessionId != nil` WITHOUT `delegateThread` MUST NOT suppress worktree creation!
        let sessionOnlyItem = FlowWorkItemModel(
            id: "w-sess-only",
            projectName: "superspace",
            title: "Linked session without delegate thread",
            status: "active",
            derivedState: "active",
            sessionId: "sess-linked-1",
            delegateThread: nil,
            revision: 2
        )
        let delegateItem = FlowWorkItemModel(
            id: "w-with-delegate",
            projectName: "superspace",
            title: "Claimed delegate thread",
            status: "active",
            derivedState: "active",
            sessionId: "sess-del-1",
            delegateThread: "sess-del-1",
            revision: 2
        )
        let p4State = WorkspaceState(hostURL: hostURL, demoMode: false)
        let p4Ctrl = WorkspaceController(state: p4State)
        p4State.applyFlowSnapshot(FlowSnapshotModel(generatedAt: now, workItems: [sessionOnlyItem, delegateItem]))
        p4Ctrl.handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: sessionOnlyItem.id, createWorktree: true)))
        XCTAssertTrue(p4State.goalLauncherSheet.isOpen)
        XCTAssertTrue(p4State.goalLauncherSheet.targetWorkCreateWorktree, "sessionId without delegateThread must NOT suppress worktree")
        p4State.goalLauncherSheet.isOpen = false
        p4Ctrl.handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: delegateItem.id, createWorktree: true)))
        XCTAssertTrue(p4State.goalLauncherSheet.isOpen)
        XCTAssertFalse(p4State.goalLauncherSheet.targetWorkCreateWorktree, "Explicit delegateThread should target existing thread (createWorktree: false)")
        p4State.goalLauncherSheet.isOpen = false

        // P2 #10: Quick Capture repo pill action reports isQuickCaptureAction == true while normal project collapse does not
        XCTAssertTrue(WorkSurfaceHitAction.cycleQuickCaptureRepo.isQuickCaptureAction)
        XCTAssertFalse(WorkSurfaceHitAction.toggleProjectCollapsed("superspace").isQuickCaptureAction)

        // P2 #9: J/K navigation clears prior keyboard focus on a toggle so Return/Space act on the newly selected row
        let navState = WorkspaceState(hostURL: hostURL, demoMode: false)
        let navCtrl = WorkspaceController(state: navState)
        navState.companionSlots = [.flow]
        navState.flowDisplayMode = .work
        navState.applyFlowSnapshot(makeWorkAltitudeSnapshot())
        navState.keyboardFocusTarget = .control("work:completed-subs:w-alt-ready")
        XCTAssertTrue(navCtrl.handleFlowKeyCommand(.nextItem))
        XCTAssertNil(navState.keyboardFocusTarget, "J/K navigation must clear stale keyboard focus on milestone/running toggles")

        // P2 #12: Work Detail back-stack A -> B -> A skips self-entry cleanly (never a dead click!)
        let backState = WorkspaceState(hostURL: hostURL, demoMode: false)
        let backCtrl = WorkspaceController(state: backState)
        backState.companionSlots = [.flow]
        backState.flowDisplayMode = .work
        let itemA = FlowWorkItemModel(id: "w-loop-a", projectName: "superspace", title: "Item A", status: "active", derivedState: "active", revision: 1)
        let itemB = FlowWorkItemModel(id: "w-loop-b", projectName: "superspace", title: "Item B", status: "active", derivedState: "active", revision: 1)
        backState.applyFlowSnapshot(FlowSnapshotModel(generatedAt: now, workItems: [itemA, itemB]))
        backCtrl.openWorkDetail(workId: "w-loop-a")
        backCtrl.openWorkDetail(workId: "w-loop-b")
        backCtrl.openWorkDetail(workId: "w-loop-a")
        // Now suppose item B disappeared from snapshot while stack holds ["w-loop-a", "w-loop-b"] and active is "w-loop-a"
        backState.applyFlowSnapshot(FlowSnapshotModel(generatedAt: now + 10, workItems: [itemA]))
        backCtrl.closeWorkDetail()
        XCTAssertNil(backState.activeWorkDetailId, "Back on A->B->A when B vanished must skip self-entry A and unwind cleanly to Work list")

        // P2 #14: Light Opal WCAG AA contrast >= 4.5:1 on amber Waiting ink, selected row secondary ink, and Quick Capture repo pill ink
        func lin(_ c: Float) -> Float { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func lum(_ rgb: SIMD3<Float>) -> Float { 0.2126 * lin(rgb.x) + 0.7152 * lin(rgb.y) + 0.0722 * lin(rgb.z) }
        func ratio(_ fg: SIMD4<Float>, over bg: SIMD3<Float>) -> Float {
            let a = max(0, min(1, fg.w))
            let b = SIMD3<Float>(fg.x * a + bg.x * (1 - a), fg.y * a + bg.y * (1 - a), fg.z * a + bg.z * (1 - a))
            let l1 = lum(b), l2 = lum(bg)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }
        let lightPal = ThemePalette.resolve(lightMode: 1)
        let darkPal = ThemePalette.resolve(lightMode: 0)
        let lightCanvas = SIMD3<Float>(0.955, 0.957, 0.965)
        let lightSelectedBg = SIMD3<Float>(0.891, 0.893, 0.901)
        let lightRepoPillBg = SIMD3<Float>(0.904, 0.906, 0.914)
        let darkCanvas = SIMD3<Float>(0.055, 0.055, 0.062)

        XCTAssertGreaterThanOrEqual(ratio(WorkSurfaceView.needsYouAmberInk(pal: lightPal), over: lightCanvas), 4.5)
        XCTAssertGreaterThanOrEqual(ratio(WorkSurfaceView.needsYouAmberInk(pal: lightPal), over: lightSelectedBg), 4.5)
        XCTAssertGreaterThanOrEqual(ratio(WorkSurfaceView.needsYouAmberInk(pal: darkPal), over: darkCanvas), 4.5)
        XCTAssertGreaterThanOrEqual(ratio(WorkSurfaceView.selectedRowSecondaryInk(pal: lightPal), over: lightSelectedBg), 4.5)
        XCTAssertGreaterThanOrEqual(ratio(WorkSurfaceView.quietReadableInk(pal: lightPal), over: lightRepoPillBg), 4.5)

        // GPU render regressions: P1 #1 (blocked Goal hides Resume + Continue +5), P2 #7 (44pt compact milestone below 2-line title), P2 #8 (narrow desktop keeps milestone pill)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())

        // P1 #1: Blocked resumable Goal MUST NOT emit resumeFlowGoal or continueFlowGoal, and MUST show calm hint
        let blockedGoalItem = FlowWorkItemModel(
            id: "w-blk-goal",
            projectName: "superspace",
            title: "Blocked Goal awaiting dependency",
            status: "blocked",
            derivedState: "blocked",
            stuck: true,
            stuckReason: "Blocked by dependency",
            blockingDependencies: [FlowWorkBlockingDependencyModel(id: "w-dep-1", title: "Schema migration", status: "active")],
            sessionId: "sess-blk-goal",
            goalId: "goal-blk-1",
            goalRevision: 3,
            goalStatus: "needs_human",
            goalCanResume: true,
            revision: 4
        )
        let bgState = WorkspaceState(hostURL: hostURL, demoMode: false)
        bgState.isCompactPhoneLayout = true
        bgState.supportsLocalDesktopPreviews = false
        bgState.applyFlowSnapshot(FlowSnapshotModel(generatedAt: now, workItems: [blockedGoalItem]))
        ctx.beginFrame(scale: 3.0, light: 1.0)
        WorkDetailView.render(
            ctx: ctx,
            state: bgState,
            item: blockedGoalItem,
            x: 14,
            bodyTopY: 16,
            width: 362,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 1170, 3000),
            hitClipRect: CGRect(x: 0, y: 0, width: 390, height: 1200),
            canHit: true,
            isCompactPhone: true
        )
        XCTAssertFalse(ctx.hitRegions.contains(where: { if case .resumeFlowGoal = $0.action { return true }; return false }), "Blocked Goal must NOT expose Resume Goal")
        XCTAssertFalse(ctx.hitRegions.contains(where: { if case .continueFlowGoal = $0.action { return true }; return false }), "Blocked Goal must NOT expose Continue +5")
        XCTAssertTrue(ctx.axStaticTexts.contains(where: { $0.text == "Waiting on dependencies before resuming" }))

        // P2 #7 & P2 #8: Completed milestone with long 2-line title on compact phone (no title overlap!) AND narrow 260pt desktop (pill still present!)
        let longMilestone = FlowWorkItemModel(
            id: "w-long-ms",
            projectName: "superspace",
            title: "Eliminate Dual-Kawase shader banding across Dark Obsidian and Light Opal Retina displays",
            status: "review",
            derivedState: "review",
            verified: true,
            revision: 3,
            subItems: [
                FlowWorkItemModel(id: "w-ms-1", projectName: "superspace", parentId: "w-long-ms", title: "Sub 1", status: "done", derivedState: "done"),
                FlowWorkItemModel(id: "w-ms-2", projectName: "superspace", parentId: "w-long-ms", title: "Sub 2", status: "done", derivedState: "done")
            ]
        )
        let msSnap = FlowSnapshotModel(generatedAt: now, workItems: [longMilestone])
        let msState = WorkspaceState(hostURL: hostURL, demoMode: false)
        msState.isCompactPhoneLayout = true
        msState.supportsLocalDesktopPreviews = false
        msState.applyFlowSnapshot(msSnap)

        ctx.clearFrameLists()
        ctx.beginFrame(scale: 3.0, light: 0.0)
        WorkSurfaceView.render(
            ctx: ctx,
            state: msState,
            snapshot: msSnap,
            x: 14,
            bodyTopY: 44,
            bodyH: 700,
            width: 362,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 1170, 2532),
            hitClipRect: CGRect(x: 0, y: 0, width: 390, height: 844),
            canHit: true,
            isCompactPhone: true
        )
        // Completed `kind == "milestone"` auto-collapses to 1 quiet >= 44pt whisper line on compact phone & narrow desktop!
        let quietMilestone = FlowWorkItemModel(
            id: "w-long-ms",
            kind: "milestone",
            projectName: "superspace",
            title: "Ship complete Pure-Metal milestone with verified child tasks across macOS and iPhone",
            status: "done",
            derivedState: "done",
            milestoneTotalCount: 2,
            milestoneDoneCount: 2,
            milestoneCompleted: true,
            revision: 3,
            updatedAt: now,
            subItems: [
                FlowWorkItemModel(id: "w-ms-sub-1", projectName: "superspace", parentId: "w-long-ms", title: "Sub 1", status: "done", derivedState: "done", revision: 2),
                FlowWorkItemModel(id: "w-ms-sub-2", projectName: "superspace", parentId: "w-long-ms", title: "Sub 2", status: "done", derivedState: "done", revision: 2),
            ]
        )
        let msQuietSnap = FlowSnapshotModel(generatedAt: now, workItems: [quietMilestone])
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 3.0, light: 0.0)
        WorkSurfaceView.render(
            ctx: ctx,
            state: msState,
            snapshot: msQuietSnap,
            x: 14,
            bodyTopY: 44,
            bodyH: 700,
            width: 362,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 1170, 2532),
            hitClipRect: CGRect(x: 0, y: 0, width: 390, height: 844),
            canHit: true,
            isCompactPhone: true
        )
        let compactWhisperHit = try XCTUnwrap(ctx.hitRegions.first(where: {
            $0.action == .workSurfaceAction(.toggleQuietMilestoneExpanded(milestoneId: "w-long-ms"))
        }))
        XCTAssertGreaterThanOrEqual(compactWhisperHit.rectPt.height, 44.0)

        // Narrow 260pt desktop slot still emits clickable completed-milestone whisper!
        msState.isCompactPhoneLayout = false
        msState.supportsLocalDesktopPreviews = true
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        WorkSurfaceView.render(
            ctx: ctx,
            state: msState,
            snapshot: msQuietSnap,
            x: 12,
            bodyTopY: 44,
            bodyH: 600,
            width: 260,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 600, 1400),
            hitClipRect: CGRect(x: 0, y: 0, width: 300, height: 700),
            canHit: true,
            isCompactPhone: false
        )
        XCTAssertTrue(
            ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.toggleQuietMilestoneExpanded(milestoneId: "w-long-ms")) }),
            "Narrow desktop rows must keep the clickable completed-milestone whisper toggle"
        )

        // Pass-2 P1: Optimistically marking a blocker `done` clears displayed `blockingDependencies`,
        // but Goal launch / Resume Goal / Continue +5 MUST stay gated on the authoritative host snapshot until confirmed!
        let blockerItem = FlowWorkItemModel(id: "w-opt-blocker", projectName: "superspace", title: "Blocker", status: "active", derivedState: "active", revision: 1)
        let dependentGoal = FlowWorkItemModel(
            id: "w-opt-dep-goal",
            projectName: "superspace",
            title: "Dependent paused Goal",
            status: "blocked",
            derivedState: "blocked",
            stuck: true,
            blockingDependencies: [FlowWorkBlockingDependencyModel(id: "w-opt-blocker", title: "Blocker", status: "active")],
            sessionId: "sess-opt-dep",
            goalId: "goal-opt-dep",
            goalRevision: 2,
            goalStatus: "needs_human",
            goalCanResume: true,
            revision: 3
        )
        let optDepState = WorkspaceState(hostURL: hostURL, demoMode: false)
        let optDepCtrl = WorkspaceController(state: optDepState)
        optDepState.applyFlowSnapshot(FlowSnapshotModel(generatedAt: now, workItems: [blockerItem, dependentGoal]))
        // Simulate unconfirmed local optimistic Mark Done on the blocker
        optDepState.optimisticWorkOverridesById["w-opt-blocker"] = WorkspaceState.OptimisticWorkOverride(
            status: "done",
            derivedState: "done",
            snoozeUntilMs: nil,
            archived: false,
            baseRevision: 1,
            seq: 1
        )
        let displayedDependent = try XCTUnwrap(optDepState.findWorkItem(id: "w-opt-dep-goal", in: optDepState.effectiveFlowSnapshot!))
        XCTAssertNil(displayedDependent.blockingDependencies, "Optimistic override clears displayed dependency whisper")
        XCTAssertTrue(
            WorkDetailView.hasAuthoritativeBlockingDependencies(for: displayedDependent, in: optDepState),
            "Authoritative host snapshot still reports unmet blockingDependencies before host confirms"
        )
        optDepCtrl.handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: displayedDependent.id, createWorktree: true)))
        XCTAssertFalse(optDepState.goalLauncherSheet.isOpen, "Unconfirmed optimistic blocker completion must NOT unlock Start Goal")

        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        WorkDetailView.render(
            ctx: ctx,
            state: optDepState,
            item: displayedDependent,
            x: 24,
            bodyTopY: 40,
            width: 780,
            scrollOffset: 0,
            startCursorY: 0,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 1800, 2400),
            hitClipRect: CGRect(x: 0, y: 0, width: 900, height: 1200),
            canHit: true,
            isCompactPhone: false
        )
        XCTAssertFalse(ctx.hitRegions.contains(where: { if case .resumeFlowGoal = $0.action { return true }; return false }), "Optimistic blocker completion must NOT unlock Resume Goal before host confirms")
        XCTAssertFalse(ctx.hitRegions.contains(where: { if case .continueFlowGoal = $0.action { return true }; return false }), "Optimistic blocker completion must NOT unlock Continue +5 before host confirms")
    }

    // MARK: - PR B: ADHD-Calm `Tasks` (`Now` · `Milestones`) Redesign Tests

    private func makeCalmTasksMilestonesFixture(now: Double = 1_760_000_900_000) -> FlowSnapshotModel {
        let taskNeedsApprove = FlowWorkItemModel(
            id: "task-approve-1",
            kind: "task",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "ms-calm-launch",
            milestoneId: "ms-calm-launch",
            milestoneTitle: "v0.2 Calm Tasks",
            title: "Approve SQLite migration for milestone kind column",
            status: "active",
            derivedState: "needs_you",
            needsYouCount: 1,
            sessionId: "sess-db-1",
            backend: "claude",
            revision: 3,
            createdAt: now - 300_000,
            updatedAt: now - 60_000
        )
        let taskRootStuck = FlowWorkItemModel(
            id: "task-root-stuck-2",
            kind: "task",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "ms-calm-launch",
            milestoneId: "ms-calm-launch",
            milestoneTitle: "v0.2 Calm Tasks",
            title: "Fix Metal Retina glyph subpixel alignment on Light Opal",
            status: "blocked",
            derivedState: "blocked",
            stuck: true,
            stuckReason: "Check failed",
            isDownstreamBlockedOnly: false,
            sessionId: "sess-metal-2",
            backend: "codex",
            goalCheckPassed: false,
            revision: 4,
            createdAt: now - 250_000,
            updatedAt: now - 45_000
        )
        let taskDownstreamBlocked = FlowWorkItemModel(
            id: "task-downstream-3",
            kind: "task",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "ms-calm-launch",
            milestoneId: "ms-calm-launch",
            milestoneTitle: "v0.2 Calm Tasks",
            title: "Publish App Store TestFlight build after Metal fix",
            status: "blocked",
            derivedState: "blocked",
            stuck: true,
            stuckReason: "Blocked by dependency",
            isDownstreamBlockedOnly: true,
            blockingDependencies: [
                FlowWorkBlockingDependencyModel(id: "task-root-stuck-2", title: "Fix Metal Retina glyph subpixel alignment on Light Opal", status: "blocked")
            ],
            revision: 2,
            createdAt: now - 200_000,
            updatedAt: now - 40_000
        )
        let taskReadyToLand = FlowWorkItemModel(
            id: "task-ready-4",
            kind: "task",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "ms-calm-launch",
            milestoneId: "ms-calm-launch",
            milestoneTitle: "v0.2 Calm Tasks",
            title: "Add 1-line borderless Tasks header and Quick Capture drawer",
            status: "review",
            derivedState: "review",
            verified: true,
            sessionId: "sess-ui-4",
            backend: "claude",
            hasUnlandedWorktree: true,
            proof: FlowProofRefModel(kind: .branchDiffs, label: "Branch diff", sessionId: "sess-ui-4"),
            revision: 5,
            createdAt: now - 180_000,
            updatedAt: now - 30_000
        )
        let taskRunning1 = FlowWorkItemModel(
            id: "task-run-5",
            kind: "task",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "ms-calm-launch",
            milestoneId: "ms-calm-launch",
            milestoneTitle: "v0.2 Calm Tasks",
            title: "Run Swift warning-free build & unit verification suite",
            status: "active",
            derivedState: "working",
            working: true,
            ephemeralStep: "Running Swift tests…",
            activeBackends: ["codex"],
            activeWorkerCount: 1,
            sessionId: "sess-run-5",
            backend: "codex",
            revision: 2,
            createdAt: now - 120_000,
            updatedAt: now - 15_000
        )
        let taskDoneChild = FlowWorkItemModel(
            id: "task-done-child-6",
            kind: "task",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            parentId: "ms-calm-launch",
            milestoneId: "ms-calm-launch",
            milestoneTitle: "v0.2 Calm Tasks",
            title: "Ship Host Milestone API & smart Now filtering",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 3,
            createdAt: now - 400_000,
            updatedAt: now - 100_000
        )
        let activeMilestone = FlowWorkItemModel(
            id: "ms-calm-launch",
            kind: "milestone",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "v0.2 Calm Tasks",
            status: "active",
            derivedState: "active",
            milestoneTotalCount: 6,
            milestoneDoneCount: 1,
            milestoneCompleted: false,
            revision: 6,
            createdAt: now - 500_000,
            updatedAt: now - 15_000,
            subItems: [taskNeedsApprove, taskRootStuck, taskDownstreamBlocked, taskReadyToLand, taskRunning1, taskDoneChild]
        )

        let completedMilestone = FlowWorkItemModel(
            id: "ms-v01-launch",
            kind: "milestone",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "v0.1 Foundation",
            status: "done",
            derivedState: "done",
            milestoneTotalCount: 4,
            milestoneDoneCount: 4,
            milestoneCompleted: true,
            revision: 4,
            createdAt: now - 900_000,
            updatedAt: now - 450_000,
            subItems: [
                FlowWorkItemModel(id: "ms01-sub-1", projectKey: "/Users/oskar/superspace", projectName: "superspace", parentId: "ms-v01-launch", title: "Ship Tailscale pairing", status: "done", derivedState: "done", revision: 2),
                FlowWorkItemModel(id: "ms01-sub-2", projectKey: "/Users/oskar/superspace", projectName: "superspace", parentId: "ms-v01-launch", title: "Ship 120Hz Dual-Kawase glass", status: "done", derivedState: "done", revision: 2),
            ]
        )

        let upcomingMilestone = FlowWorkItemModel(
            id: "ms-voice-v2",
            kind: "milestone",
            projectKey: "/Users/oskar/superspace-ios",
            projectName: "superspace-ios",
            title: "Ari Voice Polish",
            status: "pending",
            derivedState: "pending",
            milestoneTotalCount: 2,
            milestoneDoneCount: 0,
            milestoneCompleted: false,
            revision: 1,
            createdAt: now - 350_000,
            updatedAt: now - 350_000,
            subItems: [
                FlowWorkItemModel(id: "msv2-sub-1", projectKey: "/Users/oskar/superspace-ios", projectName: "superspace-ios", parentId: "ms-voice-v2", title: "Tune live waveform spring response", status: "pending", derivedState: "pending", revision: 1),
                FlowWorkItemModel(id: "msv2-sub-2", projectKey: "/Users/oskar/superspace-ios", projectName: "superspace-ios", parentId: "ms-voice-v2", title: "Add Dynamic Island silence cue", status: "pending", derivedState: "pending", revision: 1),
            ]
        )

        let looseTaskOtherRepo = FlowWorkItemModel(
            id: "task-loose-ios-7",
            kind: "task",
            projectKey: "/Users/oskar/superspace-ios",
            projectName: "superspace-ios",
            title: "Audit iPhone 18 Pro keyboard safe-area clearance",
            status: "active",
            derivedState: "working",
            working: true,
            ephemeralStep: "Inspecting safe-area insets…",
            activeBackends: ["claude"],
            activeWorkerCount: 1,
            sessionId: "sess-ios-7",
            backend: "claude",
            revision: 2,
            createdAt: now - 100_000,
            updatedAt: now - 10_000
        )

        let looseDoneTask = FlowWorkItemModel(
            id: "task-loose-done-8",
            kind: "task",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Clean up obsolete Space backdrop shader warning",
            status: "done",
            derivedState: "done",
            verified: true,
            revision: 2,
            createdAt: now - 600_000,
            updatedAt: now - 500_000
        )

        let digest = FlowDigestModel(
            readyCount: 1,
            distinctProjects: ["superspace", "superspace-ios"],
            highlights: [],
            spokenBrief: "1 ready to land, 1 blocked",
            workBriefItems: [
                FlowWorkBriefItemModel(ordinal: 1, workId: "task-ready-4", status: "review", derivedState: "review", label: "Add 1-line borderless Tasks header", projectName: "superspace", verified: true, hasUnlandedWorktree: true),
                FlowWorkBriefItemModel(ordinal: 2, workId: "task-root-stuck-2", status: "blocked", derivedState: "blocked", label: "Fix Metal Retina glyph alignment", projectName: "superspace"),
            ],
            reviewWorkCount: 1,
            verifiedWorkCount: 1,
            blockedWorkCount: 1,
            runningWorkCount: 2
        )

        return FlowSnapshotModel(
            generatedAt: now,
            focus: nil,
            decisions: [],
            snoozed: [],
            streams: [],
            outcomes: [],
            workingCount: 2,
            needsYouCount: 1,
            openDecisionCount: 0,
            goalsWaitingCount: 0,
            workItems: [activeMilestone, completedMilestone, upcomingMilestone, looseTaskOtherRepo, looseDoneTask],
            unlinkedActiveSessions: [],
            runningWorkCount: 2,
            digest: digest
        )
    }

    func testCalmTasksNowVsMilestonesDownstreamSuppressionQuickCaptureRepoFilterAndColorBudget() throws {
        let now: Double = 1_760_000_900_000
        let snap = makeCalmTasksMilestonesFixture(now: now)
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .now
        state.applyFlowSnapshot(snap)

        // 1. User-facing "Flow" retired -> "Tasks", `Now` & `Milestones`
        XCTAssertEqual(CompanionSlotKind.flow.label, "Tasks")
        XCTAssertEqual(CompactPhonePosture.flow.label, "Tasks")
        XCTAssertEqual(FlowDisplayMode.now.label, "Now")
        XCTAssertEqual(FlowDisplayMode.milestones.label, "Milestones")

        // 2. `Now` projection: excludes raw milestones & excludes `isDownstreamBlockedOnly == true`, preserves priority order!
        let nowProj = state.buildNowProjection(in: snap)
        XCTAssertEqual(nowProj.entries.map(\.id), ["work:task-approve-1", "work:task-root-stuck-2", "work:task-ready-4"])
        XCTAssertFalse(nowProj.entries.contains(where: { $0.workItem?.isMilestone == true }), "Raw milestones must NEVER appear in Now")
        XCTAssertFalse(nowProj.entries.contains(where: { $0.workItem?.id == "task-downstream-3" }), "isDownstreamBlockedOnly tasks must stay out of Now")
        XCTAssertFalse(nowProj.splitIntoSections, "Zero section headers when Now has <= 7 items")
        XCTAssertEqual(nowProj.entries[0].contextLabel, "v0.2 Calm Tasks", "Milestone title surfaces quietly as muted context in Now")
        XCTAssertEqual(nowProj.runningTasks.map(\.id), ["task-loose-ios-7", "task-run-5"])
        XCTAssertEqual(nowProj.runningCount, 2)

        // 2B. Strict 1-Dot Color Budget: neutral micro-verbs + single semantic 6pt glyph tone + <= 0.05 hover/selection wash
        XCTAssertEqual(nowProj.entries[0].verb, "Approve")
        XCTAssertEqual(nowProj.entries[0].glyphTone, .amber)
        XCTAssertEqual(nowProj.entries[1].verb, "Check failed")
        XCTAssertEqual(nowProj.entries[1].glyphTone, .coral)
        XCTAssertEqual(nowProj.entries[2].verb, "Ready to land")
        XCTAssertEqual(nowProj.entries[2].glyphTone, .emeraldRing)
        let downstreamItem = try XCTUnwrap(state.findWorkItem(id: "task-downstream-3", in: snap))
        XCTAssertEqual(WorkspaceState.calmWorkRowMicroVerb(for: downstreamItem, referenceNowMs: now), "Queued")
        XCTAssertEqual(WorkspaceState.calmWorkRowGlyphTone(for: downstreamItem, referenceNowMs: now), .monochrome)
        for lightVal: Float in [0.0, 1.0] {
            let pal = ThemePalette.make(light: lightVal)
            XCTAssertLessThanOrEqual(WorkSurfaceView.calmRowWashFill(pal: pal, selected: true).w, 0.05)
            XCTAssertLessThanOrEqual(WorkSurfaceView.calmRowWashFill(pal: pal, selected: false).w, 0.05)
        }

        // 2C. Overflow > 7 items in `Now` splits into ONLY 2 monochrome headers (`Action needed` / `Ready to land`)
        var manyItems: [FlowWorkItemModel] = []
        for idx in 1...8 {
            manyItems.append(FlowWorkItemModel(
                id: "ov-\(idx)",
                projectName: "superspace",
                title: "Task \(idx)",
                status: idx <= 4 ? "blocked" : "review",
                derivedState: idx <= 4 ? "blocked" : "review",
                verified: idx > 4,
                stuck: idx <= 4 ? true : nil,
                stuckReason: idx <= 4 ? "Check failed" : nil,
                revision: 1,
                updatedAt: now - Double(idx * 1000)
            ))
        }
        let overflowProj = state.buildNowProjection(in: FlowSnapshotModel(generatedAt: now, workItems: manyItems))
        XCTAssertTrue(overflowProj.splitIntoSections)
        XCTAssertEqual(overflowProj.actionNeeded.count, 4)
        XCTAssertEqual(overflowProj.readyToLand.count, 4)

        // 3. `Milestones` projection: active milestones expanded, completed & untouched upcoming auto-collapsed, multi-repo filter!
        let mileProj = state.buildMilestonesProjection(in: snap)
        XCTAssertEqual(mileProj.distinctRepos.map(\.label), ["superspace", "superspace-ios"])
        XCTAssertEqual(mileProj.activeMilestones.map(\.milestone.id), ["ms-calm-launch"])
        XCTAssertEqual(mileProj.activeMilestones[0].doneCount, 1)
        XCTAssertEqual(mileProj.activeMilestones[0].totalCount, 6)
        XCTAssertEqual(mileProj.activeMilestones[0].activeBackends, ["codex"])
        XCTAssertEqual(mileProj.quietMilestones.map(\.milestone.id), ["ms-voice-v2", "ms-v01-launch"])
        XCTAssertTrue(mileProj.quietMilestones.allSatisfy(\.autoCollapsed))
        XCTAssertEqual(mileProj.otherTasks.map(\.id), ["task-loose-ios-7"])
        XCTAssertEqual(mileProj.completedTasks.map(\.id), ["task-loose-done-8"])

        // Cycling `All repos ▾` filter cycles nil -> superspace -> superspace-ios -> nil
        XCTAssertNil(state.workSelectedRepoFilter)
        controller.handle(action: .workSurfaceAction(.cycleMilestonesRepoFilter))
        XCTAssertEqual(state.workSelectedRepoFilter, "/Users/oskar/superspace")
        XCTAssertTrue(state.buildMilestonesProjection(in: snap).otherTasks.isEmpty)
        controller.handle(action: .workSurfaceAction(.cycleMilestonesRepoFilter))
        XCTAssertEqual(state.workSelectedRepoFilter, "/Users/oskar/superspace-ios")
        XCTAssertEqual(state.buildMilestonesProjection(in: snap).otherTasks.map(\.id), ["task-loose-ios-7"])
        controller.handle(action: .workSurfaceAction(.cycleMilestonesRepoFilter))
        XCTAssertNil(state.workSelectedRepoFilter)

        // 4. On-demand Quick Capture: hidden by default, opens via `C` or `+`, toggles `Task | Milestone`, tucks away on `Esc`!
        XCTAssertFalse(state.workQuickCaptureOpen)
        let pressC = KeyEvent(keyCode: 8, characters: "c", charactersIgnoringModifiers: "c")
        if case .handled = KeyEventRouter.route(event: pressC, controller: controller, scene: nil) {
            // Expected
        } else {
            XCTFail("Pressing C in Tasks must unfold Quick Capture")
        }
        XCTAssertTrue(state.workQuickCaptureOpen)
        XCTAssertTrue(state.workQuickCaptureFocused)
        XCTAssertEqual(state.workQuickCaptureKind, .task)

        controller.handle(action: .workSurfaceAction(.toggleQuickCaptureStartGoal))
        XCTAssertTrue(state.workQuickCaptureStartGoal)
        controller.handle(action: .workSurfaceAction(.setQuickCaptureKind(.milestone)))
        XCTAssertEqual(state.workQuickCaptureKind, .milestone)
        XCTAssertFalse(state.workQuickCaptureStartGoal, "Switching Quick Capture to Milestone clears task-only Run as Goal")
        XCTAssertFalse(state.workQuickCaptureCreateWorktree)
        XCTAssertTrue(WorkSurfaceHitAction.cycleQuickCaptureRepo.isQuickCaptureAction)

        let pressEsc = KeyEvent(keyCode: 53)
        if case .handled = KeyEventRouter.route(event: pressEsc, controller: controller, scene: nil) {
            // Expected
        } else {
            XCTFail("Pressing Esc in Quick Capture must tuck it away")
        }
        XCTAssertFalse(state.workQuickCaptureOpen)
        XCTAssertFalse(state.workQuickCaptureFocused)

        // 5. Render iPhone `Now` header check: ONLY 4 header controls (`Now`, `Milestones`, `Routines`, `+`), zero `[Status|Project]`, zero `Show done` switch!
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        state.isCompactPhoneLayout = true
        state.supportsLocalDesktopPreviews = false
        state.flowDisplayMode = .now
        ctx.beginFrame(scale: 3.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 390, height: 760), isFullscreenSlot: true, expClamped: 0, alpha: 1.0, isCompactPhone: true)
        let phoneNowHeaderHits = ctx.hitRegions.filter { $0.rectPt.minY < 46 }
        XCTAssertEqual(phoneNowHeaderHits.count, 4, "iPhone Now header must have ONLY 4 controls (`Now`, `Milestones`, `Routines`, `+`)")
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.toggleNowRunningExpanded) }), "Now must render collapsed `N running quietly ▸` footer")
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .toggleFlowCatchUp }), "Now must render ephemeral 1-line Brief whisper")
        XCTAssertFalse(ctx.secondaryTextFields.contains(where: { $0.id == .workQuickCapture }), "Quick Capture must stay hidden by default")

        // Render iPhone `Milestones`: `All repos ▾` visible when >1 repo, bottom `Completed · N ▸` disclosure present, zero `[Status|Project]` bar!
        state.flowDisplayMode = .milestones
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 3.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 390, height: 760), isFullscreenSlot: true, expClamped: 0, alpha: 1.0, isCompactPhone: true)
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.cycleMilestonesRepoFilter) }), "Milestones must show borderless `All repos ▾` when >1 repo exists")
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.toggleShowDone) }), "Milestones must render quiet bottom `Completed · N ▸` disclosure")
        XCTAssertFalse(ctx.hitRegions.contains(where: { if case .workSurfaceAction(.setGrouping) = $0.action { return true }; return false }))
    }

    /// Env-gated headless macOS Retina (2880×1800) screenshot generator for PR B visual audit
    /// (`SUPERSPACE_CALM_TASKS_SCREENSHOT_DIR=/abs/dir`).
    func testCalmTasksHeadlessRetinaMacScreenshots() throws {
        guard let outDir = ProcessInfo.processInfo.environment["SUPERSPACE_CALM_TASKS_SCREENSHOT_DIR"], !outDir.isEmpty else {
            return
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available for offscreen screenshot capture")
        }
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        let renderer = try MetalRenderer(
            device: device,
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider()
        )
        let desktopSize = CGSize(width: 1440, height: 900) // 2x -> 2880x1800 Retina!
        let snap = makeCalmTasksMilestonesFixture()

        let variants: [(filename: String, mode: FlowDisplayMode, light: Bool)] = [
            ("mac-now-dark.png", .now, false),
            ("mac-now-light.png", .now, true),
            ("mac-milestones-dark.png", .milestones, false),
            ("mac-milestones-light.png", .milestones, true),
        ]

        for v in variants {
            let s = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            s.connected = true
            s.paired = true
            s.companionSlots = [.flow]
            s.activeFullscreenSlotIndex = 0
            s.flowDisplayMode = v.mode
            s.applyFlowSnapshot(snap)
            s.setLightMode(v.light)
            s.themeSpring.snap(to: v.light ? 1.0 : 0.0)
            s.snapSpaceSlotTransitions()
            let path = (outDir as NSString).appendingPathComponent(v.filename)
            let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
            XCTAssertNotNil(tex, "Failed to render \(v.filename)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Missing PNG \(path)")
        }
    }

    // MARK: - PR #57 Blind Audit & Visual Craft Regression Coverage (All 7 Code P1s + 14 Code P2s + Visual P1/P2s)

    func testPR57AuditFixesAllP1AndP2Regressions() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let nowMs: Double = 1_750_000_000_000
        let sharedAtlas = CoreTextAtlas(device: device)
        func makeFlowTestContext() -> RenderContext {
            let ctx = RenderContext(atlas: sharedAtlas, selection: NativeTextSelectionController())
            ctx.beginFrame(scale: 2.0, light: 0.0)
            return ctx
        }

        // --- P1 #1: `Now` Quick Capture NEVER routes typed text or Return to active chat composer ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let ctrl = WorkspaceController(state: state)
            state.companionSlots = [.flow]
            state.flowDisplayMode = .now
            state.applyFlowSnapshot(makeCalmTasksMilestonesFixture())
            state.composerEditor.reset(text: "")

            // Press `C` in `Now` -> opens & focuses Quick Capture
            let cRoute = KeyEventRouter.route(
                event: KeyEvent(keyCode: 8, characters: "c", charactersIgnoringModifiers: "c"),
                controller: ctrl,
                scene: nil
            )
            XCTAssertEqual(cRoute, .handled(resetCaret: false))
            XCTAssertTrue(state.workQuickCaptureOpen)
            XCTAssertTrue(state.workQuickCaptureFocused)
            XCTAssertFalse(state.composerFocused)

            // Typing printable char in `Now` Quick Capture routes strictly to `.secondary(.workQuickCapture)`
            let charRoute = KeyEventRouter.route(
                event: KeyEvent(keyCode: 4, characters: "h", charactersIgnoringModifiers: "h"),
                controller: ctrl,
                scene: nil
            )
            XCTAssertEqual(charRoute, .interpretTextInput(.secondary(.workQuickCapture)))
            XCTAssertEqual(state.composerEditor.text, "", "Typing in Now Quick Capture must NEVER leak into composer")

            // Pressing Return in `Now` Quick Capture submits Quick Capture, NEVER `.submitComposer`!
            state.workQuickCaptureEditor.reset(text: "Private task from Now")
            let retRoute = KeyEventRouter.route(
                event: KeyEvent(keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r"),
                controller: ctrl,
                scene: nil
            )
            XCTAssertEqual(retRoute, .handled(resetCaret: false))
            XCTAssertEqual(state.composerEditor.text, "")
            XCTAssertFalse(state.workQuickCaptureOpen)
        }

        // --- P1 #2, P1 #3, Visual P1 #1: Live runtime requests survive snoozed/terminal linked tasks,
        //     clicking linked decision opens triage (NOT WorkDetail), and duplicate Allow Bash rows carry distinguishing context ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            state.companionSlots = [.flow]
            state.flowDisplayMode = .now

            let snoozedTask = FlowWorkItemModel(
                id: "w-snoozed", projectKey: "/repo/acme", projectName: "acme-app",
                title: "Snoozed work", status: "active", derivedState: "needs_you",
                snoozedUntil: nowMs + 600_000, revision: 1
            )
            let doneTask = FlowWorkItemModel(
                id: "w-done", projectKey: "/repo/acme", projectName: "acme-app",
                title: "Done work", status: "done", derivedState: "done", revision: 1
            )
            let appr1 = FlowItemModel(
                id: "appr-1", kind: .approval, sessionId: "s-1", sessionTitle: "API refactor",
                projectName: "acme-app", backend: "claude", revision: "rev-1",
                title: "Allow Bash", summary: "npm test", createdAt: nowMs - 2000,
                requestId: "req-1", workId: "w-snoozed"
            )
            let appr2 = FlowItemModel(
                id: "appr-2", kind: .approval, sessionId: "s-2", sessionTitle: "Release script",
                projectName: "acme-app", backend: "codex", revision: "rev-2",
                title: "Allow Bash", summary: "git push origin main", createdAt: nowMs - 1000,
                requestId: "req-2", workId: "w-done"
            )
            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: appr1, decisions: [appr1, appr2],
                snoozed: [], streams: [], outcomes: [], workingCount: 0, needsYouCount: 2,
                workItems: [snoozedTask, doneTask]
            )
            state.applyFlowSnapshot(snap)

            let proj = state.buildNowProjection(in: snap)
            XCTAssertEqual(proj.entries.map(\.id), ["appr-1", "appr-2"],
                           "Live runtime approvals linked to snoozed/terminal tasks must NEVER be dropped from Now")
            XCTAssertNotEqual(proj.entries[0].contextLabel, proj.entries[1].contextLabel,
                              "Duplicate-title approvals must carry distinguishing context")
            XCTAssertTrue(proj.entries[0].contextLabel?.contains("npm test") == true)
            XCTAssertTrue(proj.entries[1].contextLabel?.contains("git push origin main") == true)

            let ctx = makeFlowTestContext()
            FlowSurfaceView.render(
                ctx: ctx, state: state,
                rectPt: CGRect(x: 0, y: 0, width: 390, height: 844),
                isFullscreenSlot: true, expClamped: 0, alpha: 1.0, isCompactPhone: true
            )
            XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.openNowTriageFlowItem("appr-1")) }),
                          "Clicking a linked decision in Now MUST open decision triage, NOT WorkDetail")
            XCTAssertFalse(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.openWorkDetail("w-snoozed")) }))
            // P2 #16: Decision rows also record frames for J/K scrolling
            XCTAssertNotNil(state.workRowFramesById["appr-1"])
            XCTAssertNotNil(state.workRowFramesById["appr-2"])
        }

        // --- P1 #4: Optimistic Flow snooze/unsnooze/resolve preserve `workItems` ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let ctrl = WorkspaceController(state: state)
            let w1 = FlowWorkItemModel(id: "w-keep", projectName: "superspace", title: "Keep me", status: "active", derivedState: "working", working: true, revision: 1)
            let dec = FlowItemModel(
                id: "dec:art-1", kind: .decision, sessionId: "s-1", sessionTitle: "Arch",
                projectName: "superspace", backend: "claude", revision: "r1",
                title: "Pick strategy", summary: "", createdAt: nowMs - 500, artifactId: "art-1", workId: "w-keep"
            )
            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: dec, decisions: [dec], snoozed: [],
                streams: [], outcomes: [], workingCount: 1, needsYouCount: 0, openDecisionCount: 1,
                workItems: [w1], runningWorkCount: 1
            )
            state.applyFlowSnapshot(snap)

            ctrl.handle(action: .snoozeFlowItem(itemId: "dec:art-1", revision: "r1", durationMs: 900_000))
            XCTAssertEqual(state.flowSnapshot?.workItems.map(\.id), ["w-keep"], "Optimistic snooze must preserve workItems")
            XCTAssertEqual(state.flowSnapshot?.snoozed.first?.workId, "w-keep")

            ctrl.handle(action: .unsnoozeFlowItem("dec:art-1"))
            XCTAssertEqual(state.flowSnapshot?.workItems.map(\.id), ["w-keep"], "Optimistic unsnooze must preserve workItems")
            XCTAssertEqual(state.flowSnapshot?.decisions.first?.workId, "w-keep")

            ctrl.handle(action: .submitDecisionChoice(artifactId: "art-1", optionId: "opt-a", expectedRevision: 1))
            XCTAssertEqual(state.flowSnapshot?.workItems.map(\.id), ["w-keep"], "Optimistic resolve must preserve workItems")
        }

        // --- P1 #5: Canceling a milestone promotes its unfinished children into `Other tasks` & active repos ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let openChild = FlowWorkItemModel(
                id: "w-child-open", projectKey: "/repo/beta", projectName: "beta-app",
                parentId: "m-canceled", title: "Surviving child", status: "active", derivedState: "working", working: true, revision: 1
            )
            let canceledMilestone = FlowWorkItemModel(
                id: "m-canceled", kind: "milestone", projectKey: "/repo/alpha", projectName: "alpha-app",
                title: "Canceled release", status: "canceled", derivedState: "canceled",
                revision: 2, subItems: [openChild]
            )
            let otherAlpha = FlowWorkItemModel(
                id: "w-alpha", projectKey: "/repo/alpha", projectName: "alpha-app",
                title: "Alpha task", status: "pending", derivedState: "pending", revision: 1
            )
            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: nil, decisions: [], snoozed: [],
                streams: [], outcomes: [], workingCount: 1, needsYouCount: 0,
                workItems: [canceledMilestone, otherAlpha]
            )
            let mProj = state.buildMilestonesProjection(in: snap)
            XCTAssertTrue(mProj.otherTasks.contains(where: { $0.id == "w-child-open" }),
                          "Unfinished children of canceled milestones must promote into Other tasks")
            XCTAssertEqual(Set(mProj.distinctRepos.map(\.key)), Set(["/repo/alpha", "/repo/beta"]),
                           "Promoted children's repos must remain registered in distinctRepos")
        }

        // --- P1 #6 & Visual P1 #2: Working review task stays Running; downstream-blocked review suppressed from Now; ready review gets emeraldRing + Ready to land ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let workingReview = FlowWorkItemModel(
                id: "w-working-rev", projectName: "superspace", title: "Still iterating",
                status: "review", derivedState: "review", working: true, hasUnlandedWorktree: true, revision: 1
            )
            let blockedReview = FlowWorkItemModel(
                id: "w-blocked-rev", projectName: "superspace", title: "Dep reopened",
                status: "review", derivedState: "review", working: false, isDownstreamBlockedOnly: true, revision: 1
            )
            let cleanReview = FlowWorkItemModel(
                id: "w-clean-rev", projectName: "superspace", title: "Ready task",
                status: "review", derivedState: "review", working: false, revision: 1
            )
            XCTAssertEqual(WorkspaceState.calmWorkRowMicroVerb(for: workingReview, referenceNowMs: nowMs), "Running")
            XCTAssertEqual(WorkspaceState.calmWorkRowMicroVerb(for: blockedReview, referenceNowMs: nowMs), "Queued")
            XCTAssertEqual(WorkspaceState.calmWorkRowMicroVerb(for: cleanReview, referenceNowMs: nowMs), "Ready to land")
            XCTAssertEqual(WorkspaceState.calmWorkRowGlyphTone(for: cleanReview, referenceNowMs: nowMs), .emeraldRing)

            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: nil, decisions: [], snoozed: [],
                streams: [], outcomes: [], workingCount: 1, needsYouCount: 0,
                workItems: [workingReview, blockedReview, cleanReview]
            )
            let nowProj = state.buildNowProjection(in: snap)
            XCTAssertEqual(nowProj.entries.map(\.id), ["work:w-clean-rev"])
            XCTAssertEqual(nowProj.entries[0].glyphTone, .emeraldRing)
            XCTAssertEqual(nowProj.entries[0].verb, "Ready to land")
            XCTAssertEqual(nowProj.runningTasks.map(\.id), ["w-working-rev"])
        }

        // --- P1 #7: `H` snooze & `WorkDetail` round-trip in `Now` never snoozes unrelated decision ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let ctrl = WorkspaceController(state: state)
            state.companionSlots = [.flow]
            state.flowDisplayMode = .now
            let snap = makeCalmTasksMilestonesFixture()
            state.applyFlowSnapshot(snap)

            ctrl.openWorkDetail(workId: "task-root-stuck-2")
            XCTAssertEqual(state.selectedFlowItemId, "work:task-root-stuck-2")
            ctrl.closeWorkDetail()
            XCTAssertEqual(state.selectedFlowItemId, "work:task-root-stuck-2")
            XCTAssertNil(state.resolvedFocusedFlowItem(in: snap), "Concrete work:<id> selection must NOT fall back to first decision")

            // Live refresh preserves `work:task-root-stuck-2`
            state.applyFlowSnapshot(snap)
            XCTAssertEqual(state.selectedFlowItemId, "work:task-root-stuck-2")

            // Pressing `H` snoozes `task-root-stuck-2` (NOT an unrelated decision!)
            let initialDecisionCount = state.flowSnapshot?.decisions.count ?? 0
            XCTAssertTrue(ctrl.handleFlowKeyCommand(.snooze))
            XCTAssertEqual(state.flowSnapshot?.decisions.count, initialDecisionCount, "H on selected work task must NOT snooze unrelated decision")
            XCTAssertNotNil(state.optimisticWorkOverridesById["task-root-stuck-2"]?.snoozeUntilMs)
        }

        // --- P2 #8: Phantom parent `Approve` rows suppressed when attention is inherited from child task or descendant session ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            state.sessions = [
                SessionItem(id: "s-parent", title: "Parent", projectName: "superspace", cwd: "/repo/ss", backend: "claude", status: "working", attention: nil, outcome: nil, glance: nil, lastActivity: nowMs, pendingCount: 0),
                SessionItem(id: "s-child", title: "Child", projectName: "superspace", cwd: "/repo/ss", backend: "codex", status: "needs_you", attention: "approval", outcome: nil, glance: nil, lastActivity: nowMs, pendingCount: 1, parent: "s-parent"),
            ]
            let childDec = FlowItemModel(
                id: "appr-child", kind: .approval, sessionId: "s-child", sessionTitle: "Child",
                projectName: "superspace", backend: "codex", revision: "r1",
                title: "Allow Bash", summary: "swift test", createdAt: nowMs - 100
            )
            let parentWork = FlowWorkItemModel(
                id: "w-parent-inh", projectName: "superspace", title: "Parent task",
                status: "active", derivedState: "needs_you", needsYouCount: 1, sessionId: "s-parent", revision: 1
            )
            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: childDec, decisions: [childDec], snoozed: [],
                streams: [], outcomes: [], workingCount: 1, needsYouCount: 1, workItems: [parentWork]
            )
            let nowProj = state.buildNowProjection(in: snap)
            XCTAssertEqual(nowProj.entries.map(\.id), ["appr-child"], "Parent with purely inherited descendant session attention must NOT emit phantom Approve row")
        }

        // --- P2 #9: Running footer count matches expanded list 1:1 including unlinked running sessions ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let unlinked = FlowUnlinkedSessionModel(
                sessionId: "s-unlinked-run", title: "Ad-hoc script", projectName: "superspace",
                backend: "codex", status: "working", lastActivity: nowMs
            )
            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: nil, decisions: [], snoozed: [],
                streams: [], outcomes: [], workingCount: 5, needsYouCount: 0,
                workItems: [], unlinkedActiveSessions: [unlinked]
            )
            state.applyFlowSnapshot(snap)
            let nowProj = state.buildNowProjection(in: snap)
            XCTAssertEqual(nowProj.runningCount, 1)
            XCTAssertEqual(nowProj.runningUnlinkedSessions.map(\.sessionId), ["s-unlinked-run"])
            state.nowRunningExpanded = true
            XCTAssertEqual(state.navigableNowIds(in: snap), ["session:s-unlinked-run"])
        }

        // --- P2 #10: Repo filter strips other-repo children under BOTH milestones AND loose parent tasks ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let subA = FlowWorkItemModel(id: "sub-a", projectKey: "/repo/a", projectName: "repo-a", parentId: "m-multi", title: "Child A", status: "active", derivedState: "working", working: true, revision: 1)
            let subB = FlowWorkItemModel(id: "sub-b", projectKey: "/repo/b", projectName: "repo-b", parentId: "m-multi", title: "Child B", status: "pending", derivedState: "pending", revision: 1)
            let mMulti = FlowWorkItemModel(id: "m-multi", kind: "milestone", projectKey: "/repo/a", projectName: "repo-a", title: "Multi", status: "active", derivedState: "working", milestoneTotalCount: 2, milestoneDoneCount: 0, revision: 1, subItems: [subA, subB])
            let looseSubB = FlowWorkItemModel(id: "loose-sub-b", projectKey: "/repo/b", projectName: "repo-b", parentId: "loose-a", title: "Loose Child B", status: "pending", derivedState: "pending", revision: 1)
            let looseA = FlowWorkItemModel(id: "loose-a", projectKey: "/repo/a", projectName: "repo-a", title: "Loose A", status: "active", derivedState: "active", revision: 1, subItems: [looseSubB])
            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: nil, decisions: [], snoozed: [],
                streams: [], outcomes: [], workingCount: 1, needsYouCount: 0,
                workItems: [mMulti, looseA]
            )
            state.workSelectedRepoFilter = "/repo/a"
            let mProj = state.buildMilestonesProjection(in: snap)
            XCTAssertEqual(mProj.activeMilestones.first?.openTasks.map(\.id), ["sub-a"], "Multi-repo milestone must filter out repo-b child")
            XCTAssertEqual(mProj.otherTasks.first?.subItems.map(\.id), [], "Loose task parent must filter out repo-b child")
            XCTAssertFalse(state.navigableMilestonesWorkIds(in: snap).contains("sub-b"))
            XCTAssertFalse(state.navigableMilestonesWorkIds(in: snap).contains("loose-sub-b"))
        }

        // --- P2 #11, #12, #13, #14, #15, #17, #18, #21 ---
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let ctrl = WorkspaceController(state: state)
            state.companionSlots = [.flow]
            state.flowDisplayMode = .now
            state.connected = true

            // P2 #21: Before first FlowSnapshot arrives, do NOT emit "All clear"
            let loadingCtx = makeFlowTestContext()
            FlowSurfaceView.render(
                ctx: loadingCtx, state: state,
                rectPt: CGRect(x: 0, y: 0, width: 640, height: 600),
                isFullscreenSlot: true, expClamped: 0, alpha: 1.0, isCompactPhone: false
            )
            XCTAssertFalse(loadingCtx.axStaticTexts.contains(where: { $0.text == "All clear" }),
                           "Must never claim All clear before first FlowSnapshot arrives")

            // P2 #11: Completed cache deduplication & eviction on collapse/archive
            let liveSub = FlowWorkItemModel(id: "w-dup", projectName: "superspace", title: "Live", status: "done", derivedState: "done", revision: 2)
            let liveParent = FlowWorkItemModel(id: "w-live-p", projectName: "superspace", title: "Live P", status: "active", derivedState: "active", revision: 1, subItems: [liveSub])
            let archivedCached = FlowWorkItemModel(id: "w-arch-c", projectName: "superspace", title: "Archived", status: "done", derivedState: "done", revision: 1, archivedAt: nowMs - 10)
            let canceledLoose = FlowWorkItemModel(id: "w-canc-loose", projectName: "superspace", title: "Canceled task", status: "canceled", derivedState: "canceled", revision: 1)
            let emptyMile = FlowWorkItemModel(id: "m-empty", kind: "milestone", projectName: "superspace", title: "Empty Milestone", status: "pending", derivedState: "pending", milestoneTotalCount: 0, milestoneDoneCount: 0, revision: 1)
            let snap = FlowSnapshotModel(
                generatedAt: nowMs, focus: nil, decisions: [], snoozed: [],
                streams: [], outcomes: [], workingCount: 0, needsYouCount: 0,
                workItems: [liveParent, emptyMile]
            )
            state.workShowDone = true
            state.workItemsWithDone = [liveSub, archivedCached, canceledLoose]
            let raw = state.rawWorkItems(in: snap)
            XCTAssertFalse(raw.contains(where: { $0.id == "w-dup" }), "Completed cache must deduplicate nested live IDs")
            XCTAssertFalse(raw.contains(where: { $0.id == "w-arch-c" }), "Completed cache must never resurrect archived items")
            XCTAssertTrue(raw.contains(where: { $0.id == "w-canc-loose" }))

            // P2 #13: Canceled loose task reports Canceled & monochrome (not Done)
            XCTAssertEqual(WorkspaceState.calmWorkRowMicroVerb(for: canceledLoose, referenceNowMs: nowMs), "Canceled")
            XCTAssertEqual(WorkspaceState.calmWorkRowGlyphTone(for: canceledLoose, referenceNowMs: nowMs), .monochrome)

            // P2 #12: Empty milestone opens WorkDetail directly on tap
            state.flowDisplayMode = .milestones
            state.applyFlowSnapshot(snap)
            let mileCtx = makeFlowTestContext()
            FlowSurfaceView.render(
                ctx: mileCtx, state: state,
                rectPt: CGRect(x: 0, y: 0, width: 390, height: 844),
                isFullscreenSlot: true, expClamped: 0, alpha: 1.0, isCompactPhone: true
            )
            XCTAssertTrue(mileCtx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.openWorkDetail("m-empty")) }),
                          "Empty milestones must provide a direct touch route to WorkDetail")

            // P2 #11 collapse clears cache
            ctrl.handle(action: .workSurfaceAction(.toggleShowDone))
            XCTAssertFalse(state.workShowDone)
            XCTAssertNil(state.workItemsWithDone)

            // P2 #14: Tapping already-selected Quick Capture kind preserves retry operationId
            state.workQuickCaptureKind = .task
            let opId = ctrl.resolveQuickCaptureOperationId(title: "Retry me", kind: .task, startGoal: false, createWorktree: false, cwd: "/repo")
            ctrl.handle(action: .workSurfaceAction(.setQuickCaptureKind(.task)))
            XCTAssertEqual(state.pendingQuickCaptureOperationId, opId, "No-op kind tap must preserve idempotency operationId")

            // P2 #15: Command Palette hides Start Goal in Worktree for milestones
            let palette = CommandPaletteController()
            palette.open(state: state)
            palette.updateQuery("Empty Milestone", state: state)
            XCTAssertTrue(palette.enterActionPanel())
            XCTAssertFalse(palette.filteredSubActions.contains(where: {
                if case .startWorkItemGoalInWorktree = $0.action { return true }
                return false
            }), "Command Palette must NOT advertise Start Goal in Worktree on milestones")

            // P2 #17 & #18: `⌘Z` Undo works in `Now`, Undo toast clears bottom composer >= 108pt, and `workErrorsById` renders inline in `Now`
            state.flowDisplayMode = .now
            state.workErrorsById["w-live-p"] = "Archive conflict (409)"
            state.activeWorkUndoToast = WorkspaceState.WorkUndoToast(
                id: 1, workId: "w-live-p", title: "Live P", label: "Marked done",
                kind: .status(previousStatus: "active", previousDerivedState: "active", appliedStatus: "done"),
                baseRevision: 1, expiresAt: state.elapsedTime + 5.0
            )
            state.workUndoToastSpring.snap(to: 1.0)
            let nowUndoCtx = makeFlowTestContext()
            let nowCanvasH: CGFloat = 844
            FlowSurfaceView.render(
                ctx: nowUndoCtx, state: state,
                rectPt: CGRect(x: 0, y: 0, width: 390, height: nowCanvasH),
                isFullscreenSlot: true, expClamped: 0, alpha: 1.0, isCompactPhone: true
            )
            XCTAssertTrue(nowUndoCtx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.dismissWorkError(workId: "w-live-p")) }),
                          "Now view must render workErrorsById inline with a Dismiss action")
            let undoHit = try XCTUnwrap(nowUndoCtx.hitRegions.first(where: { $0.action == .workSurfaceAction(.undoWorkMutation) }))
            XCTAssertGreaterThanOrEqual(undoHit.rectPt.height, 44.0)
            XCTAssertLessThanOrEqual(undoHit.rectPt.maxY, nowCanvasH - 108.0 + 1.0,
                                     "Undo toast must lift >= 108pt above bottom Sky composer")

            let cmdZ = KeyEventRouter.route(
                event: KeyEvent(keyCode: 6, characters: "z", charactersIgnoringModifiers: "z", modifiers: .command),
                controller: ctrl,
                scene: nil
            )
            XCTAssertEqual(cmdZ, .handled(resetCaret: false))
            XCTAssertNil(state.activeWorkUndoToast, "⌘Z must trigger Undo in Now as well as Milestones")
        }
    }

    func testPR57Pass2AstraThreeRegressions() {
        let nowMs: Double = 1_750_000_000_000

        // 1. [P1] Paste/typing during Quick Capture submission NEVER reaches chat composer
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let ctrl = WorkspaceController(state: state)
            state.companionSlots = [.flow]
            state.flowDisplayMode = .now
            state.workQuickCaptureOpen = true
            state.workQuickCaptureFocused = false
            state.workQuickCaptureSubmitting = true
            state.composerEditor.reset(text: "")

            XCTAssertTrue(state.blocksComposerForWorkQuickCapture,
                          "Quick Capture mid-submission must block paste & typing from reaching the chat composer")
            let keyRes = KeyEventRouter.route(
                event: KeyEvent(keyCode: 9, characters: "v", charactersIgnoringModifiers: "v"),
                controller: ctrl,
                scene: nil
            )
            XCTAssertNotEqual(keyRes, .interpretTextInput(.composer))
            XCTAssertFalse(state.composerFocused)

            // Even after Esc closes the Quick Capture drawer while submission is still in flight, composer stays protected!
            state.workQuickCaptureOpen = false
            XCTAssertTrue(state.blocksComposerForWorkQuickCapture)
            state.workQuickCaptureSubmitting = false
            XCTAssertFalse(state.blocksComposerForWorkQuickCapture)
        }

        // 2. [P1] Concrete task becoming terminal during live refresh must NOT redirect `H` to an unrelated decision
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let ctrl = WorkspaceController(state: state)
            state.companionSlots = [.flow]
            state.flowDisplayMode = .now

            let unrelatedApproval = FlowItemModel(
                id: "appr-unrelated", kind: .approval, sessionId: "s-other", sessionTitle: "Deploy script",
                projectName: "acme-app", backend: "claude", revision: "rev-1",
                title: "Allow Bash", summary: "deploy.sh", createdAt: nowMs - 2000, requestId: "req-1"
            )
            let stuckTask = FlowWorkItemModel(
                id: "w-target", projectName: "superspace", title: "Fix glyph alignment",
                status: "blocked", derivedState: "blocked", stuck: true, stuckReason: "Check failed", revision: 1
            )
            let snap1 = FlowSnapshotModel(
                generatedAt: nowMs, focus: unrelatedApproval, decisions: [unrelatedApproval],
                snoozed: [], streams: [], outcomes: [], workingCount: 0, needsYouCount: 1,
                workItems: [stuckTask]
            )
            state.applyFlowSnapshot(snap1)
            state.selectedFlowItemId = "work:w-target"
            state.selectedWorkId = "w-target"

            // Live refresh marks `w-target` done -> leaves `Now`
            let doneTask = FlowWorkItemModel(
                id: "w-target", projectName: "superspace", title: "Fix glyph alignment",
                status: "done", derivedState: "done", revision: 2
            )
            let snap2 = FlowSnapshotModel(
                generatedAt: nowMs + 1000, focus: unrelatedApproval, decisions: [unrelatedApproval],
                snoozed: [], streams: [], outcomes: [], workingCount: 0, needsYouCount: 1,
                workItems: [doneTask]
            )
            state.applyFlowSnapshot(snap2)
            XCTAssertNil(state.selectedFlowItemId,
                         "When a selected concrete task turns terminal, selection must clear to nil instead of jumping onto an unrelated decision")

            // Pressing `H` MUST NOT snooze `appr-unrelated`!
            XCTAssertTrue(ctrl.handleFlowKeyCommand(.snooze))
            XCTAssertEqual(state.flowSnapshot?.decisions.map(\.id), ["appr-unrelated"],
                           "Pressing H after a selected task turned terminal must NEVER snooze an unrelated decision")
            XCTAssertTrue(state.flowSnapshot?.snoozed.isEmpty == true)
        }

        // 3. [P2] Late `includeDone=1` fetch discarded after collapse or archive
        do {
            let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: true)
            let ctrl = WorkspaceController(state: state)
            let liveItem = FlowWorkItemModel(id: "w-live", projectName: "superspace", title: "Live", status: "active", derivedState: "active", revision: 1)
            let doneItem = FlowWorkItemModel(id: "w-old-done", projectName: "superspace", title: "Old done", status: "done", derivedState: "done", revision: 1)
            state.applyFlowSnapshot(FlowSnapshotModel(generatedAt: nowMs, workItems: [liveItem]))

            // Expand Completed -> captures fetchSeq1
            ctrl.handle(action: .workSurfaceAction(.toggleShowDone))
            XCTAssertTrue(state.workShowDone)
            let seq1 = state.workCompletedFetchSeq

            // Collapse Completed before fetch1 resolves -> seq increments and cache clears
            ctrl.handle(action: .workSurfaceAction(.toggleShowDone))
            XCTAssertFalse(state.workShowDone)
            XCTAssertGreaterThan(state.workCompletedFetchSeq, seq1)
            XCTAssertFalse(state.applyCompletedWorkItemsIfCurrent([doneItem], fetchSeq: seq1),
                           "Late includeDone=1 response arriving after collapse must be discarded")
            XCTAssertNil(state.workItemsWithDone)

            // Re-expand -> captures seq2, then archive bumps seq -> pre-archive seq2 must be rejected even while expanded!
            ctrl.handle(action: .workSurfaceAction(.toggleShowDone))
            let seq2 = state.workCompletedFetchSeq
            ctrl.handle(action: .workSurfaceAction(.archiveWorkItem(workId: "w-live", expectedRevision: 1)))
            XCTAssertGreaterThan(state.workCompletedFetchSeq, seq2)
            XCTAssertFalse(state.applyCompletedWorkItemsIfCurrent([doneItem], fetchSeq: seq2),
                           "Late includeDone=1 response started before archive must be discarded")
            XCTAssertTrue(state.applyCompletedWorkItemsIfCurrent([doneItem], fetchSeq: state.workCompletedFetchSeq),
                          "Current fetchSeq while expanded must apply cleanly")
            XCTAssertEqual(state.workItemsWithDone?.map(\.id), ["w-old-done"])
        }
    }
}
