import Foundation
import CoreGraphics
import simd

/// Stateless Liquid Glass `⌘K` Command Palette & `⌘,` Settings Sheet views (`.skyTop`).
public enum CommandPaletteView {
    /// Renders the centered Liquid Glass `⌘K` Command Palette and returns its bounds rect in points.
    public static func renderPalette(
        ctx: RenderContext,
        palette: CommandPaletteController,
        state: WorkspaceState,
        windowW: Float,
        windowH: Float
    ) -> CGRect {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        ctx.activeLayer = .skyTop

        if palette.results.isEmpty && palette.query.isEmpty {
            palette.updateQuery("", state: state)
        }

        let scrimCol = mixColor(
            SIMD4<Float>(0.02, 0.02, 0.024, 0.38),
            SIMD4<Float>(0.05, 0.05, 0.06, 0.14),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)

        let palW: Float = min(560, max(320, windowW - 80))
        let palX: Float = (windowW - palW) * 0.5
        let palY: Float = 92
        let isActionPanel = palette.isInActionPanel
        let breadcrumbH: Float = isActionPanel ? 36 : 0
        let searchBarH: Float = 48
        let rowH: Float = 42

        let items = isActionPanel
            ? Array(palette.filteredSubActions.prefix(10))
            : Array(palette.results.prefix(10))
        let activeQuery = isActionPanel ? palette.subActionQuery : palette.query

        let maxListH = max(rowH + 16, windowH - palY - breadcrumbH - searchBarH - 36)
        let maxFitRows = max(1, Int(floor((maxListH - 16) / rowH)))
        let potentialVisibleCount = min(items.count, maxFitRows)
        let showCodeTruncFooter = !isActionPanel
            && palette.isCodeSearchMode
            && !items.isEmpty
            && (state.codeSearchTruncated || state.codeSearchMatches.count > potentialVisibleCount)
        let footerH: Float = showCodeTruncFooter ? 28 : 0

        let adjustedMaxListH = max(rowH + 16, windowH - palY - breadcrumbH - searchBarH - footerH - 36)
        let visibleRowCap = max(1, Int(floor((adjustedMaxListH - 16 + 2) / rowH)))
        if !isActionPanel {
            palette.maxVisibleRootResults = min(10, visibleRowCap)
            if !items.isEmpty && palette.selectedIndex >= min(items.count, palette.maxVisibleRootResults) {
                palette.selectedIndex = max(0, min(items.count, palette.maxVisibleRootResults) - 1)
            }
        }
        let clampedActiveSelectedIndex = isActionPanel ? palette.subActionSelectedIndex : palette.selectedIndex
        let rawListH: Float = items.isEmpty ? 52 : Float(items.count) * rowH + 16
        let listH = min(rawListH, adjustedMaxListH)
        let palH = breadcrumbH + searchBarH + listH + footerH
        let palClip = SIMD4<Float>(palX * scale, palY * scale, palW * scale, palH * scale)

        let boundsRect = CGRect(x: CGFloat(palX), y: CGFloat(palY), width: CGFloat(palW), height: CGFloat(palH))

        ctx.addShadowRect(
            x: palX, y: palY + 16, w: palW, h: palH,
            radius: 20, spread: 40,
            opacity: mixFloat(0.42, 0.18, pal.light)
        )
        ctx.addSkyGlassRect(
            x: palX, y: palY, w: palW, h: palH, radius: 20,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )

        // Stage-2 Contextual Action Panel calm breadcrumb header (`← <parentItem.title>`)
        let searchBarTopY = palY + breadcrumbH
        if let sub = palette.subActionContext {
            let catLabel = sub.parentItem.category
            let catW = Float(atlas.measureWidth(text: catLabel, role: .medium, sizePt: 10.5))
            let catX = palX + palW - 18 - catW
            ctx.drawLine(
                catLabel,
                x: catX, y: palY + 12,
                role: .medium, sizePt: 10.5,
                color: pal.skyTextMuted, opacity: 0.72,
                clipPx: palClip
            )

            let backMaxW = CGFloat(max(80, catX - (palX + 16) - 12))
            let backText = atlas.truncateSingleLine(
                text: "← \(sub.parentItem.title)",
                role: .semibold, sizePt: 12.2,
                maxWidthPt: backMaxW
            )
            let backTextW = Float(atlas.measureWidth(text: backText, role: .semibold, sizePt: 12.2))
            let backPillW = min(Float(backMaxW) + 14, backTextW + 16)
            let backPillRect = CGRect(x: CGFloat(palX + 12), y: CGFloat(palY + 7), width: CGFloat(backPillW), height: 22)
            let backFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.065),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.055),
                pal.light
            )
            ctx.addSolidRect(
                x: Float(backPillRect.minX), y: Float(backPillRect.minY),
                w: Float(backPillRect.width), h: Float(backPillRect.height),
                radius: 8, fill: backFill, border: .zero, borderWidth: 0,
                opacity: 1.0, clipPx: palClip
            )
            ctx.drawLine(
                backText,
                x: Float(backPillRect.minX) + 8, y: palY + 11,
                role: .semibold, sizePt: 12.2,
                color: pal.skyTextPrimary, opacity: 0.94,
                clipPx: palClip
            )
            ctx.hitRegions.append(HitRegion(
                rectPt: backPillRect,
                action: .exitPaletteActionPanel,
                accessibilityLabel: "Back to root results from \(sub.parentItem.title)"
            ))

            ctx.addSolidRect(
                x: palX + 16, y: searchBarTopY, w: palW - 32, h: 0.5,
                radius: 0, fill: pal.hairlineColor, opacity: 0.72, clipPx: palClip
            )
        }

        // Clean search bar (zero decorative [⌘K] keycap badge)
        let queryX = palX + 20
        let queryMaxW = CGFloat(max(80, palW - 40))
        let caretAlpha: Float = sin(state.elapsedTime * 5.2) > -0.25 ? 0.90 : 0.22
        let queryY = searchBarTopY + 15
        if activeQuery.isEmpty {
            let placeholder: String
            if isActionPanel {
                placeholder = "Filter actions…"
            } else if palette.isCodeSearchMode {
                placeholder = "Search code across workspace…"
            } else if palette.isFileMode {
                placeholder = "Open file in workspace…"
            } else {
                placeholder = "Search sessions, surfaces, commands…"
            }
            ctx.drawLine(
                placeholder,
                x: queryX + 2, y: queryY,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextMuted, opacity: 0.68,
                clipPx: palClip
            )
            ctx.addSolidRect(
                x: queryX, y: queryY, w: 1.5, h: 17, radius: 0.75,
                fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: palClip
            )
        } else {
            let dispQuery = atlas.truncateSingleLine(text: activeQuery, role: .regular, sizePt: 14.5, maxWidthPt: queryMaxW)
            ctx.drawLine(
                dispQuery,
                x: queryX, y: queryY,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextPrimary, opacity: 1.0,
                clipPx: palClip
            )
            let qW = Float(atlas.measureWidth(text: dispQuery, role: .regular, sizePt: 14.5))
            ctx.addSolidRect(
                x: queryX + qW + 1.5, y: queryY, w: 1.5, h: 17, radius: 0.75,
                fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: palClip
            )
        }

        ctx.addSolidRect(
            x: palX + 16, y: searchBarTopY + searchBarH, w: palW - 32, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: palClip
        )

        let listTop = searchBarTopY + searchBarH + 8
        let listBottom = palY + palH - footerH - 8
        let selectedRowFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.10),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.075),
            pal.light
        )
        let microTagFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.060),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.052),
            pal.light
        )

        var renderedRowCount = 0
        if items.isEmpty {
            let emptyMsg: String
            if isActionPanel {
                emptyMsg = "No matching actions"
            } else if palette.isCodeSearchMode {
                if activeQuery.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 {
                    emptyMsg = "Type 2+ characters to search code across workspace…"
                } else if state.codeSearchLoading {
                    emptyMsg = "Searching workspace…"
                } else if state.codeSearchTruncated {
                    emptyMsg = "Search incomplete — try again or narrow your query"
                } else {
                    emptyMsg = "No code matches found"
                }
            } else if palette.isFileMode {
                emptyMsg = activeQuery.isEmpty ? "No files indexed in workspace yet" : "No matching files"
            } else {
                emptyMsg = "No matching sessions, surfaces, or commands"
            }
            ctx.drawLine(
                emptyMsg,
                x: palX + 20, y: listTop + 12,
                role: .regular, sizePt: 12.5,
                color: pal.skyTextMuted, opacity: 0.78,
                clipPx: palClip
            )
        } else {
            for (idx, item) in items.enumerated() {
                let ry = listTop + Float(idx) * rowH
                if ry + rowH > listBottom + 2 { break }
                renderedRowCount += 1

                let isSelected = (idx == clampedActiveSelectedIndex)
                let rowRect = CGRect(x: CGFloat(palX + 8), y: CGFloat(ry), width: CGFloat(palW - 16), height: CGFloat(rowH - 2))

                if isSelected {
                    ctx.addSolidRect(
                        x: Float(rowRect.minX), y: Float(rowRect.minY),
                        w: Float(rowRect.width), h: Float(rowRect.height),
                        radius: 10, fill: selectedRowFill, border: .zero, borderWidth: 0,
                        opacity: 1.0, clipPx: palClip
                    )
                }

                var rightEdge = palX + palW - 18

                // Subtle right-aligned quiet `›` chevron indicator for root items that support Stage-2 actions (zero keycap badges!)
                if !isActionPanel && palette.supportsActionPanel(for: item) {
                    let chev = "›"
                    let chevW = Float(atlas.measureWidth(text: chev, role: .medium, sizePt: 13.5))
                    let chevX = rightEdge - chevW
                    ctx.drawLine(
                        chev,
                        x: chevX, y: ry + 11.5,
                        role: .medium, sizePt: 13.5,
                        color: pal.skyTextMuted, opacity: isSelected ? 0.90 : 0.48, clipPx: palClip
                    )
                    rightEdge = chevX - 8
                }

                if !isActionPanel {
                    let catW = Float(atlas.measureWidth(text: item.category, role: .medium, sizePt: 9.8)) + 12
                    let catX = rightEdge - catW
                    ctx.addSolidRect(
                        x: catX, y: ry + 11, w: catW, h: 18, radius: 9,
                        fill: microTagFill, border: .zero, borderWidth: 0,
                        opacity: 1.0, clipPx: palClip
                    )
                    ctx.drawLine(
                        item.category,
                        x: catX + 6, y: ry + 13.5,
                        role: .medium, sizePt: 9.8,
                        color: pal.skyTextMuted, opacity: 0.80, clipPx: palClip
                    )
                    rightEdge = catX - 10
                }

                let textAvailW = CGFloat(max(80, rightEdge - (palX + 20)))
                let titleStr = atlas.truncateSingleLine(
                    text: item.title,
                    role: isSelected ? .semibold : .medium,
                    sizePt: 13.0,
                    maxWidthPt: textAvailW
                )
                ctx.drawLine(
                    titleStr,
                    x: palX + 20, y: ry + 5.5,
                    role: isSelected ? .semibold : .medium, sizePt: 13.0,
                    color: pal.skyTextPrimary, opacity: isSelected ? 1.0 : 0.94,
                    clipPx: palClip
                )
                let subStr = atlas.truncateSingleLine(
                    text: item.subtitle,
                    role: .regular,
                    sizePt: 10.8,
                    maxWidthPt: textAvailW
                )
                ctx.drawLine(
                    subStr,
                    x: palX + 20, y: ry + 22.5,
                    role: .regular, sizePt: 10.8,
                    color: pal.skyTextMuted, opacity: isSelected ? 0.90 : 0.74,
                    clipPx: palClip
                )

                let axLabel: String = {
                    if case let .openWorkspaceFileAtLine(path, line) = item.action {
                        let base = (path as NSString).lastPathComponent
                        let dir = (path as NSString).deletingLastPathComponent
                        let safeBase = ReviewPinModel.sanitizeInline(base.isEmpty ? path : base, maxChars: 80)
                        if dir.isEmpty {
                            return "\(safeBase) line \(line)"
                        }
                        let safeDir = ReviewPinModel.sanitizeInline(dir, maxChars: 120)
                        return "\(safeBase) line \(line), \(safeDir)"
                    }
                    return item.title
                }()
                ctx.hitRegions.append(HitRegion(
                    rectPt: rowRect,
                    action: .executePaletteItem(item.action),
                    accessibilityLabel: axLabel
                ))
            }
        }

        if showCodeTruncFooter {
            let footerY = palY + palH - footerH
            ctx.addSolidRect(
                x: palX + 16, y: footerY, w: palW - 32, h: 0.5,
                radius: 0, fill: pal.hairlineColor, opacity: 0.70, clipPx: palClip
            )
            let visibleCount = max(1, renderedRowCount)
            let truncMsg = state.codeSearchTruncated
                ? "Search reached limit — type more to narrow"
                : "Showing top \(visibleCount) of \(state.codeSearchMatches.count) — type more to narrow"
            ctx.drawLine(
                atlas.truncateSingleLine(text: truncMsg, role: .regular, sizePt: 10.8, maxWidthPt: CGFloat(max(80, palW - 40))),
                x: palX + 20, y: footerY + 7.5,
                role: .regular, sizePt: 10.8,
                color: pal.skyTextMuted, opacity: 0.78,
                clipPx: palClip
            )
        }

        return boundsRect
    }

    /// Renders the centered Liquid Glass `⌘,` Settings Sheet and returns its bounds rect in points.
    public static func renderSettingsSheet(
        ctx: RenderContext,
        state: WorkspaceState,
        webProvider: WebTextureProvider,
        windowW: Float,
        windowH: Float
    ) -> CGRect {
        let pal = ctx.pal
        let atlas = ctx.atlas

        let sheetW: Float = min(504, max(360, windowW - 80))
        let sheetH: Float = 460
        let chrome = UIPrimitives.drawModalChrome(
            ctx: ctx,
            windowW: windowW,
            windowH: windowH,
            sheetW: sheetW,
            sheetH: sheetH,
            title: "Settings",
            subtitle: nil
        )

        let sheetX = chrome.sheetX
        let sheetY = chrome.sheetY
        let sheetClip = chrome.sheetClip
        let boundsRect = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))
        ctx.hitRegions.append(HitRegion(rectPt: chrome.closeRect, action: .closeSettings))

        let padX: Float = 22
        let innerX = sheetX + padX
        let innerW = sheetW - padX * 2

        let headerH: Float = 52
        ctx.addSolidRect(
            x: sheetX + 18, y: sheetY + headerH, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip
        )

        var rowY = sheetY + headerH + 14

        // 1. Appearance (Dark / Light segmented control)
        do {
            UIPrimitives.drawFieldLabel(ctx: ctx, text: "Appearance", x: innerX, y: rowY, clipPx: sheetClip)
            let segRects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Dark", "Light"],
                selectedIndex: state.lightModeTarget ? 1 : 0,
                amberIndex: nil,
                x: innerX,
                y: rowY + 20,
                w: innerW,
                h: 30,
                clipPx: sheetClip
            )
            if segRects.count == 2 {
                if state.lightModeTarget {
                    ctx.hitRegions.append(HitRegion(rectPt: segRects[0], action: .toggleTheme))
                } else {
                    ctx.hitRegions.append(HitRegion(rectPt: segRects[1], action: .toggleTheme))
                }
            }
            rowY += 64
        }

        // 2. Host
        do {
            UIPrimitives.drawFieldLabel(ctx: ctx, text: "Host", x: innerX, y: rowY, clipPx: sheetClip)
            let btnW: Float = 92
            let btnH: Float = 28
            let btnX = innerX + innerW - btnW
            let btnY = rowY + 18
            let textMaxW = CGFloat(max(80, btnX - (innerX + 14) - 12))

            ctx.addSolidRect(
                x: innerX, y: btnY + 11, w: 6, h: 6, radius: 3,
                fill: state.connected ? pal.goodGreen : pal.warnAmber,
                opacity: 0.96, clipPx: sheetClip
            )
            let hostDesc = "\(state.hostURL.absoluteString) · \(state.connected ? "Connected" : "Offline")"
            ctx.drawLine(
                atlas.truncateSingleLine(text: hostDesc, role: .regular, sizePt: 12.0, maxWidthPt: textMaxW),
                x: innerX + 13, y: btnY + 7,
                role: .regular, sizePt: 12.0,
                color: pal.skyTextPrimary, opacity: 0.92, clipPx: sheetClip
            )

            let pairRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: "Pair Host",
                x: btnX, y: btnY, w: btnW, h: btnH,
                tone: .neutral,
                clipPx: sheetClip
            )
            ctx.hitRegions.append(HitRegion(rectPt: pairRect, action: .promptPairing))
            rowY += 62
        }

        // 3. Mode
        do {
            UIPrimitives.drawFieldLabel(ctx: ctx, text: "Mode", x: innerX, y: rowY, clipPx: sheetClip)
            let modeLabel = permissionModeLabel(state.activePermissionMode)
            let btnW: Float = max(92, Float(atlas.measureWidth(text: modeLabel, role: .medium, sizePt: 12)) + 26)
            let btnH: Float = 28
            let btnX = innerX + innerW - btnW
            let btnY = rowY + 18
            let textMaxW = CGFloat(max(80, btnX - innerX - 12))

            ctx.drawLine(
                atlas.truncateSingleLine(text: "Session approval policy", role: .regular, sizePt: 12.0, maxWidthPt: textMaxW),
                x: innerX, y: btnY + 7,
                role: .regular, sizePt: 12.0,
                color: pal.skyTextPrimary, opacity: 0.88, clipPx: sheetClip
            )
            let modeRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: modeLabel,
                x: btnX, y: btnY, w: btnW, h: btnH,
                tone: state.activePermissionMode == "super" ? .amber : .neutral,
                clipPx: sheetClip
            )
            ctx.hitRegions.append(HitRegion(rectPt: modeRect, action: .cyclePermissionMode))
            rowY += 62
        }

        // 4. Workspace (borderless quiet chips)
        do {
            UIPrimitives.drawFieldLabel(ctx: ctx, text: "Workspace", x: innerX, y: rowY, clipPx: sheetClip)
            rowY += 20

            let chipGap: Float = 7
            let maxRightX = innerX + innerW

            func drawChipRow(_ items: [(label: String, selected: Bool, action: HitAction)]) {
                var cx = innerX
                for item in items {
                    let remainingW = maxRightX - cx
                    if remainingW < 42 { break }
                    let chipRect = UIPrimitives.drawQuietChip(
                        ctx: ctx,
                        label: item.label,
                        x: cx,
                        y: rowY,
                        maxW: remainingW,
                        selected: item.selected,
                        amberAccent: false,
                        clipPx: sheetClip
                    )
                    ctx.hitRegions.append(HitRegion(rectPt: chipRect, action: item.action))
                    cx += Float(chipRect.width) + chipGap
                }
                rowY += 32
            }

            let isFullscreen = state.expansionSpring.target > 0.5
            let isStressActive = (state.activeSessionId == StressTestFixtures.sessionId)
            drawChipRow([
                ("Surface", state.companionSlots.contains(.surface), .toggleSlot(.surface)),
                ("Web Preview", state.companionSlots.contains(.web), .toggleSlot(.web)),
                ("Fullscreen", isFullscreen, .toggleFullscreen),
                ("Voice", state.voiceRecording, .toggleVoice)
            ])
            drawChipRow([
                ("120Hz HUD", state.showHud, .executePaletteItem(.toggleHud)),
                ("Stress Test (200t)", isStressActive, .executePaletteItem(.loadChatStressTest))
            ])
            rowY += 6
        }

        // 5. Chromium OSR
        do {
            UIPrimitives.drawFieldLabel(ctx: ctx, text: "Chromium OSR", x: innerX, y: rowY, clipPx: sheetClip)
            let isRunning = webProvider.isRunning
            let osrDesc = isRunning
                ? "Active · \(webProvider.frameCount) IOSurface frames"
                : "Asleep · 0 MB on-demand"
            let btnLabel = isRunning ? "Sleep OSR" : "Open Preview"
            let btnW = max(96, Float(atlas.measureWidth(text: btnLabel, role: .medium, sizePt: 12)) + 24)
            let btnH: Float = 28
            let btnX = innerX + innerW - btnW
            let btnY = rowY + 18
            let textMaxW = CGFloat(max(80, btnX - (innerX + 14) - 12))

            ctx.addSolidRect(
                x: innerX, y: btnY + 11, w: 6, h: 6, radius: 3,
                fill: isRunning ? pal.goodGreen : pal.skyTextMuted,
                opacity: isRunning ? 0.95 : 0.50, clipPx: sheetClip
            )
            ctx.drawLine(
                atlas.truncateSingleLine(text: osrDesc, role: .regular, sizePt: 12.0, maxWidthPt: textMaxW),
                x: innerX + 13, y: btnY + 7,
                role: .regular, sizePt: 12.0,
                color: pal.skyTextPrimary, opacity: 0.88, clipPx: sheetClip
            )

            let osrRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: btnLabel,
                x: btnX, y: btnY, w: btnW, h: btnH,
                tone: isRunning ? .danger : .neutral,
                clipPx: sheetClip
            )
            ctx.hitRegions.append(HitRegion(rectPt: osrRect, action: isRunning ? .shutdownOSR : .toggleSlot(.web)))
        }

        // Footer (zero shortcut legend)
        let footerH: Float = 52
        let footerY = sheetY + sheetH - footerH
        ctx.addSolidRect(
            x: sheetX + 18, y: footerY, w: sheetW - 36, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 0.85, clipPx: sheetClip
        )

        let closeW: Float = 68
        let closeH: Float = 28
        let closeBtnX = innerX + innerW - closeW
        let closeBtnY = footerY + (footerH - closeH) * 0.5
        let captionMaxW = CGFloat(max(80, closeBtnX - innerX - 12))
        ctx.drawLine(
            atlas.truncateSingleLine(text: "Local-first · Tailscale only · Zero telemetry", role: .regular, sizePt: 10.8, maxWidthPt: captionMaxW),
            x: innerX, y: footerY + (footerH - 13) * 0.5,
            role: .regular, sizePt: 10.8,
            color: pal.skyTextMuted, opacity: 0.72, clipPx: sheetClip
        )

        let closeBtnRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Close",
            x: closeBtnX, y: closeBtnY, w: closeW, h: closeH,
            tone: .neutral,
            clipPx: sheetClip
        )
        ctx.hitRegions.append(HitRegion(rectPt: closeBtnRect, action: .closeSettings))

        return boundsRect
    }
}
