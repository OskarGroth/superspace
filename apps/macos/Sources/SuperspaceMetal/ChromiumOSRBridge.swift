import Foundation
import Metal
import IOSurface
import Darwin
import CMachIOSurface
import SuperspaceCore

/// Zero-copy Chromium GPU `IOSurface` -> Metal `MTLTexture` bridge.
///
/// Spawns an isolated, zero-window Electron OSR helper (`offscreen: { useSharedTexture: true }`,
/// `sandbox: true`, `contextIsolation: true`, `nodeIntegration: false`) that renders real
/// HTML/CSS/JS/Canvas on the Apple GPU into Chromium's `IOSurface`, sends the capability-scoped
/// Mach port (`IOSurfaceCreateMachPort`) over a 128-bit authenticated Mach channel, and lets
/// Metal bind it directly via `device.makeTexture(descriptor:iosurface:plane: 0)` with zero
/// CPU pixel readback.
final class ChromiumOSRBridge: WebTextureProvider, @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "SuperspaceMetal.OSRIO")
    private let recvGroup = DispatchGroup()
    private var receiverPtr: OpaquePointer?
    private var process: Process?
    private var stdinPipe: Pipe?
    private var recvThread: Thread?
    private var running: Bool = false
    private var idleShutdownWorkItem: DispatchWorkItem?
    private var idleShutdownGen: UInt64 = 0

    // Latest GPU-copied private texture (reusable 3-slot ring so zero per-frame MTLTexture churn)
    private var _latestTexture: MTLTexture?
    private var _latestGeneration: UInt64 = 0
    private var privatePool: [MTLTexture?] = [nil, nil, nil]
    private var poolSlot: Int = 0
    private var poolSizePx: (Int, Int) = (0, 0)
    private var _latestSizePx: (Int, Int) = (0, 0)
    private var _frameCount: UInt64 = 0
    private var _lastContentKey: String = ""
    private var _lastRequestedSizePt: (Int, Int) = (0, 0)
    private var _lastResizeSentAt: CFAbsoluteTime = 0
    private var _isAvailable: Bool = false
    private var _statusNote: String = "Chromium OSR idle (on-demand · 0 MB)"

    var onNewFrame: (() -> Void)?

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var latestTexture: MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        return _latestTexture
    }

    var latestSizePx: (Int, Int) {
        lock.lock()
        defer { lock.unlock() }
        return _latestSizePx
    }

    var frameCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _frameCount
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isAvailable
    }

    var statusNote: String {
        lock.lock()
        defer { lock.unlock() }
        return _statusNote
    }

    init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue
    }

    deinit {
        stop()
    }

    /// Locates the Electron binary and `osr-helper/main.mjs` relative to the executable or repo root.
    private static func resolveHelperPaths() -> (electron: String, helperScript: String)? {
        let fm = FileManager.default
        let execDir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)

        // Search upward from executable & cwd for prototypes/metal-shell/osr-helper/main.mjs and desktop/node_modules/electron
        var searchRoots: [URL] = [execDir, cwd]
        var cur = execDir
        for _ in 0..<6 {
            cur = cur.deletingLastPathComponent()
            searchRoots.append(cur)
        }
        cur = cwd
        for _ in 0..<4 {
            cur = cur.deletingLastPathComponent()
            searchRoots.append(cur)
        }

        // Also check inside .app bundle Resources
        if let resPath = Bundle.main.resourcePath {
            searchRoots.insert(URL(fileURLWithPath: resPath), at: 0)
        }

        var helperScript: String?
        for root in searchRoots {
            let candidates = [
                root.appendingPathComponent("osr-helper/main.mjs").path,
                root.appendingPathComponent("apps/macos/osr-helper/main.mjs").path,
                root.appendingPathComponent("prototypes/metal-shell/osr-helper/main.mjs").path
            ]
            for c in candidates {
                let addon = (c as NSString).deletingLastPathComponent + "/iosurface_sender.node"
                if fm.fileExists(atPath: c) && fm.fileExists(atPath: addon) {
                    helperScript = c
                    break
                }
            }
            if helperScript != nil { break }
        }

        var electronBin: String?
        if let envBin = ProcessInfo.processInfo.environment["SUPERSPACE_OSR_ELECTRON"], fm.isExecutableFile(atPath: envBin) {
            electronBin = envBin
        }
        if electronBin == nil {
            for root in searchRoots {
                let candidates = [
                    root.appendingPathComponent("Electron.app/Contents/MacOS/Electron").path,
                    root.appendingPathComponent("desktop/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron").path,
                    root.appendingPathComponent("node_modules/electron/dist/Electron.app/Contents/MacOS/Electron").path
                ]
                for c in candidates where fm.isExecutableFile(atPath: c) {
                    electronBin = c
                    break
                }
                if electronBin != nil { break }
            }
        }
        // Fallback check in user's ~/superspace checkout (handy when launching standalone .app)
        if electronBin == nil {
            let homeElectron = (NSHomeDirectory() as NSString).appendingPathComponent("superspace/desktop/node_modules/electron/dist/Electron.app/Contents/MacOS/Electron")
            if fm.isExecutableFile(atPath: homeElectron) {
                electronBin = homeElectron
            }
        }

        guard let e = electronBin, let h = helperScript else { return nil }
        return (e, h)
    }

    /// Lazily starts the isolated Electron OSR helper only when a `.web` slot is opened.
    /// Does nothing (except updating viewport size) if the helper is already running.
    func ensureStarted(widthPt: Int, heightPt: Int) {
        cancelIdleShutdown()
        if isRunning {
            updateViewportSize(widthPt: widthPt, heightPt: heightPt)
            return
        }
        start(initialWidthPt: widthPt, initialHeightPt: heightPt)
    }

    /// Schedules automatic subprocess teardown when no `.web` slot is visible so RAM returns to 0 MB.
    func scheduleIdleShutdown(afterSeconds: TimeInterval = 20.0) {
        lock.lock()
        idleShutdownGen &+= 1
        let myGen = idleShutdownGen
        idleShutdownWorkItem?.cancel()
        guard running else {
            idleShutdownWorkItem = nil
            lock.unlock()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.stop(ifIdleGen: myGen)
        }
        idleShutdownWorkItem = item
        lock.unlock()
        // Dispatch on global utility queue (never `ioQueue`, because `stop()` calls `ioQueue.sync`).
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.5, afterSeconds), execute: item)
    }

    /// Cancels any pending idle teardown (e.g., when the user re-opens a `.web` slot).
    func cancelIdleShutdown() {
        lock.lock()
        idleShutdownGen &+= 1
        idleShutdownWorkItem?.cancel()
        idleShutdownWorkItem = nil
        lock.unlock()
    }

    func start(initialWidthPt: Int = 820, initialHeightPt: Int = 760) {
        lock.lock()
        idleShutdownGen &+= 1
        idleShutdownWorkItem?.cancel()
        idleShutdownWorkItem = nil
        if running {
            lock.unlock()
            return
        }
        guard let paths = Self.resolveHelperPaths() else {
            _isAvailable = false
            _statusNote = "Chromium OSR binary not found (falling back to native Metal surfaces)"
            lock.unlock()
            return
        }

        // Generate 128-bit cryptographic Mach service name & auth token
        var tokenBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes) == errSecSuccess else {
            _isAvailable = false
            _statusNote = "CSPRNG failure generating Mach auth token"
            lock.unlock()
            return
        }
        let tokenHex = tokenBytes.map { String(format: "%02x", $0) }.joined()
        let serviceName = "dev.superspace.metal.\(getpid()).\(UUID().uuidString.prefix(12))"

        let recv = serviceName.withCString { cName in
            tokenBytes.withUnsafeBufferPointer { tokPtr in
                superspace_mach_receiver_create(cName, tokPtr.baseAddress!)
            }
        }
        guard let recv else {
            _isAvailable = false
            _statusNote = "Failed to register Mach IOSurface receiver"
            lock.unlock()
            return
        }

        // Prepare isolated Electron OSR helper (auth token & service name delivered via stdin, NOT argv!)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: paths.electron)
        proc.arguments = [
            paths.helperScript,
            "--width", "\(max(200, initialWidthPt))",
            "--height", "\(max(200, initialHeightPt))",
            "--fps", "60"
        ]
        // Scrub ELECTRON_RUN_AS_NODE so Electron boots Chromium properly
        var env = ProcessInfo.processInfo.environment
        env.removeValue(forKey: "ELECTRON_RUN_AS_NODE")
        proc.environment = env

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        // Line-buffered async stdout reader for helper ready/error lines
        var stdoutBuffer = Data()
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else {
                handle.readabilityHandler = nil
                return
            }
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            stdoutBuffer.append(data)
            while let nlIndex = stdoutBuffer.firstIndex(of: 0x0A) {
                let lineData = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nlIndex)
                stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nlIndex)
                guard !lineData.isEmpty,
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      let type = obj["type"] as? String else { continue }
                if type == "ready" {
                    let needsDefault: Bool = {
                        self.lock.lock()
                        defer { self.lock.unlock() }
                        return self._lastContentKey.isEmpty
                    }()
                    if needsDefault {
                        self.loadDefaultInteractiveArtifact()
                    }
                } else if type == "error", let msg = obj["message"] as? String {
                    self.lock.lock()
                    defer { self.lock.unlock() }
                    self._statusNote = "OSR error: \(msg)"
                }
            }
        }

        proc.terminationHandler = { [weak self] _ in
            outPipe.fileHandleForReading.readabilityHandler = nil
            self?.stop()
        }

        let thread = Thread { [weak self] in
            self?.machReceiveLoop()
        }
        thread.name = "SuperspaceMetal.IOSurfaceRecv"
        thread.qualityOfService = .userInteractive

        // Assign process, stdinPipe, and receiverPtr under lock BEFORE starting recvThread
        self.receiverPtr = recv
        self.process = proc
        self.stdinPipe = inPipe
        self.recvThread = thread
        self.running = true
        self._isAvailable = true
        self._statusNote = "Chromium GPU IOSurface active"
        self._lastRequestedSizePt = (initialWidthPt, initialHeightPt)
        self._latestGeneration = 0
        self.recvGroup.enter()
        lock.unlock()

        thread.start()

        do {
            try proc.run()
            // Send 128-bit Mach auth credentials strictly over stdin (never exposed in ps/argv)
            sendCommand(["type": "auth", "service": serviceName, "token": tokenHex])
        } catch {
            stop()
        }
    }

    func stop() {
        stop(ifIdleGen: nil)
    }

    private func stop(ifIdleGen expectedGen: UInt64?) {
        lock.lock()
        if let expectedGen, idleShutdownGen != expectedGen {
            lock.unlock()
            return
        }
        idleShutdownGen &+= 1
        idleShutdownWorkItem?.cancel()
        idleShutdownWorkItem = nil
        let wasRunning = running
        running = false
        _isAvailable = false
        _statusNote = "Chromium OSR idle (on-demand · 0 MB)"
        let proc = process
        process = nil
        let pipe = stdinPipe
        stdinPipe = nil
        let recv = receiverPtr
        receiverPtr = nil
        recvThread = nil
        _latestTexture = nil
        _latestGeneration = 0
        _lastContentKey = ""
        lock.unlock()

        if wasRunning {
            // 1. Close Mach receive port first to immediately unblock mach_msg WITHOUT freeing receiver state
            if let recv {
                superspace_mach_receiver_close(recv)
            }
            // 2. Serialize non-blocking quit + pipe close on ioQueue so a wedged child can never hang shutdown
            if let pipe {
                ioQueue.sync {
                    let fd = pipe.fileHandleForWriting.fileDescriptor
                    if fd >= 0 {
                        let flags = fcntl(fd, F_GETFL)
                        if flags >= 0 {
                            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                        }
                        let quitCmd = "{\"type\":\"quit\"}\n"
                        quitCmd.withCString { ptr in
                            _ = Darwin.write(fd, ptr, strlen(ptr))
                        }
                    }
                    try? pipe.fileHandleForWriting.close()
                }
            }
            if let proc, proc.isRunning {
                proc.terminate()
            }
            // 3. Join recvThread cleanly before freeing the Mach receiver struct (eliminates UAF!)
            let joined = recvGroup.wait(timeout: .now() + .seconds(2))
            if joined == .success {
                if let recv {
                    superspace_mach_receiver_destroy(recv)
                }
                lock.lock()
                privatePool = [nil, nil, nil]
                poolSizePx = (0, 0)
                lock.unlock()
            }
        }
    }

    private func sendCommand(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let pipe = self.stdinPipe
            let isUp = self.running
            self.lock.unlock()
            guard isUp, let pipe else { return }
            try? pipe.fileHandleForWriting.write(contentsOf: data)
        }
    }

    func loadHTML(_ html: String, contentKey: String) {
        lock.lock()
        if _lastContentKey == contentKey {
            lock.unlock()
            return
        }
        _lastContentKey = contentKey
        lock.unlock()
        sendCommand(["type": "loadHTML", "html": html])
    }

    func loadURL(_ urlString: String, contentKey: String) {
        lock.lock()
        if _lastContentKey == contentKey {
            lock.unlock()
            return
        }
        _lastContentKey = contentKey
        lock.unlock()
        sendCommand(["type": "loadURL", "url": urlString])
    }

    /// Throttled viewport resize so pinch morphs stay 120Hz in Metal while Chromium re-layouts smoothly on settle.
    func updateViewportSize(widthPt: Int, heightPt: Int, immediate: Bool = false) {
        let w = max(200, min(2560, widthPt))
        let h = max(200, min(1600, heightPt))
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let changed = abs(w - _lastRequestedSizePt.0) >= 8 || abs(h - _lastRequestedSizePt.1) >= 8
        let throttleOk = immediate || (now - _lastResizeSentAt) >= 0.14
        guard running && changed && throttleOk else {
            lock.unlock()
            return
        }
        _lastRequestedSizePt = (w, h)
        _lastResizeSentAt = now
        lock.unlock()
        sendCommand(["type": "resize", "width": w, "height": h])
    }

    func sendMouseMove(xPt: Double, yPt: Double) {
        sendCommand(["type": "mouseMove", "x": xPt, "y": yPt])
    }

    func sendMouseDown(xPt: Double, yPt: Double, clickCount: Int = 1) {
        sendCommand(["type": "mouseDown", "x": xPt, "y": yPt, "clickCount": clickCount])
    }

    func sendMouseUp(xPt: Double, yPt: Double, clickCount: Int = 1) {
        sendCommand(["type": "mouseUp", "x": xPt, "y": yPt, "clickCount": clickCount])
    }

    func sendMouseWheel(xPt: Double, yPt: Double, deltaX: Double, deltaY: Double) {
        sendCommand(["type": "mouseWheel", "x": xPt, "y": yPt, "deltaX": deltaX, "deltaY": deltaY])
    }

    /// Forwards a keyboard event (`"keyDown"`, `"char"`, or `"keyUp"`) to the focused offscreen Chromium page.
    func sendKeyEvent(type: String, keyCode: String, modifiers: [String] = []) {
        guard type == "keyDown" || type == "char" || type == "keyUp", !keyCode.isEmpty else { return }
        sendCommand([
            "type": "keyEvent",
            "eventType": type,
            "keyCode": keyCode,
            "modifiers": modifiers
        ])
    }

    /// Inserts clipboard text directly into the focused input in the offscreen Chromium page.
    func sendPaste(_ text: String) {
        guard !text.isEmpty else { return }
        sendCommand(["type": "paste", "text": text])
    }

    func loadDefaultInteractiveArtifact() {
        loadHTML(Self.builtInInteractiveHTML, contentKey: "builtin-live-web-stress")
    }

    /// Inserts a CSP `<meta>` cleanly into a full HTML document without ever matching tags inside `<!-- ... -->` comments.
    private static func insertCSPMeta(_ cspMeta: String, intoFullDocument html: String) -> String {
        var idx = html.startIndex
        let end = html.endIndex
        var afterDoctype: String.Index? = nil
        var afterHtmlOpen: String.Index? = nil

        while idx < end {
            // Skip ASCII whitespace
            while idx < end && (html[idx] == " " || html[idx] == "\t" || html[idx] == "\r" || html[idx] == "\n") {
                idx = html.index(after: idx)
            }
            guard idx < end, html[idx] == "<" else { break }

            // Skip HTML comments (`<!-- ... -->`) verbatim
            if html[idx...].hasPrefix("<!--") {
                if let closeComment = html.range(of: "-->", range: html.index(idx, offsetBy: 4, limitedBy: end).map { $0..<end } ?? idx..<end) {
                    idx = closeComment.upperBound
                    continue
                } else {
                    break
                }
            }

            // Find end of tag `>`
            guard let tagEnd = html[idx..<end].firstIndex(of: ">") else { break }
            let afterTag = html.index(after: tagEnd)
            let tagContent = html[html.index(after: idx)..<tagEnd].trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerTag = tagContent.lowercased()

            if lowerTag.hasPrefix("!doctype") {
                afterDoctype = afterTag
                idx = afterTag
                continue
            }
            if lowerTag == "html" || lowerTag.hasPrefix("html ") || lowerTag.hasPrefix("html\t") || lowerTag.hasPrefix("html\n") {
                afterHtmlOpen = afterTag
                idx = afterTag
                continue
            }
            if lowerTag == "head" || lowerTag.hasPrefix("head ") || lowerTag.hasPrefix("head\t") || lowerTag.hasPrefix("head\n") {
                var out = html
                out.insert(contentsOf: cspMeta, at: afterTag)
                return out
            }
            // Any other tag (e.g. <body>, <script>, <style>) — insert before it (after <html...> or <!doctype...> if seen)
            break
        }

        let insertPos = afterHtmlOpen ?? afterDoctype ?? html.startIndex
        var out = html
        out.insert(contentsOf: cspMeta, at: insertPos)
        return out
    }

    /// Wraps a raw agent `superspace-ui` / `visual` HTML fragment in Superspace's quiet obsidian visual shell.
    static func wrapVisualFragment(title: String, bodyHTML: String, lightMode: Bool) -> String {
        let cspMeta = "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data: blob:; font-src data:;\">"
        let trimmed = bodyHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("<!doctype") || trimmed.lowercased().hasPrefix("<html") {
            return insertCSPMeta(cspMeta, intoFullDocument: trimmed)
        }
        let bg = lightMode ? "#f5f7fb" : "#0a0d16"
        let fg = lightMode ? "#111827" : "#f1f5f9"
        let muted = lightMode ? "#64748b" : "#94a3b8"
        let fill = lightMode ? "rgba(15,23,42,0.05)" : "rgba(255,255,255,0.06)"
        let border = lightMode ? "rgba(15,23,42,0.10)" : "rgba(255,255,255,0.10)"
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">\(cspMeta)<style>
        :root { --bg:\(bg); --fg:\(fg); --muted:\(muted); --fill:\(fill); --border:\(border); --add-fg:#34d399; }
        * { box-sizing:border-box; }
        html,body { margin:0; padding:0; min-height:100vh; background:var(--bg); color:var(--fg); font:-apple-system,BlinkMacSystemFont,'SF Pro Text',sans-serif; -webkit-font-smoothing:antialiased; }
        .wrap { max-width:860px; margin:0 auto; padding:56px 32px 120px; }
        h1 { font-size:20px; font-weight:600; letter-spacing:-0.02em; margin:0 0 18px; }
        table { width:100%; border-collapse:collapse; font-size:13px; }
        th,td { text-align:left; padding:10px 12px; border-bottom:1px solid var(--border); }
        th { color:var(--muted); font-weight:500; font-size:11px; text-transform:uppercase; letter-spacing:0.04em; }
        </style></head>
        <body><div class="wrap"><h1>\(title.replacingOccurrences(of: "<", with: "&lt;"))</h1>\(trimmed)</div></body></html>
        """
    }

    // MARK: - Mach Zero-Copy Receive Loop

    private func machReceiveLoop() {
        defer { recvGroup.leave() }
        while true {
            let keepGoing: Bool = autoreleasepool {
                lock.lock()
                let isUp = running
                let recv = receiverPtr
                lock.unlock()
                guard isUp, let recv else { return false }

                var received = SuperspaceReceivedSurface(surface: nil, width: 0, height: 0, generation: 0)
                let status = superspace_mach_receiver_recv(recv, 150, &received)
                if status < 0 { return false }
                if status == 0 { return true }

                guard let rawSurf = received.surface else { return true }
                // Ownership of the retained CF/IOSurfaceRef transferred from C (`IOSurfaceLookupFromMachPort`)
                let retainedUnmanaged = rawSurf
                let ioSurface = retainedUnmanaged.takeRetainedValue()
                let w = IOSurfaceGetWidth(ioSurface)
                let h = IOSurfaceGetHeight(ioSurface)
                let gen = received.generation

                if w >= 2 && h >= 2 {
                    importSurfaceToMetal(ioSurface: ioSurface, width: w, height: h, generation: gen)
                } else {
                    sendCommand(["type": "ack", "gen": gen])
                }
                return true
            }
            if !keepGoing { break }
        }
    }

    private func nextPrivateTexture(width: Int, height: Int) -> MTLTexture? {
        if poolSizePx.0 != width || poolSizePx.1 != height {
            privatePool = [nil, nil, nil]
            poolSizePx = (width, height)
            poolSlot = 0
        }
        let idx = poolSlot
        poolSlot = (poolSlot + 1) % privatePool.count
        if let existing = privatePool[idx] {
            return existing
        }
        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        dstDesc.usage = [.shaderRead]
        dstDesc.storageMode = .private
        let created = device.makeTexture(descriptor: dstDesc)
        privatePool[idx] = created
        return created
    }

    /// Binds Chromium's GPU `IOSurface` directly as a zero-copy `MTLTexture` and performs a ~0.05ms
    /// GPU-to-GPU VRAM blit into a pooled private `MTLTexture`, then ACKs Chromium immediately
    /// so Chromium's shared texture ring buffer never stalls or tears!
    private func importSurfaceToMetal(ioSurface: IOSurfaceRef, width: Int, height: Int, generation: UInt64) {
        // Verify pixel format is 32-bit BGRA ('BGRA' = 0x42475241) before binding .bgra8Unorm
        guard IOSurfaceGetPixelFormat(ioSurface) == 0x42475241 else {
            sendCommand(["type": "ack", "gen": generation])
            return
        }

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        srcDesc.usage = [.shaderRead]
        guard let srcTex = device.makeTexture(descriptor: srcDesc, iosurface: ioSurface, plane: 0) else {
            sendCommand(["type": "ack", "gen": generation])
            return
        }

        guard let dstTex = nextPrivateTexture(width: width, height: height),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let blit = cmdBuf.makeBlitCommandEncoder() else {
            sendCommand(["type": "ack", "gen": generation])
            return
        }

        blit.copy(
            from: srcTex,
            sourceSlice: 0,
            sourceLevel: 0,
            sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: dstTex,
            destinationSlice: 0,
            destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()

        // Retain both srcTex and ioSurface until GPU blit completes, then swap texture monotonically and ACK Chromium
        let keptSurface = ioSurface
        let keptSrcTex = srcTex
        cmdBuf.addCompletedHandler { [weak self] _ in
            _ = keptSurface
            _ = keptSrcTex
            guard let self else { return }
            var updated = false
            self.lock.lock()
            if self.running && generation > self._latestGeneration {
                self._latestGeneration = generation
                self._latestTexture = dstTex
                self._latestSizePx = (width, height)
                self._frameCount += 1
                updated = true
            }
            self.lock.unlock()

            self.sendCommand(["type": "ack", "gen": generation])
            if updated {
                DispatchQueue.main.async {
                    self.onNewFrame?()
                }
            }
        }
        cmdBuf.commit()
    }

    /// Built-in real interactive HTML5/CSS/JS/Canvas artifact designed to stress-test live Chromium
    /// zero-copy `IOSurface -> MTLTexture` rendering + real Metal Sky Smoke blur directly over DOM pixels!
    static let builtInInteractiveHTML: String = """
    <!doctype html>
    <html>
    <head>
      <meta charset="utf-8" />
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data: blob:; font-src data:;" />
      <style>
        * { box-sizing: border-box; margin: 0; padding: 0; }
        html, body {
          width: 100%; height: 100%; overflow: hidden;
          font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Display', sans-serif;
          background: #080b14; color: #f8fafc;
          -webkit-font-smoothing: antialiased;
        }
        .stage {
          position: relative; width: 100%; height: 100%;
          display: grid; grid-template-rows: 1fr 1fr; grid-template-columns: 1fr 1fr;
        }
        .q {
          position: relative; padding: 54px 28px 28px; display: flex; flex-direction: column;
          justify-content: space-between; overflow: hidden;
        }
        .q-vivid {
          background: radial-gradient(circle at 20% 20%, #ec4899 0%, #6366f1 45%, #0ea5e9 100%);
        }
        .q-white {
          background: #ffffff; color: #0f172a;
          background-image: linear-gradient(rgba(15,23,42,0.06) 1px, transparent 1px),
                            linear-gradient(90deg, rgba(15,23,42,0.06) 1px, transparent 1px);
          background-size: 28px 28px;
        }
        .q-dark {
          background: radial-gradient(circle at 75% 65%, #1e293b 0%, #05070e 70%);
          padding-bottom: 112px;
        }
        .q-canvas {
          background: linear-gradient(135deg, #0f172a 0%, #312e81 50%, #db2777 100%);
          padding-bottom: 112px;
        }
        .tag {
          display: inline-flex; align-items: center; gap: 6px; width: fit-content;
          font-size: 11px; font-weight: 600; letter-spacing: 0.06em; text-transform: uppercase;
          padding: 4px 10px; border-radius: 999px;
          background: rgba(255,255,255,0.16); backdrop-filter: blur(8px);
        }
        .q-white .tag { background: rgba(15,23,42,0.07); color: #334155; }
        h2 { font-size: 24px; font-weight: 650; letter-spacing: -0.025em; margin-top: 10px; line-height: 1.15; }
        p { font-size: 13px; opacity: 0.82; margin-top: 6px; max-width: 340px; line-height: 1.45; }
        .row { display: flex; gap: 10px; align-items: center; margin-top: 14px; flex-wrap: wrap; }
        button {
          appearance: none; border: 1px solid rgba(255,255,255,0.28); cursor: pointer;
          background: rgba(15,23,42,0.42); color: #fff; font: 600 13px -apple-system, sans-serif;
          padding: 9px 16px; border-radius: 10px; transition: transform 0.12s ease, background 0.15s ease;
        }
        button:hover { background: rgba(15,23,42,0.68); transform: translateY(-1px); }
        button:active { transform: scale(0.97); }
        .q-white button { background: #0f172a; color: #fff; border-color: #0f172a; }
        .q-white button:hover { background: #1e293b; }
        .metric-grid { display: grid; grid-template-columns: repeat(2, 1fr); gap: 10px; margin-top: 12px; }
        .metric {
          padding: 12px 14px; border-radius: 12px;
          background: rgba(255,255,255,0.12); border: 1px solid rgba(255,255,255,0.16);
        }
        .q-white .metric { background: rgba(15,23,42,0.04); border-color: rgba(15,23,42,0.09); }
        .metric .k { font-size: 10px; text-transform: uppercase; letter-spacing: 0.06em; opacity: 0.7; }
        .metric .v { font-size: 20px; font-weight: 700; margin-top: 3px; font-variant-numeric: tabular-nums; }
        canvas { position: absolute; inset: 0; width: 100%; height: 100%; opacity: 0.88; }
        .overlay-copy { position: relative; z-index: 2; }
        .live-band {
          position: absolute; left: 0; right: 0; bottom: 0; height: 96px;
          background: linear-gradient(90deg, #ffffff 0%, #ffffff 34%, #ec4899 50%, #06b6d4 66%, #02040a 100%);
          opacity: 0.92; pointer-events: none;
        }
      </style>
    </head>
    <body>
      <div class="stage">
        <div class="q q-vivid">
          <div>
            <div class="tag">Chromium GPU · IOSurface</div>
            <h2>Real DOM inside Metal Pass 0</h2>
            <p>This live HTML/CSS/JS document is rendered by Chromium into a macOS IOSurface and bound zero-copy to MTLTexture.</p>
          </div>
          <div class="row">
            <button id="btn">Clicked 0 times</button>
            <button id="themeBtn">Cycle Accent</button>
          </div>
        </div>
        <div class="q q-white">
          <div>
            <div class="tag">Stark #FFFFFF Contrast Stress</div>
            <h2>Editorial Pure White</h2>
            <p>Pinch to fullscreen — Metal's Dual-Kawase blur and Sky Smoke clamp these live white DOM pixels directly.</p>
          </div>
          <div class="metric-grid">
            <div class="metric"><div class="k">Transport</div><div class="v">Mach Port</div></div>
            <div class="metric"><div class="k">CPU Copy</div><div class="v">0 bytes</div></div>
          </div>
        </div>
        <div class="q q-dark">
          <div>
            <div class="tag">Obsidian Void</div>
            <h2>Zero OOPIF Blur Wall</h2>
            <p>Unlike WKWebView CALayerHost, Sky Smoke samples real Chromium pixels behind floating cards and capsules.</p>
          </div>
          <div class="metric-grid">
            <div class="metric"><div class="k">Clicks</div><div class="v" id="clickVal">0</div></div>
            <div class="metric"><div class="k">Canvas FPS</div><div class="v" id="fpsVal">60</div></div>
          </div>
        </div>
        <div class="q q-canvas">
          <canvas id="c"></canvas>
          <div class="overlay-copy">
            <div class="tag">Live HTML5 Canvas</div>
            <h2>Moving Optics Under Glass</h2>
          </div>
          <div class="overlay-copy">
            <p>Animated ribbons sweep directly behind the floating Sky Capsule so blur motion is unmistakable.</p>
          </div>
        </div>
        <div class="live-band"></div>
      </div>
      <script>
        let clicks = 0;
        const accents = [
          'radial-gradient(circle at 20% 20%, #ec4899 0%, #6366f1 45%, #0ea5e9 100%)',
          'radial-gradient(circle at 20% 20%, #f59e0b 0%, #ef4444 45%, #7c3aed 100%)',
          'radial-gradient(circle at 20% 20%, #10b981 0%, #06b6d4 45%, #2563eb 100%)'
        ];
        let accentIdx = 0;
        document.getElementById('btn').addEventListener('click', () => {
          clicks++;
          document.getElementById('btn').textContent = 'Clicked ' + clicks + ' time' + (clicks === 1 ? '' : 's');
          document.getElementById('clickVal').textContent = String(clicks);
        });
        document.getElementById('themeBtn').addEventListener('click', () => {
          accentIdx = (accentIdx + 1) % accents.length;
          document.querySelector('.q-vivid').style.background = accents[accentIdx];
        });

        const canvas = document.getElementById('c');
        const ctx = canvas.getContext('2d');
        let frames = 0, lastFpsT = performance.now();
        function draw(now) {
          const w = canvas.clientWidth || 400;
          const h = canvas.clientHeight || 300;
          if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
          ctx.clearRect(0, 0, w, h);
          const t = now * 0.0014;
          for (let i = 0; i < 4; i++) {
            const x = w * (0.5 + 0.34 * Math.sin(t * (0.7 + i * 0.2) + i * 1.6));
            const y = h * (0.52 + 0.28 * Math.cos(t * (0.6 + i * 0.15) + i * 1.1));
            const r = 46 + i * 24;
            const g = ctx.createRadialGradient(x, y, 4, x, y, r);
            const hue = (210 + i * 52 + t * 28) % 360;
            g.addColorStop(0, 'hsla(' + hue + ',95%,72%,0.92)');
            g.addColorStop(1, 'hsla(' + hue + ',95%,52%,0)');
            ctx.fillStyle = g;
            ctx.beginPath();
            ctx.arc(x, y, r, 0, Math.PI * 2);
            ctx.fill();
          }
          frames++;
          if (now - lastFpsT >= 500) {
            document.getElementById('fpsVal').textContent = String(Math.round(frames * 1000 / (now - lastFpsT)));
            frames = 0; lastFpsT = now;
          }
          requestAnimationFrame(draw);
        }
        requestAnimationFrame(draw);
      </script>
    </body>
    </html>
    """
}
