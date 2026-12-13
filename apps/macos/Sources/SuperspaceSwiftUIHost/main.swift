import AppKit
import SwiftUI
import QuartzCore
import IOSurface
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Darwin
import CMachIOSurface

/// Isolated, zero-Dock-icon offscreen SwiftUI preview host (`superspace-swiftui-host`).
///
/// Loads a single compiled preview `.dylib` via `dlopen` + `dlsym("superspace_make_view")`,
/// mounts the returned `NSHostingView` inside an offscreen borderless `NSWindow`, renders live
/// Retina frames into a double-buffered `IOSurface` (zero Screen Recording permission needed),
/// sends the Mach port over the authenticated `CMachIOSurface` channel, and forwards interactive
/// mouse, drag, scroll, resize, appearance, and keyboard events from stdin NDJSON.
final class PreviewHostRunner {
    private let dylibPath: String
    private let serviceName: String
    private let authToken: [UInt8]
    private let frameStreamMode: Bool
    private var widthPt: CGFloat
    private var heightPt: CGFloat
    private var scale: CGFloat
    private var appearanceMode: String
    private var lastStreamFrameTime: CFAbsoluteTime = 0

    private var dylibHandle: UnsafeMutableRawPointer?
    private var window: NSWindow!
    private var hostingView: NSView!

    private var surfaces: [IOSurface] = []
    private var surfaceLastGen: [UInt64] = []
    private var lastAckedGen: UInt64 = 0
    private var consecutiveSendFailures: Int = 0
    private var scratchPixels: UnsafeMutableRawPointer? = nil
    private var lastSentPixels: UnsafeMutableRawPointer? = nil
    private var scratchContext: CGContext? = nil
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var hasLastSentFrame: Bool = false
    private var scratchBytesPerRow: Int = 0
    private var scratchByteCount: Int = 0
    private var surfacePixelSize: (Int, Int) = (0, 0)
    private var nextSurfaceIdx: Int = 0
    private var frameGeneration: UInt64 = 0

    private var activeBurstUntil: CFAbsoluteTime = 0
    private var consecutiveUnchangedFrames: Int = 0
    private var forceNextRender: Bool = true
    private var renderTimer: Timer?
    private var timerInterval: TimeInterval = 0
    private var eventNumber: Int = 1

    deinit {
        renderTimer?.invalidate()
        scratchContext = nil
        if let p = scratchPixels { free(p) }
        if let p = lastSentPixels { free(p) }
    }

    init(
        dylibPath: String,
        serviceName: String,
        authToken: [UInt8],
        frameStreamMode: Bool = false,
        widthPt: CGFloat,
        heightPt: CGFloat,
        scale: CGFloat,
        appearanceMode: String
    ) {
        self.dylibPath = dylibPath
        self.serviceName = serviceName
        self.authToken = authToken
        self.frameStreamMode = frameStreamMode
        self.widthPt = max(120, min(2400, widthPt))
        self.heightPt = max(120, min(2000, heightPt))
        self.scale = max(1.0, min(3.0, scale))
        self.appearanceMode = appearanceMode
    }

    func emitJSON(_ obj: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let str = String(data: data, encoding: .utf8) {
            fputs(str + "\n", stdout)
            fflush(stdout)
        }
    }

