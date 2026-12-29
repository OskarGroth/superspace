import Foundation
import Darwin
import Metal
import QuartzCore
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
@_spi(ZeroKitGPU) import ZeroKitCore
import simd

// MARK: - High-Efficiency 120Hz Metal Compositor (Single-Engine ZeroKitCore.Compositor Host)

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
    /// Most recent GPU execution duration (milliseconds) measured in offscreen encoding.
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
    public let zeroKitCompositor: ZeroKitCore.Compositor
    public let zeroKitExtension: SuperspaceCompositorExtension
    private let zeroKitContext: ZeroKitCore.RenderContext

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

    private var lastZeroKitScene: ZeroKitCore.RenderScene? = nil
    private var lastPreparedSceneID: UInt64 = 0
    private var nextPreparedSceneID: UInt64 = 0
    private var lastPreparedSceneViewportPx: (Int, Int) = (0, 0)
    private var pendingZeroKitLease: ZeroKitCompletionLease? = nil
    /// Records whether the most recent onscreen `captureToPNGPath` write succeeded (separate from drawable presentation).
    public private(set) var lastCaptureSucceeded: Bool = true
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

    /// Diagnostic count of active in-flight GPU frames.
    internal var currentInflightGPUFrames: Int {
        gpuMetricsLock.lock()
        let count = inflightGPUFrames
        gpuMetricsLock.unlock()
        return count
    }

    /// Number of `ZeroKitCore.Compositor` frames encoded (diagnostic/test telemetry).
    public private(set) var zeroKitEncodedFrameCount: Int = 0
    /// Always `true`: `ZeroKitCore.Compositor` is Superspace's sole rendering engine.
    public var isZeroKitCompositorActive: Bool { true }
    public var activeAtlasResetCount: Int { zeroKitCompositor.atlas.resetCount }
    public var activeCachedGlyphCount: Int { zeroKitCompositor.atlas.cachedGlyphCount }
    public var totalRingBufferBytes: Int { zeroKitCompositor.totalRingBufferBytes }
    public var activeRingBufferBytes: Int { zeroKitCompositor.totalRingBufferBytes }
    public var targetAllocationCount: Int { zeroKitCompositor.targetAllocationCount }
    public var activeTargetAllocationCount: Int { zeroKitCompositor.targetAllocationCount }
    public var precompiledMetallibLoaded: Bool { pipelines.precompiledMetallibLoaded }
    public var psoArchiveLoadedFromDisk: Bool { pipelines.psoArchiveLoadedFromDisk }

    private var cachedTexSize: (Int, Int) = (0, 0)
    /// Records whether the most recent frame's 6-mip `.rgba16Float` blur pyramid completed cleanly.
    public private(set) var lastGlassPyramidValid: Bool = false
    /// Deterministic count of 6-mip blur pyramid passes encoded in the most recent frame (`0` when skipped, `1` when active).
    public private(set) var lastBlurPyramidPassCount: Int = 0

    /// Current active viewport pixel dimensions (`(0, 0)` before first frame).
    public var currentTargetSizePx: (width: Int, height: Int) {
        (cachedTexSize.0, cachedTexSize.1)
    }

    /// Current 256px-bucketed backing texture dimensions (`(0, 0)` before first frame).
    public var currentBucketSizePx: (width: Int, height: Int) {
        zeroKitCompositor.offscreenTargetCapacityPx
    }

    /// Backing pixel dimensions of the current 256px-bucketed Liquid Glass `sceneTex`, if allocated.
    public var sceneTextureSizePx: (width: Int, height: Int)? {
        guard zeroKitCompositor.hasAllocatedOffscreenTargets else { return nil }
        let cap = zeroKitCompositor.offscreenTargetCapacityPx
        return (cap.width > 0 && cap.height > 0) ? cap : nil
    }

    /// Backing pixel dimensions of the current 0.25x 6-mip `.rgba16Float` Liquid Glass pyramid base, if allocated.
    public var blurQuarterTextureSizePx: (width: Int, height: Int)? {
        zeroKitCompositor.blurMip0SizePx
    }

    /// Detailed metadata for ZeroKit's 6-mip `.rgba16Float` Liquid Glass blur pyramid, if allocated.
    public var glassMipTextureInfo: (width: Int, height: Int, mipCount: Int, pixelFormat: MTLPixelFormat)? {
        guard let sz = zeroKitCompositor.blurMip0SizePx, zeroKitCompositor.glassMipLevelCount > 0 else {
            return nil
        }
        return (sz.width, sz.height, zeroKitCompositor.glassMipLevelCount, .rgba16Float)
    }

    /// Exact pixel dimensions of the lazily allocated 1/8-res `R8Unorm` content cloud mask, if allocated.
    public var contentCloudMaskSizePx: (width: Int, height: Int)? {
        zeroKitExtension.contentCloudMaskSizePx
    }

    /// Count of Living Atmospheric Backdrop (`contoursFragment`) renders executed (20 Hz throttled / 1x static).
    public var contoursPassRenderCount: UInt64 {
        UInt64(zeroKitExtension.backdropShaderRenderCount)
    }

    private let displayP3ColorSpace: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    private var lastPresentedHostTime: CFTimeInterval = 0

    // MARK: - Lifecycle & Idle Memory Reclaim

    /// Call once per frame on macOS & iOS before building geometry so glyph atlases
    /// wake cleanly from idle `.volatile` state and retire stale pages.
    public func beginFrame() {
        atlas.beginFrame()
        zeroKitCompositor.atlas.beginFrame()
    }

    /// Releases oversized 256px-bucketed offscreen targets after a window shrinks significantly (>512px)
    /// once live resizing settles, reclaiming unneeded VRAM without thrashing mid-drag.
    public func trimOversizedTargets(currentPxW: Int, currentPxH: Int) {
        zeroKitExtension.trimOversizedTargets(currentPxW: currentPxW, currentPxH: currentPxH)
        zeroKitCompositor.trimOversizedTargets(currentPxW: currentPxW, currentPxH: currentPxH)
    }

    /// Reclaims idle GPU VRAM & allocator heap (~1.5s after 0 Hz display-link suspension, or on
    /// window hide / occlusion / miniaturize / iOS background): marks transient offscreen targets
    /// and the glyph atlas `.volatile` strictly AFTER all in-flight GPU command buffers complete,
    /// and nudges `malloc_zone_pressure_relief`.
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
        zeroKitContext.releaseFrameResources()
        lastZeroKitScene = nil
        lastPreparedSceneID = 0
        lastPreparedSceneViewportPx = (0, 0)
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
        releasePendingZeroKitScene()
        offscreenTargetsVolatile = true
        atlas.setIdlePurgeable(true)
        zeroKitExtension.enterIdleMemoryReclaim()
        if didUseZeroKitOffscreenCapture {
            // Release cached offscreen capture target when idle so ~32 MiB isn't pinned after capture.
            zeroKitCompositor.releaseOffscreenTargets()
            didUseZeroKitOffscreenCapture = false
        }
        zeroKitCompositor.enterIdleMemoryReclaim()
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
        offscreenTargetsVolatile = false
        let atlasPurged = atlas.setIdlePurgeable(false)
        let zkPurged = zeroKitCompositor.wakeFromIdleMemoryReclaim()
        return atlasPurged || zkPurged
    }

    /// Returns ZeroKit's shared FIFO `MTLCommandQueue` for `device` (falling back to `device.makeCommandQueue()`),
    /// ensuring Chromium OSR blits, SwiftUI preview blits, and `ZeroKitCore.Compositor`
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
        zeroKitCompositor.atlas.symbolRasterizer = Self.adaptSymbolRasterizer(rasterizer)
    }

    public init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue? = nil,
        webProvider: WebTextureProvider,
        terminalProvider: TerminalSurfaceProvider,
        appWindowProvider: AppWindowTextureProvider? = nil,
        swiftuiProvider: SwiftUIPreviewTextureProvider? = nil
    ) throws {
        self.device = device
        self.pipelines = try MetalPipelineLibrary.shared(for: device)
        let zkComp = try ZeroKitCore.Compositor(device: device, symbolRasterizer: nil)
        let zkExt = try SuperspaceCompositorExtension(pipelines: self.pipelines)
        let zkCtx = ZeroKitCore.RenderContext(atlas: zkComp.atlas)
        zkCtx.theme = SuperspaceZeroKitTheme.obsidianOpal

        if let injectedQueue = commandQueue, injectedQueue !== zkComp.commandQueue {
            throw NSError(
                domain: "MetalRenderer",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "Injected MTLCommandQueue must match MetalRenderer.preferredCommandQueue(for: device) for FIFO GPU serialization"]
            )
        }
        self.zeroKitCompositor = zkComp
        self.zeroKitExtension = zkExt
        self.zeroKitContext = zkCtx
        self.commandQueue = zkComp.commandQueue
        self.atlas = CoreTextAtlas(device: device)
        self.webProvider = webProvider
        self.terminalProvider = terminalProvider
        self.appWindowProvider = appWindowProvider
        self.swiftuiProvider = swiftuiProvider
        self.imageCache = ChatImageTextureCache(device: device)
        self.selection.chatVirtualizer = self.chatVirtualizer
        self.ctx = RenderContext(atlas: self.atlas, selection: self.selection)

        zkExt.attach(to: zkComp)
        zkComp.onGpuCompleted = { [weak self] gpuMs in
            guard let self else { return }
            self.zeroKitTimingLock.lock()
            let slot = self.pendingZeroKitCompletionSlots.first
            self.zeroKitTimingLock.unlock()
            let valid = (gpuMs > 0 && gpuMs.isFinite)
            if let slot {
                slot.complete(gpuMs: gpuMs, valid: valid, recordGpuMetric: true)
            }
        }
        self.atlas.onSymbolRasterizerChanged = { [weak self] rasterizer in
            self?.syncZeroKitSymbolRasterizer(rasterizer)
        }
    }

    // MARK: - Phase 1: Pure CPU Scene Preparation (`Store -> SceneBuilder -> RenderScene`)

    /// Builds the complete immutable `RenderScene` and populates `ZeroKitCore.RenderContext` draw lists.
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
        _ = wakeFromIdleMemoryReclaim()
        atlas.beginFrame()
        atlas.resetIfNearlyFull()
        zeroKitCompositor.atlas.beginFrame()

        ctx.clearFrameLists()
        releasePendingZeroKitScene()
        let atlasResetBefore = atlas.resetCount
        let zkAtlasResetBefore = zeroKitCompositor.atlas.resetCount
        let effectiveAppWindowProvider = appWindowProvider ?? self.appWindowProvider

        func beginZKFrame() {
            let safeW = max(4, windowW)
            let safeH = max(4, windowH)
            let safeScale = max(1.0, scale)
            zeroKitContext.theme = SuperspaceZeroKitTheme.obsidianOpal
            zeroKitContext.beginFrame(
                viewportPt: CGSize(width: CGFloat(safeW), height: CGFloat(safeH)),
                scale: safeScale,
                isLightMode: Float(clamp01(state.themeSpring.position)) > 0.5,
                time: Float(state.elapsedTime),
                reduceMotion: state.reduceMotionEnabled
            )
            zeroKitContext.skipDefaultBackdrop = true
            ctx.zeroKitContext = zeroKitContext
            ctx.zeroKitViewportPx = SIMD2<Float>(safeW * safeScale, safeH * safeScale)
            ctx.zeroKitOrbTextureAllocator = { [weak ext = zeroKitExtension] slot, wPx, hPx in
                ext?.allocateOrbSpriteTexture(slot: slot, widthPx: wPx, heightPx: hPx)
            }
        }

        beginZKFrame()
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
        if atlas.resetCount != atlasResetBefore || zeroKitCompositor.atlas.resetCount != zkAtlasResetBefore {
            ctx.clearFrameLists()
            beginZKFrame()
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

        nextPreparedSceneID &+= 1
        if nextPreparedSceneID == 0 { nextPreparedSceneID = 1 }
        scene.sceneID = nextPreparedSceneID

        finalizeZeroKitMirrorScene(
            zk: zeroKitContext,
            ext: zeroKitExtension,
            scene: scene,
            windowW: windowW
        )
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
                // preserving exact Pass-0 painter order during fullscreen expansion over sibling slots.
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

        // External live texture slots (`webSlotGeo`, `appWindowSlotGeo`, `swiftuiSlotGeo`) and procedural
        // `shaderSlotGeo` are drawn strictly at the tail of `hooks.background` (or into `artifactCompositeTex`
        // composited right after `.nativeArtifact` and before `.base`), with `swiftuiProvider?.acquireFrameForGPU`
        // invoked strictly at encode time (never speculatively during `prepareScene`).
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
        lastPreparedSceneID = scene.sceneID
        lastPreparedSceneViewportPx = scene.windowSizePx
        lastZeroKitScene = zk.finishScene()
    }

    /// Returns the prepared `ZeroKitCore.RenderScene` ONLY when its monotonic `sceneID` and pixel
    /// viewport match `(scene.sceneID, widthPx, heightPx)` (allowing ±1px tolerance on onscreen drawables
    /// for fractional-scale rounding parity).
    /// When dimensions differ or a stale/re-encoded real scene is passed, rebuilds full UI geometry via
    /// `prepareScene(..., publishScene: false)` while preserving live layout flags (`isCompactPhoneLayout`).
    /// Minimal synthesis is restricted strictly to genuinely synthetic `RenderScene` inputs constructed
    /// directly without `prepareScene` (`scene.sceneID == 0 && scene.hitRegions.isEmpty`), replaying any
    /// solid rects recorded into `ctx.layerUI[.base]` so synthetic GPU pixel tests exercise real primitives.
    private func resolveZeroKitScene(
        for scene: RenderScene,
        state: WorkspaceState,
        widthPx: Int,
        heightPx: Int,
        appWindowProvider: AppWindowTextureProvider?,
        allowOnePixelRoundingTolerance: Bool
    ) -> ZeroKitCore.RenderScene {
        let dimsMatch: Bool = {
            if allowOnePixelRoundingTolerance {
                return abs(lastPreparedSceneViewportPx.0 - widthPx) <= 1
                    && abs(lastPreparedSceneViewportPx.1 - heightPx) <= 1
            }
            return lastPreparedSceneViewportPx.0 == widthPx
                && lastPreparedSceneViewportPx.1 == heightPx
        }()
        if let prepared = lastZeroKitScene,
           scene.sceneID != 0,
           lastPreparedSceneID == scene.sceneID,
           dimsMatch {
            return prepared
        }

        // Pure synthetic RenderScene constructed directly in headless tests without `prepareScene`.
        if scene.sceneID == 0 && scene.hitRegions.isEmpty {
            zeroKitCompositor.atlas.beginFrame()
            let s = max(1.0, scene.scale)
            let vpW = max(4.0, Float(widthPx) / s)
            let vpH = max(4.0, Float(heightPx) / s)
            zeroKitContext.theme = SuperspaceZeroKitTheme.obsidianOpal
            zeroKitContext.beginFrame(
                viewportPt: CGSize(width: CGFloat(vpW), height: CGFloat(vpH)),
                scale: s,
                isLightMode: scene.lightMode > 0.5,
                time: Float(scene.elapsedTime),
                reduceMotion: false
            )
            zeroKitContext.skipDefaultBackdrop = true
            for inst in ctx.layerUI[RenderLayer.base.rawValue] where abs(inst.params0.z) < 0.25 && inst.params0.w > 0.002 {
                let rectPt = CGRect(
                    x: CGFloat(inst.rect.x / s),
                    y: CGFloat(inst.rect.y / s),
                    width: CGFloat(inst.rect.z / s),
                    height: CGFloat(inst.rect.w / s)
                )
                let radiusPt = inst.params0.x / s
                let borderWidthPt = inst.params0.y / s
                let clipPt: CGRect? = (inst.clipRect.z > 0 && inst.clipRect.w > 0)
                    ? CGRect(
                        x: CGFloat(inst.clipRect.x / s),
                        y: CGFloat(inst.clipRect.y / s),
                        width: CGFloat(inst.clipRect.z / s),
                        height: CGFloat(inst.clipRect.w / s)
                    )
                    : nil
                zeroKitContext.addRect(
                    rectPt,
                    radiusPt: radiusPt,
                    fill: inst.fillColor,
                    border: inst.borderColor,
                    borderWidthPt: borderWidthPt,
                    opacity: inst.params0.w,
                    continuous: radiusPt > 0.5,
                    clipPt: clipPt,
                    layer: .cards
                )
            }
            finalizeZeroKitMirrorScene(zk: zeroKitContext, ext: zeroKitExtension, scene: scene, windowW: vpW)
            return lastZeroKitScene!
        }

        // Dimension override or re-encode of a real scene: rebuild full UI + glass geometry at exact requested size
        // without clobbering live workspace layout mode flags.
        let savedCompactPhoneLayout = state.isCompactPhoneLayout
        let savedChatVisible = state.isChatVisible
        defer {
            state.isCompactPhoneLayout = savedCompactPhoneLayout
            state.isChatVisible = savedChatVisible
        }
        let s = max(1.0, scene.scale)
        _ = prepareScene(
            state: state,
            windowW: max(4.0, Float(widthPx) / s),
            windowH: max(4.0, Float(heightPx) / s),
            scale: s,
            appWindowProvider: appWindowProvider,
            publishScene: false
        )
        return lastZeroKitScene!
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

    /// Publishes `scene` as the active hit-testing snapshot strictly after GPU presentation succeeds.
    public func commitPresentedScene(_ scene: RenderScene) {
        self.lastScene = scene
        self.lastCommandPaletteRectPt = scene.commandPaletteRectPt
        self.lastSettingsSheetRectPt = scene.settingsSheetRectPt
    }

    // MARK: - Phase 2: Strictly Read-Only GPU Command Encoding (`ZeroKitCore.Compositor`)

    /// Encodes the prepared `RenderScene` into `drawable` via `ZeroKitCore.Compositor`.
    /// Strictly read-only: ZERO writes back to `state`, ZERO resize callbacks fired mid-encode.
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
        _ = wakeFromIdleMemoryReclaim()
        let pxW = max(4, drawable.texture.width)
        let pxH = max(4, drawable.texture.height)
        let zkScene = resolveZeroKitScene(
            for: scene,
            state: state,
            widthPx: pxW,
            heightPx: pxH,
            appWindowProvider: appWindowProvider,
            allowOnePixelRoundingTolerance: true
        )

        // When onscreen PNG capture is requested:
        // 1. Freeze live external texture snapshots (using the resolved scene's `frameParams`) and acquire any
        //    SwiftUI preview lease ONCE with a single shared completion token.
        // 2. Render synchronous capture FIRST (strictly requiring `capStatus == .completed`) and copy BGRA8 bytes
        //    to an in-memory `CGImage` (~0.3ms) BEFORE committing the onscreen drawable on the shared FIFO queue
        //    (avoiding slow CPU PNG encoding between capture and presentation so Chromium's texture pool cannot rotate).
        // 3. Perform CPU PNG encoding AFTER the onscreen command buffer is committed, keeping `lastCaptureSucceeded`
        //    distinct from drawable presentation so `AppWindow` always publishes presented hit-testing/AX state.
        var frozenWebTex: MTLTexture? = nil
        var frozenAppTex: MTLTexture? = nil
        var frozenSwiftUIFrame: (expectedKey: String, texture: MTLTexture, token: GPUCompletionRetainedToken)? = nil
        var pendingCaptureImage: CGImage? = nil

        if captureToPNGPath != nil {
            lastCaptureSucceeded = true
            frozenWebTex = webProvider.latestTexture
            frozenAppTex = (appWindowProvider ?? self.appWindowProvider)?.latestTexture
            if let swGeo = zeroKitExtension.frameParams.swiftuiSlotGeo,
               swGeo.opacity > 0.01,
               let expectedKey = zeroKitExtension.frameParams.swiftuiExpectedRunKey,
               let acquired = self.swiftuiProvider?.acquireFrameForGPU(expectedRunKey: expectedKey) {
                frozenSwiftUIFrame = (expectedKey, acquired.texture, GPUCompletionRetainedToken(acquired.onGPUComplete))
            }

            zeroKitExtension.webTextureProvider = { frozenWebTex }
            zeroKitExtension.appWindowTextureProvider = { frozenAppTex }
            zeroKitExtension.swiftuiFrameAcquirer = { requestedKey in
                guard let frozen = frozenSwiftUIFrame, frozen.expectedKey == requestedKey else { return nil }
                let token = frozen.token
                return (frozen.texture, { _ = token })
            }
            zeroKitExtension.forceBackdropRefresh = true
            let capResult = zeroKitCompositor.encodeOffscreenTexture(scene: zkScene, widthPx: pxW, heightPx: pxH)
            let capStatus = zeroKitExtension.lastEncodedCommandBuffer?.status
            zeroKitExtension.forceBackdropRefresh = false
            clearZeroKitEncodeProviders(ext: zeroKitExtension, wasSubmitted: capResult != nil)

            if capStatus == .completed,
               let capTex = capResult?.texture,
               let img = makeDisplayP3CGImage(from: capTex) {
                pendingCaptureImage = img
            } else {
                lastCaptureSucceeded = false
            }
        }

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
            completionLease.retainCompositor(zeroKitCompositor)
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

        if captureToPNGPath != nil {
            zeroKitExtension.webTextureProvider = { frozenWebTex }
            zeroKitExtension.appWindowTextureProvider = { frozenAppTex }
            zeroKitExtension.swiftuiFrameAcquirer = { requestedKey in
                guard let frozen = frozenSwiftUIFrame, frozen.expectedKey == requestedKey else { return nil }
                let token = frozen.token
                return (frozen.texture, { _ = token })
            }
        } else {
            bindZeroKitEncodeProviders(ext: zeroKitExtension, appWindowProvider: appWindowProvider)
        }
        let metrics = zeroKitCompositor.encode(
            scene: zkScene,
            drawable: drawable,
            presentsWithTransaction: presentsWithTransaction,
            drawableWaitMs: drawableWaitMs,
            expectedVsyncMs: expectedVsyncMs,
            isIdleFinalFrame: isIdleFinalFrame
        )
        clearZeroKitEncodeProviders(ext: zeroKitExtension, wasSubmitted: metrics.wasSubmitted)

        if !metrics.wasSubmitted {
            completionSlot?.cancelBeforeSubmission()
            completionLease?.releaseRetainedCompositor()
        }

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
            cachedTexSize = (pxW, pxH)
            zeroKitEncodedFrameCount += 1
        }

        releasePendingZeroKitScene()

        if let outPath = captureToPNGPath {
            if let img = pendingCaptureImage {
                lastCaptureSucceeded = Self.saveCGImageToPNG(img, path: outPath)
            } else {
                lastCaptureSucceeded = false
            }
        }
        return metrics.wasSubmitted
    }

    /// Unified offscreen ZeroKit encode returning a Display P3 `CGImage` + exact `PerfMetrics`
    /// (including actual `blurPyramidPasses` from ZeroKit's frame graph and strict `.completed` verification).
    private func runZeroKitOffscreenEncode(
        scene: RenderScene,
        state: WorkspaceState,
        widthPx: Int?,
        heightPx: Int?,
        captureToPNGPath: String?,
        appWindowProvider: AppWindowTextureProvider?,
        forceContoursRefresh: Bool
    ) -> (image: CGImage, gpuMs: Double)? {
        _ = wakeFromIdleMemoryReclaim()
        let pxW = max(4, widthPx ?? scene.windowSizePx.width)
        let pxH = max(4, heightPx ?? scene.windowSizePx.height)
        let zkScene = resolveZeroKitScene(
            for: scene,
            state: state,
            widthPx: pxW,
            heightPx: pxH,
            appWindowProvider: appWindowProvider,
            allowOnePixelRoundingTolerance: (widthPx == nil && heightPx == nil)
        )

        bindZeroKitEncodeProviders(ext: zeroKitExtension, appWindowProvider: appWindowProvider)
        zeroKitExtension.forceBackdropRefresh = forceContoursRefresh
        var didSubmit = false
        defer {
            zeroKitExtension.forceBackdropRefresh = false
            clearZeroKitEncodeProviders(ext: zeroKitExtension, wasSubmitted: didSubmit)
            releasePendingZeroKitScene()
        }

        do {
            let (img, metrics) = try zeroKitCompositor.encodeOffscreen(scene: zkScene)
            didSubmit = true
            didUseZeroKitOffscreenCapture = true
            let cmdStatus = zeroKitExtension.lastEncodedCommandBuffer?.status
            if cmdStatus != .completed {
                lastOffscreenGpuMs = 0.0
                return nil
            }
            lastOffscreenGpuMs = metrics.gpuExecMs
            lastBlurPyramidPassCount = metrics.blurPyramidPasses
            lastGlassPyramidValid = metrics.blurPyramidPasses > 0
            cachedTexSize = (img.width, img.height)
            zeroKitEncodedFrameCount += 1
            if let outPath = captureToPNGPath {
                guard Self.saveCGImageToPNG(img, path: outPath) else {
                    return nil
                }
            }
            return (img, metrics.gpuExecMs)
        } catch {
            lastOffscreenGpuMs = 0.0
            return nil
        }
    }

    /// Uploads a BGRA8 Display P3 `CGImage` produced by `ZeroKitCore.Compositor.encodeOffscreen`
    /// into a CPU-readable `.shared` `.bgra8Unorm` `MTLTexture` without color conversion.
    private func makeSharedBGRA8Texture(from cgImage: CGImage) -> MTLTexture? {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0,
              let cfData = cgImage.dataProvider?.data,
              let bytes = CFDataGetBytePtr(cfData) else {
            return nil
        }
        let bpr = cgImage.bytesPerRow
        guard CFDataGetLength(cfData) >= bpr * h else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: w,
            height: h,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, w, h),
            mipmapLevel: 0,
            withBytes: bytes,
            bytesPerRow: bpr
        )
        return tex
    }

    /// Encodes the prepared `RenderScene` strictly offscreen via `ZeroKitCore.Compositor`
    /// returning a `.shared` BGRA8 `MTLTexture` (for captures, demo recording, or headless tests).
    /// Returns `nil` if encoding fails, GPU command buffer errors, or an explicit PNG write fails.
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
        guard let result = runZeroKitOffscreenEncode(
            scene: scene,
            state: state,
            widthPx: widthPx,
            heightPx: heightPx,
            captureToPNGPath: captureToPNGPath,
            appWindowProvider: appWindowProvider,
            forceContoursRefresh: forceContoursRefresh
        ) else {
            return nil
        }
        return makeSharedBGRA8Texture(from: result.image)
    }

    // MARK: - Convenience Harness Entrypoints (Delegate to prepareScene + encode)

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
        runZeroKitOffscreenEncode(
            scene: scene,
            state: state,
            widthPx: widthPx,
            heightPx: heightPx,
            captureToPNGPath: captureToPNGPath,
            appWindowProvider: appWindowProvider,
            forceContoursRefresh: forceContoursRefresh
        )
    }
}
