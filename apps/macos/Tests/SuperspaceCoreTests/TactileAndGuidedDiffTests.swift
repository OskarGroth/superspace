import XCTest
import CoreGraphics
import Metal
@testable import SuperspaceCore

private final class TactileSpyHostDelegate: WorkspaceHostDelegate {
    var focusComposerCalls = 0
    var blurComposerCalls = 0
    var submitComposerCalls = 0
    var dismissFloatingOverlayCalls = 0
    var copiedTexts: [String] = []

    func focusComposer() { focusComposerCalls += 1 }
    func blurComposer() { blurComposerCalls += 1 }
    func submitComposer() { submitComposerCalls += 1 }
    func didDismissFloatingOverlay() { dismissFloatingOverlayCalls += 1 }
    func copyToClipboard(_ text: String) { copiedTexts.append(text) }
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
}

final class TactileAndGuidedDiffTests: XCTestCase {

    // MARK: - 1. 12px Magnetic Center / Edge Snap + 50ms Haptic Cooldown

    func testAmbientMagneticSnapCenterAndEdgesWithVisibleFrameInsets() {
        var tracker = AmbientMagneticSnapTracker(
            policy: AmbientMagneticSnapPolicy(thresholdPt: 12.0, marginPt: 16.0, hapticCooldownSec: 0.050)
        )
        // Secondary display offset at x=1440, 1440x900 with 30pt menu bar at top and 60pt Dock at bottom:
        // AppKit origin bottom-left: visibleFrame = (1440, 60, 1440, 810) -> flipped top=30, bottom=840, midX=720.
        let screenFrame = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        let visibleFrame = CGRect(x: 1440, y: 60, width: 1440, height: 810)
        let capsuleSize = CGSize(width: 44, height: 44) // half = 22

        // 1. Within 12pt of horizontal center (720 + 9 = 729) -> snaps cleanly to 720
        let centerSnap = tracker.update(
            localFlippedPt: CGPoint(x: 729, y: 400),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 1.000
        )
        XCTAssertEqual(centerSnap.horizontalTarget, .center)
        XCTAssertNil(centerSnap.verticalTarget)
        XCTAssertEqual(centerSnap.snappedCenter.x, 720, accuracy: 0.001)
        XCTAssertEqual(centerSnap.snappedCenter.y, 400, accuracy: 0.001)
        XCTAssertEqual(centerSnap.normalizedAnchor.x, 0.5, accuracy: 0.0001)
        XCTAssertTrue(centerSnap.shouldTriggerHaptic)

        // 2. Outside 12pt threshold (720 + 14 = 734) -> no snap, free drag
        let freeMove = tracker.update(
            localFlippedPt: CGPoint(x: 734, y: 400),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 1.100
        )
        XCTAssertNil(freeMove.horizontalTarget)
        XCTAssertNil(freeMove.verticalTarget)
        XCTAssertEqual(freeMove.snappedCenter.x, 734, accuracy: 0.001)
        XCTAssertFalse(freeMove.shouldTriggerHaptic)

        // 3. Near left margin edge (visMinX=0 + margin=16 + halfW=22 = 38; pt=47 -> dist 9 <= 12)
        //    and top visible edge (visMinY=30 + margin=16 + halfH=22 = 68; pt=76 -> dist 8 <= 12)
        let topLeftSnap = tracker.update(
            localFlippedPt: CGPoint(x: 47, y: 76),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 1.200
        )
        XCTAssertEqual(topLeftSnap.horizontalTarget, .leftEdge)
        XCTAssertEqual(topLeftSnap.verticalTarget, .topEdge)
        XCTAssertEqual(topLeftSnap.snappedCenter.x, 38, accuracy: 0.001)
        XCTAssertEqual(topLeftSnap.snappedCenter.y, 68, accuracy: 0.001)
        XCTAssertTrue(topLeftSnap.shouldTriggerHaptic)

        // 4. Near right margin edge (1440 - 16 - 22 = 1402; pt=1392 -> dist 10 <= 12)
        //    and bottom visible edge (visMaxY=840 - 16 - 22 = 802; pt=791 -> dist 11 <= 12)
        let bottomRightSnap = tracker.update(
            localFlippedPt: CGPoint(x: 1392, y: 791),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 1.300
        )
        XCTAssertEqual(bottomRightSnap.horizontalTarget, .rightEdge)
        XCTAssertEqual(bottomRightSnap.verticalTarget, .bottomEdge)
        XCTAssertEqual(bottomRightSnap.snappedCenter.x, 1402, accuracy: 0.001)
        XCTAssertEqual(bottomRightSnap.snappedCenter.y, 802, accuracy: 0.001)
        XCTAssertTrue(bottomRightSnap.shouldTriggerHaptic)
    }

