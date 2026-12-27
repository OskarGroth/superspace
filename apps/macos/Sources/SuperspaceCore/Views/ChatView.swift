import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Markdown Chat Thread view backed by O(visible + log N) `ChatVirtualizer`,
/// collapsible semantic activity groups, right-aligned user pills, quiet file chips, per-turn
/// micro-footers with checkpoint undo, live mid-turn status, and collapsible Steps strip.
public enum ChatView {
    /// True iff the active session is a completed blind second-opinion audit (`reviewOf != nil`)
    /// with at least one non-empty assistant reply and not currently running a turn.
    public static func canOfferReviewForward(state: WorkspaceState) -> Bool {
        guard let active = state.activeSession,
              let reviewOf = active.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines),
              !reviewOf.isEmpty else {
            return false
        }
        guard state.livePhase != "working" && state.livePhase != "starting" else {
            return false
        }
        return state.entries.contains {
            $0.kind == "assistant" && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Computes the exact Step-2 primary CTA label matching `web/src/ReviewForwardBar.tsx`.
    /// Truncates long builder titles independently so `& send` / `again` action verbs are never obscured.
    public static func reviewForwardPrimaryLabel(
        sending: Bool,
        info: ReviewForwardInfoModel?,
        builderTitle: String,
        sentDigest: String?,
        maxTitleChars: Int = 34
    ) -> String {
        if sending {
            return "Sending…"
        }
        let cleanTitle = builderTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let shortTitle: String = {
            guard cleanTitle.count > maxTitleChars, maxTitleChars >= 8 else { return cleanTitle }
            return String(cleanTitle.prefix(maxTitleChars - 1)).trimmingCharacters(in: .whitespaces) + "…"
        }()
        let needsResume = info?.needsResume ?? false
        let alreadySentCurrent: Bool = {
            guard let digest = info?.replyDigest, !digest.isEmpty else { return false }
            return sentDigest == digest
        }()
        if alreadySentCurrent {
            return needsResume
                ? "Resume \(shortTitle) & send again"
                : "Send to \(shortTitle) again"
        }
        return needsResume
            ? "Resume \(shortTitle) & send"
            : "Send to \(shortTitle)"
    }

    /// Renders the split chat thread and returns its pixel clip rect, computed max scroll offset,
    /// and optional anchored scroll offset when a resize locked the active reading position.
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        virtualizer: ChatVirtualizer,
        chatRect: CGRect,
        windowW: Float,
        windowH: Float,
        topInset: Float = 0,
        bottomInset: Float = 0,
        composerH: Float,
        expClamped: Float,
        splitChatAlpha: Float,
        imageCache: ChatImageTextureCache? = nil,
        onRequestSessionImage: ((String, String) -> Void)? = nil,
        isCompactPhone: Bool = false
    ) -> (clipPx: SIMD4<Float>, maxScrollY: Double, anchoredScrollY: Double?, viewportRectPt: CGRect) {
        guard splitChatAlpha > 0.01 else {
            state.heroCompanionVisible = false
            return (.zero, state.threadMaxScrollY, nil, .zero)
        }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let selection = ctx.selection
        let scale = ctx.scale
        let light = ctx.light

        let chatX = Float(chatRect.minX)
        let chatW = Float(chatRect.width)

        ctx.activeLayer = .base

        let targetCenterX = (windowW - 486) * 0.5
        let driftX = (targetCenterX - chatX) * expClamped * 0.45
        let driftY = 48.0 * expClamped
        let cx = chatX + driftX
        let cw = chatW

        // Positioned cleanly at `y = 14 + topInset` on desktop, or `y = 6 + topInset` right beneath the compact phone header.
        let headerY = (isCompactPhone ? 6 : 14) + topInset + driftY * 0.25
        let hasParentCrumb = (state.activeSession?.parentOrReviewId != nil)
        ctx.addCloudRegion(
            x: cx + 10, y: headerY - 6,
            w: max(60, cw - 20), h: hasParentCrumb ? 48 : 34,
            radius: 22, opacity: splitChatAlpha
        )

        // Chat header right-side controls: Archive (desktop), Stop (when working), Permission Mode pill
        var headerRightX = cx + cw - 14

        // Archive control (quiet borderless Gestalt typography — omitted on narrow compact phone to preserve title breathing room)
        if !isCompactPhone {
            let archW: Float = 52
            let archRect = CGRect(x: CGFloat(headerRightX - archW), y: CGFloat(headerY), width: CGFloat(archW), height: 22)
            ctx.drawLine(
                "Archive",
                x: Float(archRect.minX) + 6, y: Float(archRect.minY) + 4.5,
                role: .medium, sizePt: 11.0, color: pal.textMuted, opacity: splitChatAlpha * 0.84
            )
            if splitChatAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: archRect, action: .archiveActiveSession, region: .chatHeader))
            }
            headerRightX -= (archW + 6)
        }

        // Stop pill when working (borderless soft rose tonal wash)
        if state.livePhase == "working" {
            let stopW: Float = 44
            let stopRect = CGRect(x: CGFloat(headerRightX - stopW), y: CGFloat(headerY), width: CGFloat(stopW), height: 22)
            ctx.addSolidRect(
                x: Float(stopRect.minX), y: Float(stopRect.minY), w: stopW, h: 22,
                radius: 11, fill: SIMD4<Float>(0.92, 0.30, 0.34, 0.18), border: .zero, borderWidth: 0,
                opacity: splitChatAlpha
            )
            ctx.drawLine(
                "Stop",
                x: Float(stopRect.minX) + 10, y: Float(stopRect.minY) + 4.5,
                role: .semibold, sizePt: 10.5, color: pal.badRose, opacity: splitChatAlpha
            )
            if splitChatAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: stopRect, action: .interruptTurn, region: .chatHeader))
            }
            headerRightX -= (stopW + 6)
        }

        // Permission Mode pill (`Ask / Auto / Plan / Super` — 100% borderless flat tonal stepping)
        let modeLabel = permissionModeLabel(state.activePermissionMode)
        let modeW = Float(atlas.measureWidth(text: modeLabel, role: .medium, sizePt: 10.5)) + 16
        let modeRect = CGRect(x: CGFloat(headerRightX - modeW), y: CGFloat(headerY), width: CGFloat(modeW), height: 22)
        let isSuperMode = (state.activePermissionMode == "super" || state.activePermissionMode == "bypassPermissions")
        let modeTint: SIMD4<Float> = isSuperMode
            ? SIMD4<Float>(0.98, 0.64, 0.14, 0.18)
            : pal.activePillFill
        let modeTextCol: SIMD4<Float> = isSuperMode ? pal.warnAmber : pal.textSecondary
        ctx.addSolidRect(
            x: Float(modeRect.minX), y: Float(modeRect.minY), w: modeW, h: 22,
            radius: 11, fill: modeTint, border: .zero, borderWidth: 0,
            opacity: splitChatAlpha * (isSuperMode ? 1.0 : 0.85)
        )
        ctx.drawLine(
            modeLabel,
            x: Float(modeRect.minX) + 8, y: Float(modeRect.minY) + 4.5,
            role: .medium, sizePt: 10.5, color: modeTextCol, opacity: splitChatAlpha
        )
        if splitChatAlpha > 0.5 {
            ctx.hitRegions.append(HitRegion(rectPt: modeRect, action: .cyclePermissionMode, region: .chatHeader))
        }
        headerRightX -= (modeW + 8)

        // Quiet borderless Constellation pill — visible ONLY on desktop multi-agent threads (compact phone already has `Orbit` in top bar!)
        if !isCompactPhone && state.activeSessionHasConstellation {
            let isOpen = state.companionSlots.contains(.orchestration)
            let needsCount = state.orchestrationSnapshot?.needsYouCount ?? 0
            let workCount = state.orchestrationSnapshot?.activeCount ?? 0
            let cLabel = "Constellation"
            let cTextW = Float(atlas.measureWidth(text: cLabel, role: .medium, sizePt: 10.5))
            let hasDot = (needsCount > 0 || workCount > 0)
            let cW = cTextW + (hasDot ? 24 : 16)
            if headerRightX - cW > cx + 148 {
                let cRect = CGRect(x: CGFloat(headerRightX - cW), y: CGFloat(headerY), width: CGFloat(cW), height: 22)
                let cFill: SIMD4<Float> = isOpen
                    ? pal.activePillFill
                    : mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.07, 0.07, 0.08, 0.045), pal.light)
                ctx.addSolidRect(
                    x: Float(cRect.minX), y: Float(cRect.minY), w: cW, h: 22,
                    radius: 11, fill: cFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha
                )
                var textX = Float(cRect.minX) + 8
                if hasDot {
                    let dCol: SIMD4<Float> = needsCount > 0 ? pal.warnAmber : pal.textPrimary
                    ctx.addSolidRect(x: textX, y: Float(cRect.minY) + 8, w: 5.5, h: 5.5, radius: 2.75, fill: dCol, opacity: splitChatAlpha)
                    textX += 10
                }
                ctx.drawLine(
                    cLabel,
                    x: textX, y: Float(cRect.minY) + 4.5,
                    role: .medium, sizePt: 10.5,
                    color: needsCount > 0 ? pal.warnAmber : (isOpen ? pal.textPrimary : pal.textSecondary),
                    opacity: splitChatAlpha
                )
                if splitChatAlpha > 0.5 {
                    ctx.hitRegions.append(HitRegion(rectPt: cRect, action: .toggleSlot(.orchestration), accessibilityLabel: "Toggle Constellation", region: .chatHeader, semantics: .switchToggle(isOn: isOpen)))
                }
                headerRightX -= (cW + 8)
            }
        }

        // Subtle monochrome active model/backend (+ connected MCP count) left of Permission Mode pill (zero boxed pill!)
        if let activeSess = state.activeSession {
            let activeBackendProfileCount = state.startOptions.profiles.filter {
                $0.normalizedBackend == activeSess.backend.lowercased()
            }.count
            let activeBadge = activeSess.backendBadgeWithProfile(showMainProfile: activeBackendProfileCount > 1)
            var modelTag: String
            if let lm = state.liveModel, !lm.isEmpty {
                modelTag = "\(activeBadge) · \(lm)"
            } else {
                modelTag = activeBadge
            }
            if !state.liveMcpServers.isEmpty {
                modelTag += " · \(state.liveMcpServers.count) MCP"
            }
            let modelMaxW = CGFloat(max(40, min(160, (headerRightX - (cx + 150)))))
            if modelMaxW > 46 {
                let fittedModel = atlas.truncateSingleLine(text: modelTag, role: .regular, sizePt: 10.5, maxWidthPt: modelMaxW)
                let mw = Float(atlas.measureWidth(text: fittedModel, role: .regular, sizePt: 10.5))
                let badgeX = headerRightX - mw
                ctx.drawLine(
                    fittedModel,
                    x: badgeX, y: headerY + 4.5,
                    role: .regular, sizePt: 10.5,
                    color: pal.textMuted, opacity: splitChatAlpha * 0.80
                )
                ctx.addAXStaticText(
                    id: "chat-header-badge",
                    region: .chatHeader,
                    text: modelTag,
                    rectPt: CGRect(x: CGFloat(badgeX), y: CGFloat(headerY), width: CGFloat(mw), height: 20),
                    isHeading: false
                )
                headerRightX -= (mw + 10)
            }
        }

        // Active session title + optional clickable `← Parent` / `Blind review` lineage breadcrumb
        let activeTitle = state.activeSession?.title ?? "Superspace Thread"
        let titleMaxW = CGFloat(max(60, headerRightX - (cx + 20)))
        ctx.drawLine(
            atlas.truncateSingleLine(text: activeTitle, role: .semibold, sizePt: 14, maxWidthPt: titleMaxW),
            x: cx + 20, y: headerY + 2,
            role: .semibold, sizePt: 14,
            color: pal.textPrimary, opacity: splitChatAlpha
        )

        var headerExtraH: Float = 0
        if let activeSess = state.activeSession, let parentId = activeSess.parentOrReviewId {
            let parentTitle = state.sessions.first(where: { $0.id == parentId })?.title ?? "Parent session"
            let prefix = activeSess.reviewOf != nil ? "Blind review · ← " : "← "
            let crumbStr = atlas.truncateSingleLine(
                text: "\(prefix)\(parentTitle)",
                role: .medium, sizePt: 10.5,
                maxWidthPt: CGFloat(max(80, cw - 44))
            )
            let crumbW = Float(atlas.measureWidth(text: crumbStr, role: .medium, sizePt: 10.5))
            let crumbY = headerY + 22
            ctx.drawLine(
                crumbStr,
                x: cx + 20, y: crumbY,
                role: .medium, sizePt: 10.5,
                color: pal.textMuted, opacity: splitChatAlpha * 0.86
            )
            if splitChatAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(cx + 16), y: CGFloat(crumbY - 2), width: CGFloat(crumbW + 10), height: 18),
                    action: .selectSession(parentId),
                    region: .chatHeader,
                    semantics: .link
                ))
            }
            headerExtraH = 16
        }

        // Reserve bottom dock space for optional Live Error/Limit banner, Queued notice & collapsible Steps strip above composer
        let usesTouchTargets = state.usesTouchTargets || isCompactPhone
        let threadTop: Float = (isCompactPhone ? 38 : 56) + headerExtraH + topInset
        var dockCursorY: Float = windowH - composerH - bottomInset - (isCompactPhone ? 20 : 28)
        if !state.isMentionPopupEffectivelyVisible && state.pendingAttachments.isEmpty && (state.activeLeadingMentionParse != nil || state.activeFailedMentionDraft != nil) {
            dockCursorY -= (usesTouchTargets ? 48.0 : 36.0)
        }
        let dockPad: Float = isCompactPhone ? 12 : 20
        let dockW = max(80, cw - dockPad * 2)
        let dockX = cx + dockPad
        let subtleSurfaceFill = mixColor(SIMD4<Float>(1, 1, 1, 0.052), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)

        // Reset review-forward checklist scroll rect each frame unless active structured checklist populates it below
        state.reviewForwardChecklistRect = .zero
        state.reviewForwardMaxScrollY = 0

        // Native Two-Step Digest-Bound Forward Review Confirmation Bar (only on completed blind review sessions)
        if Self.canOfferReviewForward(state: state),
           let activeSess = state.activeSession,
           let reviewOf = activeSess.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reviewOf.isEmpty {
            let scopedInfo: ReviewForwardInfoModel? = (state.reviewForwardInfo?.sessionId == activeSess.id)
                ? state.reviewForwardInfo
                : nil
            let rawBuilderTitle: String = {
                if let infoTitle = scopedInfo?.cleanTargetTitle, !infoTitle.isEmpty {
                    return infoTitle
                }
                if let targetTitle = state.sessions.first(where: { $0.id == reviewOf })?.title
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !targetTitle.isEmpty {
                    return targetTitle
                }
                return "original session"
            }()
            let builderTitle = rawBuilderTitle
            let sentDigest = state.reviewForwardSentDigestBySession[activeSess.id]
            let isCompactPhone = isCompactPhone || !state.supportsLocalDesktopPreviews

            if state.reviewForwardOpen {
                let padX: Float = 14
                let padY: Float = 12
                let innerW = max(60, dockW - padX * 2)
                let chatDockClipRect = CGRect(x: CGFloat(cx), y: CGFloat(threadTop), width: CGFloat(cw), height: CGFloat(max(0, windowH - threadTop)))
                let chatDockClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, max(0, windowH - threadTop) * scale)
                func appendForwardHit(_ rect: CGRect, action: HitAction, label: String, isEnabled: Bool = true) {
                    guard splitChatAlpha > 0.5 else { return }
                    let clipped = rect.intersection(chatDockClipRect)
                    guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
                    ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, isEnabled: isEnabled, region: .chatBody))
                }

                // WCAG AA (>= 4.5:1) stale banner colors across BOTH Dark Obsidian & Light Opal
                let staleFill = mixColor(
                    SIMD4<Float>(0.98, 0.64, 0.14, 0.14),
                    SIMD4<Float>(0.72, 0.38, 0.02, 0.11),
                    light
                )
                let staleInk = mixColor(
                    SIMD4<Float>(1.0, 0.82, 0.46, 1.0),
                    SIMD4<Float>(0.48, 0.23, 0.01, 1.0),
                    light
                )
                let isStaleReview = (scopedInfo?.stale == true)
                let staleLines: [String] = {
                    guard isStaleReview, let msg = scopedInfo?.staleWarningMessage else { return [] }
                    return atlas.wrapLines(
                        text: msg,
                        role: .medium,
                        sizePt: 11.0,
                        maxWidthPt: CGFloat(max(40, innerW - 20)),
                        maxLines: 2,
                        ellipsisOnTruncate: true
                    )
                }()
                let staleOptInRowH: Float = isCompactPhone ? 44 : 24
                let staleBannerH: Float = isStaleReview
                    ? (8 + Float(max(1, staleLines.count)) * 14.5 + 4 + staleOptInRowH + 6)
                    : 0

                let blockedLines: [String] = {
                    guard let reason = scopedInfo?.blockedReason, !reason.isEmpty else { return [] }
                    return atlas.wrapLines(
                        text: reason,
                        role: .medium,
                        sizePt: 11.0,
                        maxWidthPt: CGFloat(innerW),
                        maxLines: 2,
                        ellipsisOnTruncate: true
                    )
                }()
                let blockedH: Float = blockedLines.isEmpty ? 0 : (6 + Float(blockedLines.count) * 14.5)

                let errorLines: [String] = {
                    guard let err = state.reviewForwardError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty else {
                        return []
                    }
                    return atlas.wrapLines(
                        text: err,
                        role: .medium,
                        sizePt: 11.0,
                        maxWidthPt: CGFloat(innerW),
                        maxLines: 2,
                        ellipsisOnTruncate: true
                    )
                }()
                let errorH: Float = errorLines.isEmpty ? 0 : (6 + Float(errorLines.count) * 14.5)

                let actionRowH: Float = isCompactPhone ? 44 : 30

                if let info = scopedInfo, info.hasStructuredFindings {
                    // Calm, borderless Decide-posture `Fix Selected` Review Findings checklist
                    let activeFindings = info.activeFindings
                    let dismissedFindings = info.dismissedFindings
                    let visibleFindings = state.reviewForwardShowDismissed ? info.findings : activeFindings
                    let selectedIds = activeFindings
                        .filter { state.reviewForwardSelectedFindingIds.contains($0.id) }
                        .map(\.id)
                    let allActiveSelected = !activeFindings.isEmpty && activeFindings.allSatisfy {
                        state.reviewForwardSelectedFindingIds.contains($0.id)
                    }

                    // Measure finding row heights deterministically
                    struct FindingRowLayout {
                        let finding: ReviewFindingModel
                        let isSelected: Bool
                        let isExpanded: Bool
                        let isDismissed: Bool
                        let metaText: String
                        let disagreeText: String?
                        let bodyLines: [String]
                        let suggestionLines: [String]
                        let rowHeight: Float
                    }
                    let textColW = max(60, innerW - (isCompactPhone ? 104 : 64))
                    var rowLayouts: [FindingRowLayout] = []
                    rowLayouts.reserveCapacity(visibleFindings.count)
                    var totalRowsH: Float = 0
                    for f in visibleFindings {
                        let isDim = (f.state == "dismissed")
                        let isSel = !isDim && state.reviewForwardSelectedFindingIds.contains(f.id)
                        let isExp = state.reviewForwardExpandedFindingIds.contains(f.id)
                        var metaParts: [String] = []
                        if let loc = f.anchor?.formattedLocation, !loc.isEmpty {
                            metaParts.append(loc)
                        }
                        if f.outdated {
                            metaParts.append("Outdated")
                        }
                        if let pill = f.statusPillLabel {
                            metaParts.append(pill)
                        }
                        let disagree = f.disagreementWhisper
                        let raisedLabel = f.raisedBy.map(ReviewFindingModel.formatBackendLabel).filter { !$0.isEmpty }.joined(separator: " · ")
                        if !raisedLabel.isEmpty {
                            metaParts.append(raisedLabel)
                        }
                        let metaStr = metaParts.joined(separator: " · ")

                        var bodyLines: [String] = []
                        var suggLines: [String] = []
                        if isExp {
                            let cleanBody = f.body.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !cleanBody.isEmpty {
                                bodyLines = atlas.wrapLines(
                                    text: cleanBody,
                                    role: .regular,
                                    sizePt: 11.0,
                                    maxWidthPt: CGFloat(max(40, textColW - 14)),
                                    maxLines: 5,
                                    ellipsisOnTruncate: true
                                )
                            }
                            if let sugg = f.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines), !sugg.isEmpty {
                                suggLines = atlas.wrapLines(
                                    text: sugg,
                                    role: .mono,
                                    sizePt: 10.4,
                                    maxWidthPt: CGFloat(max(40, textColW - 14)),
                                    maxLines: 3,
                                    ellipsisOnTruncate: true
                                )
                            }
                        }

                        var rh: Float = isCompactPhone ? 52 : 38
                        if !metaStr.isEmpty { rh += 14 }
                        if disagree != nil { rh += 14 }
                        if isExp && (!bodyLines.isEmpty || !suggLines.isEmpty) {
                            let detailInnerH = Float(bodyLines.count) * 14.5
                                + (suggLines.isEmpty ? 0 : (6 + Float(suggLines.count) * 14.0))
                            rh += detailInnerH + 16
                        }
                        rowLayouts.append(FindingRowLayout(
                            finding: f,
                            isSelected: isSel,
                            isExpanded: isExp,
                            isDismissed: isDim,
                            metaText: metaStr,
                            disagreeText: disagree,
                            bodyLines: bodyLines,
                            suggestionLines: suggLines,
                            rowHeight: rh
                        ))
                        totalRowsH += rh
                    }

                    let dismissedToggleH: Float = dismissedFindings.isEmpty ? 0 : (isCompactPhone ? 44 : 22)
                    let headerRowH: Float = isCompactPhone ? 44 : 22
                    let maxListH = max(120, min(totalRowsH, (dockCursorY - threadTop) - (padY * 2 + headerRowH + (isStaleReview ? staleBannerH + 8 : 0) + dismissedToggleH + blockedH + errorH + actionRowH + 28)))
                    let listViewportH = min(totalRowsH, max(64, maxListH))
                    let maxListScroll = max(0, totalRowsH - listViewportH)
                    state.reviewForwardMaxScrollY = maxListScroll
                    state.reviewForwardScrollY = max(0, min(maxListScroll, state.reviewForwardScrollY))

                    let cardH = padY + headerRowH + 8
                        + (isStaleReview ? (staleBannerH + 8) : 0)
                        + listViewportH
                        + (dismissedFindings.isEmpty ? 0 : (4 + dismissedToggleH))
                        + blockedH + errorH + 10 + actionRowH + padY
                    let cardY = max(threadTop + 4, dockCursorY - cardH)
                    let actualCardH = min(cardH, max(120, dockCursorY - cardY))

                    UIPrimitives.drawSettingsGroup(
                        ctx: ctx,
                        x: dockX, y: cardY, w: dockW, h: actualCardH,
                        radius: 12, opacity: splitChatAlpha
                    )

                    let cardClipRect = CGRect(x: CGFloat(dockX), y: CGFloat(cardY), width: CGFloat(dockW), height: CGFloat(actualCardH)).intersection(chatDockClipRect)
                    let cardClipPx = SIMD4<Float>(Float(cardClipRect.minX) * scale, Float(cardClipRect.minY) * scale, Float(cardClipRect.width) * scale, Float(cardClipRect.height) * scale)
                    var rowY = cardY + padY

                    // Summary header: "3 findings · 1 P1 · 1 disagreement" + Select all + Refresh + Cancel
                    var hdrRightX = dockX + dockW - padX
                    let hdrTextY = rowY + (headerRowH - 14.0) * 0.5
                    let cancelLabel = "Cancel"
                    let cancelW = max(isCompactPhone ? 44 : 0, Float(atlas.measureWidth(text: cancelLabel, role: .medium, sizePt: 11.2)) + 10)
                    let cancelRect = CGRect(x: CGFloat(hdrRightX - cancelW), y: CGFloat(rowY), width: CGFloat(cancelW), height: CGFloat(headerRowH))
                    ctx.drawLine(
                        cancelLabel,
                        x: Float(cancelRect.minX) + (cancelW - Float(atlas.measureWidth(text: cancelLabel, role: .medium, sizePt: 11.2))) * 0.5,
                        y: hdrTextY,
                        role: .medium, sizePt: 11.2,
                        color: mixColor(pal.textMuted, SIMD4<Float>(0.30, 0.31, 0.35, 1.0), light),
                        opacity: splitChatAlpha * (state.reviewForwardSending ? 0.40 : mixFloat(0.88, 1.0, light)),
                        clipPx: cardClipPx
                    )
                    if !state.reviewForwardSending {
                        appendForwardHit(cancelRect, action: .closeReviewForwardPanel, label: "Close review findings")
                    }
                    hdrRightX -= (cancelW + 4)

                    let refreshLabel = "Refresh"
                    let refreshW = max(isCompactPhone ? 44 : 0, Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 11.2)) + 10)
                    let refreshDisabled = state.reviewForwardLoading || state.reviewForwardSending || state.reviewForwardUpdatingFindingId != nil
                    let refreshRect = CGRect(x: CGFloat(hdrRightX - refreshW), y: CGFloat(rowY), width: CGFloat(refreshW), height: CGFloat(headerRowH))
                    ctx.drawLine(
                        refreshLabel,
                        x: Float(refreshRect.minX) + (refreshW - Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 11.2))) * 0.5,
                        y: hdrTextY,
                        role: .medium, sizePt: 11.2,
                        color: mixColor(pal.textMuted, SIMD4<Float>(0.30, 0.31, 0.35, 1.0), light),
                        opacity: splitChatAlpha * (refreshDisabled ? 0.40 : mixFloat(0.88, 1.0, light)),
                        clipPx: cardClipPx
                    )
                    if !refreshDisabled {
                        appendForwardHit(refreshRect, action: .refreshReviewForwardInfo, label: "Refresh review findings")
                    }
                    hdrRightX -= (refreshW + 4)

                    if !activeFindings.isEmpty {
                        let selAllLabel = allActiveSelected ? "Clear" : "Select all"
                        let selAllW = max(isCompactPhone ? 44 : 0, Float(atlas.measureWidth(text: selAllLabel, role: .medium, sizePt: 11.2)) + 10)
                        let selAllRect = CGRect(x: CGFloat(hdrRightX - selAllW), y: CGFloat(rowY), width: CGFloat(selAllW), height: CGFloat(headerRowH))
                        ctx.drawLine(
                            selAllLabel,
                            x: Float(selAllRect.minX) + (selAllW - Float(atlas.measureWidth(text: selAllLabel, role: .medium, sizePt: 11.2))) * 0.5,
                            y: hdrTextY,
                            role: .medium, sizePt: 11.2,
                            color: pal.textSecondary,
                            opacity: splitChatAlpha * (state.reviewForwardSending ? 0.40 : 0.96),
                            clipPx: cardClipPx
                        )
                        if !state.reviewForwardSending {
                            appendForwardHit(selAllRect, action: .toggleReviewSelectAll, label: allActiveSelected ? "Deselect all findings" : "Select all findings")
                        }
                        hdrRightX -= (selAllW + 6)
                    }

                    let sumMaxW = CGFloat(max(40, hdrRightX - (dockX + padX)))
                    let sumStr = atlas.truncateSingleLine(
                        text: info.summaryLine,
                        role: .semibold, sizePt: 12.2, maxWidthPt: sumMaxW
                    )
                    ctx.drawLine(
                        sumStr,
                        x: dockX + padX, y: rowY + (headerRowH - 14.8) * 0.5,
                        role: .semibold, sizePt: 12.2,
                        color: pal.textPrimary, opacity: splitChatAlpha,
                        clipPx: cardClipPx
                    )
                    rowY += headerRowH + 8

                    // Explicit WCAG AA Stale Warning Banner + unchecked `Send anyway` opt-in
                    if isStaleReview {
                        ctx.addSolidRect(
                            x: dockX + padX, y: rowY, w: innerW, h: staleBannerH,
                            radius: 9, fill: staleFill, border: .zero, borderWidth: 0,
                            opacity: splitChatAlpha, clipPx: cardClipPx
                        )
                        var sy = rowY + 8
                        for line in staleLines {
                            ctx.drawLine(
                                line,
                                x: dockX + padX + 10, y: sy,
                                role: .medium, sizePt: 11.0,
                                color: staleInk, opacity: splitChatAlpha,
                                clipPx: cardClipPx
                            )
                            sy += 14.5
                        }
                        sy += 4
                        let cbY = sy + (staleOptInRowH - 16) * 0.5
                        UIPrimitives.drawMonochromeCheckbox(
                            ctx: ctx,
                            checked: state.reviewForwardAllowStale,
                            x: dockX + padX + 10,
                            y: cbY,
                            size: 16,
                            enabled: !state.reviewForwardSending,
                            opacity: splitChatAlpha,
                            clipPx: cardClipPx
                        )
                        ctx.drawLine(
                            "Send anyway",
                            x: dockX + padX + 33, y: cbY + 1.5,
                            role: .semibold, sizePt: 11.2,
                            color: staleInk, opacity: splitChatAlpha,
                            clipPx: cardClipPx
                        )
                        if !state.reviewForwardSending {
                            appendForwardHit(
                                CGRect(x: CGFloat(dockX + padX), y: CGFloat(sy), width: CGFloat(innerW), height: CGFloat(staleOptInRowH)),
                                action: .toggleReviewAllowStale,
                                label: "Send anyway despite stale review"
                            )
                        }
                        rowY += staleBannerH + 8
                    }

                    // Borderless finding rows separated by whisper inset hairlines
                    let listTopY = rowY
                    let listClipRect = CGRect(x: CGFloat(dockX + padX), y: CGFloat(listTopY), width: CGFloat(innerW), height: CGFloat(listViewportH)).intersection(cardClipRect)
                    state.reviewForwardChecklistRect = listClipRect
                    let listClipPx = SIMD4<Float>(Float(listClipRect.minX) * scale, Float(listClipRect.minY) * scale, Float(listClipRect.width) * scale, Float(listClipRect.height) * scale)
                    let aaMutedInk = mixColor(pal.textMuted, SIMD4<Float>(0.30, 0.31, 0.35, 1.0), light)
                    var fy = listTopY - state.reviewForwardScrollY
                    for (idx, rl) in rowLayouts.enumerated() {
                        let f = rl.finding
                        let rowBottom = fy + rl.rowHeight
                        if rowBottom >= listTopY && fy <= listTopY + listViewportH {
                            if idx > 0 {
                                UIPrimitives.drawSettingsRowDivider(
                                    ctx: ctx,
                                    x: dockX + padX, y: fy, w: innerW,
                                    opacity: splitChatAlpha * 0.90, clipPx: listClipPx
                                )
                            }
                            let rowOpacity = splitChatAlpha * (rl.isDismissed ? 0.55 : 1.0)
                            let cbHitSz: Float = isCompactPhone ? 44 : 26
                            let cbHitX = dockX + padX
                            let cbX = isCompactPhone ? (cbHitX + (cbHitSz - 16) * 0.5) : cbHitX
                            let cbY = isCompactPhone ? (fy + (cbHitSz - 16) * 0.5) : (fy + 10)
                            UIPrimitives.drawMonochromeCheckbox(
                                ctx: ctx,
                                checked: rl.isSelected,
                                x: cbX, y: cbY, size: 16,
                                enabled: !rl.isDismissed && !state.reviewForwardSending && state.reviewForwardUpdatingFindingId == nil,
                                opacity: rowOpacity,
                                clipPx: listClipPx
                            )
                            let cbHitRect = CGRect(
                                x: CGFloat(isCompactPhone ? cbHitX : (cbX - 4)),
                                y: CGFloat(isCompactPhone ? fy : (cbY - (cbHitSz - 16) * 0.5)),
                                width: CGFloat(cbHitSz),
                                height: CGFloat(cbHitSz)
                            ).intersection(listClipRect)
                            if !rl.isDismissed && !state.reviewForwardSending && state.reviewForwardUpdatingFindingId == nil && !cbHitRect.isNull {
                                appendForwardHit(cbHitRect, action: .toggleReviewFindingSelected(f.id), label: "\(rl.isSelected ? "Deselect" : "Select") \(f.title)")
                            }

                            // Crisp borderless P0–P3 tag (starts strictly to the right of checkbox hit rect — zero overlap on iPhone!)
                            let pTag = f.priorityTag
                            let pTagW: Float = 26
                            let pTagX = isCompactPhone ? (cbHitX + cbHitSz + 4) : (cbX + 24)
                            let pTagY = cbY - 1
                            let (pFill, pInk): (SIMD4<Float>, SIMD4<Float>) = {
                                switch f.priority {
                                case 0:
                                    return (
                                        mixColor(SIMD4<Float>(0.92, 0.30, 0.34, 0.18), SIMD4<Float>(0.76, 0.14, 0.20, 0.12), light),
                                        mixColor(SIMD4<Float>(0.98, 0.50, 0.54, 1.0), SIMD4<Float>(0.68, 0.11, 0.17, 1.0), light)
                                    )
                                case 1:
                                    return (staleFill, staleInk)
                                case 2:
                                    return (
                                        mixColor(SIMD4<Float>(1, 1, 1, 0.09), SIMD4<Float>(0.07, 0.07, 0.09, 0.08), light),
                                        pal.textSecondary
                                    )
                                default:
                                    return (
                                        mixColor(SIMD4<Float>(1, 1, 1, 0.055), SIMD4<Float>(0.07, 0.07, 0.09, 0.065), light),
                                        aaMutedInk
                                    )
                                }
                            }()
                            ctx.addSolidRect(
                                x: pTagX, y: pTagY, w: pTagW, h: 18,
                                radius: 5, fill: pFill, border: .zero, borderWidth: 0,
                                opacity: rowOpacity, clipPx: listClipPx
                            )
                            let ptw = Float(atlas.measureWidth(text: pTag, role: .monoMedium, sizePt: 10.0))
                            // Keep dismissed badge labels WCAG AA >= 4.5:1 composited in Light Opal while pill fill stays calmly receded
                            let pTagTextOpacity = splitChatAlpha * (rl.isDismissed
                                ? mixFloat(0.55, 0.88, light)
                                : mixFloat(0.95, 1.0, light))
                            ctx.drawLine(
                                pTag,
                                x: pTagX + (pTagW - ptw) * 0.5, y: pTagY + 3.0,
                                role: .monoMedium, sizePt: 10.0,
                                color: pInk, opacity: pTagTextOpacity, clipPx: listClipPx
                            )

                            // Right quiet dismiss `×` or `Restore` (WCAG AA >= 4.5:1 in Light Opal!)
                            let rightBtnLabel = rl.isDismissed ? "Restore" : "×"
                            let rightBtnW: Float = rl.isDismissed ? 52 : (isCompactPhone ? 44 : 24)
                            let rightBtnX = dockX + padX + innerW - rightBtnW
                            let rightBtnH: Float = isCompactPhone ? 44 : 24
                            let rightBtnY = fy + (isCompactPhone ? 2 : 6)
                            let rlw = Float(atlas.measureWidth(text: rightBtnLabel, role: .medium, sizePt: rl.isDismissed ? 10.5 : 13.5))
                            let isUpdatingThis = (state.reviewForwardUpdatingFindingId == f.id)
                            let rightBtnInk: SIMD4<Float> = rl.isDismissed
                                ? mixColor(pal.textSecondary, SIMD4<Float>(0.24, 0.25, 0.29, 1.0), light)
                                : aaMutedInk
                            ctx.drawLine(
                                rightBtnLabel,
                                x: rightBtnX + (rightBtnW - rlw) * 0.5,
                                y: rightBtnY + (rightBtnH - (rl.isDismissed ? 13 : 16)) * 0.5,
                                role: .medium, sizePt: rl.isDismissed ? 10.5 : 13.5,
                                color: rightBtnInk,
                                opacity: splitChatAlpha * ((isUpdatingThis || state.reviewForwardSending) ? 0.35 : mixFloat(0.88, 1.0, light)),
                                clipPx: listClipPx
                            )
                            if !isUpdatingThis && !state.reviewForwardSending {
                                let dismissHit = CGRect(x: CGFloat(rightBtnX), y: CGFloat(rightBtnY), width: CGFloat(rightBtnW), height: CGFloat(rightBtnH)).intersection(listClipRect)
                                if !dismissHit.isNull {
                                    appendForwardHit(
                                        dismissHit,
                                        action: .setReviewFindingState(findingId: f.id, state: rl.isDismissed ? "open" : "dismissed"),
                                        label: rl.isDismissed ? "Restore finding \(f.title)" : "Dismiss finding \(f.title)"
                                    )
                                }
                            }

                            // Title + expand hit target
                            let titleX = pTagX + pTagW + 8
                            let titleMaxW = max(40, rightBtnX - titleX - 6)
                            let fittedTitle = atlas.truncateSingleLine(
                                text: f.title,
                                role: .medium, sizePt: 11.8,
                                maxWidthPt: CGFloat(titleMaxW)
                            )
                            ctx.drawLine(
                                fittedTitle,
                                x: titleX, y: cbY + 0.5,
                                role: .medium, sizePt: 11.8,
                                color: pal.textPrimary, opacity: rowOpacity,
                                clipPx: listClipPx
                            )

                            var detailY = cbY + 18.0
                            if !rl.metaText.isEmpty {
                                let fittedMeta = atlas.truncateSingleLine(
                                    text: rl.metaText,
                                    role: .mono, sizePt: 10.2,
                                    maxWidthPt: CGFloat(titleMaxW)
                                )
                                ctx.drawLine(
                                    fittedMeta,
                                    x: titleX, y: detailY,
                                    role: .mono, sizePt: 10.2,
                                    color: aaMutedInk, opacity: rowOpacity * mixFloat(0.86, 1.0, light),
                                    clipPx: listClipPx
                                )
                                detailY += 14.0
                            }
                            if let dw = rl.disagreeText {
                                let fittedDisagree = atlas.truncateSingleLine(
                                    text: dw,
                                    role: .regular, sizePt: 10.4,
                                    maxWidthPt: CGFloat(titleMaxW)
                                )
                                ctx.drawLine(
                                    fittedDisagree,
                                    x: titleX, y: detailY,
                                    role: .regular, sizePt: 10.4,
                                    color: staleInk, opacity: rowOpacity * mixFloat(0.94, 1.0, light),
                                    clipPx: listClipPx
                                )
                                detailY += 14.0
                            }

                            let expandHit = CGRect(
                                x: CGFloat(pTagX),
                                y: CGFloat(fy),
                                width: CGFloat(max(40, rightBtnX - pTagX - 2)),
                                height: CGFloat(max(isCompactPhone ? 44 : 32, detailY - fy + 4))
                            ).intersection(listClipRect)
                            if !expandHit.isNull {
                                appendForwardHit(
                                    expandHit,
                                    action: .toggleReviewFindingExpanded(f.id),
                                    label: "\(rl.isExpanded ? "Collapse" : "Expand") \(f.title)"
                                )
                            }

                            // Expanded borderless recessed body + suggestion well
                            if rl.isExpanded && (!rl.bodyLines.isEmpty || !rl.suggestionLines.isEmpty) {
                                let wellH = Float(rl.bodyLines.count) * 14.5
                                    + (rl.suggestionLines.isEmpty ? 0 : (6 + Float(rl.suggestionLines.count) * 14.0))
                                    + 12
                                let wellW = max(40, dockX + padX + innerW - titleX)
                                let wellFill = mixColor(
                                    SIMD4<Float>(1, 1, 1, 0.044),
                                    SIMD4<Float>(0.07, 0.07, 0.08, 0.048),
                                    light
                                )
                                ctx.addSolidRect(
                                    x: titleX, y: detailY + 2, w: wellW, h: wellH,
                                    radius: 7, fill: wellFill, border: .zero, borderWidth: 0,
                                    opacity: rowOpacity, clipPx: listClipPx
                                )
                                var wy = detailY + 8
                                for bl in rl.bodyLines {
                                    ctx.drawLine(
                                        bl,
                                        x: titleX + 8, y: wy,
                                        role: .regular, sizePt: 11.0,
                                        color: pal.textSecondary, opacity: rowOpacity * 0.94,
                                        clipPx: listClipPx
                                    )
                                    wy += 14.5
                                }
                                if !rl.suggestionLines.isEmpty {
                                    wy += 4
                                    for sl in rl.suggestionLines {
                                        ctx.drawLine(
                                            sl,
                                            x: titleX + 8, y: wy,
                                            role: .mono, sizePt: 10.4,
                                            color: pal.textPrimary, opacity: rowOpacity * 0.92,
                                            clipPx: listClipPx
                                        )
                                        wy += 14.0
                                    }
                                }
                            }
                        }
                        fy += rl.rowHeight
                    }
                    rowY = listTopY + listViewportH

                    // Optional dismissed toggle
                    if !dismissedFindings.isEmpty {
                        rowY += 4
                        let dLabel = state.reviewForwardShowDismissed
                            ? "Hide dismissed"
                            : "Show \(dismissedFindings.count) dismissed"
                        let dW = Float(atlas.measureWidth(text: dLabel, role: .medium, sizePt: 10.8)) + 10
                        ctx.drawLine(
                            dLabel,
                            x: dockX + padX, y: rowY + (dismissedToggleH - 13) * 0.5,
                            role: .medium, sizePt: 10.8,
                            color: aaMutedInk, opacity: splitChatAlpha * mixFloat(0.88, 1.0, light),
                            clipPx: cardClipPx
                        )
                        appendForwardHit(
                            CGRect(x: CGFloat(dockX + padX - 4), y: CGFloat(rowY), width: CGFloat(max(64, dW + 8)), height: CGFloat(dismissedToggleH)),
                            action: .toggleReviewShowDismissed,
                            label: dLabel
                        )
                        rowY += dismissedToggleH
                    }

                    // Blocked & error whispers
                    if !blockedLines.isEmpty {
                        rowY += 6
                        for line in blockedLines {
                            ctx.drawLine(
                                line,
                                x: dockX + padX, y: rowY,
                                role: .medium, sizePt: 11.0,
                                color: pal.textSecondary, opacity: splitChatAlpha * 0.92,
                                clipPx: cardClipPx
                            )
                            rowY += 14.5
                        }
                    }
                    if !errorLines.isEmpty {
                        rowY += 6
                        for line in errorLines {
                            ctx.drawLine(
                                line,
                                x: dockX + padX, y: rowY,
                                role: .medium, sizePt: 11.0,
                                color: pal.badRose, opacity: splitChatAlpha * 0.96,
                                clipPx: cardClipPx
                            )
                            rowY += 14.5
                        }
                    }

                    rowY += 10

                    // Primary inverted monochrome `Fix selected (N)` CTA
                    let effectiveAllowStale = info.effectiveAllowStale(state.reviewForwardAllowStale)
                    let ctaLabel: String = {
                        if state.reviewForwardSending { return "Sending…" }
                        let n = selectedIds.count
                        if info.needsResume {
                            return n > 0 ? "Resume & fix (\(n))" : "Fix selected (0)"
                        }
                        return "Fix selected (\(n))"
                    }()
                    let canFixSelected = !state.reviewForwardLoading
                        && !state.reviewForwardSending
                        && !state.reviewForwardInfoStale
                        && state.reviewForwardUpdatingFindingId == nil
                        && info.blockedReason == nil
                        && !selectedIds.isEmpty
                        && (!info.stale || effectiveAllowStale)
                    let measuredCtaW = Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12)) + 28
                    let ctaW = min(innerW, max(124, measuredCtaW))
                    let ctaX = dockX + padX + innerW - ctaW

                    let leftFootText: String = {
                        if let sent = state.reviewForwardSentSelectedSummary, sent.sentCount > 0 {
                            let noun = sent.sentCount == 1 ? "finding" : "findings"
                            return "Sent \(sent.sentCount) \(noun) to \(builderTitle)"
                        }
                        return "Quoted untrusted findings"
                    }()
                    let leftFootMaxW = ctaX - (dockX + padX) - 10
                    if leftFootMaxW > 48 {
                        let fittedFoot = atlas.truncateSingleLine(
                            text: leftFootText,
                            role: .regular, sizePt: 10.5,
                            maxWidthPt: CGFloat(leftFootMaxW)
                        )
                        ctx.drawLine(
                            fittedFoot,
                            x: dockX + padX, y: rowY + (actionRowH - 13.0) * 0.5,
                            role: .regular, sizePt: 10.5,
                            color: aaMutedInk, opacity: splitChatAlpha * mixFloat(0.82, 1.0, light),
                            clipPx: cardClipPx
                        )
                    }

                    let ctaRect = UIPrimitives.drawPrimaryButton(
                        ctx: ctx,
                        label: ctaLabel,
                        x: ctaX, y: rowY, w: ctaW, h: actionRowH,
                        enabled: canFixSelected,
                        opacity: splitChatAlpha,
                        clipPx: cardClipPx
                    )
                    appendForwardHit(
                        ctaRect,
                        action: .confirmReviewFixSelected(
                            sessionId: info.sessionId,
                            targetId: info.reviewOf,
                            findingIds: selectedIds,
                            allowResume: info.needsResume,
                            allowStale: effectiveAllowStale
                        ),
                        label: ctaLabel,
                        isEnabled: canFixSelected
                    )

                    dockCursorY = cardY - 8
                } else {
                    // Prose-only fallback when no structured findings exist
                    let headerRowH: Float = isCompactPhone ? 44 : 20

                    let previewIsMono = (scopedInfo?.replyPreview?.isEmpty == false)
                    let previewLines: [String] = {
                        if let preview = scopedInfo?.replyPreview, !preview.isEmpty {
                            return atlas.wrapLines(
                                text: preview,
                                role: .mono,
                                sizePt: 10.8,
                                maxWidthPt: CGFloat(max(40, innerW - 20)),
                                maxLines: 4,
                                ellipsisOnTruncate: true
                            )
                        }
                        if state.reviewForwardLoading {
                            return ["Loading latest findings…"]
                        }
                        return ["No completed findings to preview yet."]
                    }()
                    let previewLineH: Float = 15.0
                    let previewBoxH: Float = max(30, Float(previewLines.count) * previewLineH + 14)

                    let noteText = "Sent as quoted untrusted review findings — never an automatic approval."
                    let noteLines = atlas.wrapLines(
                        text: noteText,
                        role: .regular,
                        sizePt: 10.6,
                        maxWidthPt: CGFloat(innerW),
                        maxLines: 2,
                        ellipsisOnTruncate: true
                    )
                    let noteH = Float(noteLines.count) * 14.0

                    let cardH = padY + headerRowH + 8
                        + (isStaleReview ? (staleBannerH + 8) : 0)
                        + previewBoxH + 7 + noteH + blockedH + errorH + 10 + actionRowH + padY
                    let cardY = dockCursorY - cardH

                    UIPrimitives.drawSettingsGroup(
                        ctx: ctx,
                        x: dockX, y: cardY, w: dockW, h: cardH,
                        radius: 12, opacity: splitChatAlpha
                    )

                    var rowY = cardY + padY

                    // Header: "Forward blind findings to <builder>" + right-aligned quiet Refresh & Cancel
                    var hdrRightX = dockX + dockW - padX
                    let proseHdrTextY = rowY + (headerRowH - 14.0) * 0.5
                    let proseHdrInk = mixColor(pal.textMuted, SIMD4<Float>(0.30, 0.31, 0.35, 1.0), light)
                    let cancelLabel = "Cancel"
                    let cancelW = max(isCompactPhone ? 44 : 0, Float(atlas.measureWidth(text: cancelLabel, role: .medium, sizePt: 11.2)) + 10)
                    let cancelRect = CGRect(x: CGFloat(hdrRightX - cancelW), y: CGFloat(rowY), width: CGFloat(cancelW), height: CGFloat(isCompactPhone ? 44 : 22))
                    ctx.drawLine(
                        cancelLabel,
                        x: Float(cancelRect.minX) + (cancelW - Float(atlas.measureWidth(text: cancelLabel, role: .medium, sizePt: 11.2))) * 0.5,
                        y: proseHdrTextY,
                        role: .medium, sizePt: 11.2,
                        color: proseHdrInk,
                        opacity: splitChatAlpha * (state.reviewForwardSending ? 0.40 : mixFloat(0.88, 1.0, light)),
                        clipPx: chatDockClipPx
                    )
                    if !state.reviewForwardSending {
                        appendForwardHit(cancelRect, action: .closeReviewForwardPanel, label: "Cancel forwarding findings")
                    }
                    hdrRightX -= (cancelW + 4)

                    let refreshLabel = "Refresh"
                    let refreshW = max(isCompactPhone ? 44 : 0, Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 11.2)) + 10)
                    let refreshDisabled = state.reviewForwardLoading || state.reviewForwardSending || state.reviewForwardUpdatingFindingId != nil
                    let refreshRect = CGRect(x: CGFloat(hdrRightX - refreshW), y: CGFloat(rowY), width: CGFloat(refreshW), height: CGFloat(isCompactPhone ? 44 : 22))
                    ctx.drawLine(
                        refreshLabel,
                        x: Float(refreshRect.minX) + (refreshW - Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 11.2))) * 0.5,
                        y: proseHdrTextY,
                        role: .medium, sizePt: 11.2,
                        color: proseHdrInk,
                        opacity: splitChatAlpha * (refreshDisabled ? 0.40 : mixFloat(0.88, 1.0, light)),
                        clipPx: chatDockClipPx
                    )
                    if !refreshDisabled {
                        appendForwardHit(refreshRect, action: .refreshReviewForwardInfo, label: "Refresh review findings")
                    }
                    hdrRightX -= (refreshW + 8)

                    let titleMaxW = CGFloat(max(40, hdrRightX - (dockX + padX)))
                    let hdrTitle = atlas.truncateSingleLine(
                        text: "Forward blind findings to \(builderTitle)",
                        role: .semibold, sizePt: 12.2, maxWidthPt: titleMaxW
                    )
                    ctx.drawLine(
                        hdrTitle,
                        x: dockX + padX, y: rowY + (headerRowH - 14.8) * 0.5,
                        role: .semibold, sizePt: 12.2,
                        color: pal.textPrimary, opacity: splitChatAlpha
                    )
                    rowY += headerRowH + 8

                    if isStaleReview {
                        ctx.addSolidRect(
                            x: dockX + padX, y: rowY, w: innerW, h: staleBannerH,
                            radius: 9, fill: staleFill, border: .zero, borderWidth: 0,
                            opacity: splitChatAlpha, clipPx: chatDockClipPx
                        )
                        var sy = rowY + 8
                        for line in staleLines {
                            ctx.drawLine(
                                line,
                                x: dockX + padX + 10, y: sy,
                                role: .medium, sizePt: 11.0,
                                color: staleInk, opacity: splitChatAlpha,
                                clipPx: chatDockClipPx
                            )
                            sy += 14.5
                        }
                        sy += 4
                        let cbY = sy + (staleOptInRowH - 16) * 0.5
                        UIPrimitives.drawMonochromeCheckbox(
                            ctx: ctx,
                            checked: state.reviewForwardAllowStale,
                            x: dockX + padX + 10,
                            y: cbY,
                            size: 16,
                            enabled: !state.reviewForwardSending,
                            opacity: splitChatAlpha,
                            clipPx: chatDockClipPx
                        )
                        ctx.drawLine(
                            "Send anyway",
                            x: dockX + padX + 33, y: cbY + 1.5,
                            role: .semibold, sizePt: 11.2,
                            color: staleInk, opacity: splitChatAlpha,
                            clipPx: chatDockClipPx
                        )
                        if !state.reviewForwardSending {
                            appendForwardHit(
                                CGRect(x: CGFloat(dockX + padX), y: CGFloat(sy), width: CGFloat(innerW), height: CGFloat(staleOptInRowH)),
                                action: .toggleReviewAllowStale,
                                label: "Send anyway despite stale review"
                            )
                        }
                        rowY += staleBannerH + 8
                    }

                    // Authoritative reply preview box (up to 4 wrapped lines, borderless recessed tonal well)
                    let previewFill = mixColor(
                        SIMD4<Float>(1, 1, 1, 0.044),
                        SIMD4<Float>(0.07, 0.07, 0.08, 0.048),
                        light
                    )
                    ctx.addSolidRect(
                        x: dockX + padX, y: rowY, w: innerW, h: previewBoxH,
                        radius: 8, fill: previewFill, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha
                    )
                    var py = rowY + 7
                    for line in previewLines {
                        ctx.drawLine(
                            line,
                            x: dockX + padX + 10, y: py,
                            role: previewIsMono ? .mono : .regular,
                            sizePt: previewIsMono ? 10.8 : 11.2,
                            color: previewIsMono ? pal.textSecondary : pal.textMuted,
                            opacity: splitChatAlpha * (previewIsMono ? 0.94 : 0.86)
                        )
                        py += previewLineH
                    }
                    rowY += previewBoxH + 7

                    // Calm untrusted-data reminder
                    for line in noteLines {
                        ctx.drawLine(
                            line,
                            x: dockX + padX, y: rowY,
                            role: .regular, sizePt: 10.6,
                            color: pal.textMuted, opacity: splitChatAlpha * 0.84
                        )
                        rowY += 14.0
                    }

                    // Optional blocked reason whisper
                    if !blockedLines.isEmpty {
                        rowY += 6
                        for line in blockedLines {
                            ctx.drawLine(
                                line,
                                x: dockX + padX, y: rowY,
                                role: .medium, sizePt: 11.0,
                                color: pal.textSecondary, opacity: splitChatAlpha * 0.92
                            )
                            rowY += 14.5
                        }
                    }

                    // Optional error whisper
                    if !errorLines.isEmpty {
                        rowY += 6
                        for line in errorLines {
                            ctx.drawLine(
                                line,
                                x: dockX + padX, y: rowY,
                                role: .medium, sizePt: 11.0,
                                color: pal.badRose, opacity: splitChatAlpha * 0.96
                            )
                            rowY += 14.5
                        }
                    }

                    rowY += 10

                    // Primary inverted monochrome confirmation CTA (disabled while loading/sending/stale/blocked/missing digest)
                    let ctaLabel = Self.reviewForwardPrimaryLabel(
                        sending: state.reviewForwardSending,
                        info: scopedInfo,
                        builderTitle: builderTitle,
                        sentDigest: sentDigest
                    )
                    let effectiveAllowStale = scopedInfo?.effectiveAllowStale(state.reviewForwardAllowStale) ?? false
                    let canConfirm = !state.reviewForwardLoading
                        && !state.reviewForwardSending
                        && !state.reviewForwardInfoStale
                        && (scopedInfo?.blockedReason == nil)
                        && (scopedInfo?.replyDigest?.isEmpty == false)
                        && (!isStaleReview || effectiveAllowStale)
                    let measuredCtaW = Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12)) + 28
                    let ctaW = min(innerW, max(124, measuredCtaW))
                    let ctaX = dockX + padX + innerW - ctaW

                    // Optional subtle character count on left if room allows
                    if let chars = scopedInfo?.replyChars, chars > 0 {
                        let charsText = "\(chars) chars"
                        let charsW = Float(atlas.measureWidth(text: charsText, role: .regular, sizePt: 10.5))
                        if ctaX - (dockX + padX) > charsW + 12 {
                            ctx.drawLine(
                                charsText,
                                x: dockX + padX, y: rowY + (actionRowH - 13.0) * 0.5,
                                role: .regular, sizePt: 10.5,
                                color: pal.textMuted, opacity: splitChatAlpha * 0.78,
                                clipPx: chatDockClipPx
                            )
                        }
                    }

                    let ctaRect = UIPrimitives.drawPrimaryButton(
                        ctx: ctx,
                        label: ctaLabel,
                        x: ctaX, y: rowY, w: ctaW, h: actionRowH,
                        enabled: canConfirm,
                        opacity: splitChatAlpha,
                        clipPx: chatDockClipPx
                    )
                    if canConfirm,
                       let info = scopedInfo,
                       let digest = info.replyDigest, !digest.isEmpty {
                        appendForwardHit(
                            ctaRect,
                            action: .confirmReviewForward(
                                sessionId: info.sessionId,
                                targetId: info.reviewOf,
                                replyDigest: digest,
                                allowResume: info.needsResume
                            ),
                            label: ctaLabel,
                            isEnabled: true
                        )
                    } else {
                        appendForwardHit(
                            ctaRect,
                            action: .confirmReviewForward(
                                sessionId: scopedInfo?.sessionId ?? activeSess.id,
                                targetId: scopedInfo?.reviewOf ?? reviewOf,
                                replyDigest: scopedInfo?.replyDigest ?? "",
                                allowResume: scopedInfo?.needsResume ?? false
                            ),
                            label: ctaLabel,
                            isEnabled: false
                        )
                    }

                    dockCursorY = cardY - 8
                }
            } else {
                // Collapsed Step-1 quiet borderless tonal strip (`radius: 10`, `borderWidth: 0`)
                let chatDockClipRect = CGRect(x: CGFloat(cx), y: CGFloat(threadTop), width: CGFloat(cw), height: CGFloat(max(0, windowH - threadTop)))
                let chatDockClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, max(0, windowH - threadTop) * scale)
                func appendCollapsedHit(_ rect: CGRect, action: HitAction, label: String) {
                    guard splitChatAlpha > 0.5 else { return }
                    let clipped = rect.intersection(chatDockClipRect)
                    guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
                    ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label))
                }

                let stripH: Float = isCompactPhone ? 44 : 32
                let stripY = dockCursorY - stripH
                ctx.addSolidRect(
                    x: dockX, y: stripY, w: dockW, h: stripH,
                    radius: 10, fill: subtleSurfaceFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: chatDockClipPx
                )

                if sentDigest == nil {
                    // Left-aligned trigger pill so it never overlaps the right-aligned Step-2 confirmation CTA on double-click!
                    let triggerMaxW = min(dockW - 20, max(120, dockW * 0.68))
                    let rawTrigger: String = {
                        if let info = scopedInfo, info.hasStructuredFindings {
                            return "\(info.summaryLine) · Review & fix…"
                        }
                        return "Send findings to \(builderTitle)…"
                    }()
                    let triggerText = atlas.truncateSingleLine(
                        text: rawTrigger,
                        role: .medium, sizePt: 11.6,
                        maxWidthPt: CGFloat(max(40, triggerMaxW - 20))
                    )
                    let triggerTextW = Float(atlas.measureWidth(text: triggerText, role: .medium, sizePt: 11.6))
                    let triggerHitW = min(dockW - 12, triggerTextW + 24)
                    ctx.drawLine(
                        triggerText,
                        x: dockX + 12, y: stripY + (stripH - 14.0) * 0.5,
                        role: .medium, sizePt: 11.6,
                        color: pal.textPrimary, opacity: splitChatAlpha * 0.92,
                        clipPx: chatDockClipPx
                    )
                    appendCollapsedHit(
                        CGRect(x: CGFloat(dockX + 4), y: CGFloat(stripY), width: CGFloat(triggerHitW), height: CGFloat(stripH)),
                        action: .openReviewForwardPanel,
                        label: rawTrigger
                    )
                } else {
                    var rightEdge = dockX + dockW - 10
                    let againLabel = "Send again"
                    let againW = max(isCompactPhone ? 44 : 0, Float(atlas.measureWidth(text: againLabel, role: .medium, sizePt: 11.0)) + 10)
                    let againH: Float = isCompactPhone ? stripH : 24
                    let againY: Float = isCompactPhone ? stripY : (stripY + 4)
                    let againRect = CGRect(
                        x: CGFloat(rightEdge - againW),
                        y: CGFloat(againY),
                        width: CGFloat(againW),
                        height: CGFloat(againH)
                    )
                    ctx.drawLine(
                        againLabel,
                        x: Float(againRect.minX) + (againW - Float(atlas.measureWidth(text: againLabel, role: .medium, sizePt: 11.0))) * 0.5,
                        y: stripY + (stripH - 13.4) * 0.5,
                        role: .medium, sizePt: 11.0,
                        color: pal.textSecondary, opacity: splitChatAlpha * 0.94,
                        clipPx: chatDockClipPx
                    )
                    appendCollapsedHit(againRect, action: .openReviewForwardPanel, label: "Send findings again")
                    rightEdge -= (againW + 6)

                    let openMaxW = CGFloat(max(56, min(168, (rightEdge - dockX) * 0.46)))
                    let openLabel = atlas.truncateSingleLine(
                        text: "Open \(builderTitle)",
                        role: .medium, sizePt: 11.0,
                        maxWidthPt: max(36, openMaxW - 16)
                    )
                    let openW = max(isCompactPhone ? 44 : 0, Float(atlas.measureWidth(text: openLabel, role: .medium, sizePt: 11.0)) + 16)
                    let openVisualH: Float = 22
                    let openVisualY = stripY + (stripH - openVisualH) * 0.5
                    let openHitRect = CGRect(
                        x: CGFloat(rightEdge - openW),
                        y: CGFloat(isCompactPhone ? stripY : openVisualY),
                        width: CGFloat(openW),
                        height: CGFloat(isCompactPhone ? stripH : openVisualH)
                    )
                    ctx.addSolidRect(
                        x: Float(openHitRect.minX), y: openVisualY, w: openW, h: openVisualH,
                        radius: 11, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha * 0.90, clipPx: chatDockClipPx
                    )
                    ctx.drawLine(
                        openLabel,
                        x: Float(openHitRect.minX) + (openW - Float(atlas.measureWidth(text: openLabel, role: .medium, sizePt: 11.0))) * 0.5,
                        y: stripY + (stripH - 13.4) * 0.5,
                        role: .medium, sizePt: 11.0,
                        color: pal.textPrimary, opacity: splitChatAlpha * 0.94,
                        clipPx: chatDockClipPx
                    )
                    appendCollapsedHit(openHitRect, action: .selectSession(reviewOf), label: "Open \(builderTitle)")
                    rightEdge -= (openW + 8)

                    let sentMaxW = CGFloat(max(36, rightEdge - (dockX + 12)))
                    if sentMaxW > 40 {
                        let sentLabel = atlas.truncateSingleLine(
                            text: "Sent findings to \(builderTitle)",
                            role: .regular, sizePt: 11.2,
                            maxWidthPt: sentMaxW
                        )
                        ctx.drawLine(
                            sentLabel,
                            x: dockX + 12, y: stripY + (stripH - 13.6) * 0.5,
                            role: .regular, sizePt: 11.2,
                            color: mixColor(pal.textMuted, SIMD4<Float>(0.30, 0.31, 0.35, 1.0), light),
                            opacity: splitChatAlpha * mixFloat(0.90, 1.0, light)
                        )
                    }
                }
                dockCursorY = stripY - 6
            }
        }

        if let limitMsg = state.liveLimit, !limitMsg.isEmpty {
            let isTurnActive = (state.livePhase == "working" || state.livePhase == "starting")
            let isReadOnlyReview = (state.activeSession?.reviewOf?.isEmpty == false)
            let canOfferCarryOver = !isTurnActive && !isReadOnlyReview && state.pendingRequests.isEmpty
            let carryCandidate = canOfferCarryOver ? state.bestCarryOverCandidate() : nil
            let activeSid = state.activeSessionId
            let isSwitching = activeSid.map { state.threadSwitchInFlightSessionIds.contains($0) } ?? false

            let btnLabel = carryCandidate.map { isSwitching ? "Switching…" : "Continue in \($0.label)" }
            let measuredBtnW: Float = btnLabel.map {
                max(92, Float(atlas.measureWidth(text: $0, role: .medium, sizePt: 12.0)) + 22)
            } ?? 0
            // Stack the Continue button on a second row whenever single-line layout would truncate the destination account name.
            let fitsSingleRow = (carryCandidate != nil && measuredBtnW <= dockW * 0.56 && (dockW - measuredBtnW - 28) >= 90)
            let stackCarryRow = (carryCandidate != nil && !fitsSingleRow)
            let banH: Float = stackCarryRow ? 54 : 28
            let bY = dockCursorY - banH

            ctx.addSolidRect(
                x: dockX, y: bY, w: dockW, h: banH,
                radius: 9, fill: SIMD4<Float>(0.98, 0.64, 0.14, 0.14), border: .zero, borderWidth: 0,
                opacity: splitChatAlpha
            )

            var textMaxW = max(40, dockW - 20)
            if let carry = carryCandidate, let label = btnLabel, let sid = activeSid, !sid.isEmpty {
                let btnW: Float
                let btnX: Float
                let btnY: Float
                let btnH: Float
                if stackCarryRow {
                    btnW = min(measuredBtnW, max(92, dockW - 16))
                    btnX = dockX + 8
                    btnY = bY + 26
                    btnH = 22
                } else {
                    btnW = measuredBtnW
                    btnX = dockX + dockW - btnW - 4
                    btnY = bY + 3
                    btnH = banH - 6
                    textMaxW = max(40, (btnX - 8) - (dockX + 10))
                }
                let btnRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: label,
                    x: btnX, y: btnY, w: btnW, h: btnH,
                    tone: .amber,
                    clipPx: .zero
                )
                if !isSwitching {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: btnRect,
                        action: .carryOverActiveThread(sourceSessionId: sid, backend: carry.backend, profile: carry.profile),
                        accessibilityLabel: "Continue thread in \(carry.label)",
                        region: .chatBody
                    ))
                }
            }
            ctx.drawLine(
                atlas.truncateSingleLine(text: limitMsg, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(textMaxW)),
                x: dockX + 10, y: bY + 7,
                role: .medium, sizePt: 11.0,
                color: pal.warnAmber, opacity: splitChatAlpha * 0.96
            )
            ctx.addAXStaticText(
                id: "chat-live-limit",
                region: .chatBody,
                text: limitMsg,
                rectPt: CGRect(x: CGFloat(dockX + 10), y: CGFloat(bY), width: CGFloat(textMaxW), height: stackCarryRow ? 24 : CGFloat(banH)),
                isHeading: false
            )
            dockCursorY = bY - 6
        } else if let errMsg = state.liveError, !errMsg.isEmpty {
            let banH: Float = 26
            let bY = dockCursorY - banH
            ctx.addSolidRect(
                x: dockX, y: bY, w: dockW, h: banH,
                radius: 9, fill: SIMD4<Float>(0.92, 0.30, 0.34, 0.14), border: .zero, borderWidth: 0,
                opacity: splitChatAlpha
            )
            ctx.drawLine(
                atlas.truncateSingleLine(text: errMsg, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(max(40, dockW - 20))),
                x: dockX + 10, y: bY + 6,
                role: .medium, sizePt: 11.0,
                color: pal.badRose, opacity: splitChatAlpha * 0.96
            )
            dockCursorY = bY - 6
        } else if let noteMsg = state.liveAgentNote, !noteMsg.isEmpty {
            let banH: Float = 26
            let bY = dockCursorY - banH
            ctx.addSolidRect(
                x: dockX, y: bY, w: dockW, h: banH,
                radius: 9, fill: subtleSurfaceFill, border: .zero, borderWidth: 0,
                opacity: splitChatAlpha
            )
            ctx.drawLine(
                atlas.truncateSingleLine(text: noteMsg, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(max(40, dockW - 20))),
                x: dockX + 10, y: bY + 6,
                role: .medium, sizePt: 11.0,
                color: pal.textSecondary, opacity: splitChatAlpha * 0.94
            )
            dockCursorY = bY - 6
        }

        if !state.liveQueuedMessages.isEmpty {
            let queuedH: Float = 24
            let qY = dockCursorY - queuedH
            ctx.addSolidRect(
                x: dockX, y: qY, w: dockW, h: queuedH,
                radius: 8, fill: subtleSurfaceFill, border: .zero, borderWidth: 0,
                opacity: splitChatAlpha
            )
            let firstQueued = state.liveQueuedMessages[0]
            let extraSuffix = state.liveQueuedMessages.count > 1 ? " (+\(state.liveQueuedMessages.count - 1))" : ""
            let qText = "Queued: \(firstQueued)\(extraSuffix)"
            ctx.drawLine(
                atlas.truncateSingleLine(text: qText, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(max(40, dockW - 20))),
                x: dockX + 10, y: qY + 5.5,
                role: .medium, sizePt: 11.0,
                color: pal.textMuted, opacity: splitChatAlpha * 0.92
            )
            dockCursorY = qY - 6
        }

        let checklist = state.activeChecklist
        if !checklist.isEmpty {
            let doneCount = checklist.filter { $0.state == "done" }.count
            let activeItem = checklist.first(where: { $0.state == "doing" })
                ?? checklist.first(where: { $0.state != "done" })
                ?? checklist.last

            if state.checklistExpanded {
                let shownItems = Array(checklist.prefix(8))
                let headerRowH: Float = 24
                let rowH: Float = 19
                let cardH = headerRowH + Float(shownItems.count) * rowH + 8
                let cardY = dockCursorY - cardH
                ctx.addSolidRect(
                    x: dockX, y: cardY, w: dockW, h: cardH,
                    radius: 10, fill: subtleSurfaceFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha
                )
                let hdrText = "Steps · \(doneCount)/\(checklist.count)"
                ctx.drawLine(
                    hdrText, x: dockX + 10, y: cardY + 6,
                    role: .medium, sizePt: 11.0, color: pal.textSecondary, opacity: splitChatAlpha
                )
                ctx.drawLine(
                    "⌃", x: dockX + dockW - 18, y: cardY + 5.5,
                    role: .medium, sizePt: 11.0, color: pal.textMuted, opacity: splitChatAlpha * 0.85
                )
                if splitChatAlpha > 0.5 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(dockX), y: CGFloat(cardY), width: CGFloat(dockW), height: CGFloat(headerRowH)),
                        action: .toggleChecklistExpanded,
                        region: .chatBody,
                        semantics: .disclosure(expanded: true)
                    ))
                }

                var ry = cardY + headerRowH + 2
                for item in shownItems {
                    let marker: String
                    let markerCol: SIMD4<Float>
                    let textCol: SIMD4<Float>
                    switch item.state {
                    case "done":
                        marker = "✓"
                        markerCol = pal.goodGreen
                        textCol = pal.textMuted
                    case "doing":
                        marker = "●"
                        markerCol = pal.textPrimary
                        textCol = pal.textPrimary
                    default:
                        marker = "○"
                        markerCol = pal.textMuted
                        textCol = pal.textSecondary
                    }
                    ctx.drawLine(marker, x: dockX + 11, y: ry + 2.5, role: .medium, sizePt: 10.5, color: markerCol, opacity: splitChatAlpha * 0.92)
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: item.text, role: .regular, sizePt: 11.2, maxWidthPt: CGFloat(max(40, dockW - 36))),
                        x: dockX + 26, y: ry + 2.5,
                        role: .regular, sizePt: 11.2, color: textCol, opacity: splitChatAlpha * 0.94
                    )
                    ry += rowH
                }
                dockCursorY = cardY - 6
            } else {
                let barH: Float = 26
                let barY = dockCursorY - barH
                ctx.addSolidRect(
                    x: dockX, y: barY, w: dockW, h: barH,
                    radius: 9, fill: subtleSurfaceFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha
                )
                let summaryStr: String
                if let active = activeItem {
                    summaryStr = "\(doneCount)/\(checklist.count) · \(active.text)"
                } else {
                    summaryStr = "Steps · \(doneCount)/\(checklist.count)"
                }
                ctx.drawLine(
                    atlas.truncateSingleLine(text: summaryStr, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(40, dockW - 32))),
                    x: dockX + 10, y: barY + 6,
                    role: .medium, sizePt: 11.2, color: pal.textSecondary, opacity: splitChatAlpha * 0.94
                )
                ctx.drawLine(
                    "⌄", x: dockX + dockW - 18, y: barY + 5.5,
                    role: .medium, sizePt: 11.0, color: pal.textMuted, opacity: splitChatAlpha * 0.85
                )
                if splitChatAlpha > 0.5 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(dockX), y: CGFloat(barY), width: CGFloat(dockW), height: CGFloat(barH)),
                        action: .toggleChecklistExpanded,
                        region: .chatBody,
                        semantics: .disclosure(expanded: false)
                    ))
                }
                dockCursorY = barY - 6
            }
        }

        let threadBottom: Float = max(threadTop + 80, dockCursorY - 6)
        let threadH: Float = max(80, threadBottom - threadTop)
        let threadClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, threadH * scale)
        let textMaxW = CGFloat(max(80, cw - 46))

        let isWorking = (state.livePhase == "working" || state.livePhase == "starting")
        let liveStatusLabel: String? = {
            guard isWorking else { return nil }
            if state.livePhase == "starting" {
                switch state.activeSession?.backend.lowercased() {
                case "claude": return "Starting Claude…"
                case "codex": return "Starting Codex…"
                case "antigravity": return "Starting Antigravity…"
                default: return "Starting…"
                }
            }
            if let f = state.liveFocus, !f.isEmpty { return f }
            if let lastTool = state.liveActiveTools.last {
                if let sum = lastTool.summary, !sum.isEmpty { return sum }
                let clean = SuperspaceClient.summarizeToolUse(name: lastTool.name, input: nil)
                return clean.displayText
            }
            if state.liveThinking { return "Thinking…" }
            if let g = state.activeSession?.glance, !g.isEmpty { return g }
            return "Thinking…"
        }()

        let isParentExited = InlineMentionHelper.isParentSessionExited(status: state.exactActiveSession?.status)
        let parentBackendLabel = InlineMentionHelper.backendDisplayName(state.exactActiveSession?.backend)
        let visibleMentions = state.visibleInlineMentions

        // True lazy O(visible + log N) virtualized chat layout
        virtualizer.update(
            entries: state.entries,
            livePartialText: state.livePartialText,
            maxWidthPt: textMaxW,
            atlas: atlas,
            expandedToolIds: state.expandedToolIds,
            toolOutputsById: state.toolOutputsById,
            sessionId: state.activeSessionId ?? "",
            expandedActivityGroupIds: state.expandedActivityGroupIds,
            toolErrorsById: state.toolErrorsById,
            toolPatchStatsById: state.toolPatchStatsById,
            turnCheckpoints: state.turnCheckpoints,
            isWorking: isWorking,
            liveStatusLabel: liveStatusLabel,
            liveTurnStartedAt: state.liveTurnStartedAt,
            liveThoughtPreview: state.liveThoughtPreview,
            liveThoughtExpanded: state.liveThoughtExpanded,
            toolInputsById: state.toolInputsById,
            toolDiffHunksById: state.toolDiffHunksById,
            liveActiveTools: state.liveActiveTools,
            toolAgentIdsById: state.toolAgentIdsById,
            toolChildSessionIdsById: state.toolChildSessionIdsById,
            sessionsById: (state.toolChildSessionIdsById.isEmpty && state.toolAgentIdsById.isEmpty)
                ? [:]
                : Dictionary(uniqueKeysWithValues: state.sessions.map { ($0.id, $0) }),
            expandedOverflowIds: state.expandedOverflowIds,
            toolMetadataVersion: state.toolMetadataVersion,
            inlineMentions: visibleMentions,
            inlineMentionErrorsById: state.inlineMentionErrorsById,
            inlineMentionActionInFlightIds: state.inlineMentionActionInFlightIds,
            inlineMentionNeedsResumeIds: state.inlineMentionNeedsResumeIds,
            parentBackendLabel: parentBackendLabel,
            isParentExited: isParentExited,
            isCompactPhone: usesTouchTargets
        )
        let resolvedVisible = virtualizer.resolveVisibleBlocks(
            viewportHeight: threadH,
            scrollYFromBottom: Float(state.threadScrollY),
            driftY: driftY,
            overscan: state.isLiveResizing ? 80 : 380
        )
        let totalContentH = resolvedVisible.totalContentHeight
        let computedMaxScrollY = Double(max(0, totalContentH - threadH + 16))
        let effectiveScrollY = resolvedVisible.anchoredScrollY ?? Float(state.threadScrollY)
        let startY = threadTop + max(0, threadH - totalContentH) - Float(max(0, totalContentH - threadH)) + effectiveScrollY + driftY
        let visibleBlocks = resolvedVisible.blocks

        // Unified content-column mist behind the visible chat stream (empty-stage Ari hero stays over sharp backdrop)
        if splitChatAlpha > 0.02, let firstBlk = visibleBlocks.first, let lastBlk = visibleBlocks.last {
            let firstY = max(threadTop - 4, startY + firstBlk.yOffset - ChatVirtualizer.topPaddingPt - 4)
            let lastBottom = min(threadBottom, startY + lastBlk.yOffset + lastBlk.height - ChatVirtualizer.topPaddingPt + 6)
            if lastBottom > firstY + 8 {
                ctx.addCloudRegion(
                    x: cx + 12, y: firstY,
                    w: max(60, cw - 24), h: lastBottom - firstY,
                    radius: 28, opacity: splitChatAlpha
                )
            }
        }

        // Empty-Stage Living Glass Companion Hero anchor: ChatView computes the centered 116pt anchor
        // while SkyOverlayView flies the ONE unified Living Glass sphere smoothly between Hero & Sky Capsule!
        // Never float above an active approval card (keeps approval buttons unobstructed & clickable).
        // While cold-bootstrapping initial sessions (`loadingInitialSessions`) or switching threads
        // (`loadingSessionHistory`) with an empty transient buffer, preserve the current hero state
        // until the snapshot arrives so Ari never jumps out of the composer toward center and snaps back.
        let canShowHero = state.pendingRequests.isEmpty && state.livePendingCount == 0
            && splitChatAlpha > 0.05 && threadH >= 190
        if (state.loadingInitialSessions || state.loadingSessionHistory) && state.entries.isEmpty && canShowHero {
            if state.heroCompanionVisible {
                let heroSize: Float = min(124, max(84, min(cw * 0.28, threadH * 0.34)))
                let heroX = cx + (cw - heroSize) * 0.5
                let heroY = threadTop + (threadH - heroSize) * 0.44
                state.heroOrbAnchorRectPt = CGRect(
                    x: CGFloat(heroX), y: CGFloat(heroY),
                    width: CGFloat(heroSize), height: CGFloat(heroSize)
                )
            }
        } else if state.entries.isEmpty && visibleBlocks.isEmpty
            && !state.loadingEarlier
            && !isWorking && (state.livePartialText?.isEmpty ?? true)
            && canShowHero {
            let heroSize: Float = min(124, max(84, min(cw * 0.28, threadH * 0.34)))
            let heroX = cx + (cw - heroSize) * 0.5
            let heroY = threadTop + (threadH - heroSize) * 0.44
            state.heroOrbAnchorRectPt = CGRect(
                x: CGFloat(heroX), y: CGFloat(heroY),
                width: CGFloat(heroSize), height: CGFloat(heroSize)
            )
            state.heroCompanionVisible = true
        } else {
            state.heroCompanionVisible = false
        }

        if state.loadingEarlier && splitChatAlpha > 0.3 {
            let loadStr = "Loading earlier messages…"
            let loadW = Float(atlas.measureWidth(text: loadStr, role: .medium, sizePt: 10.5))
            ctx.drawLine(
                loadStr,
                x: cx + (cw - loadW) * 0.5, y: threadTop + 2,
                role: .medium, sizePt: 10.5,
                color: pal.textMuted, opacity: splitChatAlpha * 0.85,
                clipPx: threadClipPx
            )
        }

        let inlineCodePillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.07, 0.07, 0.08, 0.058), light)
        let inlineCodeTextCol = mixColor(SIMD4<Float>(0.88, 0.90, 0.94, 0.96), SIMD4<Float>(0.16, 0.16, 0.18, 0.96), light)
        let localChipFill = mixColor(SIMD4<Float>(0.82, 0.88, 0.98, 0.085), SIMD4<Float>(0.12, 0.18, 0.28, 0.068), light)
        let localChipTextCol = mixColor(SIMD4<Float>(0.88, 0.91, 0.96, 0.94), SIMD4<Float>(0.16, 0.22, 0.32, 0.94), light)
        let extLinkTextCol = mixColor(SIMD4<Float>(0.64, 0.78, 0.96, 0.94), SIMD4<Float>(0.16, 0.42, 0.76, 0.94), light)
        let extLinkUnderlineCol = SIMD4<Float>(extLinkTextCol.x, extLinkTextCol.y, extLinkTextCol.z, 0.34)

        func threadEdgeFade(yMid: Float) -> Float {
            let topFade = smoothstep(threadTop - 2, threadTop + 20, yMid)
            let botFade = 1.0 - smoothstep(threadBottom - 26, threadBottom + 2, yMid)
            return topFade * botFade
        }

        let lastLivePartialBlockId: String? = visibleBlocks.last(where: { $0.entryId == "live-partial" })?.id

        func renderRichLines(
            blockId: String,
            lines: [WrappedRichLine],
            baseX: Float,
            startLineY: Float
        ) {
            var ly = startLineY
            for (lineIdx, richLine) in lines.enumerated() {
                if ly + ChatVirtualizer.bodyLineHeightPt >= threadTop - 24 && ly <= threadBottom + 24 {
                    let lineAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + ChatVirtualizer.bodyLineHeightPt * 0.5)
                    if lineAlpha <= 0.01 {
                        ly += ChatVirtualizer.bodyLineHeightPt
                        continue
                    }
                    if lineAlpha > 0.4 && ly + ChatVirtualizer.bodyLineHeightPt >= threadTop && ly <= threadBottom {
                        let lineW: CGFloat = richLine.segments.last.map { CGFloat($0.xOffsetPt + $0.widthPt) }
                            ?? atlas.measureWidth(text: richLine.plainText, role: .regular, sizePt: ChatVirtualizer.bodyFontSizePt)
                        let selSegments: [SelectableTextSegment]
                        if richLine.segments.count == 1 && richLine.segments[0].kind == .plain {
                            selSegments = []
                        } else {
                            var built: [SelectableTextSegment] = []
                            built.reserveCapacity(richLine.segments.count)
                            var utf16Cursor = 0
                            for seg in richLine.segments {
                                let segLen = seg.text.utf16.count
                                let segRole: FontRole
                                let segSize: CGFloat
                                let leadPad: CGFloat
                                switch seg.kind {
                                case .code:
                                    segRole = .mono
                                    segSize = ChatVirtualizer.inlineCodeFontSizePt
                                    leadPad = 5.0
                                case .bold:
                                    segRole = .semibold
                                    segSize = ChatVirtualizer.bodyFontSizePt
                                    leadPad = 0.0
                                case .italic:
                                    segRole = .italic
                                    segSize = ChatVirtualizer.bodyFontSizePt
                                    leadPad = 0.0
                                case .link(let url):
                                    if ChatVirtualizer.isLocalPathURL(url) {
                                        segRole = .mono
                                        segSize = ChatVirtualizer.inlineCodeFontSizePt
                                        leadPad = 4.5
                                    } else {
                                        segRole = .medium
                                        segSize = ChatVirtualizer.bodyFontSizePt
                                        leadPad = 0.0
                                    }
                                case .plain:
                                    segRole = .regular
                                    segSize = ChatVirtualizer.bodyFontSizePt
                                    leadPad = 0.0
                                }
                                built.append(SelectableTextSegment(
                                    text: seg.text,
                                    utf16Start: utf16Cursor,
                                    utf16Length: segLen,
                                    xOffsetPt: CGFloat(seg.xOffsetPt),
                                    widthPt: CGFloat(seg.widthPt),
                                    textLeadingPadPt: leadPad,
                                    role: segRole,
                                    sizePt: segSize
                                ))
                                utf16Cursor += segLen
                            }
                            selSegments = built
                        }
                        selection.registerLine(
                            surface: "chat",
                            blockId: blockId,
                            lineOrdinal: lineIdx,
                            text: richLine.plainText,
                            rectPt: CGRect(x: CGFloat(baseX), y: CGFloat(ly), width: max(12, lineW), height: 18),
                            role: .regular,
                            sizePt: ChatVirtualizer.bodyFontSizePt,
                            trailingJoin: richLine.trailingJoin,
                            segments: selSegments
                        )
                    }
                    for seg in richLine.segments {
                        let segX = baseX + seg.xOffsetPt
                        switch seg.kind {
                        case .code:
                            ctx.addSolidRect(
                                x: segX, y: ly - 1, w: seg.widthPt, h: 18,
                                radius: 5, fill: inlineCodePillFill, border: .zero, borderWidth: 0,
                                opacity: lineAlpha, clipPx: threadClipPx
                            )
                            ctx.drawLine(
                                seg.text,
                                x: segX + 5, y: ly + 1.2,
                                role: .mono, sizePt: ChatVirtualizer.inlineCodeFontSizePt,
                                color: inlineCodeTextCol, opacity: lineAlpha,
                                clipPx: threadClipPx
                            )
                        case .bold:
                            ctx.drawLine(
                                seg.text,
                                x: segX, y: ly,
                                role: .semibold, sizePt: ChatVirtualizer.bodyFontSizePt,
                                color: pal.textPrimary, opacity: lineAlpha * 0.98,
                                clipPx: threadClipPx
                            )
                        case .italic:
                            ctx.drawLine(
                                seg.text,
                                x: segX, y: ly,
                                role: .italic, sizePt: ChatVirtualizer.bodyFontSizePt,
                                color: pal.textPrimary, opacity: lineAlpha * 0.92,
                                clipPx: threadClipPx
                            )
                        case .link(let url):
                            if ChatVirtualizer.isLocalPathURL(url) {
                                // Quiet subtly tinted file chip (zero harsh blue underline)
                                ctx.addSolidRect(
                                    x: segX, y: ly - 1, w: seg.widthPt, h: 18,
                                    radius: 5, fill: localChipFill, border: .zero, borderWidth: 0,
                                    opacity: lineAlpha, clipPx: threadClipPx
                                )
                                ctx.drawLine(
                                    seg.text,
                                    x: segX + 4.5, y: ly + 1.2,
                                    role: .mono, sizePt: ChatVirtualizer.inlineCodeFontSizePt,
                                    color: localChipTextCol, opacity: lineAlpha,
                                    clipPx: threadClipPx
                                )
                                if lineAlpha > 0.4 && ly + 18 >= threadTop && ly <= threadBottom {
                                    let cleanPath = url.hasPrefix("file://") ? String(url.dropFirst(7)) : url
                                    ctx.hitRegions.append(HitRegion(
                                        rectPt: CGRect(x: CGFloat(segX), y: CGFloat(ly), width: CGFloat(seg.widthPt), height: 18),
                                        action: .copyText(cleanPath)
                                    ))
                                }
                            } else {
                                ctx.drawLine(
                                    seg.text,
                                    x: segX, y: ly,
                                    role: .medium, sizePt: ChatVirtualizer.bodyFontSizePt,
                                    color: extLinkTextCol, opacity: lineAlpha * 0.96,
                                    clipPx: threadClipPx
                                )
                                ctx.addSolidRect(
                                    x: segX, y: ly + 15.5, w: seg.widthPt, h: 0.75,
                                    radius: 0, fill: extLinkUnderlineCol,
                                    opacity: lineAlpha, clipPx: threadClipPx
                                )
                                if lineAlpha > 0.4 && ly + 18 >= threadTop && ly <= threadBottom {
                                    ctx.hitRegions.append(HitRegion(
                                        rectPt: CGRect(x: CGFloat(segX), y: CGFloat(ly), width: CGFloat(seg.widthPt), height: 18),
                                        action: .openURL(url),
                                        region: .chatBody,
                                        semantics: .link
                                    ))
                                }
                            }
                        case .plain:
                            ctx.drawLine(
                                seg.text,
                                x: segX, y: ly,
                                role: .regular, sizePt: ChatVirtualizer.bodyFontSizePt,
                                color: pal.textPrimary, opacity: lineAlpha * 0.94,
                                clipPx: threadClipPx
                            )
                        }
                    }
                    // Render streaming block cursor purely visually at end of live partial tail (never baked into selectable/copied text)
                    if blockId == lastLivePartialBlockId && lineIdx == lines.count - 1 {
                        let tailX = baseX + (richLine.segments.last.map { $0.xOffsetPt + $0.widthPt } ?? 0)
                        ctx.drawLine(
                            " ▍",
                            x: tailX, y: ly,
                            role: .regular, sizePt: ChatVirtualizer.bodyFontSizePt,
                            color: pal.textMuted, opacity: lineAlpha * 0.80,
                            clipPx: threadClipPx
                        )
                    }
                }
                ly += ChatVirtualizer.bodyLineHeightPt
            }
        }

        for blk in visibleBlocks {
            let curY = startY + blk.yOffset - ChatVirtualizer.topPaddingPt
            let h = blk.height
            let blockAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + min(h, 40) * 0.5)

            switch blk.kind {
            case .user(let lines, let lineJoins, let maxLineWidthPt, let fromAgent, _, _, let isError, let hiddenLineCount, let isOverflowExpanded):
                let pillFill = isError
                    ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.14)
                    : mixColor(SIMD4<Float>(1, 1, 1, 0.072), SIMD4<Float>(0.07, 0.07, 0.08, 0.058), light)
                let showOverflowToggle = (hiddenLineCount > 0 || isOverflowExpanded)

                if let source = fromAgent {
                    // Cross-agent message: left-aligned with quiet muted attribution header
                    let sourceLabel = "From \(source.title ?? source.session)"
                    if curY + 18 >= threadTop - 24 && curY <= threadBottom + 24 {
                        ctx.drawLine(
                            atlas.truncateSingleLine(text: sourceLabel, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(max(60, cw - 44))),
                            x: cx + 22, y: curY + 1,
                            role: .medium, sizePt: 11.0,
                            color: pal.textMuted, opacity: blockAlpha * 0.92, clipPx: threadClipPx
                        )
                    }
                    let boxY = curY + 18
                    let boxH = max(28, h - 18)
                    ctx.addSolidRect(
                        x: cx + 20, y: boxY, w: cw - 40, h: boxH,
                        radius: 12, fill: pillFill, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                    var ly = boxY + 9
                    for (lineIdx, line) in lines.enumerated() {
                        if ly + ChatVirtualizer.bodyLineHeightPt >= threadTop - 24 && ly <= threadBottom + 24 {
                            let lineAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + ChatVirtualizer.bodyLineHeightPt * 0.5)
                            if lineAlpha > 0.01 {
                                if lineAlpha > 0.4 && ly + 19 >= threadTop && ly <= threadBottom {
                                    let lw = max(12, atlas.measureWidth(text: line, role: .medium, sizePt: ChatVirtualizer.userFontSizePt))
                                    let join = lineIdx < lineJoins.count ? lineJoins[lineIdx] : .newline
                                    selection.registerLine(
                                        surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                        rectPt: CGRect(x: CGFloat(cx + 30), y: CGFloat(ly), width: lw, height: 18),
                                        role: .medium, sizePt: ChatVirtualizer.userFontSizePt,
                                        trailingJoin: join
                                    )
                                }
                                ctx.drawLine(
                                    line, x: cx + 30, y: ly,
                                    role: .medium, sizePt: ChatVirtualizer.userFontSizePt,
                                    color: pal.textPrimary, opacity: lineAlpha, clipPx: threadClipPx
                                )
                            }
                        }
                        ly += ChatVirtualizer.bodyLineHeightPt
                    }
                    if showOverflowToggle {
                        let toggleY = ly + 2
                        if toggleY + 18 >= threadTop - 16 && toggleY <= threadBottom + 16 {
                            let tAlpha = splitChatAlpha * threadEdgeFade(yMid: toggleY + 9)
                            let pillRect = UIPrimitives.drawOverflowToggle(
                                ctx: ctx,
                                hiddenLineCount: hiddenLineCount,
                                isExpanded: isOverflowExpanded,
                                x: cx + 30,
                                y: toggleY,
                                maxW: max(48, cw - 60),
                                opacity: tAlpha,
                                clipPx: threadClipPx
                            )
                            if tAlpha > 0.4 && toggleY + Float(pillRect.height) >= threadTop && toggleY <= threadBottom {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: pillRect,
                                    action: .toggleOverflowExpand(blk.entryId),
                                    region: .chatBody,
                                    semantics: .disclosure(expanded: isOverflowExpanded)
                                ))
                            }
                        }
                    }
                } else {
                    // Normal user turn: right-aligned content-hugging soft tonal pill (radius: 14)
                    let maxBubbleW = max(80, (cw - 40) * 0.74)
                    let bubbleW = min(maxBubbleW, max(48, maxLineWidthPt + 24))
                    let bubbleX = cx + cw - 20 - bubbleW
                    ctx.addSolidRect(
                        x: bubbleX, y: curY, w: bubbleW, h: h,
                        radius: 14, fill: pillFill, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                    var ly = curY + 9
                    let textX = bubbleX + 12
                    for (lineIdx, line) in lines.enumerated() {
                        if ly + ChatVirtualizer.bodyLineHeightPt >= threadTop - 24 && ly <= threadBottom + 24 {
                            let lineAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + ChatVirtualizer.bodyLineHeightPt * 0.5)
                            if lineAlpha > 0.01 {
                                if lineAlpha > 0.4 && ly + 19 >= threadTop && ly <= threadBottom {
                                    let lw = max(12, atlas.measureWidth(text: line, role: .medium, sizePt: ChatVirtualizer.userFontSizePt))
                                    let join = lineIdx < lineJoins.count ? lineJoins[lineIdx] : .newline
                                    selection.registerLine(
                                        surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                        rectPt: CGRect(x: CGFloat(textX), y: CGFloat(ly), width: lw, height: 18),
                                        role: .medium, sizePt: ChatVirtualizer.userFontSizePt,
                                        trailingJoin: join
                                    )
                                }
                                ctx.drawLine(
                                    line, x: textX, y: ly,
                                    role: .medium, sizePt: ChatVirtualizer.userFontSizePt,
                                    color: isError ? pal.badRose : pal.textPrimary,
                                    opacity: lineAlpha, clipPx: threadClipPx
                                )
                            }
                        }
                        ly += ChatVirtualizer.bodyLineHeightPt
                    }
                    if showOverflowToggle {
                        let toggleY = ly + 2
                        if toggleY + 18 >= threadTop - 16 && toggleY <= threadBottom + 16 {
                            let tAlpha = splitChatAlpha * threadEdgeFade(yMid: toggleY + 9)
                            let pillRect = UIPrimitives.drawOverflowToggle(
                                ctx: ctx,
                                hiddenLineCount: hiddenLineCount,
                                isExpanded: isOverflowExpanded,
                                x: textX,
                                y: toggleY,
                                maxW: max(48, bubbleW - 24),
                                opacity: tAlpha,
                                clipPx: threadClipPx
                            )
                            if tAlpha > 0.4 && toggleY + Float(pillRect.height) >= threadTop && toggleY <= threadBottom {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: pillRect,
                                    action: .toggleOverflowExpand(blk.entryId),
                                    region: .chatBody,
                                    semantics: .disclosure(expanded: isOverflowExpanded)
                                ))
                            }
                        }
                    }
                }

            case .activityGroup(let groupId, let summaryTitle, let items, let isExpanded, let hasError, let errorCount):
                let headerAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + 12)
                var titleX = cx + 22
                if hasError {
                    ctx.addSolidRect(
                        x: titleX, y: curY + 9.5, w: 5.0, h: 5.0,
                        radius: 2.5, fill: pal.badRose,
                        opacity: headerAlpha * 0.92, clipPx: threadClipPx
                    )
                    titleX += 10
                }
                let titleCol = isExpanded ? pal.textSecondary : pal.textMuted
                ctx.drawLine(
                    summaryTitle, x: titleX, y: curY + 5,
                    role: .medium, sizePt: ChatVirtualizer.toolFontSizePt,
                    color: titleCol, opacity: headerAlpha * 0.92, clipPx: threadClipPx
                )
                let summaryW = Float(atlas.measureWidth(text: summaryTitle, role: .medium, sizePt: ChatVirtualizer.toolFontSizePt))
                var afterTitleX = titleX + summaryW
                if errorCount > 0 {
                    let errSuffix = " · \(errorCount) failed"
                    let errW = Float(atlas.measureWidth(text: errSuffix, role: .medium, sizePt: 11.0))
                    if afterTitleX + errW < cx + cw - 34 {
                        ctx.drawLine(
                            errSuffix, x: afterTitleX, y: curY + 5.2,
                            role: .medium, sizePt: 11.0,
                            color: pal.badRose, opacity: headerAlpha * 0.88, clipPx: threadClipPx
                        )
                        afterTitleX += errW
                    }
                }
                let chevronStr = isExpanded ? "⌄" : "›"
                ctx.drawLine(
                    chevronStr, x: min(cx + cw - 28, afterTitleX + 6), y: curY + 4.5,
                    role: .medium, sizePt: 11.5,
                    color: pal.textMuted, opacity: headerAlpha * 0.78, clipPx: threadClipPx
                )
                if splitChatAlpha > 0.5 && curY + 24 >= threadTop && curY <= threadBottom {
                    let hitW = min(cw - 40, (afterTitleX - (cx + 20)) + 28)
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(cx + 18), y: CGFloat(curY), width: CGFloat(max(80, hitW)), height: 24),
                        action: .toggleActivityGroup(groupId),
                        region: .chatBody,
                        semantics: .disclosure(expanded: isExpanded)
                    ))
                }

                if isExpanded && !items.isEmpty {
                    let listStartY = curY + ChatVirtualizer.activityHeaderHeightPt + 4.0
                    let guideH = max(8, h - (ChatVirtualizer.activityHeaderHeightPt + 6.0))
                    ctx.addSolidRect(
                        x: cx + 26, y: listStartY, w: 1.0, h: guideH,
                        radius: 0.5, fill: pal.hairlineColor,
                        opacity: splitChatAlpha * 0.85, clipPx: threadClipPx
                    )

                    var rowY = listStartY
                    for item in items {
                        let rowAlpha = splitChatAlpha * threadEdgeFade(yMid: rowY + ChatVirtualizer.activityItemRowHeightPt * 0.5)
                        if rowY + ChatVirtualizer.activityItemRowHeightPt >= threadTop - 20 && rowY <= threadBottom + 20 {
                            let dotCol = item.isError ? pal.badRose : pal.textMuted
                            let dotAlpha = item.isError ? rowAlpha * 0.95 : rowAlpha * 0.55
                            ctx.addSolidRect(
                                x: cx + 34, y: rowY + 8.5, w: 4.5, h: 4.5,
                                radius: 2.25, fill: dotCol,
                                opacity: dotAlpha, clipPx: threadClipPx
                            )

                            let verbX = cx + 44
                            ctx.drawLine(
                                item.verb, x: verbX, y: rowY + 4,
                                role: .medium, sizePt: 11.5,
                                color: item.isError ? pal.badRose : pal.textMuted,
                                opacity: rowAlpha * 0.92, clipPx: threadClipPx
                            )
                            let verbW = Float(atlas.measureWidth(text: item.verb, role: .medium, sizePt: 11.5))

                            // Measure trailing diff stats & chevron to truncate target cleanly
                            var rightCursor = cx + cw - 24
                            if item.hasOutput {
                                let itemChev = item.isExpanded ? "⌄" : "›"
                                ctx.drawLine(
                                    itemChev, x: rightCursor - 8, y: rowY + 3.5,
                                    role: .medium, sizePt: 11.0,
                                    color: pal.textMuted, opacity: rowAlpha * 0.72, clipPx: threadClipPx
                                )
                                rightCursor -= 14
                            }
                            if let stats = item.patchStats, (stats.added > 0 || stats.removed > 0) {
                                if stats.removed > 0 {
                                    let remStr = "-\(stats.removed)"
                                    let rw = Float(atlas.measureWidth(text: remStr, role: .mono, sizePt: 10.5))
                                    rightCursor -= rw
                                    ctx.drawLine(
                                        remStr, x: rightCursor, y: rowY + 4.5,
                                        role: .mono, sizePt: 10.5,
                                        color: pal.badRose, opacity: rowAlpha * 0.86, clipPx: threadClipPx
                                    )
                                    rightCursor -= 5
                                }
                                if stats.added > 0 {
                                    let addStr = "+\(stats.added)"
                                    let aw = Float(atlas.measureWidth(text: addStr, role: .mono, sizePt: 10.5))
                                    rightCursor -= aw
                                    ctx.drawLine(
                                        addStr, x: rightCursor, y: rowY + 4.5,
                                        role: .mono, sizePt: 10.5,
                                        color: pal.goodGreen, opacity: rowAlpha * 0.86, clipPx: threadClipPx
                                    )
                                    rightCursor -= 8
                                }
                            }

                            if !item.target.isEmpty {
                                let targetX = verbX + verbW + 6
                                let targetMaxW = CGFloat(max(24, rightCursor - targetX))
                                let useMono = (item.category == .read || item.category == .edit || item.category == .command)
                                let targetRole: FontRole = useMono ? .mono : .regular
                                let targetSize: CGFloat = useMono ? 11.0 : 11.5
                                let fitted = atlas.truncateSingleLine(
                                    text: item.target,
                                    role: targetRole,
                                    sizePt: targetSize,
                                    maxWidthPt: targetMaxW
                                )
                                ctx.drawLine(
                                    fitted, x: targetX, y: rowY + (useMono ? 4.3 : 4.0),
                                    role: targetRole, sizePt: targetSize,
                                    color: pal.textSecondary, opacity: rowAlpha * 0.94, clipPx: threadClipPx
                                )
                            }

                            if splitChatAlpha > 0.5 && rowY + ChatVirtualizer.activityItemRowHeightPt >= threadTop && rowY <= threadBottom {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: CGRect(
                                        x: CGFloat(cx + 32),
                                        y: CGFloat(rowY),
                                        width: CGFloat(max(60, cw - 52)),
                                        height: CGFloat(ChatVirtualizer.activityItemRowHeightPt)
                                    ),
                                    action: .toggleToolExpand(item.id),
                                    region: .chatBody,
                                    semantics: .disclosure(expanded: item.isExpanded)
                                ))
                            }
                        }
                        rowY += ChatVirtualizer.activityItemRowHeightPt

                        if item.isExpanded && (!item.inputLines.isEmpty || !item.diffLines.isEmpty || !item.outputLines.isEmpty) {
                            let showItemToggle = (item.hiddenLineCount > 0 || item.isOverflowExpanded)
                            let toggleH: Float = showItemToggle ? ChatVirtualizer.overflowToggleRowHeightPt : 0.0
                            let totalLines = item.inputLines.count + item.diffLines.count + item.outputLines.count
                            let sectionCount = (item.inputLines.isEmpty ? 0 : 1) + (item.diffLines.isEmpty ? 0 : 1) + (item.outputLines.isEmpty ? 0 : 1)
                            let sectionGaps = Float(max(0, sectionCount - 1)) * 7.0
                            let drawerH = Float(totalLines) * ChatVirtualizer.activityOutputLineHeightPt + sectionGaps + 14.0 + toggleH
                            let drawerW = max(48, cw - 58)
                            let drawerBg = mixColor(SIMD4<Float>(1, 1, 1, 0.042), SIMD4<Float>(0.07, 0.07, 0.08, 0.045), light)
                            ctx.addSolidRect(
                                x: cx + 38, y: rowY + 2, w: drawerW, h: drawerH,
                                radius: 8, fill: drawerBg, border: .zero, borderWidth: 0,
                                opacity: splitChatAlpha, clipPx: threadClipPx
                            )
                            var ly = rowY + 9
                            var hasPriorSection = false

                            // 1. Formatted tool input arguments (muted mono)
                            if !item.inputLines.isEmpty {
                                for (lineIdx, inLine) in item.inputLines.enumerated() {
                                    if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                                        let inAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + 7)
                                        if inAlpha > 0.4 && ly + 15 >= threadTop && ly <= threadBottom {
                                            let lw = max(12, atlas.measureWidth(text: inLine, role: .mono, sizePt: 10.2))
                                            let join = lineIdx < item.inputLineJoins.count ? item.inputLineJoins[lineIdx] : .newline
                                            selection.registerLine(
                                                surface: "chat", blockId: "\(item.id)-in", lineOrdinal: lineIdx, text: inLine,
                                                rectPt: CGRect(x: CGFloat(cx + 46), y: CGFloat(ly), width: lw, height: 14),
                                                role: .mono, sizePt: 10.2,
                                                trailingJoin: join
                                            )
                                        }
                                        ctx.drawLine(
                                            inLine, x: cx + 46, y: ly,
                                            role: .mono, sizePt: 10.2,
                                            color: pal.textMuted,
                                            opacity: inAlpha * 0.90, clipPx: threadClipPx
                                        )
                                    }
                                    ly += ChatVirtualizer.activityOutputLineHeightPt
                                }
                                hasPriorSection = true
                            }

                            // 2. Inline syntax-tinted diff hunks (+ emerald / - rose / @@ muted)
                            if !item.diffLines.isEmpty {
                                if hasPriorSection {
                                    ctx.addSolidRect(
                                        x: cx + 46, y: ly + 2.5, w: max(20, drawerW - 16), h: 0.75,
                                        radius: 0, fill: pal.hairlineColor,
                                        opacity: splitChatAlpha * 0.65, clipPx: threadClipPx
                                    )
                                    ly += 7.0
                                }
                                let addWash = mixColor(SIMD4<Float>(0.18, 0.78, 0.44, 0.12), SIMD4<Float>(0.10, 0.56, 0.30, 0.11), light)
                                let remWash = mixColor(SIMD4<Float>(0.92, 0.30, 0.34, 0.13), SIMD4<Float>(0.78, 0.18, 0.22, 0.11), light)
                                for (lineIdx, diffLine) in item.diffLines.enumerated() {
                                    if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                                        let dAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + 7)
                                        let isAdd = diffLine.hasPrefix("+") && !diffLine.hasPrefix("+++")
                                        let isRem = diffLine.hasPrefix("-") && !diffLine.hasPrefix("---")
                                        let isHunk = diffLine.hasPrefix("@@")
                                        if isAdd || isRem {
                                            ctx.addSolidRect(
                                                x: cx + 42, y: ly - 1, w: max(20, drawerW - 8), h: ChatVirtualizer.activityOutputLineHeightPt,
                                                radius: 3, fill: isAdd ? addWash : remWash, border: .zero, borderWidth: 0,
                                                opacity: dAlpha, clipPx: threadClipPx
                                            )
                                        }
                                        if dAlpha > 0.4 && ly + 15 >= threadTop && ly <= threadBottom {
                                            let lw = max(12, atlas.measureWidth(text: diffLine, role: .mono, sizePt: 10.2))
                                            selection.registerLine(
                                                surface: "chat", blockId: "\(item.id)-diff", lineOrdinal: lineIdx, text: diffLine,
                                                rectPt: CGRect(x: CGFloat(cx + 46), y: CGFloat(ly), width: lw, height: 14),
                                                role: .mono, sizePt: 10.2
                                            )
                                        }
                                        let lineCol: SIMD4<Float> = isAdd ? pal.goodGreen : (isRem ? pal.badRose : (isHunk ? pal.textMuted : pal.textSecondary))
                                        ctx.drawLine(
                                            diffLine, x: cx + 46, y: ly,
                                            role: .mono, sizePt: 10.2,
                                            color: lineCol,
                                            opacity: dAlpha * (isHunk ? 0.78 : 0.94), clipPx: threadClipPx
                                        )
                                    }
                                    ly += ChatVirtualizer.activityOutputLineHeightPt
                                }
                                hasPriorSection = true
                            }

                            // 3. Tool output / error lines
                            if !item.outputLines.isEmpty {
                                if hasPriorSection {
                                    ctx.addSolidRect(
                                        x: cx + 46, y: ly + 2.5, w: max(20, drawerW - 16), h: 0.75,
                                        radius: 0, fill: pal.hairlineColor,
                                        opacity: splitChatAlpha * 0.65, clipPx: threadClipPx
                                    )
                                    ly += 7.0
                                }
                                let outRole: FontRole = item.entryKind == "thinking" ? .regular : .mono
                                for (lineIdx, outLine) in item.outputLines.enumerated() {
                                    if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                                        let outAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + 7)
                                        if outAlpha > 0.4 && ly + 15 >= threadTop && ly <= threadBottom {
                                            let lw = max(12, atlas.measureWidth(text: outLine, role: outRole, sizePt: 10.5))
                                            let join = lineIdx < item.outputLineJoins.count ? item.outputLineJoins[lineIdx] : .newline
                                            selection.registerLine(
                                                surface: "chat", blockId: "\(item.id)-out", lineOrdinal: lineIdx, text: outLine,
                                                rectPt: CGRect(x: CGFloat(cx + 46), y: CGFloat(ly), width: lw, height: 14),
                                                role: outRole, sizePt: 10.5,
                                                trailingJoin: join
                                            )
                                        }
                                        ctx.drawLine(
                                            outLine, x: cx + 46, y: ly,
                                            role: outRole, sizePt: 10.5,
                                            color: item.isError ? pal.badRose : pal.textSecondary,
                                            opacity: outAlpha * 0.90, clipPx: threadClipPx
                                        )
                                    }
                                    ly += ChatVirtualizer.activityOutputLineHeightPt
                                }
                            }
                            if showItemToggle {
                                let toggleY = ly + 3
                                if toggleY + 18 >= threadTop - 16 && toggleY <= threadBottom + 16 {
                                    let tAlpha = splitChatAlpha * threadEdgeFade(yMid: toggleY + 9)
                                    let pillRect = UIPrimitives.drawOverflowToggle(
                                        ctx: ctx,
                                        hiddenLineCount: item.hiddenLineCount,
                                        isExpanded: item.isOverflowExpanded,
                                        x: cx + 46,
                                        y: toggleY,
                                        maxW: max(48, drawerW - 16),
                                        opacity: tAlpha,
                                        clipPx: threadClipPx
                                    )
                                    if tAlpha > 0.4 && toggleY + Float(pillRect.height) >= threadTop && toggleY <= threadBottom {
                                        ctx.hitRegions.append(HitRegion(
                                            rectPt: pillRect,
                                            action: .toggleOverflowExpand(ChatVirtualizer.toolOverflowKey(for: item.id)),
                                            region: .chatBody,
                                            semantics: .disclosure(expanded: item.isOverflowExpanded)
                                        ))
                                    }
                                }
                            }
                            rowY += drawerH + 4.0
                        }
                    }
                }

            case .tool(let lineText, _, let isExpanded, let outputLines):
                // Legacy fallback case (retained for completeness; contiguous tools emit .activityGroup)
                let chevron = isExpanded ? "⌄" : "›"
                ctx.drawLine(
                    lineText, x: cx + 24, y: curY + 5,
                    role: .medium, sizePt: ChatVirtualizer.toolFontSizePt,
                    color: pal.textMuted, opacity: blockAlpha * 0.92, clipPx: threadClipPx
                )
                let tw = Float(atlas.measureWidth(text: lineText, role: .medium, sizePt: ChatVirtualizer.toolFontSizePt))
                ctx.drawLine(chevron, x: min(cx + cw - 26, cx + 30 + tw), y: curY + 5, role: .medium, sizePt: 11.0, color: pal.textMuted, opacity: blockAlpha * 0.8, clipPx: threadClipPx)
                if splitChatAlpha > 0.5 && curY + 24 >= threadTop && curY <= threadBottom {
                    ctx.hitRegions.append(HitRegion(rectPt: CGRect(x: CGFloat(cx + 20), y: CGFloat(curY), width: CGFloat(min(cw - 40, tw + 26)), height: 24), action: .toggleToolExpand(blk.entryId), region: .chatBody, semantics: .disclosure(expanded: isExpanded)))
                }
                if isExpanded && !outputLines.isEmpty {
                    let drawerY = curY + 26
                    let drawerH = max(24, h - 26)
                    let drawerBg = mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)
                    ctx.addSolidRect(x: cx + 24, y: drawerY, w: cw - 48, h: drawerH, radius: 8, fill: drawerBg, border: .zero, borderWidth: 0, opacity: splitChatAlpha, clipPx: threadClipPx)
                    var ly = drawerY + 7
                    for outLine in outputLines {
                        if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                            ctx.drawLine(outLine, x: cx + 34, y: ly, role: .mono, sizePt: 10.5, color: pal.textSecondary, opacity: splitChatAlpha * 0.92, clipPx: threadClipPx)
                        }
                        ly += 15.0
                    }
                }

            case .heading(let lvl, let lines, let lineJoins):
                let sz = ChatVirtualizer.headingFontSizePt(level: lvl)
                let lh = Float(sz + 6)
                var ly = curY + 4
                for (lineIdx, line) in lines.enumerated() {
                    if ly + lh >= threadTop - 24 && ly <= threadBottom + 24 {
                        let lineAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + lh * 0.5)
                        if lineAlpha > 0.01 {
                            if lineAlpha > 0.4 && ly + lh >= threadTop && ly <= threadBottom {
                                let lw = max(12, atlas.measureWidth(text: line, role: .semibold, sizePt: sz))
                                let join = lineIdx < lineJoins.count ? lineJoins[lineIdx] : .newline
                                selection.registerLine(
                                    surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                    rectPt: CGRect(x: CGFloat(cx + 22), y: CGFloat(ly), width: lw, height: CGFloat(lh - 2)),
                                    role: .semibold, sizePt: sz,
                                    trailingJoin: join
                                )
                            }
                            ctx.drawLine(line, x: cx + 22, y: ly, role: .semibold, sizePt: sz, color: pal.textPrimary, opacity: lineAlpha, clipPx: threadClipPx)
                        }
                    }
                    ly += lh
                }

            case .paragraph(let lines):
                renderRichLines(blockId: blk.id, lines: lines, baseX: cx + 22, startLineY: curY + 2)

            case .bullet(let marker, let indentLevel, let lines):
                let indentPx = Float(indentLevel) * 16.0
                ctx.drawLine(
                    marker, x: cx + 24 + indentPx, y: curY + 1,
                    role: .medium, sizePt: ChatVirtualizer.bodyFontSizePt,
                    color: pal.textMuted, opacity: blockAlpha * 0.90, clipPx: threadClipPx
                )
                renderRichLines(blockId: blk.id, lines: lines, baseX: cx + 40 + indentPx, startLineY: curY + 1)

            case .taskItem(let checked, let indentLevel, let lines):
                let indentPx = Float(indentLevel) * 16.0
                let boxX = cx + 24 + indentPx
                let glyph = checked ? "✓" : "○"
                let glyphCol = checked ? pal.goodGreen : pal.textMuted
                ctx.drawLine(
                    glyph, x: boxX, y: curY + 1,
                    role: .semibold, sizePt: 12.0,
                    color: glyphCol, opacity: blockAlpha * (checked ? 0.94 : 0.72), clipPx: threadClipPx
                )
                renderRichLines(blockId: blk.id, lines: lines, baseX: cx + 42 + indentPx, startLineY: curY + 1)

            case .blockquote(let lines):
                // Quiet 2pt monochrome left rail on open canvas (zero boxed card)
                let railCol = mixColor(SIMD4<Float>(1, 1, 1, 0.24), SIMD4<Float>(0.08, 0.08, 0.10, 0.22), light)
                ctx.addSolidRect(
                    x: cx + 24, y: curY + 3, w: 2.0, h: max(12, h - 6),
                    radius: 1.0, fill: railCol, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                renderRichLines(blockId: blk.id, lines: lines, baseX: cx + 36, startLineY: curY + 3)

            case .horizontalRule:
                // Whisper 1pt monochrome separator line
                ctx.addSolidRect(
                    x: cx + 22, y: curY + h * 0.5, w: max(20, cw - 44), h: 0.75,
                    radius: 0, fill: pal.hairlineColor, border: .zero, borderWidth: 0,
                    opacity: blockAlpha * 0.85, clipPx: threadClipPx
                )

            case .table(let headers, let alignments, let rows, let colWidthsPt):
                // Borderless flat-tonal GFM table (header wash + whisper horizontal hairlines, zero cell boxes)
                let tableX = cx + 20
                let tableW = max(80, cw - 40)
                let headerH: Float = 26
                let rowH: Float = 24
                let headerBg = mixColor(SIMD4<Float>(1, 1, 1, 0.055), SIMD4<Float>(0.07, 0.07, 0.08, 0.052), light)
                ctx.addSolidRect(
                    x: tableX, y: curY, w: tableW, h: headerH,
                    radius: 8, fill: headerBg, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )

                func drawTableRow(cells: [String], rowY: Float, isHeader: Bool, lineOrd: Int) {
                    guard rowY + rowH >= threadTop - 16 && rowY <= threadBottom + 16 else { return }
                    let rAlpha = splitChatAlpha * threadEdgeFade(yMid: rowY + rowH * 0.5)
                    guard rAlpha > 0.01 else { return }
                    let role: FontRole = isHeader ? .semibold : .regular
                    let sz: CGFloat = 11.5
                    let col: SIMD4<Float> = isHeader ? pal.textPrimary : pal.textSecondary
                    var colX = tableX + 4
                    for cIdx in 0..<colWidthsPt.count {
                        let colW = colWidthsPt[cIdx]
                        let rawCell = cIdx < cells.count ? cells[cIdx] : ""
                        let cellPad: Float = 8
                        let maxTextW = max(16, colW - cellPad * 2)
                        let fitted = atlas.truncateSingleLine(text: rawCell, role: role, sizePt: sz, maxWidthPt: CGFloat(maxTextW))
                        let textW = Float(atlas.measureWidth(text: fitted, role: role, sizePt: sz))
                        let align = cIdx < alignments.count ? alignments[cIdx] : .left
                        let drawX: Float
                        switch align {
                        case .left:
                            drawX = colX + cellPad
                        case .center:
                            drawX = colX + max(cellPad, (colW - textW) * 0.5)
                        case .right:
                            drawX = colX + max(cellPad, colW - cellPad - textW)
                        }
                        ctx.drawLine(
                            fitted, x: drawX, y: rowY + (isHeader ? 6.5 : 5.5),
                            role: role, sizePt: sz, color: col,
                            opacity: rAlpha * (isHeader ? 0.96 : 0.92), clipPx: threadClipPx
                        )
                        if rAlpha > 0.4 && !fitted.isEmpty && rowY + rowH >= threadTop && rowY <= threadBottom {
                            selection.registerLine(
                                surface: "chat",
                                blockId: "\(blk.id)-r\(lineOrd)-c\(cIdx)",
                                lineOrdinal: 0,
                                text: fitted,
                                rectPt: CGRect(x: CGFloat(drawX), y: CGFloat(rowY + 4), width: CGFloat(max(12, textW)), height: 16),
                                role: role,
                                sizePt: sz
                            )
                        }
                        colX += colW
                    }
                }

                drawTableRow(cells: headers, rowY: curY, isHeader: true, lineOrd: 0)
                var ry = curY + headerH
                for (rIdx, row) in rows.enumerated() {
                    if rIdx > 0 {
                        ctx.addSolidRect(
                            x: tableX + 6, y: ry, w: max(20, tableW - 12), h: 0.75,
                            radius: 0, fill: pal.hairlineColor, border: .zero, borderWidth: 0,
                            opacity: splitChatAlpha * 0.65, clipPx: threadClipPx
                        )
                    }
                    drawTableRow(cells: row, rowY: ry, isHeader: false, lineOrd: rIdx + 1)
                    ry += rowH
                }

            case .codeBlock(let lang, let lines, let fullCode, let highlighted):
                let codeBg = mixColor(SIMD4<Float>(1, 1, 1, 0.048), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)
                ctx.addSolidRect(
                    x: cx + 20, y: curY, w: cw - 40, h: h,
                    radius: 12, fill: codeBg, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                // Clean lowercase language label (honors Anti-Slop Ban #1: no ALL-CAPS tracked labels)
                ctx.drawLine(lang.lowercased(), x: cx + 31, y: curY + 6, role: .monoMedium, sizePt: 10.0, color: pal.textMuted, opacity: splitChatAlpha * 0.85, clipPx: threadClipPx)

                let codeCopyBadgeId = "code-\(blk.id)"
                let isCodeCopied = (state.copiedBadgeId == codeCopyBadgeId && state.elapsedTime < state.copiedBadgeExpiry)
                let copyLabel = isCodeCopied ? "Copied" : "Copy"
                let copyW: Float = isCodeCopied ? 50 : 42
                let copyH: Float = 17
                let copyX = cx + cw - 20 - copyW - 8
                let copyY = curY + 4
                ctx.addSolidRect(
                    x: copyX, y: copyY, w: copyW, h: copyH,
                    radius: 8.5, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha * 0.90, clipPx: threadClipPx
                )
                ctx.drawLine(copyLabel, x: copyX + 9, y: copyY + 2.5, role: .medium, sizePt: 9.5, color: isCodeCopied ? pal.goodGreen : pal.textSecondary, opacity: splitChatAlpha, clipPx: threadClipPx)
                if splitChatAlpha > 0.5 && copyY + copyH >= threadTop && copyY <= threadBottom {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(copyX), y: CGFloat(copyY), width: CGFloat(copyW), height: CGFloat(copyH)),
                        action: .copyTextWithBadge(text: fullCode, badgeId: codeCopyBadgeId)
                    ))
                }

                let codeInnerLeftPx = max(threadClipPx.x, (cx + 28) * scale)
                let codeInnerRightPx = min(threadClipPx.x + threadClipPx.z, (cx + cw - 28) * scale)
                let codeTextClipPx = SIMD4<Float>(
                    codeInnerLeftPx,
                    threadClipPx.y,
                    max(0, codeInnerRightPx - codeInnerLeftPx),
                    threadClipPx.w
                )
                let codeMaxRightPt = cx + cw - 28

                var ly = curY + 23
                for (lineIdx, line) in lines.enumerated() {
                    if ly + ChatVirtualizer.codeLineHeightPt >= threadTop - 20 && ly <= threadBottom + 20 {
                        if splitChatAlpha > 0.5 && ly + ChatVirtualizer.codeLineHeightPt >= threadTop && ly <= threadBottom {
                            let measuredW = max(12, atlas.measureWidth(text: line, role: .mono, sizePt: ChatVirtualizer.codeFontSizePt))
                            let clampedW = min(measuredW, CGFloat(max(20, cw - 62)))
                            selection.registerLine(
                                surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                rectPt: CGRect(x: CGFloat(cx + 31), y: CGFloat(ly), width: clampedW, height: 15),
                                role: .mono, sizePt: ChatVirtualizer.codeFontSizePt
                            )
                        }
                        let spans = lineIdx < highlighted.count ? highlighted[lineIdx] : DiffSyntaxHighlighter.tokenize(line: line, fileExtension: lang)
                        var spanX = cx + 31
                        for span in spans {
                            if spanX > codeMaxRightPt { break }
                            let col = DiffSyntaxHighlighter.color(for: span.kind, lightMode: light)
                            spanX += ctx.drawLine(
                                span.text,
                                x: spanX, y: ly,
                                role: .mono, sizePt: ChatVirtualizer.codeFontSizePt,
                                color: col, opacity: splitChatAlpha * 0.95,
                                clipPx: codeTextClipPx
                            )
                        }
                    }
                    ly += ChatVirtualizer.codeLineHeightPt
                }

            case .notice(let nLines, let lineJoins, let isError):
                let noticeBg = isError
                    ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.14)
                    : mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.07, 0.07, 0.08, 0.045), light)
                ctx.addSolidRect(
                    x: cx + 22, y: curY + 2, w: cw - 44, h: max(22, h - 4),
                    radius: 10, fill: noticeBg, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                var ly = curY + 7
                for (lineIdx, nLine) in nLines.enumerated() {
                    if ly + 16 >= threadTop - 24 && ly <= threadBottom + 24 {
                        let lineAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + 8)
                        if lineAlpha > 0.01 {
                            if lineAlpha > 0.4 && ly + 16 >= threadTop && ly <= threadBottom {
                                let lw = max(12, atlas.measureWidth(text: nLine, role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt))
                                let join = lineIdx < lineJoins.count ? lineJoins[lineIdx] : .newline
                                selection.registerLine(
                                    surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: nLine,
                                    rectPt: CGRect(x: CGFloat(cx + 32), y: CGFloat(ly), width: lw, height: 15),
                                    role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt,
                                    trailingJoin: join
                                )
                            }
                            ctx.drawLine(
                                nLine, x: cx + 32, y: ly,
                                role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt,
                                color: isError ? pal.badRose : pal.textMuted,
                                opacity: lineAlpha * 0.95, clipPx: threadClipPx
                            )
                        }
                    }
                    ly += 16.0
                }

            case .childWorker(let childSessionId, let childTitle, let backendBadge, let status, let isReview):
                // Calm borderless clickable inline Child Worker row (flat-tonal wash, zero box border)
                let rowAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + h * 0.5)
                let rowBg = mixColor(SIMD4<Float>(1, 1, 1, 0.048), SIMD4<Float>(0.07, 0.07, 0.08, 0.046), light)
                let rowX = cx + 20
                let rowW = max(80, cw - 40)
                ctx.addSolidRect(
                    x: rowX, y: curY, w: rowW, h: h,
                    radius: 10, fill: rowBg, border: .zero, borderWidth: 0,
                    opacity: rowAlpha, clipPx: threadClipPx
                )
                let dotCol: SIMD4<Float>
                if status == "waiting" {
                    dotCol = pal.warnAmber
                } else if status == "working" {
                    dotCol = pal.accentBlue
                } else {
                    dotCol = pal.goodGreen
                }
                ctx.addSolidRect(
                    x: rowX + 12, y: curY + (h - 6.0) * 0.5, w: 6.0, h: 6.0,
                    radius: 3.0, fill: dotCol, opacity: rowAlpha * 0.94, clipPx: threadClipPx
                )
                let openStr = "Open ›"
                let openW = Float(atlas.measureWidth(text: openStr, role: .medium, sizePt: 10.5))
                ctx.drawLine(
                    openStr, x: rowX + rowW - openW - 12, y: curY + 9.5,
                    role: .medium, sizePt: 10.5,
                    color: pal.textMuted, opacity: rowAlpha * 0.82, clipPx: threadClipPx
                )
                let rolePrefix = isReview ? "Blind review · \(backendBadge)" : backendBadge
                let workerLabel = "\(rolePrefix) · \(childTitle)"
                let labelMaxW = CGFloat(max(40, rowW - openW - 44))
                ctx.drawLine(
                    atlas.truncateSingleLine(text: workerLabel, role: .medium, sizePt: 11.5, maxWidthPt: labelMaxW),
                    x: rowX + 25, y: curY + 9,
                    role: .medium, sizePt: 11.5,
                    color: pal.textPrimary, opacity: rowAlpha * 0.94, clipPx: threadClipPx
                )
                if splitChatAlpha > 0.5 && curY + h >= threadTop && curY <= threadBottom {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(rowX), y: CGFloat(curY), width: CGFloat(rowW), height: CGFloat(h)),
                        action: .selectSession(childSessionId)
                    ))
                }

            case .inlineMention(let card):
                let mention = card.mention
                let mPal = InlineMentionVisualPalette.resolve(light: light)
                let cardX = cx + 20
                let cardW = max(120, cw - 40)
                let contentX = cardX + 16
                let contentW = max(80, cardW - 30)
                let cardAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + min(h * 0.5, 48))

                // Borderless flat tonal surface (`borderWidth: 0`) + crisp 2pt vertical left accent hairline
                ctx.addSolidRect(
                    x: cardX, y: curY, w: cardW, h: h,
                    radius: 10, fill: mPal.cardFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                let accentCol = InlineMentionVisualPalette.accentHairlineColor(
                    for: mention.backend,
                    status: mention.status,
                    light: light
                )
                ctx.addSolidRect(
                    x: cardX + 3, y: curY + 10, w: 2.0, h: max(12, h - 20),
                    radius: 1.0, fill: accentCol, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )

                var my = curY + 12.0

                // 1. Header row: `@Codex` (or `@Claude · Opus`, `@Gemini`) + status (`Thinking…` / `Done` / `Failed` / `Forwarded`)
                // Clamp header title against measured status + profile width so they NEVER collide on narrow columns!
                let statusLabel = mention.statusDisplayLabel
                let statusW = Float(atlas.measureWidth(text: statusLabel, role: .medium, sizePt: 11.2))
                let pulseReserve: Float = mention.isRunning ? 9.0 : 0.0
                let statusBlockW: Float = 8.0 + 9.0 + pulseReserve + statusW
                var profileReserve: Float = 0.0
                let shownProfile: String? = {
                    guard let prof = mention.profile, !prof.isEmpty, prof != "main" else { return nil }
                    let pw = Float(atlas.measureWidth(text: prof, role: .medium, sizePt: 10.6))
                    if contentW - statusBlockW - pw - 14.0 >= 76.0 {
                        profileReserve = pw + 10.0
                        return prof
                    }
                    return nil
                }()
                let maxHeaderTitleW = max(54.0, contentW - statusBlockW - profileReserve)
                let hdrTitle = atlas.truncateSingleLine(
                    text: mention.headerTitle,
                    role: .semibold,
                    sizePt: 12.2,
                    maxWidthPt: CGFloat(maxHeaderTitleW)
                )
                let hdrW = Float(atlas.measureWidth(text: hdrTitle, role: .semibold, sizePt: 12.2))
                ctx.drawLine(
                    hdrTitle,
                    x: contentX, y: my + 1.5,
                    role: .semibold, sizePt: 12.2,
                    color: mPal.primaryInk, opacity: cardAlpha, clipPx: threadClipPx
                )
                var statusX = contentX + hdrW + 8.0
                ctx.drawLine(
                    "·",
                    x: statusX, y: my + 1.5,
                    role: .regular, sizePt: 11.2,
                    color: mPal.mutedInk, opacity: cardAlpha * 0.78, clipPx: threadClipPx
                )
                statusX += 9.0

                if mention.isRunning {
                    let pulse = 0.42 + 0.54 * Float(0.5 + 0.5 * sin(state.elapsedTime * 4.4))
                    ctx.addSolidRect(
                        x: statusX, y: my + 6.0, w: 5.0, h: 5.0,
                        radius: 2.5, fill: accentCol, border: .zero, borderWidth: 0,
                        opacity: cardAlpha * pulse, clipPx: threadClipPx
                    )
                    statusX += 9.0
                }

                let statusColor: SIMD4<Float> = {
                    if mention.isFailed { return mPal.badInk }
                    if mention.isCompleted { return mPal.goodInk }
                    return mPal.mutedInk
                }()
                ctx.drawLine(
                    statusLabel,
                    x: statusX, y: my + 2.0,
                    role: .medium, sizePt: 11.2,
                    color: statusColor, opacity: cardAlpha, clipPx: threadClipPx
                )

                if let prof = shownProfile {
                    let pW = Float(atlas.measureWidth(text: prof, role: .medium, sizePt: 10.6))
                    ctx.drawLine(
                        prof,
                        x: contentX + contentW - pW, y: my + 2.5,
                        role: .medium, sizePt: 10.6,
                        color: mPal.mutedInk, opacity: cardAlpha, clipPx: threadClipPx
                    )
                }
                if curY + 18 >= threadTop && curY <= threadBottom {
                    ctx.addAXStaticText(
                        id: "mention-header:\(mention.id)",
                        region: .chatBody,
                        text: "\(mention.headerTitle), \(statusLabel)",
                        rectPt: CGRect(x: CGFloat(contentX), y: CGFloat(my), width: CGFloat(contentW), height: 18),
                        isHeading: true
                    )
                }
                my += 18.0

                // 2. Compact muted prompt strip
                if !card.promptLines.isEmpty {
                    my += 5.0
                    let promptStartY = my
                    for pLine in card.promptLines {
                        if my + 15 >= threadTop - 24 && my <= threadBottom + 24 {
                            let la = splitChatAlpha * threadEdgeFade(yMid: my + 7.5)
                            ctx.drawLine(
                                pLine,
                                x: contentX, y: my,
                                role: .regular, sizePt: 11.2,
                                color: mPal.mutedInk, opacity: la, clipPx: threadClipPx
                            )
                        }
                        my += 15.0
                    }
                    if my >= threadTop && promptStartY <= threadBottom {
                        ctx.addAXStaticText(
                            id: "mention-prompt:\(mention.id)",
                            region: .chatBody,
                            text: mention.rawInput,
                            rectPt: CGRect(x: CGFloat(contentX), y: CGFloat(promptStartY), width: CGFloat(contentW), height: CGFloat(my - promptStartY)),
                            isHeading: false
                        )
                    }
                }

                // 3. Optional 1-line quoted `Replying to: ...` excerpt
                if let excerpt = card.excerptLine {
                    my += 4.0
                    if my + 15 >= threadTop - 24 && my <= threadBottom + 24 {
                        let la = splitChatAlpha * threadEdgeFade(yMid: my + 7.5)
                        ctx.addSolidRect(
                            x: contentX, y: my + 2.0, w: 1.5, h: 11.0,
                            radius: 0.75, fill: mPal.mutedInk, border: .zero, borderWidth: 0,
                            opacity: la * 0.55, clipPx: threadClipPx
                        )
                        ctx.drawLine(
                            excerpt,
                            x: contentX + 8.0, y: my + 0.5,
                            role: .regular, sizePt: 10.6,
                            color: mPal.mutedInk, opacity: la, clipPx: threadClipPx
                        )
                        if my + 15 >= threadTop && my <= threadBottom {
                            ctx.addAXStaticText(
                                id: "mention-excerpt:\(mention.id)",
                                region: .chatBody,
                                text: excerpt,
                                rectPt: CGRect(x: CGFloat(contentX), y: CGFloat(my), width: CGFloat(contentW), height: 15),
                                isHeading: false
                            )
                        }
                    }
                    my += 15.0
                }

                // 4. Clean wrapped Markdown / prose reply body (exact measured fontSizePt & lineHeightPt parity + AA linkInk)
                if !card.replyLines.isEmpty {
                    my += 8.0
                    let replyStartY = my
                    for (lineIdx, replyLine) in card.replyLines.enumerated() {
                        let richLine = replyLine.richLine
                        let lineFontPt = replyLine.fontSizePt
                        let lineH = replyLine.lineHeightPt
                        if my + lineH >= threadTop - 24 && my <= threadBottom + 24 {
                            let la = splitChatAlpha * threadEdgeFade(yMid: my + lineH * 0.5)
                            if la > 0.01 {
                                if la > 0.4 && my + lineH >= threadTop && my <= threadBottom {
                                    let lw = max(12, atlas.measureWidth(text: richLine.plainText, role: .regular, sizePt: lineFontPt))
                                    selection.registerLine(
                                        surface: "chat",
                                        blockId: blk.id,
                                        lineOrdinal: lineIdx,
                                        text: richLine.plainText,
                                        rectPt: CGRect(x: CGFloat(contentX), y: CGFloat(my), width: lw, height: CGFloat(lineH - 0.5)),
                                        role: .regular,
                                        sizePt: lineFontPt,
                                        trailingJoin: richLine.trailingJoin
                                    )
                                }
                                for seg in richLine.segments {
                                    let sx = contentX + seg.xOffsetPt
                                    // P2 #12: Exact measurement-to-draw font parity for inline code, local path chips, and links!
                                    let segFontPt = ChatVirtualizer.fontSizePt(for: seg.kind, baseSizePt: lineFontPt)
                                    let isLocalLinkChip: Bool = {
                                        if case .link(let url) = seg.kind {
                                            return ChatVirtualizer.isLocalPathURL(url)
                                        }
                                        return false
                                    }()
                                    if seg.kind == .code || isLocalLinkChip {
                                        ctx.addSolidRect(
                                            x: sx, y: my + 0.5, w: seg.widthPt, h: max(15.0, lineH - 2.0),
                                            radius: 4.5, fill: inlineCodePillFill, border: .zero, borderWidth: 0,
                                            opacity: la, clipPx: threadClipPx
                                        )
                                        let chipInk: SIMD4<Float> = card.replyIsError
                                            ? mPal.badInk
                                            : (isLocalLinkChip ? mPal.linkInk : mPal.primaryInk)
                                        ctx.drawLine(
                                            seg.text,
                                            x: sx + 4.0, y: my + 1.5,
                                            role: seg.role, sizePt: segFontPt,
                                            color: chipInk, opacity: la, clipPx: threadClipPx
                                        )
                                    } else {
                                        let isLinkSegment: Bool = {
                                            if case .link = seg.kind { return true }
                                            return false
                                        }()
                                        let segCol: SIMD4<Float> = card.replyIsError
                                            ? mPal.badInk
                                            : (isLinkSegment ? mPal.linkInk : mPal.primaryInk)
                                        ctx.drawLine(
                                            seg.text,
                                            x: sx, y: my + 1.0,
                                            role: seg.role, sizePt: segFontPt,
                                            color: segCol, opacity: la, clipPx: threadClipPx
                                        )
                                    }
                                }
                            }
                        }
                        my += lineH
                    }
                    if card.replyIsError && my >= threadTop && replyStartY <= threadBottom {
                        ctx.addAXStaticText(
                            id: "mention-reply-error:\(mention.id)",
                            region: .chatBody,
                            text: mention.error ?? "Inline mention failed.",
                            rectPt: CGRect(x: CGFloat(contentX), y: CGFloat(replyStartY), width: CGFloat(contentW), height: CGFloat(my - replyStartY)),
                            isHeading: false,
                            isError: true
                        )
                    }
                    if card.replyWasTruncated {
                        my += 4.0
                        if my + 15 >= threadTop - 24 && my <= threadBottom + 24 {
                            let la = splitChatAlpha * threadEdgeFade(yMid: my + 7.5)
                            let overflowNote = atlas.truncateSingleLine(
                                text: "… Open thread to read full reply",
                                role: .medium,
                                sizePt: 11.0,
                                maxWidthPt: CGFloat(contentW)
                            )
                            ctx.drawLine(
                                overflowNote,
                                x: contentX, y: my,
                                role: .medium, sizePt: 11.0,
                                color: mPal.mutedInk, opacity: la, clipPx: threadClipPx
                            )
                        }
                        my += 15.0
                    }
                }

                // 5. Inline action error line (e.g. forward / dismiss failure)
                if !card.actionErrorLines.isEmpty {
                    my += 6.0
                    let errStartY = my
                    for errLine in card.actionErrorLines {
                        if my + 15 >= threadTop - 24 && my <= threadBottom + 24 {
                            let la = splitChatAlpha * threadEdgeFade(yMid: my + 7.5)
                            ctx.drawLine(
                                errLine,
                                x: contentX, y: my,
                                role: .medium, sizePt: 11.0,
                                color: mPal.badInk, opacity: la, clipPx: threadClipPx
                            )
                        }
                        my += 15.0
                    }
                    if my >= threadTop && errStartY <= threadBottom {
                        ctx.addAXStaticText(
                            id: "mention-action-error:\(mention.id)",
                            region: .chatBody,
                            text: card.actionErrorLines.joined(separator: " "),
                            rectPt: CGRect(x: CGFloat(contentX), y: CGFloat(errStartY), width: CGFloat(contentW), height: CGFloat(my - errStartY)),
                            isHeading: false,
                            isError: true
                        )
                    }
                }

                // 6. Quiet borderless footer actions (`Send to <ParentBackend>`, `Open thread`, `Dismiss`)
                if card.footerHeight > 0 {
                    my += 10.0
                    let btnFontPt: CGFloat = card.isTouchLayout ? 12.0 : 11.2
                    let threadViewportCGRect = CGRect(x: CGFloat(cx), y: CGFloat(threadTop), width: CGFloat(cw), height: CGFloat(threadH))
                    let minHitH: CGFloat = card.isTouchLayout ? 43.9 : 4.0

                    for btn in card.footerButtons {
                        let bx = contentX + btn.relX
                        let by = my + btn.relY
                        let btnRect = CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(btn.width), height: CGFloat(btn.height))
                        let btnAlpha = splitChatAlpha * threadEdgeFade(yMid: by + btn.height * 0.5)
                        guard btnAlpha > 0.01 else { continue }

                        if btn.isForwardedBadge {
                            ctx.drawLine(
                                btn.label,
                                x: bx, y: by + (btn.height - Float(btnFontPt) - 2.0) * 0.5,
                                role: .medium, sizePt: btnFontPt,
                                color: mPal.goodInk, opacity: btnAlpha, clipPx: threadClipPx
                            )
                        } else {
                            let isHovered = state.hoverPointPt.map { btnRect.contains($0) } ?? false
                            let visualH: Float = card.isTouchLayout ? 34.0 : btn.height
                            let visualY: Float = by + (btn.height - visualH) * 0.5
                            if btn.isLifted || isHovered {
                                let fill = isHovered ? mPal.buttonHoverFill : mPal.buttonFill
                                ctx.addSolidRect(
                                    x: bx, y: visualY, w: btn.width, h: visualH,
                                    radius: 8.0, fill: fill, border: .zero, borderWidth: 0,
                                    opacity: btnAlpha * (btn.isEnabled ? 1.0 : 0.55), clipPx: threadClipPx
                                )
                            } else {
                                ctx.addSolidRect(
                                    x: bx, y: visualY, w: btn.width, h: visualH,
                                    radius: 8.0, fill: mPal.promptWellFill, border: .zero, borderWidth: 0,
                                    opacity: btnAlpha * (btn.isEnabled ? 1.0 : 0.55), clipPx: threadClipPx
                                )
                            }
                            let lblW = Float(atlas.measureWidth(text: btn.label, role: .medium, sizePt: btnFontPt))
                            let lblInk = btn.isLifted ? mPal.primaryInk : mPal.secondaryInk
                            ctx.drawLine(
                                btn.label,
                                x: bx + (btn.width - lblW) * 0.5,
                                y: visualY + (visualH - Float(btnFontPt) - 2.4) * 0.5,
                                role: .medium, sizePt: btnFontPt,
                                color: lblInk,
                                opacity: btnAlpha * (btn.isEnabled ? 1.0 : 0.55),
                                clipPx: threadClipPx
                            )
                            if let act = btn.action, splitChatAlpha > 0.5 {
                                let clipped = btnRect.intersection(threadViewportCGRect)
                                if !clipped.isNull && clipped.width >= (card.isTouchLayout ? 43.9 : 4.0) && clipped.height >= minHitH {
                                    ctx.hitRegions.append(HitRegion(
                                        rectPt: clipped,
                                        action: .inlineMentionAction(act),
                                        accessibilityLabel: "\(btn.label) (\(mention.headerTitle))",
                                        isEnabled: btn.isEnabled,
                                        region: .chatBody
                                    ))
                                }
                            }
                        }
                    }
                }

            case .image(let sid, let imageKey):
                let maxBoxW = max(48, min(cw - 40, 320))
                let maxBoxH: Float = 156
                let cacheKey = "\(sid)/\(imageKey)"
                if let cached = imageCache?.texture(forKey: cacheKey) {
                    let imgW = Float(max(1, cached.width))
                    let imgH = Float(max(1, cached.height))
                    let fitScale = min(maxBoxW / imgW, maxBoxH / imgH)
                    let drawW = max(24, imgW * fitScale)
                    let drawH = max(24, imgH * fitScale)
                    ctx.addImageQuad(
                        texture: cached.texture,
                        x: cx + 20, y: curY, w: drawW, h: drawH,
                        radius: 10, opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                } else {
                    if !sid.isEmpty && !imageKey.isEmpty {
                        onRequestSessionImage?(sid, imageKey)
                    }
                    let phW = min(maxBoxW, 220)
                    let phH: Float = 128
                    let phFill = mixColor(SIMD4<Float>(1, 1, 1, 0.052), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)
                    ctx.addSolidRect(
                        x: cx + 20, y: curY, w: phW, h: phH,
                        radius: 10, fill: phFill, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                    let label = "Loading image…"
                    let lw = Float(atlas.measureWidth(text: label, role: .medium, sizePt: 11))
                    ctx.drawLine(
                        label,
                        x: cx + 20 + (phW - lw) * 0.5,
                        y: curY + (phH - 14) * 0.5,
                        role: .medium, sizePt: 11,
                        color: pal.textMuted, opacity: splitChatAlpha * 0.85,
                        clipPx: threadClipPx
                    )
                }

            case .turnFooter(let entryId, let fullMarkdown, let relativeTime, let checkpoint):
                let footAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + 10)
                if footAlpha > 0.02 {
                    var fx = cx + 22
                    let fy = curY + 3

                    let footCopyBadgeId = "footer-\(entryId)"
                    let isFootCopied = (state.copiedBadgeId == footCopyBadgeId && state.elapsedTime < state.copiedBadgeExpiry)
                    let copyStr = isFootCopied ? "Copied" : "Copy"
                    let copyW = Float(atlas.measureWidth(text: copyStr, role: .medium, sizePt: 10.5))
                    ctx.drawLine(
                        copyStr, x: fx, y: fy,
                        role: .medium, sizePt: 10.5,
                        color: isFootCopied ? pal.goodGreen : pal.textMuted,
                        opacity: footAlpha * (isFootCopied ? 0.92 : 0.78), clipPx: threadClipPx
                    )
                    if splitChatAlpha > 0.5 && curY + 20 >= threadTop && curY <= threadBottom {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(fx - 4), y: CGFloat(curY), width: CGFloat(copyW + 8), height: 20),
                            action: .copyTextWithBadge(text: fullMarkdown, badgeId: footCopyBadgeId)
                        ))
                    }
                    fx += copyW + 8

                    // Quiet Speak / Stop toggle right next to Copy
                    let isSpeakingThis = state.isSpeakingReply && state.speakingEntryId == entryId
                    let dotSpeak = "·"
                    ctx.drawLine(dotSpeak, x: fx, y: fy, role: .regular, sizePt: 10.5, color: pal.textMuted, opacity: footAlpha * 0.50, clipPx: threadClipPx)
                    fx += 8
                    let speakStr = isSpeakingThis ? "Stop" : "Speak"
                    let speakW = Float(atlas.measureWidth(text: speakStr, role: .medium, sizePt: 10.5))
                    ctx.drawLine(
                        speakStr, x: fx, y: fy,
                        role: .medium, sizePt: 10.5,
                        color: isSpeakingThis ? pal.textPrimary : pal.textMuted,
                        opacity: footAlpha * (isSpeakingThis ? 0.94 : 0.78),
                        clipPx: threadClipPx
                    )
                    if splitChatAlpha > 0.5 && curY + 20 >= threadTop && curY <= threadBottom {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(fx - 4), y: CGFloat(curY), width: CGFloat(speakW + 8), height: 20),
                            action: isSpeakingThis ? .stopSpeaking : .speakEntry(entryId: entryId, text: fullMarkdown)
                        ))
                    }
                    fx += speakW + 8

                    if let rel = relativeTime, !rel.isEmpty {
                        let sep = "·  \(rel)"
                        let sw = Float(atlas.measureWidth(text: sep, role: .regular, sizePt: 10.5))
                        ctx.drawLine(
                            sep, x: fx, y: fy,
                            role: .regular, sizePt: 10.5,
                            color: pal.textMuted, opacity: footAlpha * 0.65, clipPx: threadClipPx
                        )
                        fx += sw + 8
                    }

                    if let cp = checkpoint, cp.filesChanged > 0 {
                        let dotSep = "·"
                        ctx.drawLine(dotSep, x: fx, y: fy, role: .regular, sizePt: 10.5, color: pal.textMuted, opacity: footAlpha * 0.55, clipPx: threadClipPx)
                        fx += 8

                        if cp.added > 0 {
                            let addStr = "+\(cp.added)"
                            let aw = Float(atlas.measureWidth(text: addStr, role: .mono, sizePt: 10.2))
                            ctx.drawLine(addStr, x: fx, y: fy + 0.3, role: .mono, sizePt: 10.2, color: pal.goodGreen, opacity: footAlpha * 0.84, clipPx: threadClipPx)
                            fx += aw + 5
                        }
                        if cp.removed > 0 {
                            let remStr = "-\(cp.removed)"
                            let rw = Float(atlas.measureWidth(text: remStr, role: .mono, sizePt: 10.2))
                            ctx.drawLine(remStr, x: fx, y: fy + 0.3, role: .mono, sizePt: 10.2, color: pal.badRose, opacity: footAlpha * 0.84, clipPx: threadClipPx)
                            fx += rw + 6
                        }

                        let undoSep = "·"
                        ctx.drawLine(undoSep, x: fx, y: fy, role: .regular, sizePt: 10.5, color: pal.textMuted, opacity: footAlpha * 0.55, clipPx: threadClipPx)
                        fx += 8

                        let undoStr = "Undo"
                        let uw = Float(atlas.measureWidth(text: undoStr, role: .medium, sizePt: 10.5))
                        ctx.drawLine(undoStr, x: fx, y: fy, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: footAlpha * 0.84, clipPx: threadClipPx)
                        if splitChatAlpha > 0.5 && curY + 20 >= threadTop && curY <= threadBottom {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(fx - 4), y: CGFloat(curY), width: CGFloat(uw + 8), height: 20),
                                action: .revertCheckpoint(cp.turn)
                            ))
                        }
                    }
                }

            case .liveStatus(let label, let turnStartedAt, let thoughtLines, let isThoughtExpanded, let hasThoughtPreview, let activeTools, let toolOutputLines):
                func formatElapsed(_ seconds: Int) -> String {
                    let clamped = max(0, seconds)
                    if clamped < 60 { return "\(clamped)s" }
                    return "\(clamped / 60)m \(clamped % 60)s"
                }

                let nowMs = Date().timeIntervalSince1970 * 1000.0
                let statusAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + 13)
                let pulse = 0.42 + 0.50 * Float(0.5 + 0.5 * sin(state.elapsedTime * 4.2))
                let dotCol = mixColor(SIMD4<Float>(0.92, 0.93, 0.96, 1.0), SIMD4<Float>(0.18, 0.19, 0.22, 1.0), light)
                ctx.addSolidRect(
                    x: cx + 22, y: curY + 10, w: 5.5, h: 5.5,
                    radius: 2.75, fill: dotCol,
                    opacity: statusAlpha * pulse, clipPx: threadClipPx
                )

                // Optional tabular elapsed duration on the right
                var maxLabelRight = cx + cw - 24
                if let startedMs = turnStartedAt, startedMs > 0 {
                    let elapsedSec = max(0, Int((nowMs - startedMs) / 1000.0))
                    let secStr = formatElapsed(elapsedSec)
                    let secW = Float(atlas.measureWidth(text: secStr, role: .mono, sizePt: 10.5))
                    ctx.drawLine(
                        secStr, x: maxLabelRight - secW, y: curY + 6.5,
                        role: .mono, sizePt: 10.5,
                        color: pal.textMuted, opacity: statusAlpha * 0.78, clipPx: threadClipPx
                    )
                    maxLabelRight -= (secW + 10)
                }

                let labelMaxW = CGFloat(max(40, maxLabelRight - (cx + 34) - (hasThoughtPreview ? 16 : 0)))
                let fittedLabel = atlas.truncateSingleLine(text: label, role: .medium, sizePt: 11.5, maxWidthPt: labelMaxW)
                ctx.drawLine(
                    fittedLabel, x: cx + 34, y: curY + 6,
                    role: .medium, sizePt: 11.5,
                    color: pal.textSecondary, opacity: statusAlpha * 0.94, clipPx: threadClipPx
                )
                if hasThoughtPreview {
                    let lw = Float(atlas.measureWidth(text: fittedLabel, role: .medium, sizePt: 11.5))
                    ctx.drawLine(
                        isThoughtExpanded ? "⌄" : "›",
                        x: cx + 34 + lw + 6, y: curY + 5.5,
                        role: .medium, sizePt: 11.5,
                        color: pal.textMuted, opacity: statusAlpha * 0.80, clipPx: threadClipPx
                    )
                    if splitChatAlpha > 0.5 && curY + 26 >= threadTop && curY <= threadBottom {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(cx + 18), y: CGFloat(curY), width: CGFloat(max(80, cw - 36)), height: 26),
                            action: .toggleLiveThoughtPreview,
                            region: .chatBody,
                            semantics: .disclosure(expanded: isThoughtExpanded)
                        ))
                    }
                }

                var subY = curY + 26
                if !activeTools.isEmpty {
                    subY += 2
                    for (tIdx, tool) in activeTools.prefix(3).enumerated() {
                        let tPulse = 0.36 + 0.44 * Float(0.5 + 0.5 * sin(state.elapsedTime * 3.8 + Double(tIdx) * 1.1))
                        ctx.addSolidRect(
                            x: cx + 34, y: subY + 7.5, w: 4.0, h: 4.0,
                            radius: 2.0, fill: dotCol,
                            opacity: statusAlpha * tPulse, clipPx: threadClipPx
                        )
                        var toolRight = cx + cw - 24
                        if tool.startedAt > 0 {
                            let tSec = max(0, Int((nowMs - tool.startedAt) / 1000.0))
                            let tStr = formatElapsed(tSec)
                            let tw = Float(atlas.measureWidth(text: tStr, role: .mono, sizePt: 10.0))
                            ctx.drawLine(
                                tStr, x: toolRight - tw, y: subY + 4,
                                role: .mono, sizePt: 10.0,
                                color: pal.textMuted, opacity: statusAlpha * 0.70, clipPx: threadClipPx
                            )
                            toolRight -= (tw + 8)
                        }
                        let toolText: String = {
                            if let s = tool.summary, !s.isEmpty { return s }
                            return SuperspaceClient.summarizeToolUse(name: tool.name, input: nil).displayText
                        }()
                        let fittedTool = atlas.truncateSingleLine(
                            text: toolText, role: .regular, sizePt: 11.0,
                            maxWidthPt: CGFloat(max(40, toolRight - (cx + 44)))
                        )
                        ctx.drawLine(
                            fittedTool, x: cx + 44, y: subY + 3.5,
                            role: .regular, sizePt: 11.0,
                            color: pal.textMuted, opacity: statusAlpha * 0.88, clipPx: threadClipPx
                        )
                        subY += 19.0
                    }
                }

                if !toolOutputLines.isEmpty {
                    let outBoxY = subY + 4
                    let outBoxH = Float(toolOutputLines.count) * 14.5 + 10.0
                    let outBg = mixColor(SIMD4<Float>(1, 1, 1, 0.038), SIMD4<Float>(0.07, 0.07, 0.08, 0.042), light)
                    ctx.addSolidRect(
                        x: cx + 32, y: outBoxY, w: max(48, cw - 54), h: outBoxH,
                        radius: 8, fill: outBg, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                    var oy = outBoxY + 5
                    for oLine in toolOutputLines {
                        if oy + 14.5 >= threadTop - 16 && oy <= threadBottom + 16 {
                            ctx.drawLine(
                                oLine, x: cx + 40, y: oy,
                                role: .mono, sizePt: 10.2,
                                color: pal.textMuted, opacity: statusAlpha * 0.86, clipPx: threadClipPx
                            )
                        }
                        oy += 14.5
                    }
                    subY = outBoxY + outBoxH
                }

                if isThoughtExpanded && !thoughtLines.isEmpty {
                    let boxY = subY + 2
                    let boxH = Float(thoughtLines.count) * 15.5 + 10.0
                    let boxBg = mixColor(SIMD4<Float>(1, 1, 1, 0.042), SIMD4<Float>(0.07, 0.07, 0.08, 0.045), light)
                    ctx.addSolidRect(
                        x: cx + 32, y: boxY, w: max(48, cw - 54), h: boxH,
                        radius: 8, fill: boxBg, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                    var ly = boxY + 5
                    for tLine in thoughtLines {
                        if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                            ctx.drawLine(
                                tLine, x: cx + 40, y: ly,
                                role: .regular, sizePt: 11.0,
                                color: pal.textMuted, opacity: statusAlpha * 0.88, clipPx: threadClipPx
                            )
                        }
                        ly += 15.5
                    }
                }
            }
        }

        // Floating Apple Liquid Glass `↓ Latest` pill when scrolled up >140pt from bottom.
        // Emit on `.skyFront` (above `.base` chat glyphs and sampled through Pass 1 Dual-Kawase glass)
        // so scrolled chat text blurs cleanly behind the pill instead of drawing over it!
        if effectiveScrollY > 140 && computedMaxScrollY > 20 && splitChatAlpha > 0.3 {
            let pillAlpha = splitChatAlpha * smoothstep(140, 200, effectiveScrollY)
            if pillAlpha > 0.02 {
                let prevLayer = ctx.activeLayer
                ctx.activeLayer = .skyFront
                let latestLabel = "↓ Latest"
                let labelW = Float(atlas.measureWidth(text: latestLabel, role: .medium, sizePt: 11.0))
                let pillW = labelW + 22
                let pillH: Float = 26
                let pillX = cx + cw - 20 - pillW
                let pillY = threadBottom - pillH - 10
                let glassFill = mixColor(SIMD4<Float>(0.09, 0.10, 0.13, 0.76), SIMD4<Float>(0.97, 0.97, 0.99, 0.84), light)
                let glassRim = mixColor(SIMD4<Float>(1.0, 1.0, 1.0, 0.18), SIMD4<Float>(0.07, 0.07, 0.08, 0.12), light)
                ctx.addShadowRect(
                    x: pillX, y: pillY + 3, w: pillW, h: pillH,
                    radius: pillH * 0.5, spread: 12,
                    opacity: pillAlpha * mixFloat(0.32, 0.14, light)
                )
                ctx.addSkyGlassRect(
                    x: pillX, y: pillY, w: pillW, h: pillH,
                    radius: pillH * 0.5, fill: glassFill, border: glassRim, borderWidth: 0.75,
                    opacity: pillAlpha, glassStrength: 0.92
                )
                ctx.drawLine(
                    latestLabel, x: pillX + 11, y: pillY + 6.5,
                    role: .medium, sizePt: 11.0,
                    color: pal.textPrimary, opacity: pillAlpha * 0.96
                )
                ctx.activeLayer = prevLayer
                if splitChatAlpha > 0.5 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(pillX), y: CGFloat(pillY), width: CGFloat(pillW), height: CGFloat(pillH)),
                        action: .scrollToLatest
                    ))
                }
            }
        }

        // Auto-fading macOS-style overlay scrollbar (invisible at rest, glides in while scrolling)
        if computedMaxScrollY > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.chatScrollActivityTime) * splitChatAlpha
            let frac = 1.0 - Float(effectiveScrollY) / Float(max(1.0, computedMaxScrollY))
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: cx,
                viewportY: threadTop,
                viewportW: cw,
                viewportH: threadH,
                maxScroll: Float(computedMaxScrollY),
                scrollFraction: frac,
                activityAlpha: sbAlpha,
                clipPx: threadClipPx
            )
        }

        let viewportRect = CGRect(x: CGFloat(cx), y: CGFloat(threadTop), width: CGFloat(cw), height: CGFloat(threadH))
        return (threadClipPx, computedMaxScrollY, resolvedVisible.anchoredScrollY.map(Double.init), viewportRect)
    }
}
