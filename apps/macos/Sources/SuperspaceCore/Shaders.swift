import Foundation

/// High-precision Metal Shading Language (MSL) pipeline source.
/// Compiled via `MTLDevice.makeLibrary(source:options:)` and also validated offline with `xcrun metal`.
///
/// Pipeline passes:
/// - Pass 0A: `contoursFragment` — Multi-style calm living atmospheric backdrop (Contours, Void, Aurora; dark & light parity, zero mouse parallax).
/// - Pass 0B: `artifactSceneFragment` — 4 live 120Hz animated GPU stress scenes (Vivid Prism, Stark White Studio, Obsidian Void, Quad Split)
///            rendered inside an exact Apple-continuous squircle SDF clipping rect (16pt -> 0pt morph).
/// - Pass 1/2: `kawaseDownFragment` & `kawaseUpFragment` — Multi-pass Dual-Kawase blur pyramid sampling the ACTUAL rendered Pass 0 framebuffer.
/// - Pass 3A: `blitSceneFragment` — Crisp full-resolution presentation of Pass 0 scene texture.
/// - Pass 3B: `uiSurfaceFragment` — Unified SDF rounded-rect / squircle surface renderer supporting:
///            (mode 0) Solid/translucent chrome & hairlines
///            (mode 1) True Multi-Pass Sky Smoke & Liquid Glass (real blurred framebuffer sampling + adaptive luminance clamping + Fresnel specular rim + subtle refractive edge dispersion + micro-dither)
///            (mode 2) Luminous Pearl Sky Orb (status-reactive volumetric sphere)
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
};

// Per-instance UI primitive (aligned to 16-byte boundaries)
struct UIInstance {
    float4 rect;            // x, y, w, h (top-left origin, in pixels)
    float4 clipRect;        // x, y, w, h (scissor/soft clip in pixels; w<=0 disables)
    float4 fillColor;       // rgba (base tint or solid color)
    float4 borderColor;     // rgba (rim/hairline color)
    float4 params0;         // x: radius, y: borderWidth, z: mode (0=solid, 1=skyGlass, 2=pearlOrb, 3=shadow), w: opacity
    float4 params1;         // x: lightMode, y: glassStrength (mode 1) or audioLevel (mode 2), z: time, w: orbState (0=calm, 1=working, 2=waiting, 3=voiceRecording)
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

inline float terrainHeight(float2 p, float t) {
    float2 w = float2(
        fbm2(p * 0.95 + float2(t * 0.08, -t * 0.05)),
        fbm2(p * 0.95 + float2(-t * 0.06 + 3.7, t * 0.07 + 1.4))
    );
    float2 q = p + (w - 0.5) * 0.72;
    float ridge1 = sin(q.x * 2.25 + q.y * 1.45 + t * 0.24) * 0.36;
    float ridge2 = cos(q.x * 1.35 - q.y * 2.15 - t * 0.19) * 0.28;
    float swell = fbm(q * 1.65 + float2(-t * 0.05, t * 0.04)) * 0.52;
    return ridge1 + ridge2 + swell;
}

inline float2 bokehPlane(
    float2 p,
    float scale,
    float t,
    float2 drift,
    float density,
    float minR,
    float maxR,
    float softness,
    float ringStrength
) {
    float2 sp = p * scale + drift * t;
    float2 cell = floor(sp);
    float2 f = fract(sp);
    float rnd = hash21(cell + scale * 13.7);
    if (rnd < density) return float2(0.0);

    float2 jitter = hash22(cell + float2(scale * 3.1, 19.4));
    float2 center = 0.25 + 0.50 * jitter + 0.03 * float2(
        sin(t * 0.42 + jitter.x * 6.2831),
        cos(t * 0.36 + jitter.y * 6.2831)
    );
    float d = length(f - center);
    float r = mix(minR, maxR, fract(rnd * 17.31));
    float twinkle = 0.68 + 0.32 * sin(t * 1.05 + rnd * 29.0);
    float disc = smoothstep(r, r * softness, d);
    float rimDelta = (d - r * 0.84) / max(r * 0.19, 0.001);
    float rim = exp(-(rimDelta * rimDelta)) * ringStrength * smoothstep(r * 1.18, r * 0.88, d);
    float halo = exp(-(d * d) / max(r * r * 1.05, 0.0001)) * 0.42;
    float intensity = (disc * 0.62 + rim + halo * 0.46) * twinkle * smoothstep(density, 1.0, rnd);
    float warmMask = step(0.45, fract(rnd * 43.17));
    return float2(intensity * (1.0 - warmMask), intensity * warmMask);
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
// ============================================================================

inline float3 shadeVoidDark(
    float2 uv,
    float aspect,
    float primaryGlow,
    float secondaryGlow,
    float vertGrad,
    float glowStrength,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float3 darkCol = mix(u_bg * 1.18, u_bg * 0.66, vertGrad);
    darkCol += u_primary * (primaryGlow * 0.42 * glowStrength);
    darkCol += u_secondary * (secondaryGlow * 0.24 * glowStrength);
    float horizonLip = exp(-pow(uv.y * 3.1, 2.0));
    darkCol += u_accent * (horizonLip * primaryGlow * 0.14 * glowStrength);
    float vignette = 1.0 - smoothstep(0.45, 1.50, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));
    return mix(u_bg * 0.52, darkCol, 0.76 + 0.24 * vignette);
}

inline float3 shadeVoidLight(
    float2 uv,
    float aspect,
    float primaryGlow,
    float secondaryGlow,
    float vertGrad,
    float glowStrength,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float3 lightBase = mix(mix(u_bg, u_accent, 0.42), u_bg, vertGrad);
    float3 lightCol = mix(lightBase, mix(u_bg, u_primary, 0.48), clamp((0.32 * vertGrad + secondaryGlow * 0.24) * glowStrength, 0.0, 0.46));
    lightCol = mix(lightCol, u_secondary, clamp(secondaryGlow * 0.22 * glowStrength, 0.0, 0.30));
    float3 lightHighlight = mix(u_accent, float3(0.992, 0.995, 1.0), 0.48);
    lightCol = mix(lightCol, lightHighlight, clamp(primaryGlow * 0.48 * glowStrength, 0.0, 0.62));
    float vignette = 1.0 - smoothstep(0.48, 1.52, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));
    return mix(mix(u_bg, u_primary, 0.16), lightCol, 0.86 + 0.14 * vignette);
}

