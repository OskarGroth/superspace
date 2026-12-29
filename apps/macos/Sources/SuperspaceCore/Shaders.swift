import Foundation

/// High-precision Metal Shading Language (MSL) pipeline source.
/// Compiled via `MTLDevice.makeLibrary(source:options:)` and also validated offline with `xcrun metal`.
///
/// Pipeline passes:
/// - Pass 0A: `contoursFragment` — Multi-style calm living atmospheric backdrop (Void, Aurora, Fold, Caustics, Horizon; dark & light parity, zero mouse parallax).
/// - Pass 0B: `artifactSceneFragment` — 4 live 120Hz animated GPU stress scenes (Vivid Prism, Stark White Studio, Obsidian Void, Quad Split)
///            rendered inside an exact Apple-continuous squircle SDF clipping rect (16pt -> 0pt morph).
/// - Pass 1/2: `kawaseDownFragment` & `kawaseUpFragment` — Multi-pass Dual-Kawase blur pyramid sampling the ACTUAL rendered Pass 0 framebuffer.
/// - Pass 2.5: `cloudMaskRegionVertex` / `cloudMaskRegionFragment` / `cloudMaskBlurFragment` / `contentCloudCompositeFragment` —
///   Unified Content-Column Mist (`1/8-res R8Unorm` unclipped rounded-region mask + wide isotropic Kawase cloud).
///            Renderer-level 1/8-res `R8Unorm` unified soft-cloud compositing blur strictly between Living Backdrop and foreground/foreign viewports.
/// - Pass 3A: `blitSceneFragment` — Crisp full-resolution presentation of Pass 0 scene texture.
/// - Pass 3B: `uiSurfaceFragment` — Unified SDF rounded-rect / squircle surface renderer supporting:
///            (mode 0) Solid/translucent chrome & hairlines
///            (mode 1) True Multi-Pass Sky Smoke & Liquid Glass (real blurred framebuffer sampling + adaptive luminance clamping + Fresnel specular rim + subtle refractive edge dispersion + micro-dither)
///            (mode 2) Living Glass Canvas Orb (unified 3D spherical projection, SDF morph engine across 12 states, 11 Superspace Companion emotes & live Snell refraction)
/// - Pass 3C: `textFragment` — Subpixel-crisp Retina CoreText glyph atlas quad renderer.
public enum MetalShaderSource {
    public static let source: String = #"""
#include <metal_stdlib>
using namespace metal;

// ============================================================================
// Shared Structs
// ============================================================================

struct FullscreenOut {
    float4 position [[position]];
    float2 uv;
};

struct ContoursUniforms {
    float2 resolution;
    float time;
    float lightMode;
    float pulse;
    float zoom;
    float pad0;
    float pad1;
    float4 bg;          // .rgb = base void/sky color; .a = backdrop style (<=1: Contours [default], 2: Void, 3: Aurora)
    float4 primary;     // .rgb = primary palette tone; .a = ribbon/atmosphere intensity (0.0..2.0, default 1.0)
    float4 secondary;   // .rgb = secondary palette tone; .a = unused (1.0)
    float4 accent;      // .rgb = accent/highlight tone; .a = unused (1.0)
};

struct ArtifactUniforms {
    float2 resolution;      // full framebuffer size in pixels
    float2 rectOrigin;      // artifact top-left in pixels
    float2 rectSize;        // artifact width/height in pixels
    float cornerRadius;     // squircle corner radius in pixels (16pt*scale -> 0)
    float time;
    float sceneMode;        // 0 = Vivid Prism, 1 = Stark White, 2 = Obsidian Void, 3 = Quad Stress
    float lightMode;
    float expansion;        // 0 = split tile, 1 = full-bleed
    float backingScale;
    float2 texSize;         // external IOSurface/MTLTexture dimensions in pixels (0 if procedural)
    float2 pad;
};

struct ArtifactVertexOut {
    float4 position [[position]];
    float2 pixelPos;        // pixel coordinates (top-left origin)
    float2 localUV;         // [0..1] across artifact rect
};

struct BlurUniforms {
    float2 texelSize;
    float offset;
    float pad;
    float2 maxUV;
};

struct UIPassUniforms {
    float2 resolution;
    float2 blurUVScale;
    float2 sceneUVScale;
    float2 blurMaxUV;
    float2 sceneMaxUV;
};

struct TextPassUniforms {
    float2 resolution;
    float isR8Page;         // 1.0 = .r8Unorm monochrome coverage in .r, 0.0 = .rgba8Unorm color/symbol page
    float vibrancyMode;     // 0.0 = standard, 1.0 = plusLighter, 2.0 = plusDarker (disables dark-mode gamma)
};

struct ScrollEdgePocketUniforms {
    float2 resolution;
    float2 uvScale;
    float2 boundsX;
    float cutoffPt;
    float maskSigmaPt;
    float backingScale;
    float intensity;
    float isLightMode;
    float topYPt;
    float edgeFeatherPx;
    float pad0;
    float4 tintColor;
};

struct CloudRegion {
    float4 rect;            // x, y, w, h in framebuffer pixels (top-left origin, unclipped)
    float4 params;          // x: cornerRadiusPx, y: opacity, z: 0, w: 0
};

struct CloudMaskRegionUniforms {
    float2 resolution;      // full framebuffer size in pixels
    float2 pad;
};

struct CloudMaskRegionOut {
    float4 position [[position]];
    float2 localPos;        // offset from region center in full-res pixels
    float2 halfSize;        // half width/height in full-res pixels
    float radius;           // corner radius in full-res pixels
    float opacity;          // region mist opacity 0..1
};

// Per-instance UI primitive (aligned to 16-byte boundaries)
struct UIInstance {
    float4 rect;            // x, y, w, h (top-left origin, in pixels)
    float4 clipRect;        // x, y, w, h (scissor/soft clip in pixels; w<=0 disables)
    float4 fillColor;       // rgba (base tint/solid color; mode 2: x=projA, y=packedEmote, z=headYaw, w=headPitch)
    float4 borderColor;     // rgba (rim/hairline color; mode 2: x=headRoll, y=blink[<0 auto], z=eyeGazeX, w=eyeGazeY)
    float4 params0;         // x: radius, y: borderWidth (mode 2: morph 0..1), z: mode (0=solid, 1=skyGlass, 2=livingOrb, 3=shadow), w: opacity
    float4 params1;         // x: lightMode, y: glassStrength (mode 1) or audioLevel (mode 2), z: time, w: projB (mode 2)
};

struct UIVertexOut {
    float4 position [[position]];
    float2 localPos;        // pixel offset relative to rect center
    float2 screenUV;        // [0..1] into framebuffer & blurTex
    float2 pixelPos;        // pixel coordinates (top-left origin)
    float2 invRes;          // 1.0 / resolution (exact pixel-to-UV conversion)
    float4 rect;
    float4 clipRect;
    float4 fillColor;
    float4 borderColor;
    float4 params0;
    float4 params1;
};

struct TextVertex {
    float2 pos;             // pixel position (top-left origin)
    float2 uv;              // atlas UV
    float4 color;           // premultiplied or straight RGBA
    float4 clipRect;        // x, y, w, h (w<=0 disables)
};

struct TextVertexOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
    float2 pixelPos;
    float4 clipRect;
};

// ============================================================================
// Common Math & SDF Helpers
// ============================================================================

inline float hash21(float2 p) {
    p = fract(p * float2(234.34, 435.345));
    p += dot(p, p + 34.23);
    return fract(p.x * p.y);
}

inline float2 hash22(float2 p) {
    float3 p3 = fract(float3(p.xyx) * float3(0.1031, 0.1030, 0.0973));
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.xx + p3.yz) * p3.zy);
}

inline float valueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

inline float fbm(float2 p) {
    const float2x2 rot = float2x2(float2(0.80, 0.60), float2(-0.60, 0.80));
    float v = 0.0;
    float amp = 0.52;
    for (int i = 0; i < 3; i++) {
        v += amp * valueNoise(p);
        p = rot * p * 2.08 + float2(17.1, 31.7);
        amp *= 0.48;
    }
    return v;
}

inline float fbm2(float2 p) {
    const float2x2 rot = float2x2(float2(0.80, 0.60), float2(-0.60, 0.80));
    float v = 0.54 * valueNoise(p);
    p = rot * p * 2.08 + float2(17.1, 31.7);
    v += 0.26 * valueNoise(p);
    return v;
}

inline float valueNoiseC2(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    // Quintic C2 interpolation prevents specular normal kinks on liquid-glass surfaces
    float2 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

inline float fbm3C2(float2 p) {
    const float2x2 rot = float2x2(float2(0.80, 0.60), float2(-0.60, 0.80));
    float v = 0.0;
    float amp = 0.52;
    for (int i = 0; i < 3; i++) {
        v += amp * valueNoiseC2(p);
        p = rot * p * 2.02 + float2(13.7, 29.3);
        amp *= 0.48;
    }
    return v;
}

// Apple-style continuous squircle / superellipse rounded-rectangle SDF.
// Smoothly degrades to a sharp rectangle as radius -> 0 with zero artifacts.
inline float sdSquircle(float2 p, float2 halfSize, float radius) {
    float r = clamp(radius, 0.0, min(halfSize.x, halfSize.y));
    if (r < 0.25) {
        float2 d = abs(p) - halfSize;
        return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0);
    }
    // Use continuous superellipse blend (p = 4.2 gives Apple-like G2 continuous corners)
    float2 inner = max(halfSize - float2(r), float2(0.0));
    float2 q = max(abs(p) - inner, float2(0.0));
    // Superellipse norm for corners vs classic rounded rect for pill radii
    float pillFactor = smoothstep(min(halfSize.x, halfSize.y) * 0.65, min(halfSize.x, halfSize.y) * 0.98, r);
    float n = mix(3.6, 2.0, pillFactor);
    float cornerDist = pow(pow(max(q.x, 1e-5), n) + pow(max(q.y, 1e-5), n), 1.0 / n);
    // Keep exact interior distance when inside
    float2 raw = abs(p) - halfSize;
    float outside = cornerDist - r;
    float inside = min(max(raw.x, raw.y), 0.0);
    return (q.x > 0.0 && q.y > 0.0) ? outside : (length(max(raw, 0.0)) + inside);
}

// Exact 100% analytical squircle / rounded-rect SDF returning float3(dist, normal.x, normal.y).
// Zero dfdx/dfdy 2x2 quad stair-stepping; C1-continuous outward normal across flat edges and corners.
inline float3 sdSquircleWithNormal(float2 p, float2 halfSize, float radius) {
    float2 s = float2(p.x >= 0.0 ? 1.0 : -1.0, p.y >= 0.0 ? 1.0 : -1.0);
    float2 ap = abs(p);
    float minH = min(halfSize.x, halfSize.y);
    float r = clamp(radius, 0.0, minH);

    if (r < 0.25) {
        float2 raw = ap - halfSize;
        float2 outsideVec = max(raw, 0.0);
        float outsideLen = length(outsideVec);
        float inside = min(max(raw.x, raw.y), 0.0);
        float dist = outsideLen + inside;
        float2 n;
        if (outsideLen > 1e-5) {
            n = (outsideVec / outsideLen) * s;
        } else {
            float k = smoothstep(-1.5, 1.5, raw.x - raw.y);
            n = normalize(mix(float2(0.0, s.y), float2(s.x, 0.0), k));
        }
        return float3(dist, n.x, n.y);
    }

    float2 inner = max(halfSize - float2(r), float2(0.0));
    float2 q = ap - inner;

    if (q.x > 0.0 && q.y > 0.0) {
        float pillFactor = smoothstep(minH * 0.65, minH * 0.98, r);
        float nExp = mix(3.6, 2.0, pillFactor);
        float qx = max(q.x, 1e-5);
        float qy = max(q.y, 1e-5);
        // Scale-invariant Lp norm & exact analytical gradient (zero fp32 overflow for any radius)
        float qScale = max(qx, qy);
        float2 qn = float2(qx, qy) / qScale;
        float cornerDist = qScale * pow(pow(qn.x, nExp) + pow(qn.y, nExp), 1.0 / nExp);
        float dist = cornerDist - r;
        float2 grad = float2(pow(qn.x, nExp - 1.0), pow(qn.y, nExp - 1.0));
        float gLen = max(length(grad), 1e-6);
        float2 n = (grad / gLen) * s;
        return float3(dist, n.x, n.y);
    }

    float2 raw = ap - halfSize;
    float dist = max(raw.x, raw.y);
    float2 n;
    if (q.x <= 0.0 && q.y > 0.0) {
        n = float2(0.0, s.y);
    } else if (q.y <= 0.0 && q.x > 0.0) {
        n = float2(s.x, 0.0);
    } else {
        float k = smoothstep(-2.0, 2.0, raw.x - raw.y);
        n = normalize(mix(float2(0.0, s.y), float2(s.x, 0.0), k));
    }
    return float3(dist, n.x, n.y);
}

inline float ignDither(float2 pixelPos) {
    return fract(52.9829189 * fract(dot(pixelPos, float2(0.06711056, 0.00583715))));
}

// ============================================================================
// Fullscreen Triangle Vertex Shader
// ============================================================================

vertex FullscreenOut fullscreenVertex(uint vid [[vertex_id]]) {
    FullscreenOut out;
    float2 pos = float2(
        float((vid & 1) << 2) - 1.0,
        float((vid & 2) << 1) - 1.0
    );
    out.position = float4(pos, 0.0, 1.0);
    // Metal texture UV: (0,0) top-left, (1,1) bottom-right
    out.uv = float2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);
    return out;
}

// ============================================================================
// Pass 0A — Multi-Style Living Atmospheric Backdrop (Zero Mouse Parallax)
// Style 1 (or <=1, default): Contours — 3D sculpted topographic glass ribbons
// Style 2: Void — Ultra-calm obsidian/alabaster atmospheric horizon gradient
// Style 3: Aurora — Slow sculptural volumetric silk aurora curtains
// Style 4: Fold — Sculpted liquid-obsidian / glazed-opal architectural drape
// Style 5: Caustics — Refracted frosted-glass skylight caustics
// Style 6: Horizon — Curved opalescent Fresnel meniscus & still liquid mirror
// ============================================================================

// Thin-film precious opal play-of-color (low-saturation architectural mineral iridescence).
// Cycles smoothly through pearl rose-peach, glacial opal aqua, and moonstone iris-lavender.
inline float3 opalIridescence(float phase) {
    float s0 = 0.5 + 0.5 * cos(phase);
    float s1 = 0.5 + 0.5 * cos(phase - 2.0943951);
    float s2 = 0.5 + 0.5 * cos(phase - 4.1887902);
    float3 rosePearl = float3(0.996, 0.888, 0.896);
    float3 aquaOpal  = float3(0.828, 0.962, 0.976);
    float3 irisPearl = float3(0.918, 0.892, 0.996);
    float wSum = max(s0 + s1 + s2, 0.001);
    return (rosePearl * s0 + aquaOpal * s1 + irisPearl * s2) / wSum;
}

// Preserves 100% pure studio obsidian/opal calibration when the default Obsidian
// palette is active (`hasPaletteTint <= 0.5`), while smoothly harmonizing with
// Twilight/Midnight/Dawn or any custom agent hex overrides (including achromatic or bg-only).
inline float3 applyBackdropPaletteTint(
    float3 col,
    float lightMode,
    float hasPaletteTint,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    if (hasPaletteTint <= 0.5) {
        return col;
    }
    float colLuma = dot(col, float3(0.299, 0.587, 0.114));
    float3 darkMid = mix(u_primary, u_secondary, 0.50);
    float3 darkHighlight = mix(darkMid, u_accent, clamp(colLuma * 2.4, 0.0, 1.0));
    float3 darkTarget = mix(u_bg, darkHighlight, clamp(colLuma * 3.0, 0.0, 1.0));
    float3 lightMid = mix(u_primary, u_secondary, 0.48);
    float3 lightHighlight = mix(u_bg, u_accent, clamp((colLuma - 0.80) * 4.5, 0.0, 1.0));
    float3 lightTarget = mix(lightMid, lightHighlight, clamp((colLuma - 0.72) * 3.4, 0.0, 1.0));
    float3 target = mix(darkTarget, lightTarget, lightMode);
    float amount = mix(0.48, 0.36, lightMode);
    return clamp(mix(col, target, amount), 0.0, 1.0);
}

// --- Style 4: Obsidian Fold helpers ---

inline float foldCrestY(float x, float t) {
    float drift = t * 0.052;
    float apex = 0.37 + 0.022 * sin(drift * 0.72);
    float dx = x - apex;
    float shoulderLeft = 0.375 + 0.042 * sin(x * 3.0 + drift * 0.75) + 0.018 * cos(x * 1.8 - drift * 0.45);
    float asymDx = dx < 0.0 ? dx * 2.85 : dx * 3.65;
    float peak = 0.155 * exp(-(asymDx * asymDx));
    float slopeRight = 0.295 * smoothstep(apex - 0.03, 0.96, x);
    float tailLift = 0.052 * smoothstep(0.68, 1.05, x) * (0.86 + 0.14 * sin(drift * 0.85 + 1.1));
    return shoulderLeft + peak - slopeRight + tailLift;
}

inline float backCrestY(float x, float t) {
    float drift = t * 0.040;
    float dx = (x - 0.76 - 0.025 * cos(drift * 0.6)) * 2.35;
    return 0.445
        + 0.072 * exp(-(dx * dx))
        - 0.115 * smoothstep(0.05, 0.65, 1.0 - x)
        + 0.016 * sin(x * 3.9 - drift);
}

inline float foldSurfaceHeight(float2 uv, float crestY, float t) {
    float depth = max(crestY - uv.y, 0.0);
    float convexBody = 0.22 * (1.0 - exp(-depth * 9.5)) + 0.12 * sqrt(depth + 0.0032);

    float drift = t * 0.058;
    float flowA = sin(uv.x * 4.2 + uv.y * 2.8 + drift * 0.85) * 0.36;
    float flowB = cos(uv.x * 2.6 - uv.y * 4.4 - drift * 0.68) * 0.34;

    float2 lobePos = (uv - float2(0.28 + 0.015 * sin(drift * 0.5), 0.275 + 0.01 * cos(drift * 0.4))) * float2(3.6, 5.2);
    float mainLobe = 0.145 * exp(-dot(lobePos, lobePos));

    float creaseCoord1 = (uv.y - (0.31 + (uv.x - 0.20) * 0.48 + 0.032 * sin(uv.x * 7.5 + drift))) * 18.5;
    float pinchedCrease1 = -0.048 * exp(-(creaseCoord1 * creaseCoord1)) * smoothstep(0.015, 0.14, depth) * (1.0 - smoothstep(0.12, 0.58, uv.x));

    float creaseCoord2 = (uv.y - (crestY - 0.055 - 0.024 * sin(uv.x * 6.2 - drift * 0.7))) * 22.0;
    float flankCrease = -0.036 * exp(-(creaseCoord2 * creaseCoord2)) * smoothstep(0.32, 0.68, uv.x) * smoothstep(0.01, 0.12, depth);

    float fluidWaves =
        0.046 * sin((uv.x * 6.4 + uv.y * 5.8 + flowA * 1.45) + drift * 0.8) * smoothstep(0.01, 0.22, depth)
        + 0.028 * cos((uv.x * 9.2 - uv.y * 5.2 + flowB * 1.55) - drift * 0.65) * smoothstep(0.02, 0.28, depth);

    float lowerArcY = 0.088 + 0.042 * sin(uv.x * 3.1 - 0.5 + drift * 0.55) + 0.018 * cos(uv.x * 5.4);
    float lowerDelta = (uv.y - lowerArcY) * 19.0;
    float lowerRibbon = 0.056 * exp(-(lowerDelta * lowerDelta));

    return convexBody + mainLobe + pinchedCrease1 + flankCrease + fluidWaves + lowerRibbon;
}

inline float3 sampleStudioSoftbox(float3 R, float lightMode, float breath) {
    float2 sbPos = R.xy - float2(-0.22, 0.28);
    float boxDist = length(sbPos * float2(1.55, 2.05));
    float primaryBox = pow(max(1.0 - smoothstep(0.10, 0.84, boxDist), 0.0), 1.45);
    float boxCore = 1.0 - smoothstep(0.04, 0.46, boxDist);

    float warmD = (R.y - 0.10 + R.x * 0.42) * 5.4;
    float warmStrip = exp(-(warmD * warmD)) * (1.0 - smoothstep(0.15, 0.76, boxDist));

    float rimD = (R.y - 0.52 - R.x * 0.24) * 8.5;
    float rimStrip = exp(-(rimD * rimD)) * smoothstep(-0.35, 0.65, R.x);

    float bounceD = (R.y + 0.28 - R.x * 0.14) * 8.2;
    float lowerBounce = exp(-(bounceD * bounceD));

    float3 darkCool = float3(0.36, 0.46, 0.59);
    float3 darkCore = float3(0.54, 0.62, 0.72);
    float3 darkWarm = float3(0.72, 0.62, 0.56);
    float3 darkRim  = float3(0.64, 0.72, 0.82);
    float3 darkEnv  = darkCool * (primaryBox * 0.72)
                    + darkCore * (boxCore * 0.24)
                    + darkWarm * (warmStrip * 0.30)
                    + darkRim  * (rimStrip * 0.48 + lowerBounce * 0.32);

    float3 lightBase = float3(0.825, 0.822, 0.825);
    float3 lightCool = float3(0.992, 0.995, 1.000);
    float3 lightWarm = float3(0.975, 0.946, 0.928);
    float3 lightEnv  = mix(lightBase, lightCool, clamp(primaryBox * 0.92 + boxCore * 0.35 + rimStrip * 0.62, 0.0, 1.0));
    lightEnv = mix(lightEnv, lightWarm, clamp(warmStrip * 0.55, 0.0, 0.55));
    lightEnv += float3(0.045, 0.048, 0.055) * lowerBounce;

    return mix(darkEnv * breath, lightEnv * (0.988 + 0.020 * (breath - 1.0)), lightMode);
}

inline float3 renderObsidianFold(
    float2 uv,
    float aspect,
    float resY,
    float t,
    float lightMode,
    float activePulse,
    float intensity
) {
    float breath = 1.0 + 0.035 * sin(t * 0.32) + activePulse * (0.12 * sin(t * 1.45) + 0.09);
    float strength = mix(0.68, 1.24, clamp(intensity * 0.5, 0.0, 1.0));

    float skyGrad = smoothstep(0.16, 1.0, uv.y);
    float2 domeDelta = (uv - float2(0.45, 0.74)) * float2(aspect * 0.54, 1.05);
    float studioDom = exp(-dot(domeDelta, domeDelta) * 1.18);

    float3 darkSky = mix(float3(0.056, 0.058, 0.066), float3(0.030, 0.031, 0.035), skyGrad);
    darkSky += float3(0.026, 0.029, 0.036) * studioDom * breath;

    float3 lightSky = mix(float3(0.876, 0.862, 0.850), float3(0.934, 0.928, 0.922), skyGrad);
    lightSky += float3(0.024, 0.022, 0.020) * studioDom;

    float3 col = mix(darkSky, lightSky, lightMode);

    float bCrest = backCrestY(uv.x, t);
    float bMask = 1.0 - smoothstep(-0.003, 0.005, uv.y - bCrest);
    if (bMask > 0.001) {
        float bDepth = max(bCrest - uv.y, 0.0);
        float bRim = exp(-bDepth * 52.0);
        float bGlow = exp(-bDepth * 10.5) * smoothstep(0.38, 0.96, uv.x);
        float3 darkBack = mix(float3(0.016, 0.018, 0.022), float3(0.044, 0.050, 0.060), bGlow)
                        + float3(0.16, 0.19, 0.24) * bRim * 0.52 * breath * strength;
        float3 lightBack = mix(float3(0.848, 0.838, 0.830), float3(0.916, 0.910, 0.905), bGlow)
                         + float3(0.092, 0.094, 0.098) * bRim;
        col = mix(col, mix(darkBack, lightBack, lightMode), bMask * 0.84);
    }

    float crestY = foldCrestY(uv.x, t);
    float signedDist = uv.y - crestY;
    float aaWidth = max(fwidth(signedDist) * 1.1, 1.6 / max(resY * 0.5, 420.0));
    float foldMask = 1.0 - smoothstep(-aaWidth, aaWidth, signedDist);

    float edgeHalo = exp(-pow(max(signedDist, 0.0) * 20.0, 1.45)) * (1.0 - foldMask);
    col += mix(float3(0.036, 0.042, 0.054), float3(-0.026, -0.025, -0.023), lightMode) * edgeHalo * 0.52;

    if (foldMask > 0.001) {
        float2 epsX = float2(0.0020, 0.0);
        float2 epsY = float2(0.0, 0.0020);
        float cR = foldCrestY(uv.x + epsX.x, t);
        float cL = foldCrestY(uv.x - epsX.x, t);

        float hR = foldSurfaceHeight(uv + epsX, cR, t);
        float hL = foldSurfaceHeight(uv - epsX, cL, t);
        float hU = foldSurfaceHeight(uv + epsY, crestY, t);
        float hD = foldSurfaceHeight(uv - epsY, crestY, t);

        float dhdx = (hR - hL) / (2.0 * epsX.x);
        float dhdy = (hU - hD) / (2.0 * epsY.y);
        float3 N = normalize(float3(-dhdx * 0.56, -dhdy * 0.56, 1.0));
        float3 V = normalize(float3(-(uv.x - 0.48) * 0.30, -(uv.y - 0.40) * 0.24, 1.0));
        float3 R = reflect(-V, N);

        float NdotV = clamp(dot(N, V), 0.0, 1.0);
        float fresnel = 0.055 + 0.945 * pow(max(1.0 - NdotV, 0.0), 3.8);

        float3 envSpec = sampleStudioSoftbox(R, lightMode, breath);

        float3 Lkey = normalize(float3(-0.38, 0.62, 0.68));
        float3 Hkey = normalize(Lkey + V);
        float NdotH = max(dot(N, Hkey), 0.0);
        float specBroad = pow(NdotH, 18.0);
        float specCrisp = pow(NdotH, 96.0);
        float diffWrap  = clamp(dot(N, Lkey) * 0.5 + 0.5, 0.0, 1.0);

        float depthFromCrest = max(crestY - uv.y, 0.0);
        float crestRim = exp(-depthFromCrest * 115.0) * (0.42 + 0.58 * smoothstep(0.04, 0.46, uv.x));
        float shoulderD = (depthFromCrest - 0.018) * 58.0;
        float crestShoulder = exp(-(shoulderD * shoulderD)) * 0.34;

        float3 darkCore = float3(0.004, 0.006, 0.010);
        float3 darkFold = darkCore
            + envSpec * (0.28 + 0.72 * fresnel) * 0.74 * strength
            + float3(0.26, 0.33, 0.44) * (specBroad * 0.22) * breath * strength
            + float3(0.68, 0.73, 0.80) * (specCrisp * 0.30 + crestRim * 0.48 + crestShoulder * 0.16) * breath * strength;
        darkFold = min(darkFold, float3(0.32, 0.36, 0.42));
        darkFold *= 0.82 + 0.18 * smoothstep(0.0, 0.20, uv.y);

        float3 opalValley = float3(0.762, 0.752, 0.746);
        float3 opalBody   = float3(0.892, 0.886, 0.880);
        float3 opalBlush  = float3(0.952, 0.924, 0.904);
        float3 lightFold  = mix(opalValley, opalBody, smoothstep(0.08, 0.92, diffWrap));
        float valleyAO = clamp(1.0 - N.z, 0.0, 1.0);
        lightFold = mix(lightFold, float3(0.775, 0.782, 0.796), valleyAO * 0.42);
        lightFold = mix(lightFold, opalBlush, smoothstep(0.20, 0.80, specBroad) * 0.46);
        lightFold = mix(lightFold, envSpec, 0.32 + 0.56 * fresnel);
        // Whisper-delicate glazed-opal Fresnel iridescence along grazing shoulders & crest
        float3 foldOpal = opalIridescence(uv.x * 2.4 + R.y * 1.8 + t * 0.03);
        lightFold = mix(lightFold, foldOpal, clamp((fresnel * 0.22 + crestShoulder * 0.28) * strength, 0.0, 0.30));
        lightFold += float3(0.14, 0.145, 0.155) * (specCrisp * 0.72 + crestRim * 0.85 + crestShoulder * 0.28);
        lightFold = clamp(lightFold, float3(0.755), float3(0.996));

        float3 foldCol = mix(darkFold, lightFold, lightMode);
        col = mix(col, foldCol, foldMask);
    }

    float vig = 1.0 - smoothstep(0.62, 1.56, length((uv - 0.5) * float2(aspect * 0.68, 1.0)));
    col = mix(col * mix(0.84, 0.96, lightMode), col, 0.78 + 0.22 * vig);
    return col;
}

