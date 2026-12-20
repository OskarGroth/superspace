import Darwin
import Foundation
import Metal
import QuartzCore

// MARK: - Zero-Allocation 128-Frame Compositor Timing Ring

public struct FrameTimingSample: Sendable {
    public var cpuMs: Double = 0
    public var gpuMs: Double = 0
    public var drawableWaitMs: Double = 0
    public var presentedIntervalMs: Double = 0
    public var dropped: Bool = false

    public init(
        cpuMs: Double = 0,
        gpuMs: Double = 0,
        drawableWaitMs: Double = 0,
        presentedIntervalMs: Double = 0,
        dropped: Bool = false
    ) {
        self.cpuMs = cpuMs
        self.gpuMs = gpuMs
        self.drawableWaitMs = drawableWaitMs
        self.presentedIntervalMs = presentedIntervalMs
        self.dropped = dropped
    }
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
    private var lastPresentedTime: CFTimeInterval = 0
    private var totalDropped: Int = 0
    private var pendingPresentedIntervalsMs: [Double] = []
    private var pendingGpuTimesMs: [Double] = []

    public init(capacity: Int = 128) {
        let cap = max(16, capacity)
        self.samples = Array(repeating: FrameTimingSample(), count: cap)
        self.pendingPresentedIntervalsMs.reserveCapacity(16)
        self.pendingGpuTimesMs.reserveCapacity(16)
    }

    public func recordSubmission(cpuMs: Double, gpuMs: Double, drawableWaitMs: Double) {
        lock.lock()
        let idx = writeIndex
        samples[idx].cpuMs = cpuMs
        samples[idx].gpuMs = gpuMs
        samples[idx].drawableWaitMs = drawableWaitMs
        writeIndex = (writeIndex + 1) % samples.count
        if count < samples.count { count += 1 }
        lock.unlock()
    }

    public func recordCompletedGpu(gpuMs: Double) {
        guard gpuMs > 0 else { return }
        lock.lock()
        if count > 0 {
            let prevIdx = (writeIndex + samples.count - 1) % samples.count
            samples[prevIdx].gpuMs = gpuMs
        }
        if pendingGpuTimesMs.count < 128 {
            pendingGpuTimesMs.append(gpuMs)
        }
        lock.unlock()
    }

    public func recordPresented(time: CFTimeInterval, expectedVsyncMs: Double = 8.333) {
        guard time > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if lastPresentedTime > 0 {
            let deltaMs = (time - lastPresentedTime) * 1000.0
            if deltaMs > 0.5 && deltaMs < 250.0 {
                if count > 0 {
                    let prevIdx = (writeIndex + samples.count - 1) % samples.count
                    samples[prevIdx].presentedIntervalMs = deltaMs
                    let isDrop = deltaMs > max(18.0, expectedVsyncMs * 1.65)
                    samples[prevIdx].dropped = isDrop
                    if isDrop { totalDropped += 1 }
                }
                if pendingPresentedIntervalsMs.count < 128 {
                    pendingPresentedIntervalsMs.append(deltaMs)
                }
            }
        }
        lastPresentedTime = time
    }

    public func resetPresentedBaseline() {
        lock.lock()
        lastPresentedTime = 0
        lock.unlock()
    }

