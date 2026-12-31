import Foundation
import CoreGraphics
import Metal
@_spi(ZeroKitGPU) import ZeroKitCore
import simd

// MARK: - GPU Primitive & Pass Uniform Structs (Must match Shaders.swift 1:1)

public struct ContoursUniformsGPU {
    public var resolution: SIMD2<Float>
    public var time: Float
    public var lightMode: Float
    public var pulse: Float
    public var zoom: Float
    public var pad0: Float = 0
    public var pad1: Float = 0
    public var bg: SIMD4<Float>
    public var primary: SIMD4<Float>
    public var secondary: SIMD4<Float>
    public var accent: SIMD4<Float>

    public static func make(
        pxW: Float,
        pxH: Float,
        time: Float,
        lightMode: Float,
        pulse: Float,
        backdrop: BackdropConfig = .default
    ) -> ContoursUniformsGPU {
        let colors = backdrop.resolvedColors(lightMode: lightMode)
        let hasPaletteTint: Float = (backdrop.environment != .obsidian || backdrop.customColors != nil) ? 1.0 : 0.0
        return ContoursUniformsGPU(
            resolution: SIMD2<Float>(pxW, pxH),
            time: time,
            lightMode: lightMode,
            pulse: pulse,
            zoom: backdrop.zoom,
            bg: SIMD4<Float>(colors.bg.x, colors.bg.y, colors.bg.z, backdrop.style.shaderStyleCode),
            primary: SIMD4<Float>(colors.primary.x, colors.primary.y, colors.primary.z, backdrop.ribbonIntensity),
            secondary: SIMD4<Float>(colors.secondary.x, colors.secondary.y, colors.secondary.z, hasPaletteTint),
            accent: SIMD4<Float>(colors.accent.x, colors.accent.y, colors.accent.z, 1.0)
        )
    }
}

public struct ArtifactUniformsGPU {
    public var resolution: SIMD2<Float>
    public var rectOrigin: SIMD2<Float>
    public var rectSize: SIMD2<Float>
    public var cornerRadius: Float
    public var time: Float
    public var sceneMode: Float
    public var lightMode: Float
    public var expansion: Float
    public var backingScale: Float
    public var texSize: SIMD2<Float> = .zero
    public var pad: SIMD2<Float> = .zero
}

public struct UIInstanceGPU {
    public var rect: SIMD4<Float>
    public var clipRect: SIMD4<Float>
    public var fillColor: SIMD4<Float>
    public var borderColor: SIMD4<Float>
    public var params0: SIMD4<Float>
    public var params1: SIMD4<Float>

    public init(
        rect: SIMD4<Float>,
        clipRect: SIMD4<Float>,
        fillColor: SIMD4<Float>,
        borderColor: SIMD4<Float>,
        params0: SIMD4<Float>,
        params1: SIMD4<Float>
    ) {
        self.rect = rect
        self.clipRect = clipRect
        self.fillColor = fillColor
        self.borderColor = borderColor
        self.params0 = params0
        self.params1 = params1
    }
}

public struct TextVertexGPU {
    public var pos: SIMD2<Float>
    public var uv: SIMD2<Float>
    public var color: SIMD4<Float>
    public var clipRect: SIMD4<Float>

    public init(pos: SIMD2<Float>, uv: SIMD2<Float>, color: SIMD4<Float>, clipRect: SIMD4<Float>) {
        self.pos = pos
        self.uv = uv
        self.color = color
        self.clipRect = clipRect
    }
}

public struct CloudRegionGPU {
    public var rect: SIMD4<Float>    // x, y, w, h in framebuffer pixels (never scissor-clipped)
    public var params: SIMD4<Float>  // x: cornerRadiusPx, y: opacity, z: 0, w: 0

    public init(rect: SIMD4<Float>, params: SIMD4<Float>) {
        self.rect = rect
        self.params = params
    }
}

/// Configuration for the analytical `erfc` top scroll-edge optical blur pocket (macOS 26/27 NSScrollPocket optics),
/// composited strictly between open-canvas `.base` content and floating `.sky*` Liquid Glass chrome.
public struct ScrollEdgePocketConfig: Equatable, Sendable {
    public var leadingInsetPt: Float
    public var trailingInsetPt: Float
    public var topInsetPt: Float
    public var barHeightPt: Float
    public var pocketExtentPt: Float
    public var maskSigmaPt: Float
    public var horizontalFeatherPt: Float
    public var intensity: Float
    public var tintColor: SIMD4<Float>

    public init(
        leadingInsetPt: Float,
        trailingInsetPt: Float,
        topInsetPt: Float = 0.0,
        barHeightPt: Float = 44.0,
        pocketExtentPt: Float = 84.0,
        maskSigmaPt: Float = 18.0,
        horizontalFeatherPt: Float = 16.0,
        intensity: Float = 1.0,
        tintColor: SIMD4<Float>
    ) {
        self.leadingInsetPt = leadingInsetPt
        self.trailingInsetPt = trailingInsetPt
        self.topInsetPt = topInsetPt
        self.barHeightPt = barHeightPt
        self.pocketExtentPt = pocketExtentPt
        self.maskSigmaPt = maskSigmaPt
        self.horizontalFeatherPt = max(0, horizontalFeatherPt)
        self.intensity = intensity
        self.tintColor = tintColor
    }
}

public struct ImageQuadCommand {
    public let texture: MTLTexture
    public let rectPx: SIMD4<Float>
    public let radiusPx: Float
    public let opacity: Float
    public let clipPx: SIMD4<Float>

    public init(
        texture: MTLTexture,
        rectPx: SIMD4<Float>,
        radiusPx: Float,
        opacity: Float,
        clipPx: SIMD4<Float>
    ) {
        self.texture = texture
        self.rectPx = rectPx
        self.radiusPx = radiusPx
        self.opacity = opacity
        self.clipPx = clipPx
    }
}

/// Strict painter-order Z-layers drawn in Pass 0B (`nativeArtifact`) and Pass 3 (`base` -> `skyTop`)
/// so floating Sky Glass cards cleanly occlude split chat text during 120Hz morphs with zero extra passes.
public enum RenderLayer: Int, CaseIterable {
    case nativeArtifact = 0 // Drawn inside Pass 0B so Sky Smoke blurs native surfaces, diffs & terminal!
    case base = 1           // Sidebar + Markdown Chat Thread
    case skyBack = 2        // Peeking/fanned Wallet back turn card
    case skyFront = 3       // Active Wallet front turn card + Floating Liquid Glass Approval/Question/Plan card
    case skyTop = 4         // Morphing Sky Capsule + Top Stage Pills + Search Bar + Exit Pill + HUD + Palette/Settings
}

// MARK: - Quiet Obsidian / Nordic Daylight Theme Palette & Perceptual Contrast

/// Curated perceptual contrast steps across Dark Obsidian and Light Opal.
/// `.standard` (`1.0`) is pixel-identical to Superspace's default palette.
public enum PaletteContrast: String, CaseIterable, Codable, Equatable, Sendable {
    case standard
    case crisp
    case high

    public var label: String {
        switch self {
        case .standard: return "Standard"
        case .crisp: return "Crisp"
        case .high: return "High"
        }
    }

    /// Perceptual contrast scale factor (`1.0` default -> `1.12` Crisp -> `1.26` High).
    public var factor: Float {
        switch self {
        case .standard: return 1.0
        case .crisp: return 1.12
        case .high: return 1.26
        }
    }
}

