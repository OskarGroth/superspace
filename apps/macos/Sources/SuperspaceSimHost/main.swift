import Foundation
import ApplicationServices
import CoreGraphics
import ImageIO
import IOSurface
import UniformTypeIdentifiers
import Darwin
import CMachIOSurface
import CSimulatorHost

/// Isolated, zero-Dock-icon headless iOS Simulator bridge (`superspace-sim-host`).
///
/// Attaches directly to a booted iOS/iPadOS Simulator's `CoreSimulator` framebuffer `IOSurface`
/// (`displayClass == 0`, zero Screen Recording permission, zero `Simulator.app` window required)
/// and forwards direct `IndigoHID` touch, drag, scroll, keyboard, appearance, and hardware button
/// events via stdin NDJSON.
///
/// Supports two delivery modes:
/// - **Local Mac (`--service` + `--token`):** Zero-copy Mach `IOSurface` IPC at up to 120Hz (0Hz when static).
/// - **Remote Tailscale (`--frame-stream`):** Downscaled high-quality JPEG frames over stdout NDJSON
///   with `frameAck` backpressure.
final class HeadlessSimulatorRunner {
    private let udid: String
    private let developerDir: String
    private let serviceName: String
    private let authToken: [UInt8]
    private let frameStreamMode: Bool
    private let controlOnlyMode: Bool
    private let noBootMode: Bool
    private var appearanceMode: String

    private var simHandle: OpaquePointer?
    private let stateLock = NSLock()
    private var dirtyFlag: Bool = true
    private var frameGeneration: UInt64 = 0
    private var lastAckedGen: UInt64 = 0
    private var lastPublishTime: CFAbsoluteTime = 0
    private var consecutiveSendFailures: Int = 0
    private var pumpTimer: DispatchSourceTimer?
    private let pumpQueue = DispatchQueue(label: "dev.superspace.sim-host.pump", qos: .userInteractive)

    // Fallback quad-buffered IOSurface pool if CoreSimulator's IOSurface is not directly Mach-sendable
    private var fallbackSurfaces: [IOSurface] = []
    private var fallbackSize: (Int, Int) = (0, 0)
    private var fallbackIdx: Int = 0
    private var directSurfaceSendAllowed: Bool = true

    init(
        udid: String,
        developerDir: String,
        serviceName: String,
        authToken: [UInt8],
        frameStreamMode: Bool,
        controlOnlyMode: Bool,
        noBootMode: Bool = false,
        appearanceMode: String
    ) {
        self.udid = udid
        self.developerDir = developerDir
        self.serviceName = serviceName
        self.authToken = authToken
        self.frameStreamMode = frameStreamMode
        self.controlOnlyMode = controlOnlyMode
        self.noBootMode = noBootMode
        self.appearanceMode = appearanceMode
    }

    deinit {
        pumpTimer?.cancel()
        if let h = simHandle {
            ss_sim_close(h)
            simHandle = nil
        }
    }

    func emitJSON(_ obj: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let str = String(data: data, encoding: .utf8) {
            fputs(str + "\n", stdout)
            fflush(stdout)
        }
    }

    func start() -> Bool {
        var errBuf = [CChar](repeating: 0, count: 512)
        var shouldFallback = false
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let dirtyCb: SSSimFrameDirtyCallback = { ctx in
            guard let ctx else { return }
            let runner = Unmanaged<HeadlessSimulatorRunner>.fromOpaque(ctx).takeUnretainedValue()
            runner.markDirty()
        }
        let allowBoot = !(noBootMode || controlOnlyMode)
        guard let h = ss_sim_open_with_options(udid, developerDir, allowBoot, dirtyCb, selfPtr, &errBuf, errBuf.count, &shouldFallback) else {
            let msg = String(cString: errBuf)
            var payload: [String: Any] = ["type": "error", "message": msg.isEmpty ? "Failed to attach headless Simulator" : msg]
            if shouldFallback {
                payload["fallback"] = "screencapture"
            }
            emitJSON(payload)
            return false
        }
        simHandle = h
        if !controlOnlyMode {
            _ = ss_sim_set_appearance(h, appearanceMode == "light")
            startPumpTimer()
        }
        startStdinReader()
        emitJSON(["type": "ready"])
        if !controlOnlyMode {
            markDirty()
        }
        return true
    }

