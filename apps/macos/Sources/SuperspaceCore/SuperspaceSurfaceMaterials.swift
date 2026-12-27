import Foundation
import simd
import ZeroKitCore

/// Calibrated `ZeroKitCore.SurfaceMaterial` recipes preserving Superspace's signature
/// Dark Obsidian (`#050608`) and Light Opal (`#F6F6F9`) monochrome restraint across floating
/// desktop surfaces (`ZeroKitBackdropBlurView`) and 120 Hz Metal glass interpolation.
///
/// Strictly AppKit/SwiftUI-free so both `SuperspaceCore` (macOS + iOS) and `SuperspaceMetal`
/// share identical material calibration and accessibility fallback colors.
public enum SuperspaceMaterials {
    /// Floating HUD glass for auxiliary desktop panels (e.g. `PermissionCoachWindow`).
    /// Preserves deep Obsidian / airy Light Opal identity with gossamer neutral rims and
    /// opaque Reduce Transparency + calm inactive-window fallbacks.
    public static func floatingCoach(isLight: Bool) -> SurfaceMaterial {
        if isLight {
            return SurfaceMaterial(
                blurRadiusPt: 32,
                saturation: 1.70,
                brightness: 0.04,
                refraction: 0.08,
                noiseGrain: 0.009,
                luminosityFill: SIMD4<Float>(1.0, 1.0, 1.0, 0.24),
                luminosityBlend: .softLight,
                tintFill: SIMD4<Float>(0.972, 0.974, 0.984, 0.62),
                tintBlend: .normal,
                innerRim: SIMD4<Float>(1.0, 1.0, 1.0, 0.82),
                innerRimWidthPt: 0.75,
                outerRim: SIMD4<Float>(0.08, 0.085, 0.10, 0.13),
                outerRimWidthPt: 0.5,
                inactiveFill: SIMD4<Float>(0.955, 0.958, 0.968, 0.96),
                reduceTransparencyFill: SIMD4<Float>(0.962, 0.965, 0.974, 1.0),
                continuousCorners: true
            )
        }
        return SurfaceMaterial(
            blurRadiusPt: 32,
            saturation: 1.65,
            brightness: -0.04,
            refraction: 0.08,
            noiseGrain: 0.011,
            luminosityFill: SIMD4<Float>(0.24, 0.25, 0.29, 0.12),
            luminosityBlend: .plusLighter,
            tintFill: SIMD4<Float>(0.055, 0.059, 0.072, 0.66),
            tintBlend: .normal,
            innerRim: SIMD4<Float>(1.0, 1.0, 1.0, 0.16),
            innerRimWidthPt: 0.75,
            outerRim: SIMD4<Float>(0.0, 0.0, 0.0, 0.48),
            outerRimWidthPt: 0.5,
            inactiveFill: SIMD4<Float>(0.068, 0.072, 0.086, 0.95),
            reduceTransparencyFill: SIMD4<Float>(0.058, 0.062, 0.075, 1.0),
            continuousCorners: true
        )
    }