public struct ThemePalette: Equatable, Sendable {
    public let light: Float
    public let contrast: PaletteContrast
    public let contrastFactor: Float
    public let textPrimary: SIMD4<Float>
    public let textSecondary: SIMD4<Float>
    public let textMuted: SIMD4<Float>
    public let hairlineColor: SIMD4<Float>
    public let surfaceStepFill: SIMD4<Float>
    public let activePillFill: SIMD4<Float>
    public let activePillBorder: SIMD4<Float>
    public let glassFill: SIMD4<Float>
    public let glassBorder: SIMD4<Float>
    public let skyTextPrimary: SIMD4<Float>
    public let skyTextMuted: SIMD4<Float>
    public let accentBlue: SIMD4<Float>
    public let goodGreen: SIMD4<Float>
    public let warnAmber: SIMD4<Float>
    public let badRose: SIMD4<Float>

    /// Canonical resolver for Dark Obsidian / Light Opal + Perceptual Contrast.
    public static func resolve(lightMode: Float, contrast: PaletteContrast = .standard) -> ThemePalette {
        make(light: lightMode, contrast: contrast, contrastFactor: contrast.factor)
    }

    public static func make(
        light: Float,
        contrast: PaletteContrast = .standard,
        contrastFactor: Float? = nil
    ) -> ThemePalette {
        let f = max(1.0, contrastFactor ?? contrast.factor)
        let darkTextPrimaryBase = SIMD4<Float>(0.96, 0.96, 0.97, 0.96)
        let lightTextPrimaryBase = SIMD4<Float>(0.08, 0.08, 0.09, 0.96)
        let darkTextSecondaryBase = SIMD4<Float>(0.72, 0.72, 0.75, 0.80)
        let lightTextSecondaryBase = SIMD4<Float>(0.34, 0.34, 0.36, 0.84)
        let darkTextMutedBase = SIMD4<Float>(0.54, 0.54, 0.58, 0.64)
        let lightTextMutedBase = SIMD4<Float>(0.54, 0.54, 0.56, 0.72)
        let darkHairlineBase = SIMD4<Float>(1, 1, 1, 0.065)
        let lightHairlineBase = SIMD4<Float>(0, 0, 0, 0.075)
        let darkSurfaceStepBase = SIMD4<Float>(1.0, 1.0, 1.0, 0.038)
        let lightSurfaceStepBase = SIMD4<Float>(0.07, 0.07, 0.08, 0.036)
        let darkActivePillFillBase = SIMD4<Float>(1, 1, 1, 0.075)
        let lightActivePillFillBase = SIMD4<Float>(0, 0, 0, 0.065)
        let darkActivePillBorderBase = SIMD4<Float>(1, 1, 1, 0.12)
        let lightActivePillBorderBase = SIMD4<Float>(0, 0, 0, 0.09)
        let darkGlassFillBase = SIMD4<Float>(0.068, 0.070, 0.076, 0.72)
        let lightGlassFillBase = SIMD4<Float>(0.985, 0.987, 0.992, 0.20)
        let darkGlassBorderBase = SIMD4<Float>(1, 1, 1, 0.58)
        let lightGlassBorderBase = SIMD4<Float>(1, 1, 1, 0.92)
        let darkSkyTextPrimaryBase = SIMD4<Float>(0.97, 0.97, 0.98, 0.96)
        let lightSkyTextPrimaryBase = SIMD4<Float>(0.08, 0.08, 0.09, 0.96)
        let darkSkyTextMutedBase = SIMD4<Float>(0.78, 0.78, 0.82, 0.74)
        let lightSkyTextMutedBase = SIMD4<Float>(0.36, 0.36, 0.39, 0.76)
        let darkAccentBlueBase = SIMD4<Float>(0.38, 0.68, 0.98, 0.95)
        let lightAccentBlueBase = SIMD4<Float>(0.14, 0.45, 0.88, 0.95)
        let darkGoodGreenBase = SIMD4<Float>(0.24, 0.80, 0.54, 0.95)
        let lightGoodGreenBase = SIMD4<Float>(0.12, 0.56, 0.36, 0.95)
        let darkWarnAmberBase = SIMD4<Float>(0.98, 0.64, 0.14, 0.96)
        let lightWarnAmberBase = SIMD4<Float>(0.78, 0.46, 0.05, 0.96)
        let darkBadRoseBase = SIMD4<Float>(0.94, 0.34, 0.38, 0.95)
        let lightBadRoseBase = SIMD4<Float>(0.76, 0.18, 0.24, 0.95)

        // Exact pixel-identical fast path for `.standard` (`factor == 1.0`).
        if f <= 1.0001 {
            return ThemePalette(
                light: light,
                contrast: contrast,
                contrastFactor: 1.0,
                textPrimary: mixColor(darkTextPrimaryBase, lightTextPrimaryBase, light),
                textSecondary: mixColor(darkTextSecondaryBase, lightTextSecondaryBase, light),
                textMuted: mixColor(darkTextMutedBase, lightTextMutedBase, light),
                hairlineColor: mixColor(darkHairlineBase, lightHairlineBase, light),
                surfaceStepFill: mixColor(darkSurfaceStepBase, lightSurfaceStepBase, light),
                activePillFill: mixColor(darkActivePillFillBase, lightActivePillFillBase, light),
                activePillBorder: mixColor(darkActivePillBorderBase, lightActivePillBorderBase, light),
                glassFill: mixColor(darkGlassFillBase, lightGlassFillBase, light),
                glassBorder: mixColor(darkGlassBorderBase, lightGlassBorderBase, light),
                skyTextPrimary: mixColor(darkSkyTextPrimaryBase, lightSkyTextPrimaryBase, light),
                skyTextMuted: mixColor(darkSkyTextMutedBase, lightSkyTextMutedBase, light),
                accentBlue: mixColor(darkAccentBlueBase, lightAccentBlueBase, light),
                goodGreen: mixColor(darkGoodGreenBase, lightGoodGreenBase, light),
                warnAmber: mixColor(darkWarnAmberBase, lightWarnAmberBase, light),
                badRose: mixColor(darkBadRoseBase, lightBadRoseBase, light)
            )
        }

        // Normalized perceptual contrast boost `t` in `0...1` (`.crisp` ≈ 0.4615, `.high` = 1.0).
        let t = max(0.0, min(1.0, (f - 1.0) / (PaletteContrast.high.factor - 1.0)))

        let darkTextPrimary = shiftOKLabLightness(darkTextPrimaryBase, deltaL: 0.025 * t, alpha: mixFloat(0.96, 0.995, t))
        let lightTextPrimary = shiftOKLabLightness(lightTextPrimaryBase, deltaL: -0.055 * t, alpha: mixFloat(0.96, 0.995, t))

        let darkTextSecondary = shiftOKLabLightness(darkTextSecondaryBase, deltaL: 0.125 * t, alpha: mixFloat(0.80, 0.95, t))
        let lightTextSecondary = shiftOKLabLightness(lightTextSecondaryBase, deltaL: -0.145 * t, alpha: mixFloat(0.84, 0.96, t))

        let darkTextMuted = shiftOKLabLightness(darkTextMutedBase, deltaL: 0.165 * t, alpha: mixFloat(0.64, 0.87, t))
        let lightTextMuted = shiftOKLabLightness(lightTextMutedBase, deltaL: -0.195 * t, alpha: mixFloat(0.72, 0.92, t))

        let darkHairline = SIMD4<Float>(1, 1, 1, mixFloat(0.065, 0.175, t))
        let lightHairline = SIMD4<Float>(0, 0, 0, mixFloat(0.075, 0.195, t))

        let darkSurfaceStep = SIMD4<Float>(1.0, 1.0, 1.0, mixFloat(0.038, 0.082, t))
        let lightSurfaceStep = SIMD4<Float>(0.07, 0.07, 0.08, mixFloat(0.036, 0.078, t))

        let darkActivePillFill = SIMD4<Float>(1, 1, 1, mixFloat(0.075, 0.150, t))
        let lightActivePillFill = SIMD4<Float>(0, 0, 0, mixFloat(0.065, 0.140, t))

        let darkActivePillBorder = SIMD4<Float>(1, 1, 1, mixFloat(0.12, 0.27, t))
        let lightActivePillBorder = SIMD4<Float>(0, 0, 0, mixFloat(0.09, 0.24, t))

        let darkGlassFill = SIMD4<Float>(0.068, 0.070, 0.076, mixFloat(0.72, 0.86, t))
        let lightGlassFill = SIMD4<Float>(0.985, 0.987, 0.992, mixFloat(0.20, 0.36, t))

        let darkGlassBorder = SIMD4<Float>(1, 1, 1, mixFloat(0.58, 0.80, t))
        let lightGlassBorder = SIMD4<Float>(1, 1, 1, mixFloat(0.92, 1.0, t))

        let darkSkyTextPrimary = shiftOKLabLightness(darkSkyTextPrimaryBase, deltaL: 0.02 * t, alpha: mixFloat(0.96, 0.995, t))
        let lightSkyTextPrimary = shiftOKLabLightness(lightSkyTextPrimaryBase, deltaL: -0.055 * t, alpha: mixFloat(0.96, 0.995, t))

        let darkSkyTextMuted = shiftOKLabLightness(darkSkyTextMutedBase, deltaL: 0.105 * t, alpha: mixFloat(0.74, 0.92, t))
        let lightSkyTextMuted = shiftOKLabLightness(lightSkyTextMutedBase, deltaL: -0.145 * t, alpha: mixFloat(0.76, 0.93, t))

        // Semantic accents preserve OKLCH hue while lifting/deepening perceptual lightness for crisp legibility.
        let darkAccentBlue = shiftOKLabLightness(darkAccentBlueBase, deltaL: 0.05 * t, alpha: mixFloat(0.95, 1.0, t))
        let lightAccentBlue = shiftOKLabLightness(lightAccentBlueBase, deltaL: -0.06 * t, alpha: mixFloat(0.95, 1.0, t))
        let darkGoodGreen = shiftOKLabLightness(darkGoodGreenBase, deltaL: 0.045 * t, alpha: mixFloat(0.95, 1.0, t))
        let lightGoodGreen = shiftOKLabLightness(lightGoodGreenBase, deltaL: -0.085 * t, alpha: mixFloat(0.95, 1.0, t))
        let darkWarnAmber = shiftOKLabLightness(darkWarnAmberBase, deltaL: 0.04 * t, alpha: mixFloat(0.96, 1.0, t))
        let lightWarnAmber = shiftOKLabLightness(lightWarnAmberBase, deltaL: -0.095 * t, alpha: mixFloat(0.96, 1.0, t))
        let darkBadRose = shiftOKLabLightness(darkBadRoseBase, deltaL: 0.045 * t, alpha: mixFloat(0.95, 1.0, t))
        let lightBadRose = shiftOKLabLightness(lightBadRoseBase, deltaL: -0.055 * t, alpha: mixFloat(0.95, 1.0, t))

        return ThemePalette(
            light: light,
            contrast: contrast,
            contrastFactor: f,
            textPrimary: mixColor(darkTextPrimary, lightTextPrimary, light),
            textSecondary: mixColor(darkTextSecondary, lightTextSecondary, light),
            textMuted: mixColor(darkTextMuted, lightTextMuted, light),
            hairlineColor: mixColor(darkHairline, lightHairline, light),
            surfaceStepFill: mixColor(darkSurfaceStep, lightSurfaceStep, light),
            activePillFill: mixColor(darkActivePillFill, lightActivePillFill, light),
            activePillBorder: mixColor(darkActivePillBorder, lightActivePillBorder, light),
            glassFill: mixColor(darkGlassFill, lightGlassFill, light),
            glassBorder: mixColor(darkGlassBorder, lightGlassBorder, light),
            skyTextPrimary: mixColor(darkSkyTextPrimary, lightSkyTextPrimary, light),
            skyTextMuted: mixColor(darkSkyTextMuted, lightSkyTextMuted, light),
            accentBlue: mixColor(darkAccentBlue, lightAccentBlue, light),
            goodGreen: mixColor(darkGoodGreen, lightGoodGreen, light),
            warnAmber: mixColor(darkWarnAmber, lightWarnAmber, light),
            badRose: mixColor(darkBadRose, lightBadRose, light)
        )
    }

