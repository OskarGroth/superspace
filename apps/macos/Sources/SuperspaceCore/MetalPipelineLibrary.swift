import Darwin
import Foundation
import Metal
import QuartzCore
import simd

// MARK: - Shared UI Pass Uniforms (40-byte Swift/MSL Parity)

public struct UIPassUniformsGPU: Sendable {
    public var resolution: SIMD2<Float>
    public var blurUVScale: SIMD2<Float>
    public var sceneUVScale: SIMD2<Float>
    public var blurMaxUV: SIMD2<Float>
    public var sceneMaxUV: SIMD2<Float>

    public init(
        resolution: SIMD2<Float>,
        blurUVScale: SIMD2<Float> = SIMD2<Float>(1.0, 1.0),
        sceneUVScale: SIMD2<Float> = SIMD2<Float>(1.0, 1.0),
        blurMaxUV: SIMD2<Float> = SIMD2<Float>(1.0, 1.0),
        sceneMaxUV: SIMD2<Float> = SIMD2<Float>(1.0, 1.0)
    ) {
        self.resolution = resolution
        self.blurUVScale = blurUVScale
        self.sceneUVScale = sceneUVScale
        self.blurMaxUV = blurMaxUV
        self.sceneMaxUV = sceneMaxUV
    }
}

public struct TextPassUniformsGPU: Sendable {
    public var resolution: SIMD2<Float>
    public var isR8Page: Float
    public var vibrancyMode: Float

    public init(resolution: SIMD2<Float>, isR8Page: Float = 1.0, vibrancyMode: Float = 0.0) {
        self.resolution = resolution
        self.isR8Page = isR8Page
        self.vibrancyMode = vibrancyMode
    }
}

public struct ScrollEdgePocketUniformsGPU: Sendable {
    public var resolution: SIMD2<Float>
    public var uvScale: SIMD2<Float>
    public var boundsX: SIMD2<Float>
    public var cutoffPt: Float
    public var maskSigmaPt: Float
    public var backingScale: Float
    public var intensity: Float
    public var isLightMode: Float
    public var topYPt: Float
    public var edgeFeatherPx: Float
    public var pad0: Float
    public var tintColor: SIMD4<Float>

    public init(
        resolution: SIMD2<Float>,
        uvScale: SIMD2<Float>,
        boundsX: SIMD2<Float>,
        cutoffPt: Float,
        maskSigmaPt: Float,
        backingScale: Float,
        intensity: Float,
        isLightMode: Float,
        topYPt: Float = 0.0,
        edgeFeatherPx: Float = 0.0,
        tintColor: SIMD4<Float>
    ) {
        self.resolution = resolution
        self.uvScale = uvScale
        self.boundsX = boundsX
        self.cutoffPt = cutoffPt
        self.maskSigmaPt = maskSigmaPt
        self.backingScale = backingScale
        self.intensity = intensity
        self.isLightMode = isLightMode
        self.topYPt = topYPt
        self.edgeFeatherPx = edgeFeatherPx
        self.pad0 = 0.0
        self.tintColor = tintColor
    }
}

// MARK: - Zero-Allocation 128-Frame Compositor Timing Ring

public struct FrameTimingSample: Sendable {
    public var generation: UInt64 = 0
    public var cpuMs: Double = 0
    public var gpuMs: Double = 0
    public var drawableWaitMs: Double = 0
    public var presentedIntervalMs: Double = 0
    public var dropped: Bool = false

    public init(
        generation: UInt64 = 0,
        cpuMs: Double = 0,
        gpuMs: Double = 0,
        drawableWaitMs: Double = 0,
        presentedIntervalMs: Double = 0,
        dropped: Bool = false
    ) {
        self.generation = generation
        self.cpuMs = cpuMs
        self.gpuMs = gpuMs
        self.drawableWaitMs = drawableWaitMs
        self.presentedIntervalMs = presentedIntervalMs
        self.dropped = dropped
    }
}

