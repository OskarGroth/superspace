import Foundation
import CoreGraphics
import simd

/// Pure-Metal, AppKit-free ADHD-Calm **Tasks** Surface (`Now` · `Milestones`).
///
/// Enforces Superspace's Design Philosophy & Strict 1-Dot Semantic Color Budget:
/// - ONE single calm borderless typographic header line: `Now` / `Milestones` (1.5pt underline on active tab,
///   zero pill boxes, zero stacked toolbars, zero persistent `Brief` button, zero white `Show done` switch)
/// - Right side: `+` (plus borderless `All repos ▾` ONLY on `Milestones` when `> 1` distinct active repo,
///   and desktop `×`) — 3 controls total on iPhone `Now` (>190pt pure calm void!)
/// - On-demand Quick Capture drawer hidden by default; unfolded via `+` or `C`, tucked away on submit or `Esc`
/// - `Now`: ephemeral dismissible 1-line away-recap `Brief` whisper + flat priority-ordered human-actionable list
///   (zero headers when `<= 7` items; excludes raw milestones & `isDownstreamBlockedOnly` tasks) + collapsed
///   `N running quietly ▸` monochrome footer
/// - `Milestones`: active milestones at top level with nested tasks, auto-collapsed quiet milestones, `Other tasks`,
///   and quiet bottom `Completed · N ▸` on-demand disclosure.
public enum FlowSurfaceView {
    /// Computes canonical Brief whisper summary + digest signature for the ephemeral 1-line away-recap atop `Now`.
    public static func briefWhisperSummary(in snapshot: FlowSnapshotModel) -> (signature: String, summary: String)? {
        guard let digest = snapshot.digest else { return nil }
        let briefItems = digest.workBriefItems
        let highlights = Array(digest.highlights.prefix(3))
        guard !briefItems.isEmpty || !highlights.isEmpty else { return nil }

        let sig: String
        if !briefItems.isEmpty {
            sig = briefItems.map { "\($0.workId):\($0.derivedState)" }.joined(separator: "|")
        } else {
            sig = highlights.map { "\($0.id):\($0.kind)" }.joined(separator: "|")
        }

        var parts: [String] = []
        let readyCount = digest.reviewWorkCount ?? briefItems.filter { $0.derivedState == "review" || $0.status == "review" }.count
        let blockedCount = digest.blockedWorkCount ?? briefItems.filter { $0.derivedState == "blocked" || $0.status == "blocked" }.count
        if readyCount > 0 {
            parts.append("\(readyCount) ready to land")
        }
        if blockedCount > 0 {
            parts.append(blockedCount == 1 ? "1 blocked" : "\(blockedCount) blocked")
        }
        if parts.isEmpty {
            if let top = briefItems.first {
                let extra = briefItems.count - 1
                parts.append(extra > 0 ? "\(top.label) (+\(extra) more)" : top.label)
            } else if let hl = highlights.first {
                parts.append(hl.title.isEmpty ? "Activity while you were away" : hl.title)
            }
        }
        let joined = parts.joined(separator: " · ")
        return (signature: sig, summary: "\(joined) · Read brief ›")
    }

    /// Computes calm, truthful Focus empty-state copy (`"No decisions waiting"`) plus an optional
    /// quiet clickable Work link when Work has ready-to-review or stuck items waiting (kept for legacy unit tests).
    public static func focusEmptyStateCopy(
        in snapshot: FlowSnapshotModel,
        state: WorkspaceState
    ) -> (headline: String, workLink: String?) {
        let headline: String = {
            if snapshot.workingCount > 0 {
                let noun = snapshot.workingCount == 1 ? "agent" : "agents"
                return "No decisions waiting — \(snapshot.workingCount) \(noun) working quietly"
            }
            return "No decisions waiting"
        }()

        let refNowMs: Double? = snapshot.generatedAt > 0 ? snapshot.generatedAt : nil
        let items = state.effectiveWorkItems(in: snapshot)
        var readyCount = 0
        var stuckCount = 0
        for item in items {
            if WorkspaceState.isTerminalWorkItem(item) || item.archivedAt != nil { continue }
            if WorkspaceState.effectiveIsNeedsYou(item) { continue }
            if WorkspaceState.effectiveIsStuck(item, referenceNowMs: refNowMs) {
                stuckCount += 1
                continue
            }
            let ds = item.derivedState.lowercased()
            if !item.working && ds != "working" && (ds == "review" || item.hasUnlandedWorktree == true || item.verified == true) {
                readyCount += 1
            }
        }
        var parts: [String] = []
        if readyCount > 0 {
            parts.append("\(readyCount) ready to review")
        }
        if stuckCount > 0 {
            parts.append("\(stuckCount) stuck")
        }
        let workLink = parts.isEmpty ? nil : "\(parts.joined(separator: " · ")) in Work →"
        return (headline, workLink)
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        safeTopInset: Float = 0,
        alpha: Float,
        isCompactPhone: Bool = false
    ) -> Double {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let fx = Float(rectPt.minX)
        let fy = Float(rectPt.minY)
        let fw = Float(rectPt.width)
        let fh = Float(rectPt.height)
        let clip = SIMD4<Float>(fx * scale, fy * scale, fw * scale, fh * scale)

        // Subtle fullscreen wash only while morphing into Fullscreen Sky
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.88
            let washBg = mixColor(
                SIMD4<Float>(0.032, 0.040, 0.066, 1.0),
                SIMD4<Float>(0.962, 0.974, 0.992, 1.0),
                pal.light
            )
            ctx.addSolidRect(x: fx, y: fy, w: fw, h: fh, radius: 0, fill: washBg, opacity: washAlpha)
        }

        let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
        let isNarrowSlot = fw < 500
        let maxStageW: Float = (state.flowDisplayMode == .overview || state.flowDisplayMode == .routines) ? 760 : 700
        let contentW = min(max(200, fw - (isNarrowSlot ? 28 : 48)), maxStageW)
        let leftX = fx + (fw - contentW) * 0.5
        let isRoutinesActive = (state.flowDisplayMode == .routines)
        let isInDetail = !isRoutinesActive && (state.activeWorkDetailId != nil || state.activeNowTriageFlowItemId != nil)
        let isCompactDetail = isCompactPhone && isInDetail
        let topOffset: Float = (isFullscreenSlot && expClamped > 0.4)
            ? (16 + safeTopInset)
            : (isCompactPhone ? 2 : 14)
        let cloudOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
        ctx.addCloudRegion(x: leftX - 10, y: fy + topOffset - 4, w: contentW + 20, h: max(84, fh - topOffset - 12), radius: 28, opacity: cloudOpacity)

        let headerH: Float = isCompactDetail ? 0 : (isTouch ? 44 : 38)
        let headerY = fy + topOffset
        let canHit = (alpha > 0.5)

