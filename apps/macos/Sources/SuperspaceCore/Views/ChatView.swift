import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Markdown Chat Thread view backed by O(log N) `ChatVirtualizer`,
/// rich inline Markdown, syntax-highlighted code cards with `Copy`, and clickable expandable tool pills.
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
        ctx.addContentBlur(
            x: cx + 14, y: 6 + topInset + driftY * 0.25, w: max(40, cw - 28), h: 34,
            radius: 12, falloff: 28, opacity: splitChatAlpha
        )

        // Whisper-quiet 120Hz spring-tracked floating resize handle along the open Chat/Companion track.
        // Completely invisible at rest (`0.0`); smoothly fades in & glides to the pointer on hover/drag.
        let trackX = chatX + chatW + 1.5
        if splitChatAlpha > 0.25 {
            let isDragging = (state.activeResizeDivider == "chat")
            let focus = Float(max(0.0, min(1.0, state.chatHandleFocusSpring.position)))
            let baseAlpha: Float = isDragging ? 0.68 : (focus * 0.44)
            if baseAlpha > 0.008 {
                let handleW: Float = 3.0 + focus * 0.8
                let handleH: Float = 28.0 + focus * 18.0
                let centerY = Float(max(72.0, min(Double(max(144.0, windowH - 72)), state.chatHandleYSpring.position)))
                let handleCol = mixColor(SIMD4<Float>(1, 1, 1, baseAlpha), SIMD4<Float>(0.08, 0.14, 0.26, baseAlpha), light)
                ctx.addSolidRect(
                    x: trackX - handleW * 0.5, y: centerY - handleH * 0.5,
                    w: handleW, h: handleH,
                    radius: handleW * 0.5, fill: handleCol, opacity: splitChatAlpha
                )
            }
        }
        if splitChatAlpha > 0.5 {
            ctx.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(trackX - 5), y: 46, width: 10, height: CGFloat(max(60, windowH - 60))),
                action: .startResizeDivider("chat")
            ))
        }

        // Chat header right-side controls: Archive, Stop (when working), Permission Mode pill
        var headerRightX = cx + cw - 14
        let headerY = 11 + topInset + driftY * 0.25

        // Archive pill (quiet borderless soft frosted fill)
        let archW: Float = 54
        let archRect = CGRect(x: CGFloat(headerRightX - archW), y: CGFloat(headerY), width: CGFloat(archW), height: 22)
        ctx.addSolidRect(
            x: Float(archRect.minX), y: Float(archRect.minY), w: archW, h: 22,
            radius: 11, fill: pal.activePillFill, border: .zero, borderWidth: 0,
            opacity: splitChatAlpha * 0.85
        )
        ctx.drawLine(
            "Archive",
            x: Float(archRect.minX) + 8, y: Float(archRect.minY) + 4.5,
            role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: splitChatAlpha
        )
        if splitChatAlpha > 0.5 {
            ctx.hitRegions.append(HitRegion(rectPt: archRect, action: .archiveActiveSession))
        }
        headerRightX -= (archW + 5)

        // Stop pill when working (subtle red border to highlight active interrupt)
        if state.livePhase == "working" {
            let stopW: Float = 44
            let stopRect = CGRect(x: CGFloat(headerRightX - stopW), y: CGFloat(headerY), width: CGFloat(stopW), height: 22)
            ctx.addSolidRect(
                x: Float(stopRect.minX), y: Float(stopRect.minY), w: stopW, h: 22,
                radius: 11, fill: SIMD4<Float>(0.92, 0.30, 0.34, 0.22), border: SIMD4<Float>(0.94, 0.36, 0.40, 0.45), borderWidth: 0.75,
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
            headerRightX -= (stopW + 5)
        }

        // Permission Mode pill (`Ask / Auto / Plan / Super` — quiet borderless frosted fill, subtle amber rim in Super mode)
        let modeLabel = permissionModeLabel(state.activePermissionMode)
        let modeW = Float(atlas.measureWidth(text: modeLabel, role: .medium, sizePt: 10.5)) + 16
        let modeRect = CGRect(x: CGFloat(headerRightX - modeW), y: CGFloat(headerY), width: CGFloat(modeW), height: 22)
        let isSuperMode = (state.activePermissionMode == "super" || state.activePermissionMode == "bypassPermissions")
        let modeTint: SIMD4<Float> = isSuperMode
            ? SIMD4<Float>(0.98, 0.64, 0.14, 0.20)
            : (state.activePermissionMode == "auto" ? SIMD4<Float>(0.34, 0.66, 0.99, 0.16) : pal.activePillFill)
        let modeBorder: SIMD4<Float> = isSuperMode
            ? SIMD4<Float>(0.98, 0.64, 0.14, 0.48)
            : .zero
        let modeTextCol: SIMD4<Float> = isSuperMode ? pal.warnAmber : pal.textSecondary
        ctx.addSolidRect(
            x: Float(modeRect.minX), y: Float(modeRect.minY), w: modeW, h: 22,
            radius: 11, fill: modeTint, border: modeBorder, borderWidth: isSuperMode ? 0.75 : 0,
            opacity: splitChatAlpha * (isSuperMode ? 1.0 : 0.88)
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
            x: cx + 20, y: 13 + topInset + driftY * 0.25,
            role: .semibold, sizePt: 14,
            color: pal.textPrimary, opacity: splitChatAlpha
        )

        let threadTop: Float = 54 + topInset
        let threadBottom: Float = windowH - composerH - 34
        let threadH: Float = max(80, threadBottom - threadTop)
        let threadClipPx = SIMD4<Float>(cx * scale, threadTop * scale, cw * scale, threadH * scale)
        let textMaxW = CGFloat(max(80, cw - 46))

        // True lazy O(visible + log N) virtualized chat layout: only entries intersecting the
        // viewport are materialized on resize or session switch!
        virtualizer.update(
            entries: state.entries,
            livePartialText: state.livePartialText,
            maxWidthPt: textMaxW,
            atlas: atlas,
            expandedToolIds: state.expandedToolIds,
            toolOutputsById: state.toolOutputsById,
            sessionId: state.activeSessionId ?? ""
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

        // ContentBlurLayer hugging ONLY the actual visible chat message blocks (empty chat space stays 100% sharp!)
        // Unclipped horizontally so optical blur dissolves gently across column margins; clipped vertically between header & composer.
        if let firstBlk = visibleBlocks.first, let lastBlk = visibleBlocks.last {
            let firstY = max(threadTop, startY + firstBlk.yOffset - ChatVirtualizer.topPaddingPt)
            let lastBottom = min(threadBottom, startY + lastBlk.yOffset - ChatVirtualizer.topPaddingPt + lastBlk.height)
            if lastBottom > firstY + 8 {
                let blurClipTop: Float = 44 + driftY * 0.25
                let blurClipBottom: Float = max(blurClipTop + 40, windowH - composerH - 24)
                let blurVerticalClipPx = SIMD4<Float>(0, blurClipTop * scale, windowW * scale, (blurClipBottom - blurClipTop) * scale)
                ctx.addContentBlur(
                    x: cx + 16, y: firstY, w: max(40, cw - 32), h: lastBottom - firstY,
                    radius: 16, falloff: 28, opacity: splitChatAlpha, clipPx: blurVerticalClipPx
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

        let inlineCodePillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.085), SIMD4<Float>(0.08, 0.12, 0.22, 0.075), light)
        let inlineCodeTextCol = mixColor(SIMD4<Float>(0.76, 0.89, 1.0, 0.96), SIMD4<Float>(0.10, 0.34, 0.72, 0.96), light)
        let linkUnderlineCol = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.55)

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
                                radius: 5, fill: inlineCodePillFill, border: pal.hairlineColor, borderWidth: 0.5,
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
                            ctx.drawLine(
                                seg.text,
                                x: segX, y: ly,
                                role: .medium, sizePt: ChatVirtualizer.bodyFontSizePt,
                                color: pal.accentBlue, opacity: lineAlpha * 0.96,
                                clipPx: threadClipPx
                            )
                            ctx.addSolidRect(
                                x: segX, y: ly + 15.5, w: seg.widthPt, h: 1.0,
                                radius: 0, fill: linkUnderlineCol,
                                opacity: lineAlpha, clipPx: threadClipPx
                            )
                            if lineAlpha > 0.4 && ly + 18 >= threadTop && ly <= threadBottom {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: CGRect(x: CGFloat(segX), y: CGFloat(ly), width: CGFloat(seg.widthPt), height: 18),
                                    action: .openURL(url)
                                ))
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

            switch blk.kind {
            case .user(let lines):
                let pillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.068), SIMD4<Float>(0.08, 0.12, 0.22, 0.060), light)
                ctx.addSolidRect(
                    x: cx + 20, y: curY, w: cw - 40, h: h,
                    radius: 12, fill: pillFill, border: .zero, borderWidth: 0,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                var ly = curY + 9
                for (lineIdx, line) in lines.enumerated() {
                    if splitChatAlpha > 0.5 && ly + 19 >= threadTop && ly <= threadBottom {
                        let lw = max(12, atlas.measureWidth(text: line, role: .medium, sizePt: ChatVirtualizer.userFontSizePt))
                        selection.registerLine(
                            surface: "chat", blockId: blk.id, lineOrdinal: lineIdx, text: line,
                            rectPt: CGRect(x: CGFloat(cx + 30), y: CGFloat(ly), width: lw, height: 18),
                            role: .medium, sizePt: ChatVirtualizer.userFontSizePt
                        )
                    }
                    ctx.drawLine(line, x: cx + 30, y: ly, role: .medium, sizePt: ChatVirtualizer.userFontSizePt, color: pal.textPrimary, opacity: splitChatAlpha, clipPx: threadClipPx)
                    ly += ChatVirtualizer.bodyLineHeightPt
                }

            case .tool(let lineText, _, let isExpanded, let outputLines):
                let toolFill = isExpanded
                    ? mixColor(SIMD4<Float>(0.34, 0.66, 0.99, 0.18), SIMD4<Float>(0.12, 0.40, 0.88, 0.15), light)
                    : mixColor(SIMD4<Float>(0.34, 0.66, 0.99, 0.11), SIMD4<Float>(0.12, 0.40, 0.88, 0.10), light)
                let toolBorder = isExpanded
                    ? SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.45)
                    : pal.hairlineColor
                let chevron = isExpanded ? "▾" : "▸"
                let tw = min(cw - 44, Float(atlas.measureWidth(text: lineText, role: .mono, sizePt: ChatVirtualizer.toolFontSizePt)) + 40)
                let pillRect = CGRect(x: CGFloat(cx + 22), y: CGFloat(curY + 2), width: CGFloat(tw), height: 24)
                ctx.addSolidRect(
                    x: Float(pillRect.minX), y: Float(pillRect.minY), w: tw, h: 24,
                    radius: 12, fill: toolFill, border: toolBorder, borderWidth: isExpanded ? 0.75 : 0.5,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                ctx.addSolidRect(
                    x: cx + 31, y: curY + 11, w: 6, h: 6,
                    radius: 3, fill: pal.accentBlue,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                ctx.drawLine(lineText, x: cx + 42, y: curY + 7, role: .mono, sizePt: ChatVirtualizer.toolFontSizePt, color: pal.textSecondary, opacity: splitChatAlpha, clipPx: threadClipPx)
                ctx.drawLine(chevron, x: cx + 22 + tw - 14, y: curY + 7, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: splitChatAlpha * 0.9, clipPx: threadClipPx)

                if splitChatAlpha > 0.5 && curY + 26 >= threadTop && curY + 2 <= threadBottom {
                    ctx.hitRegions.append(HitRegion(rectPt: pillRect, action: .toggleToolExpand(blk.entryId)))
                }

                // Expandable sleek monospace output drawer underneath the pill
                if isExpanded && !outputLines.isEmpty {
                    let drawerY = curY + 30
                    let drawerH = max(24, h - 30)
                    let drawerBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.68), SIMD4<Float>(0.07, 0.10, 0.18, 0.06), light)
                    ctx.addSolidRect(
                        x: cx + 24, y: drawerY, w: cw - 48, h: drawerH,
                        radius: 9, fill: drawerBg, border: pal.hairlineColor, borderWidth: 0.6,
                        opacity: splitChatAlpha, clipPx: threadClipPx
                    )
                    var ly = drawerY + 7
                    for (lineIdx, outLine) in outputLines.enumerated() {
                        if ly + 15 >= threadTop - 16 && ly <= threadBottom + 16 {
                            if splitChatAlpha > 0.5 && ly + 15 >= threadTop && ly <= threadBottom {
                                let lw = max(12, atlas.measureWidth(text: outLine, role: .mono, sizePt: 10.5))
                                selection.registerLine(
                                    surface: "chat", blockId: "\(blk.id)-out", lineOrdinal: lineIdx, text: outLine,
                                    rectPt: CGRect(x: CGFloat(cx + 34), y: CGFloat(ly), width: lw, height: 14),
                                    role: .mono, sizePt: 10.5
                                )
                            }
                            ctx.drawLine(
                                outLine, x: cx + 34, y: ly,
                                role: .mono, sizePt: 10.5,
                                color: pal.textSecondary, opacity: splitChatAlpha * 0.92,
                                clipPx: threadClipPx
                            )
                        }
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

            case .bullet(let marker, let lines):
                ctx.drawLine(marker, x: cx + 24, y: curY + 1, role: .semibold, sizePt: ChatVirtualizer.bodyFontSizePt, color: pal.accentBlue, opacity: splitChatAlpha, clipPx: threadClipPx)
                renderRichLines(blockId: blk.id, lines: lines, baseX: cx + 40, startLineY: curY + 1)

            case .codeBlock(let lang, let lines, let fullCode, let highlighted):
                let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.72), SIMD4<Float>(0.07, 0.10, 0.18, 0.065), light)
                ctx.addSolidRect(
                    x: cx + 20, y: curY, w: cw - 40, h: h,
                    radius: 10, fill: codeBg, border: pal.hairlineColor, borderWidth: 0.75,
                    opacity: splitChatAlpha, clipPx: threadClipPx
                )
                ctx.drawLine(lang.uppercased(), x: cx + 31, y: curY + 6, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: splitChatAlpha * 0.85, clipPx: threadClipPx)

                let copyW: Float = 42
                let copyH: Float = 17
                let copyX = cx + cw - 20 - copyW - 8
                let copyY = curY + 4
                ctx.addSolidRect(
                    x: copyX, y: copyY, w: copyW, h: copyH,
                    radius: 8.5, fill: pal.activePillFill, border: pal.hairlineColor, borderWidth: 0.5,
                    opacity: splitChatAlpha * 0.92, clipPx: threadClipPx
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
                    : mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.08, 0.12, 0.22, 0.05), light)
                let noticeBorder = isError
                    ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.40)
                    : pal.hairlineColor
                ctx.addSolidRect(
                    x: cx + 22, y: curY + 2, w: cw - 44, h: max(22, h - 4),
                    radius: 9, fill: noticeBg, border: noticeBorder, borderWidth: 0.6,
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
                    let phFill = mixColor(SIMD4<Float>(1, 1, 1, 0.052), SIMD4<Float>(0.08, 0.12, 0.22, 0.050), light)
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
            }
        }

        return (threadClipPx, computedMaxScrollY, resolvedVisible.anchoredScrollY.map(Double.init))
    }
}
