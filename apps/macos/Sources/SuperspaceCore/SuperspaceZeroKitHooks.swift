import CoreGraphics
import Foundation
import Metal
import ZeroKitCore
import simd

/// Thread-safe once-only completion token designed for `ZeroKitCore.RenderContext.addTexture(..., retainedRefs:)`.
///
/// ZeroKit holds `retainedRefs` inside `MTLCommandBuffer.addCompletedHandler` until GPU execution finishes
/// (and releases them immediately on aborted or idle frames). Because the completion callback may execute
/// on Metal's background completion thread, `onComplete` is strictly `@Sendable` (dispatch any actor-isolated
/// UI work explicitly inside the closure).
public final class GPUCompletionRetainedToken: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?

    public init(_ onComplete: @escaping @Sendable () -> Void) {
        self.handler = onComplete
    }

    /// Explicitly fires the completion handler once if it has not yet fired.
    public func completeNow() {
        lock.lock()
        let fn = handler
        handler = nil
        lock.unlock()
        fn?()
    }

    deinit {
        completeNow()
    }
}

/// Snapshot of Superspace's custom per-frame background & pre-glass GPU pass parameters consumed by
/// `SuperspaceCompositorExtension` inside `ZeroKitCore.CompositorRenderHooks`.
public struct SuperspaceCompositorFrameParams: Sendable, Equatable {
    public var backdrop: BackdropConfig
    public var elapsedTime: Float
    public var lightMode: Float
    public var activePulse: Float
    public var backdropAlpha: Float
    /// Optional procedural artifact shader rect in framebuffer pixels (`nil` skips the `preGlass` shader draw).
    public var preGlassShaderRectPx: CGRect?
    public var preGlassCornerRadiusPx: Float
    public var preGlassSceneIndex: Float
    public var preGlassExpansion: Float

    public init(
        backdrop: BackdropConfig = .default,
        elapsedTime: Float = 0,
        lightMode: Float = 0,
        activePulse: Float = 0,
        backdropAlpha: Float = 1.0,
        preGlassShaderRectPx: CGRect? = nil,
        preGlassCornerRadiusPx: Float = 24,
        preGlassSceneIndex: Float = 0,
        preGlassExpansion: Float = 0
    ) {
        self.backdrop = backdrop
        self.elapsedTime = elapsedTime
        self.lightMode = lightMode
        self.activePulse = activePulse
        self.backdropAlpha = backdropAlpha
        self.preGlassShaderRectPx = preGlassShaderRectPx
        self.preGlassCornerRadiusPx = preGlassCornerRadiusPx
        self.preGlassSceneIndex = preGlassSceneIndex
        self.preGlassExpansion = preGlassExpansion
    }
}

/// Backdrop-style `ZeroKitCore.CompositorRenderHooks` extension hosting Superspace's bespoke GPU passes:
/// - `hooks.background`: Living Atmospheric Backdrop (`contoursFragment`) with exact `backdropAlpha` fade
///   and transparent clear when collapsed to ambient sky (`backdropAlpha < 0.005`).
/// - `hooks.preGlass`: Procedural GPU artifact shader scenes (`artifactSceneFragment`: Vivid Prism,
///   Stark White Studio, Obsidian Void, Quad Split) encoded before ZeroKit's 6-mip `.rgba16Float` blur pyramid
///   so floating Liquid Glass pills refract them natively.
///
/// All pipelines are format-keyed via `CompositorFormatPipelineCache` for seamless SDR (`.bgra8Unorm`)
/// ⇄ XDR (`.rgba16Float`) transitions. External live `MTLTexture` / `IOSurface` slots (Chromium OSR,
/// SwiftUI `#Preview`, `CoreSimulator`, window captures, chat media) do NOT need custom hooks — draw them
/// directly with `ZeroKitCore.RenderContext.addTexture(_:in:...:retainedRefs:)`.
public final class SuperspaceCompositorExtension {
    public let pipelines: MetalPipelineLibrary
    public let backdropPipelineCache = CompositorFormatPipelineCache()
    public let backdropFadePipelineCache = CompositorFormatPipelineCache()
    public let preGlassPipelineCache = CompositorFormatPipelineCache()
    public let scratchTextureCache = CompositorFormatTextureCache()

    /// Updated on the main actor before each frame encode; read synchronously by `hooks.background` & `hooks.preGlass`.
    public var frameParams = SuperspaceCompositorFrameParams()

    /// Telemetry counters for deterministic unit / GPU verification.
    public private(set) var backgroundPassCount: Int = 0
    public private(set) var preGlassPassCount: Int = 0

    public init(device: MTLDevice) throws {
        self.pipelines = try MetalPipelineLibrary.shared(for: device)
    }

    public init(pipelines: MetalPipelineLibrary) {
        self.pipelines = pipelines
    }

    /// Installs `hooks.background` (Living Atmospheric Backdrop) and `hooks.preGlass` (procedural shader scenes)
    /// onto `compositor.renderHooks`.
    public func attach(to compositor: ZeroKitCore.Compositor) {
        compositor.renderHooks.background = { [weak self] passCtx in
            self?.encodeBackground(passCtx) ?? 0
        }
        compositor.renderHooks.preGlass = { [weak self] passCtx in
            self?.encodePreGlass(passCtx) ?? 0
        }
    }

