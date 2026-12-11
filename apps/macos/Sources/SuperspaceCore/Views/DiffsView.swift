import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Native GPU Syntax-Highlighted Git Diff Viewer (`Changes` companion slot).
public enum DiffsView {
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
        let selection = ctx.selection
        let scale = ctx.scale

        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)
        let clipPx = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        // Open-canvas rule: zero permanent vertical column divider or enclosing box in split mode;
        // subtle obsidian wash only when morphing fullscreen.
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.86
            let washBg = mixColor(SIMD4<Float>(0.028, 0.036, 0.060, 1.0), SIMD4<Float>(0.955, 0.968, 0.988, 1.0), pal.light)
            ctx.addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha)
        }

        let topPad: Float = (isFullscreenSlot && expClamped > 0.4) ? (14 + safeTopInset) : 6
        let innerX = ax + 14
        let innerW = max(120, aw - 28)

        let allowDemoFallback = state.demoMode || (state.activeSessionId?.hasPrefix("offline-") == true)
        let resolvedChanges: SessionChangesModel? = state.sessionChanges
            ?? (allowDemoFallback ? WorkspaceState.offlineSyntheticChanges : nil)

        let headerY = ay + topPad
        let refreshW: Float = 56
        let refreshRect = CGRect(x: CGFloat(innerX + innerW - refreshW), y: CGFloat(headerY), width: CGFloat(refreshW), height: 22)

        guard let changes = resolvedChanges else {
            // Normal daily-driver mode while awaiting GET /api/sessions/:id/changes
            if !(isFullscreenSlot && expClamped > 0.55) {
                ctx.addContentBlur(
                    x: innerX - 4, y: headerY, w: innerW + 8, h: 32,
                    radius: 14, falloff: 22, opacity: alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
                )
            }
            ctx.addSolidRect(
                x: Float(refreshRect.minX), y: Float(refreshRect.minY), w: refreshW, h: 22,
                radius: 11, fill: pal.activePillFill, border: pal.hairlineColor, borderWidth: 0.65,
                opacity: alpha, clipPx: clipPx
            )
            ctx.drawLine("Refresh", x: Float(refreshRect.minX) + 8, y: Float(refreshRect.minY) + 4.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
            if alpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: refreshRect, action: .refreshDiffs))
            }
            ctx.drawLine("Changes", x: innerX, y: headerY + 3.5, role: .semibold, sizePt: 12, color: pal.textPrimary, opacity: alpha, clipPx: clipPx)

            let bodyTop = headerY + 32
            ctx.addSolidRect(x: innerX, y: bodyTop - 4, w: innerW, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: clipPx)
            let bodyH = max(60, (ay + ah) - bodyTop - 6)
            let bodyClipPx = SIMD4<Float>(ax * scale, bodyTop * scale, aw * scale, bodyH * scale)

            let loadingMsg = atlas.truncateSingleLine(
                text: "Loading uncommitted changes…",
                role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(innerW)
            )
            let msgW = Float(atlas.measureWidth(text: loadingMsg, role: .regular, sizePt: 12.5))
            let msgX = innerX + max(0, (innerW - msgW) * 0.5)
            let msgY = bodyTop + max(18, (bodyH - 18) * 0.42)
            ctx.drawLine(loadingMsg, x: msgX, y: msgY, role: .regular, sizePt: 12.5, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx)
            return 0
        }

        // ContentBlurLayer hugging actual diff header + hunk body (open space below short diffs stays 100% sharp!)
        let selectedForEstimate = (state.selectedDiffFilePath ?? changes.files.first?.path).flatMap { sel in
            changes.files.first(where: { $0.path == sel })
        } ?? changes.files.first
        let estLines = selectedForEstimate?.hunks.reduce(0) { $0 + 1 + $1.lines.count } ?? 0
        let estBodyH = changes.files.isEmpty
            ? 32.0
            : min(max(60, ah - topPad - 12), Float(estLines) * 18.0 + 116.0)
        if !(isFullscreenSlot && expClamped > 0.55) {
            ctx.addContentBlur(
                x: innerX - 4, y: ay + topPad, w: innerW + 8, h: estBodyH,
                radius: 16, falloff: 28, opacity: alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
            )
        }

        let totalAdded = changes.files.reduce(0) { $0 + $1.added }
        let totalRemoved = changes.files.reduce(0) { $0 + $1.removed }
        let branchStr = changes.branch ?? "working tree"

        // Header: `branch · N files · +A / -R` + Refresh button
        ctx.addSolidRect(
            x: Float(refreshRect.minX), y: Float(refreshRect.minY), w: refreshW, h: 22,
            radius: 11, fill: pal.activePillFill, border: pal.hairlineColor, borderWidth: 0.65,
            opacity: alpha, clipPx: clipPx
        )
        ctx.drawLine("Refresh", x: Float(refreshRect.minX) + 8, y: Float(refreshRect.minY) + 4.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
        if alpha > 0.5 {
            ctx.hitRegions.append(HitRegion(rectPt: refreshRect, action: .refreshDiffs))
        }

        let headerSummary = "\(branchStr) · \(changes.files.count) \(changes.files.count == 1 ? "file" : "files")"
        let sumW = Float(atlas.measureWidth(text: headerSummary, role: .semibold, sizePt: 12))
        ctx.drawLine(
            atlas.truncateSingleLine(text: headerSummary, role: .semibold, sizePt: 12, maxWidthPt: CGFloat(max(40, innerW - refreshW - 90))),
            x: innerX, y: headerY + 3.5, role: .semibold, sizePt: 12, color: pal.textPrimary, opacity: alpha, clipPx: clipPx
        )
        let statX = min(innerX + sumW + 10, innerX + innerW - refreshW - 74)
        let addLbl = "+\(totalAdded)"
        let addW = Float(atlas.measureWidth(text: addLbl, role: .monoMedium, sizePt: 11))
        ctx.drawLine(addLbl, x: statX, y: headerY + 4.5, role: .monoMedium, sizePt: 11, color: pal.goodGreen, opacity: alpha, clipPx: clipPx)
        ctx.drawLine("-\(totalRemoved)", x: statX + addW + 6, y: headerY + 4.5, role: .monoMedium, sizePt: 11, color: pal.badRose, opacity: alpha, clipPx: clipPx)

        // Clickable file chips row (only when changed files exist)
        var chipX = innerX
        let chipY = headerY + 29
        let selectedPath = state.selectedDiffFilePath ?? changes.files.first?.path
        for f in changes.files.prefix(6) {
            let leaf = (f.path as NSString).lastPathComponent
            let chipText = "\(leaf) +\(f.added)/-\(f.removed)"
            let chipW = min(innerW * 0.6, Float(atlas.measureWidth(text: chipText, role: .monoMedium, sizePt: 10.5)) + 16)
            if chipX + chipW > innerX + innerW { break }
            let isSel = (f.path == selectedPath)
            let cRect = CGRect(x: CGFloat(chipX), y: CGFloat(chipY), width: CGFloat(chipW), height: 22)
            ctx.addSolidRect(
                x: chipX, y: chipY, w: chipW, h: 22, radius: 11,
                fill: isSel ? pal.activePillFill : mixColor(SIMD4<Float>(1, 1, 1, 0.03), SIMD4<Float>(0.08, 0.12, 0.22, 0.04), pal.light),
                border: isSel ? pal.activePillBorder : pal.hairlineColor,
                borderWidth: isSel ? 0.85 : 0.5,
                opacity: alpha, clipPx: clipPx
            )
            ctx.drawLine(
                atlas.truncateSingleLine(text: chipText, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, chipW - 14))),
                x: chipX + 8, y: chipY + 4.5,
                role: .monoMedium, sizePt: 10.5,
                color: isSel ? pal.textPrimary : pal.textMuted,
                opacity: alpha, clipPx: clipPx
            )
            if alpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: cRect, action: .selectDiffFile(f.path)))
            }
            chipX += chipW + 6
        }

        // Whisper hairline separating header from diff stream
        let bodyTop = changes.files.isEmpty ? (headerY + 32) : (chipY + 30)
        ctx.addSolidRect(x: innerX, y: bodyTop - 4, w: innerW, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: clipPx)

        let bodyH = max(60, (ay + ah) - bodyTop - 6)
        let bodyClipPx = SIMD4<Float>(ax * scale, bodyTop * scale, aw * scale, bodyH * scale)

        let filesToRender: [ChangedFileModel] = {
            if let sel = selectedPath, let match = changes.files.first(where: { $0.path == sel }) {
                return [match]
            }
            return changes.files
        }()

        if filesToRender.isEmpty {
            let rawEmptyMsg = changes.note ?? (changes.git ? "Working tree clean — no uncommitted changes" : "No git repository detected.")
            let emptyMsg = atlas.truncateSingleLine(text: rawEmptyMsg, role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(innerW))
            let msgW = Float(atlas.measureWidth(text: emptyMsg, role: .regular, sizePt: 12.5))
            let msgX = innerX + max(0, (innerW - msgW) * 0.5)
            let msgY = bodyTop + max(18, (bodyH - 18) * 0.42)
            ctx.drawLine(emptyMsg, x: msgX, y: msgY, role: .regular, sizePt: 12.5, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx)
            return 0
        }

        let addTint = SIMD4<Float>(0.16, 0.72, 0.45, 0.14)
        let remTint = SIMD4<Float>(0.92, 0.30, 0.34, 0.14)
        let hunkHeaderBg = mixColor(SIMD4<Float>(0.36, 0.64, 0.96, 0.08), SIMD4<Float>(0.16, 0.44, 0.86, 0.07), pal.light)

        var scrollVP = ScrollViewport(contentHeight: 0, viewportHeight: bodyH, scrollOffset: Float(state.diffScrollY))
        var contentCursor: Float = 4
        let lineH: Float = 18.0
        let gutterW: Float = 68.0

        for file in filesToRender {
            let fileExt = (file.path as NSString).pathExtension

            // File path label
            if scrollVP.isVisible(y: contentCursor, height: 22) {
                let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                ctx.drawLine(
                    atlas.truncateSingleLine(text: file.path, role: .monoMedium, sizePt: 11, maxWidthPt: CGFloat(innerW)),
                    x: innerX, y: drawY + 2, role: .monoMedium, sizePt: 11, color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx
                )
            }
            contentCursor += 24

            if file.binary {
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    ctx.drawLine("Binary file changed", x: innerX, y: drawY, role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx)
                }
                contentCursor += 26
                continue
            }

            if file.hunks.isEmpty {
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    ctx.drawLine("Loading diff hunks…", x: innerX, y: drawY, role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx)
                }
                contentCursor += 26
                continue
            }

            var fileLineOrdinal = 0
            for hunk in file.hunks {
                // Hunk header
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: 20, radius: 6, fill: hunkHeaderBg, opacity: alpha, clipPx: bodyClipPx)
                    let hdr = "@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@"
                    ctx.drawLine(hdr, x: innerX + 8, y: drawY + 3.5, role: .monoMedium, sizePt: 10.5, color: pal.accentBlue, opacity: alpha * 0.9, clipPx: bodyClipPx)
                }
                contentCursor += 24

                var oldLineNo = hunk.oldStart
                var newLineNo = hunk.newStart

                for rawLine in hunk.lines {
                    let logicalLineOrd = fileLineOrdinal
                    fileLineOrdinal += 1

                    let firstChar = rawLine.first
                    let isAdd = (firstChar == "+")
                    let isRem = (firstChar == "-")
                    let isCtx = (firstChar == " ")
                    let codeText: String = (isAdd || isRem || isCtx) ? String(rawLine.dropFirst()) : rawLine

                    let oldStr: String
                    let newStr: String
                    if isAdd {
                        oldStr = ""
                        newStr = "\(newLineNo)"
                        newLineNo += 1
                    } else if isRem {
                        oldStr = "\(oldLineNo)"
                        newStr = ""
                        oldLineNo += 1
                    } else {
                        oldStr = "\(oldLineNo)"
                        newStr = "\(newLineNo)"
                        oldLineNo += 1
                        newLineNo += 1
                    }

                    if scrollVP.isVisible(y: contentCursor, height: lineH) {
                        let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                        if isAdd {
                            ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: addTint, opacity: alpha, clipPx: bodyClipPx)
                        } else if isRem {
                            ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: remTint, opacity: alpha, clipPx: bodyClipPx)
                        }

                        if !oldStr.isEmpty {
                            ctx.drawLine(oldStr, x: innerX + 4, y: drawY + 2, role: .mono, sizePt: 10.2, color: pal.textMuted, opacity: alpha * 0.78, clipPx: bodyClipPx)
                        }
                        if !newStr.isEmpty {
                            ctx.drawLine(newStr, x: innerX + 34, y: drawY + 2, role: .mono, sizePt: 10.2, color: pal.textMuted, opacity: alpha * 0.78, clipPx: bodyClipPx)
                        }
                        ctx.addSolidRect(x: innerX + gutterW - 4, y: drawY, w: 0.5, h: lineH, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: bodyClipPx)

                        let signX = innerX + gutterW + 2
                        if isAdd {
                            ctx.drawLine("+", x: signX, y: drawY + 1.5, role: .monoMedium, sizePt: 11.5, color: pal.goodGreen, opacity: alpha, clipPx: bodyClipPx)
                        } else if isRem {
                            ctx.drawLine("-", x: signX, y: drawY + 1.5, role: .monoMedium, sizePt: 11.5, color: pal.badRose, opacity: alpha, clipPx: bodyClipPx)
                        }

                        let codeX = innerX + gutterW + 14
                        let codeMaxW = max(60, innerW - gutterW - 18)
                        let visibleCode = atlas.truncateSingleLine(text: codeText, role: .mono, sizePt: 11.5, maxWidthPt: CGFloat(codeMaxW))

                        if alpha > 0.5 && drawY + lineH >= bodyTop && drawY <= bodyTop + bodyH {
                            let measuredW = max(12, atlas.measureWidth(text: visibleCode, role: .mono, sizePt: 11.5))
                            selection.registerLine(
                                surface: "diff",
                                blockId: file.path,
                                lineOrdinal: logicalLineOrd,
                                text: visibleCode,
                                rectPt: CGRect(x: CGFloat(codeX), y: CGFloat(drawY + 1), width: measuredW, height: CGFloat(lineH - 2)),
                                role: .mono,
                                sizePt: 11.5
                            )
                        }

                        ctx.drawSyntaxHighlightedLine(
                            visibleCode, fileExtension: fileExt,
                            x: codeX, y: drawY + 1.5, sizePt: 11.5,
                            opacity: alpha * 0.96,
                            clipPx: bodyClipPx
                        )
                    }
                    contentCursor += lineH
                }
                contentCursor += 10
            }
        }

        scrollVP.contentHeight = contentCursor + 24
        if scrollVP.maxOffset > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.diffScrollActivityTime) * alpha
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: ax,
                viewportY: bodyTop,
                viewportW: aw,
                viewportH: bodyH,
                maxScroll: scrollVP.maxOffset,
                scrollFraction: scrollVP.scrollOffset / max(1, scrollVP.maxOffset),
                activityAlpha: sbAlpha,
                clipPx: bodyClipPx
            )
        }
        return Double(scrollVP.maxOffset)
    }
}
