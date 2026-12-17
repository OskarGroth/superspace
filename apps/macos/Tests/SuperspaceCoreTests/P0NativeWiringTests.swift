import XCTest
import CoreGraphics
import Metal
import simd
@testable import SuperspaceCore

private final class P0StubWebProvider: WebTextureProvider {
    var latestTexture: MTLTexture? = nil
    var isAvailable: Bool = false
    var isRunning: Bool = false
    var frameCount: UInt64 = 0
    var statusNote: String = ""
}

private final class P0StubTerminalProvider: TerminalSurfaceProvider {
    let emulator: TerminalEmulator
    var isRunning: Bool = false
    var title: String = "Terminal"

    init(cols: Int = 80, rows: Int = 24, maxScrollback: Int = 200) {
        self.emulator = TerminalEmulator(cols: cols, rows: rows, maxScrollback: maxScrollback)
    }

    func snapshot() -> TerminalSnapshot { emulator.snapshot() }
    func resize(cols: Int, rows: Int) { emulator.resize(cols: cols, rows: rows) }
}

final class P0NativeWiringTests: XCTestCase {
    private let testHostURL = URL(string: "http://127.0.0.1:4317")!

    private func makeSession(
        id: String,
        title: String,
        backend: String = "claude",
        status: String = "idle",
        reviewOf: String? = nil,
        profile: String? = nil
    ) -> SessionItem {
        SessionItem(
            id: id,
            title: title,
            projectName: "superspace",
            cwd: "/Users/oskar/superspace",
            backend: backend,
            status: status,
            attention: nil,
            outcome: nil,
            glance: nil,
            lastActivity: 1_760_000_120_000,
            pendingCount: 0,
            reviewOf: reviewOf,
            profile: profile
        )
    }

    // MARK: - 1. Structured Review Findings & Revision-Bound Fix Selected

    func testReviewFindingAndInfoDecodingAndStaleConsentReset() throws {
        let json = """
        {
          "reviewOf": "sess-builder-1",
          "replyDigest": "sha256:abc123",
          "replyPreview": "Found 3 issues across auth and cache.",
          "replyChars": 420,
          "auditorPhase": "idle",
          "targetExists": true,
          "targetArchived": false,
          "targetTitle": "Auth refactor",
          "targetPhase": "idle",
          "targetPendingCount": 0,
          "disagreementCount": 1,
          "councilReviewIds": ["rev-claude", "rev-codex"],
          "stale": true,
          "staleReason": "workspace_changed",
          "reviewedHeadOid": "1111111",
          "currentHeadOid": "2222222",
          "reviewedDiffDigest": "diff-old",
          "currentDiffDigest": "diff-new-1",
          "findings": [
            {
              "id": "find-1",
              "reviewId": "rev-codex",
              "sourceSessionId": "sess-builder-1",
              "title": "Token check skips expiry validation",
              "body": "The session refresh helper accepts expired timestamps when clock skew exceeds 5s.",
              "priority": 1,
              "category": "bug",
              "tags": ["security"],
              "confidence": 0.94,
              "anchor": {
                "path": "server/auth.ts",
                "startLine": 42,
                "endLine": 49,
                "lineHash": "lh-1",
                "revisionDigest": "diff-old"
              },
              "outdated": true,
              "excerpt": "if (token.exp <= now + 5000)",
              "suggestion": "Reject any token with exp <= now strictly.",
              "raisedBy": ["claude", "codex"],
              "votes": [
                { "backend": "claude", "verdict": "agree" },
                { "backend": "codex", "verdict": "disagree", "note": "Guard already runs in middleware" }
              ],
              "state": "open",
              "mergedIds": ["find-1", "find-1b"],
              "reviewIds": ["rev-claude", "rev-codex"],
              "createdAt": 1700000001000,
              "updatedAt": 1700000002000
            },
            {
              "id": "find-2",
              "reviewId": "rev-claude",
              "sourceSessionId": "sess-builder-1",
              "title": "Missing retry test for 409 conflict",
              "body": "Add unit test verifying idempotent clientId reuse on stale 409.",
              "priority": 2,
              "category": "test-gap",
              "tags": [],
              "confidence": 0.88,
              "anchor": { "path": "server/review.test.ts", "startLine": 120, "endLine": 120 },
              "outdated": false,
              "raisedBy": ["claude"],
              "votes": [],
              "state": "sent",
              "createdAt": 1700000001000,
              "updatedAt": 1700000003000
            }
          ]
        }
        """

        let data = try XCTUnwrap(json.data(using: .utf8))
        let decoded = try XCTUnwrap(ReviewForwardInfoModel.decode(from: data, sessionId: "sess-auditor-1"))

        XCTAssertEqual(decoded.sessionId, "sess-auditor-1")
        XCTAssertEqual(decoded.reviewOf, "sess-builder-1")
        XCTAssertTrue(decoded.hasStructuredFindings)
        XCTAssertEqual(decoded.findings.count, 2)
        XCTAssertEqual(decoded.disagreementCount, 1)
        XCTAssertTrue(decoded.stale)
        XCTAssertEqual(decoded.staleReason, "workspace_changed")
        XCTAssertEqual(decoded.reviewedHeadOid, "1111111")
        XCTAssertEqual(decoded.currentHeadOid, "2222222")
        XCTAssertEqual(decoded.reviewedDiffDigest, "diff-old")
        XCTAssertEqual(decoded.currentDiffDigest, "diff-new-1")
        XCTAssertEqual(decoded.summaryLine, "2 findings · 1 P1 · 1 P2 · 1 disagreement")

        let first = decoded.findings[0]
        XCTAssertEqual(first.priorityTag, "P1")
        XCTAssertEqual(first.anchor?.formattedLocation, "server/auth.ts:42-49")
        XCTAssertTrue(first.outdated)
        XCTAssertEqual(first.mergedIds, ["find-1", "find-1b"])
        XCTAssertEqual(first.reviewIds, ["rev-claude", "rev-codex"])
        XCTAssertEqual(first.disagreeVotes.count, 1)
        XCTAssertEqual(first.disagreementWhisper, "Codex disagrees — Guard already runs in middleware")
        XCTAssertEqual(decoded.findings[1].statusPillLabel, "Fix requested")
        XCTAssertEqual(decoded.findings[1].anchor?.formattedLocation, "server/review.test.ts:120")

        // Stale consent reconciliation:
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        state.applyReviewForwardInfo(decoded)
        XCTAssertEqual(state.reviewForwardSelectedFindingIds, ["find-1"])
        XCTAssertFalse(state.reviewForwardAllowStale)

        // User explicitly opts in to `Send anyway`
        state.reviewForwardAllowStale = true

        // Identical stale snapshot preserves opt-in
        state.applyReviewForwardInfo(decoded)
        XCTAssertTrue(state.reviewForwardAllowStale, "Identical stale fingerprint may preserve explicit opt-in")

        // Payload builder enforces fail-closed when stale without opt-in, and binds digests when opted in
        XCTAssertNil(
            SuperspaceClient.buildFixSelectedFindingsPayload(info: decoded, findingIds: ["find-1"], clientId: "fix-cid-1234", allowStale: false),
            "Must fail closed when stale and allowStale is false"
        )
        let stalePayload = try XCTUnwrap(
            SuperspaceClient.buildFixSelectedFindingsPayload(info: decoded, findingIds: ["find-1"], clientId: "fix-cid-1234", allowStale: true)
        )
        XCTAssertEqual(stalePayload["expectedTargetId"] as? String, "sess-builder-1")
        XCTAssertEqual(stalePayload["findingIds"] as? [String], ["find-1"])
        XCTAssertEqual(stalePayload["allowStale"] as? Bool, true)
        XCTAssertEqual(stalePayload["expectedCurrentDiffDigest"] as? String, "diff-new-1")
        XCTAssertEqual(stalePayload["expectedCurrentHeadOid"] as? String, "2222222")
        XCTAssertEqual(stalePayload["clientId"] as? String, "fix-cid-1234")

        // Diff digest change MUST auto-reset `reviewForwardAllowStale` to false
        let drifted = ReviewForwardInfoModel(
            sessionId: decoded.sessionId,
            reviewOf: decoded.reviewOf,
            findings: decoded.findings,
            disagreementCount: decoded.disagreementCount,
            stale: true,
            staleReason: "workspace_changed",
            reviewedHeadOid: decoded.reviewedHeadOid,
            currentHeadOid: decoded.currentHeadOid,
            reviewedDiffDigest: decoded.reviewedDiffDigest,
            currentDiffDigest: "diff-new-2"
        )
        state.applyReviewForwardInfo(drifted)
        XCTAssertFalse(state.reviewForwardAllowStale, "Changing currentDiffDigest MUST reset stale opt-in")

        // Head OID change MUST auto-reset `reviewForwardAllowStale` to false
        state.reviewForwardAllowStale = true
        let headMoved = ReviewForwardInfoModel(
            sessionId: decoded.sessionId,
            reviewOf: decoded.reviewOf,
            findings: decoded.findings,
            disagreementCount: decoded.disagreementCount,
            stale: true,
            staleReason: "workspace_changed",
            reviewedHeadOid: decoded.reviewedHeadOid,
            currentHeadOid: "3333333",
            reviewedDiffDigest: decoded.reviewedDiffDigest,
            currentDiffDigest: "diff-new-2"
        )
        state.applyReviewForwardInfo(headMoved)
        XCTAssertFalse(state.reviewForwardAllowStale, "Changing currentHeadOid MUST reset stale opt-in")

        // Flipping stale true -> false MUST reset `reviewForwardAllowStale` to false
        state.reviewForwardAllowStale = true
        let fresh = ReviewForwardInfoModel(
            sessionId: decoded.sessionId,
            reviewOf: decoded.reviewOf,
            findings: decoded.findings,
            disagreementCount: decoded.disagreementCount,
            stale: false,
            reviewedHeadOid: "3333333",
            currentHeadOid: "3333333",
            reviewedDiffDigest: "diff-new-2",
            currentDiffDigest: "diff-new-2"
        )
        state.applyReviewForwardInfo(fresh)
        XCTAssertFalse(state.reviewForwardAllowStale, "Flipping stale true -> false MUST reset stale opt-in")
    }