// --- Style 5: Caustic Veil helpers ---

inline float causticArcFromWarp(float2 p, float2 w, float t, float seed) {
    float drift = t * 0.045;
    float2 q = p + w * 0.58;

    float phaseA = q.x * 3.4 + 0.65 * sin(q.y * 1.65 + drift * 0.72 + seed) + 0.32 * (q.y * q.y);
    float phaseB = q.x * 2.2 - q.y * 0.85 + 0.58 * cos(q.y * 2.15 - drift * 0.56 - seed);
    float phaseC = q.x * 4.6 + q.y * 0.55 + 0.42 * sin(q.y * 2.4 + q.x * 1.1 + drift * 0.48);

    float dA = fract(phaseA * 0.52) - 0.5;
    float sA = dA < 0.0 ? dA * 14.5 : dA * 4.6;
    float arcA = exp(-(sA * sA));

    float dB = fract(phaseB * 0.48 + 0.28) - 0.5;
    float sB = dB < 0.0 ? dB * 12.0 : dB * 4.0;
    float arcB = exp(-(sB * sB));

    float dC = fract(phaseC * 0.42 + 0.61) - 0.5;
    float sC = dC < 0.0 ? dC * 16.0 : dC * 5.2;
    float arcC = exp(-(sC * sC));

    return arcA * 0.38 + arcB * 0.32 + arcC * 0.16 + (arcA * arcB) * 0.92 + (arcA * arcC) * 0.45;
}

inline float3 renderCausticVeil(
    float2 uv,
    float aspect,
    float t,
    float lightMode,
    float activePulse,
    float intensity
) {
    float2 p = (uv - 0.5) * float2(aspect, 1.0);
    float breath = 1.0 + 0.038 * sin(t * 0.30) + activePulse * (0.14 * sin(t * 1.35) + 0.10);
    float strength = mix(0.65, 1.30, clamp(intensity * 0.5, 0.0, 1.0));

    const float2x2 tilt = float2x2(float2(0.86, -0.51), float2(0.51, 0.86));
    float2 tp = tilt * p;

    float bCoreD = (tp.x - 0.12) * 1.15;
    float beamCore = exp(-(bCoreD * bCoreD)) * smoothstep(-0.72, 0.62, uv.y * 0.72 + uv.x * 0.44);
    float wWashD = (tp.x + 0.04) * 0.72;
    float wideWash = exp(-(wWashD * wWashD)) * smoothstep(-0.85, 0.55, uv.y * 0.65 + uv.x * 0.35);
    float windowMask = clamp(0.18 * wideWash + 0.82 * beamCore, 0.0, 1.0);

    float2 rqVec = (uv - float2(0.38, 0.50)) * float2(1.85, 1.55);
    float readingQuiet = 1.0 - 0.34 * exp(-dot(rqVec, rqVec));

    // Share low-frequency domain warp across the 3 close dispersion taps (3x cheaper GPU evaluation)
    float drift = t * 0.045;
    float seed = 1.3;
    float2 sharedWarp = float2(
        fbm3C2(tp * 1.15 + float2(drift * 0.30 + seed, -drift * 0.22)),
        fbm3C2(tp * 1.05 + float2(-drift * 0.24, drift * 0.26 + seed * 1.7))
    ) - 0.5;

    float disp = 0.011;
    float cCool = causticArcFromWarp(tp + float2(-disp, disp * 0.4), sharedWarp, t, seed);
    float cMid  = causticArcFromWarp(tp, sharedWarp, t, seed);
    float cWarm = causticArcFromWarp(tp + float2(disp, -disp * 0.4), sharedWarp, t, seed);

    float wallGrad = smoothstep(0.0, 1.0, uv.y * 0.68 + uv.x * 0.32);
    float2 cpVec = (uv - float2(0.78, 0.88)) * float2(aspect * 0.55, 0.95);
    float cornerPool = exp(-dot(cpVec, cpVec) * 1.55);

    float3 darkWall = mix(float3(0.026, 0.028, 0.032), float3(0.050, 0.054, 0.062), wallGrad);
    darkWall += float3(0.032, 0.038, 0.048) * cornerPool * breath;

    float3 darkCaustic = float3(
        cWarm * 0.112 + cMid * 0.048,
        cMid  * 0.162,
        cCool * 0.132 + cMid * 0.060
    ) * (0.22 + 0.78 * windowMask) * readingQuiet * breath * strength;
    float3 darkCol = darkWall + darkCaustic;

    float3 lightShadow = float3(0.822, 0.816, 0.810);
    float3 lightWall   = mix(float3(0.844, 0.838, 0.830), float3(0.886, 0.880, 0.873), wallGrad);
    lightWall = mix(lightShadow, lightWall, 0.55 + 0.45 * wideWash);
    float trough = clamp(1.0 - cMid * 1.4, 0.0, 1.0) * windowMask * readingQuiet;
    lightWall -= float3(0.024, 0.023, 0.021) * trough;

    float3 lightCaustic = float3(
        cWarm * 0.088 + cMid * 0.046,
        cMid  * 0.130,
        cCool * 0.082 + cMid * 0.042
    ) * (0.20 + 0.80 * windowMask) * readingQuiet * breath * strength;
    float3 lightCol = lightWall + lightCaustic + float3(0.026, 0.024, 0.020) * cornerPool;
    lightCol = clamp(lightCol, float3(0.79), float3(0.994));

    float3 col = mix(darkCol, lightCol, lightMode);
    float vig = 1.0 - smoothstep(0.60, 1.54, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));
    col = mix(col * mix(0.84, 0.96, lightMode), col, 0.80 + 0.20 * vig);
    return col;
}

// --- Style 6: Opal Horizon (Curved Opalescent Fresnel Meniscus & Still Liquid Mirror) ---

inline float3 renderOpalHorizon(
    float2 uv,
    float aspect,
    float t,
    float lightMode,
    float activePulse,
    float intensity
) {
    float drift = t * 0.045;
    float breath = 1.0 + 0.038 * sin(t * 0.28) + activePulse * (0.14 * sin(t * 1.4) + 0.11);
    float strength = mix(0.68, 1.28, clamp(intensity * 0.5, 0.0, 1.0));

    float xC = (uv.x - 0.5) * aspect;
    float sway = 0.007 * sin(drift + xC * 0.75);
    float horizonY = 0.288 - 0.064 * (xC * xC) + sway;
    float dy = uv.y - horizonY;

    float2 domeVec = float2(xC * 0.70, (uv.y - horizonY - 0.045) * 1.72);
    float domeGlow = exp(-dot(domeVec, domeVec) * 2.25) * breath;
    float2 wideVec = float2(xC * 0.44, (uv.y - horizonY) * 1.08);
    float wideDome = exp(-dot(wideVec, wideVec) * 1.25);

    float aaDy = max(fwidth(dy) * 1.15, 0.0020);
    float aboveMask = smoothstep(-aaDy, aaDy * 1.25, dy);

    float mcD = dy * 110.0;
    float meniscusCore = exp(-(mcD * mcD)) * exp(-(xC * xC) * 0.48);
    float mwD = (dy - 0.0040) * 58.0;
    float meniscusWarm = exp(-(mwD * mwD)) * exp(-(xC * xC) * 0.72);
    float mCoolD = (dy + 0.0052) * 54.0;
    float meniscusCool = exp(-(mCoolD * mCoolD)) * exp(-(xC * xC) * 0.65);
    float meniscusHalo = exp(-pow(max(dy, 0.0) * 13.5, 1.35)) * exp(-(xC * xC) * 0.36);

    float planeDepth = max(-dy, 0.0);
    float perspZ = 1.0 / (planeDepth + 0.058);
    float ripple = sin(perspZ * 1.05 - t * 0.22 + sin(xC * 1.6 + drift) * 0.55) * 0.5 + 0.5;
    float rippleFine = cos(perspZ * 2.15 + xC * 2.0 - t * 0.16) * 0.5 + 0.5;
    float mirrorShimmer = (0.68 * ripple + 0.32 * rippleFine) * exp(-planeDepth * 4.8) * exp(-(xC * xC) * 0.58);
    float grazingFresnel = exp(-planeDepth * 14.5);

    // Thin-film precious opal dispersion phase shifting smoothly along the curved meniscus & mirror
    float opalPhase = xC * 2.25 + sin(xC * 1.15 - drift * 0.65) * 0.85 + drift * 0.42;
    float3 opalSkyPrism = opalIridescence(opalPhase);
    float3 opalMirrorPrism = opalIridescence(opalPhase + 1.25 + planeDepth * 5.6 + ripple * 0.45);
    // Chromatic offset for Dark Obsidian black-opal gleam (centered around neutral 1.0)
    float3 darkOpalTint = mix(float3(0.42, 0.48, 0.56), opalSkyPrism * 0.62, 0.58);

    // Dark Obsidian: deep volcanic void + black-opal Fresnel meniscus + glossy obsidian mirror
    float3 darkSky = mix(float3(0.040, 0.042, 0.049), float3(0.024, 0.025, 0.029), smoothstep(0.0, 0.66, max(dy, 0.0)));
    darkSky += float3(0.056, 0.062, 0.074) * wideDome * 0.72 * strength;
    darkSky += mix(float3(0.118, 0.125, 0.140), opalSkyPrism * 0.145, 0.38) * domeGlow * 0.58 * strength;
    darkSky += mix(float3(0.17, 0.18, 0.21), opalSkyPrism * 0.21, 0.48) * meniscusHalo * 0.54 * breath * strength;

    float3 darkPlane = mix(float3(0.012, 0.014, 0.018), float3(0.036, 0.041, 0.050), grazingFresnel);
    darkPlane += mix(float3(0.105, 0.116, 0.136), opalMirrorPrism * 0.145, 0.46) * mirrorShimmer * 0.68 * breath * strength;
    darkPlane += float3(0.070, 0.058, 0.054) * exp(-planeDepth * 8.5) * exp(-(xC * xC) * 1.05) * breath;

    float3 darkCol = mix(darkPlane, darkSky, aboveMask);
    darkCol += darkOpalTint * meniscusCore * 0.68 * breath * strength;
    darkCol += float3(0.24, 0.17, 0.16) * meniscusWarm * 0.34 * breath * strength;
    darkCol += float3(0.12, 0.20, 0.24) * meniscusCool * 0.26 * breath * strength;
    // Soft filmic shoulder keeps Dark Obsidian meniscus luminous without blowing out white UI text
    float3 darkCap = float3(0.44, 0.48, 0.54);
    darkCol = darkCap * (1.0 - exp(-max(darkCol, float3(0.0)) / darkCap));

    // Light Opal: luminous translucent Australian white opal sky + iridescent thin-film meniscus + mother-of-pearl mirror
    float3 lightSky = mix(float3(0.944, 0.940, 0.946), float3(0.902, 0.901, 0.910), smoothstep(0.0, 0.72, max(dy, 0.0)));
    // Soft opalescent play-of-color blooming gently along the curved horizon dome (keeps upper canvas serene!)
    float opalDomeMask = clamp((wideDome * 0.42 + meniscusHalo * 0.68) * strength, 0.0, 0.76);
    lightSky = mix(lightSky, opalSkyPrism, opalDomeMask);
    // Luminous backlit milk-opal apex glow
    lightSky = mix(lightSky, float3(0.994, 0.990, 0.992), clamp(domeGlow * 0.52, 0.0, 0.62));

    // Below the horizon: translucent milky-opal mirror plane with shifting pearlescent aqua/rose/iris ripples
    float3 lightPlane = mix(float3(0.844, 0.842, 0.858), float3(0.904, 0.902, 0.914), grazingFresnel);
    float mirrorOpalAmt = clamp((grazingFresnel * 0.42 + mirrorShimmer * 0.76) * breath * strength, 0.0, 0.86);
    lightPlane = mix(lightPlane, opalMirrorPrism, mirrorOpalAmt);
    lightPlane = mix(lightPlane, float3(0.992, 0.990, 0.994), clamp(mirrorShimmer * 0.44 * breath, 0.0, 0.52));
    // Crisp architectural moonstone shadow crease just beneath the curved opal lip
    float underLipShadow = exp(-planeDepth * 38.0) * smoothstep(0.0, 0.007, planeDepth);
    lightPlane -= float3(0.052, 0.046, 0.036) * underLipShadow * exp(-(xC * xC) * 0.42);

    float3 lightCol = mix(lightPlane, lightSky, aboveMask);
    // Thin-film chromatic glass prism flanking the backlit white meniscus arc
    lightCol = mix(lightCol, float3(0.998, 0.875, 0.865), clamp(meniscusWarm * 0.66 * breath * strength, 0.0, 0.72));
    lightCol = mix(lightCol, float3(0.805, 0.952, 0.978), clamp(meniscusCool * 0.62 * breath * strength, 0.0, 0.68));
    lightCol = mix(lightCol, float3(1.0, 0.999, 0.997), clamp(meniscusCore * 0.96 * breath, 0.0, 0.98));
    lightCol = clamp(lightCol, float3(0.79), float3(0.997));

    float3 col = mix(darkCol, lightCol, lightMode);
    float vig = 1.0 - smoothstep(0.62, 1.56, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));
    col = mix(col * mix(0.84, 0.965, lightMode), col, 0.80 + 0.20 * vig);
    return col;
}

inline float3 shadeVoidDark(
    float2 uv,
    float aspect,
    float t,
    float primaryGlow,
    float secondaryGlow,
    float vertGrad,
    float glowStrength,
    float hasPaletteTint,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float lipD = uv.y * 3.1;
    float horizonLip = exp(-(lipD * lipD));
    float vignette = 1.0 - smoothstep(0.45, 1.50, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));

    if (hasPaletteTint <= 0.5) {
        // Default Dark Obsidian: volcanic jet glass with cool studio steel-slate bloom + whisper warm pearl lip
        float3 darkCol = mix(float3(0.036, 0.039, 0.047), float3(0.017, 0.019, 0.024), vertGrad);
        float opalPhase = (uv.x - 0.5) * aspect * 1.45 + t * 0.14;
        float3 obsidianCool = mix(float3(0.072, 0.088, 0.114), opalIridescence(opalPhase) * 0.115, 0.28);
        float3 obsidianMist = mix(float3(0.050, 0.054, 0.072), opalIridescence(opalPhase + 1.8) * 0.088, 0.25);
        darkCol += obsidianCool * (primaryGlow * 0.68 * glowStrength);
        darkCol += obsidianMist * (secondaryGlow * 0.52 * glowStrength);
        darkCol += float3(0.118, 0.094, 0.086) * (horizonLip * primaryGlow * 0.42 * glowStrength);
        return mix(float3(0.012, 0.013, 0.016), darkCol, 0.76 + 0.24 * vignette);
    }

    float3 darkCol = mix(u_bg * 1.18, u_bg * 0.66, vertGrad);
    darkCol += u_primary * (primaryGlow * 0.42 * glowStrength);
    darkCol += u_secondary * (secondaryGlow * 0.24 * glowStrength);
    darkCol += u_accent * (horizonLip * primaryGlow * 0.14 * glowStrength);
    return mix(u_bg * 0.52, darkCol, 0.76 + 0.24 * vignette);
}

inline float3 shadeVoidLight(
    float2 uv,
    float aspect,
    float t,
    float primaryGlow,
    float secondaryGlow,
    float vertGrad,
    float glowStrength,
    float hasPaletteTint,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float vignette = 1.0 - smoothstep(0.48, 1.52, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));

    if (hasPaletteTint <= 0.5) {
        // Default Light Opal: serene warm alabaster slab kissed by subtle pearlescent opal play-of-color
        float xC = (uv.x - 0.5) * aspect;
        float opalPhase = xC * 1.75 + uv.y * 1.05 + t * 0.12;
        float3 opalPrimary = opalIridescence(opalPhase);
        float3 opalSecondary = opalIridescence(opalPhase + 2.15);

        float3 lightCol = mix(float3(0.942, 0.936, 0.942), float3(0.892, 0.894, 0.908), vertGrad);
        lightCol = mix(lightCol, opalSecondary, clamp(secondaryGlow * 0.48 * glowStrength, 0.0, 0.54));
        lightCol = mix(lightCol, opalPrimary, clamp(primaryGlow * 0.58 * glowStrength, 0.0, 0.64));
        lightCol = mix(lightCol, float3(0.996, 0.994, 0.996), clamp(primaryGlow * 0.30 * glowStrength, 0.0, 0.36));
        lightCol = mix(float3(0.874, 0.876, 0.892), lightCol, 0.85 + 0.15 * vignette);
        return clamp(lightCol, float3(0.83), float3(0.997));
    }

    float3 lightBase = mix(mix(u_bg, u_accent, 0.42), u_bg, vertGrad);
    float3 lightCol = mix(lightBase, mix(u_bg, u_primary, 0.48), clamp((0.32 * vertGrad + secondaryGlow * 0.24) * glowStrength, 0.0, 0.46));
    lightCol = mix(lightCol, u_secondary, clamp(secondaryGlow * 0.22 * glowStrength, 0.0, 0.30));
    float3 lightHighlight = mix(u_accent, float3(0.992, 0.995, 1.0), 0.48);
    lightCol = mix(lightCol, lightHighlight, clamp(primaryGlow * 0.48 * glowStrength, 0.0, 0.62));
    return mix(mix(u_bg, u_primary, 0.16), lightCol, 0.86 + 0.14 * vignette);
}

inline float3 shadeAuroraDark(
    float2 uv,
    float aspect,
    float t,
    float curtain1,
    float curtain2,
    float curtain3,
    float curtainIntensity,
    float hasPaletteTint,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float mistD = (uv.y - 0.08) * 2.4;
    float horizonMist = exp(-(mistD * mistD));
    float vignette = 1.0 - smoothstep(0.52, 1.52, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));

    if (hasPaletteTint <= 0.5) {
        // Default Dark Obsidian: volcanic obsidian sky + sculpted black-opal silk curtains
        float xC = (uv.x - 0.5) * aspect;
        float opalPhase = xC * 1.85 + uv.y * 1.10 + t * 0.16;
        float3 prismA = opalIridescence(opalPhase);
        float3 prismB = opalIridescence(opalPhase + 2.05);

        float3 darkCol = mix(float3(0.034, 0.037, 0.044), float3(0.016, 0.018, 0.023), smoothstep(0.0, 1.0, uv.y));
        darkCol += float3(0.044, 0.052, 0.066) * (horizonMist * 0.34);

        // Cool volcanic steel-aqua silk + moonstone silver-violet silk + warm champagne-rose crest sheen
        float3 c1Col = mix(float3(0.125, 0.195, 0.265), prismA * 0.28, 0.48);
        float3 c2Col = mix(float3(0.145, 0.128, 0.220), prismB * 0.26, 0.48);
        float3 c3Col = mix(float3(0.285, 0.210, 0.195), prismA * 0.32, 0.32);

        darkCol += c1Col * (curtain1 * 0.78 * curtainIntensity);
        darkCol += c2Col * (curtain2 * 0.70 * curtainIntensity);
        darkCol += c3Col * (curtain3 * 0.52 * curtainIntensity);
        // Soft filmic shoulder keeps Dark Obsidian aurora velvet and high-contrast for white UI text
        float3 darkCap = float3(0.40, 0.44, 0.50);
        darkCol = darkCap * (1.0 - exp(-max(darkCol, float3(0.0)) / darkCap));
        return mix(float3(0.011, 0.012, 0.016), darkCol, 0.76 + 0.24 * vignette);
    }

    float3 darkCol = mix(u_bg * 1.15, u_bg * 0.58, smoothstep(0.0, 1.0, uv.y));
    darkCol += mix(u_primary, u_secondary, 0.50) * (horizonMist * 0.22);

    // Restrained Ex Machina / obsidian glacier silk tones — zero garish neon saturation
    float3 c1Col = mix(u_primary * 1.32, u_accent * 1.08, 0.24);
    float3 c2Col = mix(u_secondary * 1.35, u_primary * 1.12, 0.32);
    float3 c3Col = mix(u_accent * 1.28, float3(0.76, 0.84, 0.94), 0.18);

    darkCol += c1Col * (curtain1 * 0.62 * curtainIntensity);
    darkCol += c2Col * (curtain2 * 0.54 * curtainIntensity);
    darkCol += c3Col * (curtain3 * 0.36 * curtainIntensity);
    float3 darkCap = float3(0.42, 0.44, 0.48);
    darkCol = darkCap * (1.0 - exp(-max(darkCol, float3(0.0)) / darkCap));

    return mix(u_bg * 0.50, darkCol, 0.76 + 0.24 * vignette);
}

inline float3 shadeAuroraLight(
    float2 uv,
    float aspect,
    float t,
    float curtain1,
    float curtain2,
    float curtain3,
    float curtainIntensity,
    float hasPaletteTint,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float vignette = 1.0 - smoothstep(0.54, 1.54, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));

    if (hasPaletteTint <= 0.5) {
        // Default Light Opal: sculpted alabaster-opal sky + luminous translucent white-opal silk curtains
        float xC = (uv.x - 0.5) * aspect;
        float opalPhase = xC * 2.05 + uv.y * 1.25 + t * 0.16;
        float3 prismA = opalIridescence(opalPhase);
        float3 prismB = opalIridescence(opalPhase + 2.15);

        float3 lightCol = mix(float3(0.934, 0.928, 0.936), float3(0.862, 0.868, 0.888), smoothstep(0.0, 1.0, uv.y));
        float3 lCurtain1 = mix(float3(0.758, 0.912, 0.954), prismA, 0.42);
        float3 lCurtain2 = mix(float3(0.954, 0.828, 0.878), prismB, 0.42);
        float3 lHighlight = float3(0.998, 0.995, 0.997);

        lightCol = mix(lightCol, lCurtain1, clamp(curtain1 * 0.74 * curtainIntensity, 0.0, 0.82));
        lightCol = mix(lightCol, lCurtain2, clamp(curtain2 * 0.68 * curtainIntensity, 0.0, 0.76));
        lightCol = mix(lightCol, lHighlight, clamp((curtain3 * 0.64 + curtain1 * curtain2 * 0.42) * curtainIntensity, 0.0, 0.74));
        lightCol = mix(float3(0.866, 0.868, 0.884), lightCol, 0.86 + 0.14 * vignette);
        return clamp(lightCol, float3(0.80), float3(0.997));
    }

    float3 lightCol = mix(mix(u_bg, u_accent, 0.38), mix(u_bg, u_primary, 0.16), smoothstep(0.0, 1.0, uv.y));
    float3 lCurtain1 = mix(u_primary, u_bg, 0.26);
    float3 lCurtain2 = mix(u_secondary, u_primary, 0.35);
    float3 lHighlight = mix(u_accent, float3(1.0, 0.996, 0.992), 0.52);

    lightCol = mix(lightCol, lCurtain1, clamp(curtain1 * 0.44 * curtainIntensity, 0.0, 0.56));
    lightCol = mix(lightCol, lCurtain2, clamp(curtain2 * 0.38 * curtainIntensity, 0.0, 0.50));
    lightCol = mix(lightCol, lHighlight, clamp((curtain3 * 0.52 + curtain1 * curtain2 * 0.35) * curtainIntensity, 0.0, 0.68));

    return mix(mix(u_bg, u_primary, 0.14), lightCol, 0.88 + 0.12 * vignette);
}

