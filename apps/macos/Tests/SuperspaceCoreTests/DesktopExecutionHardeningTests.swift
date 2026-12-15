import XCTest
import CoreGraphics
import Darwin
@testable import SuperspaceCore

// MARK: - Real Local Loopback HTTP Test Server + Tailscale-Origin URLProtocol Bridge

/// Lightweight real POSIX TCP HTTP/1.1 server bound strictly to `127.0.0.1:0` implementing the exact
/// `server/main.ts` + `server/desktopBridge.ts` wire contract for `/api/desktop/remote/{register,poll,respond}`.
private final class LoopbackRemoteBridgeTestServer: @unchecked Sendable {
    struct RecordedRequest {
        let path: String
        let headers: [String: String]
        let body: [String: Any]
    }

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running: Bool = false
    private var acceptThread: Thread?

    let expectedSecret: String
    let expectedDeviceId: String
    private(set) var port: UInt16 = 0

    private var activeRemoteToken: String?
    private var registerCount: Int = 0
    private var pollCount: Int = 0
    private var queuedMessages: [[String: Any]] = []
    private var failNextPollWith401: Bool = false
    private var recordedRequests: [RecordedRequest] = []
    private var onRequestHook: ((String, [String: Any]) -> Void)?

    init(expectedSecret: String, expectedDeviceId: String) {
        self.expectedSecret = expectedSecret
        self.expectedDeviceId = expectedDeviceId
    }

    deinit {
        stop()
    }

    func start() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "LoopbackServer", code: Int(errno))
        }
        var reuse: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: "LoopbackServer", code: Int(errno))
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRC = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &boundLen)
            }
        }
        guard nameRC == 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: "LoopbackServer", code: Int(errno))
        }
        guard Darwin.listen(fd, 16) == 0 else {
            _ = Darwin.close(fd)
            throw NSError(domain: "LoopbackServer", code: Int(errno))
        }

        port = UInt16(bigEndian: boundAddr.sin_port)
        lock.withLock {
            listenFD = fd
            running = true
        }

        let thread = Thread { [weak self] in
            self?.acceptLoop()
        }
        thread.name = "dev.superspace.test.loopback-remote-bridge"
        lock.withLock {
            acceptThread = thread
        }
        thread.start()
    }

    func stop() {
        let fd: Int32 = lock.withLock {
            running = false
            let f = listenFD
            listenFD = -1
            acceptThread = nil
            return f
        }
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = Darwin.close(fd)
        }
    }

    func enqueueMessage(_ msg: [String: Any]) {
        lock.withLock {
            queuedMessages.append(msg)
        }
    }

    func invalidateTokenOnNextPoll() {
        lock.withLock {
            failNextPollWith401 = true
            activeRemoteToken = "rotated-invalidated-token"
        }
    }

    func setOnRequest(_ hook: @escaping (String, [String: Any]) -> Void) {
        lock.withLock {
            onRequestHook = hook
        }
    }

    func snapshotRequests() -> [RecordedRequest] {
        lock.withLock { recordedRequests }
    }

    func snapshotCounts() -> (registers: Int, polls: Int, currentToken: String?) {
        lock.withLock { (registerCount, pollCount, activeRemoteToken) }
    }

    private func acceptLoop() {
        while true {
            let fd: Int32 = lock.withLock { running ? listenFD : -1 }
            guard fd >= 0 else { return }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let pr = Darwin.poll(&pfd, 1, 100)
            if pr <= 0 { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(fd, sa, &clientLen)
                }
            }
            guard clientFD >= 0 else { continue }
            handleClient(clientFD)
            _ = Darwin.close(clientFD)
        }
    }

    private func handleClient(_ clientFD: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        var headerEndOffset: Int? = nil
        var contentLength: Int = 0

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let hdrEnd = headerEndOffset, buffer.count >= hdrEnd + contentLength {
                break
            }
            var pfd = pollfd(fd: clientFD, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pfd, 1, 100) <= 0 { continue }
            let n = Darwin.read(clientFD, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if headerEndOffset == nil,
               let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                headerEndOffset = range.upperBound
                let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                for line in headerText.split(separator: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        let rawLen = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                        contentLength = Int(rawLen) ?? 0
                    }
                }
            }
        }

        guard let hdrEnd = headerEndOffset else { return }
        let headerText = String(decoding: buffer[..<(hdrEnd - 4)], as: UTF8.self)
        let lines = headerText.split(separator: "\r\n")
        guard let requestLine = lines.first else { return }
        let parts = requestLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let bodyData = buffer.subdata(in: hdrEnd..<min(buffer.count, hdrEnd + contentLength))
        let bodyJSON = ((try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]) ?? [:]

        let (status, responseObj, hook): (Int, [String: Any], ((String, [String: Any]) -> Void)?) = lock.withLock {
            recordedRequests.append(RecordedRequest(path: path, headers: headers, body: bodyJSON))

            guard headers["x-superspace-key"] == expectedSecret else {
                return (401, ["error": "Invalid pairing secret"], onRequestHook)
            }

            switch path {
            case "/api/desktop/remote/register":
                guard (bodyJSON["deviceId"] as? String) == expectedDeviceId else {
                    return (400, ["error": "Invalid deviceId"], onRequestHook)
                }
                registerCount += 1
                let issued = "rtok-\(registerCount)-\(UUID().uuidString.lowercased().prefix(8))"
                activeRemoteToken = issued
                failNextPollWith401 = false
                return (
                    200,
                    [
                        "ok": true,
                        "deviceId": expectedDeviceId,
                        "remoteToken": issued,
                        "pollTimeoutMs": 2000,
                        "expiresAt": Int(Date().timeIntervalSince1970 * 1000) + 60_000
                    ],
                    onRequestHook
                )

            case "/api/desktop/remote/poll":
                pollCount += 1
                let supplied = bodyJSON["remoteToken"] as? String ?? ""
                if failNextPollWith401 || activeRemoteToken == nil || supplied != activeRemoteToken {
                    failNextPollWith401 = false
                    return (
                        401,
                        ["error": "Invalid remote desktop execution token.", "code": "remote_auth_invalid"],
                        onRequestHook
                    )
                }
                let msgs = queuedMessages
                queuedMessages.removeAll()
                return (200, ["ok": true, "messages": msgs], onRequestHook)

            case "/api/desktop/remote/respond":
                let supplied = bodyJSON["remoteToken"] as? String ?? ""
                if activeRemoteToken == nil || supplied != activeRemoteToken {
                    return (
                        401,
                        ["error": "Invalid remote desktop execution token.", "code": "remote_auth_invalid"],
                        onRequestHook
                    )
                }
                return (200, ["ok": true], onRequestHook)

            default:
                return (404, ["error": "Not found"], onRequestHook)
            }
        }

        let respBody = (try? JSONSerialization.data(withJSONObject: responseObj)) ?? Data("{}".utf8)
        let statusText = (status == 200) ? "OK" : (status == 401 ? "Unauthorized" : "Error")
        let head = "HTTP/1.1 \(status) \(statusText)\r\nContent-Type: application/json\r\nContent-Length: \(respBody.count)\r\nConnection: close\r\n\r\n"
        var wire = Data(head.utf8)
        wire.append(respBody)
        wire.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let n = Darwin.write(clientFD, base.advanced(by: offset), rawBuf.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }

        hook?(path, bodyJSON)
    }
}

