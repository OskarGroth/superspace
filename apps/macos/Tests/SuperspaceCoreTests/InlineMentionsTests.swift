import XCTest
import Foundation
import CoreGraphics
import Metal
import Darwin
import simd
@testable import SuperspaceCore

final class InlineMentionsTests: XCTestCase {
    private static let testHostURL = URL(string: "http://127.0.0.1:4317")!

    private static func makeSession(
        id: String,
        title: String,
        backend: String = "claude",
        status: String = "idle",
        cwd: String = "/Users/oskar/superspace",
        parent: String? = nil,
        reviewOf: String? = nil
    ) -> SessionItem {
        SessionItem(
            id: id,
            title: title,
            projectName: "superspace",
            cwd: cwd,
            backend: backend,
            status: status,
            attention: nil,
            outcome: nil,
            glance: nil,
            lastActivity: 1798373520000,
            pendingCount: 0,
            parent: parent,
            reviewOf: reviewOf
        )
    }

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

    // MARK: - 1. InlineMentionHelper Parsing & Autocomplete

    func testCanonicalCatalogAndLeadingMentionParser() throws {
        // Verify exact canonical 10-handle catalog matching PR 1
        let expectedHandles: [(String, String, String?)] = [
            ("@Claude", "claude", nil),
            ("@Opus", "claude", "opus"),
            ("@Sonnet", "claude", "sonnet"),
            ("@Codex", "codex", nil),
            ("@Astra", "codex", "astra"),
            ("@Sol", "codex", "sol"),
            ("@Gemini", "antigravity", nil),
            ("@Antigravity", "antigravity", nil),
            ("@Pro", "antigravity", "pro"),
            ("@Flash", "antigravity", "flash")
        ]
        XCTAssertEqual(InlineMentionHelper.catalog.count, expectedHandles.count)
        for (handle, backend, model) in expectedHandles {
            let spec = try XCTUnwrap(InlineMentionHelper.lookupHandle(handle), "Missing \(handle)")
            XCTAssertEqual(spec.backend, backend)
            XCTAssertEqual(spec.model, model)
        }

        // Single handle + case-insensitivity + optional punctuation separators
        let p1 = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Codex check auth.ts"))
        XCTAssertEqual(p1.targets.map(\.handle), ["@Codex"])
        XCTAssertEqual(p1.prompt, "check auth.ts")

        let p2 = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("  @cOdEx:   verify JWT expiry  "))
        XCTAssertEqual(p2.targets.map(\.handle), ["@Codex"])
        XCTAssertEqual(p2.prompt, "verify JWT expiry")

        let p3 = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@opus, review concurrency safety"))
        XCTAssertEqual(p3.targets.map(\.handle), ["@Opus"])
        XCTAssertEqual(p3.targets[0].backend, "claude")
        XCTAssertEqual(p3.targets[0].model, "opus")
        XCTAssertEqual(p3.prompt, "review concurrency safety")

        // Dual handles
        let dual = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Codex @Gemini compare these two approaches"))
        XCTAssertEqual(dual.targets.map(\.handle), ["@Codex", "@Gemini"])
        XCTAssertEqual(dual.targetHandlesLabel, "@Codex & @Gemini")
        XCTAssertEqual(dual.prompt, "compare these two approaches")

        let dualPunct = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Astra, @Pro: audit SQLite locking"))
        XCTAssertEqual(dualPunct.targets.map(\.handle), ["@Astra", "@Pro"])
        XCTAssertEqual(dualPunct.prompt, "audit SQLite locking")

        // Deduplication (case-insensitive & alias-equivalent)
        let dedup1 = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Codex @codex double-check this"))
        XCTAssertEqual(dedup1.targets.map(\.handle), ["@Codex"])
        XCTAssertEqual(dedup1.prompt, "double-check this")

        let dedupAlias = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Gemini @Antigravity inspect layout"))
        XCTAssertEqual(dedupAlias.targets.map(\.handle), ["@Gemini"])
        XCTAssertEqual(dedupAlias.prompt, "inspect layout")

        // 2-target cap
        let capped = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Codex @Gemini @Claude compare all"))
        XCTAssertEqual(capped.targets.map(\.handle), ["@Codex", "@Gemini"])
        XCTAssertEqual(capped.prompt, "compare all")

        // Mid-prompt unknown `@` preserved cleanly inside question
        let midUnknown = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Codex check @MainActor isolation in Foo.swift"))
        XCTAssertEqual(midUnknown.targets.map(\.handle), ["@Codex"])
        XCTAssertEqual(midUnknown.prompt, "check @MainActor isolation in Foo.swift")

        // Exact shared/mentions.ts parity: malformed 2nd token stops consuming handles & preserves rest as question!
        let malformedDot = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Codex @Gemini.com check"))
        XCTAssertEqual(malformedDot.targets.map(\.handle), ["@Codex"])
        XCTAssertEqual(malformedDot.prompt, "@Gemini.com check")

        let malformedHyphen = try XCTUnwrap(InlineMentionHelper.parseLeadingMentions("@Codex @Gemini-test compare"))
        XCTAssertEqual(malformedHyphen.targets.map(\.handle), ["@Codex"])
        XCTAssertEqual(malformedHyphen.prompt, "@Gemini-test compare")

        // Canonical catalog order matches shared/mentions.ts byte-for-byte
        XCTAssertEqual(
            InlineMentionHelper.catalog.map(\.handle),
            ["@Claude", "@Opus", "@Sonnet", "@Codex", "@Astra", "@Sol", "@Gemini", "@Antigravity", "@Pro", "@Flash"]
        )