    func testFixSelectedControllerInteractionsAndCompactTouchTargets() throws {
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        let auditor = makeSession(
            id: "sess-auditor-2",
            title: "Blind review: Auth refactor",
            backend: "codex",
            status: "idle",
            reviewOf: "sess-builder-2"
        )
        state.sessions = [auditor]
        state.activeSessionId = auditor.id
        state.livePhase = "idle"
        state.entries = [
            ChatEntry(id: "e1", kind: "assistant", text: "Completed blind review.", toolName: nil, isError: false, toolUseId: nil, imageKeys: [], ts: nil)
        ]

        let f1 = ReviewFindingModel(
            id: "f-p0",
            reviewId: "rev-1",
            title: "Race condition in token cache",
            body: "Concurrent refreshes can overwrite the active token handle.",
            priority: 0,
            anchor: ReviewFindingAnchorModel(path: "server/cache.ts", startLine: 18, endLine: 25),
            outdated: false,
            suggestion: "Serialize token refresh behind an in-flight promise.",
            raisedBy: ["claude", "codex"],
            votes: [ReviewFindingVoteModel(backend: "codex", verdict: "disagree", note: "Single-threaded in worker")],
            state: "open"
        )
        let f2 = ReviewFindingModel(
            id: "f-p2",
            reviewId: "rev-1",
            title: "Clarify empty state copy",
            body: "Use sentence case for empty filter message.",
            priority: 2,
            anchor: ReviewFindingAnchorModel(path: "web/src/View.tsx", startLine: 91, endLine: 91),
            outdated: false,
            raisedBy: ["claude"],
            state: "open"
        )
        let info = ReviewForwardInfoModel(
            sessionId: auditor.id,
            reviewOf: "sess-builder-2",
            targetTitle: "Auth refactor",
            findings: [f1, f2],
            disagreementCount: 1,
            stale: true,
            staleReason: "workspace_changed",
            currentHeadOid: "deadbeef",
            currentDiffDigest: "dig-1"
        )
        state.reviewForwardOpen = true
        state.reviewForwardOpenedAt = -1.0
        state.elapsedTime = 2.0
        state.applyReviewForwardInfo(info)

        let controller = WorkspaceController(state: state)
        XCTAssertEqual(state.reviewForwardSelectedFindingIds, ["f-p0", "f-p2"])

        // Toggle single selection off
        controller.handle(action: .toggleReviewFindingSelected("f-p2"))
        XCTAssertEqual(state.reviewForwardSelectedFindingIds, ["f-p0"])

        // Select all selects both again
        controller.handle(action: .toggleReviewSelectAll)
        XCTAssertEqual(state.reviewForwardSelectedFindingIds, ["f-p0", "f-p2"])

        // Select all when all active selected clears all
        controller.handle(action: .toggleReviewSelectAll)
        XCTAssertTrue(state.reviewForwardSelectedFindingIds.isEmpty)

        // Select all again, then dismiss f-p2 -> immediately deselected and marked dismissed
        controller.handle(action: .toggleReviewSelectAll)
        controller.handle(action: .setReviewFindingState(findingId: "f-p2", state: "dismissed"))
        XCTAssertEqual(state.reviewForwardSelectedFindingIds, ["f-p0"])
        XCTAssertEqual(state.reviewForwardInfo?.findings.first(where: { $0.id == "f-p2" })?.state, "dismissed")

        // Expand finding body/suggestion
        controller.handle(action: .toggleReviewFindingExpanded("f-p0"))
        XCTAssertTrue(state.reviewForwardExpandedFindingIds.contains("f-p0"))

        // Render compact iPhone portrait layout and verify >= 44pt touch targets
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)
        ctx.beginFrame(scale: 2.0, light: 0.0)
        let virtualizer = ChatVirtualizer()
        _ = ChatView.render(
            ctx: ctx,
            state: state,
            virtualizer: virtualizer,
            chatRect: CGRect(x: 0, y: 0, width: 393, height: 852),
            windowW: 393,
            windowH: 852,
            topInset: 48,
            bottomInset: 24,
            composerH: 52,
            expClamped: 0,
            splitChatAlpha: 1.0,
            isCompactPhone: true
        )

        let fixCtaHit = try XCTUnwrap(ctx.hitRegions.first {
            if case .confirmReviewFixSelected = $0.action { return true }
            return false
        })
        XCTAssertGreaterThanOrEqual(fixCtaHit.rectPt.height, 44.0, "iPhone Fix Selected CTA must be >= 44pt tall")
        XCTAssertFalse(fixCtaHit.isEnabled, "Fix Selected CTA must be disabled while stale without explicit opt-in")

        let staleOptHit = try XCTUnwrap(ctx.hitRegions.first { $0.action == .toggleReviewAllowStale })
        XCTAssertGreaterThanOrEqual(staleOptHit.rectPt.height, 44.0, "iPhone stale opt-in hit target must be >= 44pt tall")

        let checkboxHit = try XCTUnwrap(ctx.hitRegions.first { $0.action == .toggleReviewFindingSelected("f-p0") })
        XCTAssertGreaterThanOrEqual(checkboxHit.rectPt.height, 44.0, "iPhone finding checkbox hit target must be >= 44pt tall")

        let dismissHit = try XCTUnwrap(ctx.hitRegions.first { $0.action == .setReviewFindingState(findingId: "f-p0", state: "dismissed") })
        XCTAssertGreaterThanOrEqual(dismissHit.rectPt.height, 44.0, "iPhone dismiss button hit target must be >= 44pt tall")

        let expandHit = try XCTUnwrap(ctx.hitRegions.first { $0.action == .toggleReviewFindingExpanded("f-p0") })
        XCTAssertFalse(checkboxHit.rectPt.intersects(expandHit.rectPt), "iPhone checkbox hit rect must NEVER overlap row expand hit rect")
        XCTAssertGreaterThanOrEqual(expandHit.rectPt.minX, checkboxHit.rectPt.maxX, "Row expand hit must start strictly right of checkbox hit")
        XCTAssertGreaterThanOrEqual(checkboxHit.rectPt.width, 44.0, "iPhone checkbox hit target must be >= 44pt wide")

        let dismissedToggleHit = try XCTUnwrap(ctx.hitRegions.first { $0.action == .toggleReviewShowDismissed })
        XCTAssertGreaterThanOrEqual(dismissedToggleHit.rectPt.height, 44.0, "iPhone dismissed toggle hit target must be >= 44pt tall")

        for headerAction in [HitAction.toggleReviewSelectAll, .refreshReviewForwardInfo, .closeReviewForwardPanel] {
            let hHit = try XCTUnwrap(ctx.hitRegions.first { $0.action == headerAction })
            XCTAssertGreaterThanOrEqual(hHit.rectPt.height, 44.0, "iPhone checklist header hit \(headerAction) must be >= 44pt tall")
        }