    /// Detaches hooks from `compositor.renderHooks`.
    public func detach(from compositor: ZeroKitCore.Compositor) {
        compositor.renderHooks.background = nil
        compositor.renderHooks.preGlass = nil
    }

    /// Encodes Superspace's Living Atmospheric Backdrop (`contoursFragment`) into `passCtx.activeTargetTexture`.
    /// - `backdropAlpha < 0.005`: clears transparent `(0, 0, 0, 0)` and returns `1` so ZeroKit does not draw an opaque default backdrop in ambient sky mode.
    /// - `0.005 <= backdropAlpha < 0.999`: clears transparent and hardware-blends `contoursFragment` via constant `blendAlpha`.
    /// - `backdropAlpha >= 0.999`: full-bandwidth opaque pass (`loadAction = .dontCare`).
    @discardableResult
    public func encodeBackground(_ passCtx: CompositorPassContext) -> Int {
        let pxW = max(1, passCtx.viewportPx.x)
        let pxH = max(1, passCtx.viewportPx.y)
        let alpha = max(0.0, min(1.0, frameParams.backdropAlpha))

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = passCtx.activeTargetTexture
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.colorAttachments[0].storeAction = .store

        if alpha < 0.005 {
            rpd.colorAttachments[0].loadAction = .clear
            guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
                return 0
            }
            enc.endEncoding()
            backgroundPassCount += 1
            return 1
        }

        let isOpaque = alpha >= 0.999
        rpd.colorAttachments[0].loadAction = isOpaque ? .dontCare : .clear

        let pso: MTLRenderPipelineState
        if isOpaque {
            pso = backdropPipelineCache.pipeline(for: passCtx) { fmt in
                self.pipelines.pipeline(
                    vertex: "fullscreenVertex",
                    fragment: "contoursFragment",
                    pixelFormat: fmt,
                    blending: false
                )
            }
        } else {
            pso = backdropFadePipelineCache.pipeline(for: passCtx) { fmt in
                self.pipelines.pipeline(
                    vertex: "fullscreenVertex",
                    fragment: "contoursFragment",
                    pixelFormat: fmt,
                    blending: true,
                    constantAlphaBlend: true
                )
            }
        }

        guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
            return 0
        }
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pxW), height: Double(pxH), znear: 0, zfar: 1))
        enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: pxW, height: pxH))
        enc.setRenderPipelineState(pso)
        if !isOpaque {
            enc.setBlendColor(red: 0, green: 0, blue: 0, alpha: alpha)
        }
        var uniforms = ContoursUniformsGPU.make(
            pxW: Float(pxW),
            pxH: Float(pxH),
            time: frameParams.elapsedTime,
            lightMode: frameParams.lightMode,
            pulse: frameParams.activePulse,
            backdrop: frameParams.backdrop
        )
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<ContoursUniformsGPU>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        backgroundPassCount += 1
        return 1
    }

    /// Encodes Superspace's procedural GPU shader scene (`artifactSceneFragment`) into `passCtx.activeTargetTexture`
    /// right before ZeroKit's 6-mip `.rgba16Float` blur pyramid so floating Liquid Glass pills refract it natively.
    @discardableResult
    public func encodePreGlass(_ passCtx: CompositorPassContext) -> Int {
        guard let rectPx = frameParams.preGlassShaderRectPx,
              rectPx.width > 1.0,
              rectPx.height > 1.0 else {
            return 0
        }
        let pxW = max(1, passCtx.viewportPx.x)
        let pxH = max(1, passCtx.viewportPx.y)

        let pso = preGlassPipelineCache.pipeline(for: passCtx) { fmt in
            self.pipelines.pipeline(
                vertex: "artifactVertex",
                fragment: "artifactSceneFragment",
                pixelFormat: fmt,
                blending: true
            )
        }

        let rpd = passCtx.makeLoadRenderPassDescriptor()
        guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
            return 0
        }
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pxW), height: Double(pxH), znear: 0, zfar: 1))
        enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: pxW, height: pxH))
        enc.setRenderPipelineState(pso)
        var uniforms = ArtifactUniformsGPU(
            resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
            rectOrigin: SIMD2<Float>(Float(rectPx.origin.x), Float(rectPx.origin.y)),
            rectSize: SIMD2<Float>(Float(rectPx.size.width), Float(rectPx.size.height)),
            cornerRadius: frameParams.preGlassCornerRadiusPx,
            time: frameParams.elapsedTime,
            sceneMode: frameParams.preGlassSceneIndex,
            lightMode: frameParams.lightMode,
            expansion: frameParams.preGlassExpansion,
            backingScale: passCtx.scale
        )
        enc.setVertexBytes(&uniforms, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
        enc.setFragmentBytes(&uniforms, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        enc.endEncoding()
        preGlassPassCount += 1
        return 1
    }
}