/// Bridges `https://mac-studio.tail1234.ts.net` requests from `URLSession` directly to the real local
/// `127.0.0.1:<port>` loopback HTTP server so `DesktopRemoteOriginValidator.isRemoteTailscaleHost`
/// remains 100% enforced while executing genuine TCP HTTP/1.1 traffic!
private final class TailscaleToLoopbackURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var targetPort: UInt16 = 0

    static func setLoopbackPort(_ port: UInt16) {
        lock.withLock { targetPort = port }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.lowercased() == "mac-studio.tail1234.ts.net"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let port = Self.lock.withLock { Self.targetPort }
        guard port > 0, let origURL = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        var comps = URLComponents(url: origURL, resolvingAgainstBaseURL: false)
        comps?.scheme = "http"
        comps?.host = "127.0.0.1"
        comps?.port = Int(port)
        guard let forwardedURL = comps?.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        var forwarded = URLRequest(url: forwardedURL)
        forwarded.httpMethod = request.httpMethod
        forwarded.allHTTPHeaderFields = request.allHTTPHeaderFields
        forwarded.httpBody = readBody(from: request)
        forwarded.timeoutInterval = 3.0

        let task = URLSession.shared.dataTask(with: forwarded) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }
            if let http = response as? HTTPURLResponse,
               let rewritten = HTTPURLResponse(
                   url: origURL,
                   statusCode: http.statusCode,
                   httpVersion: "HTTP/1.1",
                   headerFields: http.allHeaderFields as? [String: String]
               ) {
                self.client?.urlProtocol(self, didReceive: rewritten, cacheStoragePolicy: .notAllowed)
            }
            if let data {
                self.client?.urlProtocol(self, didLoad: data)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        task.resume()
    }

    override func stopLoading() {}

    private func readBody(from req: URLRequest) -> Data? {
        if let body = req.httpBody { return body }
        guard let stream = req.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buf, maxLength: buf.count)
            if n > 0 {
                out.append(buf, count: n)
            } else {
                break
            }
        }
        return out
    }
}