    // MARK: - OKLab / OKLCH Perceptual Lightness Curve (Zero AppKit)

    private static func srgbToLinear(_ c: Float) -> Float {
        let clamped = max(0.0, min(1.0, c))
        return clamped <= 0.04045 ? (clamped / 12.92) : pow((clamped + 0.055) / 1.055, 2.4)
    }

    private static func linearToSrgb(_ c: Float) -> Float {
        let clamped = max(0.0, min(1.0, c))
        return clamped <= 0.0031308 ? (12.92 * clamped) : (1.055 * pow(clamped, 1.0 / 2.4) - 0.055)
    }

    /// Shifts a color's OKLab lightness `L` by `deltaL` while preserving its perceptual hue & chroma cleanly.
    public static func shiftOKLabLightness(_ color: SIMD4<Float>, deltaL: Float, alpha: Float) -> SIMD4<Float> {
        let r = srgbToLinear(color.x)
        let g = srgbToLinear(color.y)
        let b = srgbToLinear(color.z)

        // Linear sRGB -> LMS -> cube root -> OKLab (Björn Ottosson)
        let l = 0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b
        let m = 0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b
        let s = 0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b

        let l_ = cbrtf(max(0.0, l))
        let m_ = cbrtf(max(0.0, m))
        let s_ = cbrtf(max(0.0, s))

        let L = 0.2104542553 * l_ + 0.7936177850 * m_ - 0.0040720468 * s_
        let A = 1.9779984951 * l_ - 2.4285922050 * m_ + 0.4505937099 * s_
        let B = 0.0259040371 * l_ + 0.7827717662 * m_ - 0.8086757660 * s_

        let nextL = max(0.0, min(1.0, L + deltaL))

        // OKLab -> LMS^1/3 -> LMS -> linear sRGB
        let l2 = nextL + 0.3963377774 * A + 0.2158037573 * B
        let m2 = nextL - 0.1055613458 * A - 0.0638541728 * B
        let s2 = nextL - 0.0894841775 * A - 1.2914855480 * B

        let l3 = l2 * l2 * l2
        let m3 = m2 * m2 * m2
        let s3 = s2 * s2 * s2

        let outR = +4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let outG = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let outB = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3

        return SIMD4<Float>(
            linearToSrgb(outR),
            linearToSrgb(outG),
            linearToSrgb(outB),
            max(0.0, min(1.0, alpha))
        )
    }
}

// MARK: - Shared Stateless View Drawing Context

/// Per-frame GPU draw-list accumulator and typography/math helper shared across all stateless `Views/`.
public final class RenderContext {
    public let atlas: CoreTextAtlas
    public let selection: NativeTextSelectionController

