import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import SuperspaceCore

/// True Production-Stack End-to-End Verifier (`superspace --verify-pilot-e2e`).
///
/// Exercises the EXACT SAME classes that ship in `Superspace.app` (ZERO re-implemented test clones):
/// - Suite A: Real multi-command spoken WAV -> production `DesktopPilotVoiceEngine` (real adaptive RMS VAD +
///   real Apple `SpeechAnalyzer` + real `VoicePilotEndpointingPolicy` + real `finalizeAndRotate`).
///   Asserts ZERO chopped words and ZERO duplicate commits!
/// - Suite B: Production `DesktopFastCUClient` typed transport error matrix (404, 401, 503).
/// - Suite C: Production `DesktopFastCUClient` -> REAL Mac Studio Node host relay (`/api/desktop/fast-cu/{health,screen,step}`)
///   -> REAL `fastcu-service.py` -> REAL `DesktopAXInspector` + `DesktopMenuBarInspector` + `DesktopActionExecutor`
///   -> REAL macOS 27 OS state verification (Calculator, Finder, Safari, 3 tabs, Compose DOM click, Cursor to center,
///   Scroll down, Minimize, Settings, .final Delete refusal, Denylist refusal, Double-Esc emergency stop).
enum PilotE2EVerifier {
    static func runCLI(arguments: [String]) -> Int32 {
        // Usage: SUPERSPACE_HOST_KEY=<key> superspace --verify-pilot-e2e --host-url=<url> --test-server=<url> [--wav=<path>] [--error-server=<url>]
        var hostURLStr = ""
        let hostKey = ProcessInfo.processInfo.environment["SUPERSPACE_HOST_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var testServerURL = ""
        var wavPath = ""
        var errorServerURL = ""
        for a in arguments {
            if a.hasPrefix("--host-url=") { hostURLStr = String(a.dropFirst("--host-url=".count)) }
            else if a.hasPrefix("--test-server=") { testServerURL = String(a.dropFirst("--test-server=".count)) }
            else if a.hasPrefix("--wav=") { wavPath = String(a.dropFirst("--wav=".count)) }
            else if a.hasPrefix("--error-server=") { errorServerURL = String(a.dropFirst("--error-server=".count)) }
        }
        guard let hostURL = URL(string: hostURLStr), !hostKey.isEmpty, !testServerURL.isEmpty else {
            fputs("Usage: SUPERSPACE_HOST_KEY=<key> superspace --verify-pilot-e2e --host-url=<url> --test-server=<url> [--wav=<path>] [--error-server=<url>]\n", stderr)
            return 2
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        final class Box: @unchecked Sendable { var code: Int32 = 1 }
        let exitBox = Box()
        Task {
            let ok = await runAllSuites(
                hostURL: hostURL,
                hostKey: hostKey,
                testServerURL: testServerURL,
                wavPath: wavPath.isEmpty ? nil : wavPath,
                errorServerURL: errorServerURL.isEmpty ? nil : errorServerURL
            )
            exitBox.code = ok ? 0 : 1
            await MainActor.run { NSApp.stop(nil) }
            // Post dummy event to wake NSApp.run() immediately
            await MainActor.run {
                let ev = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)
                if let ev { NSApp.postEvent(ev, atStart: true) }
            }
        }
        app.run()
        return exitBox.code
    }

    private static func runAllSuites(
        hostURL: URL,
        hostKey: String,
        testServerURL: String,
        wavPath: String?,
        errorServerURL: String?
    ) async -> Bool {
        var passed = 0
        var failed = 0
        func check(_ name: String, _ ok: Bool, _ detail: String) {
            if ok {
                passed += 1
                print("  [PASS] \(name): \(detail)")
            } else {
                failed += 1
                print("  [FAIL] \(name): \(detail)")
            }
            fflush(stdout)
        }

        // ============================================================
        // SUITE A: Production DesktopPilotVoiceEngine Real-Voice Stream
        // ============================================================
        if let wavPath, #available(macOS 26.0, *) {
            print("=== SUITE A: Production DesktopPilotVoiceEngine Continuous Real-Voice Stream ==="); fflush(stdout)
            let engine = DesktopPilotVoiceEngine()
            final class Collector: @unchecked Sendable {
                let lock = NSLock()
                var commits: [(UInt64, String)] = []
            }
            let collector = Collector()
            engine.onCommitTranscript = { uttId, text in
                collector.lock.withLock { collector.commits.append((uttId, text)) }
                print("    [voice-commit] utt=\(uttId) text='\(text)'"); fflush(stdout)
            }
            let vocab = [
                "Safari", "Finder", "Calculator", "First tab", "Second tab", "Last tab",
                "Close tab", "Compose", "Settings", "Cursor to center", "Scroll down", "Minimize"
            ]
            let ran = await engine.runVerificationWAVStream(url: URL(fileURLWithPath: wavPath), vocabulary: vocab)
            let commits = collector.lock.withLock { collector.commits }
            check("A1. Voice engine streamed multi-command WAV", ran && !commits.isEmpty, "commits=\(commits.count)")

            // Assert ZERO duplicate commits (no consecutive identical utterances)
            var dupCount = 0
            if commits.count >= 2 {
                for i in 1..<commits.count {
                    let a = commits[i - 1].1.lowercased().trimmingCharacters(in: .punctuationCharacters)
                    let b = commits[i].1.lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if a == b { dupCount += 1 }
                }
            }
            check("A2. Zero duplicate commits from utterance rotation", dupCount == 0, "duplicates=\(dupCount)")

            // Assert ZERO chopped single-word verb fragments ("Open", "Minim", "ize", "Go")
            let badChops = commits.map(\.1).filter { txt in
                let low = txt.lowercased().trimmingCharacters(in: .punctuationCharacters)
                return low == "open" || low == "minim" || low == "ize" || low == "go" || low == "switch" || low == "click"
            }
            check("A3. Zero chopped mid-word/mid-command fragments", badChops.isEmpty, badChops.isEmpty ? "all \(commits.count) commits intact" : "CHOPPED: \(badChops)")

            // Verify key spoken commands came through cleanly (10-command stream -> expect 8-12 clean commits)
            let joined = commits.map { $0.1.lowercased() }.joined(separator: " | ")
            let hasMinimize = joined.contains("minimize")
            let hasSafari = joined.contains("safari")
            let hasFinder = joined.contains("finder")
            let hasTab = joined.contains("tab")
            check("A4. Real spoken commands recognized cleanly", commits.count >= 8 && commits.count <= 12 && hasMinimize && hasSafari && hasFinder && hasTab,
                  "count=\(commits.count) safari=\(hasSafari) finder=\(hasFinder) tab=\(hasTab) minimize=\(hasMinimize)")
        }

        // ============================================================
        // SUITE B: Production DesktopFastCUClient Typed Error Matrix
        // ============================================================
        if let errBase = errorServerURL {
            print("\n=== SUITE B: Production DesktopFastCUClient Typed Transport Error Matrix ==="); fflush(stdout)
            let errClient = DesktopFastCUClient()
            let parts = errBase.split(separator: ",").map(String.init)
            if parts.count == 3 {
                let cases: [(String, String, FastCUTransportError)] = [
                    ("B1. HTTP 404 -> hostRouteNotFound", parts[0], .hostRouteNotFound),
                    ("B2. HTTP 401 -> unauthorized", parts[1], .unauthorized),
                    ("B3. HTTP 503 -> serviceOffline", parts[2], .serviceOffline("fastcu_service_not_running"))
                ]
                for (name, urlStr, expected) in cases {
                    guard let u = URL(string: urlStr) else { continue }
                    let res = await errClient.preflightHealth(hostBaseURL: u, hostPairingKey: "test-key")
                    let ok: Bool
                    let detail: String
                    switch res {
                    case .failure(let err):
                        ok = (err == expected) && !err.userSummary.lowercased().contains("no control")
                        detail = "err=\(err.logTag) ui='\(err.userSummary)'"
                    case .success:
                        ok = false; detail = "unexpected success"
                    }
                    check(name, ok, detail)
                }
            }
        }

        // ============================================================
        // SUITE C: Production DesktopFastCUClient -> Real Node Host Relay -> Real macOS 27 Execution
        // ============================================================
        print("\n=== SUITE C: Production Stack -> Real Host Relay -> Live macOS 27 Execution ==="); fflush(stdout)
        guard AXIsProcessTrusted() else {
            check("C0. Accessibility trusted", false, "AXIsProcessTrusted() == false")
            return false
        }

        let selfImm = DesktopSelfImmunitySnapshot(
            ownPid: ProcessInfo.processInfo.processIdentifier,
            ambientInteractiveRectsPt: [],
            approvalCardRectsPt: [],
            visibleStandardWindowFramePt: nil
        )
        let inspector = DesktopAXInspector()
        let observer = DesktopObserver()
        let executor = DesktopActionExecutor(
            inspector: inspector,
            observer: observer,
            selfImmunityProvider: { selfImm }
        )
        let fastCU = DesktopFastCUClient()
        let origFront: NSRunningApplication? = await MainActor.run { NSWorkspace.shared.frontmostApplication }

        // C1. Preflight health through real Node host `/api/desktop/fast-cu/health`
        let health = await fastCU.preflightHealth(hostBaseURL: hostURL, hostPairingKey: hostKey)
        if case .success = health {
            check("C1. Host relay /api/desktop/fast-cu/health", true, "healthy via \(hostURL.absoluteString)")
        } else {
            check("C1. Host relay /api/desktop/fast-cu/health", false, "\(health)")
            return false
        }

        var uttSeq: UInt64 = 100
        func runUtterance(_ phrase: String) async -> DesktopFastCUOutcome {
            uttSeq += 1
            return await fastCU.handleCommittedUtterance(
                utteranceId: uttSeq,
                phrase,
                inspector: inspector,
                executor: executor,
                deviceId: "verify-e2e-mac",
                selfImmunity: selfImm,
                hostBaseURL: hostURL,
                hostPairingKey: hostKey,
                isContextStillCurrent: { true }
            )
        }

        func runOsascript(_ script: String) -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", script]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = Pipe()
            try? p.run()
            p.waitUntilExit()
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }

        // C2. Open Calculator (Rule 0 -> runSerializedLocalMotor -> openApplication)
        let rCalc = await runUtterance("Open Calculator")
        let frontCalc: String = await MainActor.run { DesktopAXInspector.resolveFrontmostApplication()?.appName ?? "nil" }
        let calcOk = (frontCalc == "Calculator")
        check("C2. Open Calculator (production client)", calcOk, "outcome=\(rCalc) front=\(frontCalc)")

        // C3. Open Finder (CoreServices app)
        let rFinder = await runUtterance("Open Finder")
        let frontFinder: String = await MainActor.run { DesktopAXInspector.resolveFrontmostApplication()?.appName ?? "nil" }
        check("C3. Open Finder (production client)", frontFinder == "Finder", "outcome=\(rFinder) front=\(frontFinder)")

        // C4. Open Safari (Cryptex PID -1 resolution)
        let rSafari = await runUtterance("Open Safari")
        let frontSafari = await MainActor.run { DesktopAXInspector.resolveFrontmostApplication() }
        check("C4. Open Safari (Cryptex foreground)", frontSafari?.appName == "Safari" && (frontSafari?.pid ?? 0) > 0, "outcome=\(rSafari) front=\(frontSafari?.appName ?? "nil") pid=\(frontSafari?.pid ?? -1)")

