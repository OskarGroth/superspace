import Foundation
import Darwin
import Metal
import QuartzCore
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@_spi(ZeroKitGPU) @_spi(ZeroKitGPU) import ZeroKitCore
import simd

// MARK: - High-Efficiency 120Hz Metal Compositor (Strictly Read-Only GPU Encoder)

public final class MetalRenderer {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let atlas: CoreTextAtlas
    public let selection = NativeTextSelectionController()
    public let chatVirtualizer = ChatVirtualizer()
    public let commandPalette = CommandPaletteController()
    public let webProvider: WebTextureProvider
    public let terminalProvider: TerminalSurfaceProvider
    public var appWindowProvider: AppWindowTextureProvider?
    public var swiftuiProvider: SwiftUIPreviewTextureProvider?
    public let imageCache: ChatImageTextureCache
    public let ctx: RenderContext

    public var onRequestSessionImage: ((String, String) -> Void)?
    public var onFramePresented: ((Double) -> Void)?
    public var onGpuCompleted: ((Double) -> Void)?
    public var isRemoteTerminalConnected: Bool = false
    public var remoteTerminalStatusLabel: String? = nil

    public private(set) var lastScene: RenderScene?
    public private(set) var lastCommandPaletteRectPt: CGRect = .zero
    public private(set) var lastSettingsSheetRectPt: CGRect = .zero
    /// Most recent GPU execution duration (milliseconds) measured in `encodeOffscreen`.
    public private(set) var lastOffscreenGpuMs: Double = 0
    /// Most recent CPU encode duration (milliseconds) measured in `encode`.
    public private(set) var lastCpuEncodeMs: Double = 0
    /// Most recent GPU execution duration (milliseconds) measured in `encode` (valid when `lastGpuTimingValid == true`).
    private var _lastGpuExecMs: Double = 0
    private var _lastGpuTimingValid: Bool = false
    public var lastGpuExecMs: Double {
        gpuMetricsLock.lock()
        defer { gpuMetricsLock.unlock() }
        return _lastGpuExecMs
    }
    public var lastGpuTimingValid: Bool {
        gpuMetricsLock.lock()
        defer { gpuMetricsLock.unlock() }
        return _lastGpuTimingValid
    }
    public func latestGpuTimingSnapshot() -> (gpuMs: Double, valid: Bool) {
        gpuMetricsLock.lock()
        defer { gpuMetricsLock.unlock() }
        return (_lastGpuExecMs, _lastGpuTimingValid)
    }
    /// Count of idle memory reclamation passes (`enterIdleMemoryReclaim`) executed.
    public private(set) var idlePurgeCount: Int = 0
    private var offscreenTargetsVolatile: Bool = false
    public var areOffscreenTargetsVolatile: Bool { offscreenTargetsVolatile }
    private let gpuMetricsLock = NSLock()
    private var inflightGPUFrames: Int = 0
    private var pendingVolatileReclaim: Bool = false
    private var reclaimGeneration: UInt64 = 0

    public let pipelines: MetalPipelineLibrary
    public let timingRing = FrameTimingRing(capacity: 128)
    /// Routes contiguous Mode 0 solid/border UI batches through the lean zero-texture `uiSolidPipeline` PSO (ZeroKit v0.4.0).
    public var allowFastSolidUIPath: Bool = true
    /// Enables Backdrop-style rendering through `ZeroKitCore.Compositor` + `SuperspaceCompositorExtension`
    /// (`hooks.background`, `hooks.preGlass`, `hooks.postGlass`) + `ZeroKitUI` controls.
    /// Opt-in via property, `SUPERSPACE_ZEROKIT_COMPOSITOR=1`, or `--agent-inspect --zerokit-compositor`.
    /// Routes frame encoding through `ZeroKitCore.Compositor` + `SuperspaceCompositorExtension` by default.
    /// Opt-out escape hatches during soak: `SUPERSPACE_LEGACY_COMPOSITOR=1`, `SUPERSPACE_ZEROKIT_COMPOSITOR=0`,
    /// or `--legacy-compositor` in CLI inspection.
    public var useZeroKitCompositor: Bool = {
        let env = ProcessInfo.processInfo.environment
        if env["SUPERSPACE_LEGACY_COMPOSITOR"] == "1" { return false }
        if env["SUPERSPACE_ZEROKIT_COMPOSITOR"] == "0" { return false }
        return true
    }()
    /// Number of Mode 0 fast-path solid draw calls encoded in the most recent frame (diagnostic/test telemetry).
    public private(set) var lastSolidFastPathDrawCount: Int = 0
    /// Exposed for convergence verification & diagnostics when `useZeroKitCompositor` is active.
    public private(set) var zeroKitCompositor: ZeroKitCore.Compositor? = nil
    public private(set) var zeroKitExtension: SuperspaceCompositorExtension? = nil
    /// Deadlock-free completion slot stored in `pendingZeroKitCompletionSlots`.
    /// Has NO `deinit` side effects, so releasing or pruning slots while holding `zeroKitTimingLock`
    /// can NEVER re-enter `zeroKitTimingLock`.
    internal final class ZeroKitCompletionSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var armed: Bool = false
        private var completed: Bool = false
        private var timingToken: FrameTimingSlotToken? = nil
        private weak var owner: MetalRenderer? = nil

        func arm(owner: MetalRenderer, timingToken: FrameTimingSlotToken) {
            lock.lock()
            self.owner = owner
            self.timingToken = timingToken
            self.armed = true
            self.completed = false
            lock.unlock()
        }

        func complete(gpuMs: Double, valid: Bool, recordGpuMetric: Bool = true) {
            lock.lock()
            guard armed && !completed else {
                lock.unlock()
                return
            }
            completed = true
            let ownerRef = owner
            let token = timingToken
            owner = nil
            timingToken = nil
            lock.unlock()
            ownerRef?.finishZeroKitSubmission(slot: self, token: token, gpuMs: gpuMs, valid: valid, recordGpuMetric: recordGpuMetric)
        }

