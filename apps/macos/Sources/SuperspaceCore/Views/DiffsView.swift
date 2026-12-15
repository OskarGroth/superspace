import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Native GPU Syntax-Highlighted Git Diff Viewer (`Changes` companion slot).
public enum DiffsView {
    public static let maxAskAgentHunkLines: Int = 60
    public static let maxAskAgentChars: Int = 3_000
    public static let fileHeaderHeightPt: Float = 26.0
    public static let hunkHeaderHeightPt: Float = 24.0
    public static let diffLineHeightPt: Float = 18.0
    public static let hunkTrailingGapPt: Float = 10.0

    /// Returns the exact scroll-body Y offset for `hunkIndex` inside `file` so `]` / `[`
    /// hunk stepping lands the hunk header directly at the top of the diff viewport.
    public static func hunkContentOffsetY(in file: ChangedFileModel, hunkIndex: Int) -> Float {
        guard !file.hunks.isEmpty else { return 0 }
        let targetIdx = max(0, min(hunkIndex, file.hunks.count - 1))
        var cursor: Float = 4.0 + fileHeaderHeightPt
        if targetIdx > 0 {
            for idx in 0..<targetIdx {
                cursor += hunkHeaderHeightPt
                cursor += Float(file.hunks[idx].lines.count) * diffLineHeightPt
                cursor += hunkTrailingGapPt
            }
        }
        return max(0, cursor - 4.0)
    }

