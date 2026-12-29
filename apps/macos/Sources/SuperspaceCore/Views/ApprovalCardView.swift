import Foundation
import CoreGraphics
import simd

/// Stateless Floating Liquid Glass Approval / Question / Plan Card view (`.skyFront`).
/// Matches Superspace's canonical `web/src/Live.tsx` PermissionCard parity:
/// - Header: warm-amber dot + `Allow <toolName> to <description>?` (or explicit `title`)
/// - Context rows: MCP/Network badges, `Path` (`blockedPath`), `Folder` (`cwd` on shell tools),
///   and `decisionReason` safety warning
/// - Full readable command well (up to 12 lines with overflow indicator)
/// - Calm monochrome primary CTA (crisp white `Allow` in Dark / obsidian in Light; rose `Deny`
///   prominent when `defaultToNo == true`)
/// - Enforces all safety invariants: render-time `expectedRevision` snapshot, `ended` dismiss-only,
///   `defaultToNo`, `suppressAlwaysAllowRule`, and explicit plan-mode buttons.
public enum ApprovalCardView {
    private static func isShellTool(_ toolName: String) -> Bool {
        let lower = toolName.lowercased()
        return lower.hasPrefix("bash") ||
            lower.hasPrefix("shell") ||
            lower.hasPrefix("exec") ||
            lower.hasPrefix("terminal") ||
            lower.hasPrefix("run_command") ||
            lower.hasPrefix("execute")
    }