public struct FrameTimingSlotToken: Equatable, Sendable {
    public let slotIndex: Int
    public let generation: UInt64
}

public struct FrameTimingSummary: Sendable {
    public var sampleCount: Int = 0
    public var p50PresentedMs: Double = 0
    public var p95PresentedMs: Double = 0
    public var p99PresentedMs: Double = 0
    public var maxDrawableWaitMs: Double = 0
    public var droppedFrames: Int = 0

    public init() {}
}

/// Zero-allocation 128-frame rolling ring buffer tracking real `CAMetalDrawable.presentedTime`
/// cadence, `nextDrawable()` wait stalls, CPU encode time, and GPU execution time without
/// per-frame `DispatchQueue.main.async` wakeups.
public final class FrameTimingRing: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [FrameTimingSample]
    private var writeIndex: Int = 0
    private var count: Int = 0
    private var nextGeneration: UInt64 = 1
    private var minValidGeneration: UInt64 = 1
    private var lastPresentedTime: CFTimeInterval = 0
    private var lastMonotonicWatermark: CFTimeInterval = 0
    private var totalDropped: Int = 0

    // Double-buffered producer/consumer queues swapped under lock (zero heap allocation inside NSLock).
    private var producerPresentedIntervalsMs: [Double] = []
    private var consumerPresentedIntervalsMs: [Double] = []
    private var producerGpuTimesMs: [Double] = []
    private var consumerGpuTimesMs: [Double] = []

    public init(capacity: Int = 128) {
        let cap = max(16, capacity)
        self.samples = Array(repeating: FrameTimingSample(), count: cap)
        self.producerPresentedIntervalsMs.reserveCapacity(64)
        self.consumerPresentedIntervalsMs.reserveCapacity(64)
        self.producerGpuTimesMs.reserveCapacity(64)
        self.consumerGpuTimesMs.reserveCapacity(64)
    }

    /// Reserves and clears a fresh generation-tagged slot BEFORE committing a Metal command buffer.
    /// Capture the returned token in `addPresentedHandler` and `addCompletedHandler` so async callbacks
    /// always update their originating frame slot even across overlapping in-flight frames.
    @discardableResult
    public func beginFrameSlot(cpuMs: Double = 0, drawableWaitMs: Double = 0) -> FrameTimingSlotToken {
        lock.lock()
        let idx = writeIndex
        let gen = nextGeneration
        nextGeneration &+= 1
        samples[idx] = FrameTimingSample(
            generation: gen,
            cpuMs: cpuMs,
            gpuMs: 0,
            drawableWaitMs: drawableWaitMs,
            presentedIntervalMs: 0,
            dropped: false
        )
        writeIndex = (writeIndex + 1) % samples.count
        if count < samples.count { count += 1 }
        lock.unlock()
        return FrameTimingSlotToken(slotIndex: idx, generation: gen)
    }

    public func updateSubmissionCpuMs(token: FrameTimingSlotToken, cpuMs: Double) {
        lock.lock()
        if token.slotIndex < samples.count && samples[token.slotIndex].generation == token.generation {
            samples[token.slotIndex].cpuMs = cpuMs
        }
        lock.unlock()
    }

    /// Convenience helper for synchronous callers / unit tests.
    @discardableResult
    public func recordSubmission(cpuMs: Double, gpuMs: Double, drawableWaitMs: Double) -> FrameTimingSlotToken {
        let token = beginFrameSlot(cpuMs: cpuMs, drawableWaitMs: drawableWaitMs)
        if gpuMs > 0 {
            lock.lock()
            if samples[token.slotIndex].generation == token.generation {
                samples[token.slotIndex].gpuMs = gpuMs
            }
            lock.unlock()
        }
        return token
    }

    public func recordCompletedGpu(token: FrameTimingSlotToken? = nil, gpuMs: Double) {
        guard gpuMs.isFinite && gpuMs > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if let token {
            guard token.generation >= minValidGeneration,
                  token.slotIndex < samples.count,
                  samples[token.slotIndex].generation == token.generation else {
                return
            }
            samples[token.slotIndex].gpuMs = gpuMs
        } else if count > 0 {
            let prevIdx = (writeIndex + samples.count - 1) % samples.count
            samples[prevIdx].gpuMs = gpuMs
        }
        if producerGpuTimesMs.count < 128 {
            producerGpuTimesMs.append(gpuMs)
        }
    }

    /// Records a monotonic presentation timestamp onto the exact generation-checked submission slot
    /// (ZeroKit v1.0.0 missed-refresh-interval accounting: finite/monotonic guards, stale-token rejection
    /// before mutating `lastPresentedTime`, and `floor(dt / vsync - 0.5)` saturating drop accumulation).
    public func recordPresented(
        token: FrameTimingSlotToken? = nil,
        time: CFTimeInterval,
        expectedVsyncMs: Double = 8.333,
        isIdleFinalFrame: Bool = false
    ) {
        guard time.isFinite && time > 0 else { return }
        let safeVsync = (expectedVsyncMs.isFinite && expectedVsyncMs >= 1.0) ? expectedVsyncMs : 8.333
        lock.lock()
        defer { lock.unlock() }

        // Reject stale/post-reset/pre-idle tokens BEFORE mutating `lastPresentedTime` or `totalDropped`.
        let targetIdx: Int?
        if let token {
            guard token.generation >= minValidGeneration,
                  token.slotIndex < samples.count,
                  samples[token.slotIndex].generation == token.generation else {
                return
            }
            targetIdx = token.slotIndex
        } else if count > 0 {
            targetIdx = (writeIndex + samples.count - 1) % samples.count
        } else {
            targetIdx = nil
        }

        // Preserve strict monotonicity across baseline resets so a delayed older callback arriving
        // after an idle-final frame or suspension reset can never re-establish an obsolete baseline!
        if lastMonotonicWatermark > 0 && time <= lastMonotonicWatermark {
            return
        }

        if lastPresentedTime > 0 {
            let deltaMs = (time - lastPresentedTime) * 1000.0
            if deltaMs.isFinite && deltaMs > 0.5 {
                let missed: Int
                if deltaMs >= (safeVsync * 1.5 - 1e-6) {
                    let rawMissed = floor((deltaMs / safeVsync) - 0.5 + 1e-9)
                    if rawMissed.isFinite && rawMissed >= 1.0 {
                        missed = Int(min(100_000.0, rawMissed))
                    } else {
                        missed = 1
                    }
                } else {
                    missed = 0
                }
                if let idx = targetIdx {
                    samples[idx].presentedIntervalMs = deltaMs
                    samples[idx].dropped = (missed > 0)
                }
                if missed > 0 {
                    totalDropped = min(Int.max - missed, totalDropped) + missed
                }
                if deltaMs < 250.0 && producerPresentedIntervalsMs.count < 128 {
                    producerPresentedIntervalsMs.append(deltaMs)
                }
            }
        }
        lastMonotonicWatermark = max(lastMonotonicWatermark, time)
        // On an intentional final frame before 0 Hz idle suspension, clear baseline and advance
        // `minValidGeneration` past this frame so delayed older callbacks cannot restore a stale baseline!
        if isIdleFinalFrame {
            lastPresentedTime = 0
            if let token {
                minValidGeneration = max(minValidGeneration, token.generation &+ 1)
            } else {
                minValidGeneration = max(minValidGeneration, nextGeneration)
            }
        } else {
            lastPresentedTime = time
        }
    }

    public func resetPresentedBaseline() {
        lock.lock()
        lastPresentedTime = 0
        minValidGeneration = max(minValidGeneration, nextGeneration)
        lock.unlock()
    }

    /// Clears rolling samples, presentation baseline, and drop counters cleanly (e.g. at benchmark phase boundaries).
    public func reset() {
        lock.lock()
        for i in 0..<samples.count {
            samples[i] = FrameTimingSample()
        }
        writeIndex = 0
        count = 0
        lastPresentedTime = 0
        lastMonotonicWatermark = 0
        totalDropped = 0
        minValidGeneration = max(minValidGeneration, nextGeneration)
        producerPresentedIntervalsMs.removeAll(keepingCapacity: true)
        producerGpuTimesMs.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Drains newly recorded presentation intervals and GPU execution times onto the caller's thread
    /// by swapping pre-allocated producer/consumer buffers (zero heap allocation under `NSLock`).
    public func drainPendingMetrics(
        onInterval: (Double) -> Void,
        onGpuTime: (Double) -> Void
    ) {
        consumerPresentedIntervalsMs.removeAll(keepingCapacity: true)
        consumerGpuTimesMs.removeAll(keepingCapacity: true)
        lock.lock()
        if !producerPresentedIntervalsMs.isEmpty {
            swap(&producerPresentedIntervalsMs, &consumerPresentedIntervalsMs)
        }
        if !producerGpuTimesMs.isEmpty {
            swap(&producerGpuTimesMs, &consumerGpuTimesMs)
        }
        lock.unlock()

        for ms in consumerPresentedIntervalsMs {
            onInterval(ms)
        }
        for ms in consumerGpuTimesMs {
            onGpuTime(ms)
        }
    }

    /// Convenience array-returning drain (used by tests & inspect snapshots).
    public func drainPendingMetrics() -> (presentedIntervalsMs: [Double], gpuTimesMs: [Double]) {
        var intervals: [Double] = []
        var gpus: [Double] = []
        drainPendingMetrics(
            onInterval: { intervals.append($0) },
            onGpuTime: { gpus.append($0) }
        )
        return (intervals, gpus)
    }

    public func summary() -> FrameTimingSummary {
        lock.lock()
        let n = count
        let snapshot = Array(samples.prefix(n))
        let drops = totalDropped
        lock.unlock()

        var out = FrameTimingSummary()
        out.sampleCount = n
        out.droppedFrames = drops
        guard n > 0 else { return out }

        var intervals: [Double] = []
        intervals.reserveCapacity(n)
        var maxWait: Double = 0
        for s in snapshot {
            if s.drawableWaitMs > maxWait { maxWait = s.drawableWaitMs }
            if s.presentedIntervalMs > 0.5 { intervals.append(s.presentedIntervalMs) }
        }
        out.maxDrawableWaitMs = maxWait
        if !intervals.isEmpty {
            intervals.sort()
            func pct(_ p: Double) -> Double {
                let i = min(intervals.count - 1, max(0, Int((Double(intervals.count - 1) * p).rounded())))
                return intervals[i]
            }
            out.p50PresentedMs = pct(0.50)
            out.p95PresentedMs = pct(0.95)
            out.p99PresentedMs = pct(0.99)
        }
        return out
    }
}

