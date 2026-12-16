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

    /// Display row inside a diff hunk when rendering either full context or collapsed-unchanged mode.
    public enum DiffHunkDisplayRow: Equatable, Sendable {
        case code(rawLine: String, oldLineNo: Int, newLineNo: Int, logicalOrdinal: Int)
        case collapsedUnchanged(count: Int)
    }

    /// Computes exact display rows for `hunk`, preserving true old/new line numbers even when
    /// unchanged (` `) context lines are collapsed.
    public static func displayRows(
        for hunk: DiffHunkModel,
        collapseUnchanged: Bool,
        startingLogicalOrdinal: Int = 0
    ) -> [DiffHunkDisplayRow] {
        var rows: [DiffHunkDisplayRow] = []
        rows.reserveCapacity(hunk.lines.count)
        var oldLineNo = hunk.oldStart
        var newLineNo = hunk.newStart
        var logicalOrd = startingLogicalOrdinal
        var pendingUnchangedCount = 0

        func flushPendingUnchanged() {
            if pendingUnchangedCount > 0 {
                rows.append(.collapsedUnchanged(count: pendingUnchangedCount))
                pendingUnchangedCount = 0
            }
        }

        for rawLine in hunk.lines {
            let firstByte = rawLine.utf8.first
            let isAdd = (firstByte == 0x2B) // '+'
            let isRem = (firstByte == 0x2D) // '-'
            let isCtx = (firstByte == 0x20) // ' '

            let curOld = oldLineNo
            let curNew = newLineNo
            let curOrd = logicalOrd
            logicalOrd += 1

            if isAdd {
                newLineNo += 1
            } else if isRem {
                oldLineNo += 1
            } else {
                oldLineNo += 1
                newLineNo += 1
            }

            if collapseUnchanged && isCtx {
                pendingUnchangedCount += 1
            } else {
                flushPendingUnchanged()
                rows.append(.code(rawLine: rawLine, oldLineNo: curOld, newLineNo: curNew, logicalOrdinal: curOrd))
            }
        }
        flushPendingUnchanged()
        return rows
    }

    /// Returns `true` when `file` has at least one unchanged (` `) context line in any loaded hunk.
    public static func hasUnchangedContextLines(in file: ChangedFileModel?) -> Bool {
        guard let file, !file.binary else { return false }
        for hunk in file.hunks {
            for rawLine in hunk.lines where rawLine.utf8.first == 0x20 {
                return true
            }
        }
        return false
    }

    /// Adaptive file header height: single crisp 26pt row on desktop widths (`>= 420pt`),
    /// wrapping the action strip cleanly onto a second row (`50pt`) on narrow (`< 420pt`) splits
    /// so `Mention in chat`, `Copy path`, and `Mark reviewed` remain visible & clickable at 320pt.
    public static func fileHeaderHeight(forInnerWidth innerW: Float) -> Float {
        innerW < 420 ? 50.0 : fileHeaderHeightPt
    }

    /// Returns the exact scroll-body Y offset for `hunkIndex` inside `file` so `]` / `[`
    /// hunk stepping lands the hunk header directly at the top of the diff viewport.
    public static func hunkContentOffsetY(
        in file: ChangedFileModel,
        hunkIndex: Int,
        collapseUnchanged: Bool = false,
        fileHeaderHeight: Float = fileHeaderHeightPt
    ) -> Float {
        guard !file.hunks.isEmpty else { return 0 }
        let targetIdx = max(0, min(hunkIndex, file.hunks.count - 1))
        var cursor: Float = 4.0 + fileHeaderHeight
        if targetIdx > 0 {
            for idx in 0..<targetIdx {
                cursor += hunkHeaderHeightPt
                let rowCount = collapseUnchanged
                    ? displayRows(for: file.hunks[idx], collapseUnchanged: true).count
                    : file.hunks[idx].lines.count
                cursor += Float(rowCount) * diffLineHeightPt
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
            let cloudOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
            ctx.addCloudRegion(x: innerX - 6, y: headerY - 4, w: innerW + 12, h: 40, radius: 22, opacity: cloudOpacity)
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

        // Strict O(1) per-frame memoized guidance snapshot (zero per-frame line scanning or re-sorting).
        let guidance = state.cachedDiffGuidance(for: changes)
        let orderedFiles = guidance.orderedFiles
        let selectedPath = state.selectedDiffFilePath ?? orderedFiles.first?.path
        let selectedFile = selectedPath.flatMap { sel in
            orderedFiles.first(where: { $0.path == sel })
        } ?? orderedFiles.first
        let estLines = selectedFile?.hunks.reduce(0) { $0 + 1 + $1.lines.count } ?? 0
        let estBodyH = orderedFiles.isEmpty
            ? 40.0
            : min(max(64, ah - topPad - 10), Float(estLines) * diffLineHeightPt + 152.0)
        let cloudOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
        ctx.addCloudRegion(x: innerX - 6, y: ay + topPad - 4, w: innerW + 12, h: estBodyH, radius: 28, opacity: cloudOpacity)

        let totalAdded = orderedFiles.reduce(0) { $0 + $1.added }
        let totalRemoved = orderedFiles.reduce(0) { $0 + $1.removed }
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

            let nextUnrevLbl = innerW < 360 ? "Next" : "Next unreviewed"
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
                navX += nextUnrevW + 6
            }

            // Quiet `Collapse unchanged` / `Expand all` toggle (gracefully compacts to `Compact` / `Full` at narrow widths
            // so it stays visible and clickable even at 320pt split width).
            let canToggleUnchanged = state.diffCollapseUnchanged || hasUnchangedContextLines(in: selectedFile)
            if canToggleUnchanged {
                let fullToggleLbl = state.diffCollapseUnchanged ? "Expand all" : "Collapse unchanged"
                let fullToggleW = Float(atlas.measureWidth(text: fullToggleLbl, role: .medium, sizePt: 10.5)) + 16
                let compactToggleLbl = state.diffCollapseUnchanged ? "Full" : "Compact"
                let compactToggleW = Float(atlas.measureWidth(text: compactToggleLbl, role: .medium, sizePt: 10.5)) + 14

                let chosenLbl: String
                let chosenW: Float
                if innerW >= 420 && navX + fullToggleW <= innerX + innerW - whisperW - 8 {
                    chosenLbl = fullToggleLbl
                    chosenW = fullToggleW
                } else if navX + fullToggleW <= innerX + innerW {
                    chosenLbl = (innerW < 420) ? compactToggleLbl : fullToggleLbl
                    chosenW = (innerW < 420) ? compactToggleW : fullToggleW
                } else {
                    chosenLbl = compactToggleLbl
                    chosenW = compactToggleW
                }

                if navX + chosenW <= innerX + innerW {
                    let ctxRect = CGRect(x: CGFloat(navX), y: CGFloat(controlsY), width: CGFloat(chosenW), height: CGFloat(navH))
                    ctx.addSolidRect(
                        x: navX, y: controlsY, w: chosenW, h: navH, radius: 10,
                        fill: state.diffCollapseUnchanged ? pal.activePillFill : subtleChipFill,
                        border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clipPx
                    )
                    ctx.drawLine(
                        chosenLbl, x: navX + (chosenLbl == compactToggleLbl ? 7 : 8), y: controlsY + 3.5,
                        role: .medium, sizePt: 10.5,
                        color: state.diffCollapseUnchanged ? pal.textPrimary : pal.textSecondary,
                        opacity: alpha, clipPx: clipPx
                    )
                    if alpha > 0.5 {
                        let clipped = ctxRect.intersection(rectPt)
                        if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clipped,
                                action: .toggleDiffCollapseUnchanged,
                                accessibilityLabel: state.diffCollapseUnchanged ? "Expand all unchanged lines" : "Collapse unchanged lines",
                                region: .slot,
                                semantics: .switchToggle(isOn: state.diffCollapseUnchanged)
                            ))
                        }
                    }
                    navX += chosenW + 6
                }
            }

            // Right-aligned quiet monochrome reviewed progress whisper (`3/11 reviewed`)
            let whisperX = innerX + innerW - whisperW
            if whisperX >= navX + 4 {
                ctx.drawLine(reviewWhisper, x: whisperX, y: controlsY + 3.8, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.9, clipPx: clipPx)
            }

            nextRowY += 26
        }

        // Precompute bottom pin-tray reserve and hard-cap the file-list height so the diff content viewport
        // ALWAYS retains at least `max(180, floor(ah * 0.45))` points (never collapsing to 0pt on 320x640 splits).
        let hasReviewPins = !state.currentReviewPins.isEmpty && ah > 140
        let trayH: Float = 34
        let trayReserve: Float = hasReviewPins ? (trayH + 10) : 0

        // Row 3+: Risk-first file chips list (collapsible chapters when >= 3 files; ultra-minimal flat row for 1–2 files)
        var chipsBottomY = nextRowY
        if !orderedFiles.isEmpty {
            let chipH: Float = 22
            let chipRowGap: Float = 5
            let chipGap: Float = 6
            let chapterHeaderH: Float = 18
            let chapterGap: Float = 4
            let maxChipW = max(72, innerW * 0.55)
            let idleChipFill = mixColor(SIMD4<Float>(1, 1, 1, 0.035), SIMD4<Float>(0.07, 0.07, 0.08, 0.035), pal.light)

            let availableAfterHeader = max(60, (ay + ah) - nextRowY - trayReserve - 10)
            let guaranteedBodyH: Float = min(
                max(88, availableAfterHeader - (chipH + 28)),
                max(180, floor(ah * 0.45))
            )
            let maxFileListBottomY: Float = max(
                nextRowY + chipH + 8,
                (ay + ah) - guaranteedBodyH - trayReserve - 10
            )
            let toggleRowReserveH: Float = chipH + 6
            let chipsContentLimitY: Float = max(nextRowY + chipH, maxFileListBottomY - toggleRowReserveH)

            struct DiffChipInfo {
                let file: ChangedFileModel
                let text: String
                let width: Float
                let reviewed: Bool
                let suppressionCount: Int
            }

            func makeChipInfo(for file: ChangedFileModel) -> DiffChipInfo {
                let leaf = (file.path as NSString).lastPathComponent
                let reviewed = state.isDiffFileReviewed(file)
                let supCount = guidance.suppressionCount(for: file.path)
                let prefix = reviewed ? "✓ " : ""
                let text = "\(prefix)\(leaf) +\(file.added)/-\(file.removed)"
                let dotReserve: Float = supCount > 0 ? 10 : 0
                let w = min(maxChipW, Float(atlas.measureWidth(text: text, role: .monoMedium, sizePt: 10.5)) + 16 + dotReserve)
                return DiffChipInfo(file: file, text: text, width: w, reviewed: reviewed, suppressionCount: supCount)
            }

            func drawFileChip(_ item: DiffChipInfo, x: Float, y: Float, width: Float) {
                let isSel = (item.file.path == selectedPath)
                let cRect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(chipH))
                ctx.addSolidRect(
                    x: x, y: y, w: width, h: chipH, radius: 11,
                    fill: isSel ? pal.activePillFill : idleChipFill,
                    border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                )
                var textX = x + 8
                if item.suppressionCount > 0 {
                    ctx.addSolidRect(
                        x: x + 7, y: y + (chipH - 5) * 0.5, w: 5, h: 5, radius: 2.5,
                        fill: pal.warnAmber, border: .zero, borderWidth: 0,
                        opacity: alpha * 0.92, clipPx: clipPx
                    )
                    textX = x + 15
                }
                let maxTextW = max(20, (x + width) - textX - 6)
                ctx.drawLine(
                    atlas.truncateSingleLine(text: item.text, role: .monoMedium, sizePt: 10.5, maxWidthPt: CGFloat(maxTextW)),
                    x: textX, y: y + 4.5,
                    role: .monoMedium, sizePt: 10.5,
                    color: isSel ? pal.textPrimary : (item.reviewed ? pal.textSecondary : pal.textMuted),
                    opacity: alpha * (item.reviewed && !isSel ? 0.80 : 1.0),
                    clipPx: clipPx
                )
                if alpha > 0.5 {
                    let clipped = cRect.intersection(rectPt)
                    if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                        ctx.hitRegions.append(HitRegion(rectPt: clipped, action: .selectDiffFile(item.file.path), region: .slot, semantics: .tab(selected: isSel, groupId: "diff-files")))
                    }
                }
            }

            if DiffGuidance.shouldShowChapters(fileCount: orderedFiles.count) {
                let chapterGroups = guidance.chapters
                let chapterInfos: [(group: DiffChapterGroup, chips: [DiffChipInfo])] = chapterGroups.map { grp in
                    (grp, grp.files.map { makeChipInfo(for: $0) })
                }
                let compactBudgetH: Float = min(160, max(64, chipsContentLimitY - nextRowY))
                let (estimatedFullH, maxRowsInAnyChapter): (Float, Int) = {
                    var totalH: Float = 0
                    var maxRows: Int = 0
                    for (idx, entry) in chapterInfos.enumerated() {
                        if idx > 0 { totalH += chapterGap }
                        totalH += chapterHeaderH
                        if !state.collapsedDiffChapters.contains(entry.group.chapter.id) {
                            totalH += 3
                            var rx = innerX
                            var rows: Int = 1
                            for chip in entry.chips {
                                if rx > innerX && rx + chip.width > innerX + innerW {
                                    rx = innerX
                                    rows += 1
                                }
                                rx += chip.width + chipGap
                            }
                            maxRows = max(maxRows, rows)
                            totalH += Float(rows) * chipH + Float(max(0, rows - 1)) * chipRowGap
                        }
                    }
                    return (totalH, maxRows)
                }()
                let fitsCompactly = (maxRowsInAnyChapter <= 1 && estimatedFullH <= compactBudgetH)

                var cy = nextRowY
                let maxChipsAreaBottom: Float = state.diffFilesExpanded
                    ? chipsContentLimitY
                    : min(nextRowY + compactBudgetH, chipsContentLimitY)
                var drawnVisibleFiles = 0
                var totalVisibleFiles = 0
                for entry in chapterInfos where !state.collapsedDiffChapters.contains(entry.group.chapter.id) {
                    totalVisibleFiles += entry.chips.count
                }

                for (groupIdx, entry) in chapterInfos.enumerated() {
                    if groupIdx > 0 {
                        if cy + chapterGap + chapterHeaderH > maxChipsAreaBottom {
                            break
                        }
                        cy += chapterGap
                    }
                    let isCollapsed = state.collapsedDiffChapters.contains(entry.group.chapter.id)
                    let chevron = isCollapsed ? "▸" : "▾"
                    let headerText = "\(chevron) \(entry.group.headerTitle)"
                    let headerW = min(innerW, Float(atlas.measureWidth(text: headerText, role: .medium, sizePt: 10.5)) + 8)
                    let hdrRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(headerW), height: CGFloat(chapterHeaderH))
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: headerText, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(innerW)),
                        x: innerX, y: cy + 2.5,
                        role: .medium, sizePt: 10.5,
                        color: pal.textSecondary,
                        opacity: alpha * 0.88,
                        clipPx: clipPx
                    )
                    ctx.addAXStaticText(
                        id: "diff:chapter:\(entry.group.chapter.id)",
                        region: .slot,
                        text: entry.group.headerTitle,
                        rectPt: hdrRect,
                        isHeading: true
                    )
                    if alpha > 0.5 {
                        let clipped = hdrRect.intersection(rectPt)
                        if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clipped,
                                action: .toggleDiffChapter(entry.group.chapter.id),
                                accessibilityLabel: "\(isCollapsed ? "Expand" : "Collapse") \(entry.group.headerTitle)",
                                region: .slot,
                                semantics: .disclosure(expanded: !isCollapsed)
                            ))
                        }
                    }
                    cy += chapterHeaderH

                    if !isCollapsed {
                        if cy + 3 + chipH > maxChipsAreaBottom && groupIdx > 0 {
                            break
                        }
                        cy += 3
                        var cx = innerX
                        var chapterRowsDrawn = 0
                        var drewAnyChipInChapter = false
                        let maxRowsPerChapter = state.diffFilesExpanded ? Int.max : (fitsCompactly ? Int.max : 1)
                        let reserveExpandOnRow: Float = (!state.diffFilesExpanded && !fitsCompactly && groupIdx == chapterInfos.count - 1) ? 116 : 0
                        for chip in entry.chips {
                            let rowLimitX = innerX + innerW - (chapterRowsDrawn == maxRowsPerChapter - 1 ? reserveExpandOnRow : 0)
                            if cx > innerX && cx + chip.width > rowLimitX {
                                if chapterRowsDrawn + 1 >= maxRowsPerChapter {
                                    break
                                }
                                let nextChipY = cy + chipH + chipRowGap
                                if nextChipY + chipH > maxChipsAreaBottom {
                                    break
                                }
                                cx = innerX
                                cy = nextChipY
                                chapterRowsDrawn += 1
                            }
                            if cy + chipH > maxChipsAreaBottom && drewAnyChipInChapter {
                                break
                            }
                            let drawnW = min(chip.width, max(44, (innerX + innerW) - cx))
                            drawFileChip(chip, x: cx, y: cy, width: drawnW)
                            cx += drawnW + chipGap
                            drawnVisibleFiles += 1
                            drewAnyChipInChapter = true
                        }
                        if drewAnyChipInChapter {
                            cy += chipH + 2
                        }
                    }
                }

                let hiddenOverflow = max(0, totalVisibleFiles - drawnVisibleFiles)
                if (!fitsCompactly && !state.diffFilesExpanded) || hiddenOverflow > 0 || (state.diffFilesExpanded && !fitsCompactly) {
                    let isExpanded = state.diffFilesExpanded
                    let toggleLbl: String = isExpanded
                        ? (hiddenOverflow > 0 ? "+\(hiddenOverflow) more · Collapse" : "Collapse")
                        : "Show all \(orderedFiles.count) files"
                    let toggleW = min(innerW, Float(atlas.measureWidth(text: toggleLbl, role: .medium, sizePt: 10.5)) + 16)
                    let toggleY = min(cy + 3, max(nextRowY, maxFileListBottomY - chipH))
                    let toggleRect = CGRect(x: CGFloat(innerX), y: CGFloat(toggleY), width: CGFloat(toggleW), height: CGFloat(chipH))
                    ctx.addSolidRect(
                        x: innerX, y: toggleY, w: toggleW, h: chipH, radius: 11,
                        fill: subtleChipFill, border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clipPx
                    )
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: toggleLbl, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(24, toggleW - 14))),
                        x: innerX + 8, y: toggleY + 4.5,
                        role: .medium, sizePt: 10.5,
                        color: pal.textSecondary, opacity: alpha, clipPx: clipPx
                    )
                    if alpha > 0.5 {
                        let clipped = toggleRect.intersection(rectPt)
                        if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clipped,
                                action: .toggleDiffFilesExpanded,
                                accessibilityLabel: isExpanded ? "Collapse file list" : toggleLbl,
                                region: .slot,
                                semantics: .disclosure(expanded: isExpanded)
                            ))
                        }
                    }
                    cy = toggleY + chipH
                }
                chipsBottomY = min(maxFileListBottomY + 8, cy + 8)
            } else {
                // 1–2 files: ultra-minimal flat row with zero chapter headers
                let allChipInfos = orderedFiles.map { makeChipInfo(for: $0) }
                let singleRowFitsAll: Bool = {
                    var x = innerX
                    for item in allChipInfos {
                        if x > innerX && x + item.width > innerX + innerW {
                            return false
                        }
                        x += item.width + chipGap
                    }
                    return true
                }()

                if state.diffFilesExpanded || singleRowFitsAll {
                    var cx = innerX
                    var cy = nextRowY
                    var drawnCount = 0
                    for item in allChipInfos {
                        if cx > innerX && cx + item.width > innerX + innerW {
                            let nextChipY = cy + chipH + chipRowGap
                            if nextChipY + chipH > chipsContentLimitY {
                                break
                            }
                            cx = innerX
                            cy = nextChipY
                        }
                        drawFileChip(item, x: cx, y: cy, width: item.width)
                        cx += item.width + chipGap
                        drawnCount += 1
                    }
                    let hiddenOverflow = max(0, allChipInfos.count - drawnCount)
                    if state.diffFilesExpanded && !singleRowFitsAll {
                        let collapseLbl = hiddenOverflow > 0 ? "+\(hiddenOverflow) more · Collapse" : "Collapse"
                        let collapseW = min(innerW, Float(atlas.measureWidth(text: collapseLbl, role: .medium, sizePt: 10.5)) + 16)
                        if cx > innerX && cx + collapseW > innerX + innerW {
                            cx = innerX
                            cy = min(cy + chipH + chipRowGap, max(nextRowY, maxFileListBottomY - chipH))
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
                    chipsBottomY = min(maxFileListBottomY + 8, cy + chipH + 8)
                } else {
                    let expandLbl = "Show all \(orderedFiles.count) files"
                    let expandW = min(innerW * 0.48, Float(atlas.measureWidth(text: expandLbl, role: .medium, sizePt: 10.5)) + 16)
                    let limitX = innerX + innerW - expandW - chipGap
                    var cx = innerX
                    let cy = nextRowY
                    for item in allChipInfos {
                        if cx + item.width > limitX && cx > innerX { break }
                        let drawnW = min(item.width, max(44, limitX - cx))
                        drawFileChip(item, x: cx, y: cy, width: drawnW)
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
        }

        // Whisper hairline separating header from diff stream
        let bodyTop = changes.files.isEmpty ? (headerY + 32) : chipsBottomY
        ctx.addSolidRect(x: innerX, y: bodyTop - 4, w: innerW, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: clipPx)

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
            if let sel = selectedPath, let match = orderedFiles.first(where: { $0.path == sel }) {
                return [match]
            }
            return orderedFiles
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

            // File path label + optional semantic amber lint suppression whisper + per-file quick actions.
            // On narrow (`< 420pt`) slots, wrap the action strip cleanly onto row 2 so all quick actions stay visible & clickable.
            let activeFileHeaderH = Self.fileHeaderHeight(forInnerWidth: innerW)
            let wrapActionsRow = innerW < 420
            if scrollVP.isVisible(y: contentCursor, height: activeFileHeaderH) {
                let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                let canReview = DiffFileHash.hasVerifiableContent(for: file)
                let revLabel = canReview ? (isReviewed ? "✓ Reviewed" : "Mark reviewed") : (file.binary ? "Binary" : "Load to review")
                let revW = Float(atlas.measureWidth(text: revLabel, role: .medium, sizePt: 10.5)) + 16
                let pillH: Float = 20
                let pillGap: Float = 6
                let suppressionCount = guidance.suppressionCount(for: file.path)
                let copyBadgeId = "diff-path:\(file.path)"
                let isCopied = (state.copiedBadgeId == copyBadgeId && state.elapsedTime < state.copiedBadgeExpiry)
                let copyLbl = isCopied ? "Copied" : "Copy path"
                let copyW = Float(atlas.measureWidth(text: copyLbl, role: .medium, sizePt: 10.5)) + 16
                let mentionLbl = (wrapActionsRow && innerW < 270) ? "Mention" : "Mention in chat"
                let mentionW = Float(atlas.measureWidth(text: mentionLbl, role: .medium, sizePt: 10.5)) + 16

                if wrapActionsRow {
                    // Row 1: file.path (left) + optional semantic amber lint suppression whisper (right)
                    var row1RightX = innerX + innerW
                    if suppressionCount > 0 {
                        let supLbl = DiffGuidance.lintSuppressionLabel(count: suppressionCount)
                        let supW = Float(atlas.measureWidth(text: supLbl, role: .medium, sizePt: 10.2)) + 14
                        if row1RightX - supW >= innerX + 60 {
                            let supX = row1RightX - supW
                            let supBg = mixColor(SIMD4<Float>(0.96, 0.72, 0.30, 0.14), SIMD4<Float>(0.76, 0.44, 0.06, 0.12), pal.light)
                            ctx.addSolidRect(
                                x: supX, y: drawY + 1, w: supW, h: pillH - 2, radius: 9,
                                fill: supBg, border: .zero, borderWidth: 0,
                                opacity: alpha, clipPx: bodyClipPx
                            )
                            ctx.drawLine(
                                supLbl, x: supX + 7, y: drawY + 3.5,
                                role: .medium, sizePt: 10.2,
                                color: pal.warnAmber, opacity: alpha * 0.96, clipPx: bodyClipPx
                            )
                            ctx.addAXStaticText(
                                id: "diff:suppression:\(file.path)",
                                region: .slot,
                                text: supLbl,
                                rectPt: CGRect(x: CGFloat(supX), y: CGFloat(drawY), width: CGFloat(supW), height: CGFloat(pillH))
                            )
                            row1RightX = supX - pillGap
                        }
                    }
                    let pathMaxW = max(40, row1RightX - innerX - 4)
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: file.path, role: .monoMedium, sizePt: 11, maxWidthPt: CGFloat(pathMaxW)),
                        x: innerX, y: drawY + 3, role: .monoMedium, sizePt: 11, color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx
                    )
                    ctx.addAXStaticText(
                        id: "diff:file:\(file.path)",
                        region: .slot,
                        text: file.path,
                        rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(pathMaxW), height: CGFloat(pillH)),
                        isHeading: true
                    )

                    // Row 2: left-aligned action strip (`Mention in chat` · `Copy path` · `Mark reviewed`)
                    let actionY = drawY + 24
                    var axCursor = innerX

                    // `Mention in chat`
                    if axCursor + mentionW <= innerX + innerW {
                        let mentionRect = CGRect(x: CGFloat(axCursor), y: CGFloat(actionY), width: CGFloat(mentionW), height: CGFloat(pillH))
                        ctx.addSolidRect(
                            x: axCursor, y: actionY, w: mentionW, h: pillH, radius: 10,
                            fill: subtleChipFill, border: .zero, borderWidth: 0,
                            opacity: alpha, clipPx: bodyClipPx
                        )
                        ctx.drawLine(
                            mentionLbl, x: axCursor + 8, y: actionY + 3.5,
                            role: .medium, sizePt: 10.5,
                            color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx
                        )
                        let clippedMention = mentionRect.intersection(bodyRect)
                        if alpha > 0.5 && !clippedMention.isNull && clippedMention.width >= 4 && clippedMention.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clippedMention,
                                action: .mentionDiffFileInChat(file.path),
                                accessibilityLabel: "Mention \(file.path) in chat",
                                region: .slot
                            ))
                        }
                        axCursor += mentionW + pillGap
                    }

                    // `Copy path`
                    if axCursor + copyW <= innerX + innerW {
                        let copyRect = CGRect(x: CGFloat(axCursor), y: CGFloat(actionY), width: CGFloat(copyW), height: CGFloat(pillH))
                        ctx.addSolidRect(
                            x: axCursor, y: actionY, w: copyW, h: pillH, radius: 10,
                            fill: isCopied ? pal.activePillFill : subtleChipFill,
                            border: .zero, borderWidth: 0,
                            opacity: alpha, clipPx: bodyClipPx
                        )
                        ctx.drawLine(
                            copyLbl, x: axCursor + 8, y: actionY + 3.5,
                            role: .medium, sizePt: 10.5,
                            color: isCopied ? pal.textPrimary : pal.textSecondary,
                            opacity: alpha, clipPx: bodyClipPx
                        )
                        let clippedCopy = copyRect.intersection(bodyRect)
                        if alpha > 0.5 && !clippedCopy.isNull && clippedCopy.width >= 4 && clippedCopy.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clippedCopy,
                                action: .copyTextWithBadge(text: file.path, badgeId: copyBadgeId),
                                accessibilityLabel: "Copy path \(file.path)",
                                region: .slot
                            ))
                        }
                        axCursor += copyW + pillGap
                    }

                    // `Mark reviewed` / `✓ Reviewed`
                    let narrowRevLbl = (axCursor + revW > innerX + innerW && canReview) ? (isReviewed ? "✓ Done" : "Review") : revLabel
                    let narrowRevW = min(max(44, innerX + innerW - axCursor), Float(atlas.measureWidth(text: narrowRevLbl, role: .medium, sizePt: 10.5)) + 16)
                    if axCursor + 44 <= innerX + innerW {
                        let revRect = CGRect(x: CGFloat(axCursor), y: CGFloat(actionY), width: CGFloat(narrowRevW), height: CGFloat(pillH))
                        ctx.addSolidRect(
                            x: axCursor, y: actionY, w: narrowRevW, h: pillH, radius: 10,
                            fill: (canReview && isReviewed) ? pal.activePillFill : subtleChipFill,
                            border: .zero, borderWidth: 0,
                            opacity: alpha * (canReview ? 1.0 : 0.65), clipPx: bodyClipPx
                        )
                        ctx.drawLine(
                            atlas.truncateSingleLine(text: narrowRevLbl, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, narrowRevW - 14))),
                            x: axCursor + 8, y: actionY + 3.5,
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
                } else {
                    var rightCursorX = innerX + innerW

                    // 1. Rightmost: `Mark reviewed` / `✓ Reviewed`
                    let revX = rightCursorX - revW
                    let revRect = CGRect(x: CGFloat(revX), y: CGFloat(drawY), width: CGFloat(revW), height: CGFloat(pillH))
                    ctx.addSolidRect(
                        x: revX, y: drawY, w: revW, h: pillH, radius: 10,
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
                    rightCursorX = revX - pillGap

                    // 2. `Mention in chat`
                    if rightCursorX - mentionW >= innerX + 76 {
                        let mentionX = rightCursorX - mentionW
                        let mentionRect = CGRect(x: CGFloat(mentionX), y: CGFloat(drawY), width: CGFloat(mentionW), height: CGFloat(pillH))
                        ctx.addSolidRect(
                            x: mentionX, y: drawY, w: mentionW, h: pillH, radius: 10,
                            fill: subtleChipFill, border: .zero, borderWidth: 0,
                            opacity: alpha, clipPx: bodyClipPx
                        )
                        ctx.drawLine(
                            mentionLbl, x: mentionX + 8, y: drawY + 3.5,
                            role: .medium, sizePt: 10.5,
                            color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx
                        )
                        let clippedMention = mentionRect.intersection(bodyRect)
                        if alpha > 0.5 && !clippedMention.isNull && clippedMention.width >= 4 && clippedMention.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clippedMention,
                                action: .mentionDiffFileInChat(file.path),
                                accessibilityLabel: "Mention \(file.path) in chat",
                                region: .slot
                            ))
                        }
                        rightCursorX = mentionX - pillGap
                    }

                    // 3. `Copy path`
                    if rightCursorX - copyW >= innerX + 96 {
                        let copyX = rightCursorX - copyW
                        let copyRect = CGRect(x: CGFloat(copyX), y: CGFloat(drawY), width: CGFloat(copyW), height: CGFloat(pillH))
                        ctx.addSolidRect(
                            x: copyX, y: drawY, w: copyW, h: pillH, radius: 10,
                            fill: isCopied ? pal.activePillFill : subtleChipFill,
                            border: .zero, borderWidth: 0,
                            opacity: alpha, clipPx: bodyClipPx
                        )
                        ctx.drawLine(
                            copyLbl, x: copyX + 8, y: drawY + 3.5,
                            role: .medium, sizePt: 10.5,
                            color: isCopied ? pal.textPrimary : pal.textSecondary,
                            opacity: alpha, clipPx: bodyClipPx
                        )
                        let clippedCopy = copyRect.intersection(bodyRect)
                        if alpha > 0.5 && !clippedCopy.isNull && clippedCopy.width >= 4 && clippedCopy.height >= 4 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: clippedCopy,
                                action: .copyTextWithBadge(text: file.path, badgeId: copyBadgeId),
                                accessibilityLabel: "Copy path \(file.path)",
                                region: .slot
                            ))
                        }
                        rightCursorX = copyX - pillGap
                    }

                    // 4. Optional semantic amber whisper when added lines contain lint/type suppressions
                    if suppressionCount > 0 {
                        let supLbl = DiffGuidance.lintSuppressionLabel(count: suppressionCount)
                        let supW = Float(atlas.measureWidth(text: supLbl, role: .medium, sizePt: 10.2)) + 14
                        if rightCursorX - supW >= innerX + 72 {
                            let supX = rightCursorX - supW
                            let supBg = mixColor(SIMD4<Float>(0.96, 0.72, 0.30, 0.14), SIMD4<Float>(0.76, 0.44, 0.06, 0.12), pal.light)
                            ctx.addSolidRect(
                                x: supX, y: drawY + 1, w: supW, h: pillH - 2, radius: 9,
                                fill: supBg, border: .zero, borderWidth: 0,
                                opacity: alpha, clipPx: bodyClipPx
                            )
                            ctx.drawLine(
                                supLbl, x: supX + 7, y: drawY + 3.5,
                                role: .medium, sizePt: 10.2,
                                color: pal.warnAmber, opacity: alpha * 0.96, clipPx: bodyClipPx
                            )
                            ctx.addAXStaticText(
                                id: "diff:suppression:\(file.path)",
                                region: .slot,
                                text: supLbl,
                                rectPt: CGRect(x: CGFloat(supX), y: CGFloat(drawY), width: CGFloat(supW), height: CGFloat(pillH))
                            )
                            rightCursorX = supX - pillGap
                        }
                    }

                    // 5. Left: relative file path
                    let pathMaxW = max(40, rightCursorX - innerX - 4)
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: file.path, role: .monoMedium, sizePt: 11, maxWidthPt: CGFloat(pathMaxW)),
                        x: innerX, y: drawY + 3, role: .monoMedium, sizePt: 11, color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx
                    )
                    ctx.addAXStaticText(
                        id: "diff:file:\(file.path)",
                        region: .slot,
                        text: file.path,
                        rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(pathMaxW), height: CGFloat(pillH)),
                        isHeading: true
                    )
                }
            }
            contentCursor += activeFileHeaderH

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

                let hunkRows = displayRows(
                    for: hunk,
                    collapseUnchanged: state.diffCollapseUnchanged,
                    startingLogicalOrdinal: fileLineOrdinal
                )
                fileLineOrdinal += hunk.lines.count

                for displayRow in hunkRows {
                    switch displayRow {
                    case .collapsedUnchanged(let hiddenCount):
                        if scrollVP.isVisible(y: contentCursor, height: lineH) {
                            let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                            let collapsedLbl = "⋯ \(hiddenCount) unchanged \(hiddenCount == 1 ? "line" : "lines")"
                            ctx.addSolidRect(
                                x: innerX, y: drawY + 1, w: innerW, h: lineH - 2, radius: 4,
                                fill: subtleChipFill, border: .zero, borderWidth: 0,
                                opacity: alpha * 0.45, clipPx: bodyClipPx
                            )
                            ctx.drawLine(
                                collapsedLbl,
                                x: innerX + gutterW + 14, y: drawY + 2,
                                role: .medium, sizePt: 10.5,
                                color: pal.textSecondary, opacity: alpha * 0.94, clipPx: bodyClipPx
                            )
                            let rowRect = CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(innerW), height: CGFloat(lineH)).intersection(bodyRect)
                            if alpha > 0.5 && !rowRect.isNull && rowRect.width >= 4 && rowRect.height >= 4 {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: rowRect,
                                    action: .toggleDiffCollapseUnchanged,
                                    accessibilityLabel: "Expand \(collapsedLbl)",
                                    region: .slot
                                ))
                            }
                        }
                        contentCursor += lineH

                    case .code(let rawLine, let curOldLineNo, let curNewLineNo, let logicalLineOrd):
                        let firstByte = rawLine.utf8.first
                        let isAdd = (firstByte == 0x2B) // '+'
                        let isRem = (firstByte == 0x2D) // '-'
                        let isCtx = (firstByte == 0x20) // ' '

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
