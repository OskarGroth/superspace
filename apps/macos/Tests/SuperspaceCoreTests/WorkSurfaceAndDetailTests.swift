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

        XCTAssertEqual(FlowDisplayMode.work.label, "Work")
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

        // Space triggers Live 120Hz Proof Peek beside Work without clobbering selection or scroll
        state.flowScrollY = 142
        XCTAssertTrue(controller.handleFlowKeyCommand(.peekProof))
        XCTAssertEqual(state.companionSlots, [.flow, .diffs])
        XCTAssertEqual(state.flowPeekedSlotKind, .diffs)
        XCTAssertEqual(state.selectedWorkId, "work-ready-1")

        // First Esc dismisses Peek cleanly restoring exact selection & scroll!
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

        // 1. Render Work list: verify Follow is HIDDEN in Work mode & ZERO mutating row buttons exist
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 1000, height: 800), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertFalse(ctx.hitRegions.contains(where: { $0.action == .toggleFollowProof }), "Follow toggle MUST be hidden in Work mode")
        XCTAssertTrue(ctx.secondaryTextFields.contains(where: { $0.id == .workQuickCapture }), "Quick Capture text field must be registered")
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

        // Verify Follow IS visible in Focus mode
        state.flowDisplayMode = .focus
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(ctx: ctx, state: state, rectPt: CGRect(x: 0, y: 0, width: 1000, height: 800), isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .toggleFollowProof }), "Follow toggle must remain available in Focus mode")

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
        XCTAssertEqual(state.goalLauncherSheet.objectiveText, pendingItem.title)
        XCTAssertNil(state.goalLauncherSheet.validationBlocker, "Work-bound Goal Launcher must allow launching without a pre-existing session")
        XCTAssertTrue(state.goalLauncherSheet.canSubmit)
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
}