        func cancelBeforeSubmission() {
            complete(gpuMs: 0, valid: false, recordGpuMetric: false)
        }
    }

    /// Separate lifetime lease attached strictly to `ZeroKitCore.RenderContext.retainedFrameRefs`
    /// (and `pendingZeroKitLease` prior to encode). NEVER stored in `pendingZeroKitCompletionSlots`,
    /// guaranteeing `deinit` can only fire outside `zeroKitTimingLock` (when Metal finishes
    /// `cmdBuf.addCompletedHandler` without calling `onGpuCompleted`, or on abort).
    internal final class ZeroKitCompletionLease: @unchecked Sendable {
        let slot: ZeroKitCompletionSlot
        private let lock = NSLock()
        private var retainedCompositor: ZeroKitCore.Compositor? = nil

        init(slot: ZeroKitCompletionSlot) {
            self.slot = slot
        }

        /// Retains `compositor` until the in-flight GPU command buffer completes so renderer teardown
        /// cannot deinitialize the last compositor and mark ZeroKit's shared atlas `.volatile` mid-frame.
        func retainCompositor(_ compositor: ZeroKitCore.Compositor) {
            lock.lock()
            retainedCompositor = compositor
            lock.unlock()
        }

        func releaseRetainedCompositor() {
            lock.lock()
            let comp = retainedCompositor
            retainedCompositor = nil
            lock.unlock()
            _ = comp
        }

        deinit {
            slot.complete(gpuMs: 0, valid: false, recordGpuMetric: true)
            releaseRetainedCompositor()
        }
    }

    private var zeroKitContext: ZeroKitCore.RenderContext? = nil
    private var lastZeroKitScene: ZeroKitCore.RenderScene? = nil
    private var pendingZeroKitLease: ZeroKitCompletionLease? = nil
    private var didUseZeroKitOffscreenCapture: Bool = false
    private let zeroKitTimingLock = NSLock()
    private var pendingZeroKitCompletionSlots: [ZeroKitCompletionSlot] = []
    /// Diagnostic count of armed in-flight ZeroKit GPU completion slots (for deterministic unit tests).
    internal var pendingZeroKitCompletionBoxCount: Int {
        zeroKitTimingLock.lock()
        let count = pendingZeroKitCompletionSlots.count
        zeroKitTimingLock.unlock()
        return count
    }
    /// Diagnostic count of active in-flight GPU frames across legacy & ZeroKit submissions.
    internal var currentInflightGPUFrames: Int {
        gpuMetricsLock.lock()
        let count = inflightGPUFrames
        gpuMetricsLock.unlock()
        return count
    }
    /// Number of `ZeroKitCore.Compositor` frames encoded (diagnostic/test telemetry).
    public private(set) var zeroKitEncodedFrameCount: Int = 0
    private var lastEncodeUsedZeroKit: Bool = false
    /// True strictly when `useZeroKitCompositor` is enabled AND `ZeroKitCore.Compositor` initialized cleanly.
    public var isZeroKitCompositorActive: Bool {
        useZeroKitCompositor && zeroKitCompositor != nil
    }
    /// Active glyph atlas reset count for the most recently executed compositor engine.
    public var activeAtlasResetCount: Int {
        if isZeroKitCompositorActive && lastEncodeUsedZeroKit, let zkAtlas = zeroKitCompositor?.atlas {
            return zkAtlas.resetCount
        }
        return Int(atlas.resetCount)
    }
    /// Active cached glyph count for the most recently executed compositor engine.
    public var activeCachedGlyphCount: Int {
        if isZeroKitCompositorActive && lastEncodeUsedZeroKit, let zkAtlas = zeroKitCompositor?.atlas {
            return zkAtlas.cachedGlyphCount
        }
        return atlas.cachedGlyphCount
    }
    /// Active GPU staging ring buffer byte footprint for the most recently executed compositor engine.
    public var activeRingBufferBytes: Int {
        if isZeroKitCompositorActive && lastEncodeUsedZeroKit, let zkComp = zeroKitCompositor {
            return zkComp.lastMetrics.ringBufferBytes
        }
        return totalRingBufferBytes
    }
    /// Active offscreen target allocation count for the currently executing compositor engine.
    public var activeTargetAllocationCount: Int {
        if isZeroKitCompositorActive && lastEncodeUsedZeroKit, let zkComp = zeroKitCompositor {
            return zkComp.targetAllocationCount
        }
        return targetAllocationCount
    }
    public private(set) var targetAllocationCount: Int = 0
    public var precompiledMetallibLoaded: Bool { pipelines.precompiledMetallibLoaded }
    public var psoArchiveLoadedFromDisk: Bool { pipelines.psoArchiveLoadedFromDisk }

    // Triple buffering semaphore + dynamically growable/shrinkable GPU ring buffers (multiple-of-6 text cap so quads never truncate!)
    private let inflightSemaphore = DispatchSemaphore(value: 3)
    private var ringSlot: Int = 0
    private var uiBuffers: [MTLBuffer] = []
    private var textBuffers: [MTLBuffer] = []
    private var uiBufferCapacities: [Int] = []
    private var textBufferCapacities: [Int] = []
    private var uiLowUsageStreak: [Int] = [0, 0, 0]
    private var textLowUsageStreak: [Int] = [0, 0, 0]
    private let initialMaxUIInstances = 512
    private let hardMaxUIInstances = 16384
    private let initialMaxTextVertices = 24576 // 4096 * 6 (exact multiple of 6; grows on burst & shrinks when calm)
    private let hardMaxTextVertices = 524280   // 87380 * 6 (exact multiple of 6 for per-glyph quads)
    private let ringShrinkHysteresisSlots = 16

    /// Total GPU ring buffer bytes currently allocated across all triple-buffered UI & text slots.
    public var totalRingBufferBytes: Int {
        uiBuffers.reduce(0) { $0 + $1.length } + textBuffers.reduce(0) { $0 + $1.length }
    }

    // Offscreen render targets (256px-bucketed `.private` targets for zero intra-bucket live-resize reallocs)
    private let fallbackGlassTex: MTLTexture
    private var sceneTex: MTLTexture?
    private var contoursHalfTex: MTLTexture?
    private var contoursSharpTex: MTLTexture?
    private var contoursBlurTex: MTLTexture?
    private var glassMipTex: MTLTexture?
    private var glassMipViews: [MTLTexture] = []
    private var blurEighth: MTLTexture?
    private var blurSixteenth: MTLTexture?
    private var blur32nd: MTLTexture?
    private var contentCloudMaskA: MTLTexture?
    private var contentCloudMaskB: MTLTexture?
    private var captureTex: MTLTexture?
    private var cachedTexSize: (Int, Int) = (0, 0)
    private var bucketSizePx: (Int, Int) = (0, 0)
    /// Records whether the most recent frame's 6-mip `.rgba16Float` blur pyramid completed cleanly
    /// (`false` if skipped or if any encoder creation failed and fell back to `fallbackGlassTex`).
    public private(set) var lastGlassPyramidValid: Bool = false
    /// Records whether the most recent frame fell back to `fallbackGlassTex` due to a blur encoder failure.
    public private(set) var lastGlassPyramidUsedFallback: Bool = false
    /// Deterministic count of 6-mip blur pyramid passes encoded in the most recent frame (`0` when skipped, `1` when active).
    public private(set) var lastBlurPyramidPassCount: Int = 0
    /// Internal test hook to deterministically simulate a failed `makeRenderCommandEncoder` at a specific mip level
    /// (`-1` = Pass 1 `sceneTex`, `0..5` = `glassMipTex` mip level) or allocation failure (`-2` = `glassMipTex` alloc)
    /// and verify the ZeroKit `417ce8e` fallback invariant.
    internal var debugFailGlassEncoderAtStage: Int? = nil

    /// Current active viewport pixel dimensions (`(0, 0)` before first frame).
    public var currentTargetSizePx: (width: Int, height: Int) {
        (cachedTexSize.0, cachedTexSize.1)
    }

    /// Current 256px-bucketed backing texture dimensions (`(0, 0)` before first frame).
    public var currentBucketSizePx: (width: Int, height: Int) {
        if isZeroKitCompositorActive && lastEncodeUsedZeroKit, let zkComp = zeroKitCompositor {
            return zkComp.offscreenTargetCapacityPx
        }
        return (bucketSizePx.0, bucketSizePx.1)
    }

    /// Backing pixel dimensions of the current 256px-bucketed Liquid Glass `sceneTex`, if allocated.
    public var sceneTextureSizePx: (width: Int, height: Int)? {
        if isZeroKitCompositorActive && lastEncodeUsedZeroKit, let zkComp = zeroKitCompositor {
            let cap = zkComp.offscreenTargetCapacityPx
            return (cap.width > 0 && cap.height > 0) ? cap : nil
        }
        return sceneTex.map { ($0.width, $0.height) }
    }

    /// Backing pixel dimensions of the current 0.25x 6-mip `.rgba16Float` Liquid Glass pyramid base (`glassMipTex`), if allocated.
    public var blurQuarterTextureSizePx: (width: Int, height: Int)? {
        if isZeroKitCompositorActive && lastEncodeUsedZeroKit, let zkComp = zeroKitCompositor {
            let cap = zkComp.offscreenTargetCapacityPx
            guard cap.width > 0 && cap.height > 0 else { return nil }
            return (max(2, cap.width / 4), max(2, cap.height / 4))
        }
        return glassMipTex.map { ($0.width, $0.height) }
    }

    /// Detailed metadata for the 6-mip `.rgba16Float` Liquid Glass blur pyramid (`glassMipTex`), if allocated.
    public var glassMipTextureInfo: (width: Int, height: Int, mipCount: Int, pixelFormat: MTLPixelFormat)? {
        glassMipTex.map { ($0.width, $0.height, $0.mipmapLevelCount, $0.pixelFormat) }
    }

    /// Exact pixel dimensions of the lazily allocated 1/8-res `R8Unorm` content cloud mask, if allocated.
    public var contentCloudMaskSizePx: (width: Int, height: Int)? {
        contentCloudMaskA.map { ($0.width, $0.height) }
    }

    private struct BlurUniformsGPU {
        var texelSize: SIMD2<Float>
        var offset: Float
        var pad: Float = 0
        var maxUV: SIMD2<Float> = SIMD2<Float>(1.0, 1.0)
    }

    private struct CloudMaskRegionUniformsGPU {
        var resolution: SIMD2<Float>
        var pad: SIMD2<Float> = .zero
    }

    // Cached Contours state (GPU-private, never mutates WorkspaceState)
    private var lastContoursRenderTime: Double = -10.0
    private var lastContoursLightMode: Float = -1.0
    private var lastContoursSize: (Int, Int) = (0, 0)
    private var lastContoursDrawableSize: (Int, Int) = (0, 0)
    private var lastContoursBackdropConfig: BackdropConfig? = nil
    private var lastContoursIsWorking: Bool = false
    private var contoursTargetGeneration: UInt64 = 1
    private var lastContoursTargetGeneration: UInt64 = 0
    private let contoursErrorLock = NSLock()
    private var contoursInvalidatedByGPUError: Bool = false
    /// Count of Pass 0A backdrop render passes actually executed (for telemetry & caching tests).
    public private(set) var contoursPassRenderCount: UInt64 = 0

    private func markContoursGPUError() {
        contoursErrorLock.lock()
        contoursInvalidatedByGPUError = true
        contoursErrorLock.unlock()
    }

    private func consumeContoursGPUError() -> Bool {
        contoursErrorLock.lock()
        let wasInvalid = contoursInvalidatedByGPUError
        contoursInvalidatedByGPUError = false
        contoursErrorLock.unlock()
        return wasInvalid
    }

    /// Releases the shared CPU-readable `captureTex` when no longer needed for PNG readback.
    public func releaseTransientCaptureTexture() {
        captureTex = nil
    }

    private func invalidateAllOffscreenTargets() {
        sceneTex = nil
        contoursHalfTex = nil
        contoursSharpTex = nil
        contoursBlurTex = nil
        glassMipTex = nil
        glassMipViews.removeAll(keepingCapacity: false)
        blurEighth = nil
        blurSixteenth = nil
        blur32nd = nil
        contentCloudMaskA = nil
        contentCloudMaskB = nil
        captureTex = nil
        cachedTexSize = (0, 0)
        bucketSizePx = (0, 0)
        offscreenTargetsVolatile = false
        contoursTargetGeneration &+= 1
        lastContoursTargetGeneration = 0
        lastContoursSize = (0, 0)
        lastContoursDrawableSize = (0, 0)
    }

    private func bucketDimension(_ px: Int) -> Int {
        max(256, ((max(4, px) + 255) / 256) * 256)
    }

    /// Call once per frame on macOS & iOS before building geometry so both the legacy `CoreTextAtlas`
    /// and `ZeroKitCore.Compositor.atlas` wake cleanly from idle `.volatile` state and retire stale pages.
    public func beginFrame() {
        atlas.beginFrame()
        zeroKitCompositor?.atlas.beginFrame()
    }

    /// Releases oversized 256px-bucketed offscreen targets after a window shrinks significantly (>512px)
    /// once live resizing settles, reclaiming unneeded VRAM without thrashing mid-drag.
    public func trimOversizedTargets(currentPxW: Int, currentPxH: Int) {
        let bW = bucketDimension(currentPxW)
        let bH = bucketDimension(currentPxH)
        if bucketSizePx.0 - bW > 512 || bucketSizePx.1 - bH > 512 {
            invalidateAllOffscreenTargets()
        }
        zeroKitExtension?.trimOversizedTargets(currentPxW: currentPxW, currentPxH: currentPxH)
        zeroKitCompositor?.trimOversizedTargets(currentPxW: currentPxW, currentPxH: currentPxH)
    }

    /// Reclaims idle GPU VRAM & allocator heap (~1.5s after 0 Hz display-link suspension, or on
    /// window hide / occlusion / miniaturize / iOS background): marks transient offscreen targets
    /// and the glyph atlas `.volatile` strictly AFTER all in-flight GPU command buffers complete
    /// (preventing Metal validation/corruption hazards), and nudges `malloc_zone_pressure_relief`.
    public func enterIdleMemoryReclaim() {
        gpuMetricsLock.lock()
        let busy = (inflightGPUFrames > 0)
        if busy {
            pendingVolatileReclaim = true
            gpuMetricsLock.unlock()
            return
        }
        pendingVolatileReclaim = false
        gpuMetricsLock.unlock()
        applyVolatileReclaimNow()
    }

    private func completeDeferredIdleReclaimIfCurrent(generation: UInt64) {
        gpuMetricsLock.lock()
        let shouldApply = (reclaimGeneration == generation && inflightGPUFrames == 0)
        gpuMetricsLock.unlock()
        guard shouldApply else { return }
        applyVolatileReclaimNow()
    }

    private func releasePendingZeroKitScene() {
        pendingZeroKitLease = nil
        zeroKitContext?.releaseFrameResources()
        lastZeroKitScene = nil
        ctx.zeroKitBaseOrbJobs.removeAll(keepingCapacity: false)
        ctx.zeroKitOverlayOrbJobs.removeAll(keepingCapacity: false)
    }

    private func finishZeroKitSubmission(
        slot: ZeroKitCompletionSlot,
        token: FrameTimingSlotToken?,
        gpuMs: Double,
        valid: Bool,
        recordGpuMetric: Bool
    ) {
        zeroKitTimingLock.lock()
        pendingZeroKitCompletionSlots.removeAll { $0 === slot }
        zeroKitTimingLock.unlock()

        if valid, let token, gpuMs > 0 && gpuMs.isFinite {
            timingRing.recordCompletedGpu(token: token, gpuMs: gpuMs)
        }

        var deferredGen: UInt64? = nil
        gpuMetricsLock.lock()
        if recordGpuMetric {
            _lastGpuExecMs = valid ? gpuMs : 0
            _lastGpuTimingValid = valid
        }
        inflightGPUFrames = max(0, inflightGPUFrames - 1)
        if inflightGPUFrames == 0 && pendingVolatileReclaim {
            pendingVolatileReclaim = false
            deferredGen = reclaimGeneration
        }
        gpuMetricsLock.unlock()

        if let gen = deferredGen {
            DispatchQueue.main.async { [weak self] in
                self?.completeDeferredIdleReclaimIfCurrent(generation: gen)
            }
        }
        if valid, let gpuCb = self.onGpuCompleted {
            DispatchQueue.main.async {
                gpuCb(gpuMs)
            }
        }
    }

    /// Internal helper used by deterministic tests to register an armed completion lease matching `encode(...)`.
    internal func debugArmZeroKitCompletionBoxForTest() -> ZeroKitCompletionLease {
        let slot = ZeroKitCompletionSlot()
        let lease = ZeroKitCompletionLease(slot: slot)
        let token = timingRing.beginFrameSlot(cpuMs: 0, drawableWaitMs: 0)
        slot.arm(owner: self, timingToken: token)
        zeroKitTimingLock.lock()
        pendingZeroKitCompletionSlots.append(slot)
        zeroKitTimingLock.unlock()
        gpuMetricsLock.lock()
        inflightGPUFrames += 1
        pendingVolatileReclaim = false
        reclaimGeneration &+= 1
        gpuMetricsLock.unlock()
        return lease
    }

    private func applyVolatileReclaimNow() {
        captureTex = nil
        releasePendingZeroKitScene()
        if !offscreenTargetsVolatile {
            _ = sceneTex?.setPurgeableState(.volatile)
            _ = contoursHalfTex?.setPurgeableState(.volatile)
            _ = contoursSharpTex?.setPurgeableState(.volatile)
            _ = contoursBlurTex?.setPurgeableState(.volatile)
            _ = glassMipTex?.setPurgeableState(.volatile)
            _ = blurEighth?.setPurgeableState(.volatile)
            _ = blurSixteenth?.setPurgeableState(.volatile)
            _ = blur32nd?.setPurgeableState(.volatile)
            _ = contentCloudMaskA?.setPurgeableState(.volatile)
            _ = contentCloudMaskB?.setPurgeableState(.volatile)
            offscreenTargetsVolatile = true
        }
        atlas.setIdlePurgeable(true)
        zeroKitExtension?.enterIdleMemoryReclaim()
        if didUseZeroKitOffscreenCapture {
            // ZeroKit's `enterIdleMemoryReclaim` leaves `cachedOffscreenDstTex` allocated; explicitly release
            // offscreen capture targets when idle after any offscreen capture so ~32 MiB isn't pinned.
            zeroKitCompositor?.releaseOffscreenTargets()
            didUseZeroKitOffscreenCapture = false
        }
        zeroKitCompositor?.enterIdleMemoryReclaim()
        idlePurgeCount += 1
        DispatchQueue.global(qos: .utility).async {
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    /// Restores offscreen targets & glyph atlas to `.nonVolatile` before encoding; automatically
    /// reallocates / recovers with zero corruption if the OS reclaimed any `.volatile` resource.
    @discardableResult
    public func wakeFromIdleMemoryReclaim() -> Bool {
        gpuMetricsLock.lock()
        pendingVolatileReclaim = false
        reclaimGeneration &+= 1
        gpuMetricsLock.unlock()
        var anyPurged = false
        if offscreenTargetsVolatile {
            offscreenTargetsVolatile = false
            let targets: [MTLTexture?] = [
                sceneTex, contoursHalfTex, contoursSharpTex, contoursBlurTex,
                glassMipTex, blurEighth, blurSixteenth, blur32nd,
                contentCloudMaskA, contentCloudMaskB
            ]
            for tex in targets {
                if let tex, tex.setPurgeableState(.nonVolatile) == .empty {
                    anyPurged = true
                }
            }
            if anyPurged {
                invalidateAllOffscreenTargets()
            }
        }
        let atlasPurged = atlas.setIdlePurgeable(false)
        let zkPurged = zeroKitCompositor?.wakeFromIdleMemoryReclaim() ?? false
        return anyPurged || atlasPurged || zkPurged
    }

    /// Returns ZeroKit's shared FIFO `MTLCommandQueue` for `device` (falling back to `device.makeCommandQueue()`),
    /// ensuring Chromium OSR blits, SwiftUI preview blits, legacy `MetalRenderer`, and `ZeroKitCore.Compositor`
    /// all serialize cleanly on ONE command queue with zero cross-queue texture overwrite hazards.
    public static func preferredCommandQueue(for device: MTLDevice) -> MTLCommandQueue? {
        if let shared = try? CompositorSharedResources.shared(for: device) {
            return shared.commandQueue
        }
        return device.makeCommandQueue()
    }

    private static func adaptSymbolRasterizer(
        _ rasterizer: SuperspaceCore.SymbolRasterizer?
    ) -> ZeroKitCore.SymbolRasterizer? {
        guard let rasterizer else { return nil }
        return { name, pointSize, zkRole, scale in
            let ssRole: SuperspaceCore.FontRole = {
                switch zkRole {
                case .regular, .serifRegular: return .regular
                case .medium, .serifMedium: return .medium
                case .semibold, .serifSemibold: return .semibold
                case .bold, .heavy, .serifBold: return .bold
                case .italic: return .italic
                case .mono: return .mono
                case .monoMedium: return .monoMedium
                }
            }()
            return rasterizer(name, pointSize, ssRole, scale)
        }
    }

    private func syncZeroKitSymbolRasterizer(_ rasterizer: SuperspaceCore.SymbolRasterizer?) {
        zeroKitCompositor?.atlas.symbolRasterizer = Self.adaptSymbolRasterizer(rasterizer)
    }

    private func ensureZeroKitEngine() -> (compositor: ZeroKitCore.Compositor, ctx: ZeroKitCore.RenderContext, ext: SuperspaceCompositorExtension)? {
        if let comp = zeroKitCompositor, let zkCtx = zeroKitContext, let ext = zeroKitExtension {
            return (comp, zkCtx, ext)
        }
        let adaptedRasterizer = Self.adaptSymbolRasterizer(atlas.symbolRasterizer)
        guard let comp = try? ZeroKitCore.Compositor(device: device, symbolRasterizer: adaptedRasterizer),
              let ext = try? SuperspaceCompositorExtension(pipelines: pipelines) else {
            return nil
        }
        if let adaptedRasterizer {
            comp.atlas.symbolRasterizer = adaptedRasterizer
        }
        ext.attach(to: comp)
        comp.onGpuCompleted = { [weak self] gpuMs in
            guard let self else { return }
            self.zeroKitTimingLock.lock()
            let slot = self.pendingZeroKitCompletionSlots.first
            self.zeroKitTimingLock.unlock()
            let valid = (gpuMs > 0 && gpuMs.isFinite)
            if let slot {
                slot.complete(gpuMs: gpuMs, valid: valid, recordGpuMetric: true)
            }
        }
        let zkCtx = ZeroKitCore.RenderContext(atlas: comp.atlas)
        zkCtx.theme = SuperspaceZeroKitTheme.obsidianOpal
        self.zeroKitCompositor = comp
        self.zeroKitContext = zkCtx
        self.zeroKitExtension = ext
        return (comp, zkCtx, ext)
    }

    private let displayP3ColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    // Real compositor presentation timestamp tracking
    private var lastPresentedHostTime: CFTimeInterval = 0

    public init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue? = nil,
        webProvider: WebTextureProvider,
        terminalProvider: TerminalSurfaceProvider,
        appWindowProvider: AppWindowTextureProvider? = nil,
        swiftuiProvider: SwiftUIPreviewTextureProvider? = nil
    ) throws {
        self.device = device
        guard let queue = commandQueue ?? Self.preferredCommandQueue(for: device) else {
            throw NSError(domain: "MetalRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create MTLCommandQueue"])
        }
        self.commandQueue = queue
        self.atlas = CoreTextAtlas(device: device)
        self.webProvider = webProvider
        self.terminalProvider = terminalProvider
        self.appWindowProvider = appWindowProvider
        self.swiftuiProvider = swiftuiProvider
        self.imageCache = ChatImageTextureCache(device: device)
        self.selection.chatVirtualizer = self.chatVirtualizer
        self.ctx = RenderContext(atlas: self.atlas, selection: self.selection)

        self.pipelines = try MetalPipelineLibrary.shared(for: device)

        // Tiny 2x2 zeroed fallback texture so Pass 1 NEVER binds `blurQuarter` as a fragment input while rendering to it.
        let dummyDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: 2,
            height: 2,
            mipmapped: false
        )
        dummyDesc.usage = [.shaderRead]
        dummyDesc.storageMode = .shared
        guard let dummyTex = device.makeTexture(descriptor: dummyDesc) else {
            throw NSError(domain: "MetalRenderer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate fallback glass texture"])
        }
        let dummyZeros = [UInt8](repeating: 0, count: 2 * 2 * 4)
        dummyTex.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0, withBytes: dummyZeros, bytesPerRow: 2 * 4)
        self.fallbackGlassTex = dummyTex

        for _ in 0..<3 {
            guard let ub = device.makeBuffer(length: initialMaxUIInstances * MemoryLayout<UIInstanceGPU>.stride, options: .storageModeShared),
                  let tb = device.makeBuffer(length: initialMaxTextVertices * MemoryLayout<TextVertexGPU>.stride, options: .storageModeShared) else {
                throw NSError(domain: "MetalRenderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate Metal GPU ring buffers"])
            }
            uiBuffers.append(ub)
            textBuffers.append(tb)
            uiBufferCapacities.append(initialMaxUIInstances)
            textBufferCapacities.append(initialMaxTextVertices)
        }
        self.atlas.onSymbolRasterizerChanged = { [weak self] rasterizer in
            self?.syncZeroKitSymbolRasterizer(rasterizer)
        }
    }

    @discardableResult
    private func ensureTargets(width: Int, height: Int, needCapture: Bool) -> Bool {
        _ = wakeFromIdleMemoryReclaim()
        let w = max(width, 4)
        let h = max(height, 4)
        let bW = bucketDimension(w)
        let bH = bucketDimension(h)
        let hasCoreTargets = sceneTex != nil &&
            contoursHalfTex != nil &&
            contoursBlurTex != nil &&
            blurEighth != nil &&
            blurSixteenth != nil &&
            blur32nd != nil

        func makeTex(_ tw: Int, _ th: Int, shared: Bool = false) -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: max(tw, 2),
                height: max(th, 2),
                mipmapped: false
            )
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = shared ? .shared : .private
            return device.makeTexture(descriptor: d)
        }

        func makeGlassMipPyramid(_ tw: Int, _ th: Int) -> (MTLTexture, [MTLTexture])? {
            if debugFailGlassEncoderAtStage == -2 { return nil }
            let mip0W = max(tw, 2)
            let mip0H = max(th, 2)
            let maxDim = max(mip0W, mip0H)
            let mipCount = min(6, max(1, Int(floor(log2(Double(maxDim)))) + 1))
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: mip0W,
                height: mip0H,
                mipmapped: mipCount > 1
            )
            d.mipmapLevelCount = mipCount
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let tex = device.makeTexture(descriptor: d) else { return nil }
            var views: [MTLTexture] = []
            views.reserveCapacity(mipCount)
            for lvl in 0..<mipCount {
                guard let view = tex.makeTextureView(
                    pixelFormat: .rgba16Float,
                    textureType: .type2D,
                    levels: lvl..<(lvl + 1),
                    slices: 0..<1
                ) else { return nil }
                views.append(view)
            }
            return (tex, views)
        }

        // Reuse 256px-bucketed `.private` offscreen targets with ZERO VRAM allocations across intra-bucket
        // live-resize drags (hysteresis of 512px before shrinking avoids thrashing around bucket boundaries).
        if hasCoreTargets &&
            bucketSizePx.0 >= w && bucketSizePx.1 >= h &&
            bucketSizePx.0 - bW <= 512 && bucketSizePx.1 - bH <= 512 {
            cachedTexSize = (w, h)
            if glassMipTex == nil {
                let desiredMipW = max(bucketSizePx.0 / 4, 2)
                let desiredMipH = max(bucketSizePx.1 / 4, 2)
                if let created = makeGlassMipPyramid(desiredMipW, desiredMipH) {
                    glassMipTex = created.0
                    glassMipViews = created.1
                }
            } else if debugFailGlassEncoderAtStage == -2 {
                glassMipTex = nil
                glassMipViews.removeAll(keepingCapacity: false)
            }
            if let maskA = contentCloudMaskA,
               (maskA.width != max(1, w / 8) || maskA.height != max(1, h / 8)) {
                contentCloudMaskA = nil
                contentCloudMaskB = nil
            }
            if needCapture && (captureTex == nil || captureTex!.width != w || captureTex!.height != h) {
                guard let nextCap = makeTex(w, h, shared: true) else { return false }
                captureTex = nextCap
            } else if !needCapture {
                captureTex = nil
            }
            return true
        }

        func reuseOrMakeTex(_ existing: MTLTexture?, _ tw: Int, _ th: Int, shared: Bool = false) -> MTLTexture? {
            let ew = max(tw, 2)
            let eh = max(th, 2)
            if let existing, existing.width == ew, existing.height == eh {
                return existing
            }
            return makeTex(ew, eh, shared: shared)
        }

        let desiredMipW = max(bW / 4, 2)
        let desiredMipH = max(bH / 4, 2)
        // Glass pyramid allocation is intentionally optional: if VRAM pressure prevents allocating `.rgba16Float`
        // or its mip views, Pass 1/2 cleanly falls back to `fallbackGlassTex` instead of dropping the whole frame.
        let nextGlassMipPair: (MTLTexture, [MTLTexture])?
        if debugFailGlassEncoderAtStage == -2 {
            nextGlassMipPair = nil
        } else if let existing = glassMipTex,
                  existing.width == desiredMipW,
                  existing.height == desiredMipH,
                  glassMipViews.count == existing.mipmapLevelCount {
            nextGlassMipPair = (existing, glassMipViews)
        } else {
            nextGlassMipPair = makeGlassMipPyramid(desiredMipW, desiredMipH)
        }

        guard let nextScene = reuseOrMakeTex(sceneTex, bW, bH),
              let nextContoursHalf = reuseOrMakeTex(contoursHalfTex, bW / 4, bH / 4),
              let nextContoursBlur = reuseOrMakeTex(contoursBlurTex, bW / 4, bH / 4),
              let nextBlurEighth = reuseOrMakeTex(blurEighth, bW / 8, bH / 8),
              let nextBlurSixteenth = reuseOrMakeTex(blurSixteenth, bW / 16, bH / 16),
              let nextBlur32nd = reuseOrMakeTex(blur32nd, max(2, bW / 32), max(2, bH / 32)) else {
            return false
        }
        let nextCapture: MTLTexture?
        if needCapture {
            guard let cap = reuseOrMakeTex(captureTex, w, h, shared: true) else { return false }
            nextCapture = cap
        } else {
            nextCapture = nil
        }

        var contoursTargetChanged = (contoursHalfTex !== nextContoursHalf)
            || (contoursBlurTex !== nextContoursBlur)
            || (blurEighth !== nextBlurEighth)
            || (blurSixteenth !== nextBlurSixteenth)
            || (blur32nd !== nextBlur32nd)
        let didAllocateCore = (sceneTex !== nextScene) || (glassMipTex !== nextGlassMipPair?.0) || contoursTargetChanged
        cachedTexSize = (w, h)
        bucketSizePx = (bW, bH)
        sceneTex = nextScene
        contoursHalfTex = nextContoursHalf
        if contoursSharpTex != nil, (contoursSharpTex!.width != max(bW / 2, 2) || contoursSharpTex!.height != max(bH / 2, 2)) {
            contoursSharpTex = nil
            contoursTargetChanged = true
        }
        contoursBlurTex = nextContoursBlur
        glassMipTex = nextGlassMipPair?.0
        glassMipViews = nextGlassMipPair?.1 ?? []
        blurEighth = nextBlurEighth
        blurSixteenth = nextBlurSixteenth
        blur32nd = nextBlur32nd
        if let maskA = contentCloudMaskA,
           (maskA.width != max(1, w / 8) || maskA.height != max(1, h / 8)) {
            contentCloudMaskA = nil
            contentCloudMaskB = nil
        }
        captureTex = nextCapture
        if didAllocateCore {
            targetAllocationCount += 1
        }
        if contoursTargetChanged {
            contoursTargetGeneration &+= 1
            lastContoursTargetGeneration = 0
            lastContoursSize = (0, 0)
            lastContoursDrawableSize = (0, 0)
        }
        return true
    }

    private func ensureContentCloudMasks(pxW: Int, pxH: Int) -> (MTLTexture, MTLTexture)? {
        let mw = max(1, pxW / 8)
        let mh = max(1, pxH / 8)
        if let a = contentCloudMaskA, let b = contentCloudMaskB,
           a.width == mw, a.height == mh, b.width == mw, b.height == mh {
            return (a, b)
        }
        func makeMask() -> MTLTexture? {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm,
                width: mw,
                height: mh,
                mipmapped: false
            )
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            return device.makeTexture(descriptor: d)
        }
        guard let nextA = makeMask(), let nextB = makeMask() else { return nil }
        contentCloudMaskA = nextA
        contentCloudMaskB = nextB
        return (nextA, nextB)
    }

    // MARK: - Phase 1: Pure CPU Scene Preparation (`Store -> SceneBuilder -> RenderScene`)

    /// Builds the complete immutable `RenderScene` and populates `ctx` draw lists.
    /// Strictly ZERO mutations to `state`, ZERO OSR/PTY resize side effects.
    @discardableResult
    public func prepareScene(
        state: WorkspaceState,
        windowW: Float,
        windowH: Float,
        scale: Float,
        useNativeOverlayComposer: Bool = false,
        appWindowProvider: AppWindowTextureProvider? = nil,
        selectionDragUpdatePt: CGPoint? = nil,
        publishScene: Bool = true
    ) -> RenderScene {
        // Restore volatile atlas/offscreen resources and cancel any pending deferred reclaim before UVs are emitted.
        _ = wakeFromIdleMemoryReclaim()
        atlas.beginFrame()
        // Proactively reset glyph atlas BEFORE frame geometry if nearly full (>80%)
        atlas.resetIfNearlyFull()

        ctx.clearFrameLists()
        releasePendingZeroKitScene()
        let atlasResetBefore = atlas.resetCount
        let effectiveAppWindowProvider = appWindowProvider ?? self.appWindowProvider

        let activeZK = useZeroKitCompositor ? ensureZeroKitEngine() : nil
        if let (comp, _, _) = activeZK {
            comp.atlas.beginFrame()
        }
        let zkAtlasResetBefore = activeZK?.compositor.atlas.resetCount ?? 0
        func beginZKMirrorFrame() {
            guard let (_, zk, ext) = activeZK else {
                ctx.zeroKitContext = nil
                ctx.zeroKitOrbTextureAllocator = nil
                return
            }
            zk.theme = SuperspaceZeroKitTheme.obsidianOpal
            zk.beginFrame(
                viewportPt: CGSize(width: CGFloat(max(4, windowW)), height: CGFloat(max(4, windowH))),
                scale: max(1.0, scale),
                isLightMode: Float(clamp01(state.themeSpring.position)) > 0.5,
                time: Float(state.elapsedTime)
            )
            zk.skipDefaultBackdrop = true
            ctx.zeroKitContext = zk
            ctx.zeroKitViewportPx = SIMD2<Float>(Float(max(4, windowW)) * max(1.0, scale), Float(max(4, windowH)) * max(1.0, scale))
            ctx.zeroKitOrbTextureAllocator = { [weak ext] slot, wPx, hPx in
                ext?.allocateOrbSpriteTexture(slot: slot, widthPx: wPx, heightPx: hPx)
            }
        }

        beginZKMirrorFrame()
        var scene = SceneBuilder.build(
            ctx: ctx,
            state: state,
            chatVirtualizer: chatVirtualizer,
            commandPalette: commandPalette,
            webProvider: webProvider,
            terminalProvider: terminalProvider,
            imageCache: imageCache,
            isRemoteTerminalConnected: isRemoteTerminalConnected,
            remoteTerminalStatusLabel: remoteTerminalStatusLabel,
            windowW: windowW,
            windowH: windowH,
            scale: scale,
            useNativeOverlayComposer: useNativeOverlayComposer,
            onRequestSessionImage: onRequestSessionImage,
            appWindowProvider: effectiveAppWindowProvider,
            swiftuiProvider: self.swiftuiProvider,
            selectionDragUpdatePt: selectionDragUpdatePt
        )

        // If an emergency mid-frame atlas reset occurred on either atlas, rebuild geometry ONCE on the fresh atlas
        if atlas.resetCount != atlasResetBefore || (activeZK?.compositor.atlas.resetCount ?? 0) != zkAtlasResetBefore {
            ctx.clearFrameLists()
            beginZKMirrorFrame()
            scene = SceneBuilder.build(
                ctx: ctx,
                state: state,
                chatVirtualizer: chatVirtualizer,
                commandPalette: commandPalette,
                webProvider: webProvider,
                terminalProvider: terminalProvider,
                imageCache: imageCache,
                isRemoteTerminalConnected: isRemoteTerminalConnected,
                remoteTerminalStatusLabel: remoteTerminalStatusLabel,
                windowW: windowW,
                windowH: windowH,
                scale: scale,
                useNativeOverlayComposer: useNativeOverlayComposer,
                onRequestSessionImage: onRequestSessionImage,
                appWindowProvider: effectiveAppWindowProvider,
                swiftuiProvider: self.swiftuiProvider,
                selectionDragUpdatePt: selectionDragUpdatePt
            )
        }

        if let (_, zk, ext) = activeZK {
            finalizeZeroKitMirrorScene(
                zk: zk,
                ext: ext,
                scene: scene,
                windowW: windowW
            )
        } else {
            lastZeroKitScene = nil
        }
        ctx.zeroKitContext = nil
        ctx.zeroKitOrbTextureAllocator = nil

        if publishScene {
            commitPresentedScene(scene)
        }
        return scene
    }

    private func finalizeZeroKitMirrorScene(
        zk: ZeroKitCore.RenderContext,
        ext: SuperspaceCompositorExtension,
        scene: RenderScene,
        windowW: Float
    ) {
        let s = max(1.0, scene.scale)

        var insetScrollPocket: SuperspaceCore.ScrollEdgePocketConfig? = nil
        if let pocket = scene.scrollEdgePocket, pocket.intensity > 0.002, scene.backdropAlpha >= 0.005 {
            if pocket.topInsetPt <= 0.5 {
                zk.setScrollEdgePocket(
                    barHeightPt: pocket.barHeightPt,
                    pocketExtentPt: pocket.pocketExtentPt,
                    leadingInsetPt: pocket.leadingInsetPt,
                    trailingInsetPt: pocket.trailingInsetPt,
                    intensity: pocket.intensity,
                    maskSigmaPt: pocket.maskSigmaPt,
                    horizontalFeatherPt: pocket.horizontalFeatherPt,
                    tintColor: pocket.tintColor,
                    isLightModeOverride: scene.lightMode > 0.5
                )
            } else {
                // Preserve exact `[topInsetPt ..< topInsetPt + pocketExtentPt]` scissoring so split chat
                // headers above `topInsetPt` stay razor-crisp; register the exact band so ZeroKit builds
                // `sceneTexture` and the 6-mip `.rgba16Float` `glassMipTexture` for `hooks.postGlass`.
                let bandW = max(0.0, windowW - pocket.leadingInsetPt - pocket.trailingInsetPt)
                if bandW > 0.5 && pocket.pocketExtentPt > 0.5 {
                    zk.requiresOffscreenSceneTexture = true
                    zk.registerGlassBandPx(SIMD4<Float>(
                        pocket.leadingInsetPt * s,
                        pocket.topInsetPt * s,
                        bandW * s,
                        pocket.pocketExtentPt * s
                    ))
                    insetScrollPocket = pocket
                }
            }
        }

        let shaderRectPx: CGRect? = {
            guard let ss = scene.shaderSlotGeo, ss.opacity > 0.01 else { return nil }
            return CGRect(
                x: CGFloat(ss.rectPx.x),
                y: CGFloat(ss.rectPx.y),
                width: CGFloat(ss.rectPx.z),
                height: CGFloat(ss.rectPx.w)
            )
        }()

        let hasPass0ArtifactSlot: Bool = {
            let hasWeb = (scene.webSlotGeo?.opacity ?? 0) > 0.01
            let hasApp = (scene.appWindowSlotGeo?.opacity ?? 0) > 0.01
            let hasSwiftUI = (scene.swiftuiSlotGeo?.opacity ?? 0) > 0.01 && scene.swiftuiExpectedRunKey != nil
            let hasShader = (shaderRectPx?.width ?? 0) > 1.0 && (shaderRectPx?.height ?? 0) > 1.0
            return hasWeb || hasApp || hasSwiftUI || hasShader
        }()
        let nativeLayerIdx = RenderLayer.nativeArtifact.rawValue
        let hasNativeArtifactDraws = !ctx.layerUI[nativeLayerIdx].isEmpty
            || !ctx.layerText[nativeLayerIdx].isEmpty
            || !ctx.imageQuads[nativeLayerIdx].isEmpty
        var artifactCompositeTex: MTLTexture? = nil
        if hasPass0ArtifactSlot && hasNativeArtifactDraws {
            let pxW = max(2, scene.windowSizePx.width)
            let pxH = max(2, scene.windowSizePx.height)
            if let compTex = ext.allocateArtifactSlotCompositeTexture(widthPx: pxW, heightPx: pxH) {
                artifactCompositeTex = compTex
                // Composite strictly AFTER `.nativeArtifact` (`.baseChrome` prefix) and BEFORE `.base` (`.cards`),
                // preserving exact legacy Pass-0 painter order during fullscreen expansion over sibling slots.
                zk.withOrderedGroup(layer: .baseChrome) {
                    zk.addTexture(
                        compTex,
                        in: CGRect(x: 0, y: 0, width: CGFloat(Float(pxW) / s), height: CGFloat(Float(pxH) / s)),
                        radiusPt: 0,
                        contentMode: .stretch,
                        alphaMode: .premultiplied,
                        nearestSampling: true,
                        opacity: 1.0,
                        layer: .baseChrome
                    )
                }
            }
        } else {
            ext.releaseArtifactSlotCompositeTexture()
        }

        // NOTE: External live texture slots (`webSlotGeo`, `appWindowSlotGeo`, `swiftuiSlotGeo`) and procedural
        // `shaderSlotGeo` are drawn strictly at the tail of `hooks.background` (or into `artifactCompositeTex`
        // composited right after `.nativeArtifact` and before `.base`), with `swiftuiProvider?.acquireFrameForGPU`
        // invoked strictly at encode time (never speculatively here during `prepareScene`).
        ext.frameParams = SuperspaceCompositorFrameParams(
            backdrop: scene.backdropConfig,
            elapsedTime: Float(scene.elapsedTime),
            lightMode: scene.lightMode,
            activePulse: scene.isWorking ? 0.85 : 0.25,
            backdropAlpha: scene.backdropAlpha,
            fullyCoveredByOpaqueSlot: scene.fullyCoveredByOpaqueSlot,
            cloudRegions: scene.cloudRegions,
            webSlotGeo: scene.webSlotGeo,
            appWindowSlotGeo: scene.appWindowSlotGeo,
            swiftuiSlotGeo: scene.swiftuiSlotGeo,
            swiftuiExpectedRunKey: scene.swiftuiExpectedRunKey,
            preGlassShaderRectPx: shaderRectPx,
            preGlassCornerRadiusPx: scene.shaderSlotGeo?.radiusPx ?? 24,
            preGlassSceneIndex: scene.shaderSceneIndex,
            preGlassExpansion: scene.expansion,
            artifactSlotCompositeTexture: artifactCompositeTex,
            preGlassCustomUIInstances: ctx.zeroKitPreGlassCustomUI,
            overlayCustomUIInstances: ctx.zeroKitOverlayCustomUI,
            overlayTopCustomUIInstances: ctx.zeroKitOverlayTopCustomUI,
            baseOrbSpriteJobs: ctx.zeroKitBaseOrbJobs,
            overlayOrbSpriteJobs: ctx.zeroKitOverlayOrbJobs,
            insetScrollEdgePocket: insetScrollPocket
        )

        let slot = ZeroKitCompletionSlot()
        let lease = ZeroKitCompletionLease(slot: slot)
        zk.retainedFrameRefs.append(lease)
        pendingZeroKitLease = lease
        lastZeroKitScene = zk.finishScene()
    }

    private func bindZeroKitEncodeProviders(
        ext: SuperspaceCompositorExtension,
        appWindowProvider: AppWindowTextureProvider?
    ) {
        let activeWeb = self.webProvider
        let activeApp = appWindowProvider ?? self.appWindowProvider
        let activeSwiftUI = self.swiftuiProvider
        ext.webTextureProvider = { activeWeb.latestTexture }
        ext.appWindowTextureProvider = { activeApp?.latestTexture }
        ext.swiftuiFrameAcquirer = { expectedKey in
            activeSwiftUI?.acquireFrameForGPU(expectedRunKey: expectedKey)
        }
    }

    private func clearZeroKitEncodeProviders(ext: SuperspaceCompositorExtension, wasSubmitted: Bool) {
        ext.webTextureProvider = nil
        ext.appWindowTextureProvider = nil
        ext.swiftuiFrameAcquirer = nil
        ext.finishEncodeScopedSwiftUITokens(wasSubmitted: wasSubmitted)
    }

    /// Fail-closed guard: whenever a `.web` Chromium OSR slot is active and the caller explicitly
    /// injected a `MTLCommandQueue` different from ZeroKit's shared queue, fall back to legacy encode
    /// on `self.commandQueue` so Chromium's rotating texture pool stays strictly FIFO-serialized.
    private func hasCrossQueueExternalOSR(scene: RenderScene) -> Bool {
        guard let zkComp = zeroKitCompositor else { return false }
        let hasActiveWebSlot = (scene.webSlotGeo?.opacity ?? 0) > 0.01
        return hasActiveWebSlot && (self.commandQueue !== zkComp.commandQueue)
    }

    /// Publishes `scene` as the active hit-testing snapshot strictly after GPU presentation succeeds.
    public func commitPresentedScene(_ scene: RenderScene) {
        self.lastScene = scene
        self.lastCommandPaletteRectPt = scene.commandPaletteRectPt
        self.lastSettingsSheetRectPt = scene.settingsSheetRectPt
    }

    // MARK: - Phase 2: Strictly Read-Only GPU Command Encoding

    /// Encodes the prepared `RenderScene` into `drawable`.
    /// Strictly read-only: ZERO writes back to `state`, ZERO resize callbacks fired mid-encode.
    /// When `presentsWithTransaction` is `true` (matching `CAMetalLayer.presentsWithTransaction`),
    /// commits and waits until scheduled before calling `drawable.present()` synchronously inside
    /// the active `CATransaction` so WindowServer composites the exact new frame atomically with
    /// the resized window geometry.
    @discardableResult
    public func encode(
        scene: RenderScene,
        state: WorkspaceState,
        drawable: CAMetalDrawable,
        captureToPNGPath: String? = nil,
        appWindowProvider: AppWindowTextureProvider? = nil,
        presentsWithTransaction: Bool = false,
        drawableWaitMs: Double = 0,
        expectedVsyncMs: Double = 8.333,
        isIdleFinalFrame: Bool = false
    ) -> Bool {
        let pxW = max(4, drawable.texture.width)
        let pxH = max(4, drawable.texture.height)
        let wantCapture = captureToPNGPath != nil

        if useZeroKitCompositor,
           !wantCapture,
           !hasCrossQueueExternalOSR(scene: scene),
           let zkComp = zeroKitCompositor,
           let zkExt = zeroKitExtension,
           let zkScene = lastZeroKitScene {
            let timingToken = timingRing.beginFrameSlot(cpuMs: 0, drawableWaitMs: drawableWaitMs)
            if presentsWithTransaction {
                if isIdleFinalFrame {
                    timingRing.resetPresentedBaseline()
                }
            } else {
                #if !targetEnvironment(simulator)
                let ring = self.timingRing
                let presentedCb = self.onFramePresented
                drawable.addPresentedHandler { [weak self] presentedDrawable in
                    let t = presentedDrawable.presentedTime
                    guard t > 0 else { return }
                    ring.recordPresented(
                        token: timingToken,
                        time: t,
                        expectedVsyncMs: expectedVsyncMs,
                        isIdleFinalFrame: isIdleFinalFrame
                    )
                    if let presentedCb {
                        DispatchQueue.main.async {
                            guard let self else { return }
                            let prev = self.lastPresentedHostTime
                            self.lastPresentedHostTime = isIdleFinalFrame ? 0 : t
                            if prev > 0 && t > prev {
                                presentedCb((t - prev) * 1000.0)
                            }
                        }
                    }
                }
                #endif
            }

            let completionLease = pendingZeroKitLease
            let completionSlot = completionLease?.slot
            if let completionLease, let completionSlot {
                completionLease.retainCompositor(zkComp)
                completionSlot.arm(owner: self, timingToken: timingToken)
                zeroKitTimingLock.lock()
                pendingZeroKitCompletionSlots.append(completionSlot)
                zeroKitTimingLock.unlock()
                gpuMetricsLock.lock()
                inflightGPUFrames += 1
                pendingVolatileReclaim = false
                reclaimGeneration &+= 1
                gpuMetricsLock.unlock()
            }

            bindZeroKitEncodeProviders(ext: zkExt, appWindowProvider: appWindowProvider)
            let metrics = zkComp.encode(
                scene: zkScene,
                drawable: drawable,
                presentsWithTransaction: presentsWithTransaction,
                drawableWaitMs: drawableWaitMs,
                expectedVsyncMs: expectedVsyncMs,
                isIdleFinalFrame: isIdleFinalFrame
            )
            clearZeroKitEncodeProviders(ext: zkExt, wasSubmitted: metrics.wasSubmitted)

            if !metrics.wasSubmitted {
                completionSlot?.cancelBeforeSubmission()
                completionLease?.releaseRetainedCompositor()
            }
            releasePendingZeroKitScene()

            if metrics.wasSubmitted {
                #if targetEnvironment(simulator)
                if !presentsWithTransaction {
                    let now = CACurrentMediaTime()
                    timingRing.recordPresented(
                        token: timingToken,
                        time: now,
                        expectedVsyncMs: expectedVsyncMs,
                        isIdleFinalFrame: isIdleFinalFrame
                    )
                    if let presentedCb = self.onFramePresented {
                        let prev = self.lastPresentedHostTime
                        self.lastPresentedHostTime = isIdleFinalFrame ? 0 : now
                        if prev > 0 && now > prev {
                            presentedCb((now - prev) * 1000.0)
                        }
                    }
                }
                #endif
                lastCpuEncodeMs = metrics.cpuEncodeMs
                timingRing.updateSubmissionCpuMs(token: timingToken, cpuMs: metrics.cpuEncodeMs)
                lastBlurPyramidPassCount = metrics.blurPyramidPasses
                lastGlassPyramidValid = metrics.blurPyramidPasses > 0
                lastGlassPyramidUsedFallback = false
                cachedTexSize = (pxW, pxH)
                lastEncodeUsedZeroKit = true
                zeroKitEncodedFrameCount += 1
            }
            return metrics.wasSubmitted
        }

        // Release any pending ZeroKit scene & retained preview leases before falling back to legacy encode (e.g. PNG capture).
        lastEncodeUsedZeroKit = false
        releasePendingZeroKitScene()

        guard inflightSemaphore.wait(timeout: .now() + .milliseconds(16)) == .success else {
            return false
        }

        let encodeStart = CACurrentMediaTime()
        guard ensureTargets(width: pxW, height: pxH, needCapture: wantCapture),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            inflightSemaphore.signal()
            return false
        }

        let targetTex: MTLTexture = (wantCapture ? captureTex : nil) ?? drawable.texture

        let encodeResult = encodeAllPasses(
            cmdBuf: cmdBuf,
            scene: scene,
            pxW: pxW,
            pxH: pxH,
            glassMip: glassMipTex,
            primaryDstTex: targetTex,
            secondaryPresentTex: wantCapture ? drawable.texture : nil,
            forceContoursRefresh: wantCapture,
            appWindowProvider: appWindowProvider ?? self.appWindowProvider
        )
        guard encodeResult.succeeded else {
            inflightSemaphore.signal()
            return false
        }

        // Reserve a generation-tagged ring slot BEFORE committing so both presented & completed handlers
        // always update their exact originating frame slot even with overlapping in-flight command buffers.
        let timingToken = timingRing.beginFrameSlot(cpuMs: 0, drawableWaitMs: drawableWaitMs)

        // Skip attaching `addPresentedHandler` on synchronous live-resize frames so drawables recycle immediately.
        // Record directly into zero-allocation `timingRing` with ZERO per-frame `DispatchQueue.main.async` unless an explicit callback is attached.
        if presentsWithTransaction {
            if isIdleFinalFrame {
                timingRing.resetPresentedBaseline()
            }
        } else {
            let ring = self.timingRing
            let presentedCb = self.onFramePresented
            #if !targetEnvironment(simulator)
            drawable.addPresentedHandler { [weak self] presentedDrawable in
                let t = presentedDrawable.presentedTime
                guard t > 0 else { return }
                ring.recordPresented(
                    token: timingToken,
                    time: t,
                    expectedVsyncMs: expectedVsyncMs,
                    isIdleFinalFrame: isIdleFinalFrame
                )
                if let presentedCb {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        let prev = self.lastPresentedHostTime
                        self.lastPresentedHostTime = isIdleFinalFrame ? 0 : t
                        if prev > 0 && t > prev {
                            presentedCb((t - prev) * 1000.0)
                        }
                    }
                }
            }
            #else
            let now = CACurrentMediaTime()
            ring.recordPresented(
                token: timingToken,
                time: now,
                expectedVsyncMs: expectedVsyncMs,
                isIdleFinalFrame: isIdleFinalFrame
            )
            if let presentedCb {
                let prev = self.lastPresentedHostTime
                self.lastPresentedHostTime = isIdleFinalFrame ? 0 : now
                if prev > 0 && now > prev {
                    presentedCb((now - prev) * 1000.0)
                }
            }
            #endif
        }

        let sem = inflightSemaphore
        let gpuCb = self.onGpuCompleted
        let ring = self.timingRing
        let retainedAtlasPages = atlas.pages
        let didRenderContours = encodeResult.renderedContours
        gpuMetricsLock.lock()
        inflightGPUFrames += 1
        pendingVolatileReclaim = false
        reclaimGeneration &+= 1
        gpuMetricsLock.unlock()
        cmdBuf.addCompletedHandler { [weak self] cb in
            _ = retainedAtlasPages
            if didRenderContours && cb.status == .error {
                self?.markContoursGPUError()
            }
            let validGpu = (cb.status == .completed && cb.gpuEndTime > cb.gpuStartTime)
            let gpuMs = validGpu ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0 : 0.0
            if validGpu {
                ring.recordCompletedGpu(token: timingToken, gpuMs: gpuMs)
            }
            var deferredGen: UInt64? = nil
            if let self {
                self.gpuMetricsLock.lock()
                self._lastGpuExecMs = gpuMs
                self._lastGpuTimingValid = validGpu
                self.inflightGPUFrames = max(0, self.inflightGPUFrames - 1)
                if self.inflightGPUFrames == 0 && self.pendingVolatileReclaim {
                    self.pendingVolatileReclaim = false
                    deferredGen = self.reclaimGeneration
                }
                self.gpuMetricsLock.unlock()
            }
            if let gen = deferredGen {
                DispatchQueue.main.async { [weak self] in
                    self?.completeDeferredIdleReclaimIfCurrent(generation: gen)
                }
            }
            if let gpuCb {
                DispatchQueue.main.async {
                    gpuCb(gpuMs)
                }
            }
            sem.signal()
        }

        if presentsWithTransaction {
            cmdBuf.commit()
            cmdBuf.waitUntilScheduled()
            drawable.present()
        } else {
            cmdBuf.present(drawable)
            cmdBuf.commit()
        }
        let cpuMs = (CACurrentMediaTime() - encodeStart) * 1000.0
        lastCpuEncodeMs = cpuMs
        timingRing.updateSubmissionCpuMs(token: timingToken, cpuMs: cpuMs)

        if let outPath = captureToPNGPath, let cap = captureTex {
            cmdBuf.waitUntilCompleted()
            // Release transient shared capture target immediately after readback attempt so windowed sessions don't pin 20MB+.
            captureTex = nil
            guard cmdBuf.status == .completed else {
                return false
            }
            saveBGRA8TextureToPNG(texture: cap, path: outPath)
        }

        return true
    }

    /// Encodes the prepared `RenderScene` strictly offscreen (for captures, demo recording, or headless tests).
    /// Strictly read-only: ZERO writes back to `state`.
    @discardableResult
    public func encodeOffscreen(
        scene: RenderScene,
        state: WorkspaceState,
        widthPx: Int? = nil,
        heightPx: Int? = nil,
        captureToPNGPath: String? = nil,
        appWindowProvider: AppWindowTextureProvider? = nil,
        forceContoursRefresh: Bool = true
    ) -> MTLTexture? {
        // Never leave a mirrored ZeroKit scene & its preview retainedRefs hanging if legacy offscreen encode runs directly.
        lastEncodeUsedZeroKit = false
        releasePendingZeroKitScene()
        let pxW = max(4, widthPx ?? scene.windowSizePx.width)
        let pxH = max(4, heightPx ?? scene.windowSizePx.height)

        guard inflightSemaphore.wait(timeout: .now() + .milliseconds(32)) == .success else {
            return nil
        }

        guard ensureTargets(width: pxW, height: pxH, needCapture: true),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let dstTex = captureTex else {
            inflightSemaphore.signal()
            return nil
        }

        let encodeResult = encodeAllPasses(
            cmdBuf: cmdBuf,
            scene: scene,
            pxW: pxW,
            pxH: pxH,
            glassMip: glassMipTex,
            primaryDstTex: dstTex,
            secondaryPresentTex: nil,
            forceContoursRefresh: forceContoursRefresh,
            appWindowProvider: appWindowProvider ?? self.appWindowProvider
        )
        guard encodeResult.succeeded else {
            inflightSemaphore.signal()
            return nil
        }

        let sem = inflightSemaphore
        let didRenderContours = encodeResult.renderedContours
        cmdBuf.addCompletedHandler { [weak self] cb in
            if didRenderContours && cb.status == .error {
                self?.markContoursGPUError()
            }
            sem.signal()
        }

        cmdBuf.commit()
        cmdBuf.waitUntilCompleted()
        guard cmdBuf.status == .completed else {
            lastOffscreenGpuMs = 0.0
            return nil
        }
        lastOffscreenGpuMs = (cmdBuf.gpuEndTime > cmdBuf.gpuStartTime)
            ? (cmdBuf.gpuEndTime - cmdBuf.gpuStartTime) * 1000.0
            : 0.0

        if let outPath = captureToPNGPath {
            saveBGRA8TextureToPNG(texture: dstTex, path: outPath)
        }
        return dstTex
    }

    // MARK: - Convenience Legacy / Harness Entrypoints (Delegate to prepareScene + encode)

    @discardableResult
    public func render(
        to layer: CAMetalLayer,
        state: WorkspaceState,
        sizePt: CGSize,
        backingScale: CGFloat,
        useNativeOverlayComposer: Bool = false,
        captureToPNGPath: String? = nil,
        appWindowProvider: AppWindowTextureProvider? = nil
    ) -> Bool {
        renderFrame(
            to: layer,
            state: state,
            sizePt: sizePt,
            backingScale: backingScale,
            useNativeOverlayComposer: useNativeOverlayComposer,
            captureToPNGPath: captureToPNGPath,
            appWindowProvider: appWindowProvider
        )
    }

    @discardableResult
    public func renderFrame(
        to layer: CAMetalLayer,
        state: WorkspaceState,
        sizePt: CGSize,
        backingScale: CGFloat,
        useNativeOverlayComposer: Bool = false,
        captureToPNGPath: String? = nil,
        appWindowProvider: AppWindowTextureProvider? = nil
    ) -> Bool {
        let pxW = max(4, Int((sizePt.width * backingScale).rounded()))
        let pxH = max(4, Int((sizePt.height * backingScale).rounded()))
        if Int(layer.drawableSize.width) != pxW || Int(layer.drawableSize.height) != pxH {
            layer.drawableSize = CGSize(width: pxW, height: pxH)
        }

        let scene = prepareScene(
            state: state,
            windowW: Float(sizePt.width),
            windowH: Float(sizePt.height),
            scale: Float(backingScale),
            useNativeOverlayComposer: useNativeOverlayComposer,
            appWindowProvider: appWindowProvider
        )
        guard let drawable = layer.nextDrawable() else {
            return false
        }
        return encode(
            scene: scene,
            state: state,
            drawable: drawable,
            captureToPNGPath: captureToPNGPath,
            appWindowProvider: appWindowProvider,
            presentsWithTransaction: layer.presentsWithTransaction
        )
    }

    @discardableResult
    public func renderToTexture(
        state: WorkspaceState,
        sizePt: CGSize,
        backingScale: CGFloat,
        useNativeOverlayComposer: Bool = false,
        captureToPNGPath: String? = nil,
        appWindowProvider: AppWindowTextureProvider? = nil
    ) -> MTLTexture? {
        let scene = prepareScene(
            state: state,
            windowW: Float(sizePt.width),
            windowH: Float(sizePt.height),
            scale: Float(backingScale),
            useNativeOverlayComposer: useNativeOverlayComposer,
            appWindowProvider: appWindowProvider
        )
        return encodeOffscreen(
            scene: scene,
            state: state,
            captureToPNGPath: captureToPNGPath,
            appWindowProvider: appWindowProvider
        )
    }

    // MARK: - Internal Multi-Pass GPU Encoding (Pass 0A -> Pass 1/2 -> Pass 3)

    private func encodeAllPasses(
        cmdBuf: MTLCommandBuffer,
        scene: RenderScene,
        pxW: Int,
        pxH: Int,
        glassMip: MTLTexture?,
        primaryDstTex: MTLTexture,
        secondaryPresentTex: MTLTexture?,
        forceContoursRefresh: Bool,
        appWindowProvider: AppWindowTextureProvider?
    ) -> (succeeded: Bool, renderedContours: Bool) {
        lastGlassPyramidValid = false
        lastGlassPyramidUsedFallback = false
        lastBlurPyramidPassCount = 0

        let currentSlot = ringSlot
        guard let batchRanges = uploadLayerBuffers(slot: currentSlot) else {
            return (false, false)
        }

        var pendingSwiftUICompletions: [() -> Void] = []
        var pendingContoursCommit: (renderW: Int, renderH: Int)? = nil
        var consumedGPUErrorInvalidation = false
        func abortFrame() -> (Bool, Bool) {
            if pendingContoursCommit != nil || consumedGPUErrorInvalidation {
                lastContoursTargetGeneration = 0
            }
            for done in pendingSwiftUICompletions { done() }
            pendingSwiftUICompletions.removeAll(keepingCapacity: false)
            return (false, false)
        }

        let glassBandsPx = scene.glassBandsPx
        let scale = scene.scale
        let expClamped = scene.expansion
        let lightMode = scene.lightMode
        let fullyCoveredByOpaqueSlot = scene.fullyCoveredByOpaqueSlot
        let backdropAlpha = max(0.0, min(1.0, scene.backdropAlpha))

        // === PASS 0A: Living Atmospheric Backdrop ===
        // Skipped completely when collapsed into transparent Ambient Floating Sky (`backdropAlpha < 0.005`).
        // Only sharp-silhouette styles (`.fold`, `.horizon`) lazily allocate/render at half-res (w/2 × h/2);
        // smooth volumetric styles (`.void`, `.aurora`, `.caustics`) stay at quarter-res (w/4 × h/4).
        let needsSharpBackdrop = (scene.backdropConfig.style == .fold || scene.backdropConfig.style == .horizon)
        let bW = max(bucketSizePx.0, pxW)
        let bH = max(bucketSizePx.1, pxH)
        if needsSharpBackdrop, backdropAlpha >= 0.005, !fullyCoveredByOpaqueSlot {
            let sw = max(bW / 2, 2)
            let sh = max(bH / 2, 2)
            if contoursSharpTex == nil || contoursSharpTex!.width != sw || contoursSharpTex!.height != sh {
                let d = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: sw,
                    height: sh,
                    mipmapped: false
                )
                d.usage = [.renderTarget, .shaderRead]
                d.storageMode = .private
                contoursSharpTex = device.makeTexture(descriptor: d)
                contoursTargetGeneration &+= 1
                lastContoursTargetGeneration = 0
            }
        } else if !needsSharpBackdrop && contoursSharpTex != nil {
            contoursSharpTex = nil
            contoursTargetGeneration &+= 1
            lastContoursTargetGeneration = 0
        }

        let activeBackdropTex: MTLTexture? = needsSharpBackdrop ? (contoursSharpTex ?? contoursHalfTex) : contoursHalfTex
        let canDrawContours = backdropAlpha >= 0.005 && !fullyCoveredByOpaqueSlot && activeBackdropTex != nil && contoursHalfTex != nil
        if canDrawContours, let renderTex = activeBackdropTex, let quarterTex = contoursHalfTex {
            let backdropRefreshInterval: Double = 1.0 / 20.0
            let timeDelta = scene.elapsedTime - lastContoursRenderTime
            let timeNeedsRefresh = scene.backdropConfig.speed > 0.0
                && (timeDelta < 0 || timeDelta >= backdropRefreshInterval)
            let gpuErrorInvalidated = consumeContoursGPUError()
            if gpuErrorInvalidated {
                consumedGPUErrorInvalidation = true
            }
            let needsContoursRefresh = forceContoursRefresh
                || gpuErrorInvalidated
                || lastContoursTargetGeneration != contoursTargetGeneration
                || lastContoursDrawableSize != (pxW, pxH)
                || lastContoursSize != (renderTex.width, renderTex.height)
                || abs(lightMode - lastContoursLightMode) > 0.0005
                || lastContoursBackdropConfig != scene.backdropConfig
                || lastContoursIsWorking != scene.isWorking
                || timeNeedsRefresh

            if needsContoursRefresh {
                var allBackdropEncodersSucceeded = false
                let crp = MTLRenderPassDescriptor()
                crp.colorAttachments[0].texture = renderTex
                crp.colorAttachments[0].loadAction = .dontCare
                crp.colorAttachments[0].storeAction = .store
                if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: crp) {
                    var contoursU = ContoursUniformsGPU.make(
                        pxW: Float(pxW), pxH: Float(pxH),
                        time: Float(scene.elapsedTime) * 0.22 * scene.backdropConfig.speed,
                        lightMode: lightMode,
                        pulse: scene.isWorking ? 0.85 : 0.25,
                        backdrop: scene.backdropConfig
                    )
                    enc.setRenderPipelineState(pipelines.contoursPipeline)
                    enc.setFragmentBytes(&contoursU, length: MemoryLayout<ContoursUniformsGPU>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                    allBackdropEncodersSucceeded = true
                }

                // Pre-blur backdrop into `contoursBlurTex` via Dual-Kawase pyramid (~28pt / 56px Retina).
                if allBackdropEncodersSucceeded,
                   let cBlur = contoursBlurTex, let b8 = blurEighth, let b16 = blurSixteenth, let b32 = blur32nd {
                    @discardableResult
                    func encodeFullKawase(pipeline: MTLRenderPipelineState, src: MTLTexture, dst: MTLTexture, offset: Float) -> Bool {
                        let krp = MTLRenderPassDescriptor()
                        krp.colorAttachments[0].texture = dst
                        krp.colorAttachments[0].loadAction = .dontCare
                        krp.colorAttachments[0].storeAction = .store
                        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: krp) else { return false }
                        var u = BlurUniformsGPU(
                            texelSize: SIMD2<Float>(1.0 / Float(max(1, src.width)), 1.0 / Float(max(1, src.height))),
                            offset: offset,
                            maxUV: SIMD2<Float>(1.0, 1.0)
                        )
                        enc.setRenderPipelineState(pipeline)
                        enc.setFragmentTexture(src, index: 0)
                        enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniformsGPU>.stride, index: 0)
                        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                        enc.endEncoding()
                        return true
                    }
                    if renderTex !== quarterTex {
                        // Clean 2x step from half-res sharp backdrop into quarter-res before 8th-res Kawase pyramid
                        allBackdropEncodersSucceeded = allBackdropEncodersSucceeded
                            && encodeFullKawase(pipeline: pipelines.kawaseDownPipeline, src: renderTex, dst: quarterTex, offset: 1.5)
                    }
                    allBackdropEncodersSucceeded = allBackdropEncodersSucceeded
                        && encodeFullKawase(pipeline: pipelines.kawaseDownPipeline, src: quarterTex, dst: b8, offset: 2.4)
                        && encodeFullKawase(pipeline: pipelines.kawaseDownPipeline, src: b8, dst: b16, offset: 2.8)
                        && encodeFullKawase(pipeline: pipelines.kawaseDownPipeline, src: b16, dst: b32, offset: 3.2)
                        && encodeFullKawase(pipeline: pipelines.kawaseUpPipeline, src: b32, dst: b16, offset: 2.8)
                        && encodeFullKawase(pipeline: pipelines.kawaseUpPipeline, src: b16, dst: b8, offset: 2.4)
                        && encodeFullKawase(pipeline: pipelines.kawaseUpPipeline, src: b8, dst: cBlur, offset: 2.2)
                }

                if allBackdropEncodersSucceeded {
                    // Defer publishing Pass 0A cache metadata until every required pass in this command buffer succeeds.
                    pendingContoursCommit = (renderTex.width, renderTex.height)
                } else {
                    lastContoursTargetGeneration = 0
                    return abortFrame()
                }
            }
        }

        // === PASS 2.5: Unified Content-Column Mist Raster + Unclipped 1/8-Res Wide Kawase Cloud ===
        // Rasterizes semantic open-canvas content-column regions (`scene.cloudRegions`) into a single 1/8-res
        // `R8Unorm` field with `.max` blending, then runs 4 wide unclipped Kawase passes so adjacent columns melt
        // into one serene atmospheric cloud — zero scissor walls, zero per-word staggering, and zero hover bulging.
        var activeCloudMaskTex: MTLTexture? = nil
        let cloudRegions = scene.cloudRegions
        if backdropAlpha >= 0.005, !fullyCoveredByOpaqueSlot, contoursBlurTex != nil, !cloudRegions.isEmpty,
           let (maskA, maskB) = ensureContentCloudMasks(pxW: pxW, pxH: pxH) {
            let mrp = MTLRenderPassDescriptor()
            mrp.colorAttachments[0].texture = maskA
            mrp.colorAttachments[0].loadAction = .clear
            mrp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            mrp.colorAttachments[0].storeAction = .store
            var maskEncoded = false
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: mrp) {
                var maskU = CloudMaskRegionUniformsGPU(resolution: SIMD2<Float>(Float(pxW), Float(pxH)))
                // Cap batch size cleanly under Metal's 4 KiB `setVertexBytes` limit (64 * 32B = 2048B)
                let count = min(cloudRegions.count, 64)
                enc.setRenderPipelineState(pipelines.cloudMaskRegionPipeline)
                cloudRegions.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress, count > 0 {
                        enc.setVertexBytes(base, length: count * MemoryLayout<CloudRegionGPU>.stride, index: 0)
                        enc.setVertexBytes(&maskU, length: MemoryLayout<CloudMaskRegionUniformsGPU>.stride, index: 1)
                        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: count)
                    }
                }
                enc.endEncoding()
                maskEncoded = true
            }

            if maskEncoded {
                let offsetScale = max(0.5, min(1.25, scale * 0.5))
                let blurOffsets: [Float] = [1.6 * offsetScale, 3.0 * offsetScale, 4.6 * offsetScale, 6.4 * offsetScale]
                var srcTex = maskA
                var dstTex = maskB
                var blurOK = true
                for off in blurOffsets {
                    let brp = MTLRenderPassDescriptor()
                    brp.colorAttachments[0].texture = dstTex
                    brp.colorAttachments[0].loadAction = .dontCare
                    brp.colorAttachments[0].storeAction = .store
                    guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: brp) else {
                        blurOK = false
                        break
                    }
                    var u = BlurUniformsGPU(
                        texelSize: SIMD2<Float>(1.0 / Float(max(1, srcTex.width)), 1.0 / Float(max(1, srcTex.height))),
                        offset: off,
                        maxUV: SIMD2<Float>(1.0, 1.0)
                    )
                    enc.setRenderPipelineState(pipelines.cloudMaskBlurPipeline)
                    enc.setFragmentTexture(srcTex, index: 0)
                    enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniformsGPU>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                    swap(&srcTex, &dstTex)
                }
                if blurOK {
                    activeCloudMaskTex = srcTex
                }
            }
        }

        // Shared Pass 0B backdrop encoder (Contours + Soft-Cloud Composite + Native Companion Slots + Web IOSurface + Shaders)
        let encodeBackdropContent: (MTLRenderCommandEncoder, Int, Int, MTLScissorRect?) -> Void = { enc, targetW, targetH, restoreScissor in
            if backdropAlpha >= 0.005, !fullyCoveredByOpaqueSlot, let cTex = activeBackdropTex {
                var bAlpha = backdropAlpha
                enc.setRenderPipelineState(self.pipelines.blitPipeline)
                enc.setFragmentTexture(cTex, index: 0)
                enc.setFragmentBytes(&bAlpha, length: MemoryLayout<Float>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }

            // Single fullscreen optical cloud composite strictly between Living Backdrop and foreground/foreign viewports
            // so bounded viewports (Terminal, Web Preview, Live App Window, iOS Simulator, SwiftUI Preview) stay 100% crisp.
            if backdropAlpha >= 0.005, !fullyCoveredByOpaqueSlot,
               let cloudMask = activeCloudMaskTex, let cBlur = self.contoursBlurTex {
                var cloudOpacity = backdropAlpha
                enc.setRenderPipelineState(self.pipelines.contentCloudCompositePipeline)
                enc.setFragmentTexture(cBlur, index: 0)
                enc.setFragmentTexture(cloudMask, index: 1)
                enc.setFragmentBytes(&cloudOpacity, length: MemoryLayout<Float>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }

            var res = SIMD2<Float>(Float(pxW), Float(pxH))
            let nativeBlurTex = self.contoursBlurTex ?? activeBackdropTex ?? self.fallbackGlassTex
            let nativeSceneTex = activeBackdropTex ?? nativeBlurTex
            let fullUnit = SIMD2<Float>(1.0, 1.0)
            self.encodeLayerDraw(
                enc: enc,
                layerIndex: RenderLayer.nativeArtifact.rawValue,
                ranges: batchRanges,
                slot: currentSlot,
                res: &res,
                blurTex: nativeBlurTex,
                sceneTex: nativeSceneTex,
                blurUVScale: fullUnit,
                sceneUVScale: fullUnit,
                blurMaxUV: fullUnit,
                sceneMaxUV: fullUnit,
                targetW: targetW,
                targetH: targetH,
                restoreScissor: restoreScissor,
                scale: scale,
                lightMode: lightMode
            )

            func drawArtifactQuad(_ slotGeo: Pass0SlotGeometry, sceneMode: Float, texture: MTLTexture?) {
                var artU = ArtifactUniformsGPU(
                    resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
                    rectOrigin: SIMD2<Float>(slotGeo.rectPx.x, slotGeo.rectPx.y),
                    rectSize: SIMD2<Float>(slotGeo.rectPx.z, slotGeo.rectPx.w),
                    cornerRadius: slotGeo.radiusPx,
                    time: Float(scene.elapsedTime),
                    sceneMode: sceneMode,
                    lightMode: lightMode,
                    expansion: expClamped,
                    backingScale: scale,
                    texSize: texture.map { SIMD2<Float>(Float($0.width), Float($0.height)) } ?? .zero
                )
                enc.setRenderPipelineState(texture != nil ? self.pipelines.artifactTexturePipeline : self.pipelines.artifactPipeline)
                enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                if let tex = texture { enc.setFragmentTexture(tex, index: 0) }
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }

            if let ws = scene.webSlotGeo, ws.opacity > 0.01 {
                if let wTex = self.webProvider.latestTexture {
                    drawArtifactQuad(ws, sceneMode: 4, texture: wTex)
                } else {
                    drawArtifactQuad(ws, sceneMode: 6.0, texture: nil)
                }
            }

            if let aw = scene.appWindowSlotGeo, aw.opacity > 0.01,
               let awTex = appWindowProvider?.latestTexture {
                drawArtifactQuad(aw, sceneMode: 4, texture: awTex)
            }

            if let sw = scene.swiftuiSlotGeo, sw.opacity > 0.01,
               let expectedKey = scene.swiftuiExpectedRunKey,
               let swFrame = self.swiftuiProvider?.acquireFrameForGPU(expectedRunKey: expectedKey) {
                drawArtifactQuad(sw, sceneMode: 4, texture: swFrame.texture)
                pendingSwiftUICompletions.append(swFrame.onGPUComplete)
            }

            if let ss = scene.shaderSlotGeo, ss.opacity > 0.01 {
                drawArtifactQuad(ss, sceneMode: scene.shaderSceneIndex, texture: nil)
            }
        }

        // === PASS 1 & 2: Full-Viewport Scene Snapshot (`sceneTex`) + 6-Mip `.rgba16Float` 13-Tap Gaussian Pyramid ===
        // Strictly honors ZeroKit commit `417ce8e`:
        // 1. Always render full active viewport into `sceneTex` and fill 100% of every mip level (no per-band scissoring
        //    with `.dontCare` so uninitialized `.rgba16Float` texels can NEVER poison downstream 13-tap Gaussian taps).
        // 2. Abort early on ANY failed `makeRenderCommandEncoder` and fall back to `fallbackGlassTex` so uninitialized
        //    `.rgba16Float` texels are NEVER sampled downstream.
        var activeBlurTex: MTLTexture = contoursHalfTex ?? fallbackGlassTex
        var activeSceneTex: MTLTexture = contoursHalfTex ?? fallbackGlassTex
        var overlayUVScale = SIMD2<Float>(1.0, 1.0)
        var overlayBlurMaxUV = SIMD2<Float>(1.0, 1.0)
        var overlaySceneMaxUV = SIMD2<Float>(1.0, 1.0)

        let hasScrollPocket = (scene.scrollEdgePocket?.intensity ?? 0) > 0.002
        if backdropAlpha >= 0.005 && (!glassBandsPx.isEmpty || hasScrollPocket), let sTex = sceneTex {
            let bucketUVScale = SIMD2<Float>(
                Float(pxW) / Float(max(1, sTex.width)),
                Float(pxH) / Float(max(1, sTex.height))
            )
            let brp = MTLRenderPassDescriptor()
            brp.colorAttachments[0].texture = sTex
            let opaqueBackdropCoversScene = (backdropAlpha >= 1.0 && !fullyCoveredByOpaqueSlot && activeBackdropTex != nil)
            brp.colorAttachments[0].loadAction = opaqueBackdropCoversScene ? .dontCare : .clear
            brp.colorAttachments[0].clearColor = lightMode > 0.5
                ? MTLClearColor(red: 0.90, green: 0.93, blue: 0.97, alpha: 1.0)
                : MTLClearColor(red: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
            brp.colorAttachments[0].storeAction = .store

            var pass1OK = false
            if debugFailGlassEncoderAtStage != -1, let enc = cmdBuf.makeRenderCommandEncoder(descriptor: brp) {
                enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(pxW), height: Double(pxH), znear: 0, zfar: 1))
                let fullScissor = MTLScissorRect(x: 0, y: 0, width: pxW, height: pxH)
                enc.setScissorRect(fullScissor)
                encodeBackdropContent(enc, pxW, pxH, fullScissor)
                var res = SIMD2<Float>(Float(pxW), Float(pxH))
                let baseLayerBlurTex = contoursBlurTex ?? contoursHalfTex ?? fallbackGlassTex
                let baseLayerSceneTex = contoursHalfTex ?? baseLayerBlurTex
                let fullUnit = SIMD2<Float>(1.0, 1.0)
                encodeLayerDraw(
                    enc: enc,
                    layerIndex: RenderLayer.base.rawValue,
                    ranges: batchRanges,
                    slot: currentSlot,
                    res: &res,
                    blurTex: baseLayerBlurTex,
                    sceneTex: baseLayerSceneTex,
                    blurUVScale: fullUnit,
                    sceneUVScale: fullUnit,
                    blurMaxUV: fullUnit,
                    sceneMaxUV: fullUnit,
                    targetW: pxW,
                    targetH: pxH,
                    restoreScissor: fullScissor,
                    scale: scale,
                    lightMode: lightMode
                )
                enc.endEncoding()
                pass1OK = true
            }

            if pass1OK {
                if let glassMip {
                    let pyramid = encodeGlassBlurPyramid(
                        cmdBuf: cmdBuf,
                        sceneTex: sTex,
                        glassMipTex: glassMip,
                        mipViews: glassMipViews,
                        maxUV: bucketUVScale
                    )
                    if pyramid.valid {
                        activeBlurTex = glassMip
                        activeSceneTex = sTex
                        overlayUVScale = bucketUVScale
                        overlayBlurMaxUV = SIMD2<Float>(
                            max(0.001, bucketUVScale.x - 0.5 / Float(max(1, glassMip.width))),
                            max(0.001, bucketUVScale.y - 0.5 / Float(max(1, glassMip.height)))
                        )
                        overlaySceneMaxUV = SIMD2<Float>(
                            max(0.001, bucketUVScale.x - 0.5 / Float(max(1, sTex.width))),
                            max(0.001, bucketUVScale.y - 0.5 / Float(max(1, sTex.height)))
                        )
                        lastGlassPyramidValid = true
                        lastBlurPyramidPassCount += 1
                    } else {
                        // Commit 417ce8e invariant: never sample a partially encoded `.rgba16Float` pyramid.
                        activeBlurTex = fallbackGlassTex
                        activeSceneTex = sTex
                        overlayUVScale = SIMD2<Float>(1.0, 1.0)
                        overlayBlurMaxUV = SIMD2<Float>(1.0, 1.0)
                        overlaySceneMaxUV = SIMD2<Float>(
                            max(0.001, bucketUVScale.x - 0.5 / Float(max(1, sTex.width))),
                            max(0.001, bucketUVScale.y - 0.5 / Float(max(1, sTex.height)))
                        )
                        lastGlassPyramidUsedFallback = true
                    }
                } else {
                    // Allocation fallback: glass pyramid unavailable under VRAM pressure -> use safe initialized fallback.
                    activeBlurTex = fallbackGlassTex
                    activeSceneTex = sTex
                    overlayUVScale = SIMD2<Float>(1.0, 1.0)
                    overlayBlurMaxUV = SIMD2<Float>(1.0, 1.0)
                    overlaySceneMaxUV = SIMD2<Float>(
                        max(0.001, bucketUVScale.x - 0.5 / Float(max(1, sTex.width))),
                        max(0.001, bucketUVScale.y - 0.5 / Float(max(1, sTex.height)))
                    )
                    lastGlassPyramidUsedFallback = true
                }
            } else {
                activeBlurTex = fallbackGlassTex
                activeSceneTex = fallbackGlassTex
                overlayUVScale = SIMD2<Float>(1.0, 1.0)
                overlayBlurMaxUV = SIMD2<Float>(1.0, 1.0)
                overlaySceneMaxUV = SIMD2<Float>(1.0, 1.0)
                lastGlassPyramidUsedFallback = true
            }
        }

        // === PASS 3: Unified Full-Res Retina Composite ===
        let baseContentBlurTex = backdropAlpha >= 0.005 ? (contoursBlurTex ?? contoursHalfTex ?? fallbackGlassTex) : fallbackGlassTex
        let baseContentSceneTex = backdropAlpha >= 0.005 ? (contoursHalfTex ?? baseContentBlurTex) : fallbackGlassTex
        let overlayBlurForPass3 = backdropAlpha >= 0.005 ? activeBlurTex : fallbackGlassTex
        let overlaySceneForPass3 = backdropAlpha >= 0.005 ? activeSceneTex : fallbackGlassTex
        let effectiveOverlayBlurUVScale = (backdropAlpha >= 0.005 && activeBlurTex !== fallbackGlassTex) ? overlayUVScale : SIMD2<Float>(1.0, 1.0)
        let effectiveOverlaySceneUVScale = (backdropAlpha >= 0.005 && activeSceneTex !== fallbackGlassTex && activeSceneTex === sceneTex) ? SIMD2<Float>(Float(pxW) / Float(max(1, activeSceneTex.width)), Float(pxH) / Float(max(1, activeSceneTex.height))) : SIMD2<Float>(1.0, 1.0)
        let effectiveOverlayBlurMaxUV = (backdropAlpha >= 0.005 && activeBlurTex !== fallbackGlassTex) ? overlayBlurMaxUV : SIMD2<Float>(1.0, 1.0)
        let effectiveOverlaySceneMaxUV = (backdropAlpha >= 0.005 && activeSceneTex !== fallbackGlassTex) ? overlaySceneMaxUV : SIMD2<Float>(1.0, 1.0)
        let primaryCompositeOK = encodeUnifiedCompositePass(
            cmdBuf: cmdBuf,
            dstTex: primaryDstTex,
            baseBlurTex: baseContentBlurTex,
            baseSceneTex: baseContentSceneTex,
            overlayBlurTex: overlayBlurForPass3,
            overlaySceneTex: overlaySceneForPass3,
            overlayBlurUVScale: effectiveOverlayBlurUVScale,
            overlaySceneUVScale: effectiveOverlaySceneUVScale,
            overlayBlurMaxUV: effectiveOverlayBlurMaxUV,
            overlaySceneMaxUV: effectiveOverlaySceneMaxUV,
            scrollEdgePocket: backdropAlpha >= 0.005 ? scene.scrollEdgePocket : nil,
            pxW: Float(pxW),
            pxH: Float(pxH),
            scale: scale,
            lightMode: lightMode,
            backdropAlpha: backdropAlpha,
            fullyCovered: fullyCoveredByOpaqueSlot,
            slot: currentSlot,
            ranges: batchRanges,
            encodeBackdrop: encodeBackdropContent
        )
        guard primaryCompositeOK else {
            return abortFrame()
        }

        if let presentTex = secondaryPresentTex {
            let presentCompositeOK = encodeUnifiedCompositePass(
                cmdBuf: cmdBuf,
                dstTex: presentTex,
                baseBlurTex: baseContentBlurTex,
                baseSceneTex: baseContentSceneTex,
                overlayBlurTex: overlayBlurForPass3,
                overlaySceneTex: overlaySceneForPass3,
                overlayBlurUVScale: effectiveOverlayBlurUVScale,
                overlaySceneUVScale: effectiveOverlaySceneUVScale,
                overlayBlurMaxUV: effectiveOverlayBlurMaxUV,
                overlaySceneMaxUV: effectiveOverlaySceneMaxUV,
                scrollEdgePocket: backdropAlpha >= 0.005 ? scene.scrollEdgePocket : nil,
                pxW: Float(pxW),
                pxH: Float(pxH),
                scale: scale,
                lightMode: lightMode,
                backdropAlpha: backdropAlpha,
                fullyCovered: fullyCoveredByOpaqueSlot,
                slot: currentSlot,
                ranges: batchRanges,
                encodeBackdrop: encodeBackdropContent
            )
            guard presentCompositeOK else {
                return abortFrame()
            }
        }

        if let committed = pendingContoursCommit {
            lastContoursRenderTime = scene.elapsedTime
            lastContoursLightMode = lightMode
            lastContoursSize = (committed.renderW, committed.renderH)
            lastContoursDrawableSize = (pxW, pxH)
            lastContoursBackdropConfig = scene.backdropConfig
            lastContoursIsWorking = scene.isWorking
            lastContoursTargetGeneration = contoursTargetGeneration
            contoursPassRenderCount &+= 1
        }
        if !pendingSwiftUICompletions.isEmpty {
            let completions = pendingSwiftUICompletions
            cmdBuf.addCompletedHandler { _ in
                for done in completions { done() }
            }
        }
        ringSlot = (ringSlot + 1) % 3
        return (true, pendingContoursCommit != nil)
    }

    /// Encodes the 6-mip `.rgba16Float` 13-tap Gaussian blur pyramid (0.25x box copy + mips 1..<mipCount).
    /// ZeroKit commit `417ce8e` invariant: fills 100% of every mip level without scissoring and aborts
    /// immediately on ANY failed `makeRenderCommandEncoder` so uninitialized `.rgba16Float` texels are
    /// never sampled downstream.
    private func encodeGlassBlurPyramid(
        cmdBuf: MTLCommandBuffer,
        sceneTex: MTLTexture,
        glassMipTex: MTLTexture,
        mipViews: [MTLTexture],
        maxUV: SIMD2<Float>
    ) -> (draws: Int, valid: Bool) {
        var draws = 0
        let mipCount = glassMipTex.mipmapLevelCount
        guard mipCount >= 1, mipViews.count == mipCount else { return (0, false) }

        // Mip 0: 4x4 box-averaged 0.25x capture from full-res sceneTex (clamping bucket border!)
        do {
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = mipViews[0]
            desc.colorAttachments[0].loadAction = .dontCare
            desc.colorAttachments[0].storeAction = .store
            if debugFailGlassEncoderAtStage == 0 {
                return (draws, false)
            }
            guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: desc) else {
                return (draws, false)
            }
            enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(glassMipTex.width), height: Double(glassMipTex.height), znear: 0, zfar: 1))
            enc.setRenderPipelineState(pipelines.appleBlurCopyPipeline)
            var u = BlurUniformsGPU(
                texelSize: SIMD2<Float>(1.0 / Float(max(1, sceneTex.width)), 1.0 / Float(max(1, sceneTex.height))),
                offset: 1.0,
                maxUV: maxUV
            )
            enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniformsGPU>.stride, index: 0)
            enc.setFragmentTexture(sceneTex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            draws += 1
        }

        // Mips 1..<mipCount: 13-tap Gaussian mipmap downsample pyramid
        for dstMip in 1..<mipCount {
            let srcW = max(1, glassMipTex.width >> (dstMip - 1))
            let srcH = max(1, glassMipTex.height >> (dstMip - 1))
            let dstW = max(1, glassMipTex.width >> dstMip)
            let dstH = max(1, glassMipTex.height >> dstMip)
            let desc = MTLRenderPassDescriptor()
            desc.colorAttachments[0].texture = mipViews[dstMip]
            desc.colorAttachments[0].loadAction = .dontCare
            desc.colorAttachments[0].storeAction = .store
            if debugFailGlassEncoderAtStage == dstMip {
                return (draws, false)
            }
            guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: desc) else {
                return (draws, false)
            }
            enc.setViewport(MTLViewport(originX: 0, originY: 0, width: Double(dstW), height: Double(dstH), znear: 0, zfar: 1))
            enc.setRenderPipelineState(pipelines.appleBlurDownsamplePipeline)
            var u = BlurUniformsGPU(
                texelSize: SIMD2<Float>(1.0 / Float(srcW), 1.0 / Float(srcH)),
                offset: 1.0,
                maxUV: maxUV
            )
            enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniformsGPU>.stride, index: 0)
            enc.setFragmentTexture(mipViews[dstMip - 1], index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            draws += 1
        }

        return (draws, true)
    }

    // MARK: - Triple-Buffered GPU Ring Upload & Encoding

    private struct UIBatchRun {
        let offset: Int
        let count: Int
        let isSolidMode0: Bool
    }

    private struct LayerRange {
        let uiOffset: Int
        let uiCount: Int
        let uiRuns: [UIBatchRun]
        let textOffset: Int
        let textCount: Int
        let textPageRuns: [TextPageRun]
    }

    private func uploadLayerBuffers(slot: Int) -> [LayerRange]? {
        guard slot < uiBuffers.count, slot < textBuffers.count else { return nil }
        let uiStride = MemoryLayout<UIInstanceGPU>.stride
        let textStride = MemoryLayout<TextVertexGPU>.stride

        var totalUI = 0
        var totalText = 0
        for idx in 0..<ctx.layerUI.count {
            totalUI += ctx.layerUI[idx].count
            totalText += ctx.layerText[idx].count
        }

        let neededUI = min(totalUI, hardMaxUIInstances)
        if neededUI > uiBufferCapacities[slot] {
            var nextCap = uiBufferCapacities[slot]
            while nextCap < neededUI && nextCap < hardMaxUIInstances {
                nextCap = min(hardMaxUIInstances, nextCap * 2)
            }
            if let grown = device.makeBuffer(length: nextCap * uiStride, options: .storageModeShared) {
                uiBuffers[slot] = grown
                uiBufferCapacities[slot] = nextCap
            }
            uiLowUsageStreak[slot] = 0
        } else if uiBufferCapacities[slot] > initialMaxUIInstances && neededUI * 4 <= uiBufferCapacities[slot] {
            uiLowUsageStreak[slot] += 1
            if uiLowUsageStreak[slot] >= ringShrinkHysteresisSlots {
                var targetCap = initialMaxUIInstances
                while targetCap < neededUI * 2 && targetCap < uiBufferCapacities[slot] {
                    targetCap = min(uiBufferCapacities[slot], targetCap * 2)
                }
                if targetCap < uiBufferCapacities[slot],
                   let shrunk = device.makeBuffer(length: targetCap * uiStride, options: .storageModeShared) {
                    uiBuffers[slot] = shrunk
                    uiBufferCapacities[slot] = targetCap
                }
                uiLowUsageStreak[slot] = 0
            }
        } else {
            uiLowUsageStreak[slot] = 0
        }

        let neededText = min(totalText, hardMaxTextVertices)
        if neededText > textBufferCapacities[slot] {
            var nextCap = textBufferCapacities[slot]
            while nextCap < neededText && nextCap < hardMaxTextVertices {
                nextCap = min(hardMaxTextVertices, ((nextCap * 2) / 6) * 6)
            }
            nextCap = (nextCap / 6) * 6
            if nextCap > textBufferCapacities[slot],
               let grown = device.makeBuffer(length: nextCap * textStride, options: .storageModeShared) {
                textBuffers[slot] = grown
                textBufferCapacities[slot] = nextCap
            }
            textLowUsageStreak[slot] = 0
        } else if textBufferCapacities[slot] > initialMaxTextVertices && neededText * 4 <= textBufferCapacities[slot] {
            textLowUsageStreak[slot] += 1
            if textLowUsageStreak[slot] >= ringShrinkHysteresisSlots {
                var targetCap = initialMaxTextVertices
                while targetCap < neededText * 2 && targetCap < textBufferCapacities[slot] {
                    targetCap = min(textBufferCapacities[slot], ((targetCap * 2) / 6) * 6)
                }
                targetCap = (targetCap / 6) * 6
                if targetCap >= initialMaxTextVertices && targetCap < textBufferCapacities[slot],
                   let shrunk = device.makeBuffer(length: targetCap * textStride, options: .storageModeShared) {
                    textBuffers[slot] = shrunk
                    textBufferCapacities[slot] = targetCap
                }
                textLowUsageStreak[slot] = 0
            }
        } else {
            textLowUsageStreak[slot] = 0
        }

        let uiCap = uiBufferCapacities[slot]
        let textCap = (textBufferCapacities[slot] / 6) * 6
        guard uiCap >= neededUI && textCap >= neededText else {
            return nil
        }
        let uiDst = uiBuffers[slot].contents()
        let textDst = textBuffers[slot].contents()

        var uiCursor = 0
        var textCursor = 0
        var ranges: [LayerRange] = []
        ranges.reserveCapacity(ctx.layerUI.count)

        for idx in 0..<ctx.layerUI.count {
            let uis = ctx.layerUI[idx]
            let uCount = min(uis.count, max(0, uiCap - uiCursor))
            if uCount > 0 {
                uis.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        memcpy(uiDst.advanced(by: uiCursor * uiStride), src, uCount * uiStride)
                    }
                }
            }
            let uStart = uiCursor
            uiCursor += uCount

            var uiRuns: [UIBatchRun] = []
            if uCount > 0 {
                if allowFastSolidUIPath {
                    var runStart = 0
                    var runIsSolid = abs(uis[0].params0.z) < 0.25
                    for i in 1..<uCount {
                        let solid = abs(uis[i].params0.z) < 0.25
                        if solid != runIsSolid {
                            uiRuns.append(UIBatchRun(offset: uStart + runStart, count: i - runStart, isSolidMode0: runIsSolid))
                            runStart = i
                            runIsSolid = solid
                        }
                    }
                    uiRuns.append(UIBatchRun(offset: uStart + runStart, count: uCount - runStart, isSolidMode0: runIsSolid))
                } else {
                    uiRuns.append(UIBatchRun(offset: uStart, count: uCount, isSolidMode0: false))
                }
            }

            let txts = ctx.layerText[idx]
            let availText = max(0, textCap - textCursor)
            let tCount = (min(txts.count, availText) / 6) * 6
            if tCount > 0 {
                txts.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        memcpy(textDst.advanced(by: textCursor * textStride), src, tCount * textStride)
                    }
                }
            }
            let tStart = textCursor
            textCursor += tCount

            var pageRuns: [TextPageRun] = []
            if tCount > 0 {
                let rawRuns = idx < ctx.layerTextPageRuns.count ? ctx.layerTextPageRuns[idx] : []
                if rawRuns.isEmpty {
                    pageRuns = [TextPageRun(pageIndex: 0, vertexCount: tCount)]
                } else {
                    var rem = tCount
                    pageRuns.reserveCapacity(rawRuns.count)
                    for run in rawRuns where rem > 0 {
                        let take = min(rem, run.vertexCount)
                        if take > 0 {
                            pageRuns.append(TextPageRun(pageIndex: run.pageIndex, vertexCount: take, vibrancy: run.vibrancy))
                            rem -= take
                        }
                    }
                    if rem > 0 {
                        pageRuns.append(TextPageRun(pageIndex: 0, vertexCount: rem))
                    }
                }
            }

            ranges.append(LayerRange(uiOffset: uStart, uiCount: uCount, uiRuns: uiRuns, textOffset: tStart, textCount: tCount, textPageRuns: pageRuns))
        }
        lastSolidFastPathDrawCount = 0
        return ranges
    }

    private func encodeLayerDraw(
        enc: MTLRenderCommandEncoder,
        layerIndex: Int,
        ranges: [LayerRange],
        slot: Int,
        res: inout SIMD2<Float>,
        blurTex: MTLTexture,
        sceneTex: MTLTexture,
        blurUVScale: SIMD2<Float>,
        sceneUVScale: SIMD2<Float>,
        blurMaxUV: SIMD2<Float>,
        sceneMaxUV: SIMD2<Float>,
        targetW: Int,
        targetH: Int,
        restoreScissor: MTLScissorRect?,
        scale: Float,
        lightMode: Float
    ) {
        guard layerIndex < ranges.count, slot < uiBuffers.count, slot < textBuffers.count else { return }
        let r = ranges[layerIndex]
        if r.uiCount > 0 {
            var passU = UIPassUniformsGPU(
                resolution: res,
                blurUVScale: blurUVScale,
                sceneUVScale: sceneUVScale,
                blurMaxUV: blurMaxUV,
                sceneMaxUV: sceneMaxUV
            )
            let uiStride = MemoryLayout<UIInstanceGPU>.stride
            var boundMode: Int = -1 // 0 = solid fast path, 1 = full uiSurfacePipeline
            var boundSurfaceTextures = false
            enc.setVertexBytes(&passU, length: MemoryLayout<UIPassUniformsGPU>.stride, index: 1)
            for run in r.uiRuns where run.count > 0 {
                if run.isSolidMode0 {
                    if boundMode != 0 {
                        enc.setRenderPipelineState(pipelines.uiSolidPipeline)
                        boundMode = 0
                    }
                    enc.setVertexBuffer(uiBuffers[slot], offset: run.offset * uiStride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.count)
                    lastSolidFastPathDrawCount += 1
                } else {
                    if boundMode != 1 {
                        enc.setRenderPipelineState(pipelines.uiPipeline)
                        if !boundSurfaceTextures {
                            enc.setFragmentTexture(blurTex, index: 0)
                            enc.setFragmentTexture(sceneTex, index: 1)
                            enc.setFragmentBytes(&passU, length: MemoryLayout<UIPassUniformsGPU>.stride, index: 0)
                            boundSurfaceTextures = true
                        }
                        boundMode = 1
                    }
                    enc.setVertexBuffer(uiBuffers[slot], offset: run.offset * uiStride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: run.count)
                }
            }
        }
        if layerIndex < ctx.imageQuads.count && !ctx.imageQuads[layerIndex].isEmpty {
            let quads = ctx.imageQuads[layerIndex]
            let sx = Float(targetW) / max(1, res.x)
            let sy = Float(targetH) / max(1, res.y)
            let baseMinX = restoreScissor?.x ?? 0
            let baseMinY = restoreScissor?.y ?? 0
            let baseMaxX = restoreScissor.map { $0.x + $0.width } ?? targetW
            let baseMaxY = restoreScissor.map { $0.y + $0.height } ?? targetH
            var didModifyScissor = false

            enc.setRenderPipelineState(pipelines.artifactTexturePipeline)
            for img in quads {
                if img.clipPx.z > 0 && img.clipPx.w > 0 {
                    let cx0 = max(baseMinX, Int(floor(img.clipPx.x * sx)))
                    let cy0 = max(baseMinY, Int(floor(img.clipPx.y * sy)))
                    let cx1 = min(baseMaxX, Int(ceil((img.clipPx.x + img.clipPx.z) * sx)))
                    let cy1 = min(baseMaxY, Int(ceil((img.clipPx.y + img.clipPx.w) * sy)))
                    guard cx1 > cx0 && cy1 > cy0 else { continue }
                    enc.setScissorRect(MTLScissorRect(x: cx0, y: cy0, width: cx1 - cx0, height: cy1 - cy0))
                    didModifyScissor = true
                } else if didModifyScissor {
                    enc.setScissorRect(restoreScissor ?? MTLScissorRect(x: 0, y: 0, width: targetW, height: targetH))
                    didModifyScissor = false
                }
                var artU = ArtifactUniformsGPU(
                    resolution: res,
                    rectOrigin: SIMD2<Float>(img.rectPx.x, img.rectPx.y),
                    rectSize: SIMD2<Float>(img.rectPx.z, img.rectPx.w),
                    cornerRadius: img.radiusPx,
                    time: 0,
                    sceneMode: 5.0,
                    lightMode: lightMode,
                    expansion: 1.0,
                    backingScale: scale,
                    texSize: SIMD2<Float>(Float(img.texture.width), Float(img.texture.height)),
                    pad: SIMD2<Float>(img.opacity, 0)
                )
                enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                enc.setFragmentTexture(img.texture, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
            if didModifyScissor {
                enc.setScissorRect(restoreScissor ?? MTLScissorRect(x: 0, y: 0, width: targetW, height: targetH))
            }
        }
        if r.textCount > 0 && ctx.builtAtlasGeneration == atlas.resetCount {
            let textStride = MemoryLayout<TextVertexGPU>.stride
            let pages = atlas.pages
            var activeVibrancy: GlyphVibrancy? = nil
            var cursor = 0
            for run in r.textPageRuns {
                guard run.vertexCount > 0 else { continue }
                guard run.pageIndex >= 0 && run.pageIndex < pages.count else {
                    cursor += run.vertexCount
                    continue
                }
                if activeVibrancy != run.vibrancy {
                    switch run.vibrancy {
                    case .none:
                        enc.setRenderPipelineState(pipelines.textPipeline)
                    case .plusLighter:
                        enc.setRenderPipelineState(pipelines.textVibrantLighterPipeline)
                    case .plusDarker:
                        enc.setRenderPipelineState(pipelines.textVibrantDarkerPipeline)
                    }
                    activeVibrancy = run.vibrancy
                }
                let pageTex = pages[run.pageIndex]
                var textU = TextPassUniformsGPU(
                    resolution: res,
                    isR8Page: (pageTex.pixelFormat == .r8Unorm) ? 1.0 : 0.0,
                    vibrancyMode: Float(run.vibrancy.rawValue)
                )
                enc.setVertexBuffer(textBuffers[slot], offset: (r.textOffset + cursor) * textStride, index: 0)
                enc.setVertexBytes(&textU, length: MemoryLayout<TextPassUniformsGPU>.stride, index: 1)
                enc.setFragmentTexture(pageTex, index: 0)
                enc.setFragmentBytes(&textU, length: MemoryLayout<TextPassUniformsGPU>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: run.vertexCount)
                cursor += run.vertexCount
            }
        }
    }

    private func encodeUnifiedCompositePass(
        cmdBuf: MTLCommandBuffer,
        dstTex: MTLTexture,
        baseBlurTex: MTLTexture,
        baseSceneTex: MTLTexture,
        overlayBlurTex: MTLTexture,
        overlaySceneTex: MTLTexture,
        overlayBlurUVScale: SIMD2<Float>,
        overlaySceneUVScale: SIMD2<Float>,
        overlayBlurMaxUV: SIMD2<Float>,
        overlaySceneMaxUV: SIMD2<Float>,
        scrollEdgePocket: ScrollEdgePocketConfig?,
        pxW: Float,
        pxH: Float,
        scale: Float,
        lightMode: Float,
        backdropAlpha: Float,
        fullyCovered: Bool,
        slot: Int,
        ranges: [LayerRange],
        encodeBackdrop: (MTLRenderCommandEncoder, Int, Int, MTLScissorRect?) -> Void
    ) -> Bool {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dstTex
        let needsTransparentClear = backdropAlpha < 1.0
        rp.colorAttachments[0].loadAction = (needsTransparentClear || fullyCovered) ? .clear : .dontCare
        if needsTransparentClear {
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        } else {
            rp.colorAttachments[0].clearColor = lightMode > 0.5
                ? MTLClearColor(red: 0.94, green: 0.96, blue: 0.985, alpha: 1.0)
                : MTLClearColor(red: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
        }
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else { return false }

        let dstW = dstTex.width
        let dstH = dstTex.height
        encodeBackdrop(enc, dstW, dstH, nil)

        var res = SIMD2<Float>(pxW, pxH)
        let fullUnit = SIMD2<Float>(1.0, 1.0)
        for layer in [RenderLayer.base, .skyBack, .skyFront, .skyTop] {
            let isBase = (layer == .base)
            encodeLayerDraw(
                enc: enc,
                layerIndex: layer.rawValue,
                ranges: ranges,
                slot: slot,
                res: &res,
                blurTex: isBase ? baseBlurTex : overlayBlurTex,
                sceneTex: isBase ? baseSceneTex : overlaySceneTex,
                blurUVScale: isBase ? fullUnit : overlayBlurUVScale,
                sceneUVScale: isBase ? fullUnit : overlaySceneUVScale,
                blurMaxUV: isBase ? fullUnit : overlayBlurMaxUV,
                sceneMaxUV: isBase ? fullUnit : overlaySceneMaxUV,
                targetW: dstW,
                targetH: dstH,
                restoreScissor: nil,
                scale: scale,
                lightMode: lightMode
            )
            // Render analytical erfc ScrollEdgePocket strictly between `.base` content and `.sky*` Liquid Glass chrome
            // so scrolled transcript rows melt softly into the top stage edge while floating pills stay razor-crisp.
            if isBase, let pocket = scrollEdgePocket, pocket.intensity > 0.002 {
                let s = max(1.0, scale)
                let viewportWPt = pxW / s
                let minXPx = max(0, min(dstW, Int(floorf(pocket.leadingInsetPt * s))))
                let maxXPx = max(minXPx, min(dstW, Int(ceilf((viewportWPt - pocket.trailingInsetPt) * s))))
                let minYPx = max(0, min(dstH, Int(floorf(pocket.topInsetPt * s))))
                let maxYPx = max(minYPx, min(dstH, Int(ceilf((pocket.topInsetPt + pocket.pocketExtentPt) * s))))
                if maxXPx > minXPx && maxYPx > minYPx {
                    enc.setScissorRect(MTLScissorRect(x: minXPx, y: minYPx, width: maxXPx - minXPx, height: maxYPx - minYPx))
                    var edgeU = ScrollEdgePocketUniformsGPU(
                        resolution: res,
                        uvScale: overlayBlurUVScale,
                        boundsX: SIMD2<Float>(Float(minXPx), Float(maxXPx)),
                        cutoffPt: pocket.barHeightPt * 0.72,
                        maskSigmaPt: pocket.maskSigmaPt,
                        backingScale: s,
                        intensity: pocket.intensity,
                        isLightMode: lightMode,
                        topYPt: pocket.topInsetPt,
                        edgeFeatherPx: pocket.horizontalFeatherPt * s,
                        tintColor: pocket.tintColor
                    )
                    enc.setRenderPipelineState(pipelines.scrollEdgePocketPipeline)
                    enc.setFragmentTexture(overlayBlurTex, index: 0)
                    enc.setFragmentTexture(overlaySceneTex, index: 1)
                    enc.setFragmentBytes(&edgeU, length: MemoryLayout<ScrollEdgePocketUniformsGPU>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.setScissorRect(MTLScissorRect(x: 0, y: 0, width: dstW, height: dstH))
                }
            }
        }

        enc.endEncoding()
        return true
    }

    // MARK: - Display P3 PNG Readback for Deterministic Visual Proofs

    /// Copies a shared, single-sample 2D BGRA8 Metal texture into a Display P3 `CGImage`
    /// without per-pixel CPU byte swapping, preserving exact premultiplied alpha.
    public func makeDisplayP3CGImage(from texture: MTLTexture) -> CGImage? {
        guard texture.textureType == .type2D,
              texture.sampleCount == 1,
              texture.storageMode == .shared,
              texture.pixelFormat == .bgra8Unorm || texture.pixelFormat == .bgra8Unorm_srgb else {
            return nil
        }
        let w = texture.width
        let h = texture.height
        guard w > 0, h > 0 else { return nil }
        let bytesPerRow = w * 4
        var data = Data(count: bytesPerRow * h)
        data.withUnsafeMutableBytes { rawBuf in
            if let base = rawBuf.baseAddress {
                texture.getBytes(base, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
        }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: w, height: h,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: displayP3ColorSpace, bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    @discardableResult
    public static func saveCGImageToPNG(_ cgImage: CGImage, path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        return CGImageDestinationFinalize(dest)
    }

    /// Headless offscreen encode returning a tagged 2x Display P3 `CGImage` + exact GPU duration.
    /// Returns `nil` if encoding, readback, or an explicit PNG write fails.
    public func encodeOffscreenDisplayP3(
        scene: RenderScene,
        state: WorkspaceState,
        widthPx: Int? = nil,
        heightPx: Int? = nil,
        captureToPNGPath: String? = nil,
        appWindowProvider: AppWindowTextureProvider? = nil,
        forceContoursRefresh: Bool = true
    ) -> (image: CGImage, gpuMs: Double)? {
        if useZeroKitCompositor,
           widthPx == nil,
           heightPx == nil,
           !hasCrossQueueExternalOSR(scene: scene),
           let zkComp = zeroKitCompositor,
           let zkExt = zeroKitExtension,
           let zkScene = lastZeroKitScene {
            bindZeroKitEncodeProviders(ext: zkExt, appWindowProvider: appWindowProvider)
            zkExt.forceBackdropRefresh = forceContoursRefresh
            var didSubmit = false
            defer {
                zkExt.forceBackdropRefresh = false
                clearZeroKitEncodeProviders(ext: zkExt, wasSubmitted: didSubmit)
            }
            do {
                let (img, metrics) = try zkComp.encodeOffscreen(scene: zkScene)
                didSubmit = true
                didUseZeroKitOffscreenCapture = true
                let cmdStatus = zkExt.lastEncodedCommandBuffer?.status
                releasePendingZeroKitScene()
                if let cmdStatus, cmdStatus != .completed {
                    lastOffscreenGpuMs = 0.0
                    return nil
                }
                lastOffscreenGpuMs = metrics.gpuExecMs
                lastBlurPyramidPassCount = metrics.blurPyramidPasses
                lastGlassPyramidValid = metrics.blurPyramidPasses > 0
                lastGlassPyramidUsedFallback = false
                cachedTexSize = (img.width, img.height)
                lastEncodeUsedZeroKit = true
                zeroKitEncodedFrameCount += 1
                if let outPath = captureToPNGPath {
                    guard Self.saveCGImageToPNG(img, path: outPath) else {
                        return nil
                    }
                }
                return (img, metrics.gpuExecMs)
            } catch {
                releasePendingZeroKitScene()
                return nil
            }
        }

        // Release any pending ZeroKit scene & retained preview leases before falling back to legacy offscreen encode.
        releasePendingZeroKitScene()

        guard let tex = encodeOffscreen(
            scene: scene,
            state: state,
            widthPx: widthPx,
            heightPx: heightPx,
            captureToPNGPath: nil,
            appWindowProvider: appWindowProvider,
            forceContoursRefresh: forceContoursRefresh
        ),
        let img = makeDisplayP3CGImage(from: tex) else {
            return nil
        }
        if let outPath = captureToPNGPath {
            guard Self.saveCGImageToPNG(img, path: outPath) else {
                return nil
            }
        }
        return (img, lastOffscreenGpuMs)
    }

    private func saveBGRA8TextureToPNG(texture: MTLTexture, path: String) {
        guard let cgImage = makeDisplayP3CGImage(from: texture) else { return }
        _ = Self.saveCGImageToPNG(cgImage, path: path)
    }
}
