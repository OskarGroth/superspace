import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Markdown Chat Thread view backed by O(visible + log N) `ChatVirtualizer`,
/// collapsible semantic activity groups, right-aligned user pills, quiet file chips, per-turn
/// micro-footers with checkpoint undo, live mid-turn status, and collapsible Steps strip.
public enum ChatView {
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
    ) -> (clipPx: SIMD4<Float>, maxScrollY: Double, anchoredScrollY: Double?) {
        guard splitChatAlpha > 0.01 else { return (.zero, state.threadMaxScrollY, nil) }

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

        // ContentBlurLayer behind top Chat header bar (leaves open middle below sharp!)
        // Positioned cleanly at `y = 14 + topInset` so it never collides with the top-edge whisper cue.
        let headerY = 14 + topInset + driftY * 0.25
        ctx.addContentBlur(
            x: cx + 14, y: headerY - 4, w: max(40, cw - 28), h: 34,
            radius: 12, falloff: 26, opacity: splitChatAlpha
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
            ctx.hitRegions.append(HitRegion(rectPt: archRect, action: .archiveActiveSession))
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
                ctx.hitRegions.append(HitRegion(rectPt: stopRect, action: .interruptTurn))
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
            ctx.hitRegions.append(HitRegion(rectPt: modeRect, action: .cyclePermissionMode))
        }
        headerRightX -= (modeW + 8)

        // Active session title
        let activeTitle = state.activeSession?.title ?? "Superspace Thread"
        let titleMaxW = CGFloat(max(60, headerRightX - (cx + 20)))
        ctx.drawLine(
            atlas.truncateSingleLine(text: activeTitle, role: .semibold, sizePt: 14, maxWidthPt: titleMaxW),
            x: cx + 20, y: headerY + 2,
            role: .semibold, sizePt: 14,
            color: pal.textPrimary, opacity: splitChatAlpha
        )

        // Reserve bottom dock space for optional Queued notice & collapsible Steps strip above composer
        let threadTop: Float = 56 + topInset
        var dockCursorY: Float = windowH - composerH - 28
        let dockW = max(80, cw - 40)
        let dockX = cx + 20
        let subtleSurfaceFill = mixColor(SIMD4<Float>(1, 1, 1, 0.052), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)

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
                        action: .toggleChecklistExpanded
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
                        action: .toggleChecklistExpanded
                    ))
                }
                dockCursorY = barY - 6
            }
        }

        let threadBottom: Float = max(threadTop + 80, dockCursorY - 6)
        let threadH: Float = max(80, threadBottom - threadTop)
        let threadClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, threadH * scale)
        let textMaxW = CGFloat(max(80, cw - 46))

        let isWorking = (state.livePhase == "working")
        let liveStatusLabel: String? = {
            guard isWorking else { return nil }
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
            liveThoughtExpanded: state.liveThoughtExpanded
        )
        let resolvedVisible = virtualizer.resolveVisibleBlocks(
            viewportHeight: threadH,
            scrollYFromBottom: Float(state.threadScrollY),
            driftY: driftY,
            overscan: 80
        )
        let totalContentH = resolvedVisible.totalContentHeight
        let computedMaxScrollY = Double(max(0, totalContentH - threadH + 16))
        let effectiveScrollY = resolvedVisible.anchoredScrollY ?? Float(state.threadScrollY)
        let startY = threadTop + max(0, threadH - totalContentH) - Float(max(0, totalContentH - threadH)) + effectiveScrollY + driftY
        let visibleBlocks = resolvedVisible.blocks

        // ContentBlurLayer hugging ONLY the actual visible chat message blocks
        if let firstBlk = visibleBlocks.first, let lastBlk = visibleBlocks.last {
            let firstY = max(threadTop + 6, startY + firstBlk.yOffset - ChatVirtualizer.topPaddingPt)
            let lastBottom = min(threadBottom - 16, startY + lastBlk.yOffset - ChatVirtualizer.topPaddingPt + lastBlk.height)
            if lastBottom > firstY + 8 {
                ctx.addContentBlur(
                    x: cx + 16, y: firstY, w: max(40, cw - 32), h: lastBottom - firstY,
                    radius: 16, falloff: 24, opacity: splitChatAlpha
                )
            }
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
                        selection.registerLine(
                            surface: "chat",
                            blockId: blockId,
                            lineOrdinal: lineIdx,
                            text: richLine.plainText,
                            rectPt: CGRect(x: CGFloat(baseX), y: CGFloat(ly), width: max(12, lineW), height: 18),
                            role: .regular,
                            sizePt: ChatVirtualizer.bodyFontSizePt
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
                                        action: .openURL(url)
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
                }
                ly += ChatVirtualizer.bodyLineHeightPt
            }
        }

        for blk in visibleBlocks {
            let curY = startY + blk.yOffset - ChatVirtualizer.topPaddingPt
            let h = blk.height
            let blockAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + min(h, 40) * 0.5)

            switch blk.kind {
            case .user(let lines, let maxLineWidthPt, let fromAgent, _, _, let isError):
                let pillFill = isError
                    ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.14)
                    : mixColor(SIMD4<Float>(1, 1, 1, 0.072), SIMD4<Float>(0.07, 0.07, 0.08, 0.058), light)

                if let source = fromAgent {
                    // Cross-agent message: left-aligned with quiet muted attribution header
                    let sourceLabel = "From \(source.title ?? source.session)"
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: sourceLabel, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(max(60, cw - 44))),
                        x: cx + 22, y: curY + 1,
                        role: .medium, sizePt: 11.0,
                        color: pal.textMuted, opacity: blockAlpha * 0.92, clipPx: threadClipPx
                    )
                    let boxY = curY + 18
                    let boxH = max(28, h - 18)
                    ctx.addSolidRect(
                        x: cx + 20, y: boxY, w: cw - 40, h: boxH,
                        radius: 12, fill: pillFill, border: .zero, borderWidth: 0,
                        opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                    var ly = boxY + 9
                    for (lineIdx, line) in lines.enumerated() {
                        if splitChatAlpha > 0.5 && ly + 19 >= threadTop && ly <= threadBottom {
                            let lw = max(12, atlas.measureWidth(text: line, role: .medium, sizePt: ChatVirtualizer.userFontSizePt))
                            selection.registerLine(
                                surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                rectPt: CGRect(x: CGFloat(cx + 30), y: CGFloat(ly), width: lw, height: 18),
                                role: .medium, sizePt: ChatVirtualizer.userFontSizePt
                            )
                        }
                        ctx.drawLine(
                            line, x: cx + 30, y: ly,
                            role: .medium, sizePt: ChatVirtualizer.userFontSizePt,
                            color: pal.textPrimary, opacity: splitChatAlpha, clipPx: threadClipPx
                        )
                        ly += ChatVirtualizer.bodyLineHeightPt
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
                        if splitChatAlpha > 0.5 && ly + 19 >= threadTop && ly <= threadBottom {
                            let lw = max(12, atlas.measureWidth(text: line, role: .medium, sizePt: ChatVirtualizer.userFontSizePt))
                            selection.registerLine(
                                surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                                rectPt: CGRect(x: CGFloat(textX), y: CGFloat(ly), width: lw, height: 18),
                                role: .medium, sizePt: ChatVirtualizer.userFontSizePt
                            )
                        }
                        ctx.drawLine(
                            line, x: textX, y: ly,
                            role: .medium, sizePt: ChatVirtualizer.userFontSizePt,
                            color: isError ? pal.badRose : pal.textPrimary,
                            opacity: splitChatAlpha, clipPx: threadClipPx
                        )
                        ly += ChatVirtualizer.bodyLineHeightPt
                    }
                }

            case .activityGroup(let groupId, let summaryTitle, let items, let isExpanded, let hasError):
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
                let chevronStr = isExpanded ? "⌄" : "›"
                ctx.drawLine(
                    chevronStr, x: min(cx + cw - 28, titleX + summaryW + 6), y: curY + 4.5,
                    role: .medium, sizePt: 11.5,
                    color: pal.textMuted, opacity: headerAlpha * 0.78, clipPx: threadClipPx
                )
                if splitChatAlpha > 0.5 && curY + 24 >= threadTop && curY <= threadBottom {
                    let hitW = min(cw - 40, (titleX - (cx + 20)) + summaryW + 28)
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(cx + 18), y: CGFloat(curY), width: CGFloat(max(80, hitW)), height: 24),
                        action: .toggleActivityGroup(groupId)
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
                                    action: .toggleToolExpand(item.id)
                                ))
                            }
                        }
                        rowY += ChatVirtualizer.activityItemRowHeightPt

                        if item.isExpanded && !item.outputLines.isEmpty {
                            let drawerH = Float(item.outputLines.count) * ChatVirtualizer.activityOutputLineHeightPt + 14.0
                            let drawerBg = mixColor(SIMD4<Float>(1, 1, 1, 0.042), SIMD4<Float>(0.07, 0.07, 0.08, 0.045), light)
                            ctx.addSolidRect(
                                x: cx + 38, y: rowY + 2, w: max(48, cw - 58), h: drawerH,
                                radius: 8, fill: drawerBg, border: .zero, borderWidth: 0,
                                opacity: splitChatAlpha, clipPx: threadClipPx
                            )
                            let outRole: FontRole = item.entryKind == "thinking" ? .regular : .mono
                            var ly = rowY + 9
                            for (lineIdx, outLine) in item.outputLines.enumerated() {
                                if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                                    let outAlpha = splitChatAlpha * threadEdgeFade(yMid: ly + 7)
                                    if outAlpha > 0.4 && ly + 15 >= threadTop && ly <= threadBottom {
                                        let lw = max(12, atlas.measureWidth(text: outLine, role: outRole, sizePt: 10.5))
                                        selection.registerLine(
                                            surface: "chat", blockId: "\(item.id)-out", lineOrdinal: lineIdx, text: outLine,
                                            rectPt: CGRect(x: CGFloat(cx + 46), y: CGFloat(ly), width: lw, height: 14),
                                            role: outRole, sizePt: 10.5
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
                    ctx.hitRegions.append(HitRegion(rectPt: CGRect(x: CGFloat(cx + 20), y: CGFloat(curY), width: CGFloat(min(cw - 40, tw + 26)), height: 24), action: .toggleToolExpand(blk.entryId)))
                }
                if isExpanded && !outputLines.isEmpty {
                    let drawerY = curY + 26
                    let drawerH = max(24, h - 26)
                    let drawerBg = mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)
                    ctx.addSolidRect(x: cx + 24, y: drawerY, w: cw - 48, h: drawerH, radius: 8, fill: drawerBg, border: .zero, borderWidth: 0, opacity: splitChatAlpha, clipPx: threadClipPx)
                    var ly = drawerY + 7
                    for outLine in outputLines {
                        ctx.drawLine(outLine, x: cx + 34, y: ly, role: .mono, sizePt: 10.5, color: pal.textSecondary, opacity: splitChatAlpha * 0.92, clipPx: threadClipPx)
                        ly += 15.0
                    }
                }

            case .heading(let lvl, let lines):
                let sz = ChatVirtualizer.headingFontSizePt(level: lvl)
                let lh = Float(sz + 6)
                var ly = curY + 4
                for (lineIdx, line) in lines.enumerated() {
                    if splitChatAlpha > 0.5 && ly + lh >= threadTop && ly <= threadBottom {
                        let lw = max(12, atlas.measureWidth(text: line, role: .semibold, sizePt: sz))
                        selection.registerLine(
                            surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                            rectPt: CGRect(x: CGFloat(cx + 22), y: CGFloat(ly), width: lw, height: CGFloat(lh - 2)),
                            role: .semibold, sizePt: sz
                        )
                    }
                    ctx.drawLine(line, x: cx + 22, y: ly, role: .semibold, sizePt: sz, color: pal.textPrimary, opacity: splitChatAlpha, clipPx: threadClipPx)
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

            case .codeBlock(let lang, let lines, let fullCode, let highlighted):
                let codeBg = mixColor(SIMD4<Float>(1, 1, 1, 0.048), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)
                ctx.addSolidRect(
                    x: cx + 20, y: curY, w: cw - 40, h: h,
                    radius: 12, fill: codeBg, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                // Clean lowercase language label (honors Anti-Slop Ban #1: no ALL-CAPS tracked labels)
                ctx.drawLine(lang.lowercased(), x: cx + 31, y: curY + 6, role: .monoMedium, sizePt: 10.0, color: pal.textMuted, opacity: splitChatAlpha * 0.85, clipPx: threadClipPx)

                let copyW: Float = 42
                let copyH: Float = 17
                let copyX = cx + cw - 20 - copyW - 8
                let copyY = curY + 4
                ctx.addSolidRect(
                    x: copyX, y: copyY, w: copyW, h: copyH,
                    radius: 8.5, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha * 0.90, clipPx: threadClipPx
                )
                ctx.drawLine("Copy", x: copyX + 9, y: copyY + 2.5, role: .medium, sizePt: 9.5, color: pal.textSecondary, opacity: splitChatAlpha, clipPx: threadClipPx)
                if splitChatAlpha > 0.5 && copyY + copyH >= threadTop && copyY <= threadBottom {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(copyX), y: CGFloat(copyY), width: CGFloat(copyW), height: CGFloat(copyH)),
                        action: .copyText(fullCode)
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
                            ctx.drawLine(
                                span.text,
                                x: spanX, y: ly,
                                role: .mono, sizePt: ChatVirtualizer.codeFontSizePt,
                                color: col, opacity: splitChatAlpha * 0.95,
                                clipPx: codeTextClipPx
                            )
                            spanX += Float(atlas.measureWidth(text: span.text, role: .mono, sizePt: ChatVirtualizer.codeFontSizePt))
                        }
                    }
                    ly += ChatVirtualizer.codeLineHeightPt
                }

            case .notice(let text, let isError):
                let noticeBg = isError
                    ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.14)
                    : mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.07, 0.07, 0.08, 0.045), light)
                ctx.addSolidRect(
                    x: cx + 22, y: curY + 2, w: cw - 44, h: max(22, h - 4),
                    radius: 10, fill: noticeBg, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                let nLines = atlas.wrapLines(text: text, role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt, maxWidthPt: max(40, textMaxW - 24), maxLines: 6)
                var ly = curY + 7
                for (lineIdx, nLine) in nLines.enumerated() {
                    if splitChatAlpha > 0.5 && ly + 16 >= threadTop && ly <= threadBottom {
                        let lw = max(12, atlas.measureWidth(text: nLine, role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt))
                        selection.registerLine(
                            surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: nLine,
                            rectPt: CGRect(x: CGFloat(cx + 32), y: CGFloat(ly), width: lw, height: 15),
                            role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt
                        )
                    }
                    ctx.drawLine(
                        nLine, x: cx + 32, y: ly,
                        role: .medium, sizePt: ChatVirtualizer.noticeFontSizePt,
                        color: isError ? pal.badRose : pal.textMuted,
                        opacity: splitChatAlpha * 0.95, clipPx: threadClipPx
                    )
                    ly += 16.0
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

                    let copyStr = "Copy"
                    let copyW = Float(atlas.measureWidth(text: copyStr, role: .medium, sizePt: 10.5))
                    ctx.drawLine(
                        copyStr, x: fx, y: fy,
                        role: .medium, sizePt: 10.5,
                        color: pal.textMuted, opacity: footAlpha * 0.78, clipPx: threadClipPx
                    )
                    if splitChatAlpha > 0.5 && curY + 20 >= threadTop && curY <= threadBottom {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(fx - 4), y: CGFloat(curY), width: CGFloat(copyW + 8), height: 20),
                            action: .copyText(fullMarkdown)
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

            case .liveStatus(let label, let turnStartedAt, let thoughtLines, let isThoughtExpanded, let hasThoughtPreview):
                let statusAlpha = splitChatAlpha * threadEdgeFade(yMid: curY + 13)
                let pulse = 0.42 + 0.50 * Float(0.5 + 0.5 * sin(state.elapsedTime * 4.2))
                let dotCol = mixColor(SIMD4<Float>(0.92, 0.93, 0.96, 1.0), SIMD4<Float>(0.18, 0.19, 0.22, 1.0), light)
                ctx.addSolidRect(
                    x: cx + 22, y: curY + 10, w: 5.5, h: 5.5,
                    radius: 2.75, fill: dotCol,
                    opacity: statusAlpha * pulse, clipPx: threadClipPx
                )

                // Optional tabular elapsed seconds on the right
                var maxLabelRight = cx + cw - 24
                if let startedMs = turnStartedAt, startedMs > 0 {
                    let elapsedSec = max(0, Int((Date().timeIntervalSince1970 * 1000.0 - startedMs) / 1000.0))
                    let secStr = "\(elapsedSec)s"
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
                            action: .toggleLiveThoughtPreview
                        ))
                    }
                }

                if isThoughtExpanded && !thoughtLines.isEmpty {
                    let boxY = curY + 28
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

        return (threadClipPx, computedMaxScrollY, resolvedVisible.anchoredScrollY.map(Double.init))
    }
}
