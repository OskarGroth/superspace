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
        composerH: Float,
        expClamped: Float,
        splitChatAlpha: Float,
        imageCache: ChatImageTextureCache? = nil,
        onRequestSessionImage: ((String, String) -> Void)? = nil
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

        // Snug ContentBlurLayer behind Chat header clusters (leaves empty middle between title & controls sharp!)
        // Positioned cleanly at `y = 14 + topInset` so it never collides with the top-edge whisper cue.
        let headerY = 14 + topInset + driftY * 0.25
        let headerRightClusterStart: Float = {
            var rx = cx + cw - 14 - (52 + 6)
            if state.livePhase == "working" { rx -= (44 + 6) }
            let mLbl = permissionModeLabel(state.activePermissionMode)
            rx -= (Float(atlas.measureWidth(text: mLbl, role: .medium, sizePt: 10.5)) + 16 + 8)
            if state.activeSessionHasConstellation {
                let needsC = state.orchestrationSnapshot?.needsYouCount ?? 0
                let workC = state.orchestrationSnapshot?.activeCount ?? 0
                let cW = Float(atlas.measureWidth(text: "Constellation", role: .medium, sizePt: 10.5)) + ((needsC > 0 || workC > 0) ? 24 : 16)
                if rx - cW > cx + 148 { rx -= (cW + 8) }
            }
            if let activeSess = state.activeSession {
                let activeBadge = activeSess.backendBadgeWithProfile(showMainProfile: state.startOptions.profiles.count > 1)
                var tag = (state.liveModel?.isEmpty == false) ? "\(activeBadge) · \(state.liveModel!)" : activeBadge
                if !state.liveMcpServers.isEmpty { tag += " · \(state.liveMcpServers.count) MCP" }
                let mMaxW = CGFloat(max(40, min(160, (rx - (cx + 150)))))
                if mMaxW > 46 {
                    let fitted = atlas.truncateSingleLine(text: tag, role: .regular, sizePt: 10.5, maxWidthPt: mMaxW)
                    rx -= (Float(atlas.measureWidth(text: fitted, role: .regular, sizePt: 10.5)) + 10)
                }
            }
            return rx
        }()
        let activeHeaderTitle = state.activeSession?.title ?? "Superspace Thread"
        let estTitleMaxW = CGFloat(max(60, headerRightClusterStart - (cx + 20)))
        let estFittedTitle = atlas.truncateSingleLine(text: activeHeaderTitle, role: .semibold, sizePt: 14, maxWidthPt: estTitleMaxW)
        let estTitleW = Float(atlas.measureWidth(text: estFittedTitle, role: .semibold, sizePt: 14))
        let hasParentCrumb = (state.activeSession?.parentOrReviewId != nil)
        ctx.addContentBlur(
            x: cx + 16, y: headerY - 3,
            w: min(max(44, estTitleW + 12), max(44, cw - 32)),
            h: hasParentCrumb ? 42 : 26,
            radius: 10, falloff: 14, opacity: splitChatAlpha
        )
        let rightBlurW = max(44, (cx + cw - 12) - max(cx + 16, headerRightClusterStart + 4))
        ctx.addContentBlur(
            x: max(cx + 16, headerRightClusterStart + 4), y: headerY - 3,
            w: rightBlurW, h: 28,
            radius: 10, falloff: 14, opacity: splitChatAlpha
        )

        // Chat header right-side controls: Archive, Stop (when working), Permission Mode pill
        var headerRightX = cx + cw - 14

        // Archive control (quiet borderless Gestalt typography — zero pill box clutter)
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

        // Quiet borderless Constellation pill — visible ONLY on multi-agent threads (zero chrome on solo chat!)
        if state.activeSessionHasConstellation {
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
            let activeBadge = activeSess.backendBadgeWithProfile(showMainProfile: state.startOptions.profiles.count > 1)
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
        let threadTop: Float = 56 + headerExtraH + topInset
        var dockCursorY: Float = windowH - composerH - 28
        let dockW = max(80, cw - 40)
        let dockX = cx + 20
        let subtleSurfaceFill = mixColor(SIMD4<Float>(1, 1, 1, 0.052), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)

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

            if state.reviewForwardOpen {
                let padX: Float = 14
                let padY: Float = 12
                let innerW = max(60, dockW - padX * 2)
                let headerRowH: Float = 20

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

                let actionRowH: Float = 30
                let cardH = padY + headerRowH + 8 + previewBoxH + 7 + noteH + blockedH + errorH + 10 + actionRowH + padY
                let cardY = dockCursorY - cardH

                ctx.addContentBlur(
                    x: dockX - 3, y: cardY - 3, w: dockW + 6, h: cardH + 6,
                    radius: 14, falloff: 20, opacity: splitChatAlpha
                )
                UIPrimitives.drawSettingsGroup(
                    ctx: ctx,
                    x: dockX, y: cardY, w: dockW, h: cardH,
                    radius: 12, opacity: splitChatAlpha
                )

                var rowY = cardY + padY

                let chatDockClipRect = CGRect(x: CGFloat(cx), y: CGFloat(threadTop), width: CGFloat(cw), height: CGFloat(max(0, windowH - threadTop)))
                let chatDockClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, max(0, windowH - threadTop) * scale)
                func appendForwardHit(_ rect: CGRect, action: HitAction, label: String, isEnabled: Bool = true) {
                    guard splitChatAlpha > 0.5 else { return }
                    let clipped = rect.intersection(chatDockClipRect)
                    guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
                    ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, isEnabled: isEnabled, region: .chatBody))
                }

                // Header: "Forward blind findings to <builder>" + right-aligned quiet Refresh & Cancel
                var hdrRightX = dockX + dockW - padX
                let cancelLabel = "Cancel"
                let cancelW = Float(atlas.measureWidth(text: cancelLabel, role: .medium, sizePt: 11.2)) + 10
                let cancelRect = CGRect(x: CGFloat(hdrRightX - cancelW), y: CGFloat(rowY - 1), width: CGFloat(cancelW), height: 22)
                ctx.drawLine(
                    cancelLabel,
                    x: Float(cancelRect.minX) + 5, y: rowY + 3,
                    role: .medium, sizePt: 11.2,
                    color: pal.textMuted,
                    opacity: splitChatAlpha * (state.reviewForwardSending ? 0.40 : 0.88),
                    clipPx: chatDockClipPx
                )
                if !state.reviewForwardSending {
                    appendForwardHit(cancelRect, action: .closeReviewForwardPanel, label: "Cancel forwarding findings")
                }
                hdrRightX -= (cancelW + 4)

                let refreshLabel = "Refresh"
                let refreshW = Float(atlas.measureWidth(text: refreshLabel, role: .medium, sizePt: 11.2)) + 10
                let refreshDisabled = state.reviewForwardLoading || state.reviewForwardSending
                let refreshRect = CGRect(x: CGFloat(hdrRightX - refreshW), y: CGFloat(rowY - 1), width: CGFloat(refreshW), height: 22)
                ctx.drawLine(
                    refreshLabel,
                    x: Float(refreshRect.minX) + 5, y: rowY + 3,
                    role: .medium, sizePt: 11.2,
                    color: pal.textMuted,
                    opacity: splitChatAlpha * (refreshDisabled ? 0.40 : 0.88),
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
                    x: dockX + padX, y: rowY + 2,
                    role: .semibold, sizePt: 12.2,
                    color: pal.textPrimary, opacity: splitChatAlpha
                )
                rowY += headerRowH + 8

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
                let canConfirm = !state.reviewForwardLoading
                    && !state.reviewForwardSending
                    && !state.reviewForwardInfoStale
                    && (scopedInfo?.blockedReason == nil)
                    && (scopedInfo?.replyDigest?.isEmpty == false)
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
                            x: dockX + padX, y: rowY + 8,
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

                let stripH: Float = 32
                let stripY = dockCursorY - stripH
                ctx.addContentBlur(
                    x: dockX - 2, y: stripY - 2, w: dockW + 4, h: stripH + 4,
                    radius: 10, falloff: 16, opacity: splitChatAlpha
                )
                ctx.addSolidRect(
                    x: dockX, y: stripY, w: dockW, h: stripH,
                    radius: 10, fill: subtleSurfaceFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: chatDockClipPx
                )

                if sentDigest == nil {
                    // Left-aligned trigger pill so it never overlaps the right-aligned Step-2 confirmation CTA on double-click!
                    let triggerMaxW = min(dockW - 20, max(120, dockW * 0.58))
                    let triggerText = atlas.truncateSingleLine(
                        text: "Send findings to \(builderTitle)…",
                        role: .medium, sizePt: 11.6,
                        maxWidthPt: CGFloat(max(40, triggerMaxW - 20))
                    )
                    let triggerTextW = Float(atlas.measureWidth(text: triggerText, role: .medium, sizePt: 11.6))
                    let triggerHitW = min(dockW - 12, triggerTextW + 24)
                    ctx.drawLine(
                        triggerText,
                        x: dockX + 12, y: stripY + 8.5,
                        role: .medium, sizePt: 11.6,
                        color: pal.textPrimary, opacity: splitChatAlpha * 0.92,
                        clipPx: chatDockClipPx
                    )
                    appendCollapsedHit(
                        CGRect(x: CGFloat(dockX + 4), y: CGFloat(stripY), width: CGFloat(triggerHitW), height: CGFloat(stripH)),
                        action: .openReviewForwardPanel,
                        label: "Send findings to \(builderTitle)"
                    )
                } else {
                    var rightEdge = dockX + dockW - 10
                    let againLabel = "Send again"
                    let againW = Float(atlas.measureWidth(text: againLabel, role: .medium, sizePt: 11.0)) + 10
                    let againRect = CGRect(
                        x: CGFloat(rightEdge - againW),
                        y: CGFloat(stripY + 4),
                        width: CGFloat(againW),
                        height: 24
                    )
                    ctx.drawLine(
                        againLabel,
                        x: Float(againRect.minX) + 5, y: stripY + 9,
                        role: .medium, sizePt: 11.0,
                        color: pal.textSecondary, opacity: splitChatAlpha * 0.90,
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
                    let openW = Float(atlas.measureWidth(text: openLabel, role: .medium, sizePt: 11.0)) + 16
                    let openRect = CGRect(
                        x: CGFloat(rightEdge - openW),
                        y: CGFloat(stripY + 5),
                        width: CGFloat(openW),
                        height: 22
                    )
                    ctx.addSolidRect(
                        x: Float(openRect.minX), y: Float(openRect.minY), w: openW, h: 22,
                        radius: 11, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha * 0.90, clipPx: chatDockClipPx
                    )
                    ctx.drawLine(
                        openLabel,
                        x: Float(openRect.minX) + 8, y: stripY + 9,
                        role: .medium, sizePt: 11.0,
                        color: pal.textPrimary, opacity: splitChatAlpha * 0.94,
                        clipPx: chatDockClipPx
                    )
                    appendCollapsedHit(openRect, action: .selectSession(reviewOf), label: "Open \(builderTitle)")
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
                            x: dockX + 12, y: stripY + 9,
                            role: .regular, sizePt: 11.2,
                            color: pal.textMuted, opacity: splitChatAlpha * 0.90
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

            ctx.addContentBlur(x: dockX - 2, y: bY - 2, w: dockW + 4, h: banH + 4, radius: 10, falloff: 16, opacity: splitChatAlpha)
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
            ctx.addContentBlur(x: dockX - 2, y: bY - 2, w: dockW + 4, h: banH + 4, radius: 10, falloff: 16, opacity: splitChatAlpha)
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
            ctx.addContentBlur(x: dockX - 2, y: bY - 2, w: dockW + 4, h: banH + 4, radius: 10, falloff: 16, opacity: splitChatAlpha)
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
            ctx.addContentBlur(x: dockX - 2, y: qY - 2, w: dockW + 4, h: queuedH + 4, radius: 10, falloff: 16, opacity: splitChatAlpha)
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
                ctx.addContentBlur(x: dockX - 2, y: cardY - 2, w: dockW + 4, h: cardH + 4, radius: 12, falloff: 18, opacity: splitChatAlpha)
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
                ctx.addContentBlur(x: dockX - 2, y: barY - 2, w: dockW + 4, h: barH + 4, radius: 10, falloff: 16, opacity: splitChatAlpha)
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
            toolMetadataVersion: state.toolMetadataVersion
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

        // Per-block silhouette ContentBlurLayer: hugs each visible message's actual width & alignment
        // (e.g. compact right-aligned user pills, short 1-line replies) so open backdrop space stays sharp!
        if splitChatAlpha > 0.02 {
            for blk in visibleBlocks {
                let rawTop = startY + blk.yOffset - ChatVirtualizer.topPaddingPt
                let rawBot = rawTop + blk.height
                let visTop = max(threadTop, rawTop)
                let visBot = min(threadBottom - 8, rawBot)
                guard visBot > visTop + 4 else { continue }

                let midY = (visTop + visBot) * 0.5
                let topF = smoothstep(threadTop - 2, threadTop + 20, midY)
                let botF = 1.0 - smoothstep(threadBottom - 26, threadBottom + 2, midY)
                let blkOpacity = splitChatAlpha * topF * botF
                guard blkOpacity > 0.02 else { continue }

                var bx: Float = cx + 18
                var bw: Float = max(40, cw - 36)
                var by: Float = visTop
                var bh: Float = visBot - visTop

                switch blk.kind {
                case .horizontalRule:
                    continue
                case .user(_, _, let maxLineWidthPt, let fromAgent, _, _, _, _, _):
                    if fromAgent != nil {
                        bx = cx + 18
                        bw = max(60, cw - 36)
                    } else {
                        let maxBubbleW = max(80, (cw - 40) * 0.74)
                        let bubbleW = min(maxBubbleW, max(48, maxLineWidthPt + 24))
                        bx = cx + cw - 20 - bubbleW
                        bw = bubbleW
                    }
                case .paragraph(let lines):
                    let maxW = lines.reduce(Float(0)) { acc, line in
                        max(acc, line.segments.last.map { $0.xOffsetPt + $0.widthPt } ?? 0)
                    }
                    bx = cx + 18
                    bw = min(max(48, cw - 36), max(48, maxW + 14))
                case .bullet(_, let indentLevel, let lines), .taskItem(_, let indentLevel, let lines):
                    let indentX = Float(min(indentLevel, 3)) * 16.0
                    let maxW = lines.reduce(Float(0)) { acc, line in
                        max(acc, line.segments.last.map { $0.xOffsetPt + $0.widthPt } ?? 0)
                    }
                    bx = cx + 18 + indentX
                    bw = min(max(48, cw - 36 - indentX), max(48, maxW + 26))
                case .blockquote(let lines):
                    let maxW = lines.reduce(Float(0)) { acc, line in
                        max(acc, line.segments.last.map { $0.xOffsetPt + $0.widthPt } ?? 0)
                    }
                    bx = cx + 18
                    bw = min(max(48, cw - 36), max(48, maxW + 22))
                case .heading(let lvl, let lines, _):
                    let hSize: CGFloat = lvl == 1 ? 16.5 : (lvl == 2 ? 15.0 : 13.8)
                    let maxW = lines.reduce(Float(0)) { acc, line in
                        max(acc, Float(atlas.measureWidth(text: line, role: .semibold, sizePt: hSize)))
                    }
                    bx = cx + 18
                    bw = min(max(48, cw - 36), max(48, maxW + 14))
                case .activityGroup(_, let summaryTitle, _, let isExpanded, _, _):
                    if !isExpanded {
                        let sw = Float(atlas.measureWidth(text: summaryTitle, role: .medium, sizePt: ChatVirtualizer.toolFontSizePt))
                        bx = cx + 18
                        bw = min(max(48, cw - 36), max(72, sw + 42))
                    } else {
                        bx = cx + 18
                        bw = max(60, cw - 36)
                    }
                case .tool(let lineText, _, let isExpanded, _):
                    if !isExpanded {
                        let tw = Float(atlas.measureWidth(text: lineText, role: .medium, sizePt: ChatVirtualizer.toolFontSizePt))
                        bx = cx + 18
                        bw = min(max(48, cw - 36), max(64, tw + 28))
                    } else {
                        bx = cx + 18
                        bw = max(60, cw - 36)
                    }
                case .turnFooter:
                    bx = cx + 18
                    bw = min(max(48, cw - 36), 172)
                    bh = min(bh, 20)
                case .image(let sid, let imageKey):
                    let maxBoxW = max(48, min(cw - 40, 320))
                    if let cached = imageCache?.texture(forKey: "\(sid)/\(imageKey)") {
                        let imgW = Float(max(1, cached.width))
                        let imgH = Float(max(1, cached.height))
                        let fitScale = min(maxBoxW / imgW, 156.0 / imgH)
                        bx = cx + 20
                        bw = max(24, imgW * fitScale)
                    } else {
                        bx = cx + 20
                        bw = min(maxBoxW, 220)
                    }
                case .liveStatus(let label, _, _, let isThoughtExpanded, _, let activeTools, _):
                    if isThoughtExpanded || !activeTools.isEmpty {
                        bx = cx + 18
                        bw = max(60, cw - 36)
                    } else {
                        let lw = Float(atlas.measureWidth(text: label, role: .medium, sizePt: 11.5))
                        bx = cx + 18
                        bw = min(max(48, cw - 36), max(72, lw + 36))
                    }
                case .codeBlock, .table, .notice, .childWorker:
                    bx = cx + 18
                    bw = max(60, cw - 36)
                }

                by = max(threadTop, by)
                ctx.addContentBlur(
                    x: bx, y: by, w: bw, h: bh,
                    radius: 12, falloff: 14, opacity: blkOpacity, clipPx: threadClipPx
                )
            }
        }

        // Empty-Stage Living Glass Companion Hero anchor: ChatView computes the centered 116pt anchor
        // while SkyOverlayView flies the ONE unified Living Glass sphere smoothly between Hero & Sky Capsule!
        // Never float above an active approval card (keeps approval buttons unobstructed & clickable).
        // While switching threads (`loadingSessionHistory` with empty transient buffer), preserve the current
        // hero state until the initial snapshot arrives so Ari never jumps out of the composer and snaps back.
        let canShowHero = state.pendingRequests.isEmpty && state.livePendingCount == 0
            && splitChatAlpha > 0.05 && threadH >= 190
        if state.loadingSessionHistory && state.entries.isEmpty && canShowHero {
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
                } else if !thoughtLines.isEmpty {
                    // Calm 2-line live reasoning whisper (whisper left hairline, zero box chrome)
                    let wY = subY + 4
                    let wH = max(14, Float(thoughtLines.count) * 15.0)
                    ctx.addSolidRect(
                        x: cx + 26, y: wY + 1, w: 1.5, h: wH - 2,
                        radius: 0.75, fill: pal.hairlineColor,
                        opacity: statusAlpha * 0.78, clipPx: threadClipPx
                    )
                    var ly = wY
                    for tLine in thoughtLines {
                        if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                            ctx.drawLine(
                                tLine, x: cx + 34, y: ly,
                                role: .regular, sizePt: 11.0,
                                color: pal.textMuted, opacity: statusAlpha * 0.78, clipPx: threadClipPx
                            )
                        }
                        ly += 15.0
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
