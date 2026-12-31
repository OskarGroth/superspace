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

/// Offscreen cropped Mode 2 Living Orb sprite job baked inside `hooks.postGlass` (with live 6-mip
/// `glassMipTexture` and `sceneTexture` refraction) and composited at its exact painter-order call site
/// via `zk.withOrderedGroup { zk.addTexture(...) }`.
public struct ZeroKitOverlayOrbSpriteJob {
    public var instance: UIInstanceGPU
    public var texture: MTLTexture
    public var boundsPx: SIMD4<Float>

    public init(instance: UIInstanceGPU, texture: MTLTexture, boundsPx: SIMD4<Float>) {
        self.instance = instance
        self.texture = texture
        self.boundsPx = boundsPx
    }
}

/// Snapshot of Superspace's custom per-frame background, pre-glass, and post-glass GPU pass parameters
/// consumed by `SuperspaceCompositorExtension` inside `ZeroKitCore.CompositorRenderHooks`.
public struct SuperspaceCompositorFrameParams: Equatable {
    public var backdrop: BackdropConfig
    public var elapsedTime: Float
    public var lightMode: Float
    public var activePulse: Float
    public var backdropAlpha: Float
    public var fullyCoveredByOpaqueSlot: Bool
    /// Semantic open-canvas content-column mist regions for the 1/8-res Kawase Cloud Mist pass.
    public var cloudRegions: [CloudRegionGPU]
    /// Optional Pass-0 external live texture slots & procedural shader drawn at the tail of `hooks.background`
    /// (strictly before `.base` chat/sidebar and before ZeroKit's 6-mip blur pyramid) with Superspace's exact
    /// `artifactTextureFragment` (4-corner trimmed-mean matte, zero transparent fullscreen gutters) and
    /// encode-time `SwiftUIPreviewTextureProvider.acquireFrameForGPU` bound to `cmdBuf.addCompletedHandler`.
    public var webSlotGeo: Pass0SlotGeometry?
    public var appWindowSlotGeo: Pass0SlotGeometry?
    public var swiftuiSlotGeo: Pass0SlotGeometry?
    public var swiftuiExpectedRunKey: String?
    /// Optional procedural artifact shader rect in framebuffer pixels (`nil` skips the shader draw).
    public var preGlassShaderRectPx: CGRect?
    public var preGlassCornerRadiusPx: Float
    public var preGlassSceneIndex: Float
    public var preGlassExpansion: Float
    /// Optional offscreen `.rgba16Float` composite target for Pass-0 external/shader slots when
    /// `.nativeArtifact` content is simultaneously active, preserving exact legacy order:
    /// `Backdrop -> .nativeArtifact -> External/Shader Slots -> .base`.
    public var artifactSlotCompositeTexture: MTLTexture?
    /// Custom Superspace `uiSurfaceFragment` instances (Mode 2 Living Orb & Mode 4 Sky Smoke Halos)
    /// drawn on base/artifact layers before ZeroKit's blur pyramid (`hooks.preGlass`), refracting the live
    /// 1/4-res Living Backdrop + Dual-Kawase blur pyramid (never black fallback).
    public var preGlassCustomUIInstances: [UIInstanceGPU]
    /// Custom Superspace `uiSurfaceFragment` instances (Mode 2 Living Orb & Mode 4 Sky Smoke Halos)
    /// drawn on `.skyBack` and backdrop Sky Smoke halos drawn strictly before `.overlay` / `.menuOverlay`
    /// (`hooks.postGlass`), sampling ZeroKit's live 6-mip `.rgba16Float` `glassMipTexture` and `sceneTexture`.
    public var overlayCustomUIInstances: [UIInstanceGPU]
    /// Fallback `.skyFront` / `.skyTop` Living Orb instances when no offscreen orb-sprite allocator is bound.
    public var overlayTopCustomUIInstances: [UIInstanceGPU]
    /// Offscreen `.rgba16Float` Living Orb sprite jobs on `.nativeArtifact` / `.base` baked in `hooks.background`
    /// (with live 1/4-res Living Backdrop refraction) for exact painter-order compositing.
    public var baseOrbSpriteJobs: [ZeroKitOverlayOrbSpriteJob]
    /// Offscreen `.rgba16Float` Living Orb & Sky Smoke sprite jobs baked in `hooks.postGlass` for exact painter-order compositing.
    public var overlayOrbSpriteJobs: [ZeroKitOverlayOrbSpriteJob]
    /// Optional Superspace scroll-edge pocket with `topInsetPt > 0` (e.g. split chat viewport below the
    /// chat header bar). ZeroKit's built-in `setScrollEdgePocket` starts from `y = 0`, so inset pockets
    /// render via Superspace's exact `scrollEdgePocketFragment` inside `hooks.postGlass` with `[topInsetPt..]`
    /// scissoring so the chat header stays crisp and untouched.
    public var insetScrollEdgePocket: SuperspaceCore.ScrollEdgePocketConfig?

    public init(
        backdrop: BackdropConfig = .default,
        elapsedTime: Float = 0,
        lightMode: Float = 0,
        activePulse: Float = 0,
        backdropAlpha: Float = 1.0,
        fullyCoveredByOpaqueSlot: Bool = false,
        cloudRegions: [CloudRegionGPU] = [],
        webSlotGeo: Pass0SlotGeometry? = nil,
        appWindowSlotGeo: Pass0SlotGeometry? = nil,
        swiftuiSlotGeo: Pass0SlotGeometry? = nil,
        swiftuiExpectedRunKey: String? = nil,
        preGlassShaderRectPx: CGRect? = nil,
        preGlassCornerRadiusPx: Float = 24,
        preGlassSceneIndex: Float = 0,
        preGlassExpansion: Float = 0,
        artifactSlotCompositeTexture: MTLTexture? = nil,
        preGlassCustomUIInstances: [UIInstanceGPU] = [],
        overlayCustomUIInstances: [UIInstanceGPU] = [],
        overlayTopCustomUIInstances: [UIInstanceGPU] = [],
        baseOrbSpriteJobs: [ZeroKitOverlayOrbSpriteJob] = [],
        overlayOrbSpriteJobs: [ZeroKitOverlayOrbSpriteJob] = [],
        insetScrollEdgePocket: SuperspaceCore.ScrollEdgePocketConfig? = nil
    ) {
        self.backdrop = backdrop
        self.elapsedTime = elapsedTime
        self.lightMode = lightMode
        self.activePulse = activePulse
        self.backdropAlpha = backdropAlpha
        self.fullyCoveredByOpaqueSlot = fullyCoveredByOpaqueSlot
        self.cloudRegions = cloudRegions
        self.webSlotGeo = webSlotGeo
        self.appWindowSlotGeo = appWindowSlotGeo
        self.swiftuiSlotGeo = swiftuiSlotGeo
        self.swiftuiExpectedRunKey = swiftuiExpectedRunKey
        self.preGlassShaderRectPx = preGlassShaderRectPx
        self.preGlassCornerRadiusPx = preGlassCornerRadiusPx
        self.preGlassSceneIndex = preGlassSceneIndex
        self.preGlassExpansion = preGlassExpansion
        self.artifactSlotCompositeTexture = artifactSlotCompositeTexture
        self.preGlassCustomUIInstances = preGlassCustomUIInstances
        self.overlayCustomUIInstances = overlayCustomUIInstances
        self.overlayTopCustomUIInstances = overlayTopCustomUIInstances
        self.baseOrbSpriteJobs = baseOrbSpriteJobs
        self.overlayOrbSpriteJobs = overlayOrbSpriteJobs
        self.insetScrollEdgePocket = insetScrollEdgePocket
    }