// MARK: - Shared Device-Keyed Metal Pipeline Library (Embedded .metallib + Lazy PSOs + MTLBinaryArchive)

private final class PipelineLibraryCacheBox: @unchecked Sendable {
    private let lock = NSLock()
    private var byDeviceID: [UInt64: MetalPipelineLibrary] = [:]

    func getOrCreate(for device: MTLDevice, builder: () throws -> MetalPipelineLibrary) throws -> MetalPipelineLibrary {
        lock.lock()
        defer { lock.unlock() }
        if let existing = byDeviceID[device.registryID] {
            return existing
        }
        let created = try builder()
        byDeviceID[device.registryID] = created
        return created
    }
}

/// Device-keyed singleton sharing the precompiled Metal library, lazily created `MTLRenderPipelineState`s,
/// and disk-cached `MTLBinaryArchive` across `MetalRenderer` and `DesktopInkOverlayWindow`.
public final class MetalPipelineLibrary: @unchecked Sendable {
    private static let sharedCache = PipelineLibraryCacheBox()

    public let device: MTLDevice
    public let precompiledMetallibLoaded: Bool
    public let psoArchiveLoadedFromDisk: Bool

    private let psoLock = NSLock()
    private var activeLibrary: MTLLibrary
    private var usingPrecompiledLibrary: Bool
    private var loadedArchive: MTLBinaryArchive?
    private let archiveURL: URL?
    private let archiveQueue = DispatchQueue(label: "dev.superspace.pso-archive", qos: .utility)
    private var archiveSaveScheduled = false
    private var pipelinesByKey: [String: MTLRenderPipelineState] = [:]
    private var compiledDescriptors: [String: MTLRenderPipelineDescriptor] = [:]