    func testAmbientMagneticSnapHapticEdgeTriggeredAndStrict50msCooldown() {
        var tracker = AmbientMagneticSnapTracker()
        let screenFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let visibleFrame = screenFrame
        let capsuleSize = CGSize(width: 44, height: 44)

        // Enter center snap at t = 10.000 -> fires haptic once
        let r1 = tracker.update(
            localFlippedPt: CGPoint(x: 505, y: 400),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 10.000
        )
        XCTAssertEqual(r1.horizontalTarget, .center)
        XCTAssertTrue(r1.shouldTriggerHaptic)

        // Stay inside center snap at t = 10.080 (> 50ms later, still same target) -> MUST NOT buzz continuously
        let r2 = tracker.update(
            localFlippedPt: CGPoint(x: 498, y: 402),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 10.080
        )
        XCTAssertEqual(r2.horizontalTarget, .center)
        XCTAssertFalse(r2.shouldTriggerHaptic, "Holding inside snap must never re-trigger haptic")

        // Leave center snap at t = 10.090 -> no haptic
        let r3 = tracker.update(
            localFlippedPt: CGPoint(x: 530, y: 400),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 10.090
        )
        XCTAssertNil(r3.horizontalTarget)
        XCTAssertFalse(r3.shouldTriggerHaptic)

        // Re-enter center snap at t = 10.100 (100ms since last haptic) -> fires haptic
        let r4 = tracker.update(
            localFlippedPt: CGPoint(x: 503, y: 400),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 10.100
        )
        XCTAssertEqual(r4.horizontalTarget, .center)
        XCTAssertTrue(r4.shouldTriggerHaptic)

        // Immediately snap vertically to top edge at t = 10.130 (only 30ms < 50ms cooldown!) -> suppressed
        let r5 = tracker.update(
            localFlippedPt: CGPoint(x: 503, y: 42),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 10.130
        )
        XCTAssertEqual(r5.verticalTarget, .topEdge)
        XCTAssertFalse(r5.shouldTriggerHaptic, "Haptic within 50ms cooldown must be suppressed")

        // Exit top edge and re-enter at t = 10.155 (55ms >= 50ms after t=10.100) -> fires haptic
        _ = tracker.update(
            localFlippedPt: CGPoint(x: 503, y: 200),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 10.145
        )
        let r6 = tracker.update(
            localFlippedPt: CGPoint(x: 503, y: 42),
            screenFrame: screenFrame,
            visibleFrame: visibleFrame,
            capsuleSize: capsuleSize,
            now: 10.155
        )
        XCTAssertEqual(r6.verticalTarget, .topEdge)
        XCTAssertTrue(r6.shouldTriggerHaptic, "Haptic after >= 50ms cooldown must fire on re-entry")
    }

    // MARK: - 2. Stage 2 Force Touch Proof Peek Latch

    func testForceTouchStageTransitionLatchFiresOncePerPress() {
        var latch = ForceTouchStageLatch()

        // Stage 0 -> 1: primary click, not Force Touch yet
        XCTAssertFalse(latch.update(stage: 1))
        // Clean 1 -> 2 transition: fires!
        XCTAssertTrue(latch.update(stage: 2))
        // Holding Stage 2 pressure must NOT re-trigger
        XCTAssertFalse(latch.update(stage: 2))
        XCTAssertFalse(latch.update(stage: 2))
        // Oscillating 2 -> 1 -> 2 without releasing (stage 0) must NOT re-trigger
        XCTAssertFalse(latch.update(stage: 1))
        XCTAssertFalse(latch.update(stage: 2))
        // Releasing finger (stage 0) resets latch
        XCTAssertFalse(latch.update(stage: 0))
        XCTAssertFalse(latch.hasTriggeredForCurrentPress)
        // Next fresh press 1 -> 2 fires once again
        XCTAssertFalse(latch.update(stage: 1))
        XCTAssertTrue(latch.update(stage: 2))

        // Resetting and jumping directly 0 -> 2 (no Stage 1) must NOT fire
        latch.reset()
        XCTAssertFalse(latch.update(stage: 2))
    }

    // MARK: - 3. Two-Finger Trackpad Swipe-Back Recognizer

    func testTrackpadSwipeBackRecognizerDiscriminatesHorizontalBackFromVerticalAndMomentum() {
        var rec = TrackpadSwipeBackRecognizer(triggerThresholdPt: 54.0, horizontalDominanceRatio: 1.6)

        // Natural scrolling ON: rightward physical swipe sends positive scrollingDeltaX
        XCTAssertFalse(rec.processScroll(
            deltaX: 20, deltaY: 2, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .began, isMomentum: false, isEligibleSurface: true
        ))
        XCTAssertFalse(rec.processScroll(
            deltaX: 22, deltaY: 3, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .changed, isMomentum: false, isEligibleSurface: true
        ))
        // Crosses 54pt threshold cleanly -> triggers once
        XCTAssertTrue(rec.processScroll(
            deltaX: 18, deltaY: 1, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .changed, isMomentum: false, isEligibleSurface: true
        ))
        // Further movement in same gesture must NOT re-trigger
        XCTAssertFalse(rec.processScroll(
            deltaX: 40, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .changed, isMomentum: false, isEligibleSurface: true
        ))
        XCTAssertFalse(rec.processScroll(
            deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .ended, isMomentum: false, isEligibleSurface: true
        ))

        // Post-release momentum events MUST be ignored
        XCTAssertFalse(rec.processScroll(
            deltaX: 120, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .changed, isMomentum: true, isEligibleSurface: true
        ))

        // Traditional scrolling OFF: rightward physical swipe sends negative scrollingDeltaX
        XCTAssertFalse(rec.processScroll(
            deltaX: -30, deltaY: 0, isDirectionInvertedFromDevice: false,
            hasPreciseDeltas: true, phase: .began, isMomentum: false, isEligibleSurface: true
        ))
        XCTAssertTrue(rec.processScroll(
            deltaX: -30, deltaY: 2, isDirectionInvertedFromDevice: false,
            hasPreciseDeltas: true, phase: .changed, isMomentum: false, isEligibleSurface: true
        ))
        _ = rec.processScroll(
            deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: false,
            hasPreciseDeltas: true, phase: .ended, isMomentum: false, isEligibleSurface: true
        )

        // Vertical scroll disqualifies gesture even if slight rightward drift occurs later
        XCTAssertFalse(rec.processScroll(
            deltaX: 4, deltaY: 24, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .began, isMomentum: false, isEligibleSurface: true
        ))
        XCTAssertFalse(rec.processScroll(
            deltaX: 80, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .changed, isMomentum: false, isEligibleSurface: true
        ))
        _ = rec.processScroll(
            deltaX: 0, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .ended, isMomentum: false, isEligibleSurface: true
        )

        // Non-zero horizontal scroll origin blocks swipe-back
        XCTAssertFalse(rec.processScroll(
            deltaX: 80, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .began, isMomentum: false, isEligibleSurface: true,
            horizontalScrollOriginX: 12.0
        ))
        // Ineligible surface (e.g. terminal / web / canvas) blocks swipe-back
        XCTAssertFalse(rec.processScroll(
            deltaX: 80, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .began, isMomentum: false, isEligibleSurface: false
        ))
    }