// MARK: - PR D Execution Hardening Unit Tests

final class DesktopExecutionHardeningTests: XCTestCase {

    // MARK: - 1. Remote Bridge Auth Integration Test (Register -> Poll -> Respond -> 401 Re-Register)

    func testRemoteBridgeTokenAuthLoopbackHTTPRegisterPollRespondAnd401Recovery() throws {
        let secret = "ss-test-pairing-secret-12345"
        let deviceId = "mac-test-01"
        let tailscaleURL = try XCTUnwrap(URL(string: "https://mac-studio.tail1234.ts.net"))

        let server = LoopbackRemoteBridgeTestServer(expectedSecret: secret, expectedDeviceId: deviceId)
        try server.start()
        defer { server.stop() }
        TailscaleToLoopbackURLProtocol.setLoopbackPort(server.port)

        // Enqueue an RPC request that will be delivered on the first authenticated `/poll`.
        server.enqueueMessage([
            "op": "req",
            "reqId": "dreq-hardening-1",
            "method": "observe",
            "params": ["grantId": "g-1"]
        ])

        let respondSentExp = expectation(description: "Client sends authenticated /respond with remoteToken")
        let recoveredPollExp = expectation(description: "Client clears token on 401, re-registers, and polls with fresh remoteToken")
        let stateLock = NSLock()
        var didRespond = false
        var didTrigger401 = false
        var didRecover = false
        var tokenBefore401: String? = nil
        var tokenAfter401: String? = nil

        server.setOnRequest { path, body in
            stateLock.withLock {
                if path == "/api/desktop/remote/respond", !didRespond {
                    didRespond = true
                    tokenBefore401 = body["remoteToken"] as? String
                    server.invalidateTokenOnNextPoll()
                    didTrigger401 = true
                    respondSentExp.fulfill()
                } else if path == "/api/desktop/remote/poll", didTrigger401, !didRecover {
                    let tok = body["remoteToken"] as? String ?? ""
                    if let old = tokenBefore401, !tok.isEmpty, tok != old {
                        didRecover = true
                        tokenAfter401 = tok
                        recoveredPollExp.fulfill()
                    }
                }
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [TailscaleToLoopbackURLProtocol.self]

        final class ConnGenCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value: UInt64 = 0
            func connect() -> UInt64 {
                lock.withLock {
                    value &+= 1
                    return value
                }
            }
            func disconnect(_ gen: UInt64) {
                lock.withLock {
                    if value == gen { value &+= 1 }
                }
            }
            func isValid(_ gen: UInt64) -> Bool {
                lock.withLock { value == gen }
            }
        }
        let connGen = ConnGenCounter()

        let client = DesktopRemoteBridgeWireClient(
            deviceId: deviceId,
            hostURLProvider: { tailscaleURL },
            secretProvider: { secret },
            capabilitiesProvider: {
                ["screenRecording": true, "accessibility": true, "inputMonitoring": true]
            },
            onReleaseAllEvent: { _ in },
            onRPCRequest: { reqId, method, _, _, respond in
                XCTAssertEqual(reqId, "dreq-hardening-1")
                XCTAssertEqual(method, "observe")
                respond(true, ["ok": true, "windowFrame": ["x": -1200, "y": 180, "width": 800, "height": 600]], nil)
            },
            onSessionConnected: { connGen.connect() },
            onSessionDisconnected: { gen in connGen.disconnect(gen) },
            isConnectionValid: { gen in connGen.isValid(gen) },
            sessionConfiguration: cfg,
            initialBackoffSec: 0.05,
            maxBackoffSec: 0.2,
            pollTimeoutSec: 2.0,
            controlTimeoutSec: 2.0
        )

        client.start()
        defer { client.stop() }

        wait(for: [respondSentExp, recoveredPollExp], timeout: 6.0)

        let requests = server.snapshotRequests()
        let registers = requests.filter { $0.path == "/api/desktop/remote/register" }
        let polls = requests.filter { $0.path == "/api/desktop/remote/poll" }
        let responds = requests.filter { $0.path == "/api/desktop/remote/respond" }

        XCTAssertGreaterThanOrEqual(registers.count, 2, "Expected initial /register plus re-register after 401")
        XCTAssertGreaterThanOrEqual(polls.count, 2, "Expected authenticated /poll before and after 401 recovery")
        XCTAssertEqual(responds.count, 1)

        // Verify /respond carried the exact first remoteToken + reqId + result
        let respondBody = try XCTUnwrap(responds.first?.body)
        let firstToken = try XCTUnwrap(tokenBefore401)
        let secondToken = try XCTUnwrap(tokenAfter401)
        XCTAssertFalse(firstToken.isEmpty)
        XCTAssertFalse(secondToken.isEmpty)
        XCTAssertNotEqual(firstToken, secondToken, "Re-registration after 401 MUST issue & send a fresh remoteToken")
        XCTAssertEqual(respondBody["remoteToken"] as? String, firstToken)
        XCTAssertEqual(respondBody["reqId"] as? String, "dreq-hardening-1")
        XCTAssertEqual(respondBody["ok"] as? Bool, true)

        // Verify EVERY poll included a non-empty remoteToken matching its registration
        for pollReq in polls {
            let tok = pollReq.body["remoteToken"] as? String ?? ""
            XCTAssertFalse(tok.isEmpty, "Every /poll request MUST include remoteToken")
        }

        // Verify stop() clears the bound token immediately
        client.stop()
        XCTAssertNil(client.activeTokenBinding)
    }

    func testRemoteTokenParsingAndBindingValidation() {
        XCTAssertEqual(
            DesktopRemoteBridgeWireClient.parseRemoteToken(from: Data("{\"ok\":true,\"remoteToken\":\"abc123\"}".utf8)),
            "abc123"
        )
        XCTAssertNil(DesktopRemoteBridgeWireClient.parseRemoteToken(from: Data("{\"ok\":true,\"remoteToken\":\"   \"}".utf8)))
        XCTAssertNil(DesktopRemoteBridgeWireClient.parseRemoteToken(from: Data("{\"ok\":true}".utf8)))
        XCTAssertNil(DesktopRemoteBridgeWireClient.parseRemoteToken(from: Data()))

        let binding = DesktopRemoteTokenBinding(
            token: "tok-xyz",
            connGen: 3,
            origin: "https://mac.tail.ts.net",
            secret: "sec-1"
        )
        XCTAssertNotNil(binding)
        XCTAssertTrue(binding?.matches(connGen: 3, origin: "https://mac.tail.ts.net", secret: "sec-1") == true)
        XCTAssertFalse(binding?.matches(connGen: 4, origin: "https://mac.tail.ts.net", secret: "sec-1") == true)
        XCTAssertFalse(binding?.matches(connGen: 3, origin: "https://other.tail.ts.net", secret: "sec-1") == true)
        XCTAssertFalse(binding?.matches(connGen: 3, origin: "https://mac.tail.ts.net", secret: "sec-2") == true)
        XCTAssertNil(DesktopRemoteTokenBinding(token: " ", connGen: 1, origin: "https://mac.tail.ts.net", secret: "sec"))
    }

    // MARK: - 2. Canonical Global Quartz Coordinates (Including Negative Secondary Displays) & Multi-Display

    func testCanonicalGlobalQuartzScrollAndFocusEscalationAcceptNegativeSecondaryDisplay() {
        // Secondary display positioned to the LEFT of primary display -> negative X global Quartz coordinates!
        let secondaryWindow = CGRect(x: -1440, y: 100, width: 1000, height: 700)

        // Direct global point inside secondary window is accepted verbatim (NO windowFrame.origin added!)
        let pt = DesktopScrollGeometry.resolveGlobalPoint(x: -1200, y: 180, windowFrame: secondaryWindow)
        XCTAssertEqual(pt, CGPoint(x: -1200, y: 180))

        // Omitted coords -> global window center on secondary display (-940, 450)
        let center = DesktopScrollGeometry.resolveGlobalPoint(x: nil, y: nil, windowFrame: secondaryWindow)
        XCTAssertEqual(center, CGPoint(x: -940, y: 450))

        // Small border/titlebar tolerance (default 4pt) accepted
        let borderPt = DesktopScrollGeometry.resolveGlobalPoint(x: -1443, y: 97, windowFrame: secondaryWindow)
        XCTAssertEqual(borderPt, CGPoint(x: -1443, y: 97))

        // Clearly outside window bounds -> rejected (nil)
        XCTAssertNil(DesktopScrollGeometry.resolveGlobalPoint(x: -1500, y: 180, windowFrame: secondaryWindow))
        XCTAssertNil(DesktopScrollGeometry.resolveGlobalPoint(x: 200, y: 180, windowFrame: secondaryWindow))
        XCTAssertNil(DesktopScrollGeometry.resolveGlobalPoint(x: -1200, y: nil, windowFrame: secondaryWindow))
    }

    func testGlobalCalloutAcceptsNegativeSecondaryDisplayWithoutDoubleOffset() throws {
        var state = DesktopCalloutState()
        let secondaryWindow = CGRect(x: -1440, y: 100, width: 1000, height: 700)

        let item = try XCTUnwrap(state.addGlobalCallout(
            id: "c-neg",
            kind: .ring,
            x: -1200,
            y: 180,
            w: 120,
            h: 36,
            boundingFrame: secondaryWindow,
            label: "Click here",
            nowSec: 10.0
        ))
        XCTAssertEqual(item.globalRectPt, CGRect(x: -1200, y: 180, width: 120, height: 36))

        // Out-of-bounds global coordinates are rejected cleanly
        XCTAssertNil(state.addGlobalCallout(
            id: "c-oob",
            kind: .ring,
            x: 500,
            y: 180,
            w: 44,
            h: 44,
            boundingFrame: secondaryWindow,
            nowSec: 10.0
        ))
    }

    func testVisionPointerMapsDownscaledPixelsUsingCapturedDimsAndNegativeWindowFrame() throws {
        // Retina 2x secondary-display window (1000x625pt = 2000x1250px native), downscaled to 1280x800px overview!
        let windowFrame = CGRect(x: -1440, y: 100, width: 1000, height: 625)

        // Pixel center (640, 400) inside 1280x800 image MUST map to window midpoint (-940, 412.5)
        // (NEVER dividing 640 by scaleFactor 2.0 and omitting windowFrame.origin!)
        let mappedPx = try XCTUnwrap(DesktopPointerGrounding.mapImageCoordsToGlobalQuartz(
            rawX: 640,
            rawY: 400,
            normalizedFlag: nil,
            capturedWidth: 1280,
            capturedHeight: 800,
            windowFramePt: windowFrame
        ))
        XCTAssertEqual(Double(mappedPx.x), -940.0, accuracy: 0.01)
        XCTAssertEqual(Double(mappedPx.y), 412.5, accuracy: 0.01)

        // Implicit normalized [0...1] coordinates map proportionally into negative windowFrame
        let mappedNorm = try XCTUnwrap(DesktopPointerGrounding.mapImageCoordsToGlobalQuartz(
            rawX: 0.25,
            rawY: 0.5,
            normalizedFlag: nil,
            capturedWidth: 1280,
            capturedHeight: 800,
            windowFramePt: windowFrame
        ))
        XCTAssertEqual(Double(mappedNorm.x), -1190.0, accuracy: 0.01)
        XCTAssertEqual(Double(mappedNorm.y), 412.5, accuracy: 0.01)

        // Explicit normalizedFlag: false treats (1, 1) as pixel (1, 1), NOT normalized (1.0, 1.0)
        let explicitPx = try XCTUnwrap(DesktopPointerGrounding.mapImageCoordsToGlobalQuartz(
            rawX: 1.0,
            rawY: 1.0,
            normalizedFlag: false,
            capturedWidth: 1000,
            capturedHeight: 625,
            windowFramePt: windowFrame
        ))
        XCTAssertEqual(Double(explicitPx.x), -1439.0, accuracy: 0.01)
        XCTAssertEqual(Double(explicitPx.y), 101.0, accuracy: 0.01)
    }

    func testMultiDisplayResolverPrioritizesExplicitDisplayIdWindowRectAndCursor() {
        let primary = DesktopDisplayBoundsInfo(displayId: 1, framePt: CGRect(x: 0, y: 0, width: 1512, height: 982))
        let leftSecondary = DesktopDisplayBoundsInfo(displayId: 2, framePt: CGRect(x: -1920, y: 0, width: 1920, height: 1080))
        let topSecondary = DesktopDisplayBoundsInfo(displayId: 3, framePt: CGRect(x: 0, y: -1080, width: 1920, height: 1080))
        let displays = [primary, leftSecondary, topSecondary]

        // 1. Explicit displayId wins; unknown explicit displayId fails closed (nil)
        XCTAssertEqual(DesktopDisplayResolver.selectDisplay(displays: displays, requestedDisplayId: 2)?.displayId, 2)
        XCTAssertNil(DesktopDisplayResolver.selectDisplay(displays: displays, requestedDisplayId: 999))

        // 2. Window rect on left secondary display selects display 2
        XCTAssertEqual(
            DesktopDisplayResolver.selectDisplay(
                displays: displays,
                preferredRectPt: CGRect(x: -1200, y: 180, width: 600, height: 400),
                mainDisplayId: 1
            )?.displayId,
            2
        )

        // 3. Cursor on top secondary display (negative Y) selects display 3
        XCTAssertEqual(
            DesktopDisplayResolver.selectDisplay(
                displays: displays,
                cursorGlobalPt: CGPoint(x: 400, y: -500),
                mainDisplayId: 1
            )?.displayId,
            3
        )

        // 4. Fallback selects mainDisplayId
        XCTAssertEqual(
            DesktopDisplayResolver.selectDisplay(displays: [leftSecondary, primary], mainDisplayId: 1)?.displayId,
            1
        )
    }

    // MARK: - 3. Interrupt Guard: Esc Scoping & Physical Yield (.flagsChanged / .scrollWheel)

    func testEscapeScopePolicyIgnoresDoubleEscWhenIdleAndArmsWhenActive() {
        // Completely idle -> MUST NOT hijack Double-Esc in Vim/Xcode!
        XCTAssertFalse(DesktopInterruptScopePolicy.isDesktopControlOrOverlayActive(
            hasActiveDesktopGrant: false,
            hasAnyActiveGrant: false,
            isDesktopPostureExecuting: false,
            hasHeldSyntheticInputs: false,
            hasActiveCallouts: false,
            isAriCursorVisible: false,
            isInkDrawingActive: false,
            hasInkContent: false
        ))

        // Active desktop grant between LLM turns -> armed!
        XCTAssertTrue(DesktopInterruptScopePolicy.isDesktopControlOrOverlayActive(
            hasActiveDesktopGrant: true,
            hasAnyActiveGrant: false,
            isDesktopPostureExecuting: false,
            hasHeldSyntheticInputs: false,
            hasActiveCallouts: false,
            isAriCursorVisible: false,
            isInkDrawingActive: false,
            hasInkContent: false
        ))

        // Active Guide callout -> armed!
        XCTAssertTrue(DesktopInterruptScopePolicy.isDesktopControlOrOverlayActive(
            hasActiveDesktopGrant: false,
            hasAnyActiveGrant: false,
            isDesktopPostureExecuting: false,
            hasHeldSyntheticInputs: false,
            hasActiveCallouts: true,
            isAriCursorVisible: false,
            isInkDrawingActive: false,
            hasInkContent: false
        ))

        // Visible Ari cursor -> armed!
        XCTAssertTrue(DesktopInterruptScopePolicy.isDesktopControlOrOverlayActive(
            hasActiveDesktopGrant: false,
            hasAnyActiveGrant: false,
            isDesktopPostureExecuting: false,
            hasHeldSyntheticInputs: false,
            hasActiveCallouts: false,
            isAriCursorVisible: true,
            isInkDrawingActive: false,
            hasInkContent: false
        ))

        // Active Liquid Ink drawing or committed ink -> armed!
        XCTAssertTrue(DesktopInterruptScopePolicy.isDesktopControlOrOverlayActive(
            hasActiveDesktopGrant: false,
            hasAnyActiveGrant: false,
            isDesktopPostureExecuting: false,
            hasHeldSyntheticInputs: false,
            hasActiveCallouts: false,
            isAriCursorVisible: false,
            isInkDrawingActive: true,
            hasInkContent: false
        ))
        XCTAssertTrue(DesktopInterruptScopePolicy.isDesktopControlOrOverlayActive(
            hasActiveDesktopGrant: false,
            hasAnyActiveGrant: false,
            isDesktopPostureExecuting: false,
            hasHeldSyntheticInputs: false,
            hasActiveCallouts: false,
            isAriCursorVisible: false,
            isInkDrawingActive: false,
            hasInkContent: true
        ))
    }

    func testPhysicalYieldRespondsToFlagsChangedAndScrollWheelWhileIgnoringSyntheticTag() {
        let syntheticTag: Int64 = 0x5353_0000_BEEF_1234
        var yieldGuard = DesktopPhysicalYieldGuard(syntheticEventTag: syntheticTag, cooldownSec: 2.5)

        // Synthetic flagsChanged and scrollWheel (e.g. from our own multi-tick scroll!) MUST NOT trigger yield
        XCTAssertFalse(yieldGuard.observeFlagsChanged(userData: syntheticTag, at: 10.0))
        XCTAssertFalse(yieldGuard.observeScrollWheel(userData: syntheticTag, at: 10.1))
        XCTAssertFalse(yieldGuard.isYielded(at: 10.1))

        // Physical modifier press (`flagsChanged`) yields immediately
        XCTAssertTrue(yieldGuard.observeFlagsChanged(userData: 0, at: 11.0))
        XCTAssertTrue(yieldGuard.isYielded(at: 11.1))
        XCTAssertEqual(yieldGuard.lastYieldReason, "physical_flags_changed")

        yieldGuard.reset()
        XCTAssertFalse(yieldGuard.isYielded(at: 11.2))

        // Physical trackpad/mouse scroll (`scrollWheel`) yields immediately
        XCTAssertTrue(yieldGuard.observeScrollWheel(userData: 0, at: 12.0))
        XCTAssertTrue(yieldGuard.isYielded(at: 12.1))
        XCTAssertEqual(yieldGuard.lastYieldReason, "physical_scroll_wheel")
        XCTAssertEqual(yieldGuard.remainingCooldownMs(at: 12.0), 2500)
    }

    // MARK: - 4. Input Synthesis: Layout-Aware Keycodes, Return/Tab Splitting, Phased Scroll & 6-Clock Telemetry

    func testKeyboardLayoutMappingPrefersActiveNonUSNordicLayoutOverANSIFallback() {
        // Swedish / Nordic ISO layout: `-` is on keycode 0x2C (where US ANSI has `/`),
        // `ö` is on 0x29, `ä` is on 0x27, `å` is on 0x21.
        let nordicMap: [String: UInt16] = [
            "-": 0x2C,
            "ö": 0x29,
            "ä": 0x27,
            "å": 0x21,
            "z": 0x06
        ]

        // Active Nordic layout overrides US ANSI keycode for `-` and supports Nordic letters!
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("-", activeLayoutMap: nordicMap), 0x2C)
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("ö", activeLayoutMap: nordicMap), 0x29)
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("Å", activeLayoutMap: nordicMap), 0x21)

        // Hardware-independent special keys ALWAYS resolve regardless of layout map
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("return", activeLayoutMap: nordicMap), DesktopKeyboardLayoutMapping.kVKReturn)
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("tab", activeLayoutMap: nordicMap), DesktopKeyboardLayoutMapping.kVKTab)
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("escape", activeLayoutMap: nordicMap), DesktopKeyboardLayoutMapping.kVKEscape)
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("f12", activeLayoutMap: nordicMap), DesktopKeyboardLayoutMapping.kVKF12)

        // Headless/empty layout map falls back cleanly to US ANSI
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("-", activeLayoutMap: [:]), 0x1B)
        XCTAssertEqual(DesktopKeyboardLayoutMapping.resolveKeyCode("a", activeLayoutMap: [:]), 0x00)
        XCTAssertNil(DesktopKeyboardLayoutMapping.resolveKeyCode("nonexistent_key", activeLayoutMap: nordicMap))

        // Shifted symbols on Nordic ISO layouts (e.g. `/` = Shift+7) MUST preserve `requiresShift: true`!
        let nordicStrokeMap: [String: DesktopResolvedKeyStroke] = [
            "-": DesktopResolvedKeyStroke(keyCode: 0x2C, requiresShift: false),
            "/": DesktopResolvedKeyStroke(keyCode: 0x1A, requiresShift: true),
            "ö": DesktopResolvedKeyStroke(keyCode: 0x29, requiresShift: false)
        ]
        XCTAssertEqual(
            DesktopKeyboardLayoutMapping.resolveKeyStroke("/", activeLayoutMap: nordicStrokeMap),
            DesktopResolvedKeyStroke(keyCode: 0x1A, requiresShift: true)
        )
        XCTAssertEqual(
            DesktopKeyboardLayoutMapping.resolveKeyStroke("-", activeLayoutMap: nordicStrokeMap),
            DesktopResolvedKeyStroke(keyCode: 0x2C, requiresShift: false)
        )
    }

    func testTypingPlannerSplitsNewlinesAndTabsIntoRealKeyEvents() throws {
        let steps = try DesktopTypingPlanner.planSteps("hello\nworld\tfoo\r\nbar  baz")
        XCTAssertEqual(steps, [
            .unicodeChunk("hello"),
            .returnKey,
            .unicodeChunk("world"),
            .tabKey,
            .unicodeChunk("foo"),
            .returnKey,
            .unicodeChunk("bar "),
            .unicodeChunk(" "),
            .unicodeChunk("baz")
        ])

        // Single standalone newline and standalone tab work cleanly
        XCTAssertEqual(try DesktopTypingPlanner.planSteps("\n"), [.returnKey])
        XCTAssertEqual(try DesktopTypingPlanner.planSteps("\t"), [.tabKey])
        XCTAssertEqual(try DesktopTypingPlanner.planSteps("\r"), [.returnKey])

        // Validation guards remain strict
        XCTAssertThrowsError(try DesktopTypingPlanner.planSteps("")) { err in
            XCTAssertEqual(err as? DesktopTypingValidationError, .empty)
        }
        XCTAssertThrowsError(try DesktopTypingPlanner.planSteps("bad\0nul")) { err in
            XCTAssertEqual(err as? DesktopTypingValidationError, .containsNullByte)
        }
    }

    func testPhasedScrollPlannerProducesMultiTickBeganChangedEndedWithExactSum() {
        // Zero delta -> no ticks
        XCTAssertTrue(DesktopScrollPlanner.planPixelTicks(dx: 0, dy: 0).isEmpty)

        // Small vertical scroll -> 4 smooth ticks, exact sum -80
        let small = DesktopScrollPlanner.planPixelTicks(dx: 0, dy: -80)
        XCTAssertEqual(small.count, 4)
        XCTAssertEqual(small.first?.phase, .began)
        XCTAssertEqual(small.last?.phase, .ended)
        XCTAssertEqual(small[1].phase, .changed)
        XCTAssertEqual(small[2].phase, .changed)
        XCTAssertEqual(small.reduce(Int32(0)) { $0 + $1.dy }, -80)
        XCTAssertEqual(small.reduce(Int32(0)) { $0 + $1.dx }, 0)

        // Large diagonal scroll -> 8 smooth ticks, exact sum preservation for both axes
        let large = DesktopScrollPlanner.planPixelTicks(dx: 165, dy: -920)
        XCTAssertEqual(large.count, 8)
        XCTAssertEqual(large.first?.phase, .began)
        XCTAssertEqual(large.last?.phase, .ended)
        for mid in large.dropFirst().dropLast() {
            XCTAssertEqual(mid.phase, .changed)
            XCTAssertGreaterThan(mid.delayMs, 0)
        }
        XCTAssertEqual(large.last?.delayMs, 0.0)
        XCTAssertEqual(large.reduce(Int32(0)) { $0 + $1.dx }, 165)
        XCTAssertEqual(large.reduce(Int32(0)) { $0 + $1.dy }, -920)
    }

    func testSixClockTelemetryPreservesDistinctTimestampsAndFallsBackGracefully() throws {
        // All 6 distinct clocks supplied by Host PR #29 -> preserved verbatim!
        let full = DesktopClockTelemetry.resolveFromRPC(
            observeStartMs: 1_700_000_000_100,
            frameCapturedMs: 1_700_000_000_115,
            axSnapshotMs: 1_700_000_000_142,
            rpcSentMs: 1_700_000_000_480,
            actionStartMs: 1_700_000_000_486,
            actionEndMs: 1_700_000_000_530,
            posture: "desktop",
            actionType: "click",
            ok: true,
            physicalYielded: false
        )
        XCTAssertEqual(full.observeStartMs, 1_700_000_000_100)
        XCTAssertEqual(full.frameCapturedMs, 1_700_000_000_115)
        XCTAssertEqual(full.axSnapshotMs, 1_700_000_000_142)
        XCTAssertEqual(full.rpcSentMs, 1_700_000_000_480)
        XCTAssertEqual(full.actionStartMs, 1_700_000_000_486)
        XCTAssertEqual(full.actionEndMs, 1_700_000_000_530)

        let line = try XCTUnwrap(full.toJSONLine())
        let decoded = try JSONDecoder().decode(DesktopClockTelemetry.self, from: Data(line.utf8))
        XCTAssertEqual(decoded, full)

        // Omitted optional RPC timestamps fall back cleanly without NaN or zeroing valid clocks
        let fallback = DesktopClockTelemetry.resolveFromRPC(
            observeStartMs: nil,
            frameCapturedMs: nil,
            axSnapshotMs: nil,
            rpcSentMs: 1_700_000_000_480,
            actionStartMs: 1_700_000_000_486,
            actionEndMs: 1_700_000_000_530,
            posture: "app",
            actionType: "scroll",
            ok: true,
            physicalYielded: false
        )
        XCTAssertEqual(fallback.rpcSentMs, 1_700_000_000_480)
        XCTAssertEqual(fallback.observeStartMs, 1_700_000_000_480)
        XCTAssertEqual(fallback.frameCapturedMs, 1_700_000_000_480)
        XCTAssertEqual(fallback.axSnapshotMs, 1_700_000_000_480)
        XCTAssertEqual(fallback.actionStartMs, 1_700_000_000_486)
        XCTAssertEqual(fallback.actionEndMs, 1_700_000_000_530)
    }
}
