import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Metal
import QuartzCore
import simd
import SuperspaceCore

/// Strictly non-activating full-display floating panel for bidirectional Liquid Desktop Ink (one per `NSScreen`).
private final class NonActivatingInkPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Breaks `CADisplayLink`'s strong target retention so `DesktopInkOverlayWindow.deinit` always runs cleanly.
private final class WeakInkDisplayLinkProxy: NSObject {
    weak var owner: DesktopInkOverlayWindow?

    init(owner: DesktopInkOverlayWindow) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        owner?.stepFrameOnMain(link)
    }
}

/// Transparent canvas NSView forwarding freehand mouse strokes only while drawing mode is armed.
private final class DesktopInkCanvasView: NSView {
    var onPointerDown: ((CGPoint) -> Void)?
    var onPointerDrag: ((CGPoint) -> Void)?
    var onPointerUp: ((CGPoint) -> Void)?
    var onCancelDrawing: (() -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        onPointerDown?(localPt)
    }

    override func mouseDragged(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        onPointerDrag?(localPt)
    }

    override func mouseUp(with event: NSEvent) {
        let localPt = convert(event.locationInWindow, from: nil)
        onPointerUp?(localPt)
    }

    override func rightMouseDown(with event: NSEvent) {
        onCancelDrawing?()
    }
}

/// Shared Metal pipeline compiling a lightweight analytic antialiased Liquid Ink ribbon & orb-ripple shader.
/// Falls back cleanly to `nil` in headless CI environments where `MTLCreateSystemDefaultDevice()` is unavailable.
private final class DesktopInkMetalEngine {
    struct Uniforms {
        var coreColor: SIMD4<Float>
        var glowColor: SIMD4<Float>
        var haloColor: SIMD4<Float>
        var viewportSize: SIMD2<Float>
        var pad0: SIMD2<Float>
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let pipelineState: MTLRenderPipelineState

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct InkVertex {
        float2 position;
        float2 uv;
        float alpha;
        float mode; // 0 = ribbon, 1 = rounded cap/dot, 2 = orb ripple ring
    };

    struct InkUniforms {
        float4 coreColor;
        float4 glowColor;
        float4 haloColor;
        float2 viewportSize;
        float2 pad0;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
        float alpha;
        float mode;
    };

    vertex VertexOut ink_ribbon_vertex(
        const device InkVertex* vertices [[buffer(0)]],
        constant InkUniforms& u [[buffer(1)]],
        uint vid [[vertex_id]]
    ) {
        InkVertex v = vertices[vid];
        float2 safeSize = max(u.viewportSize, float2(1.0, 1.0));
        float ndcX = (v.position.x / safeSize.x) * 2.0 - 1.0;
        float ndcY = 1.0 - (v.position.y / safeSize.y) * 2.0;

        VertexOut out;
        out.position = float4(ndcX, ndcY, 0.0, 1.0);
        out.uv = v.uv;
        out.alpha = v.alpha;
        out.mode = v.mode;
        return out;
    }

