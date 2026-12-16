import Foundation
import CoreGraphics
import simd

/// Pure-Metal, AppKit-free Calm Dynamically Adaptive Flow Surface (`Flow` companion slot).
///
/// Enforces Superspace's Quiet Obsidian Sci-Fi & Nordic Daylight standard:
/// - 100% borderless open-canvas layout with content-hugging `ContentBlurLayer` (`mode == 5`)
/// - Zero ALL-CAPS tracked labels, zero shortcut keycap badges, neutral monochrome controls
/// - Warm amber reserved strictly for semantic `Needs you` indicators
/// - Focus Mode: ADHD single-focus triage tracked strictly by stable item ID (`selectedFlowItemId`),
///   reusing `ApprovalCardView.renderInline` and `NativeSurfaceView.renderDecisionCard`, settling
///   serenely to Decision Zero (`"All clear — N agents working quietly"`).
/// - Overview Mode: Linear-grade monochrome workstream lanes (`Needs you`, `Working`, `Ready to review`)
///   inside `UIPrimitives.drawSettingsGroup` with inset `0.5pt` hairlines and quiet `Peek` / `Open` actions.
public enum FlowSurfaceView {
    /// Computes calm, truthful Focus empty-state copy (`"No decisions waiting"`) plus an optional
    /// quiet clickable Work link when Work has ready-to-review or stuck items waiting.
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

        let isNarrowSlot = fw < 500
        let maxStageW: Float = (state.flowDisplayMode == .overview) ? 840 : 700
        let contentW = min(max(200, fw - (isNarrowSlot ? 28 : 44)), maxStageW)
        let leftX = fx + (fw - contentW) * 0.5
        let isCompactWorkDetail = isCompactPhone && state.flowDisplayMode == .work && state.activeWorkDetailId != nil
        let topOffset: Float = (isFullscreenSlot && expClamped > 0.4)
            ? (16 + safeTopInset)
            : (isCompactPhone ? 2 : 12)
        let cloudOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
        ctx.addCloudRegion(x: leftX - 10, y: fy + topOffset - 4, w: contentW + 20, h: max(84, fh - topOffset - 12), radius: 28, opacity: cloudOpacity)

        // Fixed calm header:
        // - On compact phone, the top posture bar already highlights `Flow`, so collapse the redundant
        //   `"Flow"` page-title row: place `[Focus | Work]` + quiet `Brief` compactly on ONE sleek row
        //   (and collapse completely when drilled into `WorkDetailView` which owns its own top bar!).
        let isTouchFirst = isCompactPhone || !state.supportsLocalDesktopPreviews
        let headerH: Float = isCompactWorkDetail ? 0 : (isCompactPhone ? 40 : (isTouchFirst ? 44 : 36))
        let headerY = fy + topOffset
        let canHit = (alpha > 0.5)

        let showBriefControl = (state.activeWorkDetailId == nil)
        let digestHighlights = showBriefControl ? (state.effectiveFlowSnapshot?.digest?.highlights ?? []) : []
        let digestWorkBriefItems = showBriefControl ? (state.effectiveFlowSnapshot?.digest?.workBriefItems ?? []) : []
        let hasBriefContent = !digestWorkBriefItems.isEmpty || !digestHighlights.isEmpty
        var briefRenderedInHeader = false

