import Foundation
import CoreGraphics
import ZeroKitUI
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
    /// Light Opal: crisp obsidian pill with white ink.
    @discardableResult
    public static func drawPrimaryButton(
        ctx: RenderContext,
        label: String,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        enabled: Bool = true,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        let fill = enabled
            ? mixColor(
                SIMD4<Float>(0.96, 0.96, 0.97, 0.97),
                SIMD4<Float>(0.09, 0.09, 0.10, 0.95),
                pal.light
            )
            : mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.11),
                SIMD4<Float>(0.07, 0.07, 0.09, 0.09),
                pal.light
            )
        let ink = enabled
            ? mixColor(
                SIMD4<Float>(0.05, 0.05, 0.06, 0.98),
                SIMD4<Float>(0.98, 0.98, 0.99, 0.98),
                pal.light
            )
            : pal.textMuted

        let fillOpacity: Float = opacity
        let textOpacity: Float = (enabled ? 1.0 : 0.78) * opacity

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
        hovered: Bool = false,
        enabled: Bool = true,
        opacity: Float = 1.0,
        fontSizePt: CGFloat = 12,
        subtleInkOverride: SIMD4<Float>? = nil,
        dangerInkOverride: SIMD4<Float>? = nil,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        let effectiveHover = hovered && enabled
        let fill: SIMD4<Float>
        let ink: SIMD4<Float>
        let baseInkOpacity: Float

        switch tone {
        case .neutral:
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, effectiveHover ? 0.145 : 0.078),
                SIMD4<Float>(0.07, 0.07, 0.08, effectiveHover ? 0.115 : 0.062),
                pal.light
            )
            ink = pal.skyTextPrimary
            baseInkOpacity = 0.92
        case .subtle:
            fill = effectiveHover
                ? mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.07, 0.07, 0.08, 0.060), pal.light)
                : .zero
            if effectiveHover {
                ink = pal.skyTextPrimary
                baseInkOpacity = 0.94
            } else if let override = subtleInkOverride {
                ink = override
                baseInkOpacity = 1.0
            } else {
                ink = pal.skyTextMuted
                baseInkOpacity = 0.90
            }
        case .danger:
            fill = mixColor(
                SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, effectiveHover ? 0.22 : 0.14),
                SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, effectiveHover ? 0.18 : 0.11),
                pal.light
            )
            if let override = dangerInkOverride {
                ink = override
                baseInkOpacity = 1.0
            } else {
                ink = mixColor(
                    SIMD4<Float>(0.98, 0.54, 0.56, 0.96),
                    pal.badRose,
                    pal.light
                )
                baseInkOpacity = 0.98
            }
        case .amber:
            fill = mixColor(
                SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, effectiveHover ? 0.24 : 0.18),
                SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, effectiveHover ? 0.20 : 0.14),
                pal.light
            )
            ink = mixColor(
                SIMD4<Float>(1.00, 0.78, 0.42, 0.98),
                pal.warnAmber,
                pal.light
            )
            baseInkOpacity = 0.98
        }

        let inkOpacity = (enabled ? baseInkOpacity : baseInkOpacity * 0.50) * opacity
        if fill.w > 0.001 {
            ctx.addSolidRect(
                x: x, y: y, w: w, h: h,
                radius: 8,
                fill: fill,
                border: .zero,
                borderWidth: 0,
                opacity: opacity,
                clipPx: clipPx
            )
        }

        if !label.isEmpty {
            let maxTextW = CGFloat(max(8, w - 16))
            let fitted = ctx.atlas.truncateSingleLine(text: label, role: .medium, sizePt: fontSizePt, maxWidthPt: maxTextW)
            let textW = Float(ctx.atlas.measureWidth(text: fitted, role: .medium, sizePt: fontSizePt))
            let textX = x + (w - textW) * 0.5
            let textY = y + (h - Float(fontSizePt) * 1.2) * 0.5
            ctx.drawLine(
                fitted,
                x: textX,
                y: textY,
                role: .medium,
                sizePt: fontSizePt,
                color: ink,
                opacity: inkOpacity,
                clipPx: clipPx
            )
        }

        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
    }

    /// Draws a Gestalt flat borderless text input well (`borderWidth: 0` unfocused,
    /// whisper neutral `0.6pt` hairline only when actively focused — zero stroked GTK boxes).
    public static func drawTextWell(
        ctx: RenderContext,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        focused: Bool,
        radius: Float = 10,
        clipPx: SIMD4<Float> = .zero
    ) {
        let pal = ctx.pal
        let fill = focused
            ? mixColor(
                SIMD4<Float>(1, 1, 1, 0.075),
                SIMD4<Float>(1, 1, 1, 0.86),
                pal.light
            )
            : mixColor(
                SIMD4<Float>(1, 1, 1, 0.048),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.052),
                pal.light
            )
        let border = focused
            ? mixColor(
                SIMD4<Float>(1, 1, 1, 0.24),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.22),
                pal.light
            )
            : SIMD4<Float>.zero
        let borderWidth: Float = focused ? 0.65 : 0.0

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

    /// Draws a Gestalt flat borderless segmented track (`radius: 10`, `borderWidth: 0`) where inactive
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
        inactiveInkOverride: SIMD4<Float>? = nil,
        clipPx: SIMD4<Float> = .zero
    ) -> [CGRect] {
        guard !labels.isEmpty else { return [] }
        let pal = ctx.pal

        let trackFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.052),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.055),
            pal.light
        )
        ctx.addSolidRect(
            x: x, y: y, w: w, h: h,
            radius: 10,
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
        let segRadius: Float = 7.5

        let activeMonoFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.14),
            SIMD4<Float>(1, 1, 1, 0.94),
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
                : (isSelected ? pal.skyTextPrimary : (inactiveInkOverride ?? pal.skyTextMuted))
            let inkOpacity: Float = isSelected ? 1.0 : (inactiveInkOverride != nil ? 1.0 : 0.84)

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

    /// Draws a compact borderless inline overflow toggle (`Show more · N lines` / `Show less`)
    /// with fitted text, shared Dark/Light theme tokens, and zero stroke borders.
    @discardableResult
    public static func drawOverflowToggle(
        ctx: RenderContext,
        hiddenLineCount: Int,
        isExpanded: Bool,
        x: Float,
        y: Float,
        maxW: Float,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero,
        singularUnit: String = "line",
        pluralUnit: String = "lines"
    ) -> CGRect {
        let pal = ctx.pal
        let label = isExpanded
            ? "Show less"
            : "Show more · \(hiddenLineCount) \(hiddenLineCount == 1 ? singularUnit : pluralUnit)"
        let sizePt: CGFloat = 10.8
        let role: FontRole = .medium
        let padX: Float = 8
        let h: Float = 18
        let availTextW = CGFloat(max(16, maxW - padX * 2))
        let fitted = ctx.atlas.truncateSingleLine(text: label, role: role, sizePt: sizePt, maxWidthPt: availTextW)
        let labelW = Float(ctx.atlas.measureWidth(text: fitted, role: role, sizePt: sizePt))
        let pillW = min(maxW, max(44, labelW + padX * 2))
        let fill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.08),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.075),
            pal.light
        )
        ctx.addSolidRect(
            x: x, y: y, w: pillW, h: h,
            radius: 7, fill: fill, border: .zero, borderWidth: 0,
            opacity: opacity, clipPx: clipPx
        )
        ctx.drawLine(
            fitted, x: x + padX, y: y + 2.4,
            role: role, sizePt: sizePt,
            color: pal.textSecondary, opacity: opacity * 0.94,
            clipPx: clipPx
        )
        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(pillW), height: CGFloat(h))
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
        h: Float = 24,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        let padX: Float = h >= 30 ? 12 : 10
        let sizePt: CGFloat = h >= 30 ? 12.2 : 11.5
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
                SIMD4<Float>(1, 1, 1, 0.14),
                SIMD4<Float>(0.08, 0.085, 0.095, 0.90),
                pal.light
            )
            ink = mixColor(
                pal.skyTextPrimary,
                SIMD4<Float>(0.98, 0.985, 0.995, 1.0),
                pal.light
            )
            inkOpacity = 1.0
        } else {
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.055),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.052),
                pal.light
            )
            // WCAG AA >= 4.5:1 composited contrast in both Dark Obsidian and Light Opal
            ink = mixColor(
                SIMD4<Float>(0.78, 0.78, 0.82, 0.94),
                SIMD4<Float>(0.24, 0.24, 0.28, 0.96),
                pal.light
            )
            inkOpacity = 1.0
        }

        ctx.addSolidRect(
            x: x, y: y, w: chipW, h: h,
            radius: h * 0.5,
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
        safeTopInset: Float = 0,
        bottomKeyboardInset: Float = 0,
        title: String,
        subtitle: String? = nil
    ) -> (sheetX: Float, sheetY: Float, sheetClip: SIMD4<Float>, closeRect: CGRect) {
        let pal = ctx.pal
        let scale = ctx.scale
        ctx.activeLayer = .skyTop

        // 1. Serene achromatic full-window dimming scrim (richer contrast on compact phones so underlying chat never competes)
        let isCompactPhone = windowW < 680
        let scrimCol = mixColor(
            SIMD4<Float>(0.016, 0.018, 0.022, isCompactPhone ? 0.62 : 0.42),
            SIMD4<Float>(0.05, 0.05, 0.06, isCompactPhone ? 0.26 : 0.16),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)

        // 2. Centered sheet geometry (honors hardware safe top & live iOS keyboard bottom clearance when provided)
        let sx = (windowW - sheetW) * 0.5
        let sy: Float
        if let explicitY = sheetY {
            sy = explicitY
        } else if safeTopInset > 0 || bottomKeyboardInset > 0 {
            let minY = max(16, safeTopInset + 10)
            let availBottom = max(minY + 120, windowH - max(18, bottomKeyboardInset + 12))
            let availH = availBottom - minY
            let centered = minY + (availH - sheetH) * 0.44
            sy = max(minY, min(availBottom - sheetH, centered))
        } else {
            sy = max(44, min(windowH - sheetH - 28, (windowH - sheetH) * 0.44))
        }
        let sheetClip = SIMD4<Float>(sx * scale, sy * scale, sheetW * scale, sheetH * scale)

        // 3. Continuous ambient lift shadow + Apple Liquid Glass card (curved optical lensing + directional catchlight rim)
        ctx.addShadowRect(
            x: sx, y: sy, w: sheetW, h: sheetH,
            radius: 20,
            spread: 42,
            opacity: mixFloat(0.42, 0.18, pal.light),
            offsetY: 16,
            hollow: true
        )
        ctx.addSkyGlassRect(
            x: sx, y: sy, w: sheetW, h: sheetH,
            radius: 20,
            fill: pal.glassFill,
            border: pal.glassBorder,
            borderWidth: 1.0,
            opacity: 1.0,
            glassStrength: isCompactPhone ? 0.55 : 1.0
        )
        if isCompactPhone {
            let frostedInterior = mixColor(
                SIMD4<Float>(0.074, 0.078, 0.088, 0.84),
                SIMD4<Float>(0.972, 0.975, 0.984, 0.86),
                pal.light
            )
            ctx.addSolidRect(
                x: sx + 1, y: sy + 1, w: max(0, sheetW - 2), h: max(0, sheetH - 2),
                radius: 19,
                fill: frostedInterior,
                border: .zero,
                borderWidth: 0,
                opacity: 1.0
            )
        }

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
            SIMD4<Float>(1, 1, 1, 0.075),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.06),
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
            SIMD4<Float>(1.0, 1.0, 1.0, 0.32),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.26),
            ctx.pal.light
        )
        ctx.addSolidRect(
            x: thumbX, y: thumbY, w: thumbW, h: thumbH,
            radius: thumbW * 0.5, fill: thumbCol,
            border: .zero, borderWidth: 0,
            opacity: activityAlpha, clipPx: clipPx
        )
    }

    // MARK: - Structured Settings & Adaptive Flow Primitives

    /// Draws an Apple-quiet monochrome toggle switch with 120 Hz velocity-preserving spring travel.
    ///
    /// When `ctx.zeroKitContext` is active, an `id` is supplied, `opacity >= 0.99`, and the slot is
    /// native macOS 27 size (`>= 54×24pt`), delegates directly to `ZeroKitUI.MacOSControls.drawSwitch`
    /// (inheriting `SuperspaceZeroKitTheme.obsidianOpal`, continuous squircle pill, shadow, and Mode 7
    /// Liquid Glass `LiftLayer` lens on press) while keeping a legacy-only fallback for PNG/legacy paths.
    /// Compact (`36×20pt`) or mid-fade switches render spring-interpolated Obsidian/Light Opal geometry.
    @discardableResult
    public static func drawToggleSwitch(
        ctx: RenderContext,
        isOn: Bool,
        x: Float,
        y: Float,
        w: Float = 36,
        h: Float = 20,
        hovered: Bool = false,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero,
        id: String? = nil,
        springs: ControlStateStore? = nil,
        isPressed: Bool = false,
        isEnabled: Bool = true,
        reduceMotion: Bool = false
    ) -> CGRect {
        let switchRect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
        let effectiveReduceMotion = reduceMotion || (ctx.zeroKitContext?.reduceMotion ?? false)
        let progress: Float
        if let id, let springs {
            progress = springs.resolveSwitchProgress(id: id, isOn: isOn, reduceMotion: effectiveReduceMotion)
        } else {
            progress = isOn ? 1.0 : 0.0
        }

        let usedZeroKitNative: Bool
        if let zk = ctx.zeroKitContext,
           let id,
           opacity >= 0.99,
           w >= 54.0,
           h >= 24.0 {
            _ = MacOSControls.drawSwitch(
                into: zk,
                id: id,
                rect: switchRect,
                isOn: isOn,
                progress: springs == nil ? progress : nil,
                isPressed: isPressed && isEnabled,
                isEnabled: isEnabled,
                state: springs,
                clipPt: ctx.zeroKitClipPt(fromPx: clipPx),
                layer: ctx.activeZeroKitLayer
            )
            usedZeroKitNative = true
        } else {
            usedZeroKitNative = false
        }

        let pal = ctx.pal
        let radius = h * 0.5
        let effectiveHover = hovered && isEnabled
        let offTrack = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, effectiveHover ? 0.18 : 0.12),
            SIMD4<Float>(0.07, 0.07, 0.08, effectiveHover ? 0.16 : 0.11),
            pal.light
        )
        let onTrack = mixColor(
            SIMD4<Float>(0.94, 0.95, 0.97, effectiveHover ? 1.0 : 0.92),
            SIMD4<Float>(0.11, 0.11, 0.13, effectiveHover ? 0.98 : 0.90),
            pal.light
        )
        let trackFill = mixColor(offTrack, onTrack, progress)

        let inset: Float = max(2.0, min(2.5, h * 0.125))
        let knobSize = max(8, h - inset * 2)
        let knobTravel = max(0, w - inset * 2 - knobSize)
        let knobX = x + inset + knobTravel * progress
        let knobY = y + inset
        let offKnob = mixColor(
            SIMD4<Float>(0.94, 0.95, 0.97, 0.88),
            SIMD4<Float>(1.00, 1.00, 1.00, 0.95),
            pal.light
        )
        let onKnob = mixColor(
            SIMD4<Float>(0.06, 0.06, 0.08, 0.98),
            SIMD4<Float>(0.99, 0.99, 1.00, 0.99),
            pal.light
        )
        let knobFill = mixColor(offKnob, onKnob, progress)
        let effOpacity = isEnabled ? opacity : opacity * 0.55

        if usedZeroKitNative {
            ctx.addLegacyOnlySolidRect(
                x: x, y: y, w: w, h: h,
                radius: radius,
                fill: trackFill,
                border: .zero,
                borderWidth: 0,
                opacity: effOpacity,
                clipPx: clipPx
            )
            ctx.addLegacyOnlySolidRect(
                x: knobX, y: knobY, w: knobSize, h: knobSize,
                radius: knobSize * 0.5,
                fill: knobFill,
                border: .zero,
                borderWidth: 0,
                opacity: effOpacity,
                clipPx: clipPx
            )
        } else {
            ctx.addSolidRect(
                x: x, y: y, w: w, h: h,
                radius: radius,
                fill: trackFill,
                border: .zero,
                borderWidth: 0,
                opacity: effOpacity,
                clipPx: clipPx
            )
            ctx.addSolidRect(
                x: knobX, y: knobY, w: knobSize, h: knobSize,
                radius: knobSize * 0.5,
                fill: knobFill,
                border: .zero,
                borderWidth: 0,
                opacity: effOpacity,
                clipPx: clipPx
            )
        }

        return switchRect
    }

    /// Draws a native macOS 8-spoke GPU SDF activity spinner via `ZeroKitUI.MacOSControls.drawSpinner`
    /// when `ctx.zeroKitContext` is active, with a quiet pulsing dot fallback for legacy encodes.
    public static func drawActivitySpinner(
        ctx: RenderContext,
        x: Float,
        y: Float,
        size: Float = 14,
        phaseSeconds: Float,
        color: SIMD4<Float>? = nil,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        guard size > 2, opacity > 0.01 else { return }
        let resolvedColor = color ?? ctx.pal.textMuted
        let rect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(size), height: CGFloat(size))
        let pulse = 0.55 + 0.45 * sinf(phaseSeconds * 5.0)
        let dotSz = max(3.0, size * 0.36)
        let dotX = x + (size - dotSz) * 0.5
        let dotY = y + (size - dotSz) * 0.5
        if let zk = ctx.zeroKitContext {
            MacOSControls.drawSpinner(
                into: zk,
                rect: rect,
                phaseSeconds: phaseSeconds,
                color: resolvedColor,
                opacity: opacity,
                clipPt: ctx.zeroKitClipPt(fromPx: clipPx),
                layer: ctx.activeZeroKitLayer
            )
            ctx.addLegacyOnlySolidRect(
                x: dotX, y: dotY, w: dotSz, h: dotSz,
                radius: dotSz * 0.5,
                fill: resolvedColor,
                opacity: opacity * pulse,
                clipPx: clipPx
            )
        } else {
            ctx.addSolidRect(
                x: dotX, y: dotY, w: dotSz, h: dotSz,
                radius: dotSz * 0.5,
                fill: resolvedColor,
                opacity: opacity * pulse,
                clipPx: clipPx
            )
        }
    }

    /// Draws a monochrome determinate progress bar backed by `ZeroKitUI.MacOSControls.drawProgressBar`
    /// (themed by `SuperspaceZeroKitTheme.obsidianOpal`) with legacy/mid-fade fallback parity.
    public static func drawProgressBar(
        ctx: RenderContext,
        x: Float,
        y: Float,
        w: Float,
        h: Float = 8,
        progress: Float,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        guard w > 6, h > 2, opacity > 0.01 else { return }
        let clamped = max(0.0, min(1.0, progress.isFinite ? progress : 0.0))
        let rect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
        let pal = ctx.pal
        let trackFill = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.12),
            SIMD4<Float>(0.07, 0.07, 0.09, 0.10),
            pal.light
        )
        let activeFill = mixColor(
            SIMD4<Float>(0.925, 0.935, 0.955, 0.96),
            SIMD4<Float>(0.095, 0.100, 0.115, 0.95),
            pal.light
        )
        let fillW = clamped > 0.005 ? min(w, max(h, w * clamped)) : 0
        if let zk = ctx.zeroKitContext, opacity >= 0.99 {
            MacOSControls.drawProgressBar(
                into: zk,
                rect: rect,
                progress: clamped,
                clipPt: ctx.zeroKitClipPt(fromPx: clipPx),
                layer: ctx.activeZeroKitLayer
            )
            ctx.addLegacyOnlySolidRect(
                x: x, y: y, w: w, h: h,
                radius: h * 0.5,
                fill: trackFill,
                opacity: opacity,
                clipPx: clipPx
            )
            if fillW > 0 {
                ctx.addLegacyOnlySolidRect(
                    x: x, y: y, w: fillW, h: h,
                    radius: h * 0.5,
                    fill: activeFill,
                    opacity: opacity,
                    clipPx: clipPx
                )
            }
        } else {
            ctx.addSolidRect(
                x: x, y: y, w: w, h: h,
                radius: h * 0.5,
                fill: trackFill,
                opacity: opacity,
                clipPx: clipPx
            )
            if fillW > 0 {
                ctx.addSolidRect(
                    x: x, y: y, w: fillW, h: h,
                    radius: h * 0.5,
                    fill: activeFill,
                    opacity: opacity,
                    clipPx: clipPx
                )
            }
        }
    }

    /// Draws a borderless Gestalt flat tonal group container (`radius: 12`, `borderWidth: 0`)
    /// used to visually group related rows in Settings, Flow, and Inspectors.
    public static func drawSettingsGroup(
        ctx: RenderContext,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        radius: Float = 12,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        guard w > 4, h > 4, opacity > 0.005 else { return }
        let pal = ctx.pal
        let fill = pal.surfaceStepFill
        ctx.addSolidRect(
            x: x, y: y, w: w, h: h,
            radius: radius,
            fill: fill,
            border: .zero,
            borderWidth: 0,
            opacity: opacity,
            clipPx: clipPx
        )
    }

    /// Draws a quiet inset `0.5pt` divider hairline between rows inside a grouped tonal card.
    public static func drawSettingsRowDivider(
        ctx: RenderContext,
        x: Float,
        y: Float,
        w: Float,
        insetX: Float = 14,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) {
        let lineW = max(0, w - insetX * 2)
        guard lineW > 4, opacity > 0.005 else { return }
        ctx.addSolidRect(
            x: x + insetX,
            y: y,
            w: lineW,
            h: 0.5,
            radius: 0,
            fill: ctx.pal.hairlineColor,
            opacity: opacity * 0.72,
            clipPx: clipPx
        )
    }

    /// Layout result for `drawSettingRow`: trailing control rect and total row height (adapts to stacked mode on narrow slots).
    public struct SettingRowLayout: Equatable, Sendable {
        public let rowRect: CGRect
        public let controlRect: CGRect
        public let totalHeight: Float
        public let isStacked: Bool
    }

    /// Measures a structured setting row (horizontal when `w >= 340` and enough label room exists,
    /// otherwise cleanly stacked below the title+subtitle so narrow companion slots never clip).
    public static func measureSettingRow(
        hasSubtitle: Bool,
        w: Float,
        trailingWidth: Float,
        trailingHeight: Float = 28
    ) -> (height: Float, isStacked: Bool) {
        let padX: Float = 14
        let innerW = max(120, w - padX * 2)
        let stacked = (w < 340) || (trailingWidth > innerW * 0.56)
        let textH: Float = hasSubtitle ? 34 : 18
        if stacked {
            let h = 11 + textH + 8 + trailingHeight + 11
            return (h, true)
        } else {
            let h = max(46, max(textH, trailingHeight) + 20)
            return (h, false)
        }
    }

    /// Draws a structured two-column setting row (sentence-case title + optional 1-line muted consequence subtitle
    /// on the left, returning the exact right-aligned or stacked rect for the caller's trailing control).
    @discardableResult
    public static func drawSettingRow(
        ctx: RenderContext,
        title: String,
        subtitle: String? = nil,
        x: Float,
        y: Float,
        w: Float,
        trailingWidth: Float,
        trailingHeight: Float = 28,
        hovered: Bool = false,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) -> SettingRowLayout {
        let pal = ctx.pal
        let padX: Float = 14
        let hasSub = (subtitle?.isEmpty == false)
        let measured = measureSettingRow(
            hasSubtitle: hasSub,
            w: w,
            trailingWidth: trailingWidth,
            trailingHeight: trailingHeight
        )
        let h = measured.height
        let isStacked = measured.isStacked

        if hovered {
            let hoverFill = mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.036),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.036),
                pal.light
            )
            ctx.addSolidRect(
                x: x + 2, y: y + 1, w: max(4, w - 4), h: max(4, h - 2),
                radius: 9, fill: hoverFill,
                border: .zero, borderWidth: 0,
                opacity: opacity, clipPx: clipPx
            )
        }

        let labelMaxW: Float = isStacked
            ? max(60, w - padX * 2)
            : max(60, w - padX * 2 - trailingWidth - 14)

        let textBlockH: Float = hasSub ? 34 : 16
        let textTopY: Float = isStacked ? (y + 11) : (y + (h - textBlockH) * 0.5)

        let fittedTitle = ctx.atlas.truncateSingleLine(
            text: title,
            role: .medium,
            sizePt: 12.6,
            maxWidthPt: CGFloat(labelMaxW)
        )
        ctx.drawLine(
            fittedTitle,
            x: x + padX,
            y: textTopY,
            role: .medium,
            sizePt: 12.6,
            color: pal.textPrimary,
            opacity: opacity * 0.96,
            clipPx: clipPx
        )

        if let subtitle, !subtitle.isEmpty {
            let fittedSub = ctx.atlas.truncateSingleLine(
                text: subtitle,
                role: .regular,
                sizePt: 11.1,
                maxWidthPt: CGFloat(labelMaxW)
            )
            ctx.drawLine(
                fittedSub,
                x: x + padX,
                y: textTopY + 18,
                role: .regular,
                sizePt: 11.1,
                color: pal.textMuted,
                opacity: opacity * mixFloat(0.90, 0.96, pal.light),
                clipPx: clipPx
            )
        }

        let controlX: Float
        let controlY: Float
        let controlW: Float
        if isStacked {
            controlX = x + padX
            controlY = y + 11 + textBlockH + 8
            controlW = min(trailingWidth, max(60, w - padX * 2))
        } else {
            controlW = min(trailingWidth, max(40, w - padX * 2 - 72))
            controlX = x + w - padX - controlW
            controlY = y + (h - trailingHeight) * 0.5
        }

        return SettingRowLayout(
            rowRect: CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h)),
            controlRect: CGRect(x: CGFloat(controlX), y: CGFloat(controlY), width: CGFloat(controlW), height: CGFloat(trailingHeight)),
            totalHeight: h,
            isStacked: isStacked
        )
    }

    /// Draws a quiet borderless navigation item for Settings category rails or Adaptive Flow lanes.
    @discardableResult
    public static func drawCategoryRailItem(
        ctx: RenderContext,
        label: String,
        x: Float,
        y: Float,
        w: Float,
        h: Float = 28,
        selected: Bool,
        badgeText: String? = nil,
        amberBadge: Bool = false,
        hovered: Bool = false,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        if selected {
            let fill = mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.105),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.085),
                pal.light
            )
            ctx.addSolidRect(
                x: x, y: y, w: w, h: h,
                radius: 8, fill: fill,
                border: .zero, borderWidth: 0,
                opacity: opacity, clipPx: clipPx
            )
        } else if hovered {
            let fill = mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.048),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.045),
                pal.light
            )
            ctx.addSolidRect(
                x: x, y: y, w: w, h: h,
                radius: 8, fill: fill,
                border: .zero, borderWidth: 0,
                opacity: opacity, clipPx: clipPx
            )
        }

        var rightBudget = w - 20
        if let badgeText, !badgeText.isEmpty {
            let bw = Float(ctx.atlas.measureWidth(text: badgeText, role: .medium, sizePt: 10.5))
            let bx = x + w - 10 - bw
            let by = y + (h - 12.6) * 0.5
            let bColor = amberBadge ? pal.warnAmber : pal.textMuted
            ctx.drawLine(
                badgeText,
                x: bx, y: by,
                role: .medium, sizePt: 10.5,
                color: bColor,
                opacity: opacity * (amberBadge ? 0.96 : 0.80),
                clipPx: clipPx
            )
            rightBudget = max(24, w - 20 - bw - 8)
        }

        let role: FontRole = selected ? .semibold : .medium
        let fitted = ctx.atlas.truncateSingleLine(
            text: label,
            role: role,
            sizePt: 12.2,
            maxWidthPt: CGFloat(rightBudget)
        )
        ctx.drawLine(
            fitted,
            x: x + 10,
            y: y + (h - 14.6) * 0.5,
            role: role,
            sizePt: 12.2,
            color: selected ? pal.textPrimary : pal.textSecondary,
            opacity: opacity * (selected ? 0.98 : 0.86),
            clipPx: clipPx
        )
        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
    }

    /// Calm, single-row borderless Review Pin Tray shared by `DiffsView` and `FileViewerView`.
    /// Appears ONLY when the active session has >= 1 pinned lines; strictly draft-only insertion.
    public static func drawReviewPinTray(
        ctx: RenderContext,
        state: WorkspaceState,
        x: Float,
        y: Float,
        w: Float,
        h: Float = 34,
        bounds: CGRect,
        alpha: Float,
        clipPx: SIMD4<Float>
    ) {
        let pins = state.currentReviewPins
        guard !pins.isEmpty, alpha > 0.01, w >= 120, h >= 26 else { return }
        let pal = ctx.pal
        let atlas = ctx.atlas

        let trayFill = mixColor(
            SIMD4<Float>(0.11, 0.115, 0.125, 0.92),
            SIMD4<Float>(0.935, 0.938, 0.948, 0.94),
            pal.light
        )
        let subtleFill = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.072),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.064),
            pal.light
        )

        ctx.addSolidRect(
            x: x, y: y, w: w, h: h,
            radius: 11, fill: trayFill,
            border: .zero, borderWidth: 0,
            opacity: alpha, clipPx: clipPx
        )

        func appendHit(_ rect: CGRect, action: HitAction, label: String) {
            guard alpha > 0.5 else { return }
            let clipped = rect.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot))
        }

        let btnH: Float = 24
        let btnY = y + (h - btnH) * 0.5
        var rightCursor = x + w - 6

        // Primary monochrome CTA: `Insert into draft` (compact on narrow slots; measured at 12pt to match drawPrimaryButton)
        let insertLabel = w < 210 ? "Insert" : (w < 300 ? "Insert draft" : "Insert into draft")
        let desiredInsertW = Float(atlas.measureWidth(text: insertLabel, role: .semibold, sizePt: 12)) + 24
        let insertW = min(max(62, desiredInsertW), max(62, w - 16))
        let insertX = rightCursor - insertW
        let insertRect = drawPrimaryButton(
            ctx: ctx,
            label: insertLabel,
            x: insertX, y: btnY, w: insertW, h: btnH,
            enabled: true, opacity: alpha, clipPx: clipPx
        )
        appendHit(insertRect, action: .insertReviewPinsToDraft, label: "Insert \(pins.count) pinned review \(pins.count == 1 ? "line" : "lines") into draft")
        rightCursor = insertX - 6

        // Quiet borderless `Clear` button (stays accessible down to ~150pt widths)
        let clearLabel = "Clear"
        let clearW = Float(atlas.measureWidth(text: clearLabel, role: .medium, sizePt: 11)) + 16
        if rightCursor - clearW >= x + 28 {
            let clearX = rightCursor - clearW
            let clearRect = CGRect(x: CGFloat(clearX), y: CGFloat(btnY), width: CGFloat(clearW), height: CGFloat(btnH))
            ctx.addSolidRect(
                x: clearX, y: btnY, w: clearW, h: btnH,
                radius: 8, fill: subtleFill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            ctx.drawLine(
                clearLabel,
                x: clearX + 8, y: btnY + (btnH - 13.0) * 0.5,
                role: .medium, sizePt: 11,
                color: pal.textSecondary, opacity: alpha * 0.94, clipPx: clipPx
            )
            appendHit(clearRect, action: .clearReviewPins, label: "Clear pinned review lines")
            rightCursor = clearX - 8
        }

        // Left: crisp 5pt pin accent dot + quiet count whisper (strictly bounded by rightCursor — zero overlap!)
        let dotSz: Float = 5.5
        let dotX = x + 10
        let dotY = y + (h - dotSz) * 0.5
        if dotX + dotSz + 4 <= rightCursor {
            ctx.addSolidRect(
                x: dotX, y: dotY, w: dotSz, h: dotSz,
                radius: dotSz * 0.5, fill: pal.accentBlue,
                border: .zero, borderWidth: 0,
                opacity: alpha * 0.92, clipPx: clipPx
            )
        }

        let textX = dotX + dotSz + 7
        let availableTextW = rightCursor - textX
        if availableTextW >= 18 {
            let distinctFiles = Set(pins.map { $0.rawPath }).count
            let summaryText: String
            if availableTextW < 64 {
                summaryText = "\(pins.count)"
            } else if distinctFiles > 1 {
                summaryText = "\(pins.count) lines pinned · \(distinctFiles) files"
            } else {
                summaryText = "\(pins.count) \(pins.count == 1 ? "line" : "lines") pinned"
            }
            let fittedSummary = atlas.truncateSingleLine(
                text: summaryText,
                role: .medium, sizePt: 11.4,
                maxWidthPt: CGFloat(availableTextW)
            )
            ctx.drawLine(
                fittedSummary,
                x: textX, y: y + (h - 13.6) * 0.5,
                role: .medium, sizePt: 11.4,
                color: pal.textPrimary, opacity: alpha * 0.92, clipPx: clipPx
            )
        }
    }

    /// Draws a calm borderless monochrome checkbox (`16×16pt` default) with inverted fill + check glyph when checked.
    @discardableResult
    public static func drawMonochromeCheckbox(
        ctx: RenderContext,
        checked: Bool,
        x: Float,
        y: Float,
        size: Float = 16,
        enabled: Bool = true,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) -> CGRect {
        let pal = ctx.pal
        let fill: SIMD4<Float>
        if checked {
            fill = mixColor(
                SIMD4<Float>(0.94, 0.94, 0.96, enabled ? 0.94 : 0.42),
                SIMD4<Float>(0.10, 0.10, 0.12, enabled ? 0.92 : 0.36),
                pal.light
            )
        } else {
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, enabled ? 0.11 : 0.05),
                SIMD4<Float>(0.07, 0.07, 0.09, enabled ? 0.10 : 0.05),
                pal.light
            )
        }
        ctx.addSolidRect(
            x: x, y: y, w: size, h: size,
            radius: 4.5,
            fill: fill,
            border: .zero,
            borderWidth: 0,
            opacity: opacity,
            clipPx: clipPx
        )
        if checked {
            let checkInk = mixColor(
                SIMD4<Float>(0.05, 0.05, 0.06, enabled ? 0.98 : 0.60),
                SIMD4<Float>(0.98, 0.98, 0.99, enabled ? 0.98 : 0.60),
                pal.light
            )
            let mark = "✓"
            let mw = Float(ctx.atlas.measureWidth(text: mark, role: .semibold, sizePt: 10.5))
            ctx.drawLine(
                mark,
                x: x + (size - mw) * 0.5,
                y: y + (size - 12.6) * 0.5,
                role: .semibold,
                sizePt: 10.5,
                color: checkInk,
                opacity: opacity,
                clipPx: clipPx
            )
        }
        return CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(size), height: CGFloat(size))
    }

    /// Semantic fill color for a quota progress bar (`"green"` | `"orange"` | `"red"`), WCAG AA (>= 4.5:1) tuned across Dark Obsidian & Light Opal.
    public static func quotaSemanticColor(tone: String, light: Float) -> SIMD4<Float> {
        switch tone.lowercased() {
        case "red":
            return mixColor(
                SIMD4<Float>(0.94, 0.36, 0.40, 0.94),
                SIMD4<Float>(0.70, 0.10, 0.16, 1.0),
                light
            )
        case "orange":
            return mixColor(
                SIMD4<Float>(0.98, 0.68, 0.24, 0.94),
                SIMD4<Float>(0.58, 0.27, 0.00, 1.0),
                light
            )
        default:
            return mixColor(
                SIMD4<Float>(0.34, 0.80, 0.56, 0.88),
                SIMD4<Float>(0.07, 0.45, 0.24, 1.0),
                light
            )
        }
    }

    /// Draws a calm borderless quota window progress bar with a crisp 1.5pt vertical usage-pace tick
    /// at `barX + barW * elapsedFraction` and concise `paceLabel` below. Returns total vertical height consumed.
    @discardableResult
    public static func drawQuotaWindowBar(
        ctx: RenderContext,
        window: QuotaWindowModel,
        x: Float,
        y: Float,
        width: Float,
        opacity: Float = 1.0,
        clipPx: SIMD4<Float> = .zero
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let light = pal.light

        // Header row: window label (e.g. "5h") on left, remaining % (or "—") on right
        let remText: String = {
            if let rem = window.remainingPercent {
                return "\(Int(max(0, min(100, rem)).rounded()))% left"
            }
            return "—"
        }()
        let remW = Float(atlas.measureWidth(text: remText, role: .monoMedium, sizePt: 10.2))
        let lblText = atlas.truncateSingleLine(
            text: window.label.isEmpty ? "Window" : window.label,
            role: .medium,
            sizePt: 10.6,
            maxWidthPt: CGFloat(max(24, width - remW - 8))
        )
        ctx.drawLine(
            lblText,
            x: x, y: y,
            role: .medium, sizePt: 10.6,
            color: pal.textSecondary,
            opacity: opacity * 0.92,
            clipPx: clipPx
        )
        let tone = window.resolvedTone
        let remInk: SIMD4<Float> = (tone == "red" || tone == "orange")
            ? quotaSemanticColor(tone: tone, light: light)
            : pal.textPrimary
        ctx.drawLine(
            remText,
            x: x + width - remW, y: y + 0.4,
            role: .monoMedium, sizePt: 10.2,
            color: remInk,
            opacity: opacity * 0.94,
            clipPx: clipPx
        )

        // Progress bar track + semantic used fill + 1.5pt vertical pace tick
        let barY = y + 16.0
        let barH: Float = 5.0
        let barRadius: Float = 2.5
        let trackFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.11),
            SIMD4<Float>(0.07, 0.07, 0.09, 0.11),
            light
        )
        ctx.addSolidRect(
            x: x, y: barY, w: width, h: barH,
            radius: barRadius, fill: trackFill,
            border: .zero, borderWidth: 0,
            opacity: opacity, clipPx: clipPx
        )

        if let usedFrac = window.usedFraction, usedFrac > 0.004 {
            let fillW = max(barH, width * usedFrac)
            let barFill = quotaSemanticColor(tone: tone, light: light)
            ctx.addSolidRect(
                x: x, y: barY, w: min(width, fillW), h: barH,
                radius: barRadius, fill: barFill,
                border: .zero, borderWidth: 0,
                opacity: opacity, clipPx: clipPx
            )
        }

        // Crisp 1.5pt vertical pace tick at `barX + barW * elapsedFraction` (clearly contrasting in Dark Obsidian & Light Opal)
        if let pace = window.pace, pace.elapsedFraction > 0.005, pace.elapsedFraction < 0.995 {
            let tickW: Float = 1.5
            let tickH: Float = barH + 5.0
            let rawTickX = x + width * Float(pace.elapsedFraction) - tickW * 0.5
            let tickX = max(x, min(x + width - tickW, rawTickX))
            let tickY = barY - 2.5
            // Subtle contrasting halo so tick stays crisp whether sitting over empty track or colored fill
            let haloColor = mixColor(
                SIMD4<Float>(0.04, 0.04, 0.05, 0.72),
                SIMD4<Float>(0.98, 0.98, 0.99, 0.85),
                light
            )
            ctx.addSolidRect(
                x: tickX - 0.75, y: tickY - 0.5, w: tickW + 1.5, h: tickH + 1.0,
                radius: 1.25, fill: haloColor,
                border: .zero, borderWidth: 0,
                opacity: opacity, clipPx: clipPx
            )
            let tickColor = mixColor(
                SIMD4<Float>(0.98, 0.98, 1.0, 0.96),
                SIMD4<Float>(0.08, 0.08, 0.10, 0.92),
                light
            )
            ctx.addSolidRect(
                x: tickX, y: tickY, w: tickW, h: tickH,
                radius: 0.75, fill: tickColor,
                border: .zero, borderWidth: 0,
                opacity: opacity, clipPx: clipPx
            )
        }

        var consumedH: Float = 24.5
        if let paceLabel = window.pace?.paceLabel, !paceLabel.isEmpty {
            let fittedPace = atlas.truncateSingleLine(
                text: paceLabel,
                role: .regular,
                sizePt: 10.0,
                maxWidthPt: CGFloat(width)
            )
            let isAheadWarning = (window.pace?.runsOutAt != nil) || (tone == "red")
            let mutedPaceInk = mixColor(
                pal.textMuted,
                SIMD4<Float>(0.30, 0.31, 0.35, 1.0),
                light
            )
            let paceInk: SIMD4<Float> = isAheadWarning
                ? quotaSemanticColor(tone: tone == "red" ? "red" : "orange", light: light)
                : mutedPaceInk
            ctx.drawLine(
                fittedPace,
                x: x, y: barY + barH + 4.5,
                role: .regular, sizePt: 10.0,
                color: paceInk,
                opacity: opacity * (isAheadWarning ? 1.0 : mixFloat(0.88, 1.0, light)),
                clipPx: clipPx
            )
            consumedH += 14.0
        }
        return consumedH
    }
}