    fragment float4 ink_ribbon_fragment(
        VertexOut in [[stage_in]],
        constant InkUniforms& u [[buffer(1)]]
    ) {
        if (in.mode > 1.5) {
            // Analytic luminous orb-absorption ripple ring
            float r = length(in.uv);
            float ringDist = abs(r - 0.72);
            float ringCore = 1.0 - smoothstep(0.035, 0.085, ringDist);
            float ringGlow = exp(-ringDist * ringDist * 42.0) * 0.42;
            float a = saturate((ringCore * 0.90 + ringGlow) * in.alpha);
            float3 rgb = mix(u.glowColor.rgb, u.coreColor.rgb, ringCore);
            return float4(rgb * a, a);
        }

        // Ribbon (mode == 0) uses transverse |uv.y|; rounded cap (mode == 1) uses radial length(uv)
        float d = (in.mode > 0.5) ? length(in.uv) : abs(in.uv.y);
        if (d >= 1.0) {
            discard_fragment();
        }

        // Crisp antialiased calligraphic core + subtle contrast halo + luminous monochrome mist
        float core = 1.0 - smoothstep(0.27, 0.41, d);
        float contrastRing = (1.0 - smoothstep(0.38, 0.62, d)) * (1.0 - core);
        float mist = exp(-d * d * 4.6) * 0.36;

        float3 rgb = u.haloColor.rgb * contrastRing * u.haloColor.a
                   + u.glowColor.rgb * mist * u.glowColor.a
                   + u.coreColor.rgb * core * u.coreColor.a;
        float a = saturate((core * u.coreColor.a + contrastRing * u.haloColor.a * 0.72 + mist * u.glowColor.a) * in.alpha);
        return float4(rgb * in.alpha, a);
    }
    """

    static let shared: DesktopInkMetalEngine? = DesktopInkMetalEngine()

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
              let vertexFn = library.makeFunction(name: "ink_ribbon_vertex"),
              let fragmentFn = library.makeFunction(name: "ink_ribbon_fragment") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].rgbBlendOperation = .add
        desc.colorAttachments[0].alphaBlendOperation = .add
        desc.colorAttachments[0].sourceRGBBlendFactor = .one
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        desc.colorAttachments[0].sourceAlphaBlendFactor = .one
        desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        self.device = device
        self.commandQueue = queue
        self.pipelineState = pipeline
    }
}

/// Per-screen `NSPanel` ink canvas backed by a transparent `CAMetalLayer` (with automatic CoreGraphics fallback).
private final class ScreenInkSlot {
    var descriptor: DesktopScreenDescriptor
    let panel: NonActivatingInkPanel
    let canvasView: DesktopInkCanvasView
    let metalLayer: CAMetalLayer?
    let fallbackLayer: CALayer?
    var hasRenderedInk: Bool = false

    init(
        descriptor: DesktopScreenDescriptor,
        metalEngine: DesktopInkMetalEngine?,
        onDown: @escaping (CGPoint) -> Void,
        onDrag: @escaping (CGPoint) -> Void,
        onUp: @escaping (CGPoint) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.descriptor = descriptor
        let p = NonActivatingInkPanel(
            contentRect: descriptor.appKitFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) + 3)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false

        let localBounds = CGRect(origin: .zero, size: descriptor.appKitFrame.size)
        let view = DesktopInkCanvasView(frame: localBounds)
        view.wantsLayer = true
        let root = CALayer()
        root.frame = localBounds
        root.isGeometryFlipped = true
        root.contentsScale = descriptor.backingScaleFactor
        root.backgroundColor = NSColor.clear.cgColor

        if let engine = metalEngine {
            let mLayer = CAMetalLayer()
            mLayer.device = engine.device
            mLayer.pixelFormat = .bgra8Unorm
            mLayer.isOpaque = false
            mLayer.framebufferOnly = true
            mLayer.displaySyncEnabled = false
            mLayer.frame = localBounds
            mLayer.contentsScale = descriptor.backingScaleFactor
            mLayer.drawableSize = CGSize(
                width: max(1, (localBounds.width * descriptor.backingScaleFactor).rounded()),
                height: max(1, (localBounds.height * descriptor.backingScaleFactor).rounded())
            )
            root.addSublayer(mLayer)
            self.metalLayer = mLayer
            self.fallbackLayer = nil
        } else {
            let fb = CALayer()
            fb.frame = localBounds
            fb.contentsScale = descriptor.backingScaleFactor
            root.addSublayer(fb)
            self.metalLayer = nil
            self.fallbackLayer = fb
        }

        view.layer = root
        view.onPointerDown = onDown
        view.onPointerDrag = onDrag
        view.onPointerUp = onUp
        view.onCancelDrawing = onCancel
        p.contentView = view

        self.panel = p
        self.canvasView = view
    }

    func updateGeometry(_ newDescriptor: DesktopScreenDescriptor) {
        descriptor = newDescriptor
        if panel.frame != newDescriptor.appKitFrame {
            panel.setFrame(newDescriptor.appKitFrame, display: false)
        }
        let localBounds = CGRect(origin: .zero, size: newDescriptor.appKitFrame.size)
        canvasView.frame = localBounds
        canvasView.layer?.frame = localBounds
        canvasView.layer?.contentsScale = newDescriptor.backingScaleFactor
        if let mLayer = metalLayer {
            mLayer.frame = localBounds
            mLayer.contentsScale = newDescriptor.backingScaleFactor
            mLayer.drawableSize = CGSize(
                width: max(1, (localBounds.width * newDescriptor.backingScaleFactor).rounded()),
                height: max(1, (localBounds.height * newDescriptor.backingScaleFactor).rounded())
            )
        }
        if let fb = fallbackLayer {
            fb.frame = localBounds
            fb.contentsScale = newDescriptor.backingScaleFactor
        }
    }

    @discardableResult
    func renderMetal(
        vertices: [DesktopInkRibbonVertex],
        engine: DesktopInkMetalEngine,
        lightMode: Bool
    ) -> Bool {
        guard let mLayer = metalLayer else { return true }
        if vertices.isEmpty && !hasRenderedInk {
            return true
        }
        guard let drawable = mLayer.nextDrawable(),
              let cmdBuffer = engine.commandQueue.makeCommandBuffer() else {
            return false
        }

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)

        guard let encoder = cmdBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
            return false
        }

        if !vertices.isEmpty {
            let core: SIMD4<Float>
            let glow: SIMD4<Float>
            let halo: SIMD4<Float>
            if lightMode {
                // Deep obsidian ink with soft crisp highlight separation in Light Opal
                core = SIMD4<Float>(0.07, 0.075, 0.09, 0.94)
                glow = SIMD4<Float>(0.14, 0.15, 0.18, 0.45)
                halo = SIMD4<Float>(1.0, 1.0, 1.0, 0.65)
            } else {
                // Luminous platinum/white mist ink with subtle obsidian contrast rim in Dark Obsidian
                core = SIMD4<Float>(0.97, 0.98, 1.0, 0.95)
                glow = SIMD4<Float>(0.88, 0.91, 0.98, 0.56)
                halo = SIMD4<Float>(0.04, 0.04, 0.06, 0.58)
            }
            var uniforms = DesktopInkMetalEngine.Uniforms(
                coreColor: core,
                glowColor: glow,
                haloColor: halo,
                viewportSize: SIMD2<Float>(Float(descriptor.appKitFrame.width), Float(descriptor.appKitFrame.height)),
                pad0: .zero
            )
            encoder.setRenderPipelineState(engine.pipelineState)
            let byteLength = vertices.count * MemoryLayout<DesktopInkRibbonVertex>.stride
            if let vBuf = engine.device.makeBuffer(bytes: vertices, length: byteLength, options: .storageModeShared) {
                encoder.setVertexBuffer(vBuf, offset: 0, index: 0)
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<DesktopInkMetalEngine.Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<DesktopInkMetalEngine.Uniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertices.count)
            }
            hasRenderedInk = true
        } else {
            hasRenderedInk = false
        }

        encoder.endEncoding()
        cmdBuffer.present(drawable)
        cmdBuffer.commit()
        return true
    }

    func renderCoreGraphicsFallback(
        paths: [CGPath],
        rippleCenter: CGPoint?,
        rippleRadius: CGFloat,
        easedProgress: Double,
        lightMode: Bool
    ) {
        guard let container = fallbackLayer else { return }
        let scale = descriptor.backingScaleFactor
        let primaryColor = (lightMode
            ? NSColor(calibratedWhite: 0.08, alpha: CGFloat(0.92 * (1.0 - easedProgress * 0.85)))
            : NSColor(calibratedWhite: 0.97, alpha: CGFloat(0.94 * (1.0 - easedProgress * 0.85)))).cgColor
        let haloColor = (lightMode
            ? NSColor(calibratedWhite: 1.0, alpha: CGFloat(0.58 * (1.0 - easedProgress)))
            : NSColor(calibratedWhite: 0.04, alpha: CGFloat(0.55 * (1.0 - easedProgress)))).cgColor

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.sublayers?.forEach { $0.removeFromSuperlayer() }

        for path in paths {
            let halo = CAShapeLayer()
            halo.path = path
            halo.fillColor = nil
            halo.strokeColor = haloColor
            halo.lineWidth = CGFloat(max(1.5, 6.4 * (1.0 - easedProgress * 0.55)))
            halo.lineCap = .round
            halo.lineJoin = .round
            halo.contentsScale = scale
            container.addSublayer(halo)

            let main = CAShapeLayer()
            main.path = path
            main.fillColor = nil
            main.strokeColor = primaryColor
            main.lineWidth = CGFloat(max(1.0, 2.9 * (1.0 - easedProgress * 0.55)))
            main.lineCap = .round
            main.lineJoin = .round
            main.contentsScale = scale
            container.addSublayer(main)
        }

        if let orb = rippleCenter, easedProgress > 0.02 && easedProgress < 0.98 {
            let rect = CGRect(
                x: orb.x - rippleRadius,
                y: orb.y - rippleRadius,
                width: rippleRadius * 2.0,
                height: rippleRadius * 2.0
            )
            let ring = CAShapeLayer()
            ring.path = CGPath(ellipseIn: rect, transform: nil)
            ring.fillColor = nil
            ring.strokeColor = primaryColor
            ring.lineWidth = 1.6
            ring.contentsScale = scale
            container.addSublayer(ring)
        }

        CATransaction.commit()
        hasRenderedInk = !paths.isEmpty || rippleCenter != nil
    }

    func clearRenderedContent(engine: DesktopInkMetalEngine?) {
        if let engine, metalLayer != nil {
            renderMetal(vertices: [], engine: engine, lightMode: false)
        } else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fallbackLayer?.sublayers?.forEach { $0.removeFromSuperlayer() }
            CATransaction.commit()
            hasRenderedInk = false
        }
    }

    func teardown() {
        panel.ignoresMouseEvents = true
        panel.orderOut(nil)
        panel.close()
    }
}

/// Native per-screen bidirectional Liquid Ink overlay & deictic pointer/AX freezer powered by
/// GPU-accelerated Metal (`CAMetalLayer`) + 120Hz ProMotion `CADisplayLink` (with CoreGraphics fallback
/// and strict 0Hz idle suspension).
///
/// Invariants:
/// - One borderless `.nonactivatingPanel` `NSPanel` per `NSScreen` (works seamlessly across negative
///   secondary displays, Separate Spaces, and mixed Retina / non-Retina DPI).
/// - `ignoresMouseEvents = true` whenever NOT actively drawing so the user's desktop stays 100% pass-through.
/// - Captures smooth freehand strokes into pure `DesktopInkState`, renders velocity-tapered Catmull-Rom
///   luminous monochrome ink ribbons, freezes `DesktopDeicticSnapshot` on stroke start or speech onset
///   (respecting `DesktopTargetDenylist` and `IsSecureEventInputEnabled()`), and animates fluid 120Hz
///   curved orb ripple absorption into Ari's orb center.
final class DesktopInkOverlayWindow: @unchecked Sendable {
    private let lock = NSLock()
    private var inkState = DesktopInkState()
    private var deicticFreeze = DesktopDeicticFreeze()
    private var drawingModeActive: Bool = false
    private var suppressPresentation: Bool = false
    private var lightMode: Bool = false

    // Main-thread per-screen panel pool & 120Hz CADisplayLink
    private var screenSlots: [String: ScreenInkSlot] = [:]
    private var cachedScreenSpace = DesktopScreenSpace(screens: [])
    private var displayLink: CADisplayLink?
    private var screenObserver: NSObjectProtocol?

    private var needsRender: Bool = false
    private var consecutiveDrawableRetryCount: Int = 0
    private var isAbsorbing: Bool = false
    private var absorptionStartSec: CFTimeInterval = 0
    private var absorptionDurationSec: CFTimeInterval = 0.34
    private var absorptionTargetGlobalPt: CGPoint = .zero
    private var absorptionCompletion: (() -> Void)?
    private var isFadingOut: Bool = false
    private var fadeStartSec: CFTimeInterval = 0
    private let fadeDurationSec: CFTimeInterval = 0.16

    /// Optional callback invoked on the main queue whenever a freehand stroke finishes.
    var onStrokeCommitted: ((_ snapshot: DesktopDeicticSnapshot?, _ inkRevision: UInt64) -> Void)?
    /// End-to-end callback invoked on the main queue when a user completes a freehand stroke (>= 3 points).
    var onStrokeCompleted: ((_ snapshot: DesktopDeicticSnapshot, _ strokePointsGlobalPt: [CGPoint], _ boundsGlobalPt: CGRect) -> Void)?
    /// Notifies the host shell on the main queue whenever drawing mode arms or disarms.
    var onDrawingModeChanged: ((Bool) -> Void)?

    init(suppressPresentation: Bool = false) {
        self.suppressPresentation = suppressPresentation
    }

    deinit {
        let slotsRef = screenSlots
        let linkRef = displayLink
        let obsRef = screenObserver
        DispatchQueue.main.async {
            linkRef?.invalidate()
            if let obsRef {
                NotificationCenter.default.removeObserver(obsRef)
            }
            for slot in slotsRef.values {
                slot.teardown()
            }
        }
    }

    var isDrawingModeActive: Bool {
        lock.withLock { drawingModeActive }
    }

    var hasInkContent: Bool {
        lock.withLock { !inkState.isEmpty }
    }

    var currentInkRevision: UInt64 {
        lock.withLock { inkState.inkRevision }
    }

    var latestDeicticSnapshot: DesktopDeicticSnapshot? {
        lock.withLock { deicticFreeze.latestSnapshot }
    }

    /// Denylist-safe wire dictionary for the most recent frozen deictic snapshot.
    var latestFrozenDeicticSnapshotWire: [String: Any]? {
        guard let snap = latestDeicticSnapshot else { return nil }
        if DesktopTargetDenylist.isDenied(bundleId: snap.bundleId, appName: snap.appName) {
            return nil
        }
        return snap.wireDictionary
    }

    /// Returns the frozen `deicticContext` wire dictionary ONLY when its target matches the active
    /// grant's posture & scope — never leaking an unrelated app or window's AX title onto a scoped
    /// `App` or `Guide` RPC.
    func deicticContextMatching(
        posture: String,
        pid: Int32,
        windowId: UInt32?,
        bundleId: String?
    ) -> [String: Any]? {
        guard let snap = latestDeicticSnapshot else { return nil }
        if DesktopTargetDenylist.isDenied(bundleId: snap.bundleId, appName: snap.appName) {
            return nil
        }

        let normPosture = posture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normPosture == "desktop" {
            return snap.wireDictionary
        }

        // For window-scoped App/Guide grants, strictly require exact windowId match.
        if let grantedWid = windowId {
            guard snap.windowId == grantedWid else { return nil }
            return snap.wireDictionary
        }

        // For app-scoped grants, strictly require matching bundleId (resolved via explicit bundleId or PID).
        let expectedBundle = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            ?? (pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier?.lowercased() : nil)
        guard let expected = expectedBundle, !expected.isEmpty,
              let snapBundle = snap.bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              snapBundle == expected else {
            return nil
        }
        return snap.wireDictionary
    }

    func setSuppressPresentation(_ suppress: Bool) {
        lock.withLock {
            suppressPresentation = suppress
            if suppress {
                drawingModeActive = false
            }
        }
        if suppress {
            clear(animated: false)
        }
    }

    func setLightMode(_ light: Bool) {
        let changed: Bool = lock.withLock {
            guard lightMode != light else { return false }
            lightMode = light
            return true
        }
        guard changed else { return }
        DispatchQueue.main.async { [weak self] in
            self?.requestRedrawOnMain()
        }
    }

    /// Arms or disarms freehand ink capture. Whenever disarmed, `ignoresMouseEvents = true` is enforced on every screen.
    func setDrawingModeActive(_ active: Bool) {
        let (suppressed, effectiveActive): (Bool, Bool) = lock.withLock {
            drawingModeActive = active && !suppressPresentation
            return (suppressPresentation, drawingModeActive)
        }
        guard !suppressed else { return }
        DispatchQueue.main.async { [weak self] in
            self?.syncPanelsInteractivityOnMain()
            self?.onDrawingModeChanged?(effectiveActive)
        }
    }

    @discardableResult
    func toggleDrawingMode() -> Bool {
        let next: Bool = lock.withLock {
            guard !suppressPresentation else {
                drawingModeActive = false
                return false
            }
            drawingModeActive.toggle()
            return drawingModeActive
        }
        DispatchQueue.main.async { [weak self] in
            self?.syncPanelsInteractivityOnMain()
            self?.onDrawingModeChanged?(next)
        }
        return next
    }

    /// Captures and freezes a `DesktopDeicticSnapshot` at the exact current pointer position
    /// (called on speech onset, voice barge-in, or freehand stroke start).
    @discardableResult
    func freezeDeicticSnapshotNow(explicitPointerGlobalPt: CGPoint? = nil) -> DesktopDeicticSnapshot {
        let pointerPt = explicitPointerGlobalPt ?? Self.currentGlobalQuartzPointer()
        let (inkRev, strokeBounds): (UInt64, CGRect?) = lock.withLock {
            (inkState.inkRevision, inkState.combinedBoundsGlobalPt)
        }
        let snapshot = Self.captureDeicticSnapshot(
            at: pointerPt,
            inkRevision: inkRev,
            strokeBoundsGlobalPt: strokeBounds
        )
        lock.withLock {
            _ = deicticFreeze.freeze(snapshot)
        }
        return snapshot
    }

    /// Animates existing ink strokes curving smoothly into Ari's orb center at 120Hz and clears cleanly on completion.
    func absorbIntoOrb(targetOrbCenterGlobalPt: CGPoint, completion: (() -> Void)? = nil) {
        let hasStrokes: Bool = lock.withLock { !inkState.isEmpty && !suppressPresentation }
        guard hasStrokes else {
            clear(animated: false)
            completion?()
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.isFadingOut = false
            self.lock.withLock {
                self.drawingModeActive = false
                self.inkState.setAbsorption(progress: 0.0, targetOrbCenter: targetOrbCenterGlobalPt)
            }
            self.onDrawingModeChanged?(false)
            self.ensureScreenSlotsUpToDateOnMain()
            for slot in self.screenSlots.values {
                slot.panel.ignoresMouseEvents = true
                slot.panel.alphaValue = 1.0
                if !slot.panel.isVisible {
                    slot.panel.orderFrontRegardless()
                }
            }

            self.isAbsorbing = true
            self.absorptionStartSec = CACurrentMediaTime()
            self.absorptionTargetGlobalPt = targetOrbCenterGlobalPt
            self.absorptionCompletion = completion
            self.needsRender = true
            self.wakeDisplayLinkOnMain()
        }
    }

    /// Immediately clears all strokes, disarms mouse capture across all screens, and suspends `CADisplayLink` to 0Hz.
    /// Pass `preserveDeicticSnapshot: true` after absorption so the frozen AX context stays
    /// available for the upcoming prompt turn.
    func clear(animated: Bool = false, preserveDeicticSnapshot: Bool = false) {
        lock.withLock {
            drawingModeActive = false
            inkState.clear()
            if !preserveDeicticSnapshot {
                deicticFreeze.clear()
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isAbsorbing = false
            self.absorptionCompletion = nil
            self.onDrawingModeChanged?(false)

            for slot in self.screenSlots.values {
                slot.panel.ignoresMouseEvents = true
            }

            let anyVisible = self.screenSlots.values.contains(where: { $0.panel.isVisible })
            if animated && anyVisible {
                self.isFadingOut = true
                self.fadeStartSec = CACurrentMediaTime()
                self.wakeDisplayLinkOnMain()
            } else {
                self.finishHideAllOnMain()
            }
        }
    }

    // MARK: - Per-Screen Panel Pool & Display Topology

    private static func currentScreenDescriptors() -> [DesktopScreenDescriptor] {
        NSScreen.screens.enumerated().map { idx, screen in
            let num = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            let id = num.map(String.init) ?? "screen-\(idx)"
            return DesktopScreenDescriptor(
                id: id,
                appKitFrame: screen.frame,
                appKitVisibleFrame: screen.visibleFrame,
                backingScaleFactor: screen.backingScaleFactor
            )
        }
    }

    private func ensureScreenObserverOnMain() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenParametersChangedOnMain()
        }
    }

    private func handleScreenParametersChangedOnMain() {
        ensureScreenSlotsUpToDateOnMain(forceRebuild: true)
        syncPanelsInteractivityOnMain()
    }

    private func ensureScreenSlotsUpToDateOnMain(forceRebuild: Bool = false) {
        ensureScreenObserverOnMain()
        let descriptors = Self.currentScreenDescriptors()
        let nextSpace = DesktopScreenSpace(screens: descriptors)
        guard forceRebuild || nextSpace != cachedScreenSpace || screenSlots.count != descriptors.count else {
            return
        }
        cachedScreenSpace = nextSpace
        let activeIds = Set(descriptors.map(\.id))

        for (id, slot) in screenSlots where !activeIds.contains(id) {
            slot.teardown()
            screenSlots.removeValue(forKey: id)
        }

        let engine = DesktopInkMetalEngine.shared
        for desc in descriptors {
            if let existing = screenSlots[desc.id] {
                existing.updateGeometry(desc)
            } else {
                let screenId = desc.id
                let slot = ScreenInkSlot(
                    descriptor: desc,
                    metalEngine: engine,
                    onDown: { [weak self] localPt in
                        self?.handleCanvasDownOnMain(localPt: localPt, screenId: screenId)
                    },
                    onDrag: { [weak self] localPt in
                        self?.handleCanvasDragOnMain(localPt: localPt, screenId: screenId)
                    },
                    onUp: { [weak self] localPt in
                        self?.handleCanvasUpOnMain(localPt: localPt, screenId: screenId)
                    },
                    onCancel: { [weak self] in
                        self?.clear(animated: true)
                    }
                )
                screenSlots[screenId] = slot
            }
        }

        if displayLink != nil {
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    private func syncPanelsInteractivityOnMain() {
        let (isDrawing, hasStrokes, suppressed): (Bool, Bool, Bool) = lock.withLock {
            (drawingModeActive, !inkState.isEmpty, suppressPresentation)
        }
        guard !suppressed else {
            finishHideAllOnMain()
            return
        }
        if !isDrawing && !hasStrokes && !isAbsorbing {
            finishHideAllOnMain()
            return
        }

        isFadingOut = false
        if isDrawing && isAbsorbing {
            cancelActiveAbsorptionOnMain()
        }
        ensureScreenSlotsUpToDateOnMain()
        for slot in screenSlots.values {
            slot.panel.ignoresMouseEvents = !isDrawing
            slot.panel.alphaValue = 1.0
            if !slot.panel.isVisible {
                slot.panel.orderFrontRegardless()
            }
        }
        requestRedrawOnMain()
    }

    // MARK: - Pointer Handling (Multi-Screen Exact Quartz Coordinates)

    private func globalQuartzPoint(fromLocal localPt: CGPoint, screenId: String) -> CGPoint {
        if let slot = screenSlots[screenId] {
            return cachedScreenSpace.screenLocalFlippedToQuartz(localPt, on: slot.descriptor)
        }
        return Self.currentGlobalQuartzPointer()
    }

    private func cancelActiveAbsorptionOnMain() {
        guard isAbsorbing else { return }
        isAbsorbing = false
        let done = absorptionCompletion
        absorptionCompletion = nil
        lock.withLock {
            inkState.setAbsorption(progress: 0.0, targetOrbCenter: nil)
        }
        done?()
    }

    private func handleCanvasDownOnMain(localPt: CGPoint, screenId: String) {
        guard lock.withLock({ drawingModeActive && !suppressPresentation }) else { return }
        cancelActiveAbsorptionOnMain()
        let globalPt = globalQuartzPoint(fromLocal: localPt, screenId: screenId)
        let tsMs = Date().timeIntervalSince1970 * 1000.0
        lock.withLock {
            _ = inkState.beginStroke(at: globalPt, timestampMs: tsMs)
        }
        // Freeze exact deictic AX target at the millisecond the user touches ink to screen!
        _ = freezeDeicticSnapshotNow(explicitPointerGlobalPt: globalPt)
        requestRedrawOnMain()
    }

    private func handleCanvasDragOnMain(localPt: CGPoint, screenId: String) {
        guard lock.withLock({ drawingModeActive && !suppressPresentation }) else { return }
        let globalPt = globalQuartzPoint(fromLocal: localPt, screenId: screenId)
        let tsMs = Date().timeIntervalSince1970 * 1000.0
        lock.withLock {
            inkState.appendPoint(globalPt, timestampMs: tsMs)
        }
        requestRedrawOnMain()
    }

    private func handleCanvasUpOnMain(localPt: CGPoint, screenId: String) {
        guard lock.withLock({ !suppressPresentation }) else { return }
        let globalPt = globalQuartzPoint(fromLocal: localPt, screenId: screenId)
        let tsMs = Date().timeIntervalSince1970 * 1000.0
        let (finishedStroke, rev, bounds): (DesktopInkStroke?, UInt64, CGRect?) = lock.withLock {
            inkState.appendPoint(globalPt, timestampMs: tsMs)
            // Discard stray clicks (< 3 raw points) before committing so they never expand
            // the screenshot bounding box of a subsequent intentional stroke.
            if let active = inkState.activeStroke, active.rawPoints.count < 3 {
                inkState.discardActiveStroke()
                return (nil, inkState.inkRevision, inkState.combinedBoundsGlobalPt)
            }
            let finished = inkState.endStroke()
            return (finished, inkState.inkRevision, finished?.boundingRectPt ?? inkState.combinedBoundsGlobalPt)
        }
        guard let finishedStroke else {
            requestRedrawOnMain()
            return
        }
        // Update frozen snapshot with finalized stroke bounds + bumped inkRevision
        let updatedSnapshot: DesktopDeicticSnapshot = lock.withLock {
            if let prev = deicticFreeze.latestSnapshot {
                let merged = DesktopDeicticSnapshot(
                    capturedAtMs: prev.capturedAtMs,
                    pointerGlobalPt: prev.pointerGlobalPt,
                    windowId: prev.windowId,
                    appName: prev.appName,
                    bundleId: prev.bundleId,
                    elementRole: prev.elementRole,
                    elementTitle: prev.elementTitle,
                    inkRevision: rev,
                    strokeBoundsGlobalPt: bounds
                )
                return deicticFreeze.freeze(merged)
            }
            let fresh = Self.captureDeicticSnapshot(at: globalPt, inkRevision: rev, strokeBoundsGlobalPt: bounds)
            return deicticFreeze.freeze(fresh)
        }
        requestRedrawOnMain()
        onStrokeCommitted?(updatedSnapshot, rev)
        let pts = (finishedStroke.smoothedPoints.isEmpty ? finishedStroke.rawPoints : finishedStroke.smoothedPoints).map(\.cgPoint)
        let globalBounds = finishedStroke.boundingRectPt
        onStrokeCompleted?(updatedSnapshot, pts, globalBounds)
    }

    // MARK: - 120Hz ProMotion CADisplayLink & Metal / CG Rendering (Strictly 0Hz When Idle)

    private func requestRedrawOnMain() {
        needsRender = true
        let hasActiveVisuals = lock.withLock { !suppressPresentation && (drawingModeActive || !inkState.isEmpty) }
        if !hasActiveVisuals && !isAbsorbing && !isFadingOut {
            finishHideAllOnMain()
            return
        }
        ensureScreenSlotsUpToDateOnMain()
        wakeDisplayLinkOnMain()
    }

    private func wakeDisplayLinkOnMain() {
        if let link = displayLink {
            if link.isPaused {
                link.isPaused = false
            }
            return
        }
        // Attach to NSScreen so ordering out or changing an individual screen panel never stalls rendering
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let proxy = WeakInkDisplayLinkProxy(owner: self)
        let link = screen.displayLink(target: proxy, selector: #selector(WeakInkDisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    private func pauseDisplayLinkOnMain() {
        displayLink?.isPaused = true
    }

    private func finishHideAllOnMain() {
        isAbsorbing = false
        isFadingOut = false
        needsRender = false
        displayLink?.invalidate()
        displayLink = nil
        let engine = DesktopInkMetalEngine.shared
        for slot in screenSlots.values {
            slot.panel.ignoresMouseEvents = true
            slot.clearRenderedContent(engine: engine)
            slot.panel.orderOut(nil)
            slot.panel.alphaValue = 1.0
        }
    }

    fileprivate func stepFrameOnMain(_ link: CADisplayLink) {
        let now = link.timestamp > 0 ? link.timestamp : CACurrentMediaTime()

        if isFadingOut {
            let progress = min(1.0, max(0.0, (now - fadeStartSec) / fadeDurationSec))
            let alpha = CGFloat(1.0 - DesktopClickPacing.cubicEaseInOut(progress))
            for slot in screenSlots.values where slot.panel.isVisible {
                slot.panel.alphaValue = alpha
            }
            if progress >= 1.0 {
                finishHideAllOnMain()
            }
            return
        }

        if isAbsorbing {
            let elapsed = now - absorptionStartSec
            let progress = min(1.0, max(0.0, elapsed / absorptionDurationSec))
            lock.withLock {
                inkState.setAbsorption(progress: progress, targetOrbCenter: absorptionTargetGlobalPt)
            }
            renderAllScreensOnMain()
            if progress >= 1.0 {
                let done = absorptionCompletion
                absorptionCompletion = nil
                isAbsorbing = false
                clear(animated: false, preserveDeicticSnapshot: true)
                done?()
            }
            return
        }

        if needsRender {
            needsRender = false
            let allPresented = renderAllScreensOnMain()
            if !allPresented && consecutiveDrawableRetryCount < 6 {
                consecutiveDrawableRetryCount += 1
                needsRender = true
            } else {
                consecutiveDrawableRetryCount = 0
            }
        }

        // Suspend strictly to 0Hz whenever not actively absorbing or fading!
        if !needsRender && !isAbsorbing && !isFadingOut {
            pauseDisplayLinkOnMain()
        }
    }

    @discardableResult
    private func renderAllScreensOnMain() -> Bool {
        let (strokes, progress, targetOrb, isLight, isDrawing, suppressed): ([DesktopInkStroke], Double, CGPoint?, Bool, Bool, Bool) = lock.withLock {
            (
                inkState.allRenderableStrokes,
                inkState.absorptionProgress,
                inkState.absorptionTargetPt,
                lightMode,
                drawingModeActive,
                suppressPresentation
            )
        }

        guard !suppressed else {
            finishHideAllOnMain()
            return true
        }
        if strokes.isEmpty && !isDrawing && !isAbsorbing {
            finishHideAllOnMain()
            return true
        }

        ensureScreenSlotsUpToDateOnMain()
        let engine = DesktopInkMetalEngine.shared
        let eased = DesktopClickPacing.cubicEaseInOut(progress)
        let strokeAlpha = Float(max(0.0, 1.0 - eased * 0.88))
        var allPresented = true

        // Pre-smooth & absorb strokes once in global Quartz coordinates so multi-monitor strokes are seamless
        let transformedStrokes: [[DesktopInkPoint]] = strokes.compactMap { stroke in
            let base = stroke.smoothedPoints.isEmpty ? stroke.rawPoints : stroke.smoothedPoints
            guard !base.isEmpty else { return nil }
            let dense = DesktopInkRibbonBuilder.catmullRomPoints(from: base, subdivisionsPerSegment: 3)
            if let orb = targetOrb, progress > 0.0 {
                let count = dense.count
                return dense.enumerated().map { idx, pt in
                    let pulled = DesktopInkRibbonBuilder.absorbPoint(
                        pt.cgPoint,
                        toward: orb,
                        progress: progress,
                        pointIndex: idx,
                        totalPoints: count
                    )
                    return DesktopInkPoint(point: pulled, timestampMs: pt.timestampMs)
                }
            }
            return dense
        }

        let rippleRadius = CGFloat(14.0 + 38.0 * (1.0 - eased))

        for slot in screenSlots.values {
            slot.panel.ignoresMouseEvents = !isDrawing
            let qFrame = cachedScreenSpace.quartzFrame(for: slot.descriptor)
            let paddedQFrame = qFrame.insetBy(dx: -48.0, dy: -48.0)

            // Filter strokes intersecting this display
            var localStrokes: [[DesktopInkPoint]] = []
            for globalPts in transformedStrokes {
                guard globalPts.contains(where: { paddedQFrame.contains($0.cgPoint) }) else { continue }
                let mapped = globalPts.map { pt -> DesktopInkPoint in
                    let local = cachedScreenSpace.quartzPointToScreenLocalFlipped(pt.cgPoint, on: slot.descriptor)
                    return DesktopInkPoint(point: local, timestampMs: pt.timestampMs)
                }
                localStrokes.append(mapped)
            }

            let localOrb: CGPoint?
            if let orb = targetOrb, eased > 0.02 && eased < 0.98, paddedQFrame.insetBy(dx: -rippleRadius, dy: -rippleRadius).contains(orb) {
                localOrb = cachedScreenSpace.quartzPointToScreenLocalFlipped(orb, on: slot.descriptor)
            } else {
                localOrb = nil
            }

            if let engine, slot.metalLayer != nil {
                var allVertices: [DesktopInkRibbonVertex] = []
                for pts in localStrokes {
                    let tris = DesktopInkRibbonBuilder.tessellateRibbonTriangles(
                        screenLocalPoints: pts,
                        absorptionProgress: progress,
                        alphaMultiplier: strokeAlpha
                    )
                    allVertices.append(contentsOf: tris)
                }

                if let orb = localOrb {
                    let r = Float(rippleRadius / 0.72)
                    let c = SIMD2<Float>(Float(orb.x), Float(orb.y))
                    let a = Float(max(0.0, (1.0 - eased) * 0.92))
                    var tl = DesktopInkRibbonVertex(position: c + SIMD2<Float>(-r, -r), uv: SIMD2<Float>(-1, -1), alpha: a)
                    var tr = DesktopInkRibbonVertex(position: c + SIMD2<Float>(r, -r), uv: SIMD2<Float>(1, -1), alpha: a)
                    var bl = DesktopInkRibbonVertex(position: c + SIMD2<Float>(-r, r), uv: SIMD2<Float>(-1, 1), alpha: a)
                    var br = DesktopInkRibbonVertex(position: c + SIMD2<Float>(r, r), uv: SIMD2<Float>(1, 1), alpha: a)
                    tl.pad = 2.0; tr.pad = 2.0; bl.pad = 2.0; br.pad = 2.0
                    allVertices.append(contentsOf: [tl, tr, bl, tr, br, bl])
                }

                if !slot.renderMetal(vertices: allVertices, engine: engine, lightMode: isLight) {
                    allPresented = false
                }
            } else {
                let paths: [CGPath] = localStrokes.compactMap { pts in
                    guard !pts.isEmpty else { return nil }
                    let path = CGMutablePath()
                    if pts.count == 1 {
                        let p = pts[0].cgPoint
                        path.addEllipse(in: CGRect(x: p.x - 2.0, y: p.y - 2.0, width: 4.0, height: 4.0))
                    } else {
                        path.move(to: pts[0].cgPoint)
                        for p in pts.dropFirst() {
                            path.addLine(to: p.cgPoint)
                        }
                    }
                    return path
                }
                slot.renderCoreGraphicsFallback(
                    paths: paths,
                    rippleCenter: localOrb,
                    rippleRadius: rippleRadius,
                    easedProgress: eased,
                    lightMode: isLight
                )
            }
        }
        return allPresented
    }

    // MARK: - Deictic AX Hit-Test Snapshot (Safe, Non-Interfering, Redacted)

    static func currentGlobalQuartzPointer() -> CGPoint {
        if let ev = CGEvent(source: nil) {
            return ev.location
        }
        return .zero
    }

    static func captureDeicticSnapshot(
        at pointerGlobalPt: CGPoint,
        inkRevision: UInt64,
        strokeBoundsGlobalPt: CGRect?
    ) -> DesktopDeicticSnapshot {
        let nowMs = Date().timeIntervalSince1970 * 1000.0

        // Fail-closed privacy: never probe AX while Secure Event Input is active or Accessibility is absent.
        guard !DesktopAXInspector.isSecureEventInputActive(),
              AXIsProcessTrusted() else {
            return DesktopDeicticSnapshot(
                capturedAtMs: nowMs,
                pointerGlobalPt: pointerGlobalPt,
                inkRevision: inkRevision,
                strokeBoundsGlobalPt: strokeBoundsGlobalPt
            )
        }

        let sysWide = AXUIElementCreateSystemWide()
        var hitRef: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(sysWide, Float(pointerGlobalPt.x), Float(pointerGlobalPt.y), &hitRef)
        guard err == .success, let hitEl = hitRef else {
            return DesktopDeicticSnapshot(
                capturedAtMs: nowMs,
                pointerGlobalPt: pointerGlobalPt,
                inkRevision: inkRevision,
                strokeBoundsGlobalPt: strokeBoundsGlobalPt
            )
        }

        var pid: pid_t = 0
        AXUIElementGetPid(hitEl, &pid)
        let ownPid = ProcessInfo.processInfo.processIdentifier
        let runningApp = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
        let bundleId = runningApp?.bundleIdentifier
        let appName = runningApp?.localizedName

        // Honor permanent non-interference denylist & own PID strictly.
        if pid <= 0 || pid == ownPid || DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: appName) {
            return DesktopDeicticSnapshot(
                capturedAtMs: nowMs,
                pointerGlobalPt: pointerGlobalPt,
                inkRevision: inkRevision,
                strokeBoundsGlobalPt: strokeBoundsGlobalPt
            )
        }

        let role = copyAXStringAttribute(hitEl, kAXRoleAttribute)
        let subrole = copyAXStringAttribute(hitEl, kAXSubroleAttribute)
        let isSecure = DesktopTargetDenylist.isSecureRole(role, subrole: subrole)

        let title: String?
        if isSecure {
            title = "[redacted]"
        } else {
            title = copyAXStringAttribute(hitEl, kAXTitleAttribute)
                ?? copyAXStringAttribute(hitEl, kAXDescriptionAttribute)
                ?? copyAXStringAttribute(hitEl, kAXHelpAttribute)
        }

        let windowId = resolveWindowID(for: hitEl)

        return DesktopDeicticSnapshot(
            capturedAtMs: nowMs,
            pointerGlobalPt: pointerGlobalPt,
            windowId: windowId,
            appName: appName,
            bundleId: bundleId,
            elementRole: role,
            elementTitle: title,
            inkRevision: inkRevision,
            strokeBoundsGlobalPt: strokeBoundsGlobalPt
        )
    }

    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let axUIElementGetWindow: AXUIElementGetWindowFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    private static func resolveWindowID(for element: AXUIElement) -> UInt32? {
        guard let fn = axUIElementGetWindow else { return nil }
        var wid: CGWindowID = 0
        if fn(element, &wid) == .success, wid > 0 {
            return wid
        }
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winRef) == .success,
           let winRef,
           CFGetTypeID(winRef) == AXUIElementGetTypeID() {
            let winEl = unsafeBitCast(winRef, to: AXUIElement.self)
            var parentWid: CGWindowID = 0
            if fn(winEl, &parentWid) == .success, parentWid > 0 {
                return parentWid
            }
        }
        return nil
    }

    private static func copyAXStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let str = value as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