    public static func formattedHeaderTitle(for req: PendingRequestModel) -> String {
        if let explicit = req.title?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if req.isSandboxHeldDomain {
            if let net = req.networkBadge?.trimmingCharacters(in: .whitespacesAndNewlines), !net.isEmpty {
                let cleaned = net.hasPrefix("Network · ") ? String(net.dropFirst("Network · ".count)) : net
                return "Allow network: \(cleaned)"
            }
            if let desc = req.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                return "Allow network: \(desc)"
            }
            return "Allow network access?"
        }
        if req.kind == "plan" {
            return "Plan Ready for Review"
        }
        if req.kind == "question" {
            return "Question from \(req.toolName)"
        }
        if let rawDesc = req.description?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDesc.isEmpty {
            // Preserve leading acronyms like "MCP ..." while lowercasing ordinary sentence starts ("List ..." -> "list ...")
            let chars = Array(rawDesc)
            let isAcronym = chars.count >= 2 && chars[0].isUppercase && chars[1].isUppercase
            let normalized = isAcronym
                ? rawDesc
                : (rawDesc.prefix(1).lowercased() + rawDesc.dropFirst())
            let trimmed = normalized.hasSuffix("?") ? String(normalized.dropLast()) : normalized
            return "Allow \(req.toolName) to \(trimmed)?"
        }
        return "Allow \(req.toolName)?"
    }

    /// Renders the pending request card above `capsuleRect` and returns the card's top Y coordinate
    /// and full bounding rect in points.
    public static func render(
        ctx: RenderContext,
        req: PendingRequestModel,
        state: WorkspaceState,
        capsuleRect: CGRect,
        windowW: Float
    ) -> (topY: Float, cardRectPt: CGRect) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        ctx.activeLayer = .skyFront

        let isCompactPhone = windowW < 680
        let cardW = isCompactPhone
            ? max(280, min(420, windowW - 24))
            : min(max(Float(capsuleRect.width), 420), windowW - 36)
        let rawX = Float(capsuleRect.midX) - cardW * 0.5
        let cardMargin: Float = isCompactPhone ? 12 : 18
        let cardX = max(cardMargin, min(windowW - cardW - cardMargin, rawX))
        let innerW = cardW - 32

        let headerTitle = formattedHeaderTitle(for: req)
        let headerLines = atlas.wrapLines(
            text: headerTitle,
            role: .semibold,
            sizePt: 13.0,
            maxWidthPt: CGFloat(max(80, innerW - 16)),
            maxLines: 2
        )

        let needsBioBadge = req.requiresBiometric || req.defaultToNo
        let hasBadges = (req.mcpBadge != nil || req.networkBadge != nil || needsBioBadge)
        let blockedPath = req.blockedPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let showBlockedPath = (blockedPath?.isEmpty == false)
        let effectiveCwd = req.inputCwd ?? state.activeSessionCwd
        let showFolderRow = isShellTool(req.toolName) && (effectiveCwd?.isEmpty == false)
        let decisionReason = req.decisionReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reasonLines: [String] = (decisionReason?.isEmpty == false)
            ? atlas.wrapLines(text: decisionReason!, role: .regular, sizePt: 11.5, maxWidthPt: CGFloat(innerW), maxLines: 2)
            : []

        // Show up to 12 full command/input lines (never silently hide 80% of a script behind a 3-line cap!)
        let maxCommandLines = 12
        let rawInputText = req.inputSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let allWrappedInput = rawInputText.isEmpty
            ? []
            : atlas.wrapLines(text: rawInputText, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(max(40, innerW - 20)), maxLines: maxCommandLines + 1)
        let hasTruncatedOverflow = allWrappedInput.count > maxCommandLines
        let detailLines = Array(allWrappedInput.prefix(maxCommandLines))

        let planLines: [String] = (req.kind == "plan")
            ? atlas.wrapLines(text: MarkdownParser.cleanInlineMarkdown(req.plan ?? req.description ?? "Review execution plan."), role: .regular, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 10)
            : []

        // Measure total card height cleanly
        var bodyH: Float = 14 + Float(max(1, headerLines.count)) * 18 + 8
        if req.ended {
            bodyH += 24
        }
        if hasBadges {
            bodyH += 24
        }
        if showBlockedPath {
            bodyH += 24
        }
        if showFolderRow {
            bodyH += 24
        }
        if !reasonLines.isEmpty {
            bodyH += Float(reasonLines.count) * 16 + 6
        }
        if !detailLines.isEmpty && req.kind != "plan" {
            bodyH += Float(detailLines.count) * 16 + (hasTruncatedOverflow ? 16 : 0) + 18 + 10
        }
        if req.kind == "plan" {
            bodyH += Float(max(1, planLines.count)) * 17 + 16
        }
        if req.kind == "question" {
            for q in req.questions.prefix(2) {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 2)
                var rowCount = 1
                var rowX: Float = 0
                for opt in q.options.prefix(4) {
                    let ow = min(innerW, Float(atlas.measureWidth(text: opt.label, role: .medium, sizePt: 11)) + 18)
                    if rowX > 0 && rowX + ow > innerW {
                        rowCount += 1
                        rowX = 0
                    }
                    rowX += ow + 6
                }
                let optionsBlockH = Float(rowCount) * 24 + Float(max(0, rowCount - 1)) * 6 + 10
                bodyH += Float(qLines.count) * 17 + optionsBlockH
            }
        }
        bodyH += isCompactPhone ? 52 : 44 // action buttons row + bottom pad

        let maxCardH = max(220, Float(capsuleRect.minY) - 56)
        bodyH = min(bodyH, maxCardH)
        let cardY = max(44, Float(capsuleRect.minY) - bodyH - 12)
        let cardClip = SIMD4<Float>(cardX * scale, cardY * scale, cardW * scale, bodyH * scale)

        // Apple Liquid Glass floating approval card (crystalline lensing + directional white rim)
        ctx.addShadowRect(
            x: cardX, y: cardY, w: cardW, h: bodyH,
            radius: 18, spread: 34,
            opacity: mixFloat(0.38, 0.16, pal.light),
            offsetY: 12,
            hollow: true
        )
        ctx.addSkyGlassRect(
            x: cardX, y: cardY, w: cardW, h: bodyH, radius: 18,
            fill: pal.glassFill,
            border: pal.glassBorder,
            borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )
        // Consume clicks across the entire foreground approval card footprint BEFORE registering its buttons
        // so clicking card whitespace can NEVER pass through to occluded inline Constellation/Flow buttons!
        ctx.hitRegions.append(HitRegion(
            rectPt: CGRect(x: CGFloat(cardX), y: CGFloat(cardY), width: CGFloat(cardW), height: CGFloat(bodyH)),
            action: .artifactArea,
            accessibilityLabel: "Approval card",
            region: .approval
        ))
        ctx.addAXStaticText(
            id: "approval:title:\(req.requestId)",
            region: .approval,
            text: headerTitle,
            rectPt: CGRect(x: CGFloat(cardX + 29), y: CGFloat(cardY + 13), width: CGFloat(max(60, innerW - 16)), height: CGFloat(max(1, headerLines.count) * 18)),
            isHeading: true
        )

        // Header: warm-amber dot + "Allow Bash to list localization languages..."
        let beaconCol = req.ended ? pal.badRose : pal.warnAmber
        ctx.addSolidRect(x: cardX + 16, y: cardY + 18, w: 7, h: 7, radius: 3.5, fill: beaconCol, opacity: 1.0)
        var cy = cardY + 13
        for line in headerLines {
            ctx.drawLine(
                line,
                x: cardX + 29, y: cy,
                role: .semibold, sizePt: 13.0,
                color: pal.skyTextPrimary, opacity: 1.0, clipPx: cardClip
            )
            cy += 18
        }
        cy += 6

        if req.ended {
            let endedLabel = "Ended — can only dismiss"
            let pillW = min(innerW, Float(atlas.measureWidth(text: endedLabel, role: .medium, sizePt: 10.8)) + 16)
            ctx.addSolidRect(
                x: cardX + 16, y: cy, w: pillW, h: 19, radius: 9.5,
                fill: SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.16),
                border: .zero,
                borderWidth: 0, opacity: 1.0, clipPx: cardClip
            )
            ctx.drawLine(endedLabel, x: cardX + 24, y: cy + 3, role: .medium, sizePt: 10.8, color: pal.badRose, opacity: 1.0, clipPx: cardClip)
            cy += 24
        }

        // MCP & Network context badges
        if hasBadges {
            var bx = cardX + 16
            if let mcp = req.mcpBadge {
                let bw = min(innerW, Float(atlas.measureWidth(text: mcp, role: .medium, sizePt: 10.5)) + 14)
                let col = req.mcpUntrusted ? pal.warnAmber : pal.textSecondary
                ctx.addSolidRect(
                    x: bx, y: cy, w: bw, h: 19, radius: 6,
                    fill: req.mcpUntrusted ? SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.15) : pal.activePillFill,
                    border: .zero,
                    borderWidth: 0, opacity: 1.0, clipPx: cardClip
                )
                ctx.drawLine(mcp, x: bx + 7, y: cy + 3.5, role: .medium, sizePt: 10.5, color: col, opacity: 1.0, clipPx: cardClip)
                bx += bw + 6
            }
            if let net = req.networkBadge {
                let bw = min(max(40, cardX + cardW - 16 - bx), Float(atlas.measureWidth(text: net, role: .medium, sizePt: 10.5)) + 14)
                ctx.addSolidRect(
                    x: bx, y: cy, w: bw, h: 19, radius: 6,
                    fill: pal.activePillFill, border: .zero, borderWidth: 0,
                    opacity: 1.0, clipPx: cardClip
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(text: net, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, bw - 14))),
                    x: bx + 7, y: cy + 3.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: 1.0, clipPx: cardClip
                )
                bx += bw + 6
            }
            if needsBioBadge {
                #if os(iOS)
                let bioLabel = "Face ID"
                #else
                let bioLabel = "Touch ID"
                #endif
                let bw = min(max(40, cardX + cardW - 16 - bx), Float(atlas.measureWidth(text: bioLabel, role: .medium, sizePt: 10.5)) + 14)
                if bx + bw <= cardX + cardW - 16 {
                    ctx.addSolidRect(
                        x: bx, y: cy, w: bw, h: 19, radius: 6,
                        fill: pal.activePillFill, border: .zero, borderWidth: 0,
                        opacity: 1.0, clipPx: cardClip
                    )
                    ctx.drawLine(bioLabel, x: bx + 7, y: cy + 3.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: 1.0, clipPx: cardClip)
                }
            }
            cy += 24
        }

        let metaPillBg = mixColor(SIMD4<Float>(1, 1, 1, 0.065), SIMD4<Float>(0.07, 0.07, 0.08, 0.058), pal.light)
        func drawMetaPathRow(label: String, value: String) {
            let lblW = Float(atlas.measureWidth(text: label, role: .medium, sizePt: 11.0))
            ctx.drawLine(label, x: cardX + 16, y: cy + 3, role: .medium, sizePt: 11.0, color: pal.skyTextMuted, opacity: 0.92, clipPx: cardClip)
            let pillX = cardX + 16 + lblW + 8
            let maxPillW = max(60, cardX + cardW - 16 - pillX)
            let displayVal = atlas.truncateSingleLine(text: value, role: .mono, sizePt: 10.8, maxWidthPt: CGFloat(max(30, maxPillW - 14)))
            let pillW = min(maxPillW, Float(atlas.measureWidth(text: displayVal, role: .mono, sizePt: 10.8)) + 14)
            ctx.addSolidRect(x: pillX, y: cy, w: pillW, h: 20, radius: 6, fill: metaPillBg, opacity: 1.0, clipPx: cardClip)
            ctx.drawLine(displayVal, x: pillX + 7, y: cy + 3.5, role: .mono, sizePt: 10.8, color: pal.skyTextPrimary, opacity: 0.92, clipPx: cardClip)
            cy += 24
        }

        if showBlockedPath, let bp = blockedPath {
            drawMetaPathRow(label: "Path", value: bp)
        }
        if showFolderRow, let cwd = effectiveCwd {
            drawMetaPathRow(label: "Folder", value: cwd)
        }
        if !reasonLines.isEmpty {
            for rl in reasonLines {
                ctx.drawLine(rl, x: cardX + 16, y: cy + 1, role: .regular, sizePt: 11.5, color: pal.skyTextMuted, opacity: 0.92, clipPx: cardClip)
                cy += 16
            }
            cy += 6
        }

        let buttonsTopY = cardY + bodyH - 42

        if req.kind == "plan" {
            for ln in planLines {
                if cy + 17 > buttonsTopY { break }
                ctx.drawLine(ln, x: cardX + 16, y: cy, role: .regular, sizePt: 12, color: pal.skyTextPrimary, opacity: 0.92, clipPx: cardClip)
                cy += 17
            }
            cy += 8
        } else if !detailLines.isEmpty {
            let availH = max(32, buttonsTopY - cy - 6)
            let desiredBoxH = Float(detailLines.count) * 16 + (hasTruncatedOverflow ? 16 : 0) + 14
            let boxH = min(desiredBoxH, availH)
            let codeBg = mixColor(SIMD4<Float>(1, 1, 1, 0.055), SIMD4<Float>(0.07, 0.07, 0.08, 0.055), pal.light)
            let codeClip = SIMD4<Float>((cardX + 16) * scale, cy * scale, innerW * scale, boxH * scale)
            ctx.addSolidRect(x: cardX + 16, y: cy, w: innerW, h: boxH, radius: 10, fill: codeBg, border: .zero, borderWidth: 0, opacity: 1.0, clipPx: cardClip)
            var ly = cy + 7
            for ln in detailLines {
                if ly + 15 > cy + boxH - 4 { break }
                ctx.drawLine(ln, x: cardX + 25, y: ly, role: .mono, sizePt: 11.2, color: pal.skyTextPrimary, opacity: 0.94, clipPx: codeClip)
                ly += 16
            }
            if hasTruncatedOverflow && ly + 12 <= cy + boxH {
                ctx.drawLine("… (more lines)", x: cardX + 25, y: ly, role: .mono, sizePt: 10.5, color: pal.skyTextMuted, opacity: 0.85, clipPx: codeClip)
            }
            cy += boxH + 10
        }

        if req.kind == "question" {
            let draft = state.questionDraftAnswers[req.requestId] ?? [:]
            for q in req.questions.prefix(2) {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 2)
                for ql in qLines {
                    if cy + 17 > buttonsTopY { break }
                    ctx.drawLine(ql, x: cardX + 16, y: cy, role: .medium, sizePt: 12, color: pal.skyTextPrimary, opacity: 0.95, clipPx: cardClip)
                    cy += 17
                }
                var ox = cardX + 16
                let rowRightLimit = cardX + cardW - 16
                let selectedVal = draft[q.question] ?? ""
                for opt in q.options.prefix(4) {
                    let rawW = Float(atlas.measureWidth(text: opt.label, role: .medium, sizePt: 11)) + 18
                    let ow = min(innerW, rawW)
                    if ox > cardX + 16 && ox + ow > rowRightLimit {
                        ox = cardX + 16
                        cy += 30
                    }
                    if cy + 26 > buttonsTopY { break }
                    let fittedOpt = (rawW > innerW)
                        ? atlas.truncateSingleLine(text: opt.label, role: .medium, sizePt: 11, maxWidthPt: CGFloat(max(24, ow - 18)))
                        : opt.label
                    let isPicked = selectedVal.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains(opt.label)
                    let oRect = CGRect(x: CGFloat(ox), y: CGFloat(cy + 2), width: CGFloat(ow), height: 24)
                    ctx.addSolidRect(
                        x: ox, y: cy + 2, w: ow, h: 24, radius: 12,
                        fill: isPicked ? mixColor(SIMD4<Float>(1, 1, 1, 0.18), SIMD4<Float>(0.09, 0.09, 0.10, 0.14), pal.light) : pal.activePillFill,
                        border: .zero,
                        borderWidth: 0, opacity: req.ended ? 0.55 : 1.0, clipPx: cardClip
                    )
                    ctx.drawLine(fittedOpt, x: ox + 9, y: cy + 7.5, role: .medium, sizePt: 11, color: pal.skyTextPrimary, opacity: req.ended ? 0.55 : 1.0, clipPx: cardClip)
                    if !req.ended {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: oRect,
                            action: .selectQuestionOption(requestId: req.requestId, question: q.question, option: opt.label, revision: req.revision, ended: false),
                            region: .approval,
                            semantics: .radioOption(selected: isPicked, groupId: "approval-q-\(req.requestId)-\(q.question)")
                        ))
                    }
                    ox += ow + 6
                }
                cy += 32
            }
        }

        // Action buttons row (snapshot `req.revision` and `req.ended` strictly at render time!)
        var bx = cardX + 16
        let btnH: Float = isCompactPhone ? 34 : 26
        let btnY = cardY + bodyH - (isCompactPhone ? 46 : 38)

        func addActionButton(label: String, fill: SIMD4<Float>, textColor: SIMD4<Float>, action: HitAction) {
            let bw = Float(atlas.measureWidth(text: label, role: .semibold, sizePt: isCompactPhone ? 12.2 : 11.5)) + (isCompactPhone ? 24 : 20)
            guard bx + bw <= cardX + cardW - 12 else { return }
            let rect = CGRect(x: CGFloat(bx), y: CGFloat(btnY), width: CGFloat(bw), height: CGFloat(btnH))
            ctx.addSolidRect(x: bx, y: btnY, w: bw, h: btnH, radius: isCompactPhone ? 10 : 8, fill: fill, border: .zero, borderWidth: 0, opacity: 1.0, clipPx: cardClip)
            ctx.drawLine(label, x: bx + (isCompactPhone ? 12 : 10), y: btnY + (btnH - 14) * 0.5, role: .semibold, sizePt: isCompactPhone ? 12.2 : 11.5, color: textColor, opacity: 1.0, clipPx: cardClip)
            let hitRect = isCompactPhone ? rect.insetBy(dx: -2, dy: -5) : rect
            ctx.hitRegions.append(HitRegion(rectPt: hitRect, action: action, region: .approval))
            bx += bw + 7
        }

        // Calm monochrome Gestalt borderless buttons: crisp white Allow (obsidian in light mode), quiet flat neutral Deny
        let primaryFill = mixColor(SIMD4<Float>(0.96, 0.96, 0.97, 0.97), SIMD4<Float>(0.09, 0.09, 0.10, 0.95), pal.light)
        let primaryText = mixColor(SIMD4<Float>(0.05, 0.05, 0.06, 0.98), SIMD4<Float>(0.98, 0.98, 0.99, 0.98), pal.light)
        let neutralFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.07, 0.07, 0.08, 0.062), pal.light)
        let denyProminentFill = SIMD4<Float>(0.86, 0.26, 0.32, 0.92)
        let whiteText = SIMD4<Float>(1, 1, 1, 0.98)

        let snapRev = req.revision
        let snapEnded = req.ended

        if snapEnded {
            addActionButton(
                label: "Dismiss",
                fill: neutralFill,
                textColor: pal.skyTextPrimary,
                action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: true)
            )
        } else if req.kind == "plan" {
            addActionButton(label: "Ask", fill: primaryFill, textColor: primaryText, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "default", revision: snapRev, ended: false))
            addActionButton(label: "Accept edits", fill: neutralFill, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "acceptEdits", revision: snapRev, ended: false))
            addActionButton(label: "Auto", fill: neutralFill, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "auto", revision: snapRev, ended: false))
            addActionButton(label: "Deny", fill: neutralFill, textColor: pal.textSecondary, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else if req.kind == "question" {
            addActionButton(label: "Submit", fill: primaryFill, textColor: primaryText, action: .submitQuestionAnswers(requestId: req.requestId, revision: snapRev, ended: false))
            addActionButton(label: "Dismiss", fill: neutralFill, textColor: pal.skyTextMuted, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else if req.isSandboxHeldDomain {
            if req.defaultToNo {
                addActionButton(label: "Deny", fill: denyProminentFill, textColor: whiteText, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
                addActionButton(label: "Allow once", fill: neutralFill, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                addActionButton(label: "Allow for session", fill: neutralFill, textColor: pal.textSecondary, action: .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
            } else {
                addActionButton(label: "Allow once", fill: primaryFill, textColor: primaryText, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                addActionButton(label: "Allow for session", fill: neutralFill, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
                addActionButton(label: "Deny", fill: neutralFill, textColor: pal.textSecondary, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
            }
        } else {
            if req.defaultToNo {
                addActionButton(label: "Deny", fill: denyProminentFill, textColor: whiteText, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
                addActionButton(label: "Allow", fill: neutralFill, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
            } else {
                addActionButton(label: "Allow", fill: primaryFill, textColor: primaryText, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                addActionButton(label: "Deny", fill: neutralFill, textColor: pal.textSecondary, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
            }
            if req.sessionRule != nil {
                addActionButton(label: "Session", fill: neutralFill, textColor: pal.textSecondary, action: .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
            }
            if req.alwaysRule != nil && !req.suppressAlwaysAllowRule {
                addActionButton(label: "Always", fill: neutralFill, textColor: pal.textSecondary, action: .approveRequest(requestId: req.requestId, remember: "always", mode: nil, revision: snapRev, ended: false))
            }
            if req.canCancelTurn {
                addActionButton(label: "Cancel", fill: neutralFill, textColor: pal.skyTextMuted, action: .denyRequest(requestId: req.requestId, cancel: true, revision: snapRev, ended: false))
            }
        }

        return (cardY, CGRect(x: CGFloat(cardX), y: CGFloat(cardY), width: CGFloat(cardW), height: CGFloat(bodyH)))
    }

    /// Renders an open-canvas inline version of the canonical Approval / Question / Plan card
    /// (used inside `FlowSurfaceView` Focus mode) enforcing the exact same render-time safety invariants:
    /// `expectedRevision`, `defaultToNo`, `suppressAlwaysAllowRule`, `ended`, `canCancelTurn`,
    /// full readable command preview (up to 12 lines), and explicit plan approval modes.
    /// Returns the total vertical height consumed in points.
    @discardableResult
    public static func renderInline(
        ctx: RenderContext,
        req: PendingRequestModel,
        state: WorkspaceState,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect? = nil,
        interactive: Bool = true
    ) -> Float {
        func appendClippedHit(_ rect: CGRect, action: HitAction, label: String? = nil, semantics: ControlSemantics = .button) {
            guard interactive && alpha > 0.5 else { return }
            let clipped = hitClipRect.map { rect.intersection($0) } ?? rect
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }
        let pal = ctx.pal
        let atlas = ctx.atlas
        let padX: Float = 14
        let innerW = max(80, width - padX * 2)

        let headerTitle = formattedHeaderTitle(for: req)
        let headerLines = atlas.wrapLines(
            text: headerTitle,
            role: .semibold,
            sizePt: 13.0,
            maxWidthPt: CGFloat(max(60, innerW - 16)),
            maxLines: 2
        )

        let needsBioBadge = req.requiresBiometric || req.defaultToNo
        let hasBadges = (req.mcpBadge != nil || req.networkBadge != nil || needsBioBadge)
        let blockedPath = req.blockedPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let showBlockedPath = (blockedPath?.isEmpty == false)
        let effectiveCwd = req.inputCwd ?? state.activeSessionCwd
        let showFolderRow = isShellTool(req.toolName) && (effectiveCwd?.isEmpty == false)
        let decisionReason = req.decisionReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reasonLines: [String] = (decisionReason?.isEmpty == false)
            ? atlas.wrapLines(text: decisionReason!, role: .regular, sizePt: 11.5, maxWidthPt: CGFloat(innerW), maxLines: 2)
            : []

        let maxCommandLines = 12
        let rawInputText = req.inputSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        let allWrappedInput = rawInputText.isEmpty
            ? []
            : atlas.wrapLines(text: rawInputText, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(max(40, innerW - 18)), maxLines: maxCommandLines + 1)
        let hasTruncatedOverflow = allWrappedInput.count > maxCommandLines
        let detailLines = Array(allWrappedInput.prefix(maxCommandLines))

        let planLines: [String] = (req.kind == "plan")
            ? atlas.wrapLines(text: MarkdownParser.cleanInlineMarkdown(req.plan ?? req.description ?? "Review execution plan."), role: .regular, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 10)
            : []

        // Pre-compute wrapped question option rows and wrapped action button rows so narrow widths
        // NEVER silently drop options or required Deny/Allow buttons.
        struct InlineBtnSpec {
            let label: String
            let fill: SIMD4<Float>
            let textColor: SIMD4<Float>
            let action: HitAction
            let width: Float
        }

        let primaryFill = mixColor(SIMD4<Float>(0.96, 0.96, 0.97, 0.97), SIMD4<Float>(0.09, 0.09, 0.10, 0.95), pal.light)
        let primaryText = mixColor(SIMD4<Float>(0.05, 0.05, 0.06, 0.98), SIMD4<Float>(0.98, 0.98, 0.99, 0.98), pal.light)
        let neutralFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.07, 0.07, 0.08, 0.062), pal.light)
        let denyProminentFill = SIMD4<Float>(0.86, 0.26, 0.32, 0.92)
        let whiteText = SIMD4<Float>(1, 1, 1, 0.98)

        let snapRev = req.revision
        let snapEnded = req.ended

        var btnSpecs: [InlineBtnSpec] = []
        func pushBtn(_ label: String, _ fill: SIMD4<Float>, _ textColor: SIMD4<Float>, _ action: HitAction) {
            let bw = min(innerW, Float(atlas.measureWidth(text: label, role: .semibold, sizePt: 11.5)) + 20)
            btnSpecs.append(InlineBtnSpec(label: label, fill: fill, textColor: textColor, action: action, width: bw))
        }
        if snapEnded {
            pushBtn("Dismiss", neutralFill, pal.textPrimary, .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: true))
        } else if req.kind == "plan" {
            pushBtn("Ask", primaryFill, primaryText, .approveRequest(requestId: req.requestId, remember: nil, mode: "default", revision: snapRev, ended: false))
            pushBtn("Accept edits", neutralFill, pal.textPrimary, .approveRequest(requestId: req.requestId, remember: nil, mode: "acceptEdits", revision: snapRev, ended: false))
            pushBtn("Auto", neutralFill, pal.textPrimary, .approveRequest(requestId: req.requestId, remember: nil, mode: "auto", revision: snapRev, ended: false))
            pushBtn("Deny", neutralFill, pal.textSecondary, .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else if req.kind == "question" {
            pushBtn("Submit", primaryFill, primaryText, .submitQuestionAnswers(requestId: req.requestId, revision: snapRev, ended: false))
            pushBtn("Dismiss", neutralFill, pal.textMuted, .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else if req.isSandboxHeldDomain {
            if req.defaultToNo {
                pushBtn("Deny", denyProminentFill, whiteText, .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
                pushBtn("Allow once", neutralFill, pal.textPrimary, .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                pushBtn("Allow for session", neutralFill, pal.textSecondary, .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
            } else {
                pushBtn("Allow once", primaryFill, primaryText, .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                pushBtn("Allow for session", neutralFill, pal.textPrimary, .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
                pushBtn("Deny", neutralFill, pal.textSecondary, .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
            }
        } else {
            if req.defaultToNo {
                pushBtn("Deny", denyProminentFill, whiteText, .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
                pushBtn("Allow", neutralFill, pal.textPrimary, .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
            } else {
                pushBtn("Allow", primaryFill, primaryText, .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                pushBtn("Deny", neutralFill, pal.textSecondary, .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
            }
            if req.sessionRule != nil {
                pushBtn("Session", neutralFill, pal.textSecondary, .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
            }
            if req.alwaysRule != nil && !req.suppressAlwaysAllowRule {
                pushBtn("Always", neutralFill, pal.textSecondary, .approveRequest(requestId: req.requestId, remember: "always", mode: nil, revision: snapRev, ended: false))
            }
            if req.canCancelTurn {
                pushBtn("Cancel", neutralFill, pal.textMuted, .denyRequest(requestId: req.requestId, cancel: true, revision: snapRev, ended: false))
            }
        }

        // Compute wrapped button row count
        var actionRows: [[InlineBtnSpec]] = []
        var curRow: [InlineBtnSpec] = []
        var curRowW: Float = 0
        for b in btnSpecs {
            let need = curRow.isEmpty ? b.width : (curRowW + 7 + b.width)
            if !curRow.isEmpty && need > innerW {
                actionRows.append(curRow)
                curRow = [b]
                curRowW = b.width
            } else {
                curRow.append(b)
                curRowW = need
            }
        }
        if !curRow.isEmpty { actionRows.append(curRow) }

        // Compute wrapped question heights for ALL questions (never silently dropping required questions or options)
        var questionOptionRowCounts: [Int] = []
        var totalQuestionH: Float = 0
        if req.kind == "question" {
            for q in req.questions {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 3)
                var optRows = 1
                var ox: Float = 0
                for opt in q.options {
                    let ow = min(innerW, Float(atlas.measureWidth(text: opt.label, role: .medium, sizePt: 11)) + 18)
                    if ox > 0 && ox + ow > innerW {
                        optRows += 1
                        ox = ow + 6
                    } else {
                        ox += ow + 6
                    }
                }
                questionOptionRowCounts.append(optRows)
                totalQuestionH += Float(max(1, qLines.count)) * 17 + Float(optRows) * 30 + 6
            }
        }

        let actionBlockH: Float = Float(max(1, actionRows.count)) * 33 + 12
        var bodyH: Float = 14 + Float(max(1, headerLines.count)) * 18 + 6
        if req.ended { bodyH += 24 }
        if hasBadges { bodyH += 24 }
        if showBlockedPath { bodyH += 24 }
        if showFolderRow { bodyH += 24 }
        if !reasonLines.isEmpty { bodyH += Float(reasonLines.count) * 16 + 6 }
        if req.kind == "plan" {
            bodyH += Float(max(1, planLines.count)) * 17 + 12
        } else if !detailLines.isEmpty {
            bodyH += Float(detailLines.count) * 16 + (hasTruncatedOverflow ? 16 : 0) + 14 + 10
        }
        bodyH += totalQuestionH
        bodyH += actionBlockH

        UIPrimitives.drawSettingsGroup(
            ctx: ctx,
            x: x, y: y, w: width, h: bodyH,
            radius: 12, opacity: alpha, clipPx: clipPx
        )

        let beaconCol = req.ended ? pal.badRose : pal.warnAmber
        ctx.addSolidRect(x: x + padX, y: y + 18, w: 7, h: 7, radius: 3.5, fill: beaconCol, opacity: alpha, clipPx: clipPx)
        var cy = y + 13
        for line in headerLines {
            ctx.drawLine(line, x: x + padX + 13, y: cy, role: .semibold, sizePt: 13.0, color: pal.textPrimary, opacity: alpha, clipPx: clipPx)
            cy += 18
        }
        cy += 6

        if req.ended {
            let endedLabel = "Ended — can only dismiss"
            let pillW = min(innerW, Float(atlas.measureWidth(text: endedLabel, role: .medium, sizePt: 10.8)) + 16)
            ctx.addSolidRect(
                x: x + padX, y: cy, w: pillW, h: 19, radius: 9.5,
                fill: SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.16),
                border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
            )
            ctx.drawLine(endedLabel, x: x + padX + 8, y: cy + 3, role: .medium, sizePt: 10.8, color: pal.badRose, opacity: alpha, clipPx: clipPx)
            cy += 24
        }

        if hasBadges {
            var bx = x + padX
            if let mcp = req.mcpBadge {
                let bw = min(innerW, Float(atlas.measureWidth(text: mcp, role: .medium, sizePt: 10.5)) + 14)
                let col = req.mcpUntrusted ? pal.warnAmber : pal.textSecondary
                ctx.addSolidRect(
                    x: bx, y: cy, w: bw, h: 19, radius: 6,
                    fill: req.mcpUntrusted ? SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.15) : pal.activePillFill,
                    border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(mcp, x: bx + 7, y: cy + 3.5, role: .medium, sizePt: 10.5, color: col, opacity: alpha, clipPx: clipPx)
                bx += bw + 6
            }
            if let net = req.networkBadge {
                let bw = min(max(40, x + width - padX - bx), Float(atlas.measureWidth(text: net, role: .medium, sizePt: 10.5)) + 14)
                ctx.addSolidRect(x: bx, y: cy, w: bw, h: 19, radius: 6, fill: pal.activePillFill, border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx)
                ctx.drawLine(
                    atlas.truncateSingleLine(text: net, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, bw - 14))),
                    x: bx + 7, y: cy + 3.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx
                )
                bx += bw + 6
            }
            if req.requiresBiometric {
                let bioLabel = "Touch ID"
                let bw = min(max(40, x + width - padX - bx), Float(atlas.measureWidth(text: bioLabel, role: .medium, sizePt: 10.5)) + 14)
                if bx + bw <= x + width - padX {
                    ctx.addSolidRect(x: bx, y: cy, w: bw, h: 19, radius: 6, fill: pal.activePillFill, border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx)
                    ctx.drawLine(bioLabel, x: bx + 7, y: cy + 3.5, role: .medium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
                }
            }
            cy += 24
        }

        let metaPillBg = mixColor(SIMD4<Float>(1, 1, 1, 0.065), SIMD4<Float>(0.07, 0.07, 0.08, 0.058), pal.light)
        func drawMetaRow(label: String, value: String) {
            let lblW = Float(atlas.measureWidth(text: label, role: .medium, sizePt: 11.0))
            ctx.drawLine(label, x: x + padX, y: cy + 3, role: .medium, sizePt: 11.0, color: pal.textMuted, opacity: alpha * 0.92, clipPx: clipPx)
            let pillX = x + padX + lblW + 8
            let maxPillW = max(60, x + width - padX - pillX)
            let displayVal = atlas.truncateSingleLine(text: value, role: .mono, sizePt: 10.8, maxWidthPt: CGFloat(max(30, maxPillW - 14)))
            let pillW = min(maxPillW, Float(atlas.measureWidth(text: displayVal, role: .mono, sizePt: 10.8)) + 14)
            ctx.addSolidRect(x: pillX, y: cy, w: pillW, h: 20, radius: 6, fill: metaPillBg, opacity: alpha, clipPx: clipPx)
            ctx.drawLine(displayVal, x: pillX + 7, y: cy + 3.5, role: .mono, sizePt: 10.8, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: clipPx)
            cy += 24
        }

        if showBlockedPath, let bp = blockedPath { drawMetaRow(label: "Path", value: bp) }
        if showFolderRow, let cwd = effectiveCwd { drawMetaRow(label: "Folder", value: cwd) }
        if !reasonLines.isEmpty {
            for rl in reasonLines {
                ctx.drawLine(rl, x: x + padX, y: cy + 1, role: .regular, sizePt: 11.5, color: pal.textMuted, opacity: alpha * 0.92, clipPx: clipPx)
                cy += 16
            }
            cy += 6
        }

        if req.kind == "plan" {
            for ln in planLines {
                ctx.drawLine(ln, x: x + padX, y: cy, role: .regular, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: clipPx)
                cy += 17
            }
            cy += 10
        } else if !detailLines.isEmpty {
            let boxH = Float(detailLines.count) * 16 + (hasTruncatedOverflow ? 16 : 0) + 14
            let codeBg = mixColor(SIMD4<Float>(1, 1, 1, 0.055), SIMD4<Float>(0.07, 0.07, 0.08, 0.055), pal.light)
            ctx.addSolidRect(x: x + padX, y: cy, w: innerW, h: boxH, radius: 10, fill: codeBg, border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx)
            var ly = cy + 7
            for ln in detailLines {
                ctx.drawLine(ln, x: x + padX + 9, y: ly, role: .mono, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
                ly += 16
            }
            if hasTruncatedOverflow {
                ctx.drawLine("… (more lines)", x: x + padX + 9, y: ly, role: .mono, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clipPx)
            }
            cy += boxH + 10
        }

        if req.kind == "question" {
            let draft = state.questionDraftAnswers[req.requestId] ?? [:]
            for q in req.questions {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 3)
                for ql in qLines {
                    ctx.drawLine(ql, x: x + padX, y: cy, role: .medium, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: clipPx)
                    cy += 17
                }
                var ox = x + padX
                var oy = cy + 2
                let selectedVal = draft[q.question] ?? ""
                for opt in q.options {
                    let fittedOpt = atlas.truncateSingleLine(text: opt.label, role: .medium, sizePt: 11, maxWidthPt: CGFloat(max(30, innerW - 18)))
                    let ow = min(innerW, Float(atlas.measureWidth(text: fittedOpt, role: .medium, sizePt: 11)) + 18)
                    if ox > x + padX && ox + ow > x + width - padX {
                        ox = x + padX
                        oy += 30
                    }
                    let isPicked = selectedVal.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains(opt.label)
                    let oRect = CGRect(x: CGFloat(ox), y: CGFloat(oy), width: CGFloat(ow), height: 24)
                    ctx.addSolidRect(
                        x: ox, y: oy, w: ow, h: 24, radius: 12,
                        fill: isPicked ? mixColor(SIMD4<Float>(1, 1, 1, 0.18), SIMD4<Float>(0.09, 0.09, 0.10, 0.14), pal.light) : pal.activePillFill,
                        border: .zero, borderWidth: 0, opacity: alpha * (req.ended ? 0.55 : 1.0), clipPx: clipPx
                    )
                    ctx.drawLine(fittedOpt, x: ox + 9, y: oy + 5.5, role: .medium, sizePt: 11, color: pal.textPrimary, opacity: alpha * (req.ended ? 0.55 : 1.0), clipPx: clipPx)
                    if !req.ended {
                        appendClippedHit(
                            oRect,
                            action: .selectQuestionOption(requestId: req.requestId, question: q.question, option: opt.label, revision: req.revision, ended: false),
                            label: opt.label,
                            semantics: .radioOption(selected: isPicked, groupId: "approval-q-\(req.requestId)-\(q.question)")
                        )
                    }
                    ox += ow + 6
                }
                cy = oy + 32
            }
        }

        // Exact same action row & safety invariants as floating `ApprovalCardView`, wrapping cleanly on narrow widths
        var rowY = y + bodyH - actionBlockH + 4
        let btnH: Float = 26
        for row in actionRows {
            var bx = x + padX
            for b in row {
                let rect = CGRect(x: CGFloat(bx), y: CGFloat(rowY), width: CGFloat(b.width), height: CGFloat(btnH))
                ctx.addSolidRect(x: bx, y: rowY, w: b.width, h: btnH, radius: 8, fill: b.fill, border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx)
                let fittedLbl = atlas.truncateSingleLine(text: b.label, role: .semibold, sizePt: 11.5, maxWidthPt: CGFloat(max(20, b.width - 14)))
                ctx.drawLine(fittedLbl, x: bx + 10, y: rowY + 6, role: .semibold, sizePt: 11.5, color: b.textColor, opacity: alpha, clipPx: clipPx)
                appendClippedHit(rect, action: b.action, label: b.label)
                bx += b.width + 7
            }
            rowY += 33
        }

        return bodyH
    }
}
