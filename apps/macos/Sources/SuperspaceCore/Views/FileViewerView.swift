import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas pure-Metal syntax-highlighted File Viewer (`.fileViewer` companion slot).
/// Enforces Quiet Obsidian Sci-Fi & Light Opal parity:
/// - 100% borderless controls (`borderWidth: 0`), zero ALL-CAPS labels, zero decorative keycaps.
/// - Content-hugging `ContentBlurLayer` optical halo in Split Mode.
/// - Strictly read-only: binary/image/PDF/media kinds render calm metadata summaries; HTML/SVG/code
///   render strictly as plain syntax-highlighted text lines and NEVER execute untrusted HTML.
/// - `Ask agent` drafts a bounded fenced Markdown excerpt (`<= 80` lines, `<= 4,000` chars) into
///   `state.composerEditor` and NEVER auto-sends.
public enum FileViewerView {
    public static let maxAskAgentLines: Int = 80
    public static let maxAskAgentChars: Int = 4_000
    public static let lineHeightPt: Float = 18.0
    public static let headerHeightPt: Float = 44.0

    /// Computes the 1-based inclusive visible line range `[start, end]` for the current scroll offset
    /// and viewport height, clamped to `<= maxAskAgentLines`.
    public static func visibleLineRange(
        totalLines: Int,
        scrollY: Float,
        viewportHeight: Float
    ) -> (start: Int, end: Int) {
        guard totalLines > 0 else { return (1, 1) }
        let clampedScroll = max(0, scrollY)
        let firstIdx = max(0, min(totalLines - 1, Int(floor(clampedScroll / lineHeightPt))))
        let visibleCount = max(1, Int(ceil(max(lineHeightPt, viewportHeight) / lineHeightPt)))
        let cappedCount = min(maxAskAgentLines, visibleCount)
        let lastIdx = min(totalLines - 1, firstIdx + cappedCount - 1)
        return (firstIdx + 1, lastIdx + 1)
    }

    /// Formats a clean fenced Markdown excerpt for 1-click `Ask agent` on the currently visible file lines.
    /// Strictly bounded to `<= 80` TOTAL lines (including Markdown header, fences, and any truncation marker)
    /// and `<= 4,000` total characters, carrying `path:Lstart-Lend`.
    public static func formatAskAgentExcerpt(
        filePath: String,
        language: String,
        lines: [String],
        startLine: Int,
        endLine: Int
    ) -> String {
        guard !lines.isEmpty else {
            let fallback = "In `\(filePath)`:"
            return fallback.count <= maxAskAgentChars ? fallback : String(fallback.prefix(maxAskAgentChars))
        }

        // Reserve 3 envelope lines (`In \`path\`:`, opening fence, closing fence) inside the 80-line ceiling.
        let maxSourceLines = max(1, maxAskAgentLines - 3)
        let clampedStart = max(1, min(startLine, lines.count))
        let requestedEnd = max(clampedStart, min(endLine, lines.count))
        let cappedEnd = min(requestedEnd, clampedStart + maxSourceLines - 1)
        let slice = Array(lines[(clampedStart - 1)...(cappedEnd - 1)])

        let cleanLang = sanitizeFenceLanguage(language)
        let rangeTag = clampedStart == cappedEnd
            ? "\(filePath):L\(clampedStart)"
            : "\(filePath):L\(clampedStart)-L\(cappedEnd)"
        let prefix = "In `\(rangeTag)`:\n```\(cleanLang)\n"
        let suffix = "\n```"
        let body = slice.joined(separator: "\n")
        let full = prefix + body + suffix
        if full.count <= maxAskAgentChars {
            return full
        }

        // Character-bounded truncation: also reserve 1 line for `… (truncated)` so total lines stay <= maxAskAgentLines.
        let truncationMarker = "\n… (truncated)"
        let maxTruncatedSourceLines = max(1, maxAskAgentLines - 4)
        let truncatedSlice = Array(slice.prefix(maxTruncatedSourceLines))
        let budget = max(0, maxAskAgentChars - prefix.count - suffix.count)
        if budget <= truncationMarker.count {
            let trimmedPrefix = String(prefix.prefix(max(0, maxAskAgentChars - suffix.count)))
            return String((trimmedPrefix + suffix).prefix(maxAskAgentChars))
        }

        let bodyBudget = budget - truncationMarker.count
        var acc = ""
        for (idx, line) in truncatedSlice.enumerated() {
            let piece = (idx == 0 ? "" : "\n") + line
            if acc.count + piece.count <= bodyBudget {
                acc += piece
            } else {
                let remaining = bodyBudget - acc.count
                if remaining > 1 {
                    acc += String(piece.prefix(remaining))
                }
                break
            }
        }
        let result = prefix + acc + truncationMarker + suffix
        return result.count <= maxAskAgentChars ? result : String(result.prefix(maxAskAgentChars))
    }

