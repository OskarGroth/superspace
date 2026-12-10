import Foundation
import Metal
import QuartzCore
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd

// MARK: - GPU Buffer Layouts (Must match Shaders.swift 1:1)

struct ContoursUniformsGPU {
    var resolution: SIMD2<Float>
    var time: Float
    var lightMode: Float
    var pulse: Float
    var zoom: Float
    var pad0: Float = 0
    var pad1: Float = 0
    var bg: SIMD4<Float>
    var primary: SIMD4<Float>
    var secondary: SIMD4<Float>
    var accent: SIMD4<Float>
}

struct ArtifactUniformsGPU {
    var resolution: SIMD2<Float>
    var rectOrigin: SIMD2<Float>
    var rectSize: SIMD2<Float>
    var cornerRadius: Float
    var time: Float
    var sceneMode: Float
    var lightMode: Float
    var expansion: Float
    var backingScale: Float
    var texSize: SIMD2<Float> = .zero
    var pad: SIMD2<Float> = .zero
}

struct BlurUniformsGPU {
    var texelSize: SIMD2<Float>
    var offset: Float
    var pad: Float = 0
}

struct UIInstanceGPU {
    var rect: SIMD4<Float>
    var clipRect: SIMD4<Float>
    var fillColor: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var params0: SIMD4<Float>
    var params1: SIMD4<Float>
}

struct TextVertexGPU {
    var pos: SIMD2<Float>
    var uv: SIMD2<Float>
    var color: SIMD4<Float>
    var clipRect: SIMD4<Float>
}

/// Strict painter-order Z-layers drawn in Pass 0B (`nativeArtifact`) and Pass 3 (`base` -> `skyTop`)
/// so floating Sky Glass cards cleanly occlude split chat text during 120Hz morphs with zero extra passes.
enum RenderLayer: Int, CaseIterable {
    case nativeArtifact = 0 // Drawn inside Pass 0B (`sceneTex`) so Sky Smoke blurs native surfaces too!
    case base = 1           // Sidebar + Markdown Chat Thread
    case skyBack = 2        // Peeking/fanned Wallet back turn card
    case skyFront = 3       // Active Wallet front turn card
    case skyTop = 4         // Morphing Sky Capsule + Floating Scene/Artifact Pills + Exit Pill + HUD
}

// MARK: - High-Efficiency 120Hz Metal Compositor

