import Foundation
import CoreGraphics
import simd

// MARK: - Quiet Button Tone

/// Visual tone for borderless quiet buttons (`UIPrimitives.drawQuietButton`).
/// `.amber` is reserved strictly for `Super` mode and needs-you actions.
public enum ButtonTone: Equatable, Sendable {
    case neutral
    case subtle
    case danger
    case amber
}

// MARK: - Shared Apple-Quiet Metal UI Primitives (Zero AppKit)

/// Canonical AppKit-free Metal UI primitives enforcing Superspace's Quiet Obsidian Sci-Fi
/// and Nordic Daylight visual standard (`docs/design/README.md`).
public enum UIPrimitives {
    /// Draws a clean sentence-case field or section label (`11.5pt .medium`, `pal.skyTextMuted`).
    /// Never uppercases text.
    public static func drawFieldLabel(
        ctx: RenderContext,
        text: String,
        x: Float,
        y: Float,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        guard !text.isEmpty, opacity > 0.005 else { return }
        ctx.drawLine(
            text,
            x: x,
            y: y,
            role: .medium,
            sizePt: 11.5,
            color: ctx.pal.skyTextMuted,
            opacity: opacity,
            clipPx: clipPx
        )
    }

    /// Draws a monochrome primary CTA button (`radius: 8`, `borderWidth: 0`).
    /// Dark Obsidian: crisp white pill with obsidian ink.
    /// Nordic Daylight: crisp obsidian pill with white ink.
    @discardableResult
    public static func drawPrimaryButton(
        ctx: RenderContext,
        label: String,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        enabled: Bool = true,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        let fill = mixColor(
            SIMD4<Float>(0.96, 0.97, 0.99, 0.96),
            SIMD4<Float>(0.08, 0.11, 0.18, 0.94),
            pal.light
        )
        let ink = mixColor(
            SIMD4<Float>(0.06, 0.08, 0.13, 0.96),
            SIMD4<Float>(0.97, 0.98, 1.00, 0.96),
            pal.light
        )

        let fillOpacity: Float = enabled ? 1.0 : 0.36
        let textOpacity: Float = enabled ? 1.0 : 0.56

        ctx.addSolidRect(
            x: x, y: y, w: w, h: h,
            radius: 8,
            fill: fill,
            border: .zero,
            borderWidth: 0,
            opacity: fillOpacity,
            clipPx: clipPx
        )

        if !label.isEmpty {
            let maxTextW = CGFloat(max(8, w - 16))
            let fitted = ctx.atlas.truncateSingleLine(text: label, role: .semibold, sizePt: 12, maxWidthPt: maxTextW)
            let textW = Float(ctx.atlas.measureWidth(text: fitted, role: .semibold, sizePt: 12))
            let textX = x + (w - textW) * 0.5
            let textY = y + (h - 14.4) * 0.5
            ctx.drawLine(
                fitted,
                x: textX,
                y: textY,
                role: .semibold,
                sizePt: 12,
                color: ink,
                opacity: textOpacity,
                clipPx: clipPx
            )
        }

        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
    }