    /// Formats a clean fenced Markdown diff excerpt for 1-click `Ask agent` on a hunk header.
    /// Strictly capped to `<= 60` hunk lines and `<= 3,000` total characters.
    public static func formatAskAgentHunkDraft(filePath: String, hunk: DiffHunkModel) -> String {
        let hunkHeader = "@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@"
        let prefix = "In `\(filePath)` (`\(hunkHeader)`):\n```diff\n\(hunkHeader)\n"
        let suffix = "\n```\n"
        let cappedLines = Array(hunk.lines.prefix(maxAskAgentHunkLines))
        let joinedBody = cappedLines.joined(separator: "\n")
        let full = prefix + joinedBody + suffix
        if full.count <= maxAskAgentChars {
            return full
        }

        let truncationMarker = "\n… (truncated)"
        let budget = max(0, maxAskAgentChars - prefix.count - suffix.count)
        if budget <= truncationMarker.count {
            let trimmedPrefix = String(prefix.prefix(max(0, maxAskAgentChars - suffix.count)))
            return String((trimmedPrefix + suffix).prefix(maxAskAgentChars))
        }

        let bodyBudget = budget - truncationMarker.count
        var acc = ""
        for (idx, line) in cappedLines.enumerated() {
            let piece = (idx == 0 ? "" : "\n") + line
            if acc.count + piece.count <= bodyBudget {
                acc += piece
            } else {
                let remaining = bodyBudget - acc.count
                if remaining > 1 {
                    acc += String(piece.prefix(remaining))
                }
                break
            }
        }
        let result = prefix + acc + truncationMarker + suffix
        return result.count <= maxAskAgentChars ? result : String(result.prefix(maxAskAgentChars))
    }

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
            let washBg = mixColor(SIMD4<Float>(0.032, 0.033, 0.036, 1.0), SIMD4<Float>(0.968, 0.968, 0.972, 1.0), pal.light)
            ctx.addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha)
        }

        let topPad: Float = (isFullscreenSlot && expClamped > 0.4) ? (14 + safeTopInset) : 6
        let innerX = ax + 14
        let innerW = max(120, aw - 28)

        let resolvedChanges = state.resolvedSessionChanges()

        let headerY = ay + topPad
        let refreshW: Float = 56
        let refreshRect = CGRect(x: CGFloat(innerX + innerW - refreshW), y: CGFloat(headerY), width: CGFloat(refreshW), height: 22)
        let subtleChipFill = mixColor(SIMD4<Float>(1, 1, 1, 0.052), SIMD4<Float>(0.07, 0.07, 0.08, 0.052), pal.light)

        guard let changes = resolvedChanges else {
            // Normal daily-driver mode while awaiting GET /api/sessions/:id/changes
            if !(isFullscreenSlot && expClamped > 0.55) {
                ctx.addContentBlur(
                    x: innerX - 4, y: headerY, w: innerW + 8, h: 32,
                    radius: 14, falloff: 32, opacity: alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
                )
            }
            ctx.addSolidRect(
                x: Float(refreshRect.minX), y: Float(refreshRect.minY), w: refreshW, h: 22,
                radius: 11, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                opacity: alpha * 0.85, clipPx: clipPx
            )
            ctx.drawLine("Refresh", x: Float(refreshRect.minX) + 8, y: Float(refreshRect.minY) + 4.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
            if alpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: refreshRect, action: .refreshDiffs, region: .slot))
            }
            ctx.drawLine("Changes", x: innerX, y: headerY + 3.5, role: .semibold, sizePt: 12, color: pal.textPrimary, opacity: alpha, clipPx: clipPx)
            ctx.addAXStaticText(id: "diff:title", region: .slot, text: "Changes", rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(headerY), width: CGFloat(max(40, innerW - refreshW - 8)), height: 22), isHeading: true)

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
            ctx.addAXStaticText(id: "diff:loading", region: .slot, text: "Loading uncommitted changes…", rectPt: CGRect(x: CGFloat(msgX), y: CGFloat(msgY), width: CGFloat(max(40, msgW)), height: 18))
            return 0
        }

        // ContentBlurLayer hugging actual diff header + hunk body (open space below short diffs stays 100% sharp!)
        let selectedPath = state.selectedDiffFilePath ?? changes.files.first?.path
        let selectedFile = selectedPath.flatMap { sel in
            changes.files.first(where: { $0.path == sel })
        } ?? changes.files.first
        let estLines = selectedFile?.hunks.reduce(0) { $0 + 1 + $1.lines.count } ?? 0
        let estBodyH = changes.files.isEmpty
            ? 32.0
            : min(max(60, ah - topPad - 12), Float(estLines) * diffLineHeightPt + 150.0)
        if !(isFullscreenSlot && expClamped > 0.55) {
            ctx.addContentBlur(
                x: innerX - 4, y: ay + topPad, w: innerW + 8, h: estBodyH,
                radius: 16, falloff: 32, opacity: alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
            )
        }

        let totalAdded = changes.files.reduce(0) { $0 + $1.added }
        let totalRemoved = changes.files.reduce(0) { $0 + $1.removed }
        let branchStr = changes.branch ?? "working tree"

        // Row 1: `branch · N files · +A -R` + borderless quiet Refresh button
        ctx.addSolidRect(
            x: Float(refreshRect.minX), y: Float(refreshRect.minY), w: refreshW, h: 22,
            radius: 11, fill: pal.activePillFill, border: .zero, borderWidth: 0,
            opacity: alpha * 0.85, clipPx: clipPx
        )
        ctx.drawLine("Refresh", x: Float(refreshRect.minX) + 8, y: Float(refreshRect.minY) + 4.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
        if alpha > 0.5 {
            ctx.hitRegions.append(HitRegion(rectPt: refreshRect, action: .refreshDiffs, region: .slot))
        }

        let headerSummary = "\(branchStr) · \(changes.files.count) \(changes.files.count == 1 ? "file" : "files")"
        let sumW = Float(atlas.measureWidth(text: headerSummary, role: .semibold, sizePt: 12))
        ctx.drawLine(
            atlas.truncateSingleLine(text: headerSummary, role: .semibold, sizePt: 12, maxWidthPt: CGFloat(max(40, innerW - refreshW - 90))),
            x: innerX, y: headerY + 3.5, role: .semibold, sizePt: 12, color: pal.textPrimary, opacity: alpha, clipPx: clipPx
        )
        ctx.addAXStaticText(
            id: "diff:summary",
            region: .slot,
            text: "\(headerSummary) +\(totalAdded) -\(totalRemoved)",
            rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(headerY), width: CGFloat(max(40, innerW - refreshW - 10)), height: 22),
            isHeading: true
        )
        let statX = min(innerX + sumW + 10, innerX + innerW - refreshW - 74)
        let addLbl = "+\(totalAdded)"
        let addW = Float(atlas.measureWidth(text: addLbl, role: .monoMedium, sizePt: 11))
        ctx.drawLine(addLbl, x: statX, y: headerY + 4.5, role: .monoMedium, sizePt: 11, color: pal.goodGreen, opacity: alpha, clipPx: clipPx)
        ctx.drawLine("-\(totalRemoved)", x: statX + addW + 6, y: headerY + 4.5, role: .monoMedium, sizePt: 11, color: pal.badRose, opacity: alpha, clipPx: clipPx)

        // Row 2: Borderless hunk stepper (`‹` `2/5` `›`) + `Next unreviewed` + quiet `3/11 reviewed` whisper
        var nextRowY = headerY + 28
        if !changes.files.isEmpty {
            let controlsY = nextRowY
            var navX = innerX
            let navH: Float = 20

            let totalHunks = selectedFile?.hunks.count ?? 0
            let clampedHunkIdx = totalHunks > 0 ? max(0, min(state.activeDiffHunkIndex, totalHunks - 1)) : 0
            let hunkCountLabel = totalHunks > 0 ? "\(clampedHunkIdx + 1)/\(totalHunks)" : "0/0"

            // Prev hunk (`‹`)
            let stepW: Float = 22
            let prevRect = CGRect(x: CGFloat(navX), y: CGFloat(controlsY), width: CGFloat(stepW), height: CGFloat(navH))
            ctx.addSolidRect(
                x: navX, y: controlsY, w: stepW, h: navH, radius: 10,
                fill: subtleChipFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            let prevGlyphW = Float(atlas.measureWidth(text: "‹", role: .medium, sizePt: 12))
            ctx.drawLine("‹", x: navX + (stepW - prevGlyphW) * 0.5, y: controlsY + 2.5, role: .medium, sizePt: 12, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
            if alpha > 0.5 {
                let clipped = prevRect.intersection(rectPt)
                if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                    ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .stepDiffHunk(-1), accessibilityLabel: "Previous diff hunk", region: .slot))
                }
            }
            navX += stepW + 5

            // Hunk counter whisper (`2/5`)
            let countW = Float(atlas.measureWidth(text: hunkCountLabel, role: .monoMedium, sizePt: 10.5))
            ctx.drawLine(hunkCountLabel, x: navX, y: controlsY + 4.0, role: .monoMedium, sizePt: 10.5, color: pal.textMuted, opacity: alpha, clipPx: clipPx)
            navX += countW + 5

            // Next hunk (`›`)
            let nextRect = CGRect(x: CGFloat(navX), y: CGFloat(controlsY), width: CGFloat(stepW), height: CGFloat(navH))
            ctx.addSolidRect(
                x: navX, y: controlsY, w: stepW, h: navH, radius: 10,
                fill: subtleChipFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            let nextGlyphW = Float(atlas.measureWidth(text: "›", role: .medium, sizePt: 12))
            ctx.drawLine("›", x: navX + (stepW - nextGlyphW) * 0.5, y: controlsY + 2.5, role: .medium, sizePt: 12, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
            if alpha > 0.5 {
                let clipped = nextRect.intersection(rectPt)
                if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                    ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .stepDiffHunk(1), accessibilityLabel: "Next diff hunk", region: .slot))
                }
            }
            navX += stepW + 8

            // `Next unreviewed` borderless quiet pill
            let reviewedCount = state.reviewedDiffFileCount(in: changes)
            let reviewWhisper = "\(reviewedCount)/\(changes.files.count) reviewed"
            let whisperW = Float(atlas.measureWidth(text: reviewWhisper, role: .medium, sizePt: 10.5))

            let nextUnrevLbl = "Next unreviewed"
            let nextUnrevW = Float(atlas.measureWidth(text: nextUnrevLbl, role: .medium, sizePt: 10.5)) + 16
            if navX + nextUnrevW <= innerX + innerW {
                let nuRect = CGRect(x: CGFloat(navX), y: CGFloat(controlsY), width: CGFloat(nextUnrevW), height: CGFloat(navH))
                ctx.addSolidRect(
                    x: navX, y: controlsY, w: nextUnrevW, h: navH, radius: 10,
                    fill: subtleChipFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(nextUnrevLbl, x: navX + 8, y: controlsY + 3.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
                if alpha > 0.5 {
                    let clipped = nuRect.intersection(rectPt)
                    if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                        ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .jumpToNextUnreviewedDiffFile, accessibilityLabel: "Jump to next unreviewed file", region: .slot))
                    }
                }
                navX += nextUnrevW + 8
            }

            // Right-aligned quiet monochrome reviewed progress whisper (`3/11 reviewed`)
            let whisperX = innerX + innerW - whisperW
            if whisperX >= navX + 4 {
                ctx.drawLine(reviewWhisper, x: whisperX, y: controlsY + 3.8, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.9, clipPx: clipPx)
            }

            nextRowY += 26
        }

        // Row 3+: Expandable file chips list (ZERO silent `.prefix(6)` truncation!)
        var chipsBottomY = nextRowY
        if !changes.files.isEmpty {
            let chipH: Float = 22
            let chipRowGap: Float = 5
            let chipGap: Float = 6
            let maxChipW = max(72, innerW * 0.55)

            func chipInfo(for file: ChangedFileModel) -> (text: String, width: Float, reviewed: Bool) {
                let leaf = (file.path as NSString).lastPathComponent
                let reviewed = state.isDiffFileReviewed(file)
                let prefix = reviewed ? "✓ " : ""
                let text = "\(prefix)\(leaf) +\(file.added)/-\(file.removed)"
                let w = min(maxChipW, Float(atlas.measureWidth(text: text, role: .monoMedium, sizePt: 10.5)) + 16)
                return (text, w, reviewed)
            }

            let allChipInfos = changes.files.map { (file: $0, info: chipInfo(for: $0)) }
            let singleRowFitsAll: Bool = {
                var x = innerX
                for item in allChipInfos {
                    if x > innerX && x + item.info.width > innerX + innerW {
                        return false
                    }
                    x += item.info.width + chipGap
                }
                return true
            }()

            if state.diffFilesExpanded || singleRowFitsAll {
                // Render files wrapping cleanly across rows; if a very large PR exceeds available header height,
                // keep the active file window visible and surface remaining count with quick step hint (never silently drop).
                var cx = innerX
                var cy = nextRowY
                let maxChipsAreaBottom = max(nextRowY + chipH, ay + ah - 88)
                var drawnCount = 0
                for item in allChipInfos {
                    if cx > innerX && cx + item.info.width > innerX + innerW {
                        cx = innerX
                        cy += chipH + chipRowGap
                    }
                    if cy + chipH > maxChipsAreaBottom && cy > nextRowY {
                        break
                    }
                    let isSel = (item.file.path == selectedPath)
                    let cRect = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(item.info.width), height: CGFloat(chipH))
                    ctx.addSolidRect(
                        x: cx, y: cy, w: item.info.width, h: chipH, radius: 11,
                        fill: isSel ? pal.activePillFill : mixColor(SIMD4<Float>(1, 1, 1, 0.035), SIMD4<Float>(0.07, 0.07, 0.08, 0.035), pal.light),
                        border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                    )
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: item.info.text, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, item.info.width - 14))),
                        x: cx + 8, y: cy + 4.5,
                        role: .monoMedium, sizePt: 10.5,
                        color: isSel ? pal.textPrimary : (item.info.reviewed ? pal.textSecondary : pal.textMuted),
                        opacity: alpha * (item.info.reviewed && !isSel ? 0.80 : 1.0),
                        clipPx: clipPx
                    )
                    if alpha > 0.5 {
                        let clipped = cRect.intersection(rectPt)
                        if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .selectDiffFile(item.file.path), region: .slot, semantics: .tab(selected: isSel, groupId: "diff-files")))
                        }
                    }
                    cx += item.info.width + chipGap
                    drawnCount += 1
                }

                let hiddenOverflow = max(0, allChipInfos.count - drawnCount)
                // Borderless `Collapse` toggle (plus remaining overflow indicator if > viewport)
                if state.diffFilesExpanded && !singleRowFitsAll {
                    let collapseLbl = hiddenOverflow > 0 ? "+\(hiddenOverflow) more · Collapse" : "Collapse"
                    let collapseW = min(innerW, Float(atlas.measureWidth(text: collapseLbl, role: .medium, sizePt: 10.5)) + 16)
                    if cx > innerX && cx + collapseW > innerX + innerW {
                        cx = innerX
                        cy += chipH + chipRowGap
                    }
                    let toggleRect = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(collapseW), height: CGFloat(chipH))
                    ctx.addSolidRect(
                        x: cx, y: cy, w: collapseW, h: chipH, radius: 11,
                        fill: subtleChipFill, border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clipPx
                    )
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: collapseLbl, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(24, collapseW - 14))),
                        x: cx + 8, y: cy + 4.5,
                        role: .medium, sizePt: 10.5,
                        color: pal.textSecondary, opacity: alpha, clipPx: clipPx
                    )
                    if alpha > 0.5 {
                        let clipped = toggleRect.intersection(rectPt)
                        if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .toggleDiffFilesExpanded, accessibilityLabel: "Collapse file list", region: .slot, semantics: .disclosure(expanded: true)))
                        }
                    }
                }
                chipsBottomY = cy + chipH + 8
            } else {
                // Collapsed single row: show as many chips as fit + borderless `Show all N files` toggle
                let expandLbl = "Show all \(changes.files.count) files"
                let expandW = min(innerW * 0.48, Float(atlas.measureWidth(text: expandLbl, role: .medium, sizePt: 10.5)) + 16)
                let limitX = innerX + innerW - expandW - chipGap
                var cx = innerX
                let cy = nextRowY
                for item in allChipInfos {
                    if cx + item.info.width > limitX && cx > innerX { break }
                    let drawnW = min(item.info.width, max(44, limitX - cx))
                    let isSel = (item.file.path == selectedPath)
                    let cRect = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(drawnW), height: CGFloat(chipH))
                    ctx.addSolidRect(
                        x: cx, y: cy, w: drawnW, h: chipH, radius: 11,
                        fill: isSel ? pal.activePillFill : mixColor(SIMD4<Float>(1, 1, 1, 0.035), SIMD4<Float>(0.07, 0.07, 0.08, 0.035), pal.light),
                        border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                    )
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: item.info.text, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, drawnW - 14))),
                        x: cx + 8, y: cy + 4.5,
                        role: .monoMedium, sizePt: 10.5,
                        color: isSel ? pal.textPrimary : (item.info.reviewed ? pal.textSecondary : pal.textMuted),
                        opacity: alpha * (item.info.reviewed && !isSel ? 0.80 : 1.0),
                        clipPx: clipPx
                    )
                    if alpha > 0.5 {
                        let clipped = cRect.intersection(rectPt)
                        if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .selectDiffFile(item.file.path), region: .slot, semantics: .tab(selected: isSel, groupId: "diff-files")))
                        }
                    }
                    cx += drawnW + chipGap
                }

                let toggleRect = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(expandW), height: CGFloat(chipH))
                ctx.addSolidRect(
                    x: cx, y: cy, w: expandW, h: chipH, radius: 11,
                    fill: subtleChipFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(text: expandLbl, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(24, expandW - 14))),
                    x: cx + 8, y: cy + 4.5,
                    role: .medium, sizePt: 10.5,
                    color: pal.textSecondary, opacity: alpha, clipPx: clipPx
                )
                if alpha > 0.5 {
                    let clipped = toggleRect.intersection(rectPt)
                    if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                        ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .toggleDiffFilesExpanded, accessibilityLabel: expandLbl, region: .slot, semantics: .disclosure(expanded: false)))
                    }
                }
                chipsBottomY = cy + chipH + 8
            }
        }

        // Whisper hairline separating header from diff stream
        let bodyTop = changes.files.isEmpty ? (headerY + 32) : chipsBottomY
        ctx.addSolidRect(x: innerX, y: bodyTop - 4, w: innerW, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: clipPx)

        let hasReviewPins = !state.currentReviewPins.isEmpty && ah > 140
        let trayH: Float = 34
        let trayReserve: Float = hasReviewPins ? (trayH + 10) : 0
        let rawBodyH = max(0, (ay + ah) - bodyTop - 6 - trayReserve)
        let bodyRect = CGRect(x: CGFloat(ax), y: CGFloat(bodyTop), width: CGFloat(max(0, aw)), height: CGFloat(rawBodyH)).intersection(rectPt)
        if hasReviewPins {
            UIPrimitives.drawReviewPinTray(
                ctx: ctx,
                state: state,
                x: innerX,
                y: ay + ah - trayH - 6,
                w: innerW,
                h: trayH,
                bounds: rectPt,
                alpha: alpha,
                clipPx: clipPx
            )
        }
        guard !bodyRect.isNull && bodyRect.width > 12 && bodyRect.height > 8 else {
            return 0
        }
        let bodyH = Float(bodyRect.height)
        let bodyClipPx = SIMD4<Float>(
            Float(bodyRect.minX) * scale,
            Float(bodyRect.minY) * scale,
            Float(bodyRect.width) * scale,
            Float(bodyRect.height) * scale
        )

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
            ctx.addAXStaticText(id: "diff:empty", region: .slot, text: rawEmptyMsg, rectPt: CGRect(x: CGFloat(msgX), y: CGFloat(msgY), width: CGFloat(max(40, msgW)), height: 18))
            return 0
        }

        let addTint = SIMD4<Float>(0.16, 0.72, 0.45, 0.14)
        let remTint = SIMD4<Float>(0.92, 0.30, 0.34, 0.14)
        let hunkHeaderBg = mixColor(SIMD4<Float>(0.36, 0.64, 0.96, 0.08), SIMD4<Float>(0.16, 0.44, 0.86, 0.07), pal.light)
        let activeHunkHeaderBg = mixColor(SIMD4<Float>(0.36, 0.64, 0.96, 0.15), SIMD4<Float>(0.16, 0.44, 0.86, 0.13), pal.light)
        let askPillBg = mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(0.07, 0.07, 0.08, 0.075), pal.light)

        var scrollVP = ScrollViewport(contentHeight: 0, viewportHeight: bodyH, scrollOffset: Float(state.diffScrollY))
        var contentCursor: Float = 4
        let lineH: Float = diffLineHeightPt
        let gutterW: Float = 68.0

        for file in filesToRender {
            let fileExt = (file.path as NSString).pathExtension
            let isReviewed = state.isDiffFileReviewed(file)

            // File path label + quiet borderless monochrome `Mark reviewed` / `✓ Reviewed` toggle pill
            if scrollVP.isVisible(y: contentCursor, height: fileHeaderHeightPt) {
                let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                let canReview = DiffFileHash.hasVerifiableContent(for: file)
                let revLabel = canReview ? (isReviewed ? "✓ Reviewed" : "Mark reviewed") : (file.binary ? "Binary" : "Load to review")
                let revW = Float(atlas.measureWidth(text: revLabel, role: .medium, sizePt: 10.5)) + 16
                let revH: Float = 20
                let revX = innerX + innerW - revW
                let revRect = CGRect(x: CGFloat(revX), y: CGFloat(drawY), width: CGFloat(revW), height: CGFloat(revH))

                ctx.drawLine(
                    atlas.truncateSingleLine(text: file.path, role: .monoMedium, sizePt: 11, maxWidthPt: CGFloat(max(40, innerW - revW - 10))),
                    x: innerX, y: drawY + 3, role: .monoMedium, sizePt: 11, color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx
                )
                ctx.addAXStaticText(
                    id: "diff:file:\(file.path)",
                    region: .slot,
                    text: file.path,
                    rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(max(40, innerW - revW - 10)), height: CGFloat(revH)),
                    isHeading: true
                )

                ctx.addSolidRect(
                    x: revX, y: drawY, w: revW, h: revH, radius: 10,
                    fill: (canReview && isReviewed) ? pal.activePillFill : subtleChipFill,
                    border: .zero, borderWidth: 0,
                    opacity: alpha * (canReview ? 1.0 : 0.65), clipPx: bodyClipPx
                )
                ctx.drawLine(
                    revLabel, x: revX + 8, y: drawY + 3.5,
                    role: .medium, sizePt: 10.5,
                    color: (canReview && isReviewed) ? pal.textPrimary : (canReview ? pal.textSecondary : pal.textMuted),
                    opacity: alpha, clipPx: bodyClipPx
                )

                let clippedRevRect = revRect.intersection(bodyRect)
                if alpha > 0.5 && (canReview || !file.binary) && !clippedRevRect.isNull && clippedRevRect.width >= 4 && clippedRevRect.height >= 4 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: clippedRevRect,
                        action: .toggleDiffFileReviewed(file.path),
                        accessibilityLabel: isReviewed ? "Mark \(file.path) unreviewed" : "Mark \(file.path) reviewed",
                        region: .slot,
                        semantics: .switchToggle(isOn: isReviewed)
                    ))
                }
            }
            contentCursor += fileHeaderHeightPt

            if file.binary {
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    ctx.drawLine("Binary file changed", x: innerX, y: drawY, role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx)
                    ctx.addAXStaticText(id: "diff:binary:\(file.path)", region: .slot, text: "Binary file changed", rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(innerW), height: 18))
                }
                contentCursor += 26
                continue
            }

            if file.hunks.isEmpty {
                if scrollVP.isVisible(y: contentCursor, height: 22) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    ctx.drawLine("Loading diff hunks…", x: innerX, y: drawY, role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx)
                    ctx.addAXStaticText(id: "diff:loading:\(file.path)", region: .slot, text: "Loading diff hunks…", rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(innerW), height: 18))
                }
                contentCursor += 26
                continue
            }

            let clampedActiveHunk = max(0, min(state.activeDiffHunkIndex, file.hunks.count - 1))
            var fileLineOrdinal = 0
            for (hunkIndex, hunk) in file.hunks.enumerated() {
                // Hunk header + right-aligned borderless `Ask agent` pill (strictly clipped to `bodyRect`)
                if scrollVP.isVisible(y: contentCursor, height: hunkHeaderHeightPt) {
                    let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                    let isActiveHunk = (file.path == selectedPath && hunkIndex == clampedActiveHunk)
                    ctx.addSolidRect(
                        x: innerX, y: drawY, w: innerW, h: 20, radius: 6,
                        fill: isActiveHunk ? activeHunkHeaderBg : hunkHeaderBg,
                        border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: bodyClipPx
                    )

                    let askLbl = "Ask agent"
                    let askW = Float(atlas.measureWidth(text: askLbl, role: .medium, sizePt: 10.2)) + 14
                    let askH: Float = 16
                    let askX = innerX + innerW - askW - 3
                    let askY = drawY + 2
                    let askRect = CGRect(x: CGFloat(askX), y: CGFloat(askY), width: CGFloat(askW), height: CGFloat(askH))

                    let hdr = "@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@"
                    let fittedHdr = atlas.truncateSingleLine(
                        text: hdr,
                        role: .monoMedium,
                        sizePt: 10.5,
                        maxWidthPt: CGFloat(max(40, innerW - askW - 18))
                    )
                    ctx.drawLine(fittedHdr, x: innerX + 8, y: drawY + 3.5, role: .monoMedium, sizePt: 10.5, color: pal.accentBlue, opacity: alpha * 0.92, clipPx: bodyClipPx)

                    if innerW > askW + 48 {
                        ctx.addSolidRect(
                            x: askX, y: askY, w: askW, h: askH, radius: 8,
                            fill: askPillBg, border: .zero, borderWidth: 0,
                            opacity: alpha, clipPx: bodyClipPx
                        )
                        ctx.drawLine(
                            askLbl, x: askX + 7, y: askY + 1.8,
                            role: .medium, sizePt: 10.2,
                            color: pal.textPrimary, opacity: alpha * 0.92, clipPx: bodyClipPx
                        )
                        let clippedAskRect = askRect.intersection(bodyRect)
                        if alpha > 0.5 && !clippedAskRect.isNull && clippedAskRect.width >= 4 && clippedAskRect.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clippedAskRect,
                                action: .askAgentDiffHunk(filePath: file.path, hunkIndex: hunkIndex),
                                accessibilityLabel: "Ask agent about hunk \(hunkIndex + 1)",
                                region: .slot
                            ))
                        }
                    }
                }
                contentCursor += hunkHeaderHeightPt

                var oldLineNo = hunk.oldStart
                var newLineNo = hunk.newStart

                for rawLine in hunk.lines {
                    let logicalLineOrd = fileLineOrdinal
                    fileLineOrdinal += 1

                    let firstByte = rawLine.utf8.first
                    let isAdd = (firstByte == 0x2B) // '+'
                    let isRem = (firstByte == 0x2D) // '-'
                    let isCtx = (firstByte == 0x20) // ' '

                    let curOldLineNo = oldLineNo
                    let curNewLineNo = newLineNo
                    if isAdd {
                        newLineNo += 1
                    } else if isRem {
                        oldLineNo += 1
                    } else {
                        oldLineNo += 1
                        newLineNo += 1
                    }

                    if scrollVP.isVisible(y: contentCursor, height: lineH) {
                        // Drop exactly one ASCII marker scalar (`+`, `-`, or ` `) without eating a following combining mark.
                        let codeText: String = (isAdd || isRem || isCtx)
                            ? String(rawLine.unicodeScalars.dropFirst())
                            : rawLine
                        let oldStr: String
                        let newStr: String
                        let pinSide: String
                        let pinLineNo: Int
                        if isAdd {
                            oldStr = ""
                            newStr = "\(curNewLineNo)"
                            pinSide = "+"
                            pinLineNo = curNewLineNo
                        } else if isRem {
                            oldStr = "\(curOldLineNo)"
                            newStr = ""
                            pinSide = "-"
                            pinLineNo = curOldLineNo
                        } else {
                            oldStr = "\(curOldLineNo)"
                            newStr = "\(curNewLineNo)"
                            pinSide = " "
                            pinLineNo = curNewLineNo
                        }

                        let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                        let gutterRect = CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(gutterW - 4), height: CGFloat(lineH))
                        let clippedGutterRect = gutterRect.intersection(bodyRect)
                        let isPinned = state.isReviewLinePinned(source: .diff, path: file.path, lineSide: pinSide, lineNumber: pinLineNo)
                        let isGutterHovered = !clippedGutterRect.isNull
                            && (state.hoverPointPt.map { clippedGutterRect.contains($0) } ?? false)

                        if isAdd {
                            ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: addTint, opacity: alpha, clipPx: bodyClipPx)
                        } else if isRem {
                            ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: remTint, opacity: alpha, clipPx: bodyClipPx)
                        }

                        if isPinned {
                            let pinRowTint = mixColor(SIMD4<Float>(0.36, 0.64, 0.96, 0.085), SIMD4<Float>(0.16, 0.44, 0.86, 0.075), pal.light)
                            ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: pinRowTint, opacity: alpha, clipPx: bodyClipPx)
                            ctx.addSolidRect(x: innerX, y: drawY + 2, w: 2.5, h: lineH - 4, radius: 1.25, fill: pal.accentBlue, opacity: alpha * 0.92, clipPx: bodyClipPx)
                        } else if isGutterHovered {
                            ctx.addSolidRect(x: innerX, y: drawY, w: gutterW - 4, h: lineH, radius: 3, fill: subtleChipFill, opacity: alpha, clipPx: bodyClipPx)
                        }

                        if !oldStr.isEmpty {
                            ctx.drawLine(oldStr, x: innerX + 5, y: drawY + 2, role: .mono, sizePt: 10.2, color: isPinned ? pal.accentBlue : pal.textMuted, opacity: alpha * (isPinned ? 0.95 : 0.78), clipPx: bodyClipPx)
                        }
                        if !newStr.isEmpty {
                            ctx.drawLine(newStr, x: innerX + 34, y: drawY + 2, role: .mono, sizePt: 10.2, color: isPinned ? pal.accentBlue : pal.textMuted, opacity: alpha * (isPinned ? 0.95 : 0.78), clipPx: bodyClipPx)
                        }
                        ctx.addSolidRect(x: innerX + gutterW - 4, y: drawY, w: 0.5, h: lineH, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: bodyClipPx)

                        if alpha > 0.5,
                           pinLineNo >= 1,
                           let pinSid = state.activeReviewPinSessionKey,
                           !clippedGutterRect.isNull,
                           clippedGutterRect.width >= 4,
                           clippedGutterRect.height >= 4 {
                            let safeAXPath = ReviewPinModel.sanitizeInline(file.path, maxChars: 120)
                            let sideLabel = pinSide == "+" ? "added" : (pinSide == "-" ? "removed" : "context")
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clippedGutterRect,
                                action: .toggleReviewLinePin(
                                    sessionId: pinSid,
                                    source: .diff,
                                    path: file.path,
                                    lineSide: pinSide,
                                    lineNumber: pinLineNo,
                                    snippet: codeText
                                ),
                                accessibilityLabel: isPinned
                                    ? "Unpin \(safeAXPath) \(sideLabel) line \(pinLineNo)"
                                    : "Pin \(safeAXPath) \(sideLabel) line \(pinLineNo) for review",
                                region: .slot,
                                semantics: .switchToggle(isOn: isPinned)
                            ))
                        }

                        let signX = innerX + gutterW + 2
                        if isAdd {
                            ctx.drawLine("+", x: signX, y: drawY + 1.5, role: .monoMedium, sizePt: 11.5, color: pal.goodGreen, opacity: alpha, clipPx: bodyClipPx)
                        } else if isRem {
                            ctx.drawLine("-", x: signX, y: drawY + 1.5, role: .monoMedium, sizePt: 11.5, color: pal.badRose, opacity: alpha, clipPx: bodyClipPx)
                        }

                        let codeX = innerX + gutterW + 14
                        let codeMaxW = max(60, innerW - gutterW - 18)
                        let expandedCode = codeText.utf8.contains(0x09)
                            ? codeText.replacingOccurrences(of: "\t", with: "    ")
                            : codeText
                        let leadingSpaces = expandedCode.prefix(while: { $0 == " " }).count
                        let indentStr = leadingSpaces > 0 ? String(repeating: " ", count: leadingSpaces) : ""
                        let indentW = leadingSpaces > 0
                            ? Float(atlas.measureWidth(text: indentStr, role: .mono, sizePt: 11.5))
                            : 0.0
                        let tailCode = leadingSpaces > 0 ? String(expandedCode.dropFirst(leadingSpaces)) : expandedCode
                        let visibleTail = atlas.truncateSingleLine(
                            text: tailCode,
                            role: .mono, sizePt: 11.5,
                            maxWidthPt: CGFloat(max(24, codeMaxW - indentW))
                        )
                        let visibleCode = indentStr + visibleTail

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
                contentCursor += hunkTrailingGapPt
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