        // After opting in to `Send anyway`, CTA becomes enabled
        controller.handle(action: .toggleReviewAllowStale)
        XCTAssertTrue(state.reviewForwardAllowStale)
        let ctx2 = RenderContext(atlas: atlas, selection: sel)
        ctx2.beginFrame(scale: 2.0, light: 0.0)
        _ = ChatView.render(
            ctx: ctx2,
            state: state,
            virtualizer: virtualizer,
            chatRect: CGRect(x: 0, y: 0, width: 393, height: 852),
            windowW: 393,
            windowH: 852,
            topInset: 48,
            bottomInset: 24,
            composerH: 52,
            expClamped: 0,
            splitChatAlpha: 1.0,
            isCompactPhone: true
        )
        let enabledFixHit = try XCTUnwrap(ctx2.hitRegions.first {
            if case .confirmReviewFixSelected(_, _, let ids, _, let allowStale) = $0.action {
                return ids == ["f-p0"] && allowStale == true
            }
            return false
        })
        XCTAssertTrue(enabledFixHit.isEnabled, "Fix Selected CTA must enable once stale opt-in is checked")
    }

    // MARK: - 2. Codex Named Profiles Decoding & Routing

    func testCodexNamedProfilesDecodingModalSelectionAndCarryOver() throws {
        let optionsPayload: [String: Any] = [
            "profiles": [
                ["name": "main", "backend": "claude", "ready": true],
                ["name": "work", "backend": "claude", "ready": true],
                ["name": "main", "backend": "codex", "ready": true],
                ["name": "team", "backend": "codex", "ready": false, "reason": "Codex team isn't logged in", "login": "CODEX_HOME=... codex login"],
                ["name": "ignored", "backend": "antigravity", "ready": true]
            ]
        ]

        let profiles = SuperspaceClient.decodeProfiles(fromStartOptions: optionsPayload)
        XCTAssertEqual(profiles.count, 4, "Must decode Claude & Codex profiles and exclude Antigravity")
        XCTAssertEqual(profiles.filter { $0.normalizedBackend == "claude" }.map(\.name), ["main", "work"])
        XCTAssertEqual(profiles.filter { $0.normalizedBackend == "codex" }.map(\.name), ["main", "team"])

        // NewSessionSheet unlocks Codex profiles while keeping Antigravity single-account
        var sheet = NewSessionSheetState(isOpen: true, folders: ["/tmp/repo"], profiles: profiles)
        sheet.syncHostReadiness(
            backends: [
                BackendOptionModel(id: "claude", ready: true, reason: nil),
                BackendOptionModel(id: "codex", ready: true, reason: nil),
                BackendOptionModel(id: "antigravity", ready: true, reason: nil)
            ],
            profiles: profiles
        )

        // Claude selected initially -> Claude profiles shown
        XCTAssertEqual(sheet.selectedBackendId, "claude")
        XCTAssertEqual(sheet.profilesForSelectedBackend.map(\.name), ["main", "work"])
        XCTAssertTrue(sheet.selectProfile(named: "work"))
        XCTAssertEqual(sheet.selectedProfileName, "work")

        // Switch to Codex -> Codex profiles shown and selectable!
        sheet.selectBackend(at: 1) // Codex
        XCTAssertEqual(sheet.selectedBackendId, "codex")
        XCTAssertEqual(sheet.profilesForSelectedBackend.map(\.name), ["main", "team"])
        XCTAssertEqual(sheet.selectedProfileName, "main")
        XCTAssertTrue(sheet.selectProfile(named: "team"))
        XCTAssertEqual(sheet.selectedProfileName, "team")
        let blocker = try XCTUnwrap(sheet.selectedReadinessBlocker)
        XCTAssertEqual(blocker.backend, "codex")
        XCTAssertEqual(blocker.profileName, "team")
        XCTAssertNotNil(blocker.loginCommand)

        // Render NewSessionSheet with Codex selected and verify `.openProfileLogin(name: "team", backend: "codex")`
        if let device = MTLCreateSystemDefaultDevice() {
            let atlas = CoreTextAtlas(device: device)
            let sel = NativeTextSelectionController()
            let ctx = RenderContext(atlas: atlas, selection: sel)
            ctx.beginFrame(scale: 2.0, light: 0.0)
            let res = ModalSheetsView.renderNewSessionSheet(
                ctx: ctx,
                sheet: sheet,
                hostLabel: "localhost:4317",
                elapsedTime: 1.0,
                windowW: 1280,
                windowH: 800
            )
            XCTAssertTrue(res.hitRegions.contains { $0.action == .selectNewSessionProfile("team") })
            XCTAssertTrue(res.hitRegions.contains { $0.action == .openProfileLogin(name: "team", backend: "codex") })
        }

        // Switch to Antigravity (Gemini) -> no named profiles offered
        sheet.selectBackend(at: 2)
        XCTAssertEqual(sheet.selectedBackendId, "antigravity")
        XCTAssertTrue(sheet.profilesForSelectedBackend.isEmpty)
        XCTAssertNil(sheet.selectedProfile)

        // Switching back to Claude preserves "work" selection
        sheet.selectBackend(at: 0)
        XCTAssertEqual(sheet.selectedProfileName, "work")

        // SessionItem badge formats Codex named profile cleanly
        let codexSession = makeSession(id: "s-codex-1", title: "Codex work", backend: "codex", profile: "team")
        XCTAssertEqual(codexSession.backendBadgeWithProfile(showMainProfile: true), "Codex (team)")

        // Carry-over ranking includes ready Codex named profiles when handing off from Codex main
        let ws = WorkspaceState(hostURL: testHostURL, demoMode: false)
        let codexMainSession = makeSession(id: "s-codex-main", title: "Codex main", backend: "codex", profile: "main")
        ws.startOptions = StartOptionsModel(
            folders: ["/tmp/superspace"],
            backends: [
                BackendOptionModel(id: "claude", ready: true, reason: nil),
                BackendOptionModel(id: "codex", ready: true, reason: nil)
            ],
            profiles: [
                ProfileOptionModel(name: "main", backend: "codex", ready: true),
                ProfileOptionModel(name: "team", backend: "codex", ready: true),
                ProfileOptionModel(name: "main", backend: "claude", ready: true)
            ]
        )
        ws.providerQuotas = [
            ProviderQuotaModel(backend: "codex", profile: "main", status: "limited", remainingPercent: 0),
            ProviderQuotaModel(backend: "codex", profile: "team", status: "ok", remainingPercent: 84),
            ProviderQuotaModel(backend: "claude", profile: "main", status: "ok", remainingPercent: 40)
        ]
        let best = try XCTUnwrap(ws.bestCarryOverCandidate(for: codexMainSession))
        XCTAssertEqual(best.backend, "codex")
        XCTAssertEqual(best.profile, "team")
        XCTAssertEqual(best.label, "Codex (team)")
    }

    // MARK: - 3. Quota Usage-Pace Model Decoding & Tone

    func testQuotaUsagePaceDecodingAndToneResolution() throws {
        let json = """
        {
          "updatedAt": 1700000000000,
          "providers": [
            {
              "backend": "claude",
              "profile": "work",
              "status": "warning",
              "remainingPercent": 12,
              "resetsAt": 1700010000000,
              "updatedAt": 1700000000000,
              "source": "claude-stream",
              "windows": [
                {
                  "label": "5h",
                  "remainingPercent": 12,
                  "resetsAt": 1700010000000,
                  "windowDurationMins": 300,
                  "tone": "orange",
                  "status": "warning",
                  "pace": {
                    "elapsedFraction": 0.48,
                    "projectedPercent": 183,
                    "runsOutAt": 1700004200000,
                    "paceLabel": "At this rate, hits limit before reset"
                  }
                },
                {
                  "label": "7d",
                  "remainingPercent": 68,
                  "tone": "green",
                  "status": "ok",
                  "pace": {
                    "elapsedFraction": 0.50,
                    "projectedPercent": 64,
                    "paceLabel": "On pace for ~64% at reset"
                  }
                }
              ]
            }
          ]
        }
        """

        let data = try XCTUnwrap(json.data(using: .utf8))
        let providers = try XCTUnwrap(ProviderQuotaModel.decodeSnapshot(from: data))
        XCTAssertEqual(providers.count, 1)
        let claude = providers[0]
        XCTAssertEqual(claude.displayLabel, "Claude (work)")
        XCTAssertEqual(claude.windows.count, 2)

        let w5h = claude.windows[0]
        XCTAssertEqual(w5h.label, "5h")
        XCTAssertEqual(w5h.resolvedTone, "orange")
        XCTAssertEqual(Double(w5h.usedFraction ?? -1), 0.88, accuracy: 0.001)
        XCTAssertEqual(w5h.pace?.elapsedFraction ?? -1, 0.48, accuracy: 0.001)
        XCTAssertEqual(w5h.pace?.projectedPercent ?? -1, 183, accuracy: 0.001)
        XCTAssertEqual(w5h.pace?.runsOutAt, 1700004200000)
        XCTAssertEqual(w5h.pace?.paceLabel, "At this rate, hits limit before reset")

        let w7d = claude.windows[1]
        XCTAssertEqual(w7d.resolvedTone, "green")
        XCTAssertEqual(w7d.pace?.paceLabel, "On pace for ~64% at reset")
    }

    // MARK: - 4. Held-Domain (`sandbox:<id>`) Approval Card & Decision Mapping

    func testSandboxHeldDomainApprovalRenderingAndDecisionMapping() throws {
        XCTAssertEqual(SuperspaceClient.sandboxHeldDecision(behavior: "allow", remember: nil), "allow_once")
        XCTAssertEqual(SuperspaceClient.sandboxHeldDecision(behavior: "allow", remember: "session"), "allow_session")
        XCTAssertEqual(SuperspaceClient.sandboxHeldDecision(behavior: "deny", remember: nil), "deny")

        let req = PendingRequestModel(
            requestId: "sandbox:held-abc123",
            kind: "permission",
            toolName: "network",
            title: "Allow network: api.example.com:443",
            description: "Held outbound HTTPS connection",
            decisionReason: "Domain is not in session allowlist",
            defaultToNo: false,
            suppressAlwaysAllowRule: true,
            revision: "rev-sandbox-1",
            networkBadge: "Network · https · api.example.com:443"
        )
        XCTAssertTrue(req.isSandboxHeldDomain)
        XCTAssertEqual(req.sandboxHeldId, "held-abc123")
        XCTAssertEqual(ApprovalCardView.formattedHeaderTitle(for: req), "Allow network: api.example.com:443")

        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)
        ctx.beginFrame(scale: 2.0, light: 0.0)
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        _ = ApprovalCardView.render(
            ctx: ctx,
            req: req,
            state: state,
            capsuleRect: CGRect(x: 340, y: 720, width: 520, height: 50),
            windowW: 1280
        )

        XCTAssertTrue(ctx.hitRegions.contains {
            if case .approveRequest(let id, let rem, nil, "rev-sandbox-1", false) = $0.action {
                return id == "sandbox:held-abc123" && rem == nil
            }
            return false
        }, "Must expose Allow once action")

        XCTAssertTrue(ctx.hitRegions.contains {
            if case .approveRequest(let id, let rem, nil, "rev-sandbox-1", false) = $0.action {
                return id == "sandbox:held-abc123" && rem == "session"
            }
            return false
        }, "Must expose Allow for session action")

        XCTAssertTrue(ctx.hitRegions.contains {
            if case .denyRequest(let id, false, "rev-sandbox-1", false) = $0.action {
                return id == "sandbox:held-abc123"
            }
            return false
        }, "Must expose Deny action")

        XCTAssertFalse(ctx.hitRegions.contains {
            if case .approveRequest(_, let rem, _, _, _) = $0.action {
                return rem == "always"
            }
            return false
        }, "Sandbox held-domain decisions must never expose Always allow")
    }

    // MARK: - 5. Codex Astra Review Regressions (P1 #1–#4 & P2 #5–#9)

    func testCodexProfilesArrayDecodeAndImmediateMergePreservesClaudeProfiles() {
        let payload: [String: Any] = [
            "profiles": [
                ["name": "main", "ready": true],
                ["name": "work", "ready": true]
            ],
            "codexProfiles": [
                ["name": "main", "ready": true],
                ["name": "team", "ready": false, "login": "codex login"]
            ]
        ]
        let decoded = SuperspaceClient.decodeProfiles(fromStartOptions: payload)
        XCTAssertEqual(decoded.filter { $0.normalizedBackend == "claude" }.map(\.name), ["main", "work"])
        XCTAssertEqual(decoded.filter { $0.normalizedBackend == "codex" }.map(\.name), ["main", "team"])

        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        state.startOptions = StartOptionsModel(folders: ["/tmp/repo"], backends: [], profiles: decoded)
        state.newSessionSheet.isOpen = true
        state.newSessionSheet.syncHostReadiness(backends: [], profiles: decoded)

        // Immediately merge a newly created Codex profile without disturbing Claude profiles
        state.mergeProfiles([
            ProfileOptionModel(name: "main", backend: "codex", ready: true),
            ProfileOptionModel(name: "team", backend: "codex", ready: false, login: "codex login"),
            ProfileOptionModel(name: "staging", backend: "codex", ready: false, login: "codex login")
        ], forBackend: "codex")

        XCTAssertEqual(state.startOptions.profiles.filter { $0.normalizedBackend == "claude" }.map(\.name), ["main", "work"])
        XCTAssertEqual(state.startOptions.profiles.filter { $0.normalizedBackend == "codex" }.map(\.name), ["main", "team", "staging"])
        XCTAssertTrue(state.newSessionSheet.profiles.contains(where: { $0.normalizedBackend == "codex" && $0.name == "staging" }))
    }

    func testSettingsNewProfileNameFocusAllowedInSettingsScope() {
        XCTAssertTrue(KeyboardFocusNavigator.isSecondaryFieldAllowed(.settingsNewProfileName, in: .settings))
        XCTAssertTrue(KeyboardFocusNavigator.isSecondaryFieldAllowed(.settingsSearch, in: .settings))
        XCTAssertFalse(KeyboardFocusNavigator.isSecondaryFieldAllowed(.settingsNewProfileName, in: .main))

        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        state.companionSlots = [.settings]
        state.selectedSettingsCategory = .host
        let controller = WorkspaceController(state: state)

        controller.focusSecondaryTextField(.settingsNewProfileName)
        XCTAssertTrue(state.settingsNewProfileFocused)
        XCTAssertFalse(state.settingsSearchFocused)

        controller.handle(action: .settingsSurfaceAction(.selectSettingsCategory(.general)))
        XCTAssertFalse(state.settingsNewProfileFocused, "Switching settings category must blur inline profile name field")
    }

    func testReviewForwardChecklistScrollingClampsAndIgnoresOutsidePoints() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        let auditor = makeSession(id: "aud-scroll", title: "Audit", backend: "codex", reviewOf: "bld-scroll")
        state.sessions = [auditor]
        state.activeSessionId = auditor.id
        state.livePhase = "idle"
        state.entries = [
            ChatEntry(id: "a1", kind: "assistant", text: "Done", toolName: nil, isError: false, toolUseId: nil, imageKeys: [], ts: nil)
        ]
        let manyFindings = (1...8).map { i in
            ReviewFindingModel(
                id: "f-\(i)",
                reviewId: "rev-s",
                title: "Finding #\(i) covering edge-case validation",
                body: "Body \(i)",
                priority: i % 4,
                anchor: ReviewFindingAnchorModel(path: "server/file\(i).ts", startLine: i * 10, endLine: i * 10 + 4),
                raisedBy: ["codex"],
                state: "open"
            )
        }
        state.reviewForwardOpen = true
        state.applyReviewForwardInfo(ReviewForwardInfoModel(
            sessionId: auditor.id,
            reviewOf: "bld-scroll",
            targetTitle: "Builder",
            findings: manyFindings
        ))

        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)
        ctx.beginFrame(scale: 2.0, light: 0.0)
        _ = ChatView.render(
            ctx: ctx,
            state: state,
            virtualizer: ChatVirtualizer(),
            chatRect: CGRect(x: 0, y: 0, width: 640, height: 520),
            windowW: 640,
            windowH: 520,
            topInset: 0,
            bottomInset: 0,
            composerH: 52,
            expClamped: 0,
            splitChatAlpha: 1.0,
            isCompactPhone: false
        )

        XCTAssertFalse(state.reviewForwardChecklistRect.isEmpty, "Checklist viewport rect must be recorded during render")
        XCTAssertGreaterThan(state.reviewForwardMaxScrollY, 10, "8 findings in 520pt viewport must overflow and be scrollable")

        let insidePt = CGPoint(x: state.reviewForwardChecklistRect.midX, y: state.reviewForwardChecklistRect.midY)
        let outsidePt = CGPoint(x: 10, y: 60)

        XCTAssertFalse(state.scrollReviewForwardChecklist(deltaY: 40, at: outsidePt), "Scroll outside checklist must fall through to chat")
        XCTAssertEqual(state.reviewForwardScrollY, 0)

        XCTAssertTrue(state.scrollReviewForwardChecklist(deltaY: 45, at: insidePt), "Scroll inside checklist must be consumed")
        XCTAssertEqual(state.reviewForwardScrollY, min(45, state.reviewForwardMaxScrollY), accuracy: 0.01)

        // Clamping at bottom and top
        XCTAssertTrue(state.scrollReviewForwardChecklist(deltaY: 99_999, at: insidePt))
        XCTAssertEqual(state.reviewForwardScrollY, state.reviewForwardMaxScrollY, accuracy: 0.01)
        XCTAssertTrue(state.scrollReviewForwardChecklist(deltaY: -99_999, at: insidePt))
        XCTAssertEqual(state.reviewForwardScrollY, 0, accuracy: 0.01)
    }

    func testMissingProfileNeverSilentlyFallsBackToMainAndBlocksSubmission() {
        let initialProfiles = [
            ProfileOptionModel(name: "main", backend: "codex", ready: true),
            ProfileOptionModel(name: "team", backend: "codex", ready: true)
        ]
        var sheet = NewSessionSheetState(isOpen: true, folders: ["/tmp/repo"], selectedBackendIndex: 1, profiles: initialProfiles)
        sheet.syncHostReadiness(backends: [BackendOptionModel(id: "codex", ready: true, reason: nil)], profiles: initialProfiles)
        XCTAssertTrue(sheet.selectProfile(named: "team"))
        sheet.promptText = "Ship release"

        // "team" disappears on background refresh
        sheet.syncHostReadiness(
            backends: [BackendOptionModel(id: "codex", ready: true, reason: nil)],
            profiles: [ProfileOptionModel(name: "main", backend: "codex", ready: true)]
        )

        XCTAssertEqual(sheet.missingSelectedProfileName, "team")
        XCTAssertEqual(sheet.selectedProfileIndex, -1, "Must NEVER silently reset missing profile to index 0 (Main)")
        XCTAssertNil(sheet.selectedProfile, "selectedProfile must be nil while missing-profile warning is active")
        XCTAssertNil(sheet.selectedProfileName, "selectedProfileName must be nil while missing-profile warning is active")
        XCTAssertNotNil(sheet.validateForSubmission(), "Shared macOS & iPhone submission validation MUST block missing profile")
        XCTAssertFalse(sheet.canSubmit)
    }

    func testProseForwardOperationKeyAndStaleRefreshDismissRaceGuard() {
        let info = ReviewForwardInfoModel(
            sessionId: "aud-1",
            reviewOf: "bld-1",
            replyDigest: "sha256:xyz",
            replyPreview: "Looks good with 1 caveat",
            findings: [
                ReviewFindingModel(id: "f-dismiss", reviewId: "r1", title: "Nitpick", body: "Detail", priority: 3, state: "open")
            ],
            stale: true,
            staleReason: "workspace_changed",
            currentHeadOid: "head-9",
            currentDiffDigest: "diff-9"
        )

        let freshKey = SuperspaceClient.forwardReviewOperationKey(
            sessionId: "aud-1",
            targetId: "bld-1",
            replyDigest: "sha256:xyz",
            info: info,
            allowStale: false
        )
        let staleKey = SuperspaceClient.forwardReviewOperationKey(
            sessionId: "aud-1",
            targetId: "bld-1",
            replyDigest: "sha256:xyz",
            info: info,
            allowStale: true
        )
        XCTAssertEqual(freshKey, "aud-1:bld-1:sha256:xyz:fresh")
        XCTAssertEqual(staleKey, "aud-1:bld-1:sha256:xyz:stale:diff-9:head-9")

        // Overlapping review-info refresh started BEFORE a local dismiss MUST be discarded and never resurrect the finding
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        let auditor = makeSession(id: "aud-1", title: "Audit", backend: "claude", reviewOf: "bld-1")
        state.sessions = [auditor]
        state.activeSessionId = auditor.id
        state.applyReviewForwardInfo(info)

        let staleFetchSeq = state.bumpReviewInfoFetchSeq()
        let controller = WorkspaceController(state: state)
        controller.handle(action: .setReviewFindingState(findingId: "f-dismiss", state: "dismissed"))
        XCTAssertEqual(state.reviewForwardInfo?.findings.first?.state, "dismissed")

        // Stale in-flight refresh arrives carrying the old `state == "open"` finding
        let applied = state.applyReviewForwardInfo(info, ifMatchingSeq: staleFetchSeq)
        XCTAssertFalse(applied, "Stale overlapping review-info response MUST be discarded")
        XCTAssertEqual(state.reviewForwardInfo?.findings.first?.state, "dismissed", "Dismissed finding must NOT be resurrected")
    }

    func testSettingsUsageKeepsRefreshButtonVisibleAndLightOpalWCAGAAContrast() throws {
        // 1. Verify Settings -> Safety & Host -> Usage & pace keeps Refresh hit region even when quotas are loaded
        if let device = MTLCreateSystemDefaultDevice() {
            let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
            state.companionSlots = [.settings]
            state.selectedSettingsCategory = .host
            state.providerQuotas = [
                ProviderQuotaModel(
                    backend: "claude",
                    status: "ok",
                    remainingPercent: 64,
                    windows: [
                        QuotaWindowModel(
                            label: "7d",
                            remainingPercent: 64,
                            tone: "green",
                            pace: UsagePaceModel(elapsedFraction: 0.50, projectedPercent: 72, paceLabel: "On pace for ~72% at reset"),
                            status: "ok"
                        )
                    ]
                )
            ]
            let atlas = CoreTextAtlas(device: device)
            let sel = NativeTextSelectionController()
            let ctx = RenderContext(atlas: atlas, selection: sel)
            ctx.beginFrame(scale: 2.0, light: 1.0)
            let out = SettingsSurfaceView.render(
                ctx: ctx,
                state: state,
                backdrop: BackdropConfig(),
                slotRect: CGRect(x: 0, y: 0, width: 960, height: 860),
                scrollY: 0,
                alpha: 1.0,
                osrRunning: false,
                osrStatusNote: ""
            )
            XCTAssertTrue(
                out.hitRegions.contains(where: { $0.action == .refreshProfilesAndQuota }),
                "Usage & pace must keep a subtle Refresh action visible even when quotas are already loaded"
            )
        }

        // 2. Verify exact WCAG AA >= 4.5:1 contrast ratio on Light Opal card surface (#EAECEF)
        func srgbToLinear(_ c: Double) -> Double {
            c <= 0.03928 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        func luminance(_ col: SIMD4<Float>) -> Double {
            0.2126 * srgbToLinear(Double(col.x))
                + 0.7152 * srgbToLinear(Double(col.y))
                + 0.0722 * srgbToLinear(Double(col.z))
        }
        func contrastRatio(_ fg: SIMD4<Float>, on bg: SIMD4<Float>) -> Double {
            let l1 = max(luminance(fg), luminance(bg))
            let l2 = min(luminance(fg), luminance(bg))
            return (l1 + 0.05) / (l2 + 0.05)
        }
        let lightCardBg = SIMD4<Float>(0.918, 0.925, 0.937, 1.0) // Light Opal tonal card (~#EAECEF)
        for tone in ["green", "orange", "red"] {
            let col = UIPrimitives.quotaSemanticColor(tone: tone, light: 1.0)
            XCTAssertGreaterThanOrEqual(
                contrastRatio(col, on: lightCardBg),
                4.5,
                "Light Opal quota tone '\(tone)' must meet WCAG AA >= 4.5:1"
            )
        }
        let mutedLightInk = SIMD4<Float>(0.30, 0.31, 0.35, 1.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(mutedLightInk, on: lightCardBg), 4.5, "Light Opal muted metadata/pace/P3/dismiss ink must meet WCAG AA >= 4.5:1")
        let dismissedP3Alpha: Float = 0.88
        let compositedDismissedP3 = SIMD4<Float>(
            mutedLightInk.x * dismissedP3Alpha + lightCardBg.x * (1 - dismissedP3Alpha),
            mutedLightInk.y * dismissedP3Alpha + lightCardBg.y * (1 - dismissedP3Alpha),
            mutedLightInk.z * dismissedP3Alpha + lightCardBg.z * (1 - dismissedP3Alpha),
            1.0
        )
        XCTAssertGreaterThanOrEqual(
            contrastRatio(compositedDismissedP3, on: lightCardBg),
            4.5,
            "Light Opal dismissed P3 badge composited text contrast must meet WCAG AA >= 4.5:1"
        )
        let restoreLightInk = SIMD4<Float>(0.24, 0.25, 0.29, 1.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(restoreLightInk, on: lightCardBg), 4.5, "Light Opal enabled Restore ink must meet WCAG AA >= 4.5:1")
        let staleLightInk = SIMD4<Float>(0.48, 0.23, 0.01, 1.0)
        XCTAssertGreaterThanOrEqual(contrastRatio(staleLightInk, on: lightCardBg), 4.5, "Light Opal stale warning ink must meet WCAG AA >= 4.5:1")
    }

    // MARK: - 5B. Pass-2 Codex Astra Audit Regressions (#1–#8)

    func testKeyEventRouterRoutesSettingsNewProfileNameInputAndReturn() {
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        state.companionSlots = [.settings]
        state.selectedSettingsCategory = .host
        let controller = WorkspaceController(state: state)
        controller.focusSecondaryTextField(.settingsNewProfileName)
        state.settingsNewProfileEditor.reset(text: "team")
        XCTAssertEqual(state.focusTarget, .settings)
        XCTAssertTrue(state.settingsNewProfileFocused)

        // Printable text MUST route to .secondary(.settingsNewProfileName), never swallowed by Settings scope
        let charResult = KeyEventRouter.route(
            event: KeyEvent(keyCode: 0, characters: "a", charactersIgnoringModifiers: "a"),
            controller: controller,
            scene: nil
        )
        XCTAssertEqual(charResult, .interpretTextInput(.secondary(.settingsNewProfileName)))

        // Backspace MUST also route to .secondary(.settingsNewProfileName)
        let bsResult = KeyEventRouter.route(
            event: KeyEvent(keyCode: KeyEventRouter.keyBackspace),
            controller: controller,
            scene: nil
        )
        XCTAssertEqual(bsResult, .interpretTextInput(.secondary(.settingsNewProfileName)))

        // Return MUST invoke .submitSettingsNewProfile (observable via composerStatusNote when offline)
        let retResult = KeyEventRouter.route(
            event: KeyEvent(keyCode: KeyEventRouter.keyReturn, characters: "\r", charactersIgnoringModifiers: "\r"),
            controller: controller,
            scene: nil
        )
        XCTAssertEqual(retResult, .handled(resetCaret: false))
        XCTAssertEqual(state.composerStatusNote, "Creating profiles requires a live host")

        // Moving focus to Composer while Settings stays open MUST clear settingsNewProfileFocused and NOT hijack typing
        controller.setFocus(.composer)
        XCTAssertFalse(state.settingsNewProfileFocused)
        let composerChar = KeyEventRouter.route(
            event: KeyEvent(keyCode: 0, characters: "x", charactersIgnoringModifiers: "x"),
            controller: controller,
            scene: nil
        )
        XCTAssertNotEqual(composerChar, .interpretTextInput(.secondary(.settingsNewProfileName)))

        // Re-focus profile input, then close Settings -> MUST clear settingsNewProfileFocused and NEVER route to .settingsNewProfileName
        controller.focusSecondaryTextField(.settingsNewProfileName)
        XCTAssertTrue(state.settingsNewProfileFocused)
        controller.handle(action: .closeSettings)
        XCTAssertFalse(state.companionSlots.contains(.settings))
        XCTAssertFalse(state.settingsNewProfileFocused)
        // Even if settingsNewProfileFocused were stale with settings closed, KeyEventRouter MUST NOT route to .settingsNewProfileName
        state.settingsNewProfileFocused = true
        let closedResult = KeyEventRouter.route(
            event: KeyEvent(keyCode: 0, characters: "z", charactersIgnoringModifiers: "z"),
            controller: controller,
            scene: nil
        )
        XCTAssertNotEqual(closedResult, .interpretTextInput(.secondary(.settingsNewProfileName)))

        // Reopen Settings & verify Escape clears text first, then blurs focus + .settings target
        state.companionSlots = [.settings]
        controller.focusSecondaryTextField(.settingsNewProfileName)
        state.settingsNewProfileEditor.reset(text: "team")
        let esc1 = KeyEventRouter.route(
            event: KeyEvent(keyCode: KeyEventRouter.keyEscape),
            controller: controller,
            scene: nil
        )
        XCTAssertEqual(esc1, .handled(resetCaret: false))
        XCTAssertEqual(state.settingsNewProfileEditor.text, "")
        XCTAssertTrue(state.settingsNewProfileFocused)

        let esc2 = KeyEventRouter.route(
            event: KeyEvent(keyCode: KeyEventRouter.keyEscape),
            controller: controller,
            scene: nil
        )
        XCTAssertEqual(esc2, .handled(resetCaret: false))
        XCTAssertFalse(state.settingsNewProfileFocused)
        XCTAssertNotEqual(state.focusTarget, .settings)
    }

    func testMissingSavedProfilePersistsWhenPromptEmptyAndAcrossSheetReopen() {
        let backends = [
            BackendOptionModel(id: "claude", ready: true, reason: nil),
            BackendOptionModel(id: "codex", ready: true, reason: nil)
        ]
        let initialProfiles = [
            ProfileOptionModel(name: "main", backend: "claude", ready: true),
            ProfileOptionModel(name: "work", backend: "claude", ready: true),
            ProfileOptionModel(name: "main", backend: "codex", ready: true),
            ProfileOptionModel(name: "team", backend: "codex", ready: true)
        ]
        let reducedProfiles = [
            ProfileOptionModel(name: "main", backend: "claude", ready: true),
            ProfileOptionModel(name: "main", backend: "codex", ready: true)
        ]

        var sheet = NewSessionSheetState()
        sheet.reset(folders: ["/tmp/repo"], activeCwd: "/tmp/repo", backends: backends, profiles: initialProfiles)
        sheet.selectBackend(at: 1) // codex
        XCTAssertTrue(sheet.selectProfile(named: "team"))
        XCTAssertEqual(sheet.promptText, "")

        // Selected Codex profile vanishes while prompt is empty -> MUST NOT silently fall back to Main!
        sheet.syncHostReadiness(backends: backends, profiles: reducedProfiles)
        XCTAssertEqual(sheet.missingSelectedProfileName, "team")
        XCTAssertNil(sheet.selectedProfile)
        XCTAssertTrue(sheet.missingProfileNotice?.contains("no longer available") == true)

        // Reopening the sheet MUST preserve the missing-profile warning until recovered or explicitly changed
        sheet.reset(folders: ["/tmp/repo"], activeCwd: "/tmp/repo", backends: backends, profiles: reducedProfiles)
        sheet.selectBackend(at: 1) // codex
        XCTAssertEqual(sheet.missingSelectedProfileName, "team")
        XCTAssertNil(sheet.selectedProfile)
        XCTAssertTrue(sheet.missingProfileNotice?.contains("no longer available") == true)
        sheet.appendPromptText("Run Codex on team")
        XCTAssertTrue(sheet.validateForSubmission()?.contains("no longer available") == true)

        // Explicit user selection recovers cleanly (submission now succeeds)
        XCTAssertTrue(sheet.selectProfile(named: "main"))
        XCTAssertNil(sheet.missingSelectedProfileName)
        XCTAssertEqual(sheet.selectedProfileName, "main")
        XCTAssertNil(sheet.validateForSubmission())
    }

    func testDismissClearsInFlightReviewLoadingAndRefreshBlockedDuringMutation() throws {
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        let auditor = makeSession(id: "aud-race", title: "Audit", backend: "claude", reviewOf: "bld-race")
        state.sessions = [auditor]
        state.activeSessionId = auditor.id
        state.reviewForwardOpen = true

        let openFinding = ReviewFindingModel(
            id: "f-race",
            reviewId: "r-race",
            title: "Check refresh loading race",
            body: "Dismissing during in-flight refresh must clear loading",
            priority: 1,
            state: "open"
        )
        let info = ReviewForwardInfoModel(
            sessionId: auditor.id,
            reviewOf: "bld-race",
            targetTitle: "Builder",
            findings: [openFinding]
        )
        state.applyReviewForwardInfo(info)

        // Start an in-flight review-info refresh
        let fetchSeq = state.beginActiveReviewInfoFetch()
        XCTAssertTrue(state.reviewForwardLoading)
        XCTAssertEqual(state.activeReviewInfoFetchSeq, fetchSeq)

        // Dismiss finding mid-refresh -> invalidates fetch AND clears reviewForwardLoading immediately
        let controller = WorkspaceController(state: state)
        controller.handle(action: .setReviewFindingState(findingId: "f-race", state: "dismissed"))
        XCTAssertFalse(state.reviewForwardLoading, "Invalidating an in-flight refresh via dismiss must not leave reviewForwardLoading stuck true")
        XCTAssertNil(state.activeReviewInfoFetchSeq)
        XCTAssertEqual(state.reviewForwardInfo?.findings.first?.state, "dismissed")

        // Stale response arrives later -> discarded, does not resurrect finding or stick loading
        XCTAssertFalse(state.applyReviewForwardInfo(info, ifMatchingSeq: fetchSeq))
        XCTAssertEqual(state.reviewForwardInfo?.findings.first?.state, "dismissed")
        XCTAssertFalse(state.reviewForwardLoading)

        // While a finding mutation is in flight, Refresh action must be ignored and button disabled
        state.reviewForwardUpdatingFindingId = "f-race"
        let seqBeforeRefresh = state.reviewInfoFetchSeq
        controller.handle(action: .refreshReviewForwardInfo)
        XCTAssertEqual(state.reviewInfoFetchSeq, seqBeforeRefresh)
        XCTAssertFalse(state.reviewForwardLoading)

        if let device = MTLCreateSystemDefaultDevice() {
            let atlas = CoreTextAtlas(device: device)
            let sel = NativeTextSelectionController()
            let ctx = RenderContext(atlas: atlas, selection: sel)
            let virt = ChatVirtualizer()
            ctx.beginFrame(scale: 2.0, light: 0.0)
            _ = ChatView.render(
                ctx: ctx,
                state: state,
                virtualizer: virt,
                chatRect: CGRect(x: 0, y: 0, width: 960, height: 800),
                windowW: 960,
                windowH: 800,
                composerH: 56,
                expClamped: 0,
                splitChatAlpha: 1.0,
                isCompactPhone: false
            )
            XCTAssertFalse(
                ctx.hitRegions.contains(where: { $0.action == .refreshReviewForwardInfo }),
                "Refresh hit region must be disabled while a finding mutation is in flight"
            )
        }
    }

    func testSandboxHeldResolutionFallbackStrictlyRequiresHTTP404() {
        XCTAssertTrue(SuperspaceClient.shouldFallbackSandboxHeldResolution(statusCode: 404, transportError: false))
        XCTAssertFalse(SuperspaceClient.shouldFallbackSandboxHeldResolution(statusCode: 404, transportError: true))
        XCTAssertFalse(SuperspaceClient.shouldFallbackSandboxHeldResolution(statusCode: nil, transportError: true))
        XCTAssertFalse(SuperspaceClient.shouldFallbackSandboxHeldResolution(statusCode: 500, transportError: false))
        XCTAssertFalse(SuperspaceClient.shouldFallbackSandboxHeldResolution(statusCode: 401, transportError: false))
        XCTAssertFalse(SuperspaceClient.shouldFallbackSandboxHeldResolution(statusCode: 409, transportError: false))
        XCTAssertFalse(SuperspaceClient.shouldFallbackSandboxHeldResolution(statusCode: 200, transportError: false))

        // Malformed sandbox:<id> values MUST fail closed (never fall through to legacy endpoint)
        XCTAssertEqual(SuperspaceClient.validatedSandboxHeldId(from: "sandbox:held-abc_1.2"), "held-abc_1.2")
        XCTAssertNil(SuperspaceClient.validatedSandboxHeldId(from: "sandbox:"))
        XCTAssertNil(SuperspaceClient.validatedSandboxHeldId(from: "sandbox:."))
        XCTAssertNil(SuperspaceClient.validatedSandboxHeldId(from: "sandbox:.."))
        XCTAssertNil(SuperspaceClient.validatedSandboxHeldId(from: "sandbox:../escape"))
        XCTAssertNil(SuperspaceClient.validatedSandboxHeldId(from: "sandbox:a/b"))
        XCTAssertNil(SuperspaceClient.validatedSandboxHeldId(from: "sandbox:bad id"))
        XCTAssertNil(SuperspaceClient.validatedSandboxHeldId(from: "regular-req-1"))
    }

    func testSettingsQuotaSectionHeightGrowsWithoutOverlappingDesktopPermissions() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        state.companionSlots = [.settings]
        state.selectedSettingsCategory = .host
        // 4 providers × 2 paced windows (~426pt) previously overflowed the old 344pt cap into Desktop Permissions
        state.providerQuotas = ["main", "work", "personal", "team"].enumerated().map { idx, prof in
            ProviderQuotaModel(
                backend: idx < 2 ? "claude" : "codex",
                profile: prof,
                status: "ok",
                remainingPercent: 60,
                windows: [
                    QuotaWindowModel(
                        label: "5h",
                        remainingPercent: 55,
                        tone: "green",
                        pace: UsagePaceModel(elapsedFraction: 0.4, projectedPercent: 72, paceLabel: "On pace for ~72% at reset"),
                        status: "ok"
                    ),
                    QuotaWindowModel(
                        label: "7d",
                        remainingPercent: 70,
                        tone: "green",
                        pace: UsagePaceModel(elapsedFraction: 0.5, projectedPercent: 60, paceLabel: "On pace for ~60% at reset"),
                        status: "ok"
                    )
                ]
            )
        }

        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: sel)
        ctx.beginFrame(scale: 2.0, light: 0.0)
        let out = SettingsSurfaceView.render(
            ctx: ctx,
            state: state,
            backdrop: BackdropConfig(),
            slotRect: CGRect(x: 0, y: 0, width: 960, height: 1800),
            scrollY: 0,
            alpha: 1.0,
            osrRunning: false,
            osrStatusNote: ""
        )

        let refreshHit = try XCTUnwrap(out.hitRegions.first(where: { $0.action == .refreshProfilesAndQuota }))
        let permHit = try XCTUnwrap(out.hitRegions.first(where: { $0.action == .openDesktopPermissions }))
        let reservedSpan = permHit.rectPt.minY - refreshHit.rectPt.minY
        XCTAssertGreaterThanOrEqual(
            reservedSpan,
            410,
            "4 profiles × 2 paced windows (~426pt) must push Desktop Permissions strictly below quota content without overlap (got \(reservedSpan)pt)"
        )
    }

    func testPhoneTouchTargetsMeet44ptInProseReviewCollapsedStripAndSettingsQuota() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let atlas = CoreTextAtlas(device: device)
        let sel = NativeTextSelectionController()

        // 1. Prose-only review open on iPhone (Cancel & Refresh >= 44pt)
        let state = WorkspaceState(hostURL: testHostURL, demoMode: false)
        state.supportsLocalDesktopPreviews = false
        state.isCompactPhoneLayout = true
        let builder = makeSession(id: "bld-phone", title: "Builder", backend: "codex")
        let auditor = makeSession(id: "aud-phone", title: "Audit", backend: "claude", reviewOf: "bld-phone")
        state.sessions = [auditor, builder]
        state.activeSessionId = auditor.id
        state.entries = [
            ChatEntry(id: "a1", kind: "assistant", text: "Prose review findings summary.", toolName: nil, isError: false, toolUseId: nil, imageKeys: [], ts: nil)
        ]
        state.reviewForwardOpen = true
        state.applyReviewForwardInfo(ReviewForwardInfoModel(
            sessionId: auditor.id,
            reviewOf: builder.id,
            replyDigest: "sha256:prose",
            replyPreview: "Prose review findings summary.",
            targetTitle: builder.title,
            findings: []
        ))

        let ctx1 = RenderContext(atlas: atlas, selection: sel)
        let virt1 = ChatVirtualizer()
        ctx1.beginFrame(scale: 2.0, light: 0.0)
        _ = ChatView.render(
            ctx: ctx1,
            state: state,
            virtualizer: virt1,
            chatRect: CGRect(x: 0, y: 0, width: 393, height: 852),
            windowW: 393,
            windowH: 852,
            composerH: 56,
            expClamped: 0,
            splitChatAlpha: 1.0,
            isCompactPhone: true
        )
        let proseCancel = try XCTUnwrap(ctx1.hitRegions.first(where: { $0.action == .closeReviewForwardPanel }))
        let proseRefresh = try XCTUnwrap(ctx1.hitRegions.first(where: { $0.action == .refreshReviewForwardInfo }))
        XCTAssertGreaterThanOrEqual(proseCancel.rectPt.width, 44)
        XCTAssertGreaterThanOrEqual(proseCancel.rectPt.height, 44)
        XCTAssertGreaterThanOrEqual(proseRefresh.rectPt.width, 44)
        XCTAssertGreaterThanOrEqual(proseRefresh.rectPt.height, 44)
        XCTAssertFalse(proseCancel.rectPt.intersects(proseRefresh.rectPt))

        // 2. Collapsed sentDigest strip on iPhone (`Send again` & `Open` >= 44pt, also verified in iPhone landscape width 852pt)
        state.reviewForwardOpen = false
        state.reviewForwardSentDigestBySession[auditor.id] = "sha256:prose"
        for (w, h, compact) in [(CGFloat(393), CGFloat(852), true), (CGFloat(852), CGFloat(393), false)] {
            let ctx2 = RenderContext(atlas: atlas, selection: sel)
            let virt2 = ChatVirtualizer()
            ctx2.beginFrame(scale: 2.0, light: 0.0)
            _ = ChatView.render(
                ctx: ctx2,
                state: state,
                virtualizer: virt2,
                chatRect: CGRect(x: 0, y: 0, width: w, height: h),
                windowW: Float(w),
                windowH: Float(h),
                composerH: 56,
                expClamped: 0,
                splitChatAlpha: 1.0,
                isCompactPhone: compact
            )
            let sendAgain = try XCTUnwrap(ctx2.hitRegions.first(where: { $0.action == .openReviewForwardPanel }))
            let openTarget = try XCTUnwrap(ctx2.hitRegions.first(where: { $0.action == .selectSession(builder.id) && $0.accessibilityLabel == "Open \(builder.title)" }))
            XCTAssertGreaterThanOrEqual(sendAgain.rectPt.width, 44)
            XCTAssertGreaterThanOrEqual(sendAgain.rectPt.height, 44)
            XCTAssertGreaterThanOrEqual(openTarget.rectPt.width, 44)
            XCTAssertGreaterThanOrEqual(openTarget.rectPt.height, 44)
            XCTAssertFalse(sendAgain.rectPt.intersects(openTarget.rectPt))
        }

        // 3. Settings -> Safety & Host populated quota Refresh hit >= 44pt on iPhone
        state.companionSlots = [.settings]
        state.selectedSettingsCategory = .host
        state.providerQuotas = [
            ProviderQuotaModel(
                backend: "claude",
                status: "ok",
                remainingPercent: 60,
                windows: [QuotaWindowModel(label: "5h", remainingPercent: 60, tone: "green", status: "ok")]
            )
        ]
        let ctx3 = RenderContext(atlas: atlas, selection: sel)
        ctx3.beginFrame(scale: 2.0, light: 0.0)
        let settingsOut = SettingsSurfaceView.render(
            ctx: ctx3,
            state: state,
            backdrop: BackdropConfig(),
            slotRect: CGRect(x: 0, y: 0, width: 393, height: 852),
            scrollY: 0,
            alpha: 1.0,
            osrRunning: false,
            osrStatusNote: ""
        )
        let quotaRefresh = try XCTUnwrap(settingsOut.hitRegions.first(where: { $0.action == .refreshProfilesAndQuota }))
        XCTAssertGreaterThanOrEqual(quotaRefresh.rectPt.width, 44)
        XCTAssertGreaterThanOrEqual(quotaRefresh.rectPt.height, 44)
    }

    // MARK: - 6. Env-Gated Headless Retina Visual Capture (Dark Obsidian & Light Opal)

    func testCaptureP0NativeWiringRetinaScreenshots() throws {
        guard let outDir = ProcessInfo.processInfo.environment["SUPERSPACE_P0_WIRE_SCREENS_DIR"],
              !outDir.isEmpty else {
            return
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available for offscreen screenshot capture")
        }
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let renderer = try MetalRenderer(
            device: device,
            webProvider: P0StubWebProvider(),
            terminalProvider: P0StubTerminalProvider()
        )

        func makeReviewFindingsState(light: Bool) -> WorkspaceState {
            let s = WorkspaceState(hostURL: testHostURL, demoMode: true)
            s.setLightMode(light, immediate: true)
            s.menuBarRevealSpring.snap(to: 0.0)
            s.spaceSummonSpring.snap(to: 1.0)
            s.ambientPillSpring.snap(to: 1.0)
            s.elapsedTime = 4.2
            s.connected = true
            s.paired = true
            s.menuBarClockText = "Thu 22:15"

            let builder = makeSession(
                id: "sess-builder",
                title: "Refactor session auth & quota pace",
                backend: "codex",
                profile: "team"
            )
            let auditor = makeSession(
                id: "sess-auditor",
                title: "Blind review: Auth & quota pace",
                backend: "claude",
                reviewOf: "sess-builder"
            )
            s.sessions = [auditor, builder]
            s.activeSessionId = auditor.id
            s.livePhase = "idle"
            s.liveModel = "claude-opus-4-6"
            s.entries = [
                ChatEntry(id: "u1", kind: "user", text: "Perform a blind security and reliability audit on the auth and quota pace diff.", toolName: nil, isError: false, toolUseId: nil, imageKeys: [], ts: nil),
                ChatEntry(id: "a1", kind: "assistant", text: "Audit complete. I found 3 actionable items across token refresh expiry validation, Codex profile isolation, and quota window pacing edge cases.", toolName: nil, isError: false, toolUseId: nil, imageKeys: [], ts: nil)
            ]
            s.startOptions = StartOptionsModel(
                folders: ["/Users/oskar/superspace"],
                backends: [
                    BackendOptionModel(id: "claude", ready: true, reason: nil),
                    BackendOptionModel(id: "codex", ready: true, reason: nil),
                    BackendOptionModel(id: "antigravity", ready: true, reason: nil)
                ],
                profiles: [
                    ProfileOptionModel(name: "main", backend: "claude", ready: true),
                    ProfileOptionModel(name: "work", backend: "claude", ready: true),
                    ProfileOptionModel(name: "main", backend: "codex", ready: true),
                    ProfileOptionModel(name: "team", backend: "codex", ready: false, reason: "Codex team isn't logged in", login: "codex login")
                ]
            )
            s.providerQuotas = [
                ProviderQuotaModel(
                    backend: "claude",
                    profile: "work",
                    status: "warning",
                    remainingPercent: 12,
                    windows: [
                        QuotaWindowModel(
                            label: "5h window",
                            remainingPercent: 12,
                            tone: "orange",
                            pace: UsagePaceModel(
                                elapsedFraction: 0.46,
                                projectedPercent: 191,
                                runsOutAt: Date().timeIntervalSince1970 * 1000 + 3600_000,
                                paceLabel: "At this rate, hits limit before reset"
                            ),
                            status: "warning"
                        ),
                        QuotaWindowModel(
                            label: "7d window",
                            remainingPercent: 64,
                            tone: "green",
                            pace: UsagePaceModel(
                                elapsedFraction: 0.52,
                                projectedPercent: 69,
                                paceLabel: "On pace for ~69% at reset"
                            ),
                            status: "ok"
                        )
                    ]
                ),
                ProviderQuotaModel(
                    backend: "codex",
                    profile: "team",
                    status: "limited",
                    remainingPercent: 4,
                    windows: [
                        QuotaWindowModel(
                            label: "5h window",
                            remainingPercent: 4,
                            tone: "red",
                            pace: UsagePaceModel(
                                elapsedFraction: 0.72,
                                projectedPercent: 133,
                                runsOutAt: Date().timeIntervalSince1970 * 1000 + 600_000,
                                paceLabel: "Limit nearly reached"
                            ),
                            status: "limited"
                        )
                    ]
                )
            ]

            let findings: [ReviewFindingModel] = [
                ReviewFindingModel(
                    id: "f1",
                    reviewId: "rev-1",
                    title: "Reject expired session tokens strictly without 5s skew grace",
                    body: "The refresh validator accepts timestamps up to 5 seconds past expiry, allowing replay windows during key rotation.",
                    priority: 1,
                    anchor: ReviewFindingAnchorModel(path: "server/auth.ts", startLine: 42, endLine: 49),
                    outdated: true,
                    suggestion: "if (token.exp <= nowMs) return reject('expired');",
                    raisedBy: ["claude", "codex"],
                    votes: [
                        ReviewFindingVoteModel(backend: "claude", verdict: "agree"),
                        ReviewFindingVoteModel(backend: "codex", verdict: "disagree", note: "Middleware checks exp earlier")
                    ],
                    state: "open"
                ),
                ReviewFindingModel(
                    id: "f2",
                    reviewId: "rev-1",
                    title: "Scope Codex profile quota cache keys by backend + profile",
                    body: "Using only profile name causes Claude 'work' and Codex 'work' quota observations to collide.",
                    priority: 0,
                    anchor: ReviewFindingAnchorModel(path: "server/quota.ts", startLine: 118, endLine: 126),
                    outdated: false,
                    raisedBy: ["codex"],
                    votes: [ReviewFindingVoteModel(backend: "claude", verdict: "agree")],
                    state: "open"
                ),
                ReviewFindingModel(
                    id: "f3",
                    reviewId: "rev-1",
                    title: "Clamp early-window pace projection when elapsed < 5%",
                    body: "Suppress projected percent in the first 5% of a window to avoid noisy spikes.",
                    priority: 2,
                    anchor: ReviewFindingAnchorModel(path: "server/quota.ts", startLine: 79, endLine: 85),
                    outdated: false,
                    raisedBy: ["claude"],
                    state: "sent"
                )
            ]
            let info = ReviewForwardInfoModel(
                sessionId: auditor.id,
                reviewOf: builder.id,
                targetTitle: builder.title,
                findings: findings,
                disagreementCount: 1,
                stale: true,
                staleReason: "workspace_changed",
                reviewedHeadOid: "a1b2c3d",
                currentHeadOid: "e4f5g6h",
                reviewedDiffDigest: "old-diff",
                currentDiffDigest: "new-diff"
            )
            s.reviewForwardOpen = true
            s.applyReviewForwardInfo(info)
            s.reviewForwardExpandedFindingIds.insert("f1")
            s.showHud = true
            s.snapSpaceSlotTransitions()
            return s
        }

        let desktopSize = CGSize(width: 1440, height: 900)
        for (name, isLight) in [("01-fix-selected-and-quota-pace-dark.png", false), ("02-fix-selected-and-quota-pace-light.png", true)] {
            let s = makeReviewFindingsState(light: isLight)
            let path = (outDir as NSString).appendingPathComponent(name)
            let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
            XCTAssertNotNil(tex, "Failed rendering \(name)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Missing capture \(path)")
        }

        // Capture Settings -> Safety & Host (Codex/Claude Profiles + Quota Pace bars) & Held-Domain Approval Card
        for (name, isLight) in [("03-settings-profiles-and-held-domain-dark.png", false), ("04-settings-profiles-and-held-domain-light.png", true)] {
            let s = makeReviewFindingsState(light: isLight)
            s.reviewForwardOpen = false
            s.showHud = false
            s.companionSlots = [.settings]
            s.selectedSettingsCategory = .host
            s.pendingRequests = [
                PendingRequestModel(
                    requestId: "sandbox:held-7742",
                    kind: "permission",
                    toolName: "network",
                    title: "Allow network: api.example.com:443",
                    description: "Outbound HTTPS request held by local sandbox proxy",
                    decisionReason: "Host api.example.com is not in the current session allowlist",
                    defaultToNo: false,
                    suppressAlwaysAllowRule: true,
                    revision: "rev-held-1",
                    networkBadge: "Network · https · api.example.com:443"
                )
            ]
            s.livePendingCount = 1
            s.snapSpaceSlotTransitions()
            let path = (outDir as NSString).appendingPathComponent(name)
            let tex = renderer.renderToTexture(state: s, sizePt: desktopSize, backingScale: 2.0, captureToPNGPath: path)
            XCTAssertNotNil(tex, "Failed rendering \(name)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Missing capture \(path)")
        }
    }
}
