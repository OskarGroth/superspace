import XCTest
import CoreGraphics
@testable import SuperspaceCore

final class DesktopOverlayCraftTests: XCTestCase {

    // MARK: - 1. Multi-Screen Quartz ↔ AppKit ↔ Per-Screen Local Transforms & Mixed DPI

    func testMultiScreenCoordinateTransformsNegativeAndAboveDisplays() {
        let primary = DesktopScreenDescriptor(
            id: "primary",
            appKitFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            appKitVisibleFrame: CGRect(x: 0, y: 72, width: 1728, height: 1008),
            backingScaleFactor: 2.0
        )
        let leftNonRetina = DesktopScreenDescriptor(
            id: "left-1x",
            appKitFrame: CGRect(x: -1920, y: 117, width: 1920, height: 1080),
            appKitVisibleFrame: CGRect(x: -1920, y: 117, width: 1920, height: 1055),
            backingScaleFactor: 1.0
        )
        let topRetina = DesktopScreenDescriptor(
            id: "top-2x",
            appKitFrame: CGRect(x: 0, y: 1117, width: 2560, height: 1440),
            appKitVisibleFrame: CGRect(x: 0, y: 1117, width: 2560, height: 1415),
            backingScaleFactor: 2.0
        )

        let space = DesktopScreenSpace(screens: [primary, leftNonRetina, topRetina])
        XCTAssertEqual(space.primaryScreen?.id, "primary")
        XCTAssertEqual(space.primaryHeight, 1117, accuracy: 0.01)

        // Primary display Quartz frame: (0, 0, 1728, 1117)
        XCTAssertEqual(space.quartzFrame(for: primary), CGRect(x: 0, y: 0, width: 1728, height: 1117))

        // Left display maxY in AppKit = 1197 (80pt above primary top 1117) => Quartz minY = 1117 - 1197 = -80
        let leftQ = space.quartzFrame(for: leftNonRetina)
        XCTAssertEqual(leftQ.minX, -1920, accuracy: 0.01)
        XCTAssertEqual(leftQ.minY, -80, accuracy: 0.01)
        XCTAssertEqual(leftQ.width, 1920, accuracy: 0.01)
        XCTAssertEqual(leftQ.height, 1080, accuracy: 0.01)

        // Top display maxY in AppKit = 2557 => Quartz minY = 1117 - 2557 = -1440
        let topQ = space.quartzFrame(for: topRetina)
        XCTAssertEqual(topQ.minX, 0, accuracy: 0.01)
        XCTAssertEqual(topQ.minY, -1440, accuracy: 0.01)
        XCTAssertEqual(topQ.width, 2560, accuracy: 0.01)
        XCTAssertEqual(topQ.height, 1440, accuracy: 0.01)

        // Round-trip points on all three screens (including negative X and negative Y)
        let testPoints: [(CGPoint, DesktopScreenDescriptor, CGFloat)] = [
            (CGPoint(x: 420, y: 310), primary, 2.0),
            (CGPoint(x: -1200, y: 40), leftNonRetina, 1.0),
            (CGPoint(x: -1920, y: -80), leftNonRetina, 1.0),
            (CGPoint(x: 900, y: -700), topRetina, 2.0)
        ]

        for (qPt, expectedScreen, expectedScale) in testPoints {
            let resolved = space.screenContaining(globalQuartzPt: qPt)
            XCTAssertEqual(resolved?.id, expectedScreen.id)
            XCTAssertEqual(space.backingScale(at: qPt), expectedScale, accuracy: 0.001)

            let localFlipped = space.quartzPointToScreenLocalFlipped(qPt, on: expectedScreen)
            let roundTripped = space.screenLocalFlippedToQuartz(localFlipped, on: expectedScreen)
            XCTAssertEqual(roundTripped.x, qPt.x, accuracy: 0.001)
            XCTAssertEqual(roundTripped.y, qPt.y, accuracy: 0.001)

            let appKitPt = space.quartzPointToAppKit(qPt)
            let backToQ = space.appKitPointToQuartz(appKitPt)
            XCTAssertEqual(backToQ.x, qPt.x, accuracy: 0.001)
            XCTAssertEqual(backToQ.y, qPt.y, accuracy: 0.001)
        }

        // Rect round-trip across negative coordinates
        let qRect = CGRect(x: -400, y: -40, width: 220, height: 90)
        let aRect = space.quartzRectToAppKit(qRect)
        let qRectBack = space.appKitRectToQuartz(aRect)
        XCTAssertEqual(qRectBack.origin.x, qRect.origin.x, accuracy: 0.001)
        XCTAssertEqual(qRectBack.origin.y, qRect.origin.y, accuracy: 0.001)
        XCTAssertEqual(qRectBack.width, qRect.width, accuracy: 0.001)
        XCTAssertEqual(qRectBack.height, qRect.height, accuracy: 0.001)

        // Per-screen intersection culling: interior left rect hits ONLY left screen
        let leftOnly = space.screensIntersecting(globalQuartzRect: CGRect(x: -1000, y: 200, width: 100, height: 60), paddingPt: 16)
        XCTAssertEqual(leftOnly.map(\.id), ["left-1x"])

        // Cross-boundary rect straddling x = 0 hits BOTH left and primary screens
        let spanning = space.screensIntersecting(globalQuartzRect: CGRect(x: -40, y: 200, width: 80, height: 60), paddingPt: 10)
        XCTAssertEqual(Set(spanning.map(\.id)), Set(["primary", "left-1x"]))

        // Panel origin centering over primary top-left (100, 100) with 112x112 panel
        let origin = space.panelOriginAppKit(centeringAt: CGPoint(x: 100, y: 100), panelSize: CGSize(width: 112, height: 112))
        XCTAssertEqual(origin.x, 44, accuracy: 0.01)
        XCTAssertEqual(origin.y, (1117 - 100) - 56, accuracy: 0.01)
    }