inline float3 shadeAuroraDark(
    float2 uv,
    float aspect,
    float curtain1,
    float curtain2,
    float curtain3,
    float curtainIntensity,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float3 darkCol = mix(u_bg * 1.15, u_bg * 0.58, smoothstep(0.0, 1.0, uv.y));
    float horizonMist = exp(-pow((uv.y - 0.08) * 2.4, 2.0));
    darkCol += mix(u_primary, u_secondary, 0.50) * (horizonMist * 0.22);

    // Restrained Ex Machina / obsidian glacier silk tones — zero garish neon saturation
    float3 c1Col = mix(u_primary * 1.32, u_accent * 1.08, 0.24);
    float3 c2Col = mix(u_secondary * 1.35, u_primary * 1.12, 0.32);
    float3 c3Col = mix(u_accent * 1.28, float3(0.76, 0.84, 0.94), 0.18);

    darkCol += c1Col * (curtain1 * 0.62 * curtainIntensity);
    darkCol += c2Col * (curtain2 * 0.54 * curtainIntensity);
    darkCol += c3Col * (curtain3 * 0.36 * curtainIntensity);

    float vignette = 1.0 - smoothstep(0.52, 1.52, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));
    return mix(u_bg * 0.50, darkCol, 0.76 + 0.24 * vignette);
}

inline float3 shadeAuroraLight(
    float2 uv,
    float aspect,
    float curtain1,
    float curtain2,
    float curtain3,
    float curtainIntensity,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float3 lightCol = mix(mix(u_bg, u_accent, 0.38), mix(u_bg, u_primary, 0.16), smoothstep(0.0, 1.0, uv.y));
    float3 lCurtain1 = mix(u_primary, u_bg, 0.26);
    float3 lCurtain2 = mix(u_secondary, u_primary, 0.35);
    float3 lHighlight = mix(u_accent, float3(1.0, 0.996, 0.992), 0.52);

    lightCol = mix(lightCol, lCurtain1, clamp(curtain1 * 0.44 * curtainIntensity, 0.0, 0.56));
    lightCol = mix(lightCol, lCurtain2, clamp(curtain2 * 0.38 * curtainIntensity, 0.0, 0.50));
    lightCol = mix(lightCol, lHighlight, clamp((curtain3 * 0.52 + curtain1 * curtain2 * 0.35) * curtainIntensity, 0.0, 0.68));

    float vignette = 1.0 - smoothstep(0.54, 1.54, length((uv - 0.5) * float2(aspect * 0.66, 1.0)));
    return mix(mix(u_bg, u_primary, 0.14), lightCol, 0.88 + 0.12 * vignette);
}

inline float3 shadeContoursDark(
    float2 uv,
    float aspect,
    float hC,
    float diffKey,
    float diffRim,
    float specKey,
    float specRim,
    float fresnel,
    float fineContour,
    float majorContour,
    float glassRibbon,
    float ribbonStrength,
    float2 bokehFar,
    float2 bokehMid,
    float horizonGlow,
    float horizonBand,
    float pulse,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float3 darkCol = mix(u_bg * 0.68, u_bg * 1.25, horizonBand * 0.58);
    darkCol += u_primary * (0.30 + diffKey * 0.72 + fresnel * 0.34);
    darkCol += u_secondary * (diffRim * 0.62 + horizonGlow * 0.28 + smoothstep(-0.25, 0.55, hC) * 0.24);
    darkCol += u_accent * (specKey * 0.52 + specRim * 0.68 + horizonGlow * (0.20 + 0.08 * pulse));
    float3 darkContourCol = mix(u_primary * 1.9 + float3(0.18, 0.22, 0.30), u_accent * 1.65 + float3(0.24, 0.22, 0.26), 0.52);
    darkCol += darkContourCol * ((fineContour * 0.22 + majorContour * 0.28 + glassRibbon * 0.24) * ribbonStrength);
    float3 darkCoolOrb = mix(u_primary * 2.3 + float3(0.24, 0.30, 0.42), float3(0.84, 0.92, 1.0), 0.52);
    float3 darkWarmOrb = mix(u_accent * 2.0 + float3(0.28, 0.22, 0.16), float3(1.0, 0.88, 0.74), 0.50);
    darkCol += darkCoolOrb * (bokehFar.x * 0.38 + bokehMid.x * 0.20);
    darkCol += darkWarmOrb * (bokehFar.y * 0.38 + bokehMid.y * 0.20);
    float vignette = 1.0 - smoothstep(0.54, 1.48, length((uv - 0.5) * float2(aspect * 0.68, 1.0)));
    return mix(u_bg * 0.54, darkCol, 0.78 + 0.22 * vignette);
}