fragment float4 contoursFragment(
    FullscreenOut in [[stage_in]],
    constant ContoursUniforms &u [[buffer(0)]]
) {
    float2 frag = in.position.xy;
    // Match WebGL Y-up uv convention from SpatialAtmosphere.tsx so lighting & horizon match 1:1
    float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
    float aspect = u.resolution.x / max(u.resolution.y, 1.0);
    float2 p = (uv - 0.5) * float2(aspect, 1.0) * u.zoom;
    float t = u.time;

    // Uniform-encoded backdrop parameters (100% ABI-compatible with existing ContoursUniformsGPU):
    // - u.bg.a: style selector (2/default = Void, 3 = Aurora, 4 = Fold, 5 = Caustics, 6 = Horizon)
    // - u.primary.a: ribbon / atmosphere intensity (0.0..2.0, default 1.0)
    int style = int(round(u.bg.a));
    float ribbonStrength = clamp(u.primary.a, 0.0, 2.0);
    // Normalize live working pulse (0.25 idle -> 0.0, 0.85 working -> 1.0) & restore real-time seconds
    float activePulse = clamp((u.pulse - 0.25) / 0.60, 0.0, 1.0);
    float livingTime = t * 4.5454545;

    float3 u_bg = u.bg.rgb;
    float3 u_primary = u.primary.rgb;
    float3 u_secondary = u.secondary.rgb;
    float3 u_accent = u.accent.rgb;

    float3 col;

    if (style == 3) {
        // Style 3: Aurora — Slow sculptural volumetric silk aurora curtains
        float2 flow1 = float2(p.x * 0.85 + t * 0.045, p.y * 0.55 - t * 0.025);
        float warpA = fbm(flow1 * 1.15) - 0.5;
        float warpB = fbm2(float2(p.x * 1.35 - t * 0.035 + warpA * 0.9, p.y * 0.80 + t * 0.02)) - 0.5;

        float crest1 = 0.65 + sin(p.x * 1.45 + t * 0.14) * 0.085 + warpA * 0.18;
        float d1 = uv.y - crest1;
        float s1 = d1 < 0.0 ? d1 * 7.5 : d1 * 2.9;
        float fold1 = 0.55 + 0.45 * fbm2(float2(p.x * 2.2 + warpA * 1.5 + t * 0.055, uv.y * 1.3 - t * 0.025));
        float curtain1 = exp(-(s1 * s1)) * fold1;

        float crest2 = 0.53 + cos(p.x * 1.85 - t * 0.11 + 0.8) * 0.095 + warpB * 0.21;
        float d2 = uv.y - crest2;
        float s2 = d2 < 0.0 ? d2 * 6.8 : d2 * 2.6;
        float fold2 = 0.52 + 0.48 * fbm2(float2(p.x * 2.6 - warpB * 1.4 - t * 0.048, uv.y * 1.5 + t * 0.02));
        float curtain2 = exp(-(s2 * s2)) * fold2;

        float crest3 = 0.43 + sin(p.x * 2.35 + t * 0.09 + 2.1) * 0.075 + (warpA - warpB) * 0.14;
        float d3 = uv.y - crest3;
        float s3 = d3 < 0.0 ? d3 * 9.2 : d3 * 3.8;
        float shimmer3 = 0.55 + 0.45 * (0.5 + 0.5 * sin(p.x * 2.9 + warpA * 2.8 + t * 0.18));
        float curtain3 = exp(-(s3 * s3)) * shimmer3;

        float breath = 1.0 + 0.05 * sin(t * 0.35) + u.pulse * (0.10 * sin(t * 1.5) + 0.08);
        float horizEnv = 0.72 + 0.28 * exp(-p.x * p.x * 0.45);
        float env = horizEnv * breath;
        curtain1 *= env;
        curtain2 *= env;
        curtain3 *= env;

        if (u.lightMode <= 0.001) {
            col = shadeAuroraDark(uv, aspect, t, curtain1, curtain2, curtain3, ribbonStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
        } else if (u.lightMode >= 0.999) {
            col = shadeAuroraLight(uv, aspect, t, curtain1, curtain2, curtain3, ribbonStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
        } else {
            float3 darkCol = shadeAuroraDark(uv, aspect, t, curtain1, curtain2, curtain3, ribbonStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
            float3 lightCol = shadeAuroraLight(uv, aspect, t, curtain1, curtain2, curtain3, ribbonStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
            col = mix(darkCol, lightCol, u.lightMode);
        }
    } else if (style == 4) {
        // Style 4: Obsidian Fold — Sculpted liquid-obsidian / glazed-opal architectural drape
        float zoomScale = clamp(u.zoom / 1.55, 0.45, 2.0);
        float2 zUv = (uv - 0.5) * zoomScale + 0.5;
        col = renderObsidianFold(zUv, aspect, u.resolution.y, livingTime, u.lightMode, activePulse, ribbonStrength);
        col = applyBackdropPaletteTint(col, u.lightMode, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
    } else if (style == 5) {
        // Style 5: Caustic Veil — Refracted frosted-glass skylight caustics
        float zoomScale = clamp(u.zoom / 1.55, 0.45, 2.0);
        float2 zUv = (uv - 0.5) * zoomScale + 0.5;
        col = renderCausticVeil(zUv, aspect, livingTime, u.lightMode, activePulse, ribbonStrength);
        col = applyBackdropPaletteTint(col, u.lightMode, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
    } else if (style == 6) {
        // Style 6: Opal Horizon — Curved opalescent Fresnel meniscus & still liquid mirror
        float zoomScale = clamp(u.zoom / 1.55, 0.45, 2.0);
        float2 zUv = (uv - 0.5) * zoomScale + 0.5;
        col = renderOpalHorizon(zUv, aspect, livingTime, u.lightMode, activePulse, ribbonStrength);
        col = applyBackdropPaletteTint(col, u.lightMode, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
    } else {
        // Style 2 (default): Void — Ultra-calm minimal obsidian / alabaster horizon atmosphere
        float glowStrength = mix(0.65, 1.35, clamp(ribbonStrength * 0.5, 0.0, 1.0));
        float breath = 1.0 + 0.045 * sin(t * 0.28) + u.pulse * (0.08 * sin(t * 1.4) + 0.06);
        float2 driftA = float2(sin(t * 0.07) * 0.09, cos(t * 0.05) * 0.035);
        float2 driftB = float2(cos(t * 0.06 + 1.4) * 0.11, sin(t * 0.045 + 0.8) * 0.045);

        float2 dPrimary = (uv - float2(0.50, 0.14) - driftA) * float2(aspect * 0.58, 1.15);
        float primaryGlow = exp(-dot(dPrimary, dPrimary) * 1.65) * breath;

        float2 dSecondary = (uv - float2(0.64, 0.78) - driftB) * float2(aspect * 0.52, 1.05);
        float secondaryGlow = exp(-dot(dSecondary, dSecondary) * 1.45) * (0.92 + 0.08 * cos(t * 0.21));

        float vertGrad = smoothstep(0.0, 1.0, uv.y);

        if (u.lightMode <= 0.001) {
            col = shadeVoidDark(uv, aspect, t, primaryGlow, secondaryGlow, vertGrad, glowStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
        } else if (u.lightMode >= 0.999) {
            col = shadeVoidLight(uv, aspect, t, primaryGlow, secondaryGlow, vertGrad, glowStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
        } else {
            float3 darkCol = shadeVoidDark(uv, aspect, t, primaryGlow, secondaryGlow, vertGrad, glowStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
            float3 lightCol = shadeVoidLight(uv, aspect, t, primaryGlow, secondaryGlow, vertGrad, glowStrength, u.secondary.a, u_bg, u_primary, u_secondary, u_accent);
            col = mix(darkCol, lightCol, u.lightMode);
        }
    }

    col += (ignDither(frag) - 0.5) * (1.2 / 255.0);
    return float4(clamp(col, 0.0, 1.0), 1.0);
}

// ============================================================================
// Pass 0B — Interactive Artifact Tile GPU Stress Scenes (Squircle-Clipped)
// ============================================================================

inline float3 renderVividScene(float2 p, float t) {
    // Rich moving prismatic silk + saturated chromatic waves (zero stretching, isotropic `p`)
    float2 q = p;
    float w1 = sin(q.x * 3.1 + t * 1.15 + cos(q.y * 2.4 - t * 0.85)) * 0.5 + 0.5;
    float w2 = cos(q.y * 2.8 - t * 0.95 + sin(q.x * 2.2 + t * 0.72)) * 0.5 + 0.5;
    float w3 = sin((q.x + q.y) * 3.8 - t * 1.45) * 0.5 + 0.5;

    float3 magenta = float3(0.96, 0.16, 0.56);
    float3 cyan    = float3(0.05, 0.82, 0.94);
    float3 gold    = float3(1.00, 0.68, 0.12);
    float3 indigo  = float3(0.24, 0.14, 0.78);

    float3 col = mix(indigo, magenta, smoothstep(0.15, 0.85, w1));
    col = mix(col, cyan, smoothstep(0.22, 0.88, w2) * 0.78);
    col = mix(col, gold, pow(w3, 2.2) * 0.68);

    // High-contrast crisp geometric rings & moving optical bars to prove real blur motion
    float r = length(p - float2(sin(t * 0.65) * 0.32, cos(t * 0.52) * 0.18));
    float ring = 1.0 - smoothstep(0.008, 0.018, abs(fract(r * 3.2 - t * 0.35) - 0.5) * 0.32);
    col = mix(col, float3(1.0, 0.98, 0.92), ring * 0.45);

    // Subtle crisp architectural grid
    float2 g = abs(fract(p * 4.0 + float2(t * 0.12, 0.0) - 0.5) - 0.5) / max(fwidth(p * 4.0), float2(0.001));
    float gridLine = 1.0 - min(min(g.x, g.y), 1.0);
    col += float3(1.0) * gridLine * 0.16;

    // Bright moving specular bar crossing bottom center (directly behind the Sky capsule!)
    float beam = exp(-pow((p.y + 0.34) - sin(p.x * 2.4 + t * 1.2) * 0.12, 2.0) * 65.0);
    col = mix(col, float3(1.0, 0.95, 0.80), beam * 0.72);
    return clamp(col, 0.0, 1.0);
}

inline float3 renderWhiteScene(float2 p, float t) {
    // Stark pure white studio canvas (#FFFFFF) with crisp geometric editorial accents & moving strips
    float3 col = float3(0.992, 0.994, 0.998);

    // Soft paper grid
    float2 g = abs(fract(p * 5.0 - 0.5) - 0.5) / max(fwidth(p * 5.0), float2(0.001));
    float gridLine = 1.0 - min(min(g.x, g.y), 1.0);
    col = mix(col, float3(0.86, 0.89, 0.94), gridLine * 0.55);

    // Crisp editorial dark-ink and cobalt moving blocks across bottom & center
    float2 c1 = float2(sin(t * 0.7) * 0.42, -0.26 + cos(t * 0.5) * 0.08);
    float d1 = length(p - c1) - 0.16;
    col = mix(col, float3(0.06, 0.08, 0.12), 1.0 - smoothstep(-0.004, 0.004, d1));

    float2 c2 = float2(cos(t * 0.55) * 0.36, 0.16 + sin(t * 0.6) * 0.12);
    float d2 = length(p - c2) - 0.13;
    col = mix(col, float3(0.14, 0.46, 0.98), 1.0 - smoothstep(-0.004, 0.004, d2));

    // Horizontal warm coral sweep across the lower Sky capsule zone to show blur over pure white
    float sweepX = sin(t * 0.85) * 0.35;
    float2 boxP = abs(p - float2(sweepX, -0.36)) - float2(0.24, 0.055);
    float boxD = length(max(boxP, 0.0)) + min(max(boxP.x, boxP.y), 0.0);
    col = mix(col, float3(0.96, 0.32, 0.24), (1.0 - smoothstep(-0.004, 0.004, boxD)) * 0.88);

    // Pure #FFFFFF highlight band right behind center
    float whiteBand = smoothstep(0.18, 0.02, abs(p.y + 0.18));
    col = mix(col, float3(1.0, 1.0, 1.0), whiteBand * 0.55);
    return col;
}

inline float3 renderDarkScene(float2 p, float t) {
    // Pure obsidian void (#030408) with subtle moving warm amber & glacier-blue orbital beacons
    float3 col = float3(0.012, 0.016, 0.028);

    // Fine orbital rings
    float r = length(p);
    float rings = 1.0 - smoothstep(0.003, 0.009, abs(fract(r * 3.5) - 0.5) * 0.28);
    col += float3(0.12, 0.18, 0.28) * rings * smoothstep(0.95, 0.15, r) * 0.55;

    // Crosshair axes
    float axis = 1.0 - smoothstep(0.001, 0.004, min(abs(p.x), abs(p.y)));
    col += float3(0.14, 0.18, 0.26) * axis * 0.22;

    // Moving glacier beacon
    float2 b1 = float2(cos(t * 0.62) * 0.38, sin(t * 0.48) * 0.24);
    col += float3(0.18, 0.56, 0.96) * exp(-dot(p - b1, p - b1) * 14.0) * 0.65;

    // Moving warm amber beacon sweeping through the Sky overlay region
    float2 b2 = float2(sin(t * 0.74) * 0.34, -0.32 + cos(t * 0.55) * 0.09);
    col += float3(0.98, 0.62, 0.16) * exp(-dot(p - b2, p - b2) * 18.0) * 0.72;

    // Crisp micro-dots
    float2 cell = fract(p * 8.0) - 0.5;
    float dotMask = 1.0 - smoothstep(0.03, 0.06, length(cell));
    col += float3(0.25, 0.32, 0.45) * dotMask * 0.16;
    return clamp(col, 0.0, 1.0);
}

inline float3 renderQuadStressScene(float2 p, float t) {
    // Four simultaneous extremes straddling the Sky capsule center:
    // Top-Left: Stark White | Top-Right: Vivid Prism
    // Bottom-Left: Pure White with moving ink bars | Bottom-Right: Pure Black with neon rings
    float splitX = sin(t * 0.45) * 0.08;
    float splitY = -0.18;
    if (p.y > splitY) {
        return (p.x < splitX) ? renderWhiteScene(p + float2(0.25, -0.15), t)
                              : renderVividScene(p - float2(0.25, 0.15), t);
    } else {
        if (p.x < splitX) {
            // Pure stark white + sweeping cyan/magenta stripes directly under left half of Sky capsule
            float stripe = smoothstep(0.35, 0.65, sin(p.x * 24.0 + t * 2.4) * 0.5 + 0.5);
            return mix(float3(1.0, 1.0, 1.0), float3(0.92, 0.95, 1.0), stripe * 0.45);
        } else {
            return renderDarkScene(p - float2(0.22, -0.22), t);
        }
    }
}

// Tight 6-vertex quad covering ONLY the artifact rect (+2px AA margin) so split mode avoids
// shading millions of discarded pixels outside the tile!
vertex ArtifactVertexOut artifactVertex(
    uint vid [[vertex_id]],
    constant ArtifactUniforms &u [[buffer(0)]]
) {
    float2 corner;
    switch (vid) {
        case 0: corner = float2(0.0, 0.0); break;
        case 1: corner = float2(1.0, 0.0); break;
        case 2: corner = float2(0.0, 1.0); break;
        case 3: corner = float2(1.0, 0.0); break;
        case 4: corner = float2(1.0, 1.0); break;
        default: corner = float2(0.0, 1.0); break;
    }
    float pad = 2.0;
    float2 origin = u.rectOrigin - float2(pad);
    float2 size = u.rectSize + float2(pad * 2.0);
    float2 px = origin + corner * size;
    float2 ndc = float2(
        (px.x / max(u.resolution.x, 1.0)) * 2.0 - 1.0,
        1.0 - (px.y / max(u.resolution.y, 1.0)) * 2.0
    );
    ArtifactVertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.pixelPos = px;
    out.localUV = (px - u.rectOrigin) / max(u.rectSize, float2(1.0));
    return out;
}

fragment float4 artifactSceneFragment(
    ArtifactVertexOut in [[stage_in]],
    constant ArtifactUniforms &u [[buffer(0)]]
) {
    float2 pixelPos = in.pixelPos;
    float2 center = u.rectOrigin + u.rectSize * 0.5;
    float2 halfSize = u.rectSize * 0.5;
    float2 local = pixelPos - center;

    // True continuous Apple squircle SDF clipping (morphs smoothly from 16pt -> 0pt)
    float d = sdSquircle(local, halfSize, u.cornerRadius);
    float aa = max(fwidth(d), 0.75);
    float mask = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    if (mask <= 0.001) {
        discard_fragment();
    }

    // Zero-stretch isotropic coordinates anchored to the full window's short dimension
    // so pinching from split tile -> fullscreen NEVER stretches or squashes geometry!
    float refDim = max(min(u.resolution.x, u.resolution.y), 1.0);
    float2 isoP = (pixelPos - center) / refDim;
    isoP.y = -isoP.y; // Y-up for scene math

    int mode = int(round(u.sceneMode));
    float3 sceneCol;
    if (mode == 6) {
        // Calm flat obsidian / Nordic daylight surface while an OSR web artifact paints its first frame
        sceneCol = mix(float3(0.055, 0.057, 0.064), float3(0.955, 0.960, 0.972), u.lightMode);
    } else if (mode == 1) {
        sceneCol = renderWhiteScene(isoP, u.time);
    } else if (mode == 2) {
        sceneCol = renderDarkScene(isoP, u.time);
    } else if (mode == 3) {
        sceneCol = renderQuadStressScene(isoP, u.time);
    } else {
        sceneCol = renderVividScene(isoP, u.time);
    }

    // Subtle bounded-viewport crisp inner rim (fades out cleanly as expansion -> 1.0 full-bleed)
    float rimFade = 1.0 - smoothstep(0.72, 0.98, u.expansion);
    if (rimFade > 0.001) {
        float rimWidth = 1.0 * u.backingScale;
        float rimBand = (1.0 - smoothstep(0.0, rimWidth, abs(d))) * rimFade;
        float3 rimColor = mix(float3(1.0, 1.0, 1.0), float3(0.08, 0.12, 0.20), u.lightMode);
        sceneCol = mix(sceneCol, rimColor, rimBand * 0.18);
    }

    sceneCol += (ignDither(pixelPos) - 0.5) * (1.2 / 255.0);
    return float4(sceneCol, mask);
}

// Pass 0C — Zero-Copy External IOSurface/MTLTexture Artifact Compositor (Chromium OSR Web Content)
// Renders real live HTML/CSS/JS pixels directly into Pass 0 inside the Apple squircle SDF so
// Pass 1/2 Kawase blur & Pass 3 Sky Smoke refract and luminance-clamp REAL web content!
fragment float4 artifactTextureFragment(
    ArtifactVertexOut in [[stage_in]],
    texture2d<float> webTex [[texture(0)]],
    constant ArtifactUniforms &u [[buffer(0)]]
) {
    float2 pixelPos = in.pixelPos;
    float2 center = u.rectOrigin + u.rectSize * 0.5;
    float2 halfSize = u.rectSize * 0.5;
    float2 local = pixelPos - center;

    float d = sdSquircle(local, halfSize, u.cornerRadius);
    float aa = max(fwidth(d), 0.75);
    float mask = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    if (mask <= 0.001) {
        discard_fragment();
    }

    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 sampleUV = in.localUV;
    bool outsideContain = false;
    float edgeFeather = 1.0;
    if (u.texSize.x > 1.0 && u.texSize.y > 1.0) {
        if (u.sceneMode < 4.5) {
            // Live OSR web & macOS app surfaces: exact aspect-preserving contain across any DPR (1x or 2x),
            // filling 100% edge-to-edge when settled. During 120Hz pinch transitions when aspect ratios differ,
            // never smear edge pixels with clamp_to_edge — fill outside [0,1] with a clean 4-corner trimmed-mean
            // background matte so comets/asteroids/cards near the edge never streak horizontally or vertically.
            float fitScale = min(u.rectSize.x / u.texSize.x, u.rectSize.y / u.texSize.y);
            float2 drawnSize = u.texSize * fitScale;
            float2 relPx = pixelPos - u.rectOrigin;
            float2 originOffset = (u.rectSize - drawnSize) * 0.5;
            sampleUV = (relPx - originOffset) / max(drawnSize, float2(1.0));
            float2 distOutsidePx = max(float2(0.0), max(originOffset - relPx, relPx - (originOffset + drawnSize)));
            float outPx = max(distOutsidePx.x, distOutsidePx.y);
            if (outPx > 0.0) {
                outsideContain = true;
                edgeFeather = 1.0 - smoothstep(0.0, 2.0, outPx);
            }
        } else {
            // Inline chat images & thumbnails: aspect-fill inside rounded frame
            float rectAspect = u.rectSize.x / max(u.rectSize.y, 1.0);
            float texAspect = u.texSize.x / max(u.texSize.y, 1.0);
            if (rectAspect > texAspect) {
                float scaleY = texAspect / rectAspect;
                sampleUV.y = in.localUV.y * scaleY;
            } else {
                float scaleX = rectAspect / texAspect;
                sampleUV.x = in.localUV.x * scaleX;
            }
        }
    }
    float4 texSample = webTex.sample(s, clamp(sampleUV, float2(0.0), float2(1.0)));
    if (outsideContain) {
        // 4-corner trimmed mean (drops brightest + darkest corner outlier, averages middle 2) -> exact page bg, zero edge streaks!
        float3 c00 = webTex.sample(s, float2(0.006, 0.006)).rgb;
        float3 c10 = webTex.sample(s, float2(0.994, 0.006)).rgb;
        float3 c01 = webTex.sample(s, float2(0.006, 0.994)).rgb;
        float3 c11 = webTex.sample(s, float2(0.994, 0.994)).rgb;
        float3 cMin = min(min(c00, c10), min(c01, c11));
        float3 cMax = max(max(c00, c10), max(c01, c11));
        float3 matteBg = (c00 + c10 + c01 + c11 - cMin - cMax) * 0.5;
        texSample.rgb = mix(matteBg, texSample.rgb, edgeFeather);
    }

    // Mode 5+: Inline chat image & attachment thumbnail quads (premultiplied BGRA8, opacity in pad.x, no web rim)
    if (u.sceneMode > 4.5) {
        float imgOpacity = clamp(u.pad.x, 0.0, 1.0);
        float alpha = mask * texSample.a * imgOpacity;
        if (alpha <= 0.001) {
            discard_fragment();
        }
        float3 straightRGB = (texSample.a > 0.001) ? clamp(texSample.rgb / texSample.a, 0.0, 1.0) : texSample.rgb;
        return float4(straightRGB, alpha);
    }

    float3 sceneCol = texSample.rgb;

    // Subtle bounded-viewport crisp inner rim (fades out cleanly as expansion -> 1.0 full-bleed)
    float rimFade = 1.0 - smoothstep(0.72, 0.98, u.expansion);
    if (rimFade > 0.001) {
        float rimWidth = 1.0 * u.backingScale;
        float rimBand = (1.0 - smoothstep(0.0, rimWidth, abs(d))) * rimFade;
        float3 rimColor = mix(float3(1.0, 1.0, 1.0), float3(0.08, 0.12, 0.20), u.lightMode);
        sceneCol = mix(sceneCol, rimColor, rimBand * 0.20);
    }

    return float4(sceneCol, mask);
}

// ============================================================================
// Pass 1 & 2 — Dual-Filter Kawase Blur Pyramid (Samples Actual Rendered Scene)
// ============================================================================

fragment float4 kawaseDownFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 maxUV = max(u.maxUV, float2(0.001));
    float2 uv = clamp(in.uv, float2(0.0), maxUV);
    float2 hp = u.texelSize * u.offset;
    float4 sum = srcTex.sample(s, uv) * 4.0;
    sum += srcTex.sample(s, clamp(uv - hp, float2(0.0), maxUV));
    sum += srcTex.sample(s, clamp(uv + hp, float2(0.0), maxUV));
    sum += srcTex.sample(s, clamp(uv + float2(hp.x, -hp.y), float2(0.0), maxUV));
    sum += srcTex.sample(s, clamp(uv - float2(hp.x, -hp.y), float2(0.0), maxUV));
    return sum * 0.125;
}

fragment float4 kawaseUpFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 maxUV = max(u.maxUV, float2(0.001));
    float2 uv = clamp(in.uv, float2(0.0), maxUV);
    float2 hp = u.texelSize * u.offset;
    float4 sum = float4(0.0);
    sum += srcTex.sample(s, clamp(uv + float2(-hp.x * 2.0, 0.0), float2(0.0), maxUV));
    sum += srcTex.sample(s, clamp(uv + float2(-hp.x, hp.y), float2(0.0), maxUV)) * 2.0;
    sum += srcTex.sample(s, clamp(uv + float2(0.0, hp.y * 2.0), float2(0.0), maxUV));
    sum += srcTex.sample(s, clamp(uv + float2(hp.x, hp.y), float2(0.0), maxUV)) * 2.0;
    sum += srcTex.sample(s, clamp(uv + float2(hp.x * 2.0, 0.0), float2(0.0), maxUV));
    sum += srcTex.sample(s, clamp(uv + float2(hp.x, -hp.y), float2(0.0), maxUV)) * 2.0;
    sum += srcTex.sample(s, clamp(uv + float2(0.0, -hp.y * 2.0), float2(0.0), maxUV));
    sum += srcTex.sample(s, clamp(uv + float2(-hp.x, -hp.y), float2(0.0), maxUV)) * 2.0;
    return sum / 12.0;
}

// Bitwise IEEE-754 finite sanitizer immune to fast-math optimizations (ZeroKit v0.3.0+ invariant).
inline float4 zkSanitize4(float4 v, float4 fallback = float4(0.0, 0.0, 0.0, 1.0)) {
    bool4 finiteMask = (as_type<uint4>(v) & uint4(0x7F800000u)) != uint4(0x7F800000u);
    return select(fallback, v, finiteMask);
}

// 4-tap bilinear 4x4 box-average downsample from full-res sceneTex into 0.25x .rgba16Float mip 0.
// Sanitizes non-finite float16 values per sample and output so NaN/Inf can never poison downstream mips.
fragment float4 appleBlurCopyFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 lo = u.texelSize * 0.5;
    float2 hi = max(u.maxUV - u.texelSize * 0.5, lo);
    float2 d = u.texelSize;
    float4 s0 = zkSanitize4(srcTex.sample(s, clamp(in.uv + float2(-d.x, -d.y), lo, hi)));
    float4 s1 = zkSanitize4(srcTex.sample(s, clamp(in.uv + float2( d.x, -d.y), lo, hi)));
    float4 s2 = zkSanitize4(srcTex.sample(s, clamp(in.uv + float2(-d.x,  d.y), lo, hi)));
    float4 s3 = zkSanitize4(srcTex.sample(s, clamp(in.uv + float2( d.x,  d.y), lo, hi)));
    return zkSanitize4(0.25 * (s0 + s1 + s2 + s3));
}

// 13-tap Gaussian mipmap downsample kernel (calibrated to macOS Liquid Glass 6-mip .rgba16Float pyramid).
fragment float4 appleBlurDownsampleFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 lo = u.texelSize * 0.5;
    float2 hi = max(u.maxUV - u.texelSize * 0.5, lo);
    float2 uv = in.uv;
    float2 o1 = u.texelSize * 1.960085;
    float2 o2 = u.texelSize * 3.920676;

    float4 sum = zkSanitize4(srcTex.sample(s, clamp(uv, lo, hi))) * 0.105497;
    sum += (
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(-o1.x, 0.0), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2( o1.x, 0.0), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(0.0, -o1.y), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(0.0,  o1.y), lo, hi)))
    ) * 0.090186;
    sum += (
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(-o1.x, -o1.y), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2( o1.x, -o1.y), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(-o1.x,  o1.y), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2( o1.x,  o1.y), lo, hi)))
    ) * 0.077098;
    sum += (
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(-o2.x, 0.0), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2( o2.x, 0.0), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(0.0, -o2.y), lo, hi))) +
        zkSanitize4(srcTex.sample(s, clamp(uv + float2(0.0,  o2.y), lo, hi)))
    ) * 0.056341;
    return zkSanitize4(sum);
}

