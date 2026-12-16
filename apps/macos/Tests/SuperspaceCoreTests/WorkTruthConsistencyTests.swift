import XCTest
@testable import SuperspaceCore

final class WorkTruthConsistencyTests: XCTestCase {

    func testCommandPaletteSuppressesGoalLaunchWhenUnmetDependenciesExist() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let blockedWork = FlowWorkItemModel(
            id: "work-blocked-dep",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Downstream task blocked on API",
            status: "pending",
            derivedState: "pending",
            stuck: true,
            stuckReason: "Blocked by dependency",
            blockingDependencies: [
                FlowWorkBlockingDependencyModel(id: "work-upstream", title: "Upstream API", status: "active")
            ],
            revision: 1
        )
        let readyWork = FlowWorkItemModel(
            id: "work-ready",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Ready task without blockers",
            status: "pending",
            derivedState: "pending",
            revision: 1
        )
        let delegatedWork = FlowWorkItemModel(
            id: "work-delegated",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Promoted active session",
            status: "active",
            derivedState: "active",
            delegateThread: "sess-1",
            revision: 2
        )
        state.applyFlowSnapshot(FlowSnapshotModel(
            generatedAt: 1000,
            workItems: [blockedWork, readyWork, delegatedWork]
        ))

        let palette = CommandPaletteController()
        palette.open(state: state)

        // Unmet dependency item must NOT offer Start Goal in Worktree
        palette.updateQuery("Downstream task blocked", state: state)
        XCTAssertTrue(palette.enterActionPanel())
        XCTAssertFalse(
            palette.filteredSubActions.contains(where: {
                if case .startWorkItemGoalInWorktree("work-blocked-dep") = $0.action { return true }
                return false
            }),
            "Blocked work item with unmet dependencies must not advertise Start Goal in Worktree"
        )
        palette.exitActionPanel()

        // Active delegated item must NOT offer fresh worktree Goal launch
        palette.updateQuery("Promoted active session", state: state)
        XCTAssertTrue(palette.enterActionPanel())
        XCTAssertFalse(
            palette.filteredSubActions.contains(where: {
                if case .startWorkItemGoalInWorktree("work-delegated") = $0.action { return true }
                return false
            }),
            "Claimed active delegate must not advertise Start Goal in Worktree"
        )
        palette.exitActionPanel()

        // Ready unclaimed item with no unmet dependencies DOES offer Start Goal in Worktree
        palette.updateQuery("Ready task without blockers", state: state)
        XCTAssertTrue(palette.enterActionPanel())
        XCTAssertTrue(
            palette.filteredSubActions.contains(where: {
                if case .startWorkItemGoalInWorktree("work-ready") = $0.action { return true }
                return false
            }),
            "Unclaimed ready work item should offer Start Goal in Worktree"
        )
    }

    func testCommandPaletteSelectedItemHonorsRootIndexAndStage2ActionPanel() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!, demoMode: false)
        let workA = FlowWorkItemModel(id: "w-a", title: "Alpha Ship", status: "pending", derivedState: "pending")
        let workB = FlowWorkItemModel(id: "w-b", title: "Beta Ship", status: "pending", derivedState: "pending")
        state.applyFlowSnapshot(FlowSnapshotModel(generatedAt: 1000, workItems: [workA, workB]))

        let palette = CommandPaletteController()
        palette.open(state: state)
        palette.updateQuery("Ship", state: state)
        XCTAssertGreaterThanOrEqual(palette.results.count, 2)

        // Move to second root item and verify selectedItem() returns the second item (not results.first)
        palette.moveSelection(delta: 1)
        XCTAssertEqual(palette.selectedItem()?.id, palette.results[1].id)

        // Enter Stage-2 Action Panel and move selection; selectedItem() must return Stage-2 sub-action
        XCTAssertTrue(palette.enterActionPanel())
        XCTAssertGreaterThanOrEqual(palette.filteredSubActions.count, 2)
        palette.moveSelection(delta: 1)
        XCTAssertEqual(palette.selectedItem()?.id, palette.filteredSubActions[1].id)
    }

    func testUpdateWorkPayloadEncodesExpectedSnoozeVersionAndDecodesModelSnoozeVersion() throws {
        let payloadWithVersion = SuperspaceClient.buildUpdateWorkPayload(
            snoozeUntil: 0,
            expectedSnoozeVersion: 4,
            expectedRevision: 2,
            operationId: "op-undo-snooze-4"
        )
        XCTAssertEqual(payloadWithVersion["expectedSnoozeVersion"] as? Int, 4)
        XCTAssertEqual(payloadWithVersion["snooze"] as? Bool, false)
        XCTAssertEqual(payloadWithVersion["expectedRevision"] as? Int, 2)

        let payloadWithoutVersion = SuperspaceClient.buildUpdateWorkPayload(
            snoozeUntil: 0,
            expectedRevision: 2,
            operationId: "op-unsnooze-plain"
        )
        XCTAssertNil(payloadWithoutVersion["expectedSnoozeVersion"])

        let rawJSON = """
        {
          "id": "w-snz",
          "spaceId": "main",
          "projectName": "superspace",
          "title": "Snoozed item",
          "status": "pending",
          "derivedState": "pending",
          "snoozedUntil": 1760000900000,
          "snoozeVersion": 5,
          "needsYouCount": 0,
          "working": false,
          "proofs": [],
          "dependsOn": [],
          "revision": 2,
          "createdAt": 1760000000000,
          "updatedAt": 1760000000000,
          "subItems": [],
          "links": []
        }
        """
        let decoded = try JSONDecoder().decode(FlowWorkItemModel.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.snoozeVersion, 5)
    }
}