    private func markDirty() {
        stateLock.withLock { dirtyFlag = true }
    }

    private func startPumpTimer() {
        let timer = DispatchSource.makeTimerSource(queue: pumpQueue)
        // 120Hz check locally (0 CPU work when `dirtyFlag == false`!), 24Hz check in remote stream mode
        let intervalMs = frameStreamMode ? 42 : 8
        timer.schedule(deadline: .now(), repeating: .milliseconds(intervalMs), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.pumpTick()
        }
        pumpTimer = timer
        timer.resume()
    }

    private func pumpTick() {
        guard let h = simHandle else { return }
        let now = CFAbsoluteTimeGetCurrent()
        let shouldPublish: Bool = stateLock.withLock {
            // Also publish periodic heartbeat on initial boot until first frame arrives
            let needInitial = (frameGeneration == 0)
            guard dirtyFlag || needInitial else { return false }
            if frameStreamMode {
                let elapsed = now - lastPublishTime
                if !needInitial && elapsed < 0.055 { return false }
                if frameGeneration > 0 && frameGeneration > lastAckedGen && (frameGeneration - lastAckedGen) >= 2 && elapsed < 0.65 {
                    return false
                }
            }
            dirtyFlag = false
            return true
        }
        guard shouldPublish else { return }
        guard let rawRef = ss_sim_copy_current_surface(h) else {
            stateLock.withLock { dirtyFlag = true }
            return
        }
        let surface: IOSurface = rawRef.takeRetainedValue()
        let w = IOSurfaceGetWidth(surface)
        let hPx = IOSurfaceGetHeight(surface)
        guard w > 0, hPx > 0 else { return }

        if frameStreamMode {
            publishRemoteJPEG(surface: surface, width: w, height: hPx, now: now)
        } else {
            publishLocalMach(surface: surface, width: w, height: hPx, now: now)
        }
    }

    private func publishLocalMach(surface: IOSurface, width: Int, height: Int, now: CFAbsoluteTime) {
        let nextGen = stateLock.withLock { frameGeneration &+ 1 }

        func sendSurface(_ s: IOSurface) -> Int32 {
            serviceName.withCString { cName in
                authToken.withUnsafeBufferPointer { tokBuf -> Int32 in
                    guard let base = tokBuf.baseAddress else { return -1 }
                    return superspace_mach_sender_send(cName, base, s, UInt32(width), UInt32(height), nextGen)
                }
            }
        }

        var rc: Int32 = -1
        if directSurfaceSendAllowed {
            rc = sendSurface(surface)
            if rc != 0 && nextGen == 1 {
                // CoreSimulator surface wasn't directly sendable -> switch permanently to zero-race copy pool
                directSurfaceSendAllowed = false
            }
        }
        if !directSurfaceSendAllowed {
            if let copySurf = copyIntoFallbackPool(src: surface, width: width, height: height) {
                rc = sendSurface(copySurf)
            }
        }

        if rc == 0 {
            stateLock.withLock {
                consecutiveSendFailures = 0
                frameGeneration = nextGen
                lastPublishTime = now
            }
        } else {
            let failures: Int = stateLock.withLock {
                consecutiveSendFailures += 1
                return consecutiveSendFailures
            }
            if nextGen == 1 || failures >= 8 {
                emitJSON(["type": "error", "message": "Mach IOSurface send failed (rc=\(rc))."])
                exit(1)
            }
        }
    }

