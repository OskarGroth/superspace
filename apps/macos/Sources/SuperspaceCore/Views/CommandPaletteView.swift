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
            SIMD4<Float>(0.008, 0.012, 0.026, 0.40),
            SIMD4<Float>(0.05, 0.09, 0.16, 0.18),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)

        let palW: Float = min(560, max(320, windowW - 80))
        let palX: Float = (windowW - palW) * 0.5
        let palY: Float = 92
        let searchBarH: Float = 50
        let rowH: Float = 42

        let items = Array(palette.results.prefix(10))
        let maxListH = max(rowH + 16, windowH - palY - searchBarH - 36)
        let rawListH: Float = items.isEmpty ? 52 : Float(items.count) * rowH + 16
        let listH = min(rawListH, maxListH)
        let palH = searchBarH + listH
        let palClip = SIMD4<Float>(palX * scale, palY * scale, palW * scale, palH * scale)

        let boundsRect = CGRect(x: CGFloat(palX), y: CGFloat(palY), width: CGFloat(palW), height: CGFloat(palH))

        ctx.addShadowRect(
            x: palX, y: palY + 14, w: palW, h: palH,
            radius: 18, spread: 34,
            opacity: mixFloat(0.46, 0.22, pal.light)
        )
        ctx.addSkyGlassRect(
            x: palX, y: palY, w: palW, h: palH, radius: 18,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.85,
            opacity: 1.0, glassStrength: 1.0
        )
        let specularSheen = mixColor(
            SIMD4<Float>(1, 1, 1, 0.13),
            SIMD4<Float>(1, 1, 1, 0.56),
            pal.light
        )
        ctx.addSolidRect(
            x: palX + 18, y: palY + 1, w: max(0, palW - 36), h: 0.75,
            radius: 0, fill: specularSheen, opacity: 1.0, clipPx: palClip
        )

        // Clean search bar (zero decorative [⌘K] keycap badge)
        let queryX = palX + 20
        let queryMaxW = CGFloat(max(80, palW - 40))
        let caretAlpha: Float = sin(state.elapsedTime * 5.2) > -0.25 ? 0.90 : 0.22
        if palette.query.isEmpty {
            ctx.drawLine(
                "Search sessions, surfaces, commands…",
                x: queryX + 2, y: palY + 16,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextMuted, opacity: 0.68,
                clipPx: palClip
            )
            ctx.addSolidRect(
                x: queryX, y: palY + 16, w: 1.5, h: 17, radius: 0.75,
                fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: palClip
            )
        } else {
            let dispQuery = atlas.truncateSingleLine(text: palette.query, role: .regular, sizePt: 14.5, maxWidthPt: queryMaxW)
            ctx.drawLine(
                dispQuery,
                x: queryX, y: palY + 16,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextPrimary, opacity: 1.0,
                clipPx: palClip
            )
            let qW = Float(atlas.measureWidth(text: dispQuery, role: .regular, sizePt: 14.5))
            ctx.addSolidRect(
                x: queryX + qW + 1.5, y: palY + 16, w: 1.5, h: 17, radius: 0.75,
                fill: pal.skyTextPrimary, opacity: caretAlpha, clipPx: palClip
            )
        }

        ctx.addSolidRect(
            x: palX + 16, y: palY + searchBarH, w: palW - 32, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: palClip
        )

        let listTop = palY + searchBarH + 8
        let listBottom = palY + palH - 8
        let selectedRowFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.12),
            SIMD4<Float>(0.08, 0.12, 0.22, 0.10),
            pal.light
        )
        let microTagFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.065),
            SIMD4<Float>(0.08, 0.12, 0.22, 0.06),
            pal.light
        )

        if items.isEmpty {
            ctx.drawLine(
                "No matching sessions, surfaces, or commands",
                x: palX + 20, y: listTop + 12,
                role: .regular, sizePt: 12.5,
                color: pal.skyTextMuted, opacity: 0.78,
                clipPx: palClip
            )
        } else {
            for (idx, item) in items.enumerated() {
                let ry = listTop + Float(idx) * rowH
                if ry + rowH > listBottom + 2 { break }

                let isSelected = (idx == palette.selectedIndex)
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
                if let sc = item.shortcut, !sc.isEmpty {
                    let scW = Float(atlas.measureWidth(text: sc, role: .monoMedium, sizePt: 10.2)) + 12
                    let scX = rightEdge - scW
                    ctx.addSolidRect(
                        x: scX, y: ry + 11, w: scW, h: 18, radius: 6,
                        fill: microTagFill, border: .zero, borderWidth: 0,
                        opacity: 1.0, clipPx: palClip
                    )
                    ctx.drawLine(
                        sc,
                        x: scX + 6, y: ry + 13.5,
                        role: .monoMedium, sizePt: 10.2,
                        color: pal.skyTextMuted, opacity: 0.86, clipPx: palClip
                    )
                    rightEdge = scX - 6
                }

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

                ctx.hitRegions.append(HitRegion(rectPt: rowRect, action: .executePaletteItem(item.action)))
            }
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
