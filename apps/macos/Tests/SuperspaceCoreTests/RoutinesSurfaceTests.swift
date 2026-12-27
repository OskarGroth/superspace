import XCTest
import Foundation
import CoreGraphics
import Metal
import Darwin
@testable import SuperspaceCore

final class RoutinesSurfaceTests: XCTestCase {
    private static let testHostURL = URL(string: "http://127.0.0.1:4317")!

    // MARK: - Minimal Loopback HTTP Test Server

    private final class LoopbackHTTPStubServer {
        let port: UInt16
        private let listenFD: Int32
        private let lock = NSLock()
        private var stopped = false
        private var handler: ((String, String, [String: Any]) -> (status: Int, body: Data))?
        private var requests: [(method: String, path: String, body: [String: Any])] = []

        init() throws {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "LoopbackHTTPStubServer", code: 1) }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, listen(fd, 16) == 0 else {
                close(fd)
                throw NSError(domain: "LoopbackHTTPStubServer", code: 2)
            }

            var boundAddr = sockaddr_in()
            var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &addrLen)
                }
            }
            guard nameRes == 0 else {
                close(fd)
                throw NSError(domain: "LoopbackHTTPStubServer", code: 3)
            }

            self.listenFD = fd
            self.port = UInt16(bigEndian: boundAddr.sin_port)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.acceptLoop()
            }
        }

        func setHandler(_ fn: @escaping (String, String, [String: Any]) -> (status: Int, body: Data)) {
            lock.lock()
            handler = fn
            requests.removeAll()
            lock.unlock()
        }

        func recordedRequests() -> [(method: String, path: String, body: [String: Any])] {
            lock.lock()
            defer { lock.unlock() }
            return requests
        }

        func stop() {
            lock.lock()
            if stopped {
                lock.unlock()
                return
            }
            stopped = true
            lock.unlock()
            shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
        }

        deinit { stop() }

        private func acceptLoop() {
            while true {
                var clientAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let cfd = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        accept(listenFD, $0, &len)
                    }
                }
                if cfd < 0 {
                    lock.lock()
                    let done = stopped
                    lock.unlock()
                    if done { return }
                    continue
                }
                handleClient(cfd)
            }
        }

        private func handleClient(_ fd: Int32) {
            defer { close(fd) }
            var tv = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            var raw = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var headerEnd: Range<Data.Index>? = nil
            var contentLength = 0
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                raw.append(buf, count: n)
                if headerEnd == nil, let range = raw.range(of: Data("\r\n\r\n".utf8)) {
                    headerEnd = range
                    if let headerStr = String(data: raw.subdata(in: 0..<range.lowerBound), encoding: .utf8) {
                        for line in headerStr.split(separator: "\r\n") {
                            if line.lowercased().hasPrefix("content-length:") {
                                contentLength = Int(line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "0") ?? 0
                            }
                        }
                    }
                }
                if let range = headerEnd, raw.count - range.upperBound >= contentLength {
                    break
                }
            }

            guard let range = headerEnd,
                  let headerStr = String(data: raw.subdata(in: 0..<range.lowerBound), encoding: .utf8),
                  let firstLine = headerStr.split(separator: "\r\n").first else { return }
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else { return }
            let method = String(parts[0])
            let path = String(parts[1])
            let bodyData = raw.subdata(in: range.upperBound..<raw.count)
            let bodyObj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any] ?? [:]

            lock.lock()
            requests.append((method: method, path: path, body: bodyObj))
            let fn = handler
            lock.unlock()

            let (status, respBody) = fn?(method, path, bodyObj) ?? (200, Data("{}".utf8))
            let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
            var wire = Data(header.utf8)
            wire.append(respBody)
            wire.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    _ = send(fd, base, wire.count, 0)
                }
            }
        }
    }

    // MARK: - 1. Resilient Codable Decoding Tests

    func testResilientCodableDecodingForRoutinesAndRuns() throws {
        // Full canonical list payload
        let fullJSON = """
        {
          "routines": [
            {
              "id": "rt-1",
              "spaceId": "main",
              "title": "Check flaky tests",
              "prompt": "Run swift test and isolate any flaky cases",
              "cwd": "/Users/oskar/superspace",
              "projectKey": "superspace",
              "backend": "claude",
              "profile": "work",
              "model": "claude-opus-4-6",
              "sessionMode": "fresh_worktree",
              "scheduleText": "Weekdays at 9:00",
              "scheduleSpec": {
                "kind": "weekdays",
                "hour": 9,
                "minute": 0,
                "days": [1,2,3,4,5],
                "label": "Weekdays at 9:00"
              },
              "timezone": "Europe/Stockholm",
              "enabled": true,
              "draftedBy": null,
              "skipWhenQuotaTight": true,
              "checkCommand": "swift test",
              "maxTurns": 8,
              "maxWallMs": 1800000,
              "nextRunAt": 1798000000000,
              "lastRunAt": 1797900000000,
              "lastRunId": "run-1",
              "lastRunStatus": "completed_quiet",
              "lastSummary": "All 412 tests passed",
              "revision": 3,
              "createdAt": 1797000000000,
              "updatedAt": 1797900000000
            },
            {
              "id": "rt-minimal"
            }
          ],
          "recentRuns": {
            "rt-1": [
              {
                "id": "run-1",
                "routineId": "rt-1",
                "trigger": "schedule",
                "status": "completed_quiet",
                "startedAt": 1797899900000,
                "finishedAt": 1797900000000,
                "sessionId": "sess-123",
                "summary": "All 412 tests passed",
                "hasChanges": false,
                "surfacedToNow": false
              },
              {
                "id": "run-min"
              }
            ]
          }
        }
        """

        let decoded = try JSONDecoder().decode(RoutinesListResponseModel.self, from: Data(fullJSON.utf8))
        XCTAssertEqual(decoded.routines.count, 2)

        let full = decoded.routines[0]
        XCTAssertEqual(full.id, "rt-1")
        XCTAssertEqual(full.title, "Check flaky tests")
        XCTAssertEqual(full.repoBasename, "superspace")
        XCTAssertEqual(full.backendDisplayLabel, "Claude (work)")
        XCTAssertEqual(full.scheduleSpec.kind, "weekdays")
        XCTAssertEqual(full.scheduleSpec.hour, 9)
        XCTAssertEqual(full.scheduleSpec.minute, 0)
        XCTAssertEqual(full.checkCommand, "swift test")
        XCTAssertTrue(full.skipWhenQuotaTight)
        XCTAssertEqual(full.revision, 3)

        // Minimal partial record decodes without throwing
        let minimal = decoded.routines[1]
        XCTAssertEqual(minimal.id, "rt-minimal")
        XCTAssertEqual(minimal.title, "Untitled routine")
        XCTAssertEqual(minimal.backend, "claude")
        XCTAssertEqual(minimal.sessionMode, "fresh_worktree")
        XCTAssertEqual(minimal.skipWhenQuotaTight, true)
        XCTAssertEqual(minimal.revision, 1)

        // Runs decoding
        let runs = try XCTUnwrap(decoded.recentRuns["rt-1"])
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].sessionId, "sess-123")
        XCTAssertEqual(runs[0].status, "completed_quiet")
        XCTAssertEqual(runs[1].id, "run-min")
        XCTAssertEqual(runs[1].status, "completed_quiet")

        // ParseRoutineScheduleResponseModel success & failure
        let parseOkJSON = """
        {
          "ok": true,
          "scheduleText": "Weekdays at 9:00",
          "scheduleSpec": { "kind": "weekdays", "hour": 9, "minute": 0, "label": "Weekdays at 9:00" },
          "nextRunAt": 1798000000000
        }
        """
        let okResp = try JSONDecoder().decode(ParseRoutineScheduleResponseModel.self, from: Data(parseOkJSON.utf8))
        XCTAssertTrue(okResp.ok)
        XCTAssertEqual(okResp.scheduleText, "Weekdays at 9:00")
        XCTAssertEqual(okResp.scheduleSpec?.kind, "weekdays")
        XCTAssertEqual(okResp.nextRunAt, 1798000000000)

        let parseErrJSON = """
        { "ok": false, "error": "Could not understand schedule" }
        """
        let errResp = try JSONDecoder().decode(ParseRoutineScheduleResponseModel.self, from: Data(parseErrJSON.utf8))
        XCTAssertFalse(errResp.ok)
        XCTAssertEqual(errResp.error, "Could not understand schedule")
    }

    // MARK: - 2. Natural-Language Split & Local Schedule Preview Helper

    func testNaturalLanguageSplitAndLocalSchedulePreview() throws {
        let split1 = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("every weekday at 9, check flaky tests"))
        XCTAssertEqual(split1.scheduleText, "every weekday at 9")
        XCTAssertEqual(split1.prompt, "check flaky tests")
        XCTAssertEqual(split1.title, "Check flaky tests")

        let split2 = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("nightly at 2am: audit open PRs"))
        XCTAssertEqual(split2.scheduleText, "nightly at 2am")
        XCTAssertEqual(split2.prompt, "audit open PRs")
        XCTAssertEqual(split2.title, "Audit open PRs")

        let split3 = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("every 4h — run integration suite"))
        XCTAssertEqual(split3.scheduleText, "every 4h")
        XCTAssertEqual(split3.prompt, "run integration suite")

        // Codex Astra #7: Must NOT split on clock colons (`9:30`) or commas inside multi-day lists (`mon, wed, fri`)!
        let splitClockDash = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("Weekdays at 9:30 — run tests"))
        XCTAssertEqual(splitClockDash.scheduleText, "Weekdays at 9:30")
        XCTAssertEqual(splitClockDash.prompt, "run tests")

        let splitMultiDay = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("every mon, wed, fri at 8:30, run tests"))
        XCTAssertEqual(splitMultiDay.scheduleText, "every mon, wed, fri at 8:30")
        XCTAssertEqual(splitMultiDay.prompt, "run tests")

        let splitClockColon = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("nightly at 2:30am: audit open PRs"))
        XCTAssertEqual(splitClockColon.scheduleText, "nightly at 2:30am")
        XCTAssertEqual(splitClockColon.prompt, "audit open PRs")

        // Codex Astra Pass-2 #4 & #5: URL colons (`https://`), colons after comma schedule, & 5-field cron commas (`1,3,5`)!
        let splitURLPrompt = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("Weekdays at 9:30, check https://example.com"))
        XCTAssertEqual(splitURLPrompt.scheduleText, "Weekdays at 9:30")
        XCTAssertEqual(splitURLPrompt.prompt, "check https://example.com")

        let splitPromptColon = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("Weekdays at 9:30, check auth: fix token expiry"))
        XCTAssertEqual(splitPromptColon.scheduleText, "Weekdays at 9:30")
        XCTAssertEqual(splitPromptColon.prompt, "check auth: fix token expiry")

        let splitCronList = try XCTUnwrap(RoutineScheduleHelper.splitNaturalLanguage("0 9 * * 1,3,5, run tests"))
        XCTAssertEqual(splitCronList.scheduleText, "0 9 * * 1,3,5")
        XCTAssertEqual(splitCronList.prompt, "run tests")

        // Non-schedule prefix should not falsely split
        XCTAssertNil(RoutineScheduleHelper.splitNaturalLanguage("check auth middleware, fix token expiry"))

        // Local schedule preview with deterministic reference date (Friday 2026-06-12 10:00 UTC)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let refDate = cal.date(from: DateComponents(year: 2026, month: 6, day: 12, hour: 10, minute: 0))!

        let wdPreview = try XCTUnwrap(RoutineScheduleHelper.previewLocally("every weekday at 9", now: refDate, calendar: cal))
        XCTAssertEqual(wdPreview.label, "Weekdays at 9:00")
        let nextWdMs = try XCTUnwrap(wdPreview.nextRunAtMs)
        let formattedWd = RoutineScheduleHelper.formatScheduleAndNextRun(
            label: wdPreview.label,
            nextRunAtMs: nextWdMs,
            enabled: true,
            now: refDate,
            calendar: cal
        )
        XCTAssertEqual(formattedWd, "Weekdays at 9:00 · Next Mon 9:00")

        let nightlyPreview = try XCTUnwrap(RoutineScheduleHelper.previewLocally("Nightly at 2:00", now: refDate, calendar: cal))
        XCTAssertEqual(nightlyPreview.label, "Daily at 2:00")
        let formattedNightly = RoutineScheduleHelper.formatScheduleAndNextRun(
            label: nightlyPreview.label,
            nextRunAtMs: nightlyPreview.nextRunAtMs,
            enabled: true,
            now: refDate,
            calendar: cal
        )
        XCTAssertEqual(formattedNightly, "Daily at 2:00 · Next Tomorrow 2:00")

        let intervalPreview = try XCTUnwrap(RoutineScheduleHelper.previewLocally("Every 4 hours", now: refDate, calendar: cal))
        XCTAssertEqual(intervalPreview.label, "Every 4 hours")
        XCTAssertNotNil(intervalPreview.nextRunAtMs)

        // Plain-English last run summary checks
        let refNowMs = refDate.timeIntervalSince1970 * 1000.0
        let twoHoursAgoMs = refNowMs - 2 * 3600 * 1000.0
        let quietRoutine = RoutineRecordModel(id: "r1", title: "Tests", lastRunAt: twoHoursAgoMs, lastRunStatus: "completed_quiet")
        XCTAssertEqual(RoutineScheduleHelper.formatLastRunSummary(routine: quietRoutine, referenceNowMs: refNowMs), "Ran 2h ago · Quiet")

        let deferredRoutine = RoutineRecordModel(id: "r2", title: "Audit", lastRunAt: twoHoursAgoMs, lastRunStatus: "deferred_quota")
        XCTAssertEqual(RoutineScheduleHelper.formatLastRunSummary(routine: deferredRoutine, referenceNowMs: refNowMs), "Deferred · quota tight")

        let runningRoutine = RoutineRecordModel(id: "r3", title: "Lint", lastRunAt: refNowMs, lastRunStatus: "running")
        XCTAssertEqual(RoutineScheduleHelper.formatLastRunSummary(routine: runningRoutine, referenceNowMs: refNowMs), "Running…")
    }

    // MARK: - 3. KeyEventRouter Guarding & CommandPalette Wiring

    func testKeyEventRouterStrictlyGuardsRoutineComposerNeverStealingChatFocusWhenClosed() {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .routines

        let typeA = KeyEvent(keyCode: 0, characters: "a", charactersIgnoringModifiers: "a")
        let escKey = KeyEvent(keyCode: KeyEventRouter.keyEscape)
        let returnKey = KeyEvent(keyCode: KeyEventRouter.keyReturn)

        // Case 1: Routines tab active, composer CLOSED -> typing MUST route to main chat composer!
        XCTAssertFalse(state.routineComposer.isOpen)
        XCTAssertFalse(state.blocksComposerForRoutines)
        let closedRoute = KeyEventRouter.route(event: typeA, controller: controller, scene: nil)
        XCTAssertEqual(closedRoute, .interpretTextInput(.composer), "Closed Routine Composer must NEVER steal typing from chat composer")
        XCTAssertTrue(state.composerFocused)

        // Case 2: Open Routine Composer via `+` -> typing routes strictly to `.secondary(.routinePrompt)`
        controller.handle(action: .routineSurfaceAction(.toggleComposerOpen))
        XCTAssertTrue(state.routineComposer.isOpen)
        XCTAssertEqual(state.routineComposer.focusedField, .prompt)
        XCTAssertTrue(state.blocksComposerForRoutines)
        XCTAssertFalse(state.composerFocused)

        let openPromptRoute = KeyEventRouter.route(
            event: typeA,
            controller: controller,
            scene: nil,
            env: KeyRoutingEnvironment(activeFocusedSecondaryField: .routinePrompt)
        )
        XCTAssertEqual(openPromptRoute, .interpretTextInput(.secondary(.routinePrompt)))

        // Return on prompt when schedule is empty advances focus cleanly to schedule field
        state.routineComposer.promptText = "Check flaky tests"
        let advanceRoute = KeyEventRouter.route(
            event: returnKey,
            controller: controller,
            scene: nil,
            env: KeyRoutingEnvironment(activeFocusedSecondaryField: .routinePrompt)
        )
        XCTAssertEqual(advanceRoute, .handled(resetCaret: false))
        XCTAssertEqual(state.routineComposer.focusedField, .schedule)

        let openSchedRoute = KeyEventRouter.route(
            event: typeA,
            controller: controller,
            scene: nil,
            env: KeyRoutingEnvironment(activeFocusedSecondaryField: .routineSchedule)
        )
        XCTAssertEqual(openSchedRoute, .interpretTextInput(.secondary(.routineSchedule)))

        // Switching away to `Now` tab while composer was open MUST NOT steal typing from chat composer!
        controller.handle(action: .setFlowDisplayMode(.now))
        XCTAssertEqual(state.flowDisplayMode, .focus)
        XCTAssertFalse(state.blocksComposerForRoutines)
        let awayTabRoute = KeyEventRouter.route(event: typeA, controller: controller, scene: nil)
        XCTAssertEqual(awayTabRoute, .interpretTextInput(.composer), "Switching away from Routines tab must never let Routine Composer intercept typing")

        // Switch back to Routines, focus prompt, press Esc -> closes composer cleanly
        controller.handle(action: .setFlowDisplayMode(.routines))
        controller.focusSecondaryTextField(.routinePrompt, fromKeyboard: false)
        XCTAssertEqual(state.routineComposer.focusedField, .prompt)
        let escRoute = KeyEventRouter.route(
            event: escKey,
            controller: controller,
            scene: nil,
            env: KeyRoutingEnvironment(activeFocusedSecondaryField: .routinePrompt)
        )
        XCTAssertEqual(escRoute, .handled(resetCaret: false))
        XCTAssertFalse(state.routineComposer.isOpen)
        XCTAssertNil(state.routineComposer.focusedField)
    }

    func testCommandPaletteExposesTasksRoutinesAndNewRoutineActions() {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)

        controller.commandPalette.open(state: state)
        controller.commandPalette.updateQuery("routines", state: state)
        XCTAssertTrue(
            controller.commandPalette.results.contains(where: { $0.action == .openFlowRoutines && $0.title == "Tasks · Routines" }),
            "CommandPalette must expose Tasks · Routines"
        )
        controller.commandPalette.updateQuery("new routine", state: state)
        XCTAssertTrue(
            controller.commandPalette.results.contains(where: { $0.action == .newRoutine && $0.title == "New Routine" }),
            "CommandPalette must expose New Routine"
        )

        // Executing `.newRoutine` opens Tasks on the Routines tab with composer open & focused!
        controller.executePaletteCommand(.newRoutine)
        XCTAssertTrue(state.companionSlots.contains(.flow))
        XCTAssertEqual(state.flowDisplayMode, .routines)
        XCTAssertTrue(state.routineComposer.isOpen)
        XCTAssertEqual(state.routineComposer.focusedField, .prompt)
    }

    // MARK: - 4. Optimistic Mutations, Stale Fetch Guards & Live HTTP Contract

    func testOptimisticToggleArchiveAndStaleFetchGuards() throws {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)

        let r1 = RoutineRecordModel(id: "rt-a", title: "Morning flaky check", enabled: true, revision: 2)
        let r2 = RoutineRecordModel(id: "rt-b", title: "Nightly security scan", enabled: false, draftedBy: "Claude", revision: 1)

        // Apply fetch generation 5
        XCTAssertTrue(state.applyFetchedRoutines([r1, r2], recentRuns: [:], fetchGen: 5))
        XCTAssertEqual(state.effectiveRoutines.count, 2)
        XCTAssertTrue(state.hasQuietRoutinesDot, "Draft routine awaiting approval should light quiet tab dot")
        XCTAssertEqual(state.draftRoutines.map(\.id), ["rt-b"])
        XCTAssertEqual(state.nonDraftRoutines.map(\.id), ["rt-a"])

        // Stale fetch generation 3 MUST be ignored!
        XCTAssertFalse(state.applyFetchedRoutines([], recentRuns: [:], fetchGen: 3))
        XCTAssertEqual(state.effectiveRoutines.count, 2)

        // Optimistic toggle pause on rt-a
        controller.handle(action: .routineSurfaceAction(.toggleRoutineEnabled(routineId: "rt-a", enabled: false, expectedRevision: 2)))
        XCTAssertEqual(state.effectiveRoutines.first(where: { $0.id == "rt-a" })?.enabled, false)

        // A stale server snapshot at the same revision (rev 2, still enabled: true) must NOT overwrite the optimistic pause!
        XCTAssertTrue(state.applyFetchedRoutines([r1, r2], recentRuns: [:], fetchGen: 6))
        XCTAssertEqual(state.effectiveRoutines.first(where: { $0.id == "rt-a" })?.enabled, false)

        // Optimistic archive on rt-a hides it immediately and a same-revision fetch must NOT resurrect it!
        controller.handle(action: .routineSurfaceAction(.archiveRoutine(routineId: "rt-a", expectedRevision: 2)))
        XCTAssertNil(state.effectiveRoutines.first(where: { $0.id == "rt-a" }))
        XCTAssertTrue(state.applyFetchedRoutines([r1, r2], recentRuns: [:], fetchGen: 7))
        XCTAssertNil(state.effectiveRoutines.first(where: { $0.id == "rt-a" }), "Archived routine must never be resurrected by stale fetch")
    }

    func testClientEndpointsAndGraceful404Degradation() async throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-routines-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)

        // 1. Older host 404 degrades gracefully with zero error banner
        server.setHandler { _, _, _ in
            return (404, Data("{\"error\":\"Not found\"}".utf8))
        }
        let res404 = await client.fetchRoutines()
        XCTAssertNil(res404)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(state.routinesSupported)
        XCTAssertTrue(state.routinesLoaded)
        XCTAssertNil(state.routinesError)

        // 2. Full 7-endpoint round-trip
        server.setHandler { method, path, _ in
            if method == "GET" && path.hasPrefix("/api/routines?") {
                return (200, Data("""
                {"routines":[{"id":"rt-live","title":"Live routine","scheduleText":"Weekdays at 9:00","enabled":true,"revision":1}],"recentRuns":{}}
                """.utf8))
            }
            if method == "POST" && path == "/api/routines/parse-schedule" {
                return (200, Data("""
                {"ok":true,"scheduleText":"Weekdays at 9:00","scheduleSpec":{"kind":"weekdays","hour":9,"minute":0,"label":"Weekdays at 9:00"},"nextRunAt":1798000000000}
                """.utf8))
            }
            if method == "POST" && path == "/api/routines" {
                return (201, Data("""
                {"routine":{"id":"rt-new","title":"New routine","scheduleText":"Every 4 hours","enabled":true,"revision":1}}
                """.utf8))
            }
            if method == "PATCH" && path == "/api/routines/rt-new" {
                return (200, Data("""
                {"routine":{"id":"rt-new","title":"New routine","scheduleText":"Every 4 hours","enabled":false,"revision":2}}
                """.utf8))
            }
            if method == "POST" && path == "/api/routines/rt-new/run" {
                return (200, Data("""
                {"routine":{"id":"rt-new","title":"New routine","lastRunStatus":"running","revision":2},"run":{"id":"run-99","routineId":"rt-new","trigger":"manual","status":"running","startedAt":1798000000000}}
                """.utf8))
            }
            if method == "GET" && path.hasPrefix("/api/routines/rt-new/runs") {
                return (200, Data("""
                {"runs":[{"id":"run-99","routineId":"rt-new","trigger":"manual","status":"completed_quiet","startedAt":1798000000000,"sessionId":"sess-99"}]}
                """.utf8))
            }
            if method == "POST" && path == "/api/routines/rt-new/archive" {
                return (200, Data("""
                {"routine":{"id":"rt-new","title":"New routine","archivedAt":1798000005000,"revision":3}}
                """.utf8))
            }
            return (200, Data("{}".utf8))
        }

        let list = await client.fetchRoutines()
        XCTAssertEqual(list?.routines.first?.id, "rt-live")

        let parsed = await client.parseRoutineSchedule(text: "every weekday at 9")
        XCTAssertEqual(parsed?.ok, true)
        XCTAssertEqual(parsed?.scheduleSpec?.kind, "weekdays")

        let created = await client.createRoutine(
            title: "New routine",
            prompt: "Run checks",
            cwd: "/Users/oskar/superspace",
            backend: "claude",
            scheduleText: "Every 4 hours"
        )
        XCTAssertTrue(created.ok)
        XCTAssertEqual(created.routine?.id, "rt-new")

        let patched = await client.updateRoutine(routineId: "rt-new", fields: ["enabled": false], expectedRevision: 1)
        XCTAssertTrue(patched.ok)
        XCTAssertEqual(patched.routine?.enabled, false)

        let ran = await client.runRoutineNow(routineId: "rt-new")
        XCTAssertTrue(ran.ok)
        XCTAssertEqual(ran.run?.id, "run-99")

        let runs = await client.fetchRoutineRuns(routineId: "rt-new", limit: 20)
        XCTAssertEqual(runs?.first?.sessionId, "sess-99")

        let archived = await client.archiveRoutine(routineId: "rt-new", expectedRevision: 2)
        XCTAssertTrue(archived.ok)
        XCTAssertNotNil(archived.routine?.archivedAt)
    }

    // MARK: - 5. WCAG AA Contrast (>= 4.5:1) & iPhone >= 44pt Touch Targets

    private static func relativeLuminance(rgb: SIMD3<Float>) -> Float {
        func lin(_ c: Float) -> Float {
            let clamped = max(0, min(1, c))
            return clamped <= 0.03928 ? (clamped / 12.92) : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin(rgb.x) + 0.7152 * lin(rgb.y) + 0.0722 * lin(rgb.z)
    }

    private static func composite(fg: SIMD4<Float>, over bg: SIMD3<Float>) -> SIMD3<Float> {
        let a = max(0, min(1, fg.w))
        return SIMD3<Float>(
            fg.x * a + bg.x * (1 - a),
            fg.y * a + bg.y * (1 - a),
            fg.z * a + bg.z * (1 - a)
        )
    }

    private static func contrastRatio(fg: SIMD4<Float>, over bg: SIMD3<Float>) -> Float {
        let l1 = relativeLuminance(rgb: composite(fg: fg, over: bg))
        let l2 = relativeLuminance(rgb: bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    func testDarkObsidianAndLightOpalWCAGAAContrastAndIPhone44ptTouchTargets() throws {
        // Dark Obsidian canvas ~#0A0B0F, Light Opal canvas ~#F6F7FA
        let darkBg = SIMD3<Float>(0.039, 0.043, 0.059)
        let lightBg = SIMD3<Float>(0.965, 0.969, 0.980)

        let darkPal = ThemePalette.resolve(lightMode: 0.0)
        let lightPal = ThemePalette.resolve(lightMode: 1.0)

        for (name, pal, bg) in [("Dark Obsidian", darkPal, darkBg), ("Light Opal", lightPal, lightBg)] {
            XCTAssertGreaterThanOrEqual(
                Self.contrastRatio(fg: pal.textPrimary, over: bg), 4.5,
                "\(name) primary text must meet WCAG AA >= 4.5:1"
            )
            XCTAssertGreaterThanOrEqual(
                Self.contrastRatio(fg: WorkSurfaceView.quietReadableInk(pal: pal), over: bg), 4.5,
                "\(name) quiet readable ink must meet WCAG AA >= 4.5:1"
            )
            XCTAssertGreaterThanOrEqual(
                Self.contrastRatio(fg: RoutinesSurfaceView.pausedTitleInk(pal: pal), over: bg), 4.5,
                "\(name) paused title ink must meet WCAG AA >= 4.5:1"
            )
            XCTAssertGreaterThanOrEqual(
                Self.contrastRatio(fg: RoutinesSurfaceView.errorInk(pal: pal), over: bg), 4.5,
                "\(name) error ink must meet WCAG AA >= 4.5:1"
            )
            // Codex Astra #22: Actual composited contrast of inactive segmented control labels over the segmented track fill
            // AND subtle `Open thread` links must exceed 4.5:1 in BOTH Dark Obsidian and Light Opal!
            let segTrackFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.052),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.055),
                pal.light
            )
            let segTrackBg = Self.composite(fg: segTrackFill, over: bg)
            let inactiveInk = RoutinesSurfaceView.inactiveControlInk(pal: pal)
            XCTAssertGreaterThanOrEqual(
                Self.contrastRatio(fg: inactiveInk, over: segTrackBg), 4.5,
                "\(name) inactive segmented control ink over track fill must meet WCAG AA >= 4.5:1"
            )
            XCTAssertGreaterThanOrEqual(
                Self.contrastRatio(fg: inactiveInk, over: bg), 4.5,
                "\(name) Open thread subtle link ink must meet WCAG AA >= 4.5:1"
            )

            // Codex Astra Pass-2 #7: Archive danger button ink must meet WCAG AA >= 4.5:1 in BOTH normal AND hovered states!
            let dangerInk = RoutinesSurfaceView.dangerControlInk(pal: pal)
            for (hoverLabel, isHovered) in [("normal", false), ("hovered", true)] {
                let dangerFill = mixColor(
                    SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, isHovered ? 0.22 : 0.14),
                    SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, isHovered ? 0.18 : 0.11),
                    pal.light
                )
                let dangerBg = Self.composite(fg: dangerFill, over: bg)
                XCTAssertGreaterThanOrEqual(
                    Self.contrastRatio(fg: dangerInk, over: dangerBg), 4.5,
                    "\(name) Archive button (\(hoverLabel)) composited contrast must meet WCAG AA >= 4.5:1"
                )
            }
        }

        // Codex Astra #21: Verify EVERY interactive hit target on real iPhone viewport (390×844) is >= 44pt (zero clipped slivers!)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let state = makePopulatedVisualState(lightMode: false, composerOpen: true)
        state.supportsLocalDesktopPreviews = false

        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 390, height: 844),
            isFullscreenSlot: true,
            expClamped: 1.0,
            safeTopInset: 54,
            alpha: 1.0,
            isCompactPhone: true
        )

        // Check header tabs & all routine controls
        let routineHits = ctx.hitRegions.filter { region in
            switch region.action {
            case .setFlowDisplayMode, .routineSurfaceAction:
                return true
            default:
                return false
            }
        }
        XCTAssertFalse(routineHits.isEmpty, "Routines view must register interactive hit regions")
        for hit in routineHits {
            XCTAssertGreaterThanOrEqual(
                hit.rectPt.height, 43.9,
                "iPhone touch target '\(hit.accessibilityLabel ?? "\(hit.action)")' height \(hit.rectPt.height)pt must be >= 44pt"
            )
            XCTAssertGreaterThanOrEqual(
                hit.rectPt.width, 43.9,
                "iPhone touch target '\(hit.accessibilityLabel ?? "\(hit.action)")' width \(hit.rectPt.width)pt must be >= 44pt"
            )
        }

        // Codex Astra Pass-2 #6: On iPhone, scrolled routine secondaryTextFields clipped to < 44pt must NOT be registered!
        state.routinesScrollY = 30
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 390, height: 844),
            isFullscreenSlot: true,
            expClamped: 1.0,
            safeTopInset: 54,
            alpha: 1.0,
            isCompactPhone: true
        )
        let routineFields = ctx.secondaryTextFields.filter {
            $0.id == .routinePrompt || $0.id == .routineSchedule || $0.id == .routineCheckCommand
        }
        for f in routineFields {
            XCTAssertGreaterThanOrEqual(
                f.frameRectPt.height, 43.9,
                "iPhone secondary text field '\(f.title)' clipped height \(f.frameRectPt.height)pt must be >= 44pt"
            )
            XCTAssertGreaterThanOrEqual(
                f.frameRectPt.width, 43.9,
                "iPhone secondary text field '\(f.title)' clipped width \(f.frameRectPt.width)pt must be >= 44pt"
            )
        }

        // Codex Astra #20: Intermediate desktop width (`innerW == 420` -> slot width `452pt`) must have ZERO overlap
        // between repo chip, profile chip, and backend segmented control!
        let midState = makePopulatedVisualState(lightMode: true, composerOpen: true)
        midState.supportsLocalDesktopPreviews = true
        let midCtx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        midCtx.beginFrame(scale: 2.0, light: 1.0)
        FlowSurfaceView.render(
            ctx: midCtx,
            state: midState,
            rectPt: CGRect(x: 0, y: 0, width: 480, height: 900),
            isFullscreenSlot: false,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: false
        )
        let repoRect = try XCTUnwrap(midCtx.hitRegions.first(where: { $0.action == .routineSurfaceAction(.cycleComposerRepo) })?.rectPt)
        let profRect = try XCTUnwrap(midCtx.hitRegions.first(where: { $0.action == .routineSurfaceAction(.cycleComposerProfile) })?.rectPt)
        let backendRects = midCtx.hitRegions.filter {
            if case .routineSurfaceAction(.selectComposerBackend) = $0.action { return true }
            return false
        }.map(\.rectPt)
        XCTAssertEqual(backendRects.count, 3)
        XCTAssertFalse(repoRect.intersects(profRect), "Repo chip and profile chip must never overlap")
        for bRect in backendRects {
            XCTAssertFalse(repoRect.intersects(bRect), "Repo chip must not overlap backend segment at intermediate width")
            XCTAssertFalse(profRect.intersects(bRect), "Profile chip must not overlap backend segment at intermediate width")
        }
    }

    // MARK: - 5B. Codex Astra Audit Regression Tests (PATCH nulls, Multiline Edit, Focus Restore, 409, Runs Gen, J/K & Space)

    func testPatchNullsMultilineEditPreservationAnd409RevisionRecovery() throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-routines-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)
        let controller = WorkspaceController(state: state, client: client)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .routines

        let multilinePrompt = "Line one: run unit tests\nLine two: check warnings"
        let existing = RoutineRecordModel(
            id: "rt-edit-1",
            title: "Custom Explicit Title",
            prompt: multilinePrompt,
            cwd: "/Users/oskar/superspace",
            backend: "claude",
            profile: "work",
            sessionMode: "rolling_session",
            scheduleText: "Weekdays at 9:00",
            enabled: true,
            checkCommand: "swift test",
            rollingSessionId: "sess-rolling-1",
            revision: 4
        )
        _ = state.applyFetchedRoutines([existing], recentRuns: [:], fetchGen: 1)

        // Open Edit -> multiline prompt & explicit title are preserved verbatim!
        controller.handle(action: .routineSurfaceAction(.editRoutine(routineId: "rt-edit-1")))
        XCTAssertEqual(state.routineComposer.promptText, multilinePrompt, "Editing must preserve multiline prompt newlines")
        XCTAssertEqual(state.routineComposer.resolvedSubmissionFields().title, "Custom Explicit Title", "Editing must preserve custom explicit title")

        // Clear checkCommand & profile, switch backend -> PATCH must send explicit JSON null for checkCommand, profile, and rollingSessionId!
        state.routineComposer.checkCommandText = ""
        state.routineComposer.selectedProfile = nil
        state.routineComposer.selectedBackend = "codex"

        var patchCount = 0
        server.setHandler { method, path, _ in
            if method == "PATCH" && path == "/api/routines/rt-edit-1" {
                patchCount += 1
                if patchCount == 1 {
                    return (409, Data("{\"error\":\"Revision mismatch\"}".utf8))
                }
                return (200, Data("{\"routine\":{\"id\":\"rt-edit-1\",\"title\":\"Custom Explicit Title\",\"prompt\":\"Line one: run unit tests\\nLine two: check warnings\",\"backend\":\"codex\",\"revision\":6}}".utf8))
            }
            if method == "GET" && path.hasPrefix("/api/routines?") {
                return (200, Data("{\"routines\":[{\"id\":\"rt-edit-1\",\"title\":\"Custom Explicit Title\",\"prompt\":\"Line one: run unit tests\\nLine two: check warnings\",\"revision\":5}],\"recentRuns\":{}}".utf8))
            }
            return (200, Data("{}".utf8))
        }

        // First Save hits 409 -> updates `editingExpectedRevision` from refreshed rev 5 while keeping edits!
        controller.handle(action: .routineSurfaceAction(.submitComposer))
        let exp409 = expectation(description: "409 conflict refreshes expectedRevision")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { exp409.fulfill() }
        wait(for: [exp409], timeout: 2.0)

        let firstPatch = try XCTUnwrap(server.recordedRequests().first(where: { $0.method == "PATCH" }))
        XCTAssertTrue(firstPatch.body["checkCommand"] is NSNull, "Clearing checkCommand on PATCH must send explicit JSON null")
        XCTAssertTrue(firstPatch.body["profile"] is NSNull, "Clearing profile on PATCH must send explicit JSON null")
        XCTAssertTrue(firstPatch.body["rollingSessionId"] is NSNull, "Changing backend must explicitly clear rollingSessionId")
        XCTAssertEqual(firstPatch.body["title"] as? String, "Custom Explicit Title")
        XCTAssertEqual(firstPatch.body["prompt"] as? String, multilinePrompt)
        XCTAssertEqual(firstPatch.body["expectedRevision"] as? Int, 4)

        XCTAssertTrue(state.routineComposer.isOpen, "409 conflict must keep composer open with user's edits")
        XCTAssertEqual(state.routineComposer.editingExpectedRevision, 5, "409 conflict must update editingExpectedRevision to refreshed revision")
        XCTAssertEqual(state.routineComposer.selectedBackend, "codex", "409 conflict must keep local form edits")

        // Second Save uses updated expectedRevision 5 and succeeds!
        controller.handle(action: .routineSurfaceAction(.submitComposer))
        let expRetry = expectation(description: "retry save succeeds with rev 5")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { expRetry.fulfill() }
        wait(for: [expRetry], timeout: 2.0)

        let secondPatch = try XCTUnwrap(server.recordedRequests().last(where: { $0.method == "PATCH" }))
        XCTAssertEqual(secondPatch.body["expectedRevision"] as? Int, 5)
        XCTAssertTrue(secondPatch.body["checkCommand"] is NSNull, "PATCH after 409 must still send explicit null when checkCommand is empty")
        XCTAssertTrue(secondPatch.body["profile"] is NSNull, "PATCH after 409 must still send explicit null when profile is Main/empty")
        XCTAssertFalse(state.routineComposer.isOpen, "Successful retry Save must close composer")

        // Codex Astra Pass-2 #1: Editing a routine that ORIGINALLY had nil checkCommand & nil profile still sends explicit JSON null on PATCH!
        let bareRoutine = RoutineRecordModel(
            id: "rt-bare-1",
            title: "Bare routine",
            prompt: "Run checks",
            cwd: "/Users/oskar/superspace",
            backend: "claude",
            profile: nil,
            scheduleText: "Every 4 hours",
            enabled: true,
            checkCommand: nil,
            revision: 1
        )
        _ = state.applyFetchedRoutines([bareRoutine], recentRuns: [:], fetchGen: 2)
        controller.handle(action: .routineSurfaceAction(.editRoutine(routineId: "rt-bare-1")))
        server.setHandler { method, path, _ in
            if method == "PATCH" && path == "/api/routines/rt-bare-1" {
                return (200, Data("{\"routine\":{\"id\":\"rt-bare-1\",\"title\":\"Bare routine\",\"prompt\":\"Run checks\",\"revision\":2}}".utf8))
            }
            return (200, Data("{\"routines\":[],\"recentRuns\":{}}".utf8))
        }
        controller.handle(action: .routineSurfaceAction(.submitComposer))
        let expBare = expectation(description: "bare PATCH sends explicit nulls")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { expBare.fulfill() }
        wait(for: [expBare], timeout: 2.0)
        let barePatch = try XCTUnwrap(server.recordedRequests().last(where: { $0.method == "PATCH" && $0.path == "/api/routines/rt-bare-1" }))
        XCTAssertTrue(barePatch.body["checkCommand"] is NSNull, "PATCH must always send explicit null for empty checkCommand even when original was nil")
        XCTAssertTrue(barePatch.body["profile"] is NSNull, "PATCH must always send explicit null for empty profile even when original was nil")
    }

    func testFocusRestorationAfterCommandPaletteCloseTasksChatUnblockAndKeyboardNav() throws {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .routines

        let r1 = RoutineRecordModel(id: "rt-1", title: "First routine", prompt: "First", enabled: true, revision: 1)
        let r2 = RoutineRecordModel(id: "rt-2", title: "Second routine", prompt: "Second", enabled: true, revision: 1)
        let draft = RoutineRecordModel(id: "rt-draft", title: "Draft routine", prompt: "Inspect logs before deploy", enabled: false, draftedBy: "Claude", revision: 1)
        _ = state.applyFetchedRoutines([draft, r1, r2], recentRuns: [:], fetchGen: 1)

        // 1. Codex Astra #6: Opening & dismissing ⌘K restores routineComposer.focusedField cleanly!
        controller.handle(action: .routineSurfaceAction(.toggleComposerOpen))
        controller.focusSecondaryTextField(.routineSchedule, fromKeyboard: false)
        XCTAssertEqual(state.routineComposer.focusedField, .schedule)

        controller.toggleCommandPalette()
        XCTAssertTrue(controller.commandPalette.isOpen)
        XCTAssertNil(state.routineComposer.focusedField)
        controller.dismissActiveOverlay()
        XCTAssertFalse(controller.commandPalette.isOpen)
        XCTAssertEqual(state.routineComposer.focusedField, .schedule, "Dismissing ⌘K must restore Routine Composer focusedField")

        // 2. Codex Astra #12: Explicit setFocus(.composer) during in-flight save immediately unblocks typing in chat!
        state.routineComposer.isSubmitting = true
        controller.setFocus(.composer)
        XCTAssertNil(state.routineComposer.focusedField)
        XCTAssertFalse(state.blocksComposerForRoutines, "Explicit chat composer focus during save must not block chat typing")
        let typeA = KeyEvent(keyCode: 0, characters: "a", charactersIgnoringModifiers: "a")
        XCTAssertEqual(KeyEventRouter.route(event: typeA, controller: controller, scene: nil), .interpretTextInput(.composer))
        state.routineComposer.isSubmitting = false

        // 3. Codex Astra #11: Closing Tasks slot via ⌘1 clears routineComposer.focusedField!
        controller.focusSecondaryTextField(.routinePrompt, fromKeyboard: false)
        XCTAssertEqual(state.routineComposer.focusedField, .prompt)
        controller.handle(action: .toggleSlot(.flow))
        XCTAssertFalse(state.companionSlots.contains(.flow))
        XCTAssertNil(state.routineComposer.focusedField, "Closing Tasks slot must clear routineComposer.focusedField")

        // 4. Codex Astra #23 & #24: J/K steps selectedRoutineId & Space (.peekProof) toggles expand on Routines tab!
        controller.handle(action: .toggleSlot(.flow))
        state.flowDisplayMode = .routines
        state.routineComposer.isOpen = false
        controller.setFocus(.none)
        state.selectedRoutineId = "rt-1"
        XCTAssertTrue(controller.handleFlowKeyCommand(.nextItem))
        XCTAssertEqual(state.selectedRoutineId, "rt-2")
        XCTAssertTrue(controller.handleFlowKeyCommand(.peekProof))
        XCTAssertEqual(state.expandedRoutineId, "rt-2", "Space on Routines tab must expand selectedRoutineId instead of falling through to Now")

        // 5. Codex Astra #3 & #17: Draft row exposes Edit hit region & renders inline draft error!
        state.routineErrorsById["rt-draft"] = "Could not enable draft"
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 780, height: 700),
            isFullscreenSlot: false,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: false
        )
        XCTAssertTrue(
            ctx.hitRegions.contains(where: { $0.action == .routineSurfaceAction(.editRoutine(routineId: "rt-draft")) }),
            "Draft awaiting approval must expose Edit button before Enable"
        )

        // 6. Codex Astra #18: Unsupported host hides header `+` and closes composer!
        state.routinesSupported = false
        state.routineComposer.isOpen = true
        ctx.clearFrameLists()
        ctx.beginFrame(scale: 2.0, light: 0.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 780, height: 700),
            isFullscreenSlot: false,
            expClamped: 0,
            alpha: 1.0,
            isCompactPhone: false
        )
        XCTAssertFalse(state.routineComposer.isOpen, "Unsupported host must close Routine Composer")
        XCTAssertFalse(
            ctx.hitRegions.contains(where: { $0.action == .routineSurfaceAction(.toggleComposerOpen) }),
            "Unsupported host must hide header `+` creation button on Routines tab"
        )
    }

    func testFresherRevisionNotOverwrittenAndFetchFailureSurfacesRetry() async throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-routines-fresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)

        // Codex Astra #5 & Pass-2 #2: `upsertRoutineIfFresh` never lets an older revision, older updatedAt,
        // or stale `running` run status overwrite a fresher / terminal routine state!
        let newer = RoutineRecordModel(
            id: "rt-fresh",
            title: "Fresher Title",
            lastRunId: "run-10",
            lastRunStatus: "completed_quiet",
            revision: 5,
            updatedAt: 2000
        )
        let older = RoutineRecordModel(id: "rt-fresh", title: "Stale Title", revision: 4, updatedAt: 1900)
        _ = state.applyFetchedRoutines([newer], recentRuns: [:], fetchGen: 1)
        state.upsertRoutineIfFresh(older)
        XCTAssertEqual(state.routines.first(where: { $0.id == "rt-fresh" })?.title, "Fresher Title")
        XCTAssertEqual(state.routines.first(where: { $0.id == "rt-fresh" })?.revision, 5)

        let staleRunning = RoutineRecordModel(
            id: "rt-fresh",
            title: "Fresher Title",
            lastRunId: "run-10",
            lastRunStatus: "running",
            revision: 5,
            updatedAt: 2000
        )
        state.upsertRoutineIfFresh(staleRunning)
        XCTAssertEqual(
            state.routines.first(where: { $0.id == "rt-fresh" })?.lastRunStatus,
            "completed_quiet",
            "Equal-revision stale runNow response must NOT regress a terminal run back to running"
        )

        let olderTimestamp = RoutineRecordModel(
            id: "rt-fresh",
            title: "Older UpdatedAt",
            lastRunId: "run-10",
            lastRunStatus: "completed_quiet",
            revision: 5,
            updatedAt: 1500
        )
        state.upsertRoutineIfFresh(olderTimestamp)
        XCTAssertEqual(
            state.routines.first(where: { $0.id == "rt-fresh" })?.title,
            "Fresher Title",
            "Equal-revision payload with older updatedAt must NOT overwrite fresher record"
        )

        // Codex Astra Pass-2 #3: Older list fetch completing AFTER a newer `/runs` fetch must NOT clobber newer run history!
        server.setHandler { method, path, _ in
            if method == "GET" && path.hasPrefix("/api/routines?") {
                Thread.sleep(forTimeInterval: 0.18)
                return (200, Data("""
                {"routines":[{"id":"rt-race","title":"Race","revision":2}],"recentRuns":{"rt-race":[{"id":"run-old","routineId":"rt-race","trigger":"schedule","status":"running","startedAt":1000}]}}
                """.utf8))
            }
            if method == "GET" && path.hasPrefix("/api/routines/rt-race/runs") {
                return (200, Data("""
                {"runs":[{"id":"run-new","routineId":"rt-race","trigger":"manual","status":"completed_quiet","startedAt":2000}]}
                """.utf8))
            }
            return (200, Data("{}".utf8))
        }
        async let slowList = client.fetchRoutines()
        try await Task.sleep(nanoseconds: 35_000_000)
        _ = await client.fetchRoutineRuns(routineId: "rt-race", limit: 20)
        _ = await slowList
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(
            state.routineRecentRunsById["rt-race"]?.first?.id,
            "run-new",
            "Older list fetch completing after a newer /runs fetch must NOT overwrite newer run history"
        )

        // Codex Astra #19: Non-404 HTTP 500 clears loading state and surfaces user-facing error!
        server.setHandler { _, _, _ in
            return (500, Data("{\"error\":\"Database unavailable\"}".utf8))
        }
        state.routinesLoaded = false
        state.routinesLoading = true
        _ = await client.fetchRoutines()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(state.routinesLoading, "HTTP 500 must clear routinesLoading")
        XCTAssertTrue(state.routinesLoaded, "HTTP 500 must exit initial loading state")
        XCTAssertEqual(state.routinesError, "Database unavailable")
    }

    // MARK: - 6. Headless Metal Retina Screenshot Proof Generator (Env-Gated)

    private func makePopulatedVisualState(lightMode: Bool, composerOpen: Bool) -> WorkspaceState {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        state.connected = true
        state.setLightMode(lightMode, immediate: true)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .routines
        state.routinesLoaded = true
        state.routinesSupported = true
        state.activeSessionCwd = "/Users/oskar/superspace"
        state.startOptions = StartOptionsModel(
            folders: ["/Users/oskar/superspace", "/Users/oskar/atlas-engine"],
            backends: [
                BackendOptionModel(id: "claude", ready: true, reason: nil),
                BackendOptionModel(id: "codex", ready: true, reason: nil),
                BackendOptionModel(id: "antigravity", ready: true, reason: nil)
            ],
            profiles: [
                ProfileOptionModel(name: "main", backend: "claude", ready: true, reason: nil, login: nil),
                ProfileOptionModel(name: "work", backend: "claude", ready: true, reason: nil, login: nil)
            ]
        )

        let nowMs = Date().timeIntervalSince1970 * 1000.0
        let twoHoursAgo = nowMs - 2 * 3600 * 1000.0
        let sixHoursAgo = nowMs - 6 * 3600 * 1000.0
        let oneDayAgo = nowMs - 24 * 3600 * 1000.0
        let nextMorning = nowMs + 18 * 3600 * 1000.0
        let nextFourHours = nowMs + 4 * 3600 * 1000.0

        let draft = RoutineRecordModel(
            id: "rt-draft-1",
            title: "Audit Swift compiler warnings across macOS & iOS",
            prompt: "Run swift build -warnings-as-errors and surface any new warnings before release",
            cwd: "/Users/oskar/superspace",
            backend: "codex",
            sessionMode: "fresh_worktree",
            scheduleText: "Weekdays at 8:30",
            scheduleSpec: RoutineScheduleSpecModel(kind: "weekdays", hour: 8, minute: 30, label: "Weekdays at 8:30"),
            enabled: false,
            draftedBy: "Claude",
            skipWhenQuotaTight: true,
            revision: 1
        )

        let activeQuiet = RoutineRecordModel(
            id: "rt-quiet-1",
            title: "Check flaky Metal & Core tests",
            prompt: "Run swift test on SuperspaceCoreTests, isolate any nondeterministic flakes, and open a clean fix if reproducible.",
            cwd: "/Users/oskar/superspace",
            backend: "claude",
            profile: "work",
            sessionMode: "fresh_worktree",
            scheduleText: "Weekdays at 9:00",
            scheduleSpec: RoutineScheduleSpecModel(kind: "weekdays", hour: 9, minute: 0, label: "Weekdays at 9:00"),
            enabled: true,
            skipWhenQuotaTight: true,
            checkCommand: "swift test -Xswiftc -warnings-as-errors",
            nextRunAt: nextMorning,
            lastRunAt: twoHoursAgo,
            lastRunId: "run-q-1",
            lastRunStatus: "completed_quiet",
            lastSummary: "All 412 tests passed cleanly",
            revision: 4
        )

        let activeSurfaced = RoutineRecordModel(
            id: "rt-surfaced-2",
            title: "Nightly dependency & security audit",
            prompt: "Check for high-severity advisories and open a minimal PR if safe",
            cwd: "/Users/oskar/atlas-engine",
            backend: "codex",
            sessionMode: "fresh_worktree",
            scheduleText: "Nightly at 2:00",
            scheduleSpec: RoutineScheduleSpecModel(kind: "daily", hour: 2, minute: 0, label: "Nightly at 2:00"),
            enabled: true,
            skipWhenQuotaTight: true,
            nextRunAt: nextMorning + 3 * 3600 * 1000.0,
            lastRunAt: sixHoursAgo,
            lastRunId: "run-s-1",
            lastRunStatus: "surfaced",
            lastSummary: "Surfaced PR #142",
            revision: 7
        )

        let quotaDeferred = RoutineRecordModel(
            id: "rt-quota-3",
            title: "Summarize cross-repo release readiness",
            prompt: "Review unlanded branches and summarize merge blockers",
            cwd: "/Users/oskar/superspace",
            backend: "antigravity",
            sessionMode: "rolling_session",
            scheduleText: "Every 4 hours",
            scheduleSpec: RoutineScheduleSpecModel(kind: "interval", intervalMinutes: 240, label: "Every 4 hours"),
            enabled: true,
            skipWhenQuotaTight: true,
            nextRunAt: nextFourHours,
            lastRunAt: twoHoursAgo,
            lastRunId: "run-d-1",
            lastRunStatus: "deferred_quota",
            lastSummary: "Plan headroom below 15%",
            revision: 2
        )

        let pausedRoutine = RoutineRecordModel(
            id: "rt-paused-4",
            title: "Weekly benchmark regression check",
            prompt: "Run Metal endurance benchmark and compare frame timings",
            cwd: "/Users/oskar/superspace",
            backend: "claude",
            sessionMode: "fresh_worktree",
            scheduleText: "Mondays at 7:00",
            scheduleSpec: RoutineScheduleSpecModel(kind: "weekly", hour: 7, minute: 0, days: [1], label: "Mondays at 7:00"),
            enabled: false,
            skipWhenQuotaTight: true,
            lastRunAt: oneDayAgo,
            lastRunStatus: "completed_quiet",
            revision: 3
        )

        let runsById: [String: [RoutineRunRecordModel]] = [
            "rt-quiet-1": [
                RoutineRunRecordModel(
                    id: "run-q-1",
                    routineId: "rt-quiet-1",
                    trigger: "schedule",
                    status: "completed_quiet",
                    startedAt: twoHoursAgo - 90_000,
                    finishedAt: twoHoursAgo,
                    sessionId: "sess-quiet-1",
                    summary: "All 412 tests passed"
                ),
                RoutineRunRecordModel(
                    id: "run-q-2",
                    routineId: "rt-quiet-1",
                    trigger: "schedule",
                    status: "surfaced",
                    startedAt: oneDayAgo - 120_000,
                    finishedAt: oneDayAgo,
                    sessionId: "sess-quiet-2",
                    summary: "Fixed race in GlyphAtlas eviction"
                ),
                RoutineRunRecordModel(
                    id: "run-q-3",
                    routineId: "rt-quiet-1",
                    trigger: "schedule",
                    status: "deferred_quota",
                    startedAt: oneDayAgo - 86_400_000,
                    finishedAt: oneDayAgo - 86_400_000,
                    reason: "Headroom below threshold"
                )
            ]
        ]

        _ = state.applyFetchedRoutines([draft, activeQuiet, activeSurfaced, quotaDeferred, pausedRoutine], recentRuns: runsById, fetchGen: 1)
        state.expandedRoutineId = composerOpen ? nil : "rt-quiet-1"

        if composerOpen {
            state.routineComposer.isOpen = true
            state.routineComposer.focusedField = .prompt
            state.routineComposer.promptText = "every weekday at 9, check flaky tests"
            state.routineComposer.scheduleText = "Weekdays at 9:00"
            state.routineComposer.checkCommandText = "swift test"
            state.routineComposer.selectedCwd = "/Users/oskar/superspace"
            state.routineComposer.selectedBackend = "claude"
            state.routineComposer.selectedProfile = "work"
            state.routineComposer.sessionMode = "fresh_worktree"
            state.routineComposer.skipWhenQuotaTight = true
            state.routineComposer.parsedScheduleSourceText = "Weekdays at 9:00"
            state.routineComposer.parsedSchedulePreview = ParseRoutineScheduleResponseModel(
                ok: true,
                scheduleText: "Weekdays at 9:00",
                scheduleSpec: RoutineScheduleSpecModel(kind: "weekdays", hour: 9, minute: 0, label: "Weekdays at 9:00"),
                nextRunAt: nextMorning,
                error: nil
            )
        }
        state.snapSpaceSlotTransitions()
        return state
    }

    private final class StubWebProvider: WebTextureProvider {
        var latestTexture: MTLTexture? { nil }
        var isAvailable: Bool { false }
        var isRunning: Bool { false }
        var frameCount: UInt64 { 0 }
        var statusNote: String { "Stub" }
    }

    private final class StubTerminalProvider: TerminalSurfaceProvider {
        var isRunning: Bool { false }
        var title: String { "Terminal" }
        func snapshot() -> TerminalSnapshot {
            TerminalSnapshot(cols: 80, rows: 24, lines: [], cursorRow: 0, cursorCol: 0, cursorVisible: false, title: "Terminal", scrollbackCount: 0)
        }
        func resize(cols: Int, rows: Int) {}
    }

    func testCaptureRoutinesVisualProofsWhenEnvSet() throws {
        guard let outDir = ProcessInfo.processInfo.environment["SUPERSPACE_ROUTINES_CAPTURE_DIR"], !outDir.isEmpty else {
            return
        }
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(device: device, webProvider: StubWebProvider(), terminalProvider: StubTerminalProvider())

        let desktopSize = CGSize(width: 1180, height: 840)
        let phoneSize = CGSize(width: 390, height: 844)

        let captures: [(filename: String, light: Bool, composer: Bool, size: CGSize, isPhone: Bool)] = [
            ("routines_dark_obsidian.png", false, false, desktopSize, false),
            ("routines_light_opal.png", true, false, desktopSize, false),
            ("routines_composer_dark.png", false, true, desktopSize, false),
            ("routines_composer_light.png", true, true, desktopSize, false),
            ("routines_iphone_dark.png", false, false, phoneSize, true),
            ("routines_iphone_light.png", true, false, phoneSize, true)
        ]

        for cap in captures {
            let s = makePopulatedVisualState(lightMode: cap.light, composerOpen: cap.composer)
            if cap.isPhone {
                s.supportsLocalDesktopPreviews = false
                s.safeArea = SafeAreaInsets(top: 54, left: 0, bottom: 34, right: 0)
            }
            let path = (outDir as NSString).appendingPathComponent(cap.filename)
            let tex = renderer.renderToTexture(state: s, sizePt: cap.size, backingScale: 2.0, captureToPNGPath: path)
            XCTAssertNotNil(tex, "Failed to render \(cap.filename)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Missing screenshot \(path)")
        }
    }
}