// High-precision Abramowitz & Stegun 7.1.26 complementary error function (|err| < 1.5e-7).
inline float approxErfc(float x) {
    float ax = abs(x);
    float t = 1.0 / (1.0 + 0.3275911 * ax);
    float poly = t * (0.254829592 + t * (-0.284496736 + t * (1.421413741 + t * (-1.453152027 + t * 1.061405429))));
    float erfcPos = poly * exp(-ax * ax);
    return x >= 0.0 ? erfcPos : (2.0 - erfcPos);
}

// Converts logical point blur radius to continuous LOD on the 0.25x 6-mip Gaussian pyramid,
// normalized across 1x, 2x, and 3x backing scales (`0.40 * backing` == `0.80` at 2x Retina).
inline float appleBlurRadiusToLod(float rPt, float backingScale = 2.0) {
    float r = rPt * (0.40 * max(backingScale, 1.0));
    float eff = (r < 2.0) ? (r * 0.5 + 1.0) : r;
    return max(0.0, log2(max(eff, 1e-6)));
}

// Soft analytical erfc top scroll-edge optical blur pocket (macOS 26/27 NSScrollPocket optics),
// preserving Dark Obsidian / Light Opal atmospheric quiet with IGN micro-dither.
fragment float4 scrollEdgePocketFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> glassMipTex [[texture(0)]],
    texture2d<float> sceneTex [[texture(1)]],
    constant ScrollEdgePocketUniforms &u [[buffer(0)]]
) {
    (void)sceneTex;
    float2 px = in.uv * u.resolution;
    if (px.x < u.boundsX.x || px.x > u.boundsX.y) {
        discard_fragment();
    }
    float hMask = 1.0;
    if (u.edgeFeatherPx > 0.5) {
        float feather = max(0.5, min(u.edgeFeatherPx, max(1.0, (u.boundsX.y - u.boundsX.x) * 0.5)));
        if (u.boundsX.x > 0.5) {
            hMask *= smoothstep(u.boundsX.x, u.boundsX.x + feather, px.x);
        }
        if (u.boundsX.y < u.resolution.x - 0.5) {
            hMask *= 1.0 - smoothstep(u.boundsX.y - feather, u.boundsX.y, px.x);
        }
        if (hMask <= 0.002) {
            discard_fragment();
        }
    }
    float backing = max(u.backingScale, 1.0);
    float yPt = px.y / backing;
    if (yPt < u.topYPt) {
        discard_fragment();
    }
    float localYPt = yPt - u.topYPt;
    float z = (localYPt - u.cutoffPt) / (1.41421356 * max(u.maskSigmaPt, 1.0));
    float pocketMask = 0.5 * approxErfc(z) * hMask;
    if (pocketMask <= 0.002) {
        discard_fragment();
    }

    float blurAlpha = clamp(1.25 * pocketMask - 0.25, 0.0, 1.0) * u.intensity;

    constexpr sampler sMip(mag_filter::linear, min_filter::linear, mip_filter::linear, address::clamp_to_edge);
    float2 ht = 0.5 / float2(float(max(1u, glassMipTex.get_width())), float(max(1u, glassMipTex.get_height())));
    float2 uv = clamp(in.uv * u.uvScale, ht, max(u.uvScale - ht, ht));
    float lod8 = appleBlurRadiusToLod(4.4, backing);
    float lod20 = appleBlurRadiusToLod(8.8, backing);
    float3 blur8 = glassMipTex.sample(sMip, uv, level(lod8)).rgb;
    float3 blur20 = glassMipTex.sample(sMip, uv, level(lod20)).rgb;
    float3 blurredRGB = mix(blur8, blur20, 0.35 * blurAlpha);

    float luma = dot(blur20, float3(0.2126, 0.7152, 0.0722));
    // Strictly ascending smoothstep edges (MSL defines reversed edge0 >= edge1 as UB).
    float adaptiveBoost = u.isLightMode > 0.5
        ? (1.0 - smoothstep(0.15, 0.68, luma)) * 0.22
        : smoothstep(0.32, 0.85, luma) * 0.24;
    float scrimAlpha = clamp(u.tintColor.a + adaptiveBoost, 0.0, 0.88) * pocketMask * u.intensity;

    float outAlpha = scrimAlpha + blurAlpha * (1.0 - scrimAlpha);
    if (outAlpha <= 0.002) {
        discard_fragment();
    }
    float3 outRGB = (scrimAlpha * u.tintColor.rgb + (1.0 - scrimAlpha) * blurAlpha * blurredRGB) / max(outAlpha, 1e-4);
    outRGB = saturate(outRGB + (ignDither(px) - 0.5) / 255.0);
    return float4(outRGB, saturate(outAlpha));
}

// ============================================================================
// Pass 2.5 — Unified Content-Column Mist Compositing Blur (`R8Unorm`)
// ============================================================================

vertex CloudMaskRegionOut cloudMaskRegionVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device CloudRegion *regions [[buffer(0)]],
    constant CloudMaskRegionUniforms &u [[buffer(1)]]
) {
    CloudMaskRegionOut out;
    CloudRegion r = regions[iid];
    float opacity = clamp(r.params.y, 0.0, 1.0);
    if (opacity <= 0.01 || r.rect.z <= 1.0 || r.rect.w <= 1.0) {
        out.position = float4(-2.0, -2.0, 0.0, 1.0);
        out.localPos = float2(0.0);
        out.halfSize = float2(1.0);
        out.radius = 0.0;
        out.opacity = 0.0;
        return out;
    }

    float2 pMin = r.rect.xy;
    float2 pMax = r.rect.xy + r.rect.zw;
    float2 center = (pMin + pMax) * 0.5;
    float2 halfSize = r.rect.zw * 0.5;

    float2 px;
    switch (vid) {
        case 0: px = float2(pMin.x, pMin.y); break;
        case 1: px = float2(pMax.x, pMin.y); break;
        case 2: px = float2(pMin.x, pMax.y); break;
        case 3: px = float2(pMax.x, pMin.y); break;
        case 4: px = float2(pMax.x, pMax.y); break;
        default: px = float2(pMin.x, pMax.y); break;
    }

    float2 ndc = float2(
        (px.x / max(u.resolution.x, 1.0)) * 2.0 - 1.0,
        1.0 - (px.y / max(u.resolution.y, 1.0)) * 2.0
    );
    out.position = float4(ndc, 0.0, 1.0);
    out.localPos = px - center;
    out.halfSize = halfSize;
    out.radius = min(r.params.x, min(halfSize.x, halfSize.y));
    out.opacity = opacity;
    return out;
}

fragment float cloudMaskRegionFragment(
    CloudMaskRegionOut in [[stage_in]]
) {
    float d = sdSquircle(in.localPos, in.halfSize, in.radius);
    float cov = smoothstep(4.0, -4.0, d) * in.opacity;
    return cov;
}

fragment float cloudMaskBlurFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 uv = in.uv;
    float2 o = u.texelSize * u.offset;
    float sum = srcTex.sample(s, uv).r * 4.0;
    sum += srcTex.sample(s, uv + float2( o.x,  o.y)).r * 2.0;
    sum += srcTex.sample(s, uv + float2(-o.x,  o.y)).r * 2.0;
    sum += srcTex.sample(s, uv + float2( o.x, -o.y)).r * 2.0;
    sum += srcTex.sample(s, uv + float2(-o.x, -o.y)).r * 2.0;
    sum += srcTex.sample(s, uv + float2( o.x * 1.414, 0.0)).r;
    sum += srcTex.sample(s, uv + float2(-o.x * 1.414, 0.0)).r;
    sum += srcTex.sample(s, uv + float2(0.0,  o.y * 1.414)).r;
    sum += srcTex.sample(s, uv + float2(0.0, -o.y * 1.414)).r;
    return sum * (1.0 / 16.0);
}

fragment float4 contentCloudCompositeFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> blurTex [[texture(0)]],
    texture2d<float> maskTex [[texture(1)]],
    constant float &cloudOpacity [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 uv = in.uv;
    float maskVal = maskTex.sample(s, uv).r;
    // Wide, velvety atmospheric mist falloff (zero sharp rectangle edges or stair-steps)
    float alpha = smoothstep(0.02, 0.78, maskVal) * clamp(cloudOpacity, 0.0, 1.0);
    if (alpha <= 0.002) discard_fragment();

    float2 dUV = float2(0.0028, 0.0044);
    float3 col = blurTex.sample(s, uv).rgb * 0.36;
    col += blurTex.sample(s, uv + float2( dUV.x,  dUV.y)).rgb * 0.16;
    col += blurTex.sample(s, uv + float2(-dUV.x,  dUV.y)).rgb * 0.16;
    col += blurTex.sample(s, uv + float2( dUV.x, -dUV.y)).rgb * 0.16;
    col += blurTex.sample(s, uv + float2(-dUV.x, -dUV.y)).rgb * 0.16;
    col += (ignDither(in.position.xy) - 0.5) * (1.2 / 255.0);
    return float4(clamp(col, 0.0, 1.0), alpha);
}

// ============================================================================
// Pass 3A — Crisp Full-Res Scene Blit
// ============================================================================

fragment float4 blitSceneFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> sceneTex [[texture(0)]],
    constant float &blitAlpha [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 c = sceneTex.sample(s, in.uv);
    return float4(c.rgb, c.a * clamp(blitAlpha, 0.0, 1.0));
}

// ============================================================================
// Living Glass Canvas — Unified 3D Spherical SDF Morph Engine (Mode 2)
// ============================================================================

inline float orbBell(float x) {
    return exp(-x * x);
}

inline float orbPwr(float x, float p) {
    return pow(max(x, 0.0), p);
}

inline float orbProfile(float d, float w) {
    float t = saturate(d / w);
    return 1.0 - sqrt(max(0.0, t * (2.0 - t)));
}

inline float2 orbRot2(float a, float2 v) {
    float c = cos(a);
    float s = sin(a);
    return float2(c * v.x + s * v.y, -s * v.x + c * v.y);
}

inline float orbSdArc(float2 p, float rad, float aperture, float thickness) {
    p.x = abs(p.x);
    float2 sc = float2(sin(aperture), cos(aperture));
    float d = (sc.y * p.x > sc.x * p.y) ? length(p - sc * rad) : abs(length(p) - rad);
    return d - thickness;
}

inline float orbSmax(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0) / k;
    return max(a, b) + h * h * k * 0.25;
}

inline float orbSmin(float a, float b, float k) {
    float h = max(k - abs(a - b), 0.0) / k;
    return min(a, b) - h * h * k * 0.25;
}

inline float orbSdCapsuleBox(float2 p, float2 b, float r) {
    float2 d = abs(p) - (b - float2(r));
    return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - r;
}

// Exact Euclidean 4-point sparkle star SDF (`r`: tip reach, `rf`: waist ratio, `roundR`: soft liquid-glass tip rounding)
inline float orbSdStar4(float2 p, float r, float rf, float roundR) {
    p = abs(p);
    if (p.y > p.x) p = p.yx;
    float2 A = float2(r, 0.0);
    float2 B = float2(0.70710678, 0.70710678) * (r * rf);
    float2 ba = B - A;
    float2 pa = p - A;
    float h = clamp(dot(pa, ba) / dot(ba, ba), 0.0, 1.0);
    float2 closest = pa - ba * h;
    float s = (pa.x * ba.y - pa.y * ba.x) >= 0.0 ? 1.0 : -1.0;
    return s * length(closest) - roundR;
}

// Exact Euclidean heart SDF (Inigo Quilez) for pure luminous `Love` eyes
inline float orbSdHeart(float2 p, float scale) {
    p = p / max(scale, 0.01);
    p.y += 0.52;
    p.x = abs(p.x);
    if (p.y + p.x > 1.0) {
        float2 q = p - float2(0.25, 0.75);
        return (length(q) - 0.35355339) * scale;
    }
    float2 q1 = p - float2(0.0, 1.0);
    float2 q2 = p - 0.5 * max(p.x + p.y, 0.0);
    float s = (p.x - p.y) >= 0.0 ? 1.0 : -1.0;
    return sqrt(min(dot(q1, q1), dot(q2, q2))) * s * scale;
}

// Exact rounded line segment SDF (used for crisp laughing `^ ^` chevrons)
inline float orbSdSegment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-5), 0.0, 1.0);
    return length(pa - ba * h);
}

// Smooth Archimedean spiral SDF for playful counter-rotating `Dizzy` eyes
inline float orbSdSpiral(float2 p, float side, float uTime) {
    const float TWO_PI = 6.28318530718;
    float rr = length(p);
    float ang = atan2(p.y, p.x) * side + uTime * 3.8;
    float stepR = 0.068;
    float phase = fract(rr / stepR - ang / TWO_PI);
    float dTurn = abs(phase - 0.5) * stepR;
    float dCoil = max(dTurn - 0.016, rr - 0.175);
    return min(dCoil, rr - 0.022);
}

struct LivingEyeRig {
    float2 rad;
    float2 offset;
    float upLid;
    float upSlope;
    float upCurve;
    float loLid;
    float loCurve;
    float happyArc;
    float starShape;
    float heartShape;
    float spiralShape;
    float chevronShape;
};

inline LivingEyeRig livingGetEyeRig(float side, int emote) {
    LivingEyeRig E;
    // Warmer, plumper organic sculpted lens proportions (friendly even at calm Curious idle)
    E.rad = float2(0.136, 0.206);
    E.offset = float2(0.0);
    E.upLid = 0.24;
    E.upSlope = 0.0;
    E.upCurve = 0.14;
    E.loLid = -0.235;
    E.loCurve = 0.09;
    E.happyArc = 0.0;
    E.starShape = 0.0;
    E.heartShape = 0.0;
    E.spiralShape = 0.0;
    E.chevronShape = 0.0;

    if (emote == 1) {
        // Happy: crisp, wider beaming arched smiling crescents
        E.rad = float2(0.162, 0.172);
        E.upLid = 0.05;
        E.loLid = -0.05;
        E.happyArc = 1.0;
    } else if (emote == 2) {
        // Wink: bold asymmetrical contrast — right eye crisp beaming crescent, left eye wide sparkling lens
        if (side > 0.0) {
            E.rad = float2(0.160, 0.172);
            E.offset = float2(0.0, 0.004);
            E.upLid = 0.05;
            E.loLid = -0.05;
            E.happyArc = 1.0;
        } else {
            E.rad = float2(0.148, 0.222);
            E.offset = float2(0.0, 0.018);
            E.upLid = 0.25;
            E.loLid = -0.105;
            E.loCurve = 0.24;
        }
    } else if (emote == 3) {
        // Skeptical: unmistakable high-arched left eye + sleek low angled right brow
        if (side < 0.0) {
            E.rad = float2(0.142, 0.236);
            E.offset = float2(0.0, 0.038);
            E.upLid = 0.26;
            E.loLid = -0.23;
        } else {
            E.rad = float2(0.148, 0.184);
            E.offset = float2(0.0, -0.016);
            E.upLid = 0.020;
            E.upSlope = -0.22;
            E.upCurve = 0.03;
            E.loLid = -0.125;
            E.loCurve = 0.08;
        }
    } else if (emote == 4) {
        // Thinking: unmistakable contemplative asymmetric squint pondering upward-right
        if (side < 0.0) {
            E.rad = float2(0.148, 0.220);
            E.offset = float2(0.0, 0.028);
            E.upLid = 0.23;
            E.upCurve = 0.14;
            E.loLid = -0.20;
            E.loCurve = 0.12;
        } else {
            E.rad = float2(0.136, 0.160);
            E.offset = float2(0.0, -0.020);
            E.upLid = 0.056;
            E.upSlope = -0.10;
            E.upCurve = 0.08;
            E.loLid = -0.098;
            E.loCurve = 0.15;
        }
    } else if (emote == 5) {
        // Amazed: larger, sharper gleaming 4-point liquid-light stars with twinkling micro-sparkles!
        E.rad = float2(0.160, 0.240);
        E.upLid = 0.26;
        E.loLid = -0.26;
        E.starShape = 1.0;
    } else if (emote == 6) {
        // Sleepy: unmistakable cozy heavy drooping eyelids
        E.rad = float2(0.146, 0.168);
        E.offset = float2(0.0, -0.026);
        E.upLid = -0.042;
        E.upSlope = -side * 0.08;
        E.upCurve = 0.10;
        E.loLid = -0.145;
        E.loCurve = 0.09;
    } else if (emote == 7) {
        // Love: bold, glossy ruby-rose sculpted glass hearts!
        E.rad = float2(0.168, 0.188);
        E.upLid = 0.25;
        E.loLid = -0.25;
        E.heartShape = 1.0;
    } else if (emote == 8) {
        // Dizzy: counter-rotating luminous hypnotic crystal spirals!
        E.rad = float2(0.165, 0.165);
        E.upLid = 0.25;
        E.loLid = -0.25;
        E.spiralShape = 1.0;
    } else if (emote == 9) {
        // Confused: playfully exaggerated big-eye / tiny-eye expressive asymmetry
        if (side < 0.0) {
            E.rad = float2(0.160, 0.228);
            E.offset = float2(0.0, 0.036);
            E.upLid = 0.25;
            E.loLid = -0.24;
        } else {
            E.rad = float2(0.090, 0.096);
            E.offset = float2(0.0, -0.026);
            E.upLid = 0.11;
            E.loLid = -0.11;
        }
    } else if (emote == 10) {
        // Joyful: crisp, bold jubilant laughing `^ ^` chevrons!
        E.rad = float2(0.162, 0.164);
        E.upLid = 0.20;
        E.loLid = -0.20;
        E.chevronShape = 1.0;
    } else if (emote == 12) {
        // Surprised: unmistakably huge, tall wide-open round eyes with oversized twin catchlights!
        E.rad = float2(0.184, 0.252);
        E.offset = float2(0.0, 0.018);
        E.upLid = 0.29;
        E.upCurve = 0.18;
        E.loLid = -0.29;
        E.loCurve = 0.14;
    }
    return E;
}

inline LivingEyeRig livingEvalEyeRig(float side, int emoteA, int emoteB, float emoteMorph) {
    LivingEyeRig A = livingGetEyeRig(side, emoteA);
    if (emoteA == emoteB || emoteMorph <= 0.001) return A;
    LivingEyeRig B = livingGetEyeRig(side, emoteB);
    float m = saturate(emoteMorph);
    LivingEyeRig R;
    R.rad          = mix(A.rad,          B.rad,          m);
    R.offset       = mix(A.offset,       B.offset,       m);
    R.upLid        = mix(A.upLid,        B.upLid,        m);
    R.upSlope      = mix(A.upSlope,      B.upSlope,      m);
    R.upCurve      = mix(A.upCurve,      B.upCurve,      m);
    R.loLid        = mix(A.loLid,        B.loLid,        m);
    R.loCurve      = mix(A.loCurve,      B.loCurve,      m);
    R.happyArc     = mix(A.happyArc,     B.happyArc,     m);
    R.starShape    = mix(A.starShape,    B.starShape,    m);
    R.heartShape   = mix(A.heartShape,   B.heartShape,   m);
    R.spiralShape  = mix(A.spiralShape,  B.spiralShape,  m);
    R.chevronShape = mix(A.chevronShape, B.chevronShape, m);
    return R;
}

inline float livingSdArticulatedEye(float2 q, float side, LivingEyeRig E, float blink, float uTime, float2 uEyeSquash, float heroEyeLOD) {
    float2 pRaw = q - E.offset;
    float2 p = float2(pRaw.x / uEyeSquash.x, pRaw.y / uEyeSquash.y);
    float sqScale = min(uEyeSquash.x, uEyeSquash.y);

    // Crisp tapered smiling crescent (`Happy` & `Wink`): wide beaming arch tapering cleanly to rounded tips
    float2 arcP = float2(p.x, p.y + 0.044);
    float arcThickness = 0.031 - 0.008 * smoothstep(0.060, 0.160, abs(p.x));
    float dSmile = orbSdArc(arcP, 0.162, 1.18, arcThickness) * sqScale;
    if (E.happyArc > 0.98) return dSmile;

    // Sculpted 4-point star eye SDF (`Amazed`): larger, sharper star waist + twinkling micro-sparkle
    float starPulse = 0.96 + 0.045 * sin(uTime * 3.8);
    float2 starP = orbRot2(0.075 * sin(uTime * 1.5), p);
    starP.y = starP.y * 0.84 / max(0.14, 1.0 - 0.86 * blink);
    float dStar = orbSdStar4(starP, 0.214 * starPulse, 0.30, 0.018) * 0.92;
    if (heroEyeLOD > 0.05) {
        float miniPulse = (0.72 + 0.28 * sin(uTime * 4.6 + side * 1.7)) * heroEyeLOD * (1.0 - 0.85 * blink);
        float2 miniPos = float2(side * 0.164, 0.154 + 0.012 * sin(uTime * 2.8 + side));
        float dMini = orbSdStar4(p - miniPos, max(0.001, 0.048 * miniPulse), 0.32, 0.006);
        dStar = min(dStar, dMini);
    }
    dStar *= sqScale;
    if (E.starShape > 0.98) return dStar;

    // Sculpted pulsing ruby-glass heart SDF (`Love`)
    float beat = 1.0 + 0.055 * orbPwr(0.5 + 0.5 * sin(uTime * 4.8), 3.0);
    float2 heartP = float2(p.x, p.y / max(0.16, 1.0 - 0.84 * blink));
    float dHeart = orbSdHeart(heartP, 0.322 * beat) * sqScale;
    if (E.heartShape > 0.98) return dHeart;

    // Counter-rotating crystal spiral SDF (`Dizzy`)
    float dSpiral = orbSdSpiral(p, side, uTime) * sqScale;
    if (E.spiralShape > 0.98) return dSpiral;

    // Crisp jubilant laughing `^ ^` chevron SDF (`Joyful`)
    float bounce = 0.016 * abs(sin(uTime * 5.2));
    float2 cp = float2(abs(p.x), p.y - bounce);
    float dChevron = (orbSdSegment(cp, float2(0.0, 0.088), float2(0.166, -0.062)) - 0.028) * sqScale;
    if (E.chevronShape > 0.98) return dChevron;

    // Subtle Pixar jellybean-oval rounding so open eyes feel softly sculpted with zero flat bottom flare
    float yNorm = clamp(p.y / max(E.rad.y, 0.08), -1.0, 1.0);
    float jellyRound = 1.0 + 0.042 * (yNorm * yNorm);
    float2 organicP = float2(p.x * jellyRound, p.y);
    float cornerR = min(E.rad.x, E.rad.y) * 0.96;
    float dBase = orbSdCapsuleBox(organicP, E.rad, cornerR);

    // Biological dual-lid blink: upper lid sweeps 80% down while lower lid rises 20% to meet it
    float meetY = -0.022;
    float upY = mix(E.upLid, meetY + 0.010, blink);
    float loY = mix(E.loLid, meetY - 0.010, blink);

    float x2 = p.x * p.x * 4.0;
    float upperCut =  p.y - (upY + E.upSlope * p.x - E.upCurve * x2);
    float lowerCut = -p.y + (loY - E.loCurve * x2 * (1.0 - 0.65 * blink));

    float dOpen = orbSmax(dBase, upperCut, 0.054);
    dOpen = orbSmax(dOpen, lowerCut, 0.054) * sqScale;
    dOpen = mix(dOpen, dStar,    smoothstep(0.05, 0.95, E.starShape));
    dOpen = mix(dOpen, dHeart,   smoothstep(0.05, 0.95, E.heartShape));
    dOpen = mix(dOpen, dSpiral,  smoothstep(0.05, 0.95, E.spiralShape));
    dOpen = mix(dOpen, dChevron, smoothstep(0.05, 0.95, E.chevronShape));
    return mix(dOpen, dSmile,    smoothstep(0.05, 0.95, E.happyArc));
}

inline float livingEmoteWeight(int target, int emoteA, int emoteB, float emoteMorph) {
    float m = saturate(emoteMorph);
    return (emoteA == target ? (1.0 - m) : 0.0)
         + (emoteB == target ? m : 0.0);
}

// Universal 3D spherical coordinate mapping shared by ALL 8 projections inside the glass dome
inline float2 livingSphereFaceCoords(float2 p, float z, float3 headRot, thread float &facing) {
    float3 S = float3(p.x, p.y, max(0.05, z));
    float cy = cos(-headRot.x), sy = sin(-headRot.x);
    float3 s1 = float3(cy * S.x + sy * S.z, S.y, -sy * S.x + cy * S.z);

    float cp = cos(-headRot.y), sp = sin(-headRot.y);
    float3 s2 = float3(s1.x, cp * s1.y + sp * s1.z, -sp * s1.y + cp * s1.z);

    float cr = cos(-headRot.z), sr = sin(-headRot.z);
    float3 s3 = float3(cr * s2.x - sr * s2.y, sr * s2.x + cr * s2.y, s2.z);

    facing = smoothstep(-0.08, 0.30, s3.z);
    return float2(atan2(s3.x, max(0.001, s3.z)), asin(clamp(s3.y, -0.999, 0.999)));
}