    public static func == (lhs: SuperspaceCompositorFrameParams, rhs: SuperspaceCompositorFrameParams) -> Bool {
        lhs.backdrop == rhs.backdrop
            && lhs.elapsedTime == rhs.elapsedTime
            && lhs.lightMode == rhs.lightMode
            && lhs.activePulse == rhs.activePulse
            && lhs.backdropAlpha == rhs.backdropAlpha
            && lhs.fullyCoveredByOpaqueSlot == rhs.fullyCoveredByOpaqueSlot
            && lhs.cloudRegions == rhs.cloudRegions
            && lhs.webSlotGeo?.rectPx == rhs.webSlotGeo?.rectPx
            && lhs.appWindowSlotGeo?.rectPx == rhs.appWindowSlotGeo?.rectPx
            && lhs.swiftuiSlotGeo?.rectPx == rhs.swiftuiSlotGeo?.rectPx
            && lhs.swiftuiExpectedRunKey == rhs.swiftuiExpectedRunKey
            && lhs.preGlassShaderRectPx == rhs.preGlassShaderRectPx
            && lhs.preGlassCornerRadiusPx == rhs.preGlassCornerRadiusPx
            && lhs.preGlassSceneIndex == rhs.preGlassSceneIndex
            && lhs.preGlassExpansion == rhs.preGlassExpansion
            && lhs.preGlassCustomUIInstances == rhs.preGlassCustomUIInstances
            && lhs.overlayCustomUIInstances == rhs.overlayCustomUIInstances
            && lhs.overlayTopCustomUIInstances == rhs.overlayTopCustomUIInstances
            && lhs.baseOrbSpriteJobs.count == rhs.baseOrbSpriteJobs.count
            && lhs.overlayOrbSpriteJobs.count == rhs.overlayOrbSpriteJobs.count
            && lhs.insetScrollEdgePocket == rhs.insetScrollEdgePocket
    }
}

extension CloudRegionGPU: @unchecked Sendable, Equatable {
    public static func == (lhs: CloudRegionGPU, rhs: CloudRegionGPU) -> Bool {
        lhs.rect == rhs.rect && lhs.params == rhs.params
    }
}

extension UIInstanceGPU: @unchecked Sendable, Equatable {
    public static func == (lhs: UIInstanceGPU, rhs: UIInstanceGPU) -> Bool {
        lhs.rect == rhs.rect
            && lhs.clipRect == rhs.clipRect
            && lhs.fillColor == rhs.fillColor
            && lhs.borderColor == rhs.borderColor
            && lhs.params0 == rhs.params0
            && lhs.params1 == rhs.params1
    }
}

/// Backdrop-style `ZeroKitCore.CompositorRenderHooks` extension hosting Superspace's bespoke GPU passes:
/// - `hooks.background`: Living Atmospheric Backdrop (`contoursFragment`) with exact `backdropAlpha` fade
///   and transparent clear when collapsed to ambient sky (`backdropAlpha < 0.005`), plus the unified
///   1/8-res Kawase Content-Column Cloud Mist composite (`cloudRegions`).
/// - `hooks.preGlass`: Procedural GPU artifact shader scenes (`artifactSceneFragment`: Vivid Prism,
///   Stark White Studio, Obsidian Void, Quad Split) and base-layer Mode 2 Living Orb / Mode 4 Sky Smoke halos.
/// - `hooks.postGlass`: Overlay-layer Mode 2 Living Orb (3D Spherical SDF + Snell refraction) and Mode 4
///   Sky Smoke halos sampling ZeroKit's live 6-mip `.rgba16Float` `glassMipTexture` and `sceneTexture`.
///
/// All pipelines & scratch targets are format-keyed via `CompositorFormatPipelineCache` /
/// `CompositorFormatTextureCache` for seamless SDR (`.bgra8Unorm`) ⇄ XDR (`.rgba16Float`) transitions.
/// External live `MTLTexture` / `IOSurface` slots (Chromium OSR, SwiftUI `#Preview`, `CoreSimulator`,
/// window captures, chat media) do NOT need custom hooks — draw them directly with
/// `ZeroKitCore.RenderContext.addTexture(_:in:...:retainedRefs:)`.
public final class SuperspaceCompositorExtension {
    private struct HookBlurUniformsGPU {
        var texelSize: SIMD2<Float>
        var offset: Float
        var pad: Float = 0
        var maxUV: SIMD2<Float> = SIMD2<Float>(1.0, 1.0)
    }

    private struct HookCloudMaskRegionUniformsGPU {
        var resolution: SIMD2<Float>
        var pad: SIMD2<Float> = .zero
    }

    private struct HookUIPassUniformsGPU {
        var resolution: SIMD2<Float>
        var blurUVScale: SIMD2<Float>
        var sceneUVScale: SIMD2<Float>
        var blurMaxUV: SIMD2<Float>
        var sceneMaxUV: SIMD2<Float>
    }

    public let pipelines: MetalPipelineLibrary
    public let backdropPipelineCache = CompositorFormatPipelineCache()
    public let backdropBlitPipelineCache = CompositorFormatPipelineCache()
    public let backdropFadePipelineCache = CompositorFormatPipelineCache()
    public let contoursFadePipelineCache = CompositorFormatPipelineCache()
    public let preGlassPipelineCache = CompositorFormatPipelineCache()
    public let artifactTexturePipelineCache = CompositorFormatPipelineCache()
    public let customUIPipelineCache = CompositorFormatPipelineCache()
    public let customUICroppedPipelineCache = CompositorFormatPipelineCache()
    public let scrollEdgePocketPipelineCache = CompositorFormatPipelineCache()
    public let cloudCompositePipelineCache = CompositorFormatPipelineCache()
    public let kawaseDownPipelineCache = CompositorFormatPipelineCache()
    public let kawaseUpPipelineCache = CompositorFormatPipelineCache()
    public let scratchTextureCache = CompositorFormatTextureCache()

    // Dedicated 256px-bucketed Cloud Mist & 20 Hz Living Backdrop scratch caches (zero intra-bucket reallocs!).
    private let cloudSharpTexCache = CompositorFormatTextureCache()
    private let cloudQuarterTexCache = CompositorFormatTextureCache()
    private let cloudBlurTexCache = CompositorFormatTextureCache()
    private let cloudEighthTexCache = CompositorFormatTextureCache()
    private let cloudSixteenthTexCache = CompositorFormatTextureCache()
    private let cloud32ndTexCache = CompositorFormatTextureCache()
    private let cloudMaskACache = CompositorFormatTextureCache()
    private let cloudMaskBCache = CompositorFormatTextureCache()
    private var extensionBucketPx: (Int, Int) = (0, 0)
    private var extensionBucketFormat: MTLPixelFormat = .invalid
    private var lastBackdropRenderTime: Float = -10.0
    private var lastBackdropLightMode: Float = -1.0
    private var lastBackdropPulse: Float = -1.0
    private var lastBackdropConfig: BackdropConfig? = nil
    private var lastBackdropViewportPx: (Int, Int) = (0, 0)
    private var lastBackdropWasSharp: Bool = false
    /// Pixel dimensions of the most recently cached backdrop render target (half-res for `.fold`/`.horizon`, quarter-res otherwise).
    public private(set) var lastBackdropTextureSizePx: (Int, Int) = (0, 0)
    /// True when the half-res sharp `.fold`/`.horizon` backdrop texture cache currently holds an allocated texture.
    public private(set) var hasAllocatedSharpBackdropTexture: Bool = false
    /// Pixel dimensions of the lazily allocated 1/8-res `R8Unorm` content cloud mask, if allocated.
    public private(set) var contentCloudMaskSizePx: (width: Int, height: Int)? = nil
    private final class BackdropErrorStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var cacheGeneration: UInt64 = 0
        private var cacheValid: Bool = false
        private var blurCompletedValid: Bool = false
        private var invalidatedByGPUError: Bool = false

        func bumpGeneration(clearBase: Bool, clearBlur: Bool) -> UInt64 {
            lock.lock()
            cacheGeneration &+= 1
            if clearBase { cacheValid = false }
            if clearBlur { blurCompletedValid = false }
            let gen = cacheGeneration
            lock.unlock()
            return gen
        }

        func complete(generation: UInt64, succeeded: Bool, baseValid: Bool, blurValid: Bool) {
            lock.lock()
            if !succeeded {
                invalidatedByGPUError = true
                cacheValid = false
                blurCompletedValid = false
            } else if cacheGeneration == generation {
                if baseValid { cacheValid = true }
                if blurValid { blurCompletedValid = true }
            }
            lock.unlock()
        }

        func invalidate() {
            lock.lock()
            invalidatedByGPUError = true
            cacheValid = false
            blurCompletedValid = false
            lock.unlock()
        }

