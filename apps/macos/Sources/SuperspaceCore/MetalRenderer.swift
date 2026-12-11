import Foundation
import Metal
import QuartzCore
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import simd

// MARK: - High-Efficiency 120Hz Metal Compositor

public final class MetalRenderer {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let atlas: CoreTextAtlas
    public let selection = NativeTextSelectionController()
    public let chatVirtualizer = ChatVirtualizer()
    public let commandPalette = CommandPaletteController()
    public let webProvider: WebTextureProvider
    public let terminalProvider: TerminalSurfaceProvider
    public let imageCache: ChatImageTextureCache
    public let ctx: RenderContext

    public var onTerminalResize: ((Int, Int) -> Void)?
    public var onWebViewportSizeChanged: ((Int, Int) -> Void)?
    public var onRequestSessionImage: ((String, String) -> Void)?
    public var isRemoteTerminalConnected: Bool = false
    public var remoteTerminalStatusLabel: String? = nil
    public private(set) var lastCommandPaletteRectPt: CGRect = .zero
    public private(set) var lastSettingsSheetRectPt: CGRect = .zero

    private let contoursPipeline: MTLRenderPipelineState
    private let artifactPipeline: MTLRenderPipelineState
    private let artifactTexturePipeline: MTLRenderPipelineState
    private let kawaseDownPipeline: MTLRenderPipelineState
    private let kawaseUpPipeline: MTLRenderPipelineState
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

    // Offscreen render targets (Contours + 12Hz ContoursBlur for ContentBlurLayer + Scissored Dual-Kawase Pyramid for Sky Overlays)
    private let fallbackGlassTex: MTLTexture
    private var contoursHalfTex: MTLTexture?
    private var contoursBlurTex: MTLTexture?
    private var blurQuarter: MTLTexture?
    private var blurEighth: MTLTexture?
    private var blurSixteenth: MTLTexture?
    private var blur32nd: MTLTexture?
    private var captureTex: MTLTexture?
    private var cachedTexSize: (Int, Int) = (0, 0)

    private struct BlurUniformsGPU {
        var texelSize: SIMD2<Float>
        var offset: Float
        var pad: Float = 0
    }

    // Cached Contours state
    private var lastContoursRenderTime: Double = -10.0
    private var lastContoursLightMode: Float = -1.0
    private var lastContoursSize: (Int, Int) = (0, 0)

    // Real compositor presentation timestamp tracking
    private var lastPresentedHostTime: CFTimeInterval = 0

    // Settled terminal grid size tracking so PTY resize happens cleanly without churn
    private var lastTerminalGridSize: (cols: Int, rows: Int) = (0, 0)

    public var currentTerminalGridSize: (cols: Int, rows: Int) {
        (lastTerminalGridSize.cols > 0 && lastTerminalGridSize.rows > 0) ? lastTerminalGridSize : (100, 28)
    }