struct LivingField {
    float d1;
    float d2;
    float mask1;
    float mask2;
    float solid;
    float fillGlow;
    float darkSide;
    float2 eyeL;
    float2 eyeR;
    float wSpine;
    float wDisp;
    float front1;
    float front2;
    float bright1;
    float bright2;
    float pearlBowl;
    float3 N3;
    float3 warm;
    float3 gold;
    float3 spine;
    float3 cyan;
    float3 deep;
    float4 vesselMix; // Continuous (obsidian, mercury, quartz, bronze) finish weights for smooth state morphing
};

struct LivingEyeColorPalette {
    float3 cyan;
    float3 deep;
    float3 opalBase;
    float3 opalRim;
};

inline LivingEyeColorPalette livingGetEyeColorPalette(int idx) {
    LivingEyeColorPalette P;
    if (idx == 1) {
        // Emerald
        P.cyan     = float3(0.26, 0.94, 0.72);
        P.deep     = float3(0.06, 0.48, 0.38);
        P.opalBase = float3(0.07, 0.22, 0.18);
        P.opalRim  = float3(0.14, 0.70, 0.52);
    } else if (idx == 2) {
        // Violet
        P.cyan     = float3(0.74, 0.56, 1.00);
        P.deep     = float3(0.36, 0.18, 0.86);
        P.opalBase = float3(0.17, 0.11, 0.28);
        P.opalRim  = float3(0.54, 0.38, 0.92);
    } else if (idx == 3) {
        // Rose
        P.cyan     = float3(1.00, 0.58, 0.74);
        P.deep     = float3(0.72, 0.18, 0.42);
        P.opalBase = float3(0.28, 0.10, 0.18);
        P.opalRim  = float3(0.90, 0.36, 0.58);
    } else if (idx == 4) {
        // Amber
        P.cyan     = float3(1.00, 0.78, 0.36);
        P.deep     = float3(0.74, 0.38, 0.08);
        P.opalBase = float3(0.26, 0.16, 0.07);
        P.opalRim  = float3(0.92, 0.60, 0.16);
    } else if (idx == 5) {
        // Cobalt
        P.cyan     = float3(0.36, 0.64, 1.00);
        P.deep     = float3(0.12, 0.22, 0.88);
        P.opalBase = float3(0.08, 0.14, 0.34);
        P.opalRim  = float3(0.22, 0.48, 0.98);
    } else if (idx == 6) {
        // Frost
        P.cyan     = float3(0.86, 0.91, 0.97);
        P.deep     = float3(0.44, 0.50, 0.62);
        P.opalBase = float3(0.18, 0.20, 0.25);
        P.opalRim  = float3(0.58, 0.64, 0.74);
    } else {
        // 0: Glacier (default signature cyan/sapphire)
        P.cyan     = float3(0.46, 0.86, 1.00);
        P.deep     = float3(0.14, 0.36, 0.88);
        P.opalBase = float3(0.10, 0.13, 0.22);
        P.opalRim  = float3(0.24, 0.54, 0.92);
    }
    return P;
}

inline LivingField livingEvalField(
    int proj,
    float2 p,
    float r,
    float z,
    float small,
    float2 sphUV,
    float facing,
    float uTime,
    float e,
    float2 uTilt,
    int emoteA,
    int emoteB,
    float emoteMorph,
    float2 blinkLR,
    float2 uEyeSquash,
    float heroEyeLOD,
    int eyeColorIdx
) {
    LivingField F;
    float2 sp = sphUV * 0.78;
    const float PI = 3.14159265359;

    F.d1 = 1.0; F.d2 = 1.0;
    F.mask1 = 1.0; F.mask2 = 0.0;
    F.solid = 0.0; F.fillGlow = 0.0; F.darkSide = 0.0;
    F.eyeL = float2(1.0); F.eyeR = float2(1.0);
    F.wSpine = 0.030 + 0.018 * small;
    F.wDisp  = 0.042;
    F.front1 = 1.0; F.front2 = 0.85;
    F.bright1 = 1.0; F.bright2 = 0.85;
    F.pearlBowl = 0.95;
    F.N3 = normalize(float3(p, max(0.1, z)));
    F.vesselMix = float4(1.0, 0.0, 0.0, 0.0); // Pure solid Obsidian/Opal by default

    if (proj == 0) {
        F.warm = float3(0.92, 0.78, 0.60); F.gold = float3(0.96, 0.93, 0.88); F.spine = float3(0.98, 0.99, 1.00);
        F.cyan = float3(0.56, 0.80, 0.98); F.deep = float3(0.22, 0.34, 0.64);
    } else if (proj == 6) {
        F.warm = float3(1.00, 0.34, 0.04); F.gold = float3(1.00, 0.78, 0.22); F.spine = float3(1.00, 0.96, 0.84);
        F.cyan = float3(1.00, 0.60, 0.12); F.deep = float3(0.68, 0.24, 0.02);
    } else if (proj == 1) {
        F.warm = float3(1.00, 0.34, 0.30); F.gold = float3(1.00, 0.80, 0.42); F.spine = float3(1.00, 0.99, 0.98);
        F.cyan = float3(0.14, 0.86, 1.00); F.deep = float3(0.38, 0.24, 0.96);
    } else {
        F.warm = float3(1.00, 0.44, 0.08); F.gold = float3(1.00, 0.78, 0.30); F.spine = float3(1.00, 0.99, 0.97);
        F.cyan = float3(0.12, 0.84, 1.00); F.deep = float3(0.12, 0.34, 0.96);
    }

    // 0: CALM / 1: LISTENING (Equatorial Chromatic Horizon mapped onto 3D sphere)
    if (proj == 0 || proj == 1) {
        bool isCalm = (proj == 0);
        float t = uTime * (isCalm ? 0.24 : 0.78);
        float amp = isCalm ? 0.030 : (0.045 + 0.175 * e);
        float tiltAng = (isCalm ? -0.10 : -0.18) + (isCalm ? 0.05 : 0.12) * sin(t * 0.52);
        float2 q = orbRot2(tiltAng, sp);

        float smoothSign = q.x / sqrt(q.x * q.x + 0.12);
        float rimBend = orbPwr(r, 3.2) * (isCalm ? 0.08 : 0.22) * smoothSign * sin(q.x * 2.1 + t * 0.4);
        float w1 = sin(q.x * 3.2 - t * 1.50) * 0.62 + sin(q.x * 5.4 + t * 1.10) * 0.38;
        float w2 = sin(q.x * 4.6 - t * 1.95 + 1.4) * 0.65 + cos(q.x * 2.3 - t * 0.80) * 0.35;

        float y0 = amp * w1 * (0.45 + 0.55 * orbBell(q.x * 0.95)) + rimBend * 0.42;
        float y1 = amp * 0.82 * w2 * (0.40 + 0.60 * orbBell(q.x * 0.85)) + rimBend * 0.32;

        F.d1 = -(q.y - y0);
        F.d2 = -(q.y - y1);
        F.mask1 = (0.62 + 0.52 * orbBell(q.x * 1.15) + 0.42 * smoothstep(0.76, 0.99, r)) * (0.35 + 0.65 * facing);
        F.mask2 = isCalm ? 0.0 : (0.48 * F.mask1);
        F.darkSide = 1.0 - smoothstep(-0.11, 0.14, F.d1);
        F.wSpine = (isCalm ? 0.022 : (0.028 + 0.020 * e)) + 0.018 * small;
        F.wDisp  = 0.044 + 0.024 * e;
        F.bright1 = isCalm ? 0.62 : (0.95 + 0.32 * e);
        F.bright2 = 0.68 + 0.28 * e;
        F.pearlBowl = 1.35;
        F.vesselMix = isCalm ? float4(1.0, 0.0, 0.0, 0.0) : float4(0.58, 0.0, 0.42, 0.0);
        return F;
    }

    // 2: THINKING (3D Sculptural Ferrofluid Pearl on 3D sphere)
    if (proj == 2) {
        float t = uTime * 0.56;
        float2 q = sp;
        float ang = atan2(q.y, q.x);
        float rq = length(q);
        float morphAmp = 0.052 * (0.45 + 0.85 * e);
        float dR = morphAmp * (
              0.52 * sin(2.0 * ang - t * 1.05)
            + 0.32 * sin(3.0 * ang + t * 0.80 + 1.2)
            + 0.16 * cos(4.0 * ang - t * 1.35 + 2.4)
        );
        float blobR = 0.44 + dR;
        float s = rq / max(blobR, 0.01);
        float zDrop = sqrt(max(0.0, 1.0 - min(1.0, s * s)));
        float2 ripGrad = float2(
            cos(q.x * 5.0 + t * 1.0) * sin(q.y * 4.2 - t * 0.75),
            sin(q.x * 4.4 - t * 0.85) * cos(q.y * 5.2 + t * 1.1)
        ) * (0.08 + 0.12 * e);

        F.d1 = rq - blobR;
        F.d2 = rq - (blobR + 0.04 * sin(3.0 * ang - t * 1.3));
        F.mask1 = 0.85 * facing;
        F.mask2 = 0.28 * facing;
        F.solid = 1.0;
        F.darkSide = 1.0 - smoothstep(-0.04, 0.03, F.d1);
        F.wSpine = 0.036 + 0.018 * e + 0.016 * small;
        F.wDisp  = 0.056 + 0.028 * e;
        F.bright1 = 0.72 + 0.35 * e;
        F.bright2 = 0.40;
        F.pearlBowl = 1.05;
        F.N3 = normalize(float3(q / max(blobR, 0.01) + ripGrad, max(0.08, zDrop)));
        F.vesselMix = float4(0.52, 0.48, 0.0, 0.0);
        return F;
    }

    // 3: EXPLORING (Domain-Warped Volumetric Satin Silk on 3D sphere)
    if (proj == 3) {
        float t = uTime * 0.42;
        float2 q = sp;
        float2 w1 = float2(fbm(q * 1.15 + float2(t * 0.36, -t * 0.24)), fbm(q * 1.15 + float2(-t * 0.28 + 4.2, t * 0.32 + 1.9))) - 0.5;
        float2 w2 = float2(fbm(q * 1.45 + w1 * (1.15 + 0.45 * e) + float2(-t * 0.30, t * 0.22)), fbm(q * 1.45 + w1 * (1.15 + 0.45 * e) + float2(t * 0.24 + 2.7, -t * 0.28 + 6.1))) - 0.5;
        float2 flow = q + w1 * 0.42 + w2 * (0.34 + 0.20 * e);

        F.d1 = length(flow) - (0.34 + 0.08 * e);
        F.d2 = flow.y + 0.34 * sin(flow.x * 2.4 + t * 0.58);
        float rm = (1.0 - smoothstep(0.28, 0.95, r)) * (0.35 + 0.65 * facing);
        F.mask1 = rm * 0.90;
        F.mask2 = rm * (0.58 + 0.34 * e);
        F.wSpine = 0.084 + 0.028 * e + 0.020 * small;
        F.wDisp  = 0.082 + 0.032 * e;
        F.bright1 = 0.68 + 0.28 * e;
        F.bright2 = 0.62 + 0.24 * e;
        F.pearlBowl = 0.85;
        F.vesselMix = float4(0.52, 0.24, 0.24, 0.0);
        return F;
    }

    // 4: ORCHESTRATING (Two Asymmetric 3D Depth-of-Field Orbital Plane SDFs on 3D sphere)
    if (proj == 4) {
        float t = uTime * 0.52;
        float2 q = sp;

        float2 rp1 = orbRot2(-0.34 + 0.14 * sin(t * 0.42), q);
        float sq1 = 0.34 + 0.08 * sin(t * 0.48);
        float2 ep1 = float2(rp1.x, rp1.y / sq1);
        float er1 = length(ep1), ea1 = atan2(ep1.y, ep1.x);
        float rad1 = 0.64 + 0.09 * e + 0.036 * e * sin(2.0 * ea1 - t * 1.2);
        float d1 = (er1 - rad1) * sq1 * 1.45;

        float2 rp2 = orbRot2(0.78 + 0.14 * sin(t * 0.42 + 2.1), q);
        float sq2 = 0.50 + 0.10 * cos(t * 0.44);
        float2 ep2 = float2(rp2.x, rp2.y / sq2);
        float er2 = length(ep2), ea2 = atan2(ep2.y, ep2.x);
        float rad2 = 0.50 + 0.09 * e + 0.034 * e * sin(2.0 * ea2 - t * 1.65 + 1.8);
        float d2 = (er2 - rad2) * sq2 * 1.35;

        float front1 = 1.0 - smoothstep(-0.24, 0.24, rp1.y);
        float front2 = 1.0 - smoothstep(-0.24, 0.24, rp2.y);
        float comet1 = 0.52 + 0.60 * orbPwr(0.5 + 0.5 * cos(ea1 - t * 0.75), 2.0);
        float comet2 = 0.52 + 0.60 * orbPwr(0.5 + 0.5 * cos(ea2 - t * 1.05 + 2.2), 2.0);

        F.d1 = d1; F.d2 = d2;
        F.mask1 = (1.0 - smoothstep(0.72, 0.98, r)) * (0.35 + 0.65 * facing);
        F.mask2 = (1.0 - smoothstep(0.72, 0.98, r)) * (0.35 + 0.65 * facing);
        F.front1 = front1; F.front2 = front2;
        F.wSpine = 0.028 + 0.018 * small;
        F.wDisp  = 0.040 + 0.018 * e;
        F.bright1 = mix(0.36, 1.24, front1) * comet1;
        F.bright2 = mix(0.36, 1.10, front2) * comet2;
        F.pearlBowl = 0.85;
        F.vesselMix = float4(0.54, 0.46, 0.0, 0.0);
        return F;
    }

    // 5: CONVERGING (Two Intersecting Folded Sunlight Caustic SDFs on 3D sphere)
    if (proj == 5) {
        float t = uTime * 0.54;
        float2 uv = sp;
        float2 p1 = orbRot2( 0.52 + 0.18 * sin(t * 0.48), uv);
        float2 p2 = orbRot2(-0.52 - 0.18 * cos(t * 0.44), uv);
        float f1 = p1.y - (0.34 * sin(p1.x * 2.4 - t * 0.85) + 0.14 * p1.x * p1.x - 0.08) * (0.55 + 0.65 * e);
        float f2 = -(p2.y + (0.32 * sin(p2.x * 2.2 + t * 0.92 + 0.8) - 0.12 * p2.x * p2.x + 0.06) * (0.55 + 0.65 * e));

        float rm = (1.0 - smoothstep(0.62, 0.98, r)) * (0.35 + 0.65 * facing);
        F.d1 = f1; F.d2 = f2;
        F.mask1 = orbBell(p1.x / 0.74) * rm;
        F.mask2 = orbBell(p2.x / 0.74) * rm;
        F.wSpine = 0.036 + 0.020 * e + 0.020 * small;
        F.wDisp  = 0.044 + 0.022 * e;
        F.bright1 = 0.78 + 0.55 * e;
        F.bright2 = 0.72 + 0.50 * e;
        F.pearlBowl = 0.85;
        F.vesselMix = float4(0.50, 0.0, 0.50, 0.0);
        return F;
    }

    // 6: NEEDS YOU (Molten Amber Heartbeat Expanding Ripple SDFs on 3D sphere)
    if (proj == 6) {
        float t = uTime * 0.46;
        float2 q = sp;
        float rq = length(q), ang = atan2(q.y, q.x);
        float rr = max(0.0, rq + 0.022 * sin(2.0 * ang - t * 0.7) + 0.012 * cos(3.0 * ang + t * 0.5));

        float ph1 = fract(t * 0.38);
        float ph2 = fract(t * 0.38 + 0.50);
        float rad1 = 0.12 + 0.66 * pow(ph1, 0.80);
        float rad2 = 0.12 + 0.66 * pow(ph2, 0.80);
        float life1 = sin(ph1 * PI) * smoothstep(0.0, 0.16, ph1);
        float life2 = sin(ph2 * PI) * smoothstep(0.0, 0.16, ph2);

        float2 glazeDir = normalize(float2(cos(t * 0.32 + 0.6), sin(t * 0.32 + 0.6)) + 0.35 * uTilt);
        float glaze = 0.52 + 0.58 * orbPwr(abs(dot(q / max(rq, 0.0001), glazeDir)), 1.3);

        F.d1 = rr - rad1; F.d2 = rr - rad2;
        F.mask1 = life1 * (0.35 + 0.65 * facing);
        F.mask2 = life2 * (0.35 + 0.65 * facing);
        F.wSpine = (0.036 + 0.042 * ph1) + 0.018 * small;
        F.wDisp  = 0.048 + 0.024 * e;
        F.bright1 = (0.65 + 0.75 * e) * glaze;
        F.bright2 = (0.65 + 0.75 * e) * glaze;
        F.pearlBowl = 0.95;
        F.vesselMix = float4(0.40, 0.0, 0.0, 0.60);
        return F;
    }

    // 8: PROGRESS ARC (Liquid-Glass Radial Horizon Ring with glowing comet head)
    if (proj == 8) {
        float2 q = sp;
        float rq = length(q);
        float ringR = 0.56;
        // Clockwise progress from 12 o'clock: driven by explicit `e` if > 0.02, else smooth living cycle
        float prog = (e > 0.02) ? clamp(e, 0.04, 0.99) : (0.14 + 0.78 * (0.5 - 0.5 * cos(uTime * 0.52)));
        float sweep = prog * 2.0 * PI;
        // Clockwise angle from top (0 at 12 o'clock -> 2*PI clockwise)
        float angCW = fract(atan2(q.x, q.y) / (2.0 * PI)) * 2.0 * PI;
        float inArc = smoothstep(0.0, 0.09, angCW) * (1.0 - smoothstep(sweep - 0.08, sweep + 0.05, angCW));
        float tailGrad = smoothstep(0.0, max(0.25, sweep), angCW);

        float2 tipPos = float2(sin(sweep), cos(sweep)) * ringR;
        float tipFlare = orbBell(length(q - tipPos) / 0.13);

        F.warm  = float3(0.96, 0.82, 0.52);
        F.gold  = float3(1.00, 0.94, 0.76);
        F.spine = float3(0.99, 1.00, 1.00);
        F.cyan  = float3(0.22, 0.90, 1.00);
        F.deep  = float3(0.10, 0.36, 0.92);

        F.d1 = rq - ringR;
        F.d2 = rq - ringR;
        F.mask1 = (inArc * (0.45 + 0.55 * tailGrad) + tipFlare * 0.95) * (0.35 + 0.65 * facing);
        F.mask2 = 0.16 * (0.35 + 0.65 * facing); // Whisper-quiet frosted full-circle guide track
        F.wSpine = 0.026 + 0.016 * small;
        F.wDisp  = 0.036;
        F.bright1 = 0.95 + 0.65 * tipFlare;
        F.bright2 = 0.36;
        F.pearlBowl = 0.85;
        F.vesselMix = float4(0.62, 0.38, 0.0, 0.0);
        return F;
    }

    // 9: LUNAR ECLIPSE (Sculptural 3D Obsidian Moon + Diamond-Ring Solar Corona)
    if (proj == 9) {
        float t = uTime * 0.32;
        float2 q = sp;
        float2 sunC  = float2(-0.07,  0.04);
        float2 moonC = float2( 0.05 + 0.045 * sin(t), -0.02 + 0.03 * cos(t * 0.8));
        float sunR = 0.455;
        float moonR = 0.425;

        float2 dm = q - moonC;
        float rm = length(dm);
        float s = rm / moonR;
        float zMoon = sqrt(max(0.0, 1.0 - min(1.0, s * s)));

        // Diamond-ring lens flare right at the kissing tangent point between moon & sun
        float2 kissDir = normalize(sunC - moonC);
        float2 kissPt = sunC + kissDir * sunR;
        float diamond = orbBell(length(q - kissPt) / 0.16);

        F.warm  = float3(1.00, 0.60, 0.18);
        F.gold  = float3(1.00, 0.88, 0.52);
        F.spine = float3(1.00, 0.98, 0.94);
        F.cyan  = float3(0.68, 0.84, 1.00);
        F.deep  = float3(0.16, 0.24, 0.56);

        F.d1 = rm - moonR;
        F.d2 = length(q - sunC) - sunR;
        F.mask1 = 0.62 * facing;
        F.mask2 = (0.78 + 0.72 * diamond) * facing;
        F.solid = 1.0;
        F.darkSide = 1.0 - smoothstep(-0.03, 0.03, F.d1);
        F.wSpine = 0.028 + 0.016 * small;
        F.wDisp  = 0.048;
        F.bright1 = 0.52;
        F.bright2 = 0.92 + 0.95 * diamond;
        F.pearlBowl = 0.65;
        F.N3 = normalize(float3(dm / moonR, max(0.08, zMoon)));
        F.vesselMix = float4(0.82, 0.0, 0.0, 0.18);
        return F;
    }

    // 10: RAINDROP RIPPLES (Dual Acoustic Crystal Interference Ripples on 3D Sphere)
    if (proj == 10) {
        float t = uTime * 0.28;
        float2 q = sp;
        float ph1 = fract(t);
        float ph2 = fract(t + 0.52);
        // Subtle deterministic drop positions that hop gently on each new ripple cycle
        float cyc1 = floor(t);
        float cyc2 = floor(t + 0.52);
        float2 c1 = float2(-0.24 * cos(cyc1 * 1.9 + 0.4),  0.20 * sin(cyc1 * 2.3 + 0.8));
        float2 c2 = float2( 0.24 * sin(cyc2 * 2.1 + 1.2), -0.20 * cos(cyc2 * 1.7 + 0.5));

        float rad1 = 0.05 + 0.78 * pow(ph1, 0.78);
        float rad2 = 0.05 + 0.78 * pow(ph2, 0.78);
        float life1 = sin(ph1 * PI) * smoothstep(0.0, 0.14, ph1);
        float life2 = sin(ph2 * PI) * smoothstep(0.0, 0.14, ph2);

        F.warm  = float3(0.76, 0.90, 1.00);
        F.gold  = float3(0.92, 0.97, 1.00);
        F.spine = float3(0.99, 1.00, 1.00);
        F.cyan  = float3(0.20, 0.88, 1.00);
        F.deep  = float3(0.14, 0.42, 0.88);

        F.d1 = length(q - c1) - rad1;
        F.d2 = length(q - c2) - rad2;
        F.mask1 = life1 * (1.0 - smoothstep(0.72, 0.98, r)) * (0.35 + 0.65 * facing);
        F.mask2 = life2 * (1.0 - smoothstep(0.72, 0.98, r)) * (0.35 + 0.65 * facing);
        F.wSpine = (0.024 + 0.028 * ph1) + 0.016 * small;
        F.wDisp  = 0.038;
        F.bright1 = 0.92;
        F.bright2 = 0.88;
        F.pearlBowl = 1.05;
        F.vesselMix = float4(0.55, 0.0, 0.45, 0.0);
        return F;
    }

    // 11: RESONANCE HELIX (Twin Braided 3D Depth-of-Field Strands with Crossover Sparks)
    if (proj == 11) {
        float t = uTime * 0.72;
        float2 q = orbRot2(-0.26 + 0.08 * sin(t * 0.35), sp);
        float phase = q.x * 4.2 - t * 1.45;
        float amp = 0.24 * (0.48 + 0.52 * orbBell(q.x * 1.05)) * (1.0 + 0.25 * e);
        float y1 =  amp * sin(phase);
        float y2 = -amp * sin(phase);
        float z1 =  cos(phase);
        float z2 = -z1;

        float front1 = smoothstep(-0.65, 0.65, z1);
        float front2 = smoothstep(-0.65, 0.65, z2);
        float env = (1.0 - smoothstep(0.58, 0.96, r)) * (0.35 + 0.65 * facing);

        F.warm  = float3(1.00, 0.46, 0.26);
        F.gold  = float3(1.00, 0.82, 0.46);
        F.spine = float3(1.00, 0.99, 0.98);
        F.cyan  = float3(0.16, 0.88, 1.00);
        F.deep  = float3(0.28, 0.26, 0.94);

        F.d1 = q.y - y1;
        F.d2 = -(q.y - y2);
        F.mask1 = env;
        F.mask2 = env;
        F.front1 = front1;
        F.front2 = front2;
        F.wSpine = 0.024 + 0.016 * small;
        F.wDisp  = 0.040;
        F.bright1 = mix(0.42, 1.18, front1);
        F.bright2 = mix(0.42, 1.18, front2);
        F.pearlBowl = 0.90;
        F.vesselMix = float4(0.50, 0.25, 0.25, 0.0);
        return F;
    }

    // 12: EUREKA LIGHTBULB (Clean Sculpted 3D Liquid-Glass Edison Bulb + Incandescent Filament + Soft Radiant Aura)
    if (proj == 12) {
        float2 q = sp;
        float2 fq = float2(abs(q.x), q.y);
        float pulse = 0.5 + 0.5 * sin(uTime * 3.4);

        // Generous, crystal-clear classic teardrop glass bulb silhouette (zero cluttering sun-rays!)
        float dTop = length(q - float2(0.0, 0.15)) - 0.310;
        float dNeck = orbSdCapsuleBox(q - float2(0.0, -0.10), float2(0.148, 0.215), 0.096);
        float dBulb = orbSmin(dTop, dNeck, 0.145);

        // Crisp symmetric glowing tungsten filament inside the bulb (V-lead stems + M-coil crown)
        float dStem  = orbSdSegment(fq, float2(0.036, -0.205), float2(0.094, 0.095));
        float dCoil1 = orbSdSegment(fq, float2(0.094, 0.095), float2(0.044, 0.172));
        float dCoil2 = orbSdSegment(fq, float2(0.044, 0.172), float2(0.0, 0.112));
        float dFilament = min(dStem, min(dCoil1, dCoil2));

        // Sleek horizontal glass-base threads + rounded bottom contact tip with clean negative-space gap
        float dBase1 = orbSdSegment(fq, float2(0.0, -0.398), float2(0.122, -0.398));
        float dBase2 = orbSdSegment(fq, float2(0.0, -0.470), float2(0.090, -0.470));
        float dTip   = length(q - float2(0.0, -0.526)) - 0.020;
        float dBase  = min(dBase1, min(dBase2, dTip));

        // Warm incandescent sunlit-gold & ivory palette
        F.warm  = float3(1.00, 0.74, 0.18);
        F.gold  = float3(1.00, 0.92, 0.50);
        F.spine = float3(1.00, 0.992, 0.94);
        F.cyan  = float3(0.98, 0.84, 0.38);
        F.deep  = float3(0.42, 0.28, 0.06);

        F.d1 = dBulb;
        F.d2 = min(dFilament, dBase);
        F.mask1 = facing;
        F.mask2 = facing;
        F.darkSide = 0.58 * (1.0 - smoothstep(0.28, 0.96, r));
        F.wSpine = 0.022 + 0.014 * small;
        F.wDisp  = 0.030;
        F.bright1 = (0.96 + 0.10 * pulse) * facing;
        F.bright2 = (1.12 + 0.18 * pulse) * facing;
        F.pearlBowl = 0.86;
        F.vesselMix = float4(0.38, 0.0, 0.0, 0.62);
        return F;
    }

    // 7: EYES (Superspace Companion Pure Luminous Sculpted 3D Eyes)
    {
        // Subtle size-adaptive LOD at tiny capsule sizes (`small`) + gentle vocal breath lift (`e`)
        float eyeLift = 0.015 + 0.014 * e;
        float sep = mix(0.320, 0.332, small);
        float eyeScaleInv = mix(1.0, 0.93, small);
        float2 leftP  = (sphUV - float2(-sep, eyeLift)) * eyeScaleInv;
        float2 rightP = (sphUV - float2( sep, eyeLift)) * eyeScaleInv;

        LivingEyeRig rigL = livingEvalEyeRig(-1.0, emoteA, emoteB, emoteMorph);
        LivingEyeRig rigR = livingEvalEyeRig( 1.0, emoteA, emoteB, emoteMorph);

        float isHappy     = livingEmoteWeight(1, emoteA, emoteB, emoteMorph);
        float isWink      = livingEmoteWeight(2, emoteA, emoteB, emoteMorph);
        float isThinking  = livingEmoteWeight(4, emoteA, emoteB, emoteMorph);
        float isAmazed    = livingEmoteWeight(5, emoteA, emoteB, emoteMorph);
        float isSleepy = livingEmoteWeight(6, emoteA, emoteB, emoteMorph);
        float isLove      = livingEmoteWeight(7, emoteA, emoteB, emoteMorph);
        float isDizzy     = livingEmoteWeight(8, emoteA, emoteB, emoteMorph);
        float isJoyful    = livingEmoteWeight(10, emoteA, emoteB, emoteMorph);
        float isSurprised = livingEmoteWeight(12, emoteA, emoteB, emoteMorph);

        LivingEyeColorPalette ep = livingGetEyeColorPalette(eyeColorIdx);
        float customEye = (eyeColorIdx != 0) ? 1.0 : 0.0;

        F.warm  = mix(float3(1.00, 0.62, 0.30), float3(1.00, 0.72, 0.44), saturate(isHappy + isWink + isJoyful));
        F.warm  = mix(F.warm, mix(ep.cyan, float3(1.00, 0.88, 0.74), 0.32), customEye * 0.68);
        F.warm  = mix(F.warm, float3(1.00, 0.34, 0.56), isLove);
        F.gold  = mix(float3(1.00, 0.90, 0.66), float3(0.94, 0.93, 0.90), isSleepy);
        F.gold  = mix(F.gold, mix(ep.cyan, float3(1.00, 0.96, 0.90), 0.52), customEye * 0.62);
        F.gold  = mix(F.gold, float3(1.00, 0.72, 0.84), isLove);
        F.spine = float3(0.99, 0.996, 1.00);
        F.cyan  = mix(ep.cyan, mix(ep.cyan, float3(0.74, 0.82, 0.92), 0.45), isSleepy);
        F.cyan  = mix(F.cyan, mix(float3(0.54, 0.78, 1.00), ep.cyan, customEye), isThinking * 0.55);
        F.cyan  = mix(F.cyan, mix(float3(0.66, 0.90, 1.00), mix(ep.cyan, float3(0.94, 0.97, 1.00), 0.24), customEye), isSurprised);
        F.cyan  = mix(F.cyan, float3(1.00, 0.54, 0.74), isLove);
        F.cyan  = mix(F.cyan, float3(0.58, 0.56, 1.00), isDizzy);
        F.deep  = mix(ep.deep, mix(ep.deep, float3(0.24, 0.32, 0.56), 0.50), isSleepy);
        F.deep  = mix(F.deep, float3(0.76, 0.14, 0.46), isLove);
        F.deep  = mix(F.deep, float3(0.36, 0.18, 0.88), isDizzy);

        F.d1 = livingSdArticulatedEye(leftP,  -1.0, rigL, blinkLR.x, uTime, uEyeSquash, heroEyeLOD);
        F.d2 = livingSdArticulatedEye(rightP,  1.0, rigR, blinkLR.y, uTime, uEyeSquash, heroEyeLOD);
        F.eyeL = float2((leftP.x  - rigL.offset.x) / uEyeSquash.x, (leftP.y  - rigL.offset.y) / uEyeSquash.y);
        F.eyeR = float2((rightP.x - rigR.offset.x) / uEyeSquash.x, (rightP.y - rigR.offset.y) / uEyeSquash.y);

        float vis = (1.0 - 0.18 * isSleepy + 0.14 * saturate(isAmazed + isLove + isSurprised) + 0.10 * e) * facing;
        F.mask1 = facing;
        F.mask2 = facing;
        F.fillGlow = 1.0;
        F.darkSide = 0.64 * (1.0 - smoothstep(0.24, 0.96, r));
        F.wSpine = (0.018 + 0.014 * small);
        F.wDisp  = 0.030 + 0.012 * max(max(isHappy, isWink), isLove);
        F.bright1 = 0.96 * vis;
        F.bright2 = 0.96 * vis;
        F.pearlBowl = 0.78;
        return F;
    }
}