    public var compiledPipelineCount: Int {
        psoLock.lock()
        defer { psoLock.unlock() }
        return pipelinesByKey.count
    }

    public var contoursPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "contours", vertex: "fullscreenVertex", fragment: "contoursFragment", blending: false)
    }
    public var artifactPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "artifact", vertex: "artifactVertex", fragment: "artifactSceneFragment", blending: true)
    }

    /// Returns a lazily-compiled, binary-archive-cached pipeline state for the requested shader functions
    /// and target pixel format (`.bgra8Unorm` SDR or `.rgba16Float` XDR/EDR) for ZeroKit `CompositorRenderHooks`.
    /// Set `constantAlphaBlend = true` to modulate opaque fragment output via `MTLRenderCommandEncoder.setBlendColor(alpha:)`.
    public func pipeline(
        vertex: String,
        fragment: String,
        pixelFormat: MTLPixelFormat,
        blending: Bool = false,
        constantAlphaBlend: Bool = false
    ) -> MTLRenderPipelineState {
        let preset: BlendPreset = constantAlphaBlend ? .constantAlpha : .standard
        let effectiveBlending = blending || constantAlphaBlend
        let key = "\(vertex):\(fragment):fmt\(pixelFormat.rawValue):b\(effectiveBlending ? 1 : 0):ca\(constantAlphaBlend ? 1 : 0)"
        return lazyPipeline(
            key: key,
            vertex: vertex,
            fragment: fragment,
            pixelFormat: pixelFormat,
            blending: effectiveBlending,
            blendPreset: preset
        )
    }
    public var artifactTexturePipeline: MTLRenderPipelineState {
        lazyPipeline(key: "artifactTexture", vertex: "artifactVertex", fragment: "artifactTextureFragment", blending: true)
    }
    public var kawaseDownPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "kawaseDown", vertex: "fullscreenVertex", fragment: "kawaseDownFragment", blending: false)
    }
    public var kawaseUpPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "kawaseUp", vertex: "fullscreenVertex", fragment: "kawaseUpFragment", blending: false)
    }
    public var appleBlurCopyPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "appleBlurCopy", vertex: "fullscreenVertex", fragment: "appleBlurCopyFragment", pixelFormat: .rgba16Float, blending: false)
    }
    public var appleBlurDownsamplePipeline: MTLRenderPipelineState {
        lazyPipeline(key: "appleBlurDownsample", vertex: "fullscreenVertex", fragment: "appleBlurDownsampleFragment", pixelFormat: .rgba16Float, blending: false)
    }
    public var scrollEdgePocketPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "scrollEdgePocket", vertex: "fullscreenVertex", fragment: "scrollEdgePocketFragment", blending: true)
    }
    public var cloudMaskRegionPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "cloudMaskRegion", vertex: "cloudMaskRegionVertex", fragment: "cloudMaskRegionFragment", pixelFormat: .r8Unorm, blending: true, maxBlend: true)
    }
    public var cloudMaskBlurPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "cloudMaskBlur", vertex: "fullscreenVertex", fragment: "cloudMaskBlurFragment", pixelFormat: .r8Unorm, blending: false)
    }
    public var contentCloudCompositePipeline: MTLRenderPipelineState {
        lazyPipeline(key: "contentCloudComposite", vertex: "fullscreenVertex", fragment: "contentCloudCompositeFragment", blending: true)
    }
    public var blitPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "blit", vertex: "fullscreenVertex", fragment: "blitSceneFragment", blending: true)
    }
    public var uiPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "ui", vertex: "uiSurfaceVertex", fragment: "uiSurfaceFragment", blending: true)
    }
    /// Lean specialized zero-texture PSO for Mode 0 solid/translucent/border UI batches (ZeroKit v0.4.0).
    public var uiSolidPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "uiSolid", vertex: "uiSurfaceVertex", fragment: "uiSolidFragment", blending: true)
    }
    public var textPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "text", vertex: "textVertex", fragment: "textFragment", blending: true)
    }
    public var textVibrantLighterPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "textVibrantLighter", vertex: "textVertex", fragment: "textFragment", blending: true, blendPreset: .plusLighter)
    }
    public var textVibrantDarkerPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "textVibrantDarker", vertex: "textVertex", fragment: "textFragment", blending: true, blendPreset: .plusDarker)
    }
    public var inkRibbonPipeline: MTLRenderPipelineState {
        lazyPipeline(key: "inkRibbon", vertex: "ink_ribbon_vertex", fragment: "ink_ribbon_fragment", blending: true, premultipliedBlend: true)
    }

    public static func shared(for device: MTLDevice) throws -> MetalPipelineLibrary {
        try sharedCache.getOrCreate(for: device) {
            try MetalPipelineLibrary(device: device)
        }
    }

    /// Creates an isolated non-cached instance (useful for unit tests verifying lazy PSO allocation).
    public static func makeIsolatedForTesting(device: MTLDevice) throws -> MetalPipelineLibrary {
        try MetalPipelineLibrary(device: device)
    }

    private static func compileRuntimeLibrary(device: MTLDevice) throws -> MTLLibrary {
        let compileOpts = MTLCompileOptions()
        // IEEE-safe math so bitwise & finite NaN/Inf guards in .rgba16Float blur passes remain intact (ZeroKit v0.3.0).
        if #available(macOS 15.0, iOS 18.0, *) {
            compileOpts.mathMode = .safe
        } else {
            compileOpts.fastMathEnabled = false
        }
        return try device.makeLibrary(source: MetalShaderSource.source, options: compileOpts)
    }

    private init(device: MTLDevice) throws {
        self.device = device
        let srcHash = Self.shaderSourceFNV64()

        // Prefer embedded FNV-1a-verified precompiled `.metallib` (0 runtime MSL compiler heap, ~120ms faster cold launch).
        // Never load unverified on-disk `.metallib` files; fall back directly to runtime MSL compilation if `Shaders.swift`
        // was edited without running `compile-metallib.sh`.
        let loadedLib: MTLLibrary
        var usedPrecompiled = false
        if let embedded = SuperspaceCompiledShaders.makeDispatchDataIfCurrent(expectedSourceHash: srcHash),
           let preLib = try? device.makeLibrary(data: embedded) {
            loadedLib = preLib
            usedPrecompiled = true
        } else {
            loadedLib = try Self.compileRuntimeLibrary(device: device)
        }
        self.activeLibrary = loadedLib
        self.usingPrecompiledLibrary = usedPrecompiled
        self.precompiledMetallibLoaded = usedPrecompiled

        // Disk-cached MTLBinaryArchive keyed by (shader source hash, GPU registryID, OS version).
        // Disabled on iOS Simulator because Simulator Metal devices lack a physical slice ID and assert inside serialize(to:).
        #if targetEnvironment(simulator)
        self.archiveURL = nil
        self.loadedArchive = nil
        self.psoArchiveLoadedFromDisk = false
        #else
        let url = Self.psoArchiveURL(for: device, sourceHash: srcHash)
        self.archiveURL = url
        var archive: MTLBinaryArchive? = nil
        if let url, FileManager.default.isReadableFile(atPath: url.path) {
            let bad = MTLBinaryArchiveDescriptor()
            bad.url = url
            archive = try? device.makeBinaryArchive(descriptor: bad)
        }
        self.loadedArchive = archive
        self.psoArchiveLoadedFromDisk = (archive != nil)
        #endif
    }

    private enum BlendPreset {
        case standard
        case plusLighter
        case plusDarker
        case constantAlpha
    }

    private func makeDescriptor(
        library: MTLLibrary,
        vertex: String,
        fragment: String,
        pixelFormat: MTLPixelFormat,
        blending: Bool,
        maxBlend: Bool,
        premultipliedBlend: Bool,
        blendPreset: BlendPreset
    ) -> MTLRenderPipelineDescriptor? {
        guard let vf = library.makeFunction(name: vertex),
              let ff = library.makeFunction(name: fragment) else {
            return nil
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        let att = desc.colorAttachments[0]!
        att.pixelFormat = pixelFormat
        if maxBlend {
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .max
            att.alphaBlendOperation = .max
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .one
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .one
        } else if premultipliedBlend {
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .one
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        } else if blending && blendPreset == .plusLighter {
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .one
            att.sourceAlphaBlendFactor = .zero
            att.destinationAlphaBlendFactor = .one
        } else if blending && blendPreset == .plusDarker {
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .reverseSubtract
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .one
            att.sourceAlphaBlendFactor = .zero
            att.destinationAlphaBlendFactor = .one
        } else if blending && blendPreset == .constantAlpha {
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .blendAlpha
            att.destinationRGBBlendFactor = .oneMinusBlendAlpha
            att.sourceAlphaBlendFactor = .blendAlpha
            att.destinationAlphaBlendFactor = .oneMinusBlendAlpha
        } else if blending {
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        return desc
    }

    private func lazyPipeline(
        key: String,
        vertex: String,
        fragment: String,
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        blending: Bool,
        maxBlend: Bool = false,
        premultipliedBlend: Bool = false,
        blendPreset: BlendPreset = .standard
    ) -> MTLRenderPipelineState {
        psoLock.lock()
        if let existing = pipelinesByKey[key] {
            psoLock.unlock()
            return existing
        }

        // Resolve descriptor from active library; if the precompiled library somehow failed or lacked a symbol,
        // transparently recompile from canonical `MetalShaderSource.source` once and recover.
        var desc = makeDescriptor(
            library: activeLibrary,
            vertex: vertex,
            fragment: fragment,
            pixelFormat: pixelFormat,
            blending: blending,
            maxBlend: maxBlend,
            premultipliedBlend: premultipliedBlend,
            blendPreset: blendPreset
        )
        if desc == nil, usingPrecompiledLibrary, let runtimeLib = try? Self.compileRuntimeLibrary(device: device) {
            activeLibrary = runtimeLib
            usingPrecompiledLibrary = false
            desc = makeDescriptor(
                library: runtimeLib,
                vertex: vertex,
                fragment: fragment,
                pixelFormat: pixelFormat,
                blending: blending,
                maxBlend: maxBlend,
                premultipliedBlend: premultipliedBlend,
                blendPreset: blendPreset
            )
        }
        guard let resolvedDesc = desc else {
            psoLock.unlock()
            preconditionFailure("Superspace missing Metal shader function \(vertex)/\(fragment)")
        }

        var missedArchive = false
        var compiledPSO: MTLRenderPipelineState? = nil
        if let arch = loadedArchive {
            resolvedDesc.binaryArchives = [arch]
            if let cached = try? device.makeRenderPipelineState(descriptor: resolvedDesc, options: [.failOnBinaryArchiveMiss], reflection: nil) {
                compiledPSO = cached
            } else {
                missedArchive = true
                resolvedDesc.binaryArchives = nil
            }
        } else {
            missedArchive = true
        }

        if compiledPSO == nil {
            if let fresh = try? device.makeRenderPipelineState(descriptor: resolvedDesc) {
                compiledPSO = fresh
            } else if usingPrecompiledLibrary,
                      let runtimeLib = try? Self.compileRuntimeLibrary(device: device),
                      let retryDesc = makeDescriptor(
                          library: runtimeLib,
                          vertex: vertex,
                          fragment: fragment,
                          pixelFormat: pixelFormat,
                          blending: blending,
                          maxBlend: maxBlend,
                          premultipliedBlend: premultipliedBlend,
                          blendPreset: blendPreset
                      ),
                      let fresh = try? device.makeRenderPipelineState(descriptor: retryDesc) {
                activeLibrary = runtimeLib
                usingPrecompiledLibrary = false
                compiledPSO = fresh
                if let copyDesc = retryDesc.copy() as? MTLRenderPipelineDescriptor {
                    copyDesc.binaryArchives = nil
                    compiledDescriptors[key] = copyDesc
                }
            }
        }

        guard let pso = compiledPSO else {
            psoLock.unlock()
            preconditionFailure("Superspace failed to build Metal pipeline '\(key)' (\(vertex)/\(fragment))")
        }

        pipelinesByKey[key] = pso
        if compiledDescriptors[key] == nil, let copyDesc = resolvedDesc.copy() as? MTLRenderPipelineDescriptor {
            copyDesc.binaryArchives = nil
            compiledDescriptors[key] = copyDesc
        }

        if missedArchive, let dstURL = archiveURL, !archiveSaveScheduled {
            archiveSaveScheduled = true
            archiveQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.persistArchiveSnapshotOnSerialQueue(to: dstURL)
            }
        }
        psoLock.unlock()
        return pso
    }

    /// Runs strictly on `archiveQueue` (serial): copies descriptors under `psoLock`, builds a fresh
    /// independent `MTLBinaryArchive` snapshot (never mutating a live archive used by readers), writes to a
    /// unique temp file, verifies `rename()` succeeded, and publishes the fresh read-only archive handle.
    private func persistArchiveSnapshotOnSerialQueue(to dstURL: URL) {
        psoLock.lock()
        let descCopies: [MTLRenderPipelineDescriptor] = compiledDescriptors.values.compactMap { pd in
            guard let copy = pd.copy() as? MTLRenderPipelineDescriptor else { return nil }
            copy.binaryArchives = nil
            return copy
        }
        archiveSaveScheduled = false
        psoLock.unlock()

        guard !descCopies.isEmpty else { return }
        let bad = MTLBinaryArchiveDescriptor()
        guard let freshArchive = try? device.makeBinaryArchive(descriptor: bad) else { return }

        var addedAny = false
        for pd in descCopies {
            if (try? freshArchive.addRenderPipelineFunctions(descriptor: pd)) != nil {
                addedAny = true
            }
        }
        guard addedAny else { return }

        let tmpURL = dstURL.appendingPathExtension("tmp.\(getpid()).\(UUID().uuidString)")
        do {
            try freshArchive.serialize(to: tmpURL)
            if rename(tmpURL.path, dstURL.path) == 0 {
                let reloadDesc = MTLBinaryArchiveDescriptor()
                reloadDesc.url = dstURL
                if let reloaded = try? device.makeBinaryArchive(descriptor: reloadDesc) {
                    psoLock.lock()
                    self.loadedArchive = reloaded
                    psoLock.unlock()
                }
            } else {
                try? FileManager.default.removeItem(at: tmpURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    public static func shaderSourceFNV64() -> UInt64 {
        var h: UInt64 = 14695981039346656037
        let prime: UInt64 = 1099511628211
        for b in MetalShaderSource.source.utf8 {
            h ^= UInt64(b)
            h &*= prime
        }
        return h
    }

    private static func psoArchiveURL(for device: MTLDevice, sourceHash: UInt64) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let dir = caches.appendingPathComponent("Superspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var h = sourceHash
        let prime: UInt64 = 1099511628211
        h ^= device.registryID
        h &*= prime
        for b in ProcessInfo.processInfo.operatingSystemVersionString.utf8 {
            h ^= UInt64(b)
            h &*= prime
        }
        return dir.appendingPathComponent(String(format: "pso-%016llx.metallibcache", h))
    }
}
