import Foundation
import CoreGraphics
import simd

/// Stateless Floating Liquid Glass Approval / Question / Plan Card view (`.skyFront`).
/// Enforces all safety invariants: render-time `expectedRevision` snapshot, `ended` dismiss-only,
/// `defaultToNo`, `suppressAlwaysAllowRule`, and explicit plan-mode buttons.
public enum ApprovalCardView {
    /// Renders the pending request card above `capsuleRect` and returns the card's top Y coordinate in points.
    public static func render(
        ctx: RenderContext,
        req: PendingRequestModel,
        state: WorkspaceState,
        capsuleRect: CGRect,
        windowW: Float
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        ctx.activeLayer = .skyFront

        let cardW = min(max(Float(capsuleRect.width), 390), windowW - 36)
        let rawX = Float(capsuleRect.midX) - cardW * 0.5
        let cardX = max(18, min(windowW - cardW - 18, rawX))
        let innerW = cardW - 32

        let detailText: String = {
            if let bp = req.blockedPath, !bp.isEmpty { return bp }
            if !req.inputSummary.isEmpty { return req.inputSummary }
            return req.description ?? req.decisionReason ?? ""
        }()
        let detailLines = detailText.isEmpty
            ? []
            : atlas.wrapLines(text: detailText, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(max(40, innerW - 16)), maxLines: 3)

        let planLines: [String] = (req.kind == "plan")
            ? atlas.wrapLines(text: MarkdownParser.cleanInlineMarkdown(req.plan ?? req.description ?? "Review execution plan."), role: .regular, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 6)
            : []

        var bodyH: Float = 38 // top header
        if req.ended {
            bodyH += 24
        }
        if !detailLines.isEmpty && req.kind != "plan" {
            bodyH += Float(detailLines.count) * 16 + 18
        }
        if req.kind == "plan" {
            bodyH += Float(max(1, planLines.count)) * 17 + 14
        }
        if req.kind == "question" {
            for q in req.questions.prefix(2) {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 2)
                bodyH += Float(qLines.count) * 17 + 34
            }
        }
        bodyH += 44 // action buttons row + bottom pad

        let cardY = max(48, Float(capsuleRect.minY) - bodyH - 12)
        let cardClip = SIMD4<Float>(cardX * scale, cardY * scale, cardW * scale, bodyH * scale)