inline LivingField livingMorphFields(LivingField A, LivingField B, float m, float midLiquid) {
    LivingField M;
    M.d1        = mix(A.d1,        B.d1,        m);
    M.d2        = mix(A.d2,        B.d2,        m);
    M.mask1     = mix(A.mask1,     B.mask1,     m);
    M.mask2     = mix(A.mask2,     B.mask2,     m);
    M.solid     = mix(A.solid,     B.solid,     smoothstep(0.12, 0.88, m));
    M.fillGlow  = mix(A.fillGlow,  B.fillGlow,  smoothstep(0.18, 0.85, m));
    M.darkSide  = mix(A.darkSide,  B.darkSide,  m);
    M.eyeL      = mix(A.eyeL,      B.eyeL,      m);
    M.eyeR      = mix(A.eyeR,      B.eyeR,      m);
    M.wSpine    = mix(A.wSpine,    B.wSpine,    m) + 0.014 * midLiquid;
    M.wDisp     = mix(A.wDisp,     B.wDisp,     m) + 0.016 * midLiquid;
    M.front1    = mix(A.front1,    B.front1,    m);
    M.front2    = mix(A.front2,    B.front2,    m);
    M.bright1   = mix(A.bright1,   B.bright1,   m);
    M.bright2   = mix(A.bright2,   B.bright2,   m);
    M.pearlBowl = mix(A.pearlBowl, B.pearlBowl, m);
    M.N3        = normalize(mix(A.N3, B.N3, m));
    M.warm      = mix(A.warm,      B.warm,      m);
    M.gold      = mix(A.gold,      B.gold,      m);
    M.spine     = mix(A.spine,     B.spine,     m);
    M.cyan      = mix(A.cyan,      B.cyan,      m);
    M.deep      = mix(A.deep,      B.deep,      m);
    M.vesselMix = mix(A.vesselMix, B.vesselMix, m);
    return M;
}

// ============================================================================
// Pass 3B — Unified UI Surface + True Sky Smoke & Liquid Glass Shader
// ============================================================================

vertex UIVertexOut uiSurfaceVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device UIInstance *instances [[buffer(0)]],
    constant UIPassUniforms &passU [[buffer(1)]]
) {
    float2 resolution = passU.resolution;
    UIInstance inst = instances[iid];
    // Expand quad dynamically for soft Gaussian shadows (mode == 3), Sky Smoke halos (mode == 4),
    // and feathered ContentBlurLayer (mode == 5) so falloff reaches exact 0.0 well inside the quad.
    float pad = 2.0;
    if (inst.params0.z > 4.5) {
        pad = max(inst.params0.y * 2.8, 44.0);
    } else if (inst.params0.z > 2.5) {
        pad = max(inst.params0.y * 2.6, 36.0);
    }
    float2 corner;
    switch (vid) {
        case 0: corner = float2(0.0, 0.0); break;
        case 1: corner = float2(1.0, 0.0); break;
        case 2: corner = float2(0.0, 1.0); break;
        case 3: corner = float2(1.0, 0.0); break;
        case 4: corner = float2(1.0, 1.0); break;
        default: corner = float2(0.0, 1.0); break;
    }

    float2 origin = inst.rect.xy - float2(pad);
    float2 size = inst.rect.zw + float2(pad * 2.0);
    float2 px = origin + corner * size;
    float2 ndc = float2(
        (px.x / max(resolution.x, 1.0)) * 2.0 - 1.0,
        1.0 - (px.y / max(resolution.y, 1.0)) * 2.0
    );

    UIVertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.pixelPos = px;
    out.invRes = 1.0 / max(resolution, float2(1.0));
    out.screenUV = px * out.invRes;
    out.localPos = px - (inst.rect.xy + inst.rect.zw * 0.5);
    out.rect = inst.rect;
    out.clipRect = inst.clipRect;
    out.fillColor = inst.fillColor;
    out.borderColor = inst.borderColor;
    out.params0 = inst.params0;
    out.params1 = inst.params1;
    return out;
}

vertex UIVertexOut uiSurfaceCroppedVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device UIInstance *instances [[buffer(0)]],
    constant UIPassUniforms &passU [[buffer(1)]],
    constant float4 &spriteBoundsPx [[buffer(2)]]
) {
    float2 resolution = passU.resolution;
    UIInstance inst = instances[iid];
    float2 corner;
    switch (vid) {
        case 0: corner = float2(0.0, 0.0); break;
        case 1: corner = float2(1.0, 0.0); break;
        case 2: corner = float2(0.0, 1.0); break;
        case 3: corner = float2(1.0, 0.0); break;
        case 4: corner = float2(1.0, 1.0); break;
        default: corner = float2(0.0, 1.0); break;
    }
    // Map sprite texture NDC [0..1]x[0..1] while preserving exact full-viewport screen coordinates so
    // `pixelPos`, `screenUV`, `invRes`, `localPos`, `rect`, and `clipRect` match fullscreen `uiSurfaceVertex` bit-for-bit.
    float2 px = spriteBoundsPx.xy + corner * spriteBoundsPx.zw;
    float2 ndc = float2(
        corner.x * 2.0 - 1.0,
        1.0 - corner.y * 2.0
    );
    UIVertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.pixelPos = px;
    out.invRes = 1.0 / max(resolution, float2(1.0));
    out.screenUV = px * out.invRes;
    out.localPos = px - (inst.rect.xy + inst.rect.zw * 0.5);
    out.rect = inst.rect;
    out.clipRect = inst.clipRect;
    out.fillColor = inst.fillColor;
    out.borderColor = inst.borderColor;
    out.params0 = inst.params0;
    out.params1 = inst.params1;
    return out;
}

// Specialized zero-texture Mode 0 Solid / Translucent Surface + Border SDF evaluator (ZeroKit v0.4.0).
// Shared by both `uiSolidFragment` (lean zero-texture PSO) and `uiSurfaceFragment` for bit-for-bit parity.
inline float4 evaluateMode0SolidUI(UIVertexOut in) {
    float2 halfSize = in.rect.zw * 0.5;
    float radius = in.params0.x;
    float borderW = in.params0.y;
    float opacity = in.params0.w;

    // Exact binary-coverage fast path for unrounded borderless solid quads (zero 1px AA creases)
    if (radius < 0.25 && borderW <= 0.0) {
        if (abs(in.localPos.x) > halfSize.x || abs(in.localPos.y) > halfSize.y) {
            discard_fragment();
        }
        return float4(in.fillColor.rgb, in.fillColor.a * opacity);
    }

    float d = sdSquircle(in.localPos, halfSize, radius);
    float aa = max(fwidth(d), 0.75);
    float shapeMask = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    if (shapeMask <= 0.001) {
        discard_fragment();
    }

    float4 col = in.fillColor;
    if (borderW > 0.0 && in.borderColor.a > 0.001) {
        float borderMask = 1.0 - smoothstep(0.0, aa, abs(d + borderW * 0.5) - borderW * 0.5);
        float bA = borderMask * in.borderColor.a;
        float outA = bA + col.a * (1.0 - bA);
        col.rgb = (outA > 1e-5) ? (in.borderColor.rgb * bA + col.rgb * col.a * (1.0 - bA)) / outA : float3(0.0);
        col.a = outA;
    }
    return float4(col.rgb, col.a * shapeMask * opacity);
}

fragment float4 uiSolidFragment(UIVertexOut in [[stage_in]]) {
    if (in.clipRect.z > 0.0 && in.clipRect.w > 0.0) {
        if (in.pixelPos.x < in.clipRect.x || in.pixelPos.x > in.clipRect.x + in.clipRect.z ||
            in.pixelPos.y < in.clipRect.y || in.pixelPos.y > in.clipRect.y + in.clipRect.w) {
            discard_fragment();
        }
    }
    return evaluateMode0SolidUI(in);
}

