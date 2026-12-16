import XCTest
import Metal
import Darwin
@testable import SuperspaceCore

final class LinearCraftWorkPaletteContrastTests: XCTestCase {

    // MARK: - Minimal Loopback HTTP Test Server for Live SuperspaceClient Rollback / Undo Tests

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
                            let lower = line.lowercased()
                            if lower.hasPrefix("content-length:") {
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
            let fullPath = String(parts[1])
            let path = fullPath.split(separator: "?").first.map(String.init) ?? fullPath
            let bodyData = raw.subdata(in: range.upperBound..<raw.count)
            let jsonBody = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]

            lock.lock()
            requests.append((method: method, path: path, body: jsonBody))
            let fn = handler
            lock.unlock()

            let (status, respBody) = fn?(method, path, jsonBody) ?? (200, Data("{}".utf8))
            let statusText = status == 409 ? "Conflict" : "OK"
            let header = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
            var wire = Data(header.utf8)
            wire.append(respBody)
            wire.withUnsafeBytes { ptr in
                guard let base = ptr.baseAddress else { return }
                var sent = 0
                while sent < wire.count {
                    let w = send(fd, base.advanced(by: sent), wire.count - sent, 0)
                    if w <= 0 { break }
                    sent += w
                }
            }
        }
    }

    private static let testHostURL = URL(string: "http://127.0.0.1:4317")!

    private func makeSampleSnapshot() -> FlowSnapshotModel {
        let waiting = FlowWorkItemModel(
            id: "w-wait-001",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Approve production migration",
            status: "active",
            derivedState: "needs_you",
            needsYouCount: 1,
            sessionId: "sess-1",
            proofs: [
                FlowWorkProofModel(kind: "uncommittedChanges", label: "Migration diff", sessionId: "sess-1")
            ],
            proof: FlowProofRefModel(kind: .diffs, label: "Migration diff", sessionId: "sess-1"),
            revision: 4,
            createdAt: 1000,
            updatedAt: 5000
        )
        let ready = FlowWorkItemModel(
            id: "w-ready-002",
            projectKey: "/Users/oskar/superspace",
            projectName: "superspace",
            title: "Ship perceptual contrast dial",
            status: "active",
            derivedState: "review",
            verified: true,
            sessionId: "sess-2",
            hasUnlandedWorktree: true,
            proofs: [
                FlowWorkProofModel(kind: "commits", label: "Contrast commits", sessionId: "sess-2")
            ],
            revision: 7,
            createdAt: 1000,
            updatedAt: 4000
        )
        let pending = FlowWorkItemModel(
            id: "w-pend-003",
            projectKey: "/Users/oskar/other-app",
            projectName: "other-app",
            title: "Draft onboarding polish",
            status: "pending",
            derivedState: "pending",
            revision: 2,
            createdAt: 1000,
            updatedAt: 2000
        )
        return FlowSnapshotModel(
            generatedAt: 10_000,
            workItems: [waiting, ready, pending],
            runningWorkCount: 0
        )
    }

    // MARK: - Feature 1: 0ms Optimistic Work Mutations, Rollback & Quiet Undo Toast

    func testOptimisticWorkMutationsUndoCmdZAndAutoDismiss() throws {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(makeSampleSnapshot())
        controller.openWorkDetail(workId: "w-ready-002")

        // 1. 0ms Optimistic Mark Done (never corrupts server revision!)
        controller.handle(action: .workSurfaceAction(.markWorkDone(workId: "w-ready-002", expectedRevision: 7)))
        let snap1 = try XCTUnwrap(state.effectiveFlowSnapshot)
        let afterDone = try XCTUnwrap(state.findWorkItem(id: "w-ready-002", in: snap1))
        XCTAssertEqual(afterDone.status, "done")
        XCTAssertEqual(afterDone.derivedState, "done")
        XCTAssertEqual(afterDone.revision, 7, "Optimistic overlay must NEVER mutate real server revision")
        XCTAssertEqual(state.activeWorkUndoToast?.label, "Marked done")

        // Double-click protection: rapid second mutation on same workId within cooldown is blocked
        controller.handle(action: .workSurfaceAction(.reopenWorkItem(workId: "w-ready-002", expectedRevision: 7)))
        XCTAssertEqual(state.findWorkItem(id: "w-ready-002", in: snap1)?.status, "done")

        // 2. Render FlowSurfaceView and verify floating Undo toast hit regions exist with zero keycaps
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.beginFrame(scale: 2.0, light: 0.0)
        state.workUndoToastSpring.snap(to: 1.0)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 780, height: 640),
            isFullscreenSlot: false,
            expClamped: 0,
            alpha: 1.0
        )
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.undoWorkMutation) }))
        XCTAssertTrue(ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.dismissWorkUndoToast) }))

        // 3. ⌘Z when NOT editing text triggers 1-click Undo immediately!
        let cmdZ = KeyEvent(keyCode: 6, characters: "z", charactersIgnoringModifiers: "z", modifiers: [.command])
        let routeRes = KeyEventRouter.route(event: cmdZ, controller: controller, scene: nil)
        XCTAssertEqual(routeRes, .handled(resetCaret: false))
        XCTAssertNil(state.activeWorkUndoToast)
        let afterUndo = try XCTUnwrap(state.findWorkItem(id: "w-ready-002", in: snap1))
        XCTAssertEqual(afterUndo.status, "active")
        XCTAssertEqual(afterUndo.derivedState, "review")

        // 4. 0ms Optimistic Archive hides item immediately, closes detail, and Undo restores it
        state.elapsedTime += 1.0
        controller.handle(action: .workSurfaceAction(.archiveWorkItem(workId: "w-ready-002", expectedRevision: 7)))
        XCTAssertNil(state.activeWorkDetailId)
        XCTAssertNil(state.findWorkItem(id: "w-ready-002", in: snap1))
        XCTAssertEqual(state.activeWorkUndoToast?.label, "Archived")

        // ⌘Z while editing Quick Capture MUST NOT hijack text undo!
        state.workQuickCaptureFocused = true
        let editRoute = KeyEventRouter.route(
            event: cmdZ,
            controller: controller,
            scene: nil,
            env: KeyRoutingEnvironment(activeFocusedSecondaryField: .workQuickCapture)
        )
        XCTAssertEqual(editRoute, .performEditAction(.undo))
        XCTAssertNotNil(state.activeWorkUndoToast, "⌘Z inside Quick Capture must not trigger Work Undo toast")
        state.workQuickCaptureFocused = false

        // Clicking Undo restores the optimistically archived item at 0ms
        controller.handle(action: .workSurfaceAction(.undoWorkMutation))
        XCTAssertNotNil(state.findWorkItem(id: "w-ready-002", in: snap1))

        // 5. Auto-dismiss after ~5s and clean 0Hz idle suspension
        state.elapsedTime += 1.0
        controller.handle(action: .workSurfaceAction(.snoozeWorkItem(workId: "w-pend-003", expectedRevision: 2, durationMs: 900_000)))
        XCTAssertNotNil(state.activeWorkUndoToast)
        XCTAssertNotNil(state.findWorkItem(id: "w-pend-003", in: snap1)?.snoozedUntil)
        for _ in 0..<420 {
            state.stepSprings(dt: 1.0 / 60.0)
        }
        XCTAssertNil(state.activeWorkUndoToast, "Undo toast must auto-dismiss after ~5s")
    }

    func testOptimisticRollbackOn409NetworkErrorAndHostSwitchHygiene() throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-work-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)
        let controller = WorkspaceController(state: state, client: client)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work
        state.applyFlowSnapshot(makeSampleSnapshot())

        // Case A: HTTP 409 rolls back optimistic override, dismisses toast, sets scoped error, and refreshes Flow!
        server.setHandler { method, path, _ in
            if method == "PATCH" && path.contains("/api/work/w-pend-003") {
                return (409, Data("{\"error\":\"Work item revision conflict\"}".utf8))
            }
            if path == "/api/flow" {
                return (200, Data("{\"generatedAt\":20000,\"workItems\":[]}".utf8))
            }
            return (200, Data("{}".utf8))
        }

        controller.handle(action: .workSurfaceAction(.markWorkDone(workId: "w-pend-003", expectedRevision: 2)))
        XCTAssertEqual(state.optimisticWorkOverridesById["w-pend-003"]?.status, "done")
        XCTAssertEqual(state.activeWorkUndoToast?.label, "Marked done")

        let exp409 = expectation(description: "409 rollback completes")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { exp409.fulfill() }
        wait(for: [exp409], timeout: 2.0)

        XCTAssertNil(state.optimisticWorkOverridesById["w-pend-003"], "409 must immediately roll back optimistic override")
        XCTAssertNil(state.activeWorkUndoToast, "409 rollback must dismiss Undo toast")
        XCTAssertTrue(state.workErrorsById["w-pend-003"]?.contains("revision conflict") == true)
        XCTAssertTrue(server.recordedRequests().contains(where: { $0.path == "/api/flow" }), "409 must trigger fresh Flow snapshot refresh")

        // Case B: Settled Archive -> Undo sends PATCH with `archive: false` and `expectedRevision: 8`
        state.elapsedTime += 2.0
        state.applyFlowSnapshot(makeSampleSnapshot())
        server.setHandler { method, path, _ in
            if method == "POST" && path.contains("/api/work/w-ready-002/archive") {
                return (200, Data("{\"workItem\":{\"id\":\"w-ready-002\",\"title\":\"Ship perceptual contrast dial\",\"revision\":8}}".utf8))
            }
            if method == "PATCH" && path.contains("/api/work/w-ready-002") {
                return (200, Data("{\"workItem\":{\"id\":\"w-ready-002\",\"title\":\"Ship perceptual contrast dial\",\"revision\":9}}".utf8))
            }
            return (200, Data("{\"generatedAt\":30000,\"workItems\":[]}".utf8))
        }

        controller.handle(action: .workSurfaceAction(.archiveWorkItem(workId: "w-ready-002", expectedRevision: 7)))
        XCTAssertEqual(state.optimisticWorkOverridesById["w-ready-002"]?.archived, true)

        let expArchOk = expectation(description: "archive settles")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { expArchOk.fulfill() }
        wait(for: [expArchOk], timeout: 2.0)

        XCTAssertEqual(state.activeWorkUndoToast?.settledRevision, 8)
        XCTAssertEqual(state.activeWorkUndoToast?.forwardInFlight, false)

        controller.handle(action: .workSurfaceAction(.undoWorkMutation))
        let expUndoOk = expectation(description: "undo archive sends unarchive PATCH")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { expUndoOk.fulfill() }
        wait(for: [expUndoOk], timeout: 2.0)

        let undoPatch = server.recordedRequests().first(where: { $0.method == "PATCH" && $0.path.contains("/api/work/w-ready-002") })
        XCTAssertNotNil(undoPatch)
        XCTAssertEqual(undoPatch?.body["archive"] as? Bool, false)
        XCTAssertEqual(undoPatch?.body["expectedRevision"] as? Int, 8)

        // Case C: Network error (stopped server) rolls back optimistic hide cleanly
        server.stop()
        state.elapsedTime += 2.0
        state.applyFlowSnapshot(makeSampleSnapshot())
        controller.handle(action: .workSurfaceAction(.archiveWorkItem(workId: "w-ready-002", expectedRevision: 7)))
        XCTAssertEqual(state.optimisticWorkOverridesById["w-ready-002"]?.archived, true)

        let expNet = expectation(description: "network error rollback")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { expNet.fulfill() }
        wait(for: [expNet], timeout: 2.0)

        XCTAssertNil(state.optimisticWorkOverridesById["w-ready-002"])
        XCTAssertNil(state.activeWorkUndoToast)
        XCTAssertNotNil(state.workErrorsById["w-ready-002"])

        // Case D: Host switch clears optimistic overrides & toast
        state.optimisticWorkOverridesById["w-x"] = WorkspaceState.OptimisticWorkOverride(status: "done", derivedState: "done", baseRevision: 1, seq: 99)
        state.activeWorkUndoToast = WorkspaceState.WorkUndoToast(
            id: 99, workId: "w-x", title: "X", label: "Marked done",
            kind: .archive(previousSnoozedUntil: nil), baseRevision: 1, expiresAt: state.elapsedTime + 5.0
        )
        state.resetWorkStateForHostSwitch()
        XCTAssertTrue(state.optimisticWorkOverridesById.isEmpty)
        XCTAssertNil(state.activeWorkUndoToast)
        XCTAssertTrue(state.pendingWorkUndosByToastId.isEmpty)
    }

    // MARK: - Feature 2: CommandPalette Work Items & 2-Stage Action Panel

    func testCommandPaletteWorkItemsSearchUrgencyAnd2StageActionPanel() throws {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.applyFlowSnapshot(makeSampleSnapshot())

        let palette = controller.commandPalette
        palette.open(state: state)

        // 1. Root workspace command "Tasks · Milestones" jumps straight to Tasks: Milestones from anywhere (still searchable via "Flow Work" too)
        palette.updateQuery("Flow Work", state: state)
        let flowWorkCmd = palette.results.first(where: { $0.action == .openFlowWork })
        XCTAssertEqual(flowWorkCmd?.title, "Tasks · Milestones")
        controller.executePaletteCommand(.openFlowWork)
        XCTAssertTrue(state.companionSlots.contains(.flow))
        XCTAssertEqual(state.flowDisplayMode, .work)
        XCTAssertNil(state.activeWorkDetailId)

        // 2. Searchable by title, project name, status, and short ID; waiting/ready boosted
        palette.open(state: state)
        palette.updateQuery("other-app", state: state)
        XCTAssertTrue(palette.results.contains(where: { $0.action == .openWorkItem("w-pend-003") }))

        palette.updateQuery("w-ready-", state: state)
        let readyRow = try XCTUnwrap(palette.results.first(where: { $0.action == .openWorkItem("w-ready-002") }))
        XCTAssertEqual(readyRow.category, "Work")
        XCTAssertTrue(palette.supportsActionPanel(for: readyRow))

        // 3. Stage-2 Action Panel for item WITH proof & claimed session (w-wait-001)
        // Must include Peek Proof and OMIT Start Goal in Worktree because sessionId is already claimed (#9).
        palette.updateQuery("Approve production migration", state: state)
        XCTAssertEqual(palette.selectedItem()?.action, .openWorkItem("w-wait-001"))
        XCTAssertTrue(palette.enterActionPanel())
        XCTAssertTrue(palette.isInActionPanel)
        let waitSubTitles = palette.filteredSubActions.map(\.title)
        XCTAssertTrue(waitSubTitles.contains("Open Detail"))
        XCTAssertTrue(waitSubTitles.contains("Peek Proof"))
        XCTAssertFalse(waitSubTitles.contains("Start Goal in Worktree"), "Claimed work items with sessionId/delegateThread must not offer worktree Goal launch")
        XCTAssertTrue(waitSubTitles.contains("Mark Done"))
        XCTAssertTrue(waitSubTitles.contains("Snooze"))
        XCTAssertTrue(waitSubTitles.contains("Archive"))

        // 4. Stage-2 Action Panel for pending item WITHOUT proof (w-pend-003) omits "Peek Proof"
        XCTAssertTrue(palette.exitActionPanel())
        palette.updateQuery("Draft onboarding polish", state: state)
        XCTAssertEqual(palette.selectedItem()?.action, .openWorkItem("w-pend-003"))
        XCTAssertTrue(palette.enterActionPanel())
        let pendSubTitles = palette.filteredSubActions.map(\.title)
        XCTAssertTrue(pendSubTitles.contains("Open Detail"))
        XCTAssertFalse(pendSubTitles.contains("Peek Proof"), "Items without an inspectable proof must omit Peek Proof")
        XCTAssertTrue(pendSubTitles.contains("Start Goal in Worktree"))
        XCTAssertTrue(pendSubTitles.contains("Mark Done"))
        XCTAssertTrue(pendSubTitles.contains("Snooze"))
        XCTAssertTrue(pendSubTitles.contains("Archive"))

        // 5. Primary Return opens WorkDetailView on Flow: Work
        controller.executePaletteCommand(.openWorkItem("w-ready-002"))
        XCTAssertTrue(state.companionSlots.contains(.flow))
        XCTAssertEqual(state.flowDisplayMode, .work)
        XCTAssertEqual(state.activeWorkDetailId, "w-ready-002")

        // 6. Stage-2 Mark Done executes optimistic mutation + Undo toast
        controller.executePaletteCommand(.toggleWorkItemDone(workId: "w-pend-003", markDone: true, expectedRevision: 2))
        XCTAssertEqual(state.optimisticWorkOverridesById["w-pend-003"]?.status, "done")
        XCTAssertEqual(state.activeWorkUndoToast?.label, "Marked done")
    }

    // MARK: - Feature 3: Perceptual Contrast Dial (OKLCH/OKLab)

    private func compositeOver(_ fg: SIMD4<Float>, bg: SIMD3<Float>) -> SIMD3<Float> {
        let a = max(0, min(1, fg.w))
        return SIMD3<Float>(
            fg.x * a + bg.x * (1 - a),
            fg.y * a + bg.y * (1 - a),
            fg.z * a + bg.z * (1 - a)
        )
    }

    private func relativeLuminance(_ rgb: SIMD3<Float>) -> Float {
        func lin(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(rgb.x) + 0.7152 * lin(rgb.y) + 0.0722 * lin(rgb.z)
    }

    private func contrastRatio(_ fg: SIMD4<Float>, over bg: SIMD3<Float>) -> Float {
        let l1 = relativeLuminance(compositeOver(fg, bg: bg))
        let l2 = relativeLuminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    func testPaletteContrastStandardIsPixelIdenticalAndMonotonicAcrossDarkAndLight() {
        // 1. Default `.standard` is pixel-identical to legacy `ThemePalette.make(light:)`
        let darkLegacy = ThemePalette.make(light: 0.0)
        let darkStd = ThemePalette.resolve(lightMode: 0.0, contrast: .standard)
        XCTAssertEqual(darkLegacy, darkStd)
        XCTAssertEqual(darkStd.textPrimary, SIMD4<Float>(0.96, 0.96, 0.97, 0.96))
        XCTAssertEqual(darkStd.hairlineColor, SIMD4<Float>(1, 1, 1, 0.065))

        let lightLegacy = ThemePalette.make(light: 1.0)
        let lightStd = ThemePalette.resolve(lightMode: 1.0, contrast: .standard)
        XCTAssertEqual(lightLegacy, lightStd)
        XCTAssertEqual(lightStd.textPrimary.x, 0.08, accuracy: 1e-5)
        XCTAssertEqual(lightStd.hairlineColor.w, 0.075, accuracy: 1e-5)

        // 2. Dark Obsidian monotonic contrast stepping: Standard < Crisp < High
        let darkBg = SIMD3<Float>(0.055, 0.055, 0.062)
        let darkCrisp = ThemePalette.resolve(lightMode: 0.0, contrast: .crisp)
        let darkHigh = ThemePalette.resolve(lightMode: 0.0, contrast: .high)

        XCTAssertLessThan(contrastRatio(darkStd.textSecondary, over: darkBg), contrastRatio(darkCrisp.textSecondary, over: darkBg))
        XCTAssertLessThan(contrastRatio(darkCrisp.textSecondary, over: darkBg), contrastRatio(darkHigh.textSecondary, over: darkBg))
        XCTAssertLessThan(contrastRatio(darkStd.textMuted, over: darkBg), contrastRatio(darkCrisp.textMuted, over: darkBg))
        XCTAssertLessThan(contrastRatio(darkCrisp.textMuted, over: darkBg), contrastRatio(darkHigh.textMuted, over: darkBg))
        XCTAssertLessThan(darkStd.hairlineColor.w, darkCrisp.hairlineColor.w)
        XCTAssertLessThan(darkCrisp.hairlineColor.w, darkHigh.hairlineColor.w)
        XCTAssertLessThan(darkStd.surfaceStepFill.w, darkCrisp.surfaceStepFill.w)
        XCTAssertLessThan(darkCrisp.surfaceStepFill.w, darkHigh.surfaceStepFill.w)
        XCTAssertGreaterThan(contrastRatio(darkHigh.textPrimary, over: darkBg), 14.0)
        XCTAssertGreaterThan(contrastRatio(darkHigh.warnAmber, over: darkBg), 7.0)
        XCTAssertGreaterThan(contrastRatio(darkHigh.goodGreen, over: darkBg), 7.0)

        // 3. Light Opal monotonic contrast stepping: Standard < Crisp < High
        let lightBg = SIMD3<Float>(0.955, 0.957, 0.965)
        let lightCrisp = ThemePalette.resolve(lightMode: 1.0, contrast: .crisp)
        let lightHigh = ThemePalette.resolve(lightMode: 1.0, contrast: .high)

        XCTAssertLessThan(contrastRatio(lightStd.textSecondary, over: lightBg), contrastRatio(lightCrisp.textSecondary, over: lightBg))
        XCTAssertLessThan(contrastRatio(lightCrisp.textSecondary, over: lightBg), contrastRatio(lightHigh.textSecondary, over: lightBg))
        XCTAssertLessThan(contrastRatio(lightStd.textMuted, over: lightBg), contrastRatio(lightCrisp.textMuted, over: lightBg))
        XCTAssertLessThan(contrastRatio(lightCrisp.textMuted, over: lightBg), contrastRatio(lightHigh.textMuted, over: lightBg))
        XCTAssertLessThan(lightStd.hairlineColor.w, lightCrisp.hairlineColor.w)
        XCTAssertLessThan(lightCrisp.hairlineColor.w, lightHigh.hairlineColor.w)
        XCTAssertLessThan(lightStd.surfaceStepFill.w, lightCrisp.surfaceStepFill.w)
        XCTAssertLessThan(lightCrisp.surfaceStepFill.w, lightHigh.surfaceStepFill.w)
        XCTAssertGreaterThan(contrastRatio(lightHigh.textPrimary, over: lightBg), 14.0)
        XCTAssertGreaterThan(contrastRatio(lightHigh.warnAmber, over: lightBg), 4.5)
        XCTAssertGreaterThan(contrastRatio(lightHigh.goodGreen, over: lightBg), 4.5)
        XCTAssertGreaterThan(contrastRatio(lightHigh.warnAmber, over: lightBg), contrastRatio(lightStd.warnAmber, over: lightBg))
        XCTAssertGreaterThan(contrastRatio(lightHigh.goodGreen, over: lightBg), contrastRatio(lightStd.goodGreen, over: lightBg))
    }

    func testPaletteContrastSettingsSearchAndAppPreferencesPersistence() throws {
        // 1. Searchable via ⌘F in SettingsSurfaceView under Appearance
        let rows = SettingsSurfaceView.filteredRows(category: .general, query: "contrast")
        XCTAssertTrue(rows.contains(where: { $0.id == .contrast && $0.category == .appearance }))

        let appearanceRows = SettingsSurfaceView.filteredRows(category: .appearance, query: "")
        XCTAssertTrue(appearanceRows.contains(where: { $0.id == .contrast }))

        // 2. Settings action persists cleanly through AppPreferences (zero AppKit!)
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-contrast-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let prefsURL = tmpDir.appendingPathComponent("preferences.json")

        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)
        controller.preferencesURL = prefsURL

        controller.handle(action: .settingsSurfaceAction(.setPaletteContrast(.high)))
        XCTAssertEqual(state.paletteContrast, .high)

        let reloaded = AppPreferences.load(from: prefsURL)
        XCTAssertEqual(reloaded.paletteContrast, .high)

        // Legacy preferences JSON without `paletteContrast` decodes cleanly as `.standard`
        let legacyDecoded = try JSONDecoder().decode(AppPreferences.self, from: Data("{\"lightMode\":true}".utf8))
        XCTAssertEqual(legacyDecoded.paletteContrast, .standard)
        XCTAssertEqual(legacyDecoded.lightMode, true)
    }

    // MARK: - Blind Codex Astra Audit Regressions (#1, #2, #5, #6, #7, #9, #10, #11, #12)

    func testCodexAstraRegressionsRepeatReturnStalePaletteFullscreenAndToastFade() throws {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        let controller = WorkspaceController(state: state)
        state.applyFlowSnapshot(makeSampleSnapshot())

        // #1 (P1): Key-repeat Return MUST NOT trigger CommandPalette selection or auto-submit GoalLauncherSheet!
        controller.commandPalette.open(state: state)
        controller.commandPalette.updateQuery("Draft onboarding polish", state: state)
        let repeatReturn = KeyEvent(keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r", isRepeat: true)
        let palRepeatRes = KeyEventRouter.route(event: repeatReturn, controller: controller, scene: nil)
        XCTAssertEqual(palRepeatRes, .handled(resetCaret: false), "Held repeat Return in CommandPalette must not execute selection")
        XCTAssertTrue(controller.commandPalette.isOpen)

        controller.commandPalette.close()
        controller.handle(action: .workSurfaceAction(.openGoalLauncherForWork(workId: "w-pend-003", createWorktree: true)))
        XCTAssertTrue(state.goalLauncherSheet.isOpen)
        let goalRepeatRes = KeyEventRouter.route(event: repeatReturn, controller: controller, scene: nil)
        XCTAssertEqual(goalRepeatRes, .handled(resetCaret: false), "Held repeat Return in GoalLauncherSheet must not auto-submit")
        let freshReturn = KeyEvent(keyCode: 36, characters: "\r", charactersIgnoringModifiers: "\r", isRepeat: false)
        let goalFreshRes = KeyEventRouter.route(event: freshReturn, controller: controller, scene: nil)
        XCTAssertEqual(goalFreshRes, .submitGoalLauncherSheet)
        controller.dismissActiveOverlay()

        // #6 (P2): Reopening a completed item with shippedAt/shippedBy provenance applies 0ms optimistic state WITHOUT a lossy Undo toast
        let shippedDone = FlowWorkItemModel(
            id: "w-shipped-1",
            projectName: "superspace",
            title: "Shipped via PR",
            status: "done",
            derivedState: "done",
            revision: 9,
            shippedAt: 1_760_000_000_000,
            shippedBy: "human_land"
        )
        let openChild = FlowWorkItemModel(
            id: "w-child-open",
            projectName: "superspace",
            parentId: "w-parent-arch",
            title: "Unfinished child task",
            status: "active",
            derivedState: "active",
            revision: 2
        )
        let parentWithChild = FlowWorkItemModel(
            id: "w-parent-arch",
            projectName: "superspace",
            title: "Parent task",
            status: "active",
            derivedState: "active",
            revision: 4,
            subItems: [openChild]
        )
        state.workShowDone = true
        state.applyFlowSnapshot(FlowSnapshotModel(generatedAt: 50_000, workItems: [shippedDone, parentWithChild]))

        controller.handle(action: .workSurfaceAction(.reopenWorkItem(workId: "w-shipped-1", expectedRevision: 9)))
        XCTAssertEqual(state.optimisticWorkOverridesById["w-shipped-1"]?.status, "active")
        XCTAssertNil(state.activeWorkUndoToast, "Reopening an item with shippedAt/shippedBy provenance must NOT offer lossy Undo toast")

        // #7 (P2): Optimistically archiving a parent promotes its non-archived unfinished children to top-level visibility
        state.elapsedTime += 2.0
        controller.handle(action: .workSurfaceAction(.archiveWorkItem(workId: "w-parent-arch", expectedRevision: 4)))
        let effItems = state.effectiveWorkItems(in: state.effectiveFlowSnapshot!)
        XCTAssertFalse(effItems.contains(where: { $0.id == "w-parent-arch" }))
        XCTAssertTrue(effItems.contains(where: { $0.id == "w-child-open" }), "Unfinished child must be promoted when parent is optimistically archived")

        // #10 (P2): Stale palette openWorkItem for a gone workId must NOT wedge activeWorkDetailId or J/K navigation
        controller.executePaletteCommand(.openWorkItem("w-nonexistent-stale"))
        XCTAssertNil(state.activeWorkDetailId, "Stale workId must not leave activeWorkDetailId wedged")
        XCTAssertTrue(controller.handleFlowKeyCommand(.nextItem))

        // #11 (P2): Fullscreen palette Work action activates `.flow`'s fullscreen slot index so Work & toast stay visible
        state.companionSlots = [.diffs, .flow]
        state.activeFullscreenSlotIndex = 0 // Currently viewing `.diffs` in Fullscreen Sky
        state.setFullscreen(true, immediate: true)
        controller.executePaletteCommand(.toggleWorkItemSnooze(workId: "w-child-open", snooze: true, expectedRevision: 2))
        XCTAssertEqual(state.activeFullscreenSlotIndex, 1, "Palette Work action must switch activeFullscreenSlotIndex to .flow")
        XCTAssertEqual(state.flowDisplayMode, .work)

        // #12 (P2): Decaying toast spring (`position <= 0.005`) must NOT flash back to full opacity during dismissal!
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let ctx = RenderContext(atlas: atlas, selection: NativeTextSelectionController())
        ctx.beginFrame(scale: 2.0, light: 0.0)
        state.workUndoToastSpring.snap(to: 0.004)
        FlowSurfaceView.render(
            ctx: ctx,
            state: state,
            rectPt: CGRect(x: 0, y: 0, width: 780, height: 640),
            isFullscreenSlot: true,
            expClamped: 1.0,
            alpha: 1.0
        )
        XCTAssertFalse(
            ctx.hitRegions.contains(where: { $0.action == .workSurfaceAction(.undoWorkMutation) }),
            "Toast at spring position 0.004 must stay faded out (never flash back to opacity 1.0)"
        )
    }

    func testCodexAstraRegressionsInFlightUndo409CleanupAndArchiveSnoozePreservation() throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-astra-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)
        let controller = WorkspaceController(state: state, client: client)
        state.companionSlots = [.flow]
        state.flowDisplayMode = .work

        // #2 (P1): Clicking Undo while forward mutation is in-flight, followed by forward 409, MUST clear ALL overrides and cancel queued Undo!
        let gate = DispatchSemaphore(value: 0)
        server.setHandler { method, path, _ in
            if method == "PATCH" && path.contains("/api/work/w-pend-003") {
                _ = gate.wait(timeout: .now() + 2.0)
                return (409, Data("{\"error\":\"Revision mismatch\"}".utf8))
            }
            return (200, Data("{\"generatedAt\":60000,\"workItems\":[]}".utf8))
        }
        state.applyFlowSnapshot(makeSampleSnapshot())
        controller.handle(action: .workSurfaceAction(.markWorkDone(workId: "w-pend-003", expectedRevision: 2)))
        XCTAssertEqual(state.activeWorkUndoToast?.forwardInFlight, true)

        // User clicks Undo BEFORE forward PATCH responds -> queues pending Undo + writes reverse optimistic override
        controller.handle(action: .workSurfaceAction(.undoWorkMutation))
        XCTAssertFalse(state.pendingWorkUndosByToastId.isEmpty)
        XCTAssertNotNil(state.optimisticWorkOverridesById["w-pend-003"])

        // Release forward 409 response -> must cancel queued Undo AND clear the Undo's optimistic override too!
        gate.signal()
        let expFail = expectation(description: "in-flight undo cancelled on 409")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { expFail.fulfill() }
        wait(for: [expFail], timeout: 2.0)

        XCTAssertNil(state.optimisticWorkOverridesById["w-pend-003"], "Failed forward call must clear ALL overrides for workId, including Undo override")
        XCTAssertTrue(state.pendingWorkUndosByToastId.isEmpty, "Failed forward call must cancel queued pending Undo")
        XCTAssertNil(state.activeWorkUndoToast)

        // #5 (P2): Archiving a snoozed work item and undoing Archive restores BOTH `archive: false` AND `snooze`!
        state.elapsedTime += 2.0
        let futureSnoozeMs = Date().timeIntervalSince1970 * 1000.0 + 1_200_000.0
        let snoozedItem = FlowWorkItemModel(
            id: "w-snoozed-arch",
            projectName: "superspace",
            title: "Snoozed item",
            status: "active",
            derivedState: "active",
            snoozedUntil: futureSnoozeMs,
            revision: 3
        )
        state.applyFlowSnapshot(FlowSnapshotModel(generatedAt: 70_000, workItems: [snoozedItem]))
        server.setHandler { method, path, _ in
            if method == "POST" && path.contains("/archive") {
                return (200, Data("{\"workItem\":{\"id\":\"w-snoozed-arch\",\"title\":\"Snoozed item\",\"revision\":4}}".utf8))
            }
            if method == "PATCH" && path.contains("/api/work/w-snoozed-arch") {
                return (200, Data("{\"workItem\":{\"id\":\"w-snoozed-arch\",\"title\":\"Snoozed item\",\"revision\":5}}".utf8))
            }
            return (200, Data("{\"generatedAt\":71000,\"workItems\":[]}".utf8))
        }

        controller.handle(action: .workSurfaceAction(.archiveWorkItem(workId: "w-snoozed-arch", expectedRevision: 3)))
        let expArch = expectation(description: "archive snoozed item settles")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { expArch.fulfill() }
        wait(for: [expArch], timeout: 2.0)

        controller.handle(action: .workSurfaceAction(.undoWorkMutation))
        let expUnarch = expectation(description: "unarchive restores snooze")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { expUnarch.fulfill() }
        wait(for: [expUnarch], timeout: 2.0)

        let patchReq = server.recordedRequests().first(where: { $0.method == "PATCH" && $0.path.contains("/api/work/w-snoozed-arch") })
        XCTAssertEqual(patchReq?.body["archive"] as? Bool, false)
        let snoozeObj = patchReq?.body["snooze"] as? [String: Any]
        let durationMs = snoozeObj?["durationMs"] as? Int ?? 0
        XCTAssertGreaterThan(durationMs, 60_000, "Undo Archive must restore the item's active snooze duration")
    }
}
