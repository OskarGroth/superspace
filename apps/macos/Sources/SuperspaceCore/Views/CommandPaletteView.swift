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

                state.hitRegions.append(HitRegion(rectPt: rowRect, action: .executePaletteItem(item.action)))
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

        let sheetW: Float = min(500, max(340, windowW - 80))
        let sheetH: Float = 368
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
        state.hitRegions.append(HitRegion(rectPt: closeRect, action: .closeSettings))

        ctx.addSolidRect(x: sheetX + 14, y: sheetY + 48, w: sheetW - 28, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip)

        // Setting rows helper
        var rowY = sheetY + 60
        let rowH: Float = 46

        func drawRow(title: String, subtitle: String, buttonLabel: String, accent: Bool = false, danger: Bool = false, action: HitAction) {
            let btnW = max(72, Float(atlas.measureWidth(text: buttonLabel, role: .medium, sizePt: 11)) + 20)
            let btnX = sheetX + sheetW - btnW - 18
            let btnY = rowY + 8
            let btnRect = CGRect(x: CGFloat(btnX), y: CGFloat(btnY), width: CGFloat(btnW), height: 26)

            let fill: SIMD4<Float>
            let border: SIMD4<Float>
            let txtCol: SIMD4<Float>
            if danger {
                fill = SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.18)
                border = SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.45)
                txtCol = pal.badRose
            } else if accent {
                fill = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.22)
                border = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.55)
                txtCol = pal.skyTextPrimary
            } else {
                fill = badgeFill
                border = pal.glassBorder
                txtCol = pal.skyTextPrimary
            }

            let textMaxW = CGFloat(max(80, btnX - (sheetX + 20) - 12))
            ctx.drawLine(atlas.truncateSingleLine(text: title, role: .semibold, sizePt: 12.5, maxWidthPt: textMaxW), x: sheetX + 20, y: rowY + 4, role: .semibold, sizePt: 12.5, color: pal.skyTextPrimary, opacity: 0.96, clipPx: sheetClip)
            ctx.drawLine(atlas.truncateSingleLine(text: subtitle, role: .regular, sizePt: 10.8, maxWidthPt: textMaxW), x: sheetX + 20, y: rowY + 21, role: .regular, sizePt: 10.8, color: pal.skyTextMuted, opacity: 0.80, clipPx: sheetClip)

            ctx.addSolidRect(x: btnX, y: btnY, w: btnW, h: 26, radius: 13, fill: fill, border: border, borderWidth: 0.75, opacity: 1.0, clipPx: sheetClip)
            let lw = Float(atlas.measureWidth(text: buttonLabel, role: .medium, sizePt: 11))
            ctx.drawLine(buttonLabel, x: btnX + (btnW - lw) * 0.5, y: btnY + 6.5, role: .medium, sizePt: 11, color: txtCol, opacity: 0.96, clipPx: sheetClip)
            state.hitRegions.append(HitRegion(rectPt: btnRect, action: action))

            rowY += rowH
            ctx.addSolidRect(x: sheetX + 18, y: rowY - 3, w: sheetW - 36, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: 0.75, clipPx: sheetClip)
        }

        let hostDesc = "\(state.hostURL.absoluteString) · \(state.connected ? "Connected" : "Offline")"
        drawRow(
            title: "Host & Pairing",
            subtitle: hostDesc,
            buttonLabel: state.paired ? "Re-pair" : "Pair ⌘P",
            accent: !state.paired,
            action: .promptPairing
        )

        drawRow(
            title: "Appearance",
            subtitle: state.lightModeTarget ? "Nordic Daylight · calm porcelain surface" : "Quiet Obsidian · low-glare dark canvas",
            buttonLabel: state.lightModeTarget ? "Switch Dark" : "Switch Light",
            action: .toggleTheme
        )

        drawRow(
            title: "Default Permission Mode",
            subtitle: "Active session mode: \(permissionModeLabel(state.activePermissionMode))",
            buttonLabel: "Cycle Mode",
            action: .cyclePermissionMode
        )

        drawRow(
            title: "Voice Dictation",
            subtitle: state.voiceRecording ? "Microphone live · coral-pearl orb active" : "Dictate prompts directly into the Sky capsule",
            buttonLabel: state.voiceRecording ? "Stop Mic" : "Start Mic",
            accent: state.voiceRecording,
            action: .toggleVoice
        )

        let osrDesc = webProvider.isRunning
            ? "Running (\(webProvider.frameCount) IOSurface frames)"
            : "Asleep · 0 MB on-demand"
        drawRow(
            title: "Chromium GPU OSR",
            subtitle: osrDesc,
            buttonLabel: webProvider.isRunning ? "Shut Down" : "Open Web",
            danger: webProvider.isRunning,
            action: webProvider.isRunning ? .shutdownOSR : .toggleSlot(.web)
        )

        drawRow(
            title: "120Hz Performance HUD",
            subtitle: "Show live presentation interval, GPU time & 0Hz idle counter",
            buttonLabel: state.showHud ? "Hide HUD" : "Show HUD",
            action: .executePaletteItem(.toggleHud)
        )

        // Footer
        let footerY = sheetY + sheetH - 26
        ctx.drawLine("Local-first · Tailscale only · Zero telemetry", x: sheetX + 20, y: footerY + 5, role: .medium, sizePt: 10, color: pal.skyTextMuted, opacity: 0.72, clipPx: sheetClip)
        let escStr = "⎋ Close"
        let escW = Float(atlas.measureWidth(text: escStr, role: .mono, sizePt: 10))
        ctx.drawLine(escStr, x: sheetX + sheetW - escW - 20, y: footerY + 5, role: .mono, sizePt: 10, color: pal.skyTextMuted, opacity: 0.72, clipPx: sheetClip)

        return boundsRect
    }
}