fragment float4 uiSurfaceFragment(
    UIVertexOut in [[stage_in]],
    texture2d<float> blurTex [[texture(0)]],
    texture2d<float> sceneTex [[texture(1)]],
    constant UIPassUniforms &passU [[buffer(0)]]
) {
    if (in.clipRect.z > 0.0 && in.clipRect.w > 0.0) {
        if (in.pixelPos.x < in.clipRect.x || in.pixelPos.x > in.clipRect.x + in.clipRect.z ||
            in.pixelPos.y < in.clipRect.y || in.pixelPos.y > in.clipRect.y + in.clipRect.w) {
            discard_fragment();
        }
    }

    float2 halfSize = in.rect.zw * 0.5;
    float radius = in.params0.x;
    float borderW = in.params0.y;
    int mode = int(round(in.params0.z));
    float opacity = in.params0.w;

    // Fast path for unrounded borderless solid quads (diff tints, terminal backgrounds, washes, hairlines)
    if (mode == 0 && radius < 0.25 && borderW <= 0.0) {
        if (abs(in.localPos.x) > halfSize.x || abs(in.localPos.y) > halfSize.y) {
            discard_fragment();
        }
        return float4(in.fillColor.rgb, in.fillColor.a * opacity);
    }

    float d = sdSquircle(in.localPos, halfSize, radius);

    // Mode 5: Pure Optical ContentBlurLayer (matches web/src/construct/orbitalHud.css `.content-blur-layer`)
    // Pure neutral optical blur (0% solid tint/cushion) with exact luminance parity beside sharp Contours.
    // Softly defocuses the live Contours backdrop strictly behind actual drawn content blocks with a smooth
    // Gaussian feather so empty negative space stays 100% razor-sharp — zero card box, zero border, zero tint.
    if (mode == 5) {
        float feather = max(borderW, 18.0);
        float dist = max(d, 0.0);
        float t = dist / feather;
        if (t >= 2.35) discard_fragment();
        float window = 1.0 - smoothstep(1.20, 2.35, t);
        float blurMask = exp(-t * t * 1.75) * window * opacity;
        if (blurMask <= 0.002) discard_fragment();

        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 bMax = max(passU.blurMaxUV, float2(0.001));
        float2 uv = clamp(in.screenUV * passU.blurUVScale, float2(0.0), bMax);
        float2 dUV = float2(0.0028, 0.0044) * passU.blurUVScale;
        float3 col = blurTex.sample(s, uv).rgb * 0.36;
        col += blurTex.sample(s, clamp(uv + float2( dUV.x,  dUV.y), float2(0.0), bMax)).rgb * 0.16;
        col += blurTex.sample(s, clamp(uv + float2(-dUV.x,  dUV.y), float2(0.0), bMax)).rgb * 0.16;
        col += blurTex.sample(s, clamp(uv + float2( dUV.x, -dUV.y), float2(0.0), bMax)).rgb * 0.16;
        col += blurTex.sample(s, clamp(uv + float2(-dUV.x, -dUV.y), float2(0.0), bMax)).rgb * 0.16;
        col += (ignDither(in.pixelPos) - 0.5) * (1.2 / 255.0);
        return float4(clamp(col, 0.0, 1.0), blurMask);
    }

    // Mode 4: Borderless Feathered Optical Smoke Halo (ChatGPT Sky / visionOS atmospheric blur bloom)
    // Melts the true 4-pass Dual-Kawase blurred scene smoothly into crisp background content with
    // zero hard edge or border — glowing richly with the actual colors behind it while gently
    // clamping stark white & lifting obsidian void so floating typography reads effortlessly.
    if (mode == 4) {
        float feather = max(borderW, 24.0);
        float dist = max(d, 0.0);
        float t = dist / feather;
        if (t >= 2.25) discard_fragment();
        float window = 1.0 - smoothstep(1.25, 2.25, t);
        float smokeMask = exp(-t * t * 1.85) * window * opacity;
        if (smokeMask <= 0.002) discard_fragment();

        constexpr sampler sMip(mag_filter::linear, min_filter::linear, mip_filter::linear, address::clamp_to_edge);
        float lightMode = in.params1.x;
        float smokeIntensity = clamp(in.params1.y, 0.0, 1.0);
        float smokeBacking = (in.params1.z > 0.5) ? in.params1.z : 2.0;
        float2 bUV = clamp(in.screenUV * passU.blurUVScale, float2(0.0005), max(passU.blurMaxUV, float2(0.001)));
        float3 blurred = blurTex.sample(sMip, bUV, level(appleBlurRadiusToLod(14.0, smokeBacking))).rgb;

        // Perceptual luminance + rich jewel vibrancy
        float3 sq = blurred * blurred;
        float rawLum = sqrt(max(dot(sq, float3(0.2126, 0.7152, 0.0722)), 0.0));
        float3 vibrant = clamp(mix(float3(rawLum), blurred, 1.42), 0.0, 1.0);

        // Dark Atmospheric Smoke: luminous backlit frosted mist that softly veils stark white
        // without turning into an opaque black card, and gently lifts pure black void
        float darkTargetLum = 0.28 * (1.0 - exp(-rawLum * 2.2)) + 0.065;
        float lumScale = darkTargetLum / max(rawLum, 0.07);
        float3 darkSmoked = vibrant * min(lumScale, 1.0);
        float whiteVeil = smoothstep(0.38, 0.94, rawLum);
        darkSmoked = mix(darkSmoked, in.fillColor.rgb, mix(0.14, 0.44, whiteVeil) * smokeIntensity);
        float blackLift = (1.0 - smoothstep(0.0, 0.16, rawLum)) * 0.075;
        darkSmoked += float3(0.12, 0.16, 0.24) * blackLift;

        // Light Atmospheric Smoke: cool frosted alabaster mist over dark/vivid content
        float3 lightTint = float3(0.955, 0.968, 0.990);
        float darkVeil = 1.0 - smoothstep(0.08, 0.65, rawLum);
        float3 lightSmoked = mix(vibrant * 0.55 + lightTint * 0.45, lightTint, mix(0.28, 0.62, darkVeil) * smokeIntensity);

        float3 col = mix(darkSmoked, lightSmoked, lightMode);
        col += (ignDither(in.pixelPos) - 0.5) * (1.4 / 255.0);
        return float4(clamp(col, 0.0, 1.0), smokeMask);
    }

    // Mode 3: Soft Gaussian elevation shadow with TPDF micro-dither (eliminates 8-bit dark-mode banding)
    if (mode == 3) {
        float spread = max(borderW, 4.0);
        float dist = max(d, 0.0);
        float t = dist / spread;
        // Compactly supported smooth Gaussian-like kernel (exact 0 at dist >= 2.25 * spread)
        float window = 1.0 - smoothstep(1.35, 2.25, t);
        float shadowAlpha = exp(-t * t * 2.4) * window * in.fillColor.a * opacity;
        if (shadowAlpha <= 0.001) {
            discard_fragment();
        }
        float n1 = ignDither(in.pixelPos);
        float n2 = ignDither(in.pixelPos + float2(5.588238, 13.71923));
        shadowAlpha = clamp(shadowAlpha + (n1 - n2) * (0.75 / 255.0) * saturate(shadowAlpha * 16.0), 0.0, 1.0);
        return float4(in.fillColor.rgb, shadowAlpha);
    }

    float aa = max(fwidth(d), 0.75);
    float shapeMask = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    if (shapeMask <= 0.001) {
        discard_fragment();
    }

    // Mode 2: Living Glass Canvas — Unified 3D Spherical SDF Morph Engine + Live Snell Refraction
    if (mode == 2) {
        const float PI = 3.14159265359;
        float radPx = max(min(halfSize.x, halfSize.y), 1.0);
        // Flip Y so p.y points UP (+1 top, -1 bottom), matching our spherical optical frame
        float2 p = float2(in.localPos.x, -in.localPos.y) / radPx;
        float r = length(p);
        float depth = 1.0 - r;
        float px = max(length(float2(dfdx(p.x), dfdy(p.x))), 0.0001);
        if (depth < -px) discard_fragment();

        float sizePx = radPx * 2.0;
        float small = 1.0 - smoothstep(28.0, 120.0, sizePx);
        // Scale-friendly hero optical threshold: 84–124pt heroes activate smoothly on both 1x and 2x Retina,
        // while 20pt capsule (20–40px) and 34pt medallion (34–68px) stay at 0.0
        float heroLOD = smoothstep(76.0, 180.0, sizePx);
        float clarity = small * 2.0 / max(sizePx * 0.5, 1.0);
        float z = sqrt(max(0.0, 1.0 - r * r));
        float2 n = p / max(r, 0.00001);
        float fr = orbPwr(1.0 - z, 3.0);

        float uDay = clamp(in.params1.x, 0.0, 1.0);
        float e = clamp(in.params1.y, 0.0, 1.0);
        float uTime = in.params1.z;
        int projB = clamp(int(round(in.params1.w)), 0, 12);

        // Unpack Living Orb state from existing 96-byte UIInstance fields (100% legacy-safe, zero-morph unambiguous via bit 8)
        int projPacked = int(round(max(0.0, in.fillColor.x)));
        bool hasExplicitPayload = (projPacked & 256) != 0;
        bool hasMorphPayload = hasExplicitPayload || (in.params0.y > 0.0001) || (in.fillColor.x > 0.0001) || (in.fillColor.y > 0.0001);
        int projA = hasMorphPayload ? clamp(projPacked & 15, 0, 12) : projB;
        int eyeColorIdx = hasMorphPayload ? clamp((projPacked >> 4) & 15, 0, 6) : 0;
        int vesselFinish = hasMorphPayload ? ((projPacked >> 9) & 3) : 0;
        float uMorph = hasMorphPayload ? saturate(in.params0.y) : 1.0;

        float packedEmote = max(0.0, in.fillColor.y);
        int emoteInt = int(floor(packedEmote));
        int emoteA = clamp(emoteInt & 15, 0, 12);
        int emoteB = (hasMorphPayload || emoteInt >= 16) ? clamp((emoteInt >> 4) & 15, 0, 12) : emoteA;
        int squashQ = (emoteInt >> 8) & 63;
        float eyeSquash = (squashQ == 0) ? 1.0 : mix(0.68, 1.32, float(squashQ - 1) / 62.0);
        float sqY = sqrt(clamp(eyeSquash, 0.68, 1.32));
        float2 uEyeSquash = float2(1.0 / sqY, sqY);
        // Match `heroLOD` (smoothstep(76, 180, sizePx)) so 20pt Retina (40px) and 34pt Retina (68px) stay at 0.0
        float heroEyeLOD = heroLOD;
        float emoteMorph = (emoteA == emoteB) ? 1.0 : saturate(fract(packedEmote) / 0.995);

        float3 uHeadRot = float3(in.fillColor.z, in.fillColor.w, in.borderColor.x);
        float2 uEyeGaze = float2(in.borderColor.z, in.borderColor.w);
        float2 uTilt = clamp(float2(uHeadRot.x, uHeadRot.y) * 0.8, float2(-1.0), float2(1.0));

        // Biological blink: explicit when borderColor.y >= 0, automatic subtle cycle when < 0
        float blinkRaw = in.borderColor.y;
        float2 blinkLR;
        if (blinkRaw < -0.1) {
            float cyc = fract(uTime * 0.24);
            float b = smoothstep(0.94, 0.965, cyc) * (1.0 - smoothstep(0.965, 0.995, cyc));
            blinkLR = float2(b, b * 0.94);
        } else {
            float b = saturate(blinkRaw);
            blinkLR = float2(b, saturate(b * 1.04 - 0.02));
        }

        float swing = 0.08 * sin(uTime * 0.55);
        float2 keyDir  = normalize(float2(-0.52 + swing, 0.85) + 0.26 * uTilt);
        float2 kickDir = normalize(float2( 0.74, -0.67 + swing) - 0.15 * uTilt);
        float key  = orbPwr(dot(n, keyDir), 14.0);
        float kick = orbPwr(dot(n, kickDir), 20.0);

        // Universal 3D spherical projection shared by ALL 8 cognitive projections
        float facing = 1.0;
        float2 sphUV = livingSphereFaceCoords(p, z, uHeadRot, facing);

        float m = (projA == projB) ? 1.0 : saturate(uMorph);
        float midLiquid = (projA == projB) ? 0.0 : sin(m * PI);
        float swirlDir = (projB > projA) ? 1.0 : -1.0;
        float twistAng = midLiquid * swirlDir * 0.42 * (1.0 - 0.45 * r);
        float2 pAdv = orbRot2(twistAng, p);
        float facingAdv = 1.0;
        float2 sphAdv = livingSphereFaceCoords(pAdv, z, uHeadRot, facingAdv);

        // Isolate progress scalar from Eyes vocal breath when morphing between Eyes (7) and Progress Arc (8)
        float eA = (projA == 7 && projB == 8) ? 0.0 : e;
        float eB = (projB == 7 && projA == 8) ? 0.0 : e;
        LivingField F;
        if (projA == projB || m >= 0.999) {
            F = livingEvalField(projB, p, r, z, small, sphUV, facing, uTime, eB, uTilt, emoteA, emoteB, emoteMorph, blinkLR, uEyeSquash, heroEyeLOD, eyeColorIdx);
        } else if (m <= 0.001) {
            F = livingEvalField(projA, p, r, z, small, sphUV, facing, uTime, eA, uTilt, emoteA, emoteB, emoteMorph, blinkLR, uEyeSquash, heroEyeLOD, eyeColorIdx);
        } else {
            LivingField FA = livingEvalField(projA, pAdv, r, z, small, sphAdv, facingAdv, uTime, eA, uTilt, emoteA, emoteB, emoteMorph, blinkLR, uEyeSquash, heroEyeLOD, eyeColorIdx);
            LivingField FB = livingEvalField(projB, pAdv, r, z, small, sphAdv, facingAdv, uTime, eB, uTilt, emoteA, emoteB, emoteMorph, blinkLR, uEyeSquash, heroEyeLOD, eyeColorIdx);
            F = livingMorphFields(FA, FB, m, midLiquid);
        }

        // 1. Constant Liquid Glass Vessel (Smoked Obsidian in Dark <-> Tactile Solid Ceramic-Opal in Light!)
        float2 qGlass = p - 0.08 * uTilt;
        float lip = orbProfile(depth, 0.28);
        float3 darkVessel = float3(0.014, 0.017, 0.025)
                          + 0.042 * orbBell((qGlass.x + 0.20) / 0.62) * orbBell((qGlass.y - 0.72) / 0.30);
        // Sculpted solid porcelain-opal 3D sphere shading (tangible matte-gloss ceramic feel, zero cloudy haze!)
        float3 sphereN = normalize(float3(qGlass.x, qGlass.y, max(0.08, z)));
        float3 studioL = normalize(float3(-0.42, 0.62, 0.66));
        float ndl = saturate(dot(sphereN, studioL));
        float3 opalVessel = mix(float3(0.79, 0.815, 0.86), float3(0.968, 0.972, 0.982), pow(ndl, 0.78));
        // Subtle lower bounce light for physical studio sphere grounding
        opalVessel += float3(0.045, 0.048, 0.055) * smoothstep(0.15, 0.92, -qGlass.y) * (0.4 + 0.6 * z);
        // Continuous state-driven optical finish blend (0 = seamless visualization-driven morph; 1..3 = explicit override)
        float4 vMix = F.vesselMix;
        if (vesselFinish == 1) {
            vMix = float4(0.0, 1.0, 0.0, 0.0);
        } else if (vesselFinish == 2) {
            vMix = float4(0.0, 0.0, 1.0, 0.0);
        } else if (vesselFinish == 3) {
            vMix = float4(0.0, 0.0, 0.0, 1.0);
        }
        float vAlt = vMix.y + vMix.z + vMix.w;
        if (vAlt > 0.001) {
            float3 darkBase = darkVessel;
            float3 opalBase = opalVessel;
            float3 darkAcc = darkBase * vMix.x;
            float3 opalAcc = opalBase * vMix.x;
            if (vMix.y > 0.001) {
                // Mercury: liquid-silver chrome luster & crisp metallic specular highlight
                float chromeBand = orbBell((qGlass.y - 0.16 + 0.18 * qGlass.x) / 0.34);
                float metalSpec = pow(ndl, 2.4);
                float3 dM = mix(float3(0.078, 0.084, 0.098), float3(0.245, 0.265, 0.300), 0.44 * chromeBand + 0.56 * metalSpec)
                          + 0.095 * orbBell((qGlass.x + 0.20) / 0.54) * orbBell((qGlass.y - 0.72) / 0.26);
                float3 oM = mix(float3(0.70, 0.73, 0.78), float3(0.975, 0.982, 0.996), pow(ndl, 0.92))
                          + float3(0.055, 0.062, 0.072) * chromeBand * (0.45 + 0.55 * z);
                darkAcc += dM * vMix.y;
                opalAcc += oM * vMix.y;
            }
            if (vMix.z > 0.001) {
                // Quartz: airy frosted crystalline luminance & delicate milky refraction
                float milky = 0.56 + 0.44 * z;
                float3 dQ = mix(float3(0.072, 0.080, 0.098), float3(0.168, 0.184, 0.214), milky * (0.52 + 0.48 * ndl))
                          + 0.075 * orbBell((qGlass.x + 0.16) / 0.68) * orbBell((qGlass.y - 0.68) / 0.34);
                float3 oQ = mix(float3(0.86, 0.885, 0.922), float3(0.992, 0.995, 1.00), pow(ndl, 0.68))
                          + float3(0.042, 0.046, 0.056) * (1.0 - r * 0.45);
                darkAcc += dQ * vMix.z;
                opalAcc += oQ * vMix.z;
            }
            if (vMix.w > 0.001) {
                // Bronze: warm sculptural brushed-bronze titanium tone
                float brushSheen = 0.40 + 0.60 * pow(ndl, 1.15);
                float3 dB = mix(float3(0.048, 0.041, 0.036), float3(0.142, 0.118, 0.096), brushSheen)
                          + float3(0.052, 0.043, 0.035) * orbBell((qGlass.x + 0.20) / 0.60) * orbBell((qGlass.y - 0.72) / 0.30);
                float3 oB = mix(float3(0.755, 0.722, 0.682), float3(0.938, 0.916, 0.886), pow(ndl, 0.80))
                          + float3(0.040, 0.034, 0.028) * smoothstep(0.15, 0.92, -qGlass.y) * (0.4 + 0.6 * z);
                darkAcc += dB * vMix.w;
                opalAcc += oB * vMix.w;
            }
            darkVessel = darkAcc;
            opalVessel = opalAcc;
        }
        float3 clearGlass = mix(darkVessel, opalVessel, uDay);

        float bowl = smoothstep(-0.10, 0.96, -qGlass.y + 0.08 * z);
        float liveRefract = mix(0.46, 0.56, uDay) * smoothstep(26.0, 84.0, sizePx);
        float bowlVis = 1.0 - 0.42 * liveRefract;
        clearGlass += bowl * F.pearlBowl * bowlVis * mix(0.17, 0.02, uDay)
                    * (0.58 + 0.42 * z + 0.14 * orbBell(qGlass.x / 0.55)) * float3(0.92, 0.95, 1.0);

        float3 envAbsorb = float3(0.0);
        if (liveRefract > 0.001) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            constexpr sampler sMip(mag_filter::linear, min_filter::linear, mip_filter::linear, address::clamp_to_edge);
            float bendPx = radPx * (0.14 * r * z + 0.32 * lip);
            float dispPx = radPx * (0.004 + 0.014 * lip + 0.007 * fr);
            float2 screenN = float2(n.x, -n.y);
            float2 sMax = max(passU.sceneMaxUV, float2(0.001));
            float2 bMax = max(passU.blurMaxUV, float2(0.001));
            float2 normR = clamp(in.screenUV - screenN * (bendPx + dispPx) * in.invRes, float2(0.001), float2(0.999));
            float2 normG = clamp(in.screenUV - screenN * (bendPx         ) * in.invRes, float2(0.001), float2(0.999));
            float2 normB = clamp(in.screenUV - screenN * (bendPx - dispPx) * in.invRes, float2(0.001), float2(0.999));
            float2 uvR = clamp(normR * passU.sceneUVScale, float2(0.0), sMax);
            float2 uvG = clamp(normG * passU.sceneUVScale, float2(0.0), sMax);
            float2 uvB = clamp(normB * passU.sceneUVScale, float2(0.0), sMax);
            float3 sharpBg = float3(
                sceneTex.sample(s, uvR).r,
                sceneTex.sample(s, uvG).g,
                sceneTex.sample(s, uvB).b
            );
            float3 blurBg = blurTex.sample(sMip, clamp(normG * passU.blurUVScale, float2(0.0005), bMax), level(1.4)).rgb;
            float3 bg = mix(blurBg, sharpBg, 0.76 + 0.24 * lip);
            float clarityMask = mix(0.54, 0.82, bowl) * (0.76 + 0.24 * z);
            float3 refractedTarget = mix(bg * (0.92 + 0.14 * bowl) + 0.04 * fr, bg * 0.96 + float3(0.025), uDay);
            clearGlass = mix(clearGlass, refractedTarget, liveRefract * clarityMask);

            // Live backdrop environmental color absorption: sample coarse blurred scene at orb center
            // so the glass rim & lower bowl gently adopt the real surrounding hue without muddying Light Opal
            float2 centerNormUV = clamp((in.rect.xy + halfSize) * in.invRes, float2(0.001), float2(0.999));
            float3 envRaw = blurTex.sample(sMip, clamp(centerNormUV * passU.blurUVScale, float2(0.0005), bMax), level(2.8)).rgb;
            float envLum = dot(envRaw, float3(0.2126, 0.7152, 0.0722));
            envAbsorb = clamp(mix(float3(envLum), envRaw, 1.35), 0.0, 1.0);
            clearGlass += envAbsorb * (bowl * (1.0 - uDay) * 0.065 * liveRefract);
        }

        clearGlass += mix(0.048, 0.022, uDay) * orbBell((qGlass.y + 0.82) / 0.13) * orbBell(qGlass.x / 0.46);
        float softbox = orbBell((z - 0.44 - 0.12 * n.x - 0.07 * uTilt.y) / 0.036);
        clearGlass += mix(0.14, 0.16, uDay) * (1.0 + 0.22 * heroLOD) * softbox * orbPwr(n.y, 11.0) * orbBell((n.x + 0.22 - 0.22 * uTilt.x) / 0.40);
        // Subtle environmental Fresnel rim bounce on larger glass spheres (dark obsidian picks up subtle room glow)
        clearGlass += envAbsorb * fr * (1.0 - uDay) * 0.14 * liveRefract * (0.35 + 0.65 * (key + kick));
        clearGlass += fr * mix(0.09, -0.065, uDay) * (0.35 + 0.65 * (key + kick + abs(n.y) * 0.45));

        float3 darkDomeObsidian = float3(0.012, 0.014, 0.020)
                                + 0.065 * orbBell((p.x + 0.20) / 0.65) * orbBell((p.y - 0.66) / 0.34);
        // In Light Opal, upper hemisphere is a clean sculpted cool-porcelain shade (zero dark mud, zero glow!)
        float3 darkDomeOpal = mix(float3(0.81, 0.835, 0.88), float3(0.92, 0.932, 0.955), pow(ndl, 0.85));
        if (vAlt > 0.001) {
            float3 dDomeBase = darkDomeObsidian;
            float3 oDomeBase = darkDomeOpal;
            float3 dDomeAcc = dDomeBase * vMix.x;
            float3 oDomeAcc = oDomeBase * vMix.x;
            if (vMix.y > 0.001) {
                dDomeAcc += mix(dDomeBase, float3(0.14, 0.155, 0.18), 0.55) * vMix.y;
                oDomeAcc += mix(oDomeBase, float3(0.86, 0.885, 0.93), 0.42) * vMix.y;
            }
            if (vMix.z > 0.001) {
                dDomeAcc += mix(dDomeBase, float3(0.13, 0.145, 0.175), 0.50) * vMix.z;
                oDomeAcc += mix(oDomeBase, float3(0.94, 0.955, 0.98), 0.55) * vMix.z;
            }
            if (vMix.w > 0.001) {
                dDomeAcc += mix(dDomeBase, float3(0.11, 0.092, 0.076), 0.58) * vMix.w;
                oDomeAcc += mix(oDomeBase, float3(0.87, 0.84, 0.80), 0.50) * vMix.w;
            }
            darkDomeObsidian = dDomeAcc;
            darkDomeOpal = oDomeAcc;
        }
        float3 darkDome = mix(darkDomeObsidian, darkDomeOpal, uDay);
        float3 col = mix(clearGlass, darkDome, F.darkSide * (1.0 - F.solid));

        // 2. Unified Chromatic Prism Optics (Additive Plasma in Dark <-> Full-Bodied Blown-Glass Ribbons in Light!)
        float widthScale = mix(1.0, 0.96, uDay);
        float w1 = mix(F.wSpine * 2.2, F.wSpine, F.front1) * widthScale;
        float w2 = mix(F.wSpine * 2.2, F.wSpine, F.front2) * widthScale;
        float disp = F.wDisp * mix(1.0, 0.92, uDay);

        float g1W = exp(-((F.d1 + disp * 0.75) * (F.d1 + disp * 0.75)) / ((w1 * 1.75) * (w1 * 1.75)));
        float g1G = exp(-((F.d1 + disp * 0.32) * (F.d1 + disp * 0.32)) / ((w1 * 1.45) * (w1 * 1.45)));
        float g1S = exp(-( F.d1                *  F.d1               ) / ((w1 * 0.92) * (w1 * 0.92)));
        float g1C = exp(-((F.d1 - disp * 0.95) * (F.d1 - disp * 0.95)) / ((w1 * 2.15) * (w1 * 2.15)));
        float g1D = exp(-((F.d1 - disp * 2.30) * (F.d1 - disp * 2.30)) / ((w1 * 3.90) * (w1 * 3.90)));

        float g2W = exp(-((F.d2 + disp * 0.75) * (F.d2 + disp * 0.75)) / ((w2 * 1.75) * (w2 * 1.75)));
        float g2S = exp(-( F.d2                *  F.d2               ) / ((w2 * 0.96) * (w2 * 0.96)));
        float g2C = exp(-((F.d2 - disp * 0.95) * (F.d2 - disp * 0.95)) / ((w2 * 2.15) * (w2 * 2.15)));
        float g2D = exp(-((F.d2 - disp * 2.20) * (F.d2 - disp * 2.20)) / ((w2 * 3.80) * (w2 * 3.80)));

        float crossing = (g1S * F.mask1) * (g2S * F.mask2);
        float waveWeight = 1.0 - 0.86 * F.fillGlow;
        float k1 = F.mask1 * F.bright1 * waveWeight;
        float k2 = F.mask2 * F.bright2 * waveWeight;

        float ePrism = (projA == 8 || projB == 8) ? 0.0 : e;
        float3 prism = float3(0.0);
        prism += F.warm  * (g1W * k1 * 0.88 + g2W * k2 * 0.72);
        prism += F.gold  * (g1G * k1 * 0.62 + crossing * 0.55 * waveWeight);
        prism += F.cyan  * (g1C * k1 * 0.94 + g2C * k2 * 0.78);
        prism += F.deep  * (g1D * k1 * 0.82 + g2D * k2 * 0.68) * (0.48 + 0.72 * ePrism);
        prism += F.spine * (g1S * k1 * 0.86 + g2S * k2 * 0.64 + crossing * 1.45 * waveWeight);

        // Superspace Companion Eye Optics (Crisp Optical Jewel Silhouette in both Dark Obsidian & Light Opal!)
        float eyeBody = 0.0;
        float3 eyeLit = float3(0.0);
        float opalEyeHaloW = 0.0;
        float3 opalEyeHaloCol = float3(0.0);
        if (F.fillGlow > 0.001) {
            // Razor-crisp eye silhouettes in BOTH Dark Obsidian and Light Opal (zero blurry bloom wash!)
            float feather = mix(0.0055, 0.0042, uDay) + 0.008 * small;
            float e1 = (1.0 - smoothstep(-feather, feather, F.d1)) * F.mask1;
            float e2 = (1.0 - smoothstep(-feather, feather, F.d2)) * F.mask2;
            eyeBody = max(e1, e2);

            bool isLeft = (F.d1 < F.d2);
            float dEye = isLeft ? F.d1 : F.d2;
            float side = isLeft ? -1.0 : 1.0;
            float2 localEye = isLeft ? F.eyeL : F.eyeR;
            LivingEyeRig rig = livingEvalEyeRig(side, emoteA, emoteB, emoteMorph);

            float isHappy     = livingEmoteWeight(1, emoteA, emoteB, emoteMorph);
            float isWink      = livingEmoteWeight(2, emoteA, emoteB, emoteMorph);
            float isThinking  = livingEmoteWeight(4, emoteA, emoteB, emoteMorph);
            float isAmazed    = livingEmoteWeight(5, emoteA, emoteB, emoteMorph);
            float isLove      = livingEmoteWeight(7, emoteA, emoteB, emoteMorph);
            float isDizzy     = livingEmoteWeight(8, emoteA, emoteB, emoteMorph);
            float isJoyful    = livingEmoteWeight(10, emoteA, emoteB, emoteMorph);
            float isSurprised = livingEmoteWeight(12, emoteA, emoteB, emoteMorph);
            float isWarm      = saturate(isHappy + isWink * 0.78 + isLove + isJoyful * 0.88);
            float isSolidLens = (1.0 - rig.happyArc) * (1.0 - rig.chevronShape) * (1.0 - rig.spiralShape);

            // Sculpted convex Pixar cabochon lens depth + twin studio specular catchlights
            // (ascending smoothstep edges only — deterministic across Metal & GLSL)
            float rimT = smoothstep(-0.095, 0.006, dEye);
            float lowerGrad = 1.0 - smoothstep(-0.18, 0.08, localEye.y);
            float upperDome = smoothstep(-0.04, 0.18, localEye.y);
            float subBounce = (1.0 - smoothstep(-0.15, -0.01, localEye.y)) * smoothstep(-0.075, -0.010, dEye) * isSolidLens;

            // Twin studio catchlights tracking subtle optical eye gaze parallax (upward-right ponder drift on Thinking; enlarged on Surprised)
            float2 gazeShift = uEyeGaze * 0.055 + float2(0.030, 0.034) * isThinking;
            float2 c1Pos = gazeShift + mix(float2(-0.044, 0.070), float2(-0.056, 0.054), isLove);
            float c1Rad = (0.044 + 0.010 * small) * (1.0 - 0.16 * isLove + 0.40 * isSurprised);
            float catch1 = (1.0 - smoothstep(c1Rad * 0.56, c1Rad, length(localEye - c1Pos))) * isSolidLens;

            float2 c2Pos = gazeShift + mix(float2(0.042, -0.054), float2(0.046, -0.036), isLove);
            float c2Rad = 0.022 * (1.0 + 0.42 * isSurprised);
            float catch2 = (1.0 - smoothstep(c2Rad * 0.48, c2Rad, length(localEye - c2Pos))) * isSolidLens * heroEyeLOD;

            float2 focusPos = gazeShift + float2(-0.022, 0.046);
            float innerCaustic = orbBell(length(localEye - focusPos) / 0.140) * isSolidLens;

            LivingEyeColorPalette ep = livingGetEyeColorPalette(eyeColorIdx);
            float customEye = (eyeColorIdx != 0) ? 1.0 : 0.0;

            // Dark Obsidian: luminous sculpted liquid-crystal lens with crisp silhouette and gleaming twin catchlights
            float3 darkTint = mix(F.cyan, F.gold, 0.42 * isWarm * (1.0 - customEye * 0.55));
            float3 darkCore = mix(F.spine, darkTint, 0.30 + 0.36 * rimT + 0.28 * upperDome * isSolidLens);
            float lidEdge = 1.0 - smoothstep(rig.upLid - 0.065, rig.upLid + 0.02, localEye.y);
            darkCore *= mix(0.84, 1.0, lidEdge);

            float3 eyeSurfaceDark = darkCore * (0.86 + 0.14 * innerCaustic)
                                  + mix(F.cyan, F.gold, 0.45 * isWarm * (1.0 - customEye * 0.55)) * (0.26 * subBounce)
                                  + F.spine * (catch1 * 0.74 + catch2 * 0.46 + isAmazed * 0.22 * orbBell(length(localEye) / 0.12));
            float3 eyeLitDark = clamp(eyeSurfaceDark * (0.95 + 0.08 * F.bright1), 0.0, 1.0);

            // Light Opal: glossy sculpted jewel cabochon lenses with luminous lower subsurface crescent
            // & razor-crisp twin pure-white studio catchlights (adapts cleanly to chosen `eyeColorIdx`)
            float3 opalBase = ep.opalBase;
            float3 opalRim  = ep.opalRim;
            float3 amazedBase = mix(float3(0.14, 0.42, 0.96), mix(ep.opalBase, ep.opalRim, 0.58), customEye);
            float3 amazedRim  = mix(float3(0.46, 0.84, 1.00), mix(ep.opalRim, float3(1.0), 0.32), customEye);
            opalBase = mix(opalBase, amazedBase, isAmazed);
            opalRim  = mix(opalRim,  amazedRim,  isAmazed);
            opalBase = mix(opalBase, float3(0.92, 0.24, 0.48), isLove);
            opalRim  = mix(opalRim,  float3(1.00, 0.58, 0.76), isLove);
            opalBase = mix(opalBase, float3(0.42, 0.28, 0.88), isDizzy);
            opalRim  = mix(opalRim,  float3(0.66, 0.54, 0.99), isDizzy);
            opalRim  = mix(opalRim,  mix(float3(0.32, 0.68, 1.00), mix(ep.opalRim, float3(1.0), 0.22), customEye), isSurprised * 0.65);

            float3 eyeSurfaceLight = mix(opalBase, opalRim, 0.20 * rimT + 0.22 * lowerGrad)
                                   + opalRim * (0.34 * subBounce + 0.12 * innerCaustic)
                                   + float3(1.0) * (catch1 * 0.94 + catch2 * 0.64 + isAmazed * 0.22 * orbBell(length(localEye) / 0.11));
            float3 eyeLitLight = clamp(eyeSurfaceLight, 0.0, 1.0);
            eyeLit = mix(eyeLitDark, eyeLitLight, uDay);

            float outside = 1.0 - eyeBody;
            // Tight, restrained optical eye halo in Dark Obsidian so silhouettes (Happy, Wink, Joyful, Amazed) stay razor-clear!
            float haloNear = exp(-max(0.0, dEye) * max(0.0, dEye) / 0.0014) * outside;
            float haloFar  = exp(-max(0.0, dEye) * max(0.0, dEye) / 0.012)  * outside;
            float upperFringe = smoothstep(-0.04, 0.14, localEye.y);

            float3 haloWarm = mix(F.gold, F.warm, 0.45) * (0.12 + 0.18 * isWarm) * upperFringe;
            float3 haloCool = mix(F.cyan, F.gold, 0.30 * isWarm) * (0.16 * F.bright1) + F.deep * 0.20;
            prism += (haloWarm + haloCool) * haloNear * F.fillGlow
                   + mix(F.deep, F.warm, 0.24 * isWarm) * haloFar * (0.16 * F.fillGlow);

            // Whisper-tight 1.5px glass contact meniscus in Light Opal
            float contactBevel = exp(-max(0.0, dEye) * max(0.0, dEye) / 0.00055) * outside;
            opalEyeHaloW = contactBevel * 0.07 * F.fillGlow;
            opalEyeHaloCol = mix(opalRim, float3(0.62, 0.68, 0.78), 0.55);
        }

        // Breathing focal jewel bead for Orchestrating (4) & Needs you (6)
        float sparkW = ((projA == 4 || projA == 6) ? (1.0 - m) : 0.0)
                     + ((projB == 4 || projB == 6) ? m : 0.0);
        float focalSpark = 0.0;
        float focalGlint = 0.0;
        if (sparkW > 0.001) {
            float2 fp = p - 0.05 * uTilt;
            float rq = length(fp);
            focalSpark = (1.0 - smoothstep(0.036, 0.072, rq)) * sparkW;
            focalGlint = orbBell(length(fp - float2(-0.014, 0.018)) / 0.026) * sparkW;
            prism += F.spine * orbBell(rq / (0.055 + 0.025 * e)) * 0.95 * sparkW;
            prism += F.gold  * orbBell(rq / (0.145 + 0.045 * e)) * 0.45 * sparkW;
        }

        // Warm incandescent tungsten interior glow & soft radiant aura for Eureka Lightbulb (12)
        float eurekaW = ((projA == 12) ? (1.0 - m) : 0.0) + ((projB == 12) ? m : 0.0);
        float eurekaInnerHalo = 0.0;
        if (eurekaW > 0.001) {
            float2 bulbC = sphUV * 0.78 - float2(0.0, 0.14);
            float er = length(bulbC);
            float ePulse = 0.94 + 0.06 * sin(uTime * 3.4);
            float insideBulb = (1.0 - smoothstep(-0.035, 0.055, F.d1)) * facing;
            // Soft smooth radiant warm aura around the bulb (no spiky strokes) + incandescent filament core
            prism += float3(1.00, 0.78, 0.22) * (orbBell(er / (0.46 * ePulse)) * 0.44 + insideBulb * 0.48) * eurekaW;
            prism += float3(1.00, 0.96, 0.80) * orbBell(er / (0.14 * ePulse)) * 0.88 * eurekaW;
            eurekaInnerHalo = (orbBell(er / (0.34 * ePulse)) * 0.46 + insideBulb * 0.34) * eurekaW;
        }

        // Dark Obsidian additive composition
        float3 light = 1.0 - exp(-prism * 1.14);
        float3 colDark = col + (1.0 - 0.72 * col) * light;

        // Light Opal (`uDay = 1.0` ONLY — Dark mode untouched!): true pearlescent opal gemstone iridescence
        // Smooth 4-stop cool-to-rose opal spectrum (Glacier Sky -> Sapphire -> Orchid-Violet -> Petal Rose)
        // flowing naturally along the 3D sphere curvature (zero orange+blue split, zero monochrome, zero mud!).
        float wS = (g1S * k1 + g2S * k2) + crossing * 1.05 * waveWeight;
        float wW = (g1W * k1 * 0.84 + g2W * k2 * 0.68) + g1G * k1 * 0.54;
        float wC = (g1C * k1 * 0.92 + g2C * k2 * 0.74);
        float wD = (g1D * k1 * 0.52 + g2D * k2 * 0.42) * (0.50 + 0.50 * ePrism);

        float isAmberField = saturate(F.warm.r - F.cyan.b);
        float coolBias = smoothstep(-0.42, 0.42, (wC + wD) - wW);

        // 4 hand-tuned pearlescent opal gemstone stops (guaranteed luminous & mud-free at every angle)
        float3 opalSky    = float3(0.18, 0.74, 0.98);
        float3 opalSapph  = float3(0.32, 0.48, 0.98);
        float3 opalOrchid = float3(0.66, 0.40, 0.96);
        float3 opalRose   = float3(0.95, 0.44, 0.72);

        float opalT = fract(0.22 + p.x * 0.34 - p.y * 0.22 + 0.24 * coolBias + 0.06 * sin(uTime * 0.42));
        float3 opalSpec;
        if (opalT < 0.25) {
            opalSpec = mix(opalSky, opalSapph, opalT * 4.0);
        } else if (opalT < 0.50) {
            opalSpec = mix(opalSapph, opalOrchid, (opalT - 0.25) * 4.0);
        } else if (opalT < 0.75) {
            opalSpec = mix(opalOrchid, opalRose, (opalT - 0.50) * 4.0);
        } else {
            opalSpec = mix(opalRose, opalSky, (opalT - 0.75) * 4.0);
        }

        // Rich directional molten-amber -> sunlit honey-gold palette for Needs you (`isAmberField`)
        float sunAngle = saturate(0.5 + 0.48 * (-p.x * 0.65 + p.y * 0.75));
        float3 amberFlank = mix(float3(0.92, 0.34, 0.05), float3(1.00, 0.64, 0.14), sunAngle * 0.65 + 0.35 * coolBias);
        float3 amberCore  = mix(float3(0.96, 0.44, 0.06), float3(1.00, 0.78, 0.24), sunAngle);

        // Subtle deeper jewel core along the ribbon spine for sculptural 3D contrast
        float3 opalCore  = mix(opalSpec * 0.76, opalSapph * 0.88, 0.35);
        float3 bandHue   = mix(opalSpec, amberFlank, isAmberField);
        float3 spineTint = mix(opalCore, amberCore, isAmberField);
        float3 opalInk   = mix(bandHue, spineTint, saturate(wS * 0.60));

        // Crisp luminous white-gold crest highlight along each ring/ribbon centerline (especially vivid on Needs you!)
        float crest1 = exp(-(F.d1 * F.d1) / max(0.00028, (w1 * 0.42) * (w1 * 0.42))) * k1;
        float crest2 = exp(-(F.d2 * F.d2) / max(0.00028, (w2 * 0.42) * (w2 * 0.42))) * k2;
        float ringCrest = saturate(crest1 + crest2);

        float rawDens = wS * 1.52 + wW * 0.64 + wC * 0.72 + wD * 0.34;
        float opalAlpha = 1.0 - exp(-rawDens * 1.16);
        float3 colLight = mix(col, clamp(opalInk, 0.0, 1.0), saturate(opalAlpha * 0.88));
        // Sunlit white-gold specular filament along the crest of each ring
        float3 crestCol = mix(float3(1.0, 0.995, 1.0), float3(1.0, 0.985, 0.90), isAmberField);
        colLight = mix(colLight, crestCol, saturate(ringCrest * mix(0.32, 0.74, isAmberField) * waveWeight));
        // 3D specular jewel center bead (glossy sapphire or molten amber pearl with crisp white catchlight!)
        float3 beadBase = mix(opalSapph * 0.86, float3(0.96, 0.42, 0.06), isAmberField);
        colLight = mix(colLight, beadBase, saturate(focalSpark * 0.92));
        colLight = mix(colLight, float3(1.0, 0.99, 0.94), saturate(focalGlint * 0.88));
        colLight = mix(colLight, float3(1.00, 0.86, 0.36), saturate(eurekaInnerHalo * 0.65));
        colLight = mix(colLight, opalEyeHaloCol, saturate(opalEyeHaloW));
        colLight += float3(1.0, 0.995, 0.995) * saturate(crossing * 0.44) * waveWeight;

        col = mix(colDark, colLight, uDay);

        if (F.fillGlow > 0.001) {
            col = mix(col, eyeLit, eyeBody * F.fillGlow * F.mask1);
        }

        // 3. Continuous 3D Ferrofluid Liquid-Obsidian Solidification on `F.d1 <= 0`
        if (F.solid > 0.001) {
            float t = uTime * 0.56;
            float insideDrop = 1.0 - smoothstep(-0.028, 0.022, F.d1);
            float edgeT = saturate(1.0 + F.d1 / 0.46);
            float zMorph = sqrt(max(0.0, 1.0 - edgeT * edgeT));
            float2 gradD = float2(dfdx(F.d1), -dfdy(F.d1));
            float2 gNorm = length(gradD) > 1e-5 ? normalize(gradD) : n;
            float3 NMorph = normalize(float3(gNorm * edgeT, max(0.08, zMorph)));
            float3 N = normalize(mix(NMorph, F.N3, F.solid * F.solid));
            float3 R = reflect(float3(0.0, 0.0, -1.0), N);
            float fres = orbPwr(1.0 - max(0.0, zMorph), 2.5);

            float2 refUV = orbRot2(0.42 + 0.18 * sin(t * 0.45) + 0.28 * uTilt.x, R.xy);
            float ribbonTop  = orbBell((refUV.y - 0.56 - 0.14 * sin(refUV.x * 2.4 + t * 0.55)) / 0.15) * orbBell((refUV.x + 0.12) / 0.62);
            float ribbonLow  = orbBell((refUV.y + 0.52 + 0.12 * cos(refUV.x * 2.2 - t * 0.48)) / 0.19) * orbBell((refUV.x - 0.14) / 0.68);
            float ribbonSide = orbBell((refUV.x - 0.62) / 0.16) * orbBell((refUV.y + 0.08) / 0.52);

            float3 irid = mix(F.cyan, F.warm, smoothstep(-0.55, 0.55, N.x * cos(t * 0.35) + N.y * sin(t * 0.35)));
            float3 dropCol = float3(0.014, 0.016, 0.024) + 0.022 * uDay;
            dropCol += F.deep * 0.36 * orbPwr(max(0.0, -N.y), 2.2);
            dropCol += mix(F.gold, F.spine, 0.72) * ribbonTop * (0.98 + 0.32 * e);
            dropCol += F.cyan * ribbonLow * 0.92;
            dropCol += F.warm * ribbonSide * 0.78;
            dropCol += mix(irid, F.spine, 0.44) * fres * (0.90 + 0.65 * e);

            col *= 1.0 - uDay * 0.16 * F.solid * orbBell(length(p - float2(0.0, -0.10)) / 0.58) * (1.0 - insideDrop);
            col = mix(col, clamp(dropCol, 0.0, 1.0), insideDrop * F.solid);
        }

        // 4. Constant Photographic Directional Glass Bevel
        float3 edgeCol = mix(F.cyan, F.warm, smoothstep(-0.42, 0.42, n.x));
        float rimWave = orbBell(F.d1 / 0.16) * F.mask1 * smoothstep(0.72, 0.99, r);
        float cBoost = saturate(rimWave + 0.24 * midLiquid);
        float3 bounce = mix(F.cyan, F.warm, smoothstep(-0.3, 0.3, F.d1)) * (0.28 + 0.62 * cBoost);

        float bevel = max(0.010, 0.54 * px + 0.23 * clarity);
        float dirMask = 0.03 + 0.44 * key + 0.40 * kick + 0.16 * orbPwr(abs(n.x), 2.2) + 0.42 * cBoost;
        float3 rim = dirMask * (0.50 + 0.50 * edgeCol) + 0.36 * bounce;
        col += rim * orbBell((depth - max(0.009, 0.45 * bevel)) / bevel) * mix(1.0, 0.32, uDay);

        float3 fringe = (depth - float3(0.011, 0.019, 0.027)) / 0.013;
        col += (0.13 + 0.16 * cBoost) * edgeCol * exp(-fringe * fringe) * (0.28 + 0.72 * abs(n.x)) * mix(1.0, 0.38, uDay);
        // Sculpted silver-quartz contact rim in Light Opal so the bright orb separates cleanly off Nordic Daylight
        float opalRim = smoothstep(0.86, 0.995, r) * (0.16 + 0.14 * orbPwr(max(0.0, -n.y), 1.4));
        col = mix(col, col * float3(0.75, 0.78, 0.85), uDay * opalRim);
        col += 0.30 * orbBell((depth - 0.012) / bevel) * orbPwr(dot(n, keyDir), 90.0);
        if (vAlt > 0.001) {
            if (vMix.y > 0.001) {
                float metalRim = orbBell((depth - 0.014) / max(bevel, 0.014)) * (0.24 * key + 0.18 * kick + 0.22 * fr);
                col += float3(0.92, 0.96, 1.00) * metalRim * mix(0.68, 0.32, uDay) * vMix.y;
            }
            if (vMix.z > 0.001) {
                float quartzRim = smoothstep(0.74, 0.98, r) * (0.12 + 0.14 * key);
                col += float3(0.95, 0.97, 1.00) * quartzRim * mix(0.45, 0.22, uDay) * vMix.z;
            }
            if (vMix.w > 0.001) {
                float bronzeRim = orbBell((depth - 0.014) / max(bevel, 0.014)) * (0.20 * key + 0.14 * kick);
                col += float3(0.92, 0.82, 0.70) * bronzeRim * mix(0.55, 0.24, uDay) * vMix.w;
            }
        }
        col *= 1.0 - uDay * (0.20 + 0.10 * small) * smoothstep(0.955, 1.0, r);

        col += (ignDither(in.pixelPos) - 0.5) * (1.2 / 255.0);
        float alpha = smoothstep(-0.5 * px, 0.5 * px, depth);
        return float4(clamp(col, 0.0, 1.0), alpha * opacity);
    }

    // Mode 1: True Optical Liquid Glass powered by ZeroKit's 6-mip .rgba16Float 13-tap Gaussian pyramid,
    // tuned to Superspace's Dark Obsidian & Light Opal smoked-crystal identity.
    // Exact analytical SDF outward normal, convex inward lens refraction of full-res `sceneTex` with
    // tangential RGB chromatic dispersion around the curved lip, continuous multi-LOD optical frost
    // (jewel-clear on slim pills, velvety frosted on large text-bearing cards with zero text bleed),
    // wide-LOD ambient edge bleed, subtle perpendicular rim depth, and diagonal corner catchlights.
    if (mode == 1) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        constexpr sampler sMip(mag_filter::linear, min_filter::linear, mip_filter::linear, address::clamp_to_edge);
        float lightMode = in.params1.x;
        float glassStrength = clamp(in.params1.y, 0.0, 1.0);

        float3 sdfN = sdSquircleWithNormal(in.localPos, halfSize, radius);
        float2 normal = sdfN.yz;
        float depth = max(-sdfN.x, 0.0);

        // Convex lens bezel slope: peaks sharply at 1.0 at outer lip, drops smoothly to 0.0 across flat center
        float minHalf = max(min(halfSize.x, halfSize.y), 1.0);
        float bezelW = clamp(minHalf * 0.42, 8.0, 26.0);
        float t = clamp(depth / bezelW, 0.0, 1.0);
        float profile = 1.0 - sqrt(max(0.0, t * (2.0 - t)));

        // Inward optical pull along true SDF normal (convex lens bends background into curved glass rim)
        float2 pixelToUV = in.invRes;
        float bendPx = mix(10.0, 20.0, glassStrength) * profile;
        float2 refractNormUV = clamp(in.screenUV - normal * bendPx * pixelToUV, float2(0.001), float2(0.999));

        // Tangential RGB chromatic dispersion along the curved glass lip
        float2 tang = float2(normal.y, -normal.x);
        float fringePx = 2.4 * profile * glassStrength;
        float2 sMax = max(passU.sceneMaxUV, float2(0.001));
        float2 bMax = max(passU.blurMaxUV, float2(0.001));
        float2 bMin = float2(0.0005);
        float2 uvR = clamp((refractNormUV + tang * fringePx * pixelToUV) * passU.sceneUVScale, float2(0.0), sMax);
        float2 uvG = clamp(refractNormUV * passU.sceneUVScale, float2(0.0), sMax);
        float2 uvB = clamp((refractNormUV - tang * fringePx * pixelToUV) * passU.sceneUVScale, float2(0.0), sMax);

        float3 sharpRefracted;
        sharpRefracted.r = sceneTex.sample(s, uvR).r;
        sharpRefracted.g = sceneTex.sample(s, uvG).g;
        sharpRefracted.b = sceneTex.sample(s, uvB).b;

        // Continuous multi-LOD optical frost from the 6-mip .rgba16Float 13-tap Gaussian pyramid,
        // normalized in logical points across 1x/2x/3x displays: slim pills stay jewel-clear
        // (`rPt ≈ 4.5..12`) while large cards/modals frost cleanly (`rPt ≈ 16..34`).
        float backing = (in.params1.z > 0.5) ? in.params1.z : 2.0;
        float minHalfPt = minHalf / backing;
        float largeCardFrost = smoothstep(21.0, 48.0, minHalfPt);
        float innerLod = appleBlurRadiusToLod(mix(4.5, 16.0, largeCardFrost), backing);
        float deepLod = appleBlurRadiusToLod(mix(12.0, 34.0, largeCardFrost), backing);
        float2 refrBlurUV = clamp(refractNormUV * passU.blurUVScale, bMin, bMax);
        float2 centerBlurUV = clamp(in.screenUV * passU.blurUVScale, bMin, bMax);
        float3 innerBlur = blurTex.sample(sMip, refrBlurUV, level(innerLod)).rgb;
        float3 deepBlur = blurTex.sample(sMip, centerBlurUV, level(deepLod)).rgb;
        float3 blurSample = mix(innerBlur, deepBlur, mix(0.24, 0.54, largeCardFrost));

        // Crisp refracted `sceneTex` accents the curved optical lip & slim pills; large cards keep pure optical frost in center.
        float centerSharp = mix(mix(0.20, 0.28, lightMode), 0.0, largeCardFrost);
        float rimSharp = mix(0.88, 0.62, largeCardFrost);
        float sharpWeight = clamp(centerSharp + profile * (rimSharp - centerSharp), 0.0, 0.90);
        float3 opticalBg = mix(blurSample, sharpRefracted, sharpWeight);

        // Wide-LOD ambient edge bleed (ZeroKit optical depth): lets surrounding tones breathe into large glass edges
        if (largeCardFrost > 0.01) {
            float bleedLod = appleBlurRadiusToLod(56.0, backing);
            float2 bleedNormUV = clamp(in.screenUV + normal * (18.0 * profile) * pixelToUV, float2(0.001), float2(0.999));
            float3 bleedRGB = blurTex.sample(sMip, clamp(bleedNormUV * passU.blurUVScale, bMin, bMax), level(bleedLod)).rgb;
            float bleedW = largeCardFrost * (0.14 + 0.14 * profile) * glassStrength;
            opticalBg = mix(opticalBg, bleedRGB, bleedW);
        }

        float3 sqBg = opticalBg * opticalBg;
        float rawLum = sqrt(max(dot(sqBg, float3(0.2126, 0.7152, 0.0722)), 0.0));
        float3 vibrant = clamp(mix(float3(rawLum), opticalBg, mix(1.12, 1.24, profile)), 0.0, 1.0);

        // Dark Obsidian Liquid Glass: clear smoked crystal with luminance clamping ONLY over stark white content
        float darkMaxLum = 0.28;
        float darkTargetLum = darkMaxLum * (1.0 - exp(-rawLum * 2.2)) + 0.045;
        float lumScale = darkTargetLum / max(rawLum, 0.05);
        float3 darkClamped = vibrant * min(lumScale, 1.0);
        float whiteVeil = smoothstep(0.42, 0.94, rawLum);
        float darkTintAmt = clamp(in.fillColor.a, 0.25, 1.0) * mix(0.24, 0.64, whiteVeil) * (1.0 - profile * 0.36);
        float3 darkGlassBase = mix(darkClamped, in.fillColor.rgb, darkTintAmt);
        float blackLift = (1.0 - smoothstep(0.0, 0.14, rawLum)) * 0.036;
        darkGlassBase += float3(0.95, 0.96, 0.98) * blackLift;

        // Light Opal Liquid Glass: airy frosted alabaster crystal (translucent on pills, subtly veiled on large cards)
        float3 lightTint = in.fillColor.rgb;
        float darkBehind = 1.0 - smoothstep(0.08, 0.62, rawLum);
        float baseLightVeil = clamp(in.fillColor.a, 0.16, 0.26) + largeCardFrost * 0.12;
        float lightTintAmt = mix(baseLightVeil, 0.50, darkBehind) * (1.0 - profile * 0.40);
        float3 lightGlassBase = mix(vibrant, lightTint, lightTintAmt);

        float3 col = mix(darkGlassBase, lightGlassBase, lightMode);

        // Authentic glassen / Apple Liquid Glass razor-thin diagonal corner specular catchlights (ZERO emboss!)
        float2 keyDir = normalize(float2(-0.68, -0.73));
        float2 perpDir = float2(keyDir.y, -keyDir.x);
        float2 posDir = in.localPos / max(length(in.localPos), 1e-4);
        float keySide = smoothstep(-0.35, 0.55, dot(posDir, keyDir));
        float oppSide = smoothstep(-0.35, 0.55, dot(posDir, -keyDir));
        float cornerFocus = mix(0.28, 1.0, smoothstep(0.0, 0.85, 2.0 * abs(normal.x * normal.y)));

        float specPrimary = pow(max(dot(normal, keyDir), 0.0), 2.4) * mix(keySide, 1.0, cornerFocus * 0.5) * cornerFocus;
        float specOpposite = pow(max(dot(normal, -keyDir), 0.0), 2.8) * 0.78 * mix(oppSide, 1.0, cornerFocus * 0.5) * cornerFocus;
        float diagSpec = specPrimary + specOpposite;

        // Strict ~1.25px outer caustic band hugging depth in [0 .. 2.2px] Retina
        float rimBand = pow(1.0 - smoothstep(0.0, 2.2, depth), 1.35);

        // Ultra-subtle perpendicular optical refraction depth (glassen bevel) for real glass rim density
        float perpAlign = pow(abs(dot(normal, perpDir)), 2.2);
        float darkRimDepth = mix(0.075, 0.055, lightMode) * perpAlign * (0.35 * profile + 0.65 * rimBand) * glassStrength;
        col *= (1.0 - darkRimDepth);

        // Razor-thin specular caustic + ultra-delicate whisper definition edge (zero wireframe border!)
        float borderAlpha = (borderW > 0.0) ? clamp(in.borderColor.a, 0.0, 1.0) : 0.0;
        float whisperEdge = (borderW > 0.0) ? mix(0.085, 0.065, lightMode) : 0.0;
        float specWeight = (diagSpec * borderAlpha + whisperEdge) * rimBand * glassStrength;
        float3 causticCol = mix(in.borderColor.rgb, float3(1.0), 0.88);
        col = mix(col, causticCol, clamp(specWeight, 0.0, 0.96));

        // Crisp 1px outer specular glint strictly at top-left & bottom-right catchlight peaks
        float crispGlint = diagSpec * (1.0 - smoothstep(0.0, 1.35, depth)) * borderAlpha * mix(0.28, 0.32, lightMode) * glassStrength;
        col += float3(1.0) * crispGlint;

        // Micro-dither eliminates 8-bit glass banding
        col += (ignDither(in.pixelPos) - 0.5) * (1.3 / 255.0);
        return float4(clamp(col, 0.0, 1.0), shapeMask * opacity);
    }

    // Mode 0: Clean Solid / Translucent Surface + Crisp Border (shared evaluator with `uiSolidFragment`)
    return evaluateMode0SolidUI(in);
}