inline float3 shadeContoursLight(
    float hC,
    float diffKey,
    float diffRim,
    float specKey,
    float specRim,
    float fresnel,
    float fineContour,
    float majorContour,
    float glassRibbon,
    float ribbonStrength,
    float2 bokehFar,
    float2 bokehMid,
    float horizonGlow,
    float horizonBand,
    float3 u_bg,
    float3 u_primary,
    float3 u_secondary,
    float3 u_accent
) {
    float3 lightShadow = mix(u_primary, u_secondary, 0.42);
    float3 lightHighlight = mix(u_accent, float3(1.0, 0.995, 0.99), 0.55);
    float3 lightCol = mix(u_bg, lightShadow, clamp((1.0 - diffKey) * 0.62 + smoothstep(0.45, -0.35, hC) * 0.26, 0.0, 0.72));
    lightCol = mix(lightCol, u_secondary, clamp(diffRim * 0.38 + fresnel * 0.24, 0.0, 0.52));
    lightCol = mix(lightCol, lightHighlight, clamp(specKey * 0.58 + specRim * 0.52 + horizonGlow * 0.42 + horizonBand * 0.16, 0.0, 0.82));
    float3 lightContourDark = mix(u_primary * 0.68, float3(0.32, 0.38, 0.48), 0.38);
    float contourMax = min(0.42 * max(ribbonStrength, 1.0), 0.72);
    float ribbonMax = min(0.40 * max(ribbonStrength, 1.0), 0.64);
    lightCol = mix(lightCol, lightContourDark, clamp((fineContour * 0.22 + majorContour * 0.26) * ribbonStrength, 0.0, contourMax));
    lightCol = mix(lightCol, float3(1.0), clamp(glassRibbon * 0.34 * ribbonStrength, 0.0, ribbonMax));
    float lightDust = (bokehFar.x + bokehFar.y) * 0.22 + (bokehMid.x + bokehMid.y) * 0.16;
    return mix(lightCol, float3(1.0, 0.995, 0.985), clamp(lightDust, 0.0, 0.34));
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
    // - u.bg.a: style selector (<= 1 = Contours [default], 2 = Void, 3 = Aurora)
    // - u.primary.a: ribbon / atmosphere intensity (0.0..2.0, default 1.0)
    int style = int(round(u.bg.a));
    float ribbonStrength = clamp(u.primary.a, 0.0, 2.0);

    float3 u_bg = u.bg.rgb;
    float3 u_primary = u.primary.rgb;
    float3 u_secondary = u.secondary.rgb;
    float3 u_accent = u.accent.rgb;

    float3 col;

    if (style == 2) {
        // Style 2: Void — Ultra-calm minimal obsidian / alabaster horizon atmosphere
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
            col = shadeVoidDark(uv, aspect, primaryGlow, secondaryGlow, vertGrad, glowStrength, u_bg, u_primary, u_secondary, u_accent);
        } else if (u.lightMode >= 0.999) {
            col = shadeVoidLight(uv, aspect, primaryGlow, secondaryGlow, vertGrad, glowStrength, u_bg, u_primary, u_secondary, u_accent);
        } else {
            float3 darkCol = shadeVoidDark(uv, aspect, primaryGlow, secondaryGlow, vertGrad, glowStrength, u_bg, u_primary, u_secondary, u_accent);
            float3 lightCol = shadeVoidLight(uv, aspect, primaryGlow, secondaryGlow, vertGrad, glowStrength, u_bg, u_primary, u_secondary, u_accent);
            col = mix(darkCol, lightCol, u.lightMode);
        }
    } else if (style == 3) {
        // Style 3: Aurora — Slow sculptural volumetric silk aurora curtains
        float2 flow1 = float2(p.x * 0.85 + t * 0.045, p.y * 0.55 - t * 0.025);
        float warpA = fbm(flow1 * 1.15) - 0.5;
        float warpB = fbm2(float2(p.x * 1.35 - t * 0.035 + warpA * 0.9, p.y * 0.80 + t * 0.02)) - 0.5;

        float crest1 = 0.65 + sin(p.x * 1.45 + t * 0.14) * 0.085 + warpA * 0.18;
        float d1 = uv.y - crest1;
        float fold1 = 0.55 + 0.45 * fbm2(float2(p.x * 2.2 + warpA * 1.5 + t * 0.055, uv.y * 1.3 - t * 0.025));
        float curtain1 = exp(-pow(d1 < 0.0 ? d1 * 7.5 : d1 * 2.9, 2.0)) * fold1;

        float crest2 = 0.53 + cos(p.x * 1.85 - t * 0.11 + 0.8) * 0.095 + warpB * 0.21;
        float d2 = uv.y - crest2;
        float fold2 = 0.52 + 0.48 * fbm2(float2(p.x * 2.6 - warpB * 1.4 - t * 0.048, uv.y * 1.5 + t * 0.02));
        float curtain2 = exp(-pow(d2 < 0.0 ? d2 * 6.8 : d2 * 2.6, 2.0)) * fold2;

        float crest3 = 0.43 + sin(p.x * 2.35 + t * 0.09 + 2.1) * 0.075 + (warpA - warpB) * 0.14;
        float d3 = uv.y - crest3;
        float shimmer3 = 0.55 + 0.45 * (0.5 + 0.5 * sin(p.x * 2.9 + warpA * 2.8 + t * 0.18));
        float curtain3 = exp(-pow(d3 < 0.0 ? d3 * 9.2 : d3 * 3.8, 2.0)) * shimmer3;

        float breath = 1.0 + 0.05 * sin(t * 0.35) + u.pulse * (0.10 * sin(t * 1.5) + 0.08);
        float horizEnv = 0.72 + 0.28 * exp(-p.x * p.x * 0.45);
        float env = horizEnv * breath;
        curtain1 *= env;
        curtain2 *= env;
        curtain3 *= env;

        if (u.lightMode <= 0.001) {
            col = shadeAuroraDark(uv, aspect, curtain1, curtain2, curtain3, ribbonStrength, u_bg, u_primary, u_secondary, u_accent);
        } else if (u.lightMode >= 0.999) {
            col = shadeAuroraLight(uv, aspect, curtain1, curtain2, curtain3, ribbonStrength, u_bg, u_primary, u_secondary, u_accent);
        } else {
            float3 darkCol = shadeAuroraDark(uv, aspect, curtain1, curtain2, curtain3, ribbonStrength, u_bg, u_primary, u_secondary, u_accent);
            float3 lightCol = shadeAuroraLight(uv, aspect, curtain1, curtain2, curtain3, ribbonStrength, u_bg, u_primary, u_secondary, u_accent);
            col = mix(darkCol, lightCol, u.lightMode);
        }
    } else {
        // Style 1 (default): Contours — 3D sculpted topographic glass-ribbon terrain
        float persp = mix(1.55, 0.78, smoothstep(0.0, 1.0, uv.y));
        float2 p3d = float2(p.x * persp, (uv.y - 0.35) * persp * 1.35);

        // Hardware screen-space derivatives with full perspective Jacobian chain rule
        float hC = terrainHeight(p3d, t);
        float dpx = dfdx(p3d.x);
        float dpy = dfdy(p3d.y);
        float dpx_dy = dfdy(p3d.x);
        float dh_dpx = dfdx(hC) / (abs(dpx) > 1e-4 ? dpx : (dpx >= 0.0 ? 1e-4 : -1e-4));
        float dh_dpy = (dfdy(hC) - dh_dpx * dpx_dy) / (abs(dpy) > 1e-4 ? dpy : (dpy >= 0.0 ? 1e-4 : -1e-4));
        float3 normal = normalize(float3(-dh_dpx * 0.52, -dh_dpy * 0.52, 1.0));

        float3 keyDir = normalize(float3(-0.48, 0.56, 0.68));
        float3 rimDir = normalize(float3(0.62, -0.44, 0.42));
        float3 viewDir = normalize(float3(-p.x * 0.22, -p.y * 0.22, 1.0));

        float diffKey = max(dot(normal, keyDir), 0.0);
        float diffRim = max(dot(normal, rimDir), 0.0);
        float3 halfKey = normalize(keyDir + viewDir);
        float3 halfRim = normalize(rimDir + viewDir);
        float specKey = pow(max(dot(normal, halfKey), 0.0), 22.0);
        float specRim = pow(max(dot(normal, halfRim), 0.0), 34.0);
        float fresnel = pow(1.0 - max(dot(normal, viewDir), 0.0), 2.8);

        // Anti-aliased 1px topographic contours via hardware derivatives (fwidth)
        float contourFreq = 11.5;
        float contourVal = hC * contourFreq;
        float contourDist = abs(fract(contourVal - 0.5) - 0.5) / max(fwidth(contourVal), 0.001);
        float fineContour = 1.0 - smoothstep(0.35, 1.45, contourDist);

        float majorVal = hC * (contourFreq * 0.25);
        float majorDist = abs(fract(majorVal - 0.5) - 0.5) / max(fwidth(majorVal), 0.001);
        float majorContour = 1.0 - smoothstep(0.45, 1.85, majorDist);

        float ribbonCoord = p3d.y * 3.8 + hC * 3.2 + sin(p3d.x * 1.6 + t * 0.22) * 0.65;
        float ribbonLine = abs(fract(ribbonCoord - 0.5) - 0.5) / max(fwidth(ribbonCoord), 0.001);
        float glassRibbon = (1.0 - smoothstep(0.6, 2.6, ribbonLine)) * (0.35 + 0.65 * fresnel);

        float2 bokehFar = bokehPlane(p, 8.2, t, float2(0.015, -0.045), 0.56, 0.018, 0.042, 0.42, 0.0);
        float2 bokehMid = bokehPlane(p, 3.9, t, float2(0.026, -0.075), 0.62, 0.045, 0.095, 0.28, 0.18);

        float2 horizonCenter = float2(0.0, -0.36);
        float horizonDist = length((uv - 0.5 - horizonCenter) * float2(aspect * 0.62, 1.08));
        float breath = 1.0 + u.pulse * (0.12 * sin(t * 1.6) + 0.10);
        float horizonGlow = exp(-horizonDist * horizonDist * 2.3) * breath;
        float horizonBand = smoothstep(0.76, 0.0, uv.y);

        if (u.lightMode <= 0.001) {
            col = shadeContoursDark(
                uv, aspect, hC, diffKey, diffRim, specKey, specRim, fresnel,
                fineContour, majorContour, glassRibbon, ribbonStrength,
                bokehFar, bokehMid, horizonGlow, horizonBand, u.pulse,
                u_bg, u_primary, u_secondary, u_accent
            );
        } else if (u.lightMode >= 0.999) {
            col = shadeContoursLight(
                hC, diffKey, diffRim, specKey, specRim, fresnel,
                fineContour, majorContour, glassRibbon, ribbonStrength,
                bokehFar, bokehMid, horizonGlow, horizonBand,
                u_bg, u_primary, u_secondary, u_accent
            );
        } else {
            float3 darkCol = shadeContoursDark(
                uv, aspect, hC, diffKey, diffRim, specKey, specRim, fresnel,
                fineContour, majorContour, glassRibbon, ribbonStrength,
                bokehFar, bokehMid, horizonGlow, horizonBand, u.pulse,
                u_bg, u_primary, u_secondary, u_accent
            );
            float3 lightCol = shadeContoursLight(
                hC, diffKey, diffRim, specKey, specRim, fresnel,
                fineContour, majorContour, glassRibbon, ribbonStrength,
                bokehFar, bokehMid, horizonGlow, horizonBand,
                u_bg, u_primary, u_secondary, u_accent
            );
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
    float2 uv = in.uv;
    float2 hp = u.texelSize * u.offset;
    float4 sum = srcTex.sample(s, uv) * 4.0;
    sum += srcTex.sample(s, uv - hp);
    sum += srcTex.sample(s, uv + hp);
    sum += srcTex.sample(s, uv + float2(hp.x, -hp.y));
    sum += srcTex.sample(s, uv - float2(hp.x, -hp.y));
    return sum * 0.125;
}

fragment float4 kawaseUpFragment(
    FullscreenOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 uv = in.uv;
    float2 hp = u.texelSize * u.offset;
    float4 sum = float4(0.0);
    sum += srcTex.sample(s, uv + float2(-hp.x * 2.0, 0.0));
    sum += srcTex.sample(s, uv + float2(-hp.x, hp.y)) * 2.0;
    sum += srcTex.sample(s, uv + float2(0.0, hp.y * 2.0));
    sum += srcTex.sample(s, uv + float2(hp.x, hp.y)) * 2.0;
    sum += srcTex.sample(s, uv + float2(hp.x * 2.0, 0.0));
    sum += srcTex.sample(s, uv + float2(hp.x, -hp.y)) * 2.0;
    sum += srcTex.sample(s, uv + float2(0.0, -hp.y * 2.0));
    sum += srcTex.sample(s, uv + float2(-hp.x, -hp.y)) * 2.0;
    return sum / 12.0;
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
// Pass 3B — Unified UI Surface + True Sky Smoke & Liquid Glass Shader
// ============================================================================

vertex UIVertexOut uiSurfaceVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device UIInstance *instances [[buffer(0)]],
    constant float2 &resolution [[buffer(1)]]
) {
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

fragment float4 uiSurfaceFragment(
    UIVertexOut in [[stage_in]],
    texture2d<float> blurTex [[texture(0)]],
    texture2d<float> sceneTex [[texture(1)]]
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
        float2 uv = in.screenUV;
        float2 dUV = float2(0.0028, 0.0044);
        float3 col = blurTex.sample(s, uv).rgb * 0.36;
        col += blurTex.sample(s, uv + float2( dUV.x,  dUV.y)).rgb * 0.16;
        col += blurTex.sample(s, uv + float2(-dUV.x,  dUV.y)).rgb * 0.16;
        col += blurTex.sample(s, uv + float2( dUV.x, -dUV.y)).rgb * 0.16;
        col += blurTex.sample(s, uv + float2(-dUV.x, -dUV.y)).rgb * 0.16;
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

        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float lightMode = in.params1.x;
        float smokeIntensity = clamp(in.params1.y, 0.0, 1.0);
        float3 blurred = blurTex.sample(s, in.screenUV).rgb;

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

    // Mode 3: Soft Gaussian elevation shadow (reaches 0.0 smoothly well before quad boundary)
    if (mode == 3) {
        float spread = max(borderW, 4.0);
        float dist = max(d, 0.0);
        float t = dist / spread;
        // Compactly supported smooth Gaussian-like kernel (exact 0 at dist >= 2.2 * spread)
        float window = 1.0 - smoothstep(1.35, 2.25, t);
        float shadowAlpha = exp(-t * t * 2.4) * window * in.fillColor.a * opacity;
        return float4(in.fillColor.rgb, shadowAlpha);
    }

    float aa = max(fwidth(d), 0.75);
    float shapeMask = 1.0 - smoothstep(-aa * 0.5, aa * 0.5, d);
    if (shapeMask <= 0.001) {
        discard_fragment();
    }

    // Mode 2: Glassen-Style Refractive Superspace Icon Orb (based on `desktop/icon-source.png` twin interlocking crescents)
    // Silky-smooth analytical glass normals (zero 2x2 dfdx/dfdy banding!), chromatic optical refraction of `blurTex`,
    // liquid-crystal Fresnel bevels, and a crisp circular obsidian aperture void in the center.
    if (mode == 2) {
        float r = max(min(halfSize.x, halfSize.y), 1.0);
        float2 p = in.localPos / r;
        float t = in.params1.z;
        float lightMode = in.params1.x;
        float audioLevel = clamp(in.params1.y, 0.0, 1.0);
        int orbState = int(round(in.params1.w));

        float dist = length(p);
        float aa = max(fwidth(dist), 0.04);
        float outerMask = 1.0 - smoothstep(0.96 - aa, 0.96 + aa * 0.5, dist);
        if (outerMask <= 0.001) discard_fragment();

        // Smooth orbital rotation of the twin interlocking Superspace crescents
        float rotSpeed = (orbState == 3) ? (1.45 + audioLevel * 2.4)
                       : ((orbState == 1) ? 1.15 : ((orbState == 2) ? 0.65 : 0.20));
        float rot = -t * rotSpeed + 0.42;
        float ca = cos(rot);
        float sa = sin(rot);
        float2 rp = float2(p.x * ca - p.y * sa, p.x * sa + p.y * ca);

        // Exact `desktop/icon-source.png` geometry:
        // Circular outer silhouette (R=0.94), crisp circular obsidian aperture (rHole=0.45),
        // split into two interlocking tapered spiral crescents by two opposite offset inner arcs.
        float pulseR = (orbState == 3) ? (audioLevel * 0.045) : ((orbState == 1) ? (0.02 * sin(t * 3.0)) : 0.0);
        float R = 0.94;
        float rHole = 0.45 + pulseR;

        // Offset centers for the two interlocking crescent arcs (matching `icon-source.png` spiral sweep)
        float2 cA = float2( 0.14,  0.14);
        float2 cB = float2(-0.14, -0.14);
        float rArc = 0.64 + pulseR * 0.5;

        float dOuter = R - dist;
        float dHole = dist - rHole;
        float dRing = min(dOuter, dHole);

        // Front crescent A sweeps top-left; counter crescent B sweeps bottom-right, separated by a crisp dark orbital seam
        float dArcA = length(rp - cA) - rArc;
        float dArcB = length(rp - cB) - rArc;
        float bladeA = min(dRing, dArcA);
        float bladeB = min(dRing, dArcB);

        // Clean spiral separation channel between the two interlocking blades
        float seamDist = abs(dArcA - dArcB) * 0.5;
        float bladeUnion = max(bladeA, bladeB);
        float bladeSigned = min(bladeUnion, seamDist - 0.028);

        float bladeAA = max(fwidth(bladeSigned), 0.030);
        float bladeMask = smoothstep(-bladeAA * 0.5, bladeAA, bladeSigned);

        // Pure ANALYTICAL 3D pillowed glass normal (100% smooth at every zoom level — zero quad stair-stepping!)
        // Radial dome normal across the ring width + smooth tangential twist along the crescents
        float ringMid = 0.5 * (R + rHole);
        float ringHalfW = max(0.5 * (R - rHole), 0.05);
        float uRing = clamp((dist - ringMid) / ringHalfW, -1.0, 1.0);
        float2 radDir = p / max(dist, 1e-4);
        float pillowEdge = clamp(bladeSigned / 0.16, 0.0, 1.0);
        float glassH = sqrt(max(0.0, 1.0 - uRing * uRing * 0.72)) * sqrt(pillowEdge);
        float2 nXY = radDir * (uRing * 0.78) + float2(-radDir.y, radDir.x) * (0.18 * (1.0 - pillowEdge));
        float3 nGlass = normalize(float3(nXY.x, nXY.y, max(0.28, glassH)));
        float edgeBevel = pow(1.0 - clamp(glassH, 0.0, 1.0), 2.4) * bladeMask;

        // Chromatic optical refraction through `blurTex` (true Glassen refractive glass!)
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 refractShift = nGlass.xy * 0.012 * bladeMask;
        float3 refracted;
        refracted.r = blurTex.sample(s, clamp(in.screenUV + refractShift * 1.22, float2(0.001), float2(0.999))).r;
        refracted.g = blurTex.sample(s, clamp(in.screenUV + refractShift,        float2(0.001), float2(0.999))).g;
        refracted.b = blurTex.sample(s, clamp(in.screenUV + refractShift * 0.78, float2(0.001), float2(0.999))).b;
        float refLum = dot(refracted, float3(0.2126, 0.7152, 0.0722));
        float3 neutralRefract = mix(float3(refLum), refracted, 0.42);

        // Orbiting dual-light specular travel across the curved glass crescents
        float lAng = -t * rotSpeed * 0.75 - 2.2;
        float3 lDir1 = normalize(float3(cos(lAng), sin(lAng), 0.88));
        float3 lDir2 = normalize(float3(-cos(lAng), -sin(lAng), 0.62));
        float diff1 = max(dot(nGlass, lDir1), 0.0);
        float spec1 = pow(max(dot(nGlass, normalize(lDir1 + float3(0.0, 0.0, 1.0))), 0.0), 24.0);
        float spec2 = pow(max(dot(nGlass, normalize(lDir2 + float3(0.0, 0.0, 1.0))), 0.0), 16.0);

        // Subtle front/back crescent depth hierarchy matching `icon-source.png`
        float isFront = smoothstep(-0.025, 0.025, bladeA - bladeB);
        float bladeDepth = mix(0.66, 1.0, isFront);

        // Palette — pure neutral liquid-silver glass & obsidian void (amber for needs-you, coral for voice)
        float3 voidCore = mix(float3(0.022, 0.024, 0.029), float3(0.08, 0.085, 0.095), lightMode);
        float3 glassTint;
        float3 specCol;
        float3 coreGlowCol;

        if (orbState == 3) {
            glassTint   = float3(0.96, 0.56, 0.46) * (0.95 + audioLevel * 0.25);
            specCol     = float3(1.00, 0.92, 0.88);
            coreGlowCol = float3(0.98, 0.46, 0.36) * (0.28 + audioLevel * 0.55);
        } else if (orbState == 2) {
            float pulse = 0.88 + 0.12 * sin(t * 3.2);
            glassTint   = float3(0.96, 0.70, 0.28) * pulse;
            specCol     = float3(1.00, 0.95, 0.80);
            coreGlowCol = float3(0.94, 0.62, 0.16) * 0.24 * pulse;
        } else if (orbState == 1) {
            float pulse = 0.90 + 0.10 * sin(t * 3.6);
            glassTint   = mix(float3(0.84, 0.85, 0.87), float3(0.99, 0.99, 1.00), diff1) * pulse;
            specCol     = float3(1.00, 1.00, 1.00);
            coreGlowCol = float3(0.92, 0.93, 0.95) * (0.16 + 0.10 * sin(t * 4.0));
        } else {
            glassTint   = mix(float3(0.54, 0.56, 0.60), float3(0.95, 0.96, 0.97), diff1 * 0.85 + 0.15);
            specCol     = float3(1.00, 1.00, 1.00);
            coreGlowCol = float3(0.70, 0.72, 0.76) * 0.04;
        }

        float3 bladeCol = mix(neutralRefract * 0.42 + glassTint * 0.58, glassTint, 0.56) * bladeDepth;
        bladeCol += specCol * (spec1 * 0.68 + spec2 * 0.26 + edgeBevel * 0.46);

        float coreFalloff = exp(-dist * dist * 5.2);
        float3 bgOrb = voidCore + coreGlowCol * coreFalloff;
        float3 finalCol = mix(bgOrb, bladeCol, bladeMask);

        float outerRim = pow(smoothstep(0.78, 0.96, dist), 2.6) * (1.0 - bladeMask * 0.45);
        finalCol += specCol * outerRim * 0.12;

        float orbAlpha = max(bladeMask, outerMask * mix(0.86, 0.92, lightMode));
        return float4(clamp(finalCol, 0.0, 1.0), orbAlpha * outerMask * opacity);
    }

    // Mode 1: True Optical Apple Liquid Glass (iOS 26 / macOS Tahoe + glassen/orb.h physical optics)
    // Exact analytical SDF outward normal, convex inward lens refraction of full-res `sceneTex` with
    // tangential RGB chromatic dispersion around the curved lip, airy lightly-frosted interior,
    // subtle perpendicular optical rim depth, and razor-thin diagonal corner specular catchlights (ZERO emboss!).
    if (mode == 1) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float lightMode = in.params1.x;
        float glassStrength = clamp(in.params1.y, 0.0, 1.0);

        float3 sdfN = sdSquircleWithNormal(in.localPos, halfSize, radius);
        float2 normal = sdfN.yz;
        float depth = max(-sdfN.x, 0.0);

        // Convex lens bezel slope (glassen/orb.h): peaks sharply at 1.0 at outer lip, drops smoothly to 0.0 across flat center
        float minHalf = max(min(halfSize.x, halfSize.y), 1.0);
        float bezelW = clamp(minHalf * 0.42, 8.0, 26.0);
        float t = clamp(depth / bezelW, 0.0, 1.0);
        float profile = 1.0 - sqrt(max(0.0, t * (2.0 - t)));

        // Inward optical pull along true SDF normal (convex lens bends background into curved glass rim)
        float2 pixelToUV = in.invRes;
        float bendPx = mix(10.0, 20.0, glassStrength) * profile;
        float2 refractUV = clamp(in.screenUV - normal * bendPx * pixelToUV, float2(0.001), float2(0.999));

        // Tangential RGB chromatic dispersion along the curved glass lip
        float2 tang = float2(normal.y, -normal.x);
        float fringePx = 2.4 * profile * glassStrength;
        float2 uvR = clamp(refractUV + tang * fringePx * pixelToUV, float2(0.001), float2(0.999));
        float2 uvB = clamp(refractUV - tang * fringePx * pixelToUV, float2(0.001), float2(0.999));

        float3 sharpRefracted;
        sharpRefracted.r = sceneTex.sample(s, uvR).r;
        sharpRefracted.g = sceneTex.sample(s, refractUV).g;
        sharpRefracted.b = sceneTex.sample(s, uvB).b;

        float3 blurSample = blurTex.sample(s, refractUV).rgb;

        // Crisp refracted `sceneTex` dominates the curved optical lip; slim pills stay ultra-clear
        // while larger text-bearing cards/modals softly frost their flat interior for effortless legibility.
        float largeCardFrost = smoothstep(48.0, 96.0, minHalf);
        float centerSharp = mix(mix(0.26, 0.38, lightMode), mix(0.03, 0.08, lightMode), largeCardFrost);
        float sharpWeight = clamp(centerSharp + profile * (0.90 - centerSharp), 0.0, 0.90);
        float3 opticalBg = mix(blurSample, sharpRefracted, sharpWeight);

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

        // Nordic Daylight Liquid Glass: ultra-clear airy Apple crystal (~18-22% veil, zero opaque white paint!)
        float3 lightTint = in.fillColor.rgb;
        float darkBehind = 1.0 - smoothstep(0.08, 0.62, rawLum);
        float baseLightVeil = clamp(in.fillColor.a, 0.14, 0.24);
        float lightTintAmt = mix(baseLightVeil, 0.44, darkBehind) * (1.0 - profile * 0.40);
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

    // Mode 0: Clean Solid / Translucent Surface + Crisp Border
    float4 col = in.fillColor;
    if (borderW > 0.0) {
        float borderMask = 1.0 - smoothstep(0.0, aa, abs(d + borderW * 0.5) - borderW * 0.5);
        col.rgb = mix(col.rgb, in.borderColor.rgb, borderMask * in.borderColor.a);
        col.a = max(col.a, borderMask * in.borderColor.a);
    }
    return float4(col.rgb, col.a * shapeMask * opacity);
}

// ============================================================================
// Pass 3C — CoreText Glyph Atlas Text Shader
// ============================================================================

vertex TextVertexOut textVertex(
    uint vid [[vertex_id]],
    const device TextVertex *verts [[buffer(0)]],
    constant float2 &resolution [[buffer(1)]]
) {
    TextVertex v = verts[vid];
    float2 ndc = float2(
        (v.pos.x / max(resolution.x, 1.0)) * 2.0 - 1.0,
        1.0 - (v.pos.y / max(resolution.y, 1.0)) * 2.0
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
    texture2d<float> atlasTex [[texture(0)]]
) {
    if (in.clipRect.z > 0.0 && in.clipRect.w > 0.0) {
        if (in.pixelPos.x < in.clipRect.x || in.pixelPos.x > in.clipRect.x + in.clipRect.z ||
            in.pixelPos.y < in.clipRect.y || in.pixelPos.y > in.clipRect.y + in.clipRect.w) {
            discard_fragment();
        }
    }
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float4 sampleVal = atlasTex.sample(s, in.uv);
    // Atlas stores RGBA premultiplied glyphs: monochrome glyphs are white with crisp alpha,
    // color glyphs (Apple Color Emoji) carry full RGB!
    float alpha = sampleVal.a * in.color.a;
    if (alpha < 0.004) discard_fragment();
    float3 rgb = sampleVal.rgb / max(sampleVal.a, 0.0001);
    // Negative vertex RGB explicitly marks native full-color emoji glyphs (Apple Color Emoji),
    // preserving neutral/dark shading (e.g. 🔍 handle, 🔭 tripod, 😀 eyes) instead of tinting them.
    float3 finalRGB = (in.color.r < 0.0) ? rgb : in.color.rgb;
    return float4(finalRGB, alpha);
}
"""#
}