    /// Behind-window Liquid Glass pill material for Embodied Desktop guide callouts
    /// (`DesktopCalloutOverlayWindow`). Designed for crisp single-line legibility over arbitrary
    /// bright or dark external macOS windows via live `CABackdropLayer.tracksLuma` polarity adaptation.
    public static func calloutPill(isLight: Bool) -> SurfaceMaterial {
        if isLight {
            return SurfaceMaterial(
                blurRadiusPt: 26,
                saturation: 1.75,
                brightness: 0.05,
                refraction: 0.10,
                noiseGrain: 0.008,
                luminosityFill: SIMD4<Float>(1.0, 1.0, 1.0, 0.26),
                luminosityBlend: .softLight,
                tintFill: SIMD4<Float>(0.985, 0.987, 0.994, 0.54),
                tintBlend: .normal,
                innerRim: SIMD4<Float>(1.0, 1.0, 1.0, 0.86),
                innerRimWidthPt: 0.75,
                outerRim: SIMD4<Float>(0.08, 0.085, 0.10, 0.15),
                outerRimWidthPt: 0.5,
                inactiveFill: SIMD4<Float>(0.96, 0.964, 0.974, 0.96),
                reduceTransparencyFill: SIMD4<Float>(0.968, 0.97, 0.98, 1.0),
                continuousCorners: true
            )
        }
        return SurfaceMaterial(
            blurRadiusPt: 26,
            saturation: 1.70,
            brightness: -0.05,
            refraction: 0.10,
            noiseGrain: 0.010,
            luminosityFill: SIMD4<Float>(0.26, 0.275, 0.315, 0.13),
            luminosityBlend: .plusLighter,
            tintFill: SIMD4<Float>(0.065, 0.070, 0.084, 0.58),
            tintBlend: .normal,
            innerRim: SIMD4<Float>(1.0, 1.0, 1.0, 0.22),
            innerRimWidthPt: 0.75,
            outerRim: SIMD4<Float>(0.0, 0.0, 0.0, 0.46),
            outerRimWidthPt: 0.5,
            inactiveFill: SIMD4<Float>(0.075, 0.080, 0.094, 0.95),
            reduceTransparencyFill: SIMD4<Float>(0.065, 0.070, 0.082, 1.0),
            continuousCorners: true
        )
    }

    /// Ambient Floating Orb / Sky Capsule glass recipe, smoothly interpolatable at 120 Hz
    /// via `SurfaceMaterial.lerp(ambientOrbCapsule(isLight: false), ambientOrbCapsule(isLight: true), t:)`.
    public static func ambientOrbCapsule(isLight: Bool) -> SurfaceMaterial {
        if isLight {
            return SurfaceMaterial(
                blurRadiusPt: 22,
                saturation: 1.65,
                brightness: 0.05,
                refraction: 0.45,
                noiseGrain: 0.007,
                luminosityFill: SIMD4<Float>(1.0, 1.0, 1.0, 0.24),
                luminosityBlend: .plusLighter,
                tintFill: SIMD4<Float>(0.975, 0.978, 0.988, 0.36),
                tintBlend: .normal,
                innerRim: SIMD4<Float>(1.0, 1.0, 1.0, 0.88),
                innerRimWidthPt: 0.85,
                outerRim: SIMD4<Float>(0.08, 0.085, 0.10, 0.14),
                outerRimWidthPt: 0.5,
                inactiveFill: SIMD4<Float>(0.955, 0.958, 0.968, 0.95),
                reduceTransparencyFill: SIMD4<Float>(0.965, 0.968, 0.976, 1.0),
                continuousCorners: true
            )
        }
        return SurfaceMaterial(
            blurRadiusPt: 22,
            saturation: 1.60,
            brightness: -0.02,
            refraction: 0.45,
            noiseGrain: 0.009,
            luminosityFill: SIMD4<Float>(0.34, 0.36, 0.42, 0.15),
            luminosityBlend: .plusLighter,
            tintFill: SIMD4<Float>(0.058, 0.062, 0.076, 0.44),
            tintBlend: .normal,
            innerRim: SIMD4<Float>(1.0, 1.0, 1.0, 0.26),
            innerRimWidthPt: 0.85,
            outerRim: SIMD4<Float>(0.0, 0.0, 0.0, 0.46),
            outerRimWidthPt: 0.5,
            inactiveFill: SIMD4<Float>(0.070, 0.074, 0.088, 0.95),
            reduceTransparencyFill: SIMD4<Float>(0.060, 0.064, 0.078, 1.0),
            continuousCorners: true
        )
    }

    /// Resolves effective light/dark polarity for a floating desktop overlay when live
    /// `CABackdropLayer.tracksLuma` luminance polarity is available (`0` Screen Recording permissions).
    /// Falls back cleanly to `themeIsLight` when no backdrop sample has arrived or adaptation is disabled.
    @inline(__always)
    public static func resolveEffectiveLightMode(
        themeIsLight: Bool,
        backdropIsLight: Bool?,
        respectsBackdropLuma: Bool = true
    ) -> Bool {
        guard respectsBackdropLuma, let backdropIsLight else {
            return themeIsLight
        }
        return backdropIsLight
    }
}
