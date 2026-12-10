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
    case nativeArtifact = 0 // Drawn inside Pass 0B (`sceneTex`) so Sky Smoke blurs native surfaces, diffs & terminal!
    case base = 1           // Sidebar + Markdown Chat Thread
    case skyBack = 2        // Peeking/fanned Wallet back turn card
    case skyFront = 3       // Active Wallet front turn card + Floating Liquid Glass Approval/Question/Plan card
    case skyTop = 4         // Morphing Sky Capsule + Top Stage Pills + Search Bar + Exit Pill + HUD
}

// MARK: - High-Efficiency 120Hz Metal Compositor

final class MetalRenderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let atlas: CoreTextAtlas
    let osrBridge: ChromiumOSRBridge
    let terminalPTY = NativeTerminalPTY()
    let selection = NativeTextSelectionController()
    let chatVirtualizer = ChatVirtualizer()
    let commandPalette = CommandPaletteController()

    var onTerminalResize: ((Int, Int) -> Void)?
    var isRemoteTerminalConnected: Bool = false
    var remoteTerminalStatusLabel: String? = nil
    private(set) var lastCommandPaletteRectPt: CGRect = .zero

    private let contoursPipeline: MTLRenderPipelineState
    private let artifactPipeline: MTLRenderPipelineState
    private let artifactTexturePipeline: MTLRenderPipelineState
    private let blitPipeline: MTLRenderPipelineState
    private let uiPipeline: MTLRenderPipelineState
    private let textPipeline: MTLRenderPipelineState

    // Triple buffering semaphore + dynamically growable GPU ring buffers (multiple-of-6 text cap so quads never truncate!)
    private let inflightSemaphore = DispatchSemaphore(value: 3)
    private var ringSlot: Int = 0
    private var uiBuffers: [MTLBuffer] = []
    private var textBuffers: [MTLBuffer] = []
    private var uiBufferCapacities: [Int] = []
    private var textBufferCapacities: [Int] = []
    private let initialMaxUIInstances = 2048
    private let hardMaxUIInstances = 16384
    private let initialMaxTextVertices = 98304 // 16384 * 6 (exact multiple of 6)
    private let hardMaxTextVertices = 524280   // 87380 * 6 (exact multiple of 6 for per-glyph quads)

    // Offscreen render targets (12Hz cached Quarter-Res Contours + Single Scissored Quarter-Res Glass Backdrop + 2x2 dummy fallback)
    private let fallbackGlassTex: MTLTexture
    private var contoursHalfTex: MTLTexture?
    private var blurQuarter: MTLTexture?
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

    // Per-frame active glass rects in pixels for scissored Dual-Kawase blur (~75-85% pixel fill reduction!)
    private var glassRectsPx: [CGRect] = []

    // Settled terminal grid size tracking so PTY resize happens cleanly without churn
    private var lastTerminalGridSize: (cols: Int, rows: Int) = (0, 0)

    var currentTerminalGridSize: (cols: Int, rows: Int) {
        (lastTerminalGridSize.cols > 0 && lastTerminalGridSize.rows > 0) ? lastTerminalGridSize : (100, 28)
    }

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
        self.blitPipeline = try makePipe(vertex: "fullscreenVertex", fragment: "blitSceneFragment", blending: false)
        self.uiPipeline = try makePipe(vertex: "uiSurfaceVertex", fragment: "uiSurfaceFragment", blending: true)
        self.textPipeline = try makePipe(vertex: "textVertex", fragment: "textFragment", blending: true)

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

        for i in 0..<layerUI.count {
            layerUI[i].reserveCapacity(512)
            layerText[i].reserveCapacity(8192)
        }
        glassRectsPx.reserveCapacity(16)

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
    }

    private func ensureTargets(width: Int, height: Int, needCapture: Bool) {
        let w = max(width, 4)
        let h = max(height, 4)
        if cachedTexSize.0 == w && cachedTexSize.1 == h && blurQuarter != nil && (!needCapture || captureTex != nil) {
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

        contoursHalfTex = makeTex(w / 4, h / 4)
        blurQuarter = makeTex(w / 4, h / 4)
        captureTex = needCapture ? makeTex(w, h, shared: true) : nil
        lastContoursSize = (0, 0)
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
              let blurQuarter = blurQuarter else {
            inflightSemaphore.signal()
            return false
        }

        let targetTex: MTLTexture = (wantCapture ? captureTex : nil) ?? drawable.texture

        // Proactively reset glyph atlas BEFORE frame geometry if nearly full (>80%)
        atlas.resetIfNearlyFull()

        let clearPerFrameLists = {
            for i in 0..<self.layerUI.count {
                self.layerUI[i].removeAll(keepingCapacity: true)
                self.layerText[i].removeAll(keepingCapacity: true)
            }
            self.glassRectsPx.removeAll(keepingCapacity: true)
            state.hitRegions.removeAll(keepingCapacity: true)
        }

        // Clear per-layer draw lists & scissored glass rects
        clearPerFrameLists()

        // Update OSR status snapshot on state
        state.osrAvailable = osrBridge.isAvailable
        state.osrFramesReceived = osrBridge.frameCount
        state.osrStatusNote = osrBridge.statusNote

        let scale = Float(backingScale)
        let atlasResetBefore = atlas.resetCount
        var layoutInfo = buildFrameGeometry(
            state: state,
            sizePt: sizePt,
            scale: scale,
            useNativeOverlayComposer: useNativeOverlayComposer
        )
        // If an emergency mid-frame atlas reset still occurred, rebuild geometry ONCE on the fresh atlas
        // so zero vertices ever reference UVs from a previous atlas generation!
        if atlas.resetCount != atlasResetBefore {
            clearPerFrameLists()
            layoutInfo = buildFrameGeometry(
                state: state,
                sizePt: sizePt,
                scale: scale,
                useNativeOverlayComposer: useNativeOverlayComposer
            )
        }

        // Sync Chromium OSR viewport size lazily when a `.web` slot is open and settled
        if let webSlot = layoutInfo.webSlot, osrBridge.isRunning && state.expansionSpring.isSettled {
            osrBridge.updateViewportSize(
                widthPt: Int(webSlot.rectPt.width.rounded()),
                heightPt: Int(webSlot.rectPt.height.rounded())
            )
        }

        let currentSlot = ringSlot
        ringSlot = (ringSlot + 1) % 3

        // Flatten all layers into triple-buffered GPU ring buffers ONCE (zero per-frame allocations!)
        let batchRanges = uploadLayerBuffers(slot: currentSlot)

        // Merge active Sky Glass rects into up to 6 scissored bands
        let glassBandsPx = computeMergedGlassBands(pxW: pxW, pxH: pxH, scale: scale)

        // === PASS 0A: 30Hz Cached Half-Res Contours Atmosphere (dfdx hardware normals!) ===
        let expClamped = Float(clamp01(state.expansionSpring.position))
        let lightMode = Float(state.themeSpring.position)

        let fullyCoveredByOpaqueSlot: Bool = {
            if let ws = layoutInfo.webSlot, osrBridge.latestTexture != nil,
               ws.rectPx.x <= 0.5 && ws.rectPx.y <= 0.5 &&
               ws.rectPx.z >= Float(pxW) - 0.5 && ws.rectPx.w >= Float(pxH) - 0.5 &&
               ws.radiusPx < 0.25 {
                return true
            }
            if let ss = layoutInfo.shaderSlot,
               ss.rectPx.x <= 0.5 && ss.rectPx.y <= 0.5 &&
               ss.rectPx.z >= Float(pxW) - 0.5 && ss.rectPx.w >= Float(pxH) - 0.5 &&
               ss.radiusPx < 0.25 {
                return true
            }
            return false
        }()

        let didContours = !fullyCoveredByOpaqueSlot && contoursHalfTex != nil && (
            (lastContoursSize.0 != contoursHalfTex!.width || lastContoursSize.1 != contoursHalfTex!.height) ||
            abs(lightMode - lastContoursLightMode) > 0.025 ||
            (state.elapsedTime - lastContoursRenderTime) >= (1.0 / 12.0) ||
            wantCapture
        )
        if didContours, let cTex = contoursHalfTex {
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

        // Helper that encodes the exact Pass 0B backdrop (Contours + Native Companion Slots + Web IOSurface + Shaders)
        // into ANY target texture (either quarter-res `blurQuarter` for scissored Sky Smoke, OR full-res `drawable`!).
        let encodeBackdropContent: (MTLRenderCommandEncoder) -> Void = { enc in
            if !fullyCoveredByOpaqueSlot, let cTex = self.contoursHalfTex {
                enc.setRenderPipelineState(self.blitPipeline)
                enc.setFragmentTexture(cTex, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }

            var res = SIMD2<Float>(Float(pxW), Float(pxH))
            self.encodeLayerDraw(
                enc: enc,
                layerIndex: RenderLayer.nativeArtifact.rawValue,
                ranges: batchRanges,
                slot: currentSlot,
                res: &res,
                blurTex: self.contoursHalfTex ?? self.fallbackGlassTex
            )

            if let ws = layoutInfo.webSlot, ws.opacity > 0.01 {
                if let wTex = self.osrBridge.latestTexture {
                    var artU = ArtifactUniformsGPU(
                        resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
                        rectOrigin: SIMD2<Float>(ws.rectPx.x, ws.rectPx.y),
                        rectSize: SIMD2<Float>(ws.rectPx.z, ws.rectPx.w),
                        cornerRadius: ws.radiusPx,
                        time: Float(state.elapsedTime),
                        sceneMode: 4,
                        lightMode: lightMode,
                        expansion: expClamped,
                        backingScale: scale,
                        texSize: SIMD2<Float>(Float(wTex.width), Float(wTex.height))
                    )
                    enc.setRenderPipelineState(self.artifactTexturePipeline)
                    enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.setFragmentTexture(wTex, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                } else {
                    var artU = ArtifactUniformsGPU(
                        resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
                        rectOrigin: SIMD2<Float>(ws.rectPx.x, ws.rectPx.y),
                        rectSize: SIMD2<Float>(ws.rectPx.z, ws.rectPx.w),
                        cornerRadius: ws.radiusPx,
                        time: Float(state.elapsedTime),
                        sceneMode: 2.0,
                        lightMode: lightMode,
                        expansion: expClamped,
                        backingScale: scale
                    )
                    enc.setRenderPipelineState(self.artifactPipeline)
                    enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
                }
            }

            if let ss = layoutInfo.shaderSlot, ss.opacity > 0.01 {
                let shaderIdx: Float = state.sceneMode.isContinuouslyAnimatedShader
                    ? Float(state.sceneMode.rawValue)
                    : 0.0
                var artU = ArtifactUniformsGPU(
                    resolution: SIMD2<Float>(Float(pxW), Float(pxH)),
                    rectOrigin: SIMD2<Float>(ss.rectPx.x, ss.rectPx.y),
                    rectSize: SIMD2<Float>(ss.rectPx.z, ss.rectPx.w),
                    cornerRadius: ss.radiusPx,
                    time: Float(state.elapsedTime),
                    sceneMode: shaderIdx,
                    lightMode: lightMode,
                    expansion: expClamped,
                    backingScale: scale
                )
                enc.setRenderPipelineState(self.artifactPipeline)
                enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }
        }

        // === PASS 1: Ultra-Fast Scissored Quarter-Res Glass Backdrop (0 extra passes in split mode, 1 scissored pass in morph/web!) ===
        // The 9-tap Dual-Kawase-Up filter runs directly inside `uiSurfaceFragment` ONLY for Sky Glass pixels!
        var activeBlurTex: MTLTexture = contoursHalfTex ?? fallbackGlassTex
        if !glassBandsPx.isEmpty {
            let needsSceneInBlur = expClamped > 0.01 || !state.pendingRequests.isEmpty || selection.searchOpen || commandPalette.isOpen || layoutInfo.webSlot != nil || layoutInfo.shaderSlot != nil
            if needsSceneInBlur {
                let brp = MTLRenderPassDescriptor()
                brp.colorAttachments[0].texture = blurQuarter
                brp.colorAttachments[0].loadAction = .dontCare
                brp.colorAttachments[0].storeAction = .store
                if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: brp) {
                    let scaleX = CGFloat(blurQuarter.width) / CGFloat(max(1, pxW))
                    let scaleY = CGFloat(blurQuarter.height) / CGFloat(max(1, pxH))
                    for band in glassBandsPx {
                        let x = max(0, min(blurQuarter.width - 1, Int(floor(band.minX * scaleX)) - 6))
                        let y = max(0, min(blurQuarter.height - 1, Int(floor(band.minY * scaleY)) - 6))
                        let maxX = max(x + 1, min(blurQuarter.width, Int(ceil(band.maxX * scaleX)) + 6))
                        let maxY = max(y + 1, min(blurQuarter.height, Int(ceil(band.maxY * scaleY)) + 6))
                        enc.setScissorRect(MTLScissorRect(x: x, y: y, width: max(1, maxX - x), height: max(1, maxY - y)))
                        encodeBackdropContent(enc)
                        if !state.pendingRequests.isEmpty || selection.searchOpen || commandPalette.isOpen {
                            var res = SIMD2<Float>(Float(pxW), Float(pxH))
                            encodeLayerDraw(
                                enc: enc,
                                layerIndex: RenderLayer.base.rawValue,
                                ranges: batchRanges,
                                slot: currentSlot,
                                res: &res,
                                blurTex: contoursHalfTex ?? fallbackGlassTex
                            )
                        }
                    }
                    enc.endEncoding()
                }
                activeBlurTex = blurQuarter
            } else if let cTex = contoursHalfTex {
                // Split mode over cached Contours: sample Contours directly with in-shader 9-tap Dual-Kawase-Up -> ZERO extra passes!
                activeBlurTex = cTex
            }
        }

        // === PASS 3: Single Full-Res Retina Composite Directly into Target (`drawable` or `captureTex`)! ===
        encodeUnifiedCompositePass(
            cmdBuf: cmdBuf,
            dstTex: targetTex,
            blurTex: activeBlurTex,
            pxW: Float(pxW),
            pxH: Float(pxH),
            lightMode: lightMode,
            fullyCovered: fullyCoveredByOpaqueSlot,
            slot: currentSlot,
            ranges: batchRanges,
            encodeBackdrop: encodeBackdropContent
        )

        if wantCapture {
            encodeUnifiedCompositePass(
                cmdBuf: cmdBuf,
                dstTex: drawable.texture,
                blurTex: activeBlurTex,
                pxW: Float(pxW),
                pxH: Float(pxH),
                lightMode: lightMode,
                fullyCovered: fullyCoveredByOpaqueSlot,
                slot: currentSlot,
                ranges: batchRanges,
                encodeBackdrop: encodeBackdropContent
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

    // MARK: - Scissored Glass Band Grouping (Up to 6 bands)

    private func computeMergedGlassBands(pxW: Int, pxH: Int, scale: Float) -> [CGRect] {
        guard !glassRectsPx.isEmpty else { return [] }
        let fullBounds = CGRect(x: 0, y: 0, width: CGFloat(pxW), height: CGFloat(pxH))
        let pad = CGFloat(48.0 * scale)
        let mergeGapY = CGFloat(44.0 * scale)
        let mergeGapX = CGFloat(72.0 * scale)

        var bands: [CGRect] = []
        bands.reserveCapacity(min(glassRectsPx.count, 12))

        for raw in glassRectsPx {
            let expanded = raw.insetBy(dx: -pad, dy: -pad).intersection(fullBounds)
            if expanded.width < 1 || expanded.height < 1 { continue }
            bands.append(expanded)
        }
        guard !bands.isEmpty else { return [] }

        // Iteratively merge overlapping or nearby vertical-band rects (e.g., top pills bar, bottom Sky stack)
        var didMerge = true
        while didMerge && bands.count > 1 {
            didMerge = false
            outer: for i in 0..<bands.count {
                for j in (i + 1)..<bands.count {
                    let a = bands[i]
                    let b = bands[j]
                    let overlapY = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                    let closeY = overlapY >= -mergeGapY
                    let overlapX = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                    let closeX = overlapX >= -mergeGapX
                    // Group rects in the same horizontal band (top pills) or stacked vertically (cards + capsule)
                    if (overlapY > 0 && closeX) || (closeY && overlapX > 0) || (closeY && closeX) {
                        bands[i] = a.union(b).intersection(fullBounds)
                        bands.remove(at: j)
                        didMerge = true
                        break outer
                    }
                }
            }
        }

        // Enforce cap of at most 6 active bands by merging the closest vertical pair
        while bands.count > 6 {
            var bestI = 0
            var bestJ = 1
            var bestCost = CGFloat.greatestFiniteMagnitude
            for i in 0..<bands.count {
                for j in (i + 1)..<bands.count {
                    let u = bands[i].union(bands[j])
                    let waste = (u.width * u.height) - (bands[i].width * bands[i].height + bands[j].width * bands[j].height)
                    if waste < bestCost {
                        bestCost = waste
                        bestI = i
                        bestJ = j
                    }
                }
            }
            bands[bestI] = bands[bestI].union(bands[bestJ]).intersection(fullBounds)
            bands.remove(at: bestJ)
        }

        return bands
    }

    private struct LayerRange {
        let uiOffset: Int
        let uiCount: Int
        let textOffset: Int
        let textCount: Int
    }

    private func uploadLayerBuffers(slot: Int) -> [LayerRange] {
        guard slot < uiBuffers.count, slot < textBuffers.count else { return [] }
        let uiStride = MemoryLayout<UIInstanceGPU>.stride
        let textStride = MemoryLayout<TextVertexGPU>.stride

        var totalUI = 0
        var totalText = 0
        for idx in 0..<layerUI.count {
            totalUI += layerUI[idx].count
            totalText += layerText[idx].count
        }

        // Dynamically grow per-slot ring buffers if a dense frame exceeds current capacity (so .skyFront / .skyTop never starve)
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
        }

        let uiCap = uiBufferCapacities[slot]
        let textCap = (textBufferCapacities[slot] / 6) * 6
        let uiDst = uiBuffers[slot].contents()
        let textDst = textBuffers[slot].contents()

        var uiCursor = 0
        var textCursor = 0
        var ranges: [LayerRange] = []
        ranges.reserveCapacity(layerUI.count)

        for idx in 0..<layerUI.count {
            let uis = layerUI[idx]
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

            let txts = layerText[idx]
            // Always copy whole 6-vertex quads so we never emit partial triangles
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

    private func encodeUnifiedCompositePass(
        cmdBuf: MTLCommandBuffer,
        dstTex: MTLTexture,
        blurTex: MTLTexture,
        pxW: Float,
        pxH: Float,
        lightMode: Float,
        fullyCovered: Bool,
        slot: Int,
        ranges: [LayerRange],
        encodeBackdrop: (MTLRenderCommandEncoder) -> Void
    ) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dstTex
        rp.colorAttachments[0].loadAction = fullyCovered ? .clear : .dontCare
        rp.colorAttachments[0].clearColor = lightMode > 0.5
            ? MTLClearColor(red: 0.94, green: 0.96, blue: 0.985, alpha: 1.0)
            : MTLClearColor(red: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else { return }

        // 3A. Draw full-resolution Retina backdrop (Contours + Companion Slots: Diffs/Terminal/Surface/Web/Shader) directly!
        encodeBackdrop(enc)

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

    // MARK: - Unified Multi-Slot Open-Canvas Stage & Sky Overlay Morph Layout Engine

    struct Pass0SlotGeometry {
        let rectPt: CGRect
        let rectPx: SIMD4<Float>
        let radiusPx: Float
        let opacity: Float
    }

    struct FrameLayoutInfo {
        let webSlot: Pass0SlotGeometry?
        let shaderSlot: Pass0SlotGeometry?
    }

    private struct ThemePalette {
        let light: Float
        let textPrimary: SIMD4<Float>
        let textSecondary: SIMD4<Float>
        let textMuted: SIMD4<Float>
        let hairlineColor: SIMD4<Float>
        let activePillFill: SIMD4<Float>
        let activePillBorder: SIMD4<Float>
        let glassFill: SIMD4<Float>
        let glassBorder: SIMD4<Float>
        let skyTextPrimary: SIMD4<Float>
        let skyTextMuted: SIMD4<Float>
        let accentBlue: SIMD4<Float>
        let goodGreen: SIMD4<Float>
        let warnAmber: SIMD4<Float>
        let badRose: SIMD4<Float>
    }

    private func makePalette(light: Float) -> ThemePalette {
        ThemePalette(
            light: light,
            textPrimary: mixColor(SIMD4<Float>(0.96, 0.97, 0.99, 0.95), SIMD4<Float>(0.07, 0.10, 0.16, 0.94), light),
            textSecondary: mixColor(SIMD4<Float>(0.72, 0.77, 0.86, 0.78), SIMD4<Float>(0.24, 0.30, 0.40, 0.80), light),
            textMuted: mixColor(SIMD4<Float>(0.56, 0.62, 0.72, 0.62), SIMD4<Float>(0.36, 0.42, 0.52, 0.68), light),
            hairlineColor: mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(0.06, 0.10, 0.18, 0.11), light),
            activePillFill: mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(1, 1, 1, 0.64), light),
            activePillBorder: mixColor(SIMD4<Float>(1, 1, 1, 0.16), SIMD4<Float>(0.08, 0.12, 0.22, 0.14), light),
            glassFill: mixColor(SIMD4<Float>(0.055, 0.072, 0.108, 1.0), SIMD4<Float>(0.955, 0.968, 0.988, 1.0), light),
            glassBorder: mixColor(SIMD4<Float>(1, 1, 1, 0.24), SIMD4<Float>(0.08, 0.12, 0.22, 0.18), light),
            skyTextPrimary: mixColor(SIMD4<Float>(0.97, 0.98, 1.00, 0.96), SIMD4<Float>(0.07, 0.10, 0.16, 0.95), light),
            skyTextMuted: mixColor(SIMD4<Float>(0.84, 0.88, 0.94, 0.76), SIMD4<Float>(0.24, 0.30, 0.40, 0.76), light),
            accentBlue: mixColor(SIMD4<Float>(0.36, 0.68, 0.99, 0.95), SIMD4<Float>(0.14, 0.45, 0.88, 0.95), light),
            goodGreen: mixColor(SIMD4<Float>(0.24, 0.82, 0.56, 0.95), SIMD4<Float>(0.12, 0.56, 0.36, 0.95), light),
            warnAmber: mixColor(SIMD4<Float>(0.98, 0.64, 0.14, 0.96), SIMD4<Float>(0.78, 0.46, 0.05, 0.96), light),
            badRose: mixColor(SIMD4<Float>(0.94, 0.34, 0.38, 0.95), SIMD4<Float>(0.76, 0.18, 0.24, 0.95), light)
        )
    }

    private func buildFrameGeometry(
        state: WorkspaceState,
        sizePt: CGSize,
        scale: Float,
        useNativeOverlayComposer: Bool
    ) -> FrameLayoutInfo {
        selection.beginFrame()

        let W = Float(sizePt.width)
        let H = Float(sizePt.height)
        let light = Float(clamp01(state.themeSpring.position))
        let expRaw = Float(state.expansionSpring.position)
        let expClamped = Float(clamp01(state.expansionSpring.position))
        let pal = makePalette(light: light)

        let slots: [CompanionSlotKind] = state.companionSlots.isEmpty ? [.surface] : Array(state.companionSlots.prefix(2))
        let slotCount = slots.count
        let fsIdx = max(0, min(state.activeFullscreenSlotIndex, slotCount - 1))

        // === FlexLayout.compute: [Sidebar (228pt) | Chat (flex) | CompanionSlot0 (flex) (| CompanionSlot1 (flex))] ===
        let sidebarW: Float = min(228, W * 0.20)
        var companionBoxes: [LayoutBox] = []
        companionBoxes.reserveCapacity(slotCount)
        for i in 0..<slotCount {
            companionBoxes.append(LayoutBox(
                id: "slot-\(i)",
                minWidth: 230,
                flexGrow: 1.0,
                flexShrink: 1.0
            ))
        }

        let rootBox = LayoutBox(
            id: "root",
            axis: .horizontal,
            gap: 0,
            align: .stretch,
            children: [
                LayoutBox(id: "sidebar", width: sidebarW, minWidth: 180, flexGrow: 0, flexShrink: 0),
                LayoutBox(
                    id: "chat",
                    minWidth: 290,
                    maxWidth: slotCount == 1 ? 456 : 408,
                    flexGrow: slotCount == 1 ? 0.85 : 0.90,
                    flexShrink: 1.0
                ),
                LayoutBox(
                    id: "companions",
                    axis: .horizontal,
                    gap: 12,
                    padding: EdgeInsets(top: 46, right: 14, bottom: 14, left: 10),
                    align: .stretch,
                    minWidth: 250,
                    flexGrow: slotCount == 1 ? 1.15 : 1.85,
                    flexShrink: 1.0,
                    children: companionBoxes
                )
            ]
        )
        let resolved = FlexLayout.compute(rootBox, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)))
        let sidebarRect = resolved.rect(for: "sidebar") ?? CGRect(x: 0, y: 0, width: CGFloat(sidebarW), height: CGFloat(H))
        let chatRect = resolved.rect(for: "chat") ?? CGRect(x: CGFloat(sidebarW), y: 0, width: 380, height: CGFloat(H))

        let chatX = Float(chatRect.minX)
        let chatW = Float(chatRect.width)
        let splitChromeAlpha = 1.0 - smoothstep(0.04, 0.48, expClamped)

        // Compute morphed rects for each companion slot
        var slotRectsPt: [CGRect] = []
        slotRectsPt.reserveCapacity(slotCount)
        let fullWindowRect = CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H))
        for i in 0..<slotCount {
            let baseSlotRect = resolved.rect(for: "slot-\(i)") ?? CGRect(x: CGFloat(chatX + chatW + 10), y: 46, width: 420, height: CGFloat(H - 60))
            if i == fsIdx {
                let morphed = lerpRect(baseSlotRect, fullWindowRect, t: CGFloat(expRaw))
                let clamped = CGRect(
                    x: max(0, morphed.origin.x),
                    y: max(0, morphed.origin.y),
                    width: min(CGFloat(W), max(120, morphed.width)),
                    height: min(CGFloat(H), max(120, morphed.height))
                )
                slotRectsPt.append(clamped)
            } else {
                slotRectsPt.append(baseSlotRect)
            }
        }
        state.currentSlotRectsPt = slotRectsPt
        state.currentArtifactRectPt = slotRectsPt[fsIdx]

        let fsRadiusPt = max(0, 14.0 * (1.0 - smoothstep(0.0, 0.96, expClamped)))

        var webSlotGeo: Pass0SlotGeometry? = nil
        var shaderSlotGeo: Pass0SlotGeometry? = nil

        // ====================================================================
        // 0. COMPANION SLOTS (Pass 0B: Native Diffs / Terminal / Surface + Web IOSurface / Shaders)
        // ====================================================================
        activeLayer = .nativeArtifact
        var diffSlotClipPx: SIMD4<Float> = .zero

        // Render non-fullscreen slots first, then active fullscreen slot on top so 120Hz morph cleanly covers siblings!
        var drawOrder: [Int] = []
        for i in 0..<slotCount where i != fsIdx { drawOrder.append(i) }
        drawOrder.append(fsIdx)

        for idx in drawOrder {
            let kind = slots[idx]
            let rectPt = slotRectsPt[idx]
            let isFS = (idx == fsIdx)
            let slotAlpha: Float = isFS ? 1.0 : splitChromeAlpha
            if slotAlpha <= 0.01 { continue }

            let slotRadiusPt: Float = isFS ? fsRadiusPt : 14.0
            let slotRectPx = SIMD4<Float>(
                Float(rectPt.minX) * scale,
                Float(rectPt.minY) * scale,
                Float(rectPt.width) * scale,
                Float(rectPt.height) * scale
            )

            // Emit base hit region for slot focus / pinch
            state.hitRegions.append(HitRegion(rectPt: rectPt, action: .focusSlot(idx)))
            if isFS {
                state.hitRegions.append(HitRegion(rectPt: rectPt, action: .artifactArea))
            }

            switch kind {
            case .diffs:
                diffSlotClipPx = slotRectPx
                buildDiffSlotLayer(
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    alpha: slotAlpha,
                    pal: pal,
                    scale: scale
                )

            case .terminal:
                buildTerminalSlotLayer(
                    state: state,
                    rectPt: rectPt,
                    radiusPt: slotRadiusPt,
                    alpha: slotAlpha,
                    pal: pal,
                    scale: scale
                )

            case .surface:
                buildNativeSurfaceSlotLayer(
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    alpha: slotAlpha,
                    pal: pal,
                    scale: scale
                )

            case .web:
                webSlotGeo = Pass0SlotGeometry(
                    rectPt: rectPt,
                    rectPx: slotRectPx,
                    radiusPx: slotRadiusPt * scale,
                    opacity: slotAlpha
                )

            case .shader:
                shaderSlotGeo = Pass0SlotGeometry(
                    rectPt: rectPt,
                    rectPx: slotRectPx,
                    radiusPx: slotRadiusPt * scale,
                    opacity: slotAlpha
                )
            }
        }

        // ====================================================================
        // 1. SIDEBAR (Layer `.base` — Frameless open-canvas + `+ New` pill)
        // ====================================================================
        activeLayer = .base
        if splitChromeAlpha > 0.01 {
            let sW = Float(sidebarRect.width)
            let sideShift = -56.0 * expClamped
            let sideClip = SIMD4<Float>(0, 0, sW * scale, H * scale)

            addSolidRect(
                x: sW + sideShift, y: 12, w: 0.75, h: H - 24,
                radius: 0, fill: pal.hairlineColor, opacity: splitChromeAlpha, scale: scale
            )

            // Live status pill (clickable to open ⌘P Pairing sheet when pairing is needed) + `+ New` pill
            let dotCol: SIMD4<Float> = state.connected
                ? pal.goodGreen
                : (state.needsPairing ? pal.warnAmber : pal.warnAmber)
            addSolidRect(
                x: 16 + sideShift, y: 46, w: 6, h: 6,
                radius: 3, fill: dotCol, opacity: splitChromeAlpha, scale: scale
            )
            let newPillW: Float = 52
            let newPillRect = CGRect(x: CGFloat(sW - newPillW - 10 + sideShift), y: 38, width: CGFloat(newPillW), height: 22)
            addSolidRect(
                x: Float(newPillRect.minX), y: Float(newPillRect.minY),
                w: newPillW, h: 22,
                radius: 11, fill: pal.activePillFill, border: pal.activePillBorder, borderWidth: 0.75,
                opacity: splitChromeAlpha, scale: scale
            )
            drawLine(
                "+ New",
                x: Float(newPillRect.minX) + 9, y: Float(newPillRect.minY) + 4.5,
                role: .medium, sizePt: 10.5,
                color: pal.textPrimary, opacity: splitChromeAlpha * 0.92, clipPx: sideClip, scale: scale
            )
            if splitChromeAlpha > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: newPillRect, action: .promptNewSession))
            }

            let statusMaxW = CGFloat(max(40, sW - newPillW - 44))
            drawLine(
                atlas.truncateSingleLine(text: state.statusLabel, role: .medium, sizePt: 10.5, maxWidthPt: statusMaxW),
                x: 28 + sideShift, y: 42,
                role: .medium, sizePt: 10.5,
                color: pal.textMuted, opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
            )
            if splitChromeAlpha > 0.5 && state.needsPairing {
                state.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(12 + sideShift), y: 38, width: CGFloat(sW - newPillW - 24), height: 22),
                    action: .promptPairing
                ))
            }

            // SESSIONS section
            drawLine(
                "SESSIONS",
                x: 16 + sideShift, y: 72,
                role: .semibold, sizePt: 10,
                color: pal.textMuted, opacity: splitChromeAlpha * 0.85, clipPx: sideClip, scale: scale
            )

            var rowY: Float = 92
            let maxSessionsH = state.spaceArtifacts.isEmpty ? (H - 20) : min(H - 180, H * 0.62)
            for session in state.sessions.prefix(8) {
                if rowY + 44 > maxSessionsH { break }
                let isActive = session.id == state.activeSession?.id
                let rowRectPt = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(rowY), width: CGFloat(sW - 20), height: 44)

                if isActive {
                    addSolidRect(
                        x: Float(rowRectPt.minX), y: Float(rowRectPt.minY),
                        w: Float(rowRectPt.width), h: Float(rowRectPt.height),
                        radius: 10, fill: pal.activePillFill, border: pal.activePillBorder, borderWidth: 0.75,
                        opacity: splitChromeAlpha, scale: scale
                    )
                }

                let sDot: SIMD4<Float>
                if session.status == "waiting" || session.pendingCount > 0 {
                    sDot = pal.warnAmber
                } else if session.status == "working" {
                    sDot = pal.accentBlue
                } else {
                    sDot = pal.textMuted
                }
                addSolidRect(
                    x: 20 + sideShift, y: rowY + 12, w: 6.5, h: 6.5,
                    radius: 3.25, fill: sDot, opacity: splitChromeAlpha, scale: scale
                )

                let titleStr = atlas.truncateSingleLine(
                    text: session.title, role: isActive ? .semibold : .medium, sizePt: 12.5,
                    maxWidthPt: CGFloat(sW - 46)
                )
                drawLine(
                    titleStr,
                    x: 33 + sideShift, y: rowY + 7,
                    role: isActive ? .semibold : .medium, sizePt: 12.5,
                    color: isActive ? pal.textPrimary : pal.textSecondary,
                    opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
                )

                let subStr = "\(session.projectName) · \(session.backendBadge)"
                drawLine(
                    atlas.truncateSingleLine(text: subStr, role: .regular, sizePt: 10.5, maxWidthPt: CGFloat(sW - 46)),
                    x: 33 + sideShift, y: rowY + 24,
                    role: .regular, sizePt: 10.5,
                    color: pal.textMuted, opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
                )

                if splitChromeAlpha > 0.5 {
                    state.hitRegions.append(HitRegion(rectPt: rowRectPt, action: .selectSession(session.id)))
                }
                rowY += 48
            }

            // ARTIFACTS section
            if !state.spaceArtifacts.isEmpty && rowY + 60 < H {
                rowY += 10
                drawLine(
                    "ARTIFACTS",
                    x: 16 + sideShift, y: rowY,
                    role: .semibold, sizePt: 10,
                    color: pal.textMuted, opacity: splitChromeAlpha * 0.85, clipPx: sideClip, scale: scale
                )
                rowY += 18
                for art in state.spaceArtifacts.prefix(6) {
                    if rowY + 32 > H - 14 { break }
                    let isSel = art.id == state.selectedArtifact?.id
                    let aRect = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(rowY), width: CGFloat(sW - 20), height: 30)
                    if isSel {
                        addSolidRect(
                            x: Float(aRect.minX), y: Float(aRect.minY),
                            w: Float(aRect.width), h: Float(aRect.height),
                            radius: 8, fill: pal.activePillFill, border: pal.activePillBorder, borderWidth: 0.75,
                            opacity: splitChromeAlpha, scale: scale
                        )
                    }
                    let icon = art.kind == "visual" || art.kind == "preview" ? "◈" : (art.kind == "surface" ? "▤" : "≡")
                    drawLine(
                        icon, x: 19 + sideShift, y: rowY + 7,
                        role: .medium, sizePt: 11.5, color: pal.textMuted, opacity: splitChromeAlpha, clipPx: sideClip, scale: scale
                    )
                    drawLine(
                        atlas.truncateSingleLine(text: art.title, role: isSel ? .semibold : .regular, sizePt: 12, maxWidthPt: CGFloat(sW - 48)),
                        x: 34 + sideShift, y: rowY + 7,
                        role: isSel ? .semibold : .regular, sizePt: 12,
                        color: isSel ? pal.textPrimary : pal.textSecondary,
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
        // 2. SPLIT CHAT THREAD (Layer `.base` — Open-canvas Markdown + Syntax-Highlighted Code + Selection!)
        // ====================================================================
        let splitChatAlpha = 1.0 - smoothstep(0.08, 0.56, expClamped)
        let composerH = Float(max(44, min(116, state.composerHeightPt)))
        var chatClipPx: SIMD4<Float> = .zero
        if splitChatAlpha > 0.01 {
            let targetCenterX = (W - 486) * 0.5
            let driftX = (targetCenterX - chatX) * expClamped * 0.45
            let driftY = 48.0 * expClamped
            let cx = chatX + driftX
            let cw = chatW

            // Chat header right-side controls: Archive, Stop (when working), Permission Mode pill
            var headerRightX = cx + cw - 14
            let headerY = 11 + driftY * 0.25

            // Archive pill
            let archW: Float = 54
            let archRect = CGRect(x: CGFloat(headerRightX - archW), y: CGFloat(headerY), width: CGFloat(archW), height: 22)
            addSolidRect(
                x: Float(archRect.minX), y: Float(archRect.minY), w: archW, h: 22,
                radius: 11, fill: pal.activePillFill, border: pal.hairlineColor, borderWidth: 0.65,
                opacity: splitChatAlpha * 0.88, scale: scale
            )
            drawLine(
                "Archive",
                x: Float(archRect.minX) + 8, y: Float(archRect.minY) + 4.5,
                role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: splitChatAlpha, scale: scale
            )
            if splitChatAlpha > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: archRect, action: .archiveActiveSession))
            }
            headerRightX -= (archW + 5)

            // Stop pill when working
            if state.livePhase == "working" {
                let stopW: Float = 44
                let stopRect = CGRect(x: CGFloat(headerRightX - stopW), y: CGFloat(headerY), width: CGFloat(stopW), height: 22)
                addSolidRect(
                    x: Float(stopRect.minX), y: Float(stopRect.minY), w: stopW, h: 22,
                    radius: 11, fill: SIMD4<Float>(0.92, 0.30, 0.34, 0.22), border: SIMD4<Float>(0.94, 0.36, 0.40, 0.45), borderWidth: 0.75,
                    opacity: splitChatAlpha, scale: scale
                )
                drawLine(
                    "Stop",
                    x: Float(stopRect.minX) + 10, y: Float(stopRect.minY) + 4.5,
                    role: .semibold, sizePt: 10.5, color: pal.badRose, opacity: splitChatAlpha, scale: scale
                )
                if splitChatAlpha > 0.5 {
                    state.hitRegions.append(HitRegion(rectPt: stopRect, action: .interruptTurn))
                }
                headerRightX -= (stopW + 5)
            }

            // Permission Mode pill (`Ask / Auto / Plan / Super`)
            let modeLabel = permissionModeLabel(state.activePermissionMode)
            let modeW = Float(atlas.measureWidth(text: modeLabel, role: .medium, sizePt: 10.5)) + 16
            let modeRect = CGRect(x: CGFloat(headerRightX - modeW), y: CGFloat(headerY), width: CGFloat(modeW), height: 22)
            let isSuperMode = (state.activePermissionMode == "super" || state.activePermissionMode == "bypassPermissions")
            let modeTint: SIMD4<Float> = isSuperMode
                ? SIMD4<Float>(0.98, 0.64, 0.14, 0.20)
                : (state.activePermissionMode == "auto" ? SIMD4<Float>(0.34, 0.66, 0.99, 0.16) : pal.activePillFill)
            let modeBorder: SIMD4<Float> = isSuperMode
                ? SIMD4<Float>(0.98, 0.64, 0.14, 0.48)
                : pal.activePillBorder
            let modeTextCol: SIMD4<Float> = isSuperMode ? pal.warnAmber : pal.textSecondary
            addSolidRect(
                x: Float(modeRect.minX), y: Float(modeRect.minY), w: modeW, h: 22,
                radius: 11, fill: modeTint, border: modeBorder, borderWidth: 0.75,
                opacity: splitChatAlpha, scale: scale
            )
            drawLine(
                modeLabel,
                x: Float(modeRect.minX) + 8, y: Float(modeRect.minY) + 4.5,
                role: .medium, sizePt: 10.5, color: modeTextCol, opacity: splitChatAlpha, scale: scale
            )
            if splitChatAlpha > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: modeRect, action: .cyclePermissionMode))
            }
            headerRightX -= (modeW + 8)

            // Active session title
            let activeTitle = state.activeSession?.title ?? "Superspace Thread"
            let titleMaxW = CGFloat(max(60, headerRightX - (cx + 20)))
            drawLine(
                atlas.truncateSingleLine(text: activeTitle, role: .semibold, sizePt: 14, maxWidthPt: titleMaxW),
                x: cx + 20, y: 13 + driftY * 0.25,
                role: .semibold, sizePt: 14,
                color: pal.textPrimary, opacity: splitChatAlpha, scale: scale
            )

            addSolidRect(
                x: cx + 18, y: 44 + driftY * 0.25, w: cw - 36, h: 0.75,
                radius: 0, fill: pal.hairlineColor, opacity: splitChatAlpha, scale: scale
            )

            let threadTop: Float = 54
            let threadBottom: Float = H - composerH - 34
            let threadH: Float = max(80, threadBottom - threadTop)
            let threadClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, threadH * scale)
            chatClipPx = threadClipPx
            let textMaxW = CGFloat(cw - 46)

            // True O(log N) virtualized chat layout (cached per entry + width bucket; isolated live tail)
            chatVirtualizer.update(
                entries: state.entries,
                livePartialText: state.livePartialText,
                maxWidthPt: textMaxW,
                atlas: atlas
            )
            let totalContentH = chatVirtualizer.totalContentHeight
            state.threadMaxScrollY = Double(max(0, totalContentH - threadH + 16))
            let startY = threadTop + max(0, threadH - totalContentH) - Float(max(0, totalContentH - threadH)) + Float(state.threadScrollY) + driftY

            let viewportTopContentY = (threadTop - startY) + ChatVirtualizer.topPaddingPt
            let viewportBottomContentY = (threadBottom - startY) + ChatVirtualizer.topPaddingPt
            let visibleBlocks = chatVirtualizer.visibleBlocks(
                viewportTopContentY: viewportTopContentY,
                viewportBottomContentY: viewportBottomContentY,
                overscan: 60
            )

            if state.loadingEarlier && splitChatAlpha > 0.3 {
                let loadStr = "Loading earlier messages…"
                let loadW = Float(atlas.measureWidth(text: loadStr, role: .medium, sizePt: 10.5))
                drawLine(
                    loadStr,
                    x: cx + (cw - loadW) * 0.5, y: threadTop + 2,
                    role: .medium, sizePt: 10.5,
                    color: pal.textMuted, opacity: splitChatAlpha * 0.85,
                    clipPx: threadClipPx, scale: scale
                )
            }

            let inlineCodePillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(0.08, 0.12, 0.22, 0.075), light)
            let inlineCodeTextCol = mixColor(SIMD4<Float>(0.76, 0.89, 1.0, 0.96), SIMD4<Float>(0.10, 0.34, 0.72, 0.96), light)
            let linkUnderlineCol = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.55)

            func renderRichLines(
                blockId: String,
                lines: [WrappedRichLine],
                baseX: Float,
                startLineY: Float
            ) {
                var ly = startLineY
                for (lineIdx, richLine) in lines.enumerated() {
                    if ly + ChatVirtualizer.bodyLineHeightPt >= threadTop - 24 && ly <= threadBottom + 24 {
                        if splitChatAlpha > 0.5 && ly + ChatVirtualizer.bodyLineHeightPt >= threadTop && ly <= threadBottom {
                            let lineW: CGFloat = richLine.segments.last.map { CGFloat($0.xOffsetPt + $0.widthPt) }
                                ?? atlas.measureWidth(text: richLine.plainText, role: .regular, sizePt: ChatVirtualizer.bodyFontSizePt)
                            selection.registerLine(
                                surface: "chat",
                                blockId: blockId,
                                lineOrdinal: lineIdx,
                                text: richLine.plainText,
                                rectPt: CGRect(x: CGFloat(baseX), y: CGFloat(ly), width: max(12, lineW), height: 18),
                                role: .regular,
                                sizePt: ChatVirtualizer.bodyFontSizePt
                            )
                        }
                        for seg in richLine.segments {
                            let segX = baseX + seg.xOffsetPt
                            switch seg.kind {
                            case .code:
                                addSolidRect(
                                    x: segX, y: ly - 1, w: seg.widthPt, h: 18,
                                    radius: 5, fill: inlineCodePillFill, border: pal.hairlineColor, borderWidth: 0.5,
                                    opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                                )
                                drawLine(
                                    seg.text,
                                    x: segX + 5, y: ly + 1.2,
                                    role: .mono, sizePt: ChatVirtualizer.inlineCodeFontSizePt,
                                    color: inlineCodeTextCol, opacity: splitChatAlpha,
                                    clipPx: threadClipPx, scale: scale
                                )
                            case .bold:
                                drawLine(
                                    seg.text,
                                    x: segX, y: ly,
                                    role: .semibold, sizePt: ChatVirtualizer.bodyFontSizePt,
                                    color: pal.textPrimary, opacity: splitChatAlpha * 0.98,
                                    clipPx: threadClipPx, scale: scale
                                )
                            case .italic:
                                drawLine(
                                    seg.text,
                                    x: segX, y: ly,
                                    role: .italic, sizePt: ChatVirtualizer.bodyFontSizePt,
                                    color: pal.textPrimary, opacity: splitChatAlpha * 0.92,
                                    clipPx: threadClipPx, scale: scale
                                )
                            case .link(let url):
                                drawLine(
                                    seg.text,
                                    x: segX, y: ly,
                                    role: .medium, sizePt: ChatVirtualizer.bodyFontSizePt,
                                    color: pal.accentBlue, opacity: splitChatAlpha * 0.96,
                                    clipPx: threadClipPx, scale: scale
                                )
                                addSolidRect(
                                    x: segX, y: ly + 15.5, w: seg.widthPt, h: 1.0,
                                    radius: 0, fill: linkUnderlineCol,
                                    opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                                )
                                if splitChatAlpha > 0.5 && ly + 18 >= threadTop && ly <= threadBottom {
                                    state.hitRegions.append(HitRegion(
                                        rectPt: CGRect(x: CGFloat(segX), y: CGFloat(ly), width: CGFloat(seg.widthPt), height: 18),
                                        action: .openURL(url)
                                    ))
                                }
                            case .plain:
                                drawLine(
                                    seg.text,
                                    x: segX, y: ly,
                                    role: .regular, sizePt: ChatVirtualizer.bodyFontSizePt,
                                    color: pal.textPrimary, opacity: splitChatAlpha * 0.94,
                                    clipPx: threadClipPx, scale: scale
                                )
                            }
                        }
                    }
                    ly += ChatVirtualizer.bodyLineHeightPt
                }
            }

            for blk in visibleBlocks {
                let curY = startY + blk.yOffset - ChatVirtualizer.topPaddingPt
                let h = blk.height

                switch blk.kind {
                case .user(let lines):
                    let pillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.065), SIMD4<Float>(0.08, 0.12, 0.22, 0.065), light)
                    addSolidRect(
                        x: cx + 20, y: curY, w: cw - 40, h: h,
                        radius: 12, fill: pillFill, border: pal.hairlineColor, borderWidth: 0.75,
                        opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                    )
                    var ly = curY + 9
                    for (lineIdx, line) in lines.enumerated() {
                        if splitChatAlpha > 0.5 && ly + 19 >= threadTop && ly <= threadBottom {
                            let lw = max(12, atlas.measureWidth(text: line, role: .medium, sizePt: ChatVirtualizer.userFontSizePt))
                            selection.registerLine(
                                surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                rectPt: CGRect(x: CGFloat(cx + 30), y: CGFloat(ly), width: lw, height: 18),
                                role: .medium, sizePt: ChatVirtualizer.userFontSizePt
                            )
                        }
                        drawLine(line, x: cx + 30, y: ly, role: .medium, sizePt: ChatVirtualizer.userFontSizePt, color: pal.textPrimary, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                        ly += ChatVirtualizer.bodyLineHeightPt
                    }

                case .tool(let lineText, _):
                    let toolFill = mixColor(SIMD4<Float>(0.34, 0.66, 0.99, 0.11), SIMD4<Float>(0.12, 0.40, 0.88, 0.10), light)
                    let tw = min(cw - 48, Float(atlas.measureWidth(text: lineText, role: .mono, sizePt: ChatVirtualizer.toolFontSizePt)) + 26)
                    addSolidRect(
                        x: cx + 22, y: curY + 2, w: tw, h: 24,
                        radius: 12, fill: toolFill, border: pal.hairlineColor, borderWidth: 0.5,
                        opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                    )
                    addSolidRect(
                        x: cx + 31, y: curY + 11, w: 6, h: 6,
                        radius: 3, fill: pal.accentBlue,
                        opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                    )
                    drawLine(lineText, x: cx + 42, y: curY + 7, role: .mono, sizePt: ChatVirtualizer.toolFontSizePt, color: pal.textSecondary, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)

                case .heading(let lvl, let lines):
                    let sz = ChatVirtualizer.headingFontSizePt(level: lvl)
                    let lh = Float(sz + 6)
                    var ly = curY + 4
                    for (lineIdx, line) in lines.enumerated() {
                        if splitChatAlpha > 0.5 && ly + lh >= threadTop && ly <= threadBottom {
                            let lw = max(12, atlas.measureWidth(text: line, role: .semibold, sizePt: sz))
                            selection.registerLine(
                                surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                rectPt: CGRect(x: CGFloat(cx + 22), y: CGFloat(ly), width: lw, height: CGFloat(lh - 2)),
                                role: .semibold, sizePt: sz
                            )
                        }
                        drawLine(line, x: cx + 22, y: ly, role: .semibold, sizePt: sz, color: pal.textPrimary, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                        ly += lh
                    }

                case .paragraph(let lines):
                    renderRichLines(blockId: blk.id, lines: lines, baseX: cx + 22, startLineY: curY + 2)

                case .bullet(let marker, let lines):
                    drawLine(marker, x: cx + 24, y: curY + 1, role: .semibold, sizePt: ChatVirtualizer.bodyFontSizePt, color: pal.accentBlue, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                    renderRichLines(blockId: blk.id, lines: lines, baseX: cx + 40, startLineY: curY + 1)

                case .codeBlock(let lang, let lines, let highlighted):
                    let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.72), SIMD4<Float>(0.07, 0.10, 0.18, 0.065), light)
                    addSolidRect(
                        x: cx + 20, y: curY, w: cw - 40, h: h,
                        radius: 10, fill: codeBg, border: pal.hairlineColor, borderWidth: 0.75,
                        opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                    )
                    drawLine(lang.uppercased(), x: cx + 31, y: curY + 6, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: splitChatAlpha * 0.85, clipPx: threadClipPx, scale: scale)

                    // Clickable `Copy` pill at top-right of code card
                    let copyW: Float = 42
                    let copyH: Float = 17
                    let copyX = cx + cw - 20 - copyW - 8
                    let copyY = curY + 4
                    addSolidRect(
                        x: copyX, y: copyY, w: copyW, h: copyH,
                        radius: 8.5, fill: pal.activePillFill, border: pal.hairlineColor, borderWidth: 0.5,
                        opacity: splitChatAlpha * 0.92, clipPx: threadClipPx, scale: scale
                    )
                    drawLine("Copy", x: copyX + 9, y: copyY + 2.5, role: .medium, sizePt: 9.5, color: pal.textSecondary, opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale)
                    if splitChatAlpha > 0.5 && copyY + copyH >= threadTop && copyY <= threadBottom {
                        state.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(copyX), y: CGFloat(copyY), width: CGFloat(copyW), height: CGFloat(copyH)),
                            action: .copyText(lines.joined(separator: "\n"))
                        ))
                    }

                    var ly = curY + 23
                    for (lineIdx, line) in lines.enumerated() {
                        if ly + ChatVirtualizer.codeLineHeightPt >= threadTop - 20 && ly <= threadBottom + 20 {
                            if splitChatAlpha > 0.5 && ly + ChatVirtualizer.codeLineHeightPt >= threadTop && ly <= threadBottom {
                                let lw = max(12, atlas.measureWidth(text: line, role: .mono, sizePt: ChatVirtualizer.codeFontSizePt))
                                selection.registerLine(
                                    surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                    rectPt: CGRect(x: CGFloat(cx + 31), y: CGFloat(ly), width: lw, height: 15),
                                    role: .mono, sizePt: ChatVirtualizer.codeFontSizePt
                                )
                            }
                            let spans = lineIdx < highlighted.count ? highlighted[lineIdx] : DiffSyntaxHighlighter.tokenize(line: line, fileExtension: lang)
                            var spanX = cx + 31
                            for span in spans {
                                let col = DiffSyntaxHighlighter.color(for: span.kind, lightMode: light)
                                drawLine(
                                    span.text,
                                    x: spanX, y: ly,
                                    role: .mono, sizePt: ChatVirtualizer.codeFontSizePt,
                                    color: col, opacity: splitChatAlpha * 0.95,
                                    clipPx: threadClipPx, scale: scale
                                )
                                spanX += Float(atlas.measureWidth(text: span.text, role: .mono, sizePt: ChatVirtualizer.codeFontSizePt))
                            }
                        }
                        ly += ChatVirtualizer.codeLineHeightPt
                    }

                case .notice(let text, let isError):
                    let noticeBg = isError
                        ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.14)
                        : mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.08, 0.12, 0.22, 0.05), light)
                    let noticeBorder = isError
                        ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.40)
                        : pal.hairlineColor
                    addSolidRect(
                        x: cx + 22, y: curY + 2, w: cw - 44, h: max(22, h - 4),
                        radius: 9, fill: noticeBg, border: noticeBorder, borderWidth: 0.6,
                        opacity: splitChatAlpha, clipPx: threadClipPx, scale: scale
                    )
                    let nLines = atlas.wrapLines(text: text, role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt, maxWidthPt: max(40, textMaxW - 24), maxLines: 6)
                    var ly = curY + 7
                    for (lineIdx, nLine) in nLines.enumerated() {
                        if splitChatAlpha > 0.5 && ly + 16 >= threadTop && ly <= threadBottom {
                            let lw = max(12, atlas.measureWidth(text: nLine, role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt))
                            selection.registerLine(
                                surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: nLine,
                                rectPt: CGRect(x: CGFloat(cx + 32), y: CGFloat(ly), width: lw, height: 15),
                                role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt
                            )
                        }
                        drawLine(
                            nLine, x: cx + 32, y: ly,
                            role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt,
                            color: isError ? pal.badRose : pal.textMuted,
                            opacity: splitChatAlpha * 0.92, clipPx: threadClipPx, scale: scale
                        )
                        ly += 16
                    }
                }
            }
        }

        // === Emit Native Selection & ⌘F Search Highlight Rects (rendered behind text in each layer!) ===
        if selection.searchOpen && !selection.searchQuery.isEmpty {
            selection.recomputeSearchMatches(atlas: atlas)
        } else if selection.searchQuery.isEmpty {
            selection.searchMatches.removeAll(keepingCapacity: true)
        }

        let selFill = mixColor(SIMD4<Float>(0.34, 0.64, 0.98, 0.30), SIMD4<Float>(0.18, 0.48, 0.92, 0.22), light)
        let matchFill = SIMD4<Float>(0.98, 0.72, 0.20, 0.28)
        let activeMatchFill = SIMD4<Float>(0.98, 0.64, 0.14, 0.50)

        if splitChatAlpha > 0.2 {
            activeLayer = .base
            for r in selection.selectionRects(forSurface: "chat", atlas: atlas) {
                addSolidRect(
                    x: Float(r.minX), y: Float(r.minY), w: Float(r.width), h: Float(r.height),
                    radius: 3, fill: selFill, opacity: splitChatAlpha, clipPx: chatClipPx, scale: scale
                )
            }
            for (mi, m) in selection.searchMatches.enumerated() where m.lineIndex < selection.lines.count && selection.lines[m.lineIndex].surface == "chat" {
                let isCurrent = (mi == selection.activeSearchMatchIndex)
                addSolidRect(
                    x: Float(m.rectPt.minX), y: Float(m.rectPt.minY), w: Float(m.rectPt.width), h: Float(m.rectPt.height),
                    radius: 3, fill: isCurrent ? activeMatchFill : matchFill,
                    border: isCurrent ? pal.warnAmber : .zero, borderWidth: isCurrent ? 1.0 : 0,
                    opacity: splitChatAlpha, clipPx: chatClipPx, scale: scale
                )
            }
        }
        if diffSlotClipPx.z > 0 {
            activeLayer = .nativeArtifact
            for r in selection.selectionRects(forSurface: "diff", atlas: atlas) {
                addSolidRect(
                    x: Float(r.minX), y: Float(r.minY), w: Float(r.width), h: Float(r.height),
                    radius: 3, fill: selFill, opacity: 1.0, clipPx: diffSlotClipPx, scale: scale
                )
            }
            for (mi, m) in selection.searchMatches.enumerated() where m.lineIndex < selection.lines.count && selection.lines[m.lineIndex].surface == "diff" {
                let isCurrent = (mi == selection.activeSearchMatchIndex)
                addSolidRect(
                    x: Float(m.rectPt.minX), y: Float(m.rectPt.minY), w: Float(m.rectPt.width), h: Float(m.rectPt.height),
                    radius: 3, fill: isCurrent ? activeMatchFill : matchFill,
                    border: isCurrent ? pal.warnAmber : .zero, borderWidth: isCurrent ? 1.0 : 0,
                    opacity: 1.0, clipPx: diffSlotClipPx, scale: scale
                )
            }
        }

        // ====================================================================
        // 3. MORPHING COMPOSER RECT (Shared anchor for Sky Turn Deck, Approval Card & AppKit NSTextView!)
        // ====================================================================
        let splitCompRect = CGRect(x: CGFloat(chatX + 16), y: CGFloat(H - composerH - 18), width: CGFloat(chatW - 32), height: CGFloat(composerH))
        let skyCapsuleW: CGFloat = min(520, CGFloat(W) - 48)
        let skyCompRect = CGRect(x: (CGFloat(W) - skyCapsuleW) * 0.5, y: CGFloat(H - composerH - 24), width: skyCapsuleW, height: CGFloat(composerH))
        let capsuleRect = lerpRect(splitCompRect, skyCompRect, t: CGFloat(expRaw))
        state.currentCapsuleRectPt = capsuleRect

        // ====================================================================
        // 4A. FLOATING LIQUID GLASS APPROVAL / QUESTION / PLAN CARD (Layer `.skyFront`)
        // ====================================================================
        var approvalTopY = Float(capsuleRect.minY)
        if let pendingReq = state.pendingRequests.first {
            activeLayer = .skyFront
            approvalTopY = buildFloatingPendingRequestCard(
                req: pendingReq,
                state: state,
                capsuleRect: capsuleRect,
                windowW: W,
                pal: pal,
                scale: scale
            )
        }

        // ====================================================================
        // 4B. WALLET-STYLE STACKED SKY TURN CARDS (Layers `.skyBack` & `.skyFront`!)
        // ====================================================================
        let cardsReveal = smoothstep(0.24, 0.84, expClamped) * Float(clamp01(state.skyCardsSpring.position))
        if cardsReveal > 0.01 && state.pendingRequests.isEmpty {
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
            let frontY = approvalTopY - 10 - frontH + morphLift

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
                    fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.8,
                    opacity: backOpacity, lightMode: light, glassStrength: 1.0, scale: scale
                )

                let backPrompt = atlas.truncateSingleLine(text: back.prompt, role: .medium, sizePt: 12, maxWidthPt: CGFloat(backW - 56))
                drawLine(
                    "⌃  \(backPrompt)",
                    x: backX + 16, y: backY + 10,
                    role: .medium, sizePt: 12, color: pal.skyTextMuted,
                    opacity: backOpacity, clipPx: backClip, scale: scale
                )

                if fanT > 0.25 {
                    var by = backY + 32
                    for line in backReplyLines {
                        drawLine(line, x: backX + 30, y: by, role: .regular, sizePt: 12.5, color: pal.skyTextPrimary, opacity: backOpacity * smoothstep(0.25, 0.8, fanT), clipPx: backClip, scale: scale)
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

            // Layer `.skyFront`: Active Front Sky Turn Card
            activeLayer = .skyFront
            let frontClip = SIMD4<Float>(cardX * scale, frontY * scale, cardW * scale, frontH * scale)
            addShadowRect(x: cardX, y: frontY + 8, w: cardW, h: frontH, radius: 16, spread: 24, opacity: cardsReveal * 0.30, scale: scale)
            addSkyGlassRect(
                x: cardX, y: frontY, w: cardW, h: frontH, radius: 16,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.9,
                opacity: cardsReveal, lightMode: light, glassStrength: 1.0, scale: scale
            )

            let statusMarkCol: SIMD4<Float> = state.livePendingCount > 0
                ? pal.warnAmber
                : (frontTurn.streaming ? pal.accentBlue : pal.skyTextMuted)
            addSolidRect(
                x: cardX + 16, y: frontY + 15, w: 8, h: 8,
                radius: 2.5, fill: statusMarkCol, opacity: cardsReveal, scale: scale
            )
            let promptLine = atlas.truncateSingleLine(text: frontTurn.prompt, role: .medium, sizePt: 12.5, maxWidthPt: CGFloat(cardW - 48))
            drawLine(
                promptLine,
                x: cardX + 32, y: frontY + 11,
                role: .medium, sizePt: 12.5, color: pal.skyTextMuted,
                opacity: cardsReveal, clipPx: frontClip, scale: scale
            )

            var cy = frontY + 35
            if hasTools {
                var tx = cardX + 32
                for tool in frontTurn.tools.prefix(4) {
                    let tw = Float(atlas.measureWidth(text: tool, role: .monoMedium, sizePt: 10.5)) + 20
                    if tx + tw > cardX + cardW - 14 { break }
                    let pillBg = mixColor(SIMD4<Float>(0, 0, 0, 0.28), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), light)
                    addSolidRect(x: tx, y: cy, w: tw, h: 20, radius: 10, fill: pillBg, border: pal.hairlineColor, borderWidth: 0.5, opacity: cardsReveal, scale: scale)
                    addSolidRect(x: tx + 7, y: cy + 7.5, w: 5, h: 5, radius: 2.5, fill: pal.goodGreen, opacity: cardsReveal, scale: scale)
                    drawLine(tool, x: tx + 15, y: cy + 3.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: cardsReveal * 0.9, clipPx: frontClip, scale: scale)
                    tx += tw + 6
                }
                cy += 28
            }

            for line in frontReplyLines {
                drawLine(line, x: cardX + 32, y: cy, role: .regular, sizePt: 13.0, color: pal.skyTextPrimary, opacity: cardsReveal, clipPx: frontClip, scale: scale)
                cy += 18.5
            }
        }

        // ====================================================================
        // 5. TOP CHROME LAYER (`.skyTop` — Top-Right Stage Bar, Web Port Pills, Shader Sub-Pills, ⌘F Search, Exit Pill, Sky Capsule, HUD)
        // ====================================================================
        activeLayer = .skyTop

        // 5A. Compact Top-Right Multi-Slot Stage Bar: [Changes | Terminal | Surface | Preview | Shaders] + [Expand ⌘↵] + [Light/Dark]
        do {
            let slotKinds = CompanionSlotKind.allCases
            let pillH: Float = 26
            let gap: Float = 5
            let expandLabel = expClamped > 0.5 ? "Split" : "Expand ⌘↵"
            let themeLabel = state.lightModeTarget ? "Dark" : "Light"

            let slotWidths: [Float] = slotKinds.map { Float(atlas.measureWidth(text: $0.shortLabel, role: .medium, sizePt: 11)) + 16 }
            let expandW = Float(atlas.measureWidth(text: expandLabel, role: .medium, sizePt: 11)) + 16
            let themeW = Float(atlas.measureWidth(text: themeLabel, role: .medium, sizePt: 11)) + 16

            var totalW: Float = expandW + themeW + gap * 2
            for w in slotWidths { totalW += w + gap }

            let barX = max(12, W - totalW - 14)
            let barY: Float = 10
            var px = barX

            for (idx, kind) in slotKinds.enumerated() {
                let w = slotWidths[idx]
                let isActive = slots.contains(kind)
                let rect = CGRect(x: CGFloat(px), y: CGFloat(barY), width: CGFloat(w), height: CGFloat(pillH))
                addSkyGlassRect(
                    x: px, y: barY, w: w, h: pillH, radius: 13,
                    fill: pal.glassFill,
                    border: isActive ? SIMD4<Float>(0.42, 0.72, 1.0, 0.55) : pal.glassBorder,
                    borderWidth: isActive ? 1.1 : 0.75,
                    opacity: isActive ? 0.98 : 0.82,
                    lightMode: light, glassStrength: 0.90, scale: scale
                )
                drawLine(
                    kind.shortLabel,
                    x: px + 8, y: barY + 6,
                    role: isActive ? .semibold : .medium, sizePt: 11,
                    color: isActive ? pal.skyTextPrimary : pal.skyTextMuted,
                    opacity: 1.0, scale: scale
                )
                state.hitRegions.append(HitRegion(rectPt: rect, action: .toggleSlot(kind)))
                px += w + gap
            }

            // Expand / Split pill
            let expRect = CGRect(x: CGFloat(px), y: CGFloat(barY), width: CGFloat(expandW), height: CGFloat(pillH))
            addSkyGlassRect(
                x: px, y: barY, w: expandW, h: pillH, radius: 13,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.75,
                opacity: 0.92, lightMode: light, glassStrength: 0.90, scale: scale
            )
            drawLine(expandLabel, x: px + 8, y: barY + 6, role: .medium, sizePt: 11, color: pal.skyTextPrimary, opacity: 0.95, scale: scale)
            state.hitRegions.append(HitRegion(rectPt: expRect, action: .toggleFullscreen))
            px += expandW + gap

            // Light / Dark pill
            let thRect = CGRect(x: CGFloat(px), y: CGFloat(barY), width: CGFloat(themeW), height: CGFloat(pillH))
            addSkyGlassRect(
                x: px, y: barY, w: themeW, h: pillH, radius: 13,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.75,
                opacity: 0.92, lightMode: light, glassStrength: 0.90, scale: scale
            )
            drawLine(themeLabel, x: px + 8, y: barY + 6, role: .medium, sizePt: 11, color: pal.skyTextPrimary, opacity: 0.95, scale: scale)
            state.hitRegions.append(HitRegion(rectPt: thRect, action: .toggleTheme))
        }

        // 5B. Compact Detected-Port Pill Bar over `.web` slot when local dev servers are detected
        if let ws = webSlotGeo, ws.opacity > 0.3 {
            if !state.previewStatus.ports.isEmpty {
                let exitOffset: Float = expClamped > 0.5 ? 210 : 12
                var px = Float(ws.rectPt.minX) + exitOffset
                let py = expClamped > 0.5 ? Float(10) : (Float(ws.rectPt.minY) + 12)
                for p in state.previewStatus.ports.prefix(3) {
                    let isAct = state.previewStatus.activePort == p.port
                    let lbl = ":\(p.port) \(p.command)"
                    let shortLbl = atlas.truncateSingleLine(text: lbl, role: .monoMedium, sizePt: 10.5, maxWidthPt: 110)
                    let pw = Float(atlas.measureWidth(text: shortLbl, role: .monoMedium, sizePt: 10.5)) + 18
                    if px + pw > Float(ws.rectPt.maxX) - (expClamped > 0.5 ? 460 : 12) { break }
                    let pRect = CGRect(x: CGFloat(px), y: CGFloat(py), width: CGFloat(pw), height: 24)
                    addSkyGlassRect(
                        x: px, y: py, w: pw, h: 24, radius: 12,
                        fill: pal.glassFill,
                        border: isAct ? pal.goodGreen : pal.glassBorder,
                        borderWidth: isAct ? 1.1 : 0.75,
                        opacity: 0.94 * ws.opacity, lightMode: light, glassStrength: 0.95, scale: scale
                    )
                    drawLine(shortLbl, x: px + 9, y: py + 5.5, role: .monoMedium, sizePt: 10.5, color: isAct ? pal.goodGreen : pal.skyTextPrimary, opacity: ws.opacity, scale: scale)
                    state.hitRegions.append(HitRegion(rectPt: pRect, action: .activatePreviewPort(p.port)))
                    px += pw + 6
                }
            }

            if osrBridge.latestTexture == nil {
                let msg = osrBridge.isRunning ? "Booting Chromium GPU IOSurface…" : osrBridge.statusNote
                let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 12.5))
                let mx = Float(ws.rectPt.midX) - mw * 0.5
                let my = Float(ws.rectPt.midY) - 8
                drawLine(msg, x: mx, y: my, role: .medium, sizePt: 12.5, color: pal.textMuted, opacity: 0.85 * ws.opacity, scale: scale)
            }
        }

        // 5C. Compact Shader Sub-Mode Pills (`Vivid / White / Dark / Quad`) inside `.shader` slot
        if let ss = shaderSlotGeo, ss.opacity > 0.3 {
            let modes: [ArtifactSceneMode] = [.vivid, .white, .dark, .quad]
            var px = Float(ss.rectPt.minX) + 12
            let py = Float(ss.rectPt.minY) + (expClamped > 0.5 ? 48 : 12)
            for mode in modes {
                let isSel = (mode == state.sceneMode) || (!state.sceneMode.isContinuouslyAnimatedShader && mode == .vivid)
                let w = Float(atlas.measureWidth(text: mode.shortLabel, role: .medium, sizePt: 10.5)) + 16
                let mRect = CGRect(x: CGFloat(px), y: CGFloat(py), width: CGFloat(w), height: 24)
                addSkyGlassRect(
                    x: px, y: py, w: w, h: 24, radius: 12,
                    fill: pal.glassFill,
                    border: isSel ? SIMD4<Float>(1, 1, 1, 0.45) : pal.glassBorder,
                    borderWidth: isSel ? 1.1 : 0.75,
                    opacity: (isSel ? 0.96 : 0.80) * ss.opacity,
                    lightMode: light, glassStrength: 0.92, scale: scale
                )
                drawLine(mode.shortLabel, x: px + 8, y: py + 5.5, role: isSel ? .semibold : .medium, sizePt: 10.5, color: isSel ? pal.skyTextPrimary : pal.skyTextMuted, opacity: ss.opacity, scale: scale)
                state.hitRegions.append(HitRegion(rectPt: mRect, action: .selectScene(mode)))
                px += w + 5
            }
        }

        // 5D. Top-Left Fullscreen Exit Pill
        let skyAlpha = smoothstep(0.32, 0.88, expClamped)
        if skyAlpha > 0.01 {
            let activeSlotKind = slots[fsIdx]
            let exitTitle = "← Split · \(activeSlotKind.label)"
            let exitW = Float(atlas.measureWidth(text: exitTitle, role: .medium, sizePt: 11.5)) + 24
            let exitY: Float = 10 - (1.0 - skyAlpha) * 6
            let exitRect = CGRect(x: 84, y: CGFloat(exitY), width: CGFloat(exitW), height: 26)
            addShadowRect(x: 84, y: exitY + 3, w: exitW, h: 26, radius: 13, spread: 16, opacity: skyAlpha * 0.26, scale: scale)
            addSkyGlassRect(
                x: 84, y: exitY, w: exitW, h: 26, radius: 13,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.85,
                opacity: skyAlpha, lightMode: light, glassStrength: 1.0, scale: scale
            )
            drawLine(exitTitle, x: 96, y: exitY + 6.5, role: .medium, sizePt: 11.5, color: pal.skyTextPrimary, opacity: skyAlpha, scale: scale)
            if skyAlpha > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: exitRect, action: .toggleFullscreen))
            }
        }

        // 5E. Sleek Sky Glass `⌘F` Search Bar at top-right of Chat column
        if selection.searchOpen && splitChatAlpha > 0.3 {
            let barW: Float = min(240, max(160, chatW - 36))
            let barH: Float = 30
            let bx = chatX + chatW - barW - 18
            let by: Float = 52
            addShadowRect(x: bx, y: by + 4, w: barW, h: barH, radius: 12, spread: 14, opacity: 0.24 * splitChatAlpha, scale: scale)
            addSkyGlassRect(
                x: bx, y: by, w: barW, h: barH, radius: 12,
                fill: pal.glassFill, border: pal.accentBlue, borderWidth: 0.9,
                opacity: splitChatAlpha, lightMode: light, glassStrength: 0.95, scale: scale
            )
            let countStr = selection.searchMatches.isEmpty
                ? "0 / 0"
                : "\(selection.activeSearchMatchIndex + 1) / \(selection.searchMatches.count)"
            let countW = Float(atlas.measureWidth(text: countStr, role: .monoMedium, sizePt: 10.5))
            drawLine(countStr, x: bx + barW - countW - 10, y: by + 8.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextMuted, opacity: splitChatAlpha, scale: scale)

            let queryMaxW = CGFloat(max(40, barW - countW - 34))
            let displayQuery = selection.searchQuery.isEmpty ? "Find in thread…" : selection.searchQuery
            drawLine(
                "⌕  " + atlas.truncateSingleLine(text: displayQuery, role: .regular, sizePt: 12, maxWidthPt: queryMaxW),
                x: bx + 10, y: by + 7.5,
                role: .regular, sizePt: 12,
                color: selection.searchQuery.isEmpty ? pal.skyTextMuted : pal.skyTextPrimary,
                opacity: splitChatAlpha, scale: scale
            )
        }

        // 5F. Morphing Sky Capsule / Composer Pill
        do {
            let cx = Float(capsuleRect.minX)
            let cy = Float(capsuleRect.minY)
            let cw = Float(capsuleRect.width)
            let ch = Float(capsuleRect.height)
            let capsuleRadius = min(22.0, ch * 0.5)

            addShadowRect(x: cx, y: cy + 6, w: cw, h: ch, radius: capsuleRadius, spread: 20, opacity: 0.28, scale: scale)
            addSkyGlassRect(
                x: cx, y: cy, w: cw, h: ch, radius: capsuleRadius,
                fill: pal.glassFill,
                border: state.composerFocused ? SIMD4<Float>(1, 1, 1, 0.42) : pal.glassBorder,
                borderWidth: state.composerFocused ? 1.15 : 0.85,
                opacity: 1.0,
                lightMode: light,
                glassStrength: mixFloat(0.68, 1.0, expClamped),
                scale: scale
            )

            // Luminous Pearl Sky Orb (Mode 2)
            let orbState: Float = (state.livePendingCount > 0 || !state.pendingRequests.isEmpty) ? 2 : (state.livePhase == "working" ? 1 : 0)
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
                    radius: 7, fill: microBg, border: pal.glassBorder, borderWidth: 0.5, opacity: 0.92, scale: scale
                )
                drawLine(badge, x: Float(badgeRect.minX) + 8, y: Float(badgeRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.9, scale: scale)
                rightEdge -= (badgeW + 6)

                if expClamped > 0.5 {
                    let cardsLbl = state.skyCardsVisible ? (state.skyDeckFanned ? "Stack" : "Deck") : "Cards"
                    let cW = Float(atlas.measureWidth(text: cardsLbl, role: .medium, sizePt: 10.5)) + 16
                    let cRect = CGRect(x: CGFloat(rightEdge - cW), y: CGFloat(cy + ch - 33), width: CGFloat(cW), height: 22)
                    addSolidRect(
                        x: Float(cRect.minX), y: Float(cRect.minY), w: cW, h: 22,
                        radius: 7, fill: microBg, border: pal.glassBorder, borderWidth: 0.5, opacity: 0.92, scale: scale
                    )
                    drawLine(cardsLbl, x: Float(cRect.minX) + 8, y: Float(cRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.9, scale: scale)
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
                    let rawTitle = (state.activeSession?.title ?? "Superspace").replacingOccurrences(of: "\n", with: " ")
                    let truncated = atlas.truncateSingleLine(text: rawTitle, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(inputMaxW - 44))
                    placeholder = (truncated == rawTitle && !truncated.hasSuffix("…")) ? "Ask \(truncated)…" : "Ask \(truncated)"
                }
                let inputClip = SIMD4<Float>(inputLeft * scale, cy * scale, inputMaxW * scale, ch * scale)
                drawLine(placeholder, x: inputLeft, y: cy + 13, role: .regular, sizePt: 13.5, color: pal.skyTextMuted, opacity: 0.78, clipPx: inputClip, scale: scale)
            } else if !useNativeOverlayComposer {
                let inputClip = SIMD4<Float>(inputLeft * scale, cy * scale, inputMaxW * scale, ch * scale)
                drawLine(fullDraft, x: inputLeft, y: cy + 13, role: .regular, sizePt: 13.5, color: pal.skyTextPrimary, opacity: 1.0, clipPx: inputClip, scale: scale)
            }

            state.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(inputLeft - 4), y: CGFloat(cy), width: CGFloat(inputMaxW + 8), height: CGFloat(ch)),
                action: .focusComposer
            ))
        }

        // 5G. Optional 120Hz Telemetry HUD (Toggle with Cmd+I or --hud)
        if state.showHud {
            let hz = state.lastPresentedIntervalMs > 0.1 ? Int((1000.0 / state.lastPresentedIntervalMs).rounded()) : 120
            let osrTag = state.osrFramesReceived > 0 ? " · OSR \(state.osrFramesReceived)f" : ""
            let hudText = String(format: "%d Hz · Pres %.2f ms · GPU %.2f ms · Idle %d%@", hz, state.lastPresentedIntervalMs, state.lastGpuTimeMs, state.idleSuspensionCount, osrTag)
            let hudW = Float(atlas.measureWidth(text: hudText, role: .mono, sizePt: 10.5)) + 20
            let hudX = (W - hudW) * 0.5
            let hudY: Float = 10
            addSkyGlassRect(
                x: hudX, y: hudY, w: hudW, h: 24, radius: 12,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.75,
                opacity: 0.92, lightMode: light, glassStrength: 0.95, scale: scale
            )
            drawLine(hudText, x: hudX + 10, y: hudY + 5, role: .mono, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92, scale: scale)
        }

        // 5H. Liquid Glass `⌘K` Command Palette Overlay (Topmost in `.skyTop`)
        if commandPalette.isOpen {
            buildCommandPaletteOverlay(state: state, windowW: W, windowH: H, pal: pal, scale: scale)
        } else {
            lastCommandPaletteRectPt = .zero
        }

        return FrameLayoutInfo(webSlot: webSlotGeo, shaderSlot: shaderSlotGeo)
    }

    // MARK: - Companion Slot 1: Native GPU Syntax-Highlighted Git Diff Viewer (Open-Canvas!)

    private func buildDiffSlotLayer(
        state: WorkspaceState,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        alpha: Float,
        pal: ThemePalette,
        scale: Float
    ) {
        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)
        let clipPx = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        // Open-canvas rule: no heavy enclosing box in split mode; subtle obsidian wash only when morphing fullscreen
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.86
            let washBg = mixColor(SIMD4<Float>(0.028, 0.036, 0.060, 1.0), SIMD4<Float>(0.955, 0.968, 0.988, 1.0), pal.light)
            addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha, scale: scale)
        } else {
            // Whisper vertical divider on open canvas
            addSolidRect(x: ax - 5, y: ay + 4, w: 0.75, h: ah - 8, radius: 0, fill: pal.hairlineColor, opacity: alpha, scale: scale)
        }

        let topPad: Float = (isFullscreenSlot && expClamped > 0.4) ? 52 : 6
        let innerX = ax + 14
        let innerW = max(120, aw - 28)
        let changes = state.sessionChanges ?? WorkspaceState.offlineSyntheticChanges

        let totalAdded = changes.files.reduce(0) { $0 + $1.added }
        let totalRemoved = changes.files.reduce(0) { $0 + $1.removed }
        let branchStr = changes.branch ?? "working tree"

        // Header: `branch · N files · +A / -R` + Refresh button
        let headerY = ay + topPad
        let refreshW: Float = 56
        let refreshRect = CGRect(x: CGFloat(innerX + innerW - refreshW), y: CGFloat(headerY), width: CGFloat(refreshW), height: 22)
        addSolidRect(
            x: Float(refreshRect.minX), y: Float(refreshRect.minY), w: refreshW, h: 22,
            radius: 11, fill: pal.activePillFill, border: pal.hairlineColor, borderWidth: 0.65,
            opacity: alpha, clipPx: clipPx, scale: scale
        )
        drawLine("Refresh", x: Float(refreshRect.minX) + 8, y: Float(refreshRect.minY) + 4.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx, scale: scale)
        if alpha > 0.5 {
            state.hitRegions.append(HitRegion(rectPt: refreshRect, action: .refreshDiffs))
        }

        let headerSummary = "\(branchStr) · \(changes.files.count) \(changes.files.count == 1 ? "file" : "files")"
        let sumW = Float(atlas.measureWidth(text: headerSummary, role: .semibold, sizePt: 12))
        drawLine(
            atlas.truncateSingleLine(text: headerSummary, role: .semibold, sizePt: 12, maxWidthPt: CGFloat(innerW - refreshW - 90)),
            x: innerX, y: headerY + 3.5, role: .semibold, sizePt: 12, color: pal.textPrimary, opacity: alpha, clipPx: clipPx, scale: scale
        )
        let statX = min(innerX + sumW + 10, innerX + innerW - refreshW - 74)
        let addLbl = "+\(totalAdded)"
        let addW = Float(atlas.measureWidth(text: addLbl, role: .monoMedium, sizePt: 11))
        drawLine(addLbl, x: statX, y: headerY + 4.5, role: .monoMedium, sizePt: 11, color: pal.goodGreen, opacity: alpha, clipPx: clipPx, scale: scale)
        drawLine("-\(totalRemoved)", x: statX + addW + 6, y: headerY + 4.5, role: .monoMedium, sizePt: 11, color: pal.badRose, opacity: alpha, clipPx: clipPx, scale: scale)

        // Clickable file chips row
        var chipX = innerX
        let chipY = headerY + 29
        let selectedPath = state.selectedDiffFilePath ?? changes.files.first?.path
        for f in changes.files.prefix(6) {
            let leaf = (f.path as NSString).lastPathComponent
            let chipText = "\(leaf) +\(f.added)/-\(f.removed)"
            let chipW = min(innerW * 0.6, Float(atlas.measureWidth(text: chipText, role: .monoMedium, sizePt: 10.5)) + 16)
            if chipX + chipW > innerX + innerW { break }
            let isSel = (f.path == selectedPath)
            let cRect = CGRect(x: CGFloat(chipX), y: CGFloat(chipY), width: CGFloat(chipW), height: 22)
            addSolidRect(
                x: chipX, y: chipY, w: chipW, h: 22, radius: 11,
                fill: isSel ? pal.activePillFill : mixColor(SIMD4<Float>(1, 1, 1, 0.03), SIMD4<Float>(0.08, 0.12, 0.22, 0.04), pal.light),
                border: isSel ? pal.activePillBorder : pal.hairlineColor,
                borderWidth: isSel ? 0.85 : 0.5,
                opacity: alpha, clipPx: clipPx, scale: scale
            )
            drawLine(
                atlas.truncateSingleLine(text: chipText, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(chipW - 14)),
                x: chipX + 8, y: chipY + 4.5,
                role: .monoMedium, sizePt: 10.5,
                color: isSel ? pal.textPrimary : pal.textMuted,
                opacity: alpha, clipPx: clipPx, scale: scale
            )
            if alpha > 0.5 {
                state.hitRegions.append(HitRegion(rectPt: cRect, action: .selectDiffFile(f.path)))
            }
            chipX += chipW + 6
        }

        // Whisper hairline separating header from diff stream
        let bodyTop = chipY + 30
        addSolidRect(x: innerX, y: bodyTop - 4, w: innerW, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: clipPx, scale: scale)

        let bodyH = max(60, (ay + ah) - bodyTop - 6)
        let bodyClipPx = SIMD4<Float>(ax * scale, bodyTop * scale, aw * scale, bodyH * scale)

        let filesToRender: [ChangedFileModel] = {
            if let sel = selectedPath, let match = changes.files.first(where: { $0.path == sel }) {
                return [match]
            }
            return changes.files
        }()

        if filesToRender.isEmpty {
            let emptyMsg = changes.note ?? (changes.git ? "Working tree clean — no uncommitted diffs." : "No git repository detected.")
            drawLine(emptyMsg, x: innerX, y: bodyTop + 14, role: .regular, sizePt: 12.5, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx, scale: scale)
            state.diffMaxScrollY = 0
            return
        }

        let addTint = SIMD4<Float>(0.16, 0.72, 0.45, 0.14)
        let remTint = SIMD4<Float>(0.92, 0.30, 0.34, 0.14)
        let hunkHeaderBg = mixColor(SIMD4<Float>(0.36, 0.64, 0.96, 0.08), SIMD4<Float>(0.16, 0.44, 0.86, 0.07), pal.light)

        var scrollVP = ScrollViewport(contentHeight: 0, viewportHeight: bodyH, scrollOffset: Float(state.diffScrollY))
        var contentCursor: Float = 4
        let lineH: Float = 18.0
        let gutterW: Float = 68.0

        for file in filesToRender {
            let fileExt = (file.path as NSString).pathExtension

            // File path label
            if scrollVP.isVisible(y: contentCursor, height: 22) {
                let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                drawLine(
                    atlas.truncateSingleLine(text: file.path, role: .monoMedium, sizePt: 11, maxWidthPt: CGFloat(innerW)),
                    x: innerX, y: drawY + 2, role: .monoMedium, sizePt: 11, color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx, scale: scale
                )
            }
            contentCursor += 24

            if file.binary {
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    drawLine("Binary file changed", x: innerX, y: drawY, role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx, scale: scale)
                }
                contentCursor += 26
                continue
            }

            if file.hunks.isEmpty {
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    drawLine("Loading diff hunks…", x: innerX, y: drawY, role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx, scale: scale)
                }
                contentCursor += 26
                continue
            }

            var fileLineOrdinal = 0
            for hunk in file.hunks {
                // Hunk header
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    addSolidRect(x: innerX, y: drawY, w: innerW, h: 20, radius: 6, fill: hunkHeaderBg, opacity: alpha, clipPx: bodyClipPx, scale: scale)
                    let hdr = "@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@"
                    drawLine(hdr, x: innerX + 8, y: drawY + 3.5, role: .monoMedium, sizePt: 10.5, color: pal.accentBlue, opacity: alpha * 0.9, clipPx: bodyClipPx, scale: scale)
                }
                contentCursor += 24

                var oldLineNo = hunk.oldStart
                var newLineNo = hunk.newStart

                for rawLine in hunk.lines {
                    let logicalLineOrd = fileLineOrdinal
                    fileLineOrdinal += 1

                    let firstChar = rawLine.first
                    let isAdd = (firstChar == "+")
                    let isRem = (firstChar == "-")
                    let isCtx = (firstChar == " ")
                    let codeText: String = (isAdd || isRem || isCtx) ? String(rawLine.dropFirst()) : rawLine

                    let oldStr: String
                    let newStr: String
                    if isAdd {
                        oldStr = ""
                        newStr = "\(newLineNo)"
                        newLineNo += 1
                    } else if isRem {
                        oldStr = "\(oldLineNo)"
                        newStr = ""
                        oldLineNo += 1
                    } else {
                        oldStr = "\(oldLineNo)"
                        newStr = "\(newLineNo)"
                        oldLineNo += 1
                        newLineNo += 1
                    }

                    if scrollVP.isVisible(y: contentCursor, height: lineH) {
                        let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                        if isAdd {
                            addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: addTint, opacity: alpha, clipPx: bodyClipPx, scale: scale)
                        } else if isRem {
                            addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: remTint, opacity: alpha, clipPx: bodyClipPx, scale: scale)
                        }

                        // `old | new` gutter
                        if !oldStr.isEmpty {
                            drawLine(oldStr, x: innerX + 4, y: drawY + 2, role: .mono, sizePt: 10.2, color: pal.textMuted, opacity: alpha * 0.78, clipPx: bodyClipPx, scale: scale)
                        }
                        if !newStr.isEmpty {
                            drawLine(newStr, x: innerX + 34, y: drawY + 2, role: .mono, sizePt: 10.2, color: pal.textMuted, opacity: alpha * 0.78, clipPx: bodyClipPx, scale: scale)
                        }
                        addSolidRect(x: innerX + gutterW - 4, y: drawY, w: 0.5, h: lineH, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: bodyClipPx, scale: scale)

                        // Prefix sign (`+` / `-`)
                        let signX = innerX + gutterW + 2
                        if isAdd {
                            drawLine("+", x: signX, y: drawY + 1.5, role: .monoMedium, sizePt: 11.5, color: pal.goodGreen, opacity: alpha, clipPx: bodyClipPx, scale: scale)
                        } else if isRem {
                            drawLine("-", x: signX, y: drawY + 1.5, role: .monoMedium, sizePt: 11.5, color: pal.badRose, opacity: alpha, clipPx: bodyClipPx, scale: scale)
                        }

                        let codeX = innerX + gutterW + 14
                        let codeMaxW = max(60, innerW - gutterW - 18)
                        let visibleCode = atlas.truncateSingleLine(text: codeText, role: .mono, sizePt: 11.5, maxWidthPt: CGFloat(codeMaxW))

                        if alpha > 0.5 && drawY + lineH >= bodyTop && drawY <= bodyTop + bodyH {
                            let measuredW = max(12, atlas.measureWidth(text: visibleCode, role: .mono, sizePt: 11.5))
                            selection.registerLine(
                                surface: "diff",
                                blockId: file.path,
                                lineOrdinal: logicalLineOrd,
                                text: visibleCode,
                                rectPt: CGRect(x: CGFloat(codeX), y: CGFloat(drawY + 1), width: measuredW, height: CGFloat(lineH - 2)),
                                role: .mono,
                                sizePt: 11.5
                            )
                        }

                        drawSyntaxHighlightedLine(
                            visibleCode, fileExtension: fileExt,
                            x: codeX, y: drawY + 1.5, sizePt: 11.5,
                            light: pal.light, opacity: alpha * 0.96,
                            clipPx: bodyClipPx, scale: scale
                        )
                    }
                    contentCursor += lineH
                }
                contentCursor += 10
            }
        }

        scrollVP.contentHeight = contentCursor + 24
        state.diffMaxScrollY = Double(scrollVP.maxOffset)
    }

    // MARK: - Companion Slot 2: Native 120Hz GPU Terminal PTY (Bounded Obsidian Viewport!)

    private func buildTerminalSlotLayer(
        state: WorkspaceState,
        rectPt: CGRect,
        radiusPt: Float,
        alpha: Float,
        pal: ThemePalette,
        scale: Float
    ) {
        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)

        // Bounded foreign viewport rule: crisp rounded inner obsidian viewport frame (`14pt -> 0pt`)
        let termBg = SIMD4<Float>(0.025, 0.032, 0.052, 0.94)
        let termBorder = state.terminalFocused
            ? SIMD4<Float>(0.36, 0.68, 0.99, 0.65)
            : mixColor(SIMD4<Float>(1, 1, 1, 0.14), SIMD4<Float>(0.08, 0.12, 0.22, 0.22), pal.light)
        let borderW: Float = radiusPt > 0.5 ? (state.terminalFocused ? 1.25 : 0.85) : 0

        addSolidRect(
            x: ax, y: ay, w: aw, h: ah,
            radius: radiusPt, fill: termBg, border: termBorder, borderWidth: borderW,
            opacity: alpha, scale: scale
        )

        if alpha > 0.5 {
            state.hitRegions.append(HitRegion(rectPt: rectPt, action: .focusTerminal))
        }

        let headerH: Float = 26
        let topPad: Float = radiusPt < 1.0 ? 44 : 0
        let headerY = ay + topPad
        let termClip = SIMD4<Float>(ax * scale, (headerY + headerH) * scale, aw * scale, max(20, ah - headerH - topPad) * scale)

        // Minimal bounded viewport header bar
        let isTermActive = terminalPTY.isRunning || isRemoteTerminalConnected
        let runDotCol: SIMD4<Float> = isTermActive ? pal.goodGreen : pal.textMuted
        addSolidRect(x: ax + 12, y: headerY + 10, w: 6, h: 6, radius: 3, fill: runDotCol, opacity: alpha, scale: scale)

        let cellMetrics = atlas.measureMonospaceCell(sizePt: 12.0)
        let cellW = Float(cellMetrics.widthPt)
        let cellH = Float(cellMetrics.heightPt)

        let padX: Float = 12
        let padY: Float = 8
        let gridOriginX = ax + padX
        let gridOriginY = headerY + headerH + padY
        let usableW = max(cellW * 12, aw - padX * 2)
        let usableH = max(cellH * 4, ah - topPad - headerH - padY * 2)

        let fitCols = max(20, min(220, Int(floor(usableW / max(1, cellW)))))
        let fitRows = max(6, min(96, Int(floor(usableH / max(1, cellH)))))

        if state.expansionSpring.isSettled && isTermActive &&
            (fitCols != lastTerminalGridSize.cols || fitRows != lastTerminalGridSize.rows) {
            lastTerminalGridSize = (fitCols, fitRows)
            terminalPTY.resize(cols: fitCols, rows: fitRows)
            onTerminalResize?(fitCols, fitRows)
        }

        let baseTermTitle = remoteTerminalStatusLabel ?? terminalPTY.title
        let headerTitle = "\(baseTermTitle) · \(fitCols)×\(fitRows)"
        drawLine(
            atlas.truncateSingleLine(text: headerTitle, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(aw - 110)),
            x: ax + 24, y: headerY + 6.5,
            role: .monoMedium, sizePt: 10.5,
            color: SIMD4<Float>(0.78, 0.83, 0.90, 0.86),
            opacity: alpha, scale: scale
        )
        let cue = state.terminalFocused ? "Focused" : "Click to type"
        let cueW = Float(atlas.measureWidth(text: cue, role: .medium, sizePt: 10))
        drawLine(
            cue, x: ax + aw - cueW - 12, y: headerY + 7,
            role: .medium, sizePt: 10,
            color: state.terminalFocused ? pal.accentBlue : SIMD4<Float>(0.55, 0.61, 0.70, 0.62),
            opacity: alpha, scale: scale
        )
        addSolidRect(x: ax + 10, y: headerY + headerH, w: aw - 20, h: 0.5, radius: 0, fill: SIMD4<Float>(1, 1, 1, 0.08), opacity: alpha, scale: scale)

        // Render VT100 TerminalSnapshot grouping contiguous same-style cells per row!
        let snap = terminalPTY.snapshot()
        let clampedScroll = max(0, min(snap.scrollbackCount, state.terminalScrollLines))
        state.terminalScrollLines = clampedScroll

        let totalLines = snap.lines.count
        let visibleRowCount = min(fitRows, snap.rows)
        let endIdx = max(0, totalLines - clampedScroll)
        let startIdx = max(0, endIdx - visibleRowCount)

        for (displayRow, lineIdx) in (startIdx..<endIdx).enumerated() {
            let rowCells = snap.lines[lineIdx]
            let rowY = gridOriginY + Float(displayRow) * cellH
            if rowY > ay + ah { break }

            let colLimit = min(rowCells.count, fitCols)
            var col = 0
            while col < colLimit {
                let first = rowCells[col]
                let effFg = first.inverse ? (first.bg.w > 0.01 ? first.bg : SIMD4<Float>(0.025, 0.032, 0.052, 1.0)) : first.fg
                let effBg = first.inverse ? first.fg : first.bg
                let isBold = first.bold
                let isDim = first.dim
                let isUnderline = first.underline

                // Batch contiguous same-style cells into one `drawLine` run
                var runEnd = col + 1
                while runEnd < colLimit {
                    let c = rowCells[runEnd]
                    let cFg = c.inverse ? (c.bg.w > 0.01 ? c.bg : SIMD4<Float>(0.025, 0.032, 0.052, 1.0)) : c.fg
                    let cBg = c.inverse ? c.fg : c.bg
                    if cFg != effFg || cBg != effBg || c.bold != isBold || c.dim != isDim || c.underline != isUnderline {
                        break
                    }
                    runEnd += 1
                }

                let runX = gridOriginX + Float(col) * cellW
                let runW = Float(runEnd - col) * cellW

                if effBg.w > 0.01 {
                    addSolidRect(
                        x: runX, y: rowY, w: runW, h: cellH,
                        radius: 0, fill: effBg, opacity: alpha, clipPx: termClip, scale: scale
                    )
                }
                if isUnderline {
                    addSolidRect(
                        x: runX, y: rowY + cellH - 2, w: runW, h: 1.0,
                        radius: 0, fill: effFg, opacity: alpha * (isDim ? 0.55 : 0.9), clipPx: termClip, scale: scale
                    )
                }

                // Build run string; skip atlas call for all-space runs
                var hasNonSpace = false
                for k in col..<runEnd {
                    if rowCells[k].char != " " { hasNonSpace = true; break }
                }
                if hasNonSpace {
                    var str = ""
                    str.reserveCapacity(runEnd - col)
                    for k in col..<runEnd {
                        str.append(rowCells[k].char)
                    }
                    // Trim trailing spaces so atlas texture stays compact
                    while str.last == " " { str.removeLast() }
                    if !str.isEmpty {
                        drawLine(
                            str,
                            x: runX, y: rowY,
                            role: isBold ? .monoMedium : .mono,
                            sizePt: 12.0,
                            color: effFg,
                            opacity: alpha * (isDim ? 0.55 : 1.0),
                            clipPx: termClip,
                            scale: scale
                        )
                    }
                }

                col = runEnd
            }
        }

        // Crisp terminal cursor (active when scrolled to bottom)
        if clampedScroll == 0 && snap.cursorVisible {
            let activeScreenStart = snap.scrollbackCount
            let cursorLineInAll = activeScreenStart + snap.cursorRow
            if cursorLineInAll >= startIdx && cursorLineInAll < endIdx && snap.cursorCol < fitCols {
                let cursorDisplayRow = cursorLineInAll - startIdx
                let cx = gridOriginX + Float(snap.cursorCol) * cellW
                let cy = gridOriginY + Float(cursorDisplayRow) * cellH
                if state.terminalFocused {
                    addSolidRect(
                        x: cx, y: cy + 1, w: max(7, cellW), h: cellH - 2,
                        radius: 2, fill: SIMD4<Float>(0.54, 0.78, 0.98, 0.72),
                        opacity: alpha, clipPx: termClip, scale: scale
                    )
                } else {
                    addSolidRect(
                        x: cx, y: cy + 1, w: max(7, cellW), h: cellH - 2,
                        radius: 2, fill: SIMD4<Float>(0, 0, 0, 0),
                        border: SIMD4<Float>(0.65, 0.74, 0.86, 0.55), borderWidth: 1.0,
                        opacity: alpha, clipPx: termClip, scale: scale
                    )
                }
            }
        }
    }

    // MARK: - Companion Slot 3: Declarative Tier-1 Native Surface & Markdown Document (Open-Canvas!)

    private func buildNativeSurfaceSlotLayer(
        state: WorkspaceState,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        alpha: Float,
        pal: ThemePalette,
        scale: Float
    ) {
        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)

        let innerCardBg = mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.06, 0.10, 0.18, 0.045), pal.light)
        let artClip = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        // Open-canvas rule: no heavy enclosing rounded box in split mode; whisper divider only!
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.88
            let washBg = mixColor(SIMD4<Float>(0.032, 0.040, 0.066, 1.0), SIMD4<Float>(0.962, 0.974, 0.992, 1.0), pal.light)
            addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha, scale: scale)
        } else {
            addSolidRect(x: ax - 5, y: ay + 4, w: 0.75, h: ah - 8, radius: 0, fill: pal.hairlineColor, opacity: alpha, scale: scale)
        }

        let art = state.selectedArtifact ?? WorkspaceState.defaultNativeSurface
        let contentW = min(max(180, aw - 36), 760)
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = (isFullscreenSlot && expClamped > 0.4) ? 56 : 12

        var scrollVP = ScrollViewport(contentHeight: 0, viewportHeight: ah, scrollOffset: Float(state.artifactScrollY))
        var cursorY: Float = topOffset

        func drawY(_ cy: Float) -> Float { ay + cy - scrollVP.scrollOffset }

        func toneColor(_ tone: String) -> SIMD4<Float> {
            switch tone {
            case "good": return pal.goodGreen
            case "warn": return pal.warnAmber
            case "bad": return pal.badRose
            case "accent": return pal.accentBlue
            default: return pal.textSecondary
            }
        }

        // Header
        if scrollVP.isVisible(y: cursorY, height: 46) {
            let y = drawY(cursorY)
            drawLine(art.kind.uppercased(), x: leftX, y: y, role: .semibold, sizePt: 10, color: pal.accentBlue, opacity: alpha, clipPx: artClip, scale: scale)
            drawLine(
                atlas.truncateSingleLine(text: art.title, role: .semibold, sizePt: 18, maxWidthPt: CGFloat(contentW)),
                x: leftX, y: y + 17, role: .semibold, sizePt: 18, color: pal.textPrimary, opacity: alpha, clipPx: artClip, scale: scale
            )
        }
        cursorY += 44

        if let payload = art.surfacePayload {
            if let sub = payload.subtitle {
                if scrollVP.isVisible(y: cursorY, height: 22) {
                    drawLine(
                        atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12, maxWidthPt: CGFloat(contentW)),
                        x: leftX, y: drawY(cursorY), role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: artClip, scale: scale
                    )
                }
                cursorY += 24
            }

            for block in payload.blocks {
                switch block {
                case .metrics(let title, let items):
                    let cols = max(1, min(items.count, contentW < 360 ? 2 : 3))
                    let rows = (items.count + cols - 1) / cols
                    let titleH: Float = title != nil ? 18 : 0
                    let itemH: Float = 66
                    let gapY: Float = 8
                    let gridH = Float(rows) * itemH + Float(max(0, rows - 1)) * gapY
                    let blockH = titleH + gridH + 14

                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var by = drawY(cursorY)
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: by, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            by += 18
                        }
                        let rects = FlexLayout.computeGrid(
                            itemCount: items.count,
                            columns: cols,
                            gapX: 10,
                            gapY: gapY,
                            itemHeight: itemH,
                            in: CGRect(x: CGFloat(leftX), y: CGFloat(by), width: CGFloat(contentW), height: CGFloat(gridH))
                        )
                        for (idx, it) in items.enumerated() where idx < rects.count {
                            let r = rects[idx]
                            let ix = Float(r.minX)
                            let iy = Float(r.minY)
                            let iw = Float(r.width)
                            addSolidRect(x: ix, y: iy, w: iw, h: itemH, radius: 12, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip, scale: scale)
                            let deltaW: Float = it.delta != nil ? (Float(atlas.measureWidth(text: it.delta!, role: .monoMedium, sizePt: 10)) + 8) : 0
                            let labelMaxW = CGFloat(max(24, iw - 22 - deltaW))
                            drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 10.5, maxWidthPt: labelMaxW), x: ix + 12, y: iy + 10, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha, clipPx: artClip, scale: scale)
                            drawLine(atlas.truncateSingleLine(text: it.value, role: .semibold, sizePt: 19, maxWidthPt: CGFloat(iw - 22)), x: ix + 12, y: iy + 28, role: .semibold, sizePt: 19, color: pal.textPrimary, opacity: alpha, clipPx: artClip, scale: scale)
                            if let d = it.delta {
                                let dw = Float(atlas.measureWidth(text: d, role: .monoMedium, sizePt: 10))
                                drawLine(d, x: ix + iw - dw - 10, y: iy + 10.5, role: .monoMedium, sizePt: 10, color: toneColor(it.tone), opacity: alpha * 0.95, clipPx: artClip, scale: scale)
                            }
                        }
                    }
                    cursorY += blockH

                case .bars(let title, let items):
                    let titleH: Float = title != nil ? 17 : 0
                    let boxH = Float(items.count) * 28 + 14
                    let blockH = titleH + boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            cy += 17
                        }
                        addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip, scale: scale)
                        var by = cy + 9
                        for it in items {
                            drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(contentW - 96)), x: leftX + 14, y: by, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: artClip, scale: scale)
                            let valW = Float(atlas.measureWidth(text: it.display, role: .monoMedium, sizePt: 10.5))
                            drawLine(it.display, x: leftX + contentW - valW - 14, y: by, role: .monoMedium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            let trackW = contentW - 28
                            let frac = Float(max(0.04, min(1.0, it.value / max(it.maxVal, 0.001))))
                            addSolidRect(x: leftX + 14, y: by + 16, w: trackW, h: 4.5, radius: 2.25, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip, scale: scale)
                            addSolidRect(x: leftX + 14, y: by + 16, w: trackW * frac, h: 4.5, radius: 2.25, fill: toneColor(it.tone), opacity: alpha * 0.92, clipPx: artClip, scale: scale)
                            by += 28
                        }
                    }
                    cursorY += blockH

                case .compare(let title, let cols, let rows):
                    let titleH: Float = title != nil ? 17 : 0
                    let boxH = 26 + Float(rows.count) * 25 + 6
                    let blockH = titleH + boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            cy += 17
                        }
                        addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip, scale: scale)
                        let colCount = max(1, cols.count + 1)
                        let colW = (contentW - 28) / Float(colCount)
                        var ry = cy + 8
                        drawLine("ITEM", x: leftX + 14, y: ry, role: .semibold, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip, scale: scale)
                        for (ci, col) in cols.enumerated() {
                            drawLine(atlas.truncateSingleLine(text: col.uppercased(), role: .semibold, sizePt: 9.5, maxWidthPt: CGFloat(colW - 6)), x: leftX + 14 + Float(ci + 1) * colW, y: ry, role: .semibold, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip, scale: scale)
                        }
                        ry += 19
                        for row in rows {
                            addSolidRect(x: leftX + 12, y: ry - 3, w: contentW - 24, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip, scale: scale)
                            drawLine(atlas.truncateSingleLine(text: row.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(colW - 8)), x: leftX + 14, y: ry + 2, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip, scale: scale)
                            for (ci, cell) in row.cells.enumerated() {
                                drawLine(atlas.truncateSingleLine(text: cell, role: .regular, sizePt: 11.2, maxWidthPt: CGFloat(colW - 8)), x: leftX + 14 + Float(ci + 1) * colW, y: ry + 2, role: .regular, sizePt: 11.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: artClip, scale: scale)
                            }
                            ry += 25
                        }
                    }
                    cursorY += blockH

                case .steps(let title, let items):
                    let titleH: Float = title != nil ? 17 : 0
                    let itemsH: Float = items.reduce(0) { $0 + ($1.detail != nil ? 33 : 21) }
                    let blockH = titleH + itemsH + 8
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            cy += 17
                        }
                        for st in items {
                            let stepH: Float = st.detail != nil ? 33 : 21
                            let dotC: SIMD4<Float> = st.status == "done" ? pal.goodGreen : (st.status == "active" ? pal.accentBlue : (st.status == "blocked" ? pal.badRose : pal.textMuted))
                            addSolidRect(x: leftX + 4, y: cy + 5, w: 7.5, h: 7.5, radius: 3.75, fill: dotC, opacity: alpha, clipPx: artClip, scale: scale)
                            drawLine(atlas.truncateSingleLine(text: st.title, role: .medium, sizePt: 11.8, maxWidthPt: CGFloat(contentW - 24)), x: leftX + 20, y: cy, role: .medium, sizePt: 11.8, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip, scale: scale)
                            if let det = st.detail {
                                drawLine(atlas.truncateSingleLine(text: det, role: .regular, sizePt: 10.8, maxWidthPt: CGFloat(contentW - 24)), x: leftX + 20, y: cy + 15, role: .regular, sizePt: 10.8, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            }
                            cy += stepH
                        }
                    }
                    cursorY += blockH

                case .kv(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let blockH = titleH + Float(items.count) * 22 + 10
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                        for kv in items {
                            drawLine(kv.key, x: leftX, y: cy, role: .medium, sizePt: 12, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            drawLine(atlas.truncateSingleLine(text: kv.value, role: kv.mono ? .mono : .regular, sizePt: 12, maxWidthPt: CGFloat(contentW - 140)), x: leftX + 140, y: cy, role: kv.mono ? .mono : .regular, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip, scale: scale)
                            cy += 22
                        }
                    }
                    cursorY += blockH

                case .callout(let title, let body, let tone):
                    let lines = atlas.wrapLines(text: body, role: .regular, sizePt: 12, maxWidthPt: CGFloat(contentW - 28), maxLines: 5)
                    let boxH = (title != nil ? 22 : 8) + Float(max(1, lines.count)) * 17.5 + 14
                    let blockH = boxH + 14
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let y = drawY(cursorY)
                        let accent = toneColor(tone)
                        addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: SIMD4<Float>(accent.x, accent.y, accent.z, 0.35), borderWidth: 0.85, opacity: alpha, clipPx: artClip, scale: scale)
                        var cy = y + 10
                        if let t = title {
                            drawLine(t, x: leftX + 14, y: cy, role: .semibold, sizePt: 12, color: accent, opacity: alpha, clipPx: artClip, scale: scale)
                            cy += 19
                        }
                        for ln in lines {
                            drawLine(ln, x: leftX + 14, y: cy, role: .regular, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: artClip, scale: scale)
                            cy += 17.5
                        }
                    }
                    cursorY += blockH

                case .code(let title, let language, let lines):
                    let titleH: Float = title != nil ? 18 : 0
                    let cappedLines = Array(lines.prefix(16))
                    let boxH = 22 + Float(max(1, cappedLines.count)) * 16.0 + 10
                    let blockH = titleH + boxH + 14
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                        let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.72), SIMD4<Float>(0.07, 0.10, 0.18, 0.065), pal.light)
                        addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 10, fill: codeBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip, scale: scale)
                        drawLine(language.uppercased(), x: leftX + 12, y: cy + 5.5, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip, scale: scale)
                        var ly = cy + 22
                        for ln in cappedLines {
                            let trunc = atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(contentW - 24))
                            drawSyntaxHighlightedLine(trunc, fileExtension: language, x: leftX + 12, y: ly, sizePt: 11.2, light: pal.light, opacity: alpha * 0.95, clipPx: artClip, scale: scale)
                            ly += 16.0
                        }
                    }
                    cursorY += blockH

                case .actions(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let blockH = titleH + 34 + 10
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip, scale: scale)
                            cy += 18
                        }
                        var px = leftX
                        for item in items {
                            let pw = Float(atlas.measureWidth(text: item.label, role: .medium, sizePt: 11.5)) + 22
                            if px + pw > leftX + contentW { break }
                            let accent = toneColor(item.tone)
                            let pillFill = item.tone == "accent" || item.tone == "good"
                                ? SIMD4<Float>(accent.x, accent.y, accent.z, 0.18)
                                : pal.activePillFill
                            let pillBorder = item.tone == "accent" || item.tone == "good"
                                ? SIMD4<Float>(accent.x, accent.y, accent.z, 0.45)
                                : pal.activePillBorder
                            let rect = CGRect(x: CGFloat(px), y: CGFloat(cy), width: CGFloat(pw), height: 28)
                            addSolidRect(x: px, y: cy, w: pw, h: 28, radius: 14, fill: pillFill, border: pillBorder, borderWidth: 0.85, opacity: alpha, clipPx: artClip, scale: scale)
                            drawLine(item.label, x: px + 11, y: cy + 7, role: .medium, sizePt: 11.5, color: pal.textPrimary, opacity: alpha, clipPx: artClip, scale: scale)
                            if alpha > 0.5 && cy + 28 >= ay && cy <= ay + ah {
                                state.hitRegions.append(HitRegion(rectPt: rect, action: .triggerSurfaceAction(action: item.action, label: item.label)))
                            }
                            px += pw + 8
                        }
                    }
                    cursorY += blockH
                }
            }
        } else {
            // Markdown `document` / `decision` artifact
            let mdBlocks = MarkdownParser.parse(art.content.isEmpty ? "Empty artifact." : art.content)
            for mb in mdBlocks {
                switch mb {
                case .heading(let lvl, let txt):
                    let sz: CGFloat = lvl == 1 ? 16 : (lvl == 2 ? 14.5 : 13.5)
                    let lines = atlas.wrapLines(text: txt, role: .semibold, sizePt: sz, maxWidthPt: CGFloat(contentW), maxLines: 4)
                    let lineH = Float(sz + 7)
                    let blockH = Float(lines.count) * lineH + 4
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var ly = drawY(cursorY)
                        for ln in lines {
                            drawLine(ln, x: leftX, y: ly, role: .semibold, sizePt: sz, color: pal.textPrimary, opacity: alpha, clipPx: artClip, scale: scale)
                            ly += lineH
                        }
                    }
                    cursorY += blockH
                case .paragraph(let txt, let isBold):
                    let lines = atlas.wrapLines(text: txt, role: isBold ? .medium : .regular, sizePt: 13.5, maxWidthPt: CGFloat(contentW), maxLines: 16)
                    let blockH = Float(lines.count) * 20 + 8
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var ly = drawY(cursorY)
                        for ln in lines {
                            drawLine(ln, x: leftX, y: ly, role: isBold ? .medium : .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip, scale: scale)
                            ly += 20
                        }
                    }
                    cursorY += blockH
                case .bullet(let txt, let marker):
                    let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(contentW - 20), maxLines: 8)
                    let blockH = Float(lines.count) * 20 + 4
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var ly = drawY(cursorY)
                        drawLine(marker, x: leftX + 2, y: ly, role: .semibold, sizePt: 13.5, color: pal.accentBlue, opacity: alpha, clipPx: artClip, scale: scale)
                        for ln in lines {
                            drawLine(ln, x: leftX + 18, y: ly, role: .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip, scale: scale)
                            ly += 20
                        }
                    }
                    cursorY += blockH
                case .codeBlock(let lang, let lines):
                    let boxH = 24 + Float(max(1, lines.count)) * 16.5 + 10
                    let blockH = boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let y = drawY(cursorY)
                        addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 10, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip, scale: scale)
                        drawLine(lang.uppercased(), x: leftX + 12, y: y + 6, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip, scale: scale)
                        var ly = y + 23
                        for ln in lines {
                            let trunc = atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.5, maxWidthPt: CGFloat(contentW - 24))
                            drawSyntaxHighlightedLine(trunc, fileExtension: lang, x: leftX + 12, y: ly, sizePt: 11.5, light: pal.light, opacity: alpha * 0.94, clipPx: artClip, scale: scale)
                            ly += 16.5
                        }
                    }
                    cursorY += blockH
                }
            }
        }

        scrollVP.contentHeight = cursorY + 84
        state.artifactMaxScrollY = Double(scrollVP.maxOffset)
    }

    // MARK: - Floating Liquid Glass Approval / Question / Plan Card

    private func buildFloatingPendingRequestCard(
        req: PendingRequestModel,
        state: WorkspaceState,
        capsuleRect: CGRect,
        windowW: Float,
        pal: ThemePalette,
        scale: Float
    ) -> Float {
        let cardW = min(max(Float(capsuleRect.width), 390), windowW - 36)
        let rawX = Float(capsuleRect.midX) - cardW * 0.5
        let cardX = max(18, min(windowW - cardW - 18, rawX))
        let innerW = cardW - 32

        let detailText: String = {
            if let bp = req.blockedPath, !bp.isEmpty { return bp }
            if !req.inputSummary.isEmpty { return req.inputSummary }
            return req.description ?? req.decisionReason ?? ""
        }()
        let detailLines = detailText.isEmpty
            ? []
            : atlas.wrapLines(text: detailText, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(innerW - 16), maxLines: 3)

        let planLines: [String] = (req.kind == "plan")
            ? atlas.wrapLines(text: MarkdownParser.cleanInlineMarkdown(req.plan ?? req.description ?? "Review execution plan."), role: .regular, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 6)
            : []

        var bodyH: Float = 38 // top header
        if req.ended {
            bodyH += 24 // "Ended — can only dismiss" pill row
        }
        if !detailLines.isEmpty && req.kind != "plan" {
            bodyH += Float(detailLines.count) * 16 + 18
        }
        if req.kind == "plan" {
            bodyH += Float(max(1, planLines.count)) * 17 + 14
        }
        if req.kind == "question" {
            for q in req.questions.prefix(2) {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 2)
                bodyH += Float(qLines.count) * 17 + 34
            }
        }
        bodyH += 44 // action buttons row + bottom pad

        let cardY = max(48, Float(capsuleRect.minY) - bodyH - 12)
        let cardClip = SIMD4<Float>(cardX * scale, cardY * scale, cardW * scale, bodyH * scale)

        addShadowRect(x: cardX, y: cardY + 8, w: cardW, h: bodyH, radius: 16, spread: 24, opacity: 0.34, scale: scale)
        addSkyGlassRect(
            x: cardX, y: cardY, w: cardW, h: bodyH, radius: 16,
            fill: pal.glassFill,
            border: req.ended
                ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.45)
                : SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.45),
            borderWidth: 1.0,
            opacity: 1.0, lightMode: pal.light, glassStrength: 1.0, scale: scale
        )

        // Header: warm-amber beacon (or rose when ended) + toolName badge + title
        let beaconCol = req.ended ? pal.badRose : pal.warnAmber
        addSolidRect(x: cardX + 16, y: cardY + 15, w: 8, h: 8, radius: 4, fill: beaconCol, opacity: 1.0, scale: scale)
        let badgeW = Float(atlas.measureWidth(text: req.toolName, role: .monoMedium, sizePt: 10.5)) + 14
        addSolidRect(
            x: cardX + 30, y: cardY + 10, w: badgeW, h: 19, radius: 6,
            fill: SIMD4<Float>(beaconCol.x, beaconCol.y, beaconCol.z, 0.16),
            border: SIMD4<Float>(beaconCol.x, beaconCol.y, beaconCol.z, 0.38),
            borderWidth: 0.65, opacity: 1.0, scale: scale
        )
        drawLine(req.toolName, x: cardX + 37, y: cardY + 13.5, role: .monoMedium, sizePt: 10.5, color: beaconCol, opacity: 1.0, clipPx: cardClip, scale: scale)

        let titleText = req.title ?? (req.kind == "plan" ? "Plan Ready for Review" : (req.kind == "question" ? "Question from Agent" : "Approval Required"))
        let titleX = cardX + 36 + badgeW
        drawLine(
            atlas.truncateSingleLine(text: titleText, role: .semibold, sizePt: 13, maxWidthPt: CGFloat(max(60, cardX + cardW - titleX - 16))),
            x: titleX, y: cardY + 12,
            role: .semibold, sizePt: 13, color: pal.skyTextPrimary, opacity: 1.0, clipPx: cardClip, scale: scale
        )

        var cy = cardY + 38

        if req.ended {
            let endedLabel = "Ended — can only dismiss"
            let pillW = min(innerW, Float(atlas.measureWidth(text: endedLabel, role: .medium, sizePt: 10.8)) + 16)
            addSolidRect(
                x: cardX + 16, y: cy, w: pillW, h: 19, radius: 9.5,
                fill: SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.16),
                border: SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.36),
                borderWidth: 0.65, opacity: 1.0, clipPx: cardClip, scale: scale
            )
            drawLine(endedLabel, x: cardX + 24, y: cy + 3, role: .medium, sizePt: 10.8, color: pal.badRose, opacity: 1.0, clipPx: cardClip, scale: scale)
            cy += 24
        }

        if req.kind == "plan" {
            for ln in planLines {
                drawLine(ln, x: cardX + 16, y: cy, role: .regular, sizePt: 12, color: pal.skyTextPrimary, opacity: 0.92, clipPx: cardClip, scale: scale)
                cy += 17
            }
            cy += 8
        } else if !detailLines.isEmpty {
            let boxH = Float(detailLines.count) * 16 + 12
            let codeBg = mixColor(SIMD4<Float>(0, 0, 0, 0.30), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), pal.light)
            addSolidRect(x: cardX + 16, y: cy, w: innerW, h: boxH, radius: 9, fill: codeBg, border: pal.hairlineColor, borderWidth: 0.65, opacity: 1.0, clipPx: cardClip, scale: scale)
            var ly = cy + 6
            for ln in detailLines {
                drawLine(ln, x: cardX + 24, y: ly, role: .mono, sizePt: 11.2, color: pal.skyTextPrimary, opacity: 0.92, clipPx: cardClip, scale: scale)
                ly += 16
            }
            cy += boxH + 10
        }

        if req.kind == "question" {
            let draft = state.questionDraftAnswers[req.requestId] ?? [:]
            for q in req.questions.prefix(2) {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 2)
                for ql in qLines {
                    drawLine(ql, x: cardX + 16, y: cy, role: .medium, sizePt: 12, color: pal.skyTextPrimary, opacity: 0.95, clipPx: cardClip, scale: scale)
                    cy += 17
                }
                var ox = cardX + 16
                let selectedVal = draft[q.question] ?? ""
                for opt in q.options.prefix(4) {
                    let ow = Float(atlas.measureWidth(text: opt.label, role: .medium, sizePt: 11)) + 18
                    if ox + ow > cardX + cardW - 16 { break }
                    let isPicked = selectedVal.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains(opt.label)
                    let oRect = CGRect(x: CGFloat(ox), y: CGFloat(cy + 2), width: CGFloat(ow), height: 24)
                    addSolidRect(
                        x: ox, y: cy + 2, w: ow, h: 24, radius: 12,
                        fill: isPicked ? SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.28) : pal.activePillFill,
                        border: isPicked ? pal.accentBlue : pal.glassBorder,
                        borderWidth: isPicked ? 1.0 : 0.65, opacity: req.ended ? 0.55 : 1.0, clipPx: cardClip, scale: scale
                    )
                    drawLine(opt.label, x: ox + 9, y: cy + 7.5, role: .medium, sizePt: 11, color: pal.skyTextPrimary, opacity: req.ended ? 0.55 : 1.0, clipPx: cardClip, scale: scale)
                    if !req.ended {
                        state.hitRegions.append(HitRegion(rectPt: oRect, action: .selectQuestionOption(requestId: req.requestId, question: q.question, option: opt.label)))
                    }
                    ox += ow + 6
                }
                cy += 32
            }
        }

        // Action buttons row (snapshot `req.revision` and `req.ended` strictly at render time!)
        var bx = cardX + 16
        let btnY = cardY + bodyH - 36
        let btnH: Float = 26

        func addActionPill(label: String, fill: SIMD4<Float>, border: SIMD4<Float>, textColor: SIMD4<Float>, action: HitAction) {
            let bw = Float(atlas.measureWidth(text: label, role: .semibold, sizePt: 11.5)) + 20
            guard bx + bw <= cardX + cardW - 12 else { return }
            let rect = CGRect(x: CGFloat(bx), y: CGFloat(btnY), width: CGFloat(bw), height: CGFloat(btnH))
            addSolidRect(x: bx, y: btnY, w: bw, h: btnH, radius: 13, fill: fill, border: border, borderWidth: 0.9, opacity: 1.0, clipPx: cardClip, scale: scale)
            drawLine(label, x: bx + 10, y: btnY + 6, role: .semibold, sizePt: 11.5, color: textColor, opacity: 1.0, clipPx: cardClip, scale: scale)
            state.hitRegions.append(HitRegion(rectPt: rect, action: action))
            bx += bw + 7
        }

        let neutralFill = pal.activePillFill
        let neutralBorder = pal.glassBorder
        let accentFill = SIMD4<Float>(0.24, 0.56, 0.96, 0.88)
        let accentBorder = SIMD4<Float>(0.62, 0.84, 1.0, 0.60)
        let denyProminentFill = SIMD4<Float>(0.88, 0.28, 0.34, 0.85)
        let denyProminentBorder = SIMD4<Float>(1.0, 0.62, 0.64, 0.55)
        let whiteText = SIMD4<Float>(1, 1, 1, 0.98)

        let snapRev = req.revision
        let snapEnded = req.ended

        if snapEnded {
            // Invariant: an ended request can ONLY be dismissed — NEVER allow, remember, plan-mode, or submit!
            addActionPill(
                label: "Dismiss",
                fill: neutralFill,
                border: neutralBorder,
                textColor: pal.skyTextPrimary,
                action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: true)
            )
        } else if req.kind == "plan" {
            // Explicit mode buttons ONLY (`Ask`, `Accept edits`, `Auto` — NEVER `Plan` or `Super`!) + `Deny`
            addActionPill(label: "Ask", fill: accentFill, border: accentBorder, textColor: whiteText, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "default", revision: snapRev, ended: false))
            addActionPill(label: "Accept edits", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "acceptEdits", revision: snapRev, ended: false))
            addActionPill(label: "Auto", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "auto", revision: snapRev, ended: false))
            addActionPill(label: "Deny", fill: neutralFill, border: neutralBorder, textColor: pal.badRose, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else if req.kind == "question" {
            addActionPill(label: "Submit", fill: accentFill, border: accentBorder, textColor: whiteText, action: .submitQuestionAnswers(requestId: req.requestId, revision: snapRev, ended: false))
            addActionPill(label: "Dismiss", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextMuted, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else {
            // "permission": respect `defaultToNo` and `suppressAlwaysAllowRule` strictly!
            if req.defaultToNo {
                addActionPill(label: "Deny", fill: denyProminentFill, border: denyProminentBorder, textColor: whiteText, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
                addActionPill(label: "Allow", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
            } else {
                addActionPill(label: "Allow", fill: accentFill, border: accentBorder, textColor: whiteText, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                addActionPill(label: "Deny", fill: neutralFill, border: neutralBorder, textColor: pal.badRose, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
            }
            if req.sessionRule != nil {
                addActionPill(label: "Session", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
            }
            if req.alwaysRule != nil && !req.suppressAlwaysAllowRule {
                addActionPill(label: "Always", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: "always", mode: nil, revision: snapRev, ended: false))
            }
            if req.canCancelTurn {
                addActionPill(label: "Cancel", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextMuted, action: .denyRequest(requestId: req.requestId, cancel: true, revision: snapRev, ended: false))
            }
        }

        return cardY
    }

    // MARK: - Liquid Glass `⌘K` Command Palette Overlay

    private func buildCommandPaletteOverlay(
        state: WorkspaceState,
        windowW: Float,
        windowH: Float,
        pal: ThemePalette,
        scale: Float
    ) {
        if commandPalette.results.isEmpty && commandPalette.query.isEmpty {
            commandPalette.updateQuery("", state: state)
        }

        // Subtle backdrop scrim focusing attention on the centered Sky Smoke palette
        let scrimCol = mixColor(
            SIMD4<Float>(0.012, 0.016, 0.032, 0.36),
            SIMD4<Float>(0.06, 0.10, 0.18, 0.16),
            pal.light
        )
        addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0, scale: scale)

        let palW: Float = min(560, max(320, windowW - 80))
        let palX: Float = (windowW - palW) * 0.5
        let palY: Float = 92
        let searchBarH: Float = 48
        let rowH: Float = 42
        let footerH: Float = 26

        let items = Array(commandPalette.results.prefix(10))
        let maxListH = max(rowH + 12, windowH - palY - searchBarH - footerH - 36)
        let rawListH: Float = items.isEmpty ? 48 : Float(items.count) * rowH + 12
        let listH = min(rawListH, maxListH)
        let palH = searchBarH + listH + footerH
        let palClip = SIMD4<Float>(palX * scale, palY * scale, palW * scale, palH * scale)

        lastCommandPaletteRectPt = CGRect(x: CGFloat(palX), y: CGFloat(palY), width: CGFloat(palW), height: CGFloat(palH))

        addShadowRect(x: palX, y: palY + 12, w: palW, h: palH, radius: 18, spread: 32, opacity: 0.44, scale: scale)
        addSkyGlassRect(
            x: palX, y: palY, w: palW, h: palH, radius: 18,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: 1.0, lightMode: pal.light, glassStrength: 1.0, scale: scale
        )

        // Search Bar Header (`⌘K` badge + live query + blinking caret)
        let badgeFill = mixColor(SIMD4<Float>(1, 1, 1, 0.10), SIMD4<Float>(0.08, 0.12, 0.22, 0.09), pal.light)
        addSolidRect(
            x: palX + 16, y: palY + 14, w: 30, h: 20, radius: 6,
            fill: badgeFill, border: pal.glassBorder, borderWidth: 0.6,
            opacity: 1.0, clipPx: palClip, scale: scale
        )
        drawLine("⌘K", x: palX + 21.5, y: palY + 17.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextMuted, opacity: 0.95, clipPx: palClip, scale: scale)

        let queryX = palX + 54
        let queryMaxW = CGFloat(max(80, palW - 96))
        if commandPalette.query.isEmpty {
            drawLine(
                "Search sessions, surfaces, commands…",
                x: queryX, y: palY + 15,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextMuted, opacity: 0.72,
                clipPx: palClip, scale: scale
            )
            // Subtle caret at start of placeholder
            let caretAlpha: Float = sin(state.elapsedTime * 5.2) > -0.25 ? 0.90 : 0.25
            addSolidRect(
                x: queryX - 2, y: palY + 15, w: 1.5, h: 17, radius: 0.75,
                fill: pal.accentBlue, opacity: caretAlpha, clipPx: palClip, scale: scale
            )
        } else {
            let dispQuery = atlas.truncateSingleLine(text: commandPalette.query, role: .regular, sizePt: 14.5, maxWidthPt: queryMaxW)
            drawLine(
                dispQuery,
                x: queryX, y: palY + 15,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextPrimary, opacity: 1.0,
                clipPx: palClip, scale: scale
            )
            let qW = Float(atlas.measureWidth(text: dispQuery, role: .regular, sizePt: 14.5))
            let caretAlpha: Float = sin(state.elapsedTime * 5.2) > -0.25 ? 0.95 : 0.20
            addSolidRect(
                x: queryX + qW + 1.5, y: palY + 15, w: 1.5, h: 17, radius: 0.75,
                fill: pal.accentBlue, opacity: caretAlpha, clipPx: palClip, scale: scale
            )
        }

        // Hairline separator below search bar
        addSolidRect(x: palX + 12, y: palY + searchBarH, w: palW - 24, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: palClip, scale: scale)

        // Fuzzy-Ranked Results List (up to 10 items)
        let listTop = palY + searchBarH + 6
        let listBottom = palY + palH - footerH
        let selectedRowFill = mixColor(SIMD4<Float>(0.36, 0.68, 0.99, 0.22), SIMD4<Float>(0.14, 0.45, 0.88, 0.16), pal.light)
        let selectedRowBorder = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.50)

        if items.isEmpty {
            drawLine(
                "No matching sessions, surfaces, or commands",
                x: palX + 20, y: listTop + 14,
                role: .regular, sizePt: 12.5,
                color: pal.skyTextMuted, opacity: 0.82,
                clipPx: palClip, scale: scale
            )
        } else {
            for (idx, item) in items.enumerated() {
                let ry = listTop + Float(idx) * rowH
                if ry + rowH > listBottom + 2 { break }

                let isSelected = (idx == commandPalette.selectedIndex)
                let rowRect = CGRect(x: CGFloat(palX + 8), y: CGFloat(ry), width: CGFloat(palW - 16), height: CGFloat(rowH - 2))

                if isSelected {
                    addSolidRect(
                        x: Float(rowRect.minX), y: Float(rowRect.minY),
                        w: Float(rowRect.width), h: Float(rowRect.height),
                        radius: 10, fill: selectedRowFill, border: selectedRowBorder, borderWidth: 0.85,
                        opacity: 1.0, clipPx: palClip, scale: scale
                    )
                }

                // Right-aligned keyboard shortcut pill (if present) + category tag pill
                var rightEdge = palX + palW - 18
                if let sc = item.shortcut, !sc.isEmpty {
                    let scW = Float(atlas.measureWidth(text: sc, role: .monoMedium, sizePt: 10.5)) + 12
                    let scX = rightEdge - scW
                    addSolidRect(
                        x: scX, y: ry + 10, w: scW, h: 20, radius: 6,
                        fill: badgeFill, border: pal.glassBorder, borderWidth: 0.5,
                        opacity: 1.0, clipPx: palClip, scale: scale
                    )
                    drawLine(sc, x: scX + 6, y: ry + 13.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92, clipPx: palClip, scale: scale)
                    rightEdge = scX - 6
                }

                let catW = Float(atlas.measureWidth(text: item.category, role: .medium, sizePt: 9.8)) + 12
                let catX = rightEdge - catW
                let catBg: SIMD4<Float> = {
                    switch item.category {
                    case "Session": return SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.16)
                    case "Surface": return SIMD4<Float>(pal.goodGreen.x, pal.goodGreen.y, pal.goodGreen.z, 0.16)
                    case "Preview": return SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.16)
                    default: return badgeFill
                    }
                }()
                addSolidRect(
                    x: catX, y: ry + 11, w: catW, h: 18, radius: 9,
                    fill: catBg, border: pal.hairlineColor, borderWidth: 0.5,
                    opacity: 1.0, clipPx: palClip, scale: scale
                )
                drawLine(item.category, x: catX + 6, y: ry + 13.5, role: .medium, sizePt: 9.8, color: pal.skyTextMuted, opacity: 0.92, clipPx: palClip, scale: scale)
                rightEdge = catX - 10

                let textAvailW = CGFloat(max(80, rightEdge - (palX + 20)))
                let titleStr = atlas.truncateSingleLine(text: item.title, role: isSelected ? .semibold : .medium, sizePt: 13.0, maxWidthPt: textAvailW)
                drawLine(
                    titleStr,
                    x: palX + 20, y: ry + 5.5,
                    role: isSelected ? .semibold : .medium, sizePt: 13.0,
                    color: pal.skyTextPrimary, opacity: isSelected ? 1.0 : 0.94,
                    clipPx: palClip, scale: scale
                )
                let subStr = atlas.truncateSingleLine(text: item.subtitle, role: .regular, sizePt: 10.8, maxWidthPt: textAvailW)
                drawLine(
                    subStr,
                    x: palX + 20, y: ry + 22.5,
                    role: .regular, sizePt: 10.8,
                    color: pal.skyTextMuted, opacity: isSelected ? 0.90 : 0.76,
                    clipPx: palClip, scale: scale
                )

                state.hitRegions.append(HitRegion(rectPt: rowRect, action: .executePaletteItem(item.action)))
            }
        }

        // Subtle Footer Hint Strip
        let footerY = palY + palH - footerH
        addSolidRect(x: palX + 12, y: footerY, w: palW - 24, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: 0.9, clipPx: palClip, scale: scale)
        drawLine("↑↓ Navigate   ↵ Execute   ⎋ Close", x: palX + 18, y: footerY + 6.5, role: .medium, sizePt: 10, color: pal.skyTextMuted, opacity: 0.76, clipPx: palClip, scale: scale)
        let matchCountStr = "\(items.count) \(items.count == 1 ? "result" : "results")"
        let matchW = Float(atlas.measureWidth(text: matchCountStr, role: .mono, sizePt: 10))
        drawLine(matchCountStr, x: palX + palW - matchW - 18, y: footerY + 6.5, role: .mono, sizePt: 10, color: pal.skyTextMuted, opacity: 0.72, clipPx: palClip, scale: scale)
    }

    // MARK: - Syntax Highlighting Line Draw Helper

    private func drawSyntaxHighlightedLine(
        _ line: String,
        fileExtension: String,
        x: Float,
        y: Float,
        sizePt: CGFloat,
        light: Float,
        opacity: Float,
        clipPx: SIMD4<Float>,
        scale: Float
    ) {
        let spans = DiffSyntaxHighlighter.tokenize(line: line, fileExtension: fileExtension)
        if spans.isEmpty { return }
        var curX = x
        for span in spans {
            let col = DiffSyntaxHighlighter.color(for: span.kind, lightMode: light)
            drawLine(span.text, x: curX, y: y, role: .mono, sizePt: sizePt, color: col, opacity: opacity, clipPx: clipPx, scale: scale)
            curX += Float(atlas.measureWidth(text: span.text, role: .mono, sizePt: sizePt))
        }
    }

    private func permissionModeLabel(_ mode: String) -> String {
        switch mode {
        case "acceptEdits": return "Edits"
        case "auto": return "Auto"
        case "super", "bypassPermissions": return "Super"
        case "plan": return "Plan"
        default: return "Ask"
        }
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
        if opacity > 0.01 && w > 0.5 && h > 0.5 {
            glassRectsPx.append(CGRect(
                x: CGFloat(x * scale),
                y: CGFloat(y * scale),
                width: CGFloat(w * scale),
                height: CGFloat(h * scale)
            ))
        }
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
        let c = SIMD4<Float>(color.x, color.y, color.z, color.w * opacity)
        let idx = activeLayer.rawValue
        atlas.appendGlyphQuads(
            text: text,
            xPt: x,
            yPt: y,
            role: role,
            sizePt: sizePt,
            color: c,
            clipPx: clipPx,
            scale: scale,
            into: &layerText[idx]
        )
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