    public var layerUI: [[UIInstanceGPU]]
    public var layerText: [[TextVertexGPU]]
    public var layerTextPageRuns: [[TextPageRun]]
    public var builtAtlasGeneration: UInt64 = 0
    public var imageQuads: [[ImageQuadCommand]]
    public var glassRectsPx: [CGRect]
    public var cloudRegions: [CloudRegionGPU]
    public var scrollEdgePocket: ScrollEdgePocketConfig? = nil
    public var hitRegions: [HitRegion]
    public var secondaryTextFields: [RenderedSecondaryTextField]
    public var axStaticTexts: [AXStaticTextDescriptor]
    public var axReadOnlyTextAreas: [AXReadOnlyTextAreaDescriptor]
    public var activeLayer: RenderLayer = .base

    /// True whenever any primitive or text was emitted into `.nativeArtifact` during the current frame
    /// (used by `MetalRenderer` to preserve Pass-0 composite painter order without touching legacy arrays).
    public private(set) var hasNativeArtifactDraws: Bool = false

    /// Marks `.nativeArtifact` dirty for higher-level `UIPrimitives` controls drawing directly into `zeroKitContext`.
    public func markNativeArtifactDrawIfActive() {
        if activeLayer == .nativeArtifact {
            hasNativeArtifactDraws = true
        }
    }
    /// Optional live `ZeroKitCore.RenderContext` bridge populated during `MetalRenderer.prepareScene`.
    /// Allows every Superspace view to draw directly through `ZeroKitCore.Compositor` and opt into
    /// `ZeroKitUI` primitives (`MacOSControls.draw*`, `addTexture`, etc.).
    public weak var zeroKitContext: ZeroKitCore.RenderContext? = nil
    /// Custom Superspace Mode 2 Living Orb & Mode 4 Sky Smoke instances queued for `hooks.preGlass` (`.nativeArtifact` / `.base`).
    public var zeroKitPreGlassCustomUI: [UIInstanceGPU] = []
    /// Custom Superspace Mode 2 Living Orb & Mode 4 Sky Smoke instances queued for `hooks.postGlass` (`.skyBack` + Sky Smoke).
    public var zeroKitOverlayCustomUI: [UIInstanceGPU] = []
    /// Fallback `.skyFront` / `.skyTop` Living Orb instances when no offscreen orb-sprite allocator is bound.
    public var zeroKitOverlayTopCustomUI: [UIInstanceGPU] = []
    /// Offscreen `.rgba16Float` Living Orb sprite jobs on `.nativeArtifact` / `.base` baked at the tail
    /// of `hooks.background` (with live 1/4-res Living Backdrop refraction) and composited strictly in exact
    /// painter order via `zk.withOrderedGroup { zk.addTexture(...) }`.
    public var zeroKitBaseOrbJobs: [ZeroKitOverlayOrbSpriteJob] = []
    /// Offscreen orb & Sky Smoke sprite render jobs baked during `hooks.postGlass` (with live 6-mip refraction)
    /// and composited strictly in exact painter order via `zk.withOrderedGroup { zk.addTexture(...) }` so
    /// higher-priority turn cards, modals, command palette, popovers, and text always paint in exact order.
    public var zeroKitOverlayOrbJobs: [ZeroKitOverlayOrbSpriteJob] = []
    /// Active viewport pixel bounds for clamping cropped sprite textures in `addSmokeHalo` / `addLivingOrb`.
    public var zeroKitViewportPx: SIMD2<Float> = .zero
    /// Allocator callback bound by `MetalRenderer` during ZeroKit mirror frames to vend cached `.rgba16Float` sprites.
    public var zeroKitOrbTextureAllocator: ((_ slot: Int, _ widthPx: Int, _ heightPx: Int) -> MTLTexture?)? = nil

    public var activeZeroKitLayer: ZeroKitCore.RenderLayer {
        Self.zeroKitLayer(for: activeLayer)
    }

    /// Preserves exact legacy Superspace painter order inside ZeroKit:
    /// `.nativeArtifact` (0) -> `.baseChrome` (0) BEFORE `.base` (1) -> `.cards` (1), both inside Pass 0
    /// before the 6-mip blur pyramid, followed by `.skyBack` -> `.glassChrome`, `.skyFront` -> `.overlay`,
    /// and `.skyTop` -> `.menuOverlay`.
    public static func zeroKitLayer(for layer: RenderLayer) -> ZeroKitCore.RenderLayer {
        switch layer {
        case .nativeArtifact: return .baseChrome
        case .base: return .cards
        case .skyBack: return .glassChrome
        case .skyFront: return .overlay
        case .skyTop: return .menuOverlay
        }
    }

    public static func zeroKitFontRole(for role: FontRole) -> ZeroKitCore.FontRole {
        switch role {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .italic: return .italic
        case .mono: return .mono
        case .monoMedium: return .monoMedium
        }
    }

    public static func zeroKitVibrancy(for vibrancy: GlyphVibrancy) -> ZeroKitCore.GlyphVibrancy {
        switch vibrancy {
        case .none: return .none
        case .plusLighter: return .plusLighter
        case .plusDarker: return .plusDarker
        }
    }

    public func zeroKitClipPt(fromPx clipPx: SIMD4<Float>) -> CGRect? {
        guard clipPx.z > 0, clipPx.w > 0 else { return nil }
        let inv = 1.0 / max(1.0, scale)
        return CGRect(
            x: CGFloat(clipPx.x * inv),
            y: CGFloat(clipPx.y * inv),
            width: CGFloat(clipPx.z * inv),
            height: CGFloat(clipPx.w * inv)
        )
    }

    public var scale: Float = 2.0
    public var light: Float = 0.0
    public var pal: ThemePalette = ThemePalette.make(light: 0.0)

    private var textLowUsageStreak: [Int]
    private var uiLowUsageStreak: [Int]

    public init(atlas: CoreTextAtlas, selection: NativeTextSelectionController) {
        self.atlas = atlas
        self.selection = selection
        let layerCount = RenderLayer.allCases.count
        self.layerUI = Array(repeating: [], count: layerCount)
        self.layerText = Array(repeating: [], count: layerCount)
        self.layerTextPageRuns = Array(repeating: [], count: layerCount)
        self.imageQuads = Array(repeating: [], count: layerCount)
        self.textLowUsageStreak = Array(repeating: 0, count: layerCount)
        self.uiLowUsageStreak = Array(repeating: 0, count: layerCount)
        self.glassRectsPx = []
        self.cloudRegions = []
        self.hitRegions = []
        self.secondaryTextFields = []
        self.axStaticTexts = []
        self.axReadOnlyTextAreas = []
        glassRectsPx.reserveCapacity(16)
        hitRegions.reserveCapacity(64)
        secondaryTextFields.reserveCapacity(8)
        axStaticTexts.reserveCapacity(32)
        axReadOnlyTextAreas.reserveCapacity(2)
    }