        if !isCompactWorkDetail {
            if !isCompactPhone {
                ctx.drawLine(
                    "Flow",
                    x: leftX, y: headerY + (headerH - 20.4) * 0.5,
                    role: .semibold, sizePt: 17,
                    color: pal.textPrimary, opacity: alpha, clipPx: clip
                )
            }

            // Borderless circular `×` close button (`24×24`, omitted on compact phone where top bar owns posture switching)
            let closeSize: Float = 24
            let closeX = leftX + contentW - closeSize
            if !isCompactPhone {
                let closeY = headerY + 5
                let closeFill = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.075),
                    SIMD4<Float>(0.07, 0.07, 0.08, 0.060),
                    pal.light
                )
                ctx.addSolidRect(
                    x: closeX, y: closeY, w: closeSize, h: closeSize,
                    radius: 12, fill: closeFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clip
                )
                let closeGlyph = "×"
                let closeGlyphW = Float(atlas.measureWidth(text: closeGlyph, role: .medium, sizePt: 14))
                ctx.drawLine(
                    closeGlyph,
                    x: closeX + (closeSize - closeGlyphW) * 0.5,
                    y: closeY + (closeSize - 16.8) * 0.5,
                    role: .medium, sizePt: 14,
                    color: pal.textMuted, opacity: alpha * 0.90, clipPx: clip
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(closeX), y: CGFloat(closeY), width: CGFloat(closeSize), height: CGFloat(closeSize)),
                        action: .closeFlowSlot,
                        accessibilityLabel: "Close Flow",
                        region: .slot
                    ))
                }
            }
            ctx.addAXStaticText(
                id: "flow:heading",
                region: .slot,
                text: "Flow",
                rectPt: CGRect(x: CGFloat(leftX), y: CGFloat(headerY), width: 120, height: 24),
                isHeading: true
            )

            // Borderless Apple segmented switch `Focus | Work`
            let segW: Float = isCompactPhone
                ? min(148, max(124, contentW * 0.46))
                : min(isTouchFirst ? 156 : 144, max(124, contentW - 96))
            let segX = isCompactPhone
                ? leftX
                : max(leftX + 52, closeX - segW - 10)
            let segH: Float = isCompactPhone ? 30 : (isTouchFirst ? 32 : 28)
            let segY = headerY + (headerH - segH) * 0.5
            let segIndex = (state.flowDisplayMode == .focus) ? 0 : 1
            let segRects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Focus", "Work"],
                selectedIndex: segIndex,
                amberIndex: nil,
                x: segX, y: segY, w: segW, h: segH,
                clipPx: clip
            )
            if canHit && segRects.count == 2 {
                let focusHit = isTouchFirst
                    ? CGRect(x: segRects[0].minX, y: CGFloat(headerY), width: segRects[0].width, height: CGFloat(max(44, headerH)))
                    : segRects[0]
                let workHit = isTouchFirst
                    ? CGRect(x: segRects[1].minX, y: CGFloat(headerY), width: segRects[1].width, height: CGFloat(max(44, headerH)))
                    : segRects[1]
                ctx.hitRegions.append(HitRegion(rectPt: focusHit, action: .setFlowDisplayMode(.focus), accessibilityLabel: "Flow Focus mode", region: .slot, semantics: .tab(selected: segIndex == 0, groupId: "flow-mode")))
                ctx.hitRegions.append(HitRegion(rectPt: workHit, action: .setFlowDisplayMode(.work), accessibilityLabel: "Flow Work mode", region: .slot, semantics: .tab(selected: segIndex == 1, groupId: "flow-mode")))
            }

            // Quiet right-aligned controls on compact phone (or left of `Focus | Work` on desktop)
            var compactRightCursorX = leftX + contentW

            // Quiet borderless monochrome `Follow` toggle pill — shown ONLY in `Focus` mode so `Work` stays ultra-calm!
            var followRenderedInHeader = false
            var followX: Float = segX
            if state.flowDisplayMode == .focus {
                let followOn = state.followProofEnabled
                let followLabel = "Follow"
                let followRole: FontRole = followOn ? .medium : .regular
                let followTextW = Float(atlas.measureWidth(text: followLabel, role: followRole, sizePt: 11.5))
                let followDotSpace: Float = followOn ? 10.0 : 0.0
                let followW: Float = followTextW + followDotSpace + 20.0
                let followH: Float = isCompactPhone ? 30 : 26
                followX = isCompactPhone ? (compactRightCursorX - followW) : (segX - followW - 8)
                let followY = headerY + (headerH - followH) * 0.5
                let minAllowedX = isCompactPhone ? (segX + segW + 8) : (leftX + 48)
                if followX >= minAllowedX {
                    followRenderedInHeader = true
                    if isCompactPhone {
                        compactRightCursorX = followX - 8
                    }
                    let followRect = CGRect(x: CGFloat(followX), y: CGFloat(followY), width: CGFloat(followW), height: CGFloat(followH))
                    let followHitRect = isCompactPhone
                        ? CGRect(x: CGFloat(followX), y: CGFloat(headerY), width: CGFloat(max(44, followW)), height: CGFloat(max(44, headerH)))
                        : followRect
                    let isHoveringFollow = state.hoverPointPt.map { followRect.contains($0) } ?? false
                    let followFill: SIMD4<Float> = followOn
                        ? mixColor(SIMD4<Float>(1, 1, 1, isHoveringFollow ? 0.19 : 0.15), SIMD4<Float>(0.07, 0.07, 0.08, isHoveringFollow ? 0.15 : 0.115), pal.light)
                        : mixColor(SIMD4<Float>(1, 1, 1, isHoveringFollow ? 0.095 : 0.055), SIMD4<Float>(0.07, 0.07, 0.08, isHoveringFollow ? 0.080 : 0.045), pal.light)
                    ctx.addSolidRect(
                        x: followX, y: followY, w: followW, h: followH,
                        radius: followH * 0.5, fill: followFill,
                        border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clip
                    )
                    var tx = followX + 10
                    if followOn {
                        ctx.addSolidRect(
                            x: tx, y: followY + (followH - 5.0) * 0.5, w: 5.0, h: 5.0,
                            radius: 2.5, fill: pal.textPrimary,
                            opacity: alpha * 0.90, clipPx: clip
                        )
                        tx += followDotSpace
                    }
                    ctx.drawLine(
                        followLabel,
                        x: tx, y: followY + (followH - 13.8) * 0.5,
                        role: followRole, sizePt: 11.5,
                        color: followOn ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                        opacity: alpha,
                        clipPx: clip
                    )
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: followHitRect,
                            action: .toggleFollowProof,
                            accessibilityLabel: followOn ? "Follow Living Proof On" : "Follow Living Proof",
                            region: .slot,
                            semantics: .switchToggle(isOn: followOn)
                        ))
                    }
                }
            }

            // Quiet borderless `Brief` Catch-Up toggle pill (rendered ONLY when host digest has Work brief items or highlights and not inside WorkDetailView)
            if hasBriefContent {
                let briefOpen = state.flowCatchUpExpanded
                let briefLabel = "Brief"
                let briefRole: FontRole = briefOpen ? .medium : .regular
                let briefTextW = Float(atlas.measureWidth(text: briefLabel, role: briefRole, sizePt: 11.5))
                let briefW: Float = briefTextW + 20.0
                let briefH: Float = isCompactPhone ? 30 : 26
                let briefAnchorX = isCompactPhone ? compactRightCursorX : (followRenderedInHeader ? followX : segX)
                let briefX = isCompactPhone ? (briefAnchorX - briefW) : (briefAnchorX - briefW - 8)
                let briefY = headerY + (headerH - briefH) * 0.5
                let minAllowedX = isCompactPhone ? (segX + segW + 8) : (leftX + 46)
                if briefX >= minAllowedX {
                    briefRenderedInHeader = true
                    let briefRect = CGRect(x: CGFloat(briefX), y: CGFloat(briefY), width: CGFloat(briefW), height: CGFloat(briefH))
                    let briefHitRect = isCompactPhone
                        ? CGRect(x: CGFloat(briefX), y: CGFloat(headerY), width: CGFloat(max(44, briefW)), height: CGFloat(max(44, headerH)))
                        : briefRect
                    let isHoveringBrief = state.hoverPointPt.map { briefRect.contains($0) } ?? false
                    let briefFill: SIMD4<Float> = briefOpen
                        ? mixColor(SIMD4<Float>(1, 1, 1, isHoveringBrief ? 0.19 : 0.15), SIMD4<Float>(0.07, 0.07, 0.08, isHoveringBrief ? 0.15 : 0.115), pal.light)
                        : mixColor(SIMD4<Float>(1, 1, 1, isHoveringBrief ? 0.095 : 0.055), SIMD4<Float>(0.07, 0.07, 0.08, isHoveringBrief ? 0.080 : 0.045), pal.light)
                    ctx.addSolidRect(
                        x: briefX, y: briefY, w: briefW, h: briefH,
                        radius: briefH * 0.5, fill: briefFill,
                        border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clip
                    )
                    ctx.drawLine(
                        briefLabel,
                        x: briefX + 10, y: briefY + (briefH - 13.8) * 0.5,
                        role: briefRole, sizePt: 11.5,
                        color: briefOpen ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                        opacity: alpha,
                        clipPx: clip
                    )
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: briefHitRect,
                            action: .toggleFlowCatchUp,
                            accessibilityLabel: briefOpen ? "Hide Catch-Up Brief" : "Show Catch-Up Brief",
                            region: .slot,
                            semantics: .switchToggle(isOn: briefOpen)
                        ))
                    }
                }
            }
        }

        let headerGap: Float = isCompactWorkDetail ? 0 : (isCompactPhone ? 4 : 8)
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

        guard let snapshot = state.effectiveFlowSnapshot else {
            // Serene empty state while connecting or before any Flow snapshot has arrived
            let emptyY = bodyTopY + max(24, (bodyH - 54) * 0.38)
            let msg = "All clear"
            let msgW = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 15))
            ctx.drawLine(
                msg,
                x: leftX + max(0, (contentW - msgW) * 0.5),
                y: emptyY,
                role: .medium, sizePt: 15,
                color: pal.textSecondary, opacity: alpha * 0.92, clipPx: bodyClip
            )
            let sub = state.connected ? "Everything is quiet across your workspace." : "Connect to your host to see live agent flow."
            let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12, maxWidthPt: CGFloat(contentW))
            let subW = Float(atlas.measureWidth(text: fitSub, role: .regular, sizePt: 12))
            ctx.drawLine(
                fitSub,
                x: leftX + max(0, (contentW - subW) * 0.5),
                y: emptyY + 24,
                role: .regular, sizePt: 12,
                color: pal.textMuted, opacity: alpha * 0.84, clipPx: bodyClip
            )
            return 0
        }

        var scrollVP = ScrollViewport(contentHeight: 0, viewportHeight: bodyH, scrollOffset: Float(state.flowScrollY))
        var cursorY: Float = isCompactPhone ? 2 : 6

        func drawY(_ cy: Float) -> Float { bodyTopY + cy - scrollVP.scrollOffset }

        // Narrow-slot fallback: keep `Brief` accessible even when header width is tight
        if hasBriefContent && !briefRenderedInHeader {
            let briefOpen = state.flowCatchUpExpanded
            let briefLabel = briefOpen ? "Hide brief" : "Catch-up brief"
            let briefW = min(contentW, Float(atlas.measureWidth(text: briefLabel, role: .medium, sizePt: 11.5)) + 20.0)
            let briefH: Float = 26
            let by = drawY(cursorY)
            let briefRect = CGRect(x: CGFloat(leftX), y: CGFloat(by), width: CGFloat(briefW), height: CGFloat(briefH))
            let briefFill: SIMD4<Float> = briefOpen
                ? mixColor(SIMD4<Float>(1, 1, 1, 0.15), SIMD4<Float>(0.07, 0.07, 0.08, 0.115), pal.light)
                : mixColor(SIMD4<Float>(1, 1, 1, 0.06), SIMD4<Float>(0.07, 0.07, 0.08, 0.05), pal.light)
            ctx.addSolidRect(
                x: leftX, y: by, w: briefW, h: briefH,
                radius: briefH * 0.5, fill: briefFill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: bodyClip
            )
            ctx.drawLine(
                briefLabel,
                x: leftX + 10, y: by + 6.0,
                role: .medium, sizePt: 11.5,
                color: briefOpen ? pal.textPrimary : pal.textMuted,
                opacity: alpha * (briefOpen ? 0.96 : 0.86),
                clipPx: bodyClip
            )
            appendBodyHit(briefRect, action: .toggleFlowCatchUp, label: briefOpen ? "Hide Catch-Up Brief" : "Show Catch-Up Brief")
            cursorY += briefH + 10
        }

        // Optional expanded Calm Catch-Up Brief card (hidden while WorkDetailView is open so no undismissable card persists)
        if state.activeWorkDetailId == nil,
           state.flowCatchUpExpanded,
           let digest = snapshot.digest,
           (!digest.workBriefItems.isEmpty || !digest.highlights.isEmpty) {
            let briefCardH = renderCatchUpBriefCard(
                ctx: ctx,
                state: state,
                digest: digest,
                x: leftX,
                y: drawY(cursorY),
                width: contentW,
                alpha: alpha,
                clipPx: bodyClip,
                hitClipRect: bodyViewportRect,
                canHit: canHit
            )
            cursorY += briefCardH + 14
        }

        switch state.flowDisplayMode {
        case .focus:
            // 1. Dissolving "Resolved by worker" whisper banner when an active focus item was withdrawn
            if let banner = state.withdrawnBannerItem {
                let bannerPresence = Float(clamp01(state.flowBannerSpring.position))
                if bannerPresence > 0.02 {
                    let bAlpha = alpha * bannerPresence
                    let bannerH: Float = 30
                    let y = drawY(cursorY)
                    let bannerFill = mixColor(
                        SIMD4<Float>(1, 1, 1, 0.062),
                        SIMD4<Float>(0.07, 0.07, 0.08, 0.056),
                        pal.light
                    )
                    ctx.addSolidRect(
                        x: leftX, y: y, w: contentW, h: bannerH,
                        radius: 10, fill: bannerFill,
                        border: .zero, borderWidth: 0,
                        opacity: bAlpha, clipPx: bodyClip
                    )
                    let text = banner.title.isEmpty
                        ? "Resolved by worker"
                        : "Resolved by worker · \(banner.title)"
                    let fitted = atlas.truncateSingleLine(text: text, role: .medium, sizePt: 11.8, maxWidthPt: CGFloat(max(40, contentW - 24)))
                    ctx.drawLine(
                        fitted, x: leftX + 12, y: y + 8,
                        role: .medium, sizePt: 11.8,
                        color: pal.textSecondary, opacity: bAlpha * 0.94, clipPx: bodyClip
                    )
                    cursorY += bannerH + 12
                }
            }

            if let item = state.resolvedFocusedFlowItem(in: snapshot) {
                cursorY += renderFocusedItem(
                    ctx: ctx,
                    state: state,
                    snapshot: snapshot,
                    item: item,
                    x: leftX,
                    y: drawY(cursorY),
                    width: contentW,
                    alpha: alpha,
                    clipPx: bodyClip,
                    hitClipRect: bodyViewportRect,
                    canHit: canHit
                )
            } else {
                // Decision Zero — calm, generous negative space, honest `"No decisions waiting"` + quiet link to Work when reviews/stuck await
                let emptyTop = max(36, (bodyH - 130) * 0.32)
                if cursorY < emptyTop {
                    cursorY = emptyTop
                }
                let emptyCopy = Self.focusEmptyStateCopy(in: snapshot, state: state)
                let fittedStatus = atlas.truncateSingleLine(
                    text: emptyCopy.headline,
                    role: .medium,
                    sizePt: 14.5,
                    maxWidthPt: CGFloat(contentW)
                )
                let statusW = Float(atlas.measureWidth(text: fittedStatus, role: .medium, sizePt: 14.5))
                ctx.drawLine(
                    fittedStatus,
                    x: leftX + max(0, (contentW - statusW) * 0.5),
                    y: drawY(cursorY),
                    role: .medium, sizePt: 14.5,
                    color: pal.textSecondary, opacity: alpha * 0.94, clipPx: bodyClip
                )
                ctx.addAXStaticText(
                    id: "flow:focus-empty",
                    region: .slot,
                    text: emptyCopy.headline,
                    rectPt: CGRect(x: CGFloat(leftX), y: CGFloat(drawY(cursorY)), width: CGFloat(contentW), height: 22)
                )
                cursorY += 26

                if let workLink = emptyCopy.workLink {
                    let linkFontPt: CGFloat = isCompactPhone ? 13.0 : 12.4
                    let fitLink = atlas.truncateSingleLine(
                        text: workLink,
                        role: .medium,
                        sizePt: linkFontPt,
                        maxWidthPt: CGFloat(contentW - 16)
                    )
                    let linkW = Float(atlas.measureWidth(text: fitLink, role: .medium, sizePt: linkFontPt))
                    let linkH: Float = isCompactPhone ? 44 : 28
                    let linkX = leftX + max(0, (contentW - linkW - 16) * 0.5)
                    let linkY = drawY(cursorY)
                    let linkRect = CGRect(x: CGFloat(linkX), y: CGFloat(linkY), width: CGFloat(linkW + 16), height: CGFloat(linkH))
                    let linkHovered = !isCompactPhone && (state.hoverPointPt.map { linkRect.contains($0) } ?? false)
                    if linkHovered {
                        let hFill = mixColor(SIMD4<Float>(1, 1, 1, 0.060), SIMD4<Float>(0.07, 0.07, 0.08, 0.052), pal.light)
                        ctx.addSolidRect(x: linkX, y: linkY + 1, w: linkW + 16, h: max(4, linkH - 2), radius: 8, fill: hFill, opacity: alpha, clipPx: bodyClip)
                    }
                    ctx.drawLine(
                        fitLink,
                        x: linkX + 8,
                        y: linkY + (linkH - Float(linkFontPt) * 1.2) * 0.5,
                        role: .medium, sizePt: linkFontPt,
                        color: linkHovered ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                        opacity: alpha, clipPx: bodyClip
                    )
                    appendBodyHit(linkRect, action: .setFlowDisplayMode(.work), label: workLink)
                    cursorY += linkH + 10
                } else {
                    cursorY += 6
                }

                // Optional quiet action buttons ("Show N snoozed" / "View work" when no inline workLink was shown)
                var actionButtons: [(label: String, action: HitAction)] = []
                if !snapshot.snoozed.isEmpty {
                    let lbl = state.flowShowSnoozed
                        ? "Hide snoozed"
                        : "Show \(snapshot.snoozed.count) snoozed"
                    actionButtons.append((lbl, .toggleFlowShowSnoozed))
                }
                if emptyCopy.workLink == nil && (!snapshot.workItems.isEmpty || !snapshot.streams.isEmpty) {
                    actionButtons.append(("View work", .setFlowDisplayMode(.work)))
                }
                if !actionButtons.isEmpty {
                    let widths = actionButtons.map { Float(atlas.measureWidth(text: $0.label, role: .medium, sizePt: 12.0)) + 24 }
                    let totalBtnW = widths.reduce(0, +) + Float(max(0, actionButtons.count - 1)) * 8
                    var bx = leftX + max(0, (contentW - totalBtnW) * 0.5)
                    let by = drawY(cursorY)
                    for (idx, btn) in actionButtons.enumerated() {
                        let bw = min(contentW, widths[idx])
                        let rect = UIPrimitives.drawQuietButton(
                            ctx: ctx,
                            label: btn.label,
                            x: bx, y: by, w: bw, h: isCompactPhone ? 36 : 28,
                            tone: .neutral, clipPx: bodyClip
                        )
                        let hitRect = isCompactPhone
                            ? CGRect(x: rect.minX, y: rect.minY - 4, width: rect.width, height: 44)
                            : rect
                        appendBodyHit(hitRect, action: btn.action, label: btn.label)
                        bx += bw + 8
                    }
                    cursorY += isCompactPhone ? 48 : 42
                }

                // Optional quiet snoozed list when toggled open
                if state.flowShowSnoozed && !snapshot.snoozed.isEmpty {
                    UIPrimitives.drawFieldLabel(
                        ctx: ctx, text: "Snoozed",
                        x: leftX, y: drawY(cursorY),
                        opacity: alpha * 0.9, clipPx: bodyClip
                    )
                    cursorY += 20
                    let rowH: Float = 50
                    let groupH = Float(snapshot.snoozed.count) * rowH
                    let gy = drawY(cursorY)
                    UIPrimitives.drawSettingsGroup(
                        ctx: ctx, x: leftX, y: gy, w: contentW, h: groupH,
                        radius: 12, opacity: alpha, clipPx: bodyClip
                    )
                    for (idx, sItem) in snapshot.snoozed.enumerated() {
                        let ry = gy + Float(idx) * rowH
                        if idx > 0 {
                            UIPrimitives.drawSettingsRowDivider(ctx: ctx, x: leftX, y: ry, w: contentW, insetX: 14, opacity: alpha, clipPx: bodyClip)
                        }
                        let btnW: Float = 78
                        let textMaxW = CGFloat(max(60, contentW - btnW - 34))
                        let tStr = atlas.truncateSingleLine(text: sItem.title.isEmpty ? sItem.sessionTitle : sItem.title, role: .medium, sizePt: 12.6, maxWidthPt: textMaxW)
                        let subStr = atlas.truncateSingleLine(text: "\(sItem.projectName) · \(sItem.sessionTitle)", role: .regular, sizePt: 11.2, maxWidthPt: textMaxW)
                        ctx.drawLine(tStr, x: leftX + 14, y: ry + 9, role: .medium, sizePt: 12.6, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: bodyClip)
                        ctx.drawLine(subStr, x: leftX + 14, y: ry + 27, role: .regular, sizePt: 11.2, color: pal.textMuted, opacity: alpha * 0.85, clipPx: bodyClip)
                        let uRect = UIPrimitives.drawQuietButton(
                            ctx: ctx, label: "Unsnooze",
                            x: leftX + contentW - btnW - 10, y: ry + 11, w: btnW, h: 28,
                            tone: .neutral, clipPx: bodyClip
                        )
                        appendBodyHit(uRect, action: .unsnoozeFlowItem(sItem.id), label: "Unsnooze \(sItem.title)")
                    }
                    cursorY += groupH + 16
                }
            }

        case .overview:
            // Wave 2A/2B: Proof-First WorkDetailView & Linear-clarity WorkSurfaceView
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
                break
            }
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

            let distinctProjects = snapshot.digest?.distinctProjects ?? []
            let activeProject = state.resolvedFlowProjectFilter(in: snapshot)

            // Quiet borderless horizontal project filter chips — ONLY when > 1 distinct project exists
            if distinctProjects.count > 1 {
                let chipH: Float = 24
                let chipGap: Float = 6
                var cx = leftX
                var chipRowY = cursorY
                let filterItems: [(label: String, value: String?)] =
                    [("All", nil)] + distinctProjects.map { ($0, $0) }
                for item in filterItems {
                    let isSelected = (item.value == activeProject)
                    let role: FontRole = isSelected ? .semibold : .medium
                    let estW = min(contentW, max(24, Float(atlas.measureWidth(text: item.label, role: role, sizePt: 11.5)) + 20))
                    if cx > leftX && (cx + estW) > (leftX + contentW) {
                        cx = leftX
                        chipRowY += chipH + 6
                    }
                    let chipRect = UIPrimitives.drawQuietChip(
                        ctx: ctx,
                        label: item.label,
                        x: cx,
                        y: drawY(chipRowY),
                        maxW: max(36, (leftX + contentW) - cx),
                        selected: isSelected,
                        amberAccent: false,
                        clipPx: bodyClip
                    )
                    appendBodyHit(
                        chipRect,
                        action: .selectFlowProjectFilter(item.value),
                        label: item.value == nil ? "Filter: All projects" : "Filter: \(item.label)",
                        semantics: .radioOption(selected: isSelected, groupId: "flow-project")
                    )
                    cx += Float(chipRect.width) + chipGap
                }
                cursorY = chipRowY + chipH + 14
            }

            let visibleGoalItems: [FlowItemModel] = {
                let allGoals = snapshot.decisions.filter { $0.kind == .goal }
                guard let proj = activeProject else { return allGoals }
                return allGoals.filter { $0.projectName == proj }
            }()
            let visibleStreams: [FlowStreamModel] = {
                guard let proj = activeProject else { return snapshot.streams }
                return snapshot.streams.filter { $0.projectName == proj }
            }()
            let visibleOutcomes: [FlowItemModel] = {
                guard let proj = activeProject else { return snapshot.outcomes }
                return snapshot.outcomes.filter { $0.projectName == proj }
            }()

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
                let msg = activeProject.map { "All clear in \($0)" } ?? "All clear"
                let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 14.5))
                ctx.drawLine(msg, x: leftX + max(0, (contentW - mw) * 0.5), y: emptyY, role: .medium, sizePt: 14.5, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: bodyClip)
                cursorY += 120
            } else {
                var renderedGoalsSection = false
                func renderGoalsSectionIfNeeded() {
                    guard !renderedGoalsSection, !visibleGoalItems.isEmpty else { return }
                    renderedGoalsSection = true
                    UIPrimitives.drawFieldLabel(
                        ctx: ctx,
                        text: visibleGoalItems.count == 1 ? "Goal" : "Goals",
                        x: leftX, y: drawY(cursorY),
                        opacity: alpha * 0.92, clipPx: bodyClip
                    )
                    cursorY += 22
                    for (idx, gItem) in visibleGoalItems.enumerated() {
                        let cardH = renderGoalCard(
                            ctx: ctx,
                            state: state,
                            item: gItem,
                            x: leftX,
                            y: drawY(cursorY),
                            width: contentW,
                            showProjectInHeader: true,
                            showSnoozeAction: false,
                            alpha: alpha,
                            clipPx: bodyClip,
                            hitClipRect: bodyViewportRect,
                            canHit: canHit
                        )
                        cursorY += cardH + (idx + 1 < visibleGoalItems.count ? 12 : 18)
                    }
                }

                for lane in lanes {
                    if lane.state != .needsYou {
                        renderGoalsSectionIfNeeded()
                    }
                    let laneH = renderOverviewLane(
                        ctx: ctx,
                        state: state,
                        title: lane.title,
                        laneState: lane.state,
                        streams: lane.items,
                        x: leftX,
                        y: drawY(cursorY),
                        width: contentW,
                        alpha: alpha,
                        clipPx: bodyClip,
                        hitClipRect: bodyViewportRect,
                        canHit: canHit
                    )
                    cursorY += laneH + 16
                }
                renderGoalsSectionIfNeeded()
                if lanes.isEmpty && visibleGoalItems.isEmpty && !visibleOutcomes.isEmpty {
                    let outcomeStreams = visibleOutcomes.map { out in
                        FlowStreamModel(
                            sessionId: out.sessionId,
                            title: out.title.isEmpty ? out.sessionTitle : out.title,
                            projectName: out.projectName,
                            backend: out.backend,
                            state: .ready,
                            summary: out.summary,
                            proof: out.proof,
                            lastActivity: out.createdAt,
                            canBlindAudit: false
                        )
                    }
                    let laneH = renderOverviewLane(
                        ctx: ctx,
                        state: state,
                        title: "Ready to review",
                        laneState: .ready,
                        streams: outcomeStreams,
                        x: leftX,
                        y: drawY(cursorY),
                        width: contentW,
                        alpha: alpha,
                        clipPx: bodyClip,
                        hitClipRect: bodyViewportRect,
                        canHit: canHit
                    )
                    cursorY += laneH + 16
                }
            }
        }

        let workOwnedBottomClearance = isCompactPhone
            && state.flowDisplayMode == .work
            && (state.activeWorkDetailId != nil || state.shouldRenderWorkSurface(in: snapshot))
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

        // Whisper-quiet floating Undo toast at the bottom of the Work canvas (0ms optimistic mutations)
        if state.flowDisplayMode == .work,
           let toast = state.activeWorkUndoToast {
            let toastSpringT = Float(clamp01(state.workUndoToastSpring.position))
            let toastAlpha = alpha * toastSpringT
            if toastAlpha > 0.005 {
                let pillH: Float = isCompactPhone ? 40 : 34
                let labelFontPt: CGFloat = isCompactPhone ? 12.8 : 12.2
                let undoLabel = "Undo"
                let labelW = Float(atlas.measureWidth(text: toast.label, role: .medium, sizePt: labelFontPt))
                let undoBtnW: Float = max(isCompactPhone ? 58 : 50, Float(atlas.measureWidth(text: undoLabel, role: .semibold, sizePt: labelFontPt)) + 16)
                let dismissW: Float = isCompactPhone ? 30 : 24
                let rawPillW = 14 + labelW + 10 + undoBtnW + 4 + dismissW + 6
                let pillW = min(max(140, fw - 24), rawPillW)
                let pillX = fx + (fw - pillW) * 0.5
                let slideLift = (1.0 - toastSpringT) * 10.0
                let bottomInset: Float = isCompactPhone ? max(18, state.safeArea.bottom + 12) : 18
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
                let undoBtnH: Float = pillH - 8
                let undoY = pillY + 4
                let undoRect = CGRect(x: CGFloat(undoX), y: CGFloat(undoY), width: CGFloat(undoBtnW), height: CGFloat(undoBtnH))
                let undoHovered = !isCompactPhone && (state.hoverPointPt.map { undoRect.contains($0) } ?? false)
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
                        rectPt: undoRect,
                        action: .workSurfaceAction(.undoWorkMutation),
                        accessibilityLabel: "Undo \(toast.label)",
                        region: .slot
                    ))
                }

                let dismissX = pillX + pillW - 6 - dismissW
                let dismissRect = CGRect(x: CGFloat(dismissX), y: CGFloat(pillY), width: CGFloat(dismissW), height: CGFloat(pillH))
                let dismissHovered = !isCompactPhone && (state.hoverPointPt.map { dismissRect.contains($0) } ?? false)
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
        canHit: Bool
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
                let reviewRect = UIPrimitives.drawPrimaryButton(
                    ctx: ctx,
                    label: reviewLabel,
                    x: x, y: cy, w: reviewW, h: 32,
                    enabled: true, clipPx: clipPx
                )
                appendHit(reviewRect, action: .selectSession(item.sessionId), label: reviewLabel)
                cy += 44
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
        let btnH: Float = 28
        for fa in footerActions {
            let bw = Float(atlas.measureWidth(text: fa.label, role: .medium, sizePt: 12.0)) + 22
            if bx > x && bx + bw > x + width {
                bx = x
                by += btnH + 8
            }
            let rect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: fa.label,
                x: bx, y: by, w: min(width, bw), h: btnH,
                tone: .neutral, clipPx: clipPx
            )
            appendHit(rect, action: fa.action, label: fa.label)
            bx += min(width, bw) + 8
        }
        cy = by + btnH + 14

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
        canHit: Bool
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
        canHit: Bool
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
        canHit: Bool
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

        let headerH: Float = 38
        let rowH: Float = 48
        let totalH = headerH + Float(rowCount) * rowH

        UIPrimitives.drawSettingsGroup(
            ctx: ctx,
            x: x, y: y, w: width, h: totalH,
            radius: 12, opacity: alpha, clipPx: clipPx
        )

        // Header row: "Catch-up brief" + quiet borderless "Speak brief" button
        let speakLabel = "Speak brief"
        let speakW = min(max(82, Float(atlas.measureWidth(text: speakLabel, role: .medium, sizePt: 11.8)) + 20), max(82, width * 0.42))
        let speakX = x + width - 10 - speakW
        let speakY = y + (headerH - 24) * 0.5
        let speakRect = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: speakLabel,
            x: speakX, y: speakY, w: speakW, h: 24,
            tone: .neutral, clipPx: clipPx
        )
        appendHit(speakRect, action: .speakFlowCatchUp, label: "Speak brief")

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
                        color: pal.textMuted, opacity: alpha * 0.78, clipPx: clipPx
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
                    color: pal.textMuted, opacity: alpha * 0.86, clipPx: clipPx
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
                    color: pal.textMuted, opacity: alpha * 0.78, clipPx: clipPx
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
                    color: pal.textMuted, opacity: alpha * 0.86, clipPx: clipPx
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
