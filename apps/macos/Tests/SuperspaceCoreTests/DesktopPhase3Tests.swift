import XCTest
import CoreGraphics
@testable import SuperspaceCore

final class DesktopPhase3Tests: XCTestCase {

    // MARK: - 1. DesktopClickPacing: Cubic-Bezier Trajectory, Bounds, Monotonicity & Duration Clamping

    func testClickPacingStartEndMonotonicityAndGentleArc() {
        let start = CGPoint(x: 100, y: 200)
        let end = CGPoint(x: 700, y: 500)
        let path = DesktopClickPacing.planTrajectory(from: start, to: end, durationMs: 260, steps: 20)

        XCTAssertEqual(path.count, 21)
        XCTAssertEqual(path.first?.point, start)
        XCTAssertEqual(path.first?.progress, 0.0)
        XCTAssertEqual(path.first?.offsetMs, 0.0)
        XCTAssertEqual(path.last?.point, end)
        XCTAssertEqual(path.last?.progress, 1.0)
        XCTAssertEqual(path.last?.offsetMs ?? -1, 260.0, accuracy: 0.001)

        // Verify strict monotonicity of progress and offsetMs, finite points, and bounded arc
        let minX = min(start.x, end.x) - 60
        let maxX = max(start.x, end.x) + 60
        let minY = min(start.y, end.y) - 60
        let maxY = max(start.y, end.y) + 60

        var maxPerpendicularDeviation: Double = 0.0
        let lineDX = Double(end.x - start.x)
        let lineDY = Double(end.y - start.y)
        let lineLen = hypot(lineDX, lineDY)

        for i in 0..<path.count {
            let pt = path[i]
            XCTAssertTrue(pt.point.x.isFinite && pt.point.y.isFinite)
            XCTAssertGreaterThanOrEqual(pt.point.x, minX)
            XCTAssertLessThanOrEqual(pt.point.x, maxX)
            XCTAssertGreaterThanOrEqual(pt.point.y, minY)
            XCTAssertLessThanOrEqual(pt.point.y, maxY)

            if i > 0 {
                XCTAssertGreaterThan(pt.progress, path[i - 1].progress)
                XCTAssertGreaterThan(pt.offsetMs, path[i - 1].offsetMs)
            }

            let cross = abs((Double(pt.point.x - start.x) * lineDY) - (Double(pt.point.y - start.y) * lineDX))
            let perp = cross / lineLen
            maxPerpendicularDeviation = max(maxPerpendicularDeviation, perp)
        }

        // Must have a subtle, visible human-readable arc (> 2pt) without wild overshoot (<= 40pt)
        XCTAssertGreaterThan(maxPerpendicularDeviation, 2.0)
        XCTAssertLessThanOrEqual(maxPerpendicularDeviation, 40.0)
    }

    func testClickPacingDurationClampingAndZeroDistance() {
        XCTAssertEqual(DesktopClickPacing.clampDurationMs(10), 80.0)
        XCTAssertEqual(DesktopClickPacing.clampDurationMs(-50), 80.0)
        XCTAssertEqual(DesktopClickPacing.clampDurationMs(220), 220.0)
        XCTAssertEqual(DesktopClickPacing.clampDurationMs(9999), 450.0)
        XCTAssertEqual(DesktopClickPacing.clampDurationMs(.nan), 220.0)
        XCTAssertEqual(DesktopClickPacing.clampDurationMs(.infinity), 220.0)

        let shortPath = DesktopClickPacing.planTrajectory(
            from: CGPoint(x: 10, y: 10),
            to: CGPoint(x: 120, y: 40),
            durationMs: 15,
            steps: 10
        )
        XCTAssertEqual(shortPath.last?.offsetMs ?? -1, 80.0, accuracy: 0.001)

        let longPath = DesktopClickPacing.planTrajectory(
            from: CGPoint(x: 10, y: 10),
            to: CGPoint(x: 2400, y: 1200),
            durationMs: 3000,
            steps: 10
        )
        XCTAssertEqual(longPath.last?.offsetMs ?? -1, 450.0, accuracy: 0.001)

        let stationary = DesktopClickPacing.planTrajectory(
            from: CGPoint(x: 400, y: 300),
            to: CGPoint(x: 400, y: 300),
            durationMs: 120
        )
        XCTAssertEqual(stationary.count, 2)
        XCTAssertEqual(stationary.first?.point, CGPoint(x: 400, y: 300))
        XCTAssertEqual(stationary.last?.point, CGPoint(x: 400, y: 300))
        XCTAssertEqual(stationary.last?.offsetMs, 120.0)

        // Drag durationMs parity: 50ms..5000ms (distinct from move/click 80ms..450ms)
        XCTAssertEqual(DesktopClickPacing.clampDragDurationMs(10), 50.0)
        XCTAssertEqual(DesktopClickPacing.clampDragDurationMs(1250), 1250.0)
        XCTAssertEqual(DesktopClickPacing.clampDragDurationMs(9999), 5000.0)
        let dragPath = DesktopClickPacing.planDragTrajectory(
            from: CGPoint(x: 100, y: 100),
            to: CGPoint(x: 900, y: 400),
            durationMs: 2500
        )
        XCTAssertEqual(dragPath.first?.point, CGPoint(x: 100, y: 100))
        XCTAssertEqual(dragPath.last?.point, CGPoint(x: 900, y: 400))
        XCTAssertEqual(dragPath.last?.offsetMs ?? -1, 2500.0, accuracy: 0.001)
    }