    func start() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        guard let handle = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "dlopen failed"
            emitJSON(["type": "error", "message": "Failed to load SwiftUI preview library: \(err)"])
            return false
        }
        dylibHandle = handle

        guard let sym = dlsym(handle, "superspace_make_view") else {
            let err = dlerror().map { String(cString: $0) } ?? "missing symbol superspace_make_view"
            emitJSON(["type": "error", "message": "Preview entrypoint missing: \(err)"])
            return false
        }

        typealias MakeViewFn = @convention(c) () -> UnsafeMutableRawPointer?
        let makeView = unsafeBitCast(sym, to: MakeViewFn.self)
        guard let rawPtr = makeView(),
              let viewObj = Unmanaged<AnyObject>.fromOpaque(rawPtr).takeRetainedValue() as? NSView else {
            emitJSON(["type": "error", "message": "Preview factory did not return an NSView."])
            return false
        }
        hostingView = viewObj

        let rect = NSRect(x: -12000, y: -12000, width: widthPt, height: heightPt)
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = (appearanceMode == "light")
            ? NSColor(red: 0.96, green: 0.965, blue: 0.975, alpha: 1.0)
            : NSColor(red: 0.043, green: 0.045, blue: 0.055, alpha: 1.0)
        win.appearance = NSAppearance(named: appearanceMode == "light" ? .aqua : .darkAqua)

        hostingView.frame = NSRect(x: 0, y: 0, width: widthPt, height: heightPt)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.wantsLayer = true
        win.contentView = hostingView
        win.orderFront(nil)
        self.window = win

        triggerBurst(seconds: 1.5, force: true)
        startStdinReader()
        emitJSON(["type": "ready"])
        return true
    }

    private func scheduleTimer(interval: TimeInterval) {
        if abs(timerInterval - interval) < 0.001 && renderTimer != nil { return }
        renderTimer?.invalidate()
        timerInterval = interval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        timer.tolerance = (interval <= 0.025) ? 0.001 : (interval * 0.1)
        renderTimer = timer
    }

    private func triggerBurst(seconds: Double, force: Bool = false) {
        activeBurstUntil = max(activeBurstUntil, CFAbsoluteTimeGetCurrent() + seconds)
        if force { forceNextRender = true }
        scheduleTimer(interval: 1.0 / 60.0)
    }

    private func ensureSurfaces(widthPx: Int, heightPx: Int) {
        guard surfacePixelSize.0 != widthPx || surfacePixelSize.1 != heightPx || surfaces.count < 3 || scratchPixels == nil else { return }
        surfaces.removeAll()
        surfaceLastGen.removeAll()
        let props: [IOSurfacePropertyKey: Any] = [
            .width: widthPx,
            .height: heightPx,
            .bytesPerElement: 4,
            .pixelFormat: kCVPixelFormatType_32BGRA
        ]
        // Quad-buffered IOSurface pool with generation tracking so no surface is overwritten while displayed.
        for _ in 0..<4 {
            if let s = IOSurface(properties: props) {
                surfaces.append(s)
                surfaceLastGen.append(0)
            }
        }
        scratchContext = nil
        if let old = scratchPixels {
            free(old)
            scratchPixels = nil
        }
        if let old = lastSentPixels {
            free(old)
            lastSentPixels = nil
        }
        hasLastSentFrame = false
        let bpr = ((widthPx * 4) + 63) & ~63
        let total = bpr * heightPx
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        if total > 0, let buf = malloc(total), let prevBuf = malloc(total) {
            scratchPixels = buf
            lastSentPixels = prevBuf
            scratchBytesPerRow = bpr
            scratchByteCount = total
            scratchContext = CGContext(
                data: buf,
                width: widthPx,
                height: heightPx,
                bitsPerComponent: 8,
                bytesPerRow: bpr,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        } else {
            if let old = scratchPixels { free(old); scratchPixels = nil }
            scratchBytesPerRow = 0
            scratchByteCount = 0
        }
        surfacePixelSize = (widthPx, heightPx)
        nextSurfaceIdx = 0
    }

    private func tick() {
        let now = CFAbsoluteTimeGetCurrent()
        let inBurst = (now <= activeBurstUntil)

        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let wPx = max(2, Int((widthPt * scale).rounded()))
        let hPx = max(2, Int((heightPt * scale).rounded()))
        ensureSurfaces(widthPx: wPx, heightPx: hPx)
        guard let scratch = scratchPixels, scratchBytesPerRow > 0 else { return }
        if !frameStreamMode && surfaces.isEmpty { return }

        let cs = colorSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        // Render offscreen into our cached scratch CGContext first (zero IOSurface contention when static!).
        if let ctx = scratchContext {
            if appearanceMode == "light" {
                ctx.setFillColor(red: 0.96, green: 0.965, blue: 0.975, alpha: 1.0)
            } else {
                ctx.setFillColor(red: 0.043, green: 0.045, blue: 0.055, alpha: 1.0)
            }
            ctx.fill(CGRect(x: 0, y: 0, width: wPx, height: hPx))

            // `NSHostingView.layer` uses top-left SwiftUI geometry while `CGContext` has y=0 at the bottom
            // (memory row hPx-1). Flipping vertically places SwiftUI y=0 into IOSurface memory row 0,
            // matching Metal's top-left texture UV (0, 0) right-side-up.
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(hPx))
            ctx.scaleBy(x: scale, y: -scale)
            hostingView.layer?.render(in: ctx)
            ctx.restoreGState()
        }

        // Exact NEON-accelerated full-frame comparison so even a 1-pixel change is never missed.
        let unchanged = hasLastSentFrame && (lastSentPixels != nil) && (memcmp(scratch, lastSentPixels!, scratchByteCount) == 0)
        if !forceNextRender && unchanged {
            consecutiveUnchangedFrames += 1
            // Only step down once BOTH the active burst window AND multiple consecutive idle ticks have elapsed,
            // preventing continuous 60fps animations from hiccuping down to 2Hz on a single jitter tick.
            if !inBurst && consecutiveUnchangedFrames >= 6 {
                scheduleTimer(interval: consecutiveUnchangedFrames >= 18 ? 0.5 : (1.0 / 12.0))
            }
            return
        }

        // Pixels changed: ALWAYS extend the active burst window so continuous animations stay locked at 60Hz.
        consecutiveUnchangedFrames = 0
        activeBurstUntil = max(activeBurstUntil, now + 0.85)
        scheduleTimer(interval: frameStreamMode ? (1.0 / 24.0) : (1.0 / 60.0))

        if frameStreamMode {
            // Throttle remote frame stream to <= 16fps and respect backpressure unless forced or stale > 0.6s.
            let elapsedSinceStream = now - lastStreamFrameTime
            if !forceNextRender && elapsedSinceStream < 0.06 {
                return
            }
            if frameGeneration > 0 && frameGeneration > lastAckedGen && (frameGeneration - lastAckedGen) >= 2 && elapsedSinceStream < 0.6 {
                return
            }
            guard let provider = CGDataProvider(dataInfo: nil, data: scratch, size: scratchByteCount, releaseData: { _, _, _ in }),
                  let cgImg = CGImage(
                    width: wPx,
                    height: hPx,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: scratchBytesPerRow,
                    space: cs,
                    bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                  ) else { return }
            let mutableData = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cgImg, nil)
            guard CGImageDestinationFinalize(dest) else { return }
            let b64 = (mutableData as Data).base64EncodedString()
            let nextGen = frameGeneration &+ 1
            lastStreamFrameTime = now
            forceNextRender = false
            if let prev = lastSentPixels {
                memcpy(prev, scratch, scratchByteCount)
                hasLastSentFrame = true
            }
            frameGeneration = nextGen
            emitJSON([
                "type": "frame",
                "width": wPx,
                "height": hPx,
                "gen": nextGen,
                "pngBase64": b64
            ])
            return
        }

        // Pick a pool surface whose last-sent generation has been retired (< lastAckedGen) or unused (0).
        // If all pool buffers are still potentially in-flight on the GPU, allocate a fresh one-off IOSurface
        // so CPU writes can NEVER race with Metal sampling!
        var chosenIdx: Int? = nil
        for offset in 0..<surfaces.count {
            let idx = (nextSurfaceIdx + offset) % surfaces.count
            let g = surfaceLastGen[idx]
            if g == 0 || (lastAckedGen > 0 && g < lastAckedGen) {
                chosenIdx = idx
                break
            }
        }
        let surface: IOSurface
        if let idx = chosenIdx {
            surface = surfaces[idx]
        } else {
            let props: [IOSurfacePropertyKey: Any] = [
                .width: wPx,
                .height: hPx,
                .bytesPerElement: 4,
                .pixelFormat: kCVPixelFormatType_32BGRA
            ]
            guard let fresh = IOSurface(properties: props) else { return }
            surface = fresh
        }

        IOSurfaceLock(surface, [], nil)
        let dstBase = IOSurfaceGetBaseAddress(surface)
        let dstBpr = IOSurfaceGetBytesPerRow(surface)
        let copyBytes = min(scratchBytesPerRow, dstBpr)
        if scratchBytesPerRow == dstBpr {
            memcpy(dstBase, scratch, min(scratchByteCount, dstBpr * hPx))
        } else {
            for y in 0..<hPx {
                memcpy(dstBase.advanced(by: y * dstBpr), scratch.advanced(by: y * scratchBytesPerRow), copyBytes)
            }
        }
        IOSurfaceUnlock(surface, [], nil)

        let nextGen = frameGeneration &+ 1
        let rc = serviceName.withCString { cName in
            authToken.withUnsafeBufferPointer { tokBuf -> Int32 in
                guard let tokBase = tokBuf.baseAddress else { return -1 }
                return superspace_mach_sender_send(
                    cName,
                    tokBase,
                    surface,
                    UInt32(wPx),
                    UInt32(hPx),
                    nextGen
                )
            }
        }
        if rc == 0 {
            consecutiveSendFailures = 0
            forceNextRender = false
            if let prev = lastSentPixels {
                memcpy(prev, scratch, scratchByteCount)
                hasLastSentFrame = true
            }
            frameGeneration = nextGen
            if let idx = chosenIdx {
                surfaceLastGen[idx] = nextGen
                nextSurfaceIdx = (idx + 1) % surfaces.count
            }
        } else {
            consecutiveSendFailures += 1
            if frameGeneration == 0 || consecutiveSendFailures >= 5 {
                emitJSON(["type": "error", "message": "Mach IOSurface send failed (rc=\(rc))."])
                exit(1)
            }
        }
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
                DispatchQueue.main.async { [weak self] in
                    self?.handleCommand(type: type, obj: obj)
                }
            }
            // Parent closed stdin -> exit cleanly so zero orphan helpers survive.
            DispatchQueue.main.async {
                exit(0)
            }
        }
    }

    private func handleCommand(type: String, obj: [String: Any]) {
        switch type {
        case "quit":
            exit(0)
        case "frameAck":
            if let gen = obj["gen"] as? UInt64 {
                lastAckedGen = min(frameGeneration, max(lastAckedGen, gen))
            } else if let genInt = obj["gen"] as? Int, genInt > 0 {
                lastAckedGen = min(frameGeneration, max(lastAckedGen, UInt64(genInt)))
            }
        case "resize":
            if let w = obj["width"] as? Double, let h = obj["height"] as? Double {
                let s = (obj["scale"] as? Double) ?? Double(scale)
                widthPt = max(120, min(2400, CGFloat(w)))
                heightPt = max(120, min(2000, CGFloat(h)))
                scale = max(1.0, min(3.0, CGFloat(s)))
                window.setContentSize(NSSize(width: widthPt, height: heightPt))
                hostingView.frame = NSRect(x: 0, y: 0, width: widthPt, height: heightPt)
                triggerBurst(seconds: 0.6, force: true)
            }
        case "appearance":
            let mode = (obj["mode"] as? String) == "light" ? "light" : "dark"
            appearanceMode = mode
            window.appearance = NSAppearance(named: mode == "light" ? .aqua : .darkAqua)
            window.backgroundColor = (mode == "light")
                ? NSColor(red: 0.96, green: 0.965, blue: 0.975, alpha: 1.0)
                : NSColor(red: 0.043, green: 0.045, blue: 0.055, alpha: 1.0)
            triggerBurst(seconds: 0.8, force: true)
        case "mouseDown", "mouseUp", "mouseMove", "mouseDragged":
            let x = CGFloat((obj["x"] as? Double) ?? 0)
            let yTop = CGFloat((obj["y"] as? Double) ?? 0)
            let pt = NSPoint(x: x, y: heightPt - yTop)
            let clickCount = (obj["clickCount"] as? Int) ?? 1
            let button = (obj["button"] as? Int) ?? 0
            let evType: NSEvent.EventType
            switch type {
            case "mouseDown": evType = (button == 1) ? .rightMouseDown : .leftMouseDown
            case "mouseUp": evType = (button == 1) ? .rightMouseUp : .leftMouseUp
            case "mouseDragged": evType = (button == 1) ? .rightMouseDragged : .leftMouseDragged
            default: evType = .mouseMoved
            }
            eventNumber += 1
            if let ev = NSEvent.mouseEvent(
                with: evType,
                location: pt,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: eventNumber,
                clickCount: clickCount,
                pressure: (type == "mouseDown" || type == "mouseDragged") ? 1.0 : 0.0
            ) {
                window.sendEvent(ev)
                triggerBurst(seconds: type == "mouseMove" ? 0.35 : 1.2, force: type != "mouseMove")
            }
        case "scroll":
            let x = CGFloat((obj["x"] as? Double) ?? Double(widthPt * 0.5))
            let yTop = CGFloat((obj["y"] as? Double) ?? Double(heightPt * 0.5))
            let dx = Int32(((obj["dx"] as? Double) ?? 0).rounded())
            let dy = Int32(((obj["dy"] as? Double) ?? 0).rounded())
            if let cgEv = CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: dy,
                wheel2: dx,
                wheel3: 0
            ) {
                cgEv.location = CGPoint(x: window.frame.minX + x, y: window.frame.minY + yTop)
                if let nsEv = NSEvent(cgEvent: cgEv) {
                    window.sendEvent(nsEv)
                    triggerBurst(seconds: 0.8, force: true)
                }
            }
        case "keyDown":
            let chars = (obj["chars"] as? String) ?? ""
            let keyCode = UInt16((obj["keyCode"] as? Int) ?? 0)
            let modsRaw = UInt((obj["modifiers"] as? Int) ?? 0)
            if let ev = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: NSEvent.ModifierFlags(rawValue: modsRaw),
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: chars,
                isARepeat: false,
                keyCode: keyCode
            ) {
                window.sendEvent(ev)
                triggerBurst(seconds: 0.6, force: true)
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

// Parse CLI flags
var dylibPath = ""
var serviceName = ""
var tokenHex = ""
var frameStreamMode = false
var widthPt: CGFloat = 520
var heightPt: CGFloat = 600
var scale: CGFloat = 2.0
var appearanceMode = "dark"

let args = CommandLine.arguments
var i = 1
while i < args.count {
    let a = args[i]
    if a == "--dylib", i + 1 < args.count { dylibPath = args[i + 1]; i += 2 }
    else if a == "--service", i + 1 < args.count { serviceName = args[i + 1]; i += 2 }
    else if a == "--token", i + 1 < args.count { tokenHex = args[i + 1]; i += 2 }
    else if a == "--frame-stream" { frameStreamMode = true; i += 1 }
    else if a == "--width", i + 1 < args.count { widthPt = CGFloat(Double(args[i + 1]) ?? 520); i += 2 }
    else if a == "--height", i + 1 < args.count { heightPt = CGFloat(Double(args[i + 1]) ?? 600); i += 2 }
    else if a == "--scale", i + 1 < args.count { scale = CGFloat(Double(args[i + 1]) ?? 2.0); i += 2 }
    else if a == "--appearance", i + 1 < args.count { appearanceMode = args[i + 1]; i += 2 }
    else { i += 1 }
}

let token: [UInt8]
if frameStreamMode {
    guard !dylibPath.isEmpty else {
        fputs("{\"type\":\"error\",\"message\":\"Missing required --dylib argument.\"}\n", stdout)
        fflush(stdout)
        exit(2)
    }
    token = []
} else {
    guard !dylibPath.isEmpty, !serviceName.isEmpty, let parsed = parseHexToken16(tokenHex) else {
        fputs("{\"type\":\"error\",\"message\":\"Missing required --dylib, --service, or 32-hex --token arguments.\"}\n", stdout)
        fflush(stdout)
        exit(2)
    }
    token = parsed
}

let runner = PreviewHostRunner(
    dylibPath: dylibPath,
    serviceName: serviceName,
    authToken: token,
    frameStreamMode: frameStreamMode,
    widthPt: widthPt,
    heightPt: heightPt,
    scale: scale,
    appearanceMode: appearanceMode
)

if runner.start() {
    RunLoop.main.run()
} else {
    exit(1)
}