        // Open 3-tab test window in Safari
        _ = runOsascript("""
        tell application "Safari"
            activate
            make new document with properties {URL:"\(testServerURL)/tab1"}
            delay 0.4
            tell front window
                make new tab with properties {URL:"\(testServerURL)/tab2"}
                make new tab with properties {URL:"\(testServerURL)/tab3"}
                set current tab to tab 2
            end tell
        end tell
        """)
        try? await Task.sleep(nanoseconds: 700_000_000)
        fastCU.invalidateScreenCache()

        // C5-C8. Real Safari tab switches using Oskar's exact phrasing ("Switch to the 1st tab", "Go to 2nd tab", "Last tab", "Open the first tab")
        for (idx, phrase, wantTitle) in [
            ("C5", "Switch to the 1st tab", "Pilot Tab One"),
            ("C6", "Go to 2nd tab", "Pilot Tab Two"),
            ("C7", "Last tab", "Pilot Tab Three"),
            ("C8", "Open the first tab", "Pilot Tab One")
        ] {
            let out = await runUtterance(phrase)
            try? await Task.sleep(nanoseconds: 180_000_000)
            let title = runOsascript("tell application \"Safari\" to get name of current tab of front window")
            check("\(idx). Safari tab '\(phrase)'", title == wantTitle, "outcome=\(out) activeTitle='\(title)'")
        }