        func readAndClearError() -> (baseValid: Bool, blurValid: Bool, gpuError: Bool) {
            lock.lock()
            let state = (cacheValid, blurCompletedValid, invalidatedByGPUError)
            invalidatedByGPUError = false
            lock.unlock()
            return state
        }
    }
    private let backdropErrorStateBox = BackdropErrorStateBox()
    private var pendingBackdropCommit: (time: Float, light: Float, pulse: Float, config: BackdropConfig, vp: (Int, Int), generation: UInt64, didBase: Bool, didBlur: Bool)? = nil
    /// When `true` (e.g. `encodeOffscreenDisplayP3(..., forceContoursRefresh: true)`), bypasses the 20 Hz
    /// backdrop cache and forces a fresh `contoursFragment` render.
    public var forceBackdropRefresh: Bool = false
    private var orbSpriteTexCaches: [CompositorFormatTextureCache] = []
    private let artifactSlotCompositeTexCache = CompositorFormatTextureCache()
    private var lastBaseRefractionQuarterTex: MTLTexture? = nil
    private var lastBaseRefractionBlurTex: MTLTexture? = nil
    private var pendingEncodeSwiftUITokens: [GPUCompletionRetainedToken] = []
    private let fallbackTex: MTLTexture
    /// Encode-time providers bound by `MetalRenderer` strictly before `zkComp.encode` / `encodeOffscreen`
    /// so external textures and SwiftUI preview leases are ONLY acquired during an actual GPU command buffer encode.
    public var webTextureProvider: (() -> MTLTexture?)? = nil
    public var appWindowTextureProvider: (() -> MTLTexture?)? = nil
    public var swiftuiFrameAcquirer: ((_ expectedRunKey: String) -> (texture: MTLTexture, onGPUComplete: @Sendable () -> Void)?)? = nil

    /// Updated on the main actor before each frame encode; read synchronously by `CompositorRenderHooks`.
    public var frameParams = SuperspaceCompositorFrameParams()

    /// Telemetry counters for deterministic unit / GPU verification.
    public private(set) var backgroundPassCount: Int = 0
    /// Number of times `contoursFragment` actually executed (20 Hz throttled / 1× for static `speed == 0`).
    public private(set) var backdropShaderRenderCount: Int = 0
    /// Number of times the 256px-bucketed extension backdrop/cloud scratch pool allocated/resized.
    public private(set) var extensionBucketAllocationCount: Int = 0
    public private(set) var cloudMistPassCount: Int = 0
    public private(set) var preGlassPassCount: Int = 0
    public private(set) var postGlassPassCount: Int = 0
    public private(set) var insetScrollEdgePocketPassCount: Int = 0
    public private(set) var orbSpritePassCount: Int = 0
    public private(set) var overlayPassCount: Int = 0
    /// Weak reference to the most recent `MTLCommandBuffer` encoded by `encodeBackground`, enabling
    /// fail-closed `.completed` verification after synchronous `encodeOffscreen`.
    public private(set) var lastEncodedCommandBuffer: MTLCommandBuffer? = nil
    /// Diagnostic flag tracking whether any extension scratch texture cache currently holds GPU allocations.
    public private(set) var hasAllocatedScratchTextures: Bool = false

    /// Allocates or reuses a `.private` `.rgba16Float` sprite texture for an overlay Living Orb.
    public func allocateOrbSpriteTexture(slot: Int, widthPx: Int, heightPx: Int) -> MTLTexture? {
        while orbSpriteTexCaches.count <= slot {
            orbSpriteTexCaches.append(CompositorFormatTextureCache())
        }
        let tex = orbSpriteTexCaches[slot].scratchTexture(
            device: pipelines.device,
            width: max(2, widthPx),
            height: max(2, heightPx),
            pixelFormat: .rgba16Float,
            usage: [.renderTarget, .shaderRead],
            storageMode: .private,
            label: "SSOrbSprite\(slot)"
        )
        if tex != nil {
            hasAllocatedScratchTextures = true
        }
        return tex
    }

    /// Allocates or reuses a `.private` `.rgba16Float` composite target for Pass-0 external/shader slots
    /// when `.nativeArtifact` draws are simultaneously active (cleared when unused or on idle reclaim).
    public func allocateArtifactSlotCompositeTexture(widthPx: Int, heightPx: Int) -> MTLTexture? {
        let tex = artifactSlotCompositeTexCache.scratchTexture(
            device: pipelines.device,
            width: max(2, widthPx),
            height: max(2, heightPx),
            pixelFormat: .rgba16Float,
            usage: [.renderTarget, .shaderRead],
            storageMode: .private,
            label: "SSArtifactSlotComposite"
        )
        if tex != nil {
            hasAllocatedScratchTextures = true
        }
        return tex
    }

    public func releaseArtifactSlotCompositeTexture() {
        artifactSlotCompositeTexCache.clear()
        frameParams.artifactSlotCompositeTexture = nil
    }

    private func bumpBackdropGeneration(clearBase: Bool, clearBlur: Bool) -> UInt64 {
        backdropErrorStateBox.bumpGeneration(clearBase: clearBase, clearBlur: clearBlur)
    }

    private func completeBackdropGPU(generation: UInt64, succeeded: Bool, baseValid: Bool, blurValid: Bool) {
        backdropErrorStateBox.complete(generation: generation, succeeded: succeeded, baseValid: baseValid, blurValid: blurValid)
    }

    /// Marks the cached Living Backdrop & Cloud Mist pyramid invalid after an external GPU command buffer error
    /// so the very next frame re-renders fresh backdrop content cleanly (thread-safe).
    public func noteExternalGPUError() {
        backdropErrorStateBox.invalidate()
    }

    /// Returns a `@Sendable` backdrop invalidation closure capturing ONLY the lock-protected flag state
    /// (avoiding non-Sendable captures of `SuperspaceCompositorExtension` under Swift 6 strict concurrency).
    internal func makeThreadSafeErrorInvalidator() -> @Sendable () -> Void {
        let stateBox = backdropErrorStateBox
        return {
            stateBox.invalidate()
        }
    }

    private func readBackdropCompletionState() -> (baseValid: Bool, blurValid: Bool, gpuError: Bool) {
        backdropErrorStateBox.readAndClearError()
    }

    /// Finalizes encode-scoped SwiftUI preview completion tokens and backdrop cache state after
    /// `zkComp.encode` / `encodeOffscreen` returns.
    /// When `wasSubmitted == true`, `MTLCommandBuffer.addCompletedHandler` retains each token until GPU completion,
    /// and cached backdrop/blur validity activates strictly once the producing command buffer reaches `.completed`.
    /// When `wasSubmitted == false` (ZeroKit aborted encoding before commit), each token fires `completeNow()`
    /// immediately AND any pending backdrop cache update is rolled back so an aborted encode can never poison the cache.
    public func finishEncodeScopedSwiftUITokens(wasSubmitted: Bool) {
        let cmdBuf = lastEncodedCommandBuffer
        lastEncodedCommandBuffer = nil
        if wasSubmitted, let commit = pendingBackdropCommit {
            if commit.didBase {
                lastBackdropRenderTime = commit.time
                lastBackdropLightMode = commit.light
                lastBackdropPulse = commit.pulse
                lastBackdropConfig = commit.config
                lastBackdropViewportPx = commit.vp
            }
            if let cmdBuf, cmdBuf.status == .completed {
                completeBackdropGPU(
                    generation: commit.generation,
                    succeeded: true,
                    baseValid: commit.didBase,
                    blurValid: commit.didBlur
                )
            }
        } else if !wasSubmitted, let commit = pendingBackdropCommit {
            _ = bumpBackdropGeneration(clearBase: commit.didBase, clearBlur: commit.didBlur)
            if commit.didBase {
                lastBackdropRenderTime = -10.0
            }
        }
        pendingBackdropCommit = nil
        let tokens = pendingEncodeSwiftUITokens
        pendingEncodeSwiftUITokens.removeAll(keepingCapacity: true)
        if !wasSubmitted {
            for token in tokens {
                token.completeNow()
            }
        }
    }

    private func bucketDimension(_ px: Int) -> Int {
        max(256, ((max(4, px) + 255) / 256) * 256)
    }

    private func invalidateBackdropCaches() {
        cloudSharpTexCache.clear()
        hasAllocatedSharpBackdropTexture = false
        cloudQuarterTexCache.clear()
        cloudBlurTexCache.clear()
        cloudEighthTexCache.clear()
        cloudSixteenthTexCache.clear()
        cloud32ndTexCache.clear()
        cloudMaskACache.clear()
        cloudMaskBCache.clear()
        contentCloudMaskSizePx = nil
        extensionBucketPx = (0, 0)
        extensionBucketFormat = .invalid
        lastBackdropRenderTime = -10.0
        lastBackdropLightMode = -1.0
        lastBackdropPulse = -1.0
        lastBackdropConfig = nil
        lastBackdropViewportPx = (0, 0)
        lastBackdropWasSharp = false
        lastBackdropTextureSizePx = (0, 0)
        _ = bumpBackdropGeneration(clearBase: true, clearBlur: true)
        _ = readBackdropCompletionState()
        pendingBackdropCommit = nil
        lastBaseRefractionQuarterTex = nil
        lastBaseRefractionBlurTex = nil
    }

    /// Releases oversized 256px-bucketed backdrop/cloud scratch caches when the window shrinks >512px.
    public func trimOversizedTargets(currentPxW: Int, currentPxH: Int) {
        let bW = bucketDimension(currentPxW)
        let bH = bucketDimension(currentPxH)
        if extensionBucketPx.0 - bW > 512 || extensionBucketPx.1 - bH > 512 {
            invalidateBackdropCaches()
        }
    }

    /// Releases ALL extension-owned GPU scratch textures (Cloud Mist pyramid, 20 Hz cached backdrop,
    /// Pass-0 artifact composite target, and overlay orb/smoke sprite pool) AND clears strong texture
    /// references held in `frameParams` during idle memory reclaim.
    public func enterIdleMemoryReclaim() {
        scratchTextureCache.clear()
        invalidateBackdropCaches()
        artifactSlotCompositeTexCache.clear()
        for cache in orbSpriteTexCaches {
            cache.clear()
        }
        orbSpriteTexCaches.removeAll(keepingCapacity: false)
        frameParams.baseOrbSpriteJobs.removeAll(keepingCapacity: false)
        frameParams.overlayOrbSpriteJobs.removeAll(keepingCapacity: false)
        frameParams.artifactSlotCompositeTexture = nil
        lastEncodedCommandBuffer = nil
        hasAllocatedScratchTextures = false
    }

    public init(device: MTLDevice) throws {
        self.pipelines = try MetalPipelineLibrary.shared(for: device)
        self.fallbackTex = try Self.makeFallbackTexture(device: device)
    }

    public init(pipelines: MetalPipelineLibrary) throws {
        self.pipelines = pipelines
        self.fallbackTex = try Self.makeFallbackTexture(device: pipelines.device)
    }

    private static func makeFallbackTexture(device: MTLDevice) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 2,
            height: 2,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = device.zkCPUAccessibleTextureStorageMode
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw NSError(domain: "SuperspaceCompositorExtension", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate fallback texture"])
        }
        let zeros = [UInt8](repeating: 0, count: 2 * 2 * 4)
        tex.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: zeros, bytesPerRow: 2 * 4)
        return tex
    }

    /// Installs `hooks.background` (Living Atmospheric Backdrop + Cloud Mist), `hooks.preGlass`
    /// (procedural shader scenes + base Living Orb / Sky Smoke), `hooks.postGlass` (`.skyBack` Living Orb / Sky Smoke),
    /// and `hooks.overlay` (`.skyFront` / `.skyTop` Living Orb / Sky Smoke above capsule glass & shadows).
    public func attach(to compositor: ZeroKitCore.Compositor) {
        compositor.renderHooks.background = { [weak self] passCtx in
            self?.encodeBackground(passCtx) ?? 0
        }
        compositor.renderHooks.preGlass = { [weak self] passCtx in
            self?.encodePreGlass(passCtx) ?? 0
        }
        compositor.renderHooks.postGlass = { [weak self] passCtx in
            self?.encodePostGlass(passCtx) ?? 0
        }
        compositor.renderHooks.overlay = { [weak self] passCtx in
            self?.encodeOverlay(passCtx) ?? 0
        }
    }

    /// Detaches hooks from `compositor.renderHooks`.
    public func detach(from compositor: ZeroKitCore.Compositor) {
        compositor.renderHooks.background = nil
        compositor.renderHooks.preGlass = nil
        compositor.renderHooks.postGlass = nil
        compositor.renderHooks.overlay = nil
    }

    private var effectiveBackdropTime: Float {
        let speed = frameParams.backdrop.speed
        guard speed.isFinite, speed > 0.0 else { return 0.0 }
        return frameParams.elapsedTime * 0.22 * speed
    }

    /// Encodes Superspace's Living Atmospheric Backdrop (`contoursFragment`) + optional Content-Column Cloud Mist
    /// (`cloudRegions`) into `passCtx.activeTargetTexture`.
    /// - `backdropAlpha < 0.005`: clears transparent `(0, 0, 0, 0)` and returns `1` so ZeroKit does not draw an opaque default backdrop in ambient sky mode.
    /// - `0.005 <= backdropAlpha < 0.999`: clears transparent and hardware-blends `contoursFragment` via constant `blendAlpha`.
    /// - `backdropAlpha >= 0.999`: full-bandwidth opaque pass (`loadAction = .dontCare`).
    @discardableResult
    public func encodeBackground(_ passCtx: CompositorPassContext) -> Int {
        let pxW = max(1, passCtx.viewportPx.x)
        let pxH = max(1, passCtx.viewportPx.y)
        let alpha = max(0.0, min(1.0, frameParams.backdropAlpha))
        lastEncodedCommandBuffer = passCtx.commandBuffer
        lastBaseRefractionQuarterTex = nil
        lastBaseRefractionBlurTex = nil

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = passCtx.activeTargetTexture
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        rpd.colorAttachments[0].storeAction = .store

        var draws = 0
        if alpha < 0.005 || frameParams.fullyCoveredByOpaqueSlot {
            rpd.colorAttachments[0].loadAction = .clear
            guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
                return 0
            }
            enc.endEncoding()
            backgroundPassCount += 1
            draws = 1
        } else {
            // 256px-bucketed 20 Hz Living Atmospheric Backdrop cache (zero intra-bucket reallocs + 6x lower GPU
            // fragment ALU on 120 Hz scrolling & static `speed == 0` backdrops, matching legacy Pass 0A).
            let needsBlur = !frameParams.cloudRegions.isEmpty
                || !frameParams.preGlassCustomUIInstances.isEmpty
                || !frameParams.baseOrbSpriteJobs.isEmpty

            if let (qTex, cBlur) = ensureCachedBackdropAndBlur(passCtx, pxW: pxW, pxH: pxH, needsBlur: needsBlur) {
                lastBaseRefractionQuarterTex = qTex
                lastBaseRefractionBlurTex = cBlur

                let isOpaque = alpha >= 0.999
                rpd.colorAttachments[0].loadAction = isOpaque ? .dontCare : .clear
                // Keep opaque and blended blit pipelines strictly in separate caches so an opaque frame
                // never disables alpha blending for subsequent summon/dismiss fades (and preserves
                // premultiplied RGB = c.rgb * alpha on transparent OS Space targets).
                let blitPSO: MTLRenderPipelineState
                if isOpaque {
                    blitPSO = backdropBlitPipelineCache.pipeline(for: passCtx) { fmt in
                        self.pipelines.pipeline(
                            vertex: "fullscreenVertex",
                            fragment: "blitSceneFragment",
                            pixelFormat: fmt,
                            blending: false
                        )
                    }
                } else {
                    blitPSO = backdropFadePipelineCache.pipeline(for: passCtx) { fmt in
                        self.pipelines.pipeline(
                            vertex: "fullscreenVertex",
                            fragment: "blitSceneFragment",
                            pixelFormat: fmt,
                            blending: true
                        )
                    }
                }
                guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
                    return 0
                }
                enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pxW), height: Double(pxH), znear: 0, zfar: 1))
                enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: pxW, height: pxH))
                var blitAlpha = alpha
                enc.setRenderPipelineState(blitPSO)
                enc.setFragmentTexture(qTex, index: 0)
                enc.setFragmentBytes(&blitAlpha, length: MemoryLayout<Float>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                backgroundPassCount += 1
                draws = 1

                if !frameParams.cloudRegions.isEmpty, let cBlur {
                    draws += encodeCloudMistOverlay(passCtx, pxW: pxW, pxH: pxH, alpha: alpha, cBlur: cBlur)
                }
            } else {
                // Fallback direct render if scratch cache allocation fails under extreme VRAM pressure.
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
                    pso = contoursFadePipelineCache.pipeline(for: passCtx) { fmt in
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
                    time: effectiveBackdropTime,
                    lightMode: frameParams.lightMode,
                    pulse: frameParams.activePulse,
                    backdrop: frameParams.backdrop
                )
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<ContoursUniformsGPU>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                backgroundPassCount += 1
                backdropShaderRenderCount += 1
                draws = 1
            }
        }

        // Bake `.nativeArtifact` / `.base` Living Orb sprites with live 1/4-res backdrop refraction so
        // Settings & Constellation orbs composite strictly in exact `withOrderedGroup` painter order.
        if !frameParams.baseOrbSpriteJobs.isEmpty {
            let bTex = lastBaseRefractionBlurTex ?? lastBaseRefractionQuarterTex ?? fallbackTex
            let sTex = lastBaseRefractionQuarterTex ?? bTex
            draws += encodeOverlayOrbSprites(
                frameParams.baseOrbSpriteJobs,
                passCtx: passCtx,
                blurTex: bTex,
                sceneTex: sTex,
                blurUVScale: SIMD2<Float>(1.0, 1.0),
                sceneUVScale: SIMD2<Float>(1.0, 1.0)
            )
        }

        // Draw Pass-0 external live IOSurface/OSR slots and procedural shader artifacts strictly at the tail of
        // `hooks.background` (BEFORE `.baseChrome` / `.cards` chat & sidebar, and BEFORE Pass 1 blur pyramid).
        draws += encodePass0ArtifactSlots(passCtx, pxW: pxW, pxH: pxH)
        return draws
    }

    private func resolveExtensionBucket(pxW: Int, pxH: Int, format: MTLPixelFormat) -> (bW: Int, bH: Int, reallocated: Bool) {
        let reqW = bucketDimension(pxW)
        let reqH = bucketDimension(pxH)
        let canReuse = extensionBucketFormat == format
            && extensionBucketPx.0 >= pxW
            && extensionBucketPx.1 >= pxH
            && (extensionBucketPx.0 - reqW) <= 512
            && (extensionBucketPx.1 - reqH) <= 512
        if canReuse {
            return (extensionBucketPx.0, extensionBucketPx.1, false)
        }
        extensionBucketPx = (reqW, reqH)
        extensionBucketFormat = format
        extensionBucketAllocationCount += 1
        lastBackdropRenderTime = -10.0
        _ = bumpBackdropGeneration(clearBase: true, clearBlur: true)
        return (reqW, reqH, true)
    }

    private func ensureCachedBackdropAndBlur(
        _ passCtx: CompositorPassContext,
        pxW: Int,
        pxH: Int,
        needsBlur: Bool
    ) -> (quarter: MTLTexture, blurred: MTLTexture?)? {
        let dev = passCtx.activeTargetTexture.device
        let fmt = passCtx.activePixelFormat
        let (bW, bH, reallocated) = resolveExtensionBucket(pxW: pxW, pxH: pxH, format: fmt)
        let wantsSharp = (frameParams.backdrop.style == .fold || frameParams.backdrop.style == .horizon)
        if !wantsSharp && hasAllocatedSharpBackdropTexture {
            cloudSharpTexCache.clear()
            hasAllocatedSharpBackdropTexture = false
        }
        let hw = max(2, bW / 2)
        let hh = max(2, bH / 2)
        let qw = max(2, bW / 4)
        let qh = max(2, bH / 4)
        let ew = max(2, bW / 8)
        let eh = max(2, bH / 8)
        let sw = max(2, bW / 16)
        let sh = max(2, bH / 16)
        let tw = max(2, bW / 32)
        let th = max(2, bH / 32)

        guard let qTex = cloudQuarterTexCache.scratchTexture(device: dev, width: qw, height: qh, pixelFormat: fmt, label: "SSCloudQuarter") else {
            return nil
        }
        let sharpTex: MTLTexture? = wantsSharp
            ? cloudSharpTexCache.scratchTexture(device: dev, width: hw, height: hh, pixelFormat: fmt, label: "SSCloudSharp")
            : nil
        if sharpTex != nil {
            hasAllocatedSharpBackdropTexture = true
        }
        let renderTex: MTLTexture = sharpTex ?? qTex
        let usingSharp = (sharpTex != nil)
        lastBackdropTextureSizePx = (renderTex.width, renderTex.height)
        hasAllocatedScratchTextures = true

        let completionState = readBackdropCompletionState()
        let speed = frameParams.backdrop.speed
        let isAnimated = speed.isFinite && speed > 0.0
        let dt = frameParams.elapsedTime - lastBackdropRenderTime
        let timeDue = isAnimated && (dt >= (1.0 / 20.0) || dt < 0)
        let stateChanged = reallocated
            || !completionState.baseValid
            || completionState.gpuError
            || forceBackdropRefresh
            || lastBackdropWasSharp != usingSharp
            || lastBackdropConfig != frameParams.backdrop
            || abs(frameParams.lightMode - lastBackdropLightMode) > 0.001
            || abs(frameParams.activePulse - lastBackdropPulse) > 0.01
            || lastBackdropViewportPx.0 != pxW
            || lastBackdropViewportPx.1 != pxH
        let needBackdropRender = stateChanged || timeDue
        var renderedFreshBackdrop = false
        var renderedFreshBlur = false
        var commitGen: UInt64 = 0
        let blurAlreadyReady = completionState.baseValid && completionState.blurValid && !needBackdropRender

        if needBackdropRender {
            commitGen = bumpBackdropGeneration(clearBase: true, clearBlur: true)
            let opaqueBackdropPSO = backdropPipelineCache.pipeline(for: passCtx) { f in
                self.pipelines.pipeline(vertex: "fullscreenVertex", fragment: "contoursFragment", pixelFormat: f, blending: false)
            }
            let qRP = MTLRenderPassDescriptor()
            qRP.colorAttachments[0].texture = renderTex
            qRP.colorAttachments[0].loadAction = .dontCare
            qRP.colorAttachments[0].storeAction = .store
            guard let qEnc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: qRP) else { return nil }
            qEnc.setRenderPipelineState(opaqueBackdropPSO)
            var qUniforms = ContoursUniformsGPU.make(
                pxW: Float(pxW),
                pxH: Float(pxH),
                time: effectiveBackdropTime,
                lightMode: frameParams.lightMode,
                pulse: frameParams.activePulse,
                backdrop: frameParams.backdrop
            )
            qEnc.setFragmentBytes(&qUniforms, length: MemoryLayout<ContoursUniformsGPU>.stride, index: 0)
            qEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            qEnc.endEncoding()
            lastBackdropWasSharp = usingSharp
            backdropShaderRenderCount += 1
            renderedFreshBackdrop = true
        }

        func recordPendingCompletion(didBase: Bool, didBlur: Bool, gen: UInt64) {
            guard didBase || didBlur else { return }
            let box = backdropErrorStateBox
            passCtx.commandBuffer.addCompletedHandler { cb in
                box.complete(
                    generation: gen,
                    succeeded: cb.status == .completed,
                    baseValid: didBase,
                    blurValid: didBlur
                )
            }
            pendingBackdropCommit = (
                time: didBase ? frameParams.elapsedTime : lastBackdropRenderTime,
                light: didBase ? frameParams.lightMode : lastBackdropLightMode,
                pulse: didBase ? frameParams.activePulse : lastBackdropPulse,
                config: didBase ? frameParams.backdrop : (lastBackdropConfig ?? frameParams.backdrop),
                vp: didBase ? (pxW, pxH) : lastBackdropViewportPx,
                generation: gen,
                didBase: didBase,
                didBlur: didBlur
            )
        }

        if !needsBlur {
            recordPendingCompletion(didBase: renderedFreshBackdrop, didBlur: false, gen: commitGen)
            return (renderTex, blurAlreadyReady ? cloudBlurTexCache.scratchTexture(device: dev, width: qw, height: qh, pixelFormat: fmt, label: "SSCloudBlur") : nil)
        }

        guard let cBlur = cloudBlurTexCache.scratchTexture(device: dev, width: qw, height: qh, pixelFormat: fmt, label: "SSCloudBlur"),
              let b8 = cloudEighthTexCache.scratchTexture(device: dev, width: ew, height: eh, pixelFormat: fmt, label: "SSCloudB8"),
              let b16 = cloudSixteenthTexCache.scratchTexture(device: dev, width: sw, height: sh, pixelFormat: fmt, label: "SSCloudB16"),
              let b32 = cloud32ndTexCache.scratchTexture(device: dev, width: tw, height: th, pixelFormat: fmt, label: "SSCloudB32") else {
            recordPendingCompletion(didBase: renderedFreshBackdrop, didBlur: false, gen: commitGen)
            return (renderTex, nil)
        }

        if !blurAlreadyReady {
            if !renderedFreshBackdrop {
                commitGen = bumpBackdropGeneration(clearBase: false, clearBlur: true)
            }
            let kDown = kawaseDownPipelineCache.pipeline(for: passCtx) { f in
                self.pipelines.pipeline(vertex: "fullscreenVertex", fragment: "kawaseDownFragment", pixelFormat: f, blending: false)
            }
            let kUp = kawaseUpPipelineCache.pipeline(for: passCtx) { f in
                self.pipelines.pipeline(vertex: "fullscreenVertex", fragment: "kawaseUpFragment", pixelFormat: f, blending: false)
            }
            func runKawase(_ pso: MTLRenderPipelineState, src: MTLTexture, dst: MTLTexture, offset: Float) -> Bool {
                let krp = MTLRenderPassDescriptor()
                krp.colorAttachments[0].texture = dst
                krp.colorAttachments[0].loadAction = .dontCare
                krp.colorAttachments[0].storeAction = .store
                guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: krp) else { return false }
                var u = HookBlurUniformsGPU(
                    texelSize: SIMD2<Float>(1.0 / Float(max(1, src.width)), 1.0 / Float(max(1, src.height))),
                    offset: offset
                )
                enc.setRenderPipelineState(pso)
                enc.setFragmentTexture(src, index: 0)
                enc.setFragmentBytes(&u, length: MemoryLayout<HookBlurUniformsGPU>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                enc.endEncoding()
                return true
            }
            // When rendering half-res sharp `.fold`/`.horizon`, cleanly downsample into `qTex` before the 8th-res Kawase pyramid.
            if renderTex !== qTex {
                guard runKawase(kDown, src: renderTex, dst: qTex, offset: 1.0) else {
                    recordPendingCompletion(didBase: renderedFreshBackdrop, didBlur: false, gen: commitGen)
                    return (renderTex, nil)
                }
            }
            guard runKawase(kDown, src: qTex, dst: b8, offset: 2.4),
                  runKawase(kDown, src: b8, dst: b16, offset: 2.8),
                  runKawase(kDown, src: b16, dst: b32, offset: 3.2),
                  runKawase(kUp, src: b32, dst: b16, offset: 2.8),
                  runKawase(kUp, src: b16, dst: b8, offset: 2.4),
                  runKawase(kUp, src: b8, dst: cBlur, offset: 2.2) else {
                recordPendingCompletion(didBase: renderedFreshBackdrop, didBlur: false, gen: commitGen)
                return (renderTex, nil)
            }
            renderedFreshBlur = true
        }
        recordPendingCompletion(didBase: renderedFreshBackdrop, didBlur: renderedFreshBlur, gen: commitGen)
        return (renderTex, cBlur)
    }

    private func encodeCloudMistOverlay(
        _ passCtx: CompositorPassContext,
        pxW: Int,
        pxH: Int,
        alpha: Float,
        cBlur: MTLTexture
    ) -> Int {
        let dev = passCtx.activeTargetTexture.device
        let mw = max(2, extensionBucketPx.0 / 8)
        let mh = max(2, extensionBucketPx.1 / 8)

        guard let maskA = cloudMaskACache.scratchTexture(device: dev, width: mw, height: mh, pixelFormat: .r8Unorm, label: "SSCloudMaskA"),
              let maskB = cloudMaskBCache.scratchTexture(device: dev, width: mw, height: mh, pixelFormat: .r8Unorm, label: "SSCloudMaskB") else {
            return 0
        }
        contentCloudMaskSizePx = (maskA.width, maskA.height)
        hasAllocatedScratchTextures = true

        // Rasterize semantic cloud regions into 1/8-res R8Unorm mask with `.max` blending + 4-pass wide Kawase.
        let mrp = MTLRenderPassDescriptor()
        mrp.colorAttachments[0].texture = maskA
        mrp.colorAttachments[0].loadAction = .clear
        mrp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        mrp.colorAttachments[0].storeAction = .store
        guard let mEnc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: mrp) else { return 0 }
        var maskU = HookCloudMaskRegionUniformsGPU(resolution: SIMD2<Float>(Float(pxW), Float(pxH)))
        let count = min(frameParams.cloudRegions.count, 64)
        mEnc.setRenderPipelineState(pipelines.cloudMaskRegionPipeline)
        frameParams.cloudRegions.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress, count > 0 {
                mEnc.setVertexBytes(base, length: count * MemoryLayout<CloudRegionGPU>.stride, index: 0)
                mEnc.setVertexBytes(&maskU, length: MemoryLayout<HookCloudMaskRegionUniformsGPU>.stride, index: 1)
                mEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
            }
        }
        mEnc.endEncoding()

        let offsetScale = max(0.5, min(1.25, passCtx.scale * 0.5))
        let blurOffsets: [Float] = [1.6 * offsetScale, 3.0 * offsetScale, 4.6 * offsetScale, 6.4 * offsetScale]
        var srcMask = maskA
        var dstMask = maskB
        for off in blurOffsets {
            let brp = MTLRenderPassDescriptor()
            brp.colorAttachments[0].texture = dstMask
            brp.colorAttachments[0].loadAction = .dontCare
            brp.colorAttachments[0].storeAction = .store
            guard let bEnc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: brp) else { return 0 }
            var u = HookBlurUniformsGPU(
                texelSize: SIMD2<Float>(1.0 / Float(max(1, srcMask.width)), 1.0 / Float(max(1, srcMask.height))),
                offset: off
            )
            bEnc.setRenderPipelineState(pipelines.cloudMaskBlurPipeline)
            bEnc.setFragmentTexture(srcMask, index: 0)
            bEnc.setFragmentBytes(&u, length: MemoryLayout<HookBlurUniformsGPU>.stride, index: 0)
            bEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            bEnc.endEncoding()
            swap(&srcMask, &dstMask)
        }

        // Composite blurred backdrop through soft cloud mask onto `passCtx.activeTargetTexture`.
        let compPSO = cloudCompositePipelineCache.pipeline(for: passCtx) { f in
            self.pipelines.pipeline(vertex: "fullscreenVertex", fragment: "contentCloudCompositeFragment", pixelFormat: f, blending: true)
        }
        let compRP = passCtx.makeLoadRenderPassDescriptor()
        guard let cEnc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: compRP) else { return 0 }
        cEnc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pxW), height: Double(pxH), znear: 0, zfar: 1))
        cEnc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: pxW, height: pxH))
        var cloudOpacity = alpha
        cEnc.setRenderPipelineState(compPSO)
        cEnc.setFragmentTexture(cBlur, index: 0)
        cEnc.setFragmentTexture(srcMask, index: 1)
        cEnc.setFragmentBytes(&cloudOpacity, length: MemoryLayout<Float>.stride, index: 0)
        cEnc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        cEnc.endEncoding()

        cloudMistPassCount += 1
        return 1
    }

    private func encodePass0ArtifactSlots(
        _ passCtx: CompositorPassContext,
        pxW: Int,
        pxH: Int
    ) -> Int {
        let hasWeb = (frameParams.webSlotGeo?.opacity ?? 0) > 0.01
        let hasApp = (frameParams.appWindowSlotGeo?.opacity ?? 0) > 0.01 && (appWindowTextureProvider?() != nil)
        let hasSwiftUI = (frameParams.swiftuiSlotGeo?.opacity ?? 0) > 0.01 && frameParams.swiftuiExpectedRunKey != nil
        let hasShader: Bool = {
            guard let r = frameParams.preGlassShaderRectPx else { return false }
            return r.width > 1.0 && r.height > 1.0
        }()
        let compositeTex = frameParams.artifactSlotCompositeTexture
        guard compositeTex != nil || hasWeb || hasApp || hasSwiftUI || hasShader else { return 0 }

        let targetFmt: MTLPixelFormat = compositeTex?.pixelFormat ?? passCtx.activePixelFormat
        let rpd: MTLRenderPassDescriptor
        if let compositeTex {
            let clearRPD = MTLRenderPassDescriptor()
            clearRPD.colorAttachments[0].texture = compositeTex
            clearRPD.colorAttachments[0].loadAction = .clear
            clearRPD.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            clearRPD.colorAttachments[0].storeAction = .store
            rpd = clearRPD
        } else {
            rpd = passCtx.makeLoadRenderPassDescriptor()
        }
        guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
            if compositeTex != nil {
                artifactSlotCompositeTexCache.clear()
            }
            return 0
        }
        guard hasWeb || hasApp || hasSwiftUI || hasShader else {
            enc.endEncoding()
            return 0
        }
        let targetTex = compositeTex ?? passCtx.activeTargetTexture
        let clampedW = max(1, min(pxW, targetTex.width))
        let clampedH = max(1, min(pxH, targetTex.height))
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(clampedW), height: Double(clampedH), znear: 0, zfar: 1))
        enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: clampedW, height: clampedH))

        var draws = 0
        func drawArtifactQuad(rectPx: SIMD4<Float>, radiusPx: Float, sceneMode: Float, texture: MTLTexture?) {
            let pso: MTLRenderPipelineState
            if texture != nil {
                if compositeTex != nil {
                    pso = self.pipelines.pipeline(
                        vertex: "artifactVertex",
                        fragment: "artifactTextureFragment",
                        pixelFormat: targetFmt,
                        blending: true
                    )
                } else {
                    pso = artifactTexturePipelineCache.pipeline(for: passCtx) { fmt in
                        self.pipelines.pipeline(
                            vertex: "artifactVertex",
                            fragment: "artifactTextureFragment",
                            pixelFormat: fmt,
                            blending: true
                        )
                    }
                }
            } else {
                if compositeTex != nil {
                    pso = self.pipelines.pipeline(
                        vertex: "artifactVertex",
                        fragment: "artifactSceneFragment",
                        pixelFormat: targetFmt,
                        blending: true
                    )
                } else {
                    pso = preGlassPipelineCache.pipeline(for: passCtx) { fmt in
                        self.pipelines.pipeline(
                            vertex: "artifactVertex",
                            fragment: "artifactSceneFragment",
                            pixelFormat: fmt,
                            blending: true
                        )
                    }
                }
            }
            var artU = ArtifactUniformsGPU(
                resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
                rectOrigin: SIMD2<Float>(rectPx.x, rectPx.y),
                rectSize: SIMD2<Float>(rectPx.z, rectPx.w),
                cornerRadius: radiusPx,
                time: frameParams.elapsedTime,
                sceneMode: sceneMode,
                lightMode: frameParams.lightMode,
                expansion: frameParams.preGlassExpansion,
                backingScale: passCtx.scale,
                texSize: texture.map { SIMD2<Float>(Float($0.width), Float($0.height)) } ?? .zero
            )
            enc.setRenderPipelineState(pso)
            enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
            enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
            if let tex = texture {
                enc.setFragmentTexture(tex, index: 0)
            }
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            draws += 1
        }

        if let ws = frameParams.webSlotGeo, ws.opacity > 0.01 {
            if let wTex = webTextureProvider?() {
                drawArtifactQuad(rectPx: ws.rectPx, radiusPx: ws.radiusPx, sceneMode: 4, texture: wTex)
            } else {
                drawArtifactQuad(rectPx: ws.rectPx, radiusPx: ws.radiusPx, sceneMode: 6.0, texture: nil)
            }
        }

        if let aw = frameParams.appWindowSlotGeo, aw.opacity > 0.01,
           let awTex = appWindowTextureProvider?() {
            drawArtifactQuad(rectPx: aw.rectPx, radiusPx: aw.radiusPx, sceneMode: 4, texture: awTex)
        }

        if let sw = frameParams.swiftuiSlotGeo, sw.opacity > 0.01,
           let expectedKey = frameParams.swiftuiExpectedRunKey,
           let swFrame = swiftuiFrameAcquirer?(expectedKey) {
            // Acquire strictly at encode time and bind a once-only `GPUCompletionRetainedToken` to BOTH
            // `cmdBuf.addCompletedHandler` (committed GPU completion) AND `pendingEncodeSwiftUITokens`
            // (immediate deterministic release if ZeroKit aborts before committing!).
            let token = GPUCompletionRetainedToken(swFrame.onGPUComplete)
            pendingEncodeSwiftUITokens.append(token)
            passCtx.commandBuffer.addCompletedHandler { _ in
                _ = token
            }
            drawArtifactQuad(rectPx: sw.rectPx, radiusPx: sw.radiusPx, sceneMode: 4, texture: swFrame.texture)
        }

        if let rectPx = frameParams.preGlassShaderRectPx,
           rectPx.width > 1.0,
           rectPx.height > 1.0 {
            drawArtifactQuad(
                rectPx: SIMD4<Float>(Float(rectPx.origin.x), Float(rectPx.origin.y), Float(rectPx.size.width), Float(rectPx.size.height)),
                radiusPx: frameParams.preGlassCornerRadiusPx,
                sceneMode: frameParams.preGlassSceneIndex,
                texture: nil
            )
            preGlassPassCount += 1
        }

        enc.endEncoding()
        return draws
    }

    /// Encodes base-layer custom Mode 2 Living Orb / Mode 4 Sky Smoke halos into `passCtx.activeTargetTexture`
    /// right before ZeroKit's 6-mip `.rgba16Float` blur pyramid, binding the live 1/4-res Living Backdrop +
    /// Dual-Kawase blur pyramid so Settings / Orchestration orbs refract real surroundings (never black fallback).
    @discardableResult
    public func encodePreGlass(_ passCtx: CompositorPassContext) -> Int {
        guard !frameParams.preGlassCustomUIInstances.isEmpty else { return 0 }
        let blurTex = lastBaseRefractionBlurTex ?? lastBaseRefractionQuarterTex ?? fallbackTex
        let sceneTex = lastBaseRefractionQuarterTex ?? blurTex
        let draws = encodeCustomUIInstances(
            frameParams.preGlassCustomUIInstances,
            passCtx: passCtx,
            blurTex: blurTex,
            sceneTex: sceneTex,
            uvScale: SIMD2<Float>(1.0, 1.0)
        )
        if draws > 0 {
            preGlassPassCount += 1
        }
        return draws
    }

    /// Encodes inset (`topInsetPt > 0`) `ScrollEdgePocket` veils, `.skyBack` / Sky Smoke halos, AND
    /// cropped `.rgba16Float` Living Orb sprite textures right after ZeroKit's `.glassChrome` pass and
    /// strictly before `.overlay` / `.menuOverlay` foreground glass, text, and modals.
    @discardableResult
    public func encodePostGlass(_ passCtx: CompositorPassContext) -> Int {
        var draws = 0
        let bTex = passCtx.glassMipTexture ?? fallbackTex
        let sTex = passCtx.sceneTexture ?? fallbackTex
        let blurUV = (passCtx.glassMipTexture != nil) ? passCtx.uvScale : SIMD2<Float>(1.0, 1.0)
        let sceneUV = (passCtx.sceneTexture != nil) ? passCtx.uvScale : SIMD2<Float>(1.0, 1.0)

        if let pocket = frameParams.insetScrollEdgePocket,
           pocket.intensity > 0.002,
           frameParams.backdropAlpha >= 0.005 {
            draws += encodeInsetScrollEdgePocket(
                pocket,
                passCtx: passCtx,
                blurTex: bTex,
                sceneTex: sTex,
                blurUVScale: blurUV
            )
        }

        if !frameParams.overlayCustomUIInstances.isEmpty {
            draws += encodeCustomUIInstances(
                frameParams.overlayCustomUIInstances,
                passCtx: passCtx,
                blurTex: bTex,
                sceneTex: sTex,
                uvScale: blurUV,
                sceneUVScale: sceneUV
            )
        }

        if !frameParams.overlayOrbSpriteJobs.isEmpty {
            draws += encodeOverlayOrbSprites(
                frameParams.overlayOrbSpriteJobs,
                passCtx: passCtx,
                blurTex: bTex,
                sceneTex: sTex,
                blurUVScale: blurUV,
                sceneUVScale: sceneUV
            )
        }
        if draws > 0 {
            postGlassPassCount += 1
        }
        return draws
    }

    private func encodeOverlayOrbSprites(
        _ jobs: [ZeroKitOverlayOrbSpriteJob],
        passCtx: CompositorPassContext,
        blurTex: MTLTexture,
        sceneTex: MTLTexture,
        blurUVScale: SIMD2<Float>,
        sceneUVScale: SIMD2<Float>
    ) -> Int {
        let pxW = max(1, passCtx.viewportPx.x)
        let pxH = max(1, passCtx.viewportPx.y)
        let pso = self.pipelines.pipeline(
            vertex: "uiSurfaceCroppedVertex",
            fragment: "uiSurfaceFragment",
            pixelFormat: .rgba16Float,
            blending: false
        )
        var passU = HookUIPassUniformsGPU(
            resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
            blurUVScale: blurUVScale,
            sceneUVScale: sceneUVScale,
            blurMaxUV: SIMD2<Float>(
                max(0.001, blurUVScale.x - 0.5 / Float(max(1, blurTex.width))),
                max(0.001, blurUVScale.y - 0.5 / Float(max(1, blurTex.height)))
            ),
            sceneMaxUV: SIMD2<Float>(
                max(0.001, sceneUVScale.x - 0.5 / Float(max(1, sceneTex.width))),
                max(0.001, sceneUVScale.y - 0.5 / Float(max(1, sceneTex.height)))
            )
        )
        var draws = 0
        for job in jobs {
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = job.texture
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            rpd.colorAttachments[0].storeAction = .store
            guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
                for cache in orbSpriteTexCaches {
                    cache.clear()
                }
                continue
            }
            enc.setViewport(MTLViewport(
                originX: 0,
                originY: 0,
                width: Double(job.texture.width),
                height: Double(job.texture.height),
                znear: 0,
                zfar: 1
            ))
            enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: job.texture.width, height: job.texture.height))
            enc.setRenderPipelineState(pso)
            var inst = job.instance
            var bounds = job.boundsPx
            enc.setVertexBytes(&inst, length: MemoryLayout<UIInstanceGPU>.stride, index: 0)
            enc.setVertexBytes(&passU, length: MemoryLayout<HookUIPassUniformsGPU>.stride, index: 1)
            enc.setVertexBytes(&bounds, length: MemoryLayout<SIMD4<Float>>.stride, index: 2)
            enc.setFragmentTexture(blurTex, index: 0)
            enc.setFragmentTexture(sceneTex, index: 1)
            enc.setFragmentBytes(&passU, length: MemoryLayout<HookUIPassUniformsGPU>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: 1)
            enc.endEncoding()
            draws += 1
        }
        if draws > 0 {
            orbSpritePassCount += 1
        }
        return draws
    }

    private func encodeInsetScrollEdgePocket(
        _ pocket: SuperspaceCore.ScrollEdgePocketConfig,
        passCtx: CompositorPassContext,
        blurTex: MTLTexture,
        sceneTex: MTLTexture,
        blurUVScale: SIMD2<Float>
    ) -> Int {
        let pxW = max(1, passCtx.viewportPx.x)
        let pxH = max(1, passCtx.viewportPx.y)
        let s = max(1.0, passCtx.scale)
        let viewportWPt = Float(pxW) / s
        let minXPx = max(0, min(pxW, Int(floorf(pocket.leadingInsetPt * s))))
        let maxXPx = max(minXPx, min(pxW, Int(ceilf((viewportWPt - pocket.trailingInsetPt) * s))))
        let minYPx = max(0, min(pxH, Int(floorf(pocket.topInsetPt * s))))
        let maxYPx = max(minYPx, min(pxH, Int(ceilf((pocket.topInsetPt + pocket.pocketExtentPt) * s))))
        guard maxXPx > minXPx, maxYPx > minYPx else { return 0 }

        let pso = scrollEdgePocketPipelineCache.pipeline(for: passCtx) { fmt in
            self.pipelines.pipeline(
                vertex: "fullscreenVertex",
                fragment: "scrollEdgePocketFragment",
                pixelFormat: fmt,
                blending: true
            )
        }
        let rpd = passCtx.makeLoadRenderPassDescriptor()
        guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return 0 }
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pxW), height: Double(pxH), znear: 0, zfar: 1))
        enc.setScissorRect(MTLScissorRect(x: minXPx, y: minYPx, width: maxXPx - minXPx, height: maxYPx - minYPx))
        var edgeU = ScrollEdgePocketUniformsGPU(
            resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
            uvScale: blurUVScale,
            boundsX: SIMD2<Float>(Float(minXPx), Float(maxXPx)),
            cutoffPt: pocket.barHeightPt * 0.72,
            maskSigmaPt: pocket.maskSigmaPt,
            backingScale: s,
            intensity: pocket.intensity,
            isLightMode: frameParams.lightMode,
            topYPt: pocket.topInsetPt,
            edgeFeatherPx: pocket.horizontalFeatherPt * s,
            tintColor: pocket.tintColor
        )
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(blurTex, index: 0)
        enc.setFragmentTexture(sceneTex, index: 1)
        enc.setFragmentBytes(&edgeU, length: MemoryLayout<ScrollEdgePocketUniformsGPU>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        insetScrollEdgePocketPassCount += 1
        return 1
    }

    /// Encodes `.skyFront` / `.skyTop` Mode 2 Living Orb & Mode 4 Sky Smoke halos on top of ZeroKit's
    /// `.overlay` and `.menuOverlay` layers so the Sky Capsule and Voice Mode Living Orbs sit cleanly
    /// above capsule glass and shadows while still refracting `glassMipTexture` and `sceneTexture`.
    @discardableResult
    public func encodeOverlay(_ passCtx: CompositorPassContext) -> Int {
        guard !frameParams.overlayTopCustomUIInstances.isEmpty else { return 0 }
        let bTex = passCtx.glassMipTexture ?? fallbackTex
        let sTex = passCtx.sceneTexture ?? fallbackTex
        let blurUV = (passCtx.glassMipTexture != nil) ? passCtx.uvScale : SIMD2<Float>(1.0, 1.0)
        let sceneUV = (passCtx.sceneTexture != nil) ? passCtx.uvScale : SIMD2<Float>(1.0, 1.0)
        let draws = encodeCustomUIInstances(
            frameParams.overlayTopCustomUIInstances,
            passCtx: passCtx,
            blurTex: bTex,
            sceneTex: sTex,
            uvScale: blurUV,
            sceneUVScale: sceneUV
        )
        if draws > 0 {
            overlayPassCount += 1
        }
        return draws
    }

    private func encodeCustomUIInstances(
        _ instances: [UIInstanceGPU],
        passCtx: CompositorPassContext,
        blurTex: MTLTexture,
        sceneTex: MTLTexture,
        uvScale: SIMD2<Float>,
        sceneUVScale: SIMD2<Float>? = nil
    ) -> Int {
        guard !instances.isEmpty else { return 0 }
        let pxW = max(1, passCtx.viewportPx.x)
        let pxH = max(1, passCtx.viewportPx.y)
        let pso = customUIPipelineCache.pipeline(for: passCtx) { fmt in
            self.pipelines.pipeline(
                vertex: "uiSurfaceVertex",
                fragment: "uiSurfaceFragment",
                pixelFormat: fmt,
                blending: true
            )
        }
        let rpd = passCtx.makeLoadRenderPassDescriptor()
        guard let enc = passCtx.commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return 0 }
        let clampedW = max(1, min(pxW, passCtx.activeTargetTexture.width))
        let clampedH = max(1, min(pxH, passCtx.activeTargetTexture.height))
        enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(clampedW), height: Double(clampedH), znear: 0, zfar: 1))
        enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: clampedW, height: clampedH))
        enc.setRenderPipelineState(pso)
        let sScale = sceneUVScale ?? uvScale
        var passU = HookUIPassUniformsGPU(
            resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
            blurUVScale: uvScale,
            sceneUVScale: sScale,
            blurMaxUV: SIMD2<Float>(
                max(0.001, uvScale.x - 0.5 / Float(max(1, blurTex.width))),
                max(0.001, uvScale.y - 0.5 / Float(max(1, blurTex.height)))
            ),
            sceneMaxUV: SIMD2<Float>(
                max(0.001, sScale.x - 0.5 / Float(max(1, sceneTex.width))),
                max(0.001, sScale.y - 0.5 / Float(max(1, sceneTex.height)))
            )
        )
        enc.setVertexBytes(&passU, length: MemoryLayout<HookUIPassUniformsGPU>.stride, index: 1)
        enc.setFragmentTexture(blurTex, index: 0)
        enc.setFragmentTexture(sceneTex, index: 1)
        enc.setFragmentBytes(&passU, length: MemoryLayout<HookUIPassUniformsGPU>.stride, index: 0)

        // Chunk strictly under Metal's 4 KiB `setVertexBytes` limit (32 * 96B = 3072B).
        let chunkLimit = 32
        var draws = 0
        var offset = 0
        while offset < instances.count {
            let count = min(chunkLimit, instances.count - offset)
            instances.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    enc.setVertexBytes(
                        base.advanced(by: offset),
                        length: count * MemoryLayout<UIInstanceGPU>.stride,
                        index: 0
                    )
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
                }
            }
            draws += 1
            offset += count
        }
        enc.endEncoding()
        return draws
    }
}
