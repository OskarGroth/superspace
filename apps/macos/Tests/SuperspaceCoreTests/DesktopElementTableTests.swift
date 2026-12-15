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

        // 2. Only explicit `:4317` resolves production; missing port on `http://localhost` is port 80 (NEVER 4317!).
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

        let noPortHTTP = URL(string: "http://localhost")!
        XCTAssertEqual(DesktopBridgeHostBinding.effectivePort(noPortHTTP), 80)
        let noPortCandidates = DesktopBridgeHostBinding.candidateStateDirs(
            hostURL: noPortHTTP,
            explicitStateDir: nil,
            appSupportDir: appSupport
        )
        XCTAssertEqual(noPortCandidates, ["\(appSupport)/Superspace Dev/port-80"])
        XCTAssertFalse(noPortCandidates.contains("\(appSupport)/Superspace"))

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

    func testCheckedIntegerParsingRejectsOverflowBooleansAndFloats() throws {
        XCTAssertEqual(DesktopIntegerParsing.parsePID(42), 42)
        XCTAssertEqual(DesktopIntegerParsing.parseWindowID(12345), 12345)
        XCTAssertEqual(DesktopIntegerParsing.parseElementRef(1), 1)
        XCTAssertEqual(DesktopIntegerParsing.parseFiniteDouble(0), 0.0)
        XCTAssertEqual(DesktopIntegerParsing.parseFiniteDouble(1), 1.0)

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
        XCTAssertNil(DesktopIntegerParsing.parseFiniteDouble(true))
        XCTAssertNil(DesktopIntegerParsing.parseFiniteDouble(false))

        // Critical regression test: real `JSONSerialization` bridges JSON `0` and `1` as `NSNumber`
        // where `raw is Bool` would falsely return `true`! Verify JSON `0`, `1`, `2`, `true`, `false`, `1.5`, overflow.
        let jsonText = """
        {
          "zero": 0,
          "one": 1,
          "two": 2,
          "boolTrue": true,
          "boolFalse": false,
          "frac": 1.5,
          "overflow": 9999999999999
        }
        """
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(jsonText.utf8)) as? [String: Any]
        )

        XCTAssertFalse(DesktopIntegerParsing.isJSONBoolean(parsed["zero"]!))
        XCTAssertFalse(DesktopIntegerParsing.isJSONBoolean(parsed["one"]!))
        XCTAssertFalse(DesktopIntegerParsing.isJSONBoolean(parsed["two"]!))
        XCTAssertTrue(DesktopIntegerParsing.isJSONBoolean(parsed["boolTrue"]!))
        XCTAssertTrue(DesktopIntegerParsing.isJSONBoolean(parsed["boolFalse"]!))
        XCTAssertEqual(DesktopIntegerParsing.parseJSONBoolean(parsed["boolTrue"]), true)
        XCTAssertEqual(DesktopIntegerParsing.parseJSONBoolean(parsed["boolFalse"]), false)
        XCTAssertNil(DesktopIntegerParsing.parseJSONBoolean(parsed["zero"]))
        XCTAssertNil(DesktopIntegerParsing.parseJSONBoolean(parsed["one"]))

        // Element #1 and PID 1 MUST succeed from deserialized JSON!
        XCTAssertEqual(DesktopIntegerParsing.parseElementRef(parsed["one"]), 1)
        XCTAssertEqual(DesktopIntegerParsing.parseElementRef(parsed["two"]), 2)
        XCTAssertEqual(DesktopIntegerParsing.parsePID(parsed["one"]), 1)
        XCTAssertEqual(DesktopIntegerParsing.parseWindowID(parsed["one"]), 1)
        XCTAssertNil(DesktopIntegerParsing.parseElementRef(parsed["zero"]))
        XCTAssertNil(DesktopIntegerParsing.parseElementRef(parsed["boolTrue"]))
        XCTAssertNil(DesktopIntegerParsing.parseElementRef(parsed["boolFalse"]))
        XCTAssertNil(DesktopIntegerParsing.parseElementRef(parsed["frac"]))
        XCTAssertNil(DesktopIntegerParsing.parsePID(parsed["overflow"]))
        XCTAssertNil(DesktopIntegerParsing.parseWindowID(parsed["overflow"]))

        // Scroll coordinates (0, 0) and (1, 1) and 1.5 MUST succeed from deserialized JSON while booleans fail!
        XCTAssertEqual(DesktopIntegerParsing.parseFiniteDouble(parsed["zero"]), 0.0)
        XCTAssertEqual(DesktopIntegerParsing.parseFiniteDouble(parsed["one"]), 1.0)
        XCTAssertEqual(DesktopIntegerParsing.parseFiniteDouble(parsed["two"]), 2.0)
        XCTAssertEqual(DesktopIntegerParsing.parseFiniteDouble(parsed["frac"]), 1.5)
        XCTAssertNil(DesktopIntegerParsing.parseFiniteDouble(parsed["boolTrue"]))
        XCTAssertNil(DesktopIntegerParsing.parseFiniteDouble(parsed["boolFalse"]))
    }

    func testEmergencyStopStateMachineAllTransitionsPermanentRevocationAndStopGenBinding() {
        var machine = DesktopEmergencyStopMachine()
        let hostA = "http://localhost:4317"
        let hostAURL = URL(string: hostA)!
        let hostBURL = URL(string: "http://localhost:4399")!
        XCTAssertEqual(machine.state, .active)

        // 1. Active state allows grants and tracks seenGrantIds.
        XCTAssertNil(machine.checkAndTrackGrant("grant-1"))
        XCTAssertFalse(machine.isGrantBlocked("grant-1"))

        // 2. triggerEmergencyStop -> .pendingHostConfirm: blocks BOTH seen AND unseen grants!
        let tok1 = machine.triggerEmergencyStop(forHostOrigin: hostA)
        XCTAssertEqual(tok1.stopGen, 1)
        XCTAssertEqual(machine.state, .pendingHostConfirm(stoppedGrantIds: ["grant-1"]))
        XCTAssertNotNil(machine.checkAndTrackGrant("grant-1"))
        XCTAssertNotNil(machine.checkAndTrackGrant("grant-brand-new"))
        XCTAssertTrue(machine.isGrantBlocked("grant-brand-new"))

        // 3. POST /api/desktop/stop fails -> .hostStopFailed: STILL blocks BOTH seen AND unseen grants!
        XCTAssertTrue(machine.recordHostStopResult(ok: false, stopGen: tok1.stopGen, hostOrigin: tok1.hostOrigin))
        XCTAssertEqual(machine.state, .hostStopFailed(stoppedGrantIds: ["grant-1"]))
        XCTAssertNotNil(machine.checkAndTrackGrant("grant-1"))
        XCTAssertNotNil(machine.checkAndTrackGrant("grant-brand-new"))

        // Same-host reconnect MUST NOT clear .hostStopFailed!
        XCTAssertFalse(machine.resetIfHostSwitched(from: hostAURL, to: URL(string: "http://LOCALHOST:4317")!))
        XCTAssertEqual(machine.state, .hostStopFailed(stoppedGrantIds: ["grant-1"]))

        // 4. Retry of POST /api/desktop/stop succeeds (2xx) -> .confirmedStopped (clears failed-stop latch!).
        XCTAssertTrue(machine.recordHostStopResult(ok: true, stopGen: tok1.stopGen, hostOrigin: tok1.hostOrigin))
        XCTAssertEqual(machine.state, .confirmedStopped(stoppedGrantIds: ["grant-1"]))

        // Previously seen grant remains rejected; brand-new unseen grant-2 transitions -> .active!
        XCTAssertNotNil(machine.checkAndTrackGrant("grant-1"))
        XCTAssertNil(machine.checkAndTrackGrant("grant-2"))
        XCTAssertEqual(machine.state, .active)

        // PERMANENT REVOCATION INVARIANT: Even after returning to `.active` on grant-2,
        // `grant-1` MUST STILL be rejected forever by both checkAndTrackGrant and isGrantBlocked!
        XCTAssertTrue(machine.isGrantBlocked("grant-1"))
        XCTAssertNotNil(machine.checkAndTrackGrant("grant-1"))
        XCTAssertFalse(machine.isGrantBlocked("grant-2"))

        // 5. Reversed HTTP stop completion order: stop #1 finishing AFTER stop #2 started MUST be ignored!
        let stop2First = machine.triggerEmergencyStop(forHostOrigin: hostA)
        let stop2Second = machine.triggerEmergencyStop(forHostOrigin: hostA)
        XCTAssertEqual(stop2Second.stopGen, stop2First.stopGen + 1)

        // Stale completion from stop2First (even ok: true!) is IGNORED — stays in .pendingHostConfirm!
        XCTAssertFalse(machine.recordHostStopResult(ok: true, stopGen: stop2First.stopGen, hostOrigin: stop2First.hostOrigin))
        XCTAssertEqual(machine.state, .pendingHostConfirm(stoppedGrantIds: ["grant-1", "grant-2"]))

        // Wrong hostOrigin completion for current stopGen is ALSO ignored!
        XCTAssertFalse(machine.recordHostStopResult(ok: true, stopGen: stop2Second.stopGen, hostOrigin: "http://localhost:4399"))
        XCTAssertEqual(machine.state, .pendingHostConfirm(stoppedGrantIds: ["grant-1", "grant-2"]))

        // Matching latest stop2Second completion applies cleanly!
        XCTAssertTrue(machine.recordHostStopResult(ok: true, stopGen: stop2Second.stopGen, hostOrigin: stop2Second.hostOrigin))
        XCTAssertEqual(machine.state, .confirmedStopped(stoppedGrantIds: ["grant-1", "grant-2"]))

        // 6. Delayed HTTP stop failure from previous host after switching hosts MUST be ignored!
        let stopBeforeSwitch = machine.triggerEmergencyStop(forHostOrigin: hostA)
        XCTAssertTrue(machine.resetIfHostSwitched(from: hostAURL, to: hostBURL))
        XCTAssertEqual(machine.state, .active)

        // Delayed failure from hostA arrives after switching to hostB -> ignored! HostB remains .active!
        XCTAssertFalse(machine.recordHostStopResult(ok: false, stopGen: stopBeforeSwitch.stopGen, hostOrigin: stopBeforeSwitch.hostOrigin))
        XCTAssertEqual(machine.state, .active)
        XCTAssertNil(machine.checkAndTrackGrant("grant-3"))
    }

    func testTriggerDesktopEmergencyStopAbortsBeforeHTTPDispatchWhenHostSwitched() throws {
        let hostA = URL(string: "http://localhost:4317")!
        let hostB = URL(string: "http://localhost:4399")!

        // Pure origin matcher checks:
        XCTAssertTrue(SuperspaceClient.desktopStopTargetMatchesExpectedHost(
            currentBaseURL: hostA,
            expectedHostOrigin: "http://LOCALHOST:4317"
        ))
        XCTAssertTrue(SuperspaceClient.desktopStopTargetMatchesExpectedHost(
            currentBaseURL: URL(string: "http://localhost")!,
            expectedHostOrigin: "http://localhost:80"
        ))
        XCTAssertFalse(SuperspaceClient.desktopStopTargetMatchesExpectedHost(
            currentBaseURL: hostB,
            expectedHostOrigin: "http://localhost:4317"
        ))
        XCTAssertFalse(SuperspaceClient.desktopStopTargetMatchesExpectedHost(
            currentBaseURL: hostB,
            expectedHostOrigin: "not-a-valid-origin"
        ))

        // End-to-end client check: client is already pointed at hostB, stop was bound to hostA ->
        // must immediately abort with `false` without dispatching HTTP to hostB!
        let state = WorkspaceState(hostURL: hostB, demoMode: true)
        let client = try SuperspaceClient(baseURL: hostB, stateDir: nil, state: state, offlineOnly: true)
        let exp = expectation(description: "mismatched host stop aborts cleanly")
        client.triggerDesktopEmergencyStop(
            reason: "double_esc",
            expectedHostOrigin: DesktopBridgeHostBinding.normalizedOrigin(hostA)
        ) { ok in
            XCTAssertFalse(ok)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 2.0)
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

    // MARK: - 7. Phase 2: Guide Posture DesktopCalloutState

    func testCalloutStateAddCapWindowLocalConversionExpiryAndDismissAll() {
        var state = DesktopCalloutState()
        let windowFrame = CGRect(x: 200, y: 100, width: 900, height: 600)

        // 1. Valid window-local -> global Quartz screen rect conversion
        let first = state.addWindowLocalCallout(
            id: "c-1",
            kind: .ring,
            x: 40,
            y: 60,
            w: 120,
            h: 36,
            windowFrame: windowFrame,
            label: "Click Save\nNow",
            nowSec: 10.0,
            ttlSec: 4.0
        )
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.globalRectPt, CGRect(x: 240, y: 160, width: 120, height: 36))
        XCTAssertEqual(first?.label, "Click Save Now")
        XCTAssertEqual(state.items.count, 1)

        // 1b. Clamps width/height against remaining window space so callouts NEVER bleed outside windowFrame!
        let nearEdge = DesktopCalloutState.windowLocalRectToGlobal(
            x: 880,
            y: 580,
            w: 200,
            h: 120,
            windowFrame: windowFrame
        )
        XCTAssertEqual(nearEdge, CGRect(x: 1080, y: 680, width: 20, height: 20))
        XCTAssertLessThanOrEqual(nearEdge?.maxX ?? .infinity, windowFrame.maxX)
        XCTAssertLessThanOrEqual(nearEdge?.maxY ?? .infinity, windowFrame.maxY)

        let defaultSizeNearEdge = DesktopCalloutState.windowLocalRectToGlobal(
            x: 890,
            y: 590,
            w: nil,
            h: nil,
            windowFrame: windowFrame
        )
        XCTAssertEqual(defaultSizeNearEdge, CGRect(x: 1090, y: 690, width: 10, height: 10))
        XCTAssertLessThanOrEqual(defaultSizeNearEdge?.maxX ?? .infinity, windowFrame.maxX)
        XCTAssertLessThanOrEqual(defaultSizeNearEdge?.maxY ?? .infinity, windowFrame.maxY)

        // 2. Out-of-window-bounds & invalid dimensions rejected cleanly
        XCTAssertNil(state.addWindowLocalCallout(
            id: "bad-x", kind: .arrow, x: -5, y: 20, w: 40, h: 40, windowFrame: windowFrame, nowSec: 10.0
        ))
        XCTAssertNil(state.addWindowLocalCallout(
            id: "bad-oob", kind: .arrow, x: 950, y: 20, w: 40, h: 40, windowFrame: windowFrame, nowSec: 10.0
        ))
        XCTAssertNil(state.addWindowLocalCallout(
            id: "bad-w", kind: .ring, x: 20, y: 20, w: 0, h: 40, windowFrame: windowFrame, nowSec: 10.0
        ))
        XCTAssertNil(state.addWindowLocalCallout(
            id: "bad-nan", kind: .label, x: .nan, y: 20, w: 40, h: 40, windowFrame: windowFrame, nowSec: 10.0
        ))

        // 3. Upserting an existing ID updates in-place without duplicating
        let updated = state.addWindowLocalCallout(
            id: "c-1",
            kind: .ghostCursor,
            x: 50,
            y: 70,
            w: nil,
            h: nil,
            windowFrame: windowFrame,
            label: "Updated",
            nowSec: 11.0,
            ttlSec: 5.0
        )
        XCTAssertEqual(updated?.kind, .ghostCursor)
        XCTAssertEqual(state.items.count, 1)
        XCTAssertEqual(state.items.first?.globalRectPt, CGRect(x: 250, y: 170, width: 44, height: 44))

        // 4. Bounded max 12 active callouts (FIFO eviction of oldest)
        for idx in 2...16 {
            let added = state.addWindowLocalCallout(
                id: "c-\(idx)",
                kind: .ring,
                x: Double(idx * 10),
                y: 20,
                w: 30,
                h: 30,
                windowFrame: windowFrame,
                label: "Step \(idx)",
                nowSec: 11.0 + Double(idx) * 0.1,
                ttlSec: 6.0
            )
            XCTAssertNotNil(added)
        }
        XCTAssertEqual(state.items.count, DesktopCalloutState.maxActiveCallouts)
        XCTAssertEqual(state.items.first?.id, "c-5")
        XCTAssertEqual(state.items.last?.id, "c-16")

        // 5. Expiry pruning removes expired items and keeps fresh ones
        XCTAssertFalse(state.pruneExpired(at: 12.0))
        XCTAssertEqual(state.items.count, 12)
        // c-5 was created at 11.5 with ttl 6.0 -> expires at 17.5
        XCTAssertTrue(state.pruneExpired(at: 17.55))
        XCTAssertFalse(state.items.contains(where: { $0.id == "c-5" }))
        XCTAssertTrue(state.items.contains(where: { $0.id == "c-16" }))

        // 6. 1-click / Esc dismissAll clears immediately
        state.dismissAll()
        XCTAssertTrue(state.isEmpty)
        XCTAssertEqual(state.items.count, 0)
    }

    // MARK: - 8. Phase 2: DesktopPeriodSubstitutionGuard

    func testPeriodSubstitutionGuardSpacesNullRejectionAnd500CharCap() {
        // 1. Single spaces remain intact
        let normal = DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping("Hello world!")
        XCTAssertEqual(normal.joined(), "Hello world!")
        XCTAssertFalse(normal.isEmpty)

        // 2. Consecutive spaces ("  ", "   ") never appear inside any single chunk, yet join losslessly!
        let twoSpaces = DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping("alpha  beta")
        XCTAssertEqual(twoSpaces.joined(), "alpha  beta")
        XCTAssertTrue(twoSpaces.count >= 2)
        for chunk in twoSpaces {
            XCTAssertFalse(chunk.contains("  "), "Chunk must never contain consecutive spaces: \(chunk)")
            XCTAssertLessThanOrEqual(chunk.utf16.count, DesktopPeriodSubstitutionGuard.maxChunkUTF16Units)
        }

        let threeSpaces = DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping("   ")
        XCTAssertEqual(threeSpaces, [" ", " ", " "])
        XCTAssertEqual(threeSpaces.joined(), "   ")

        // 3. Rejects empty string and NUL bytes cleanly
        XCTAssertEqual(DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping(""), [])
        XCTAssertEqual(DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping("hello\0world"), [])
        XCTAssertThrowsError(try DesktopPeriodSubstitutionGuard.validatedChunksForUnicodeTyping("a\0b")) { err in
            XCTAssertEqual(err as? DesktopTypingValidationError, .containsNullByte)
        }

        // 4. Enforces exact 500-character limit (500 passes, 501 rejected)
        let exact500 = String(repeating: "x", count: 500)
        let chunks500 = DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping(exact500)
        XCTAssertEqual(chunks500.joined(), exact500)
        XCTAssertFalse(chunks500.isEmpty)
        for chunk in chunks500 {
            XCTAssertLessThanOrEqual(chunk.utf16.count, DesktopPeriodSubstitutionGuard.maxChunkUTF16Units)
        }

        let over501 = String(repeating: "x", count: 501)
        XCTAssertEqual(DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping(over501), [])
        XCTAssertThrowsError(try DesktopPeriodSubstitutionGuard.validatedChunksForUnicodeTyping(over501)) { err in
            XCTAssertEqual(err as? DesktopTypingValidationError, .exceedsMaxLength(501, limit: 500))
        }

        // 5. Emoji / multi-UTF16 grapheme clusters stay lossless and bounded
        let emojiText = "Ship 🚀🚀  now!"
        let emojiChunks = DesktopPeriodSubstitutionGuard.chunkTextForUnicodeTyping(emojiText)
        XCTAssertEqual(emojiChunks.joined(), emojiText)
        for chunk in emojiChunks {
            XCTAssertFalse(chunk.contains("  "))
            XCTAssertLessThanOrEqual(chunk.utf16.count, DesktopPeriodSubstitutionGuard.maxChunkUTF16Units)
        }
    }

    // MARK: - 9. Phase 2: DesktopScriptingAllowlist

    func testScriptingAllowlistExactOpAndBundleMatchingAndRejection() {
        // Exact 4 allowlisted Tier-0 ops succeed ONLY with their exact bundle ID
        XCTAssertEqual(
            DesktopScriptingAllowlist.validate(op: "finder_selection", grantedBundleId: "com.apple.finder"),
            .allowed(.finderSelection)
        )
        XCTAssertEqual(
            DesktopScriptingAllowlist.validate(op: "safari_current_tab", grantedBundleId: "com.apple.Safari"),
            .allowed(.safariCurrentTab)
        )
        XCTAssertEqual(
            DesktopScriptingAllowlist.validate(op: "notes_list", grantedBundleId: "com.apple.Notes"),
            .allowed(.notesList)
        )
        XCTAssertEqual(
            DesktopScriptingAllowlist.validate(op: "calendar_today", grantedBundleId: "com.apple.iCal"),
            .allowed(.calendarToday)
        )
        // Case-insensitive bundle match
        XCTAssertEqual(
            DesktopScriptingAllowlist.validate(op: "safari_current_tab", grantedBundleId: "com.apple.safari"),
            .allowed(.safariCurrentTab)
        )

        // Mismatched bundle ID -> fail closed
        if case .rejected(let code, _) = DesktopScriptingAllowlist.validate(
            op: "finder_selection",
            grantedBundleId: "com.apple.Safari"
        ) {
            XCTAssertEqual(code, "scripting_bundle_mismatch")
        } else {
            XCTFail("Expected mismatched bundleId to be rejected")
        }

        // Arbitrary / unknown op -> fail closed
        for badOp in ["do_shell_script", "delete_all_notes", "", "tell application \"Finder\""] {
            if case .rejected(let code, _) = DesktopScriptingAllowlist.validate(
                op: badOp,
                grantedBundleId: "com.apple.finder"
            ) {
                XCTAssertEqual(code, "scripting_op_denied")
            } else {
                XCTFail("Expected arbitrary op '\(badOp)' to be rejected")
            }
        }

        // Missing bundleId -> fail closed
        if case .rejected(let code, _) = DesktopScriptingAllowlist.validate(op: "notes_list", grantedBundleId: nil) {
            XCTAssertEqual(code, "scripting_bundle_missing")
        } else {
            XCTFail("Expected nil bundleId to be rejected")
        }

        // Denylisted app -> fail closed
        if case .rejected(let code, _) = DesktopScriptingAllowlist.validate(
            op: "finder_selection",
            grantedBundleId: "com.1password.1password"
        ) {
            XCTAssertEqual(code, "target_denied")
        } else {
            XCTFail("Expected denylisted bundleId to be rejected")
        }

        // Verify exact `scriptingOutput` wire shapes matching PR #16 (`server/desktopBridge.ts`):
        // - string[] for finder_selection / notes_list / calendar_today
        // - { title, url } for safari_current_tab
        let finderOut = DesktopScriptingAllowlist.formatBoundedOutput(
            op: .finderSelection,
            rawStdout: "/Users/me/Desktop/spec.md\n\n/Users/me/Desktop/notes.txt\n"
        )
        XCTAssertEqual(finderOut, .list(["/Users/me/Desktop/spec.md", "/Users/me/Desktop/notes.txt"]))
        XCTAssertEqual(finderOut.wireValue as? [String], ["/Users/me/Desktop/spec.md", "/Users/me/Desktop/notes.txt"])

        let safariOut = DesktopScriptingAllowlist.formatBoundedOutput(
            op: .safariCurrentTab,
            rawStdout: "Superspace Docs\thttps://superspace.sh/docs\n"
        )
        XCTAssertEqual(safariOut, .safariTab(title: "Superspace Docs", url: "https://superspace.sh/docs"))
        let safariDict = safariOut.wireValue as? [String: String]
        XCTAssertEqual(safariDict?["title"], "Superspace Docs")
        XCTAssertEqual(safariDict?["url"], "https://superspace.sh/docs")

        let safariEmpty = DesktopScriptingAllowlist.formatBoundedOutput(op: .safariCurrentTab, rawStdout: "")
        XCTAssertEqual(safariEmpty, .safariTab(title: "", url: ""))

        // Bounding caps list at maxItems (50)
        let manyLines = (1...75).map { "Note \($0)" }.joined(separator: "\n")
        let notesOut = DesktopScriptingAllowlist.formatBoundedOutput(op: .notesList, rawStdout: manyLines)
        if case .list(let items) = notesOut {
            XCTAssertEqual(items.count, 50)
            XCTAssertEqual(items.first, "Note 1")
            XCTAssertEqual(items.last, "Note 50")
        } else {
            XCTFail("Expected .list output for notes_list")
        }
    }

    // MARK: - 10. Phase 2: PermissionCoachModel

    func testPermissionCoachDiagnosticsSettingsURLsAndRelaunchArgs() {
        let partial = PermissionCoachModel.diagnose(PermissionCoachStatusSnapshot(
            screenRecording: true,
            accessibility: false,
            microphone: true,
            inputMonitoring: false
        ))
        XCTAssertFalse(partial.allGranted)
        XCTAssertEqual(partial.grantedCount, 2)
        XCTAssertEqual(partial.totalCount, 4)
        XCTAssertEqual(partial.items.count, 4)
        XCTAssertTrue(partial.summary.contains("2 of 4"))
        XCTAssertTrue(partial.summary.contains("Accessibility"))
        XCTAssertTrue(partial.summary.contains("Input Monitoring"))

        let byKind = Dictionary(uniqueKeysWithValues: partial.items.map { ($0.kind, $0) })
        XCTAssertEqual(byKind[.screenRecording]?.granted, true)
        XCTAssertEqual(
            byKind[.screenRecording]?.settingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        )
        XCTAssertEqual(
            byKind[.accessibility]?.settingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
        XCTAssertEqual(
            byKind[.microphone]?.settingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        )
        XCTAssertEqual(
            byKind[.inputMonitoring]?.settingsURLString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        )

        let allReady = PermissionCoachModel.diagnose(PermissionCoachStatusSnapshot(
            screenRecording: true,
            accessibility: true,
            microphone: true,
            inputMonitoring: true
        ))
        XCTAssertTrue(allReady.allGranted)
        XCTAssertEqual(allReady.grantedCount, 4)
        XCTAssertTrue(allReady.summary.contains("All 4"))

        // Relaunch args strip binary, deduplicate --after-tcc-restart, and strip one-time --pair secrets
        let args = PermissionCoachModel.relaunchArguments(from: [
            "/Applications/Superspace.app/Contents/MacOS/Superspace",
            "--url", "http://localhost:4317",
            "--pair", "secret-code",
            "--after-tcc-restart",
            "--os-space"
        ])
        XCTAssertEqual(args, ["--url", "http://localhost:4317", "--os-space", "--after-tcc-restart"])
        XCTAssertTrue(PermissionCoachModel.isAfterTCCRestart(arguments: args))
        XCTAssertFalse(PermissionCoachModel.isAfterTCCRestart(arguments: ["--os-space"]))
    }

    // MARK: - 11. Phase 2: PendingRequestModel requiresBiometric JSON Decoding

    func testPendingRequestModelRequiresBiometricJSONDecoding() throws {
        let jsonTrue = """
        {
          "requestId": "req-bio-1",
          "kind": "permission",
          "toolName": "desktop_act",
          "requiresBiometric": true
        }
        """
        let decodedTrue = try JSONDecoder().decode(PendingRequestModel.self, from: Data(jsonTrue.utf8))
        XCTAssertEqual(decodedTrue.requestId, "req-bio-1")
        XCTAssertTrue(decodedTrue.requiresBiometric)

        let jsonFalse = """
        {
          "requestId": "req-bio-2",
          "kind": "permission",
          "toolName": "Bash",
          "requiresBiometric": false
        }
        """
        let decodedFalse = try JSONDecoder().decode(PendingRequestModel.self, from: Data(jsonFalse.utf8))
        XCTAssertEqual(decodedFalse.requestId, "req-bio-2")
        XCTAssertFalse(decodedFalse.requiresBiometric)

        // Omitted requiresBiometric MUST default to false for 100% backwards compatibility!
        let jsonOmitted = """
        {
          "requestId": "req-bio-3",
          "kind": "permission",
          "toolName": "Read"
        }
        """
        let decodedOmitted = try JSONDecoder().decode(PendingRequestModel.self, from: Data(jsonOmitted.utf8))
        XCTAssertEqual(decodedOmitted.requestId, "req-bio-3")
        XCTAssertFalse(decodedOmitted.requiresBiometric)
    }

    // MARK: - 12. Phase 2: Biometric Fail-Closed & Post-Auth Stale Revision Rejection

    private final class MockBiometricHostDelegate: WorkspaceHostDelegate {
        var pendingCompletion: ((Bool) -> Void)?
        var callCount: Int = 0

        func focusComposer() {}
        func blurComposer() {}
        func copyToClipboard(_ text: String) {}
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

        func confirmBiometricApproval(reason: String, completion: @escaping (Bool) -> Void) {
            callCount += 1
            pendingCompletion = completion
        }
    }

    func testBiometricApprovalFailsClosedWithoutDelegateAndRejectsStalePostAuthRevision() throws {
        let hostURL = URL(string: "http://localhost:4317")!
        let state = WorkspaceState(hostURL: hostURL, demoMode: true)
        state.activeSessionId = "offline-session-bio-1"
        let client = try SuperspaceClient(baseURL: hostURL, stateDir: nil, state: state, offlineOnly: true)

        let reqV1 = PendingRequestModel(
            requestId: "req-bio-gate",
            kind: "permission",
            toolName: "desktop_act",
            revision: "rev-1",
            requiresBiometric: true
        )
        state.pendingRequests = [reqV1]

        // 1. Fail closed when hostDelegate == nil: MUST NOT silently approve!
        let controllerNoDelegate = WorkspaceController(state: state, client: client, hostDelegate: nil)
        controllerNoDelegate.handle(action: .approveRequest(
            requestId: "req-bio-gate",
            remember: nil,
            mode: nil,
            revision: "rev-1",
            ended: false
        ))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(state.pendingRequests.count, 1)
        XCTAssertTrue(state.composerStatusNote?.localizedCaseInsensitiveContains("biometric") == true)

        // 2. Post-auth staleness check: revision mutates while Touch ID sheet is open -> MUST abort silently!
        let delegate = MockBiometricHostDelegate()
        let controller = WorkspaceController(state: state, client: client, hostDelegate: delegate)
        controller.handle(action: .approveRequest(
            requestId: "req-bio-gate",
            remember: nil,
            mode: nil,
            revision: "rev-1",
            ended: false
        ))
        XCTAssertEqual(delegate.callCount, 1)
        XCTAssertNotNil(delegate.pendingCompletion)

        // Supersede pending request with rev-2 BEFORE Touch ID completes
        let reqV2 = PendingRequestModel(
            requestId: "req-bio-gate",
            kind: "permission",
            toolName: "desktop_act",
            revision: "rev-2",
            requiresBiometric: true
        )
        state.pendingRequests = [reqV2]
        delegate.pendingCompletion?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        // Stale rev-1 auth MUST NOT approve rev-2!
        XCTAssertEqual(state.pendingRequests.first?.revision, "rev-2")

        // 3. Post-auth session-switch check: switching active session while Touch ID is open -> MUST abort!
        controller.handle(action: .approveRequest(
            requestId: "req-bio-gate",
            remember: nil,
            mode: nil,
            revision: "rev-2",
            ended: false
        ))
        XCTAssertEqual(delegate.callCount, 2)
        state.activeSessionId = "offline-session-bio-other"
        delegate.pendingCompletion?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(state.pendingRequests.count, 1)

        // 4. Exact matching (sessionId, requestId, revision) + Touch ID success -> approves cleanly!
        state.activeSessionId = "offline-session-bio-1"
        controller.handle(action: .approveRequest(
            requestId: "req-bio-gate",
            remember: nil,
            mode: nil,
            revision: "rev-2",
            ended: false
        ))
        XCTAssertEqual(delegate.callCount, 3)
        delegate.pendingCompletion?(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(state.pendingRequests.isEmpty)
    }
}
