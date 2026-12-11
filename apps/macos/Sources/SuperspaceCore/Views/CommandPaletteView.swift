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
            SIMD4<Float>(0.012, 0.016, 0.032, 0.36),
            SIMD4<Float>(0.06, 0.10, 0.18, 0.16),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)

        let palW: Float = min(560, max(320, windowW - 80))
        let palX: Float = (windowW - palW) * 0.5
        let palY: Float = 92
        let searchBarH: Float = 48
        let rowH: Float = 42
        let footerH: Float = 26

        let items = Array(palette.results.prefix(10))
        let maxListH = max(rowH + 12, windowH - palY - searchBarH - footerH - 36)
        let rawListH: Float = items.isEmpty ? 48 : Float(items.count) * rowH + 12
        let listH = min(rawListH, maxListH)
        let palH = searchBarH + listH + footerH
        let palClip = SIMD4<Float>(palX * scale, palY * scale, palW * scale, palH * scale)

        let boundsRect = CGRect(x: CGFloat(palX), y: CGFloat(palY), width: CGFloat(palW), height: CGFloat(palH))

        ctx.addShadowRect(x: palX, y: palY + 12, w: palW, h: palH, radius: 18, spread: 32, opacity: 0.44)
        ctx.addSkyGlassRect(
            x: palX, y: palY, w: palW, h: palH, radius: 18,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )

        let badgeFill = mixColor(SIMD4<Float>(1, 1, 1, 0.10), SIMD4<Float>(0.08, 0.12, 0.22, 0.09), pal.light)
        ctx.addSolidRect(
            x: palX + 16, y: palY + 14, w: 30, h: 20, radius: 6,
            fill: badgeFill, border: pal.glassBorder, borderWidth: 0.6,
            opacity: 1.0, clipPx: palClip
        )
        ctx.drawLine("⌘K", x: palX + 21.5, y: palY + 17.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextMuted, opacity: 0.95, clipPx: palClip)

        let queryX = palX + 54
        let queryMaxW = CGFloat(max(80, palW - 96))
        if palette.query.isEmpty {
            ctx.drawLine(
                "Search sessions, surfaces, commands…",
                x: queryX, y: palY + 15,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextMuted, opacity: 0.72,
                clipPx: palClip
            )
            let caretAlpha: Float = sin(state.elapsedTime * 5.2) > -0.25 ? 0.90 : 0.25
            ctx.addSolidRect(
                x: queryX - 2, y: palY + 15, w: 1.5, h: 17, radius: 0.75,
                fill: pal.accentBlue, opacity: caretAlpha, clipPx: palClip
            )
        } else {
            let dispQuery = atlas.truncateSingleLine(text: palette.query, role: .regular, sizePt: 14.5, maxWidthPt: queryMaxW)
            ctx.drawLine(
                dispQuery,
                x: queryX, y: palY + 15,
                role: .regular, sizePt: 14.5,
                color: pal.skyTextPrimary, opacity: 1.0,
                clipPx: palClip
            )
            let qW = Float(atlas.measureWidth(text: dispQuery, role: .regular, sizePt: 14.5))
            let caretAlpha: Float = sin(state.elapsedTime * 5.2) > -0.25 ? 0.95 : 0.20
            ctx.addSolidRect(
                x: queryX + qW + 1.5, y: palY + 15, w: 1.5, h: 17, radius: 0.75,
                fill: pal.accentBlue, opacity: caretAlpha, clipPx: palClip
            )
        }

        ctx.addSolidRect(x: palX + 12, y: palY + searchBarH, w: palW - 24, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: palClip)

        let listTop = palY + searchBarH + 6
        let listBottom = palY + palH - footerH
        let selectedRowFill = mixColor(SIMD4<Float>(0.36, 0.68, 0.99, 0.22), SIMD4<Float>(0.14, 0.45, 0.88, 0.16), pal.light)
        let selectedRowBorder = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.50)

        if items.isEmpty {
            ctx.drawLine(
                "No matching sessions, surfaces, or commands",
                x: palX + 20, y: listTop + 14,
                role: .regular, sizePt: 12.5,
                color: pal.skyTextMuted, opacity: 0.82,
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
                        radius: 10, fill: selectedRowFill, border: selectedRowBorder, borderWidth: 0.85,
                        opacity: 1.0, clipPx: palClip
                    )
                }

                var rightEdge = palX + palW - 18
                if let sc = item.shortcut, !sc.isEmpty {
                    let scW = Float(atlas.measureWidth(text: sc, role: .monoMedium, sizePt: 10.5)) + 12
                    let scX = rightEdge - scW
                    ctx.addSolidRect(
                        x: scX, y: ry + 10, w: scW, h: 20, radius: 6,
                        fill: badgeFill, border: pal.glassBorder, borderWidth: 0.5,
                        opacity: 1.0, clipPx: palClip
                    )
                    ctx.drawLine(sc, x: scX + 6, y: ry + 13.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92, clipPx: palClip)
                    rightEdge = scX - 6
                }

                let catW = Float(atlas.measureWidth(text: item.category, role: .medium, sizePt: 9.8)) + 12
                let catX = rightEdge - catW
                let catBg: SIMD4<Float> = {
                    switch item.category {
                    case "Session": return SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.16)
                    case "Surface": return SIMD4<Float>(pal.goodGreen.x, pal.goodGreen.y, pal.goodGreen.z, 0.16)
                    case "Preview": return SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.16)
                    default: return badgeFill
                    }
                }()
                ctx.addSolidRect(
                    x: catX, y: ry + 11, w: catW, h: 18, radius: 9,
                    fill: catBg, border: pal.hairlineColor, borderWidth: 0.5,
                    opacity: 1.0, clipPx: palClip
                )
                ctx.drawLine(item.category, x: catX + 6, y: ry + 13.5, role: .medium, sizePt: 9.8, color: pal.skyTextMuted, opacity: 0.92, clipPx: palClip)
                rightEdge = catX - 10

                let textAvailW = CGFloat(max(80, rightEdge - (palX + 20)))
                let titleStr = atlas.truncateSingleLine(text: item.title, role: isSelected ? .semibold : .medium, sizePt: 13.0, maxWidthPt: textAvailW)
                ctx.drawLine(
                    titleStr,
                    x: palX + 20, y: ry + 5.5,
                    role: isSelected ? .semibold : .medium, sizePt: 13.0,
                    color: pal.skyTextPrimary, opacity: isSelected ? 1.0 : 0.94,
                    clipPx: palClip
                )
                let subStr = atlas.truncateSingleLine(text: item.subtitle, role: .regular, sizePt: 10.8, maxWidthPt: textAvailW)
                ctx.drawLine(
                    subStr,
                    x: palX + 20, y: ry + 22.5,
                    role: .regular, sizePt: 10.8,
                    color: pal.skyTextMuted, opacity: isSelected ? 0.90 : 0.76,
                    clipPx: palClip
                )

                ctx.hitRegions.append(HitRegion(rectPt: rowRect, action: .executePaletteItem(item.action)))
            }
        }

        let footerY = palY + palH - footerH
        ctx.addSolidRect(x: palX + 12, y: footerY, w: palW - 24, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: 0.9, clipPx: palClip)
        ctx.drawLine("↑↓ Navigate   ↵ Execute   ⎋ Close", x: palX + 18, y: footerY + 6.5, role: .medium, sizePt: 10, color: pal.skyTextMuted, opacity: 0.76, clipPx: palClip)
        let matchCountStr = "\(items.count) \(items.count == 1 ? "result" : "results")"
        let matchW = Float(atlas.measureWidth(text: matchCountStr, role: .mono, sizePt: 10))
        ctx.drawLine(matchCountStr, x: palX + palW - matchW - 18, y: footerY + 6.5, role: .mono, sizePt: 10, color: pal.skyTextMuted, opacity: 0.72, clipPx: palClip)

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
        let scale = ctx.scale

        ctx.activeLayer = .skyTop

        let scrimCol = mixColor(
            SIMD4<Float>(0.012, 0.016, 0.032, 0.36),
            SIMD4<Float>(0.06, 0.10, 0.18, 0.16),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)

        let sheetW: Float = min(520, max(360, windowW - 80))
        let sheetH: Float = 374
        let sheetX: Float = (windowW - sheetW) * 0.5
        let sheetY: Float = max(56, (windowH - sheetH) * 0.44)
        let sheetClip = SIMD4<Float>(sheetX * scale, sheetY * scale, sheetW * scale, sheetH * scale)
        let boundsRect = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))

        ctx.addShadowRect(x: sheetX, y: sheetY + 12, w: sheetW, h: sheetH, radius: 18, spread: 32, opacity: 0.44)
        ctx.addSkyGlassRect(
            x: sheetX, y: sheetY, w: sheetW, h: sheetH, radius: 18,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )

        let badgeFill = mixColor(SIMD4<Float>(1, 1, 1, 0.10), SIMD4<Float>(0.08, 0.12, 0.22, 0.09), pal.light)
        let activeTintFill = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.22)
        let activeTintBorder = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.55)

        // Header
        ctx.addSolidRect(
            x: sheetX + 18, y: sheetY + 15, w: 30, h: 20, radius: 6,
            fill: badgeFill, border: pal.glassBorder, borderWidth: 0.6,
            opacity: 1.0, clipPx: sheetClip
        )
        ctx.drawLine("⌘,", x: sheetX + 24.5, y: sheetY + 18.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextMuted, opacity: 0.95, clipPx: sheetClip)
        ctx.drawLine("Superspace Settings", x: sheetX + 56, y: sheetY + 15.5, role: .semibold, sizePt: 14.5, color: pal.skyTextPrimary, opacity: 1.0, clipPx: sheetClip)

        let closeW: Float = 54
        let closeRect = CGRect(x: CGFloat(sheetX + sheetW - closeW - 16), y: CGFloat(sheetY + 13), width: CGFloat(closeW), height: 24)
        ctx.addSolidRect(
            x: Float(closeRect.minX), y: Float(closeRect.minY), w: closeW, h: 24, radius: 12,
            fill: badgeFill, border: pal.glassBorder, borderWidth: 0.65,
            opacity: 1.0, clipPx: sheetClip
        )
        ctx.drawLine("Done", x: Float(closeRect.minX) + 12, y: Float(closeRect.minY) + 5.5, role: .medium, sizePt: 11, color: pal.skyTextPrimary, opacity: 0.95, clipPx: sheetClip)
        ctx.hitRegions.append(HitRegion(rectPt: closeRect, action: .closeSettings))

        ctx.addSolidRect(x: sheetX + 14, y: sheetY + 48, w: sheetW - 28, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip)

        var rowY = sheetY + 58

        // 1. Appearance: Dark Obsidian / Nordic Daylight tactile selector
        do {
            let lightLabel = "Nordic Daylight"
            let darkLabel = "Dark Obsidian"
            let lightW = Float(atlas.measureWidth(text: lightLabel, role: .medium, sizePt: 10.8)) + 18
            let darkW = Float(atlas.measureWidth(text: darkLabel, role: .medium, sizePt: 10.8)) + 18
            let lightX = sheetX + sheetW - lightW - 18
            let darkX = lightX - darkW - 6
            let btnY = rowY + 8
            let textMaxW = CGFloat(max(80, darkX - (sheetX + 20) - 12))

            ctx.drawLine("Appearance", x: sheetX + 20, y: rowY + 4, role: .semibold, sizePt: 12.5, color: pal.skyTextPrimary, opacity: 0.96, clipPx: sheetClip)
            let themeSub = state.lightModeTarget ? "Nordic Daylight surface" : "Quiet Obsidian surface"
            ctx.drawLine(atlas.truncateSingleLine(text: themeSub, role: .regular, sizePt: 10.8, maxWidthPt: textMaxW), x: sheetX + 20, y: rowY + 21, role: .regular, sizePt: 10.8, color: pal.skyTextMuted, opacity: 0.80, clipPx: sheetClip)

            let darkActive = !state.lightModeTarget
            let darkRect = CGRect(x: CGFloat(darkX), y: CGFloat(btnY), width: CGFloat(darkW), height: 26)
            ctx.addSolidRect(
                x: darkX, y: btnY, w: darkW, h: 26, radius: 13,
                fill: darkActive ? activeTintFill : badgeFill,
                border: darkActive ? activeTintBorder : pal.glassBorder,
                borderWidth: darkActive ? 0.85 : 0.65,
                opacity: 1.0, clipPx: sheetClip
            )
            ctx.drawLine(darkLabel, x: darkX + 9, y: btnY + 6.5, role: darkActive ? .semibold : .medium, sizePt: 10.8, color: darkActive ? pal.skyTextPrimary : pal.skyTextMuted, opacity: 0.96, clipPx: sheetClip)
            if !darkActive {
                ctx.hitRegions.append(HitRegion(rectPt: darkRect, action: .toggleTheme))
            }

            let lightActive = state.lightModeTarget
            let lightRect = CGRect(x: CGFloat(lightX), y: CGFloat(btnY), width: CGFloat(lightW), height: 26)
            ctx.addSolidRect(
                x: lightX, y: btnY, w: lightW, h: 26, radius: 13,
                fill: lightActive ? activeTintFill : badgeFill,
                border: lightActive ? activeTintBorder : pal.glassBorder,
                borderWidth: lightActive ? 0.85 : 0.65,
                opacity: 1.0, clipPx: sheetClip
            )
            ctx.drawLine(lightLabel, x: lightX + 9, y: btnY + 6.5, role: lightActive ? .semibold : .medium, sizePt: 10.8, color: lightActive ? pal.skyTextPrimary : pal.skyTextMuted, opacity: 0.96, clipPx: sheetClip)
            if !lightActive {
                ctx.hitRegions.append(HitRegion(rectPt: lightRect, action: .toggleTheme))
            }

            rowY += 50
            ctx.addSolidRect(x: sheetX + 18, y: rowY - 3, w: sheetW - 36, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: 0.75, clipPx: sheetClip)
        }

        // 2. Host & Pairing
        do {
            let pairLabel = "Pair Host (⌘P)"
            let btnW = max(92, Float(atlas.measureWidth(text: pairLabel, role: .medium, sizePt: 11)) + 20)
            let btnX = sheetX + sheetW - btnW - 18
            let btnY = rowY + 8
            let btnRect = CGRect(x: CGFloat(btnX), y: CGFloat(btnY), width: CGFloat(btnW), height: 26)
            let textMaxW = CGFloat(max(80, btnX - (sheetX + 20) - 12))

            ctx.addSolidRect(
                x: sheetX + 20, y: rowY + 9, w: 6, h: 6, radius: 3,
                fill: state.connected ? pal.goodGreen : pal.warnAmber,
                opacity: 0.96, clipPx: sheetClip
            )
            ctx.drawLine("Host & Pairing", x: sheetX + 31, y: rowY + 4, role: .semibold, sizePt: 12.5, color: pal.skyTextPrimary, opacity: 0.96, clipPx: sheetClip)
            let hostDesc = "\(state.hostURL.absoluteString) · \(state.connected ? "Connected" : "Offline")"
            ctx.drawLine(atlas.truncateSingleLine(text: hostDesc, role: .regular, sizePt: 10.8, maxWidthPt: textMaxW), x: sheetX + 20, y: rowY + 21, role: .regular, sizePt: 10.8, color: pal.skyTextMuted, opacity: 0.80, clipPx: sheetClip)

            let accentPair = !state.paired || !state.connected
            ctx.addSolidRect(
                x: btnX, y: btnY, w: btnW, h: 26, radius: 13,
                fill: accentPair ? activeTintFill : badgeFill,
                border: accentPair ? activeTintBorder : pal.glassBorder,
                borderWidth: 0.75, opacity: 1.0, clipPx: sheetClip
            )
            let lw = Float(atlas.measureWidth(text: pairLabel, role: .medium, sizePt: 11))
            ctx.drawLine(pairLabel, x: btnX + (btnW - lw) * 0.5, y: btnY + 6.5, role: .medium, sizePt: 11, color: pal.skyTextPrimary, opacity: 0.96, clipPx: sheetClip)
            ctx.hitRegions.append(HitRegion(rectPt: btnRect, action: .promptPairing))

            rowY += 50
            ctx.addSolidRect(x: sheetX + 18, y: rowY - 3, w: sheetW - 36, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: 0.75, clipPx: sheetClip)
        }

        // 3. Workspace Controls (Surface, Web Preview, Fullscreen, Voice Dictation, Mode, HUD)
        do {
            rowY += 6
            ctx.drawLine("WORKSPACE CONTROLS", x: sheetX + 20, y: rowY, role: .semibold, sizePt: 10, color: pal.skyTextMuted, opacity: 0.85, clipPx: sheetClip)
            rowY += 18

            let chipH: Float = 28
            let chipGap: Float = 7
            let maxRightX = sheetX + sheetW - 18

            func drawControlRow(_ items: [(label: String, active: Bool, warm: Bool, action: HitAction)]) {
                var cx = sheetX + 20
                for item in items {
                    let w = Float(atlas.measureWidth(text: item.label, role: item.active ? .semibold : .medium, sizePt: 11)) + 20
                    if cx + w > maxRightX && cx > sheetX + 24 { break }
                    let rect = CGRect(x: CGFloat(cx), y: CGFloat(rowY), width: CGFloat(w), height: CGFloat(chipH))
                    let fill: SIMD4<Float>
                    let border: SIMD4<Float>
                    let txtCol: SIMD4<Float>
                    if item.warm && item.active {
                        fill = SIMD4<Float>(0.98, 0.36, 0.30, 0.24)
                        border = SIMD4<Float>(0.98, 0.48, 0.40, 0.60)
                        txtCol = pal.skyTextPrimary
                    } else if item.active {
                        fill = activeTintFill
                        border = activeTintBorder
                        txtCol = pal.skyTextPrimary
                    } else {
                        fill = badgeFill
                        border = pal.glassBorder
                        txtCol = pal.skyTextPrimary
                    }
                    ctx.addSolidRect(
                        x: cx, y: rowY, w: w, h: chipH, radius: 14,
                        fill: fill, border: border, borderWidth: item.active ? 0.85 : 0.65,
                        opacity: 1.0, clipPx: sheetClip
                    )
                    let lw = Float(atlas.measureWidth(text: item.label, role: item.active ? .semibold : .medium, sizePt: 11))
                    ctx.drawLine(item.label, x: cx + (w - lw) * 0.5, y: rowY + 7.5, role: item.active ? .semibold : .medium, sizePt: 11, color: txtCol, opacity: 0.96, clipPx: sheetClip)
                    ctx.hitRegions.append(HitRegion(rectPt: rect, action: item.action))
                    cx += w + chipGap
                }
                rowY += chipH + 8
            }

            let isFullscreen = state.expansionSpring.target > 0.5
            let isStressActive = (state.activeSessionId == StressTestFixtures.sessionId)
            drawControlRow([
                ("Surface", state.companionSlots.contains(.surface), false, .toggleSlot(.surface)),
                ("Web Preview", state.companionSlots.contains(.web), false, .toggleSlot(.web)),
                ("Fullscreen (⌘↵)", isFullscreen, false, .toggleFullscreen)
            ])
            drawControlRow([
                ("Voice Dictation (⌃⌘V)", state.voiceRecording, true, .toggleVoice),
                ("Mode: \(permissionModeLabel(state.activePermissionMode))", false, false, .cyclePermissionMode)
            ])
            drawControlRow([
                ("120Hz HUD", state.showHud, false, .executePaletteItem(.toggleHud)),
                ("Stress Test (200t)", isStressActive, false, .executePaletteItem(.loadChatStressTest))
            ])

            rowY += 4
            ctx.addSolidRect(x: sheetX + 18, y: rowY - 3, w: sheetW - 36, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: 0.75, clipPx: sheetClip)
        }

        // 4. Chromium OSR lifecycle status & Sleep OSR control
        do {
            let isRunning = webProvider.isRunning
            let osrDesc = isRunning
                ? "Active · \(webProvider.frameCount) IOSurface frames"
                : "Asleep · 0 MB on-demand"
            let btnLabel = isRunning ? "Sleep OSR" : "Open Preview"
            let btnW = max(84, Float(atlas.measureWidth(text: btnLabel, role: .medium, sizePt: 11)) + 20)
            let btnX = sheetX + sheetW - btnW - 18
            let btnY = rowY + 8
            let btnRect = CGRect(x: CGFloat(btnX), y: CGFloat(btnY), width: CGFloat(btnW), height: 26)
            let textMaxW = CGFloat(max(80, btnX - (sheetX + 20) - 12))

            ctx.addSolidRect(
                x: sheetX + 20, y: rowY + 9, w: 6, h: 6, radius: 3,
                fill: isRunning ? pal.goodGreen : pal.skyTextMuted,
                opacity: isRunning ? 0.95 : 0.55, clipPx: sheetClip
            )
            ctx.drawLine("Chromium OSR", x: sheetX + 31, y: rowY + 4, role: .semibold, sizePt: 12.5, color: pal.skyTextPrimary, opacity: 0.96, clipPx: sheetClip)
            ctx.drawLine(atlas.truncateSingleLine(text: osrDesc, role: .regular, sizePt: 10.8, maxWidthPt: textMaxW), x: sheetX + 20, y: rowY + 21, role: .regular, sizePt: 10.8, color: pal.skyTextMuted, opacity: 0.80, clipPx: sheetClip)

            let fill = isRunning
                ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.18)
                : badgeFill
            let border = isRunning
                ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.45)
                : pal.glassBorder
            let txtCol = isRunning ? pal.badRose : pal.skyTextPrimary
            ctx.addSolidRect(
                x: btnX, y: btnY, w: btnW, h: 26, radius: 13,
                fill: fill, border: border, borderWidth: 0.75, opacity: 1.0, clipPx: sheetClip
            )
            let lw = Float(atlas.measureWidth(text: btnLabel, role: .medium, sizePt: 11))
            ctx.drawLine(btnLabel, x: btnX + (btnW - lw) * 0.5, y: btnY + 6.5, role: .medium, sizePt: 11, color: txtCol, opacity: 0.96, clipPx: sheetClip)
            ctx.hitRegions.append(HitRegion(rectPt: btnRect, action: isRunning ? .shutdownOSR : .toggleSlot(.web)))
        }

        // Footer
        let footerY = sheetY + sheetH - 28
        ctx.addSolidRect(x: sheetX + 18, y: footerY - 3, w: sheetW - 36, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: 0.65, clipPx: sheetClip)
        ctx.drawLine("Local-first · Tailscale only · Zero telemetry", x: sheetX + 20, y: footerY + 5, role: .medium, sizePt: 10, color: pal.skyTextMuted, opacity: 0.72, clipPx: sheetClip)
        let escStr = "⎋ Close"
        let escW = Float(atlas.measureWidth(text: escStr, role: .mono, sizePt: 10))
        ctx.drawLine(escStr, x: sheetX + sheetW - escW - 20, y: footerY + 5, role: .mono, sizePt: 10, color: pal.skyTextMuted, opacity: 0.72, clipPx: sheetClip)

        return boundsRect
    }
}