    // MARK: - 4. Floating Overlay Dismiss Focus Yield Guard

    func testDismissFloatingOverlayNotifiesDelegateOnlyInCollapsedAmbientSky() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let spy = TactileSpyHostDelegate()
        let controller = WorkspaceController(state: state, hostDelegate: spy)

        // In normal `.window` mode (main workspace window), Esc must NEVER ask host to yield activation
        state.presentationMode = .window
        state.composerEditor.setText("", selectEnd: true)
        controller.setFocus(.composer)
        _ = KeyEventRouter.routeEscape(controller: controller)
        XCTAssertEqual(spy.dismissFloatingOverlayCalls, 0, "Main workspace window must never yield focus away on Esc")

        // In collapsed Ambient Floating Sky (`.osPlane`, `!isSummonedTarget`), dismissing Ambient Dialogue yields focus
        state.presentationMode = .osPlane
        state.spaceSummonSpring.snap(to: 0)
        state.ambientDialogueOpen = true
        controller.handle(action: .dismissAmbientDialogue)
        XCTAssertFalse(state.ambientDialogueOpen)
        XCTAssertEqual(spy.dismissFloatingOverlayCalls, 1)

        // Pressing Esc from empty focused ambient composer also tucks and yields focus
        controller.setFocus(.composer)
        _ = KeyEventRouter.routeEscape(controller: controller)
        XCTAssertFalse(state.composerFocused)
        XCTAssertEqual(spy.dismissFloatingOverlayCalls, 2)
    }

    // MARK: - 5. Guided Diff: Risk-First Ordering & Deterministic Classifier

    func testDiffGuidanceRiskFirstClassificationAndOrdering() {
        // High Risk
        XCTAssertEqual(DiffGuidance.classify(path: "migrations/0042_add_tokens.sql"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "server/migrations/01_init.ts"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "server/db.ts"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "schema/users.sql"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "server/auth.ts"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "server/authMiddleware.ts"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "server/secretStore.ts"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "server/sandbox.ts"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "apps/macos/Superspace.entitlements"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "apps/ios/Info.plist"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: "AGENTS.md"), .highRisk)
        XCTAssertEqual(DiffGuidance.classify(path: ".github/workflows/ci.yml"), .highRisk)

        // Core Logic (including non-auth word `authorBio.ts`)
        XCTAssertEqual(DiffGuidance.classify(path: "server/main.ts"), .coreLogic)
        XCTAssertEqual(DiffGuidance.classify(path: "web/src/App.tsx"), .coreLogic)
        XCTAssertEqual(DiffGuidance.classify(path: "web/src/authorBio.ts"), .coreLogic)
        XCTAssertEqual(DiffGuidance.classify(path: "apps/macos/Sources/SuperspaceCore/Views/DiffsView.swift"), .coreLogic)

        // Tests & Docs (even test files covering auth stay in Tests & docs)
        XCTAssertEqual(DiffGuidance.classify(path: "test/auth.test.ts"), .testsAndDocs)
        XCTAssertEqual(DiffGuidance.classify(path: "apps/macos/Tests/SuperspaceCoreTests/TactileTests.swift"), .testsAndDocs)
        XCTAssertEqual(DiffGuidance.classify(path: "web/src/components/Card.spec.tsx"), .testsAndDocs)
        XCTAssertEqual(DiffGuidance.classify(path: "README.md"), .testsAndDocs)
        XCTAssertEqual(DiffGuidance.classify(path: "docs/ARCHITECTURE.md"), .testsAndDocs)

        // Ordering pins High Risk first, Core Logic second, Tests & Docs last, preserving relative order inside each
        let inputPaths = [
            "README.md",
            "server/main.ts",
            "test/main.test.ts",
            "AGENTS.md",
            "web/src/App.tsx",
            "server/db.ts",
        ]
        let files = inputPaths.map { makeChangedFile(path: $0, lines: ["+x"]) }
        let ordered = DiffGuidance.orderedFiles(files).map(\.path)
        XCTAssertEqual(ordered, [
            "AGENTS.md",
            "server/db.ts",
            "server/main.ts",
            "web/src/App.tsx",
            "README.md",
            "test/main.test.ts",
        ])

        let chapters = DiffGuidance.chapters(for: files)
        XCTAssertEqual(chapters.map(\.headerTitle), [
            "High risk · 2",
            "Core logic · 2",
            "Tests & docs · 2",
        ])
        XCTAssertFalse(DiffGuidance.shouldShowChapters(fileCount: 2))
        XCTAssertTrue(DiffGuidance.shouldShowChapters(fileCount: 3))
    }

    // MARK: - 6. Guided Diff: Automatic Lint Suppression Detector

    func testDiffGuidanceLintSuppressionDetectorScansAddedLinesOnly() {
        let file = makeChangedFile(
            path: "server/runner.ts",
            lines: [
                "+++ b/server/runner.ts",
                " // oxlint-disable-next-line no-explicit-any",     // context line -> ignored
                "-// eslint-disable-next-line no-console",          // removed line -> ignored
                "+// oxlint-disable-next-line no-unused-vars",      // 1
                "+// eslint-disable no-console",                    // 2
                "+// @ts-ignore temporary bridge",                  // 3
                "+// @ts-expect-error legacy signature",            // 4
                "+// swiftlint:disable force_cast",                 // 5
                "+_ = run() // nolint:errcheck",                    // 6
                "+#pragma warning disable CS0168",                  // 7
                "+const monolintScore = 42;",                       // normal word -> NOT a match
            ]
        )

        XCTAssertEqual(DiffGuidance.lintSuppressionCount(in: file), 7)
        XCTAssertEqual(DiffGuidance.lintSuppressionLabel(count: 1), "1 lint suppression")
        XCTAssertEqual(DiffGuidance.lintSuppressionLabel(count: 7), "7 lint suppressions")

        let cleanFile = makeChangedFile(
            path: "server/clean.ts",
            lines: [
                "-// @ts-ignore old workaround",
                "+export const clean = true;",
            ]
        )
        XCTAssertEqual(DiffGuidance.lintSuppressionCount(in: cleanFile), 0)
    }

    // MARK: - 7. Guided Diff: Mention in Chat (Draft-Safe, Focuses Composer, Never Auto-Sends)

    func testMentionDiffFileInChatPreservesExistingDraftAndFocusesComposer() {
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let spy = TactileSpyHostDelegate()
        let controller = WorkspaceController(state: state, hostDelegate: spy)
        state.companionSlots = [.diffs]
        controller.setFocus(.diffs)

        // 1. Empty composer -> inserts `@<relativePath> ` and focuses composer
        XCTAssertTrue(controller.mentionDiffFileInChat(path: "./server/auth.ts"))
        XCTAssertEqual(state.composerEditor.text, "@server/auth.ts ")
        XCTAssertTrue(state.composerFocused)
        XCTAssertEqual(spy.focusComposerCalls, 1)
        XCTAssertEqual(spy.submitComposerCalls, 0, "Mention in chat must NEVER auto-send")

        // 2. Existing draft without trailing space -> appends `" @<path> "` without wiping draft
        state.composerEditor.setText("Please tighten validation in", selectEnd: true)
        controller.handle(action: .mentionDiffFileInChat("server/db.ts"))
        XCTAssertEqual(state.composerEditor.text, "Please tighten validation in @server/db.ts ")
        XCTAssertEqual(spy.submitComposerCalls, 0)

        // 3. Existing draft already ending with space -> avoids double space
        controller.handle(action: .mentionDiffFileInChat("AGENTS.md"))
        XCTAssertEqual(state.composerEditor.text, "Please tighten validation in @server/db.ts @AGENTS.md ")

        // 4. Undo cleanly reverts the last mention
        XCTAssertTrue(state.composerEditor.canUndo)
        state.composerEditor.apply(.undo)
        XCTAssertEqual(state.composerEditor.text, "Please tighten validation in @server/db.ts ")
    }

    // MARK: - 8. DiffsView Collapsible Chapters, Quick Actions & Collapse Unchanged (Dark + Light Parity)

    func testDiffsViewCollapsibleChaptersQuickActionsAndUnchangedCollapsing() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: selection)

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let controller = WorkspaceController(state: state)
        state.activeSessionId = "sess-guided"
        state.companionSlots = [.diffs]

        let highRiskFile = makeChangedFile(
            path: "server/auth.ts",
            lines: [
                " import { verify } from './jwt';",
                " const ttl = 60;",
                "-export function check() { return true; }",
                "+// @ts-ignore quick bypass",
                "+export function check(token: string) { return verify(token); }",
                " export const ok = 1;",
            ]
        )
        let coreFile = makeChangedFile(path: "server/main.ts", lines: [" const a = 1;", "+const b = 2;"])
        let testFile = makeChangedFile(path: "test/auth.test.ts", lines: ["+test('auth', () => {});"])

        let slotRect = CGRect(x: 420, y: 20, width: 520, height: 640)

        // 1. Only 2 files -> ZERO chapter headers shown (ultra-minimal)
        state.sessionChanges = SessionChangesModel(git: true, branch: "feat/lean", files: [coreFile, testFile], note: nil)
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        _ = DiffsView.render(ctx: ctx, state: state, rectPt: slotRect, isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        XCTAssertFalse(ctx.hitRegions.contains(where: {
            if case .toggleDiffChapter = $0.action { return true }
            return false
        }), "1–2 file diffs must NOT render chapter headers")

        // 2. 3+ files -> renders High risk, Core logic, Tests & docs chapters + per-file quick actions in Dark & Light
        state.sessionChanges = SessionChangesModel(git: true, branch: "feat/guided", files: [testFile, coreFile, highRiskFile], note: nil)
        state.selectedDiffFilePath = nil // defaults to first risk-ordered file (`server/auth.ts`)

        for lightVal: Float in [0.0, 1.0] {
            ctx.clearFrameLists()
            ctx.beginFrame(scale: 2.0, light: lightVal)
            _ = DiffsView.render(ctx: ctx, state: state, rectPt: slotRect, isFullscreenSlot: false, expClamped: 0, alpha: 1.0)

            let chapterIds: [String] = ctx.hitRegions.compactMap {
                if case .toggleDiffChapter(let id) = $0.action { return id }
                return nil
            }
            XCTAssertEqual(chapterIds, ["highRisk", "coreLogic", "testsAndDocs"])

            XCTAssertTrue(ctx.hitRegions.contains(where: {
                if case .mentionDiffFileInChat("server/auth.ts") = $0.action { return true }
                return false
            }), "Active diff file header must expose Mention in chat action")

            XCTAssertTrue(ctx.hitRegions.contains(where: {
                if case .copyTextWithBadge(text: "server/auth.ts", badgeId: _) = $0.action { return true }
                return false
            }), "Active diff file header must expose Copy path action")

            XCTAssertTrue(ctx.hitRegions.contains(where: {
                if case .toggleDiffCollapseUnchanged = $0.action { return true }
                return false
            }), "Diff controls must expose Collapse unchanged toggle when context lines exist")

            // Verify zero stroked borders across all DiffsView solid controls in both themes
            let bordered = ctx.layerUI[ctx.activeLayer.rawValue].filter { $0.params0.z == 0 && $0.params0.y > 0.01 }
            XCTAssertTrue(bordered.isEmpty, "All DiffsView controls and chapters must remain strictly borderless")
        }

        // 3. Collapsing `testsAndDocs` chapter hides its file chip cleanly
        controller.handle(action: .toggleDiffChapter("testsAndDocs"))
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        _ = DiffsView.render(ctx: ctx, state: state, rectPt: slotRect, isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        let visiblePaths = Set(ctx.hitRegions.compactMap { hit -> String? in
            if case .selectDiffFile(let p) = hit.action { return p }
            return nil
        })
        XCTAssertTrue(visiblePaths.contains("server/auth.ts"))
        XCTAssertTrue(visiblePaths.contains("server/main.ts"))
        XCTAssertFalse(visiblePaths.contains("test/auth.test.ts"), "Collapsing Tests & docs chapter must hide its file chips")

        // 4. `displayRows(collapseUnchanged: true)` collapses context runs and preserves exact line numbers
        let collapsedRows = DiffsView.displayRows(for: highRiskFile.hunks[0], collapseUnchanged: true)
        XCTAssertEqual(collapsedRows, [
            .collapsedUnchanged(count: 2),
            .code(rawLine: "-export function check() { return true; }", oldLineNo: 3, newLineNo: 3, logicalOrdinal: 2),
            .code(rawLine: "+// @ts-ignore quick bypass", oldLineNo: 4, newLineNo: 3, logicalOrdinal: 3),
            .code(rawLine: "+export function check(token: string) { return verify(token); }", oldLineNo: 4, newLineNo: 4, logicalOrdinal: 4),
            .collapsedUnchanged(count: 1),
        ])
    }

    // MARK: - 9. Codex Astra Audit Regressions (Performance, Viewport Cap, Narrow Widths, Scanner, Swipe Cancel, Cooldown)

    func testAmbientMagneticSnapCooldownPreservedAcrossConsecutiveDrags() {
        var tracker = AmbientMagneticSnapTracker()
        let screenFrame = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let capsuleSize = CGSize(width: 44, height: 44)

        // Drag 1 snaps to center at t = 10.000 -> triggers haptic
        let r1 = tracker.update(
            localFlippedPt: CGPoint(x: 502, y: 400),
            screenFrame: screenFrame,
            visibleFrame: screenFrame,
            capsuleSize: capsuleSize,
            now: 10.000
        )
        XCTAssertTrue(r1.shouldTriggerHaptic)

        // End drag 1 & start drag 2 (`reset()` clears snap axes WITHOUT clearing `lastHapticTimestamp`)
        tracker.reset()
        XCTAssertNil(tracker.lastHorizontalTarget)
        XCTAssertEqual(tracker.lastHapticTimestamp, 10.000)

        // Drag 2 enters snap only 25ms later (< 50ms cooldown) -> MUST NOT trigger haptic
        let r2 = tracker.update(
            localFlippedPt: CGPoint(x: 502, y: 400),
            screenFrame: screenFrame,
            visibleFrame: screenFrame,
            capsuleSize: capsuleSize,
            now: 10.025
        )
        XCTAssertEqual(r2.horizontalTarget, .center)
        XCTAssertFalse(r2.shouldTriggerHaptic, "50ms haptic cooldown must persist across consecutive drags")

        // Reset for drag 3 after >= 50ms (t = 10.060) -> triggers haptic cleanly
        tracker.reset()
        let r3 = tracker.update(
            localFlippedPt: CGPoint(x: 502, y: 400),
            screenFrame: screenFrame,
            visibleFrame: screenFrame,
            capsuleSize: capsuleSize,
            now: 10.060
        )
        XCTAssertTrue(r3.shouldTriggerHaptic)
    }

    func testTrackpadSwipeBackCancelledGestureNeverNavigatesBackward() {
        var rec = TrackpadSwipeBackRecognizer(triggerThresholdPt: 54.0, horizontalDominanceRatio: 1.6)

        XCTAssertFalse(rec.processScroll(
            deltaX: 25, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .began, isMomentum: false, isEligibleSurface: true
        ))
        XCTAssertFalse(rec.processScroll(
            deltaX: 20, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .changed, isMomentum: false, isEligibleSurface: true
        ))
        // Even if the final `.cancelled` event carries +30pt (total 75pt > 54pt), cancelled MUST NOT navigate back!
        XCTAssertFalse(rec.processScroll(
            deltaX: 30, deltaY: 0, isDirectionInvertedFromDevice: true,
            hasPreciseDeltas: true, phase: .cancelled, isMomentum: false, isEligibleSurface: true
        ), "Cancelled swipe gesture must never trigger backward navigation")
        XCTAssertFalse(rec.isTracking)
        XCTAssertEqual(rec.accumulatedRightX, 0)
    }

    func testDiffGuidanceLintScannerIgnoresStringLiteralsAndCatchesPlusPlusCode() {
        let file = makeChangedFile(
            path: "apps/macos/Sources/SuperspaceCore/DiffGuidance.swift",
            lines: [
                "+++ b/apps/macos/Sources/SuperspaceCore/DiffGuidance.swift", // unified header -> ignored
                "+        \"oxlint-disable\",",                              // string literal -> ignored
                "+        \"eslint-disable\",",                              // string literal -> ignored
                "+        let msg = \"// @ts-ignore in string literal\";",   // string literal -> ignored
                "+        let p = \"#pragma warning disable CS0168\";",      // string literal -> ignored
                "+        let q = '/* swiftlint:disable force_cast */';",    // single-quoted string -> ignored
                "+++i; // eslint-disable-line no-plusplus",                  // real added `++i` code + comment -> MATCH (1)
                "+const x = foo(); /* @ts-expect-error legacy */",           // block comment -> MATCH (2)
                "+ * swiftlint:disable force_cast",                          // block-comment continuation -> MATCH (3)
                "+#pragma warning disable CS0168",                           // preprocessor directive -> MATCH (4)
                "+SELECT 1 -- nolint",                                       // SQL comment -> MATCH (5)
            ]
        )

        let matched = DiffGuidance.lintSuppressionLines(in: file)
        XCTAssertEqual(matched.count, 5, "Must flag real comments/directives including `++i` lines while ignoring string literals")
        XCTAssertTrue(matched[0].contains("++i; // eslint-disable-line"))
    }

    func testDiffGuidanceMemoizationPrevents120HzFrameStallOnLargeDiffs() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: selection)

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        state.activeSessionId = "sess-perf"
        state.companionSlots = [.diffs]

        // 30 files × 250 lines = 7,500 lines (previously caused ~103ms/frame rescanning every file per frame)
        let bigLines: [String] = (0..<250).map { i in
            i == 42 ? "+// @ts-ignore intentional check" : "+let value_\(i) = \"normal code line \(i)\""
        }
        let files: [ChangedFileModel] = (0..<30).map { idx in
            makeChangedFile(path: "server/module_\(idx).ts", lines: bigLines)
        }
        state.sessionChanges = SessionChangesModel(git: true, branch: "feat/perf", files: files, note: nil)
        let v1 = state.sessionChangesVersion
        let snap1 = state.cachedDiffGuidance(for: state.sessionChanges!)
        XCTAssertEqual(snap1.suppressionCount(for: "server/module_0.ts"), 1)

        // Render 60 consecutive frames: must hit O(1) cache every frame with zero version churn
        let slotRect = CGRect(x: 420, y: 20, width: 520, height: 640)
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<60 {
            ctx.clearFrameLists()
            ctx.beginFrame(scale: 2.0, light: 0.0)
            _ = DiffsView.render(ctx: ctx, state: state, rectPt: slotRect, isFullscreenSlot: false, expClamped: 0, alpha: 1.0)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(state.sessionChangesVersion, v1)
        let diffBudgetSec: Double = ProcessInfo.processInfo.environment["CI"] != nil ? 6.0 : 2.0
        XCTAssertLessThan(elapsed, diffBudgetSec, "60 frames of DiffsView on 30 large files must stay fast via O(1) guidance memoization (took \(elapsed)s)")

        // Mutating `sessionChanges` bumps `sessionChangesVersion` and invalidates the cache immediately
        let updatedFiles = [makeChangedFile(path: "server/clean.ts", lines: ["+const ok = 1;"])]
        state.sessionChanges = SessionChangesModel(git: true, branch: "feat/perf", files: updatedFiles, note: nil)
        XCTAssertGreaterThan(state.sessionChangesVersion, v1)
        let snap2 = state.cachedDiffGuidance(for: state.sessionChanges!)
        XCTAssertEqual(snap2.orderedFiles.map(\.path), ["server/clean.ts"])
        XCTAssertEqual(snap2.suppressionCount(for: "server/clean.ts"), 0)
    }

    func testDiffsViewExpanded20LongFilenamesAt320x640PreservesDiffViewportAndNarrowControls() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: selection)

        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        state.activeSessionId = "sess-narrow"
        state.companionSlots = [.diffs]
        state.diffFilesExpanded = true

        var files: [ChangedFileModel] = [
            makeChangedFile(
                path: "server/auth/SuperLongAuthenticationMiddlewareImplementation.ts",
                lines: [
                    " const a = 1;",
                    "-const b = 2;",
                    "+// @ts-ignore check",
                    "+const b = 3;",
                    " const c = 4;",
                ]
            )
        ]
        for idx in 1..<20 {
            files.append(makeChangedFile(
                path: "apps/macos/Sources/SuperspaceCore/VeryLongFeatureModuleFilenameNumber\(idx).swift",
                lines: [" let ctx = 0", "+let v\(idx) = \(idx)"]
            ))
        }
        state.sessionChanges = SessionChangesModel(git: true, branch: "feat/narrow", files: files, note: nil)
        state.selectedDiffFilePath = files[0].path

        let narrowSlot = CGRect(x: 0, y: 0, width: 320, height: 640)
        for lightVal: Float in [0.0, 1.0] {
            ctx.clearFrameLists()
            ctx.beginFrame(scale: 2.0, light: lightVal)
            _ = DiffsView.render(ctx: ctx, state: state, rectPt: narrowSlot, isFullscreenSlot: false, expClamped: 0, alpha: 1.0)

            // Diff viewport MUST remain visible with active hunk + file quick actions (never crushed to 0pt!)
            let askHit = ctx.hitRegions.first {
                if case .askAgentDiffHunk = $0.action { return true }
                return false
            }
            XCTAssertNotNil(askHit, "Diff body must remain visible at 320x640 with 20 expanded long filenames")
            if let askHit {
                // Ensure the file list left substantial room (ask hunk starts well above bottom half)
                XCTAssertLessThan(askHit.rectPt.minY, narrowSlot.maxY - 120)
            }

            // All narrow quick actions + collapse unchanged toggle MUST remain visible and clickable at 320pt!
            XCTAssertTrue(ctx.hitRegions.contains(where: {
                if case .toggleDiffCollapseUnchanged = $0.action { return true }
                return false
            }), "Collapse unchanged / Compact toggle must stay visible at 320pt width")
            XCTAssertTrue(ctx.hitRegions.contains(where: {
                if case .mentionDiffFileInChat(files[0].path) = $0.action { return true }
                return false
            }), "Mention in chat must stay visible on narrow 320pt file header")
            XCTAssertTrue(ctx.hitRegions.contains(where: {
                if case .copyTextWithBadge(text: files[0].path, badgeId: _) = $0.action { return true }
                return false
            }), "Copy path must stay visible on narrow 320pt file header")
            XCTAssertTrue(ctx.hitRegions.contains(where: {
                if case .toggleDiffFileReviewed(files[0].path) = $0.action { return true }
                return false
            }), "Mark reviewed must stay visible on narrow 320pt file header")
        }
    }

    func testLiveSessionChangesLoadSelectsRiskFirstFileAndRespectsCollapseUnchangedOnBackwardLazyLoad() throws {
        let base = URL(string: "http://127.0.0.1:4317")!
        let state = WorkspaceState(hostURL: base)
        let client = try SuperspaceClient(baseURL: base, stateDir: nil, state: state, offlineOnly: true)
        state.activeSessionId = "sess-live-risk"
        state.companionSlots = [.diffs]

        // 1. Live fetch returns Tests & Docs first, Core Logic second, High Risk last -> must auto-select High Risk!
        let rawChanges = SessionChangesModel(
            git: true,
            branch: "feat/live",
            files: [
                makeChangedFile(path: "README.md", lines: ["+docs"]),
                ChangedFileModel(path: "server/main.ts", oldPath: nil, status: "M", hunks: [], added: 20, removed: 2, binary: false, tier: "on-demand"),
                makeChangedFile(path: "server/auth.ts", lines: ["+verify()"]),
            ],
            note: nil
        )
        client.applyFetchedSessionChangesOnMain(
            rawChanges,
            sessionId: "sess-live-risk",
            file: nil,
            source: .workingTree,
            requestGen: state.sessionChangesRequestGen,
            hostGen: client.currentHostSwitchGen
        )
        XCTAssertEqual(state.selectedDiffFilePath, "server/auth.ts", "Live diff load must default to first risk-ordered file")

        // 2. Lazy-loaded backward navigation (`pendingDiffSelectLastHunkPath`) respects `state.diffCollapseUnchanged`
        state.diffCollapseUnchanged = true
        state.selectedDiffFilePath = "server/main.ts"
        state.pendingDiffSelectLastHunkPath = "server/main.ts"

        let loadedMain = ChangedFileModel(
            path: "server/main.ts",
            oldPath: nil,
            status: "M",
            hunks: [
                DiffHunkModel(oldStart: 1, oldLines: 12, newStart: 1, newLines: 13, lines: [
                    " line 1", " line 2", " line 3", " line 4", " line 5",
                    "+added 1",
                    " line 6", " line 7", " line 8", " line 9", " line 10", " line 11",
                ]),
                DiffHunkModel(oldStart: 50, oldLines: 3, newStart: 51, newLines: 4, lines: [
                    " tail ctx",
                    "+tail added",
                ]),
            ],
            added: 2,
            removed: 0,
            binary: false,
            tier: "inline"
        )
        client.applyFetchedSessionChangesOnMain(
            SessionChangesModel(git: true, branch: "feat/live", files: [loadedMain], note: nil),
            sessionId: "sess-live-risk",
            file: "server/main.ts",
            source: .workingTree,
            requestGen: state.sessionChangesRequestGen,
            hostGen: client.currentHostSwitchGen
        )

        let expectedCollapsedOffset = Double(DiffsView.hunkContentOffsetY(in: loadedMain, hunkIndex: 1, collapseUnchanged: true))
        let uncollapsedOffset = Double(DiffsView.hunkContentOffsetY(in: loadedMain, hunkIndex: 1, collapseUnchanged: false))
        XCTAssertLessThan(expectedCollapsedOffset, uncollapsedOffset)
        XCTAssertEqual(state.activeDiffHunkIndex, 1)
        XCTAssertEqual(state.diffScrollY, expectedCollapsedOffset, accuracy: 0.01)
    }

    func testToggleDiffCollapseUnchangedClearsDiffSelectionAndReanchorsScroll() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("No Metal GPU available")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let state = WorkspaceState(hostURL: URL(string: "http://127.0.0.1:4317")!)
        let controller = WorkspaceController(state: state, selection: selection)
        state.activeSessionId = "sess-sel"
        state.companionSlots = [.diffs]

        let multiHunk = ChangedFileModel(
            path: "server/main.ts",
            oldPath: nil,
            status: "M",
            hunks: [
                DiffHunkModel(oldStart: 1, oldLines: 10, newStart: 1, newLines: 11, lines: [
                    " ctx1", " ctx2", " ctx3", " ctx4", " ctx5", " ctx6",
                    "+added",
                    " ctx7", " ctx8", " ctx9",
                ]),
                DiffHunkModel(oldStart: 40, oldLines: 2, newStart: 41, newLines: 3, lines: [
                    " ctxA",
                    "+addedB",
                ]),
            ],
            added: 2,
            removed: 0,
            binary: false,
            tier: "inline"
        )
        state.sessionChanges = SessionChangesModel(git: true, branch: "main", files: [multiHunk], note: nil)
        state.selectedDiffFilePath = multiHunk.path
        state.activeDiffHunkIndex = 1
        state.diffScrollY = 850
        state.diffScrollSpring.snap(to: 850)

        // Create an active diff text selection spanning context lines
        selection.beginFrame()
        selection.registerLine(
            surface: "diff",
            blockId: multiHunk.path,
            lineOrdinal: 0,
            text: "ctx1",
            rectPt: CGRect(x: 100, y: 100, width: 120, height: 16),
            role: .mono,
            sizePt: 11.5
        )
        _ = selection.beginSelection(at: CGPoint(x: 110, y: 108), clickCount: 2, atlas: atlas)
        selection.endSelection()
        XCTAssertTrue(selection.hasSelection)
        XCTAssertEqual(selection.activeSurface, "diff")

        // Toggling collapse unchanged must clear stale diff selection and re-anchor scroll to hunk 1's collapsed offset
        controller.toggleDiffCollapseUnchanged()
        XCTAssertTrue(state.diffCollapseUnchanged)
        XCTAssertFalse(selection.hasSelection, "Toggling collapse unchanged must clear active diff selection")
        let expectedY = Double(DiffsView.hunkContentOffsetY(in: multiHunk, hunkIndex: 1, collapseUnchanged: true))
        XCTAssertEqual(state.diffScrollY, expectedY, accuracy: 0.01)
        XCTAssertEqual(state.diffScrollSpring.position, expectedY, accuracy: 0.01)
    }

    // MARK: - Helpers

    private func makeChangedFile(path: String, lines: [String]) -> ChangedFileModel {
        let added = lines.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count
        let removed = lines.filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count
        return ChangedFileModel(
            path: path,
            oldPath: nil,
            status: "modified",
            hunks: [
                DiffHunkModel(
                    oldStart: 1,
                    oldLines: max(1, lines.count),
                    newStart: 1,
                    newLines: max(1, lines.count),
                    lines: lines
                )
            ],
            added: added,
            removed: removed,
            binary: false,
            tier: "inline"
        )
    }
}
