import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Declarative Tier-1 Native Surface & Markdown Document view (`Surface` companion slot).
public enum NativeSurfaceView {
    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        safeTopInset: Float = 0,
        alpha: Float
    ) -> Double {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)

        let whisperWash = mixColor(SIMD4<Float>(1, 1, 1, 0.036), SIMD4<Float>(0.06, 0.10, 0.18, 0.038), pal.light)
        let artClip = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        // Open-canvas rule: zero permanent vertical column divider or enclosing box in split mode;
        // subtle obsidian wash only when morphing fullscreen.
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.88
            let washBg = mixColor(SIMD4<Float>(0.032, 0.040, 0.066, 1.0), SIMD4<Float>(0.962, 0.974, 0.992, 1.0), pal.light)
            ctx.addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha)
        }

        let isNativeArtifact: (SpaceArtifact) -> Bool = { art in
            art.kind == "surface" || art.kind == "document" || art.kind == "decision"
        }
        let resolvedArtifact: SpaceArtifact?
        if let selected = state.selectedArtifact, isNativeArtifact(selected) {
            resolvedArtifact = selected
        } else if let firstNative = state.spaceArtifacts.first(where: isNativeArtifact) {
            resolvedArtifact = firstNative
        } else if state.demoMode {
            resolvedArtifact = WorkspaceState.defaultNativeSurface
        } else {
            resolvedArtifact = nil
        }
        let contentW = min(max(180, aw - 36), 760)
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = (isFullscreenSlot && expClamped > 0.4) ? (16 + safeTopInset) : 12

        guard let art = resolvedArtifact else {
            // Calm, borderless, quiet obsidian empty state in production mode (zero fake telemetry).
            let emptyH: Float = 72
            let emptyY = ay + max(topOffset + 12, (ah - emptyH) * 0.42)
            let blurOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
            if !(isFullscreenSlot && expClamped > 0.55) && blurOpacity > 0.01 && (contentW + 8) > 4 {
                ctx.addContentBlur(
                    x: leftX - 4, y: emptyY - 12, w: contentW + 8, h: emptyH + 24,
                    radius: 16, falloff: 28, opacity: blurOpacity
                )
            }
            let titleText = atlas.truncateSingleLine(
                text: "No active surface yet",
                role: .medium,
                sizePt: 15,
                maxWidthPt: CGFloat(contentW)
            )
            let subtitleText = atlas.truncateSingleLine(
                text: "Ask an agent to materialize a surface or artifact.",
                role: .regular,
                sizePt: 12,
                maxWidthPt: CGFloat(contentW)
            )
            let titleW = Float(atlas.measureWidth(text: titleText, role: .medium, sizePt: 15))
            let subtitleW = Float(atlas.measureWidth(text: subtitleText, role: .regular, sizePt: 12))
            ctx.drawLine(
                titleText,
                x: leftX + max(0, (contentW - titleW) * 0.5),
                y: emptyY + 12,
                role: .medium,
                sizePt: 15,
                color: pal.textSecondary,
                opacity: alpha * 0.92,
                clipPx: artClip
            )
            ctx.drawLine(
                subtitleText,
                x: leftX + max(0, (contentW - subtitleW) * 0.5),
                y: emptyY + 38,
                role: .regular,
                sizePt: 12,
                color: pal.textMuted,
                opacity: alpha * 0.85,
                clipPx: artClip
            )
            return 0
        }

        // ContentBlurLayer hugging the drawn Tier-1 Surface / Document height (open margins & empty bottom stay 100% sharp!)
        var blurInstanceIndex: Int? = nil
        if !(isFullscreenSlot && expClamped > 0.55) {
            let blurOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
            let initialBlurH = max(80, ah - topOffset - 16)
            if blurOpacity > 0.01 && (contentW + 8) > 4 && initialBlurH > 4 {
                blurInstanceIndex = ctx.layerUI[ctx.activeLayer.rawValue].count
                ctx.addContentBlur(
                    x: leftX - 4, y: ay + topOffset, w: contentW + 8, h: initialBlurH,
                    radius: 16, falloff: 28, opacity: blurOpacity
                )
            }
        }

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

        // Header (clean restrained title without ALL-CAPS eyebrow)
        if scrollVP.isVisible(y: cursorY, height: 32) {
            let y = drawY(cursorY)
            ctx.drawLine(
                atlas.truncateSingleLine(text: art.title, role: .semibold, sizePt: 18, maxWidthPt: CGFloat(contentW)),
                x: leftX, y: y + 2, role: .semibold, sizePt: 18, color: pal.textPrimary, opacity: alpha, clipPx: artClip
            )
        }
        cursorY += 32

        if let payload = art.surfacePayload {
            if let sub = payload.subtitle {
                if scrollVP.isVisible(y: cursorY, height: 22) {
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12, maxWidthPt: CGFloat(contentW)),
                        x: leftX, y: drawY(cursorY), role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: artClip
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
                            ctx.drawLine(t, x: leftX, y: by, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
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
                            ctx.addSolidRect(x: ix, y: iy, w: iw, h: itemH, radius: 10, fill: whisperWash, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                            let deltaW: Float = it.delta != nil ? (Float(atlas.measureWidth(text: it.delta!, role: .monoMedium, sizePt: 10)) + 8) : 0
                            let labelMaxW = CGFloat(max(24, iw - 22 - deltaW))
                            ctx.drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 10.5, maxWidthPt: labelMaxW), x: ix + 12, y: iy + 10, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: it.value, role: .semibold, sizePt: 19, maxWidthPt: CGFloat(max(24, iw - 22))), x: ix + 12, y: iy + 28, role: .semibold, sizePt: 19, color: pal.textPrimary, opacity: alpha, clipPx: artClip)
                            if let d = it.delta {
                                let dw = Float(atlas.measureWidth(text: d, role: .monoMedium, sizePt: 10))
                                ctx.drawLine(d, x: ix + iw - dw - 10, y: iy + 10.5, role: .monoMedium, sizePt: 10, color: toneColor(it.tone), opacity: alpha * 0.95, clipPx: artClip)
                            }
                        }
                    }
                    cursorY += blockH

                case .bars(let title, let items):
                    let titleH: Float = title != nil ? 20 : 0
                    let boxH = Float(items.count) * 28 + 6
                    let blockH = titleH + boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 20
                        }
                        ctx.addSolidRect(x: leftX, y: cy - 3, w: contentW, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                        var by = cy + 4
                        for it in items {
                            ctx.drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(40, contentW - 76))), x: leftX, y: by, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: artClip)
                            let valW = Float(atlas.measureWidth(text: it.display, role: .monoMedium, sizePt: 10.5))
                            ctx.drawLine(it.display, x: leftX + contentW - valW, y: by, role: .monoMedium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha * 0.9, clipPx: artClip)
                            let trackW = contentW
                            let frac = Float(max(0.04, min(1.0, it.value / max(it.maxVal, 0.001))))
                            ctx.addSolidRect(x: leftX, y: by + 16, w: trackW, h: 4.0, radius: 2.0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                            ctx.addSolidRect(x: leftX, y: by + 16, w: trackW * frac, h: 4.0, radius: 2.0, fill: toneColor(it.tone), opacity: alpha * 0.92, clipPx: artClip)
                            by += 28
                        }
                    }
                    cursorY += blockH

                case .compare(let title, let cols, let rows):
                    let titleH: Float = title != nil ? 20 : 0
                    let boxH = 24 + Float(rows.count) * 25 + 4
                    let blockH = titleH + boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 20
                        }
                        let colCount = max(1, cols.count + 1)
                        let colW = contentW / Float(colCount)
                        var ry = cy + 4
                        ctx.drawLine("Item", x: leftX, y: ry, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        for (ci, col) in cols.enumerated() {
                            ctx.drawLine(atlas.truncateSingleLine(text: col, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, colW - 6))), x: leftX + Float(ci + 1) * colW, y: ry, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        }
                        ry += 18
                        for row in rows {
                            ctx.addSolidRect(x: leftX, y: ry - 3, w: contentW, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: row.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(20, colW - 8))), x: leftX, y: ry + 2, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip)
                            for (ci, cell) in row.cells.enumerated() {
                                ctx.drawLine(atlas.truncateSingleLine(text: cell, role: .regular, sizePt: 11.2, maxWidthPt: CGFloat(max(20, colW - 8))), x: leftX + Float(ci + 1) * colW, y: ry + 2, role: .regular, sizePt: 11.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: artClip)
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
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 17
                        }
                        for st in items {
                            let stepH: Float = st.detail != nil ? 33 : 21
                            let dotC: SIMD4<Float> = st.status == "done" ? pal.goodGreen : (st.status == "active" ? pal.accentBlue : (st.status == "blocked" ? pal.badRose : pal.textMuted))
                            ctx.addSolidRect(x: leftX + 4, y: cy + 5, w: 7.5, h: 7.5, radius: 3.75, fill: dotC, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: st.title, role: .medium, sizePt: 11.8, maxWidthPt: CGFloat(max(40, contentW - 24))), x: leftX + 20, y: cy, role: .medium, sizePt: 11.8, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip)
                            if let det = st.detail {
                                ctx.drawLine(atlas.truncateSingleLine(text: det, role: .regular, sizePt: 10.8, maxWidthPt: CGFloat(max(40, contentW - 24))), x: leftX + 20, y: cy + 15, role: .regular, sizePt: 10.8, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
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
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 18
                        }
                        for (idx, kv) in items.enumerated() {
                            if idx > 0 {
                                ctx.addSolidRect(x: leftX, y: cy - 3, w: contentW, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.85, clipPx: artClip)
                            }
                            ctx.drawLine(kv.key, x: leftX, y: cy, role: .medium, sizePt: 12, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: kv.value, role: kv.mono ? .mono : .regular, sizePt: 12, maxWidthPt: CGFloat(max(40, contentW - 140))), x: leftX + 140, y: cy, role: kv.mono ? .mono : .regular, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip)
                            cy += 22
                        }
                    }
                    cursorY += blockH

                case .callout(let title, let body, let tone):
                    let lines = atlas.wrapLines(text: body, role: .regular, sizePt: 12, maxWidthPt: CGFloat(max(40, contentW - 28)), maxLines: 5)
                    let boxH = (title != nil ? 22 : 8) + Float(max(1, lines.count)) * 17.5 + 14
                    let blockH = boxH + 14
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let y = drawY(cursorY)
                        let accent = toneColor(tone)
                        ctx.addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 10, fill: whisperWash, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                        ctx.addSolidRect(x: leftX, y: y + 6, w: 2.5, h: max(12, boxH - 12), radius: 1.25, fill: SIMD4<Float>(accent.x, accent.y, accent.z, 0.72), opacity: alpha, clipPx: artClip)
                        var cy = y + 10
                        if let t = title {
                            ctx.drawLine(t, x: leftX + 14, y: cy, role: .semibold, sizePt: 12, color: accent, opacity: alpha, clipPx: artClip)
                            cy += 19
                        }
                        for ln in lines {
                            ctx.drawLine(ln, x: leftX + 14, y: cy, role: .regular, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: artClip)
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
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 18
                        }
                        let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.54), SIMD4<Float>(0.07, 0.10, 0.18, 0.055), pal.light)
                        ctx.addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 10, fill: codeBg, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                        ctx.drawLine(language.uppercased(), x: leftX + 12, y: cy + 5.5, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        var ly = cy + 22
                        for ln in cappedLines {
                            let trunc = atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(max(40, contentW - 24)))
                            ctx.drawSyntaxHighlightedLine(trunc, fileExtension: language, x: leftX + 12, y: ly, sizePt: 11.2, opacity: alpha * 0.95, clipPx: artClip)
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
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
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
                            ctx.addSolidRect(x: px, y: cy, w: pw, h: 28, radius: 14, fill: pillFill, border: pillBorder, borderWidth: 0.85, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(item.label, x: px + 11, y: cy + 7, role: .medium, sizePt: 11.5, color: pal.textPrimary, opacity: alpha, clipPx: artClip)
                            if alpha > 0.5 && cy + 28 >= ay && cy <= ay + ah {
                                ctx.hitRegions.append(HitRegion(rectPt: rect, action: .triggerSurfaceAction(action: item.action, label: item.label)))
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
                            ctx.drawLine(ln, x: leftX, y: ly, role: .semibold, sizePt: sz, color: pal.textPrimary, opacity: alpha, clipPx: artClip)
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
                            ctx.drawLine(ln, x: leftX, y: ly, role: isBold ? .medium : .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip)
                            ly += 20
                        }
                    }
                    cursorY += blockH
                case .bullet(let txt, let marker):
                    let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(max(40, contentW - 20)), maxLines: 8)
                    let blockH = Float(lines.count) * 20 + 4
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var ly = drawY(cursorY)
                        ctx.drawLine(marker, x: leftX + 2, y: ly, role: .semibold, sizePt: 13.5, color: pal.accentBlue, opacity: alpha, clipPx: artClip)
                        for ln in lines {
                            ctx.drawLine(ln, x: leftX + 18, y: ly, role: .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip)
                            ly += 20
                        }
                    }
                    cursorY += blockH
                case .codeBlock(let lang, let lines):
                    let boxH = 24 + Float(max(1, lines.count)) * 16.5 + 10
                    let blockH = boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let y = drawY(cursorY)
                        let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.54), SIMD4<Float>(0.07, 0.10, 0.18, 0.055), pal.light)
                        ctx.addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 10, fill: codeBg, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                        ctx.drawLine(lang.uppercased(), x: leftX + 12, y: y + 6, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        var ly = y + 23
                        for ln in lines {
                            let trunc = atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.5, maxWidthPt: CGFloat(max(40, contentW - 24)))
                            ctx.drawSyntaxHighlightedLine(trunc, fileExtension: lang, x: leftX + 12, y: ly, sizePt: 11.5, opacity: alpha * 0.94, clipPx: artClip)
                            ly += 16.5
                        }
                    }
                    cursorY += blockH
                }
            }
        }

        if let idx = blurInstanceIndex, idx < ctx.layerUI[ctx.activeLayer.rawValue].count {
            let visibleContentH = max(60, min(ah - topOffset - 16, cursorY - topOffset - scrollVP.scrollOffset))
            ctx.layerUI[ctx.activeLayer.rawValue][idx].rect.w = visibleContentH * scale
        }

        scrollVP.contentHeight = cursorY + 84
        if scrollVP.maxOffset > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.surfaceScrollActivityTime) * alpha
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: ax,
                viewportY: ay + topOffset,
                viewportW: aw,
                viewportH: max(60, ah - topOffset),
                maxScroll: scrollVP.maxOffset,
                scrollFraction: scrollVP.scrollOffset / max(1, scrollVP.maxOffset),
                activityAlpha: sbAlpha,
                clipPx: artClip
            )
        }
        return Double(scrollVP.maxOffset)
    }
}
