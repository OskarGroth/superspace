import Foundation
import CoreGraphics
import simd

/// Stateless bounded-viewport 120Hz GPU Terminal view reading `TerminalSurfaceProvider.snapshot()`.
public enum TerminalView {
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        terminalProvider: TerminalSurfaceProvider,
        isRemoteConnected: Bool,
        remoteStatusLabel: String?,
        lastGridSize: inout (cols: Int, rows: Int),
        onTerminalResize: ((Int, Int) -> Void)?,
        rectPt: CGRect,
        radiusPt: Float,
        alpha: Float
    ) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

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

        ctx.addSolidRect(
            x: ax, y: ay, w: aw, h: ah,
            radius: radiusPt, fill: termBg, border: termBorder, borderWidth: borderW,
            opacity: alpha
        )

        if alpha > 0.5 {
            state.hitRegions.append(HitRegion(rectPt: rectPt, action: .focusTerminal))
        }

        let headerH: Float = 26
        let topPad: Float = radiusPt < 1.0 ? 44 : 0
        let headerY = ay + topPad
        let termClip = SIMD4<Float>(ax * scale, (headerY + headerH) * scale, aw * scale, max(20, ah - headerH - topPad) * scale)

        // Minimal bounded viewport header bar
        let isTermActive = terminalProvider.isRunning || isRemoteConnected
        let runDotCol: SIMD4<Float> = isTermActive ? pal.goodGreen : pal.textMuted
        ctx.addSolidRect(x: ax + 12, y: headerY + 10, w: 6, h: 6, radius: 3, fill: runDotCol, opacity: alpha)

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
            (fitCols != lastGridSize.cols || fitRows != lastGridSize.rows) {
            lastGridSize = (fitCols, fitRows)
            terminalProvider.resize(cols: fitCols, rows: fitRows)
            onTerminalResize?(fitCols, fitRows)
        }

        let baseTermTitle = remoteStatusLabel ?? terminalProvider.title
        let headerTitle = "\(baseTermTitle) · \(fitCols)×\(fitRows)"
        ctx.drawLine(
            atlas.truncateSingleLine(text: headerTitle, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(max(40, aw - 110))),
            x: ax + 24, y: headerY + 6.5,
            role: .monoMedium, sizePt: 10.5,
            color: SIMD4<Float>(0.78, 0.83, 0.90, 0.86),
            opacity: alpha
        )
        let cue = state.terminalFocused ? "Focused" : "Click to type"
        let cueW = Float(atlas.measureWidth(text: cue, role: .medium, sizePt: 10))
        ctx.drawLine(
            cue, x: ax + aw - cueW - 12, y: headerY + 7,
            role: .medium, sizePt: 10,
            color: state.terminalFocused ? pal.accentBlue : SIMD4<Float>(0.55, 0.61, 0.70, 0.62),
            opacity: alpha
        )
        ctx.addSolidRect(x: ax + 10, y: headerY + headerH, w: aw - 20, h: 0.5, radius: 0, fill: SIMD4<Float>(1, 1, 1, 0.08), opacity: alpha)

        // Render VT100 TerminalSnapshot grouping contiguous same-style cells per row!
        let snap = terminalProvider.snapshot()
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
                    ctx.addSolidRect(
                        x: runX, y: rowY, w: runW, h: cellH,
                        radius: 0, fill: effBg, opacity: alpha, clipPx: termClip
                    )
                }
                if isUnderline {
                    ctx.addSolidRect(
                        x: runX, y: rowY + cellH - 2, w: runW, h: 1.0,
                        radius: 0, fill: effFg, opacity: alpha * (isDim ? 0.55 : 0.9), clipPx: termClip
                    )
                }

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
                    while str.last == " " { str.removeLast() }
                    if !str.isEmpty {
                        ctx.drawLine(
                            str,
                            x: runX, y: rowY,
                            role: isBold ? .monoMedium : .mono,
                            sizePt: 12.0,
                            color: effFg,
                            opacity: alpha * (isDim ? 0.55 : 1.0),
                            clipPx: termClip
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
                    ctx.addSolidRect(
                        x: cx, y: cy + 1, w: max(7, cellW), h: cellH - 2,
                        radius: 2, fill: SIMD4<Float>(0.54, 0.78, 0.98, 0.72),
                        opacity: alpha, clipPx: termClip
                    )
                } else {
                    ctx.addSolidRect(
                        x: cx, y: cy + 1, w: max(7, cellW), h: cellH - 2,
                        radius: 2, fill: SIMD4<Float>(0, 0, 0, 0),
                        border: SIMD4<Float>(0.65, 0.74, 0.86, 0.55), borderWidth: 1.0,
                        opacity: alpha, clipPx: termClip
                    )
                }
            }
        }
    }
}