    public func clearFrameLists() {
        for i in 0..<layerUI.count {
            if layerUI[i].capacity > 2048 && layerUI[i].count <= 512 {
                uiLowUsageStreak[i] += 1
                if uiLowUsageStreak[i] >= 60 {
                    layerUI[i].removeAll(keepingCapacity: false)
                    layerUI[i].reserveCapacity(512)
                    uiLowUsageStreak[i] = 0
                } else {
                    layerUI[i].removeAll(keepingCapacity: true)
                }
            } else {
                uiLowUsageStreak[i] = 0
                layerUI[i].removeAll(keepingCapacity: true)
            }

            if layerText[i].capacity > 32768 && layerText[i].count <= 8192 {
                textLowUsageStreak[i] += 1
                if textLowUsageStreak[i] >= 60 {
                    layerText[i].removeAll(keepingCapacity: false)
                    layerText[i].reserveCapacity(8192)
                    textLowUsageStreak[i] = 0
                } else {
                    layerText[i].removeAll(keepingCapacity: true)
                }
            } else {
                textLowUsageStreak[i] = 0
                layerText[i].removeAll(keepingCapacity: true)
            }
            layerTextPageRuns[i].removeAll(keepingCapacity: true)

            imageQuads[i].removeAll(keepingCapacity: true)
        }
        glassRectsPx.removeAll(keepingCapacity: true)
        cloudRegions.removeAll(keepingCapacity: true)
        scrollEdgePocket = nil
        hitRegions.removeAll(keepingCapacity: true)
        secondaryTextFields.removeAll(keepingCapacity: true)
        axStaticTexts.removeAll(keepingCapacity: true)
        axReadOnlyTextAreas.removeAll(keepingCapacity: true)
        zeroKitPreGlassCustomUI.removeAll(keepingCapacity: true)
        zeroKitOverlayCustomUI.removeAll(keepingCapacity: true)
        zeroKitOverlayTopCustomUI.removeAll(keepingCapacity: true)
        zeroKitBaseOrbJobs.removeAll(keepingCapacity: true)
        zeroKitOverlayOrbJobs.removeAll(keepingCapacity: true)
        hasNativeArtifactDraws = false
        builtAtlasGeneration = atlas.resetCount
    }

    public func addAXStaticText(
        id: String,
        region: FocusRegion,
        text: String,
        rectPt: CGRect,
        isHeading: Bool = false,
        isError: Bool = false
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !rectPt.isNull, rectPt.width >= 1, rectPt.height >= 1 else { return }
        axStaticTexts.append(AXStaticTextDescriptor(
            id: id,
            region: region,
            text: trimmed,
            rectPt: rectPt,
            isHeading: isHeading,
            isError: isError
        ))
    }

    public func addAXReadOnlyTextArea(
        id: String,
        region: FocusRegion,
        label: String,
        text: String,
        rectPt: CGRect
    ) {
        guard !rectPt.isNull, rectPt.width >= 1, rectPt.height >= 1 else { return }
        axReadOnlyTextAreas.append(AXReadOnlyTextAreaDescriptor(
            id: id,
            region: region,
            label: label,
            text: text,
            rectPt: rectPt
        ))
    }

    public func reset() {
        clearFrameLists()
    }

    public func beginFrame(
        scale: Float,
        light: Float,
        contrast: PaletteContrast = .standard,
        contrastFactor: Float? = nil
    ) {
        self.scale = scale
        self.light = light
        self.pal = ThemePalette.make(light: light, contrast: contrast, contrastFactor: contrastFactor)
        self.activeLayer = .base
        selection.beginFrame()
    }

    // MARK: - Primitive Builders (Write into Active Z-Layer)

    /// Registers an unclipped content-column mist region for Pass 2.5's unified fullscreen optical blur cloud.
    /// Regions merge seamlessly into a single 1/8-res `R8Unorm` field with a wide velvety Kawase falloff —
    /// zero scissor walls, zero per-word staggering, and zero hover bulging.
    public func addCloudRegion(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float = 28,
        opacity: Float = 1.0
    ) {
        guard opacity > 0.01, w > 4, h > 4 else { return }
        cloudRegions.append(CloudRegionGPU(
            rect: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            params: SIMD4<Float>(min(radius, min(w, h) * 0.5) * scale, min(1.0, opacity), 0, 0)
        ))
    }

