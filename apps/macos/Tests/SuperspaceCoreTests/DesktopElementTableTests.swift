import XCTest
import CoreGraphics
@testable import SuperspaceCore

final class DesktopElementTableTests: XCTestCase {

    // MARK: - 1. DesktopElementOrdering: Reading-Order Grouping, 150-Cap & Compact Diff

    func testReadingOrderGroupingAndRowBandSorting() {
        let snapshots: [DesktopElementSnapshot] = [
            // Static text (group 2) at top-left
            DesktopElementSnapshot(role: "AXStaticText", name: "Header", frame: [10, 10, 120, 20], enabled: true, focused: false, pid: 42),
            // Disabled button (group 1) near top
            DesktopElementSnapshot(role: "AXButton", name: "Disabled Save", frame: [10, 12, 80, 24], enabled: false, focused: false, pid: 42),
            // Enabled buttons (group 0) in same 8pt row band (y=20 and y=23 -> both Int(y/8) == 2), right before left
            DesktopElementSnapshot(role: "AXButton", name: "Right Button", frame: [200, 20, 80, 24], enabled: true, focused: false, pid: 42),
            DesktopElementSnapshot(role: "AXButton", name: "Left Button", frame: [40, 23, 80, 24], enabled: true, focused: true, pid: 42),
            // Enabled button in lower row band (y=80 -> Int(y/8) == 10)
            DesktopElementSnapshot(role: "AXTextField", name: "Search", frame: [20, 80, 200, 28], enabled: true, focused: false, pid: 42),
            // Image (group 2) below header
            DesktopElementSnapshot(role: "AXImage", name: "App Icon", frame: [10, 40, 32, 32], enabled: true, focused: false, pid: 42)
        ]

        let result = DesktopElementOrdering.orderWithIndices(snapshots)
        XCTAssertEqual(result.elements.count, 6)
        XCTAssertEqual(result.elements.map(\.n), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(result.elements.map(\.name), [
            "Left Button",
            "Right Button",
            "Search",
            "Disabled Save",
            "Header",
            "App Icon"
        ])
        // Source index mapping must point back to the exact original snapshot index.
        XCTAssertEqual(result.sourceIndices, [3, 2, 4, 1, 0, 5])
        XCTAssertEqual(result.elements[0].focused, true)
        XCTAssertEqual(result.elements[3].enabled, false)
    }

    func testElementOrderingEnforcesDefault150CapAndRedactsSecureRoles() {
        var snapshots: [DesktopElementSnapshot] = []
        for i in 0..<210 {
            snapshots.append(DesktopElementSnapshot(
                role: "AXButton",
                name: "Button \(i)",
                frame: [Double((i % 10) * 60), Double((i / 10) * 32), 50, 24],
                enabled: true,
                focused: false,
                pid: 99
            ))
        }
        // Inject a secure text field to verify defense-in-depth redaction if ever passed in.
        snapshots.append(DesktopElementSnapshot(
            role: "AXSecureTextField",
            name: "s3cr3t-password",
            frame: [0, 0, 120, 24],
            enabled: true,
            focused: false,
            pid: 99
        ))

        let ordered = DesktopElementOrdering.order(snapshots)
        XCTAssertEqual(ordered.count, DesktopElementOrdering.defaultLimit)
        XCTAssertEqual(ordered.first?.n, 1)
        XCTAssertEqual(ordered.last?.n, 150)

        let smallOrdered = DesktopElementOrdering.order([snapshots.last!])
        XCTAssertEqual(smallOrdered.first?.name, "[redacted]")
    }

    func testCompactBoundedElementDiff() {
        let prev: [DesktopElementInfo] = [
            DesktopElementInfo(n: 1, role: "AXButton", name: "Run", x: 10, y: 10, w: 60, h: 24, enabled: true, focused: false),
            DesktopElementInfo(n: 2, role: "AXButton", name: "Cancel", x: 80, y: 10, w: 60, h: 24, enabled: true, focused: false),
            DesktopElementInfo(n: 3, role: "AXStaticText", name: "Idle", x: 10, y: 50, w: 100, h: 18, enabled: true, focused: false)
        ]
        let curr: [DesktopElementInfo] = [
            DesktopElementInfo(n: 1, role: "AXButton", name: "Run", x: 10, y: 10, w: 60, h: 24, enabled: false, focused: false),
            DesktopElementInfo(n: 2, role: "AXStaticText", name: "Running…", x: 10, y: 50, w: 100, h: 18, enabled: true, focused: false)
        ]

        let diff = DesktopElementOrdering.diff(previous: prev, current: curr)
        XCTAssertFalse(diff.isEmpty)
        XCTAssertEqual(diff.totalPrevious, 3)
        XCTAssertEqual(diff.totalCurrent, 2)
        XCTAssertEqual(diff.changed.count, 1)
        XCTAssertEqual(diff.changed.first?.currentName, "Run")
        XCTAssertEqual(diff.changed.first?.previousEnabled, true)
        XCTAssertEqual(diff.changed.first?.currentEnabled, false)
        XCTAssertEqual(diff.added.map(\.name), ["Running…"])
        XCTAssertEqual(diff.removed.map(\.name), ["Cancel", "Idle"])
        XCTAssertFalse(diff.truncated)

        // Verify strict bounding when maxChanges is small.
        let bounded = DesktopElementOrdering.diff(previous: prev, current: curr, maxChanges: 2)
        XCTAssertTrue(bounded.truncated)
        XCTAssertEqual(bounded.added.count + bounded.removed.count + bounded.changed.count, 2)
    }

    // MARK: - 2. DesktopElementCheck: Stale-Target Rejection & Value-Edit Immunity

    func testElementCheckStaleReasonsAndTolerance() {
        let base = DesktopElementSnapshot(
            role: "AXTextField",
            name: "Query",
            frame: [100.0, 200.0, 240.0, 30.0],
            enabled: true,
            focused: false,
            pid: 512
        )

        // Element disappeared -> element_gone
        XCTAssertEqual(DesktopElementCheck.changed(then: base, now: nil), "element_gone")

        // PID changed -> pid_changed
        let diffPid = DesktopElementSnapshot(role: "AXTextField", name: "Query", frame: [100, 200, 240, 30], enabled: true, focused: false, pid: 513)
        XCTAssertEqual(DesktopElementCheck.changed(then: base, now: diffPid), "pid_changed")

        // Role changed -> role_changed
        let diffRole = DesktopElementSnapshot(role: "AXButton", name: "Query", frame: [100, 200, 240, 30], enabled: true, focused: false, pid: 512)
        XCTAssertEqual(DesktopElementCheck.changed(then: base, now: diffRole), "role_changed")

        // Label changed -> label_changed
        let diffName = DesktopElementSnapshot(role: "AXTextField", name: "Email", frame: [100, 200, 240, 30], enabled: true, focused: false, pid: 512)
        XCTAssertEqual(DesktopElementCheck.changed(then: base, now: diffName), "label_changed")

        // Frame drifted > 1.0pt -> frame_changed
        let driftedX = DesktopElementSnapshot(role: "AXTextField", name: "Query", frame: [101.2, 200, 240, 30], enabled: true, focused: false, pid: 512)
        XCTAssertEqual(DesktopElementCheck.changed(then: base, now: driftedX), "frame_changed")
        let driftedW = DesktopElementSnapshot(role: "AXTextField", name: "Query", frame: [100, 200, 241.5, 30], enabled: true, focused: false, pid: 512)
        XCTAssertEqual(DesktopElementCheck.changed(then: base, now: driftedW), "frame_changed")

        // Sub-pixel / <= 1.0pt drift -> passes (nil)
        let withinTol = DesktopElementSnapshot(role: "AXTextField", name: "Query", frame: [100.8, 199.2, 240.5, 30.0], enabled: true, focused: true, pid: 512)
        XCTAssertNil(DesktopElementCheck.changed(then: base, now: withinTol, tolerancePt: 1.0))

        // Typing into a text field changes focus/value, NOT `name` -> NOT stale!
        let afterTyping = DesktopElementSnapshot(role: "AXTextField", name: "Query", frame: [100.0, 200.0, 240.0, 30.0], enabled: true, focused: true, pid: 512)
        XCTAssertNil(DesktopElementCheck.changed(then: base, now: afterTyping))
    }

    // MARK: - 3. DesktopSelfImmunity: Exact `.osPlane`-Safe Hit Testing

    func testSelfImmunityBlocksOwnUIAndAllowsOSPlaneBackground() {
        let ownPid: Int32 = 1000
        let targetAppPid: Int32 = 2000
        let orbRect = CGRect(x: 1320, y: 800, width: 64, height: 64)
        let approvalCardRect = CGRect(x: 520, y: 340, width: 360, height: 180)
        let standardWindowRect = CGRect(x: 120, y: 80, width: 900, height: 640)

        // 1. Always blocks own PID regardless of coordinates.
        XCTAssertTrue(DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: CGPoint(x: 20, y: 20),
            ownPid: ownPid,
            targetPid: ownPid,
            ambientInteractiveRectsPt: [],
            approvalCardRectsPt: [],
            visibleStandardWindowFramePt: nil
        ))

        // 2. Blocks clicks inside ApprovalCardView rect even in .osPlane mode.
        XCTAssertTrue(DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: CGPoint(x: 640, y: 420),
            ownPid: ownPid,
            targetPid: targetAppPid,
            ambientInteractiveRectsPt: [orbRect],
            approvalCardRectsPt: [approvalCardRect],
            visibleStandardWindowFramePt: nil
        ))