    private func copyIntoFallbackPool(src: IOSurface, width: Int, height: Int) -> IOSurface? {
        // 6-surface ring pool avoids recycling a surface still sampled by Metal at 120Hz double/triple buffering
        let poolCount = 6
        if fallbackSize.0 != width || fallbackSize.1 != height || fallbackSurfaces.count < poolCount {
            fallbackSurfaces.removeAll()
            let props: [IOSurfacePropertyKey: Any] = [
                .width: width,
                .height: height,
                .bytesPerElement: 4,
                .pixelFormat: UInt32(0x42475241) // 'BGRA'
            ]
            for _ in 0..<poolCount {
                if let s = IOSurface(properties: props) {
                    fallbackSurfaces.append(s)
                }
            }
            fallbackSize = (width, height)
            fallbackIdx = 0
        }
        guard !fallbackSurfaces.isEmpty else { return nil }
        let dst = fallbackSurfaces[fallbackIdx % fallbackSurfaces.count]
        fallbackIdx &+= 1

        IOSurfaceLock(src, .readOnly, nil)
        IOSurfaceLock(dst, [], nil)
        let srcBase = IOSurfaceGetBaseAddress(src)
        let dstBase = IOSurfaceGetBaseAddress(dst)
        let srcBpr = IOSurfaceGetBytesPerRow(src)
        let dstBpr = IOSurfaceGetBytesPerRow(dst)
        let copyW = min(srcBpr, dstBpr)
        if srcBpr == dstBpr {
            memcpy(dstBase, srcBase, srcBpr * height)
        } else {
            for y in 0..<height {
                memcpy(dstBase.advanced(by: y * dstBpr), srcBase.advanced(by: y * srcBpr), copyW)
            }
        }
        IOSurfaceUnlock(dst, [], nil)
        IOSurfaceUnlock(src, .readOnly, nil)
        return dst
    }

    private func publishRemoteJPEG(surface: IOSurface, width: Int, height: Int, now: CFAbsoluteTime) {
        // Downscale 3x iPhone (e.g. 1206x2622) to crisp ~960px tall JPEG (~45KB) for silky Tailscale streaming
        let maxDim = 960
        let scale = (max(width, height) > maxDim) ? (Double(maxDim) / Double(max(width, height))) : 1.0
        let outW = max(2, Int((Double(width) * scale).rounded()))
        let outH = max(2, Int((Double(height) * scale).rounded()))

        let cs = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        IOSurfaceLock(surface, .readOnly, nil)
        let srcBase = IOSurfaceGetBaseAddress(surface)
        let srcBpr = IOSurfaceGetBytesPerRow(surface)
        guard let srcCtx = CGContext(
            data: srcBase,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: srcBpr,
            space: cs,
            bitmapInfo: bitmapInfo
        ), let fullImg = srcCtx.makeImage() else {
            IOSurfaceUnlock(surface, .readOnly, nil)
            return
        }
        IOSurfaceUnlock(surface, .readOnly, nil)

        let finalImg: CGImage
        if outW != width || outH != height {
            guard let dstCtx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return }
            dstCtx.interpolationQuality = .medium
            dstCtx.draw(fullImg, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            guard let scaled = dstCtx.makeImage() else { return }
            finalImg = scaled
        } else {
            finalImg = fullImg
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.84]
        CGImageDestinationAddImage(dest, finalImg, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }

        let nextGen = stateLock.withLock { () -> UInt64 in
            frameGeneration &+= 1
            lastPublishTime = now
            return frameGeneration
        }
        emitJSON([
            "type": "frame",
            "width": outW,
            "height": outH,
            "gen": nextGen,
            "imageBase64": (mutableData as Data).base64EncodedString()
        ])
    }

    private func shutdownAndExit() -> Never {
        pumpQueue.sync {
            pumpTimer?.cancel()
            pumpTimer = nil
            if let h = simHandle {
                simHandle = nil
                ss_sim_close(h)
            }
        }
        exit(0)
    }