// ============================================================================
// Pass 3C — CoreText Glyph Atlas Text Shader
// ============================================================================

vertex TextVertexOut textVertex(
    uint vid [[vertex_id]],
    const device TextVertex *verts [[buffer(0)]],
    constant TextPassUniforms &u [[buffer(1)]]
) {
    TextVertex v = verts[vid];
    float2 resolution = max(u.resolution, float2(1.0));
    float2 ndc = float2(
        (v.pos.x / resolution.x) * 2.0 - 1.0,
        1.0 - (v.pos.y / resolution.y) * 2.0
    );
    TextVertexOut out;
    out.position = float4(ndc, 0.0, 1.0);
    out.uv = v.uv;
    out.color = v.color;
    out.pixelPos = v.pos;
    out.clipRect = v.clipRect;
    return out;
}

fragment float4 textFragment(
    TextVertexOut in [[stage_in]],
    texture2d<float> atlasTex [[texture(0)]],
    constant TextPassUniforms &u [[buffer(0)]]
) {
    if (in.clipRect.z > 0.0 && in.clipRect.w > 0.0) {
        if (in.pixelPos.x < in.clipRect.x || in.pixelPos.x > in.clipRect.x + in.clipRect.z ||
            in.pixelPos.y < in.clipRect.y || in.pixelPos.y > in.clipRect.y + in.clipRect.w) {
            discard_fragment();
        }
    }
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 atlasSz = float2(float(max(1u, atlasTex.get_width())), float(max(1u, atlasTex.get_height())));
    float2 uvDeriv = fwidth(in.uv) * atlasSz;
    float4 sampleVal;
    // 4-tap rotated-box minification supersampling only when glyph texels are minified (> 1.25 texels/px).
    // Clamp tap offset strictly inside the 2px per-glyph padding gutter (<= 1.5 texels) so extreme
    // minification (e.g. drawScale = 0.05) can NEVER sample into adjacent atlas slots.
    if (max(uvDeriv.x, uvDeriv.y) > 1.25) {
        float2 d = min(fwidth(in.uv) * 0.25, float2(1.5) / atlasSz);
        sampleVal = 0.25 * (
            atlasTex.sample(s, in.uv + float2(-d.x, -d.y)) +
            atlasTex.sample(s, in.uv + float2( d.x, -d.y)) +
            atlasTex.sample(s, in.uv + float2(-d.x,  d.y)) +
            atlasTex.sample(s, in.uv + float2( d.x,  d.y))
        );
    } else {
        sampleVal = atlasTex.sample(s, in.uv);
    }

    // Negative vertex RGB explicitly marks native full-color emoji glyphs on .rgba8Unorm pages.
    if (u.isR8Page < 0.5 && in.color.r < 0.0) {
        float alpha = sampleVal.a * in.color.a;
        if (alpha < 0.004) discard_fragment();
        float3 rgb = sampleVal.rgb / max(sampleVal.a, 0.0001);
        return float4(rgb, alpha);
    }

    float rawAlpha = (u.isR8Page > 0.5) ? sampleVal.r : sampleVal.a;
    // Adaptive dark-mode optical gamma: restores CoreGraphics stem weight for light-on-dark ink
    // without bloating dark-on-light ink (and disabled on vibrant plusDarker ink).
    float lum = dot(in.color.rgb, float3(0.2126, 0.7152, 0.0722));
    float isDarkerVibrant = step(1.5, u.vibrancyMode);
    float gamma = mix(mix(1.0, 0.80, smoothstep(0.20, 0.82, lum)), 1.0, isDarkerVibrant);
    float cov = pow(saturate(rawAlpha), gamma);
    float alpha = cov * in.color.a;
    if (alpha < 0.004) discard_fragment();
    return float4(in.color.rgb, alpha);
}

// ============================================================================
// Liquid Desktop Ink Overlay Shader (Precompiled in shared .metallib)
// ============================================================================

struct InkVertex {
    float2 position;
    float2 uv;
    float alpha;
    float mode; // 0 = ribbon, 1 = rounded cap/dot, 2 = orb ripple ring
};

struct InkUniforms {
    float4 coreColor;
    float4 glowColor;
    float4 haloColor;
    float2 viewportSize;
    float2 pad0;
};

struct InkVertexOut {
    float4 position [[position]];
    float2 uv;
    float alpha;
    float mode;
};

vertex InkVertexOut ink_ribbon_vertex(
    const device InkVertex* vertices [[buffer(0)]],
    constant InkUniforms& u [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    InkVertex v = vertices[vid];
    float2 safeSize = max(u.viewportSize, float2(1.0, 1.0));
    float ndcX = (v.position.x / safeSize.x) * 2.0 - 1.0;
    float ndcY = 1.0 - (v.position.y / safeSize.y) * 2.0;

    InkVertexOut out;
    out.position = float4(ndcX, ndcY, 0.0, 1.0);
    out.uv = v.uv;
    out.alpha = v.alpha;
    out.mode = v.mode;
    return out;
}

fragment float4 ink_ribbon_fragment(
    InkVertexOut in [[stage_in]],
    constant InkUniforms& u [[buffer(1)]]
) {
    if (in.mode > 1.5) {
        // Analytic luminous orb-absorption ripple ring
        float r = length(in.uv);
        float ringDist = abs(r - 0.72);
        float ringCore = 1.0 - smoothstep(0.035, 0.085, ringDist);
        float ringGlow = exp(-ringDist * ringDist * 42.0) * 0.42;
        float a = saturate((ringCore * 0.90 + ringGlow) * in.alpha);
        float3 rgb = mix(u.glowColor.rgb, u.coreColor.rgb, ringCore);
        return float4(rgb * a, a);
    }

    // Ribbon (mode == 0) uses transverse |uv.y|; rounded cap (mode == 1) uses radial length(uv)
    float d = (in.mode > 0.5) ? length(in.uv) : abs(in.uv.y);
    if (d >= 1.0) {
        discard_fragment();
    }

    // Crisp antialiased calligraphic core + subtle contrast halo + luminous monochrome mist
    float core = 1.0 - smoothstep(0.27, 0.41, d);
    float contrastRing = (1.0 - smoothstep(0.38, 0.62, d)) * (1.0 - core);
    float mist = exp(-d * d * 4.6) * 0.36;

    float3 rgb = u.haloColor.rgb * contrastRing * u.haloColor.a
               + u.glowColor.rgb * mist * u.glowColor.a
               + u.coreColor.rgb * core * u.coreColor.a;
    float a = saturate((core * u.coreColor.a + contrastRing * u.haloColor.a * 0.72 + mist * u.glowColor.a) * in.alpha);
    return float4(rgb * in.alpha, a);
}
"""#
}