        // 3. Blocks clicks inside ambientInteractiveRects (floating orb / capsule).
        XCTAssertTrue(DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: CGPoint(x: 1350, y: 830),
            ownPid: ownPid,
            targetPid: targetAppPid,
            ambientInteractiveRectsPt: [orbRect],
            approvalCardRectsPt: [approvalCardRect],
            visibleStandardWindowFramePt: nil
        ))

        // 4. In .osPlane mode (visibleStandardWindowFramePt == nil), clicks elsewhere on screen.frame ARE ALLOWED!
        XCTAssertFalse(DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: CGPoint(x: 250, y: 250),
            ownPid: ownPid,
            targetPid: targetAppPid,
            ambientInteractiveRectsPt: [orbRect],
            approvalCardRectsPt: [approvalCardRect],
            visibleStandardWindowFramePt: nil
        ))

        // 5. In standard .window mode (visibleStandardWindowFramePt != nil), clicks inside the window frame ARE BLOCKED.
        XCTAssertTrue(DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: CGPoint(x: 250, y: 250),
            ownPid: ownPid,
            targetPid: targetAppPid,
            ambientInteractiveRectsPt: [],
            approvalCardRectsPt: [],
            visibleStandardWindowFramePt: standardWindowRect
        ))

        // 6. Outside standard .window frame -> allowed.
        XCTAssertFalse(DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: CGPoint(x: 1100, y: 250),
            ownPid: ownPid,
            targetPid: targetAppPid,
            ambientInteractiveRectsPt: [],
            approvalCardRectsPt: [],
            visibleStandardWindowFramePt: standardWindowRect
        ))
    }

    // MARK: - 4. DesktopDoubleEscDetector

    func testDoubleEscDetectorWithinWindowTriggersAndOutsideWindowResets() {
        var detector = DesktopDoubleEscDetector()

        // First Esc never triggers on its own.
        XCTAssertFalse(detector.recordEscape(at: 10.0))
        // Second Esc at +450ms (inclusive boundary) triggers emergency stop!
        XCTAssertTrue(detector.recordEscape(at: 10.45))
        // Immediately following 3rd Esc starts a fresh window (must NOT double-fire).
        XCTAssertFalse(detector.recordEscape(at: 10.50))

        // Gap > 450ms does not trigger, and re-arms the latest timestamp.
        XCTAssertFalse(detector.recordEscape(at: 11.10))
        // Follow-up within 200ms of 11.10 DOES trigger.
        XCTAssertTrue(detector.recordEscape(at: 11.30))
    }

    // MARK: - 5. DesktopTargetDenylist

    func testTargetDenylistBlocksAllProtectedAppsAndAllowsRegularApps() {
        let deniedBundles: [String] = [
            "sh.superspace.app",
            "sh.superspace.helper",
            "com.anthropic.claudefordesktop",
            "com.1password.1password",
            "com.1password.safari",
            "com.1password.custom-helper",
            "com.apple.Passwords",
            "com.apple.keychainaccess",
            "com.bitwarden.desktop",
            "com.apple.systempreferences",
            "com.apple.appkit.xpc.openAndSavePanelService"
        ]
        for bundle in deniedBundles {
            XCTAssertTrue(
                DesktopTargetDenylist.isDenied(bundleId: bundle, appName: "SomeApp"),
                "Expected bundle \(bundle) to be denied"
            )
            XCTAssertNotNil(DesktopTargetDenylist.denialReason(bundleId: bundle, appName: nil))
        }

        let deniedNames: [String] = [
            "Superspace",
            "Claude",
            "Claude Desktop",
            "1Password",
            "1Password 8.app",
            "Passwords",
            "Keychain Access",
            "Bitwarden",
            "System Settings",
            "System Preferences",
            "Powerbox",
            "Open and Save Panel Service",
            "SecurityAgent"
        ]
        for name in deniedNames {
            XCTAssertTrue(
                DesktopTargetDenylist.isDenied(bundleId: nil, appName: name),
                "Expected app name \(name) to be denied"
            )
        }

        // Ordinary developer & macOS apps remain targetable when granted by human.
        XCTAssertFalse(DesktopTargetDenylist.isDenied(bundleId: "com.example.MySwiftApp", appName: "MySwiftApp"))
        XCTAssertFalse(DesktopTargetDenylist.isDenied(bundleId: "com.apple.calculator", appName: "Calculator"))
        XCTAssertNil(DesktopTargetDenylist.denialReason(bundleId: "dev.user.TodoApp", appName: "TodoApp"))

        // Secure role detection
        XCTAssertTrue(DesktopTargetDenylist.isSecureRole("AXSecureTextField"))
        XCTAssertTrue(DesktopTargetDenylist.isSecureRole("AXTextField", subrole: "AXSecureTextField"))
        XCTAssertFalse(DesktopTargetDenylist.isSecureRole("AXTextField", subrole: "AXSearchField"))
    }

    // MARK: - 6. DesktopBridgePaths, Host Binding, Cache Key, Scroll Geometry & Checked Int Parsing

    func testBridgeSocketPathResolutionAndTrailingSlashSHA1Parity() {
        let shortDir = "/tmp/ss-short"
        XCTAssertEqual(DesktopBridgePaths.socketPath(stateDir: shortDir), "/tmp/ss-short/desktop-exec.sock")
        XCTAssertEqual(DesktopBridgePaths.tokenPath(stateDir: shortDir), "/tmp/ss-short/desktop-exec.token")

        // Parity with `server/desktopBridge.ts` (`createHash('sha1').update(stateDir)` verbatim):
        let longDirNoSlash = "/Users/example/Library/Application Support/Superspace Dev/very-long-workspace-folder-name/port-4317"
        let resolvedNoSlash = DesktopBridgePaths.socketPath(stateDir: longDirNoSlash, tmpdirOverride: "/tmp")
        XCTAssertTrue(resolvedNoSlash.utf8.count <= DesktopBridgePaths.maxSocketPathBytes)
        XCTAssertEqual(resolvedNoSlash, "/tmp/ss-d-923b3d97d7a0/exec.sock")

        let longDirTrailingSlash = longDirNoSlash + "/"
        let resolvedTrailingSlash = DesktopBridgePaths.socketPath(stateDir: longDirTrailingSlash, tmpdirOverride: "/tmp")
        XCTAssertTrue(resolvedTrailingSlash.utf8.count <= DesktopBridgePaths.maxSocketPathBytes)
        XCTAssertEqual(resolvedTrailingSlash, "/tmp/ss-d-3e3dda03fd6f/exec.sock")

        let validToken = String(repeating: "a1b2c3d4", count: 8)
        XCTAssertTrue(DesktopBridgePaths.isValidHexToken(validToken))
        XCTAssertFalse(DesktopBridgePaths.isValidHexToken(validToken.uppercased()))
        XCTAssertFalse(DesktopBridgePaths.isValidHexToken("too-short"))
    }

    func testStrictHostToSocketBindingPreventsDevFallbackAndRemoteBridging() {
        let appSupport = "/Users/example/Library/Application Support"

        // 1. Dev port (PORT != 4317) MUST NEVER fall back to production `Superspace`.
        let devURL = URL(string: "http://localhost:4399")!
        let devCandidates = DesktopBridgeHostBinding.candidateStateDirs(
            hostURL: devURL,
            explicitStateDir: nil,
            appSupportDir: appSupport
        )
        XCTAssertEqual(devCandidates, ["\(appSupport)/Superspace Dev/port-4399"])
        XCTAssertFalse(devCandidates.contains("\(appSupport)/Superspace"))

        // 2. Production port 4317 resolves production first, then dev-4317.
        let prodURL = URL(string: "http://127.0.0.1:4317")!
        let prodCandidates = DesktopBridgeHostBinding.candidateStateDirs(
            hostURL: prodURL,
            explicitStateDir: nil,
            appSupportDir: appSupport
        )
        XCTAssertEqual(prodCandidates, [
            "\(appSupport)/Superspace",
            "\(appSupport)/Superspace Dev/port-4317"
        ])

        // 3. Non-loopback / remote Tailscale host MUST be rejected EVEN WHEN explicitStateDir is set!
        let remoteURL = URL(string: "https://mac-studio.tailnet-abc.ts.net:4317")!
        XCTAssertFalse(DesktopBridgeHostBinding.isLoopbackHost(remoteURL))
        XCTAssertEqual(
            DesktopBridgeHostBinding.candidateStateDirs(
                hostURL: remoteURL,
                explicitStateDir: "/tmp/custom-state",
                appSupportDir: appSupport
            ),
            []
        )

        // 4. Loopback host with explicitStateDir uses strictly that stateDir.
        let explicitCandidates = DesktopBridgeHostBinding.candidateStateDirs(
            hostURL: URL(string: "http://[::1]:4399")!,
            explicitStateDir: "/tmp/custom-state",
            appSupportDir: appSupport
        )
        XCTAssertEqual(explicitCandidates, ["/tmp/custom-state"])
    }

    func testElementCacheKeyBindsStrictlyToGrantAndFrame() {
        XCTAssertNil(DesktopElementCacheKey(grantId: nil, frameId: "frame-1"))
        XCTAssertNil(DesktopElementCacheKey(grantId: "   ", frameId: "frame-1"))
        XCTAssertNil(DesktopElementCacheKey(grantId: "grant-a", frameId: nil))
        XCTAssertNil(DesktopElementCacheKey(grantId: "grant-a", frameId: ""))

        let keyA = DesktopElementCacheKey(grantId: "grant-a", frameId: "frame-1")
        let keyB = DesktopElementCacheKey(grantId: "grant-b", frameId: "frame-1")
        XCTAssertNotNil(keyA)
        XCTAssertNotNil(keyB)
        XCTAssertNotEqual(keyA, keyB)
    }

    func testScrollGeometryConvertsWindowLocalToGlobalQuartzPoints() {
        let winFrame = CGRect(x: 300, y: 120, width: 800, height: 600)

        // Omitted coords -> window center in global screen points.
        XCTAssertEqual(
            DesktopScrollGeometry.windowLocalToGlobal(localX: nil, localY: nil, windowFrame: winFrame),
            CGPoint(x: 700, y: 420)
        )

        // Window-local (50, 80) -> global Quartz (350, 200).
        XCTAssertEqual(
            DesktopScrollGeometry.windowLocalToGlobal(localX: 50, localY: 80, windowFrame: winFrame),
            CGPoint(x: 350, y: 200)
        )

        // Out-of-bounds or partial coordinates -> rejected (nil).
        XCTAssertNil(DesktopScrollGeometry.windowLocalToGlobal(localX: -1, localY: 20, windowFrame: winFrame))
        XCTAssertNil(DesktopScrollGeometry.windowLocalToGlobal(localX: 801, localY: 20, windowFrame: winFrame))
        XCTAssertNil(DesktopScrollGeometry.windowLocalToGlobal(localX: 50, localY: nil, windowFrame: winFrame))
    }

    func testCheckedIntegerParsingRejectsOverflowBooleansAndFloats() {
        XCTAssertEqual(DesktopIntegerParsing.parsePID(42), 42)
        XCTAssertEqual(DesktopIntegerParsing.parseWindowID(12345), 12345)
        XCTAssertEqual(DesktopIntegerParsing.parseElementRef(1), 1)

        // Reject zero/negative, overflow, booleans, fractional floats without trapping!
        XCTAssertNil(DesktopIntegerParsing.parsePID(0))
        XCTAssertNil(DesktopIntegerParsing.parsePID(-5))
        XCTAssertNil(DesktopIntegerParsing.parsePID(Int64(Int32.max) + 1))
        XCTAssertNil(DesktopIntegerParsing.parsePID(true))
        XCTAssertNil(DesktopIntegerParsing.parsePID(12.5))

        XCTAssertNil(DesktopIntegerParsing.parseWindowID(0))
        XCTAssertNil(DesktopIntegerParsing.parseWindowID(-1))
        XCTAssertNil(DesktopIntegerParsing.parseWindowID(Int64(UInt32.max) + 1))
        XCTAssertNil(DesktopIntegerParsing.parseWindowID(false))

        XCTAssertNil(DesktopIntegerParsing.parseElementRef(0))
        XCTAssertNil(DesktopIntegerParsing.parseElementRef(-3))
        XCTAssertNil(DesktopIntegerParsing.parseElementRef(true))
    }

    func testFrameFenceCodableRoundTrip() throws {
        let fence = DesktopFrameFence(
            frameId: "frame-abc123",
            displayTimeMs: 1_735_000_000_000,
            deviceId: "mac-abcdef0123456789",
            pid: 777,
            windowId: 1234,
            axRevision: 9,
            scaleFactor: 2.0
        )
        let data = try JSONEncoder().encode(fence)
        let decoded = try JSONDecoder().decode(DesktopFrameFence.self, from: data)
        XCTAssertEqual(decoded, fence)
    }
}
