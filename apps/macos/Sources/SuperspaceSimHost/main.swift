import Foundation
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
        appearanceMode: String
    ) {
        self.udid = udid
        self.developerDir = developerDir
        self.serviceName = serviceName
        self.authToken = authToken
        self.frameStreamMode = frameStreamMode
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
        guard let h = ss_sim_open(udid, developerDir, dirtyCb, selfPtr, &errBuf, errBuf.count, &shouldFallback) else {
            let msg = String(cString: errBuf)
            var payload: [String: Any] = ["type": "error", "message": msg.isEmpty ? "Failed to attach headless Simulator" : msg]
            if shouldFallback {
                payload["fallback"] = "screencapture"
            }
            emitJSON(payload)
            return false
        }
        simHandle = h
        _ = ss_sim_set_appearance(h, appearanceMode == "light")
        startStdinReader()
        startPumpTimer()
        emitJSON(["type": "ready"])
        markDirty()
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
        default:
            break
        }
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
    else if a == "--appearance", i + 1 < args.count { appearanceMode = args[i + 1]; i += 2 }
    else { i += 1 }
}

if developerDir.isEmpty {
    developerDir = resolveDeveloperDir()
}

let token: [UInt8]
if frameStreamMode {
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
    appearanceMode: appearanceMode
)

if runner.start() {
    RunLoop.main.run()
} else {
    exit(1)
}