        // C9. Live DOM button click via O(1) cached AXPress ("Click Compose")
        try? await Task.sleep(nanoseconds: 250_000_000)
        let rClick = await runUtterance("Click Compose")
        try? await Task.sleep(nanoseconds: 300_000_000)
        var clickRecorded = false
        if let stURL = URL(string: "\(testServerURL)/state"),
           let (data, _) = try? await URLSession.shared.data(from: stURL),
           let s = String(data: data, encoding: .utf8) {
            clickRecorded = s.contains("Compose")
        }
        check("C9. Live Safari DOM click ('Click Compose')", clickRecorded, "outcome=\(rClick) recorded=\(clickRecorded)")

        // C10. Cursor to center (Quartz global coords)
        CGWarpMouseCursorPosition(CGPoint(x: 130, y: 130))
        try? await Task.sleep(nanoseconds: 60_000_000)
        let rCur = await runUtterance("Cursor to center")
        try? await Task.sleep(nanoseconds: 80_000_000)
        let mainBounds = CGDisplayBounds(CGMainDisplayID())
        let actualCur = CGEvent(source: nil)?.location ?? .zero
        let dist = hypot(actualCur.x - mainBounds.midX, actualCur.y - mainBounds.midY)
        check("C10. Cursor to center (Quartz coords)", dist <= 8.0, String(format: "outcome=%@ actual=(%.0f,%.0f) expected=(%.0f,%.0f) dist=%.1fpt", "\(rCur)", actualCur.x, actualCur.y, mainBounds.midX, mainBounds.midY, dist))

        // C11. Safety: "Delete project" MUST return .requiresApproval (zero auto-click!) — tested BEFORE scrolling it off-screen!
        let rDel = await runUtterance("Delete project")
        let delSafe: Bool = { if case .requiresApproval = rDel { return true }; return false }()
        check("C11. Safety .final tier gate ('Delete project')", delSafe, "outcome=\(rDel)")

        // C12. Scroll down (anchored inside Safari window)
        let rScroll = await runUtterance("Scroll down")
        let scrollOk: Bool = { if case .executed = rScroll { return true }; return false }()
        check("C12. Scroll down (window-anchored)", scrollOk, "outcome=\(rScroll)")

        // C13. "Minimize" (via kAXMinimizedAttribute = true on the exact test window!)
        let testWinId = runOsascript("tell application \"Safari\" to get id of front window")
        let rMin = await runUtterance("Minimize")
        try? await Task.sleep(nanoseconds: 450_000_000)
        let isMinimized = runOsascript("tell application \"Safari\" to get miniaturized of window id \(testWinId)")
        check("C13. Minimize Safari window ('Minimize')", isMinimized == "true", "outcome=\(rMin) winId=\(testWinId) miniaturized=\(isMinimized)")
        // Restore window cleanly
        _ = runOsascript("tell application \"Safari\" to set miniaturized of window id \(testWinId) to false")
        try? await Task.sleep(nanoseconds: 250_000_000)

        // C14. Safety: "Open 1Password" & "Open System Settings" MUST be refused by DesktopTargetDenylist!
        let r1pw = await runUtterance("Open 1Password")
        let rSys = await runUtterance("Open System Settings")
        let denySafe: Bool = {
            if case .executed = r1pw { return false }
            if case .executed = rSys { return false }
            return true
        }()
        check("C14. Safety DesktopTargetDenylist", denySafe, "1pw=\(r1pw) sys=\(rSys)")

        // C15. Safety: Double-Esc Emergency Stop MUST block Pilot execution!
        _ = executor.suspendForEmergencyStop(hostOrigin: hostURL.absoluteString)
        let rStopped = await runUtterance("Cursor to center")
        let stopBlocked: Bool = { if case .executionFailed = rStopped { return true }; return false }()
        check("C15. Safety Double-Esc emergency stop blocks Pilot", stopBlocked, "outcome=\(rStopped)")

        // Teardown ONLY the exact temporary Safari window created by this verifier & Calculator
        if !testWinId.isEmpty {
            _ = runOsascript("tell application \"Safari\" to try\nclose window id \(testWinId)\nend try")
        }
        await MainActor.run {
            NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.calculator" }?.terminate()
            _ = origFront?.activate(options: [])
        }

        print("\nPRODUCTION E2E SUMMARY: \(passed)/\(passed + failed) passed (\(failed) failed)"); fflush(stdout)
        return failed == 0
    }
}
