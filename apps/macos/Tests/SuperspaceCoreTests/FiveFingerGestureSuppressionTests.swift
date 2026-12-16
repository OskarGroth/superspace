import XCTest
@testable import SuperspaceCore

final class FiveFingerGestureSuppressionTests: XCTestCase {
    private func fiveFingerRing(radius r: Float, dy: Float = 0) -> [FiveFingerTouchPoint] {
        let angles: [Float] = [0.0, 1.2566, 2.5132, 3.7699, 5.0265]
        return angles.map { a in
            FiveFingerTouchPoint(x: 0.5 + cos(a) * r, y: 0.5 + dy + sin(a) * r)
        }
    }

    func testNormalThreeAndFourFingerContactsNeverActivateSuppression() {
        var suppression = FiveFingerSystemGestureSuppressionState()
        var recognizer = FiveFingerGestureRecognizer()

        XCTAssertFalse(suppression.shouldSuppress(at: 1.0))

        // Simulate normal 3-finger and 4-finger vertical Mission Control / App Exposé swipes
        let steps: [(Int, Double, Float)] = [
            (3, 1.00, 0.00),
            (3, 1.02, 0.05),
            (4, 1.04, 0.10),
            (4, 1.06, 0.16),
            (4, 1.08, 0.22),
            (3, 1.10, 0.25),
            (2, 1.12, 0.26),
            (0, 1.14, 0.26)
        ]

        for (count, t, dy) in steps {
            let points = Array(fiveFingerRing(radius: 0.20, dy: dy).prefix(count))
            let event = recognizer.processFrame(activePoints: points, timestamp: t, currentSummonPosition: 1.0)
            XCTAssertEqual(event, .none)
            suppression.update(
                activeContactCount: points.count,
                isActivelyScrubbing: recognizer.isActivelyScrubbing,
                now: t
            )
            XCTAssertFalse(suppression.fiveFingerContactsActive, "Normal \(count)-finger contact must not set 5-finger flag")
            XCTAssertFalse(suppression.isScrubbingActive, "Normal \(count)-finger contact must not set scrub flag")
            XCTAssertFalse(suppression.shouldSuppress(at: t), "Normal \(count)-finger Mission Control swipe must not be suppressed")
        }

        XCTAssertEqual(suppression.suppressSystemGesturesUntil, 0)
    }