final class MetalRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let atlas: CoreTextAtlas
    let osrBridge: ChromiumOSRBridge

    private let contoursPipeline: MTLRenderPipelineState
    private let artifactPipeline: MTLRenderPipelineState
    private let artifactTexturePipeline: MTLRenderPipelineState
    private let kawaseDownPipeline: MTLRenderPipelineState
    private let kawaseUpPipeline: MTLRenderPipelineState
    private let blitPipeline: MTLRenderPipelineState
    private let uiPipeline: MTLRenderPipelineState
    private let textPipeline: MTLRenderPipelineState

    // Triple buffering semaphore + pre-allocated GPU ring buffers (zero per-frame MTLBuffer churn!)
    private let inflightSemaphore = DispatchSemaphore(value: 3)
    private var ringSlot: Int = 0
    private var uiBuffers: [MTLBuffer] = []
    private var textBuffers: [MTLBuffer] = []
    private let maxUIInstances = 1024
    private let maxTextVertices = 32768

    // Offscreen render targets (30Hz cached Contours + Full-res Scene + Half->Quarter->Eighth->Quarter Blur Pyramid)
    private var contoursHalfTex: MTLTexture?
    private var sceneTex: MTLTexture?
    private var blurHalf: MTLTexture?
    private var blurQuarter: MTLTexture?
    private var blurEighth: MTLTexture?
    private var captureTex: MTLTexture?
    private var cachedTexSize: (Int, Int) = (0, 0)

    // 30Hz Contours cache state (avoids re-evaluating noise on 3 of every 4 frames at 120Hz!)
    private var lastContoursRenderTime: Double = -10.0
    private var lastContoursLightMode: Float = -1.0
    private var lastContoursSize: (Int, Int) = (0, 0)

    // Real compositor presentation timestamp tracking
    private var lastPresentedHostTime: CFTimeInterval = 0

    // Per-frame Z-layered CPU draw lists
    private var layerUI: [[UIInstanceGPU]] = Array(repeating: [], count: RenderLayer.allCases.count)
    private var layerText: [[TextVertexGPU]] = Array(repeating: [], count: RenderLayer.allCases.count)
    private var activeLayer: RenderLayer = .base

    init(device: MTLDevice) throws {
        self.device = device
        guard let queue = device.makeCommandQueue() else {
            throw NSError(domain: "MetalRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create MTLCommandQueue"])
        }
        self.commandQueue = queue
        self.atlas = CoreTextAtlas(device: device)
        self.osrBridge = ChromiumOSRBridge(device: device, commandQueue: queue)

        // Prefer precompiled Shaders.metallib beside executable (or inside .app Resources)
        let library: MTLLibrary
        let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let siblingMetallib = execURL.deletingLastPathComponent().appendingPathComponent("Shaders.metallib")
        let bundleMetallib = Bundle.main.resourceURL?.appendingPathComponent("Shaders.metallib")

        if FileManager.default.fileExists(atPath: siblingMetallib.path),
           let precompiled = try? device.makeLibrary(URL: siblingMetallib) {
            library = precompiled
        } else if let bURL = bundleMetallib, FileManager.default.fileExists(atPath: bURL.path),
                  let precompiled = try? device.makeLibrary(URL: bURL) {
            library = precompiled
        } else {
            let compileOpts = MTLCompileOptions()
            compileOpts.fastMathEnabled = true
            library = try device.makeLibrary(source: MetalShaderSource.source, options: compileOpts)
        }

        func makePipe(
            vertex: String,
            fragment: String,
            pixelFormat: MTLPixelFormat = .bgra8Unorm,
            blending: Bool
        ) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: vertex)
            desc.fragmentFunction = library.makeFunction(name: fragment)
            desc.colorAttachments[0].pixelFormat = pixelFormat
            if blending {
                desc.colorAttachments[0].isBlendingEnabled = true
                desc.colorAttachments[0].rgbBlendOperation = .add
                desc.colorAttachments[0].alphaBlendOperation = .add
                desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
                desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
                desc.colorAttachments[0].sourceAlphaBlendFactor = .one
                desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: desc)
        }

        self.contoursPipeline = try makePipe(vertex: "fullscreenVertex", fragment: "contoursFragment", blending: false)
        self.artifactPipeline = try makePipe(vertex: "artifactVertex", fragment: "artifactSceneFragment", blending: true)
        self.artifactTexturePipeline = try makePipe(vertex: "artifactVertex", fragment: "artifactTextureFragment", blending: true)
        self.kawaseDownPipeline = try makePipe(vertex: "fullscreenVertex", fragment: "kawaseDownFragment", blending: false)
        self.kawaseUpPipeline = try makePipe(vertex: "fullscreenVertex", fragment: "kawaseUpFragment", blending: false)
        self.blitPipeline = try makePipe(vertex: "fullscreenVertex", fragment: "blitSceneFragment", blending: false)
        self.uiPipeline = try makePipe(vertex: "uiSurfaceVertex", fragment: "uiSurfaceFragment", blending: true)
        self.textPipeline = try makePipe(vertex: "textVertex", fragment: "textFragment", blending: true)

        for i in 0..<layerUI.count {
            layerUI[i].reserveCapacity(256)
            layerText[i].reserveCapacity(4096)
        }

        for _ in 0..<3 {
            guard let ub = device.makeBuffer(length: maxUIInstances * MemoryLayout<UIInstanceGPU>.stride, options: .storageModeShared),
                  let tb = device.makeBuffer(length: maxTextVertices * MemoryLayout<TextVertexGPU>.stride, options: .storageModeShared) else {
                throw NSError(domain: "MetalRenderer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate Metal GPU ring buffers"])
            }
            uiBuffers.append(ub)
            textBuffers.append(tb)
        }
    }

    private func ensureTargets(width: Int, height: Int, needCapture: Bool) {
        let w = max(width, 4)
        let h = max(height, 4)
        if cachedTexSize.0 == w && cachedTexSize.1 == h && sceneTex != nil && (!needCapture || captureTex != nil) {
            return
        }
        cachedTexSize = (w, h)

        func makeTex(_ tw: Int, _ th: Int, shared: Bool = false) -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: max(tw, 2),
                height: max(th, 2),
                mipmapped: false
            )
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = shared ? .shared : .private
            return device.makeTexture(descriptor: d)!
        }

        contoursHalfTex = makeTex(w / 2, h / 2)
        sceneTex = makeTex(w, h)
        blurHalf = makeTex(w / 2, h / 2)
        blurQuarter = makeTex(w / 4, h / 4)
        blurEighth = makeTex(w / 8, h / 8)
        captureTex = needCapture ? makeTex(w, h, shared: true) : nil
        lastContoursSize = (0, 0) // Force Contours refresh after resize
    }

    /// Renders a complete multi-pass frame to `layer`'s next drawable.
    @discardableResult
    func render(
        to layer: CAMetalLayer,
        state: WorkspaceState,
        sizePt: CGSize,
        backingScale: CGFloat,
        useNativeOverlayComposer: Bool = false,
        captureToPNGPath: String? = nil
    ) -> Bool {
        let pxW = max(4, Int((sizePt.width * backingScale).rounded()))
        let pxH = max(4, Int((sizePt.height * backingScale).rounded()))
        let wantCapture = captureToPNGPath != nil
        ensureTargets(width: pxW, height: pxH, needCapture: wantCapture)

        if Int(layer.drawableSize.width) != pxW || Int(layer.drawableSize.height) != pxH {
            layer.drawableSize = CGSize(width: pxW, height: pxH)
        }

        guard inflightSemaphore.wait(timeout: .now() + .milliseconds(16)) == .success else {
            return false
        }

        guard let drawable = layer.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer(),
              let sceneTex = sceneTex,
              let blurHalf = blurHalf,
              let blurQuarter = blurQuarter,
              let blurEighth = blurEighth else {
            inflightSemaphore.signal()
            return false
        }

        let targetTex: MTLTexture = (wantCapture ? captureTex : nil) ?? drawable.texture

        // Clear per-layer draw lists
        for i in 0..<layerUI.count {
            layerUI[i].removeAll(keepingCapacity: true)
            layerText[i].removeAll(keepingCapacity: true)
        }
        state.hitRegions.removeAll(keepingCapacity: true)

        // Update OSR status snapshot on state
        state.osrAvailable = osrBridge.isAvailable
        state.osrFramesReceived = osrBridge.frameCount
        state.osrStatusNote = osrBridge.statusNote

        let layoutInfo = buildFrameGeometry(
            state: state,
            sizePt: sizePt,
            scale: Float(backingScale),
            useNativeOverlayComposer: useNativeOverlayComposer
        )

        // Sync Chromium OSR viewport size lazily when in Web mode and settled
        if state.sceneMode == .webOSR && osrBridge.isAvailable && state.expansionSpring.isSettled {
            osrBridge.updateViewportSize(
                widthPt: Int(state.currentArtifactRectPt.width.rounded()),
                heightPt: Int(state.currentArtifactRectPt.height.rounded())
            )
        }

        let currentSlot = ringSlot
        ringSlot = (ringSlot + 1) % 3

        // Flatten all layers into triple-buffered GPU ring buffers ONCE (zero per-frame allocations!)
        let batchRanges = uploadLayerBuffers(slot: currentSlot)

        // === PASS 0A: 30Hz Cached Half-Res Contours Atmosphere (dfdx hardware normals!) ===
        let expClamped = Float(clamp01(state.expansionSpring.position))
        let lightMode = Float(state.themeSpring.position)
        let fullyCoveredByArtifact = (
            layoutInfo.artifactRectPx.x <= 0.5 &&
            layoutInfo.artifactRectPx.y <= 0.5 &&
            layoutInfo.artifactRectPx.z >= Float(pxW) - 0.5 &&
            layoutInfo.artifactRectPx.w >= Float(pxH) - 0.5 &&
            layoutInfo.artifactRadiusPx < 0.25
        )

        if !fullyCoveredByArtifact, let cTex = contoursHalfTex {
            let needContoursUpdate =
                (lastContoursSize.0 != cTex.width || lastContoursSize.1 != cTex.height) ||
                abs(lightMode - lastContoursLightMode) > 0.002 ||
                (state.elapsedTime - lastContoursRenderTime) >= (1.0 / 30.0) ||
                wantCapture

            if needContoursUpdate {
                let crp = MTLRenderPassDescriptor()
                crp.colorAttachments[0].texture = cTex
                crp.colorAttachments[0].loadAction = .dontCare
                crp.colorAttachments[0].storeAction = .store
                if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: crp) {
                    var contoursU = makeContoursUniforms(
                        pxW: Float(cTex.width),
                        pxH: Float(cTex.height),
                        time: Float(state.elapsedTime) * 0.22,
                        lightMode: lightMode,
                        pulse: state.livePhase == "working" ? 0.85 : 0.25
                    )
                    enc.setRenderPipelineState(contoursPipeline)
                    enc.setFragmentBytes(&contoursU, length: MemoryLayout<ContoursUniformsGPU>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                }
                lastContoursRenderTime = state.elapsedTime
                lastContoursLightMode = lightMode
                lastContoursSize = (cTex.width, cTex.height)
            }
        }

        // === PASS 0B: Scene Offscreen (Contours + Tight Squircle Artifact / Chromium IOSurface / Native Surface) ===
        do {
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = sceneTex
            rp.colorAttachments[0].loadAction = fullyCoveredByArtifact ? .clear : .dontCare
            rp.colorAttachments[0].clearColor = lightMode > 0.5
                ? MTLClearColor(red: 0.94, green: 0.96, blue: 0.985, alpha: 1.0)
                : MTLClearColor(red: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
            rp.colorAttachments[0].storeAction = .store

            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) {
                if !fullyCoveredByArtifact, let cTex = contoursHalfTex {
                    enc.setRenderPipelineState(blitPipeline)
                    enc.setFragmentTexture(cTex, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }

                let webTex = (state.sceneMode == .webOSR) ? osrBridge.latestTexture : nil
                if state.sceneMode == .webOSR, let wTex = webTex {
                    // ZERO-COPY CHROMIUM GPU IOSurface -> MTLTexture inside Apple squircle SDF!
                    var artU = ArtifactUniformsGPU(
                        resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
                        rectOrigin: SIMD2<Float>(layoutInfo.artifactRectPx.x, layoutInfo.artifactRectPx.y),
                        rectSize: SIMD2<Float>(layoutInfo.artifactRectPx.z, layoutInfo.artifactRectPx.w),
                        cornerRadius: layoutInfo.artifactRadiusPx,
                        time: Float(state.elapsedTime),
                        sceneMode: 4,
                        lightMode: lightMode,
                        expansion: expClamped,
                        backingScale: Float(backingScale),
                        texSize: SIMD2<Float>(Float(wTex.width), Float(wTex.height))
                    )
                    enc.setRenderPipelineState(artifactTexturePipeline)
                    enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.setFragmentTexture(wTex, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                } else if state.sceneMode == .nativeSurface {
                    // Render Native Metal Tier-1 Surface / Document DIRECTLY into sceneTex so Sky Smoke blurs it!
                    var res = SIMD2<Float>(Float(pxW), Float(pxH))
                    encodeLayerDraw(
                        enc: enc,
                        layerIndex: RenderLayer.nativeArtifact.rawValue,
                        ranges: batchRanges,
                        slot: currentSlot,
                        res: &res,
                        blurTex: blurQuarter
                    )
                } else {
                    // Procedural GPU optical stress scenes (tight 6-vertex quad — skips outside pixels!)
                    let effectiveMode: Float = (state.sceneMode == .webOSR) ? 2.0 : Float(state.sceneMode.rawValue)
                    var artU = ArtifactUniformsGPU(
                        resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
                        rectOrigin: SIMD2<Float>(layoutInfo.artifactRectPx.x, layoutInfo.artifactRectPx.y),
                        rectSize: SIMD2<Float>(layoutInfo.artifactRectPx.z, layoutInfo.artifactRectPx.w),
                        cornerRadius: layoutInfo.artifactRadiusPx,
                        time: Float(state.elapsedTime),
                        sceneMode: effectiveMode,
                        lightMode: lightMode,
                        expansion: expClamped,
                        backingScale: Float(backingScale)
                    )
                    enc.setRenderPipelineState(artifactPipeline)
                    enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }

                enc.endEncoding()
            }
        }

        // === PASS 1 & 2: Optimized Dual-Kawase Pyramid (Full -> Half -> Quarter -> Eighth -> Quarter) ===
        // ~2.5x lower pixel fill-rate than Half-res upsampling, with an even creamier visionOS blur radius!
        encodeBlurPass(cmdBuf: cmdBuf, pipeline: kawaseDownPipeline, src: sceneTex, dst: blurHalf, offset: 1.2)
        encodeBlurPass(cmdBuf: cmdBuf, pipeline: kawaseDownPipeline, src: blurHalf, dst: blurQuarter, offset: 1.8)
        encodeBlurPass(cmdBuf: cmdBuf, pipeline: kawaseDownPipeline, src: blurQuarter, dst: blurEighth, offset: 2.0)
        encodeBlurPass(cmdBuf: cmdBuf, pipeline: kawaseUpPipeline, src: blurEighth, dst: blurQuarter, offset: 2.2)

        // === PASS 3: Z-Layered Unified Compositor (Scene Blit + Base + SkyBack + SkyFront + SkyTop) ===
        encodeCompositePass(
            cmdBuf: cmdBuf,
            dstTex: targetTex,
            sceneTex: sceneTex,
            blurTex: blurQuarter,
            pxW: Float(pxW),
            pxH: Float(pxH),
            slot: currentSlot,
            ranges: batchRanges
        )

        if wantCapture {
            encodeCompositePass(
                cmdBuf: cmdBuf,
                dstTex: drawable.texture,
                sceneTex: sceneTex,
                blurTex: blurQuarter,
                pxW: Float(pxW),
                pxH: Float(pxH),
                slot: currentSlot,
                ranges: batchRanges
            )
        }

        // Real compositor presentation timing (`MTLDrawable.addPresentedHandler`)
        let weakState = state
        drawable.addPresentedHandler { [weak self] presentedDrawable in
            let t = presentedDrawable.presentedTime
            guard t > 0 else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                let prev = self.lastPresentedHostTime
                self.lastPresentedHostTime = t
                if prev > 0 && t > prev {
                    let deltaMs = (t - prev) * 1000.0
                    weakState.recordPresentedInterval(deltaMs)
                }
            }
        }

        cmdBuf.present(drawable)

        let sem = inflightSemaphore
        cmdBuf.addCompletedHandler { cb in
            let gpuMs = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0 : 0.0
            DispatchQueue.main.async {
                weakState.lastGpuTimeMs = gpuMs
                if gpuMs > 0 {
                    weakState.recentGpuTimesMs.append(gpuMs)
                    if weakState.recentGpuTimesMs.count > 720 {
                        weakState.recentGpuTimesMs.removeFirst(weakState.recentGpuTimesMs.count - 720)
                    }
                }
            }
            sem.signal()
        }

        cmdBuf.commit()

        if let outPath = captureToPNGPath, let cap = captureTex {
            cmdBuf.waitUntilCompleted()
            saveBGRA8TextureToPNG(texture: cap, path: outPath)
        }

        return true
    }

    private struct LayerRange {
        let uiOffset: Int
        let uiCount: Int
        let textOffset: Int
        let textCount: Int
    }

    private func uploadLayerBuffers(slot: Int) -> [LayerRange] {
        guard slot < uiBuffers.count, slot < textBuffers.count else { return [] }
        let uiDst = uiBuffers[slot].contents()
        let textDst = textBuffers[slot].contents()
        let uiStride = MemoryLayout<UIInstanceGPU>.stride
        let textStride = MemoryLayout<TextVertexGPU>.stride

        var uiCursor = 0
        var textCursor = 0
        var ranges: [LayerRange] = []
        ranges.reserveCapacity(layerUI.count)

        for idx in 0..<layerUI.count {
            let uis = layerUI[idx]
            let uCount = min(uis.count, max(0, maxUIInstances - uiCursor))
            if uCount > 0 {
                uis.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        memcpy(uiDst.advanced(by: uiCursor * uiStride), src, uCount * uiStride)
                    }
                }
            }
            let uStart = uiCursor
            uiCursor += uCount

            let txts = layerText[idx]
            let tCount = min(txts.count, max(0, maxTextVertices - textCursor))
            if tCount > 0 {
                txts.withUnsafeBytes { raw in
                    if let src = raw.baseAddress {
                        memcpy(textDst.advanced(by: textCursor * textStride), src, tCount * textStride)
                    }
                }
            }
            let tStart = textCursor
            textCursor += tCount

            ranges.append(LayerRange(uiOffset: uStart, uiCount: uCount, textOffset: tStart, textCount: tCount))
        }
        return ranges
    }

    private func encodeLayerDraw(
        enc: MTLRenderCommandEncoder,
        layerIndex: Int,
        ranges: [LayerRange],
        slot: Int,
        res: inout SIMD2<Float>,
        blurTex: MTLTexture
    ) {
        guard layerIndex < ranges.count, slot < uiBuffers.count, slot < textBuffers.count else { return }
        let r = ranges[layerIndex]
        if r.uiCount > 0 {
            enc.setRenderPipelineState(uiPipeline)
            enc.setVertexBuffer(uiBuffers[slot], offset: r.uiOffset * MemoryLayout<UIInstanceGPU>.stride, index: 0)
            enc.setVertexBytes(&res, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            enc.setFragmentTexture(blurTex, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: r.uiCount)
        }
        if r.textCount > 0 {
            enc.setRenderPipelineState(textPipeline)
            enc.setVertexBuffer(textBuffers[slot], offset: r.textOffset * MemoryLayout<TextVertexGPU>.stride, index: 0)
            enc.setVertexBytes(&res, length: MemoryLayout<SIMD2<Float>>.stride, index: 1)
            enc.setFragmentTexture(atlas.texture, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: r.textCount)
        }
    }

    private func encodeBlurPass(
        cmdBuf: MTLCommandBuffer,
        pipeline: MTLRenderPipelineState,
        src: MTLTexture,
        dst: MTLTexture,
        offset: Float
    ) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dst
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else { return }
        var u = BlurUniformsGPU(
            texelSize: SIMD2<Float>(1.0 / Float(src.width), 1.0 / Float(src.height)),
            offset: offset
        )
        enc.setRenderPipelineState(pipeline)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniformsGPU>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func encodeCompositePass(
        cmdBuf: MTLCommandBuffer,
        dstTex: MTLTexture,
        sceneTex: MTLTexture,
        blurTex: MTLTexture,
        pxW: Float,
        pxH: Float,
        slot: Int,
        ranges: [LayerRange]
    ) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dstTex
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else { return }

        // 3A. Blit crisp sceneTex
        enc.setRenderPipelineState(blitPipeline)
        enc.setFragmentTexture(sceneTex, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        var res = SIMD2<Float>(pxW, pxH)

        // 3B..3E. Draw strictly in Z-order: base -> skyBack -> skyFront -> skyTop
        for layer in [RenderLayer.base, .skyBack, .skyFront, .skyTop] {
            encodeLayerDraw(
                enc: enc,
                layerIndex: layer.rawValue,
                ranges: ranges,
                slot: slot,
                res: &res,
                blurTex: blurTex
            )
        }

        enc.endEncoding()
    }

    // MARK: - Contours Palette Interpolation

    private func makeContoursUniforms(pxW: Float, pxH: Float, time: Float, lightMode: Float, pulse: Float) -> ContoursUniformsGPU {
        let darkBg = SIMD3<Float>(0.024, 0.031, 0.052)
        let darkPri = SIMD3<Float>(0.082, 0.128, 0.225)
        let darkSec = SIMD3<Float>(0.118, 0.118, 0.205)
        let darkAcc = SIMD3<Float>(0.188, 0.242, 0.348)

        let lightBg = SIMD3<Float>(0.852, 0.894, 0.952)
        let lightPri = SIMD3<Float>(0.595, 0.718, 0.878)
        let lightSec = SIMD3<Float>(0.732, 0.802, 0.918)
        let lightAcc = SIMD3<Float>(0.958, 0.975, 0.996)

        func mix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD4<Float> {
            let v = a + (b - a) * t
            return SIMD4<Float>(v.x, v.y, v.z, 1.0)
        }

        return ContoursUniformsGPU(
            resolution: SIMD2<Float>(pxW, pxH),
            time: time,
            lightMode: lightMode,
            pulse: pulse,
            zoom: 0.86,
            bg: mix3(darkBg, lightBg, lightMode),
            primary: mix3(darkPri, lightPri, lightMode),
            secondary: mix3(darkSec, lightSec, lightMode),
            accent: mix3(darkAcc, lightAcc, lightMode)
        )
    }

    // MARK: - Unified Split Stage, Native Artifact, & Sky Overlay Morph Layout Engine

    struct FrameLayoutInfo {
        let artifactRectPx: SIMD4<Float>
        let artifactRadiusPx: Float
    }

    private func buildFrameGeometry(
        state: WorkspaceState,
        sizePt: CGSize,
        scale: Float,
        useNativeOverlayComposer: Bool
    ) -> FrameLayoutInfo {
        let W = Float(sizePt.width)
        let H = Float(sizePt.height)
        let light = Float(clamp01(state.themeSpring.position))
        let expRaw = Float(state.expansionSpring.position)
        let expClamped = Float(clamp01(state.expansionSpring.position))

        // Theme palette
        let textPrimary = mixColor(SIMD4<Float>(0.96, 0.97, 0.99, 0.95), SIMD4<Float>(0.07, 0.10, 0.16, 0.94), light)
        let textSecondary = mixColor(SIMD4<Float>(0.72, 0.77, 0.86, 0.74), SIMD4<Float>(0.24, 0.30, 0.40, 0.78), light)
        let textMuted = mixColor(SIMD4<Float>(0.56, 0.62, 0.72, 0.58), SIMD4<Float>(0.36, 0.42, 0.52, 0.64), light)
        let hairlineColor = mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(0.06, 0.10, 0.18, 0.10), light)
        let activePillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(1, 1, 1, 0.62), light)
        let activePillBorder = mixColor(SIMD4<Float>(1, 1, 1, 0.16), SIMD4<Float>(0.08, 0.12, 0.22, 0.12), light)
        let glassFill = mixColor(SIMD4<Float>(0.055, 0.072, 0.108, 1.0), SIMD4<Float>(0.955, 0.968, 0.988, 1.0), light)
        let glassBorder = mixColor(SIMD4<Float>(1, 1, 1, 0.24), SIMD4<Float>(0.08, 0.12, 0.22, 0.18), light)
        let skyTextPrimary = mixColor(SIMD4<Float>(0.97, 0.98, 1.00, 0.96), SIMD4<Float>(0.07, 0.10, 0.16, 0.95), light)
        let skyTextMuted = mixColor(SIMD4<Float>(0.84, 0.88, 0.94, 0.74), SIMD4<Float>(0.24, 0.30, 0.40, 0.74), light)

        // Split geometry coordinates (in points)
        let sidebarW: Float = min(232, W * 0.21)
        let chatX: Float = sidebarW
        let chatW: Float = max(320, min(444, (W - sidebarW) * 0.44))
        let artSplitX: Float = chatX + chatW + 14
        let artSplitY: Float = 44
        let artSplitW: Float = max(240, W - artSplitX - 16)
        let artSplitH: Float = max(200, H - artSplitY - 16)

        // Continuous physical morph of Artifact Tile: split rect (r=16pt) -> full-bleed (0,0,W,H, r=0pt)
        let artRectPt = lerpRect(
            CGRect(x: CGFloat(artSplitX), y: CGFloat(artSplitY), width: CGFloat(artSplitW), height: CGFloat(artSplitH)),
            CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)),
            t: CGFloat(expRaw)
        )
        let clampedArtRectPt = CGRect(
            x: max(0, artRectPt.origin.x),
            y: max(0, artRectPt.origin.y),
            width: min(CGFloat(W), max(120, artRectPt.width)),
            height: min(CGFloat(H), max(120, artRectPt.height))
        )
        state.currentArtifactRectPt = clampedArtRectPt

        let artRadiusPt = max(0, 16.0 * (1.0 - smoothstep(0.0, 0.96, expClamped)))
        state.hitRegions.append(HitRegion(rectPt: clampedArtRectPt, action: .artifactArea))

        // ====================================================================
        // 0. NATIVE METAL TIER-1 SURFACE / DOCUMENT ARTIFACT (Rendered in Pass 0B!)
        // ====================================================================
        if state.sceneMode == .nativeSurface {
            activeLayer = .nativeArtifact
            buildNativeArtifactLayer(
                state: state,
                rectPt: clampedArtRectPt,
                radiusPt: artRadiusPt,
                light: light,
                textPrimary: textPrimary,
                textSecondary: textSecondary,
                textMuted: textMuted,
                hairlineColor: hairlineColor,
                scale: scale
            )
        }

        // ====================================================================
        // 1. SIDEBAR (Layer `.base` — Frameless open-canvas; no title per OS feel)
        // ====================================================================
        activeLayer = .base
        let splitChromeAlpha = 1.0 - smoothstep(0.04, 0.48, expClamped)
        if splitChromeAlpha > 0.01 {
            let sideShift = -56.0 * expClamped
            let sideClip = SIMD4<Float>(0, 0, sidebarW * scale, H * scale)

            addSolidRect(
                x: sidebarW + sideShift, y: 12, w: 0.75, h: H - 24,
                radius: 0, fill: hairlineColor, opacity: splitChromeAlpha, scale: scale
            )

            // Live status pill (clickable to open ⌘P Pairing sheet when pairing is needed)
            let dotCol: SIMD4<Float> = state.connected
                ? SIMD4<Float>(0.24, 0.82, 0.56, 1.0)
                : (state.needsPairing ? SIMD4<Float>(0.98, 0.64, 0.14, 1.0) : SIMD4<Float>(0.96, 0.64, 0.16, 1.0))
            addSolidRect(
                x: 16 + sideShift, y: 46, w: 6, h: 6,
                radius: 3, fill: dotCol, opacity: splitChromeAlpha, scale: scale
            )
            drawLine(
                atlas.truncateSingleLine(text: state.statusLabel, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(sidebarW - 36)),
                x: 28 + sideShift, y: 42,
                role: .medium, sizePt: 10.5,
                color: textMuted, opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
            )
            if splitChromeAlpha > 0.5 && state.needsPairing {
                state.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(12 + sideShift), y: 38, width: CGFloat(sidebarW - 24), height: 22),
                    action: .promptPairing
                ))
            }

            // SESSIONS section
            drawLine(
                "SESSIONS",
                x: 16 + sideShift, y: 70,
                role: .semibold, sizePt: 10,
                color: textMuted, opacity: splitChromeAlpha * 0.85, clipPx: sideClip, scale: scale
            )

            var rowY: Float = 90
            let maxSessionsH = state.spaceArtifacts.isEmpty ? (H - 20) : min(H - 180, H * 0.62)
            for session in state.sessions.prefix(8) {
                if rowY + 44 > maxSessionsH { break }
                let isActive = session.id == state.activeSession?.id
                let rowRectPt = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(rowY), width: CGFloat(sidebarW - 20), height: 44)

                if isActive {
                    addSolidRect(
                        x: Float(rowRectPt.minX), y: Float(rowRectPt.minY),
                        w: Float(rowRectPt.width), h: Float(rowRectPt.height),
                        radius: 10, fill: activePillFill, border: activePillBorder, borderWidth: 0.75,
                        opacity: splitChromeAlpha, scale: scale
                    )
                }

                let sDot: SIMD4<Float>
                if session.status == "waiting" || session.pendingCount > 0 {
                    sDot = SIMD4<Float>(0.98, 0.64, 0.14, 1.0)
                } else if session.status == "working" {
                    sDot = SIMD4<Float>(0.34, 0.66, 0.99, 1.0)
                } else {
                    sDot = textMuted
                }
                addSolidRect(
                    x: 20 + sideShift, y: rowY + 12, w: 6.5, h: 6.5,
                    radius: 3.25, fill: sDot, opacity: splitChromeAlpha, scale: scale
                )

                let titleStr = atlas.truncateSingleLine(
                    text: session.title, role: isActive ? .semibold : .medium, sizePt: 12.5,
                    maxWidthPt: CGFloat(sidebarW - 46)
                )
                drawLine(
                    titleStr,
                    x: 33 + sideShift, y: rowY + 7,
                    role: isActive ? .semibold : .medium, sizePt: 12.5,
                    color: isActive ? textPrimary : textSecondary,
                    opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
                )

                let subStr = "\(session.projectName) · \(session.backendBadge)"
                drawLine(
                    atlas.truncateSingleLine(text: subStr, role: .regular, sizePt: 10.5, maxWidthPt: CGFloat(sidebarW - 46)),
                    x: 33 + sideShift, y: rowY + 24,
                    role: .regular, sizePt: 10.5,
                    color: textMuted, opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
                )

                if splitChromeAlpha > 0.5 {
                    state.hitRegions.append(HitRegion(rectPt: rowRectPt, action: .selectSession(session.id)))
                }
                rowY += 48
            }

            // ARTIFACTS section (real Space artifacts from GET /api/spaces?space=main)
            if !state.spaceArtifacts.isEmpty && rowY + 60 < H {
                rowY += 10
                drawLine(
                    "ARTIFACTS",
                    x: 16 + sideShift, y: rowY,
                    role: .semibold, sizePt: 10,
                    color: textMuted, opacity: splitChromeAlpha * 0.85, clipPx: sideClip, scale: scale
                )
                rowY += 18
                for art in state.spaceArtifacts.prefix(6) {
                    if rowY + 32 > H - 14 { break }
                    let isSel = art.id == state.selectedArtifact?.id && (state.sceneMode == .nativeSurface || state.sceneMode == .webOSR)
                    let aRect = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(rowY), width: CGFloat(sidebarW - 20), height: 30)
                    if isSel {
                        addSolidRect(
                            x: Float(aRect.minX), y: Float(aRect.minY),
                            w: Float(aRect.width), h: Float(aRect.height),
                            radius: 8, fill: activePillFill, border: activePillBorder, borderWidth: 0.75,
                            opacity: splitChromeAlpha, scale: scale
                        )
                    }
                    let icon = art.kind == "visual" || art.kind == "preview" ? "◈" : (art.kind == "surface" ? "▤" : "≡")
                    drawLine(
                        icon, x: 19 + sideShift, y: rowY + 7,
                        role: .medium, sizePt: 11.5, color: textMuted, opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
                    )
                    drawLine(
                        atlas.truncateSingleLine(text: art.title, role: isSel ? .semibold : .regular, sizePt: 12, maxWidthPt: CGFloat(sidebarW - 48)),
                        x: 34 + sideShift, y: rowY + 7,
                        role: isSel ? .semibold : .regular, sizePt: 12,
                        color: isSel ? textPrimary : textSecondary,
                        opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
                    )
                    if splitChromeAlpha > 0.5 {
                        state.hitRegions.append(HitRegion(rectPt: aRect, action: .selectArtifact(art.id)))
                    }
                    rowY += 33
                }
            }
        }

        // ====================================================================
        // 2. SPLIT CHAT THREAD (Layer `.base` — Rich Native Markdown + Code Blocks!)
        // ====================================================================
        let splitChatAlpha = 1.0 - smoothstep(0.08, 0.56, expClamped)
        let composerH = Float(max(44, min(116, state.composerHeightPt)))
        if splitChatAlpha > 0.01 {
            let targetCenterX = (W - 486) * 0.5
            let driftX = (targetCenterX - chatX) * expClamped * 0.45
            let driftY = 48.0 * expClamped
            let cx = chatX + driftX
            let cw = chatW

            let activeTitle = state.activeSession?.title ?? "Superspace Thread"
            drawLine(
                atlas.truncateSingleLine(text: activeTitle, role: .semibold, sizePt: 14, maxWidthPt: CGFloat(cw - 110)),
                x: cx + 20, y: 14 + driftY * 0.25,
                role: .semibold, sizePt: 14,
                color: textPrimary, opacity: splitChatAlpha, scale: scale
            )

            // Theme toggle pill
            let themePillRect = CGRect(x: CGFloat(cx + cw - 78), y: CGFloat(11 + driftY * 0.25), width: 62, height: 24)
            addSolidRect(
                x: Float(themePillRect.minX), y: Float(themePillRect.minY),
                w: Float(themePillRect.width), h: Float(themePillRect.height),
                radius: 12, fill: activePillFill, border: activePillBorder, borderWidth: 0.75,
                opacity: splitChatAlpha, scale: scale
            )
            drawLine(
                state.lightModeTarget ? "Dark" : "Light",
                x: Float(themePillRect.minX) + 17, y: Float(themePillRect.minY) + 5,
                role: .medium, sizePt: 11,
                color: textSecondary, opacity: splitChatAlpha, scale: scale
            )
            if splitChatAlpha > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: themePillRect, action: .toggleTheme))
            }

            addSolidRect(
                x: cx + 18, y: 44 + driftY * 0.25, w: cw - 36, h: 0.75,
                radius: 0, fill: hairlineColor, opacity: splitChatAlpha, scale: scale
            )

            let threadTop: Float = 54
            let threadBottom: Float = H - composerH - 34
            let threadH: Float = max(80, threadBottom - threadTop)
            let threadClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, threadH * scale)
            let textMaxW = CGFloat(cw - 46)

            enum ChatBlockRender {
                case user(lines: [String], height: Float)
                case tool(text: String, height: Float)
                case mdHeading(level: Int, lines: [String], height: Float)
                case mdParagraph(lines: [String], role: FontRole, height: Float)
                case mdBullet(marker: String, lines: [String], height: Float)
                case mdCode(lang: String, lines: [String], height: Float)
            }

            var renderBlocks: [ChatBlockRender] = []
            var totalContentH: Float = 12

            for entry in state.entries {
                if entry.kind == "tool" {
                    let line = atlas.truncateSingleLine(text: entry.text, role: .mono, sizePt: 11, maxWidthPt: textMaxW - 22)
                    renderBlocks.append(.tool(text: line, height: 28))
                    totalContentH += 34
                } else if entry.kind == "user" {
                    let wrapped = atlas.wrapLines(text: entry.text, role: .medium, sizePt: 13.5, maxWidthPt: textMaxW - 18, maxLines: 12)
                    let h = Float(max(1, wrapped.count)) * 19.0 + 18
                    renderBlocks.append(.user(lines: wrapped, height: h))
                    totalContentH += h + 12
                } else {
                    let mdBlocks = MarkdownParser.parse(entry.text)
                    for mb in mdBlocks {
                        switch mb {
                        case .heading(let lvl, let txt):
                            let sz: CGFloat = lvl == 1 ? 15.5 : (lvl == 2 ? 14.5 : 13.5)
                            let lines = atlas.wrapLines(text: txt, role: .semibold, sizePt: sz, maxWidthPt: textMaxW, maxLines: 4)
                            let h = Float(max(1, lines.count)) * Float(sz + 6) + 6
                            renderBlocks.append(.mdHeading(level: lvl, lines: lines, height: h))
                            totalContentH += h + 4
                        case .paragraph(let txt, let isBoldLead):
                            let role: FontRole = isBoldLead ? .medium : .regular
                            let lines = atlas.wrapLines(text: txt, role: role, sizePt: 13.0, maxWidthPt: textMaxW, maxLines: 14)
                            let h = Float(max(1, lines.count)) * 19.0 + 4
                            renderBlocks.append(.mdParagraph(lines: lines, role: role, height: h))
                            totalContentH += h + 6
                        case .bullet(let txt, let marker):
                            let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.0, maxWidthPt: textMaxW - 18, maxLines: 8)
                            let h = Float(max(1, lines.count)) * 19.0 + 2
                            renderBlocks.append(.mdBullet(marker: marker, lines: lines, height: h))
                            totalContentH += h + 4
                        case .codeBlock(let lang, let rawLines):
                            let codeLines = rawLines.prefix(12).map {
                                atlas.truncateSingleLine(text: $0, role: .mono, sizePt: 11.2, maxWidthPt: textMaxW - 24)
                            }
                            let h = 24 + Float(max(1, codeLines.count)) * 16.0 + 10
                            renderBlocks.append(.mdCode(lang: lang, lines: codeLines, height: h))
                            totalContentH += h + 10
                        }
                    }
                    totalContentH += 6
                }
            }
            if let partial = state.livePartialText, !partial.isEmpty {
                let wrapped = atlas.wrapLines(text: partial + " ▍", role: .regular, sizePt: 13.0, maxWidthPt: textMaxW, maxLines: 10)
                let h = Float(max(1, wrapped.count)) * 19.0 + 8
                renderBlocks.append(.mdParagraph(lines: wrapped, role: .regular, height: h))
                totalContentH += h + 12
            }

            state.threadMaxScrollY = Double(max(0, totalContentH - threadH + 16))
            let startY = threadTop + max(0, threadH - totalContentH) - Float(max(0, totalContentH - threadH)) + Float(state.threadScrollY) + driftY

            var curY = startY
            for blk in renderBlocks {
                switch blk {
                case .user(let lines, let h):
                    if curY + h >= threadTop - 40 && curY <= threadBottom + 40 {
                        let pillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.065), SIMD4<Float>(0.08, 0.12, 0.22, 0.065), light)
                        addSolidRect(
                            x: cx + 20, y: curY, w: cw - 40, h: h,
                            radius: 12, fill: pillFill, border: hairlineColor, borderWidth: 0.75,
                            opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                        )
                        var ly = curY + 9
                        for line in lines {
                            drawLine(line, x: cx + 30, y: ly, role: .medium, sizePt: 13.5, color: textPrimary, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                            ly += 19
                        }
                    }
                    curY += h + 12

                case .tool(let lineText, let h):
                    if curY + h >= threadTop - 40 && curY <= threadBottom + 40 {
                        let toolFill = mixColor(SIMD4<Float>(0.34, 0.66, 0.99, 0.11), SIMD4<Float>(0.12, 0.40, 0.88, 0.10), light)
                        let tw = min(cw - 48, Float(atlas.measureWidth(text: lineText, role: .mono, sizePt: 11)) + 26)
                        addSolidRect(
                            x: cx + 22, y: curY + 2, w: tw, h: 24,
                            radius: 12, fill: toolFill, border: hairlineColor, borderWidth: 0.5,
                            opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                        )
                        addSolidRect(
                            x: cx + 31, y: curY + 11, w: 6, h: 6,
                            radius: 3, fill: SIMD4<Float>(0.36, 0.68, 0.99, 0.92),
                            opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                        )
                        drawLine(lineText, x: cx + 42, y: curY + 7, role: .mono, sizePt: 11, color: textSecondary, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                    }
                    curY += h + 6

                case .mdHeading(let lvl, let lines, let h):
                    if curY + h >= threadTop - 40 && curY <= threadBottom + 40 {
                        let sz: CGFloat = lvl == 1 ? 15.5 : (lvl == 2 ? 14.5 : 13.5)
                        var ly = curY + 4
                        for line in lines {
                            drawLine(line, x: cx + 22, y: ly, role: .semibold, sizePt: sz, color: textPrimary, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                            ly += Float(sz + 6)
                        }
                    }
                    curY += h + 4

                case .mdParagraph(let lines, let role, let h):
                    if curY + h >= threadTop - 40 && curY <= threadBottom + 40 {
                        var ly = curY + 2
                        for line in lines {
                            drawLine(line, x: cx + 22, y: ly, role: role, sizePt: 13.0, color: textPrimary, opacity: splitChatAlpha * 0.94, clipPx: threadClipPx, scale: scale)
                            ly += 19
                        }
                    }
                    curY += h + 6

                case .mdBullet(let marker, let lines, let h):
                    if curY + h >= threadTop - 40 && curY <= threadBottom + 40 {
                        drawLine(marker, x: cx + 24, y: curY + 1, role: .semibold, sizePt: 13.0, color: SIMD4<Float>(0.38, 0.68, 0.99, 0.9), opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                        var ly = curY + 1
                        for line in lines {
                            drawLine(line, x: cx + 40, y: ly, role: .regular, sizePt: 13.0, color: textPrimary, opacity: splitChatAlpha * 0.94, clipPx: threadClipPx, scale: scale)
                            ly += 19
                        }
                    }
                    curY += h + 4

                case .mdCode(let lang, let lines, let h):
                    if curY + h >= threadTop - 40 && curY <= threadBottom + 40 {
                        let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.72), SIMD4<Float>(0.07, 0.10, 0.18, 0.065), light)
                        addSolidRect(
                            x: cx + 20, y: curY, w: cw - 40, h: h,
                            radius: 10, fill: codeBg, border: hairlineColor, borderWidth: 0.75,
                            opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                        )
                        drawLine(lang.uppercased(), x: cx + 31, y: curY + 6, role: .monoMedium, sizePt: 9.5, color: textMuted, opacity: splitChatAlpha * 0.85, clipPx: threadClipPx, scale: scale)
                        var ly = curY + 23
                        for line in lines {
                            drawLine(line, x: cx + 31, y: ly, role: .mono, sizePt: 11.2, color: textPrimary, opacity: splitChatAlpha * 0.92, clipPx: threadClipPx, scale: scale)
                            ly += 16
                        }
                    }
                    curY += h + 10
                }
            }
        }

        // ====================================================================
        // 3. MORPHING COMPOSER RECT (Shared anchor for Sky Turn Deck & AppKit NSTextView!)
        // ====================================================================
        let splitCompRect = CGRect(x: CGFloat(chatX + 18), y: CGFloat(H - composerH - 20), width: CGFloat(chatW - 36), height: CGFloat(composerH))
        let skyCapsuleW: CGFloat = min(520, CGFloat(W) - 48)
        let skyCompRect = CGRect(x: (CGFloat(W) - skyCapsuleW) * 0.5, y: CGFloat(H - composerH - 24), width: skyCapsuleW, height: CGFloat(composerH))
        let capsuleRect = lerpRect(splitCompRect, skyCompRect, t: CGFloat(expRaw))
        state.currentCapsuleRectPt = capsuleRect

        // ====================================================================
        // 4. WALLET-STYLE STACKED SKY TURN CARDS (Layers `.skyBack` & `.skyFront`!)
        // ====================================================================
        let cardsReveal = smoothstep(0.24, 0.84, expClamped) * Float(clamp01(state.skyCardsSpring.position))
        if cardsReveal > 0.01 {
            let turns = state.skyTurnCards()
            let frontTurn = turns.last!
            let backTurn = turns.count > 1 ? turns[turns.count - 2] : nil

            let cardW = Float(capsuleRect.width)
            let cardX = Float(capsuleRect.minX)

            let replyMaxW = CGFloat(cardW - 46)
            let frontReplyLines = atlas.wrapLines(text: frontTurn.reply, role: .regular, sizePt: 13.0, maxWidthPt: replyMaxW, maxLines: 5)
            let hasTools = !frontTurn.tools.isEmpty
            let frontH: Float = 36 + (hasTools ? 28 : 0) + Float(max(1, frontReplyLines.count)) * 18.5 + 14

            let morphLift = (1.0 - cardsReveal) * 28.0
            let frontY = Float(capsuleRect.minY) - 10 - frontH + morphLift

            // Layer `.skyBack`: Peeking / Fanned Back Turn Card
            if let back = backTurn {
                activeLayer = .skyBack
                let fanT = Float(clamp01(state.deckFanSpring.position))
                let backReplyLines = atlas.wrapLines(text: back.reply, role: .regular, sizePt: 12.5, maxWidthPt: replyMaxW, maxLines: 3)
                let backFullH: Float = 34 + Float(max(1, backReplyLines.count)) * 17.5 + 12
                let backH = mixFloat(42, backFullH, fanT)
                let backScale = mixFloat(0.945, 1.0, fanT)
                let backW = cardW * backScale
                let backX = cardX + (cardW - backW) * 0.5
                let backY = frontY - mixFloat(28, backH + 10, fanT)
                let backOpacity = cardsReveal * mixFloat(0.88, 1.0, fanT)
                let backClip = SIMD4<Float>(backX * scale, backY * scale, backW * scale, backH * scale)

                addShadowRect(x: backX, y: backY + 5, w: backW, h: backH, radius: 16, spread: 18, opacity: backOpacity * 0.24, scale: scale)
                addSkyGlassRect(
                    x: backX, y: backY, w: backW, h: backH, radius: 16,
                    fill: glassFill, border: glassBorder, borderWidth: 0.8,
                    opacity: backOpacity, lightMode: light, glassStrength: 1.0, scale: scale
                )

                let backPrompt = atlas.truncateSingleLine(text: back.prompt, role: .medium, sizePt: 12, maxWidthPt: CGFloat(backW - 56))
                drawLine(
                    "⌃  \(backPrompt)",
                    x: backX + 16, y: backY + 10,
                    role: .medium, sizePt: 12, color: skyTextMuted,
                    opacity: backOpacity, clipPx: backClip, scale: scale
                )

                if fanT > 0.25 {
                    var by = backY + 32
                    for line in backReplyLines {
                        drawLine(line, x: backX + 30, y: by, role: .regular, sizePt: 12.5, color: skyTextPrimary, opacity: backOpacity * smoothstep(0.25, 0.8, fanT), clipPx: backClip, scale: scale)
                        by += 17.5
                    }
                }

                if cardsReveal > 0.6 {
                    state.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(backX), y: CGFloat(backY), width: CGFloat(backW), height: CGFloat(max(26, backH))),
                        action: .toggleDeckFan
                    ))
                }
            }

            // Layer `.skyFront`: Active Front Sky Turn Card (occludes back card cleanly!)
            activeLayer = .skyFront
            let frontClip = SIMD4<Float>(cardX * scale, frontY * scale, cardW * scale, frontH * scale)
            addShadowRect(x: cardX, y: frontY + 8, w: cardW, h: frontH, radius: 16, spread: 24, opacity: cardsReveal * 0.30, scale: scale)
            addSkyGlassRect(
                x: cardX, y: frontY, w: cardW, h: frontH, radius: 16,
                fill: glassFill, border: glassBorder, borderWidth: 0.9,
                opacity: cardsReveal, lightMode: light, glassStrength: 1.0, scale: scale
            )

            let statusMarkCol: SIMD4<Float> = state.livePendingCount > 0
                ? SIMD4<Float>(0.98, 0.64, 0.14, 1.0)
                : (frontTurn.streaming ? SIMD4<Float>(0.36, 0.68, 0.99, 1.0) : skyTextMuted)
            addSolidRect(
                x: cardX + 16, y: frontY + 15, w: 8, h: 8,
                radius: 2.5, fill: statusMarkCol, opacity: cardsReveal, scale: scale
            )
            let promptLine = atlas.truncateSingleLine(text: frontTurn.prompt, role: .medium, sizePt: 12.5, maxWidthPt: CGFloat(cardW - 48))
            drawLine(
                promptLine,
                x: cardX + 32, y: frontY + 11,
                role: .medium, sizePt: 12.5, color: skyTextMuted,
                opacity: cardsReveal, clipPx: frontClip, scale: scale
            )

            var cy = frontY + 35
            if hasTools {
                var tx = cardX + 32
                for tool in frontTurn.tools.prefix(4) {
                    let tw = Float(atlas.measureWidth(text: tool, role: .monoMedium, sizePt: 10.5)) + 20
                    if tx + tw > cardX + cardW - 14 { break }
                    let pillBg = mixColor(SIMD4<Float>(0, 0, 0, 0.28), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), light)
                    addSolidRect(x: tx, y: cy, w: tw, h: 20, radius: 10, fill: pillBg, border: hairlineColor, borderWidth: 0.5, opacity: cardsReveal, scale: scale)
                    addSolidRect(x: tx + 7, y: cy + 7.5, w: 5, h: 5, radius: 2.5, fill: SIMD4<Float>(0.34, 0.80, 0.58, 1.0), opacity: cardsReveal, scale: scale)
                    drawLine(tool, x: tx + 15, y: cy + 3.5, role: .monoMedium, sizePt: 10.5, color: skyTextPrimary, opacity: cardsReveal * 0.9, clipPx: frontClip, scale: scale)
                    tx += tw + 6
                }
                cy += 28
            }

            for line in frontReplyLines {
                drawLine(line, x: cardX + 32, y: cy, role: .regular, sizePt: 13.0, color: skyTextPrimary, opacity: cardsReveal, clipPx: frontClip, scale: scale)
                cy += 18.5
            }
        }

        // ====================================================================
        // 5. TOP CHROME LAYER (`.skyTop` — Floating Pills, Exit Pill, Sky Capsule, HUD)
        // ====================================================================
        activeLayer = .skyTop

        // Floating Artifact / Scene Switcher Pills
        do {
            let modes: [ArtifactSceneMode] = [.webOSR, .nativeSurface, .vivid, .white, .dark, .quad]
            let pillH: Float = 26
            let gap: Float = 5
            let expandPillW: Float = expClamped > 0.5 ? 54 : 84
            var totalW: Float = expandPillW + gap
            let modeWidths: [Float] = modes.map { Float(atlas.measureWidth(text: $0.shortLabel, role: .medium, sizePt: 11)) + 16 }
            for w in modeWidths { totalW += w + gap }

            let barX = max(Float(clampedArtRectPt.minX) + 12, Float(clampedArtRectPt.maxX) - totalW - 12)
            let barY = Float(clampedArtRectPt.minY) + 12
            var px = barX

            for (idx, mode) in modes.enumerated() {
                let w = modeWidths[idx]
                let isSel = (mode == state.sceneMode)
                let rect = CGRect(x: CGFloat(px), y: CGFloat(barY), width: CGFloat(w), height: CGFloat(pillH))
                addSkyGlassRect(
                    x: px, y: barY, w: w, h: pillH, radius: 13,
                    fill: glassFill,
                    border: isSel ? SIMD4<Float>(1, 1, 1, 0.45) : glassBorder,
                    borderWidth: isSel ? 1.1 : 0.75,
                    opacity: isSel ? 0.98 : 0.84,
                    lightMode: light, glassStrength: 0.95, scale: scale
                )
                drawLine(
                    mode.shortLabel,
                    x: px + 8, y: barY + 6,
                    role: isSel ? .semibold : .medium, sizePt: 11,
                    color: isSel ? skyTextPrimary : skyTextMuted,
                    opacity: 1.0, scale: scale
                )
                state.hitRegions.append(HitRegion(rectPt: rect, action: .selectScene(mode)))
                px += w + gap
            }

            let rightRect = CGRect(x: CGFloat(px), y: CGFloat(barY), width: CGFloat(expandPillW), height: CGFloat(pillH))
            addSkyGlassRect(
                x: px, y: barY, w: expandPillW, h: pillH, radius: 13,
                fill: glassFill, border: glassBorder, borderWidth: 0.75,
                opacity: 0.92, lightMode: light, glassStrength: 0.95, scale: scale
            )
            if expClamped > 0.5 {
                drawLine(
                    state.lightModeTarget ? "Dark" : "Light",
                    x: px + 13, y: barY + 6,
                    role: .medium, sizePt: 11, color: skyTextPrimary, opacity: 0.95, scale: scale
                )
                state.hitRegions.append(HitRegion(rectPt: rightRect, action: .toggleTheme))
            } else {
                drawLine(
                    "Expand ⌘↵",
                    x: px + 9, y: barY + 6,
                    role: .medium, sizePt: 11, color: skyTextPrimary, opacity: 0.95, scale: scale
                )
                state.hitRegions.append(HitRegion(rectPt: rightRect, action: .toggleFullscreen))
            }
        }

        // Top-left Fullscreen Exit Pill
        let skyAlpha = smoothstep(0.32, 0.88, expClamped)
        if skyAlpha > 0.01 {
            let exitTitle = "← Split · \(state.sceneMode.label)"
            let exitW = Float(atlas.measureWidth(text: exitTitle, role: .medium, sizePt: 11.5)) + 24
            let exitY: Float = 11 - (1.0 - skyAlpha) * 6
            let exitRect = CGRect(x: 84, y: CGFloat(exitY), width: CGFloat(exitW), height: 28)
            addShadowRect(x: 84, y: exitY + 3, w: exitW, h: 28, radius: 14, spread: 18, opacity: skyAlpha * 0.28, scale: scale)
            addSkyGlassRect(
                x: 84, y: exitY, w: exitW, h: 28, radius: 14,
                fill: glassFill, border: glassBorder, borderWidth: 0.85,
                opacity: skyAlpha, lightMode: light, glassStrength: 1.0, scale: scale
            )
            drawLine(exitTitle, x: 96, y: exitY + 7, role: .medium, sizePt: 11.5, color: skyTextPrimary, opacity: skyAlpha, scale: scale)
            if skyAlpha > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: exitRect, action: .toggleFullscreen))
            }
        }

        // Morphing Sky Capsule / Composer Pill
        do {
            let cx = Float(capsuleRect.minX)
            let cy = Float(capsuleRect.minY)
            let cw = Float(capsuleRect.width)
            let ch = Float(capsuleRect.height)
            let capsuleRadius = min(22.0, ch * 0.5)

            addShadowRect(x: cx, y: cy + 6, w: cw, h: ch, radius: capsuleRadius, spread: 20, opacity: 0.28, scale: scale)
            addSkyGlassRect(
                x: cx, y: cy, w: cw, h: ch, radius: capsuleRadius,
                fill: glassFill,
                border: state.composerFocused ? SIMD4<Float>(1, 1, 1, 0.42) : glassBorder,
                borderWidth: state.composerFocused ? 1.15 : 0.85,
                opacity: 1.0,
                lightMode: light,
                glassStrength: mixFloat(0.65, 1.0, expClamped),
                scale: scale
            )

            // Luminous Pearl Sky Orb (Mode 2)
            let orbState: Float = state.livePendingCount > 0 ? 2 : (state.livePhase == "working" ? 1 : 0)
            let orbY = cy + ch - 32
            let orbRect = CGRect(x: CGFloat(cx + 12), y: CGFloat(orbY), width: 20, height: 20)
            layerUI[activeLayer.rawValue].append(UIInstanceGPU(
                rect: SIMD4<Float>(Float(orbRect.minX) * scale, Float(orbRect.minY) * scale, 20 * scale, 20 * scale),
                clipRect: .zero,
                fillColor: .zero,
                borderColor: .zero,
                params0: SIMD4<Float>(10 * scale, 0, 2, 1.0),
                params1: SIMD4<Float>(light, 1.0, Float(state.elapsedTime), orbState)
            ))
            if expClamped > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: orbRect.insetBy(dx: -4, dy: -4), action: .toggleSkyCards))
            }

            let hasDraft = !state.composerText.isEmpty || !state.markedText.isEmpty
            var rightEdge = cx + cw - 10
            if hasDraft {
                let sendRect = CGRect(x: CGFloat(rightEdge - 26), y: CGFloat(cy + ch - 35), width: 26, height: 26)
                addSolidRect(
                    x: Float(sendRect.minX), y: Float(sendRect.minY), w: 26, h: 26,
                    radius: 13, fill: SIMD4<Float>(0.32, 0.60, 0.98, 0.88),
                    border: SIMD4<Float>(1, 1, 1, 0.35), borderWidth: 0.75, opacity: 1.0, scale: scale
                )
                drawLine("↑", x: Float(sendRect.minX) + 9, y: Float(sendRect.minY) + 5, role: .semibold, sizePt: 13, color: SIMD4<Float>(1, 1, 1, 0.98), opacity: 1.0, scale: scale)
                state.hitRegions.append(HitRegion(rectPt: sendRect, action: .sendPrompt))
                rightEdge -= 34
            } else {
                let badge = state.activeSession?.backendBadge ?? "Claude"
                let badgeW = Float(atlas.measureWidth(text: badge, role: .medium, sizePt: 10.5)) + 16
                let badgeRect = CGRect(x: CGFloat(rightEdge - badgeW), y: CGFloat(cy + ch - 33), width: CGFloat(badgeW), height: 22)
                let microBg = mixColor(SIMD4<Float>(1, 1, 1, 0.12), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), light)
                addSolidRect(
                    x: Float(badgeRect.minX), y: Float(badgeRect.minY), w: badgeW, h: 22,
                    radius: 7, fill: microBg, border: glassBorder, borderWidth: 0.5, opacity: 0.92, scale: scale
                )
                drawLine(badge, x: Float(badgeRect.minX) + 8, y: Float(badgeRect.minY) + 4, role: .medium, sizePt: 10.5, color: skyTextPrimary, opacity: 0.9, scale: scale)
                rightEdge -= (badgeW + 6)

                if expClamped > 0.5 {
                    let cardsLbl = state.skyCardsVisible ? (state.skyDeckFanned ? "Stack" : "Deck") : "Cards"
                    let cW = Float(atlas.measureWidth(text: cardsLbl, role: .medium, sizePt: 10.5)) + 16
                    let cRect = CGRect(x: CGFloat(rightEdge - cW), y: CGFloat(cy + ch - 33), width: CGFloat(cW), height: 22)
                    addSolidRect(
                        x: Float(cRect.minX), y: Float(cRect.minY), w: cW, h: 22,
                        radius: 7, fill: microBg, border: glassBorder, borderWidth: 0.5, opacity: 0.92, scale: scale
                    )
                    drawLine(cardsLbl, x: Float(cRect.minX) + 8, y: Float(cRect.minY) + 4, role: .medium, sizePt: 10.5, color: skyTextPrimary, opacity: 0.9, scale: scale)
                    state.hitRegions.append(HitRegion(
                        rectPt: cRect,
                        action: state.skyCardsVisible ? .toggleDeckFan : .toggleSkyCards
                    ))
                    rightEdge -= (cW + 6)
                }
            }

            let inputLeft = cx + 42
            let inputMaxW = max(60, rightEdge - inputLeft - 6)
            let inputRectPt = CGRect(x: CGFloat(inputLeft), y: CGFloat(cy + 10), width: CGFloat(inputMaxW), height: CGFloat(ch - 18))
            state.currentComposerInputRectPt = inputRectPt

            let fullDraft = state.composerText + state.markedText
            if fullDraft.isEmpty {
                let placeholder: String
                if let note = state.composerStatusNote, state.elapsedTime < state.composerStatusExpiry {
                    placeholder = note
                } else {
                    let sTitle = state.activeSession?.title ?? "Superspace"
                    placeholder = "Ask \(atlas.truncateSingleLine(text: sTitle, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(inputMaxW - 44)))…"
                }
                let inputClip = SIMD4<Float>(inputLeft * scale, cy * scale, inputMaxW * scale, ch * scale)
                drawLine(placeholder, x: inputLeft, y: cy + 13, role: .regular, sizePt: 13.5, color: skyTextMuted, opacity: 0.78, clipPx: inputClip, scale: scale)
            } else if !useNativeOverlayComposer {
                // Fallback Metal text draw when running headless capture without AppKit overlay text
                let inputClip = SIMD4<Float>(inputLeft * scale, cy * scale, inputMaxW * scale, ch * scale)
                drawLine(fullDraft, x: inputLeft, y: cy + 13, role: .regular, sizePt: 13.5, color: skyTextPrimary, opacity: 1.0, clipPx: inputClip, scale: scale)
            }

            state.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(inputLeft - 4), y: CGFloat(cy), width: CGFloat(inputMaxW + 8), height: CGFloat(ch)),
                action: .focusComposer
            ))
        }

        // Loading / fallback note when in Web OSR mode before first Chromium IOSurface arrives
        if state.sceneMode == .webOSR && osrBridge.latestTexture == nil {
            let msg = osrBridge.isAvailable ? "Booting Chromium GPU IOSurface…" : osrBridge.statusNote
            let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 12.5))
            let mx = Float(clampedArtRectPt.midX) - mw * 0.5
            let my = Float(clampedArtRectPt.midY) - 8
            drawLine(msg, x: mx, y: my, role: .medium, sizePt: 12.5, color: textMuted, opacity: 0.85, scale: scale)
        }

        // Optional 120Hz Telemetry HUD (Toggle with Cmd+I or --hud)
        if state.showHud {
            let hz = state.lastPresentedIntervalMs > 0.1 ? Int((1000.0 / state.lastPresentedIntervalMs).rounded()) : 120
            let osrTag = state.osrFramesReceived > 0 ? " · OSR \(state.osrFramesReceived)f" : ""
            let hudText = String(format: "%d Hz · Pres %.2f ms · GPU %.2f ms · Idle %d%@", hz, state.lastPresentedIntervalMs, state.lastGpuTimeMs, state.idleSuspensionCount, osrTag)
            let hudW = Float(atlas.measureWidth(text: hudText, role: .mono, sizePt: 10.5)) + 20
            let hudX = (W - hudW) * 0.5
            let hudY: Float = 12
            addSkyGlassRect(
                x: hudX, y: hudY, w: hudW, h: 24, radius: 12,
                fill: glassFill, border: glassBorder, borderWidth: 0.75,
                opacity: 0.92, lightMode: light, glassStrength: 0.95, scale: scale
            )
            drawLine(hudText, x: hudX + 10, y: hudY + 5, role: .mono, sizePt: 10.5, color: skyTextPrimary, opacity: 0.92, scale: scale)
        }

        return FrameLayoutInfo(
            artifactRectPx: SIMD4<Float>(
                Float(clampedArtRectPt.minX) * scale,
                Float(clampedArtRectPt.minY) * scale,
                Float(clampedArtRectPt.width) * scale,
                Float(clampedArtRectPt.height) * scale
            ),
            artifactRadiusPx: artRadiusPt * scale
        )
    }

    // MARK: - Native Metal Tier-1 `Surface` & Markdown `Document` Renderer (Pass 0B)

    private func buildNativeArtifactLayer(
        state: WorkspaceState,
        rectPt: CGRect,
        radiusPt: Float,
        light: Float,
        textPrimary: SIMD4<Float>,
        textSecondary: SIMD4<Float>,
        textMuted: SIMD4<Float>,
        hairlineColor: SIMD4<Float>,
        scale: Float
    ) {
        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)

        let cardBg = mixColor(SIMD4<Float>(0.042, 0.052, 0.082, 0.98), SIMD4<Float>(0.975, 0.982, 0.994, 0.98), light)
        let innerCardBg = mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.06, 0.10, 0.18, 0.04), light)
        let artClip = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        // Squircle backing inside Pass 0B
        addSolidRect(
            x: ax, y: ay, w: aw, h: ah,
            radius: radiusPt, fill: cardBg,
            border: hairlineColor, borderWidth: radiusPt > 1 ? 1.0 : 0,
            opacity: 1.0, scale: scale
        )

        let art = state.selectedArtifact ?? WorkspaceState.defaultNativeSurface
        let contentW = min(aw - 56, 760)
        let leftX = ax + (aw - contentW) * 0.5
        var y = ay + 56 - Float(state.artifactScrollY)
        func isVisible(_ blockY: Float, _ blockH: Float) -> Bool {
            blockY + blockH >= ay - 40 && blockY <= ay + ah + 40
        }

        // Header
        if isVisible(y, 46) {
            drawLine(art.kind.uppercased(), x: leftX, y: y, role: .semibold, sizePt: 10, color: SIMD4<Float>(0.38, 0.68, 0.99, 0.92), opacity: 1.0, clipPx: artClip, scale: scale)
            drawLine(
                atlas.truncateSingleLine(text: art.title, role: .semibold, sizePt: 19, maxWidthPt: CGFloat(contentW)),
                x: leftX, y: y + 18, role: .semibold, sizePt: 19, color: textPrimary, opacity: 1.0, clipPx: artClip, scale: scale
            )
        }
        y += 46

        if let payload = art.surfacePayload {
            if let sub = payload.subtitle {
                if isVisible(y, 24) {
                    drawLine(
                        atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(contentW)),
                        x: leftX, y: y, role: .regular, sizePt: 12.5, color: textMuted, opacity: 1.0, clipPx: artClip, scale: scale
                    )
                }
                y += 24
            }

            func toneColor(_ tone: String) -> SIMD4<Float> {
                switch tone {
                case "good": return SIMD4<Float>(0.24, 0.82, 0.56, 0.95)
                case "warn": return SIMD4<Float>(0.98, 0.64, 0.14, 0.95)
                case "bad": return SIMD4<Float>(0.96, 0.34, 0.34, 0.95)
                case "accent": return SIMD4<Float>(0.36, 0.68, 0.99, 0.95)
                default: return textSecondary
                }
            }

            for block in payload.blocks {
                switch block {
                case .metrics(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let blockH: Float = titleH + 82
                    if isVisible(y, blockH) {
                        var by = y
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: by, role: .semibold, sizePt: 10, color: textMuted, opacity: 0.9, clipPx: artClip, scale: scale)
                            by += 18
                        }
                        let cols = max(1, min(items.count, 3))
                        let gap: Float = 10
                        let itemW = (contentW - gap * Float(cols - 1)) / Float(cols)
                        for (idx, it) in items.prefix(3).enumerated() {
                            let ix = leftX + Float(idx) * (itemW + gap)
                            addSolidRect(x: ix, y: by, w: itemW, h: 68, radius: 12, fill: innerCardBg, border: hairlineColor, borderWidth: 0.75, opacity: 1.0, clipPx: artClip, scale: scale)
                            drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(itemW - 22)), x: ix + 12, y: by + 10, role: .medium, sizePt: 10.5, color: textMuted, opacity: 1.0, clipPx: artClip, scale: scale)
                            drawLine(atlas.truncateSingleLine(text: it.value, role: .semibold, sizePt: 20, maxWidthPt: CGFloat(itemW - 22)), x: ix + 12, y: by + 28, role: .semibold, sizePt: 20, color: textPrimary, opacity: 1.0, clipPx: artClip, scale: scale)
                            if let d = it.delta {
                                let dw = Float(atlas.measureWidth(text: d, role: .monoMedium, sizePt: 10))
                                drawLine(d, x: ix + itemW - dw - 12, y: by + 11, role: .monoMedium, sizePt: 10, color: toneColor(it.tone), opacity: 0.95, clipPx: artClip, scale: scale)
                            }
                        }
                    }
                    y += blockH

                case .bars(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let boxH = Float(items.count) * 34 + 16
                    let blockH = titleH + boxH + 16
                    if isVisible(y, blockH) {
                        var cy = y
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: textMuted, opacity: 0.9, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                        addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: hairlineColor, borderWidth: 0.75, opacity: 1.0, clipPx: artClip, scale: scale)
                        var by = cy + 11
                        for it in items {
                            drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 11.5, maxWidthPt: CGFloat(contentW - 100)), x: leftX + 14, y: by, role: .medium, sizePt: 11.5, color: textPrimary, opacity: 0.94, clipPx: artClip, scale: scale)
                            let valW = Float(atlas.measureWidth(text: it.display, role: .monoMedium, sizePt: 11))
                            drawLine(it.display, x: leftX + contentW - valW - 14, y: by, role: .monoMedium, sizePt: 11, color: textSecondary, opacity: 0.9, clipPx: artClip, scale: scale)
                            let trackW = contentW - 28
                            let frac = Float(max(0.04, min(1.0, it.value / max(it.maxVal, 0.001))))
                            addSolidRect(x: leftX + 14, y: by + 18, w: trackW, h: 5, radius: 2.5, fill: hairlineColor, opacity: 1.0, clipPx: artClip, scale: scale)
                            addSolidRect(x: leftX + 14, y: by + 18, w: trackW * frac, h: 5, radius: 2.5, fill: toneColor(it.tone), opacity: 0.92, clipPx: artClip, scale: scale)
                            by += 34
                        }
                    }
                    y += blockH

                case .compare(let title, let cols, let rows):
                    let titleH: Float = title != nil ? 18 : 0
                    let boxH = 30 + Float(rows.count) * 30 + 8
                    let blockH = titleH + boxH + 16
                    if isVisible(y, blockH) {
                        var cy = y
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: textMuted, opacity: 0.9, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                        addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: hairlineColor, borderWidth: 0.75, opacity: 1.0, clipPx: artClip, scale: scale)
                        let colCount = max(1, cols.count + 1)
                        let colW = (contentW - 28) / Float(colCount)
                        var ry = cy + 9
                        drawLine("ENGINE", x: leftX + 14, y: ry, role: .semibold, sizePt: 10, color: textMuted, opacity: 0.85, clipPx: artClip, scale: scale)
                        for (ci, col) in cols.enumerated() {
                            drawLine(col.uppercased(), x: leftX + 14 + Float(ci + 1) * colW, y: ry, role: .semibold, sizePt: 10, color: textMuted, opacity: 0.85, clipPx: artClip, scale: scale)
                        }
                        ry += 22
                        for row in rows {
                            addSolidRect(x: leftX + 12, y: ry - 4, w: contentW - 24, h: 0.5, radius: 0, fill: hairlineColor, opacity: 1.0, clipPx: artClip, scale: scale)
                            drawLine(atlas.truncateSingleLine(text: row.label, role: .medium, sizePt: 12, maxWidthPt: CGFloat(colW - 8)), x: leftX + 14, y: ry + 3, role: .medium, sizePt: 12, color: textPrimary, opacity: 0.95, clipPx: artClip, scale: scale)
                            for (ci, cell) in row.cells.enumerated() {
                                drawLine(atlas.truncateSingleLine(text: cell, role: .regular, sizePt: 12, maxWidthPt: CGFloat(colW - 8)), x: leftX + 14 + Float(ci + 1) * colW, y: ry + 3, role: .regular, sizePt: 12, color: textSecondary, opacity: 0.92, clipPx: artClip, scale: scale)
                            }
                            ry += 30
                        }
                    }
                    y += blockH

                case .steps(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let itemsH: Float = items.reduce(0) { $0 + ($1.detail != nil ? 38 : 24) }
                    let blockH = titleH + itemsH + 8
                    if isVisible(y, blockH) {
                        var cy = y
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: textMuted, opacity: 0.9, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                        for st in items {
                            let stepH: Float = st.detail != nil ? 38 : 24
                            if isVisible(cy, stepH) {
                                let dotC: SIMD4<Float> = st.status == "done" ? SIMD4<Float>(0.24, 0.82, 0.56, 1.0) : (st.status == "active" ? SIMD4<Float>(0.36, 0.68, 0.99, 1.0) : textMuted)
                                addSolidRect(x: leftX + 4, y: cy + 5, w: 8, h: 8, radius: 4, fill: dotC, opacity: 1.0, clipPx: artClip, scale: scale)
                                drawLine(atlas.truncateSingleLine(text: st.title, role: .medium, sizePt: 12.5, maxWidthPt: CGFloat(contentW - 24)), x: leftX + 20, y: cy, role: .medium, sizePt: 12.5, color: textPrimary, opacity: 0.95, clipPx: artClip, scale: scale)
                                if let det = st.detail {
                                    drawLine(atlas.truncateSingleLine(text: det, role: .regular, sizePt: 11.5, maxWidthPt: CGFloat(contentW - 24)), x: leftX + 20, y: cy + 17, role: .regular, sizePt: 11.5, color: textMuted, opacity: 0.9, clipPx: artClip, scale: scale)
                                }
                            }
                            cy += stepH
                        }
                    }
                    y += blockH

                case .kv(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let blockH = titleH + Float(items.count) * 22 + 10
                    if isVisible(y, blockH) {
                        var cy = y
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: textMuted, opacity: 0.9, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                        for kv in items {
                            if isVisible(cy, 22) {
                                drawLine(kv.key, x: leftX, y: cy, role: .medium, sizePt: 12, color: textMuted, opacity: 0.9, clipPx: artClip, scale: scale)
                                drawLine(atlas.truncateSingleLine(text: kv.value, role: kv.mono ? .mono : .regular, sizePt: 12, maxWidthPt: CGFloat(contentW - 150)), x: leftX + 150, y: cy, role: kv.mono ? .mono : .regular, sizePt: 12, color: textPrimary, opacity: 0.95, clipPx: artClip, scale: scale)
                            }
                            cy += 22
                        }
                    }
                    y += blockH

                case .callout(let title, let body, let tone):
                    let lines = atlas.wrapLines(text: body, role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(contentW - 32), maxLines: 5)
                    let boxH = (title != nil ? 24 : 8) + Float(max(1, lines.count)) * 18 + 14
                    let blockH = boxH + 14
                    if isVisible(y, blockH) {
                        let accent = toneColor(tone)
                        addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: SIMD4<Float>(accent.x, accent.y, accent.z, 0.35), borderWidth: 0.85, opacity: 1.0, clipPx: artClip, scale: scale)
                        var cy = y + 10
                        if let t = title {
                            drawLine(t, x: leftX + 14, y: cy, role: .semibold, sizePt: 12.5, color: accent, opacity: 1.0, clipPx: artClip, scale: scale)
                            cy += 20
                        }
                        for ln in lines {
                            drawLine(ln, x: leftX + 14, y: cy, role: .regular, sizePt: 12.5, color: textPrimary, opacity: 0.92, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                    }
                    y += blockH
                }
            }
        } else {
            // Render Markdown `document` / `diff` / `decision` artifact natively!
            let mdBlocks = MarkdownParser.parse(art.content.isEmpty ? "Empty artifact." : art.content)
            for mb in mdBlocks {
                switch mb {
                case .heading(let lvl, let txt):
                    let sz: CGFloat = lvl == 1 ? 16 : (lvl == 2 ? 14.5 : 13.5)
                    let lines = atlas.wrapLines(text: txt, role: .semibold, sizePt: sz, maxWidthPt: CGFloat(contentW), maxLines: 4)
                    let lineH = Float(sz + 7)
                    let blockH = Float(lines.count) * lineH + 4
                    if isVisible(y, blockH) {
                        var ly = y
                        for ln in lines {
                            drawLine(ln, x: leftX, y: ly, role: .semibold, sizePt: sz, color: textPrimary, opacity: 1.0, clipPx: artClip, scale: scale)
                            ly += lineH
                        }
                    }
                    y += blockH
                case .paragraph(let txt, let isBold):
                    let lines = atlas.wrapLines(text: txt, role: isBold ? .medium : .regular, sizePt: 13.5, maxWidthPt: CGFloat(contentW), maxLines: 16)
                    let blockH = Float(lines.count) * 20 + 8
                    if isVisible(y, blockH) {
                        var ly = y
                        for ln in lines {
                            drawLine(ln, x: leftX, y: ly, role: isBold ? .medium : .regular, sizePt: 13.5, color: textPrimary, opacity: 0.93, clipPx: artClip, scale: scale)
                            ly += 20
                        }
                    }
                    y += blockH
                case .bullet(let txt, let marker):
                    let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(contentW - 20), maxLines: 8)
                    let blockH = Float(lines.count) * 20 + 4
                    if isVisible(y, blockH) {
                        drawLine(marker, x: leftX + 2, y: y, role: .semibold, sizePt: 13.5, color: SIMD4<Float>(0.38, 0.68, 0.99, 0.92), opacity: 1.0, clipPx: artClip, scale: scale)
                        var ly = y
                        for ln in lines {
                            drawLine(ln, x: leftX + 18, y: ly, role: .regular, sizePt: 13.5, color: textPrimary, opacity: 0.93, clipPx: artClip, scale: scale)
                            ly += 20
                        }
                    }
                    y += blockH
                case .codeBlock(let lang, let lines):
                    let boxH = 24 + Float(max(1, lines.count)) * 16.5 + 10
                    let blockH = boxH + 12
                    if isVisible(y, blockH) {
                        addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 10, fill: innerCardBg, border: hairlineColor, borderWidth: 0.75, opacity: 1.0, clipPx: artClip, scale: scale)
                        drawLine(lang.uppercased(), x: leftX + 12, y: y + 6, role: .monoMedium, sizePt: 9.5, color: textMuted, opacity: 0.85, clipPx: artClip, scale: scale)
                        var ly = y + 23
                        for ln in lines {
                            if isVisible(ly, 16.5) {
                                drawLine(atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.5, maxWidthPt: CGFloat(contentW - 24)), x: leftX + 12, y: ly, role: .mono, sizePt: 11.5, color: textPrimary, opacity: 0.92, clipPx: artClip, scale: scale)
                            }
                            ly += 16.5
                        }
                    }
                    y += blockH
                }
            }
        }

        let totalNativeH = (y + Float(state.artifactScrollY)) - ay + 90
        state.artifactMaxScrollY = Double(max(0, totalNativeH - ah))
    }

    // MARK: - Primitive Builders (Write into Active Z-Layer)

    private func addSolidRect(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        fill: SIMD4<Float>,
        border: SIMD4<Float> = .zero,
        borderWidth: Float = 0,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero,
        scale: Float
    ) {
        layerUI[activeLayer.rawValue].append(UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            clipRect: clipPx,
            fillColor: fill,
            borderColor: border,
            params0: SIMD4<Float>(radius * scale, borderWidth * scale, 0, opacity),
            params1: .zero
        ))
    }

    private func addSkyGlassRect(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        fill: SIMD4<Float>,
        border: SIMD4<Float>,
        borderWidth: Float,
        opacity: Float,
        lightMode: Float,
        glassStrength: Float,
        scale: Float
    ) {
        layerUI[activeLayer.rawValue].append(UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            clipRect: .zero,
            fillColor: fill,
            borderColor: border,
            params0: SIMD4<Float>(radius * scale, borderWidth * scale, 1, opacity),
            params1: SIMD4<Float>(lightMode, glassStrength, 0, 0)
        ))
    }

    private func addShadowRect(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        spread: Float,
        opacity: Float,
        scale: Float
    ) {
        layerUI[activeLayer.rawValue].append(UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            clipRect: .zero,
            fillColor: SIMD4<Float>(0, 0, 0, 1.0),
            borderColor: .zero,
            params0: SIMD4<Float>(radius * scale, spread * scale, 3, opacity),
            params1: .zero
        ))
    }

    private func drawLine(
        _ text: String,
        x: Float, y: Float,
        role: FontRole,
        sizePt: CGFloat,
        color: SIMD4<Float>,
        opacity: Float,
        clipPx: SIMD4<Float> = .zero,
        scale: Float
    ) {
        guard !text.isEmpty, opacity > 0.005 else { return }
        guard let entry = atlas.entry(for: text, role: role, sizePt: sizePt, backingScale: CGFloat(scale)) else { return }

        let x0 = (x - 2.0) * scale
        let y0 = (y - 2.0) * scale
        let x1 = x0 + entry.widthPt * scale
        let y1 = y0 + entry.heightPt * scale

        let c = SIMD4<Float>(color.x, color.y, color.z, color.w * opacity)
        let idx = activeLayer.rawValue

        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(entry.u0, entry.v0), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(entry.u1, entry.v0), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(entry.u0, entry.v1), color: c, clipRect: clipPx))

        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(entry.u1, entry.v0), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(entry.u1, entry.v1), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(entry.u0, entry.v1), color: c, clipRect: clipPx))
    }

    // MARK: - Math Helpers

    private func clamp01(_ v: Double) -> Double { max(0.0, min(1.0, v)) }

    private func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
        let t = max(0.0, min(1.0, (x - edge0) / max(edge1 - edge0, 1e-5)))
        return t * t * (3.0 - 2.0 * t)
    }

    private func mixFloat(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

    private func mixColor(_ a: SIMD4<Float>, _ b: SIMD4<Float>, _ t: Float) -> SIMD4<Float> { a + (b - a) * t }

    private func lerpRect(_ a: CGRect, _ b: CGRect, t: CGFloat) -> CGRect {
        CGRect(
            x: a.origin.x + (b.origin.x - a.origin.x) * t,
            y: a.origin.y + (b.origin.y - a.origin.y) * t,
            width: a.size.width + (b.size.width - a.size.width) * t,
            height: a.size.height + (b.size.height - a.size.height) * t
        )
    }

    // MARK: - PNG Readback for Deterministic Visual Proofs

    private func saveBGRA8TextureToPNG(texture: MTLTexture, path: String) {
        let w = texture.width
        let h = texture.height
        let bytesPerRow = w * 4
        var bgra = [UInt8](repeating: 0, count: bytesPerRow * h)
        texture.getBytes(&bgra, bytesPerRow: bytesPerRow, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

        var rgba = [UInt8](repeating: 255, count: bytesPerRow * h)
        for i in stride(from: 0, to: bgra.count, by: 4) {
            rgba[i + 0] = bgra[i + 2]
            rgba[i + 1] = bgra[i + 1]
            rgba[i + 2] = bgra[i + 0]
            rgba[i + 3] = 255
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cgImage = CGImage(
                width: w, height: h,
                bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                space: colorSpace, bitmapInfo: bitmapInfo,
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { return }

        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cgImage, nil)
            CGImageDestinationFinalize(dest)
        }
    }
}
