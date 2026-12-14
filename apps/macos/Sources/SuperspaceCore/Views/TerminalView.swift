import Foundation
import CoreGraphics
import simd

/// Stateless bounded-viewport 120Hz GPU Terminal view reading `TerminalSurfaceProvider.snapshot()`.
public enum TerminalView {
    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        terminalProvider: TerminalSurfaceProvider,
        isRemoteConnected: Bool,
        remoteStatusLabel: String?,
        rectPt: CGRect,
        radiusPt: Float,
        safeTopInset: Float = 0,
        alpha: Float,
        hoverPointPt: CGPoint? = nil
    ) -> (gridSize: (cols: Int, rows: Int), clampedScrollLines: Int) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)

        // Bounded foreign viewport rule: crisp rounded inner obsidian viewport frame (`14pt -> 0pt`)
        // Focus is conveyed by the live solid cursor block and subtle neutral rim — never a colored outline.
        let termBg = SIMD4<Float>(0.025, 0.032, 0.052, 0.94)
        let termBorder = mixColor(
            SIMD4<Float>(1, 1, 1, state.terminalFocused ? 0.17 : 0.10),
            SIMD4<Float>(0.08, 0.12, 0.22, state.terminalFocused ? 0.22 : 0.14),
            pal.light
        )
        let borderW: Float = radiusPt > 0.5 ? 0.75 : 0

        ctx.addSolidRect(
            x: ax, y: ay, w: aw, h: ah,
            radius: radiusPt, fill: termBg, border: termBorder, borderWidth: borderW,
            opacity: alpha
        )

        if alpha > 0.5 {
            ctx.hitRegions.append(HitRegion(rectPt: rectPt, action: .focusTerminal, region: .slot))
        }

        let headerH: Float = 26
        let topPad: Float = radiusPt < 1.0 ? (10 + safeTopInset) : 0
        let headerY = ay + topPad
        let contentY = headerY + headerH
        let contentH = max(0, ah - headerH - topPad)
        let terminalContentRect = CGRect(
            x: CGFloat(ax),
            y: CGFloat(contentY),
            width: CGFloat(max(0, aw)),
            height: CGFloat(contentH)
        ).intersection(rectPt)
        let hasUsableContent = !terminalContentRect.isNull && terminalContentRect.width > 24 && terminalContentRect.height > 8
        let termClip = SIMD4<Float>(
            Float(terminalContentRect.minX) * scale,
            Float(terminalContentRect.minY) * scale,
            Float(max(0, terminalContentRect.width)) * scale,
            Float(max(0, terminalContentRect.height)) * scale
        )

        // Minimal bounded viewport header bar
        let isTermActive = terminalProvider.isRunning || isRemoteConnected
        let runDotCol: SIMD4<Float> = isTermActive ? pal.goodGreen : pal.textMuted
        ctx.addSolidRect(x: ax + 12, y: headerY + 10, w: 6, h: 6, radius: 3, fill: runDotCol, opacity: alpha)

        let cellMetrics = atlas.measureMonospaceCell(sizePt: 12.0)
        let cellW = Float(cellMetrics.widthPt)
        let cellH = Float(cellMetrics.heightPt)

        let padX: Float = 14
        let padY: Float = 8
        let gridOriginX = ax + padX
        let gridOriginY = contentY + padY
        let usableW = max(cellW * 12, aw - padX * 2)
        let usableH = max(cellH * 4, ah - topPad - headerH - padY * 2)

        let fitCols = max(20, min(220, Int(floor(usableW / max(1, cellW)))))
        let fitRows = max(6, min(96, Int(floor(usableH / max(1, cellH)))))

        let baseTermTitle = remoteStatusLabel ?? terminalProvider.title
        let headerTitle = "\(baseTermTitle) · \(fitCols)×\(fitRows)"
        ctx.drawLine(
            atlas.truncateSingleLine(text: headerTitle, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(max(40, aw - 110))),
            x: ax + 24, y: headerY + 6.5,
            role: .monoMedium, sizePt: 10.5,
            color: SIMD4<Float>(0.78, 0.83, 0.90, 0.86),
            opacity: alpha
        )
        if !state.terminalFocused {
            let cue = "Click to type"
            let cueW = Float(atlas.measureWidth(text: cue, role: .medium, sizePt: 10))
            ctx.drawLine(
                cue, x: ax + aw - cueW - 12, y: headerY + 7,
                role: .medium, sizePt: 10,
                color: SIMD4<Float>(0.55, 0.61, 0.70, 0.58),
                opacity: alpha
            )
        }
        ctx.addSolidRect(x: ax + 10, y: headerY + headerH, w: aw - 20, h: 0.5, radius: 0, fill: SIMD4<Float>(1, 1, 1, 0.08), opacity: alpha)

        // Render VT100 TerminalSnapshot grouping contiguous same-style cells per row!
        let snap = terminalProvider.snapshot()
        let clampedScroll = max(0, min(snap.scrollbackCount, state.terminalScrollLines))
        guard hasUsableContent else {
            return (gridSize: (cols: fitCols, rows: fitRows), clampedScrollLines: clampedScroll)
        }

        let totalLines = snap.lines.count
        let visibleRowCount = min(fitRows, snap.rows)
        let endIdx = max(0, totalLines - clampedScroll)
        let startIdx = max(0, endIdx - visibleRowCount)

        // Expose lightweight read-only AXTextArea anchor for VoiceOver; visible text is assembled lazily on AX read
        // inside `ReadOnlyTextAreaAccessibilityElement` so 120Hz terminal streaming incurs zero per-frame string joins!
        if alpha > 0.45 && endIdx > startIdx {
            ctx.addAXReadOnlyTextArea(
                id: "terminal-output",
                region: .slot,
                label: baseTermTitle,
                text: "",
                rectPt: CGRect(x: CGFloat(gridOriginX), y: CGFloat(gridOriginY), width: CGFloat(usableW), height: CGFloat(usableH))
            )
        }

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

        // Ghostty-quiet `OSC 133` semantic markers:
        // - Whisper `4pt` circular gutter status dot beside every visible prompt row (ZERO Warp boxes).
        // - On pointer hover over a visible command block, two quiet borderless floating pills (`Copy`, `Ask agent`)
        //   strictly clipped to `terminalContentRect`.
        if !snap.commandBlocks.isEmpty && endIdx > startIdx {
            let visibleStartAbsRow = snap.baseAbsRow + startIdx
            let visibleEndAbsRowExclusive = snap.baseAbsRow + endIdx
            let dotSize: Float = 4.0
            let dotX: Float = ax + 5.0
            let neutralDotColor = mixColor(
                SIMD4<Float>(0.68, 0.72, 0.78, 0.44),
                SIMD4<Float>(0.72, 0.76, 0.82, 0.50),
                pal.light
            )

            for block in snap.commandBlocks {
                guard block.promptAbsRow >= visibleStartAbsRow && block.promptAbsRow < visibleEndAbsRowExclusive else {
                    continue
                }
                let displayRow = block.promptAbsRow - visibleStartAbsRow
                let rowY = gridOriginY + Float(displayRow) * cellH
                if rowY > ay + ah || rowY + cellH < contentY { continue }

                let dotColor: SIMD4<Float>
                if let code = block.exitCode {
                    dotColor = (code == 0) ? pal.goodGreen : pal.badRose
                } else {
                    dotColor = neutralDotColor
                }
                let dotY = rowY + (cellH - dotSize) * 0.5
                ctx.addSolidRect(
                    x: dotX,
                    y: dotY,
                    w: dotSize,
                    h: dotSize,
                    radius: dotSize * 0.5,
                    fill: dotColor,
                    opacity: alpha,
                    clipPx: termClip
                )
            }

            let effectiveHoverPt = hoverPointPt ?? state.hoverPointPt
            if alpha > 0.5, let hoverPt = effectiveHoverPt, terminalContentRect.contains(hoverPt) {
                let cursorAbsRow = snap.baseAbsRow + snap.scrollbackCount + snap.cursorRow
                let hoverY = Float(hoverPt.y)

                for idx in snap.commandBlocks.indices {
                    let block = snap.commandBlocks[idx]
                    let spanStartAbs = block.promptAbsRow
                    let nextPromptAbs = (idx + 1 < snap.commandBlocks.count) ? snap.commandBlocks[idx + 1].promptAbsRow : nil

                    let rawEndAbs: Int
                    if let endAbs = block.endAbsRow {
                        if block.endCol > 0 {
                            rawEndAbs = max(spanStartAbs, endAbs)
                        } else {
                            rawEndAbs = max(spanStartAbs, endAbs > spanStartAbs ? endAbs - 1 : endAbs)
                        }
                    } else if let nextP = nextPromptAbs {
                        rawEndAbs = max(spanStartAbs, nextP - 1)
                    } else {
                        // Bound running block to the live cursor row (never blank rows below the cursor).
                        rawEndAbs = max(spanStartAbs, cursorAbsRow)
                    }
                    let spanEndAbs = nextPromptAbs.map { min(rawEndAbs, max(spanStartAbs, $0 - 1)) } ?? rawEndAbs

                    let visStartAbs = max(spanStartAbs, visibleStartAbsRow)
                    let visEndAbs = min(spanEndAbs, visibleEndAbsRowExclusive - 1)
                    guard visStartAbs <= visEndAbs else { continue }

                    let blockTopY = gridOriginY + Float(visStartAbs - visibleStartAbsRow) * cellH
                    let blockBottomY = gridOriginY + Float(visEndAbs - visibleStartAbsRow + 1) * cellH
                    guard hoverY >= blockTopY && hoverY < blockBottomY else { continue }

                    let pillH: Float = 20
                    let pillRadius: Float = 10
                    let pillPadX: Float = 8
                    let pillGap: Float = 5
                    let pillFontSize: CGFloat = 10.5

                    let copyLabel = "Copy"
                    let askLabel = "Ask agent"
                    let copyW = Float(atlas.measureWidth(text: copyLabel, role: .medium, sizePt: pillFontSize)) + pillPadX * 2
                    let askW = Float(atlas.measureWidth(text: askLabel, role: .medium, sizePt: pillFontSize)) + pillPadX * 2

                    let rightEdge = ax + aw - 10
                    let askX = rightEdge - askW
                    let copyX = askX - pillGap - copyW
                    let minPillY = contentY + 4
                    let maxPillY = max(minPillY, contentY + contentH - pillH - 4)
                    let idealPillY = blockTopY + max(0, (cellH - pillH) * 0.5)
                    let pillY = max(minPillY, min(maxPillY, idealPillY))

                    let pillFill = mixColor(
                        SIMD4<Float>(0.11, 0.13, 0.18, 0.94),
                        SIMD4<Float>(0.16, 0.19, 0.25, 0.95),
                        pal.light
                    )
                    let pillHoverFill = mixColor(
                        SIMD4<Float>(0.19, 0.22, 0.29, 0.98),
                        SIMD4<Float>(0.24, 0.28, 0.36, 0.98),
                        pal.light
                    )
                    let pillTextCol = mixColor(
                        SIMD4<Float>(0.92, 0.94, 0.97, 0.94),
                        SIMD4<Float>(0.96, 0.97, 0.99, 0.98),
                        pal.light
                    )

                    let pills: [(label: String, x: Float, w: Float, action: HitAction, a11y: String)] = [
                        (copyLabel, copyX, copyW, .copyTerminalBlockOutput(block.id), "Copy command output"),
                        (askLabel, askX, askW, .askAgentTerminalBlock(block.id), "Ask agent about command")
                    ]

                    // Draw hover pills in a strictly later Z-layer so their backgrounds ALWAYS occlude
                    // underlying terminal glyphs (within a single layer Metal draws all rects before all text).
                    let savedLayer = ctx.activeLayer
                    ctx.activeLayer = (savedLayer == .nativeArtifact) ? .base : .skyTop
                    defer { ctx.activeLayer = savedLayer }

                    for pill in pills {
                        let rawRect = CGRect(
                            x: CGFloat(pill.x),
                            y: CGFloat(pillY),
                            width: CGFloat(pill.w),
                            height: CGFloat(pillH)
                        )
                        let clippedRect = rawRect.intersection(terminalContentRect)
                        guard !clippedRect.isNull && !clippedRect.isEmpty && clippedRect.width > 12 && clippedRect.height > 8 else {
                            continue
                        }
                        let isPillHovered = clippedRect.contains(hoverPt)
                        ctx.addSolidRect(
                            x: pill.x,
                            y: pillY,
                            w: pill.w,
                            h: pillH,
                            radius: pillRadius,
                            fill: isPillHovered ? pillHoverFill : pillFill,
                            border: .zero,
                            borderWidth: 0,
                            opacity: alpha,
                            clipPx: termClip
                        )
                        let textY = pillY + (pillH - 12.6) * 0.5
                        ctx.drawLine(
                            pill.label,
                            x: pill.x + pillPadX,
                            y: textY,
                            role: .medium,
                            sizePt: pillFontSize,
                            color: pillTextCol,
                            opacity: alpha,
                            clipPx: termClip
                        )
                        ctx.hitRegions.append(
                            HitRegion(
                                rectPt: clippedRect,
                                action: pill.action,
                                accessibilityLabel: pill.a11y,
                                region: .slot
                            )
                        )
                    }
                    break
                }
            }
        }

        return (gridSize: (cols: fitCols, rows: fitRows), clampedScrollLines: clampedScroll)
    }
}