    /// Drains newly recorded presentation intervals and GPU execution times onto the caller's thread
    /// (called on the main thread during frame rendering to update HUD telemetry with zero per-frame GCD dispatches).
    public func drainPendingMetrics() -> (presentedIntervalsMs: [Double], gpuTimesMs: [Double]) {
        lock.lock()
        defer { lock.unlock() }
        if pendingPresentedIntervalsMs.isEmpty && pendingGpuTimesMs.isEmpty {
            return ([], [])
        }
        let intervals = pendingPresentedIntervalsMs
        let gpus = pendingGpuTimesMs
        pendingPresentedIntervalsMs.removeAll(keepingCapacity: true)
        pendingGpuTimesMs.removeAll(keepingCapacity: true)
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

/// Device-keyed singleton sharing the precompiled Metal library, lazily created `MTLRenderPipelineState`s,
/// and disk-cached `MTLBinaryArchive` across `MetalRenderer` and `DesktopInkOverlayWindow`.
public final class MetalPipelineLibrary: @unchecked Sendable {
    private static let cacheLock = NSLock()
    private static var cache: [UInt64: MetalPipelineLibrary] = [:]

    public let device: MTLDevice
    public let library: MTLLibrary
    public let precompiledMetallibLoaded: Bool
    public let psoArchiveLoadedFromDisk: Bool

    private let psoLock = NSLock()
    private var loadedArchive: MTLBinaryArchive?
    private let archiveURL: URL?
    private var archiveSaveScheduled = false
    private var compiledDescriptors: [String: MTLRenderPipelineDescriptor] = [:]

    private var _contoursPipeline: MTLRenderPipelineState?
    private var _artifactPipeline: MTLRenderPipelineState?
    private var _artifactTexturePipeline: MTLRenderPipelineState?
    private var _kawaseDownPipeline: MTLRenderPipelineState?
    private var _kawaseUpPipeline: MTLRenderPipelineState?
    private var _cloudMaskRegionPipeline: MTLRenderPipelineState?
    private var _cloudMaskBlurPipeline: MTLRenderPipelineState?
    private var _contentCloudCompositePipeline: MTLRenderPipelineState?
    private var _blitPipeline: MTLRenderPipelineState?
    private var _uiPipeline: MTLRenderPipelineState?
    private var _textPipeline: MTLRenderPipelineState?
    private var _inkRibbonPipeline: MTLRenderPipelineState?

    public var compiledPipelineCount: Int {
        psoLock.lock()
        defer { psoLock.unlock() }
        return compiledDescriptors.count
    }

    public var contoursPipeline: MTLRenderPipelineState {
        lazyPipeline(&_contoursPipeline, key: "contours", vertex: "fullscreenVertex", fragment: "contoursFragment", blending: false)
    }
    public var artifactPipeline: MTLRenderPipelineState {
        lazyPipeline(&_artifactPipeline, key: "artifact", vertex: "artifactVertex", fragment: "artifactSceneFragment", blending: true)
    }
    public var artifactTexturePipeline: MTLRenderPipelineState {
        lazyPipeline(&_artifactTexturePipeline, key: "artifactTexture", vertex: "artifactVertex", fragment: "artifactTextureFragment", blending: true)
    }
    public var kawaseDownPipeline: MTLRenderPipelineState {
        lazyPipeline(&_kawaseDownPipeline, key: "kawaseDown", vertex: "fullscreenVertex", fragment: "kawaseDownFragment", blending: false)
    }
    public var kawaseUpPipeline: MTLRenderPipelineState {
        lazyPipeline(&_kawaseUpPipeline, key: "kawaseUp", vertex: "fullscreenVertex", fragment: "kawaseUpFragment", blending: false)
    }
    public var cloudMaskRegionPipeline: MTLRenderPipelineState {
        lazyPipeline(&_cloudMaskRegionPipeline, key: "cloudMaskRegion", vertex: "cloudMaskRegionVertex", fragment: "cloudMaskRegionFragment", pixelFormat: .r8Unorm, blending: true, maxBlend: true)
    }
    public var cloudMaskBlurPipeline: MTLRenderPipelineState {
        lazyPipeline(&_cloudMaskBlurPipeline, key: "cloudMaskBlur", vertex: "fullscreenVertex", fragment: "cloudMaskBlurFragment", pixelFormat: .r8Unorm, blending: false)
    }
    public var contentCloudCompositePipeline: MTLRenderPipelineState {
        lazyPipeline(&_contentCloudCompositePipeline, key: "contentCloudComposite", vertex: "fullscreenVertex", fragment: "contentCloudCompositeFragment", blending: true)
    }
    public var blitPipeline: MTLRenderPipelineState {
        lazyPipeline(&_blitPipeline, key: "blit", vertex: "fullscreenVertex", fragment: "blitSceneFragment", blending: true)
    }
    public var uiPipeline: MTLRenderPipelineState {
        lazyPipeline(&_uiPipeline, key: "ui", vertex: "uiSurfaceVertex", fragment: "uiSurfaceFragment", blending: true)
    }
    public var textPipeline: MTLRenderPipelineState {
        lazyPipeline(&_textPipeline, key: "text", vertex: "textVertex", fragment: "textFragment", blending: true)
    }
    public var inkRibbonPipeline: MTLRenderPipelineState {
        lazyPipeline(&_inkRibbonPipeline, key: "inkRibbon", vertex: "ink_ribbon_vertex", fragment: "ink_ribbon_fragment", blending: true, premultipliedBlend: true)
    }

    public static func shared(for device: MTLDevice) throws -> MetalPipelineLibrary {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let existing = cache[device.registryID] {
            return existing
        }
        let created = try MetalPipelineLibrary(device: device)
        cache[device.registryID] = created
        return created
    }

    /// Creates an isolated non-cached instance (useful for unit tests verifying lazy PSO allocation).
    public static func makeIsolatedForTesting(device: MTLDevice) throws -> MetalPipelineLibrary {
        try MetalPipelineLibrary(device: device)
    }

    private init(device: MTLDevice) throws {
        self.device = device
        let srcHash = Self.shaderSourceFNV64()

        // 1. Prefer embedded hash-verified precompiled `.metallib` (0 runtime MSL compiler heap, ~120ms faster cold launch).
        // 2. Fall back to sibling/bundle `Shaders.metallib` if present.
        // 3. Fall back to runtime MSL compilation if `Shaders.swift` was edited without regenerating `SuperspaceCompiledShaders.swift`.
        let loadedLib: MTLLibrary
        var usedPrecompiled = false
        if let embedded = SuperspaceCompiledShaders.makeDispatchDataIfCurrent(expectedSourceHash: srcHash),
           let preLib = try? device.makeLibrary(data: embedded) {
            loadedLib = preLib
            usedPrecompiled = true
        } else {
            let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
            let siblingMetallib = execURL.deletingLastPathComponent().appendingPathComponent("Shaders.metallib")
            let bundleMetallib = Bundle.main.resourceURL?.appendingPathComponent("Shaders.metallib")

            if FileManager.default.fileExists(atPath: siblingMetallib.path),
               let preLib = try? device.makeLibrary(URL: siblingMetallib) {
                loadedLib = preLib
                usedPrecompiled = true
            } else if let bURL = bundleMetallib, FileManager.default.fileExists(atPath: bURL.path),
                      let preLib = try? device.makeLibrary(URL: bURL) {
                loadedLib = preLib
                usedPrecompiled = true
            } else {
                let compileOpts = MTLCompileOptions()
                compileOpts.fastMathEnabled = true
                loadedLib = try device.makeLibrary(source: MetalShaderSource.source, options: compileOpts)
            }
        }
        self.library = loadedLib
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

    private func lazyPipeline(
        _ slot: inout MTLRenderPipelineState?,
        key: String,
        vertex: String,
        fragment: String,
        pixelFormat: MTLPixelFormat = .bgra8Unorm,
        blending: Bool,
        maxBlend: Bool = false,
        premultipliedBlend: Bool = false
    ) -> MTLRenderPipelineState {
        psoLock.lock()
        if let existing = slot {
            psoLock.unlock()
            return existing
        }
        guard let vf = library.makeFunction(name: vertex),
              let ff = library.makeFunction(name: fragment) else {
            psoLock.unlock()
            fatalError("Superspace missing Metal shader function \(vertex)/\(fragment)")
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
        } else if blending {
            att.isBlendingEnabled = true
            att.rgbBlendOperation = .add
            att.alphaBlendOperation = .add
            att.sourceRGBBlendFactor = .sourceAlpha
            att.destinationRGBBlendFactor = .oneMinusSourceAlpha
            att.sourceAlphaBlendFactor = .one
            att.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        let pso: MTLRenderPipelineState
        var missedArchive = false
        if let arch = loadedArchive {
            desc.binaryArchives = [arch]
            if let cached = try? device.makeRenderPipelineState(descriptor: desc, options: [.failOnBinaryArchiveMiss], reflection: nil) {
                pso = cached
            } else {
                missedArchive = true
                desc.binaryArchives = nil
                pso = try! device.makeRenderPipelineState(descriptor: desc)
            }
        } else {
            missedArchive = true
            pso = try! device.makeRenderPipelineState(descriptor: desc)
        }
        slot = pso
        if let copyDesc = desc.copy() as? MTLRenderPipelineDescriptor {
            copyDesc.binaryArchives = nil
            compiledDescriptors[key] = copyDesc
        }
        if missedArchive, let dstURL = archiveURL, !archiveSaveScheduled {
            archiveSaveScheduled = true
            let dev = device
            let existingArchive = loadedArchive
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self else { return }
                self.psoLock.lock()
                let descs = Array(self.compiledDescriptors.values)
                self.archiveSaveScheduled = false
                self.psoLock.unlock()
                guard !descs.isEmpty else { return }
                let arch: MTLBinaryArchive
                if let existingArchive {
                    arch = existingArchive
                } else {
                    let bad = MTLBinaryArchiveDescriptor()
                    guard let created = try? dev.makeBinaryArchive(descriptor: bad) else { return }
                    arch = created
                }
                var addedAny = false
                for pd in descs {
                    pd.binaryArchives = nil
                    if (try? arch.addRenderPipelineFunctions(descriptor: pd)) != nil {
                        addedAny = true
                    }
                }
                guard addedAny else { return }
                let tmpURL = dstURL.appendingPathExtension("tmp.\(getpid())")
                do {
                    try arch.serialize(to: tmpURL)
                    _ = rename(tmpURL.path, dstURL.path)
                    self.psoLock.lock()
                    self.loadedArchive = arch
                    self.psoLock.unlock()
                } catch {
                    try? FileManager.default.removeItem(at: tmpURL)
                }
            }
        }
        psoLock.unlock()
        return pso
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