    // MARK: - 2. DesktopPhysicalYieldGuard: Synthetic Tag Ignoring, Physical Yield, Cooldown & Reset

    func testPhysicalYieldGuardIgnoresSyntheticTagAndYieldsOnHumanInput() {
        let syntheticTag: Int64 = 0x5353_0000_CAFE_BABE
        var yieldGuard = DesktopPhysicalYieldGuard(syntheticEventTag: syntheticTag, cooldownSec: 2.5, moveThresholdPt: 6.0)

        // Synthetic move, click, and keydown matching tag MUST be ignored cleanly
        XCTAssertFalse(yieldGuard.observeMouseMove(to: CGPoint(x: 100, y: 100), userData: syntheticTag, at: 10.0))
        XCTAssertFalse(yieldGuard.observeMouseMove(to: CGPoint(x: 500, y: 500), userData: syntheticTag, at: 10.1))
        XCTAssertFalse(yieldGuard.observeMouseClick(userData: syntheticTag, at: 10.2))
        XCTAssertFalse(yieldGuard.observeKeyDown(userData: syntheticTag, at: 10.3))
        XCTAssertFalse(yieldGuard.isYielded(at: 10.3))
        XCTAssertEqual(yieldGuard.yieldCount, 0)

        // Tiny < 6pt non-synthetic pointer jitter around synthetic location MUST NOT falsely yield
        XCTAssertFalse(yieldGuard.observeMouseMove(to: CGPoint(x: 503, y: 502), userData: 0, at: 10.4))
        XCTAssertFalse(yieldGuard.isYielded(at: 10.4))

        // Physical mouse displacement >= 6pt triggers immediate yield with 2.5s cooldown
        XCTAssertTrue(yieldGuard.observeMouseMove(to: CGPoint(x: 510, y: 500), userData: 0, at: 10.5))
        XCTAssertTrue(yieldGuard.isYielded(at: 10.5))
        XCTAssertEqual(yieldGuard.lastYieldReason, "physical_mouse_move")
        XCTAssertEqual(yieldGuard.remainingCooldownMs(at: 10.5), 2500)
        XCTAssertEqual(yieldGuard.remainingCooldownMs(at: 12.0), 1000)

        // Cooldown expires cleanly at 13.0s
        XCTAssertFalse(yieldGuard.isYielded(at: 13.0))
        XCTAssertEqual(yieldGuard.remainingCooldownMs(at: 13.0), 0)

        // Non-synthetic mouse click yields immediately
        XCTAssertTrue(yieldGuard.observeMouseClick(userData: 0, at: 14.0))
        XCTAssertTrue(yieldGuard.isYielded(at: 14.1))
        XCTAssertEqual(yieldGuard.lastYieldReason, "physical_mouse_click")

        // Explicit reset clears yield immediately
        yieldGuard.reset()
        XCTAssertFalse(yieldGuard.isYielded(at: 14.2))
        XCTAssertEqual(yieldGuard.remainingCooldownMs(at: 14.2), 0)

        // Non-synthetic keydown (or stale tag after rotation) yields immediately
        let rotatedTag: Int64 = 0x5353_0000_1234_5678
        yieldGuard.rotateSyntheticEventTag(rotatedTag)
        XCTAssertFalse(yieldGuard.isSyntheticEvent(userData: syntheticTag))
        XCTAssertTrue(yieldGuard.isSyntheticEvent(userData: rotatedTag))
        XCTAssertTrue(yieldGuard.observeKeyDown(userData: syntheticTag, at: 15.0))
        XCTAssertTrue(yieldGuard.isYielded(at: 15.0))
        XCTAssertEqual(yieldGuard.lastYieldReason, "physical_key_down")

        yieldGuard.resume()
        XCTAssertFalse(yieldGuard.isYielded(at: 15.1))
    }

