import XCTest
import CoreGraphics
@testable import SuperspaceCore

final class DesktopPhase4Tests: XCTestCase {

    // MARK: - 1. DesktopLoopbackURLValidator

    func testLoopbackURLValidatorAcceptsLoopbackHTTPAndRejectsRemoteOrUnsafeURLs() {
        // Accepted loopback HTTP URLs
        XCTAssertNotNil(DesktopLoopbackURLValidator.validate("http://127.0.0.1:8787/point"))
        XCTAssertNotNil(DesktopLoopbackURLValidator.validate("http://localhost:8080/v1/ground"))
        XCTAssertNotNil(DesktopLoopbackURLValidator.validate("http://[::1]:9000/point"))
        XCTAssertNotNil(DesktopLoopbackURLValidator.validate("  http://localhost:8787/point  "))
        XCTAssertTrue(DesktopLoopbackURLValidator.isValid("http://127.0.0.1/point"))
        XCTAssertEqual(
            DesktopLoopbackURLValidator.normalizedURLString("http://127.0.0.1:8787/point"),
            "http://127.0.0.1:8787/point"
        )

        // Rejected: HTTPS, non-HTTP schemes, remote IPs, public domains, credentials, invalid ports
        XCTAssertNil(DesktopLoopbackURLValidator.validate("https://127.0.0.1:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("https://localhost:8080/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("ftp://127.0.0.1:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("ws://127.0.0.1:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("file:///etc/passwd"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://example.com:8080/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://127.0.0.1.evil.com:8080/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://localhost.evil.com:8080/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://192.168.1.50:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://100.64.0.1:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://8.8.8.8:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://0.0.0.0:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://user:pass@127.0.0.1:8787/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://token@localhost:8080/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://127.0.0.1:0/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://127.0.0.1:70000/point"))
        XCTAssertNil(DesktopLoopbackURLValidator.validate(""))
        XCTAssertNil(DesktopLoopbackURLValidator.validate("http://127.0.0.1:8787/with space"))
    }

    // MARK: - 2. DesktopRemoteOriginValidator

    func testRemoteOriginValidatorAcceptsPrivateTailscaleAndLoopbackAndRejectsPublicInternet() throws {
        // Accepted Tailscale domains (*.ts.net over HTTPS), CGNAT 100.64.0.0/10, and loopback
        let tsURL = try XCTUnwrap(DesktopRemoteOriginValidator.validate("https://mac-studio.tail1234.ts.net/api/desktop"))
        XCTAssertEqual(tsURL.absoluteString, "https://mac-studio.tail1234.ts.net")
        XCTAssertTrue(DesktopRemoteOriginValidator.isRemoteTailscaleHost(tsURL))
        XCTAssertEqual(DesktopRemoteOriginValidator.normalizedOrigin(tsURL), "https://mac-studio.tail1234.ts.net")

        let cgnatLow = try XCTUnwrap(DesktopRemoteOriginValidator.validate("http://100.64.0.1:4317"))
        XCTAssertTrue(DesktopRemoteOriginValidator.isRemoteTailscaleHost(cgnatLow))
        let cgnatMid = try XCTUnwrap(DesktopRemoteOriginValidator.validate("https://100.100.12.34:4317"))
        XCTAssertTrue(DesktopRemoteOriginValidator.isRemoteTailscaleHost(cgnatMid))
        let cgnatHigh = try XCTUnwrap(DesktopRemoteOriginValidator.validate("http://100.127.255.254:4317"))
        XCTAssertTrue(DesktopRemoteOriginValidator.isRemoteTailscaleHost(cgnatHigh))

        let loopback = try XCTUnwrap(DesktopRemoteOriginValidator.validate("http://127.0.0.1:4317"))
        XCTAssertTrue(DesktopRemoteOriginValidator.isAllowed(loopback))
        XCTAssertFalse(DesktopRemoteOriginValidator.isRemoteTailscaleHost(loopback))
        XCTAssertTrue(DesktopRemoteOriginValidator.isAllowed("http://localhost:4317"))
        XCTAssertTrue(DesktopRemoteOriginValidator.isAllowed("http://[::1]:4317"))

        // Rejected: public internet hosts, out-of-range CGNAT boundaries, insecure http *.ts.net, credentials
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("https://example.com"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("http://example.com:4317"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("http://8.8.8.8:4317"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("https://8.8.8.8"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("http://100.63.0.1:4317"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("http://100.63.255.255:4317"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("http://100.128.0.1:4317"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("http://100.064.0.1:4317"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("http://mac-studio.tail1234.ts.net"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("https://..ts.net"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("https://ts.net"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("https://user:secret@mac-studio.tail1234.ts.net"))
        XCTAssertFalse(DesktopRemoteOriginValidator.isAllowed("ftp://100.64.0.1:4317"))
    }

    // MARK: - 3. DesktopPointerGrounding: 16pt AX Verification & OCR Ranking

    func testVerifyGroundingExactHitWithinToleranceAndOutsideTolerance() {
        let container = DesktopElementInfo(n: 1, role: "AXRow", name: "Toolbar", x: 80, y: 80, w: 300, h: 60, enabled: true, focused: false)
        let saveBtn = DesktopElementInfo(n: 2, role: "AXButton", name: "Save", x: 100, y: 100, w: 80, h: 30, enabled: true, focused: false)
        let cancelBtn = DesktopElementInfo(n: 3, role: "AXButton", name: "Cancel", x: 220, y: 100, w: 80, h: 30, enabled: true, focused: false)
        let elements = [container, saveBtn, cancelBtn]

        // 1. Exact hit inside nested button breaks 0pt tie in favor of smaller button (#2 over container #1)
        let exact = DesktopPointerGrounding.verifyGrounding(pointPt: CGPoint(x: 140, y: 115), elements: elements)
        XCTAssertTrue(exact.verifiedWithinPt)
        XCTAssertEqual(exact.matchedElementNumber, 2)
        XCTAssertEqual(exact.distancePt ?? -1, 0.0, accuracy: 0.001)

        // 2. Point 12pt outside edge of Cancel button is within default 16pt tolerance
        let onlyButtons = [saveBtn, cancelBtn]
        let withinTol = DesktopPointerGrounding.verifyGrounding(pointPt: CGPoint(x: 312, y: 115), elements: onlyButtons)
        XCTAssertTrue(withinTol.verifiedWithinPt)
        XCTAssertEqual(withinTol.matchedElementNumber, 3)
        XCTAssertEqual(withinTol.distancePt ?? -1, 12.0, accuracy: 0.001)

        // 3. Point exactly at 16.0pt boundary passes verification
        let onBoundary = DesktopPointerGrounding.verifyGrounding(pointPt: CGPoint(x: 316, y: 115), elements: onlyButtons)
        XCTAssertTrue(onBoundary.verifiedWithinPt)
        XCTAssertEqual(onBoundary.matchedElementNumber, 3)
        XCTAssertEqual(onBoundary.distancePt ?? -1, 16.0, accuracy: 0.001)

        // 4. Point 25pt outside nearest element fails 16pt verification cleanly
        let outside = DesktopPointerGrounding.verifyGrounding(pointPt: CGPoint(x: 325, y: 115), elements: onlyButtons)
        XCTAssertFalse(outside.verifiedWithinPt)
        XCTAssertNil(outside.matchedElementNumber)
        XCTAssertEqual(outside.distancePt ?? -1, 25.0, accuracy: 0.001)

        // 5. Empty elements / non-finite point fails safely
        let emptyRes = DesktopPointerGrounding.verifyGrounding(pointPt: CGPoint(x: 100, y: 100), elements: [])
        XCTAssertFalse(emptyRes.verifiedWithinPt)
        XCTAssertNil(emptyRes.matchedElementNumber)
        XCTAssertNil(emptyRes.distancePt)

        let nanRes = DesktopPointerGrounding.verifyGrounding(pointPt: CGPoint(x: Double.nan, y: 100), elements: onlyButtons)
        XCTAssertFalse(nanRes.verifiedWithinPt)
        XCTAssertNil(nanRes.distancePt)
    }

    func testBestOCRMatchPrefersExactAndSubstringAndRejectsLowConfidenceNoise() throws {
        let candidates: [DesktopOCRCandidate] = [
            DesktopOCRCandidate(text: "Save", centerX: 120, centerY: 40, width: 48, height: 20, confidence: 0.12), // low-confidence noise
            DesktopOCRCandidate(text: "Save as Draft", centerX: 260, centerY: 80, width: 110, height: 22, confidence: 0.94),
            DesktopOCRCandidate(text: "Save Changes", centerX: 420, centerY: 80, width: 105, height: 22, confidence: 0.91),
            DesktopOCRCandidate(text: "Discard", centerX: 560, centerY: 80, width: 64, height: 22, confidence: 0.99)
        ]

        // Exact phrase match after stripping instruction stopwords ("Click the ... button")
        let exactMatch = try XCTUnwrap(
            DesktopPointerGrounding.bestOCRMatch(instruction: "Click the Save Changes button", candidates: candidates)
        )
        XCTAssertEqual(exactMatch.candidate.text, "Save Changes")
        XCTAssertEqual(exactMatch.candidate.centerX, 420)
        XCTAssertGreaterThan(exactMatch.score, 0.9)

        // Substring match rejects low-confidence noise ("Save" at 0.12) and picks valid high-confidence match
        let subMatch = try XCTUnwrap(
            DesktopPointerGrounding.bestOCRMatch(instruction: "Press Save", candidates: candidates)
        )
        XCTAssertNotEqual(subMatch.candidate.centerX, 120)
        XCTAssertGreaterThanOrEqual(subMatch.candidate.confidence, DesktopPointerGrounding.defaultMinOCRConfidence)

        // Unrelated instruction returns nil
        XCTAssertNil(DesktopPointerGrounding.bestOCRMatch(instruction: "Deploy to production", candidates: candidates))

        // AX element fallback respects redaction and matches actionable controls
        let axElements = [
            DesktopElementInfo(n: 1, role: "AXSecureTextField", name: "[redacted]", x: 10, y: 10, w: 120, h: 24, enabled: true, focused: false),
            DesktopElementInfo(n: 2, role: "AXButton", name: "Publish Release", x: 200, y: 300, w: 120, h: 28, enabled: true, focused: false)
        ]
        let axHit = try XCTUnwrap(DesktopPointerGrounding.bestElementMatch(instruction: "Click Publish Release", elements: axElements))
        XCTAssertEqual(axHit.element.n, 2)
        XCTAssertNil(DesktopPointerGrounding.bestElementMatch(instruction: "redacted", elements: axElements))
    }

    // MARK: - 4. DesktopPeekSizing

    func testPeekSizingScalingAndByteBudgetClamping() {
        // Byte budget clamping (hard upper ceiling = 262_144 / 256 KB regardless of caller input)
        XCTAssertEqual(DesktopPeekSizing.maxAllowedBytes, 262_144)
        XCTAssertEqual(DesktopPeekSizing.clampMaxBytes(nil), 262_144)
        XCTAssertEqual(DesktopPeekSizing.clampMaxBytes(1024), DesktopPeekSizing.minMaxBytes)
        XCTAssertEqual(DesktopPeekSizing.clampMaxBytes(128_000), 128_000)
        XCTAssertEqual(DesktopPeekSizing.clampMaxBytes(262_144), 262_144)
        XCTAssertEqual(DesktopPeekSizing.clampMaxBytes(500_000), 262_144)
        XCTAssertEqual(DesktopPeekSizing.clampMaxBytes(9_999_999), 262_144)
        XCTAssertEqual(
            DesktopPeekSizing.planEncoding(sourceWidthPx: 2560, sourceHeightPx: 1600, maxBytes: 1_000_000).maxBytes,
            262_144
        )

        // Aspect-preserving scaling without upscaling
        let wide = DesktopPeekSizing.scaledDimensions(sourceWidthPx: 2560, sourceHeightPx: 1600, maxWidthPx: 960)
        XCTAssertEqual(wide.widthPx, 960)
        XCTAssertEqual(wide.heightPx, 600)

        let small = DesktopPeekSizing.scaledDimensions(sourceWidthPx: 420, sourceHeightPx: 300, maxWidthPx: 960)
        XCTAssertEqual(small.widthPx, 420)
        XCTAssertEqual(small.heightPx, 300)

        // Full plan for 256KB default budget starts at <= 960px and steps down cleanly
        let plan = DesktopPeekSizing.planEncoding(sourceWidthPx: 2560, sourceHeightPx: 1600, maxBytes: nil)
        XCTAssertEqual(plan.maxBytes, 262_144)
        XCTAssertEqual(plan.targetWidthPx, 960)
        XCTAssertEqual(plan.targetHeightPx, 600)
        XCTAssertGreaterThanOrEqual(plan.steps.count, 10)
        XCTAssertEqual(plan.steps.first?.widthPx, 960)
        XCTAssertEqual(plan.steps.first?.heightPx, 600)
        XCTAssertLessThan(plan.steps.last?.widthPx ?? 9999, plan.targetWidthPx)
        XCTAssertLessThan(plan.steps.last?.jpegQuality ?? 1.0, plan.steps.first?.jpegQuality ?? 0.0)

        // Tighter 48KB mobile budget starts at <= 640px
        let tightPlan = DesktopPeekSizing.planEncoding(sourceWidthPx: 2560, sourceHeightPx: 1600, maxBytes: 48_000)
        XCTAssertEqual(tightPlan.maxBytes, 48_000)
        XCTAssertEqual(tightPlan.targetWidthPx, 640)
        XCTAssertEqual(tightPlan.targetHeightPx, 400)
    }

    // MARK: - 5. AppPreferences MLX Pointer Default, Backwards-Compat Decode, Round-Trip & Settings Row

    func testAppPreferencesMLXPointerDefaultsRoundTripAndSettingsRow() throws {
        // Fresh default MUST be false / ""
        let fresh = AppPreferences()
        XCTAssertFalse(fresh.mlxPointerEnabled)
        XCTAssertEqual(fresh.mlxPointerURL, "")

        // Legacy JSON missing mlxPointer fields MUST decode cleanly as false / ""
        let legacyJSON = """
        {
          "lightMode": false,
          "allowDesktopMode": true
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decodedLegacy.allowDesktopMode)
        XCTAssertFalse(decodedLegacy.mlxPointerEnabled)
        XCTAssertEqual(decodedLegacy.mlxPointerURL, "")

        // Round-trip enabled + loopback URL
        var configured = AppPreferences()
        configured.mlxPointerEnabled = true
        configured.mlxPointerURL = "http://127.0.0.1:8787/point"
        let encoded = try JSONEncoder().encode(configured)
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        XCTAssertTrue(decoded.mlxPointerEnabled)
        XCTAssertEqual(decoded.mlxPointerURL, "http://127.0.0.1:8787/point")

        // WorkspaceState sync round-trip
        let state = WorkspaceState(hostURL: URL(string: "http://localhost:4317")!, demoMode: false)
        XCTAssertFalse(state.mlxPointerEnabled)
        XCTAssertEqual(state.mlxPointerURL, "")
        state.applyPreferences(decoded, immediate: true)
        XCTAssertTrue(state.mlxPointerEnabled)
        XCTAssertEqual(state.mlxPointerURL, "http://127.0.0.1:8787/point")
        XCTAssertTrue(state.currentPreferences.mlxPointerEnabled)
        XCTAssertEqual(state.currentPreferences.mlxPointerURL, "http://127.0.0.1:8787/point")

        // SettingsSurfaceView exposes "Local MLX pointer (loopback)" under Safety & Host
        let hostRows = SettingsSurfaceView.filteredRows(category: .host, query: "")
        let mlxRow = try XCTUnwrap(hostRows.first(where: { $0.id == .hostMLXPointer }))
        XCTAssertEqual(mlxRow.title, "Local MLX pointer (loopback)")
        XCTAssertEqual(mlxRow.subtitle, "Optional loopback-only local grounding server; falls back to on-device Vision OCR")
        XCTAssertEqual(mlxRow.category, .host)
        let searchHits = SettingsSurfaceView.filteredRows(category: .general, query: "mlx pointer")
        XCTAssertTrue(searchHits.contains(where: { $0.id == .hostMLXPointer }))
    }
}
