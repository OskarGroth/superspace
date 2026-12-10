import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Declarative Tier-1 Native Surface & Markdown Document view (`Surface` companion slot).
public enum NativeSurfaceView {
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        alpha: Float
    ) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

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
            ctx.addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha)
        } else {
            ctx.addSolidRect(x: ax - 5, y: ay + 4, w: 0.75, h: ah - 8, radius: 0, fill: pal.hairlineColor, opacity: alpha)
        }

        let art = state.selectedArtifact ?? WorkspaceState.defaultNativeSurface
        let contentW = min(max(180, aw - 36), 760)
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = (isFullscreenSlot && expClamped > 0.4) ? 56 : 12

        // ContentBlurLayer hugging the Tier-1 Surface / Document content footprint (open margins stay 100% sharp!)
        if !(isFullscreenSlot && expClamped > 0.55) {
            ctx.addContentBlur(
                x: leftX - 4, y: ay + topOffset, w: contentW + 8, h: max(80, ah - topOffset - 16),
                radius: 16, falloff: 26, opacity: alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0)),
                clipPx: artClip
            )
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

        // Header
        if scrollVP.isVisible(y: cursorY, height: 46) {
            let y = drawY(cursorY)
            ctx.drawLine(art.kind.uppercased(), x: leftX, y: y, role: .semibold, sizePt: 10, color: pal.accentBlue, opacity: alpha, clipPx: artClip)
            ctx.drawLine(
                atlas.truncateSingleLine(text: art.title, role: .semibold, sizePt: 18, maxWidthPt: CGFloat(contentW)),
                x: leftX, y: y + 17, role: .semibold, sizePt: 18, color: pal.textPrimary, opacity: alpha, clipPx: artClip
            )
        }
        cursorY += 44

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
                            ctx.drawLine(t.uppercased(), x: leftX, y: by, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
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
                            ctx.addSolidRect(x: ix, y: iy, w: iw, h: itemH, radius: 12, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip)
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
                    let titleH: Float = title != nil ? 17 : 0
                    let boxH = Float(items.count) * 28 + 14
                    let blockH = titleH + boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 17
                        }
                        ctx.addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip)
                        var by = cy + 9
                        for it in items {
                            ctx.drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(40, contentW - 96))), x: leftX + 14, y: by, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: artClip)
                            let valW = Float(atlas.measureWidth(text: it.display, role: .monoMedium, sizePt: 10.5))
                            ctx.drawLine(it.display, x: leftX + contentW - valW - 14, y: by, role: .monoMedium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha * 0.9, clipPx: artClip)
                            let trackW = contentW - 28
                            let frac = Float(max(0.04, min(1.0, it.value / max(it.maxVal, 0.001))))
                            ctx.addSolidRect(x: leftX + 14, y: by + 16, w: trackW, h: 4.5, radius: 2.25, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                            ctx.addSolidRect(x: leftX + 14, y: by + 16, w: trackW * frac, h: 4.5, radius: 2.25, fill: toneColor(it.tone), opacity: alpha * 0.92, clipPx: artClip)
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
                            ctx.drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 17
                        }
                        ctx.addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip)
                        let colCount = max(1, cols.count + 1)
                        let colW = (contentW - 28) / Float(colCount)
                        var ry = cy + 8
                        ctx.drawLine("ITEM", x: leftX + 14, y: ry, role: .semibold, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        for (ci, col) in cols.enumerated() {
                            ctx.drawLine(atlas.truncateSingleLine(text: col.uppercased(), role: .semibold, sizePt: 9.5, maxWidthPt: CGFloat(max(20, colW - 6))), x: leftX + 14 + Float(ci + 1) * colW, y: ry, role: .semibold, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        }
                        ry += 19
                        for row in rows {
                            ctx.addSolidRect(x: leftX + 12, y: ry - 3, w: contentW - 24, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: row.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(20, colW - 8))), x: leftX + 14, y: ry + 2, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip)
                            for (ci, cell) in row.cells.enumerated() {
                                ctx.drawLine(atlas.truncateSingleLine(text: cell, role: .regular, sizePt: 11.2, maxWidthPt: CGFloat(max(20, colW - 8))), x: leftX + 14 + Float(ci + 1) * colW, y: ry + 2, role: .regular, sizePt: 11.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: artClip)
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
                            ctx.drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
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
                            ctx.drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 18
                        }
                        for kv in items {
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
                        ctx.addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 12, fill: innerCardBg, border: SIMD4<Float>(accent.x, accent.y, accent.z, 0.35), borderWidth: 0.85, opacity: alpha, clipPx: artClip)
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
                            ctx.drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 18
                        }
                        let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.72), SIMD4<Float>(0.07, 0.10, 0.18, 0.065), pal.light)
                        ctx.addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 10, fill: codeBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip)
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
                            ctx.drawLine(t.uppercased(), x: leftX, y: cy, role: .semibold, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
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
                        ctx.addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 10, fill: innerCardBg, border: pal.hairlineColor, borderWidth: 0.75, opacity: alpha, clipPx: artClip)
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

        scrollVP.contentHeight = cursorY + 84
        state.artifactMaxScrollY = Double(scrollVP.maxOffset)
    }
}