    private static func sanitizeFenceLanguage(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowed = trimmed.filter { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-" || ch == "+")
        }
        return allowed.isEmpty ? "text" : allowed
    }

    public static func formatByteSize(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KiB", kb) }
        let mb = kb / 1024.0
        return String(format: "%.1f MiB", mb)
    }

    public static func formatKindLabel(_ kind: String) -> String {
        switch kind.lowercased() {
        case "image": return "Image"
        case "pdf": return "PDF document"
        case "video": return "Video"
        case "audio": return "Audio"
        case "html": return "HTML source"
        case "svg": return "SVG source"
        case "mermaid": return "Mermaid diagram"
        case "code": return "Source file"
        default: return "Binary file"
        }
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        safeTopInset: Float = 0,
        alpha: Float
    ) -> Double {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let selection = ctx.selection
        let scale = ctx.scale

        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)
        let clipPx = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        // Open-canvas rule: zero permanent box/divider in split mode; subtle obsidian/opal wash in fullscreen.
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.86
            let washBg = mixColor(SIMD4<Float>(0.032, 0.033, 0.036, 1.0), SIMD4<Float>(0.968, 0.968, 0.972, 1.0), pal.light)
            ctx.addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha)
        }

        let topPad: Float = (isFullscreenSlot && expClamped > 0.4) ? (14 + safeTopInset) : 8
        let innerX = ax + 14
        let innerW = max(120, aw - 28)
        let headerY = ay + topPad

        let subtleChipFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.062),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.056),
            pal.light
        )
        let activeChipFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.115),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.095),
            pal.light
        )

        func appendClippedHit(_ rect: CGRect, in bounds: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button) {
            guard alpha > 0.5 else { return }
            let clipped = rect.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }

        // ContentBlurLayer hugging drawn content height (adjusted below once layout is measured)
        var blurInstanceIndex: Int? = nil
        if !(isFullscreenSlot && expClamped > 0.55) {
            let blurOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
            let initH = max(64, ah - topPad - 12)
            if blurOpacity > 0.01 && (innerW + 8) > 4 && initH > 4 {
                blurInstanceIndex = ctx.layerUI[ctx.activeLayer.rawValue].count
                ctx.addContentBlur(
                    x: innerX - 4, y: headerY - 4, w: innerW + 8, h: initH,
                    radius: 16, falloff: 28, opacity: blurOpacity
                )
            }
        }

        let preview = state.filePreview
        let displayPath = preview?.path ?? state.filePreviewLoadingPath ?? ""
        if !displayPath.isEmpty {
            ctx.addAXStaticText(
                id: "fileviewer:path",
                region: .slot,
                text: displayPath,
                rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(headerY), width: CGFloat(max(40, innerW - 96)), height: 22),
                isHeading: true
            )
        }
        let bodyTop = headerY + headerHeightPt
        let hasReviewPins = !state.currentReviewPins.isEmpty && ah > 140
        let trayH: Float = 34
        let trayReserve: Float = hasReviewPins ? (trayH + 10) : 0
        let rawBodyH = max(0, (ay + ah) - bodyTop - 6 - trayReserve)
        let bodyRect = CGRect(x: CGFloat(ax), y: CGFloat(bodyTop), width: CGFloat(max(0, aw)), height: CGFloat(rawBodyH)).intersection(rectPt)

        // --- Header: Close (`×`), Ask agent, Copy path (right-to-left) + Path & whisper subtitle (left) ---
        var rightX = innerX + innerW

        // 1. Borderless circular `×` close button
        let closeSz: Float = 22
        let closeX = rightX - closeSz
        let closeY = headerY + 2
        let closeRect = CGRect(x: CGFloat(closeX), y: CGFloat(closeY), width: CGFloat(closeSz), height: CGFloat(closeSz))
        ctx.addSolidRect(
            x: closeX, y: closeY, w: closeSz, h: closeSz, radius: closeSz * 0.5,
            fill: subtleChipFill, border: .zero, borderWidth: 0,
            opacity: alpha, clipPx: clipPx
        )
        let xGlyphW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 13.5))
        ctx.drawLine(
            "×",
            x: closeX + (closeSz - xGlyphW) * 0.5,
            y: closeY + 2.5,
            role: .medium, sizePt: 13.5,
            color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx
        )
        appendClippedHit(closeRect, in: rectPt, action: .closeFileViewer, label: "Close file viewer")
        rightX = closeX - 6

        // 2. Borderless `Ask agent` pill (strictly when inline text lines exist)
        let hasReadableLines = (preview != nil && preview!.error == nil && preview!.isInlineTextKind && !preview!.lines.isEmpty)
        if hasReadableLines, let preview {
            let visRange = Self.visibleLineRange(
                totalLines: preview.lines.count,
                scrollY: Float(state.fileViewerScrollY),
                viewportHeight: max(lineHeightPt, Float(bodyRect.isNull ? 320 : bodyRect.height))
            )
            let askLabel = "Ask agent"
            let askW = Float(atlas.measureWidth(text: askLabel, role: .medium, sizePt: 10.8)) + 16
            if rightX - askW > innerX + 70 {
                let askX = rightX - askW
                let askY = headerY + 2
                let askRect = CGRect(x: CGFloat(askX), y: CGFloat(askY), width: CGFloat(askW), height: 22)
                ctx.addSolidRect(
                    x: askX, y: askY, w: askW, h: 22, radius: 11,
                    fill: activeChipFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(
                    askLabel,
                    x: askX + 8, y: askY + 4.2,
                    role: .medium, sizePt: 10.8,
                    color: pal.textPrimary, opacity: alpha * 0.95, clipPx: clipPx
                )
                appendClippedHit(
                    askRect,
                    in: rectPt,
                    action: .askAgentFileViewer(startLine: visRange.start, endLine: visRange.end),
                    label: "Ask agent about visible lines \(visRange.start) to \(visRange.end)"
                )
                rightX = askX - 6
            }
        }

        // 3. Borderless `Copy path` pill (switches quietly to `Copied` while active)
        if !displayPath.isEmpty {
            let badgeId = "file-path:\(displayPath)"
            let isCopied = (state.copiedBadgeId == badgeId && state.elapsedTime < state.copiedBadgeExpiry)
            let copyLabel = isCopied ? "Copied" : "Copy path"
            let copyW = Float(atlas.measureWidth(text: copyLabel, role: .medium, sizePt: 10.8)) + 16
            if rightX - copyW > innerX + 60 {
                let copyX = rightX - copyW
                let copyY = headerY + 2
                let copyRect = CGRect(x: CGFloat(copyX), y: CGFloat(copyY), width: CGFloat(copyW), height: 22)
                ctx.addSolidRect(
                    x: copyX, y: copyY, w: copyW, h: 22, radius: 11,
                    fill: isCopied ? activeChipFill : subtleChipFill,
                    border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(
                    copyLabel,
                    x: copyX + 8, y: copyY + 4.2,
                    role: .medium, sizePt: 10.8,
                    color: isCopied ? pal.textPrimary : pal.textSecondary,
                    opacity: alpha * 0.94, clipPx: clipPx
                )
                appendClippedHit(
                    copyRect,
                    in: rectPt,
                    action: .copyTextWithBadge(text: displayPath, badgeId: badgeId),
                    label: "Copy file path"
                )
                rightX = copyX - 10
            }
        }

        // 4. Header left: path + quiet whisper line count / truncation metadata
        let titleMaxW = CGFloat(max(44, rightX - innerX))
        let headerTitle = displayPath.isEmpty ? "File" : displayPath
        ctx.drawLine(
            atlas.truncateSingleLine(text: headerTitle, role: .monoMedium, sizePt: 11.8, maxWidthPt: titleMaxW),
            x: innerX, y: headerY + 4,
            role: .monoMedium, sizePt: 11.8,
            color: pal.textPrimary, opacity: alpha * 0.96, clipPx: clipPx
        )

        let subtitleText: String = {
            if let p = preview {
                if p.error != nil {
                    return "Unable to open file"
                }
                if p.isInlineTextKind {
                    let countLabel = p.lines.count == 1 ? "1 line" : "\(p.lines.count) lines"
                    var parts: [String] = [countLabel, p.language]
                    if p.truncated {
                        parts.append("truncated at \(Self.formatByteSize(p.size))")
                    } else if p.size > 0 {
                        parts.append(Self.formatByteSize(p.size))
                    }
                    return parts.joined(separator: " · ")
                }
                return "\(Self.formatKindLabel(p.kind)) · \(p.mime) · \(Self.formatByteSize(p.size))"
            }
            if state.filePreviewLoadingPath != nil {
                return "Loading file…"
            }
            return "Workspace file reader"
        }()
        ctx.drawLine(
            atlas.truncateSingleLine(text: subtitleText, role: .regular, sizePt: 10.8, maxWidthPt: CGFloat(innerW)),
            x: innerX, y: headerY + 23,
            role: .regular, sizePt: 10.8,
            color: pal.textMuted, opacity: alpha * 0.86, clipPx: clipPx
        )

        // Quiet whisper hairline below header
        ctx.addSolidRect(
            x: innerX, y: bodyTop - 4, w: innerW, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: clipPx
        )

        if hasReviewPins {
            UIPrimitives.drawReviewPinTray(
                ctx: ctx,
                state: state,
                x: innerX,
                y: ay + ah - trayH - 6,
                w: innerW,
                h: trayH,
                bounds: rectPt,
                alpha: alpha,
                clipPx: clipPx
            )
        }

        guard !bodyRect.isNull && bodyRect.width > 12 && bodyRect.height > 8 else {
            return 0
        }
        let bodyH = Float(bodyRect.height)
        let bodyClipPx = SIMD4<Float>(
            Float(bodyRect.minX) * scale,
            Float(bodyRect.minY) * scale,
            Float(bodyRect.width) * scale,
            Float(bodyRect.height) * scale
        )

        func finalizeBlurHeight(_ drawnContentH: Float) {
            if let idx = blurInstanceIndex, idx < ctx.layerUI[ctx.activeLayer.rawValue].count {
                let extra = hasReviewPins ? (trayH + 20) : 16
                let totalH = max(56, min(ah - topPad - 8, headerHeightPt + drawnContentH + extra))
                ctx.layerUI[ctx.activeLayer.rawValue][idx].rect.w = totalH * scale
            }
        }

        // Loading or Empty state
        guard let preview else {
            let msg = (state.filePreviewLoadingPath != nil)
                ? "Loading \(state.filePreviewLoadingPath!)…"
                : "No file open — pick a workspace file to inspect it here."
            let fitted = atlas.truncateSingleLine(text: msg, role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(innerW))
            let msgW = Float(atlas.measureWidth(text: fitted, role: .regular, sizePt: 12.5))
            ctx.drawLine(
                fitted,
                x: innerX + max(0, (innerW - msgW) * 0.5),
                y: bodyTop + max(20, (bodyH - 18) * 0.38),
                role: .regular, sizePt: 12.5,
                color: pal.textMuted, opacity: alpha, clipPx: bodyClipPx
            )
            finalizeBlurHeight(min(bodyH, 96))
            return 0
        }

        // Error state
        if let err = preview.error {
            let errLines = atlas.wrapLines(text: err, role: .regular, sizePt: 12.5, maxWidthPt: CGFloat(innerW - 24), maxLines: 4)
            var ey = bodyTop + 24
            for ln in errLines {
                ctx.drawLine(ln, x: innerX, y: ey, role: .regular, sizePt: 12.5, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: bodyClipPx)
                ey += 18
            }
            finalizeBlurHeight(ey - bodyTop + 12)
            return 0
        }

        // Binary / Image / PDF / Media read-only metadata summary (never renders or executes untrusted active payloads)
        if !preview.isInlineTextKind {
            let cardW = min(innerW, 460)
            let cardH: Float = 132
            let cardX = innerX
            let cardY = bodyTop + 12
            UIPrimitives.drawSettingsGroup(
                ctx: ctx,
                x: cardX, y: cardY, w: cardW, h: cardH,
                radius: 12, opacity: alpha, clipPx: bodyClipPx
            )
            let rows: [(String, String)] = [
                ("Kind", Self.formatKindLabel(preview.kind)),
                ("Format", preview.mime),
                ("Size", Self.formatByteSize(preview.size)),
                ("Mode", "Read-only metadata preview")
            ]
            var ry = cardY + 12
            for (idx, row) in rows.enumerated() {
                if idx > 0 {
                    UIPrimitives.drawSettingsRowDivider(
                        ctx: ctx, x: cardX, y: ry - 5, w: cardW,
                        insetX: 14, opacity: alpha, clipPx: bodyClipPx
                    )
                }
                ctx.drawLine(
                    row.0,
                    x: cardX + 14, y: ry,
                    role: .medium, sizePt: 11.8,
                    color: pal.textMuted, opacity: alpha * 0.9, clipPx: bodyClipPx
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(text: row.1, role: .regular, sizePt: 11.8, maxWidthPt: CGFloat(max(60, cardW - 110))),
                    x: cardX + 96, y: ry,
                    role: .regular, sizePt: 11.8,
                    color: pal.textPrimary, opacity: alpha * 0.95, clipPx: bodyClipPx
                )
                ry += 28
            }
            finalizeBlurHeight(cardH + 24)
            return 0
        }

        // Empty text file
        if preview.lines.isEmpty {
            let emptyLabel = "Empty file"
            ctx.drawLine(
                emptyLabel,
                x: innerX, y: bodyTop + 18,
                role: .regular, sizePt: 12.2,
                color: pal.textMuted, opacity: alpha * 0.88, clipPx: bodyClipPx
            )
            finalizeBlurHeight(48)
            return 0
        }

        // Syntax-highlighted virtualized code / source lines
        let lineCount = preview.lines.count
        let digits = max(3, String(lineCount).count)
        let gutterW: Float = max(36.0, Float(digits) * 7.6 + 14.0)
        let codeX = innerX + gutterW + 10.0
        let codeMaxW = max(60.0, innerW - gutterW - 14.0)
        let lineH = lineHeightPt

        var scrollVP = ScrollViewport(contentHeight: 0, viewportHeight: bodyH, scrollOffset: Float(state.fileViewerScrollY))
        var contentCursor: Float = 4.0

        for idx in 0..<lineCount {
            if scrollVP.isVisible(y: contentCursor, height: lineH) {
                let drawY = bodyTop + contentCursor - scrollVP.scrollOffset
                let lineNumber = idx + 1
                let rawLine = preview.lines[idx]
                let gutterRect = CGRect(x: CGFloat(innerX), y: CGFloat(drawY), width: CGFloat(gutterW), height: CGFloat(lineH))
                let clippedGutterRect = gutterRect.intersection(bodyRect)
                let isPinned = state.isReviewLinePinned(source: .file, path: preview.path, lineSide: "L", lineNumber: lineNumber)
                let isJumpHighlight = (state.fileViewerHighlightPath == preview.path && state.fileViewerHighlightLine == lineNumber)
                let isGutterHovered = !clippedGutterRect.isNull
                    && (state.hoverPointPt.map { clippedGutterRect.contains($0) } ?? false)

                if isJumpHighlight && !isPinned {
                    let jumpTint = mixColor(SIMD4<Float>(1.0, 1.0, 1.0, 0.068), SIMD4<Float>(0.08, 0.08, 0.10, 0.058), pal.light)
                    ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: jumpTint, opacity: alpha, clipPx: bodyClipPx)
                    ctx.addSolidRect(x: innerX, y: drawY + 2, w: 2.0, h: lineH - 4, radius: 1.0, fill: pal.textSecondary, opacity: alpha * 0.72, clipPx: bodyClipPx)
                }
                if isPinned {
                    let pinRowTint = mixColor(SIMD4<Float>(0.36, 0.64, 0.96, 0.085), SIMD4<Float>(0.16, 0.44, 0.86, 0.075), pal.light)
                    ctx.addSolidRect(x: innerX, y: drawY, w: innerW, h: lineH, radius: 0, fill: pinRowTint, opacity: alpha, clipPx: bodyClipPx)
                    ctx.addSolidRect(x: innerX, y: drawY + 2, w: 2.5, h: lineH - 4, radius: 1.25, fill: pal.accentBlue, opacity: alpha * 0.92, clipPx: bodyClipPx)
                } else if isGutterHovered {
                    ctx.addSolidRect(x: innerX, y: drawY, w: gutterW, h: lineH, radius: 3, fill: subtleChipFill, opacity: alpha, clipPx: bodyClipPx)
                }

                let lineNoStr = "\(lineNumber)"
                let lineNoW = Float(atlas.measureWidth(text: lineNoStr, role: .mono, sizePt: 10.5))
                ctx.drawLine(
                    lineNoStr,
                    x: innerX + max(4, gutterW - 8 - lineNoW),
                    y: drawY + 2.0,
                    role: .mono, sizePt: 10.5,
                    color: isPinned ? pal.accentBlue : pal.textMuted,
                    opacity: alpha * (isPinned ? 0.96 : 0.72),
                    clipPx: bodyClipPx
                )
                ctx.addSolidRect(
                    x: innerX + gutterW, y: drawY, w: 0.5, h: lineH,
                    radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.75, clipPx: bodyClipPx
                )

                if let pinSid = state.activeReviewPinSessionKey {
                    let safeAXPath = ReviewPinModel.sanitizeInline(preview.path, maxChars: 120)
                    appendClippedHit(
                        gutterRect,
                        in: bodyRect,
                        action: .toggleReviewLinePin(
                            sessionId: pinSid,
                            source: .file,
                            path: preview.path,
                            lineSide: "L",
                            lineNumber: lineNumber,
                            snippet: rawLine
                        ),
                        label: isPinned
                            ? "Unpin \(safeAXPath) line \(lineNumber)"
                            : "Pin \(safeAXPath) line \(lineNumber) for review",
                        semantics: .switchToggle(isOn: isPinned)
                    )
                }

                let expandedLine = rawLine.replacingOccurrences(of: "\t", with: "    ")
                let leadingSpaceCount = expandedLine.prefix(while: { $0 == " " }).count
                let indentStr = leadingSpaceCount > 0 ? String(repeating: " ", count: leadingSpaceCount) : ""
                let indentW = leadingSpaceCount > 0
                    ? Float(atlas.measureWidth(text: indentStr, role: .mono, sizePt: 11.5))
                    : 0.0
                let tailText = leadingSpaceCount > 0 ? String(expandedLine.dropFirst(leadingSpaceCount)) : expandedLine
                let remainingW = max(24.0, codeMaxW - indentW)
                let visibleTail = atlas.truncateSingleLine(
                    text: tailText,
                    role: .mono, sizePt: 11.5,
                    maxWidthPt: CGFloat(remainingW)
                )
                let visibleCode = indentStr + visibleTail

                if alpha > 0.5 && drawY + lineH >= bodyTop && drawY <= bodyTop + bodyH {
                    let measuredW = max(12, atlas.measureWidth(text: visibleCode, role: .mono, sizePt: 11.5))
                    selection.registerLine(
                        surface: "file",
                        blockId: preview.path,
                        lineOrdinal: idx,
                        text: visibleCode,
                        rectPt: CGRect(x: CGFloat(codeX), y: CGFloat(drawY + 1), width: measuredW, height: CGFloat(lineH - 2)),
                        role: .mono,
                        sizePt: 11.5
                    )
                }

                ctx.drawSyntaxHighlightedLine(
                    visibleCode,
                    fileExtension: preview.language,
                    x: codeX, y: drawY + 1.5,
                    sizePt: 11.5,
                    opacity: alpha * 0.96,
                    clipPx: bodyClipPx
                )
            }
            contentCursor += lineH
        }

        if preview.truncated {
            if scrollVP.isVisible(y: contentCursor + 6, height: 22) {
                let drawY = bodyTop + contentCursor + 6 - scrollVP.scrollOffset
                ctx.drawLine(
                    "Preview truncated at 512 KiB limit",
                    x: innerX, y: drawY,
                    role: .regular, sizePt: 11.2,
                    color: pal.textMuted, opacity: alpha * 0.85, clipPx: bodyClipPx
                )
            }
            contentCursor += 30
        }

        let visibleDrawnH = max(48, min(bodyH, contentCursor - scrollVP.scrollOffset))
        finalizeBlurHeight(visibleDrawnH)

        scrollVP.contentHeight = contentCursor + 28
        if scrollVP.maxOffset > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.fileViewerScrollActivityTime) * alpha
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: ax,
                viewportY: bodyTop,
                viewportW: aw,
                viewportH: bodyH,
                maxScroll: scrollVP.maxOffset,
                scrollFraction: scrollVP.scrollOffset / max(1, scrollVP.maxOffset),
                activityAlpha: sbAlpha,
                clipPx: bodyClipPx
            )
        }
        return Double(scrollVP.maxOffset)
    }
}