    public func addSolidRect(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        fill: SIMD4<Float>,
        border: SIMD4<Float> = .zero,
        borderWidth: Float = 0,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        if let zk = zeroKitContext {
            if opacity > 0.002, w > 0.25, h > 0.25 {
                zk.addRect(
                    CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)),
                    radiusPt: radius,
                    fill: fill,
                    border: border,
                    borderWidthPt: borderWidth,
                    opacity: opacity,
                    continuous: radius > 0.5,
                    clipPt: zeroKitClipPt(fromPx: clipPx),
                    layer: activeZeroKitLayer
                )
            }
            return
        }
        layerUI[activeLayer.rawValue].append(UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            clipRect: clipPx,
            fillColor: fill,
            borderColor: border,
            params0: SIMD4<Float>(radius * scale, borderWidth * scale, 0, opacity),
            params1: .zero
        ))
    }

    public func addSkyGlassRect(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        fill: SIMD4<Float>,
        border: SIMD4<Float>,
        borderWidth: Float,
        opacity: Float,
        lightMode: Float? = nil,
        glassStrength: Float
    ) {
        let lm = lightMode ?? light
        if opacity > 0.01 && w > 0.5 && h > 0.5 {
            glassRectsPx.append(CGRect(
                x: CGFloat(x * scale),
                y: CGFloat(y * scale),
                width: CGFloat(w * scale),
                height: CGFloat(h * scale)
            ))
        }
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        if let zk = zeroKitContext {
            if opacity > 0.005, w > 0.5, h > 0.5 {
                zk.addLiquidGlass(
                    CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)),
                    radiusPt: radius,
                    tint: fill,
                    border: border,
                    borderWidthPt: borderWidth,
                    strength: glassStrength,
                    opacity: opacity,
                    lightModeOverride: lm,
                    layer: activeZeroKitLayer
                )
            }
            return
        }
        layerUI[activeLayer.rawValue].append(UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            clipRect: .zero,
            fillColor: fill,
            borderColor: border,
            params0: SIMD4<Float>(radius * scale, borderWidth * scale, 1, opacity),
            params1: SIMD4<Float>(lm, glassStrength, max(1.0, scale), 0)
        ))
    }

    /// Emits a Mode 4 Borderless Feathered Optical Smoke Blur Halo (`feather` in points).
    /// Registers its full feathered extent in `glassRectsPx` so Pass 1/2 Dual-Kawase blurs the entire halo!
    public func addSmokeHalo(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        feather: Float,
        fill: SIMD4<Float>,
        opacity: Float,
        smokeIntensity: Float = 0.92
    ) {
        guard opacity > 0.01 && w > 0.5 && h > 0.5 else { return }
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        let pad = max(feather * 2.2, 36.0)
        glassRectsPx.append(CGRect(
            x: CGFloat((x - pad) * scale),
            y: CGFloat((y - pad) * scale),
            width: CGFloat((w + pad * 2.0) * scale),
            height: CGFloat((h + pad * 2.0) * scale)
        ))
        let inst = UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            clipRect: .zero,
            fillColor: fill,
            borderColor: .zero,
            params0: SIMD4<Float>(radius * scale, feather * scale, 4, opacity),
            params1: SIMD4<Float>(light, smokeIntensity, max(1.0, scale), 0)
        )
        if let zk = zeroKitContext {
            registerZeroKitCustomRefractionBand(
                zk: zk,
                rectPt: CGRect(x: CGFloat(x - pad), y: CGFloat(y - pad), width: CGFloat(w + pad * 2.0), height: CGFloat(h + pad * 2.0))
            )
            if (activeLayer == .skyFront || activeLayer == .skyTop),
               let allocator = zeroKitOrbTextureAllocator {
                let s = max(1.0, scale)
                let smokePadPx = ceilf(max(feather * s * 2.6, 36.0) + 4.0)
                var originXPx = floorf(x * s - smokePadPx)
                var originYPx = floorf(y * s - smokePadPx)
                var maxXPx = ceilf((x + w) * s + smokePadPx)
                var maxYPx = ceilf((y + h) * s + smokePadPx)
                if zeroKitViewportPx.x > 1.0 && zeroKitViewportPx.y > 1.0 {
                    originXPx = max(0, min(zeroKitViewportPx.x, originXPx))
                    originYPx = max(0, min(zeroKitViewportPx.y, originYPx))
                    maxXPx = max(originXPx, min(zeroKitViewportPx.x, maxXPx))
                    maxYPx = max(originYPx, min(zeroKitViewportPx.y, maxYPx))
                }
                let spriteWPx = Int(maxXPx - originXPx)
                let spriteHPx = Int(maxYPx - originYPx)
                if spriteWPx >= 2 && spriteHPx >= 2 {
                    let slot = zeroKitBaseOrbJobs.count + zeroKitOverlayOrbJobs.count
                    if let smokeTex = allocator(slot, spriteWPx, spriteHPx) {
                        zeroKitOverlayOrbJobs.append(ZeroKitOverlayOrbSpriteJob(
                            instance: inst,
                            texture: smokeTex,
                            boundsPx: SIMD4<Float>(originXPx, originYPx, Float(spriteWPx), Float(spriteHPx))
                        ))
                        let spriteRectPt = CGRect(
                            x: CGFloat(originXPx / s),
                            y: CGFloat(originYPx / s),
                            width: CGFloat(Float(spriteWPx) / s),
                            height: CGFloat(Float(spriteHPx) / s)
                        )
                        let targetLayer = activeZeroKitLayer
                        zk.withOrderedGroup(layer: targetLayer) {
                            zk.addTexture(
                                smokeTex,
                                in: spriteRectPt,
                                radiusPt: 0,
                                contentMode: .stretch,
                                alphaMode: .straight,
                                nearestSampling: true,
                                opacity: 1.0,
                                layer: targetLayer
                            )
                        }
                    }
                }
            } else {
                enqueueZeroKitCustomUI(inst, isBackdropHalo: true)
            }
            return
        }
        layerUI[activeLayer.rawValue].append(inst)
    }

    private func enqueueZeroKitCustomUI(_ inst: UIInstanceGPU, isBackdropHalo: Bool) {
        switch activeLayer {
        case .nativeArtifact, .base:
            zeroKitPreGlassCustomUI.append(inst)
        case .skyBack:
            zeroKitOverlayCustomUI.append(inst)
        case .skyFront, .skyTop:
            if isBackdropHalo {
                // Sky Smoke halos bloom behind `.overlay` / `.menuOverlay` glass capsules, ribbons, text, and controls.
                zeroKitOverlayCustomUI.append(inst)
            } else {
                // Living Orbs sit cleanly above Sky Capsule and Voice Mode glass and shadows.
                zeroKitOverlayTopCustomUI.append(inst)
            }
        }
    }

    /// Registers a screen-space pixel band directly with ZeroKit (`registerGlassBandPx`) so custom
    /// postGlass/overlay Mode 2 Living Orbs and Mode 4 Sky Smoke Halos ALWAYS receive a live `sceneTexture`
    /// and 6-mip `.rgba16Float` `glassMipTexture` even when no standard `addLiquidGlass` rect was drawn.
    private func registerZeroKitCustomRefractionBand(zk: ZeroKitCore.RenderContext, rectPt: CGRect) {
        zk.requiresOffscreenSceneTexture = true
        guard rectPt.width > 0.5, rectPt.height > 0.5 else { return }
        let s = max(1.0, scale)
        zk.registerGlassBandPx(SIMD4<Float>(
            Float(rectPt.origin.x) * s,
            Float(rectPt.origin.y) * s,
            Float(rectPt.size.width) * s,
            Float(rectPt.size.height) * s
        ))
    }

    public func addImageQuad(
        texture: MTLTexture,
        x: Float, y: Float, w: Float, h: Float,
        radius: Float = 8,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        guard opacity > 0.005, w > 0.5, h > 0.5 else { return }
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        if let zk = zeroKitContext {
            zk.addTexture(
                texture,
                in: CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)),
                radiusPt: radius,
                contentMode: .fill,
                alphaMode: .premultiplied,
                opacity: opacity,
                clipPt: zeroKitClipPt(fromPx: clipPx),
                layer: activeZeroKitLayer
            )
            return
        }
        imageQuads[activeLayer.rawValue].append(ImageQuadCommand(
            texture: texture,
            rectPx: SIMD4<Float>(x * scale, y * scale, w * scale, h * scale),
            radiusPx: radius * scale,
            opacity: opacity,
            clipPx: clipPx
        ))
    }

    public func addShadowRect(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        spread: Float,
        opacity: Float,
        offsetY: Float = 0,
        hollow: Bool = false
    ) {
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        if let zk = zeroKitContext {
            if opacity > 0.002, w > 0.5, h > 0.5 {
                // Hollow Liquid Glass shadows must live on `.glassChrome` or higher (never `.baseChrome`/`.cards`)
                // so downward drop shadows never refract into the HDR glass rim (ZeroKit fe4a1dc invariant).
                let targetLayer: ZeroKitCore.RenderLayer = (hollow && activeLayer.rawValue < RenderLayer.skyBack.rawValue)
                    ? .glassChrome
                    : activeZeroKitLayer
                zk.addSoftShadow(
                    CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)),
                    radiusPt: radius,
                    sigmaPt: max(2.0, spread * 0.5),
                    offsetYPt: offsetY,
                    color: SIMD4<Float>(0, 0, 0, opacity),
                    opacity: 1.0,
                    occluderOpaque: hollow,
                    layer: targetLayer
                )
            }
            return
        }
        layerUI[activeLayer.rawValue].append(UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, (y + offsetY) * scale, w * scale, h * scale),
            clipRect: .zero,
            fillColor: SIMD4<Float>(0, 0, 0, 1.0),
            borderColor: .zero,
            params0: SIMD4<Float>(radius * scale, spread * scale, 3, opacity),
            params1: .zero
        ))
    }

    /// Emits a macOS 27.2 QuartzCore-calibrated hollow downward drop shadow (`offsetY = +6.5pt`, `sigma = 4.5pt`,
    /// `occluderOpaque = true`) strictly on `.glassChrome` or higher so floating Liquid Glass pills stay luminous
    /// inside and never refract their own shadow into the HDR glass rim (ZeroKit `fe4a1dc`).
    public func addGlassPillShadow(
        x: Float, y: Float, w: Float, h: Float,
        radius: Float,
        opacity: Float = 1.0,
        sigmaPt: Float = 4.5,
        offsetYPt: Float = 6.5
    ) {
        guard opacity > 0.002, w > 0.5, h > 0.5 else { return }
        let shadowAlpha = mixFloat(0.060, 0.022, light) * min(1.0, max(0.0, opacity))
        addShadowRect(
            x: x,
            y: y,
            w: w,
            h: h,
            radius: radius,
            spread: sigmaPt * 2.0,
            opacity: shadowAlpha,
            offsetY: offsetYPt,
            hollow: true
        )
    }

    /// Emits a Mode 2 Living Glass Canvas Orb supporting all 12 projections, physical SDF morphing,
    /// universal 3D spherical projection, 11 Superspace Companion emotes, and live Snell RGB refraction.
    public func addLivingOrb(
        x: Float, y: Float, size: Float,
        time: Float,
        params: LivingOrbParams,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        guard opacity > 0.005, size > 0.5 else { return }
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        if size >= 26 {
            glassRectsPx.append(CGRect(
                x: CGFloat(x * scale),
                y: CGFloat(y * scale),
                width: CGFloat(size * scale),
                height: CGFloat(size * scale)
            ))
        }
        let inst = UIInstanceGPU(
            rect: SIMD4<Float>(x * scale, y * scale, size * scale, size * scale),
            clipRect: clipPx,
            fillColor: SIMD4<Float>(
                params.packedProjAAndEyeColor,
                params.packedEmote,
                params.headYaw,
                params.headPitch
            ),
            borderColor: SIMD4<Float>(
                params.headRoll,
                params.blink,
                params.eyeGazeX,
                params.eyeGazeY
            ),
            params0: SIMD4<Float>((size * 0.5) * scale, max(0.0, min(1.0, params.morph)), 2, opacity),
            params1: SIMD4<Float>(light, max(0.0, min(1.0, params.audioLevel)), time, Float(params.projB.rawValue))
        )
        if let zk = zeroKitContext {
            if size >= 26 {
                registerZeroKitCustomRefractionBand(
                    zk: zk,
                    rectPt: CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(size), height: CGFloat(size))
                )
            }
            if let allocator = zeroKitOrbTextureAllocator {
                let s = max(1.0, scale)
                let padPx: Float = 4.0
                let originXPx = floorf(x * s - padPx)
                let originYPx = floorf(y * s - padPx)
                let maxXPx = ceilf((x + size) * s + padPx)
                let maxYPx = ceilf((y + size) * s + padPx)
                let spriteWPx = max(2, Int(maxXPx - originXPx))
                let spriteHPx = max(2, Int(maxYPx - originYPx))
                let slot = zeroKitBaseOrbJobs.count + zeroKitOverlayOrbJobs.count
                if let orbTex = allocator(slot, spriteWPx, spriteHPx) {
                    let job = ZeroKitOverlayOrbSpriteJob(
                        instance: inst,
                        texture: orbTex,
                        boundsPx: SIMD4<Float>(originXPx, originYPx, Float(spriteWPx), Float(spriteHPx))
                    )
                    if activeLayer == .nativeArtifact || activeLayer == .base {
                        zeroKitBaseOrbJobs.append(job)
                    } else {
                        zeroKitOverlayOrbJobs.append(job)
                    }
                    let spriteRectPt = CGRect(
                        x: CGFloat(originXPx / s),
                        y: CGFloat(originYPx / s),
                        width: CGFloat(Float(spriteWPx) / s),
                        height: CGFloat(Float(spriteHPx) / s)
                    )
                    let targetLayer = activeZeroKitLayer
                    zk.withOrderedGroup(layer: targetLayer) {
                        zk.addTexture(
                            orbTex,
                            in: spriteRectPt,
                            radiusPt: 0,
                            contentMode: .stretch,
                            alphaMode: .straight,
                            nearestSampling: true,
                            opacity: 1.0,
                            clipPt: zeroKitClipPt(fromPx: clipPx),
                            layer: targetLayer
                        )
                    }
                }
            } else {
                enqueueZeroKitCustomUI(inst, isBackdropHalo: false)
            }
            return
        }
        layerUI[activeLayer.rawValue].append(inst)
    }

    /// Emits a Mode 2 Living Glass Orb from legacy 4-state `orbState` (`0=calm, 1=working, 2=waiting, 3=voiceRecording`).
    public func addPearlOrb(
        x: Float, y: Float, size: Float,
        time: Float,
        orbState: Float,
        audioLevel: Float = 0,
        opacity: Float = 1.0
    ) {
        let proj = LivingOrbProjection.fromLegacyOrbState(orbState)
        addLivingOrb(
            x: x, y: y, size: size,
            time: time,
            params: .steady(proj, audioLevel: audioLevel),
            opacity: opacity
        )
    }

    @discardableResult
    public func drawLine(
        _ text: String,
        x: Float, y: Float,
        role: FontRole,
        sizePt: CGFloat,
        color: SIMD4<Float>,
        opacity: Float,
        clipPx: SIMD4<Float> = .zero,
        vibrancy: GlyphVibrancy = .none
    ) -> Float {
        guard !text.isEmpty, opacity > 0.005 else { return 0 }
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        if let zk = zeroKitContext {
            let resolvedVibrancy: ZeroKitCore.GlyphVibrancy = zk.reduceTransparency ? .none : Self.zeroKitVibrancy(for: vibrancy)
            let resolvedColor: SIMD4<Float> = (zk.reduceTransparency && vibrancy != .none) ? pal.skyTextMuted : color
            return zk.drawText(
                text,
                xPt: x,
                yPt: y,
                role: Self.zeroKitFontRole(for: role),
                sizePt: sizePt,
                color: resolvedColor,
                opacity: opacity,
                clipPt: zeroKitClipPt(fromPx: clipPx),
                layer: activeZeroKitLayer,
                vibrancy: resolvedVibrancy
            )
        }
        let c = SIMD4<Float>(color.x, color.y, color.z, color.w * opacity)
        let idx = activeLayer.rawValue
        return atlas.appendGlyphQuads(
            text: text,
            xPt: x,
            yPt: y,
            role: role,
            sizePt: sizePt,
            color: c,
            clipPx: clipPx,
            scale: scale,
            vibrancy: vibrancy,
            into: &layerText[idx],
            pageRuns: &layerTextPageRuns[idx]
        )
    }

    /// Draws a cached SF Symbol centered at `(cx, cy)` with GPU `drawScale` (zero re-rasterization during animations).
    @discardableResult
    public func drawSymbol(
        _ name: String,
        cx: Float,
        cy: Float,
        pointSize: CGFloat,
        role: FontRole = .medium,
        color: SIMD4<Float>,
        opacity: Float = 1.0,
        drawScale: Float = 1.0,
        clipPx: SIMD4<Float> = .zero,
        vibrancy: GlyphVibrancy = .none
    ) -> Bool {
        guard opacity > 0.005, drawScale > 0.01 else { return false }
        if activeLayer == .nativeArtifact { hasNativeArtifactDraws = true }
        if let zk = zeroKitContext {
            let resolvedVibrancy: ZeroKitCore.GlyphVibrancy = zk.reduceTransparency ? .none : Self.zeroKitVibrancy(for: vibrancy)
            let resolvedColor: SIMD4<Float> = (zk.reduceTransparency && vibrancy != .none) ? pal.skyTextMuted : color
            return zk.drawSymbol(
                name,
                centerXPt: cx,
                centerYPt: cy,
                pointSize: pointSize,
                drawScale: drawScale,
                role: Self.zeroKitFontRole(for: role),
                color: resolvedColor,
                opacity: opacity,
                clipPt: zeroKitClipPt(fromPx: clipPx),
                layer: activeZeroKitLayer,
                vibrancy: resolvedVibrancy
            )
        }
        guard let sym = atlas.symbolEntry(name: name, pointSize: pointSize, role: role, scale: scale) else {
            return false
        }
        let idx = activeLayer.rawValue
        let wPx = sym.widthPt * drawScale * scale
        let hPx = sym.heightPt * drawScale * scale
        let x0 = cx * scale - wPx * 0.5
        let y0 = cy * scale - hPx * 0.5
        let x1 = x0 + wPx
        let y1 = y0 + hPx
        let c = SIMD4<Float>(color.x, color.y, color.z, color.w * opacity)

        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x0, y0), uv: SIMD2<Float>(sym.u0, sym.v0), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(sym.u1, sym.v0), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(sym.u0, sym.v1), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x1, y0), uv: SIMD2<Float>(sym.u1, sym.v0), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x1, y1), uv: SIMD2<Float>(sym.u1, sym.v1), color: c, clipRect: clipPx))
        layerText[idx].append(TextVertexGPU(pos: SIMD2<Float>(x0, y1), uv: SIMD2<Float>(sym.u0, sym.v1), color: c, clipRect: clipPx))

        if let lastIdx = layerTextPageRuns[idx].indices.last,
           layerTextPageRuns[idx][lastIdx].pageIndex == sym.pageIndex,
           layerTextPageRuns[idx][lastIdx].vibrancy == vibrancy {
            layerTextPageRuns[idx][lastIdx].vertexCount &+= 6
        } else {
            layerTextPageRuns[idx].append(TextPageRun(pageIndex: sym.pageIndex, vertexCount: 6, vibrancy: vibrancy))
        }
        return true
    }

    public func drawSyntaxHighlightedLine(
        _ line: String,
        fileExtension: String,
        x: Float,
        y: Float,
        sizePt: CGFloat,
        opacity: Float,
        clipPx: SIMD4<Float>
    ) {
        let spans = DiffSyntaxHighlighter.tokenize(line: line, fileExtension: fileExtension)
        if spans.isEmpty { return }
        var curX = x
        for span in spans {
            let col = DiffSyntaxHighlighter.color(for: span.kind, lightMode: light)
            curX += drawLine(span.text, x: curX, y: y, role: .mono, sizePt: sizePt, color: col, opacity: opacity, clipPx: clipPx)
        }
    }

    /// Emits selection & `⌘F` search-match highlight quads over Chat and Diffs.
    public func renderSelectionAndSearchHighlights(
        chatClipPx: SIMD4<Float>,
        diffSlotClipPx: SIMD4<Float>,
        splitChatAlpha: Float,
        selectionDragPreviewPt: CGPoint? = nil
    ) {
        if selection.searchOpen && !selection.searchQuery.isEmpty {
            selection.recomputeSearchMatches(atlas: atlas)
        } else if selection.searchQuery.isEmpty {
            selection.searchMatches.removeAll(keepingCapacity: true)
        }

        let selFill = mixColor(SIMD4<Float>(0.34, 0.64, 0.98, 0.30), SIMD4<Float>(0.18, 0.48, 0.92, 0.22), light)
        let matchFill = SIMD4<Float>(0.98, 0.72, 0.20, 0.28)
        let activeMatchFill = SIMD4<Float>(0.98, 0.64, 0.14, 0.50)

        func emitForSurface(_ surface: String, layer: RenderLayer, clipPx: SIMD4<Float>, alpha: Float) {
            activeLayer = layer
            for r in selection.selectionRects(forSurface: surface, atlas: atlas, previewDragPointPt: selectionDragPreviewPt) {
                addSolidRect(x: Float(r.minX), y: Float(r.minY), w: Float(r.width), h: Float(r.height), radius: 3, fill: selFill, opacity: alpha, clipPx: clipPx)
            }
            for (mi, m) in selection.searchMatches.enumerated() where m.lineIndex < selection.lines.count && selection.lines[m.lineIndex].surface == surface {
                let isCurrent = (mi == selection.activeSearchMatchIndex)
                addSolidRect(
                    x: Float(m.rectPt.minX), y: Float(m.rectPt.minY), w: Float(m.rectPt.width), h: Float(m.rectPt.height),
                    radius: 3, fill: isCurrent ? activeMatchFill : matchFill,
                    border: isCurrent ? pal.warnAmber : .zero, borderWidth: isCurrent ? 1.0 : 0,
                    opacity: alpha, clipPx: clipPx
                )
            }
        }

        if splitChatAlpha > 0.2 {
            emitForSurface("chat", layer: .base, clipPx: chatClipPx, alpha: splitChatAlpha)
        }
        if diffSlotClipPx.z > 0 {
            emitForSurface("diff", layer: .nativeArtifact, clipPx: diffSlotClipPx, alpha: 1.0)
        }
    }

    /// Merges per-frame Sky Glass rects into up to 6 scissored bands for quarter-res blur pass (~80% pixel fill savings).
    public func mergedGlassBands(pxW: Int, pxH: Int) -> [CGRect] {
        guard !glassRectsPx.isEmpty else { return [] }
        let fullBounds = CGRect(x: 0, y: 0, width: CGFloat(pxW), height: CGFloat(pxH))
        let pad = CGFloat(48.0 * scale)
        let mergeGapY = CGFloat(44.0 * scale)
        let mergeGapX = CGFloat(72.0 * scale)

        var bands: [CGRect] = []
        bands.reserveCapacity(min(glassRectsPx.count, 12))
        for raw in glassRectsPx {
            let expanded = raw.insetBy(dx: -pad, dy: -pad).intersection(fullBounds)
            if expanded.width >= 1 && expanded.height >= 1 { bands.append(expanded) }
        }
        guard !bands.isEmpty else { return [] }

        var didMerge = true
        while didMerge && bands.count > 1 {
            didMerge = false
            outer: for i in 0..<bands.count {
                for j in (i + 1)..<bands.count {
                    let a = bands[i], b = bands[j]
                    let overlapY = min(a.maxY, b.maxY) - max(a.minY, b.minY)
                    let overlapX = min(a.maxX, b.maxX) - max(a.minX, b.minX)
                    let closeY = overlapY >= -mergeGapY
                    let closeX = overlapX >= -mergeGapX
                    if (overlapY > 0 && closeX) || (closeY && overlapX > 0) || (closeY && closeX) {
                        bands[i] = a.union(b).intersection(fullBounds)
                        bands.remove(at: j)
                        didMerge = true
                        break outer
                    }
                }
            }
        }

        while bands.count > 6 {
            var bestI = 0, bestJ = 1
            var bestCost = CGFloat.greatestFiniteMagnitude
            for i in 0..<bands.count {
                for j in (i + 1)..<bands.count {
                    let u = bands[i].union(bands[j])
                    let waste = (u.width * u.height) - (bands[i].width * bands[i].height + bands[j].width * bands[j].height)
                    if waste < bestCost { bestCost = waste; bestI = i; bestJ = j }
                }
            }
            bands[bestI] = bands[bestI].union(bands[bestJ]).intersection(fullBounds)
            bands.remove(at: bestJ)
        }
        return bands
    }
}