    // MARK: - 3. DesktopInkState: Smoothing, Bounding Rect, inkRevision, Max Cap & Clear

    func testInkStateSmoothingBoundsRevisionCapAndClear() {
        var ink = DesktopInkState()
        XCTAssertTrue(ink.isEmpty)
        XCTAssertEqual(ink.inkRevision, 0)
        XCTAssertNil(ink.combinedBoundsGlobalPt)

        // Draw a stroke with 5 points
        ink.beginStroke(at: CGPoint(x: 100, y: 100), timestampMs: 1000, id: "s1")
        ink.appendPoint(CGPoint(x: 120, y: 110), timestampMs: 1016)
        ink.appendPoint(CGPoint(x: 150, y: 140), timestampMs: 1032)
        ink.appendPoint(CGPoint(x: 180, y: 125), timestampMs: 1048)
        ink.appendPoint(CGPoint(x: 210, y: 160), timestampMs: 1064)

        let committed = ink.endStroke()
        XCTAssertNotNil(committed)
        XCTAssertEqual(ink.inkRevision, 1)
        XCTAssertEqual(ink.strokes.count, 1)

        // Smoothed stroke preserves exact start & end points and refines interior
        XCTAssertEqual(committed?.smoothedPoints.first?.cgPoint, CGPoint(x: 100, y: 100))
        XCTAssertEqual(committed?.smoothedPoints.last?.cgPoint, CGPoint(x: 210, y: 160))
        XCTAssertGreaterThan(committed?.smoothedPoints.count ?? 0, committed?.rawPoints.count ?? 0)

        // Bounding rect encompasses start and end
        let bounds = try! XCTUnwrap(ink.combinedBoundsGlobalPt)
        XCTAssertLessThanOrEqual(bounds.minX, 100.0)
        XCTAssertGreaterThanOrEqual(bounds.maxX, 210.0)
        XCTAssertLessThanOrEqual(bounds.minY, 100.0)
        XCTAssertGreaterThanOrEqual(bounds.maxY, 160.0)

        // Absorption clamping
        ink.setAbsorption(progress: 1.8, targetOrbCenter: CGPoint(x: 500, y: 50))
        XCTAssertEqual(ink.absorptionProgress, 1.0)
        XCTAssertEqual(ink.absorptionTargetPt, CGPoint(x: 500, y: 50))
        ink.setAbsorption(progress: -0.5)
        XCTAssertEqual(ink.absorptionProgress, 0.0)

        // Enforce maxStrokes FIFO cap
        for i in 2...30 {
            ink.beginStroke(at: CGPoint(x: Double(i * 10), y: 200), timestampMs: Double(i * 100), id: "s\(i)")
            ink.appendPoint(CGPoint(x: Double(i * 10 + 15), y: 215), timestampMs: Double(i * 100 + 20))
            _ = ink.endStroke()
        }
        XCTAssertEqual(ink.strokes.count, DesktopInkState.maxStrokes)
        XCTAssertEqual(ink.strokes.first?.id, "s7")
        XCTAssertEqual(ink.strokes.last?.id, "s30")
        XCTAssertEqual(ink.inkRevision, 30)

        // Clear empties immediately and bumps revision once
        ink.clear()
        XCTAssertTrue(ink.isEmpty)
        XCTAssertNil(ink.combinedBoundsGlobalPt)
        XCTAssertEqual(ink.inkRevision, 31)

        // Redundant clear when already empty does not bump revision
        ink.clear()
        XCTAssertEqual(ink.inkRevision, 31)
    }