    public init(
        device: MTLDevice,
        commandQueue: MTLCommandQueue? = nil,
        webProvider: WebTextureProvider,
        terminalProvider: TerminalSurfaceProvider
    ) throws {
        self.device = device
        guard let queue = commandQueue ?? device.makeCommandQueue() else {
            throw NSError(domain: "MetalRenderer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create MTLCommandQueue"])
        }
        self.commandQueue = queue
        self.atlas = CoreTextAtlas(device: device)
        self.webProvider = webProvider
        self.terminalProvider = terminalProvider
        self.imageCache = ChatImageTextureCache(device: device)
        self.ctx = RenderContext(atlas: self.atlas, selection: self.selection)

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
    }

    private func ensureTargets(width: Int, height: Int, needCapture: Bool) {
        let w = max(width, 4)
        let h = max(height, 4)
        if cachedTexSize.0 == w && cachedTexSize.1 == h && blurQuarter != nil && blur32nd != nil && (!needCapture || captureTex != nil) {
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
        contoursBlurTex = makeTex(w / 4, h / 4)
        blurQuarter = makeTex(w / 4, h / 4)
        blurEighth = makeTex(w / 8, h / 8)
        blurSixteenth = makeTex(w / 16, h / 16)
        blur32nd = makeTex(max(1, w / 32), max(1, h / 32))
        captureTex = needCapture ? makeTex(w, h, shared: true) : nil
        lastContoursSize = (0, 0)
    }

    // MARK: - Main Frame Render Entrypoint

    @discardableResult
    public func render(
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
            self.ctx.clearFrameLists()
            state.hitRegions.removeAll(keepingCapacity: true)
        }

        clearPerFrameLists()

        // Update web provider status snapshot on state
        state.osrAvailable = webProvider.isAvailable
        state.osrFramesReceived = webProvider.frameCount
        state.osrStatusNote = webProvider.statusNote

        let scale = Float(backingScale)
        let atlasResetBefore = atlas.resetCount
        var layoutInfo = buildFrameGeometry(
            state: state,
            sizePt: sizePt,
            scale: scale,
            useNativeOverlayComposer: useNativeOverlayComposer
        )
        // If an emergency mid-frame atlas reset occurred, rebuild geometry ONCE on the fresh atlas
        if atlas.resetCount != atlasResetBefore {
            clearPerFrameLists()
            layoutInfo = buildFrameGeometry(
                state: state,
                sizePt: sizePt,
                scale: scale,
                useNativeOverlayComposer: useNativeOverlayComposer
            )
        }

        // Notify host when `.web` slot viewport size settles
        if let webSlot = layoutInfo.webSlot, webProvider.isRunning && state.expansionSpring.isSettled {
            onWebViewportSizeChanged?(
                Int(webSlot.rectPt.width.rounded()),
                Int(webSlot.rectPt.height.rounded())
            )
        }

        let currentSlot = ringSlot
        ringSlot = (ringSlot + 1) % 3

        let batchRanges = uploadLayerBuffers(slot: currentSlot)
        let glassBandsPx = ctx.mergedGlassBands(pxW: pxW, pxH: pxH)

        // === PASS 0A: Cached Quarter-Res Contours Atmosphere ===
        let expClamped = Float(clamp01(state.expansionSpring.position))
        let lightMode = Float(state.themeSpring.position)

        let fullyCoveredByOpaqueSlot: Bool = {
            if let ws = layoutInfo.webSlot, webProvider.latestTexture != nil,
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
                var contoursU = ContoursUniformsGPU.make(
                    pxW: Float(cTex.width), pxH: Float(cTex.height),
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

            // Pre-blur Contours at 12Hz into `contoursBlurTex` via a 6-pass Dual-Kawase pyramid (~28pt / 56px Retina)
            // matching `web/src/construct/orbitalHud.css` (`backdrop-filter: blur(28px)`) for zero-cost `ContentBlurLayer`!
            if let cBlur = contoursBlurTex, let b8 = blurEighth, let b16 = blurSixteenth, let b32 = blur32nd {
                func encodeFullKawase(pipeline: MTLRenderPipelineState, src: MTLTexture, dst: MTLTexture, offset: Float) {
                    let krp = MTLRenderPassDescriptor()
                    krp.colorAttachments[0].texture = dst
                    krp.colorAttachments[0].loadAction = .dontCare
                    krp.colorAttachments[0].storeAction = .store
                    guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: krp) else { return }
                    var u = BlurUniformsGPU(
                        texelSize: SIMD2<Float>(1.0 / Float(max(1, src.width)), 1.0 / Float(max(1, src.height))),
                        offset: offset
                    )
                    enc.setRenderPipelineState(pipeline)
                    enc.setFragmentTexture(src, index: 0)
                    enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniformsGPU>.stride, index: 0)
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    enc.endEncoding()
                }
                encodeFullKawase(pipeline: kawaseDownPipeline, src: cTex, dst: b8, offset: 2.4)
                encodeFullKawase(pipeline: kawaseDownPipeline, src: b8, dst: b16, offset: 2.8)
                encodeFullKawase(pipeline: kawaseDownPipeline, src: b16, dst: b32, offset: 3.2)
                encodeFullKawase(pipeline: kawaseUpPipeline, src: b32, dst: b16, offset: 2.8)
                encodeFullKawase(pipeline: kawaseUpPipeline, src: b16, dst: b8, offset: 2.4)
                encodeFullKawase(pipeline: kawaseUpPipeline, src: b8, dst: cBlur, offset: 2.2)
            }
        }

        // Shared Pass 0B backdrop encoder (Contours + Native Companion Slots + Web IOSurface + Shaders)
        let encodeBackdropContent: (MTLRenderCommandEncoder, Int, Int, MTLScissorRect?) -> Void = { enc, targetW, targetH, restoreScissor in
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
                blurTex: self.contoursBlurTex ?? self.contoursHalfTex ?? self.fallbackGlassTex,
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
                    time: Float(state.elapsedTime),
                    sceneMode: sceneMode,
                    lightMode: lightMode,
                    expansion: expClamped,
                    backingScale: scale,
                    texSize: texture.map { SIMD2<Float>(Float($0.width), Float($0.height)) } ?? .zero
                )
                enc.setRenderPipelineState(texture != nil ? self.artifactTexturePipeline : self.artifactPipeline)
                enc.setVertexBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                enc.setFragmentBytes(&artU, length: MemoryLayout<ArtifactUniformsGPU>.stride, index: 0)
                if let tex = texture { enc.setFragmentTexture(tex, index: 0) }
                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
            }

            if let ws = layoutInfo.webSlot, ws.opacity > 0.01 {
                if let wTex = self.webProvider.latestTexture {
                    drawArtifactQuad(ws, sceneMode: 4, texture: wTex)
                } else {
                    drawArtifactQuad(ws, sceneMode: 2.0, texture: nil)
                }
            }

            if let ss = layoutInfo.shaderSlot, ss.opacity > 0.01 {
                let shaderIdx: Float = state.sceneMode.isContinuouslyAnimatedShader ? Float(state.sceneMode.rawValue) : 0.0
                drawArtifactQuad(ss, sceneMode: shaderIdx, texture: nil)
            }
        }

        // === PASS 1 & 2: Scissored Multi-Pass Dual-Kawase Frosted Sky Smoke Blur ===
        // Renders actual behind-glass content (Contours + Companion Slots + Web IOSurface + Base Chat)
        // into `blurQuarter`, then runs 4 scissored Dual-Kawase passes (Quarter -> Eighth -> Sixteenth
        // -> Eighth -> Quarter) for silky ~56px frosted optical smoke with zero doubled-text ghosting!
        var activeBlurTex: MTLTexture = contoursHalfTex ?? fallbackGlassTex
        if !glassBandsPx.isEmpty, let blurEighth = blurEighth, let blurSixteenth = blurSixteenth {
            // Pass 1A: Capture real behind-glass content into scissored quarter-res target
            let brp = MTLRenderPassDescriptor()
            brp.colorAttachments[0].texture = blurQuarter
            brp.colorAttachments[0].loadAction = .clear
            brp.colorAttachments[0].clearColor = lightMode > 0.5
                ? MTLClearColor(red: 0.90, green: 0.93, blue: 0.97, alpha: 1.0)
                : MTLClearColor(red: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
            brp.colorAttachments[0].storeAction = .store
            if let enc = cmdBuf.makeRenderCommandEncoder(descriptor: brp) {
                let scaleX = CGFloat(blurQuarter.width) / CGFloat(max(1, pxW))
                let scaleY = CGFloat(blurQuarter.height) / CGFloat(max(1, pxH))
                for band in glassBandsPx {
                    let pad = 32
                    let x = max(0, min(blurQuarter.width - 1, Int(floor(band.minX * scaleX)) - pad))
                    let y = max(0, min(blurQuarter.height - 1, Int(floor(band.minY * scaleY)) - pad))
                    let maxX = max(x + 1, min(blurQuarter.width, Int(ceil(band.maxX * scaleX)) + pad))
                    let maxY = max(y + 1, min(blurQuarter.height, Int(ceil(band.maxY * scaleY)) + pad))
                    let bandScissor = MTLScissorRect(x: x, y: y, width: max(1, maxX - x), height: max(1, maxY - y))
                    enc.setScissorRect(bandScissor)
                    encodeBackdropContent(enc, blurQuarter.width, blurQuarter.height, bandScissor)
                    var res = SIMD2<Float>(Float(pxW), Float(pxH))
                    encodeLayerDraw(
                        enc: enc,
                        layerIndex: RenderLayer.base.rawValue,
                        ranges: batchRanges,
                        slot: currentSlot,
                        res: &res,
                        blurTex: contoursBlurTex ?? contoursHalfTex ?? fallbackGlassTex,
                        targetW: blurQuarter.width,
                        targetH: blurQuarter.height,
                        restoreScissor: bandScissor,
                        scale: scale,
                        lightMode: lightMode
                    )
                }
                enc.endEncoding()
            }

            func encodeScissoredKawase(pipeline: MTLRenderPipelineState, src: MTLTexture, dst: MTLTexture, offset: Float, padTexels: Int) {
                let krp = MTLRenderPassDescriptor()
                krp.colorAttachments[0].texture = dst
                krp.colorAttachments[0].loadAction = .dontCare
                krp.colorAttachments[0].storeAction = .store
                guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: krp) else { return }
                var u = BlurUniformsGPU(
                    texelSize: SIMD2<Float>(1.0 / Float(max(1, src.width)), 1.0 / Float(max(1, src.height))),
                    offset: offset
                )
                enc.setRenderPipelineState(pipeline)
                enc.setFragmentTexture(src, index: 0)
                enc.setFragmentBytes(&u, length: MemoryLayout<BlurUniformsGPU>.stride, index: 0)
                let sx = CGFloat(dst.width) / CGFloat(max(1, pxW))
                let sy = CGFloat(dst.height) / CGFloat(max(1, pxH))
                for band in glassBandsPx {
                    let x = max(0, min(dst.width - 1, Int(floor(band.minX * sx)) - padTexels))
                    let y = max(0, min(dst.height - 1, Int(floor(band.minY * sy)) - padTexels))
                    let maxX = max(x + 1, min(dst.width, Int(ceil(band.maxX * sx)) + padTexels))
                    let maxY = max(y + 1, min(dst.height, Int(ceil(band.maxY * sy)) + padTexels))
                    enc.setScissorRect(MTLScissorRect(x: x, y: y, width: max(1, maxX - x), height: max(1, maxY - y)))
                    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                }
                enc.endEncoding()
            }

            // Pass 1B..1E: 4-pass scissored Dual-Kawase pyramid (Quarter -> Eighth -> Sixteenth -> Eighth -> Quarter)
            encodeScissoredKawase(pipeline: kawaseDownPipeline, src: blurQuarter, dst: blurEighth, offset: 1.6, padTexels: 14)
            encodeScissoredKawase(pipeline: kawaseDownPipeline, src: blurEighth, dst: blurSixteenth, offset: 2.0, padTexels: 6)
            encodeScissoredKawase(pipeline: kawaseUpPipeline, src: blurSixteenth, dst: blurEighth, offset: 2.0, padTexels: 8)
            encodeScissoredKawase(pipeline: kawaseUpPipeline, src: blurEighth, dst: blurQuarter, offset: 2.4, padTexels: 8)
            activeBlurTex = blurQuarter
        }

        // === PASS 3: Unified Full-Res Retina Composite ===
        let baseContentBlurTex = contoursBlurTex ?? contoursHalfTex ?? fallbackGlassTex
        encodeUnifiedCompositePass(
            cmdBuf: cmdBuf,
            dstTex: targetTex,
            baseBlurTex: baseContentBlurTex,
            overlayBlurTex: activeBlurTex,
            pxW: Float(pxW),
            pxH: Float(pxH),
            scale: scale,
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
                baseBlurTex: baseContentBlurTex,
                overlayBlurTex: activeBlurTex,
                pxW: Float(pxW),
                pxH: Float(pxH),
                scale: scale,
                lightMode: lightMode,
                fullyCovered: fullyCoveredByOpaqueSlot,
                slot: currentSlot,
                ranges: batchRanges,
                encodeBackdrop: encodeBackdropContent
            )
        }

        // Real compositor presentation timing
        let weakState = state
        drawable.addPresentedHandler { [weak self] presentedDrawable in
            let t = presentedDrawable.presentedTime
            guard t > 0 else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                let prev = self.lastPresentedHostTime
                self.lastPresentedHostTime = t
                if prev > 0 && t > prev {
                    weakState.recordPresentedInterval((t - prev) * 1000.0)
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

    // MARK: - Stateless View Orchestration

    private struct Pass0SlotGeometry {
        let rectPt: CGRect
        let rectPx: SIMD4<Float>
        let radiusPx: Float
        let opacity: Float
    }

    private struct FrameLayoutInfo {
        let webSlot: Pass0SlotGeometry?
        let shaderSlot: Pass0SlotGeometry?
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

        ctx.beginFrame(scale: scale, light: light)

        let slots: [CompanionSlotKind] = state.companionSlots.isEmpty ? [.surface] : Array(state.companionSlots.prefix(2))
        let slotCount = slots.count
        let fsIdx = max(0, min(state.activeFullscreenSlotIndex, slotCount - 1))

        // Responsive FlexLayout honoring interactive column splitter widths (`sidebarWidthPt` & `chatSplitRatio`)
        let sidebarW = max(168, min(state.sidebarWidthPt, W * 0.28))
        let remainingW = max(520, W - sidebarW)
        let ratio = max(0.26, min(0.62, state.chatSplitRatio))
        let chatTargetW = max(290, min(remainingW - (slotCount == 1 ? 260 : 480), remainingW * ratio))

        var companionBoxes: [LayoutBox] = []
        companionBoxes.reserveCapacity(slotCount)
        for i in 0..<slotCount {
            companionBoxes.append(LayoutBox(id: "slot-\(i)", minWidth: 230, flexGrow: 1.0, flexShrink: 1.0))
        }

        let rootBox = LayoutBox(
            id: "root",
            axis: .horizontal,
            gap: 0,
            align: .stretch,
            children: [
                LayoutBox(id: "sidebar", width: sidebarW, minWidth: 168, flexGrow: 0, flexShrink: 0),
                LayoutBox(
                    id: "chat",
                    width: chatTargetW,
                    minWidth: 290,
                    maxWidth: max(320, remainingW - 260),
                    flexGrow: 0,
                    flexShrink: 1.0
                ),
                LayoutBox(
                    id: "companions",
                    axis: .horizontal,
                    gap: 12,
                    padding: EdgeInsets(top: 46, right: 14, bottom: 14, left: 10),
                    align: .stretch,
                    minWidth: 250,
                    flexGrow: 1.0,
                    flexShrink: 1.0,
                    children: companionBoxes
                )
            ]
        )
        let resolved = FlexLayout.compute(rootBox, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)))
        let sidebarRect = resolved.rect(for: "sidebar") ?? CGRect(x: 0, y: 0, width: CGFloat(sidebarW), height: CGFloat(H))
        let chatRect = resolved.rect(for: "chat") ?? CGRect(x: CGFloat(sidebarW), y: 0, width: 380, height: CGFloat(H))

        let splitChromeAlpha = 1.0 - smoothstep(0.04, 0.48, expClamped)
        let splitChatAlpha = 1.0 - smoothstep(0.08, 0.56, expClamped)

        // Compute morphed rects for each companion slot
        var slotRectsPt: [CGRect] = []
        slotRectsPt.reserveCapacity(slotCount)
        let fullWindowRect = CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H))
        for i in 0..<slotCount {
            let baseSlotRect = resolved.rect(for: "slot-\(i)") ?? CGRect(x: chatRect.maxX + 10, y: 46, width: 420, height: CGFloat(H - 60))
            if i == fsIdx {
                let morphed = lerpRect(baseSlotRect, fullWindowRect, t: CGFloat(expRaw))
                slotRectsPt.append(CGRect(
                    x: max(0, morphed.origin.x),
                    y: max(0, morphed.origin.y),
                    width: min(CGFloat(W), max(120, morphed.width)),
                    height: min(CGFloat(H), max(120, morphed.height))
                ))
            } else {
                slotRectsPt.append(baseSlotRect)
            }
        }
        state.currentSlotRectsPt = slotRectsPt
        state.currentArtifactRectPt = slotRectsPt[fsIdx]

        let fsRadiusPt = max(0, 14.0 * (1.0 - smoothstep(0.0, 0.96, expClamped)))
        var webSlotGeo: Pass0SlotGeometry? = nil
        var shaderSlotGeo: Pass0SlotGeometry? = nil
        var diffSlotClipPx: SIMD4<Float> = .zero

        // 0. Companion Slots (Pass 0B: Diffs / Terminal / Surface / Web / Shader)
        ctx.activeLayer = .nativeArtifact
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
            let slotRectPx = SIMD4<Float>(Float(rectPt.minX) * scale, Float(rectPt.minY) * scale, Float(rectPt.width) * scale, Float(rectPt.height) * scale)

            state.hitRegions.append(HitRegion(rectPt: rectPt, action: .focusSlot(idx)))
            if isFS { state.hitRegions.append(HitRegion(rectPt: rectPt, action: .artifactArea)) }

            switch kind {
            case .diffs:
                diffSlotClipPx = slotRectPx
                DiffsView.render(ctx: ctx, state: state, rectPt: rectPt, isFullscreenSlot: isFS, expClamped: expClamped, alpha: slotAlpha)
            case .terminal:
                TerminalView.render(
                    ctx: ctx, state: state, terminalProvider: terminalProvider,
                    isRemoteConnected: isRemoteTerminalConnected, remoteStatusLabel: remoteTerminalStatusLabel,
                    lastGridSize: &lastTerminalGridSize, onTerminalResize: onTerminalResize,
                    rectPt: rectPt, radiusPt: slotRadiusPt, alpha: slotAlpha
                )
            case .surface:
                NativeSurfaceView.render(ctx: ctx, state: state, rectPt: rectPt, isFullscreenSlot: isFS, expClamped: expClamped, alpha: slotAlpha)
            case .web:
                webSlotGeo = Pass0SlotGeometry(rectPt: rectPt, rectPx: slotRectPx, radiusPx: slotRadiusPt * scale, opacity: slotAlpha)
            case .shader:
                shaderSlotGeo = Pass0SlotGeometry(rectPt: rectPt, rectPx: slotRectPx, radiusPx: slotRadiusPt * scale, opacity: slotAlpha)
            }
        }

        // 1. Sidebar & 2. Split Chat Thread (`.base`)
        SidebarView.render(ctx: ctx, state: state, sidebarRect: sidebarRect, windowH: H, expClamped: expClamped, splitChromeAlpha: splitChromeAlpha)

        let composerH = Float(max(44, min(116, state.composerHeightPt)))
        let chatClipPx = ChatView.render(
            ctx: ctx, state: state, virtualizer: chatVirtualizer, chatRect: chatRect,
            windowW: W, windowH: H, composerH: composerH, expClamped: expClamped, splitChatAlpha: splitChatAlpha,
            imageCache: imageCache, onRequestSessionImage: onRequestSessionImage
        )
        ctx.renderSelectionAndSearchHighlights(chatClipPx: chatClipPx, diffSlotClipPx: diffSlotClipPx, splitChatAlpha: splitChatAlpha)

        // 3. Morphing Composer Anchor Rect
        let splitCompRect = CGRect(x: chatRect.minX + 16, y: CGFloat(H - composerH - 18), width: chatRect.width - 32, height: CGFloat(composerH))
        let skyCapsuleW: CGFloat = min(520, CGFloat(W) - 48)
        let skyCompRect = CGRect(x: (CGFloat(W) - skyCapsuleW) * 0.5, y: CGFloat(H - composerH - 24), width: skyCapsuleW, height: CGFloat(composerH))
        let capsuleRect = lerpRect(splitCompRect, skyCompRect, t: CGFloat(expRaw))
        state.currentCapsuleRectPt = capsuleRect

        // 4. Approval Card & Wallet Turn Deck (`.skyBack` / `.skyFront`)
        var approvalTopY = Float(capsuleRect.minY) - (state.pendingAttachments.isEmpty ? 0 : 36)
        if let pendingReq = state.pendingRequests.first {
            approvalTopY = ApprovalCardView.render(ctx: ctx, req: pendingReq, state: state, capsuleRect: capsuleRect, windowW: W)
        }
        SkyOverlayView.renderTurnDeck(ctx: ctx, state: state, capsuleRect: capsuleRect, approvalTopY: approvalTopY, expClamped: expClamped)

        // 5. Top Chrome, Stage Bar, Port/Shader Pills, Search Bar, Morphing Sky Capsule & HUD (`.skyTop`)
        SkyOverlayView.renderTopChromeAndCapsule(
            ctx: ctx, state: state, slots: slots, fsIdx: fsIdx,
            webSlotRectPt: webSlotGeo?.rectPt, webSlotOpacity: webSlotGeo?.opacity ?? 0,
            shaderSlotRectPt: shaderSlotGeo?.rectPt, shaderSlotOpacity: shaderSlotGeo?.opacity ?? 0,
            webProvider: webProvider, chatRect: chatRect, capsuleRect: capsuleRect,
            windowW: W, expClamped: expClamped, splitChatAlpha: splitChatAlpha,
            useNativeOverlayComposer: useNativeOverlayComposer,
            imageCache: imageCache
        )

        // 5H. Liquid Glass `⌘K` Command Palette, `⌘,` Settings Sheet, or Modal Sheets (`⌘N` / `⌘P`)
        if state.newSessionSheet.isOpen {
            lastCommandPaletteRectPt = .zero
            lastSettingsSheetRectPt = .zero
            let hostLabel = state.hostURL.host ?? "localhost"
            let result = ModalSheetsView.renderNewSessionSheet(
                ctx: ctx,
                sheet: state.newSessionSheet,
                hostLabel: hostLabel,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H
            )
            for hit in result.hitRegions {
                state.hitRegions.append(HitRegion(rectPt: hit.rectPt, action: .modalSheetAction(hit.action)))
            }
            state.modalPromptRectPt = result.promptFieldRectPt
        } else if state.pairHostSheet.isOpen {
            lastCommandPaletteRectPt = .zero
            lastSettingsSheetRectPt = .zero
            let result = ModalSheetsView.renderPairHostSheet(
                ctx: ctx,
                sheet: state.pairHostSheet,
                hostURLString: state.hostURL.absoluteString,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H
            )
            for hit in result.hitRegions {
                state.hitRegions.append(HitRegion(rectPt: hit.rectPt, action: .modalSheetAction(hit.action)))
            }
            state.modalPromptRectPt = result.promptFieldRectPt
        } else if commandPalette.isOpen {
            state.modalPromptRectPt = nil
            lastCommandPaletteRectPt = CommandPaletteView.renderPalette(ctx: ctx, palette: commandPalette, state: state, windowW: W, windowH: H)
            lastSettingsSheetRectPt = .zero
        } else if state.settingsOpen {
            state.modalPromptRectPt = nil
            lastCommandPaletteRectPt = .zero
            lastSettingsSheetRectPt = CommandPaletteView.renderSettingsSheet(ctx: ctx, state: state, webProvider: webProvider, windowW: W, windowH: H)
        } else {
            state.modalPromptRectPt = nil
            lastCommandPaletteRectPt = .zero
            lastSettingsSheetRectPt = .zero
        }

        return FrameLayoutInfo(webSlot: webSlotGeo, shaderSlot: shaderSlotGeo)
    }

    // MARK: - Triple-Buffered GPU Ring Upload & Encoding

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
        blurTex: MTLTexture,
        targetW: Int,
        targetH: Int,
        restoreScissor: MTLScissorRect?,
        scale: Float,
        lightMode: Float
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
        if layerIndex < ctx.imageQuads.count && !ctx.imageQuads[layerIndex].isEmpty {
            let quads = ctx.imageQuads[layerIndex]
            let sx = Float(targetW) / max(1, res.x)
            let sy = Float(targetH) / max(1, res.y)
            let baseMinX = restoreScissor?.x ?? 0
            let baseMinY = restoreScissor?.y ?? 0
            let baseMaxX = restoreScissor.map { $0.x + $0.width } ?? targetW
            let baseMaxY = restoreScissor.map { $0.y + $0.height } ?? targetH
            var didModifyScissor = false

            enc.setRenderPipelineState(artifactTexturePipeline)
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
        baseBlurTex: MTLTexture,
        overlayBlurTex: MTLTexture,
        pxW: Float,
        pxH: Float,
        scale: Float,
        lightMode: Float,
        fullyCovered: Bool,
        slot: Int,
        ranges: [LayerRange],
        encodeBackdrop: (MTLRenderCommandEncoder, Int, Int, MTLScissorRect?) -> Void
    ) {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = dstTex
        rp.colorAttachments[0].loadAction = fullyCovered ? .clear : .dontCare
        rp.colorAttachments[0].clearColor = lightMode > 0.5
            ? MTLClearColor(red: 0.94, green: 0.96, blue: 0.985, alpha: 1.0)
            : MTLClearColor(red: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cmdBuf.makeRenderCommandEncoder(descriptor: rp) else { return }

        let dstW = dstTex.width
        let dstH = dstTex.height
        encodeBackdrop(enc, dstW, dstH, nil)

        var res = SIMD2<Float>(pxW, pxH)
        for layer in [RenderLayer.base, .skyBack, .skyFront, .skyTop] {
            encodeLayerDraw(
                enc: enc,
                layerIndex: layer.rawValue,
                ranges: ranges,
                slot: slot,
                res: &res,
                blurTex: layer == .base ? baseBlurTex : overlayBlurTex,
                targetW: dstW,
                targetH: dstH,
                restoreScissor: nil,
                scale: scale,
                lightMode: lightMode
            )
        }

        enc.endEncoding()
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