// MARK: - Shared Math & Formatting Helpers

@inline(__always)
public func clamp01(_ v: Double) -> Double {
    max(0.0, min(1.0, v))
}

@inline(__always)
public func smoothstep(_ edge0: Float, _ edge1: Float, _ x: Float) -> Float {
    let t = max(0.0, min(1.0, (x - edge0) / max(edge1 - edge0, 1e-5)))
    return t * t * (3.0 - 2.0 * t)
}

@inline(__always)
public func mixFloat(_ a: Float, _ b: Float, _ t: Float) -> Float {
    a + (b - a) * t
}

@inline(__always)
public func mixColor(_ a: SIMD4<Float>, _ b: SIMD4<Float>, _ t: Float) -> SIMD4<Float> {
    a + (b - a) * t
}

@inline(__always)
public func lerpRect(_ a: CGRect, _ b: CGRect, t: CGFloat) -> CGRect {
    CGRect(
        x: a.origin.x + (b.origin.x - a.origin.x) * t,
        y: a.origin.y + (b.origin.y - a.origin.y) * t,
        width: a.size.width + (b.size.width - a.size.width) * t,
        height: a.size.height + (b.size.height - a.size.height) * t
    )
}

public func permissionModeLabel(_ mode: String) -> String {
    switch mode {
    case "acceptEdits": return "Edits"
    case "auto": return "Auto"
    case "super", "bypassPermissions": return "Super"
    case "plan": return "Plan"
    default: return "Ask"
    }
}