    // MARK: - 4. DesktopDeicticFreeze & DesktopLocalReflexMatcher

    func testDeicticFreezeWireFormatAndSecureRedaction() {
        var freeze = DesktopDeicticFreeze()
        XCTAssertNil(freeze.latestSnapshot)

        let snap = DesktopDeicticSnapshot(
            capturedAtMs: 1700000000000,
            pointerGlobalPt: CGPoint(x: 412.5, y: 288.0),
            windowId: 77,
            appName: "Linear",
            bundleId: "com.linear",
            elementRole: "AXButton",
            elementTitle: "Create Issue",
            inkRevision: 4,
            strokeBoundsGlobalPt: CGRect(x: 400, y: 270, width: 80, height: 32)
        )
        freeze.freeze(snap)
        XCTAssertEqual(freeze.latestSnapshot, snap)

        let wire = snap.wireDictionary
        XCTAssertEqual(wire["inkRevision"] as? Int, 4)
        XCTAssertEqual(wire["pointerX"] as? Double, 412.5)
        XCTAssertEqual(wire["pointerY"] as? Double, 288.0)
        XCTAssertEqual(wire["elementSummary"] as? String, "AXButton \"Create Issue\" in Linear")

        // Secure password control title must ALWAYS be redacted
        let secureSnap = DesktopDeicticSnapshot(
            capturedAtMs: 1700000000100,
            pointerGlobalPt: CGPoint(x: 200, y: 200),
            appName: "Safari",
            elementRole: "AXSecureTextField",
            elementTitle: "hunter2-secret-password",
            inkRevision: 5
        )
        XCTAssertEqual(secureSnap.elementTitle, "[redacted]")
        XCTAssertFalse(secureSnap.elementSummary.contains("hunter2"))
    }

    func testLocalReflexMatcherDeterministicMatching() {
        // Emergency stop reflexes
        XCTAssertEqual(DesktopLocalReflexMatcher.match("stop"), .emergencyStop)
        XCTAssertEqual(DesktopLocalReflexMatcher.match("  STOP! "), .emergencyStop)
        XCTAssertEqual(DesktopLocalReflexMatcher.match("abort"), .emergencyStop)
        XCTAssertEqual(DesktopLocalReflexMatcher.match("cancel desktop."), .emergencyStop)
        XCTAssertEqual(DesktopLocalReflexMatcher.match("Ari stop"), .emergencyStop)

        // Scroll reflexes
        XCTAssertEqual(DesktopLocalReflexMatcher.match("scroll down"), .scroll(deltaY: -DesktopLocalReflexMatcher.defaultScrollDeltaY))
        XCTAssertEqual(DesktopLocalReflexMatcher.match("Scroll up!"), .scroll(deltaY: DesktopLocalReflexMatcher.defaultScrollDeltaY))

        // Open app reflexes
        XCTAssertEqual(DesktopLocalReflexMatcher.match("open Linear"), .openApp(name: "Linear"))
        XCTAssertEqual(DesktopLocalReflexMatcher.match("launch Visual Studio Code."), .openApp(name: "Visual Studio Code"))

        // Regular conversational prompts MUST return nil
        XCTAssertNil(DesktopLocalReflexMatcher.match(""))
        XCTAssertNil(DesktopLocalReflexMatcher.match("Can you explain how the auth token refresh works?"))
        XCTAssertNil(DesktopLocalReflexMatcher.match("open the pull request and check the diff"))
        XCTAssertNil(DesktopLocalReflexMatcher.match("open Linear and assign my bugs to Oskar"))
        XCTAssertNil(DesktopLocalReflexMatcher.match("please stop by the docs and summarize them"))
    }

    // MARK: - 5. DesktopClockTelemetry: Exact 6 Clock Fields & Zero PII/Raw-Text Leakage