    private func startStdinReader() {
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            while let line = readLine(strippingNewline: true) {
                guard let self else { return }
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                guard let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let type = obj["type"] as? String else { continue }
                self.handleCommand(type: type, obj: obj)
            }
            self?.shutdownAndExit()
            exit(0)
        }
    }

    private func handleCommand(type: String, obj: [String: Any]) {
        guard let h = simHandle else { return }
        switch type {
        case "quit":
            shutdownAndExit()
        case "frameAck":
            if let gen = obj["gen"] as? UInt64 {
                stateLock.withLock { lastAckedGen = min(frameGeneration, max(lastAckedGen, gen)) }
            } else if let genInt = obj["gen"] as? Int, genInt > 0 {
                stateLock.withLock { lastAckedGen = min(frameGeneration, max(lastAckedGen, UInt64(genInt))) }
            }
        case "appearance":
            let isLight = (obj["mode"] as? String) == "light"
            appearanceMode = isLight ? "light" : "dark"
            _ = ss_sim_set_appearance(h, isLight)
            markDirty()
        case "mouseDown", "mouseUp", "mouseDragged":
            let nx = (obj["nx"] as? Double) ?? 0.5
            let ny = (obj["ny"] as? Double) ?? 0.5
            let evType: UInt32
            switch type {
            case "mouseDown": evType = 1 // NSEventTypeLeftMouseDown
            case "mouseUp": evType = 2   // NSEventTypeLeftMouseUp
            default: evType = 6          // NSEventTypeLeftMouseDragged
            }
            _ = ss_sim_send_touch(h, nx, ny, evType)
        case "scroll":
            let dx = (obj["dx"] as? Double) ?? 0
            let dy = (obj["dy"] as? Double) ?? 0
            _ = ss_sim_send_scroll(h, dx, dy)
        case "keyDown":
            let chars = (obj["chars"] as? String) ?? ""
            let keyCode = UInt16((obj["keyCode"] as? Int) ?? 0)
            let mods = UInt64((obj["modifiers"] as? Int) ?? 0)
            chars.withCString { cStr in
                _ = ss_sim_send_key(h, cStr, keyCode, mods)
            }
        case "button":
            let name = (obj["name"] as? String) ?? "home"
            name.withCString { cStr in
                _ = ss_sim_send_button(h, cStr)
            }
        case "snapshot":
            let requestId = obj["requestId"] as? String
            emitSnapshot(handle: h, requestId: requestId)
        default:
            break
        }
    }

    private func emitSnapshot(handle: OpaquePointer, requestId: String?) {
        var widthPt: Double = 393.0
        var heightPt: Double = 852.0
        var scale: Double = 3.0
        _ = ss_sim_get_screen_metrics(handle, &widthPt, &heightPt, &scale)

        var nameBuf = [CChar](repeating: 0, count: 256)
        let deviceName: String? = ss_sim_copy_device_name(handle, &nameBuf, nameBuf.count)
            ? String(cString: nameBuf)
            : nil

        let (elements, truncated) = captureAXSnapshotElements(
            deviceName: deviceName,
            widthPt: widthPt,
            heightPt: heightPt
        )

        var payload: [String: Any] = [
            "type": "snapshot",
            "snapshotId": "snap-\(UUID().uuidString.lowercased().prefix(12))",
            "udid": udid,
            "capturedAt": Int(Date().timeIntervalSince1970 * 1000.0),
            "widthPt": widthPt,
            "heightPt": heightPt,
            "elements": elements,
            "truncated": truncated
        ]
        if let deviceName, !deviceName.isEmpty {
            payload["deviceName"] = deviceName
        }
        if let requestId, !requestId.isEmpty {
            payload["requestId"] = requestId
        }
        emitJSON(payload)
    }

    private func captureAXSnapshotElements(
        deviceName: String?,
        widthPt: Double,
        heightPt: Double
    ) -> ([[String: Any]], Bool) {
        guard AXIsProcessTrusted() else { return ([], false) }
        let simPid = ss_sim_find_simulator_app_pid()
        guard simPid > 0 else { return ([], false) }

        let appEl = AXUIElementCreateApplication(pid_t(simPid))
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement],
              !windows.isEmpty else {
            return ([], false)
        }

        // Match ONLY a Simulator window verified to belong to this exact device (UDID match, or unique deviceName match).
        // Fail closed when ambiguous — NEVER blindly fall back to `windows.count == 1`!
        let targetWindow: AXUIElement? = {
            if let exactUdid = windows.first(where: { (axStringAttr($0, kAXTitleAttribute) ?? "").localizedCaseInsensitiveContains(udid) }) {
                return exactUdid
            }
            guard let deviceName, !deviceName.isEmpty else { return nil }
            let nameMatches = windows.filter { win in
                let title = axStringAttr(win, kAXTitleAttribute) ?? ""
                return title.localizedCaseInsensitiveContains(deviceName)
            }
            return nameMatches.count == 1 ? nameMatches[0] : nil
        }()
        guard let rootWin = targetWindow,
              let winFrame = axFrame(rootWin),
              winFrame.width > 10, winFrame.height > 10 else {
            return ([], false)
        }

        // Iterative bounded DFS over AX tree (never touches pasteboard; redacts AXSecureTextField).
        let maxDepth = 16
        let maxElements = 120
        var stack: [(AXUIElement, Int)] = [(rootWin, 0)]
        var out: [[String: Any]] = []
        var truncated = false
        var refCounter = 0

        while let (el, depth) = stack.popLast() {
            if out.count >= maxElements {
                truncated = true
                break
            }
            if depth > 0 {
                let role = axStringAttr(el, kAXRoleAttribute) ?? "AXUnknown"
                let subrole = axStringAttr(el, kAXSubroleAttribute) ?? ""
                let title = axStringAttr(el, kAXTitleAttribute)
                let desc = axStringAttr(el, kAXDescriptionAttribute)
                let label = [title, desc].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                let rawValue = axValueString(el)
                let enabled = axBoolAttr(el, kAXEnabledAttribute) ?? true
                let isSecure = isSecureAXElement(role: role, subrole: subrole, label: label)

                if let elFrame = axFrame(el), elFrame.width >= 1, elFrame.height >= 1 {
                    let hasSemanticInfo = (label != nil) || (rawValue != nil) || isSecure || isInteractiveAXRole(role)
                    if hasSemanticInfo {
                        refCounter += 1
                        let relX = max(0.0, min(widthPt, (Double(elFrame.origin.x - winFrame.origin.x) / Double(winFrame.width)) * widthPt))
                        let relY = max(0.0, min(heightPt, (Double(elFrame.origin.y - winFrame.origin.y) / Double(winFrame.height)) * heightPt))
                        let relW = max(1.0, min(widthPt, (Double(elFrame.width) / Double(winFrame.width)) * widthPt))
                        let relH = max(1.0, min(heightPt, (Double(elFrame.height) / Double(winFrame.height)) * heightPt))

                        var item: [String: Any] = [
                            "ref": "e\(refCounter)",
                            "role": role,
                            "enabled": enabled,
                            "frame": [
                                "x": (relX * 10.0).rounded() / 10.0,
                                "y": (relY * 10.0).rounded() / 10.0,
                                "w": (relW * 10.0).rounded() / 10.0,
                                "h": (relH * 10.0).rounded() / 10.0
                            ]
                        ]
                        if isSecure {
                            item["secure"] = true
                            item["label"] = "[redacted]"
                            item["value"] = "[redacted]"
                        } else {
                            if let label {
                                item["label"] = String(label.prefix(120))
                            }
                            if let rawValue, !rawValue.isEmpty {
                                item["value"] = String(rawValue.prefix(200))
                            }
                        }
                        out.append(item)
                    }
                }
                // Never walk descendants of a secure field so nested password glyphs/labels cannot leak.
                if isSecure {
                    continue
                }
            }

            if depth < maxDepth {
                var childrenRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                   let children = childrenRef as? [AXUIElement] {
                    for child in children.reversed() {
                        stack.append((child, depth + 1))
                    }
                }
            }
        }
        return (out, truncated)
    }

    private func isSecureAXElement(role: String, subrole: String, label: String?) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
            return true
        }
        let lowerRole = role.lowercased()
        let lowerSub = subrole.lowercased()
        if lowerRole.contains("secure") || lowerSub.contains("secure") {
            return true
        }
        if let label {
            let lowerLabel = label.lowercased()
            if lowerLabel.contains("password") || lowerLabel.contains("passcode") || lowerLabel.contains("secret key") {
                return true
            }
        }
        return false
    }

    private func isInteractiveAXRole(_ role: String) -> Bool {
        switch role {
        case "AXButton", "AXTextField", "AXSecureTextField", "AXTextArea", "AXCheckBox",
             "AXRadioButton", "AXPopUpButton", "AXSlider", "AXSwitch", "AXLink",
             "AXTab", "AXMenuItem", "AXCell":
            return true
        default:
            return false
        }
    }

    private func axStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axValueString(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &ref) == .success, let val = ref else {
            return nil
        }
        if let s = val as? String { return s }
        if let n = val as? NSNumber { return n.stringValue }
        return nil
    }

    private func axBoolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        if let b = ref as? Bool { return b }
        if let n = ref as? NSNumber { return n.boolValue }
        return nil
    }

    private func axFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}

