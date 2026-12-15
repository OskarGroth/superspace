import Foundation
import CoreGraphics
import simd

/// Stateless Gestalt open-canvas Live macOS App Picker & Screen Recording Permission View.
/// Rendered inside the `.appWindow` companion slot ONLY when `appWindowProvider?.latestTexture == nil`
/// (permission prompt, connecting status, or window picker list). Strictly AppKit-free.
public enum AppWindowSlotView {
    /// Layout result returned by `renderCapturedWindowRibbon` for callers and deterministic tests.
    public struct CapturedWindowRibbonResult: Equatable, Sendable {
        public let endX: Float
        public let renderedLabels: [String]
        public let renderedGrantBadge: String?

        public init(endX: Float, renderedLabels: [String], renderedGrantBadge: String?) {
            self.endX = endX
            self.renderedLabels = renderedLabels
            self.renderedGrantBadge = renderedGrantBadge
        }
    }

    /// Renders the `.appWindow` Stage slot hover top ribbon (`Switch · Focus · Snap to Chat` plus
    /// quiet borderless `Let Ari help` when inactive or `<Posture> <N>m` badge + `Stop` when active).
    /// Full Dark Obsidian + Light Opal parity (`borderWidth: 0`, sentence case, zero keycap badges).
    @discardableResult
    public static func renderCapturedWindowRibbon(
        ctx: RenderContext,
        state: WorkspaceState,
        startX: Float,
        maxX: Float,
        textY: Float,
        hitH: Float,
        easeAlpha: Float,
        canHit: Bool,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) -> CapturedWindowRibbonResult {
        guard let captured = state.capturedAppWindow else {
            return CapturedWindowRibbonResult(endX: startX, renderedLabels: [], renderedGrantBadge: nil)
        }
        let pal = ctx.pal
        let atlas = ctx.atlas
        let light = pal.light
        let quietTextCol = mixColor(
            SIMD4<Float>(0.90, 0.91, 0.94, 1.0),
            SIMD4<Float>(0.10, 0.11, 0.13, 1.0),
            light
        )
        let activeTextCol = mixColor(
            SIMD4<Float>(0.98, 0.99, 1.00, 1.0),
            SIMD4<Float>(0.05, 0.06, 0.08, 1.0),
            light
        )
        let quietPillFill = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.10),
            SIMD4<Float>(0.07, 0.08, 0.10, 0.08),
            light
        )
        let badgePillFill = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.08),
            SIMD4<Float>(0.07, 0.08, 0.10, 0.065),
            light
        )

        var lx = startX
        var labels: [String] = []
        var renderedBadge: String? = nil
        let rowMidY = textY + 7.5
        let pillH: Float = 22.0
        let pillY = rowMidY - pillH * 0.5

        let baseActions: [(label: String, action: HitAction)] = [
            ("Switch", .clearSelectedAppWindow),
            ("Focus", .focusCapturedApp),
            ("Snap to Chat", .snapCapturedAppWindowToChat)
        ]
        for item in baseActions {
            let aw = Float(atlas.measureWidth(text: item.label, role: .medium, sizePt: 12.0))
            if lx + aw > maxX { break }
            ctx.drawLine(
                item.label,
                x: lx, y: textY,
                role: .medium, sizePt: 12.0,
                color: quietTextCol,
                opacity: easeAlpha * 0.78
            )
            if canHit {
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(lx - 8), y: 0, width: CGFloat(aw + 16), height: CGFloat(hitH)),
                    action: item.action,
                    accessibilityLabel: item.label,
                    region: .topBar
                ))
            }
            labels.append(item.label)
            lx += aw + 18
        }

        if state.desktopControlActive {
            if let badge = state.formattedDesktopGrantBadge(nowMs: nowMs) {
                let badgeTextW = Float(atlas.measureWidth(text: badge, role: .medium, sizePt: 11.2))
                let badgeW = badgeTextW + 18.0
                if lx + badgeW <= maxX {
                    ctx.addSolidRect(
                        x: lx, y: pillY, w: badgeW, h: pillH,
                        radius: pillH * 0.5, fill: badgePillFill,
                        border: .zero, borderWidth: 0,
                        opacity: easeAlpha
                    )
                    ctx.drawLine(
                        badge,
                        x: lx + 9.0, y: pillY + 4.2,
                        role: .medium, sizePt: 11.2,
                        color: activeTextCol,
                        opacity: easeAlpha * 0.90
                    )
                    renderedBadge = badge
                    labels.append(badge)
                    lx += badgeW + 12
                }
            }

            let stopLabel = "Stop"
            let stopW = Float(atlas.measureWidth(text: stopLabel, role: .semibold, sizePt: 12.0))
            if lx + stopW <= maxX {
                ctx.drawLine(
                    stopLabel,
                    x: lx, y: textY,
                    role: .semibold, sizePt: 12.0,
                    color: pal.badRose,
                    opacity: easeAlpha * 0.94
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(lx - 8), y: 0, width: CGFloat(stopW + 16), height: CGFloat(hitH)),
                        action: .revokeDesktopControl,
                        accessibilityLabel: "Stop and revoke desktop control",
                        region: .topBar
                    ))
                }
                labels.append(stopLabel)
                lx += stopW + 18
            }
        } else if let sid = state.activeSessionId, !sid.isEmpty {
            let grantLabel = "Let Ari help"
            let grantTextW = Float(atlas.measureWidth(text: grantLabel, role: .medium, sizePt: 11.2))
            let grantW = grantTextW + 18.0
            if lx + grantW <= maxX {
                ctx.addSolidRect(
                    x: lx, y: pillY, w: grantW, h: pillH,
                    radius: pillH * 0.5, fill: quietPillFill,
                    border: .zero, borderWidth: 0,
                    opacity: easeAlpha
                )
                ctx.drawLine(
                    grantLabel,
                    x: lx + 9.0, y: pillY + 4.2,
                    role: .medium, sizePt: 11.2,
                    color: activeTextCol,
                    opacity: easeAlpha * 0.92
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(lx - 4), y: 0, width: CGFloat(grantW + 8), height: CGFloat(hitH)),
                        action: .grantCapturedAppWindow,
                        accessibilityLabel: "Let Ari help in \(captured.appName)",
                        region: .topBar
                    ))
                }
                labels.append(grantLabel)
                lx += grantW + 14
            }
        }

        return CapturedWindowRibbonResult(
            endX: lx,
            renderedLabels: labels,
            renderedGrantBadge: renderedBadge
        )
    }
    /// Filters open macOS windows case-insensitively across app name, window title, and bundle ID.
    public static func filteredWindows(
        from windows: [CapturedAppWindowInfo],
        query: String
    ) -> [CapturedAppWindowInfo] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return windows }
        return windows.filter { win in
            win.appName.localizedCaseInsensitiveContains(trimmed)
                || win.windowTitle.localizedCaseInsensitiveContains(trimmed)
                || win.bundleID.localizedCaseInsensitiveContains(trimmed)
        }
    }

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
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, region: .slot))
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
            ctx.addCloudRegion(x: leftX - 16, y: startY - 16, w: blockW + 32, h: totalH + 32, radius: 28, opacity: alpha)

            var y = startY
            ctx.addAXStaticText(id: "appwin:perm-title", region: .slot, text: titleText, rectPt: CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(blockW), height: CGFloat(titleH)), isHeading: true)
            ctx.addAXStaticText(id: "appwin:perm-body", region: .slot, text: bodyText, rectPt: CGRect(x: CGFloat(leftX), y: CGFloat(startY + titleH + 10), width: CGFloat(blockW), height: CGFloat(bodyH)))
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

            var y = startY
            ctx.addAXStaticText(
                id: "appwin:connecting",
                region: .slot,
                text: subtitleText.map { "\(statusLine) — \($0)" } ?? statusLine,
                rectPt: CGRect(x: CGFloat(centerX - blockW * 0.5), y: CGFloat(startY), width: CGFloat(blockW), height: CGFloat(statusH + subH))
            )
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
            if state.capturedAppWindow != nil {
                let snapLabel = "Snap to Chat"
                let snapW = max(108, Float(atlas.measureWidth(text: snapLabel, role: .medium, sizePt: 12)) + 26)
                let totalBtnsW = switchW + 8 + snapW
                if totalBtnsW <= blockW {
                    let bxStart = centerX - totalBtnsW * 0.5
                    let switchRect = UIPrimitives.drawQuietButton(
                        ctx: ctx,
                        label: switchLabel,
                        x: bxStart,
                        y: y,
                        w: switchW,
                        h: btnH,
                        tone: .neutral,
                        clipPx: slotClip
                    )
                    appendHit(switchRect, action: .clearSelectedAppWindow)
                    let snapRect = UIPrimitives.drawQuietButton(
                        ctx: ctx,
                        label: snapLabel,
                        x: bxStart + switchW + 8,
                        y: y,
                        w: snapW,
                        h: btnH,
                        tone: .neutral,
                        clipPx: slotClip
                    )
                    appendHit(snapRect, action: .snapCapturedAppWindowToChat)
                } else {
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
                    let snapRect = UIPrimitives.drawQuietButton(
                        ctx: ctx,
                        label: snapLabel,
                        x: centerX - snapW * 0.5,
                        y: y + btnH + 8,
                        w: snapW,
                        h: btnH,
                        tone: .neutral,
                        clipPx: slotClip
                    )
                    appendHit(snapRect, action: .snapCapturedAppWindowToChat)
                }
            } else {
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
            }
            return 0
        }

        // MARK: State 3 — Searchable Grouped Live macOS App Picker (Open-Canvas Gestalt List)
        let contentW = min(max(200, aw - 44), 560)
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = 16

        // Pinned header + recessed search filter well so scrolling rows NEVER bleed over search controls
        let headerY = ay + topOffset
        let refreshLabel = "Refresh"
        let refreshW = max(68, Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 12)) + 22)
        let refreshH: Float = 28
        let refreshX = leftX + contentW - refreshW
        let refreshY = headerY + 2

        let stopLabel = "Stop"
        let stopW: Float = state.desktopControlActive
            ? max(58, Float(atlas.measureWidth(text: stopLabel, role: .semibold, sizePt: 12)) + 20)
            : 0
        let stopX = refreshX - (stopW > 0 ? (stopW + 8) : 0)
        let grantBadgeText = state.desktopControlActive ? state.formattedDesktopGrantBadge() : nil
        let grantBadgeW: Float = grantBadgeText.map {
            Float(atlas.measureWidth(text: $0, role: .medium, sizePt: 11.2)) + 18
        } ?? 0
        let grantBadgeX = (stopW > 0 ? stopX : refreshX) - (grantBadgeW > 0 ? (grantBadgeW + 8) : 0)
        let rightControlsLeft = (grantBadgeW > 0) ? grantBadgeX : (stopW > 0 ? stopX : refreshX)
        let titleMaxW = CGFloat(max(60, rightControlsLeft - leftX - 12))
        ctx.addCloudRegion(x: leftX - 10, y: headerY - 6, w: contentW + 20, h: max(84, ah - (headerY - ay) - 10), radius: 28, opacity: alpha)

        ctx.drawLine(
            atlas.truncateSingleLine(text: "Live macOS Apps", role: .semibold, sizePt: 17, maxWidthPt: titleMaxW),
            x: leftX,
            y: headerY + 4,
            role: .semibold,
            sizePt: 17,
            color: pal.textPrimary,
            opacity: alpha,
            clipPx: slotClip
        )
        ctx.addAXStaticText(
            id: "appwin:title",
            region: .slot,
            text: "Live macOS Apps",
            rectPt: CGRect(x: CGFloat(leftX), y: CGFloat(headerY), width: titleMaxW, height: 26),
            isHeading: true
        )

        if let badge = grantBadgeText, grantBadgeW > 0, grantBadgeX > leftX + 100 {
            let badgeFill = mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.08),
                SIMD4<Float>(0.07, 0.08, 0.10, 0.065),
                pal.light
            )
            let badgeY = refreshY + (refreshH - 22) * 0.5
            ctx.addSolidRect(
                x: grantBadgeX, y: badgeY, w: grantBadgeW, h: 22,
                radius: 11, fill: badgeFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: slotClip
            )
            ctx.drawLine(
                badge,
                x: grantBadgeX + 9, y: badgeY + 4.2,
                role: .medium, sizePt: 11.2,
                color: pal.textPrimary, opacity: alpha * 0.90,
                clipPx: slotClip
            )
        }

        if state.desktopControlActive && stopW > 0 {
            let stopRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: stopLabel,
                x: stopX,
                y: refreshY,
                w: stopW,
                h: refreshH,
                tone: .danger,
                clipPx: slotClip
            )
            appendHit(stopRect, action: .revokeDesktopControl)
        }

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

        // Quiet recessed search filter well (`Filter windows…`)
        let searchY = headerY + 40
        let searchH: Float = 32
        let searchRect = CGRect(x: CGFloat(leftX), y: CGFloat(searchY), width: CGFloat(contentW), height: CGFloat(searchH))
        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: leftX,
            y: searchY,
            w: contentW,
            h: searchH,
            focused: state.appWindowFilterFocused,
            radius: 10,
            clipPx: slotClip
        )

        let query = state.appWindowFilterQuery
        let hasQuery = !query.isEmpty
        let clearBtnW: Float = hasQuery ? 24 : 0
        let searchTextX = leftX + 12
        let searchTextW = max(40, contentW - 24 - clearBtnW - (hasQuery ? 6 : 0))
        let searchTextRect = CGRect(
            x: CGFloat(searchTextX),
            y: CGFloat(searchY + 5),
            width: CGFloat(searchTextW),
            height: CGFloat(max(16, searchH - 10))
        )
        let filterRender = TextEditorRenderer.renderSingleLine(
            ctx: ctx,
            editor: state.appWindowFilterEditor,
            textRectPt: searchTextRect,
            placeholder: "Filter windows…",
            placeholderColor: pal.textMuted,
            placeholderOpacity: alpha * 0.78,
            textColor: pal.textPrimary,
            textOpacity: alpha * 0.96,
            focused: state.appWindowFilterFocused,
            caretBlinkVisible: state.caretBlinkVisible,
            role: .regular,
            fontSizePt: 12.2,
            outerClipPx: slotClip
        )
        ctx.secondaryTextFields.append(RenderedSecondaryTextField(
            id: .appWindowFilter,
            kind: .search,
            title: "Filter Open Windows",
            placeholder: "Filter windows…",
            frameRectPt: searchRect,
            textRectPt: searchTextRect,
            caretRectPt: filterRender.caretRectPt,
            role: .regular,
            fontSizePt: 12.2,
            lineHeightPt: 16.0,
            isMultiline: false,
            scrollX: filterRender.clampedScrollX,
            scrollY: 0
        ))
        appendHit(searchRect, action: .focusAppWindowFilter)

        if hasQuery {
            let clearX = leftX + contentW - clearBtnW - 6
            let clearY = searchY + (searchH - 22) * 0.5
            let clearRect = CGRect(x: CGFloat(clearX), y: CGFloat(clearY), width: CGFloat(clearBtnW), height: 22)
            let clearBg = mixColor(SIMD4<Float>(1, 1, 1, 0.08), SIMD4<Float>(0.07, 0.07, 0.08, 0.07), pal.light)
            ctx.addSolidRect(
                x: clearX, y: clearY, w: clearBtnW, h: 22,
                radius: 11, fill: clearBg, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: slotClip
            )
            let xGlyphW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 12.5))
            ctx.drawLine(
                "×",
                x: clearX + (clearBtnW - xGlyphW) * 0.5,
                y: clearY + 3,
                role: .medium,
                sizePt: 12.5,
                color: pal.textMuted,
                opacity: alpha * 0.92,
                clipPx: slotClip
            )
            appendHit(clearRect, action: .clearAppWindowFilter)
        }

        // Whisper hairline below search well
        let dividerY = searchY + searchH + 10
        ctx.addSolidRect(
            x: leftX,
            y: dividerY,
            w: contentW,
            h: 0.75,
            radius: 0,
            fill: pal.hairlineColor,
            opacity: alpha * 0.55,
            clipPx: slotClip
        )

        // Scrollable list viewport strictly below the pinned header & search well
        let listTop = dividerY + 10
        let listH = max(48, (ay + ah) - listTop - 8)
        let listVisibleRectPt = CGRect(
            x: CGFloat(ax),
            y: CGFloat(listTop),
            width: CGFloat(aw),
            height: CGFloat(listH)
        ).intersection(visibleRectPt)
        let listClip = SIMD4<Float>(ax * scale, listTop * scale, aw * scale, listH * scale)

        func appendListHit(_ rect: CGRect, action: HitAction) {
            guard alpha > 0.25 else { return }
            let clipped = rect.intersection(listVisibleRectPt)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action))
        }

        var scrollVP = FlexLayout.ScrollViewport(
            contentHeight: 0,
            viewportHeight: listH,
            scrollOffset: max(0, state.appWindowScrollY)
        )

        func drawListY(_ cy: Float) -> Float {
            listTop + cy - scrollVP.scrollOffset
        }

        let filtered = Self.filteredWindows(from: state.availableAppWindows, query: query)
        var cursorY: Float = 2

        if filtered.isEmpty {
            let emptyText = state.availableAppWindows.isEmpty
                ? "No capturable app windows found — open an app and tap Refresh"
                : "No open windows match “\(query)”"
            let emptyLines = atlas.wrapLines(text: emptyText, role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(contentW), maxLines: 3)
            let emptyH = Float(max(1, emptyLines.count)) * 18.0 + 12
            if scrollVP.isVisible(y: cursorY, height: emptyH) {
                var ey = drawListY(cursorY) + 6
                for line in emptyLines {
                    ctx.drawLine(
                        line,
                        x: leftX,
                        y: ey,
                        role: .regular,
                        sizePt: 12.5,
                        color: pal.textMuted,
                        opacity: alpha * 0.86,
                        clipPx: listClip
                    )
                    ey += 18.0
                }
            }
            cursorY += emptyH + 8
        } else {
            let countLabel = filtered.count == 1 ? "1 open window" : "\(filtered.count) open windows"
            if scrollVP.isVisible(y: cursorY, height: 18) {
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: countLabel,
                    x: leftX + 2,
                    y: drawListY(cursorY),
                    opacity: alpha,
                    clipPx: listClip
                )
            }
            cursorY += 20

            let rowH: Float = 54
            let groupH = Float(filtered.count) * rowH
            let groupTopY = drawListY(cursorY)

            UIPrimitives.drawSettingsGroup(
                ctx: ctx,
                x: leftX,
                y: groupTopY,
                w: contentW,
                h: groupH,
                radius: 12,
                opacity: alpha,
                clipPx: listClip
            )

            for (idx, win) in filtered.enumerated() {
                let rowCursorY = cursorY + Float(idx) * rowH
                if scrollVP.isVisible(y: rowCursorY, height: rowH) {
                    let y = drawListY(rowCursorY)
                    let rowRect = CGRect(x: CGFloat(leftX), y: CGFloat(y), width: CGFloat(contentW), height: CGFloat(rowH))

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
                        clipPx: listClip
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
                        clipPx: listClip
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
                        clipPx: listClip
                    )

                    appendListHit(rowRect, action: .selectAppWindow(win.windowID))
                }
                if idx + 1 < filtered.count {
                    let divY = drawListY(rowCursorY + rowH - 0.5)
                    if divY >= listTop && divY <= listTop + listH {
                        UIPrimitives.drawSettingsRowDivider(
                            ctx: ctx,
                            x: leftX,
                            y: divY,
                            w: contentW,
                            insetX: 14,
                            opacity: alpha,
                            clipPx: listClip
                        )
                    }
                }
            }
            cursorY += groupH + 12
        }

        scrollVP.contentHeight = cursorY + 12
        return Double(scrollVP.maxOffset)
    }
}