    /// Draws a borderless quiet secondary/action button (`radius: 8`, `borderWidth: 0`).
    /// Supports `.neutral`, `.subtle` (transparent fill), `.danger` (soft rose tint), and
    /// `.amber` (soft amber tint reserved strictly for `Super` / needs-you).
    @discardableResult
    public static func drawQuietButton(
        ctx: RenderContext,
        label: String,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        tone: ButtonTone = .neutral,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        let fill: SIMD4<Float>
        let ink: SIMD4<Float>
        let inkOpacity: Float

        switch tone {
        case .neutral:
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.08),
                SIMD4<Float>(0.08, 0.12, 0.22, 0.07),
                pal.light
            )
            ink = pal.skyTextPrimary
            inkOpacity = 0.90
        case .subtle:
            fill = .zero
            ink = pal.skyTextMuted
            inkOpacity = 0.92
        case .danger:
            fill = mixColor(
                SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.16),
                SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.12),
                pal.light
            )
            ink = mixColor(
                SIMD4<Float>(0.98, 0.54, 0.56, 0.96),
                pal.badRose,
                pal.light
            )
            inkOpacity = 1.0
        case .amber:
            fill = mixColor(
                SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.18),
                SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.14),
                pal.light
            )
            ink = mixColor(
                SIMD4<Float>(1.00, 0.78, 0.42, 0.98),
                pal.warnAmber,
                pal.light
            )
            inkOpacity = 1.0
        }

        if fill.w > 0.001 {
            ctx.addSolidRect(
                x: x, y: y, w: w, h: h,
                radius: 8,
                fill: fill,
                border: .zero,
                borderWidth: 0,
                opacity: 1.0,
                clipPx: clipPx
            )
        }

        if !label.isEmpty {
            let maxTextW = CGFloat(max(8, w - 16))
            let fitted = ctx.atlas.truncateSingleLine(text: label, role: .medium, sizePt: 12, maxWidthPt: maxTextW)
            let textW = Float(ctx.atlas.measureWidth(text: fitted, role: .medium, sizePt: 12))
            let textX = x + (w - textW) * 0.5
            let textY = y + (h - 14.4) * 0.5
            ctx.drawLine(
                fitted,
                x: textX,
                y: textY,
                role: .medium,
                sizePt: 12,
                color: ink,
                opacity: inkOpacity,
                clipPx: clipPx
            )
        }

        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
    }

    /// Draws a quiet recessed text input well with a neutral monochrome hairline
    /// (`0.6pt` unfocused, `0.9pt` soft white/slate when focused — never bright blue).
    public static func drawTextWell(
        ctx: RenderContext,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        focused: Bool,
        radius: Float = 9,
        clipPx: SIMD4<Float> = .zero
    ) {
        let pal = ctx.pal
        let fill = mixColor(
            SIMD4<Float>(0.012, 0.016, 0.028, 0.52),
            SIMD4<Float>(1, 1, 1, 0.68),
            pal.light
        )
        let border = focused
            ? mixColor(
                SIMD4<Float>(1, 1, 1, 0.32),
                SIMD4<Float>(0.10, 0.15, 0.25, 0.34),
                pal.light
            )
            : mixColor(
                SIMD4<Float>(1, 1, 1, 0.11),
                SIMD4<Float>(0.08, 0.12, 0.22, 0.12),
                pal.light
            )
        let borderWidth: Float = focused ? 0.9 : 0.6

        ctx.addSolidRect(
            x: x, y: y, w: w, h: h,
            radius: radius,
            fill: fill,
            border: border,
            borderWidth: borderWidth,
            opacity: 1.0,
            clipPx: clipPx
        )
    }

    /// Draws an Apple-quiet recessed segmented track (`radius: 9`, `borderWidth: 0`) where inactive
    /// segments have zero fill and zero border, and only the single selected segment lifts cleanly
    /// with a borderless monochrome pill (or subtle warm amber wash when `selectedIndex == amberIndex`).
    /// Returns exact segment `CGRect`s in points for hit registration.
    @discardableResult
    public static func drawSegmentedControl(
        ctx: RenderContext,
        labels: [String],
        selectedIndex: Int,
        amberIndex: Int? = nil,
        x: Float,
        y: Float,
        w: Float,
        h: Float = 30,
        clipPx: SIMD4<Float> = .zero
    ) -> [CGRect] {
        guard !labels.isEmpty else { return [] }
        let pal = ctx.pal

        let trackFill = mixColor(
            SIMD4<Float>(0.012, 0.016, 0.028, 0.42),
            SIMD4<Float>(0.06, 0.10, 0.18, 0.065),
            pal.light
        )
        ctx.addSolidRect(
            x: x, y: y, w: w, h: h,
            radius: 9,
            fill: trackFill,
            border: .zero,
            borderWidth: 0,
            opacity: 1.0,
            clipPx: clipPx
        )

        let inset: Float = 2.5
        let innerW = max(1, w - inset * 2)
        let segW = innerW / Float(labels.count)
        let segH = max(1, h - inset * 2)
        let segY = y + inset
        let segRadius: Float = 6.5

        let activeMonoFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.15),
            SIMD4<Float>(1, 1, 1, 0.92),
            pal.light
        )
        let activeAmberFill = mixColor(
            SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.22),
            SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.18),
            pal.light
        )
        let activeAmberInk = mixColor(
            SIMD4<Float>(1.00, 0.78, 0.42, 0.98),
            pal.warnAmber,
            pal.light
        )

        var rects: [CGRect] = []
        rects.reserveCapacity(labels.count)

        let sizePt: CGFloat = 11.8
        let textY = y + (h - Float(sizePt) * 1.2) * 0.5

        for (index, rawLabel) in labels.enumerated() {
            let segX = x + inset + Float(index) * segW
            let hitRect = CGRect(
                x: CGFloat(segX),
                y: CGFloat(y),
                width: CGFloat(segW),
                height: CGFloat(h)
            )
            rects.append(hitRect)

            let isSelected = (index == selectedIndex)
            let isAmberSelected = isSelected && (amberIndex == index)

            if isSelected {
                ctx.addSolidRect(
                    x: segX, y: segY, w: segW, h: segH,
                    radius: segRadius,
                    fill: isAmberSelected ? activeAmberFill : activeMonoFill,
                    border: .zero,
                    borderWidth: 0,
                    opacity: 1.0,
                    clipPx: clipPx
                )
            }

            let role: FontRole = isSelected ? .semibold : .medium
            let ink: SIMD4<Float> = isAmberSelected
                ? activeAmberInk
                : (isSelected ? pal.skyTextPrimary : pal.skyTextMuted)
            let inkOpacity: Float = isSelected ? 1.0 : 0.84

            let maxLabelW = CGFloat(max(8, segW - 10))
            let fitted = ctx.atlas.truncateSingleLine(text: rawLabel, role: role, sizePt: sizePt, maxWidthPt: maxLabelW)
            let labelW = Float(ctx.atlas.measureWidth(text: fitted, role: role, sizePt: sizePt))
            let labelX = segX + (segW - labelW) * 0.5

            ctx.drawLine(
                fitted,
                x: labelX,
                y: textY,
                role: role,
                sizePt: sizePt,
                color: ink,
                opacity: inkOpacity,
                clipPx: clipPx
            )
        }

        return rects
    }

    /// Draws a borderless compact chip (`h: 24`, `radius: 12`, `borderWidth: 0`) with a subtle
    /// monochrome lift when selected (or soft warm amber wash when `selected && amberAccent`).
    @discardableResult
    public static func drawQuietChip(
        ctx: RenderContext,
        label: String,
        x: Float,
        y: Float,
        maxW: Float,
        selected: Bool,
        amberAccent: Bool = false,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        let h: Float = 24
        let padX: Float = 10
        let sizePt: CGFloat = 11.5
        let role: FontRole = selected ? .semibold : .medium

        let maxLabelW = CGFloat(max(8, maxW - padX * 2))
        let fitted = ctx.atlas.truncateSingleLine(text: label, role: role, sizePt: sizePt, maxWidthPt: maxLabelW)
        let labelW = Float(ctx.atlas.measureWidth(text: fitted, role: role, sizePt: sizePt))
        let chipW = min(maxW, max(24, labelW + padX * 2))

        let fill: SIMD4<Float>
        let ink: SIMD4<Float>
        let inkOpacity: Float

        if selected && amberAccent {
            fill = mixColor(
                SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.22),
                SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.16),
                pal.light
            )
            ink = mixColor(
                SIMD4<Float>(1.00, 0.78, 0.42, 0.98),
                pal.warnAmber,
                pal.light
            )
            inkOpacity = 1.0
        } else if selected {
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.15),
                SIMD4<Float>(1, 1, 1, 0.90),
                pal.light
            )
            ink = pal.skyTextPrimary
            inkOpacity = 1.0
        } else {
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.06),
                SIMD4<Float>(0.08, 0.12, 0.22, 0.06),
                pal.light
            )
            ink = pal.skyTextMuted
            inkOpacity = 0.88
        }

        ctx.addSolidRect(
            x: x, y: y, w: chipW, h: h,
            radius: 12,
            fill: fill,
            border: .zero,
            borderWidth: 0,
            opacity: 1.0,
            clipPx: clipPx
        )

        if !fitted.isEmpty {
            let labelX = x + (chipW - labelW) * 0.5
            let labelY = y + (h - Float(sizePt) * 1.2) * 0.5
            ctx.drawLine(
                fitted,
                x: labelX,
                y: labelY,
                role: role,
                sizePt: sizePt,
                color: ink,
                opacity: inkOpacity,
                clipPx: clipPx
            )
        }

        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(chipW), height: CGFloat(h))
    }

    /// Draws canonical Floating Liquid Glass modal chrome on `.skyTop`:
    /// dimming scrim, continuous elevation shadow, 4-pass Dual-Kawase Liquid Glass card (`radius: 18`,
    /// `pal.glassBorder`, `borderWidth: 0.85`), whisper top specular line, clean `15pt .semibold` title
    /// (zero shortcut keycap badge), optional quiet subtitle, and borderless circular `×` close button (`24×24`).
    public static func drawModalChrome(
        ctx: RenderContext,
        windowW: Float,
        windowH: Float,
        sheetW: Float,
        sheetH: Float,
        sheetY: Float? = nil,
        title: String,
        subtitle: String? = nil
    ) -> (sheetX: Float, sheetY: Float, sheetClip: SIMD4<Float>, closeRect: CGRect) {
        let pal = ctx.pal
        let scale = ctx.scale
        ctx.activeLayer = .skyTop

        // 1. Serene full-window dimming scrim
        let scrimCol = mixColor(
            SIMD4<Float>(0.008, 0.012, 0.026, 0.44),
            SIMD4<Float>(0.05, 0.09, 0.16, 0.20),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)

        // 2. Centered sheet geometry
        let sx = (windowW - sheetW) * 0.5
        let sy = sheetY ?? max(44, min(windowH - sheetH - 28, (windowH - sheetH) * 0.44))
        let sheetClip = SIMD4<Float>(sx * scale, sy * scale, sheetW * scale, sheetH * scale)

        // 3. Continuous elevation shadow + 4-pass Dual-Kawase Liquid Glass card + top specular highlight
        ctx.addShadowRect(
            x: sx, y: sy + 14, w: sheetW, h: sheetH,
            radius: 18,
            spread: 36,
            opacity: mixFloat(0.46, 0.22, pal.light)
        )
        ctx.addSkyGlassRect(
            x: sx, y: sy, w: sheetW, h: sheetH,
            radius: 18,
            fill: pal.glassFill,
            border: pal.glassBorder,
            borderWidth: 0.85,
            opacity: 1.0,
            glassStrength: 1.0
        )
        let specularSheen = mixColor(
            SIMD4<Float>(1, 1, 1, 0.13),
            SIMD4<Float>(1, 1, 1, 0.56),
            pal.light
        )
        ctx.addSolidRect(
            x: sx + 18, y: sy + 1, w: max(0, sheetW - 36), h: 0.75,
            radius: 0,
            fill: specularSheen,
            opacity: 1.0,
            clipPx: sheetClip
        )

        // 4. Borderless circular × close button (24×24)
        let padX: Float = 22
        let closeSize: Float = 24
        let closeX = sx + sheetW - padX - closeSize
        let closeY = sy + 16
        let closeRect = CGRect(
            x: CGFloat(closeX),
            y: CGFloat(closeY),
            width: CGFloat(closeSize),
            height: CGFloat(closeSize)
        )
        let closeFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.08),
            SIMD4<Float>(0.08, 0.12, 0.22, 0.07),
            pal.light
        )
        ctx.addSolidRect(
            x: closeX, y: closeY, w: closeSize, h: closeSize,
            radius: 12,
            fill: closeFill,
            border: .zero,
            borderWidth: 0,
            opacity: 1.0,
            clipPx: sheetClip
        )
        let closeGlyph = "×"
        let closeFontPt: CGFloat = 14
        let closeGlyphW = Float(ctx.atlas.measureWidth(text: closeGlyph, role: .medium, sizePt: closeFontPt))
        ctx.drawLine(
            closeGlyph,
            x: closeX + (closeSize - closeGlyphW) * 0.5,
            y: closeY + (closeSize - Float(closeFontPt) * 1.2) * 0.5,
            role: .medium,
            sizePt: closeFontPt,
            color: pal.skyTextMuted,
            opacity: 0.90,
            clipPx: sheetClip
        )

        // 5. Clean title (15pt .semibold, zero keycap badge) + optional quiet subtitle
        let titleX = sx + padX
        let maxTitleW = CGFloat(max(40, closeX - titleX - 12))
        if !title.isEmpty {
            let fittedTitle = ctx.atlas.truncateSingleLine(text: title, role: .semibold, sizePt: 15, maxWidthPt: maxTitleW)
            ctx.drawLine(
                fittedTitle,
                x: titleX,
                y: sy + 17,
                role: .semibold,
                sizePt: 15,
                color: pal.skyTextPrimary,
                opacity: 1.0,
                clipPx: sheetClip
            )
        }
        if let subtitle, !subtitle.isEmpty {
            let fittedSub = ctx.atlas.truncateSingleLine(text: subtitle, role: .regular, sizePt: 11.5, maxWidthPt: maxTitleW)
            ctx.drawLine(
                fittedSub,
                x: titleX,
                y: sy + 37,
                role: .regular,
                sizePt: 11.5,
                color: pal.skyTextMuted,
                opacity: 0.84,
                clipPx: sheetClip
            )
        }

        return (sheetX: sx, sheetY: sy, sheetClip: sheetClip, closeRect: closeRect)
    }

    /// Draws a macOS-style auto-fading overlay scrollbar thumb (zero track, zero border,
    /// completely invisible at rest, slim `3.5pt` rounded translucent thumb while scrolling).
    public static func drawOverlayScrollbar(
        ctx: RenderContext,
        viewportX: Float,
        viewportY: Float,
        viewportW: Float,
        viewportH: Float,
        maxScroll: Float,
        scrollFraction: Float, // 0.0 = top, 1.0 = bottom
        activityAlpha: Float,
        clipPx: SIMD4<Float> = .zero
    ) {
        guard maxScroll > 2.0, viewportH > 44.0, activityAlpha > 0.01 else { return }
        let trackPadY: Float = 6.0
        let trackH = max(24.0, viewportH - trackPadY * 2.0)
        let visibleRatio = viewportH / max(viewportH + maxScroll, 1.0)
        let thumbH = max(26.0, min(trackH * 0.72, trackH * visibleRatio))
        let frac = max(0.0, min(1.0, scrollFraction))
        let thumbW: Float = 3.5
        let thumbX = viewportX + viewportW - thumbW - 4.0
        let thumbY = viewportY + trackPadY + (trackH - thumbH) * frac

        let thumbCol = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.34),
            SIMD4<Float>(0.08, 0.12, 0.22, 0.28),
            ctx.pal.light
        )
        ctx.addSolidRect(
            x: thumbX, y: thumbY, w: thumbW, h: thumbH,
            radius: thumbW * 0.5, fill: thumbCol,
            border: .zero, borderWidth: 0,
            opacity: activityAlpha, clipPx: clipPx
        )
    }
}