        // ONE Single Calm Borderless Typographic Header Row:
        // Left: `Now`   `Milestones`   `Routines` (1.5pt bottom hairline underline on active tab, ZERO grey box!)
        // Right: [All repos ▾ ONLY on Milestones when >1 repo]  [+]  [× desktop only]
        if !isCompactDetail {
            let tabFontPt: CGFloat = isCompactPhone ? 15.0 : 15.0
            let isNowActive = (state.flowDisplayMode == .focus)
            let isMilestonesActive = (state.flowDisplayMode == .overview)
            let nowLabel = "Now"
            let mileLabel = "Milestones"
            let routLabel = "Routines"
            let nowRole: FontRole = isNowActive ? .semibold : .medium
            let mileRole: FontRole = isMilestonesActive ? .semibold : .medium
            let routRole: FontRole = isRoutinesActive ? .semibold : .medium
            let nowW = Float(atlas.measureWidth(text: nowLabel, role: nowRole, sizePt: tabFontPt))
            let mileW = Float(atlas.measureWidth(text: mileLabel, role: mileRole, sizePt: tabFontPt))
            let routW = Float(atlas.measureWidth(text: routLabel, role: routRole, sizePt: tabFontPt))
            let tabGap: Float = isCompactPhone ? 18 : 20
            let nowX = leftX + 2
            let mileX = nowX + nowW + tabGap
            let routX = mileX + mileW + tabGap
            let tabTextY = headerY + (headerH - Float(tabFontPt) * 1.2) * 0.5 - 1.0
            let underlineY = tabTextY + Float(tabFontPt) * 1.2 + 3.5

            let nowHitRect = CGRect(
                x: CGFloat(nowX - 6),
                y: CGFloat(headerY),
                width: CGFloat(max(44, nowW + 12)),
                height: CGFloat(max(44, headerH))
            )
            let mileHitRect = CGRect(
                x: CGFloat(mileX - 6),
                y: CGFloat(headerY),
                width: CGFloat(max(44, mileW + 12)),
                height: CGFloat(max(44, headerH))
            )
            let routDotReserve: Float = state.hasQuietRoutinesDot ? 10 : 0
            let routHitRect = CGRect(
                x: CGFloat(routX - 6),
                y: CGFloat(headerY),
                width: CGFloat(max(44, routW + routDotReserve + 12)),
                height: CGFloat(max(44, headerH))
            )
            let nowHovered = !isCompactPhone && !isNowActive && (state.hoverPointPt.map { nowHitRect.contains($0) } ?? false)
            let mileHovered = !isCompactPhone && !isMilestonesActive && (state.hoverPointPt.map { mileHitRect.contains($0) } ?? false)
            let routHovered = !isCompactPhone && !isRoutinesActive && (state.hoverPointPt.map { routHitRect.contains($0) } ?? false)

            ctx.drawLine(
                nowLabel,
                x: nowX, y: tabTextY,
                role: nowRole, sizePt: tabFontPt,
                color: (isNowActive || nowHovered) ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: isNowActive ? alpha : (nowHovered ? alpha * 0.88 : alpha * 0.86),
                clipPx: clip
            )
            ctx.drawLine(
                mileLabel,
                x: mileX, y: tabTextY,
                role: mileRole, sizePt: tabFontPt,
                color: (isMilestonesActive || mileHovered) ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: isMilestonesActive ? alpha : (mileHovered ? alpha * 0.88 : alpha * 0.86),
                clipPx: clip
            )
            ctx.drawLine(
                routLabel,
                x: routX, y: tabTextY,
                role: routRole, sizePt: tabFontPt,
                color: (isRoutinesActive || routHovered) ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: isRoutinesActive ? alpha : (routHovered ? alpha * 0.88 : alpha * 0.86),
                clipPx: clip
            )
            // Tiny quiet dot beside `Routines` ONLY when a routine is currently running or a draft awaits approval
            if state.hasQuietRoutinesDot {
                let dotSz: Float = 5.5
                let dotColor = state.hasPendingRoutineDrafts ? pal.warnAmber : WorkSurfaceView.quietReadableInk(pal: pal)
                ctx.addSolidRect(
                    x: routX + routW + 5,
                    y: tabTextY + Float(tabFontPt) * 0.44,
                    w: dotSz,
                    h: dotSz,
                    radius: dotSz * 0.5,
                    fill: dotColor,
                    border: .zero,
                    borderWidth: 0,
                    opacity: alpha * 0.94,
                    clipPx: clip
                )
            }

            // Crisp 1.5pt bottom hairline underline strictly on the active tab (zero grey pill box!)
            let activeTabX: Float = isNowActive ? nowX : (isMilestonesActive ? mileX : routX)
            let activeTabW: Float = isNowActive ? nowW : (isMilestonesActive ? mileW : routW)
            ctx.addSolidRect(
                x: activeTabX,
                y: underlineY,
                w: activeTabW,
                h: 1.5,
                radius: 0.75,
                fill: pal.textPrimary,
                border: .zero,
                borderWidth: 0,
                opacity: alpha * 0.90,
                clipPx: clip
            )

            ctx.addAXStaticText(
                id: "tasks:heading",
                region: .slot,
                text: "Tasks",
                rectPt: CGRect(x: CGFloat(nowX), y: CGFloat(headerY), width: CGFloat(nowW + tabGap + mileW + tabGap + routW), height: CGFloat(headerH)),
                isHeading: true
            )

            if canHit {
                ctx.hitRegions.append(HitRegion(
                    rectPt: nowHitRect,
                    action: .setFlowDisplayMode(.now),
                    accessibilityLabel: "Tasks Now",
                    region: .slot,
                    semantics: .tab(selected: isNowActive, groupId: "tasks-mode")
                ))
                ctx.hitRegions.append(HitRegion(
                    rectPt: mileHitRect,
                    action: .setFlowDisplayMode(.milestones),
                    accessibilityLabel: "Tasks Milestones",
                    region: .slot,
                    semantics: .tab(selected: isMilestonesActive, groupId: "tasks-mode")
                ))
                ctx.hitRegions.append(HitRegion(
                    rectPt: routHitRect,
                    action: .setFlowDisplayMode(.routines),
                    accessibilityLabel: "Tasks Routines",
                    region: .slot,
                    semantics: .tab(selected: isRoutinesActive, groupId: "tasks-mode")
                ))
            }

            // Right side controls (right-to-left): [× desktop only]  [+]  [All repos ▾ ONLY on Milestones when >1 repo]
            var rightCursorX = leftX + contentW

            if !isCompactPhone {
                let closeSize: Float = 26
                let closeX = rightCursorX - closeSize
                let closeY = headerY + (headerH - closeSize) * 0.5
                let closeRect = CGRect(x: CGFloat(closeX), y: CGFloat(closeY), width: CGFloat(closeSize), height: CGFloat(closeSize))
                let closeHitRect = isTouch
                    ? CGRect(x: CGFloat(closeX - 9), y: CGFloat(headerY), width: 44, height: CGFloat(max(44, headerH)))
                    : closeRect
                let closeHovered = !isTouch && (state.hoverPointPt.map { closeRect.contains($0) } ?? false)
                let closeFill = mixColor(
                    SIMD4<Float>(1, 1, 1, closeHovered ? 0.10 : 0.048),
                    SIMD4<Float>(0.07, 0.07, 0.08, closeHovered ? 0.088 : 0.044),
                    pal.light
                )
                ctx.addSolidRect(
                    x: closeX, y: closeY, w: closeSize, h: closeSize,
                    radius: closeSize * 0.5, fill: closeFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clip
                )
                let closeGlyphW = Float(atlas.measureWidth(text: "×", role: .regular, sizePt: 14.5))
                ctx.drawLine(
                    "×",
                    x: closeX + (closeSize - closeGlyphW) * 0.5,
                    y: closeY + (closeSize - 17.4) * 0.5 - 0.5,
                    role: .regular, sizePt: 14.5,
                    color: closeHovered ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha * (closeHovered ? 0.96 : 0.88), clipPx: clip
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: closeHitRect,
                        action: .closeFlowSlot,
                        accessibilityLabel: "Close Tasks",
                        region: .slot
                    ))
                }
                rightCursorX = closeX - 8
            }

            // Quiet borderless `+` button (toggles Routine Composer on `Routines` when supported, or Quick Capture on `Now`/`Milestones`)
            if !isInDetail && (!isRoutinesActive || state.routinesSupported) {
                let plusBtnW: Float = isTouch ? 44 : 26
                let plusBtnH: Float = isTouch ? 44 : 26
                let plusX = rightCursorX - plusBtnW
                let plusY = headerY + (headerH - plusBtnH) * 0.5
                let plusRect = CGRect(x: CGFloat(plusX), y: CGFloat(plusY), width: CGFloat(plusBtnW), height: CGFloat(plusBtnH))
                let plusHovered = !isTouch && (state.hoverPointPt.map { plusRect.contains($0) } ?? false)
                let plusActive = isRoutinesActive ? state.routineComposer.isOpen : state.workQuickCaptureOpen
                if plusActive || plusHovered {
                    let bgSz: Float = isTouch ? 32 : 26
                    let bgX = plusX + (plusBtnW - bgSz) * 0.5
                    let bgY = plusY + (plusBtnH - bgSz) * 0.5
                    let plusFill = mixColor(
                        SIMD4<Float>(1, 1, 1, plusActive ? 0.095 : 0.055),
                        SIMD4<Float>(0.07, 0.07, 0.08, plusActive ? 0.082 : 0.048),
                        pal.light
                    )
                    ctx.addSolidRect(
                        x: bgX, y: bgY, w: bgSz, h: bgSz,
                        radius: bgSz * 0.5, fill: plusFill,
                        border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clip
                    )
                }
                // Crisp optical vector `+` matching desktop `×` stroke weight & visual size
                let plusCX = plusX + plusBtnW * 0.5
                let plusCY = plusY + plusBtnH * 0.5
                let barLen: Float = isTouch ? 12.5 : 10.5
                let barThick: Float = 1.35
                let plusColor = (plusActive || plusHovered) ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal)
                ctx.addSolidRect(
                    x: plusCX - barLen * 0.5, y: plusCY - barThick * 0.5,
                    w: barLen, h: barThick, radius: barThick * 0.5,
                    fill: plusColor, border: .zero, borderWidth: 0,
                    opacity: alpha * (plusActive || plusHovered ? 0.96 : 0.88), clipPx: clip
                )
                ctx.addSolidRect(
                    x: plusCX - barThick * 0.5, y: plusCY - barLen * 0.5,
                    w: barThick, h: barLen, radius: barThick * 0.5,
                    fill: plusColor, border: .zero, borderWidth: 0,
                    opacity: alpha * (plusActive || plusHovered ? 0.96 : 0.88), clipPx: clip
                )
                if canHit {
                    if isRoutinesActive {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: plusRect,
                            action: .routineSurfaceAction(.toggleComposerOpen),
                            accessibilityLabel: state.routineComposer.isOpen ? "Close routine composer" : "New routine",
                            region: .slot,
                            semantics: .switchToggle(isOn: state.routineComposer.isOpen)
                        ))
                    } else {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: plusRect,
                            action: .workSurfaceAction(.toggleQuickCaptureOpen),
                            accessibilityLabel: state.workQuickCaptureOpen ? "Close quick capture" : "New task or milestone",
                            region: .slot,
                            semantics: .switchToggle(isOn: state.workQuickCaptureOpen)
                        ))
                    }
                }
                rightCursorX = plusX - (isTouch ? 4 : 10)
            }

            // Quiet borderless `All repos ▾` text filter — ONLY on `Milestones` when `> 1` distinct repo has active items!
            if isMilestonesActive && !isInDetail, let snap = state.effectiveFlowSnapshot {
                let distinctRepos = state.buildMilestonesProjection(in: snap).distinctRepos
                if distinctRepos.count > 1 {
                    let activeRepoLabel: String = {
                        if let sel = state.workSelectedRepoFilter,
                           let match = distinctRepos.first(where: { $0.key == sel }) {
                            return match.label
                        }
                        return "All repos"
                    }()
                    let filterText = "\(activeRepoLabel) ▾"
                    let filterFontPt: CGFloat = isCompactPhone ? 12.6 : 12.0
                    let tabsEndX = routX + routW + routDotReserve + 14
                    let maxFilterW = max(0, rightCursorX - tabsEndX)
                    if maxFilterW >= 54 {
                        let fitFilter = atlas.truncateSingleLine(
                            text: filterText,
                            role: .medium,
                            sizePt: filterFontPt,
                            maxWidthPt: CGFloat(maxFilterW)
                        )
                        let filterW = Float(atlas.measureWidth(text: fitFilter, role: .medium, sizePt: filterFontPt))
                        let filterX = rightCursorX - filterW - 6
                        let filterH: Float = isTouch ? 44 : 28
                        let filterY = headerY + (headerH - filterH) * 0.5
                        let filterRect = CGRect(
                            x: CGFloat(filterX - 4),
                            y: CGFloat(filterY),
                            width: CGFloat(max(44, filterW + 12)),
                            height: CGFloat(filterH)
                        )
                        let filterHovered = !isCompactPhone && (state.hoverPointPt.map { filterRect.contains($0) } ?? false)
                        if filterHovered {
                            ctx.addSolidRect(
                                x: Float(filterRect.minX), y: Float(filterRect.minY),
                                w: Float(filterRect.width), h: Float(filterRect.height),
                                radius: 7, fill: WorkSurfaceView.calmRowWashFill(pal: pal, selected: false),
                                border: .zero, borderWidth: 0, opacity: alpha, clipPx: clip
                            )
                        }
                        let isFiltered = (state.workSelectedRepoFilter != nil)
                        ctx.drawLine(
                            fitFilter,
                            x: filterX + 2,
                            y: headerY + (headerH - Float(filterFontPt) * 1.2) * 0.5 - 0.5,
                            role: .medium,
                            sizePt: filterFontPt,
                            color: (isFiltered || filterHovered) ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                            opacity: alpha,
                            clipPx: clip
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: filterRect,
                                action: .workSurfaceAction(.cycleMilestonesRepoFilter),
                                accessibilityLabel: "Filter repository: \(activeRepoLabel)",
                                region: .slot
                            ))
                        }
                    }
                }
            }
        }

        let headerGap: Float = isCompactDetail ? 0 : (isCompactPhone ? 6 : 10)
        let bodyTopY = headerY + headerH + headerGap
        let bodyH = max(60, fh - (topOffset + headerH + headerGap))
        let bodyClip = SIMD4<Float>(fx * scale, bodyTopY * scale, fw * scale, bodyH * scale)
        let bodyViewportRect = CGRect(x: CGFloat(fx), y: CGFloat(bodyTopY), width: CGFloat(fw), height: CGFloat(bodyH))

        func appendBodyHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics? = nil) {
            guard canHit else { return }
            let clipped = rect.intersection(bodyViewportRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            let resolvedSemantics: ControlSemantics = semantics ?? {
                switch action {
                case .toggleFlowShowSnoozed:
                    return .switchToggle(isOn: state.flowShowSnoozed)
                default:
                    return .button
                }
            }()
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: resolvedSemantics))
        }

        var scrollVP = ScrollViewport(
            contentHeight: 0,
            viewportHeight: bodyH,
            scrollOffset: Float(isRoutinesActive ? state.routinesScrollY : state.flowScrollY)
        )
        var cursorY: Float = isCompactPhone ? 2 : 6
        func drawY(_ cy: Float) -> Float { bodyTopY + cy - scrollVP.scrollOffset }

        // 3rd Quiet Tab: `Routines` (independent of `/api/flow` so it renders immediately from `/api/routines`!)
        if isRoutinesActive {
            state.workQuickCaptureFrameY = nil
            cursorY = RoutinesSurfaceView.render(
                ctx: ctx,
                state: state,
                x: leftX,
                bodyTopY: bodyTopY,
                bodyH: bodyH,
                width: contentW,
                scrollOffset: scrollVP.scrollOffset,
                startCursorY: cursorY,
                alpha: alpha,
                clipPx: bodyClip,
                hitClipRect: bodyViewportRect,
                canHit: canHit,
                isCompactPhone: isCompactPhone
            )
            let bottomScrollPad: Float = isCompactPhone
                ? max(108, state.safeArea.bottom + 76)
                : 48
            scrollVP.contentHeight = cursorY + bottomScrollPad
            if scrollVP.maxOffset > 2 {
                let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.routinesScrollActivityTime) * alpha
                UIPrimitives.drawOverlayScrollbar(
                    ctx: ctx,
                    viewportX: fx,
                    viewportY: bodyTopY,
                    viewportW: fw,
                    viewportH: bodyH,
                    maxScroll: scrollVP.maxOffset,
                    scrollFraction: scrollVP.scrollOffset / max(1, scrollVP.maxOffset),
                    activityAlpha: sbAlpha,
                    clipPx: bodyClip
                )
            }
            return Double(scrollVP.maxOffset)
        }

        // On-demand Quick Capture drawer directly below the calm header (hidden by default; revealed via `+` or `C`!)
        if state.workQuickCaptureOpen && !isInDetail {
            let qcStartY = cursorY
            let qcH = WorkSurfaceView.renderQuickCaptureDrawer(
                ctx: ctx,
                state: state,
                snapshot: state.effectiveFlowSnapshot,
                x: leftX,
                y: drawY(cursorY),
                width: contentW,
                alpha: alpha,
                clipPx: bodyClip,
                hitClipRect: bodyViewportRect,
                canHit: canHit,
                isCompactPhone: isCompactPhone
            )
            state.workQuickCaptureFrameY = (minY: qcStartY, maxY: qcStartY + qcH)
            cursorY += qcH + 14
        } else {
            state.workQuickCaptureFrameY = nil
        }

        guard let snapshot = state.effectiveFlowSnapshot else {
            // Never claim "All clear" before the first FlowSnapshot arrives — show a calm loading/disconnected state!
            let emptyY = drawY(max(cursorY + 32, (bodyH - 54) * 0.36))
            let msg = state.connected ? "Loading tasks…" : "Not connected"
            let msgW = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 14.5))
            ctx.drawLine(
                msg,
                x: leftX + max(0, (contentW - msgW) * 0.5),
                y: emptyY,
                role: .medium, sizePt: 14.5,
                color: state.connected ? WorkSurfaceView.quietReadableInk(pal: pal) : pal.textPrimary,
                opacity: alpha * 0.92, clipPx: bodyClip
            )
            if !state.connected {
                let sub = "Connect to your host to see live tasks."
                let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12.4, maxWidthPt: CGFloat(contentW))
                let subW = Float(atlas.measureWidth(text: fitSub, role: .regular, sizePt: 12.4))
                ctx.drawLine(
                    fitSub,
                    x: leftX + max(0, (contentW - subW) * 0.5),
                    y: emptyY + 26,
                    role: .regular, sizePt: 12.4,
                    color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: bodyClip
                )
            }
            return 0
        }

        // Full-canvas Proof-First WorkDetailView (works identically whether opened from `Now` or `Milestones`!)
        if let detailId = state.activeWorkDetailId,
           let detailItem = state.findWorkItem(id: detailId, in: snapshot) {
            cursorY = WorkDetailView.render(
                ctx: ctx,
                state: state,
                item: detailItem,
                x: leftX,
                bodyTopY: bodyTopY,
                width: contentW,
                scrollOffset: scrollVP.scrollOffset,
                startCursorY: cursorY,
                alpha: alpha,
                clipPx: bodyClip,
                hitClipRect: bodyViewportRect,
                canHit: canHit,
                isCompactPhone: isCompactPhone
            )
        } else {
            switch state.flowDisplayMode {
            case .focus:
                cursorY = renderNowSurface(
                    ctx: ctx,
                    state: state,
                    snapshot: snapshot,
                    x: leftX,
                    bodyTopY: bodyTopY,
                    bodyH: bodyH,
                    width: contentW,
                    scrollOffset: scrollVP.scrollOffset,
                    startCursorY: cursorY,
                    alpha: alpha,
                    clipPx: bodyClip,
                    hitClipRect: bodyViewportRect,
                    canHit: canHit,
                    isCompactPhone: isCompactPhone
                )

            case .overview:
                if state.shouldRenderWorkSurface(in: snapshot) {
                    cursorY = WorkSurfaceView.render(
                        ctx: ctx,
                        state: state,
                        snapshot: snapshot,
                        x: leftX,
                        bodyTopY: bodyTopY,
                        bodyH: bodyH,
                        width: contentW,
                        scrollOffset: scrollVP.scrollOffset,
                        startCursorY: cursorY,
                        alpha: alpha,
                        clipPx: bodyClip,
                        hitClipRect: bodyViewportRect,
                        canHit: canHit,
                        isCompactPhone: isCompactPhone
                    )
                    break
                }

                // Legacy stream fallback when a snapshot contains only legacy streams/goals and zero workItems
                let visibleGoalItems = snapshot.decisions.filter { $0.kind == .goal }
                let visibleStreams = snapshot.streams
                let visibleOutcomes = snapshot.outcomes

                let needsYou = visibleStreams.filter { $0.state == .needsYou }
                let working = visibleStreams.filter { $0.state == .working }
                let ready = visibleStreams.filter { $0.state == .ready }
                let idle = visibleStreams.filter { $0.state == .idle }

                var lanes: [(title: String, state: FlowStreamState, items: [FlowStreamModel])] = []
                if !needsYou.isEmpty { lanes.append(("Needs you", .needsYou, needsYou)) }
                if !working.isEmpty { lanes.append(("Working", .working, working)) }
                if !ready.isEmpty { lanes.append(("Ready to review", .ready, ready)) }
                if lanes.isEmpty && visibleGoalItems.isEmpty && !idle.isEmpty { lanes.append(("Recent", .idle, idle)) }

                if lanes.isEmpty && visibleGoalItems.isEmpty && visibleOutcomes.isEmpty {
                    let emptyY = drawY(max(cursorY + 24, (bodyH - 48) * 0.34))
                    let msg = "All clear"
                    let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 15.0))
                    ctx.drawLine(msg, x: leftX + max(0, (contentW - mw) * 0.5), y: emptyY, role: .medium, sizePt: 15.0, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: bodyClip)
                    cursorY += 120
                } else {
                    for (idx, gItem) in visibleGoalItems.enumerated() {
                        let cardH = renderGoalCard(
                            ctx: ctx, state: state, item: gItem,
                            x: leftX, y: drawY(cursorY), width: contentW,
                            showProjectInHeader: true, showSnoozeAction: false,
                            alpha: alpha, clipPx: bodyClip, hitClipRect: bodyViewportRect, canHit: canHit
                        )
                        cursorY += cardH + (idx + 1 < visibleGoalItems.count ? 12 : 18)
                    }
                    for lane in lanes {
                        let laneH = renderOverviewLane(
                            ctx: ctx, state: state, title: lane.title, laneState: lane.state, streams: lane.items,
                            x: leftX, y: drawY(cursorY), width: contentW,
                            alpha: alpha, clipPx: bodyClip, hitClipRect: bodyViewportRect, canHit: canHit
                        )
                        cursorY += laneH + 16
                    }
                }
            case .routines:
                break
            }
        }

        let workOwnedBottomClearance = isCompactPhone
            && (state.activeWorkDetailId != nil || state.flowDisplayMode == .focus || (state.flowDisplayMode == .work && state.shouldRenderWorkSurface(in: snapshot)))
        let bottomScrollPad: Float = isCompactPhone
            ? (workOwnedBottomClearance ? 16 : max(108, state.safeArea.bottom + 76))
            : 48
        scrollVP.contentHeight = cursorY + bottomScrollPad
        if scrollVP.maxOffset > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.flowScrollActivityTime) * alpha
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: fx,
                viewportY: bodyTopY,
                viewportW: fw,
                viewportH: bodyH,
                maxScroll: scrollVP.maxOffset,
                scrollFraction: scrollVP.scrollOffset / max(1, scrollVP.maxOffset),
                activityAlpha: sbAlpha,
                clipPx: bodyClip
            )
        }

        // Whisper-quiet floating Undo toast at the bottom of the Tasks canvas (0ms optimistic mutations)
        // Lifted cleanly (`>= 108pt`) above the floating bottom Sky composer so the composer NEVER intercepts Undo clicks!
        if let toast = state.activeWorkUndoToast {
            let toastSpringT = Float(clamp01(state.workUndoToastSpring.position))
            let toastAlpha = alpha * toastSpringT
            if toastAlpha > 0.005 {
                let pillH: Float = isTouch ? 44 : 34
                let labelFontPt: CGFloat = isTouch ? 12.8 : 12.2
                let undoLabel = "Undo"
                let labelW = Float(atlas.measureWidth(text: toast.label, role: .medium, sizePt: labelFontPt))
                let undoBtnW: Float = max(isTouch ? 64 : 50, Float(atlas.measureWidth(text: undoLabel, role: .semibold, sizePt: labelFontPt)) + 16)
                let dismissW: Float = isTouch ? 44 : 24
                let rawPillW = 14 + labelW + 10 + undoBtnW + 4 + dismissW + 6
                let pillW = min(max(160, fw - 24), rawPillW)
                let pillX = fx + (fw - pillW) * 0.5
                let slideLift = (1.0 - toastSpringT) * 10.0
                let clearsBottomComposer = isTouch || isFullscreenSlot || expClamped > 0.05 || state.companionSlots.count == 1
                let bottomInset: Float = isTouch
                    ? max(108, state.safeArea.bottom + 84)
                    : (clearsBottomComposer ? 108 : 22)
                let pillY = bodyTopY + bodyH - pillH - bottomInset + slideLift
                let toastClip = SIMD4<Float>(fx * scale, bodyTopY * scale, fw * scale, bodyH * scale)

                ctx.addShadowRect(
                    x: pillX, y: pillY + 4, w: pillW, h: pillH,
                    radius: pillH * 0.5, spread: 16,
                    opacity: mixFloat(0.28, 0.12, pal.light) * toastAlpha
                )
                let pillFill = mixColor(
                    SIMD4<Float>(0.11, 0.11, 0.12, 0.94),
                    SIMD4<Float>(0.99, 0.99, 0.995, 0.95),
                    pal.light
                )
                ctx.addSolidRect(
                    x: pillX, y: pillY, w: pillW, h: pillH,
                    radius: pillH * 0.5,
                    fill: pillFill,
                    border: pal.hairlineColor,
                    borderWidth: 0.65,
                    opacity: toastAlpha,
                    clipPx: toastClip
                )

                let maxTextW = max(40, pillW - 14 - 10 - undoBtnW - 4 - dismissW - 6)
                let fitToastLabel = atlas.truncateSingleLine(
                    text: toast.label,
                    role: .medium,
                    sizePt: labelFontPt,
                    maxWidthPt: CGFloat(maxTextW)
                )
                ctx.drawLine(
                    fitToastLabel,
                    x: pillX + 14,
                    y: pillY + (pillH - Float(labelFontPt) * 1.2) * 0.5,
                    role: .medium,
                    sizePt: labelFontPt,
                    color: pal.textSecondary,
                    opacity: toastAlpha * 0.96,
                    clipPx: toastClip
                )

                let undoX = pillX + pillW - 6 - dismissW - 4 - undoBtnW
                let undoBtnH: Float = isTouch ? 34 : (pillH - 8)
                let undoY = pillY + (pillH - undoBtnH) * 0.5
                let undoRect = CGRect(x: CGFloat(undoX), y: CGFloat(undoY), width: CGFloat(undoBtnW), height: CGFloat(undoBtnH))
                let undoHitRect = isTouch
                    ? CGRect(x: CGFloat(undoX), y: CGFloat(pillY), width: CGFloat(max(44, undoBtnW)), height: CGFloat(max(44, pillH)))
                    : undoRect
                let undoHovered = !isTouch && (state.hoverPointPt.map { undoRect.contains($0) } ?? false)
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: undoLabel,
                    x: undoX, y: undoY, w: undoBtnW, h: undoBtnH,
                    tone: .neutral,
                    hovered: undoHovered,
                    opacity: toastAlpha,
                    fontSizePt: labelFontPt,
                    clipPx: toastClip
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: undoHitRect,
                        action: .workSurfaceAction(.undoWorkMutation),
                        accessibilityLabel: "Undo \(toast.label)",
                        region: .slot
                    ))
                }

                let dismissX = pillX + pillW - 6 - dismissW
                let dismissRect = CGRect(x: CGFloat(dismissX), y: CGFloat(pillY), width: CGFloat(max(isTouch ? 44 : 24, dismissW)), height: CGFloat(max(isTouch ? 44 : 24, pillH)))
                let dismissHovered = !isTouch && (state.hoverPointPt.map { dismissRect.contains($0) } ?? false)
                let xW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 13.0))
                ctx.drawLine(
                    "×",
                    x: dismissX + (dismissW - xW) * 0.5,
                    y: pillY + (pillH - 15.6) * 0.5,
                    role: .medium,
                    sizePt: 13.0,
                    color: dismissHovered ? pal.textPrimary : pal.textMuted,
                    opacity: toastAlpha * (dismissHovered ? 0.96 : 0.78),
                    clipPx: toastClip
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: dismissRect,
                        action: .workSurfaceAction(.dismissWorkUndoToast),
                        accessibilityLabel: "Dismiss notification",
                        region: .slot
                    ))
                }
            }
        }
        return Double(scrollVP.maxOffset)
    }

    // MARK: - Tactical `Now` Surface Renderer (Human-Actionable Only)

    private static func renderNowSurface(
        ctx: RenderContext,
        state: WorkspaceState,
        snapshot: FlowSnapshotModel,
        x: Float,
        bodyTopY: Float,
        bodyH: Float,
        width: Float,
        scrollOffset: Float,
        startCursorY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isCompactPhone: Bool
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
        var cursorY = startCursorY
        let viewportMinY = bodyTopY - 8
        let viewportMaxY = bodyTopY + bodyH + 8
        state.workRowFramesById.removeAll(keepingCapacity: true)
        state.workViewportHeightPt = bodyH

        func drawY(_ cy: Float) -> Float { bodyTopY + cy - scrollOffset }

        func appendHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }

        // 0. Inline triage drill-in when user clicked a FlowItem (approval/plan/question/decision/goal) from `Now`
        if let triageId = state.activeNowTriageFlowItemId,
           let triageItem = snapshot.decisions.first(where: { $0.id == triageId }) {
            let navH: Float = isTouch ? 44 : 28
            let navY = drawY(cursorY)
            let backLabel = "← Now"
            let backFontPt: CGFloat = isTouch ? 13.0 : 12.0
            let backVisualH: Float = isTouch ? 34 : 28
            let backVisualY = navY + (navH - backVisualH) * 0.5
            let backW = max(isTouch ? 84 : 68, Float(atlas.measureWidth(text: backLabel, role: .medium, sizePt: backFontPt)) + 22)
            let backRect = CGRect(x: CGFloat(x), y: CGFloat(navY), width: CGFloat(backW), height: CGFloat(navH))
            let hovered = !isTouch && (state.hoverPointPt.map { backRect.contains($0) } ?? false)
            _ = UIPrimitives.drawQuietButton(
                ctx: ctx, label: backLabel,
                x: x, y: backVisualY, w: backW, h: backVisualH,
                tone: .neutral, hovered: hovered, opacity: alpha, fontSizePt: backFontPt, clipPx: clipPx
            )
            appendHit(backRect, action: .workSurfaceAction(.closeNowTriageFlowItem), label: "Back to Now")
            cursorY += navH + 12

            cursorY += renderFocusedItem(
                ctx: ctx,
                state: state,
                snapshot: snapshot,
                item: triageItem,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit,
                isTouch: isTouch
            )
            if isTouch { cursorY += 112 }
            return cursorY
        }

        // 0B. Scoped mutation error banner (surfaces failed Archive/Undo/Snooze mutations cleanly inside `Now`!)
        let unlinkedSessionIds = Set(snapshot.unlinkedActiveSessions.map(\.sessionId))
        let nowErrorEntry: (workId: String, message: String)? = {
            if let sel = state.selectedWorkId,
               let msg = state.workErrorsById[sel]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !msg.isEmpty {
                return (sel, msg)
            }
            for (wid, rawMsg) in state.workErrorsById where !unlinkedSessionIds.contains(wid) {
                let msg = rawMsg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !msg.isEmpty { return (wid, msg) }
            }
            return nil
        }()
        if let err = nowErrorEntry {
            let bannerH: Float = isTouch ? 44 : 34
            let by = drawY(cursorY)
            if by + bannerH >= viewportMinY && by <= viewportMaxY {
                let fill = mixColor(SIMD4<Float>(0.92, 0.36, 0.36, 0.14), SIMD4<Float>(0.82, 0.22, 0.22, 0.10), pal.light)
                ctx.addSolidRect(
                    x: x, y: by, w: width, h: bannerH,
                    radius: 8, fill: fill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                let dismissW: Float = isTouch ? 74 : 62
                let maxErrW = CGFloat(max(60, width - dismissW - 24))
                let fitErr = atlas.truncateSingleLine(text: err.message, role: .medium, sizePt: 11.8, maxWidthPt: maxErrW)
                let errInk = mixColor(SIMD4<Float>(0.98, 0.62, 0.62, 0.96), pal.badRose, pal.light)
                ctx.drawLine(
                    fitErr,
                    x: x + 12,
                    y: by + (bannerH - 14.2) * 0.5,
                    role: .medium, sizePt: 11.8,
                    color: errInk, opacity: alpha, clipPx: clipPx
                )
                let dVisualH: Float = isTouch ? 32 : 24
                let dVisualY = by + (bannerH - dVisualH) * 0.5
                let dX = x + width - dismissW - 6
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Dismiss",
                    x: dX, y: dVisualY, w: dismissW, h: dVisualH,
                    tone: .neutral, opacity: alpha, fontSizePt: 11.5, clipPx: clipPx
                )
                let dHit = CGRect(x: CGFloat(dX), y: CGFloat(by), width: CGFloat(max(44, dismissW)), height: CGFloat(max(isTouch ? 44 : 24, bannerH)))
                appendHit(dHit, action: .workSurfaceAction(.dismissWorkError(workId: err.workId)), label: "Dismiss error")
            }
            cursorY += bannerH + 10
        }

        // 1. Dissolving "Resolved by worker" whisper banner when an active focus item was withdrawn
        if let banner = state.withdrawnBannerItem {
            let bannerPresence = Float(clamp01(state.flowBannerSpring.position))
            if bannerPresence > 0.02 {
                let bAlpha = alpha * bannerPresence
                let bannerH: Float = 30
                let y = drawY(cursorY)
                let bannerFill = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.045),
                    SIMD4<Float>(0.07, 0.07, 0.08, 0.042),
                    pal.light
                )
                ctx.addSolidRect(
                    x: x, y: y, w: width, h: bannerH,
                    radius: 8, fill: bannerFill,
                    border: .zero, borderWidth: 0,
                    opacity: bAlpha, clipPx: clipPx
                )
                let text = banner.title.isEmpty ? "Resolved by worker" : "Resolved by worker · \(banner.title)"
                let fitted = atlas.truncateSingleLine(text: text, role: .medium, sizePt: 11.8, maxWidthPt: CGFloat(max(40, width - 24)))
                ctx.drawLine(fitted, x: x + 12, y: y + 8, role: .medium, sizePt: 11.8, color: pal.textSecondary, opacity: bAlpha * 0.94, clipPx: clipPx)
                cursorY += bannerH + 10
            }
        }

        // 2. Ephemeral, dismissible 1-line away-recap `Brief` whisper at the very top of `Now`
        //    (rendered ONLY when host digest has away-recap highlights/items and hasn't been dismissed for this digest!)
        if let brief = briefWhisperSummary(in: snapshot),
           state.dismissedBriefSignature != brief.signature {
            if state.flowCatchUpExpanded, let digest = snapshot.digest {
                let cardH = renderCatchUpBriefCard(
                    ctx: ctx,
                    state: state,
                    digest: digest,
                    x: x,
                    y: drawY(cursorY),
                    width: width,
                    alpha: alpha,
                    clipPx: clipPx,
                    hitClipRect: hitClipRect,
                    canHit: canHit,
                    isTouch: isTouch
                )
                cursorY += cardH + 14
            } else {
                let whisperH: Float = isTouch ? 44 : 30
                let wy = drawY(cursorY)
                if wy + whisperH >= viewportMinY && wy <= viewportMaxY {
                    let dismissW: Float = isTouch ? 44 : 26
                    let textRect = CGRect(x: CGFloat(x), y: CGFloat(wy), width: CGFloat(max(40, width - dismissW)), height: CGFloat(whisperH))
                    let dismissRect = CGRect(x: CGFloat(x + width - dismissW), y: CGFloat(wy), width: CGFloat(dismissW), height: CGFloat(whisperH))
                    let textHovered = !isTouch && (state.hoverPointPt.map { textRect.contains($0) } ?? false)
                    let dismissHovered = !isTouch && (state.hoverPointPt.map { dismissRect.contains($0) } ?? false)
                    if textHovered {
                        ctx.addSolidRect(
                            x: x, y: wy + 1, w: max(40, width - dismissW), h: max(4, whisperH - 2),
                            radius: 7, fill: WorkSurfaceView.calmRowWashFill(pal: pal, selected: false),
                            border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                        )
                    }
                    let fontPt: CGFloat = isCompactPhone ? 12.2 : 11.8
                    let fitWhisper = atlas.truncateSingleLine(
                        text: brief.summary,
                        role: .regular,
                        sizePt: fontPt,
                        maxWidthPt: CGFloat(max(60, width - dismissW - 10))
                    )
                    ctx.drawLine(
                        fitWhisper,
                        x: x + 4,
                        y: wy + (whisperH - Float(fontPt) * 1.2) * 0.5,
                        role: .regular,
                        sizePt: fontPt,
                        color: textHovered ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                        opacity: alpha,
                        clipPx: clipPx
                    )
                    // Softer inline dismiss `×` so it never visually stacks loudly beneath desktop's top-bar `×`
                    let xGlyphW = Float(atlas.measureWidth(text: "×", role: .regular, sizePt: 11.8))
                    ctx.drawLine(
                        "×",
                        x: Float(dismissRect.minX) + (dismissW - xGlyphW) * 0.5,
                        y: wy + (whisperH - 14.2) * 0.5,
                        role: .regular,
                        sizePt: 11.8,
                        color: dismissHovered ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                        opacity: alpha * (dismissHovered ? 0.94 : 0.54),
                        clipPx: clipPx
                    )
                    ctx.addSolidRect(
                        x: x + 4, y: wy + whisperH - 0.5, w: max(0, width - 8), h: 0.5,
                        radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.45, clipPx: clipPx
                    )
                    appendHit(textRect, action: .toggleFlowCatchUp, label: brief.summary)
                    appendHit(dismissRect, action: .workSurfaceAction(.dismissBriefWhisper(brief.signature)), label: "Dismiss catch-up brief")
                }
                cursorY += whisperH + 8
            }
        }

        // 3. Priority-ordered flat human-actionable list (ZERO headers when <= 7 items!)
        let nowProj = state.buildNowProjection(in: snapshot)

        func renderNowEntry(_ entry: WorkspaceState.NowEntry) {
            // Inline `ApprovalCardView` strictly for live active-session runtime approvals/plans/questions (fail-closed!)
            if let fi = entry.flowItem,
               (fi.kind == .approval || fi.kind == .plan || fi.kind == .question),
               state.activeSessionId == fi.sessionId,
               let rid = fi.requestId, !rid.isEmpty,
               !fi.revision.isEmpty,
               let liveReq = state.pendingRequests.first(where: { req in
                   guard req.requestId == rid,
                         let reqRev = req.revision, !reqRev.isEmpty,
                         reqRev == fi.revision else { return false }
                   switch fi.kind {
                   case .plan: return req.kind == "plan"
                   case .question: return req.kind == "question"
                   case .approval: return req.kind == "tool" || req.kind == "permission" || req.kind == "approval"
                   default: return false
                   }
               }) {
                let inlineH = ApprovalCardView.renderInline(
                    ctx: ctx,
                    req: liveReq,
                    state: state,
                    x: x, y: drawY(cursorY), width: width,
                    alpha: alpha, clipPx: clipPx, hitClipRect: hitClipRect, interactive: canHit
                )
                state.workRowFramesById[entry.id] = (minY: cursorY, maxY: cursorY + inlineH)
                cursorY += inlineH + 12
                return
            }

            // Runtime decisions (`approval`/`plan`/`question`/`hold`/`decision`) ALWAYS open decision triage
            // consistently with keyboard `Return` — never let `WorkDetail` hijack a live pending decision click!
            let rowAction: HitAction = {
                if let fi = entry.flowItem {
                    return .workSurfaceAction(.openNowTriageFlowItem(fi.id))
                }
                if let w = entry.workItem {
                    return .workSurfaceAction(.openWorkDetail(w.id))
                }
                return .selectFlowItem(entry.id)
            }()
            let isSelected = (state.selectedFlowItemId == entry.id)
            let peekProof: FlowProofRefModel? = entry.flowItem?.proof ?? entry.workItem.flatMap(WorkspaceController.primaryProofRef)
            let blockingDeps: [FlowWorkBlockingDependencyModel] = entry.workItem.map {
                WorkspaceState.isTerminalWorkItem($0) ? [] : ($0.blockingDependencies ?? [])
            } ?? []
            let rowH = WorkSurfaceView.renderCalmRow(
                ctx: ctx,
                state: state,
                rowId: entry.id,
                title: entry.title,
                subtitleContext: entry.contextLabel,
                presenceText: nil,
                microVerb: entry.verb,
                glyphTone: entry.glyphTone,
                isWorking: false,
                isDone: false,
                isSubItem: false,
                isSelected: isSelected,
                blockingDeps: blockingDeps,
                action: rowAction,
                accessibilityLabel: "\(entry.title) — \(entry.verb)",
                peekProof: peekProof,
                isCompactPhone: isCompactPhone,
                x: x,
                contentCursorY: cursorY,
                y: drawY(cursorY),
                width: width,
                viewportMinY: viewportMinY,
                viewportMaxY: viewportMaxY,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cursorY += rowH
        }

        func renderMonochromeSectionHeader(_ title: String, count: Int) {
            let headerH: Float = isCompactPhone ? 30 : 26
            let hy = drawY(cursorY)
            if hy + headerH >= viewportMinY && hy <= viewportMaxY {
                let fontPt: CGFloat = isCompactPhone ? 12.4 : 11.8
                ctx.drawLine(
                    title,
                    x: x + 4,
                    y: hy + (headerH - Float(fontPt) * 1.2) * 0.5 - 1,
                    role: .medium,
                    sizePt: fontPt,
                    color: WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                let tw = Float(atlas.measureWidth(text: title, role: .medium, sizePt: fontPt))
                ctx.drawLine(
                    "\(count)",
                    x: x + 4 + tw + 8,
                    y: hy + (headerH - Float(fontPt) * 1.2) * 0.5 - 1,
                    role: .regular,
                    sizePt: 11.4,
                    color: WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha * 0.85,
                    clipPx: clipPx
                )
                ctx.addSolidRect(
                    x: x + 4, y: hy + headerH - 1.5, w: max(0, width - 8), h: 0.5,
                    radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.65, clipPx: clipPx
                )
            }
            cursorY += headerH + 4
        }

        if nowProj.entries.isEmpty {
            // Serene centered `All clear` / "Nothing needs you right now"
            let emptyTop = max(cursorY + 44, (bodyH - 140) * 0.34)
            cursorY = emptyTop
            let headline = "All clear"
            let hw = Float(atlas.measureWidth(text: headline, role: .medium, sizePt: 16.0))
            ctx.drawLine(
                headline,
                x: x + max(0, (width - hw) * 0.5),
                y: drawY(cursorY),
                role: .medium, sizePt: 16.0,
                color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx
            )
            ctx.addAXStaticText(
                id: "tasks:now-empty",
                region: .slot,
                text: headline,
                rectPt: CGRect(x: CGFloat(x), y: CGFloat(drawY(cursorY)), width: CGFloat(width), height: 24)
            )
            cursorY += 26
            let sub = "Nothing needs you right now"
            let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12.6, maxWidthPt: CGFloat(width))
            let sw = Float(atlas.measureWidth(text: fitSub, role: .regular, sizePt: 12.6))
            ctx.drawLine(
                fitSub,
                x: x + max(0, (width - sw) * 0.5),
                y: drawY(cursorY),
                role: .regular, sizePt: 12.6,
                color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
            )
            cursorY += 40
        } else if nowProj.splitIntoSections {
            // Only split into 2 monochrome section headers if `Now` overflows `> 7` items!
            if !nowProj.actionNeeded.isEmpty {
                renderMonochromeSectionHeader("Action needed", count: nowProj.actionNeeded.count)
                for entry in nowProj.actionNeeded {
                    renderNowEntry(entry)
                }
                cursorY += 16
            }
            if !nowProj.readyToLand.isEmpty {
                renderMonochromeSectionHeader("Ready to land", count: nowProj.readyToLand.count)
                for entry in nowProj.readyToLand {
                    renderNowEntry(entry)
                }
                cursorY += 14
            }
        } else {
            // Flat priority-ordered list with ZERO section headers!
            for entry in nowProj.entries {
                renderNowEntry(entry)
            }
            cursorY += 16
        }

        // 4. Single collapsed monochrome footer at bottom of `Now`: `N running quietly ▸`
        // `runningCount` ALWAYS equals `runningTasks.count + runningUnlinkedSessions.count` (1:1 match when expanded!)
        let runningCount = nowProj.runningCount
        if runningCount > 0 {
            let footerH: Float = isTouch ? 44 : 32
            let fy = drawY(cursorY)
            if fy + footerH >= viewportMinY && fy <= viewportMaxY {
                let rowRect = CGRect(x: CGFloat(x), y: CGFloat(fy), width: CGFloat(width), height: CGFloat(footerH))
                let hovered = !isTouch && (state.hoverPointPt.map { rowRect.contains($0) } ?? false)
                if hovered {
                    ctx.addSolidRect(
                        x: x, y: fy + 1, w: width, h: max(4, footerH - 2),
                        radius: 8, fill: WorkSurfaceView.calmRowWashFill(pal: pal, selected: false),
                        border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                    )
                }
                let chev = state.nowRunningExpanded ? "▾" : "▸"
                let label = "\(runningCount) running quietly \(chev)"
                let fontPt: CGFloat = isCompactPhone ? 12.8 : 12.0
                ctx.drawLine(
                    label,
                    x: x + 6,
                    y: fy + (footerH - Float(fontPt) * 1.2) * 0.5,
                    role: .medium,
                    sizePt: fontPt,
                    color: hovered ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(
                    rowRect,
                    action: .workSurfaceAction(.toggleNowRunningExpanded),
                    label: "\(runningCount) running quietly",
                    semantics: .switchToggle(isOn: state.nowRunningExpanded)
                )
            }
            cursorY += footerH + 4

            if state.nowRunningExpanded {
                for rTask in nowProj.runningTasks {
                    let presence = WorkspaceState.formatWorkLivePresence(rTask)
                    let ctxLbl = rTask.milestoneTitle ?? (rTask.projectName != "Workspace" ? rTask.projectName : nil)
                    let rowKey = "work:\(rTask.id)"
                    let rowH = WorkSurfaceView.renderCalmRow(
                        ctx: ctx,
                        state: state,
                        rowId: rowKey,
                        title: rTask.title,
                        subtitleContext: ctxLbl,
                        presenceText: presence,
                        microVerb: "Running",
                        glyphTone: .monochrome,
                        isWorking: true,
                        isDone: false,
                        isSubItem: false,
                        isSelected: state.selectedFlowItemId == rowKey,
                        blockingDeps: [],
                        action: .workSurfaceAction(.openWorkDetail(rTask.id)),
                        accessibilityLabel: rTask.title,
                        peekProof: WorkspaceController.primaryProofRef(for: rTask),
                        isCompactPhone: isCompactPhone,
                        x: x,
                        contentCursorY: cursorY,
                        y: drawY(cursorY),
                        width: width,
                        viewportMinY: viewportMinY,
                        viewportMaxY: viewportMaxY,
                        alpha: alpha,
                        clipPx: clipPx,
                        hitClipRect: hitClipRect,
                        canHit: canHit
                    )
                    cursorY += rowH
                }
                for uSess in nowProj.runningUnlinkedSessions {
                    let rowKey = "session:\(uSess.sessionId)"
                    let ctxLbl = (!uSess.projectName.isEmpty && uSess.projectName != "Workspace") ? uSess.projectName : nil
                    let rawBackend = uSess.backend?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let presence: String? = rawBackend.isEmpty
                        ? nil
                        : WorkspaceState.formatBackendDisplayName(rawBackend)
                    let rowH = WorkSurfaceView.renderCalmRow(
                        ctx: ctx,
                        state: state,
                        rowId: rowKey,
                        title: uSess.title.isEmpty ? "Active session" : uSess.title,
                        subtitleContext: ctxLbl,
                        presenceText: presence,
                        microVerb: "Running",
                        glyphTone: .monochrome,
                        isWorking: true,
                        isDone: false,
                        isSubItem: false,
                        isSelected: state.selectedFlowItemId == rowKey,
                        blockingDeps: [],
                        action: .selectSession(uSess.sessionId),
                        accessibilityLabel: uSess.title,
                        peekProof: nil,
                        isCompactPhone: isCompactPhone,
                        x: x,
                        contentCursorY: cursorY,
                        y: drawY(cursorY),
                        width: width,
                        viewportMinY: viewportMinY,
                        viewportMaxY: viewportMaxY,
                        alpha: alpha,
                        clipPx: clipPx,
                        hitClipRect: hitClipRect,
                        canHit: canHit
                    )
                    cursorY += rowH
                }
                cursorY += 10
            }
        }

        // 5. Optional quiet snoozed disclosure if snoozed flow items exist
        if !snapshot.snoozed.isEmpty {
            let sH: Float = isTouch ? 44 : 30
            let sy = drawY(cursorY)
            if sy + sH >= viewportMinY && sy <= viewportMaxY {
                let rowRect = CGRect(x: CGFloat(x), y: CGFloat(sy), width: CGFloat(width), height: CGFloat(sH))
                let chev = state.flowShowSnoozed ? "▾" : "▸"
                let lbl = "\(chev) \(snapshot.snoozed.count) snoozed"
                ctx.drawLine(
                    lbl, x: x + 6, y: sy + (sH - 14.4) * 0.5,
                    role: .medium, sizePt: 12.0,
                    color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                )
                appendHit(rowRect, action: .toggleFlowShowSnoozed, label: lbl, semantics: .switchToggle(isOn: state.flowShowSnoozed))
            }
            cursorY += sH + 4
            if state.flowShowSnoozed {
                for sItem in snapshot.snoozed {
                    let rowH: Float = 44
                    let ry = drawY(cursorY)
                    if ry + rowH >= viewportMinY && ry <= viewportMaxY {
                        let btnW: Float = isTouch ? 88 : 78
                        let btnVisualH: Float = isTouch ? 34 : 28
                        let btnVisualY = ry + (rowH - btnVisualH) * 0.5
                        let textMaxW = CGFloat(max(60, width - btnW - 24))
                        let tStr = atlas.truncateSingleLine(text: sItem.title.isEmpty ? sItem.sessionTitle : sItem.title, role: .medium, sizePt: 12.6, maxWidthPt: textMaxW)
                        ctx.drawLine(tStr, x: x + 12, y: ry + 13, role: .medium, sizePt: 12.6, color: pal.textPrimary, opacity: alpha * 0.90, clipPx: clipPx)
                        let uVisualRect = UIPrimitives.drawQuietButton(
                            ctx: ctx, label: "Unsnooze",
                            x: x + width - btnW - 6, y: btnVisualY, w: btnW, h: btnVisualH,
                            tone: .neutral, clipPx: clipPx
                        )
                        let uHitRect = isTouch
                            ? CGRect(x: uVisualRect.minX, y: CGFloat(ry), width: max(44, uVisualRect.width), height: CGFloat(max(44, rowH)))
                            : uVisualRect
                        appendHit(uHitRect, action: .unsnoozeFlowItem(sItem.id), label: "Unsnooze \(sItem.title)")
                    }
                    cursorY += rowH
                }
            }
        }

        if isTouch {
            cursorY += 112
        }
        return cursorY
    }

    // MARK: - Focus Mode Item Renderer

    private static func renderFocusedItem(
        ctx: RenderContext,
        state: WorkspaceState,
        snapshot: FlowSnapshotModel,
        item: FlowItemModel,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isTouch: Bool = false
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cy = y

        func appendHit(_ rect: CGRect, action: HitAction, label: String) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot))
        }

        // Context line: sentence-case project + session title, plus subtle "1 of N" position readout
        let queuePosText: String? = {
            guard snapshot.decisions.count > 1,
                  let idx = snapshot.decisions.firstIndex(where: { $0.id == item.id }) else {
                return nil
            }
            return "\(idx + 1) of \(snapshot.decisions.count)"
        }()
        let posW: Float = queuePosText.map { Float(atlas.measureWidth(text: $0, role: .medium, sizePt: 11.2)) + 10 } ?? 0
        let contextStr = item.projectName.isEmpty
            ? item.sessionTitle
            : "\(item.projectName) · \(item.sessionTitle)"
        let fittedContext = atlas.truncateSingleLine(
            text: contextStr,
            role: .medium,
            sizePt: 11.8,
            maxWidthPt: CGFloat(max(60, width - posW - 14))
        )
        // Semantic warm amber beacon dot strictly for host-owned runtime needs-you items (never agent-authored decisions!)
        let isRuntimeNeedsYou = (item.kind == .approval || item.kind == .plan || item.kind == .question || item.kind == .hold)
        let isStructuredDecision = (item.kind == .decision)
        if isRuntimeNeedsYou || isStructuredDecision {
            let dotFill = isRuntimeNeedsYou ? pal.warnAmber : pal.textSecondary
            ctx.addSolidRect(
                x: x, y: cy + 4.5, w: 6, h: 6,
                radius: 3, fill: dotFill, opacity: alpha * (isRuntimeNeedsYou ? 0.94 : 0.72), clipPx: clipPx
            )
        }
        ctx.drawLine(
            fittedContext,
            x: x + ((isRuntimeNeedsYou || isStructuredDecision) ? 12 : 0), y: cy,
            role: .medium, sizePt: 11.8,
            color: pal.textMuted, opacity: alpha * 0.92, clipPx: clipPx
        )
        if let posStr = queuePosText {
            let pw = Float(atlas.measureWidth(text: posStr, role: .medium, sizePt: 11.2))
            ctx.drawLine(
                posStr,
                x: x + width - pw, y: cy + 0.5,
                role: .medium, sizePt: 11.2,
                color: pal.textMuted, opacity: alpha * 0.78, clipPx: clipPx
            )
        }
        cy += 22

        // Structured Decision Card (`item.kind == .decision`)
        if item.kind == .decision,
           let artId = item.artifactId,
           let art = state.resolvedSpaceArtifact(id: artId),
           let payload = DecisionPayloadModel.parse(from: art.content) {
            let cardH = NativeSurfaceView.renderDecisionCard(
                ctx: ctx,
                state: state,
                artifact: art,
                payload: payload,
                x: x, y: cy, width: width,
                alpha: alpha, clipPx: clipPx, hitClipRect: hitClipRect, interactive: canHit
            )
            cy += cardH + 8
        } else if item.kind == .approval || item.kind == .plan || item.kind == .question {
            // Runtime approval / plan / question: FAIL CLOSED — require exact session, requestId, known kind,
            // AND non-empty matching revision before rendering inline actionable controls!
            let matchedPending: PendingRequestModel? = {
                guard state.activeSessionId == item.sessionId,
                      let rid = item.requestId, !rid.isEmpty,
                      !item.revision.isEmpty else { return nil }
                return state.pendingRequests.first { req in
                    guard req.requestId == rid,
                          let reqRev = req.revision, !reqRev.isEmpty,
                          reqRev == item.revision else { return false }
                    switch item.kind {
                    case .plan: return req.kind == "plan"
                    case .question: return req.kind == "question"
                    case .approval: return req.kind == "tool" || req.kind == "permission" || req.kind == "approval"
                    default: return false
                    }
                }
            }()

            if let liveReq = matchedPending {
                let inlineH = ApprovalCardView.renderInline(
                    ctx: ctx,
                    req: liveReq,
                    state: state,
                    x: x, y: cy, width: width,
                    alpha: alpha, clipPx: clipPx, hitClipRect: hitClipRect, interactive: canHit
                )
                cy += inlineH + 14
            } else {
                // Safe non-blind handoff when request belongs to another session whose live payload isn't active yet
                let titleLines = atlas.wrapLines(
                    text: item.title.isEmpty ? "Action needed" : item.title,
                    role: .semibold, sizePt: 15.0,
                    maxWidthPt: CGFloat(width), maxLines: 3
                )
                for ln in titleLines {
                    ctx.drawLine(ln, x: x, y: cy, role: .semibold, sizePt: 15.0, color: pal.textPrimary, opacity: alpha, clipPx: clipPx)
                    cy += 21
                }
                cy += 4
                if !item.summary.isEmpty {
                    let sumLines = atlas.wrapLines(
                        text: item.summary,
                        role: .regular, sizePt: 12.6,
                        maxWidthPt: CGFloat(width), maxLines: 5
                    )
                    for ln in sumLines {
                        ctx.drawLine(ln, x: x, y: cy, role: .regular, sizePt: 12.6, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
                        cy += 18
                    }
                    cy += 12
                }
                let reviewLabel = "Review in thread"
                let reviewW = min(width, max(132, Float(atlas.measureWidth(text: reviewLabel, role: .semibold, sizePt: 12.0)) + 28))
                let reviewH: Float = isTouch ? 44 : 32
                let reviewVisualH: Float = isTouch ? 36 : 32
                let reviewVisualY = cy + (reviewH - reviewVisualH) * 0.5
                _ = UIPrimitives.drawPrimaryButton(
                    ctx: ctx,
                    label: reviewLabel,
                    x: x, y: reviewVisualY, w: reviewW, h: reviewVisualH,
                    enabled: true, clipPx: clipPx
                )
                let reviewHit = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(max(44, reviewW)), height: CGFloat(reviewH))
                appendHit(reviewHit, action: .selectSession(item.sessionId), label: reviewLabel)
                cy += reviewH + 12
            }
        } else if item.kind == .goal {
            // Goal verdict / blocked / paused / budget-reached card (strictly separate from runtime approvals!)
            let cardH = renderGoalCard(
                ctx: ctx,
                state: state,
                item: item,
                x: x,
                y: cy,
                width: width,
                showProjectInHeader: false,
                showSnoozeAction: true,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cy += cardH + 12
            return cy - y
        } else {
            // Calm hold / outcome item
            let titleLines = atlas.wrapLines(
                text: item.title.isEmpty ? item.sessionTitle : item.title,
                role: .semibold, sizePt: 15.5,
                maxWidthPt: CGFloat(width), maxLines: 3
            )
            for ln in titleLines {
                ctx.drawLine(ln, x: x, y: cy, role: .semibold, sizePt: 15.5, color: pal.textPrimary, opacity: alpha, clipPx: clipPx)
                cy += 21.5
            }
            cy += 4
            if !item.summary.isEmpty {
                let sumLines = atlas.wrapLines(
                    text: item.summary,
                    role: .regular, sizePt: 12.6,
                    maxWidthPt: CGFloat(width), maxLines: 6
                )
                for ln in sumLines {
                    ctx.drawLine(ln, x: x, y: cy, role: .regular, sizePt: 12.6, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
                    cy += 18.5
                }
                cy += 12
            }
        }

        // Calm footer row: borderless "Peek proof" (skipped when Decision Card already rendered "Peek comparison"), "Snooze 15m" / "Unsnooze", and "Open thread"
        var decisionHasComparison = false
        if item.kind == .decision,
           let artId = item.artifactId,
           let art = state.resolvedSpaceArtifact(id: artId),
           let payload = DecisionPayloadModel.parse(from: art.content),
           let compId = payload.artifactId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !compId.isEmpty {
            decisionHasComparison = true
        }
        var footerActions: [(label: String, action: HitAction)] = []
        if let proof = item.proof, !decisionHasComparison {
            footerActions.append(("Peek proof", .peekFlowProof(proof)))
        }
        if item.snoozedUntil != nil {
            footerActions.append(("Unsnooze", .unsnoozeFlowItem(item.id)))
        } else {
            footerActions.append(("Snooze 15m", .snoozeFlowItem(itemId: item.id, revision: item.revision, durationMs: 900_000)))
        }
        footerActions.append(("Open thread", .selectSession(item.sessionId)))

        var bx = x
        var by = cy
        let btnRowH: Float = isTouch ? 44 : 28
        let btnVisualH: Float = isTouch ? 34 : 28
        for fa in footerActions {
            let bw = max(isTouch ? 44 : 0, Float(atlas.measureWidth(text: fa.label, role: .medium, sizePt: 12.0)) + 22)
            if bx > x && bx + bw > x + width {
                bx = x
                by += btnRowH + 8
            }
            let drawW = min(width, bw)
            _ = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: fa.label,
                x: bx, y: by + (btnRowH - btnVisualH) * 0.5, w: drawW, h: btnVisualH,
                tone: .neutral, clipPx: clipPx
            )
            let hitRect = CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(max(isTouch ? 44 : 0, drawW)), height: CGFloat(btnRowH))
            appendHit(hitRect, action: fa.action, label: fa.label)
            bx += drawW + 8
        }
        cy = by + btnRowH + 14

        return cy - y
    }

    // MARK: - Calm Flow Goal Verdict / Blocked / Exhausted Card

    public enum GoalCardTone: Equatable, Sendable {
        case verified
        case completed
        case blocked
        case paused
        case exhausted
        case active
    }

    public struct GoalCardPresentation: Equatable, Sendable {
        public let tone: GoalCardTone
        public let stateLabel: String
        public let cleanTitle: String
        public let progressLabel: String?
        public let checkSummary: String?
        public let auditSummary: String?
    }

    /// Computes canonical, honest presentation metadata for a `FlowItemKind.goal` card.
    public static func goalCardPresentation(for item: FlowItemModel) -> GoalCardPresentation {
        let status = item.goalStatus?.lowercased() ?? ""
        let isVerified = (item.goalVerified == true)

        let tone: GoalCardTone
        let stateLabel: String
        switch status {
        case "met":
            if isVerified {
                tone = .verified
                stateLabel = "Verified"
            } else {
                tone = .completed
                stateLabel = "Completed"
            }
        case "needs_human":
            tone = .blocked
            stateLabel = "Blocked"
        case "paused":
            tone = .paused
            stateLabel = "Paused"
        case "exhausted":
            tone = .exhausted
            stateLabel = "Budget reached"
        default:
            tone = .active
            stateLabel = "Goal"
        }

        let rawTitle = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "Verified: ",
            "Completed: ",
            "Goal blocked: ",
            "Goal budget reached: ",
            "Goal paused: "
        ]
        var cleanTitle = rawTitle
        for prefix in prefixes where cleanTitle.hasPrefix(prefix) {
            cleanTitle = String(cleanTitle.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        if cleanTitle.isEmpty {
            cleanTitle = item.sessionTitle.isEmpty ? "Goal" : item.sessionTitle
        }

        let progressLabel: String? = {
            let trimmed = item.goalProgress?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }()

        let checkSummary: String? = {
            let cmd = item.goalCheckCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !cmd.isEmpty || item.goalCheckPassed != nil else { return nil }
            let verdict: String
            if item.goalCheckPassed == true {
                verdict = "Check passed"
            } else if item.goalCheckPassed == false {
                verdict = "Check failed"
            } else {
                verdict = "Check"
            }
            return cmd.isEmpty ? verdict : "\(verdict) · \(cmd)"
        }()

        let auditSummary: String? = {
            guard let verdict = item.goalAuditVerdict?.trimmingCharacters(in: .whitespacesAndNewlines), !verdict.isEmpty else {
                return nil
            }
            let reviewer: String = {
                if let b = item.goalAuditBackend?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
                    return GoalVerifyBackendChoice(wireValue: b).displayLabel
                }
                return "blind reviewer"
            }()
            if verdict == "approved" {
                return "Approved by \(reviewer)"
            }
            if verdict == "changes_required" {
                return "Changes requested by \(reviewer)"
            }
            return "Reviewed by \(reviewer)"
        }()

        return GoalCardPresentation(
            tone: tone,
            stateLabel: stateLabel,
            cleanTitle: cleanTitle,
            progressLabel: progressLabel,
            checkSummary: checkSummary,
            auditSummary: auditSummary
        )
    }

    private static func renderGoalCard(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowItemModel,
        x: Float,
        y: Float,
        width: Float,
        showProjectInHeader: Bool,
        showSnoozeAction: Bool,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isTouch: Bool = false
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let pres = goalCardPresentation(for: item)

        func appendHit(_ rect: CGRect, action: HitAction, label: String, isEnabled: Bool = true) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(
                rectPt: clipped,
                action: action,
                accessibilityLabel: label,
                isEnabled: isEnabled,
                region: .slot
            ))
        }

        let padX: Float = 16
        let padTop: Float = 14
        let padBottom: Float = 14
        let innerW = max(120, width - padX * 2)

        // Pre-wrap body lines so we size the borderless flat tonal card cleanly before drawing
        let titleFontPt: CGFloat = showProjectInHeader ? 13.8 : 15.0
        let titleLineH: Float = showProjectInHeader ? 19.0 : 21.0
        let titleLines = atlas.wrapLines(
            text: pres.cleanTitle,
            role: .semibold,
            sizePt: titleFontPt,
            maxWidthPt: CGFloat(innerW),
            maxLines: 2
        )

        let summaryText = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let summaryLines = summaryText.isEmpty ? [] : atlas.wrapLines(
            text: summaryText,
            role: .regular,
            sizePt: 12.2,
            maxWidthPt: CGFloat(innerW),
            maxLines: 3
        )
        let summaryLineH: Float = 17.4

        let checkOutputText = item.goalCheckOutput?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasCheckLine = (pres.checkSummary != nil)
        let hasCheckOutput = hasCheckLine && !checkOutputText.isEmpty
        let hasAuditLine = (pres.auditSummary != nil)
        let hasReceiptStrip = hasCheckLine || hasAuditLine

        var receiptH: Float = 0
        if hasReceiptStrip {
            receiptH += 16 // top + bottom 8pt padding
            if hasCheckLine { receiptH += 16 }
            if hasCheckOutput { receiptH += 15 }
            if hasAuditLine { receiptH += (hasCheckLine ? 4 : 0) + 16 }
        }

        // Build exact 1-click borderless actions per Goal state (strictly NO approval actions!)
        let goalId = item.goalId ?? ""
        let isThisGoalBusy = !goalId.isEmpty && state.goalActionInFlightIds.contains(goalId)
        let anyGoalBusy = !state.goalActionInFlightIds.isEmpty || state.elapsedTime < state.flowGoalActionCooldownUntil
        let canMutateGoal = !goalId.isEmpty && item.goalRevision != nil && !anyGoalBusy
        struct GoalActionSpec {
            let label: String
            let action: HitAction?
            let tone: ButtonTone
            let enabled: Bool
        }
        var actions: [GoalActionSpec] = []
        switch pres.tone {
        case .blocked, .paused:
            if !goalId.isEmpty {
                let rev = item.goalRevision
                actions.append(GoalActionSpec(
                    label: isThisGoalBusy ? "Resuming…" : "Resume",
                    action: rev.map { .resumeFlowGoal(goalId: goalId, expectedRevision: $0) },
                    tone: .neutral,
                    enabled: canMutateGoal
                ))
                actions.append(GoalActionSpec(
                    label: "Continue +5",
                    action: rev.map { .continueFlowGoal(goalId: goalId, addTurns: 5, expectedRevision: $0, shouldChainResume: true) },
                    tone: .neutral,
                    enabled: canMutateGoal
                ))
                actions.append(GoalActionSpec(
                    label: "Stop",
                    action: rev.map { .stopFlowGoal(goalId: goalId, expectedRevision: $0) },
                    tone: .danger,
                    enabled: canMutateGoal
                ))
            }
            if let proof = item.proof {
                actions.append(GoalActionSpec(
                    label: "Peek proof",
                    action: .peekFlowProof(proof),
                    tone: .subtle,
                    enabled: true
                ))
            }
            if !item.sessionId.isEmpty {
                actions.append(GoalActionSpec(
                    label: "Open Thread",
                    action: .selectSession(item.sessionId),
                    tone: .subtle,
                    enabled: true
                ))
            }

        case .exhausted:
            if !goalId.isEmpty {
                let rev = item.goalRevision
                actions.append(GoalActionSpec(
                    label: isThisGoalBusy ? "Extending…" : "Continue +5",
                    action: rev.map { .continueFlowGoal(goalId: goalId, addTurns: 5, expectedRevision: $0, shouldChainResume: false) },
                    tone: .neutral,
                    enabled: canMutateGoal
                ))
            }
            if let proof = item.proof {
                actions.append(GoalActionSpec(
                    label: "Peek proof",
                    action: .peekFlowProof(proof),
                    tone: .subtle,
                    enabled: true
                ))
            }
            if !item.sessionId.isEmpty {
                actions.append(GoalActionSpec(
                    label: "Open Thread",
                    action: .selectSession(item.sessionId),
                    tone: .subtle,
                    enabled: true
                ))
            }

        case .verified, .completed, .active:
            if !item.sessionId.isEmpty {
                actions.append(GoalActionSpec(
                    label: "Diffs",
                    action: .openFlowGoalDiffs(sessionId: item.sessionId),
                    tone: .neutral,
                    enabled: true
                ))
                actions.append(GoalActionSpec(
                    label: "Constellation",
                    action: .openFlowGoalConstellation(sessionId: item.sessionId),
                    tone: .neutral,
                    enabled: true
                ))
            }
            if let proof = item.proof, proof.kind != .diffs && proof.kind != .constellation {
                actions.append(GoalActionSpec(
                    label: "Peek proof",
                    action: .peekFlowProof(proof),
                    tone: .subtle,
                    enabled: true
                ))
            }
            if !item.sessionId.isEmpty {
                actions.append(GoalActionSpec(
                    label: "Open Thread",
                    action: .selectSession(item.sessionId),
                    tone: .subtle,
                    enabled: true
                ))
            }
        }

        if showSnoozeAction {
            if item.snoozedUntil != nil {
                actions.append(GoalActionSpec(
                    label: "Unsnooze",
                    action: .unsnoozeFlowItem(item.id),
                    tone: .subtle,
                    enabled: true
                ))
            } else {
                actions.append(GoalActionSpec(
                    label: "Snooze 15m",
                    action: .snoozeFlowItem(itemId: item.id, revision: item.revision, durationMs: 900_000),
                    tone: .subtle,
                    enabled: true
                ))
            }
        }

        // Pre-measure action row wrapping
        let btnH: Float = 26
        let btnGap: Float = 8
        var actionWidths: [Float] = []
        actionWidths.reserveCapacity(actions.count)
        var simX: Float = 0
        var actionRows: Int = actions.isEmpty ? 0 : 1
        for spec in actions {
            let bw = min(innerW, max(48, Float(atlas.measureWidth(text: spec.label, role: .medium, sizePt: 11.8)) + 20))
            actionWidths.append(bw)
            if simX > 0 && simX + bw > innerW {
                simX = 0
                actionRows += 1
            }
            simX += bw + btnGap
        }
        let actionsTotalH: Float = actionRows > 0
            ? Float(actionRows) * btnH + Float(max(0, actionRows - 1)) * 6
            : 0

        // Compute exact total card height
        let headerRowH: Float = 18
        let titleBlockH: Float = Float(max(1, titleLines.count)) * titleLineH
        let summaryBlockH: Float = summaryLines.isEmpty ? 0 : (6 + Float(summaryLines.count) * summaryLineH)
        let receiptBlockH: Float = hasReceiptStrip ? (10 + receiptH) : 0
        let actionsBlockH: Float = actionsTotalH > 0 ? (12 + actionsTotalH) : 0
        let totalH: Float = padTop + headerRowH + 6 + titleBlockH + summaryBlockH + receiptBlockH + actionsBlockH + padBottom

        // Draw borderless flat tonal card (`radius: 12`, `borderWidth: 0`)
        UIPrimitives.drawSettingsGroup(
            ctx: ctx,
            x: x, y: y, w: width, h: totalH,
            radius: 12, opacity: alpha, clipPx: clipPx
        )

        // Semantic dot color & label color (emerald = verified, amber = blocked / budget reached, neutral/muted otherwise)
        let dotColor: SIMD4<Float>
        let stateInk: SIMD4<Float>
        switch pres.tone {
        case .verified:
            dotColor = pal.goodGreen
            stateInk = mixColor(
                SIMD4<Float>(0.38, 0.88, 0.62, 0.96),
                SIMD4<Float>(0.08, 0.50, 0.30, 0.96),
                pal.light
            )
        case .blocked, .exhausted:
            dotColor = pal.warnAmber
            stateInk = mixColor(
                SIMD4<Float>(0.98, 0.76, 0.42, 0.96),
                SIMD4<Float>(0.68, 0.40, 0.04, 0.96),
                pal.light
            )
        case .completed, .active:
            dotColor = pal.textSecondary
            stateInk = pal.textSecondary
        case .paused:
            dotColor = pal.textMuted
            stateInk = pal.textMuted
        }

        let innerX = x + padX
        var cy = y + padTop

        // 1. Header line: semantic dot + sentence-case state label + optional project name | right-aligned progress
        let progressW: Float = pres.progressLabel.map {
            Float(atlas.measureWidth(text: $0, role: .medium, sizePt: 11.0)) + 12
        } ?? 0
        ctx.addSolidRect(
            x: innerX, y: cy + 5.0, w: 6.5, h: 6.5,
            radius: 3.25, fill: dotColor,
            opacity: alpha * 0.96, clipPx: clipPx
        )
        let stateLabelX = innerX + 12
        let stateMaxW = CGFloat(max(44, innerW - 12 - progressW))
        let fittedState = atlas.truncateSingleLine(text: pres.stateLabel, role: .semibold, sizePt: 11.8, maxWidthPt: stateMaxW)
        let fittedStateW = Float(atlas.measureWidth(text: fittedState, role: .semibold, sizePt: 11.8))
        ctx.drawLine(
            fittedState,
            x: stateLabelX, y: cy + 1.0,
            role: .semibold, sizePt: 11.8,
            color: stateInk, opacity: alpha * 0.96, clipPx: clipPx
        )

        if showProjectInHeader && !item.projectName.isEmpty {
            let projX = stateLabelX + fittedStateW + 6
            let availProjW = innerX + innerW - progressW - projX
            if availProjW > 36 {
                let fittedProj = atlas.truncateSingleLine(
                    text: "· \(item.projectName)",
                    role: .regular, sizePt: 11.2,
                    maxWidthPt: CGFloat(availProjW)
                )
                ctx.drawLine(
                    fittedProj,
                    x: projX, y: cy + 1.2,
                    role: .regular, sizePt: 11.2,
                    color: pal.textMuted, opacity: alpha * 0.86, clipPx: clipPx
                )
            }
        }

        if let prog = pres.progressLabel {
            let pw = Float(atlas.measureWidth(text: prog, role: .medium, sizePt: 11.0))
            ctx.drawLine(
                prog,
                x: innerX + innerW - pw, y: cy + 1.5,
                role: .medium, sizePt: 11.0,
                color: pal.textMuted, opacity: alpha * 0.82, clipPx: clipPx
            )
        }
        cy += headerRowH + 6

        // 2. Clean title
        for ln in titleLines {
            ctx.drawLine(
                ln,
                x: innerX, y: cy,
                role: .semibold, sizePt: titleFontPt,
                color: pal.textPrimary, opacity: alpha * 0.98, clipPx: clipPx
            )
            cy += titleLineH
        }
        ctx.addAXStaticText(
            id: "flow:goal:\(item.id)",
            region: .slot,
            text: "\(pres.stateLabel): \(pres.cleanTitle)\(summaryText.isEmpty ? "" : " — \(summaryText)")",
            rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(y + padTop), width: CGFloat(innerW), height: CGFloat(headerRowH + 6 + titleBlockH))
        )

        // 3. Summary / blocker / budget reason
        if !summaryLines.isEmpty {
            cy += 6
            for ln in summaryLines {
                ctx.drawLine(
                    ln,
                    x: innerX, y: cy,
                    role: .regular, sizePt: 12.2,
                    color: pal.textSecondary, opacity: alpha * 0.90, clipPx: clipPx
                )
                cy += summaryLineH
            }
        }

        // 4. Optional host check receipt + blind audit verdict strip (borderless flat tonal inset)
        if hasReceiptStrip {
            cy += 10
            let stripFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.036),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.042),
                pal.light
            )
            ctx.addSolidRect(
                x: innerX, y: cy, w: innerW, h: receiptH,
                radius: 8, fill: stripFill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            var ry = cy + 8
            let rInnerX = innerX + 10
            let rInnerW = max(60, innerW - 20)

            if let checkStr = pres.checkSummary {
                let cDot: SIMD4<Float> = {
                    if item.goalCheckPassed == true { return pal.goodGreen }
                    if item.goalCheckPassed == false { return pal.badRose }
                    return pal.textMuted
                }()
                ctx.addSolidRect(
                    x: rInnerX, y: ry + 4.5, w: 5.5, h: 5.5,
                    radius: 2.75, fill: cDot, opacity: alpha * 0.94, clipPx: clipPx
                )
                let fittedCheck = atlas.truncateSingleLine(
                    text: checkStr,
                    role: .mono, sizePt: 10.8,
                    maxWidthPt: CGFloat(max(40, rInnerW - 12))
                )
                ctx.drawLine(
                    fittedCheck,
                    x: rInnerX + 11, y: ry + 0.5,
                    role: .mono, sizePt: 10.8,
                    color: pal.textSecondary, opacity: alpha * 0.94, clipPx: clipPx
                )
                ry += 16

                if hasCheckOutput {
                    let fittedOut = atlas.truncateSingleLine(
                        text: checkOutputText,
                        role: .mono, sizePt: 10.2,
                        maxWidthPt: CGFloat(max(40, rInnerW - 12))
                    )
                    ctx.drawLine(
                        fittedOut,
                        x: rInnerX + 11, y: ry + 0.5,
                        role: .mono, sizePt: 10.2,
                        color: pal.textSecondary, opacity: alpha * 0.78, clipPx: clipPx
                    )
                    ry += 15
                }
            }

            if let auditStr = pres.auditSummary {
                if hasCheckLine { ry += 4 }
                let aDot: SIMD4<Float> = (item.goalAuditVerdict == "approved") ? pal.goodGreen : pal.warnAmber
                ctx.addSolidRect(
                    x: rInnerX, y: ry + 4.5, w: 5.5, h: 5.5,
                    radius: 2.75, fill: aDot, opacity: alpha * 0.94, clipPx: clipPx
                )
                let fittedAudit = atlas.truncateSingleLine(
                    text: auditStr,
                    role: .medium, sizePt: 11.0,
                    maxWidthPt: CGFloat(max(40, rInnerW - 12))
                )
                ctx.drawLine(
                    fittedAudit,
                    x: rInnerX + 11, y: ry + 0.5,
                    role: .medium, sizePt: 11.0,
                    color: pal.textSecondary, opacity: alpha * 0.94, clipPx: clipPx
                )
            }
            cy += receiptH
        }

        // 5. Borderless hover-reactive 1-click action row (`borderWidth: 0`)
        if !actions.isEmpty {
            cy += 12
            var bx = innerX
            var by = cy
            for (idx, spec) in actions.enumerated() {
                let bw = actionWidths[idx]
                if bx > innerX && bx + bw > innerX + innerW {
                    bx = innerX
                    by += btnH + 6
                }
                let btnRect = CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(bw), height: CGFloat(btnH))
                let hovered = spec.enabled && (state.hoverPointPt.map { btnRect.contains($0) } ?? false)
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: spec.label,
                    x: bx, y: by, w: bw, h: btnH,
                    tone: spec.tone,
                    hovered: hovered,
                    enabled: spec.enabled,
                    opacity: alpha,
                    fontSizePt: 11.8,
                    clipPx: clipPx
                )
                if let action = spec.action {
                    appendHit(
                        btnRect,
                        action: action,
                        label: "\(spec.label) — \(pres.cleanTitle)",
                        isEnabled: spec.enabled
                    )
                }
                bx += bw + btnGap
            }
        }

        return totalH
    }

    // MARK: - Overview Mode Lane Renderer

    private static func renderOverviewLane(
        ctx: RenderContext,
        state: WorkspaceState,
        title: String,
        laneState: FlowStreamState,
        streams: [FlowStreamModel],
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isTouch: Bool = false
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cy = y

        func appendHit(_ rect: CGRect, action: HitAction, label: String) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot))
        }

        UIPrimitives.drawFieldLabel(
            ctx: ctx,
            text: title,
            x: x, y: cy,
            opacity: alpha * 0.92, clipPx: clipPx
        )
        cy += 20

        let rowH: Float = 62
        let groupH = Float(streams.count) * rowH
        UIPrimitives.drawSettingsGroup(
            ctx: ctx,
            x: x, y: cy, w: width, h: groupH,
            radius: 12, opacity: alpha, clipPx: clipPx
        )

        let selectedFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.068),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.058),
            pal.light
        )
        let dotColor: SIMD4<Float> = {
            switch laneState {
            case .needsYou: return pal.warnAmber
            case .working: return mixColor(SIMD4<Float>(0.92, 0.93, 0.96, 0.85), SIMD4<Float>(0.18, 0.19, 0.22, 0.80), pal.light)
            case .ready: return pal.goodGreen
            case .idle: return pal.textMuted
            }
        }()

        for (idx, stream) in streams.enumerated() {
            let ry = cy + Float(idx) * rowH
            if idx > 0 {
                UIPrimitives.drawSettingsRowDivider(
                    ctx: ctx, x: x, y: ry, w: width,
                    insetX: 14, opacity: alpha, clipPx: clipPx
                )
            }

            let isSelected = (state.selectedFlowItemId == stream.sessionId)
            if isSelected {
                let r: Float = streams.count == 1 ? 12 : 8
                ctx.addSolidRect(
                    x: x + 3, y: ry + 3, w: max(4, width - 6), h: max(4, rowH - 6),
                    radius: r, fill: selectedFill,
                    border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
            }

            // Right-aligned quiet actions: "Peek" (when proof != nil), "Blind audit" (ready & canBlindAudit), and "Open"
            let showBlindAudit = (laneState == .ready && stream.canBlindAudit)
            let isAuditing = showBlindAudit && state.blindAuditLaunchingSessionIds.contains(stream.sessionId)
            let auditLabel = isAuditing ? "Auditing…" : "Blind audit"
            let openW: Float = 52
            let auditW: Float = showBlindAudit
                ? max(78, Float(atlas.measureWidth(text: auditLabel, role: .medium, sizePt: 12.0)) + 20)
                : 0
            let peekW: Float = stream.proof != nil ? 52 : 0
            var actionsTotalW: Float = openW
            if showBlindAudit { actionsTotalW += auditW + 6 }
            if stream.proof != nil { actionsTotalW += peekW + 6 }
            let actionsStartX = x + width - 12 - actionsTotalW

            // Row selection hit region (registered first so trailing action buttons take precedence in reverse hit order)
            appendHit(
                CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(rowH)),
                action: .selectFlowItem(stream.sessionId),
                label: stream.title
            )

            // Status dot
            ctx.addSolidRect(
                x: x + 14, y: ry + 16, w: 6.5, h: 6.5,
                radius: 3.25, fill: dotColor,
                opacity: alpha * 0.94, clipPx: clipPx
            )

            // Title + optional worker count whisper
            let textX = x + 28
            let workerLabel: String? = stream.workerCount > 1 ? "\(stream.workerCount) workers" : nil
            let workerW: Float = workerLabel.map { Float(atlas.measureWidth(text: $0, role: .regular, sizePt: 11.0)) + 10 } ?? 0
            let titleMaxW = CGFloat(max(50, actionsStartX - textX - 10 - workerW))
            let fittedTitle = atlas.truncateSingleLine(
                text: stream.title,
                role: isSelected ? .semibold : .medium,
                sizePt: 13.0,
                maxWidthPt: titleMaxW
            )
            let fittedTitleW = Float(atlas.measureWidth(text: fittedTitle, role: isSelected ? .semibold : .medium, sizePt: 13.0))
            ctx.drawLine(
                fittedTitle,
                x: textX, y: ry + 11,
                role: isSelected ? .semibold : .medium, sizePt: 13.0,
                color: pal.textPrimary, opacity: alpha * 0.96, clipPx: clipPx
            )
            ctx.addAXStaticText(
                id: "flow:stream:\(stream.sessionId)",
                region: .slot,
                text: "\(stream.title)\(stream.summary.isEmpty ? "" : " — \(stream.summary)")",
                rectPt: CGRect(x: CGFloat(textX), y: CGFloat(ry + 8), width: titleMaxW, height: 42)
            )
            if let wl = workerLabel {
                ctx.drawLine(
                    wl,
                    x: min(actionsStartX - workerW + 2, textX + fittedTitleW + 8),
                    y: ry + 12.5,
                    role: .regular, sizePt: 11.0,
                    color: pal.textMuted, opacity: alpha * 0.80, clipPx: clipPx
                )
            }

            // Subtitle: project name + concise summary or ephemeral working step
            let detailText: String = {
                let rawStep = stream.ephemeralStep?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let rawSum = stream.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                let body = (laneState == .working && !rawStep.isEmpty) ? rawStep : rawSum
                if stream.projectName.isEmpty { return body }
                if body.isEmpty { return stream.projectName }
                return "\(stream.projectName) · \(body)"
            }()
            let subMaxW = CGFloat(max(50, actionsStartX - textX - 10))
            let fittedSub = atlas.truncateSingleLine(
                text: detailText,
                role: .regular,
                sizePt: 11.5,
                maxWidthPt: subMaxW
            )
            ctx.drawLine(
                fittedSub,
                x: textX, y: ry + 33,
                role: .regular, sizePt: 11.5,
                color: pal.textMuted, opacity: alpha * 0.88, clipPx: clipPx
            )

            // Quiet "Peek" + "Blind audit" + "Open" buttons
            var ax = actionsStartX
            let ay = ry + (rowH - 26) * 0.5
            if let proof = stream.proof {
                let pRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Peek",
                    x: ax, y: ay, w: peekW, h: 26,
                    tone: .neutral, clipPx: clipPx
                )
                appendHit(pRect, action: .peekFlowProof(proof), label: "Peek \(proof.label)")
                ax += peekW + 6
            }
            if showBlindAudit {
                let aRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: auditLabel,
                    x: ax, y: ay, w: auditW, h: 26,
                    tone: isAuditing ? .subtle : .neutral, clipPx: clipPx
                )
                if !isAuditing {
                    appendHit(
                        aRect,
                        action: .launchFlowBlindAudit(sessionId: stream.sessionId, sourceBackend: stream.backend),
                        label: "Blind audit \(stream.title)"
                    )
                }
                ax += auditW + 6
            }
            let oRect = UIPrimitives.drawQuietButton(
                ctx: ctx, label: "Open",
                x: ax, y: ay, w: openW, h: 26,
                tone: .subtle, clipPx: clipPx
            )
            appendHit(oRect, action: .selectSession(stream.sessionId), label: "Open \(stream.title)")
        }

        cy += groupH
        return cy - y
    }

    // MARK: - Calm Catch-Up Brief Card

    private static func renderCatchUpBriefCard(
        ctx: RenderContext,
        state: WorkspaceState,
        digest: FlowDigestModel,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isTouch: Bool = false
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let visibleWorkItems = Array(digest.workBriefItems.prefix(5))
        let visibleHighlights = visibleWorkItems.isEmpty ? Array(digest.highlights.prefix(3)) : []
        let rowCount = visibleWorkItems.isEmpty ? visibleHighlights.count : visibleWorkItems.count
        guard rowCount > 0 else { return 0 }

        func appendHit(_ rect: CGRect, action: HitAction, label: String) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot))
        }

        let headerH: Float = isTouch ? 44 : 38
        let rowH: Float = 48
        let totalH = headerH + Float(rowCount) * rowH

        UIPrimitives.drawSettingsGroup(
            ctx: ctx,
            x: x, y: y, w: width, h: totalH,
            radius: 12, opacity: alpha, clipPx: clipPx
        )

        // Header row: "Catch-up brief" + quiet borderless "Speak brief" button + quiet `×` close
        let closeBtnSz: Float = isTouch ? 44 : 24
        let closeBtnX = x + width - (isTouch ? 4 : 10) - closeBtnSz
        let closeBtnY = y + (headerH - closeBtnSz) * 0.5
        let closeBtnRect = CGRect(x: CGFloat(closeBtnX), y: CGFloat(closeBtnY), width: CGFloat(closeBtnSz), height: CGFloat(closeBtnSz))
        let closeW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 13.5))
        ctx.drawLine(
            "×",
            x: closeBtnX + (closeBtnSz - closeW) * 0.5,
            y: closeBtnY + (closeBtnSz - 16.2) * 0.5,
            role: .medium, sizePt: 13.5,
            color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
        )
        appendHit(closeBtnRect, action: .toggleFlowCatchUp, label: "Close Catch-Up Brief")

        let speakLabel = "Speak brief"
        let speakW = min(max(82, Float(atlas.measureWidth(text: speakLabel, role: .medium, sizePt: 11.8)) + 20), max(82, width * 0.38))
        let speakX = closeBtnX - 6 - speakW
        let speakVisualH: Float = isTouch ? 32 : 24
        let speakY = y + (headerH - speakVisualH) * 0.5
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: speakLabel,
            x: speakX, y: speakY, w: speakW, h: speakVisualH,
            tone: .neutral, clipPx: clipPx
        )
        let speakHit = isTouch
            ? CGRect(x: CGFloat(speakX), y: CGFloat(y), width: CGFloat(max(44, speakW)), height: CGFloat(max(44, headerH)))
            : CGRect(x: CGFloat(speakX), y: CGFloat(speakY), width: CGFloat(speakW), height: CGFloat(speakVisualH))
        appendHit(speakHit, action: .speakFlowCatchUp, label: "Speak brief")

        let titleStr: String = {
            if let rev = digest.reviewWorkCount, rev > 0 {
                return "Catch-up brief · \(rev) to review"
            }
            if digest.readyCount > 0 {
                return "Catch-up brief · \(digest.readyCount) ready"
            }
            return "Catch-up brief"
        }()
        let fittedHeader = atlas.truncateSingleLine(
            text: titleStr,
            role: .semibold,
            sizePt: 12.2,
            maxWidthPt: CGFloat(max(40, speakX - x - 24))
        )
        ctx.drawLine(
            fittedHeader,
            x: x + 14, y: y + 11.5,
            role: .semibold, sizePt: 12.2,
            color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx
        )

        let hoverFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.055),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.048),
            pal.light
        )

        if !visibleWorkItems.isEmpty {
            for (idx, item) in visibleWorkItems.enumerated() {
                let ry = y + headerH + Float(idx) * rowH
                UIPrimitives.drawSettingsRowDivider(
                    ctx: ctx, x: x, y: ry, w: width,
                    insetX: 14, opacity: alpha, clipPx: clipPx
                )

                let rowRect = CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(rowH))
                if let hp = state.hoverPointPt, rowRect.contains(hp) {
                    let r: Float = (idx == visibleWorkItems.count - 1) ? 10 : 6
                    ctx.addSolidRect(
                        x: x + 3, y: ry + 2, w: max(4, width - 6), h: max(4, rowH - 4),
                        radius: r, fill: hoverFill, border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clipPx
                    )
                }

                // Semantic dot: amber strictly for needs_you, muted for live working, green for verified review, neutral otherwise
                let dotColor: SIMD4<Float> = {
                    if item.derivedState == "needs_you" { return pal.warnAmber }
                    if item.derivedState == "working" { return pal.textMuted }
                    if (item.derivedState == "review" || item.status == "review") && item.verified == true { return pal.goodGreen }
                    if item.derivedState == "blocked" || item.status == "blocked" { return pal.textSecondary }
                    return pal.textMuted
                }()
                ctx.addSolidRect(
                    x: x + 14, y: ry + 13.5, w: 6, h: 6,
                    radius: 3, fill: dotColor, opacity: alpha * 0.92, clipPx: clipPx
                )

                let textX = x + 28
                let projRaw = item.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
                let projMaxW = CGFloat(min(120, max(44, width * 0.28)))
                let projText = projRaw.isEmpty
                    ? ""
                    : atlas.truncateSingleLine(text: projRaw, role: .regular, sizePt: 11.0, maxWidthPt: projMaxW)
                let projW: Float = projText.isEmpty ? 0 : (Float(atlas.measureWidth(text: projText, role: .regular, sizePt: 11.0)) + 10)
                let titleMaxW = CGFloat(max(40, (x + width - 14) - textX - projW))
                let ordPrefix = item.ordinal > 0 ? "\(item.ordinal). " : ""
                let fittedTitle = atlas.truncateSingleLine(
                    text: "\(ordPrefix)\(item.label.isEmpty ? "Work item" : item.label)",
                    role: .medium, sizePt: 12.5, maxWidthPt: titleMaxW
                )
                ctx.drawLine(
                    fittedTitle,
                    x: textX, y: ry + 8.5,
                    role: .medium, sizePt: 12.5,
                    color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx
                )
                if !projText.isEmpty {
                    let actualProjW = Float(atlas.measureWidth(text: projText, role: .regular, sizePt: 11.0))
                    ctx.drawLine(
                        projText,
                        x: x + width - 14 - actualProjW, y: ry + 9.5,
                        role: .regular, sizePt: 11.0,
                        color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                    )
                }

                let subText: String = {
                    if item.derivedState == "needs_you" { return "Needs your input" }
                    if item.derivedState == "working" { return "Running in background" }
                    if item.derivedState == "blocked" || item.status == "blocked" { return "Blocked · waiting on input" }
                    if item.derivedState == "review" || item.status == "review" {
                        if item.verified == true && item.hasUnlandedWorktree == true { return "Verified · unlanded branch" }
                        if item.verified == true { return "Verified · ready to review" }
                        if item.hasUnlandedWorktree == true { return "Ready to review · unlanded branch" }
                        return "Ready to review"
                    }
                    if item.status == "done" { return "Recently shipped" }
                    return "In progress"
                }()
                let fittedSub = atlas.truncateSingleLine(
                    text: subText,
                    role: .regular, sizePt: 11.3,
                    maxWidthPt: CGFloat(max(40, (x + width - 14) - textX))
                )
                ctx.drawLine(
                    fittedSub,
                    x: textX, y: ry + 26.5,
                    role: .regular, sizePt: 11.3,
                    color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                )

                if !item.workId.isEmpty {
                    appendHit(rowRect, action: .workSurfaceAction(.openWorkDetail(item.workId)), label: "Open \(item.label)")
                }
            }
            return totalH
        }

        for (idx, h) in visibleHighlights.enumerated() {
            let ry = y + headerH + Float(idx) * rowH
            UIPrimitives.drawSettingsRowDivider(
                ctx: ctx, x: x, y: ry, w: width,
                insetX: 14, opacity: alpha, clipPx: clipPx
            )

            let rowRect = CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(rowH))
            if let hp = state.hoverPointPt, rowRect.contains(hp) {
                let r: Float = (idx == visibleHighlights.count - 1) ? 10 : 6
                ctx.addSolidRect(
                    x: x + 3, y: ry + 2, w: max(4, width - 6), h: max(4, rowH - 4),
                    radius: r, fill: hoverFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
            }

            let dotColor: SIMD4<Float> = {
                switch h.kind {
                case "needs_you": return pal.warnAmber
                case "ready": return pal.goodGreen
                case "decision": return pal.textSecondary
                default: return pal.textMuted
                }
            }()
            ctx.addSolidRect(
                x: x + 14, y: ry + 13.5, w: 6, h: 6,
                radius: 3, fill: dotColor, opacity: alpha * 0.92, clipPx: clipPx
            )

            let textX = x + 28
            let projRaw = h.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            let projMaxW = CGFloat(min(120, max(44, width * 0.28)))
            let projText = projRaw.isEmpty
                ? ""
                : atlas.truncateSingleLine(text: projRaw, role: .regular, sizePt: 11.0, maxWidthPt: projMaxW)
            let projW: Float = projText.isEmpty ? 0 : (Float(atlas.measureWidth(text: projText, role: .regular, sizePt: 11.0)) + 10)
            let titleMaxW = CGFloat(max(40, (x + width - 14) - textX - projW))
            let fittedTitle = atlas.truncateSingleLine(
                text: h.title.isEmpty ? "Update" : h.title,
                role: .medium, sizePt: 12.5, maxWidthPt: titleMaxW
            )
            ctx.drawLine(
                fittedTitle,
                x: textX, y: ry + 8.5,
                role: .medium, sizePt: 12.5,
                color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx
            )
            if !projText.isEmpty {
                let actualProjW = Float(atlas.measureWidth(text: projText, role: .regular, sizePt: 11.0))
                ctx.drawLine(
                    projText,
                    x: x + width - 14 - actualProjW, y: ry + 9.5,
                    role: .regular, sizePt: 11.0,
                    color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                )
            }

            let sumText = h.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sumText.isEmpty {
                let fittedSum = atlas.truncateSingleLine(
                    text: sumText,
                    role: .regular, sizePt: 11.3,
                    maxWidthPt: CGFloat(max(40, (x + width - 14) - textX))
                )
                ctx.drawLine(
                    fittedSum,
                    x: textX, y: ry + 26.5,
                    role: .regular, sizePt: 11.3,
                    color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                )
            }

            if let workId = h.workId, !workId.isEmpty {
                appendHit(rowRect, action: .workSurfaceAction(.openWorkDetail(workId)), label: "Open \(h.title)")
            } else if !h.sessionId.isEmpty {
                appendHit(rowRect, action: .selectSession(h.sessionId), label: "Open \(h.title)")
            }
        }

        return totalH
    }
}
