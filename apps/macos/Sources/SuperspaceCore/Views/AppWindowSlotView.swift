import Foundation
import CoreGraphics
import simd

/// Stateless Gestalt open-canvas Live macOS App Picker & Screen Recording Permission View.
/// Rendered inside the `.appWindow` companion slot ONLY when `appWindowProvider?.latestTexture == nil`
/// (permission prompt, connecting status, or window picker list). Strictly AppKit-free.
public enum AppWindowSlotView {
    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        appWindowProvider: AppWindowTextureProvider?,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        safeTopInset: Float,
        alpha: Float
    ) -> Double {
        guard alpha > 0.005, rectPt.width >= 48, rectPt.height >= 48 else {
            return 0
        }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let fsPadTop: Float = (isFullscreenSlot && expClamped > 0.4) ? (14 + safeTopInset) : 0
        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY) + fsPadTop
        let aw = Float(rectPt.width)
        let ah = max(48, Float(rectPt.height) - fsPadTop)
        let visibleRectPt = CGRect(x: CGFloat(ax), y: CGFloat(ay), width: CGFloat(aw), height: CGFloat(ah))
        let slotClip = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        func appendHit(_ rect: CGRect, action: HitAction) {
            guard alpha > 0.25 else { return }
            let clipped = rect.intersection(visibleRectPt)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action))
        }

        // MARK: State 1 — Screen Recording Permission Required
        if !state.appWindowPermissionGranted {
            let blockW = min(max(220, aw - 56), 420)
            let titleText = "Bring macOS Apps into the Space"
            let bodyText = "Grant Screen Recording permission so Superspace can stream live macOS windows at 120Hz inside your Space."

            let titleLines = atlas.wrapLines(text: titleText, role: .semibold, sizePt: 16.5, maxWidthPt: CGFloat(blockW), maxLines: 2)
            let bodyLines = atlas.wrapLines(text: bodyText, role: .regular, sizePt: 12.8, maxWidthPt: CGFloat(blockW), maxLines: 4)

            let titleH = Float(max(1, titleLines.count)) * 22.0
            let bodyH = Float(max(1, bodyLines.count)) * 18.5
            let btnH: Float = 32
            let totalH = titleH + 10 + bodyH + 22 + btnH

            let leftX = ax + (aw - blockW) * 0.5
            let startY = ay + max(24, (ah - totalH) * 0.44)

            ctx.addContentBlur(
                x: leftX - 18,
                y: startY - 18,
                w: blockW + 36,
                h: totalH + 36,
                radius: 18,
                falloff: 30,
                opacity: alpha
            )

            var y = startY
            for line in titleLines {
                ctx.drawLine(
                    line,
                    x: leftX,
                    y: y,
                    role: .semibold,
                    sizePt: 16.5,
                    color: pal.textPrimary,
                    opacity: alpha,
                    clipPx: slotClip
                )
                y += 22.0
            }

            y += 10
            for line in bodyLines {
                ctx.drawLine(
                    line,
                    x: leftX,
                    y: y,
                    role: .regular,
                    sizePt: 12.8,
                    color: pal.textSecondary,
                    opacity: alpha * 0.90,
                    clipPx: slotClip
                )
                y += 18.5
            }

            y += 22
            let grantLabel = "Grant Screen Recording"
            let grantW = min(blockW, max(168, Float(atlas.measureWidth(text: grantLabel, role: .semibold, sizePt: 12)) + 28))
            let grantRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: grantLabel,
                x: leftX,
                y: y,
                w: grantW,
                h: btnH,
                enabled: true,
                clipPx: slotClip
            )
            appendHit(grantRect, action: .requestScreenCapturePermission)

            let refreshLabel = "Refresh"
            let refreshW = max(72, Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 12)) + 24)
            let refreshX = leftX + grantW + 10
            if refreshX + refreshW <= leftX + blockW + 1 {
                let refreshRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: refreshLabel,
                    x: refreshX,
                    y: y,
                    w: refreshW,
                    h: btnH,
                    tone: .neutral,
                    clipPx: slotClip
                )
                appendHit(refreshRect, action: .refreshAppWindows)
            } else {
                let refreshRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: refreshLabel,
                    x: leftX,
                    y: y + btnH + 8,
                    w: refreshW,
                    h: btnH,
                    tone: .neutral,
                    clipPx: slotClip
                )
                appendHit(refreshRect, action: .refreshAppWindows)
            }

            return 0
        }

        // MARK: State 2 — Connecting to Selected Window (waiting for first IOSurface frame)
        if let selectedID = state.selectedAppWindowID {
            let blockW = min(max(200, aw - 56), 380)
            let rawStatus = appWindowProvider?.statusNote.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let statusLine = rawStatus.isEmpty ? "Connecting to window…" : rawStatus
            let targetWin = state.capturedAppWindow
                ?? state.availableAppWindows.first(where: { $0.windowID == selectedID })
            let subtitleText = targetWin?.displayTitle

            let statusLines = atlas.wrapLines(text: statusLine, role: .medium, sizePt: 13.5, maxWidthPt: CGFloat(blockW), maxLines: 2)
            let statusH = Float(max(1, statusLines.count)) * 19.0
            let subH: Float = (subtitleText != nil) ? 20 : 0
            let btnH: Float = 30
            let totalH = statusH + (subH > 0 ? (6 + subH) : 0) + 18 + btnH

            let centerX = ax + aw * 0.5
            let startY = ay + max(24, (ah - totalH) * 0.45)

            ctx.addContentBlur(
                x: centerX - blockW * 0.5 - 16,
                y: startY - 16,
                w: blockW + 32,
                h: totalH + 32,
                radius: 16,
                falloff: 28,
                opacity: alpha
            )

            var y = startY
            for line in statusLines {
                let lw = Float(atlas.measureWidth(text: line, role: .medium, sizePt: 13.5))
                ctx.drawLine(
                    line,
                    x: centerX - lw * 0.5,
                    y: y,
                    role: .medium,
                    sizePt: 13.5,
                    color: pal.textPrimary,
                    opacity: alpha * 0.94,
                    clipPx: slotClip
                )
                y += 19.0
            }

            if let subtitleText, !subtitleText.isEmpty {
                y += 6
                let fittedSub = atlas.truncateSingleLine(text: subtitleText, role: .regular, sizePt: 12.0, maxWidthPt: CGFloat(blockW))
                let sw = Float(atlas.measureWidth(text: fittedSub, role: .regular, sizePt: 12.0))
                ctx.drawLine(
                    fittedSub,
                    x: centerX - sw * 0.5,
                    y: y,
                    role: .regular,
                    sizePt: 12.0,
                    color: pal.textMuted,
                    opacity: alpha * 0.84,
                    clipPx: slotClip
                )
                y += subH
            }

            y += 18
            let switchLabel = "Switch App"
            let switchW = max(96, Float(atlas.measureWidth(text: switchLabel, role: .medium, sizePt: 12)) + 26)
            let switchRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: switchLabel,
                x: centerX - switchW * 0.5,
                y: y,
                w: switchW,
                h: btnH,
                tone: .neutral,
                clipPx: slotClip
            )
            appendHit(switchRect, action: .clearSelectedAppWindow)
            return 0
        }

        // MARK: State 3 — Live macOS App Picker List (Open-Canvas Gestalt List)
        let contentW = min(max(200, aw - 44), 560)
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = 16

        var scrollVP = FlexLayout.ScrollViewport(
            contentHeight: 0,
            viewportHeight: ah,
            scrollOffset: max(0, state.appWindowScrollY)
        )

        func drawY(_ cy: Float) -> Float {
            ay + cy - scrollVP.scrollOffset
        }

        var blurInstanceIndex: Int? = nil
        if alpha > 0.01 && (contentW + 16) > 4 {
            let initialBlurH = max(80, ah - topOffset - 12)
            if initialBlurH > 4 {
                blurInstanceIndex = ctx.layerUI[ctx.activeLayer.rawValue].count
                ctx.addContentBlur(
                    x: leftX - 8,
                    y: ay + topOffset - 4,
                    w: contentW + 16,
                    h: initialBlurH,
                    radius: 16,
                    falloff: 28,
                    opacity: alpha
                )
            }
        }

        var cursorY: Float = topOffset

        // Header: "Live macOS Apps" + borderless "Refresh" button
        do {
            let blockH: Float = 36
            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                let refreshLabel = "Refresh"
                let refreshW = max(68, Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 12)) + 22)
                let refreshH: Float = 28
                let refreshX = leftX + contentW - refreshW
                let refreshY = y + 2
                let titleMaxW = CGFloat(max(60, refreshX - leftX - 12))

                ctx.drawLine(
                    atlas.truncateSingleLine(text: "Live macOS Apps", role: .semibold, sizePt: 17, maxWidthPt: titleMaxW),
                    x: leftX,
                    y: y + 4,
                    role: .semibold,
                    sizePt: 17,
                    color: pal.textPrimary,
                    opacity: alpha,
                    clipPx: slotClip
                )

                let refreshRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: refreshLabel,
                    x: refreshX,
                    y: refreshY,
                    w: refreshW,
                    h: refreshH,
                    tone: .neutral,
                    clipPx: slotClip
                )
                appendHit(refreshRect, action: .refreshAppWindows)
            }
            cursorY += 44
        }

        // Whisper hairline separator
        if scrollVP.isVisible(y: cursorY, height: 2) {
            ctx.addSolidRect(
                x: leftX,
                y: drawY(cursorY),
                w: contentW,
                h: 0.75,
                radius: 0,
                fill: pal.hairlineColor,
                opacity: alpha * 0.65,
                clipPx: slotClip
            )
        }
        cursorY += 14

        if state.availableAppWindows.isEmpty {
            let emptyText = "No capturable app windows found — open an app and tap Refresh"
            let emptyLines = atlas.wrapLines(text: emptyText, role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(contentW), maxLines: 3)
            let emptyH = Float(max(1, emptyLines.count)) * 18.0 + 12
            if scrollVP.isVisible(y: cursorY, height: emptyH) {
                var ey = drawY(cursorY) + 6
                for line in emptyLines {
                    ctx.drawLine(
                        line,
                        x: leftX,
                        y: ey,
                        role: .regular,
                        sizePt: 12.5,
                        color: pal.textMuted,
                        opacity: alpha * 0.86,
                        clipPx: slotClip
                    )
                    ey += 18.0
                }
            }
            cursorY += emptyH + 8
        } else {
            let rowFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.048),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.045),
                pal.light
            )
            let rowH: Float = 52
            let rowGap: Float = 6

            for win in state.availableAppWindows {
                if scrollVP.isVisible(y: cursorY, height: rowH) {
                    let y = drawY(cursorY)
                    let rowRect = CGRect(x: CGFloat(leftX), y: CGFloat(y), width: CGFloat(contentW), height: CGFloat(rowH))

                    ctx.addSolidRect(
                        x: leftX,
                        y: y,
                        w: contentW,
                        h: rowH,
                        radius: 10,
                        fill: rowFill,
                        border: .zero,
                        borderWidth: 0,
                        opacity: alpha,
                        clipPx: slotClip
                    )

                    let dimsStr = "\(Int(max(0, win.widthPt).rounded()))×\(Int(max(0, win.heightPt).rounded()))"
                    let dimsW = Float(atlas.measureWidth(text: dimsStr, role: .mono, sizePt: 10.8))
                    let dimsX = leftX + contentW - 14 - dimsW
                    ctx.drawLine(
                        dimsStr,
                        x: dimsX,
                        y: y + 11,
                        role: .mono,
                        sizePt: 10.8,
                        color: pal.textMuted,
                        opacity: alpha * 0.78,
                        clipPx: slotClip
                    )

                    let nameMaxW = CGFloat(max(40, dimsX - (leftX + 14) - 10))
                    let fittedName = atlas.truncateSingleLine(
                        text: win.appName,
                        role: .medium,
                        sizePt: 13.0,
                        maxWidthPt: nameMaxW
                    )
                    ctx.drawLine(
                        fittedName,
                        x: leftX + 14,
                        y: y + 9,
                        role: .medium,
                        sizePt: 13.0,
                        color: pal.textPrimary,
                        opacity: alpha * 0.96,
                        clipPx: slotClip
                    )

                    let trimmedTitle = win.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    let subtitleStr: String
                    if !trimmedTitle.isEmpty && trimmedTitle.caseInsensitiveCompare(win.appName) != .orderedSame {
                        subtitleStr = trimmedTitle
                    } else if !win.bundleID.isEmpty {
                        subtitleStr = win.bundleID
                    } else {
                        subtitleStr = "Window \(win.windowID)"
                    }
                    let subMaxW = CGFloat(max(40, contentW - 28))
                    let fittedSub = atlas.truncateSingleLine(
                        text: subtitleStr,
                        role: .regular,
                        sizePt: 11.5,
                        maxWidthPt: subMaxW
                    )
                    ctx.drawLine(
                        fittedSub,
                        x: leftX + 14,
                        y: y + 29,
                        role: .regular,
                        sizePt: 11.5,
                        color: pal.textMuted,
                        opacity: alpha * 0.84,
                        clipPx: slotClip
                    )

                    appendHit(rowRect, action: .selectAppWindow(win.windowID))
                }
                cursorY += rowH + rowGap
            }
        }

        // Tighten ContentBlurLayer to hug the exact drawn picker content height
        if let idx = blurInstanceIndex, idx < ctx.layerUI[ctx.activeLayer.rawValue].count {
            let blurTop = ay + max(0, topOffset - 4 - scrollVP.scrollOffset)
            let blurBottom = min(ay + ah - 12, ay + cursorY + 6 - scrollVP.scrollOffset)
            let visibleContentH = max(60, blurBottom - blurTop)
            ctx.layerUI[ctx.activeLayer.rawValue][idx].rect.y = blurTop * scale
            ctx.layerUI[ctx.activeLayer.rawValue][idx].rect.w = visibleContentH * scale
        }

        scrollVP.contentHeight = cursorY + 20
        return Double(scrollVP.maxOffset)
    }
}