    func testFiveFingerDownActiveScrubStaggeredLiftGraceAndClear() {
        var suppression = FiveFingerSystemGestureSuppressionState()
        var recognizer = FiveFingerGestureRecognizer()

        // 1. 4 fingers land slightly before 5th finger -> not suppressed yet
        let fourInit = Array(fiveFingerRing(radius: 0.16).prefix(4))
        _ = recognizer.processFrame(activePoints: fourInit, timestamp: 10.00, currentSummonPosition: 1.0)
        suppression.update(activeContactCount: fourInit.count, isActivelyScrubbing: recognizer.isActivelyScrubbing, now: 10.00)
        XCTAssertFalse(suppression.shouldSuppress(at: 10.00))

        // 2. 5th finger lands -> suppression activates immediately even before scrubbing begins
        let fiveDown = fiveFingerRing(radius: 0.16)
        _ = recognizer.processFrame(activePoints: fiveDown, timestamp: 10.01, currentSummonPosition: 1.0)
        suppression.update(activeContactCount: fiveDown.count, isActivelyScrubbing: recognizer.isActivelyScrubbing, now: 10.01)
        XCTAssertTrue(suppression.fiveFingerContactsActive)
        XCTAssertFalse(suppression.isScrubbingActive)
        XCTAssertTrue(suppression.shouldSuppress(at: 10.01))

        // Prime -> tracking
        _ = recognizer.processFrame(activePoints: fiveDown, timestamp: 10.02, currentSummonPosition: 1.0)
        suppression.update(activeContactCount: fiveDown.count, isActivelyScrubbing: recognizer.isActivelyScrubbing, now: 10.02)
        XCTAssertTrue(suppression.shouldSuppress(at: 10.02))

        // 3. Active 5-finger spread with vertical drift -> actively scrubbing & suppressed
        let spreadWithDrift = fiveFingerRing(radius: 0.24, dy: 0.12)
        let scrubEvent = recognizer.processFrame(activePoints: spreadWithDrift, timestamp: 10.06, currentSummonPosition: 1.0)
        if case .changed = scrubEvent {
            // Expected active scrub
        } else {
            XCTFail("Expected .changed scrub event, got \(scrubEvent)")
        }
        suppression.update(activeContactCount: spreadWithDrift.count, isActivelyScrubbing: recognizer.isActivelyScrubbing, now: 10.06)
        XCTAssertTrue(suppression.fiveFingerContactsActive)
        XCTAssertTrue(suppression.isScrubbingActive)
        XCTAssertTrue(suppression.shouldSuppress(at: 10.06))

        // 4. Momentary 4-finger drop while still actively scrubbing -> remains suppressed via isActivelyScrubbing
        let fourMidScrub = Array(fiveFingerRing(radius: 0.25, dy: 0.15).prefix(4))
        let midEvent = recognizer.processFrame(activePoints: fourMidScrub, timestamp: 10.10, currentSummonPosition: 1.0)
        XCTAssertEqual(midEvent, .none)
        XCTAssertTrue(recognizer.isActivelyScrubbing)
        suppression.update(activeContactCount: fourMidScrub.count, isActivelyScrubbing: recognizer.isActivelyScrubbing, now: 10.10)
        XCTAssertFalse(suppression.fiveFingerContactsActive)
        XCTAssertTrue(suppression.isScrubbingActive)
        XCTAssertTrue(suppression.shouldSuppress(at: 10.10))

        // 5. Gesture ends on release at t = 10.14 -> enters 300ms post-lift grace window [10.14, 10.44)
        let endEvent = recognizer.processFrame(activePoints: [], timestamp: 10.14, currentSummonPosition: 1.0)
        if case .ended(let summon, _) = endEvent {
            XCTAssertFalse(summon)
        } else {
            XCTFail("Expected .ended(summon: false), got \(endEvent)")
        }
        XCTAssertFalse(recognizer.isActivelyScrubbing)
        suppression.update(activeContactCount: 0, isActivelyScrubbing: recognizer.isActivelyScrubbing, now: 10.14)
        XCTAssertFalse(suppression.fiveFingerContactsActive)
        XCTAssertFalse(suppression.isScrubbingActive)
        XCTAssertEqual(suppression.suppressSystemGesturesUntil, 10.44, accuracy: 0.0001)

        // During the 300ms grace window, staggered trailing 4-finger contacts stay suppressed
        // without indefinitely extending the grace deadline.
        let expectedGraceEnd = 10.14 + FiveFingerSystemGestureSuppressionState.postLiftGraceSeconds
        suppression.update(activeContactCount: 4, isActivelyScrubbing: false, now: 10.25)
        XCTAssertTrue(suppression.shouldSuppress(at: 10.25))
        XCTAssertEqual(suppression.suppressSystemGesturesUntil, expectedGraceEnd, accuracy: 0.0001)
        XCTAssertTrue(suppression.shouldSuppress(at: expectedGraceEnd - 0.001))

        // 6. At and after 300ms grace expiration, suppression clears and normal 4-finger swipes pass through
        XCTAssertFalse(suppression.shouldSuppress(at: expectedGraceEnd))
        suppression.update(activeContactCount: 4, isActivelyScrubbing: false, now: 10.50)
        XCTAssertFalse(suppression.shouldSuppress(at: 10.50))
    }

    func testBriefFiveFingerTouchWithoutScrubStillAppliesGraceWindowAndResetClearsImmediately() {
        var suppression = FiveFingerSystemGestureSuppressionState()

        // 5+ fingers touch briefly without crossing scrub deadzone
        suppression.update(activeContactCount: 5, isActivelyScrubbing: false, now: 20.00)
        XCTAssertTrue(suppression.shouldSuppress(at: 20.00))

        // Drop straight to 2 fingers -> 300ms grace window armed from drop timestamp (20.05 -> 20.35)
        suppression.update(activeContactCount: 2, isActivelyScrubbing: false, now: 20.05)
        XCTAssertFalse(suppression.fiveFingerContactsActive)
        XCTAssertTrue(suppression.shouldSuppress(at: 20.20))
        XCTAssertTrue(suppression.shouldSuppress(at: 20.349))
        XCTAssertFalse(suppression.shouldSuppress(at: 20.35))

        // Re-arm with 6 contacts (e.g., 5 fingers + thumb/edge) and verify reset() clears immediately
        suppression.update(activeContactCount: 6, isActivelyScrubbing: false, now: 21.00)
        XCTAssertTrue(suppression.shouldSuppress(at: 21.00))
        suppression.reset()
        XCTAssertFalse(suppression.fiveFingerContactsActive)
        XCTAssertFalse(suppression.isScrubbingActive)
        XCTAssertEqual(suppression.suppressSystemGesturesUntil, 0)
        XCTAssertFalse(suppression.shouldSuppress(at: 21.00))
    }
}