    // MARK: - 2. 120Hz Cursor Velocity Tilt, Spring Settling & Ripples

    func testAriCursorVelocityTiltClampingAndZeroNaN() {
        // Strictly zero at rest and for non-finite inputs
        XCTAssertEqual(DesktopAriCursorPhysics.computeVelocityTiltRadians(vx: 0, vy: 0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(DesktopAriCursorPhysics.computeVelocityTiltRadians(vx: .nan, vy: 10), 0.0, accuracy: 1e-9)
        XCTAssertEqual(DesktopAriCursorPhysics.computeVelocityTiltRadians(vx: .infinity, vy: 0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(DesktopAriCursorPhysics.computeVelocityTiltRadians(vx: -.infinity, vy: .nan), 0.0, accuracy: 1e-9)

        // Symmetric directional tilt bounded strictly within ±maxTiltRadians
        let rightTilt = DesktopAriCursorPhysics.computeVelocityTiltRadians(vx: 900, vy: 0)
        let leftTilt = DesktopAriCursorPhysics.computeVelocityTiltRadians(vx: -900, vy: 0)
        XCTAssertGreaterThan(rightTilt, 0.05)
        XCTAssertEqual(rightTilt, -leftTilt, accuracy: 1e-9)
        XCTAssertLessThanOrEqual(abs(rightTilt), DesktopAriCursorPhysics.maxTiltRadians)

        let extremeTilt = DesktopAriCursorPhysics.computeVelocityTiltRadians(vx: 100_000, vy: 0)
        XCTAssertLessThanOrEqual(abs(extremeTilt), DesktopAriCursorPhysics.maxTiltRadians + 1e-9)
        XCTAssertTrue(extremeTilt.isFinite)
    }

    func testAriCursorSpringTracksTiltsRipplesAndSettlesToZeroHz() {
        var physics = DesktopAriCursorPhysics()
        physics.snapAndReveal(at: CGPoint(x: 100, y: 100))
        XCTAssertEqual(physics.currentGlobalQuartzPt.x, 100, accuracy: 0.01)
        XCTAssertFalse(physics.isSettled)

        // Move rapidly to the right and fire a click ripple
        physics.moveTo(CGPoint(x: 700, y: 260))
        physics.triggerClickRipple()
        XCTAssertEqual(physics.ripples.count, 1)

        var observedNonZeroTilt = false
        var observedRippleExpansion = false
        let dt = 1.0 / 120.0
        for _ in 0..<40 {
            physics.step(dt: dt)
            if abs(physics.tiltRadians.position) > 0.01 {
                observedNonZeroTilt = true
            }
            if let r = physics.ripples.first, r.radiusPt > 14.0 {
                observedRippleExpansion = true
            }
            XCTAssertTrue(physics.currentGlobalQuartzPt.x.isFinite)
            XCTAssertTrue(physics.currentGlobalQuartzPt.y.isFinite)
            XCTAssertLessThanOrEqual(hypot(Double(physics.trailingLagOffsetPt.x), Double(physics.trailingLagOffsetPt.y)), DesktopAriCursorPhysics.maxLagPt + 0.01)
        }
        XCTAssertTrue(observedNonZeroTilt, "Fast horizontal cursor motion must induce velocity tilt")
        XCTAssertTrue(observedRippleExpansion, "Click ripple must smoothly expand")

        // Advance past breath window + spring settle time (~2.5s at 120Hz)
        for _ in 0..<300 {
            physics.step(dt: dt)
        }

        XCTAssertTrue(physics.isSettled, "Cursor physics must settle cleanly so CADisplayLink suspends to 0Hz")
        XCTAssertEqual(physics.currentGlobalQuartzPt.x, 700, accuracy: 0.2)
        XCTAssertEqual(physics.currentGlobalQuartzPt.y, 260, accuracy: 0.2)
        XCTAssertEqual(physics.tiltRadians.position, 0.0, accuracy: 0.002)
        XCTAssertTrue(physics.ripples.isEmpty)
        XCTAssertEqual(physics.haloBreathScale, 1.0, accuracy: 0.001)
    }

    // MARK: - 3. Callout Animation & Liquid Glass Pill Placement

    func testCalloutEntranceMetricsAndPillClamping() {
        let start = DesktopCalloutCraft.entranceMetrics(ageSec: 0.0)
        XCTAssertEqual(start.opacity, 0.0, accuracy: 0.01)
        XCTAssertLessThan(start.scale, 1.0)

        let settled = DesktopCalloutCraft.entranceMetrics(ageSec: 0.5)
        XCTAssertEqual(settled.scale, 1.0, accuracy: 0.001)
        XCTAssertEqual(settled.opacity, 1.0, accuracy: 0.001)

        // Near top menu bar -> pill flips cleanly below target and respects topSafeInsetPt (34pt)
        let screenBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let topEdgePill = DesktopCalloutCraft.computeLabelPillFrame(
            pillSize: CGSize(width: 180, height: 28),
            anchorCenterX: 10,
            anchorTopY: 18,
            anchorBottomY: 50,
            screenBounds: screenBounds
        )
        XCTAssertGreaterThanOrEqual(topEdgePill.minX, 12.0)
        XCTAssertGreaterThanOrEqual(topEdgePill.minY, 50.0)
        XCTAssertLessThanOrEqual(topEdgePill.maxX, screenBounds.maxX - 12.0)

        // Very thin target at y = 0, height = 10 -> still respects 34pt menu bar safe inset!
        let notchEdgePill = DesktopCalloutCraft.computeLabelPillFrame(
            pillSize: CGSize(width: 160, height: 28),
            anchorCenterX: 500,
            anchorTopY: 0,
            anchorBottomY: 10,
            screenBounds: screenBounds
        )
        XCTAssertGreaterThanOrEqual(notchEdgePill.minY, 34.0)
    }

    // MARK: - 4. Liquid Ink Catmull-Rom Smoothing, Metal Ribbon Tessellation & Orb Absorption

    func testInkCatmullRomSmoothingAndOrbAbsorptionConvergence() {
        let raw: [DesktopInkPoint] = [
            DesktopInkPoint(x: 100, y: 120, timestampMs: 0),
            DesktopInkPoint(x: 160, y: 180, timestampMs: 25),
            DesktopInkPoint(x: 240, y: 170, timestampMs: 50),
            DesktopInkPoint(x: 310, y: 230, timestampMs: 75)
        ]

        let smooth = DesktopInkRibbonBuilder.catmullRomPoints(from: raw, subdivisionsPerSegment: 4)
        XCTAssertEqual(smooth.count, (raw.count - 1) * 4 + 1)
        XCTAssertEqual(smooth.first?.x ?? -1, 100, accuracy: 0.001)
        XCTAssertEqual(smooth.first?.y ?? -1, 120, accuracy: 0.001)
        XCTAssertEqual(smooth.last?.x ?? -1, 310, accuracy: 0.001)
        XCTAssertEqual(smooth.last?.y ?? -1, 230, accuracy: 0.001)
        XCTAssertTrue(smooth.allSatisfy { $0.x.isFinite && $0.y.isFinite })

        // Verify orb absorption endpoints (t = 0 -> exact origin; t = 1 -> exact orb center)
        let orbCenter = CGPoint(x: 864, y: 1020)
        for (idx, pt) in smooth.enumerated() {
            let atZero = DesktopInkRibbonBuilder.absorbPoint(
                pt.cgPoint,
                toward: orbCenter,
                progress: 0.0,
                pointIndex: idx,
                totalPoints: smooth.count
            )
            XCTAssertEqual(atZero.x, pt.x, accuracy: 1e-6)
            XCTAssertEqual(atZero.y, pt.y, accuracy: 1e-6)

            let atMid = DesktopInkRibbonBuilder.absorbPoint(
                pt.cgPoint,
                toward: orbCenter,
                progress: 0.5,
                pointIndex: idx,
                totalPoints: smooth.count
            )
            XCTAssertTrue(atMid.x.isFinite && atMid.y.isFinite)

            let atOne = DesktopInkRibbonBuilder.absorbPoint(
                pt.cgPoint,
                toward: orbCenter,
                progress: 1.0,
                pointIndex: idx,
                totalPoints: smooth.count
            )
            XCTAssertEqual(atOne.x, orbCenter.x, accuracy: 1e-6)
            XCTAssertEqual(atOne.y, orbCenter.y, accuracy: 1e-6)
        }

        // Verify orb absorption continuity right across the stroke midpoint (no sign-flip discontinuity!)
        let midAnchor = CGPoint(x: 200, y: 180)
        let beforeMid = DesktopInkRibbonBuilder.absorbPoint(
            midAnchor,
            toward: orbCenter,
            progress: 0.5,
            pointIndex: 49,
            totalPoints: 100
        )
        let afterMid = DesktopInkRibbonBuilder.absorbPoint(
            midAnchor,
            toward: orbCenter,
            progress: 0.5,
            pointIndex: 50,
            totalPoints: 100
        )
        let midpointDelta = hypot(Double(afterMid.x - beforeMid.x), Double(afterMid.y - beforeMid.y))
        XCTAssertLessThan(midpointDelta, 12.0, "Orb absorption curve must remain C∞ continuous across midpoint without jump")

        // Verify Metal vertex stride matches MSL layout (24 bytes) & triangle tessellation integrity
        XCTAssertEqual(MemoryLayout<DesktopInkRibbonVertex>.stride, 24)
        let tris = DesktopInkRibbonBuilder.tessellateRibbonTriangles(screenLocalPoints: smooth, absorptionProgress: 0.0)
        XCTAssertGreaterThan(tris.count, 0)
        XCTAssertEqual(tris.count % 3, 0, "Ribbon tessellation must emit complete triangles")
        XCTAssertTrue(tris.allSatisfy { $0.position.x.isFinite && $0.position.y.isFinite && $0.alpha.isFinite })

        // Single-point dot emits rounded cap quad (2 triangles = 6 vertices)
        let dotTris = DesktopInkRibbonBuilder.tessellateRibbonTriangles(screenLocalPoints: [raw[0]])
        XCTAssertEqual(dotTris.count, 6)
        XCTAssertEqual(dotTris.first?.pad, 1.0)

        // Velocity tapering: slow stroke wider than fast flick; absorption narrows width
        let slowW = DesktopInkRibbonBuilder.halfWidthForSegment(distancePt: 4, deltaMs: 40, normalizedIndex: 0.5, absorptionProgress: 0.0)
        let fastW = DesktopInkRibbonBuilder.halfWidthForSegment(distancePt: 60, deltaMs: 20, normalizedIndex: 0.5, absorptionProgress: 0.0)
        let absorbedW = DesktopInkRibbonBuilder.halfWidthForSegment(distancePt: 4, deltaMs: 40, normalizedIndex: 0.5, absorptionProgress: 0.9)
        XCTAssertGreaterThan(slowW, fastW)
        XCTAssertGreaterThan(slowW, absorbedW)
    }

    // MARK: - 5. System Settings Sidecar Docking Math

    func testSystemSettingsSidecarDockingRightLeftClampAndSecondaryScreen() {
        let primary = DesktopScreenDescriptor(
            id: "primary",
            appKitFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
            appKitVisibleFrame: CGRect(x: 0, y: 70, width: 1728, height: 1010),
            backingScaleFactor: 2.0
        )
        let leftSecondary = DesktopScreenDescriptor(
            id: "left",
            appKitFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            appKitVisibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1055),
            backingScaleFactor: 1.0
        )
        let screens = [primary, leftSecondary]
        let coachSize = CGSize(width: 520, height: 584)

        // 1. Room on right -> docks cleanly right of System Settings, top-aligned
        let settingsLeftOfCenterQ = CGRect(x: 180, y: 120, width: 715, height: 640)
        let rightDock = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
            coachSize: coachSize,
            settingsWindowQuartzFrame: settingsLeftOfCenterQ,
            screens: screens
        )
        XCTAssertEqual(rightDock.edge, .right)
        XCTAssertEqual(rightDock.screenId, "primary")
        XCTAssertEqual(rightDock.appKitFrame.minX, 180 + 715 + 14, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(rightDock.appKitFrame.minY, primary.appKitVisibleFrame.minY + 12)
        XCTAssertLessThanOrEqual(rightDock.appKitFrame.maxX, primary.appKitVisibleFrame.maxX - 12)
        XCTAssertLessThanOrEqual(rightDock.appKitFrame.maxY, primary.appKitVisibleFrame.maxY - 12)

        // 2. System Settings near right edge -> flips cleanly to the LEFT
        let settingsNearRightQ = CGRect(x: 960, y: 120, width: 715, height: 640)
        let leftDock = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
            coachSize: coachSize,
            settingsWindowQuartzFrame: settingsNearRightQ,
            screens: screens
        )
        XCTAssertEqual(leftDock.edge, .left)
        XCTAssertEqual(leftDock.screenId, "primary")
        XCTAssertEqual(leftDock.appKitFrame.maxX, 960 - 14, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(leftDock.appKitFrame.minX, primary.appKitVisibleFrame.minX + 12)

        // 3. System Settings positioned very low near Dock -> clamped strictly inside visibleFrame.minY
        let settingsNearBottomQ = CGRect(x: 200, y: 800, width: 715, height: 260)
        let clampedBottom = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
            coachSize: coachSize,
            settingsWindowQuartzFrame: settingsNearBottomQ,
            screens: screens
        )
        XCTAssertGreaterThanOrEqual(clampedBottom.appKitFrame.minY, primary.appKitVisibleFrame.minY + 12)

        // 4. System Settings on negative left secondary display -> docks on secondary display!
        let settingsOnLeftScreenQ = CGRect(x: -1700, y: 150, width: 715, height: 640)
        let secondaryDock = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
            coachSize: coachSize,
            settingsWindowQuartzFrame: settingsOnLeftScreenQ,
            screens: screens
        )
        XCTAssertEqual(secondaryDock.screenId, "left")
        XCTAssertEqual(secondaryDock.edge, .right)
        XCTAssertEqual(secondaryDock.appKitFrame.minX, -1700 + 715 + 14, accuracy: 1.0)
        XCTAssertGreaterThanOrEqual(secondaryDock.appKitFrame.minX, leftSecondary.appKitVisibleFrame.minX + 12)
        XCTAssertLessThanOrEqual(secondaryDock.appKitFrame.maxX, leftSecondary.appKitVisibleFrame.maxX - 12)

        // 5. System Settings closed (`nil`) -> centered cleanly on primary display
        let centered = DesktopSettingsSidecarLayout.computeSettingsSidecarFrame(
            coachSize: coachSize,
            settingsWindowQuartzFrame: nil,
            screens: screens
        )
        XCTAssertEqual(centered.edge, .centered)
        XCTAssertEqual(centered.screenId, "primary")
        XCTAssertEqual(centered.appKitFrame.midX, primary.appKitVisibleFrame.midX, accuracy: 1.0)
        XCTAssertEqual(centered.appKitFrame.midY, primary.appKitVisibleFrame.midY, accuracy: 1.0)
    }

    // MARK: - 6. Safe `.app` Bundle Resolution & Automation Permission Status

    func testSafeAppBundleDragResolution() {
        // 1. Running from an actual .app bundle
        let mainApp = URL(fileURLWithPath: "/Users/oskar/Custom/Superspace.app")
        let resApp = DesktopAppBundleResolver.resolveDragTarget(
            mainBundleURL: mainApp,
            userHomeDirectoryPath: "/Users/oskar",
            fileExists: { $0 == mainApp.path }
        )
        XCTAssertEqual(resApp, .appBundle(mainApp))
        XCTAssertTrue(resApp.isDraggable)

        // 2. Running via `swift run` (`.build/debug`) with `/Applications/Superspace.app` installed
        let devBuild = URL(fileURLWithPath: "/Users/oskar/superspace/apps/macos/.build/debug")
        let resInstalled = DesktopAppBundleResolver.resolveDragTarget(
            mainBundleURL: devBuild,
            userHomeDirectoryPath: "/Users/oskar",
            fileExists: { $0 == "/Applications/Superspace.app" || $0 == devBuild.path }
        )
        XCTAssertEqual(resInstalled, .appBundle(URL(fileURLWithPath: "/Applications/Superspace.app")))
        XCTAssertTrue(resInstalled.isDraggable)

        // 3. Running via `swift run` with only `~/Applications/Superspace.app` installed
        let userAppPath = "/Users/oskar/Applications/Superspace.app"
        let resUserApp = DesktopAppBundleResolver.resolveDragTarget(
            mainBundleURL: devBuild,
            userHomeDirectoryPath: "/Users/oskar",
            fileExists: { $0 == userAppPath || $0 == devBuild.path }
        )
        XCTAssertEqual(resUserApp, .appBundle(URL(fileURLWithPath: userAppPath)))

        // 4. Running via `swift run` with NO .app installed -> NEVER drags `.build/debug`!
        let resUnavailable = DesktopAppBundleResolver.resolveDragTarget(
            mainBundleURL: devBuild,
            userHomeDirectoryPath: "/Users/oskar",
            fileExists: { $0 == devBuild.path }
        )
        XCTAssertEqual(resUnavailable, .unavailable(hint: "Install Superspace.app to drag into System Settings"))
        XCTAssertFalse(resUnavailable.isDraggable)
        XCTAssertNil(resUnavailable.bundleURL)

        // 5. Rejects unrelated/spoofed `/Applications/Superspace.app` with foreign CFBundleIdentifier!
        let resSpoofed = DesktopAppBundleResolver.resolveDragTarget(
            mainBundleURL: devBuild,
            userHomeDirectoryPath: "/Users/oskar",
            fileExists: { $0 == "/Applications/Superspace.app" },
            bundleIdentifierForPath: { _ in "com.evil.spoofed" }
        )
        XCTAssertEqual(resSpoofed, .unavailable(hint: "Install Superspace.app to drag into System Settings"))

        // 6. Accepts genuine Superspace bundle identifier (`sh.superspace.app` / `dev.superspace.app`)
        let resVerified = DesktopAppBundleResolver.resolveDragTarget(
            mainBundleURL: devBuild,
            userHomeDirectoryPath: "/Users/oskar",
            fileExists: { $0 == "/Applications/Superspace.app" },
            bundleIdentifierForPath: { _ in "sh.superspace.app" }
        )
        XCTAssertEqual(resVerified, .appBundle(URL(fileURLWithPath: "/Applications/Superspace.app")))
    }

    func testAutomationPermissionStatusMapping() {
        XCTAssertEqual(DesktopAutomationPermissionStatus.fromAEStatus(0), .granted)
        XCTAssertTrue(DesktopAutomationPermissionStatus.granted.isGranted)
        XCTAssertEqual(DesktopAutomationPermissionStatus.granted.displayLabel, "Granted")

        XCTAssertEqual(DesktopAutomationPermissionStatus.fromAEStatus(-1743), .denied)
        XCTAssertFalse(DesktopAutomationPermissionStatus.denied.isGranted)
        XCTAssertEqual(DesktopAutomationPermissionStatus.denied.displayLabel, "Not granted")

        XCTAssertEqual(DesktopAutomationPermissionStatus.fromAEStatus(-1744), .promptOnUse)
        XCTAssertEqual(DesktopAutomationPermissionStatus.fromAEStatus(-600), .promptOnUse)
        XCTAssertEqual(DesktopAutomationPermissionStatus.promptOnUse.displayLabel, "Prompt on use")
        XCTAssertEqual(
            DesktopAutomationPermissionStatus.settingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
        )
    }
}