    func testClockTelemetryJSONLHasExactSixClocksAndNeverLeaksRawText() throws {
        let secretPayload = "sk-live-secret-password-text\nINJECTED"
        let telemetry = DesktopClockTelemetry(
            observeStartMs: 1000.0,
            frameCapturedMs: 1018.5,
            axSnapshotMs: 1029.0,
            rpcSentMs: 1031.2,
            actionStartMs: 1033.0,
            actionEndMs: 1210.4,
            posture: "Desktop \(secretPayload)",
            actionType: "type \(secretPayload)",
            ok: true,
            physicalYielded: false
        )

        let line = try XCTUnwrap(telemetry.toJSONLine())
        XCTAssertFalse(line.contains("\n"))
        XCTAssertFalse(line.contains("\r"))
        XCTAssertFalse(line.contains("sk-live-secret-password-text"))
        XCTAssertFalse(line.contains("INJECTED"))

        let data = try XCTUnwrap(line.data(using: .utf8))
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])

        // Exact 6 clock fields
        XCTAssertEqual(obj["observeStartMs"] as? Double, 1000.0)
        XCTAssertEqual(obj["frameCapturedMs"] as? Double, 1018.5)
        XCTAssertEqual(obj["axSnapshotMs"] as? Double, 1029.0)
        XCTAssertEqual(obj["rpcSentMs"] as? Double, 1031.2)
        XCTAssertEqual(obj["actionStartMs"] as? Double, 1033.0)
        XCTAssertEqual(obj["actionEndMs"] as? Double, 1210.4)
        XCTAssertEqual(obj["posture"] as? String, "unknown")
        XCTAssertEqual(obj["actionType"] as? String, "unknown")
        XCTAssertEqual(obj["ok"] as? Bool, true)
        XCTAssertEqual(obj["physicalYielded"] as? Bool, false)
        XCTAssertEqual(obj.keys.count, 10)

        let clean = DesktopClockTelemetry(
            observeStartMs: 10,
            frameCapturedMs: 20,
            axSnapshotMs: 30,
            rpcSentMs: 32,
            actionStartMs: 35,
            actionEndMs: 120,
            posture: "Desktop",
            actionType: "click",
            ok: true,
            physicalYielded: true
        )
        let cleanLine = try XCTUnwrap(clean.toJSONLine())
        let cleanObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(cleanLine.utf8)) as? [String: Any])
        XCTAssertEqual(cleanObj["posture"] as? String, "desktop")
        XCTAssertEqual(cleanObj["actionType"] as? String, "click")
        XCTAssertEqual(cleanObj["physicalYielded"] as? Bool, true)
    }

    // MARK: - 6. AppPreferences.allowDesktopMode Default, Backwards-Compat Decode & Settings Row

    func testAppPreferencesAllowDesktopModeDefaultsTrueAndRoundTrips() throws {
        // Fresh default is true (hard denylist + Touch ID destructive gates + Physical Yield/Double-Esc always remain enforced)
        let fresh = AppPreferences()
        XCTAssertTrue(fresh.allowDesktopMode)

        // Legacy JSON missing `allowDesktopMode` decodes cleanly as true
        let legacyJSON = """
        {
          "lightMode": true,
          "autoCheckUpdates": true
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decodedLegacy.allowDesktopMode)
        XCTAssertTrue(decodedLegacy.lightMode)

        // Round-trip explicit `allowDesktopMode: false` opt-out
        var optedOut = AppPreferences()
        optedOut.allowDesktopMode = false
        let encoded = try JSONEncoder().encode(optedOut)
        let decodedOptedOut = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        XCTAssertFalse(decodedOptedOut.allowDesktopMode)

        // WorkspaceState preference sync round-trip
        let state = WorkspaceState(hostURL: URL(string: "http://localhost:4317")!, demoMode: false)
        XCTAssertTrue(state.allowDesktopMode)
        state.applyPreferences(decodedOptedOut, immediate: true)
        XCTAssertFalse(state.allowDesktopMode)
        XCTAssertFalse(state.currentPreferences.allowDesktopMode)

        // SettingsSurfaceView exposes "Allow Desktop Mode" under Safety & Host
        let hostRows = SettingsSurfaceView.filteredRows(category: .host, query: "")
        let desktopModeRow = try XCTUnwrap(hostRows.first(where: { $0.id == .hostAllowDesktopMode }))
        XCTAssertEqual(desktopModeRow.title, "Allow Desktop Mode")
        XCTAssertEqual(desktopModeRow.category, .host)
        let searchHits = SettingsSurfaceView.filteredRows(category: .general, query: "allow desktop mode")
        XCTAssertTrue(searchHits.contains(where: { $0.id == .hostAllowDesktopMode }))
    }
}