        ctx.addShadowRect(x: cardX, y: cardY + 8, w: cardW, h: bodyH, radius: 16, spread: 24, opacity: 0.34)
        ctx.addSkyGlassRect(
            x: cardX, y: cardY, w: cardW, h: bodyH, radius: 16,
            fill: pal.glassFill,
            border: req.ended
                ? SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.45)
                : SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.45),
            borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )

        // Header: warm-amber beacon (or rose when ended) + toolName badge + title
        let beaconCol = req.ended ? pal.badRose : pal.warnAmber
        ctx.addSolidRect(x: cardX + 16, y: cardY + 15, w: 8, h: 8, radius: 4, fill: beaconCol, opacity: 1.0)
        let badgeW = Float(atlas.measureWidth(text: req.toolName, role: .monoMedium, sizePt: 10.5)) + 14
        ctx.addSolidRect(
            x: cardX + 30, y: cardY + 10, w: badgeW, h: 19, radius: 6,
            fill: SIMD4<Float>(beaconCol.x, beaconCol.y, beaconCol.z, 0.16),
            border: SIMD4<Float>(beaconCol.x, beaconCol.y, beaconCol.z, 0.38),
            borderWidth: 0.65, opacity: 1.0
        )
        ctx.drawLine(req.toolName, x: cardX + 37, y: cardY + 13.5, role: .monoMedium, sizePt: 10.5, color: beaconCol, opacity: 1.0, clipPx: cardClip)

        let titleText = req.title ?? (req.kind == "plan" ? "Plan Ready for Review" : (req.kind == "question" ? "Question from Agent" : "Approval Required"))
        let titleX = cardX + 36 + badgeW
        ctx.drawLine(
            atlas.truncateSingleLine(text: titleText, role: .semibold, sizePt: 13, maxWidthPt: CGFloat(max(60, cardX + cardW - titleX - 16))),
            x: titleX, y: cardY + 12,
            role: .semibold, sizePt: 13, color: pal.skyTextPrimary, opacity: 1.0, clipPx: cardClip
        )

        var cy = cardY + 38

        if req.ended {
            let endedLabel = "Ended — can only dismiss"
            let pillW = min(innerW, Float(atlas.measureWidth(text: endedLabel, role: .medium, sizePt: 10.8)) + 16)
            ctx.addSolidRect(
                x: cardX + 16, y: cy, w: pillW, h: 19, radius: 9.5,
                fill: SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.16),
                border: SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.36),
                borderWidth: 0.65, opacity: 1.0, clipPx: cardClip
            )
            ctx.drawLine(endedLabel, x: cardX + 24, y: cy + 3, role: .medium, sizePt: 10.8, color: pal.badRose, opacity: 1.0, clipPx: cardClip)
            cy += 24
        }

        if req.kind == "plan" {
            for ln in planLines {
                ctx.drawLine(ln, x: cardX + 16, y: cy, role: .regular, sizePt: 12, color: pal.skyTextPrimary, opacity: 0.92, clipPx: cardClip)
                cy += 17
            }
            cy += 8
        } else if !detailLines.isEmpty {
            let boxH = Float(detailLines.count) * 16 + 12
            let codeBg = mixColor(SIMD4<Float>(0, 0, 0, 0.30), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), pal.light)
            ctx.addSolidRect(x: cardX + 16, y: cy, w: innerW, h: boxH, radius: 9, fill: codeBg, border: pal.hairlineColor, borderWidth: 0.65, opacity: 1.0, clipPx: cardClip)
            var ly = cy + 6
            for ln in detailLines {
                ctx.drawLine(ln, x: cardX + 24, y: ly, role: .mono, sizePt: 11.2, color: pal.skyTextPrimary, opacity: 0.92, clipPx: cardClip)
                ly += 16
            }
            cy += boxH + 10
        }

        if req.kind == "question" {
            let draft = state.questionDraftAnswers[req.requestId] ?? [:]
            for q in req.questions.prefix(2) {
                let qLines = atlas.wrapLines(text: q.question, role: .medium, sizePt: 12, maxWidthPt: CGFloat(innerW), maxLines: 2)
                for ql in qLines {
                    ctx.drawLine(ql, x: cardX + 16, y: cy, role: .medium, sizePt: 12, color: pal.skyTextPrimary, opacity: 0.95, clipPx: cardClip)
                    cy += 17
                }
                var ox = cardX + 16
                let selectedVal = draft[q.question] ?? ""
                for opt in q.options.prefix(4) {
                    let ow = Float(atlas.measureWidth(text: opt.label, role: .medium, sizePt: 11)) + 18
                    if ox + ow > cardX + cardW - 16 { break }
                    let isPicked = selectedVal.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.contains(opt.label)
                    let oRect = CGRect(x: CGFloat(ox), y: CGFloat(cy + 2), width: CGFloat(ow), height: 24)
                    ctx.addSolidRect(
                        x: ox, y: cy + 2, w: ow, h: 24, radius: 12,
                        fill: isPicked ? SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.28) : pal.activePillFill,
                        border: isPicked ? pal.accentBlue : pal.glassBorder,
                        borderWidth: isPicked ? 1.0 : 0.65, opacity: req.ended ? 0.55 : 1.0, clipPx: cardClip
                    )
                    ctx.drawLine(opt.label, x: ox + 9, y: cy + 7.5, role: .medium, sizePt: 11, color: pal.skyTextPrimary, opacity: req.ended ? 0.55 : 1.0, clipPx: cardClip)
                    if !req.ended {
                        state.hitRegions.append(HitRegion(rectPt: oRect, action: .selectQuestionOption(requestId: req.requestId, question: q.question, option: opt.label)))
                    }
                    ox += ow + 6
                }
                cy += 32
            }
        }

        // Action buttons row (snapshot `req.revision` and `req.ended` strictly at render time!)
        var bx = cardX + 16
        let btnY = cardY + bodyH - 36
        let btnH: Float = 26

        func addActionPill(label: String, fill: SIMD4<Float>, border: SIMD4<Float>, textColor: SIMD4<Float>, action: HitAction) {
            let bw = Float(atlas.measureWidth(text: label, role: .semibold, sizePt: 11.5)) + 20
            guard bx + bw <= cardX + cardW - 12 else { return }
            let rect = CGRect(x: CGFloat(bx), y: CGFloat(btnY), width: CGFloat(bw), height: CGFloat(btnH))
            ctx.addSolidRect(x: bx, y: btnY, w: bw, h: btnH, radius: 13, fill: fill, border: border, borderWidth: 0.9, opacity: 1.0, clipPx: cardClip)
            ctx.drawLine(label, x: bx + 10, y: btnY + 6, role: .semibold, sizePt: 11.5, color: textColor, opacity: 1.0, clipPx: cardClip)
            state.hitRegions.append(HitRegion(rectPt: rect, action: action))
            bx += bw + 7
        }

        let neutralFill = pal.activePillFill
        let neutralBorder = pal.glassBorder
        let accentFill = SIMD4<Float>(0.24, 0.56, 0.96, 0.88)
        let accentBorder = SIMD4<Float>(0.62, 0.84, 1.0, 0.60)
        let denyProminentFill = SIMD4<Float>(0.88, 0.28, 0.34, 0.85)
        let denyProminentBorder = SIMD4<Float>(1.0, 0.62, 0.64, 0.55)
        let whiteText = SIMD4<Float>(1, 1, 1, 0.98)

        let snapRev = req.revision
        let snapEnded = req.ended

        if snapEnded {
            addActionPill(
                label: "Dismiss",
                fill: neutralFill,
                border: neutralBorder,
                textColor: pal.skyTextPrimary,
                action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: true)
            )
        } else if req.kind == "plan" {
            addActionPill(label: "Ask", fill: accentFill, border: accentBorder, textColor: whiteText, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "default", revision: snapRev, ended: false))
            addActionPill(label: "Accept edits", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "acceptEdits", revision: snapRev, ended: false))
            addActionPill(label: "Auto", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: "auto", revision: snapRev, ended: false))
            addActionPill(label: "Deny", fill: neutralFill, border: neutralBorder, textColor: pal.badRose, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else if req.kind == "question" {
            addActionPill(label: "Submit", fill: accentFill, border: accentBorder, textColor: whiteText, action: .submitQuestionAnswers(requestId: req.requestId, revision: snapRev, ended: false))
            addActionPill(label: "Dismiss", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextMuted, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
        } else {
            if req.defaultToNo {
                addActionPill(label: "Deny", fill: denyProminentFill, border: denyProminentBorder, textColor: whiteText, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
                addActionPill(label: "Allow", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
            } else {
                addActionPill(label: "Allow", fill: accentFill, border: accentBorder, textColor: whiteText, action: .approveRequest(requestId: req.requestId, remember: nil, mode: nil, revision: snapRev, ended: false))
                addActionPill(label: "Deny", fill: neutralFill, border: neutralBorder, textColor: pal.badRose, action: .denyRequest(requestId: req.requestId, cancel: false, revision: snapRev, ended: false))
            }
            if req.sessionRule != nil {
                addActionPill(label: "Session", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: "session", mode: nil, revision: snapRev, ended: false))
            }
            if req.alwaysRule != nil && !req.suppressAlwaysAllowRule {
                addActionPill(label: "Always", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextPrimary, action: .approveRequest(requestId: req.requestId, remember: "always", mode: nil, revision: snapRev, ended: false))
            }
            if req.canCancelTurn {
                addActionPill(label: "Cancel", fill: neutralFill, border: neutralBorder, textColor: pal.skyTextMuted, action: .denyRequest(requestId: req.requestId, cancel: true, revision: snapRev, ended: false))
            }
        }

        return cardY
    }
}