func parseHexToken16(_ hex: String) -> [UInt8]? {
    let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard clean.count == 32 else { return nil }
    var out: [UInt8] = []
    out.reserveCapacity(16)
    var idx = clean.startIndex
    for _ in 0..<16 {
        let next = clean.index(idx, offsetBy: 2)
        guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
        out.append(b)
        idx = next
    }
    return out
}

func resolveDeveloperDir() -> String {
    if let env = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !env.isEmpty {
        return env
    }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    proc.arguments = ["-p"]
    let pipe = Pipe()
    proc.standardOutput = pipe
    if (try? proc.run()) != nil {
        proc.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !out.isEmpty { return out }
    }
    return "/Applications/Xcode.app/Contents/Developer"
}

var udid = ""
var developerDir = ""
var serviceName = ""
var tokenHex = ""
var frameStreamMode = false
var controlOnlyMode = false
var noBootMode = false
var appearanceMode = "dark"

let args = CommandLine.arguments
var i = 1
while i < args.count {
    let a = args[i]
    if a == "--udid", i + 1 < args.count { udid = args[i + 1]; i += 2 }
    else if a == "--developer-dir", i + 1 < args.count { developerDir = args[i + 1]; i += 2 }
    else if a == "--service", i + 1 < args.count { serviceName = args[i + 1]; i += 2 }
    else if a == "--token", i + 1 < args.count { tokenHex = args[i + 1]; i += 2 }
    else if a == "--frame-stream" { frameStreamMode = true; i += 1 }
    else if a == "--control-only" { controlOnlyMode = true; i += 1 }
    else if a == "--no-boot" { noBootMode = true; i += 1 }
    else if a == "--appearance", i + 1 < args.count { appearanceMode = args[i + 1]; i += 2 }
    else { i += 1 }
}

if developerDir.isEmpty {
    developerDir = resolveDeveloperDir()
}

let token: [UInt8]
if frameStreamMode || controlOnlyMode {
    guard !udid.isEmpty else {
        fputs("{\"type\":\"error\",\"message\":\"Missing required --udid argument.\"}\n", stdout)
        fflush(stdout)
        exit(2)
    }
    token = []
} else {
    guard !udid.isEmpty, !serviceName.isEmpty, let parsed = parseHexToken16(tokenHex) else {
        fputs("{\"type\":\"error\",\"message\":\"Missing required --udid, --service, or 32-hex --token arguments.\"}\n", stdout)
        fflush(stdout)
        exit(2)
    }
    token = parsed
}

let runner = HeadlessSimulatorRunner(
    udid: udid,
    developerDir: developerDir,
    serviceName: serviceName,
    authToken: token,
    frameStreamMode: frameStreamMode,
    controlOnlyMode: controlOnlyMode,
    noBootMode: noBootMode,
    appearanceMode: appearanceMode
)

if runner.start() {
    RunLoop.main.run()
} else {
    exit(1)
}