        // Reject emails, mid-sentence, unknown handles, and bare handles
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("foo@codex.com hello"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("@codex.com hello"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("Can you ask @Codex about this?"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("Check @MainActor on this class"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("@MainActor func render() {}"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("@Codex"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("@Codex   "))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("@Codex:"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("@Codex @Gemini"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions("@Codex@Gemini hi"))
        XCTAssertNil(InlineMentionHelper.parseLeadingMentions(""))
    }

    func testMentionAutocompleteMatching() throws {
        // Bare `@` returns full catalog
        let bare = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@"))
        XCTAssertEqual(bare.query, "")
        XCTAssertEqual(bare.replaceRangeUTF16, 0..<1)
        XCTAssertEqual(bare.candidates.count, InlineMentionHelper.catalog.count)

        // Prefix + backend + description filtering matching shared/mentions.ts:124-180
        let co = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@co"))
        XCTAssertEqual(co.candidates.first?.handle, "@Codex")
        XCTAssertEqual(co.replaceRangeUTF16, 0..<3)

        let op = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@op"))
        XCTAssertEqual(op.candidates.map(\.handle), ["@Opus"])

        let ge = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@ge"))
        XCTAssertEqual(ge.candidates.first?.handle, "@Gemini")
        XCTAssertTrue(ge.candidates.contains(where: { $0.handle == "@Antigravity" }))

        let cMatch = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@c"))
        XCTAssertEqual(cMatch.candidates.first?.handle, "@Claude")
        XCTAssertTrue(cMatch.candidates.contains(where: { $0.handle == "@Codex" }))

        // Second handle autocomplete excludes first selected handle & matches canonical 1-char / description semantics
        let second = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@Codex @g"))
        XCTAssertEqual(second.existingTargets.map(\.handle), ["@Codex"])
        XCTAssertEqual(second.candidates.first?.handle, "@Gemini")
        XCTAssertTrue(second.candidates.contains(where: { $0.handle == "@Antigravity" }))
        XCTAssertEqual(second.replaceRangeUTF16, 7..<9)

        let secondAll = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@Codex @"))
        XCTAssertFalse(secondAll.candidates.contains(where: { $0.handle == "@Codex" }))

        // Multiline second query (`\s+` matches newline, matching shared/mentions.ts SECOND_QUERY_RE)
        let multilineSecond = try XCTUnwrap(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@Codex\n@ge"))
        XCTAssertEqual(multilineSecond.candidates.first?.handle, "@Gemini")

        // 2-target cap & duplicate-prefix: no 3rd handle popup (`@Codex @Gemini @` or `@Codex @Codex @`)
        XCTAssertNil(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@Codex @Gemini @"))
        XCTAssertNil(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@Codex @Codex @"))

        // Non-triggers: emails, mid-sentence, unknown query
        XCTAssertNil(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "foo@co"))
        XCTAssertNil(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "please ask @co"))
        XCTAssertNil(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@Codex check @Ma"))
        XCTAssertNil(InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: "@xyz"))
    }

    // MARK: - 2. Resilient Codable Decoding & Live Loopback HTTP Endpoints + 404 Degradation

    func testResilientCodableDecoding() throws {
        let json = """
        {
          "mentions": [
            {
              "id": "m-1",
              "parentSessionId": "sess-parent",
              "childSessionId": "sess-codex-1",
              "handle": "@Codex",
              "backend": "codex",
              "profile": "work",
              "model": "astra",
              "prompt": "check auth.ts for race conditions",
              "rawInput": "@Codex check auth.ts for race conditions",
              "replyToExcerpt": "Using mutex around token refresh",
              "status": "completed",
              "replyText": "Token refresh looks safe, except `refreshLock` is released before writing the cookie.",
              "error": null,
              "forwardedAt": 1798000010000,
              "createdAt": 1798000000000,
              "updatedAt": 1798000010000,
              "finishedAt": 1798000008000,
              "dismissedAt": null
            },
            {
              "id": "m-minimal"
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(InlineMentionsListResponseModel.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.mentions.count, 2)

        let full = decoded.mentions[0]
        XCTAssertEqual(full.id, "m-1")
        XCTAssertEqual(full.headerTitle, "@Codex · Astra")
        XCTAssertEqual(full.statusDisplayLabel, "Forwarded")
        XCTAssertTrue(full.isCompleted)
        XCTAssertTrue(full.isForwarded)
        XCTAssertEqual(full.profile, "work")
        XCTAssertEqual(full.replyToExcerpt, "Using mutex around token refresh")

        let minimal = decoded.mentions[1]
        XCTAssertEqual(minimal.id, "m-minimal")
        XCTAssertEqual(minimal.status, "running")
        XCTAssertTrue(minimal.isRunning)
        XCTAssertEqual(minimal.statusDisplayLabel, "Thinking…")
    }

    func testLiveLoopbackHTTPEndpointsSSEAnd404Degradation() async throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-mentions-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        state.sessions = [
            Self.makeSession(id: "sess-1", title: "Auth refactor", backend: "claude", status: "idle", cwd: "/repo")
        ]
        state.activeSessionId = "sess-1"
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)
        client._activeSessionId = "sess-1"
        let controller = WorkspaceController(state: state, client: client)

        // 1. GET /api/sessions/:id/mentions?includeDismissed=0
        server.setHandler { method, path, _ in
            if method == "GET" && path == "/api/sessions/sess-1/mentions?includeDismissed=0" {
                return (200, Data("""
                {"mentions":[{"id":"m-10","parentSessionId":"sess-1","childSessionId":"child-codex","handle":"@Codex","backend":"codex","prompt":"check auth.ts","rawInput":"@Codex check auth.ts","status":"completed","replyText":"Looks solid — add a nil check on line 42.","createdAt":1000,"updatedAt":2000}]}
                """.utf8))
            }
            return (404, Data("{\"error\":\"not found\"}".utf8))
        }
        let fetched = await client.fetchInlineMentions(sessionId: "sess-1")
        XCTAssertEqual(fetched?.count, 1)
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(state.visibleInlineMentions.map(\.id), ["m-10"])
        XCTAssertTrue(state.inlineMentionsSupported)

        // 2. POST /api/sessions/:id/mentions (via controller composer submission)
        server.setHandler { method, path, _ in
            if method == "POST" && path == "/api/sessions/sess-1/mentions" {
                return (200, Data("""
                {"mentions":[{"id":"m-11","parentSessionId":"sess-1","childSessionId":"child-gemini","handle":"@Gemini","backend":"antigravity","prompt":"compare diff","rawInput":"@Gemini compare diff","status":"running","createdAt":3000,"updatedAt":3000}]}
                """.utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        state.composerEditor.reset(text: "@Gemini compare diff")
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        XCTAssertTrue(state.composerEditor.isEmpty, "Composer must clear immediately on inline mention submit")
        XCTAssertTrue(
            state.visibleInlineMentions.contains(where: { $0.isOptimisticPlaceholder && $0.handle == "@Gemini" }),
            "Optimistic inline mention card must appear immediately"
        )
        try await Task.sleep(nanoseconds: 180_000_000)
        let createReq = try XCTUnwrap(server.recordedRequests().first(where: { $0.method == "POST" && $0.path == "/api/sessions/sess-1/mentions" }))
        XCTAssertEqual(createReq.body["text"] as? String, "@Gemini compare diff")
        XCTAssertNotNil(createReq.body["clientId"] as? String)
        XCTAssertTrue(state.visibleInlineMentions.contains(where: { $0.id == "m-11" }))
        XCTAssertFalse(state.visibleInlineMentions.contains(where: { $0.isOptimisticPlaceholder }))

        // 3. POST /api/sessions/:id/mentions/:mentionId/forward (including code:"parent_exited" 409 -> explicit allowResume: true with IDENTICAL deterministic clientId!)
        var forwardAttempts = 0
        var forwardClientIds: [String] = []
        server.setHandler { method, path, body in
            if method == "POST" && path == "/api/sessions/sess-1/mentions/m-10/forward" {
                forwardAttempts += 1
                if let cid = body["clientId"] as? String {
                    forwardClientIds.append(cid)
                }
                if (body["allowResume"] as? Bool) != true {
                    return (409, Data("{\"error\":\"Parent session is not running\",\"code\":\"parent_exited\"}".utf8))
                }
                return (200, Data("""
                {"mention":{"id":"m-10","parentSessionId":"sess-1","childSessionId":"child-codex","handle":"@Codex","backend":"codex","prompt":"check auth.ts","rawInput":"@Codex check auth.ts","status":"completed","replyText":"Looks solid — add a nil check on line 42.","forwardedAt":4000,"createdAt":1000,"updatedAt":4000},"delivered":true}
                """.utf8))
            }
            return (200, Data("{}".utf8))
        }
        controller.handle(action: .inlineMentionAction(.forward(mentionId: "m-10", allowResume: false)))
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(forwardAttempts, 1)
        XCTAssertTrue(state.inlineMentionNeedsResumeIds.contains("m-10"))

        controller.handle(action: .inlineMentionAction(.forward(mentionId: "m-10", allowResume: true)))
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(forwardAttempts, 2)
        XCTAssertEqual(forwardClientIds.count, 2)
        XCTAssertEqual(forwardClientIds[0], forwardClientIds[1], "Forward retries MUST reuse identical deterministic clientId")
        XCTAssertEqual(forwardClientIds[0], InlineMentionHelper.forwardClientId(for: "m-10"))
        XCTAssertFalse(state.inlineMentionNeedsResumeIds.contains("m-10"))
        XCTAssertTrue(state.visibleInlineMentions.first(where: { $0.id == "m-10" })?.isForwarded == true)

        // 4. POST /api/sessions/:id/mentions/:mentionId/dismiss (failure rollback + reconciliation, then success)
        var reconcileGetCount = 0
        server.setHandler { method, path, _ in
            if method == "POST" && path == "/api/sessions/sess-1/mentions/m-11/dismiss" {
                return (500, Data("{\"error\":\"Database busy\"}".utf8))
            }
            if method == "GET" && path == "/api/sessions/sess-1/mentions?includeDismissed=0" {
                reconcileGetCount += 1
                return (200, Data("""
                {"mentions":[{"id":"m-11","parentSessionId":"sess-1","childSessionId":"c-11","handle":"@Gemini","backend":"antigravity","prompt":"check both","rawInput":"@Codex @Gemini check both","status":"completed","replyText":"Still on server","createdAt":3000,"updatedAt":3001}]}
                """.utf8))
            }
            return (200, Data("{}".utf8))
        }
        controller.handle(action: .inlineMentionAction(.dismiss(mentionId: "m-11")))
        XCTAssertFalse(state.visibleInlineMentions.contains(where: { $0.id == "m-11" }), "Optimistic dismiss hides card immediately")
        try await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertTrue(state.visibleInlineMentions.contains(where: { $0.id == "m-11" }), "Failed dismiss must rollback optimistic removal")
        XCTAssertEqual(state.inlineMentionErrorsById["m-11"], "Database busy")
        XCTAssertGreaterThanOrEqual(reconcileGetCount, 1, "Failed dismiss must trigger reconciliation GET")

        server.setHandler { method, path, _ in
            if method == "POST" && path == "/api/sessions/sess-1/mentions/m-11/dismiss" {
                return (200, Data("{\"mention\":{\"id\":\"m-11\",\"status\":\"dismissed\",\"dismissedAt\":5000}}".utf8))
            }
            return (200, Data("{}".utf8))
        }
        controller.handle(action: .inlineMentionAction(.dismiss(mentionId: "m-11")))
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertFalse(state.visibleInlineMentions.contains(where: { $0.id == "m-11" }))

        // 5. SSE `mentions_updated` debounced refresh (fires for active session, ignores other session)
        server.setHandler { method, path, _ in
            if method == "GET" && path == "/api/sessions/sess-1/mentions?includeDismissed=0" {
                return (200, Data("""
                {"mentions":[{"id":"m-sse","parentSessionId":"sess-1","childSessionId":"c-sse","handle":"@Opus","backend":"claude","model":"opus","prompt":"sse test","rawInput":"@Opus sse test","status":"completed","replyText":"Updated via SSE.","createdAt":6000,"updatedAt":6000}]}
                """.utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        client.handleListEvent(name: "mentions_updated", payload: "{\"type\":\"mentions_updated\",\"sessionId\":\"other-sess\"}")
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertTrue(server.recordedRequests().isEmpty, "SSE for a different session must NOT fetch")

        client.handleListEvent(name: "mentions_updated", payload: "{\"type\":\"mentions_updated\",\"sessionId\":\"sess-1\",\"mentionId\":\"m-sse\"}")
        try await Task.sleep(nanoseconds: 240_000_000)
        XCTAssertTrue(state.visibleInlineMentions.contains(where: { $0.id == "m-sse" }))

        // 5b. P2 #11: SSE burst arriving mid-GET must NOT cancel the in-flight GET and must trigger a trailing refresh
        var sseBurstGetCount = 0
        server.setHandler { method, path, _ in
            if method == "GET" && path == "/api/sessions/sess-1/mentions?includeDismissed=0" {
                sseBurstGetCount += 1
                if sseBurstGetCount == 1 {
                    usleep(180_000)
                    return (200, Data("""
                    {"mentions":[{"id":"m-sse-1","parentSessionId":"sess-1","childSessionId":"c-s1","handle":"@Codex","backend":"codex","prompt":"burst","rawInput":"@Codex burst","status":"running","createdAt":7000,"updatedAt":7000}]}
                    """.utf8))
                }
                return (200, Data("""
                {"mentions":[{"id":"m-sse-1","parentSessionId":"sess-1","childSessionId":"c-s1","handle":"@Codex","backend":"codex","prompt":"burst","rawInput":"@Codex burst","status":"completed","replyText":"Trailing refresh landed.","createdAt":7000,"updatedAt":7100}]}
                """.utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        client.handleListEvent(name: "mentions_updated", payload: "{\"type\":\"mentions_updated\",\"sessionId\":\"sess-1\"}")
        // Wait for debounce (90ms) to launch first GET, then fire burst while first GET is mid-flight
        try await Task.sleep(nanoseconds: 140_000_000)
        client.handleListEvent(name: "mentions_updated", payload: "{\"type\":\"mentions_updated\",\"sessionId\":\"sess-1\"}")
        client.handleListEvent(name: "mentions_updated", payload: "{\"type\":\"mentions_updated\",\"sessionId\":\"sess-1\"}")
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(sseBurstGetCount, 2, "Burst during in-flight GET must let GET #1 complete and run 1 trailing refresh")
        XCTAssertEqual(state.visibleInlineMentions.first(where: { $0.id == "m-sse-1" })?.replyText, "Trailing refresh landed.")

        // 6. Silent 404 degradation on older hosts
        server.setHandler { _, _, _ in
            return (404, Data("{\"error\":\"Not found\"}".utf8))
        }
        _ = await client.fetchInlineMentions(sessionId: "sess-1")
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertFalse(state.inlineMentionsSupported)
        XCTAssertFalse(state.inlineMentionsLoading)
        XCTAssertNil(state.liveError, "404 degradation must be completely silent")
    }

    // MARK: - 3. KeyEventRouter Gating & Bypass Lifecycle

    func testKeyEventRouterStrictGatingAndBypassLifecycle() throws {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        state.sessions = [
            Self.makeSession(id: "sess-a", title: "Main thread", backend: "claude", status: "idle", cwd: "/repo"),
            Self.makeSession(id: "sess-review", title: "Blind audit", backend: "codex", status: "idle", cwd: "/repo", reviewOf: "sess-a")
        ]
        state.activeSessionId = "sess-a"
        let controller = WorkspaceController(state: state)

        // Focus composer and type `@c` -> popup visible
        controller.setFocus(.composer)
        state.composerEditor.reset(text: "@c")
        XCTAssertTrue(state.isMentionPopupVisible)
        XCTAssertEqual(state.mentionPopupSelectedIndex, 0)

        // Down arrow moves selection
        let downEv = KeyEvent(keyCode: KeyEventRouter.keyDown)
        XCTAssertEqual(KeyEventRouter.route(event: downEv, controller: controller, scene: nil), .handled(resetCaret: false))
        XCTAssertEqual(state.mentionPopupSelectedIndex, 1)

        // Up arrow moves back
        let upEv = KeyEvent(keyCode: KeyEventRouter.keyUp)
        XCTAssertEqual(KeyEventRouter.route(event: upEv, controller: controller, scene: nil), .handled(resetCaret: false))
        XCTAssertEqual(state.mentionPopupSelectedIndex, 0)

        // ⌘K MUST NOT be hijacked by mention popup!
        let cmdK = KeyEvent(keyCode: 40, characters: "k", charactersIgnoringModifiers: "k", modifiers: .command)
        XCTAssertEqual(KeyEventRouter.route(event: cmdK, controller: controller, scene: nil), .handled(resetCaret: true))
        XCTAssertTrue(controller.commandPalette.isOpen)
        controller.dismissActiveOverlay()
        controller.setFocus(.composer)

        // Escape dismisses popup WITHOUT clearing composer text and WITHOUT blurring composer
        let escEv = KeyEvent(keyCode: KeyEventRouter.keyEscape)
        XCTAssertEqual(KeyEventRouter.route(event: escEv, controller: controller, scene: nil), .handled(resetCaret: false))
        XCTAssertFalse(state.isMentionPopupVisible)
        XCTAssertEqual(state.composerEditor.text, "@c")
        XCTAssertEqual(state.focusTarget, .composer)

        // Editing text re-opens popup, Tab accepts selected handle
        state.composerEditor.insertText("o")
        XCTAssertEqual(state.composerEditor.text, "@co")
        XCTAssertTrue(state.isMentionPopupVisible)
        let tabEv = KeyEvent(keyCode: KeyEventRouter.keyTab)
        XCTAssertEqual(KeyEventRouter.route(event: tabEv, controller: controller, scene: nil), .handled(resetCaret: true))
        XCTAssertEqual(state.composerEditor.text, "@Codex ")
        XCTAssertFalse(state.isMentionPopupVisible)

        // Return accepts second handle
        state.composerEditor.insertText("@ge")
        XCTAssertTrue(state.isMentionPopupVisible)
        let retEv = KeyEvent(keyCode: KeyEventRouter.keyReturn)
        XCTAssertEqual(KeyEventRouter.route(event: retEv, controller: controller, scene: nil), .handled(resetCaret: true))
        XCTAssertEqual(state.composerEditor.text, "@Codex @Gemini ")
        XCTAssertFalse(state.isMentionPopupVisible)

        // Shift+Return inserts newline normally (never hijacked)
        let shiftRet = KeyEvent(keyCode: KeyEventRouter.keyReturn, modifiers: .shift)
        XCTAssertEqual(KeyEventRouter.route(event: shiftRet, controller: controller, scene: nil), .handled(resetCaret: true))
        XCTAssertTrue(state.composerEditor.text.contains("\n"))

        // Read-only `reviewOf` session NEVER activates mention popup or whisper parse
        state.activeSessionId = "sess-review"
        controller.setFocus(.composer)
        state.composerEditor.reset(text: "@co")
        XCTAssertFalse(state.isMentionPopupVisible)
        state.composerEditor.reset(text: "@Codex check this")
        XCTAssertNil(state.activeLeadingMentionParse)

        // Bypass toggle resets automatically when composer clears or session switches
        state.activeSessionId = "sess-a"
        state.composerEditor.reset(text: "@Codex check this")
        controller.handle(action: .inlineMentionAction(.toggleBypass))
        XCTAssertTrue(state.mentionBypassActive)
        state.composerEditor.clear()
        XCTAssertFalse(state.mentionBypassActive, "Clearing composer must reset bypass toggle")

        state.composerEditor.reset(text: "@Codex check this")
        controller.handle(action: .inlineMentionAction(.toggleBypass))
        XCTAssertTrue(state.mentionBypassActive)
        state.activeSessionId = "sess-review"
        XCTAssertFalse(state.mentionBypassActive, "Switching sessions must reset bypass toggle")

        // When focusTarget != .composer (e.g. Flow), arrows are NEVER hijacked by mention popup
        state.activeSessionId = "sess-a"
        state.composerEditor.reset(text: "@co")
        controller.setFocus(.none)
        XCTAssertFalse(state.isMentionPopupVisible)
    }

    // MARK: - 4. Stale-Fetch, Terminal Anti-Regression & Dismiss Invariants

    func testStaleFetchAndAntiRegressionInvariants() {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        state.activeSessionId = "sess-1"

        let completedForwarded = InlineMentionRecordModel(
            id: "m-1",
            parentSessionId: "sess-1",
            childSessionId: "c-1",
            handle: "@Codex",
            backend: "codex",
            prompt: "audit",
            rawInput: "@Codex audit",
            status: "completed",
            replyText: "All good.",
            forwardedAt: 5000,
            createdAt: 1000,
            updatedAt: 5000,
            finishedAt: 4000
        )
        XCTAssertTrue(state.applyFetchedInlineMentions([completedForwarded], sessionId: "sess-1", fetchGen: 5))
        XCTAssertEqual(state.visibleInlineMentions.count, 1)

        // Older fetchGen is rejected outright
        XCTAssertFalse(state.applyFetchedInlineMentions([], sessionId: "sess-1", fetchGen: 4))
        XCTAssertEqual(state.visibleInlineMentions.count, 1)

        // Wrong session is rejected outright
        XCTAssertFalse(state.applyFetchedInlineMentions([], sessionId: "sess-other", fetchGen: 9))
        XCTAssertEqual(state.visibleInlineMentions.count, 1)

        // Newer fetch carrying stale `running` state must NOT regress terminal completed mention
        let staleRunning = InlineMentionRecordModel(
            id: "m-1",
            parentSessionId: "sess-1",
            childSessionId: "c-1",
            handle: "@Codex",
            backend: "codex",
            prompt: "audit",
            rawInput: "@Codex audit",
            status: "running",
            createdAt: 1000,
            updatedAt: 2000
        )
        XCTAssertTrue(state.applyFetchedInlineMentions([staleRunning], sessionId: "sess-1", fetchGen: 6))
        XCTAssertEqual(state.visibleInlineMentions.first?.status, "completed")
        XCTAssertTrue(state.visibleInlineMentions.first?.isForwarded == true)

        // Optimistically dismissed mention is NEVER resurrected by subsequent fetches
        state.inlineMentionDismissedIds.insert("m-1")
        XCTAssertTrue(state.applyFetchedInlineMentions([completedForwarded], sessionId: "sess-1", fetchGen: 7))
        XCTAssertTrue(state.visibleInlineMentions.isEmpty, "Dismissed mention must never be resurrected")
    }

    // MARK: - 5. WCAG AA Composited Contrast (>= 4.5:1) & iPhone >= 44pt Touch Targets

    private static func srgbToLinear(_ c: Double) -> Double {
        c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
    }

    private static func relativeLuminance(_ rgb: SIMD3<Double>) -> Double {
        0.2126 * srgbToLinear(rgb.x) + 0.7152 * srgbToLinear(rgb.y) + 0.0722 * srgbToLinear(rgb.z)
    }

    private static func composite(_ fg: SIMD4<Float>, over bg: SIMD3<Double>) -> SIMD3<Double> {
        let a = Double(max(0, min(1, fg.w)))
        return SIMD3<Double>(
            Double(fg.x) * a + bg.x * (1.0 - a),
            Double(fg.y) * a + bg.y * (1.0 - a),
            Double(fg.z) * a + bg.z * (1.0 - a)
        )
    }

    private static func contrastRatio(_ fg: SIMD4<Float>, over bg: SIMD3<Double>) -> Double {
        let comp = composite(fg, over: bg)
        let l1 = relativeLuminance(comp)
        let l2 = relativeLuminance(bg)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    func testCompositedWCAGAAContrastDarkObsidianAndLightOpal() {
        let darkCanvas = SIMD3<Double>(0.04, 0.042, 0.05)
        let lightCanvas = SIMD3<Double>(0.965, 0.968, 0.978)

        for (name, lightVal, baseCanvas) in [("Dark Obsidian", Float(0.0), darkCanvas), ("Light Opal", Float(1.0), lightCanvas)] {
            let mPal = InlineMentionVisualPalette.resolve(light: lightVal)
            let pal = ThemePalette.resolve(lightMode: lightVal)
            let cardBg = Self.composite(mPal.cardFill, over: baseCanvas)
            let btnBg = Self.composite(mPal.buttonFill, over: cardBg)
            let chipBg = Self.composite(mPal.chipFill, over: baseCanvas)
            let glassBg = Self.composite(pal.glassFill, over: baseCanvas)

            for (bgName, bg) in [("card", cardBg), ("button", btnBg), ("chip", chipBg), ("glass", glassBg)] {
                XCTAssertGreaterThanOrEqual(Self.contrastRatio(mPal.primaryInk, over: bg), 4.5, "\(name) primaryInk over \(bgName)")
                XCTAssertGreaterThanOrEqual(Self.contrastRatio(mPal.secondaryInk, over: bg), 4.5, "\(name) secondaryInk over \(bgName)")
                XCTAssertGreaterThanOrEqual(Self.contrastRatio(mPal.mutedInk, over: bg), 4.5, "\(name) mutedInk over \(bgName)")
                XCTAssertGreaterThanOrEqual(Self.contrastRatio(mPal.goodInk, over: bg), 4.5, "\(name) goodInk over \(bgName)")
                XCTAssertGreaterThanOrEqual(Self.contrastRatio(mPal.badInk, over: bg), 4.5, "\(name) badInk over \(bgName)")
                XCTAssertGreaterThanOrEqual(Self.contrastRatio(mPal.linkInk, over: bg), 4.5, "\(name) linkInk over \(bgName)")
            }
        }
    }

    // MARK: - 5B. Regression Suite for P0, All 5 P1s, and Key P2s

    func testP0ApprovalCardNeverOverlapsWhisperChipAndBackdropsConsumeClicks() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let virtualizer = ChatVirtualizer()
        let imageCache = ChatImageTextureCache(device: device)
        let ctx = RenderContext(atlas: atlas, selection: selection)

        // Scenario 1: Whisper chip + Pending Approval Card simultaneously visible
        let state = makePopulatedVisualState(lightMode: false, composerMode: .whisperChip)
        state.pendingRequests = [
            PendingRequestModel(
                requestId: "req-allow-1",
                kind: "permission",
                toolName: "Bash",
                description: "Run swift test",
                revision: "1",
                inputSummary: "swift test"
            )
        ]
        let scene = SceneBuilder.build(
            ctx: ctx,
            state: state,
            chatVirtualizer: virtualizer,
            commandPalette: CommandPaletteController(),
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            imageCache: imageCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 1180,
            windowH: 840,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        let approvalRect = try XCTUnwrap(scene.approvalCardRectPt, "Approval card must render")
        let whisperRect = try XCTUnwrap(scene.mentionWhisperRectPt, "Whisper chip must render")
        XCTAssertLessThanOrEqual(approvalRect.maxY, whisperRect.minY + 0.5, "Approval card must sit strictly ABOVE whisper chip with ZERO overlap!")
        XCTAssertFalse(approvalRect.intersects(whisperRect), "Approval card and whisper chip must never intersect")

        // Clicking left body of whisper chip hits `.consumeBackdrop`, NEVER falling through to any underlying control!
        let whisperLeftPt = CGPoint(x: whisperRect.minX + 24, y: whisperRect.midY)
        let whisperTopHit = try XCTUnwrap(scene.topHitRegion(at: whisperLeftPt, enabledOnly: true))
        XCTAssertEqual(whisperTopHit.action, .inlineMentionAction(.consumeBackdrop))

        // Scenario 2: Autocomplete popup shell outer padding consumes clicks & has dedicated `.popover` AX container
        let popState = makePopulatedVisualState(lightMode: false, composerMode: .autocompletePopup)
        let popScene = SceneBuilder.build(
            ctx: ctx,
            state: popState,
            chatVirtualizer: virtualizer,
            commandPalette: CommandPaletteController(),
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            imageCache: imageCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 1180,
            windowH: 840,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        let popRect = try XCTUnwrap(popScene.mentionPopupRectPt, "Autocomplete popup must render")
        let outerPadPt = CGPoint(x: popRect.minX + 2, y: popRect.minY + 2)
        let padHit = try XCTUnwrap(popScene.topHitRegion(at: outerPadPt, enabledOnly: true))
        XCTAssertEqual(padHit.action, .inlineMentionAction(.consumeBackdrop), "Popup outer padding must consume clicks")
        XCTAssertTrue(
            popScene.accessibilitySnapshot.containers.contains(where: { $0.region == .popover && $0.id == "container:popover:mention-autocomplete" }),
            "Autocomplete popup must register a dedicated .popover AX container"
        )
    }

    func testP1DraftPreservationSessionScoped404ExactSessionFailClosedAndMutationRace() async throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-mentions-p1-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        state.sessions = [
            Self.makeSession(id: "sess-a", title: "Alpha", backend: "claude", status: "idle"),
            Self.makeSession(id: "sess-b", title: "Beta", backend: "claude", status: "idle")
        ]
        state.activeSessionId = "sess-a"
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)
        client._activeSessionId = "sess-a"
        let controller = WorkspaceController(state: state, client: client)

        // P1 #4: Missing exact session metadata fails closed for eligibility/autocomplete AND blocks silent reroute to parent!
        state.activeSessionId = "sess-unloaded-review-child"
        XCTAssertFalse(state.exactActiveSessionEligibleForMentions, "Missing exact session record must fail closed")
        state.focusTarget = .composer
        state.composerEditor.reset(text: "@Codex check")
        XCTAssertNil(state.activeMentionAutocomplete, "Missing exact session metadata must suppress autocomplete")
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention(), "Explicit @Model with missing metadata must block instead of silently rerouting to parent")
        XCTAssertEqual(state.composerEditor.text, "@Codex check", "Blocked submission must preserve user draft")

        // Restore valid active session `sess-a`
        state.activeSessionId = "sess-a"
        client._activeSessionId = "sess-a"

        // P1 #2: 409 busy restores draft automatically when composer still empty on same session
        server.setHandler { method, path, _ in
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                return (409, Data("{\"error\":\"Busy turn in progress\"}".utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        state.composerEditor.setText("@Codex audit auth.ts", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(state.composerEditor.text, "@Codex audit auth.ts", "409 busy must restore user draft automatically")

        // P1 #2b: When user switches sessions mid-flight, failure stores session-scoped failed draft (never leaking onto sess-b!) and Retry reuses exact clientId!
        var seenPostClientIds: [String] = []
        server.setHandler { method, path, body in
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                if let cid = body["clientId"] as? String { seenPostClientIds.append(cid) }
                if seenPostClientIds.count == 1 {
                    Thread.sleep(forTimeInterval: 0.12)
                    return (409, Data("{\"error\":\"Busy turn\"}".utf8))
                }
                return (200, Data("{\"mentions\":[{\"id\":\"m-retry-ok\",\"parentSessionId\":\"sess-a\",\"childSessionId\":\"c-1\",\"handle\":\"@Codex\",\"backend\":\"codex\",\"prompt\":\"audit auth.ts\",\"rawInput\":\"@Codex audit auth.ts\",\"status\":\"running\",\"createdAt\":1000,\"updatedAt\":1000}]}".utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        state.composerEditor.setText("@Codex audit auth.ts", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        state.activeSessionId = "sess-b"
        state.composerStatusNote = nil
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(state.composerStatusNote, "Error from sess-a must NEVER leak onto sess-b")
        XCTAssertNotNil(state.failedMentionDraftsBySession["sess-a"]?.first)
        state.activeSessionId = "sess-a"
        controller.handle(action: .inlineMentionAction(.retryFailedDraft))
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(seenPostClientIds.count, 2)
        XCTAssertEqual(seenPostClientIds[0], seenPostClientIds[1], "Retry of failed draft must reuse identical stable clientId")

        // P1 #3: Session-specific 404 ("Session not found") MUST NOT disable global `inlineMentionsSupported`!
        server.setHandler { _, _, _ in
            return (404, Data("{\"error\":\"Session not found\"}".utf8))
        }
        _ = await client.fetchInlineMentions(sessionId: "sess-a")
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(state.inlineMentionsSupported, "Session-specific 404 must NEVER disable inline mentions globally")

        // P1 #3b: Stale unknown-route 404 from sess-a arriving AFTER switching to sess-b MUST NOT disable global `inlineMentionsSupported`!
        server.setHandler { _, path, _ in
            if path.contains("sess-a") {
                Thread.sleep(forTimeInterval: 0.14)
                return (404, Data("{\"error\":\"Not found\"}".utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        async let slow404 = client.fetchInlineMentions(sessionId: "sess-a")
        try await Task.sleep(nanoseconds: 30_000_000)
        client.sessionSelectionGen &+= 1
        client._activeSessionId = "sess-b"
        state.activeSessionId = "sess-b"
        _ = await slow404
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(state.inlineMentionsSupported, "Stale 404 from previous session selection must NEVER disable mentions")

        // P2 #8: Older GET captured BEFORE a POST mutation MUST NOT overwrite/drop the newly created card!
        state.activeSessionId = "sess-a"
        client._activeSessionId = "sess-a"
        state.inlineMentions = []
        server.setHandler { method, path, _ in
            if method == "GET" && path.hasPrefix("/api/sessions/sess-a/mentions") {
                Thread.sleep(forTimeInterval: 0.16)
                return (200, Data("{\"mentions\":[]}".utf8))
            }
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                return (200, Data("{\"mentions\":[{\"id\":\"m-new-card\",\"parentSessionId\":\"sess-a\",\"childSessionId\":\"c-2\",\"handle\":\"@Gemini\",\"backend\":\"antigravity\",\"prompt\":\"hi\",\"rawInput\":\"@Gemini hi\",\"status\":\"running\",\"createdAt\":9000,\"updatedAt\":9000}]}".utf8))
            }
            return (200, Data("{}".utf8))
        }
        async let slowEmptyGet = client.fetchInlineMentions(sessionId: "sess-a")
        try await Task.sleep(nanoseconds: 30_000_000)
        _ = await client.createInlineMention(sessionId: "sess-a", text: "@Gemini hi", clientId: "cid-race")
        _ = await slowEmptyGet
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertTrue(state.visibleInlineMentions.contains(where: { $0.id == "m-new-card" }), "Older GET must NEVER drop a newly created card!")

        // P2 #10: Dismissing an optimistic placeholder auto-dismisses the server record once POST resolves!
        var dismissedServerIds: [String] = []
        server.setHandler { method, path, _ in
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                Thread.sleep(forTimeInterval: 0.12)
                return (200, Data("{\"mentions\":[{\"id\":\"m-opt-cancel\",\"parentSessionId\":\"sess-a\",\"childSessionId\":\"c-3\",\"handle\":\"@Codex\",\"backend\":\"codex\",\"prompt\":\"cancel me\",\"rawInput\":\"@Codex cancel me\",\"status\":\"running\",\"createdAt\":9500,\"updatedAt\":9500}]}".utf8))
            }
            if method == "POST" && path == "/api/sessions/sess-a/mentions/m-opt-cancel/dismiss" {
                dismissedServerIds.append("m-opt-cancel")
                return (200, Data("{\"mention\":{\"id\":\"m-opt-cancel\",\"status\":\"dismissed\",\"dismissedAt\":9600}}".utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        state.composerEditor.setText("@Codex cancel me", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        let optCard = try XCTUnwrap(state.visibleInlineMentions.first(where: { $0.isOptimisticPlaceholder }))
        controller.handle(action: .inlineMentionAction(.dismiss(mentionId: optCard.id)))
        try await Task.sleep(nanoseconds: 280_000_000)
        XCTAssertEqual(dismissedServerIds, ["m-opt-cancel"], "Dismissing optimistic placeholder must auto-dismiss confirmed server mention")
        XCTAssertFalse(state.visibleInlineMentions.contains(where: { $0.id == "m-opt-cancel" }))
    }

    func testP2AmbientGatingLandscapeTouchTargetsOverflowIndicatorAndVoiceOverAnnouncement() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let virtualizer = ChatVirtualizer()
        let imageCache = ChatImageTextureCache(device: device)
        let ctx = RenderContext(atlas: atlas, selection: selection)

        // P2 #13: Tucked ambient mode MUST NOT report effectively visible or intercept arrow/Tab/Escape keys!
        let ambState = makePopulatedVisualState(lightMode: false, composerMode: .autocompletePopup)
        ambState.presentationMode = .osPlane
        ambState.spaceSummonSpring.snap(to: 0)
        let ambCtrl = WorkspaceController(state: ambState)
        XCTAssertFalse(ambState.isMentionPopupEffectivelyVisible, "Tucked ambient mode must suppress mention popup")
        XCTAssertEqual(ambState.mentionPopupSelectedIndex, 0)
        let _ = KeyEventRouter.route(event: KeyEvent(keyCode: KeyEventRouter.keyDown), controller: ambCtrl, scene: nil)
        XCTAssertEqual(ambState.mentionPopupSelectedIndex, 0, "Arrows must NOT step hidden mention popup in ambient mode")

        // P2 #15 & #16: iPhone LANDSCAPE (844x390, isTouchInteraction=true) preserves >= 44pt targets & scrollable popup!
        let landState = makePopulatedVisualState(lightMode: false, composerMode: .autocompletePopup)
        landState.isTouchInteraction = true
        landState.supportsLocalDesktopPreviews = false
        let landScene = SceneBuilder.build(
            ctx: ctx,
            state: landState,
            chatVirtualizer: virtualizer,
            commandPalette: CommandPaletteController(),
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            imageCache: imageCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 844,
            windowH: 390,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        XCTAssertGreaterThan(landState.mentionPopupMaxScrollY, 0.5, "10 candidates on iPhone landscape must be scrollable")
        let landPopupHits = landScene.hitRegions.filter {
            if case .inlineMentionAction(.selectAutocomplete) = $0.action { return true }
            return false
        }
        XCTAssertFalse(landPopupHits.isEmpty)
        for hit in landPopupHits {
            XCTAssertGreaterThanOrEqual(hit.rectPt.height, 43.9, "iPhone landscape autocomplete rows must stay >= 44pt")
        }

        // P2 #17: 50-line reply triggers `replyWasTruncated == true` overflow notice
        let longReply = (1...50).map { "- Line \($0) of detailed security audit output." }.joined(separator: "\n")
        let longMention = InlineMentionRecordModel(
            id: "m-long",
            parentSessionId: "sess-claude-main",
            childSessionId: "sess-codex-child",
            handle: "@Codex",
            backend: "codex",
            prompt: "full audit",
            rawInput: "@Codex full audit",
            status: "completed",
            replyText: longReply,
            createdAt: 1000,
            updatedAt: 2000
        )
        let v = ChatVirtualizer()
        v.update(
            entries: [],
            livePartialText: nil,
            maxWidthPt: 420,
            atlas: atlas,
            sessionId: "sess-claude-main",
            inlineMentions: [longMention]
        )
        let resolved = v.resolveVisibleBlocks(viewportHeight: 900, scrollYFromBottom: 0)
        let cardBlock = try XCTUnwrap(resolved.blocks.first(where: {
            if case .inlineMention = $0.kind { return true }
            return false
        }))
        if case .inlineMention(let data) = cardBlock.kind {
            XCTAssertTrue(data.replyWasTruncated, "50-line reply must flag replyWasTruncated so overflow notice renders")
        } else {
            XCTFail("Expected inlineMention block")
        }

        // P2 #18: VoiceOver completion & failure announcements fire on running -> completed/failed transitions
        var announcements: [String] = []
        let voState = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        voState.activeSessionId = "sess-1"
        voState.onVoiceOverAnnouncement = { announcements.append($0) }
        let runningM = InlineMentionRecordModel(id: "m-vo", parentSessionId: "sess-1", handle: "@Codex", backend: "codex", status: "running", createdAt: 100, updatedAt: 100)
        voState.upsertInlineMentionIfFresh(runningM)
        XCTAssertTrue(announcements.isEmpty)
        let doneM = InlineMentionRecordModel(id: "m-vo", parentSessionId: "sess-1", handle: "@Codex", backend: "codex", status: "completed", replyText: "Done!", createdAt: 100, updatedAt: 200)
        voState.upsertInlineMentionIfFresh(doneM)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertTrue(announcements[0].contains("@Codex"))
    }

    // MARK: - 5B. Pass-2 Codex Astra Review Regressions (P0 #1, P1 #3-#6, P2 #7-#13)

    func testPass2P0ApprovalOcclusionAXCooldownAndTightLandscapeViewport() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let virtualizer = ChatVirtualizer()
        let imageCache = ChatImageTextureCache(device: device)
        let ctx = RenderContext(atlas: atlas, selection: selection)

        // P0 #1a: When autocomplete popup overlaps an active approval card, NO approval hit region or approval
        // AX static text may intersect `mentionPopupRectPt`, and pointer hit-testing inside the popup NEVER resolves approval!
        let popState = makePopulatedVisualState(lightMode: false, composerMode: .autocompletePopup)
        popState.pendingRequests = [
            PendingRequestModel(
                requestId: "req-occlude-1",
                kind: "permission",
                toolName: "Bash",
                description: "Run migration script",
                revision: "1",
                inputSummary: "npm run migrate"
            )
        ]
        let popScene = SceneBuilder.build(
            ctx: ctx,
            state: popState,
            chatVirtualizer: virtualizer,
            commandPalette: CommandPaletteController(),
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            imageCache: imageCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 1180,
            windowH: 840,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        let popRect = try XCTUnwrap(popScene.mentionPopupRectPt, "Autocomplete popup must render")
        for hit in popScene.hitRegions where hit.region == .approval {
            XCTAssertFalse(
                popRect.intersects(hit.effectiveClickableRectPt),
                "Occluded approval hit region must be stripped from both pointer and AX hit-testing!"
            )
        }
        for st in popScene.accessibilitySnapshot.staticTexts where st.region == .approval {
            XCTAssertFalse(
                popRect.intersects(st.rectPt),
                "Occluded approval AX static text must not bleed through foreground mention popover!"
            )
        }
        let samplePoints = [
            CGPoint(x: popRect.midX, y: popRect.midY),
            CGPoint(x: popRect.minX + 3, y: popRect.maxY - 3),
            CGPoint(x: popRect.maxX - 3, y: popRect.minY + 3)
        ]
        for pt in samplePoints {
            if let top = popScene.topHitRegion(at: pt) {
                if case .approveRequest = top.action { XCTFail("Popup must never pass through to approveRequest") }
                if case .denyRequest = top.action { XCTFail("Popup must never pass through to denyRequest") }
            }
        }

        // P0 #1b: 350ms post-autocomplete-selection approval cooldown prevents double-click Allow/Deny hazard!
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-mentions-p0-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        var approvalPosts = 0
        server.setHandler { method, path, _ in
            if method == "POST" && path.contains("/requests/") {
                approvalPosts += 1
                return (200, Data("{\"ok\":true}".utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        let coolState = WorkspaceState(hostURL: baseURL, demoMode: false)
        coolState.sessions = [Self.makeSession(id: "sess-cool", title: "Main", backend: "claude", status: "idle", cwd: "/repo")]
        coolState.activeSessionId = "sess-cool"
        coolState.pendingRequests = [
            PendingRequestModel(requestId: "req-dbl", kind: "permission", toolName: "Bash", description: "Deploy", revision: "1")
        ]
        let coolClient = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: coolState, offlineOnly: false)
        let coolCtrl = WorkspaceController(state: coolState, client: coolClient)
        coolCtrl.setFocus(.composer)
        coolState.composerEditor.setText("@co", selectEnd: true, recordUndo: false)
        XCTAssertTrue(coolCtrl.applyMentionAutocompleteSelection(handle: "@Codex"))
        XCTAssertTrue(coolState.isApprovalTapGuardedByRecentMentionSelection(), "Cooldown must be active immediately after selection")
        coolCtrl.handle(action: .approveRequest(requestId: "req-dbl", remember: nil, mode: nil, revision: "1", ended: false))
        coolCtrl.handle(action: .denyRequest(requestId: "req-dbl", cancel: false, revision: "1", ended: false))
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(approvalPosts, 0, "Immediate double-click after autocomplete selection MUST NOT fire approval/deny!")
        // Advance past 350ms cooldown -> approval proceeds normally
        coolState.lastMentionPopupSelectionUptime = ProcessInfo.processInfo.systemUptime - 0.45
        XCTAssertFalse(coolState.isApprovalTapGuardedByRecentMentionSelection())
        coolCtrl.handle(action: .approveRequest(requestId: "req-dbl", remember: nil, mode: nil, revision: "1", ended: false))
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(approvalPosts, 1, "Approval must work normally once cooldown elapses")

        // P1 #6: Tight 844x390 landscape iPhone with 162pt keyboard + pending approval suppresses whisper strip -> ZERO overlap!
        let tightState = makePopulatedVisualState(lightMode: false, composerMode: .whisperChip)
        tightState.isTouchInteraction = true
        tightState.supportsLocalDesktopPreviews = false
        tightState.keyboardHeightPt = 162.0
        tightState.pendingRequests = [
            PendingRequestModel(
                requestId: "req-tight-1",
                kind: "permission",
                toolName: "Bash",
                description: "Run swift test on tight landscape viewport",
                revision: "1",
                inputSummary: "swift test"
            )
        ]
        let tightScene = SceneBuilder.build(
            ctx: ctx,
            state: tightState,
            chatVirtualizer: virtualizer,
            commandPalette: CommandPaletteController(),
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            imageCache: imageCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 844,
            windowH: 390,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        XCTAssertNotNil(tightScene.approvalCardRectPt, "Approval card must stay visible on tight 844x390 landscape + keyboard")
        XCTAssertNil(tightScene.mentionWhisperRectPt, "Whisper strip must be suppressed when tight landscape clearance cannot fit both without overlap!")
    }

    func testPass2P1ClientIdReuseAttachmentBlockPerTargetDismissAndP2Invariants() async throws {
        let server = try LoopbackHTTPStubServer()
        defer { server.stop() }
        let baseURL = URL(string: "http://127.0.0.1:\(server.port)")!
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ss-mentions-p2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let state = WorkspaceState(hostURL: baseURL, demoMode: false)
        state.sessions = [
            Self.makeSession(id: "sess-a", title: "Session A", backend: "claude", status: "idle", cwd: "/repo"),
            Self.makeSession(id: "sess-b", title: "Session B", backend: "claude", status: "idle", cwd: "/repo")
        ]
        state.activeSessionId = "sess-a"
        let client = try SuperspaceClient(baseURL: baseURL, stateDir: tmpDir.path, state: state, offlineOnly: false)
        client._activeSessionId = "sess-a"
        let controller = WorkspaceController(state: state, client: client)

        // P1 #3a: Auto-restore on failure + resubmit reuses the EXACT same `clientId`!
        var autoRestoreClientIds: [String] = []
        server.setHandler { method, path, body in
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                if let cid = body["clientId"] as? String { autoRestoreClientIds.append(cid) }
                if autoRestoreClientIds.count == 1 {
                    return (409, Data("{\"error\":\"Busy turn\"}".utf8))
                }
                return (200, Data("{\"mentions\":[{\"id\":\"m-ar-1\",\"parentSessionId\":\"sess-a\",\"childSessionId\":\"c-ar\",\"handle\":\"@Codex\",\"backend\":\"codex\",\"prompt\":\"check lock\",\"rawInput\":\"@Codex check lock\",\"status\":\"running\",\"createdAt\":1000,\"updatedAt\":1000}]}".utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        state.composerEditor.setText("@Codex check lock", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(state.composerEditor.text, "@Codex check lock", "Draft must auto-restore")
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(autoRestoreClientIds.count, 2)
        XCTAssertEqual(autoRestoreClientIds[0], autoRestoreClientIds[1], "Auto-restore + resubmit MUST reuse identical clientId")

        // P1 #3b: Explicit Restore + resubmit ALSO reuses the EXACT same `clientId`!
        var explicitRestoreClientIds: [String] = []
        server.setHandler { method, path, body in
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                if let cid = body["clientId"] as? String { explicitRestoreClientIds.append(cid) }
                if explicitRestoreClientIds.count == 1 {
                    Thread.sleep(forTimeInterval: 0.1)
                    return (500, Data("{\"error\":\"Temporary outage\"}".utf8))
                }
                return (200, Data("{\"mentions\":[{\"id\":\"m-er-1\",\"parentSessionId\":\"sess-a\",\"childSessionId\":\"c-er\",\"handle\":\"@Codex\",\"backend\":\"codex\",\"prompt\":\"check cache\",\"rawInput\":\"@Codex check cache\",\"status\":\"running\",\"createdAt\":2000,\"updatedAt\":2000}]}".utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        state.composerEditor.setText("@Codex check cache", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        // User starts typing something else while first POST fails -> lands in failed draft queue
        state.composerEditor.setText("typing something else", selectEnd: true, recordUndo: false)
        try await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertEqual(state.activeFailedMentionDraft?.rawInput, "@Codex check cache")
        // P2 #8: Sending an unrelated mention MUST NOT clobber the queued failed draft!
        state.composerEditor.setText("@Gemini quick check", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        try await Task.sleep(nanoseconds: 160_000_000)
        XCTAssertEqual(state.activeFailedMentionDraft?.rawInput, "@Codex check cache", "Unrelated mention must NOT clobber queued failed draft")
        // Now click Restore and resubmit -> MUST reuse original clientId from explicitRestoreClientIds[0]!
        controller.handle(action: .inlineMentionAction(.restoreFailedDraft))
        XCTAssertEqual(state.composerEditor.text, "@Codex check cache")
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertEqual(explicitRestoreClientIds.count, 3)
        XCTAssertEqual(explicitRestoreClientIds[0], explicitRestoreClientIds[2], "Explicit Restore + resubmit MUST reuse identical clientId")

        // P1 #4: Explicit `@Codex check` with pending attachments OR missing session metadata MUST block (return true), NEVER fall through!
        state.composerEditor.setText("@Codex inspect screenshot", selectEnd: true, recordUndo: false)
        state.pendingAttachments = [
            PendingAttachment(
                name: "screen.png",
                mimeType: "image/png",
                rawData: Data([0x89, 0x50]),
                base64Data: "iVA=",
                byteSize: 2,
                pixelWidth: 10,
                pixelHeight: 10,
                isImage: true
            )
        ]
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention(), "Pending attachments with explicit @Model must block, never silently reroute to parent")
        XCTAssertEqual(state.composerEditor.text, "@Codex inspect screenshot", "Blocked submission must keep draft intact")
        XCTAssertTrue(state.composerStatusNote?.contains("attachments") == true)
        // Explicit bypass lets it send normally
        controller.handle(action: .inlineMentionAction(.toggleBypass))
        XCTAssertFalse(controller.trySubmitComposerAsInlineMention(), "Explicit bypass toggle allows normal parent send")
        state.mentionBypassActive = false
        state.pendingAttachments = []

        // Missing exact session metadata also blocks instead of silently rerouting!
        state.activeSessionId = "sess-loading-unknown"
        state.composerEditor.setText("@Codex audit diff", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention(), "Missing session metadata with explicit @Model must block, never silently reroute")
        XCTAssertEqual(state.composerEditor.text, "@Codex audit diff")

        // P2 #9: Retry rechecks exact-session eligibility (blocked when session is missing or reviewOf)!
        state.enqueueFailedMentionDraft(FailedInlineMentionDraft(
            clientId: "cid-inelig",
            sessionId: "sess-loading-unknown",
            rawInput: "@Codex retry test",
            errorMessage: "Temp fail"
        ))
        controller.handle(action: .inlineMentionAction(.retryFailedDraft))
        XCTAssertEqual(state.activeFailedMentionDraft?.clientId, "cid-inelig", "Retry on ineligible session must NOT dispatch or discard draft")

        // P1 #5 & P2 #7: Multi-target `@Codex @Gemini`: dismissing optimistic `@Codex` cancels ONLY `@Codex` (survives session switch + rolls back on dismiss failure)!
        state.activeSessionId = "sess-a"
        client._activeSessionId = "sess-a"
        state.inlineMentions = []
        state.inlineMentionDismissedIds.removeAll()
        var dismissedServerIds: [String] = []
        var autoDismissReconcileGets = 0
        server.setHandler { method, path, _ in
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                Thread.sleep(forTimeInterval: 0.14)
                return (200, Data("""
                {"mentions":[
                  {"id":"m-dual-codex","parentSessionId":"sess-a","childSessionId":"c-dc","handle":"@Codex","backend":"codex","prompt":"compare","rawInput":"@Codex @Gemini compare","status":"running","createdAt":3000,"updatedAt":3000},
                  {"id":"m-dual-gemini","parentSessionId":"sess-a","childSessionId":"c-dg","handle":"@Gemini","backend":"antigravity","prompt":"compare","rawInput":"@Codex @Gemini compare","status":"running","createdAt":3001,"updatedAt":3001}
                ]}
                """.utf8))
            }
            if method == "POST" && path == "/api/sessions/sess-a/mentions/m-dual-codex/dismiss" {
                dismissedServerIds.append("m-dual-codex")
                return (500, Data("{\"error\":\"Auto-dismiss failed\"}".utf8))
            }
            if method == "POST" && path == "/api/sessions/sess-a/mentions/m-dual-gemini/dismiss" {
                dismissedServerIds.append("m-dual-gemini")
                return (200, Data("{\"mention\":{\"id\":\"m-dual-gemini\",\"status\":\"dismissed\"}}".utf8))
            }
            if method == "GET" && path.hasPrefix("/api/sessions/sess-a/mentions") {
                autoDismissReconcileGets += 1
                return (200, Data("""
                {"mentions":[
                  {"id":"m-dual-codex","parentSessionId":"sess-a","childSessionId":"c-dc","handle":"@Codex","backend":"codex","prompt":"compare","rawInput":"@Codex @Gemini compare","status":"running","createdAt":3000,"updatedAt":3000},
                  {"id":"m-dual-gemini","parentSessionId":"sess-a","childSessionId":"c-dg","handle":"@Gemini","backend":"antigravity","prompt":"compare","rawInput":"@Codex @Gemini compare","status":"running","createdAt":3001,"updatedAt":3001}
                ]}
                """.utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        state.composerEditor.setText("@Codex @Gemini compare", selectEnd: true, recordUndo: false)
        XCTAssertTrue(controller.trySubmitComposerAsInlineMention())
        let optCodex = try XCTUnwrap(state.visibleInlineMentions.first(where: { $0.handle == "@Codex" }))
        let optGemini = try XCTUnwrap(state.visibleInlineMentions.first(where: { $0.handle == "@Gemini" }))
        // Dismiss ONLY @Codex while in-flight
        controller.handle(action: .inlineMentionAction(.dismiss(mentionId: optCodex.id)))
        XCTAssertFalse(state.visibleInlineMentions.contains(where: { $0.id == optCodex.id }))
        XCTAssertTrue(state.visibleInlineMentions.contains(where: { $0.id == optGemini.id }), "@Gemini sibling MUST stay visible!")
        // Wait for POST create -> auto-dismiss of m-dual-codex (which returns 500) -> rollback + reconciliation GET!
        try await Task.sleep(nanoseconds: 340_000_000)
        XCTAssertEqual(dismissedServerIds, ["m-dual-codex"], "ONLY @Codex must be auto-dismissed, NEVER @Gemini!")
        XCTAssertTrue(state.visibleInlineMentions.contains(where: { $0.id == "m-dual-gemini" }), "@Gemini must survive intact")
        XCTAssertTrue(state.visibleInlineMentions.contains(where: { $0.id == "m-dual-codex" }), "Failed auto-dismiss must roll back @Codex so it isn't silently lost")
        XCTAssertEqual(state.inlineMentionErrorsById["m-dual-codex"], "Auto-dismiss failed")
        XCTAssertGreaterThanOrEqual(autoDismissReconcileGets, 1, "Failed auto-dismiss must schedule reconciliation GET")

        // P2 #10: Mutation-invalidated GET schedules one trailing reconciliation GET!
        var mutGetCount = 0
        server.setHandler { method, path, _ in
            if method == "GET" && path.hasPrefix("/api/sessions/sess-a/mentions") {
                mutGetCount += 1
                if mutGetCount == 1 {
                    Thread.sleep(forTimeInterval: 0.14)
                    return (200, Data("{\"mentions\":[]}".utf8))
                }
                return (200, Data("""
                {"mentions":[{"id":"m-trail-ok","parentSessionId":"sess-a","childSessionId":"c-t","handle":"@Opus","backend":"claude","prompt":"trail","rawInput":"@Opus trail","status":"completed","replyText":"Trailing GET reconciled.","createdAt":4000,"updatedAt":4001}]}
                """.utf8))
            }
            if method == "POST" && path == "/api/sessions/sess-a/mentions" {
                return (200, Data("""
                {"mentions":[{"id":"m-trail-ok","parentSessionId":"sess-a","childSessionId":"c-t","handle":"@Opus","backend":"claude","prompt":"trail","rawInput":"@Opus trail","status":"running","createdAt":4000,"updatedAt":4000}]}
                """.utf8))
            }
            return (200, Data("{\"mentions\":[]}".utf8))
        }
        async let oldGet = client.fetchInlineMentions(sessionId: "sess-a")
        try await Task.sleep(nanoseconds: 30_000_000)
        _ = await client.createInlineMention(sessionId: "sess-a", text: "@Opus trail", clientId: "cid-trail")
        _ = await oldGet
        try await Task.sleep(nanoseconds: 280_000_000)
        XCTAssertGreaterThanOrEqual(mutGetCount, 2, "Mutation-invalidated GET must trigger trailing reconciliation GET")
        XCTAssertEqual(state.visibleInlineMentions.first(where: { $0.id == "m-trail-ok" })?.replyText, "Trailing GET reconciled.")

        // P2 #11: Mid-transition `spaceSummonSpring.position = 0.3` suppresses popup visibility & key interception!
        let transState = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        transState.sessions = [Self.makeSession(id: "sess-t", title: "Main", backend: "claude", status: "idle", cwd: "/repo")]
        transState.activeSessionId = "sess-t"
        transState.presentationMode = .osPlane
        transState.spaceSummonSpring.snap(to: 0.3)
        transState.spaceSummonSpring.target = 1.0
        let transCtrl = WorkspaceController(state: transState)
        transCtrl.setFocus(.composer)
        transState.composerEditor.setText("@c", selectEnd: true, recordUndo: false)
        XCTAssertFalse(transState.isMentionPopupEffectivelyVisible, "Popup must stay effectively invisible while spaceSummonSpring <= 0.5")
        _ = KeyEventRouter.route(event: KeyEvent(keyCode: KeyEventRouter.keyDown), controller: transCtrl, scene: nil)
        XCTAssertEqual(transState.mentionPopupSelectedIndex, 0, "KeyEventRouter must NOT intercept keys while popup is mid-fade")

        // P2 #12: Inline code & local path link font size parity matches ChatVirtualizer.fontSizePt
        XCTAssertEqual(ChatVirtualizer.fontSizePt(for: .code, baseSizePt: 12.8), ChatVirtualizer.inlineCodeFontSizePt)
        XCTAssertEqual(ChatVirtualizer.fontSizePt(for: .link(url: "/Users/oskar/repo/auth.ts"), baseSizePt: 12.8), ChatVirtualizer.inlineCodeFontSizePt)
        XCTAssertEqual(ChatVirtualizer.fontSizePt(for: .link(url: "https://example.com"), baseSizePt: 12.8), 12.8)

        // P2 #13: Accepting `@Codex` in `@co| question` (existing trailing space) advances caret PAST the space and closes popup!
        let spaceState = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        spaceState.sessions = [Self.makeSession(id: "sess-sp", title: "Main", backend: "claude", status: "idle", cwd: "/repo")]
        spaceState.activeSessionId = "sess-sp"
        let spaceCtrl = WorkspaceController(state: spaceState)
        spaceCtrl.setFocus(.composer)
        spaceState.composerEditor.setText("@co question", selectEnd: false, recordUndo: false)
        spaceState.composerEditor.setSelection(utf16Range: 3..<3)
        XCTAssertTrue(spaceState.isMentionPopupVisible)
        XCTAssertTrue(spaceCtrl.acceptSelectedMentionAutocomplete())
        XCTAssertEqual(spaceState.composerEditor.text, "@Codex question")
        XCTAssertEqual(spaceState.composerEditor.caretUTF16, 7, "Caret must advance PAST the existing trailing space")
        XCTAssertFalse(spaceState.isMentionPopupVisible, "Autocomplete popup must close after accepting when space already followed caret")
    }

    // MARK: - 5C. Pass-3 Codex Astra Sign-Off Regressions (Inline .slot Occlusion, activeSessionId == nil, Uncapped Queue, Shared Alpha)

    func testPass3InlineSlotApprovalOcclusionNilSessionBlockUncappedQueueAndSharedAlpha() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let ctx = RenderContext(atlas: atlas, selection: selection)

        // 1. P0 #1 (Inline `.slot` approval occlusion): ApprovalCardView.renderInline emits `.slot` hit regions!
        let state = makePopulatedVisualState(lightMode: false, composerMode: .autocompletePopup)
        let req = PendingRequestModel(
            requestId: "req-inline-slot-1",
            kind: "permission",
            toolName: "Bash",
            description: "Apply inline database migration",
            revision: "1",
            inputSummary: "npm run migrate"
        )
        let cardX: Float = 120
        let cardY: Float = 400
        let cardW: Float = 420
        let inlineH = ApprovalCardView.renderInline(
            ctx: ctx,
            req: req,
            state: state,
            x: cardX,
            y: cardY,
            width: cardW,
            alpha: 1.0,
            clipPx: SIMD4<Float>(0, 0, 2000, 2000),
            hitClipRect: nil,
            interactive: true
        )
        XCTAssertGreaterThan(inlineH, 40)
        // Also emit an overlapping `.slot` static text inside the inline approval card area
        ctx.addAXStaticText(
            id: "slot-inline-approval-title",
            region: .slot,
            text: "Allow Bash",
            rectPt: CGRect(x: CGFloat(cardX + 12), y: CGFloat(cardY + 10), width: 200, height: 20),
            isHeading: true
        )
        let preApprovalHits = ctx.hitRegions.filter { SceneBuilder.isApprovalOrQuestionAction($0.action) }
        XCTAssertFalse(preApprovalHits.isEmpty, "renderInline must emit approval hit regions in `.slot` region")
        XCTAssertTrue(preApprovalHits.allSatisfy { $0.region == .slot })

        // Occlude the entire inline `.slot` approval card with a foreground mention popup rect
        let popupRect = CGRect(x: CGFloat(cardX - 10), y: CGFloat(cardY - 10), width: CGFloat(cardW + 20), height: CGFloat(inlineH + 20))
        SceneBuilder.stripOccludedApprovalControls(ctx: ctx, occludingRects: [popupRect])
        let remainingApprovalHits = ctx.hitRegions.filter { SceneBuilder.isApprovalOrQuestionAction($0.action) }
        XCTAssertTrue(remainingApprovalHits.isEmpty, "ALL occluded inline `.slot` approval hit regions must be stripped!")
        XCTAssertFalse(ctx.axStaticTexts.contains(where: { $0.id == "slot-inline-approval-title" }), "Occluded inline `.slot` AX static text must be stripped!")

        // 2. P1 #4: `activeSessionId == nil` with non-empty `sessions` MUST block explicit `@Codex review this` (NEVER fall through to sessions.first!)
        let nilState = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        nilState.sessions = [
            Self.makeSession(id: "sess-first", title: "First session", backend: "claude", status: "idle", cwd: "/repo"),
            Self.makeSession(id: "sess-rev", title: "Review child", backend: "codex", status: "idle", cwd: "/repo", reviewOf: "sess-first")
        ]
        nilState.activeSessionId = nil
        let nilCtrl = WorkspaceController(state: nilState)
        nilState.composerEditor.setText("@Codex review this", selectEnd: true, recordUndo: false)
        XCTAssertTrue(nilCtrl.trySubmitComposerAsInlineMention(), "activeSessionId == nil with explicit @Model must BLOCK (return true), NEVER fall through to sessions.first!")
        XCTAssertEqual(nilState.composerEditor.text, "@Codex review this", "Blocked draft must remain intact")
        XCTAssertNotNil(nilState.activeLeadingMentionParse, "Whisper strip should parse draft so user can see loading/bypass choice")

        // Known `reviewOf != nil` child session DOES fall through normally to send to that review thread
        nilState.activeSessionId = "sess-rev"
        XCTAssertTrue(nilState.isExactActiveSessionKnownReviewChild)
        XCTAssertFalse(nilCtrl.trySubmitComposerAsInlineMention(), "Known read-only reviewOf child must allow normal send to that review thread")

        // 3. P2 #8: Uncapped failed-draft queue preserves ALL queued drafts without silently dropping the oldest!
        let qState = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        qState.activeSessionId = "sess-q"
        for i in 1...10 {
            qState.enqueueFailedMentionDraft(FailedInlineMentionDraft(
                clientId: "cid-\(i)",
                sessionId: "sess-q",
                rawInput: "@Codex question \(i)",
                errorMessage: "Failed \(i)"
            ))
        }
        XCTAssertEqual(qState.failedMentionDraftsBySession["sess-q"]?.count, 10, "Failed draft queue must NOT silently drop oldest drafts after 6")
        XCTAssertEqual(qState.activeFailedMentionDraft?.clientId, "cid-1", "Oldest failed draft #1 must still be at head of FIFO queue")

        // 4. P2 #11: Exact shared `effectiveMentionOverlayAlpha()` curve agrees 100% with `isMentionPopupEffectivelyVisible` across all transitions!
        let animState = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        animState.sessions = [Self.makeSession(id: "sess-anim", title: "Anim", backend: "claude", status: "idle", cwd: "/repo")]
        animState.activeSessionId = "sess-anim"
        animState.focusTarget = .composer
        animState.composerEditor.setText("@c", selectEnd: true, recordUndo: false)
        animState.presentationMode = .osPlane
        for summonPos in [0.0, 0.25, 0.5, 0.54, 0.75, 1.0] {
            for voicePos in [0.0, 0.2, 0.35, 0.4, 0.6, 1.0] {
                animState.spaceSummonSpring.snap(to: summonPos)
                animState.voiceModeSpring.snap(to: voicePos)
                let expectedVisible = animState.effectiveMentionOverlayAlpha() > 0.5
                XCTAssertEqual(
                    animState.isMentionPopupEffectivelyVisible,
                    expectedVisible,
                    "Mismatch at summonPos=\(summonPos), voicePos=\(voicePos): alpha=\(animState.effectiveMentionOverlayAlpha())"
                )
            }
        }
    }

    func testIPhoneTouchTargetsAt390x844() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let atlas = CoreTextAtlas(device: device)
        let selection = NativeTextSelectionController()
        let virtualizer = ChatVirtualizer()
        let imageCache = ChatImageTextureCache(device: device)
        let ctx = RenderContext(atlas: atlas, selection: selection)

        // Scenario A: Autocomplete popup open on iPhone -> every row >= 44pt tall & wide
        let statePopup = makePopulatedVisualState(lightMode: false, composerMode: .autocompletePopup)
        statePopup.supportsLocalDesktopPreviews = false
        statePopup.safeArea = SafeAreaInsets(top: 54, left: 0, bottom: 34, right: 0)
        let scenePopup = SceneBuilder.build(
            ctx: ctx,
            state: statePopup,
            chatVirtualizer: virtualizer,
            commandPalette: CommandPaletteController(),
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            imageCache: imageCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 390,
            windowH: 844,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        let popupHits = scenePopup.hitRegions.filter {
            if case .inlineMentionAction(.selectAutocomplete) = $0.action { return true }
            return false
        }
        XCTAssertGreaterThanOrEqual(popupHits.count, 3, "Autocomplete popup must render selectable rows on iPhone")
        for hit in popupHits {
            XCTAssertGreaterThanOrEqual(hit.rectPt.height, 43.9, "Autocomplete row height must be >= 44pt on iPhone")
            XCTAssertGreaterThanOrEqual(hit.rectPt.width, 44.0, "Autocomplete row width must be >= 44pt on iPhone")
        }

        // Scenario B: Inline reply card footer actions + whisper bypass chip on iPhone -> all >= 44pt tall & wide
        let stateCard = makePopulatedVisualState(lightMode: true, composerMode: .whisperChip)
        stateCard.supportsLocalDesktopPreviews = false
        stateCard.safeArea = SafeAreaInsets(top: 54, left: 0, bottom: 34, right: 0)
        let sceneCard = SceneBuilder.build(
            ctx: ctx,
            state: stateCard,
            chatVirtualizer: virtualizer,
            commandPalette: CommandPaletteController(),
            webProvider: StubWebProvider(),
            terminalProvider: StubTerminalProvider(),
            imageCache: imageCache,
            isRemoteTerminalConnected: false,
            remoteTerminalStatusLabel: nil,
            windowW: 390,
            windowH: 844,
            scale: 2.0,
            useNativeOverlayComposer: false,
            onRequestSessionImage: nil
        )
        let cardAndWhisperHits = sceneCard.hitRegions.filter {
            if case .inlineMentionAction = $0.action { return true }
            return false
        }
        XCTAssertTrue(cardAndWhisperHits.contains(where: { $0.action == .inlineMentionAction(.toggleBypass) }))
        XCTAssertTrue(cardAndWhisperHits.contains(where: {
            if case .inlineMentionAction(.forward) = $0.action { return true }
            return false
        }))
        XCTAssertTrue(cardAndWhisperHits.contains(where: {
            if case .inlineMentionAction(.openThread) = $0.action { return true }
            return false
        }))
        XCTAssertTrue(cardAndWhisperHits.contains(where: {
            if case .inlineMentionAction(.dismiss) = $0.action { return true }
            return false
        }))
        for hit in cardAndWhisperHits {
            XCTAssertGreaterThanOrEqual(hit.rectPt.height, 43.9, "iPhone mention touch target height must be >= 44pt (\(hit.action))")
            XCTAssertGreaterThanOrEqual(hit.rectPt.width, 43.9, "iPhone mention touch target width must be >= 44pt (\(hit.action))")
        }
    }

    // MARK: - 6. Headless Metal Retina Screenshot Proof Generator (Env-Gated)

    private enum VisualComposerMode {
        case autocompletePopup
        case whisperChip
    }

    private func makePopulatedVisualState(lightMode: Bool, composerMode: VisualComposerMode) -> WorkspaceState {
        let state = WorkspaceState(hostURL: Self.testHostURL, demoMode: false)
        state.connected = true
        state.setLightMode(lightMode, immediate: true)
        state.companionSlots = []
        state.sessions = [
            Self.makeSession(id: "sess-claude-main", title: "Session token refresh hardening", backend: "claude", status: "idle"),
            Self.makeSession(id: "sess-codex-child", title: "Audit auth.ts refresh lock", backend: "codex", status: "idle", parent: "sess-claude-main"),
            Self.makeSession(id: "sess-gemini-child", title: "Compare token rotation edge cases", backend: "antigravity", status: "idle", parent: "sess-claude-main")
        ]
        state.activeSessionId = "sess-claude-main"
        state.activeSessionCwd = "/Users/oskar/superspace"
        state.liveModel = "claude-opus-4-6"
        state.inlineMentionsSupported = true

        state.entries = [
            ChatEntry(
                id: "e-user-1",
                kind: "user",
                text: "Let's harden the refresh-token mutex in auth.ts so concurrent requests can't race on token rotation.",
                toolName: nil,
                isError: false,
                ts: "2026-12-27T12:10:00Z"
            ),
            ChatEntry(
                id: "e-asst-1",
                kind: "assistant",
                text: "I added an in-flight promise coalescer in `server/auth.ts` so parallel requests share a single refresh cycle and clear the slot in `finally`.",
                toolName: nil,
                isError: false,
                ts: "2026-12-27T12:11:00Z"
            )
        ]

        let tBase: Double = 1798373520000 // after 12:11:00Z
        state.inlineMentions = [
            InlineMentionRecordModel(
                id: "mention-codex-1",
                parentSessionId: "sess-claude-main",
                childSessionId: "sess-codex-child",
                handle: "@Codex",
                backend: "codex",
                model: nil,
                prompt: "check auth.ts for race conditions on token rotation",
                rawInput: "@Codex check auth.ts for race conditions on token rotation",
                replyToExcerpt: "parallel requests share a single refresh cycle and clear the slot in finally",
                status: "completed",
                replyText: "Two quick findings in `server/auth.ts`:\n- Release `inFlightRefresh` only **after** persisting the rotated token, otherwise a second caller can read the stale cookie.\n- Guard against an aborted first caller cancelling the shared refresh promise.",
                error: nil,
                forwardedAt: nil,
                createdAt: tBase,
                updatedAt: tBase + 5000,
                finishedAt: tBase + 5000
            ),
            InlineMentionRecordModel(
                id: "mention-gemini-2",
                parentSessionId: "sess-claude-main",
                childSessionId: "sess-gemini-child",
                handle: "@Gemini",
                backend: "antigravity",
                model: "pro",
                prompt: "double-check clock skew handling on refresh expiry",
                rawInput: "@Pro double-check clock skew handling on refresh expiry",
                replyToExcerpt: nil,
                status: "completed",
                replyText: "Add a `30s` leeway buffer on `expiresAt` comparison so minor NTP drift doesn't trigger a spurious logout.",
                error: nil,
                forwardedAt: tBase + 9000,
                createdAt: tBase + 6000,
                updatedAt: tBase + 9000,
                finishedAt: tBase + 8500
            )
        ]

        switch composerMode {
        case .autocompletePopup:
            state.focusTarget = .composer
            state.composerEditor.reset(text: "@")
            state.mentionPopupSelectedIndex = 0
        case .whisperChip:
            state.focusTarget = .composer
            state.composerEditor.reset(text: "@Codex check the cookie SameSite flags")
            state.mentionBypassActive = false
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

    func testCaptureInlineMentionsVisualProofsWhenEnvSet() throws {
        guard let outDir = ProcessInfo.processInfo.environment["SUPERSPACE_MENTIONS_CAPTURE_DIR"], !outDir.isEmpty else {
            return
        }
        try FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try MetalRenderer(device: device, webProvider: StubWebProvider(), terminalProvider: StubTerminalProvider())

        let desktopSize = CGSize(width: 1220, height: 840)
        let phoneSize = CGSize(width: 390, height: 844)

        let captures: [(filename: String, light: Bool, mode: VisualComposerMode, size: CGSize, isPhone: Bool)] = [
            ("mentions_mac_popup_dark_obsidian.png", false, .autocompletePopup, desktopSize, false),
            ("mentions_mac_popup_light_opal.png", true, .autocompletePopup, desktopSize, false),
            ("mentions_mac_whisper_dark_obsidian.png", false, .whisperChip, desktopSize, false),
            ("mentions_mac_whisper_light_opal.png", true, .whisperChip, desktopSize, false),
            ("mentions_iphone_popup_dark_obsidian.png", false, .autocompletePopup, phoneSize, true),
            ("mentions_iphone_cards_light_opal.png", true, .whisperChip, phoneSize, true)
        ]

        for cap in captures {
            let s = makePopulatedVisualState(lightMode: cap.light, composerMode: cap.mode)
            if cap.isPhone {
                s.supportsLocalDesktopPreviews = false
                s.safeArea = SafeAreaInsets(top: 54, left: 0, bottom: 34, right: 0)
            }
            let path = (outDir as NSString).appendingPathComponent(cap.filename)
            // Warmup frame settles multiline composer height cleanly just like the live 120Hz render loop.
            _ = renderer.renderToTexture(state: s, sizePt: cap.size, backingScale: 2.0, captureToPNGPath: nil)
            if let desiredH = renderer.lastScene?.composerDesiredHeightPt {
                s.composerHeightPt = desiredH
            }
            let tex = renderer.renderToTexture(state: s, sizePt: cap.size, backingScale: 2.0, captureToPNGPath: path)
            XCTAssertNotNil(tex, "Failed to render \(cap.filename)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "Missing screenshot \(path)")
        }
    }
}
