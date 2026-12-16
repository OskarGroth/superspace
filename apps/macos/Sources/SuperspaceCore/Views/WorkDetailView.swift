import Foundation
import CoreGraphics
import simd

/// Pure-Metal, AppKit-free full-canvas **Proof-First Work Detail** view.
///
/// Opens smoothly on the open canvas from `WorkSurfaceView` (`Return` or row click) and unwinds cleanly
/// via `← Work` or `Esc` restoring exact selection & scroll.
///
/// Answers 4 questions in exact order:
/// 1. **Proof First** — Verified check & blind audit receipt, typed proof outputs (`Diffs`, `PR`, `Artifact`, `Preview`),
///    and explicit mutating actions strictly here (`Land to Branch` with confirm/guard, `Run as Goal in Worktree`,
///    `Mark Done` / `Reopen`, `Snooze`, `Archive`).
/// 2. **Blockers / Decisions Waiting** — Semantic warm amber indicator + `Open Thread` / `Resume Goal` / `Continue +5`.
/// 3. **Sub-items** — Clean 1-click navigable sub-item rows.
/// 4. **Execution History (Collapsed by default)** — Linked thread, worktree path, Goal ID/turns, Constellation, links.
public enum WorkDetailView {
    public enum SectionKind: String, Equatable, Sendable {
        case proof
        case blockers
        case subItems
        case executionHistory
    }

    /// Computes the exact ordered sections rendered for `item` (deterministic for unit testing).
    public static func orderedSections(for item: FlowWorkItemModel) -> [SectionKind] {
        var sections: [SectionKind] = [.proof]
        if hasActiveBlockerOrWaiting(item) {
            sections.append(.blockers)
        }
        if !item.subItems.isEmpty {
            sections.append(.subItems)
        }
        if hasExecutionHistory(item) {
            sections.append(.executionHistory)
        }
        return sections
    }

    public static func hasActiveBlockerOrWaiting(_ item: FlowWorkItemModel) -> Bool {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        let gs = item.goalStatus?.lowercased() ?? ""
        if item.needsYouCount > 0 || ds == "needs_you" || ds == "blocked" || st == "blocked" {
            return true
        }
        if gs == "needs_human" || gs == "exhausted" || gs == "paused" {
            return true
        }
        if let note = item.blockedNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            return true
        }
        return false
    }

    public static func hasExecutionHistory(_ item: FlowWorkItemModel) -> Bool {
        (item.sessionId?.isEmpty == false)
            || (item.delegateThread?.isEmpty == false)
            || (item.worktreePath?.isEmpty == false)
            || (item.goalId?.isEmpty == false)
            || !item.links.isEmpty
    }

    public static func statusLabel(for item: FlowWorkItemModel) -> String {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        if item.needsYouCount > 0 || ds == "needs_you" { return "Needs you" }
        if ds == "blocked" || st == "blocked" { return "Blocked" }
        if ds == "done" || st == "done" { return "Done" }
        if ds == "canceled" || st == "canceled" { return "Canceled" }
        if ds == "review" || item.hasUnlandedWorktree == true || (item.verified == true && !item.working) {
            return item.verified == true ? "Ready · Verified" : "Ready to review"
        }
        if ds == "working" || item.working { return "Running" }
        if ds == "active" || st == "active" { return "In progress" }
        return "Up next"
    }

    /// Renders full-canvas Proof-First `WorkDetailView` inside `FlowSurfaceView`'s scrollable body.
    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        x: Float,
        bodyTopY: Float,
        width: Float,
        scrollOffset: Float,
        startCursorY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cursorY = startCursorY

        func drawY(_ cy: Float) -> Float { bodyTopY + cy - scrollOffset }

        func appendHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button, isEnabled: Bool = true) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(
                rectPt: clipped,
                action: action,
                accessibilityLabel: label,
                isEnabled: isEnabled,
                region: .slot,
                semantics: semantics
            ))
        }

        // 0. Calm top bar: `← Work` back button | status glyph + label · canonical project name
        let navH: Float = 28
        let navY = drawY(cursorY)
        let backLabel = "← Work"
        let backW = max(72, Float(atlas.measureWidth(text: backLabel, role: .medium, sizePt: 12.0)) + 20)
        let backRect = CGRect(x: CGFloat(x), y: CGFloat(navY), width: CGFloat(backW), height: CGFloat(navH))
        let backHovered = state.hoverPointPt.map { backRect.contains($0) } ?? false
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: backLabel,
            x: x, y: navY, w: backW, h: navH,
            tone: .neutral,
            hovered: backHovered,
            opacity: alpha,
            fontSizePt: 12.0,
            clipPx: clipPx
        )
        appendHit(backRect, action: .workSurfaceAction(.closeWorkDetail), label: "Back to Work list")

        // Right-aligned status badge + canonical project name (monochrome; amber strictly for blocked/needs_you)
        let glyphSpec = WorkSurfaceView.statusGlyph(for: item)
        let stLabel = statusLabel(for: item)
        let proj = item.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rightMeta = proj.isEmpty ? stLabel : "\(stLabel) · \(proj)"
        let availMetaW = max(60, width - backW - 28)
        let fitMeta = atlas.truncateSingleLine(text: rightMeta, role: .medium, sizePt: 11.8, maxWidthPt: CGFloat(availMetaW))
        let metaW = Float(atlas.measureWidth(text: fitMeta, role: .medium, sizePt: 11.8))
        let metaX = x + width - metaW
        let glyphColor: SIMD4<Float> = {
            if glyphSpec.isAmber { return pal.warnAmber }
            if glyphSpec.isVerifiedGreen { return pal.goodGreen }
            return pal.textMuted
        }()
        ctx.drawLine(
            glyphSpec.glyph,
            x: metaX - 15,
            y: navY + 6.5,
            role: .medium, sizePt: 12.0,
            color: glyphColor, opacity: alpha * 0.96, clipPx: clipPx
        )
        ctx.drawLine(
            fitMeta,
            x: metaX,
            y: navY + 7.0,
            role: .medium, sizePt: 11.8,
            color: glyphSpec.isAmber ? mixColor(SIMD4<Float>(0.98, 0.76, 0.42, 0.96), pal.warnAmber, pal.light) : pal.textMuted,
            opacity: alpha * 0.92, clipPx: clipPx
        )
        cursorY += navH + 16

        // Crisp title + optional description
        let titleLines = atlas.wrapLines(
            text: item.title.isEmpty ? "Untitled work" : item.title,
            role: .semibold,
            sizePt: 19.0,
            maxWidthPt: CGFloat(width),
            maxLines: 3
        )
        let titleStartY = drawY(cursorY)
        for ln in titleLines {
            ctx.drawLine(
                ln,
                x: x, y: drawY(cursorY),
                role: .semibold, sizePt: 19.0,
                color: pal.textPrimary, opacity: alpha * 0.98, clipPx: clipPx
            )
            cursorY += 25.5
        }
        ctx.addAXStaticText(
            id: "work-detail:title:\(item.id)",
            region: .slot,
            text: item.title,
            rectPt: CGRect(x: CGFloat(x), y: CGFloat(titleStartY), width: CGFloat(width), height: CGFloat(max(24, titleLines.count * 25))),
            isHeading: true
        )

        if let desc = item.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            cursorY += 4
            let descLines = atlas.wrapLines(
                text: desc,
                role: .regular,
                sizePt: 13.0,
                maxWidthPt: CGFloat(width),
                maxLines: 4
            )
            for ln in descLines {
                ctx.drawLine(
                    ln,
                    x: x, y: drawY(cursorY),
                    role: .regular, sizePt: 13.0,
                    color: pal.textSecondary, opacity: alpha * 0.90, clipPx: clipPx
                )
                cursorY += 18.8
            }
        }
        cursorY += 18

        // =========================================================================
        // 1. PROOF FIRST (Verification receipt, typed proofs, explicit actions)
        // =========================================================================
        UIPrimitives.drawFieldLabel(
            ctx: ctx,
            text: "Proof",
            x: x,
            y: drawY(cursorY),
            opacity: alpha * 0.92,
            clipPx: clipPx
        )
        cursorY += 22

        // 1A. Verification & Blind Audit Receipt (if host check or blind audit exists)
        let hasCheck = (item.goalCheckCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) || item.goalCheckPassed != nil
        let hasAudit = (item.goalAuditVerdict?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let hasOutcomeNote = (item.outcomeNote?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        if hasCheck || hasAudit || hasOutcomeNote {
            cursorY += renderVerificationReceipt(
                ctx: ctx,
                item: item,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx
            )
            cursorY += 12
        }

        // 1B. Typed Proof Outputs (`Diffs / Uncommitted Changes`, `PR`, `Artifacts`, `Previews`)
        let displayProofs = buildDisplayProofs(for: item)
        if !displayProofs.isEmpty {
            let rowH: Float = 46
            let groupH = Float(displayProofs.count) * rowH
            let gy = drawY(cursorY)
            UIPrimitives.drawSettingsGroup(
                ctx: ctx,
                x: x, y: gy, w: width, h: groupH,
                radius: 12, opacity: alpha, clipPx: clipPx
            )
            for (idx, p) in displayProofs.enumerated() {
                let ry = gy + Float(idx) * rowH
                if idx > 0 {
                    UIPrimitives.drawSettingsRowDivider(ctx: ctx, x: x, y: ry, w: width, insetX: 14, opacity: alpha, clipPx: clipPx)
                }
                let kindTag = proofKindLabel(p.rawKind)
                let isPRProof = (p.rawKind == "pullRequest")
                let prURL = isPRProof ? p.proofRef?.url : nil
                let isCommitProof = (p.rawKind == "commits")
                let isWorkingDiffProof = (p.rawKind == "uncommittedChanges")

                let primaryBtnLabel: String? = isPRProof
                    ? (prURL != nil ? "Open PR" : nil)
                    : (p.proofRef != nil ? "Peek" : nil)
                let primaryBtnW: Float = primaryBtnLabel.map {
                    max(62, Float(atlas.measureWidth(text: $0, role: .medium, sizePt: 11.6)) + 20)
                } ?? 0
                let openDiffBtn = (isWorkingDiffProof || isCommitProof) && (p.sessionId?.isEmpty == false)
                let openDiffW: Float = openDiffBtn ? 78 : 0
                let totalBtnW = primaryBtnW + (openDiffBtn && primaryBtnW > 0 ? 6 : 0) + openDiffW
                let textX = x + 14
                let textMaxW = CGFloat(max(44, width - 28 - totalBtnW - 10))

                let fitLabel = atlas.truncateSingleLine(
                    text: p.label.isEmpty ? kindTag : p.label,
                    role: .medium, sizePt: 12.6, maxWidthPt: textMaxW
                )
                ctx.drawLine(
                    fitLabel,
                    x: textX, y: ry + 8,
                    role: .medium, sizePt: 12.6,
                    color: pal.textPrimary, opacity: alpha * 0.96, clipPx: clipPx
                )
                let subLine = p.detail.isEmpty ? kindTag : "\(kindTag) · \(p.detail)"
                let fitSub = atlas.truncateSingleLine(text: subLine, role: .regular, sizePt: 11.2, maxWidthPt: textMaxW)
                ctx.drawLine(
                    fitSub,
                    x: textX, y: ry + 26,
                    role: .regular, sizePt: 11.2,
                    color: pal.textMuted, opacity: alpha * 0.84, clipPx: clipPx
                )

                var bx = x + width - 12 - totalBtnW
                if isPRProof, let urlStr = prURL, let label = primaryBtnLabel {
                    let pRect = CGRect(x: CGFloat(bx), y: CGFloat(ry + 10), width: CGFloat(primaryBtnW), height: 26)
                    let hovered = state.hoverPointPt.map { pRect.contains($0) } ?? false
                    _ = UIPrimitives.drawQuietButton(
                        ctx: ctx, label: label,
                        x: bx, y: ry + 10, w: primaryBtnW, h: 26,
                        tone: .neutral, hovered: hovered,
                        opacity: alpha, fontSizePt: 11.6, clipPx: clipPx
                    )
                    appendHit(pRect, action: .openURL(urlStr), label: "Open pull request \(p.label)")
                    bx += primaryBtnW + 6
                } else if !isPRProof, let ref = p.proofRef, let label = primaryBtnLabel {
                    let pRect = CGRect(x: CGFloat(bx), y: CGFloat(ry + 10), width: CGFloat(primaryBtnW), height: 26)
                    let hovered = state.hoverPointPt.map { pRect.contains($0) } ?? false
                    _ = UIPrimitives.drawQuietButton(
                        ctx: ctx, label: label,
                        x: bx, y: ry + 10, w: primaryBtnW, h: 26,
                        tone: .neutral, hovered: hovered,
                        opacity: alpha, fontSizePt: 11.6, clipPx: clipPx
                    )
                    appendHit(pRect, action: .workSurfaceAction(.peekWorkProof(workId: item.id, proof: ref)), label: "Peek \(p.label)")
                    bx += primaryBtnW + 6
                }
                if openDiffBtn, let sid = p.sessionId {
                    let dRect = CGRect(x: CGFloat(bx), y: CGFloat(ry + 10), width: CGFloat(openDiffW), height: 26)
                    let hovered = state.hoverPointPt.map { dRect.contains($0) } ?? false
                    _ = UIPrimitives.drawQuietButton(
                        ctx: ctx, label: "Open Diffs",
                        x: bx, y: ry + 10, w: openDiffW, h: 26,
                        tone: .subtle, hovered: hovered,
                        opacity: alpha, fontSizePt: 11.6, clipPx: clipPx
                    )
                    let diffAction: HitAction = isCommitProof
                        ? .workSurfaceAction(.openWorkBranchDiffs(sessionId: sid))
                        : .openFlowGoalDiffs(sessionId: sid)
                    appendHit(dRect, action: diffAction, label: "Open Diffs for \(item.title)")
                }
            }
            cursorY += groupH + 14
        } else if !hasCheck && !hasAudit && !hasOutcomeNote {
            // Honest calm empty proof note when work hasn't produced outputs yet
            let emptyProofH: Float = 44
            let gy = drawY(cursorY)
            UIPrimitives.drawSettingsGroup(
                ctx: ctx, x: x, y: gy, w: width, h: emptyProofH,
                radius: 12, opacity: alpha * 0.85, clipPx: clipPx
            )
            let msg = "No proofs yet — run as a Goal in a worktree or link a session to gather diffs and checks."
            let fitMsg = atlas.truncateSingleLine(text: msg, role: .regular, sizePt: 12.0, maxWidthPt: CGFloat(max(60, width - 28)))
            ctx.drawLine(
                fitMsg,
                x: x + 14, y: gy + 15,
                role: .regular, sizePt: 12.0,
                color: pal.textMuted, opacity: alpha * 0.86, clipPx: clipPx
            )
            cursorY += emptyProofH + 14
        }

        // 1C. Explicit Mutating Action Bar (strictly here in WorkDetailView — NEVER on list rows!)
        cursorY += renderActionBar(
            ctx: ctx,
            state: state,
            item: item,
            x: x,
            y: drawY(cursorY),
            width: width,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit
        )
        cursorY += 10

        // 1C-err. Per-item scoped error banner (never leaks to other work items!)
        if let errMsg = state.workErrorsById[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !errMsg.isEmpty {
            let errInnerW = max(60, width - 52)
            let errLines = atlas.wrapLines(text: errMsg, role: .medium, sizePt: 11.6, maxWidthPt: CGFloat(errInnerW), maxLines: 3)
            let errH: Float = max(32, 16 + Float(errLines.count) * 16.0)
            let ey = drawY(cursorY)
            let errFill = mixColor(
                SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.14),
                SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.10),
                pal.light
            )
            let errInk = mixColor(SIMD4<Float>(0.98, 0.56, 0.58, 0.98), pal.badRose, pal.light)
            ctx.addSolidRect(x: x, y: ey, w: width, h: errH, radius: 10, fill: errFill, border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx)
            var lty = ey + 8
            for ln in errLines {
                ctx.drawLine(ln, x: x + 12, y: lty, role: .medium, sizePt: 11.6, color: errInk, opacity: alpha * 0.96, clipPx: clipPx)
                lty += 16.0
            }
            let closeBtnRect = CGRect(x: CGFloat(x + width - 30), y: CGFloat(ey + (errH - 22) * 0.5), width: 22, height: 22)
            ctx.drawLine("×", x: x + width - 23, y: ey + (errH - 16) * 0.5, role: .medium, sizePt: 13.5, color: errInk, opacity: alpha * 0.85, clipPx: clipPx)
            appendHit(closeBtnRect, action: .workSurfaceAction(.dismissWorkError(workId: item.id)), label: "Dismiss error")
            cursorY += errH + 10
        }

        // 1D. Guarded Land-to-Branch confirmation strip (when requested for an unlanded worktree)
        if state.workDetailFinishConfirmOpen && state.workDetailFinishPreviewWorkId == item.id,
           let sid = item.sessionId, !sid.isEmpty {
            cursorY += renderLandConfirmationStrip(
                ctx: ctx,
                state: state,
                workId: item.id,
                sessionId: sid,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cursorY += 14
        } else {
            cursorY += 8
        }

        // =========================================================================
        // 2. BLOCKERS / DECISIONS WAITING (Semantic amber strictly when blocked/waiting)
        // =========================================================================
        if hasActiveBlockerOrWaiting(item) {
            cursorY += renderBlockersSection(
                ctx: ctx,
                state: state,
                item: item,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cursorY += 18
        }

        // =========================================================================
        // 3. SUB-ITEMS (Clean navigable checklist/rows)
        // =========================================================================
        if !item.subItems.isEmpty {
            cursorY += renderSubItemsSection(
                ctx: ctx,
                state: state,
                subItems: item.subItems,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cursorY += 18
        }

        // =========================================================================
        // 4. EXECUTION HISTORY (Collapsed by default)
        // =========================================================================
        if hasExecutionHistory(item) {
            cursorY += renderExecutionHistorySection(
                ctx: ctx,
                state: state,
                item: item,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cursorY += 16
        }

        return cursorY
    }

    // MARK: - Section Helpers

    private struct DisplayProof {
        let rawKind: String
        let label: String
        let detail: String
        let sessionId: String?
        let proofRef: FlowProofRefModel?
    }

    private static func buildDisplayProofs(for item: FlowWorkItemModel) -> [DisplayProof] {
        var out: [DisplayProof] = []
        var hasDiffKind = false
        for p in item.proofs {
            if p.kind == "uncommittedChanges" || p.kind == "commits" {
                hasDiffKind = true
            }
            let detail = p.target ?? p.version ?? ""
            let ref = WorkspaceController.proofRef(from: p, fallbackSessionId: item.sessionId)
            out.append(DisplayProof(
                rawKind: p.kind,
                label: p.label,
                detail: detail,
                sessionId: p.sessionId ?? item.sessionId,
                proofRef: ref
            ))
        }
        if !hasDiffKind, item.hasUnlandedWorktree == true, let sid = item.sessionId, !sid.isEmpty {
            let wtName = item.worktreePath.map { ($0 as NSString).lastPathComponent } ?? "worktree"
            out.insert(DisplayProof(
                rawKind: "commits",
                label: "Worktree branch changes",
                detail: wtName,
                sessionId: sid,
                proofRef: FlowProofRefModel(kind: .branchDiffs, label: "Branch diff", sessionId: sid)
            ), at: 0)
        }
        if out.isEmpty, let direct = item.proof {
            out.append(DisplayProof(
                rawKind: direct.kind.rawValue,
                label: direct.label,
                detail: "",
                sessionId: direct.sessionId,
                proofRef: direct
            ))
        }
        return out
    }

    private static func proofKindLabel(_ rawKind: String) -> String {
        switch rawKind {
        case "uncommittedChanges": return "Diffs"
        case "commits": return "Commits"
        case "pullRequest": return "Pull request"
        case "artifact": return "Artifact"
        case "preview": return "Live preview"
        case "diffs": return "Diffs"
        case "swiftui": return "SwiftUI preview"
        case "simulator": return "Simulator"
        case "constellation": return "Constellation"
        default: return "Proof"
        }
    }

    private static func renderVerificationReceipt(
        ctx: RenderContext,
        item: FlowWorkItemModel,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let padX: Float = 14
        let innerW = max(80, width - padX * 2)

        let checkCmd = item.goalCheckCommand?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let checkOut = item.goalCheckOutput?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasCheckLine = !checkCmd.isEmpty || item.goalCheckPassed != nil
        let hasCheckOut = hasCheckLine && !checkOut.isEmpty

        let auditText: String? = {
            guard let verdict = item.goalAuditVerdict?.trimmingCharacters(in: .whitespacesAndNewlines), !verdict.isEmpty else {
                return nil
            }
            let reviewer = item.goalAuditBackend.map { GoalVerifyBackendChoice(wireValue: $0).displayLabel } ?? "blind auditor"
            if verdict == "approved" { return "Approved by \(reviewer)" }
            if verdict == "changes_required" { return "Changes requested by \(reviewer)" }
            return "Reviewed by \(reviewer)"
        }()

        let outcomeText = item.outcomeNote?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let outcomeLines = outcomeText.isEmpty ? [] : atlas.wrapLines(
            text: outcomeText, role: .regular, sizePt: 12.2, maxWidthPt: CGFloat(innerW), maxLines: 3
        )

        var totalH: Float = 24
        if hasCheckLine { totalH += 18 }
        if hasCheckOut { totalH += 16 }
        if auditText != nil { totalH += (hasCheckLine ? 6 : 0) + 18 }
        if !outcomeLines.isEmpty {
            totalH += (hasCheckLine || auditText != nil ? 8 : 0) + Float(outcomeLines.count) * 17.5
        }

        UIPrimitives.drawSettingsGroup(
            ctx: ctx, x: x, y: y, w: width, h: totalH,
            radius: 12, opacity: alpha, clipPx: clipPx
        )

        var cy = y + 12
        let ix = x + padX

        if hasCheckLine {
            let cDot: SIMD4<Float> = {
                if item.goalCheckPassed == true { return pal.goodGreen }
                if item.goalCheckPassed == false { return pal.badRose }
                return pal.textMuted
            }()
            let prefix = item.goalCheckPassed == true ? "Check passed" : (item.goalCheckPassed == false ? "Check failed" : "Check")
            let line = checkCmd.isEmpty ? prefix : "\(prefix) · \(checkCmd)"
            ctx.addSolidRect(x: ix, y: cy + 5.0, w: 6.0, h: 6.0, radius: 3.0, fill: cDot, opacity: alpha * 0.96, clipPx: clipPx)
            let fit = atlas.truncateSingleLine(text: line, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(max(40, innerW - 14)))
            ctx.drawLine(fit, x: ix + 13, y: cy + 0.5, role: .mono, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
            cy += 18

            if hasCheckOut {
                let fitOut = atlas.truncateSingleLine(text: checkOut, role: .mono, sizePt: 10.6, maxWidthPt: CGFloat(max(40, innerW - 14)))
                ctx.drawLine(fitOut, x: ix + 13, y: cy + 0.5, role: .mono, sizePt: 10.6, color: pal.textMuted, opacity: alpha * 0.86, clipPx: clipPx)
                cy += 16
            }
        }

        if let auditStr = auditText {
            if hasCheckLine { cy += 6 }
            let aDot: SIMD4<Float> = (item.goalAuditVerdict == "approved") ? pal.goodGreen : pal.warnAmber
            ctx.addSolidRect(x: ix, y: cy + 5.0, w: 6.0, h: 6.0, radius: 3.0, fill: aDot, opacity: alpha * 0.96, clipPx: clipPx)
            let fitAudit = atlas.truncateSingleLine(text: auditStr, role: .medium, sizePt: 11.6, maxWidthPt: CGFloat(max(40, innerW - 14)))
            ctx.drawLine(fitAudit, x: ix + 13, y: cy + 0.5, role: .medium, sizePt: 11.6, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: clipPx)
            cy += 18
        }

        if !outcomeLines.isEmpty {
            if hasCheckLine || auditText != nil { cy += 8 }
            for ln in outcomeLines {
                ctx.drawLine(ln, x: ix, y: cy, role: .regular, sizePt: 12.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
                cy += 17.5
            }
        }

        return totalH
    }

    private static func renderActionBar(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool
    ) -> Float {
        let atlas = ctx.atlas
        let isTerminal = WorkspaceState.isTerminalWorkItem(item)
        let isBusy = state.workActionInFlightIds.contains(item.id) || state.workDetailLandingInFlight
        let hasActiveGoal = (item.goalId?.isEmpty == false) && {
            let gs = item.goalStatus?.lowercased() ?? ""
            return gs == "active" || gs == "verifying" || gs == "paused" || gs == "needs_human"
        }()

        struct DetailAction {
            let label: String
            let action: HitAction
            let primary: Bool
            let tone: ButtonTone
            let enabled: Bool
        }

        var actions: [DetailAction] = []
        if !isTerminal && item.hasUnlandedWorktree == true, let sid = item.sessionId, !sid.isEmpty {
            actions.append(DetailAction(
                label: state.workDetailLandingInFlight ? "Landing…" : "Land to Branch",
                action: .workSurfaceAction(.requestLandWorktree(workId: item.id, sessionId: sid)),
                primary: true,
                tone: .neutral,
                enabled: !isBusy
            ))
            actions.append(DetailAction(
                label: "Mark Done",
                action: .workSurfaceAction(.markWorkDone(workId: item.id, expectedRevision: item.revision)),
                primary: false,
                tone: .neutral,
                enabled: !isBusy
            ))
        } else if !isTerminal && !hasActiveGoal && (item.status.lowercased() == "pending" || item.goalId == nil) {
            actions.append(DetailAction(
                label: "Run as Goal in Worktree",
                action: .workSurfaceAction(.openGoalLauncherForWork(workId: item.id, createWorktree: true)),
                primary: true,
                tone: .neutral,
                enabled: !isBusy
            ))
            actions.append(DetailAction(
                label: "Mark Done",
                action: .workSurfaceAction(.markWorkDone(workId: item.id, expectedRevision: item.revision)),
                primary: false,
                tone: .neutral,
                enabled: !isBusy
            ))
        } else if !isTerminal {
            actions.append(DetailAction(
                label: "Mark Done",
                action: .workSurfaceAction(.markWorkDone(workId: item.id, expectedRevision: item.revision)),
                primary: true,
                tone: .neutral,
                enabled: !isBusy
            ))
        } else {
            actions.append(DetailAction(
                label: "Reopen",
                action: .workSurfaceAction(.reopenWorkItem(workId: item.id, expectedRevision: item.revision)),
                primary: false,
                tone: .neutral,
                enabled: !isBusy
            ))
        }

        if !isTerminal {
            if item.snoozedUntil != nil {
                actions.append(DetailAction(
                    label: "Unsnooze",
                    action: .workSurfaceAction(.unsnoozeWorkItem(workId: item.id, expectedRevision: item.revision)),
                    primary: false,
                    tone: .subtle,
                    enabled: !isBusy
                ))
            } else {
                actions.append(DetailAction(
                    label: "Snooze 15m",
                    action: .workSurfaceAction(.snoozeWorkItem(workId: item.id, expectedRevision: item.revision, durationMs: 900_000)),
                    primary: false,
                    tone: .subtle,
                    enabled: !isBusy
                ))
            }
        }

        actions.append(DetailAction(
            label: "Archive",
            action: .workSurfaceAction(.archiveWorkItem(workId: item.id, expectedRevision: item.revision)),
            primary: false,
            tone: .subtle,
            enabled: !isBusy
        ))

        let btnH: Float = 30
        let gap: Float = 8
        var bx = x
        var by = y
        for act in actions {
            let fontRole: FontRole = act.primary ? .semibold : .medium
            let bw = min(width, max(64, Float(atlas.measureWidth(text: act.label, role: fontRole, sizePt: 12.0)) + 24))
            if bx > x && bx + bw > x + width {
                bx = x
                by += btnH + 8
            }
            let rect = CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(bw), height: CGFloat(btnH))
            let hovered = act.enabled && (state.hoverPointPt.map { rect.contains($0) } ?? false)
            if act.primary {
                _ = UIPrimitives.drawPrimaryButton(
                    ctx: ctx, label: act.label,
                    x: bx, y: by, w: bw, h: btnH,
                    enabled: act.enabled, opacity: alpha, clipPx: clipPx
                )
            } else {
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: act.label,
                    x: bx, y: by, w: bw, h: btnH,
                    tone: act.tone, hovered: hovered, enabled: act.enabled,
                    opacity: alpha, fontSizePt: 12.0, clipPx: clipPx
                )
            }
            if canHit {
                let clipped = rect.intersection(hitClipRect)
                if !clipped.isNull, clipped.width >= 4, clipped.height >= 4 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: clipped,
                        action: act.action,
                        accessibilityLabel: "\(act.label) — \(item.title)",
                        isEnabled: act.enabled,
                        region: .slot
                    ))
                }
            }
            bx += bw + gap
        }

        return (by + btnH) - y
    }

    private static func renderLandConfirmationStrip(
        ctx: RenderContext,
        state: WorkspaceState,
        workId: String,
        sessionId: String,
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
        let padX: Float = 14
        let innerW = max(80, width - padX * 2)

        func appendHit(_ rect: CGRect, action: HitAction, label: String, isEnabled: Bool = true) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, isEnabled: isEnabled, region: .slot))
        }

        let summary: String
        let canConfirm: Bool
        if state.workDetailFinishLoading {
            summary = "Inspecting worktree branch and target checkout…"
            canConfirm = false
        } else if let preview = state.workDetailFinishPreview {
            if preview.canFastForward {
                let src = preview.sourceBranch ?? "worktree"
                let base = preview.baseBranch ?? "main"
                let commitsLabel = "\(preview.ahead) \(preview.ahead == 1 ? "commit" : "commits")"
                summary = "Fast-forward \(src) → \(base) (\(commitsLabel)). Target checkout is clean."
                canConfirm = !state.workDetailLandingInFlight
            } else {
                summary = preview.reason ?? "This worktree cannot fast-forward cleanly right now."
                canConfirm = false
            }
        } else {
            summary = "Connect to your host to verify branch state before landing."
            canConfirm = false
        }

        let lines = atlas.wrapLines(text: summary, role: .regular, sizePt: 12.0, maxWidthPt: CGFloat(innerW), maxLines: 3)
        let confirmLabel = state.workDetailLandingInFlight ? "Landing…" : "Confirm Land"
        let confirmW = canConfirm ? min(innerW, max(106, Float(atlas.measureWidth(text: confirmLabel, role: .semibold, sizePt: 12.0)) + 24)) : 0
        let cancelLabel = canConfirm ? "Cancel" : "Dismiss"
        let cancelW: Float = min(innerW, 72)
        let btnsWrap = canConfirm && (confirmW + 8 + cancelW > innerW)
        let btnsH: Float = btnsWrap ? (28 + 6 + 28) : 28
        let cardH: Float = 24 + Float(max(1, lines.count)) * 17.0 + 10 + btnsH
        UIPrimitives.drawSettingsGroup(ctx: ctx, x: x, y: y, w: width, h: cardH, radius: 12, opacity: alpha, clipPx: clipPx)

        var cy = y + 12
        for ln in lines {
            ctx.drawLine(ln, x: x + padX, y: cy, role: .regular, sizePt: 12.0, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
            cy += 17.0
        }
        cy += 10

        var bx = x + padX
        var by = cy
        if canConfirm {
            let cRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx, label: confirmLabel,
                x: bx, y: by, w: confirmW, h: 28,
                enabled: !state.workDetailLandingInFlight, opacity: alpha, clipPx: clipPx
            )
            appendHit(cRect, action: .workSurfaceAction(.confirmLandWorktree(workId: workId, sessionId: sessionId)), label: "Confirm Land to Branch", isEnabled: !state.workDetailLandingInFlight)
            if btnsWrap {
                bx = x + padX
                by += 28 + 6
            } else {
                bx += confirmW + 8
            }
        }
        let cancelRect = UIPrimitives.drawQuietButton(
            ctx: ctx, label: cancelLabel,
            x: bx, y: by, w: cancelW, h: 28,
            tone: .neutral, opacity: alpha, fontSizePt: 11.8, clipPx: clipPx
        )
        appendHit(cancelRect, action: .workSurfaceAction(.cancelLandWorktree), label: cancelLabel)

        return cardH
    }

    private static func renderBlockersSection(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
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

        func appendHit(_ rect: CGRect, action: HitAction, label: String, isEnabled: Bool = true) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, isEnabled: isEnabled, region: .slot))
        }

        UIPrimitives.drawFieldLabel(ctx: ctx, text: "Waiting on you", x: x, y: cy, opacity: alpha * 0.92, clipPx: clipPx)
        cy += 22

        let note = item.blockedNote?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (item.needsYouCount > 0 ? "\(item.needsYouCount) \(item.needsYouCount == 1 ? "decision" : "decisions") waiting in the linked thread." : "Goal is paused or blocked and needs your call.")
        let padX: Float = 14
        let innerW = max(80, width - padX * 2)
        let lines = atlas.wrapLines(text: note, role: .regular, sizePt: 12.4, maxWidthPt: CGFloat(innerW - 16), maxLines: 4)

        let goalId = item.goalId ?? ""
        let gs = item.goalStatus?.lowercased() ?? ""
        let canResumeGoal = !goalId.isEmpty && item.goalRevision != nil && (gs == "needs_human" || gs == "paused")
        let canExtendGoal = !goalId.isEmpty && item.goalRevision != nil && (item.goalCanResume == true || gs == "exhausted" || gs == "needs_human" || gs == "paused")

        struct BlockerAction {
            let label: String
            let action: HitAction
            let tone: ButtonTone
            let axLabel: String
            let width: Float
        }
        var blockerActions: [BlockerAction] = []
        if let sid = item.sessionId, !sid.isEmpty {
            let lbl = "Open Thread"
            let bw = min(innerW, max(92, Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: 11.8)) + 20))
            blockerActions.append(BlockerAction(label: lbl, action: .selectSession(sid), tone: .amber, axLabel: "Open Thread", width: bw))
        }
        if canResumeGoal, let rev = item.goalRevision {
            let lbl = "Resume Goal"
            let bw = min(innerW, max(96, Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: 11.8)) + 20))
            blockerActions.append(BlockerAction(label: lbl, action: .resumeFlowGoal(goalId: goalId, expectedRevision: rev), tone: .neutral, axLabel: "Resume Goal", width: bw))
        }
        if canExtendGoal, let rev = item.goalRevision {
            let lbl = "Continue +5"
            let bw = min(innerW, max(90, Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: 11.8)) + 20))
            blockerActions.append(BlockerAction(
                label: lbl,
                action: .continueFlowGoal(goalId: goalId, addTurns: 5, expectedRevision: rev, shouldChainResume: gs == "needs_human" || gs == "paused"),
                tone: .neutral,
                axLabel: "Continue Goal +5 turns",
                width: bw
            ))
        }

        // Pre-measure wrapped rows so narrow slots (down to 200pt) NEVER clip blocker actions!
        let btnH: Float = 28
        let btnGap: Float = 8
        let rowGap: Float = 6
        var simX: Float = 0
        var btnRows: Int = blockerActions.isEmpty ? 0 : 1
        for ba in blockerActions {
            if simX > 0 && simX + ba.width > innerW {
                simX = 0
                btnRows += 1
            }
            simX += ba.width + btnGap
        }
        let actionsTotalH: Float = btnRows > 0
            ? (10 + Float(btnRows) * btnH + Float(max(0, btnRows - 1)) * rowGap)
            : 0

        let cardH: Float = 24 + Float(max(1, lines.count)) * 18.0 + actionsTotalH
        UIPrimitives.drawSettingsGroup(ctx: ctx, x: x, y: cy, w: width, h: cardH, radius: 12, opacity: alpha, clipPx: clipPx)

        // Semantic amber beacon dot strictly for active blocker/waiting state
        ctx.addSolidRect(
            x: x + padX, y: cy + 17.5, w: 6.5, h: 6.5,
            radius: 3.25, fill: pal.warnAmber,
            opacity: alpha * 0.96, clipPx: clipPx
        )
        var ty = cy + 12
        for ln in lines {
            ctx.drawLine(ln, x: x + padX + 14, y: ty, role: .regular, sizePt: 12.4, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
            ty += 18.0
        }

        if !blockerActions.isEmpty {
            var bx = x + padX
            var by = ty + 10
            for ba in blockerActions {
                if bx > x + padX && bx + ba.width > x + padX + innerW {
                    bx = x + padX
                    by += btnH + rowGap
                }
                let rect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: ba.label,
                    x: bx, y: by, w: ba.width, h: btnH,
                    tone: ba.tone, opacity: alpha, fontSizePt: 11.8, clipPx: clipPx
                )
                appendHit(rect, action: ba.action, label: ba.axLabel)
                bx += ba.width + btnGap
            }
        }

        return (cy + cardH) - y
    }

    private static func renderSubItemsSection(
        ctx: RenderContext,
        state: WorkspaceState,
        subItems: [FlowWorkItemModel],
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

        let doneCount = subItems.filter { WorkspaceState.isTerminalWorkItem($0) }.count
        let header = "Sub-items"
        UIPrimitives.drawFieldLabel(ctx: ctx, text: header, x: x, y: cy, opacity: alpha * 0.92, clipPx: clipPx)
        let headerW = Float(atlas.measureWidth(text: header, role: .medium, sizePt: 11.5))
        ctx.drawLine(
            "\(doneCount) of \(subItems.count) done",
            x: x + headerW + 8, y: cy + 0.3,
            role: .regular, sizePt: 11.2,
            color: pal.textMuted, opacity: alpha * 0.72, clipPx: clipPx
        )
        cy += 22

        let rowH: Float = 38
        let groupH = Float(subItems.count) * rowH
        UIPrimitives.drawSettingsGroup(ctx: ctx, x: x, y: cy, w: width, h: groupH, radius: 12, opacity: alpha, clipPx: clipPx)

        for (idx, sub) in subItems.enumerated() {
            let ry = cy + Float(idx) * rowH
            if idx > 0 {
                UIPrimitives.drawSettingsRowDivider(ctx: ctx, x: x, y: ry, w: width, insetX: 14, opacity: alpha, clipPx: clipPx)
            }
            let rowRect = CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(rowH))
            if state.hoverPointPt.map({ rowRect.contains($0) }) == true {
                let hoverFill = mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.07, 0.07, 0.08, 0.040), pal.light)
                ctx.addSolidRect(x: x + 3, y: ry + 2, w: max(4, width - 6), h: max(4, rowH - 4), radius: 8, fill: hoverFill, opacity: alpha, clipPx: clipPx)
            }

            let g = WorkSurfaceView.statusGlyph(for: sub)
            let gCol: SIMD4<Float> = g.isAmber ? pal.warnAmber : (g.isVerifiedGreen ? pal.goodGreen : (g.isMuted ? pal.textMuted : pal.textSecondary))
            ctx.drawLine(g.glyph, x: x + 14, y: ry + 11.5, role: .medium, sizePt: 12.2, color: gCol, opacity: alpha * 0.94, clipPx: clipPx)

            let sig = WorkSurfaceView.trailingSignal(for: sub)
            let sigW: Float = sig.map { Float(atlas.measureWidth(text: $0, role: .medium, sizePt: 11.0)) + 16 } ?? 12
            let fitTitle = atlas.truncateSingleLine(
                text: sub.title.isEmpty ? "Untitled sub-item" : sub.title,
                role: .regular, sizePt: 12.6,
                maxWidthPt: CGFloat(max(60, width - 34 - sigW - 10))
            )
            let isDone = WorkspaceState.isTerminalWorkItem(sub)
            ctx.drawLine(fitTitle, x: x + 34, y: ry + 11.5, role: .regular, sizePt: 12.6, color: isDone ? pal.textMuted : pal.textPrimary, opacity: alpha * (isDone ? 0.78 : 0.95), clipPx: clipPx)

            if let s = sig {
                let sw = Float(atlas.measureWidth(text: s, role: .medium, sizePt: 11.0))
                let sigColor: SIMD4<Float> = (s == "Verified")
                    ? mixColor(SIMD4<Float>(0.42, 0.88, 0.64, 0.92), pal.goodGreen, pal.light)
                    : pal.textMuted
                ctx.drawLine(s, x: x + width - 14 - sw, y: ry + 12.5, role: .medium, sizePt: 11.0, color: sigColor, opacity: alpha * 0.88, clipPx: clipPx)
            }

            if canHit {
                let clipped = rowRect.intersection(hitClipRect)
                if !clipped.isNull, clipped.width >= 4, clipped.height >= 4 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: clipped,
                        action: .workSurfaceAction(.openWorkDetail(sub.id)),
                        accessibilityLabel: sub.title,
                        region: .slot
                    ))
                }
            }
        }

        return (cy + groupH) - y
    }

    private static func renderExecutionHistorySection(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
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

        func appendHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }

        var parts: [String] = []
        if item.sessionId?.isEmpty == false { parts.append("Thread") }
        if item.worktreePath?.isEmpty == false { parts.append("Worktree") }
        if item.goalId?.isEmpty == false { parts.append(item.goalProgress ?? "Goal") }
        let summaryRight = parts.joined(separator: " · ")

        let bandH: Float = 36
        let bandRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(bandH))
        let hovered = state.hoverPointPt.map { bandRect.contains($0) } ?? false
        let bandFill = mixColor(
            SIMD4<Float>(1, 1, 1, hovered ? 0.056 : 0.032),
            SIMD4<Float>(0.07, 0.07, 0.08, hovered ? 0.052 : 0.030),
            pal.light
        )
        ctx.addSolidRect(x: x, y: cy, w: width, h: bandH, radius: 10, fill: bandFill, opacity: alpha, clipPx: clipPx)
        let chevron = state.workDetailExecutionExpanded ? "▾" : "▸"
        ctx.drawLine(chevron, x: x + 12, y: cy + 9.5, role: .medium, sizePt: 13.0, color: pal.textMuted, opacity: alpha * 0.90, clipPx: clipPx)
        ctx.drawLine("Execution history", x: x + 28, y: cy + 10.0, role: .medium, sizePt: 12.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
        if !summaryRight.isEmpty {
            let maxSumW = max(40, width - 170)
            let fitSum = atlas.truncateSingleLine(text: summaryRight, role: .regular, sizePt: 11.2, maxWidthPt: CGFloat(maxSumW))
            let sw = Float(atlas.measureWidth(text: fitSum, role: .regular, sizePt: 11.2))
            ctx.drawLine(fitSum, x: x + width - 14 - sw, y: cy + 10.8, role: .regular, sizePt: 11.2, color: pal.textMuted, opacity: alpha * 0.86, clipPx: clipPx)
        }
        appendHit(
            bandRect,
            action: .workSurfaceAction(.toggleDetailExecutionHistory),
            label: "Execution history",
            semantics: .switchToggle(isOn: state.workDetailExecutionExpanded)
        )
        cy += bandH + 8

        if state.workDetailExecutionExpanded {
            var rows: [(key: String, value: String, mono: Bool)] = []
            if let sid = item.sessionId, !sid.isEmpty {
                let backendSuffix = item.backend.map { " · \($0)" } ?? ""
                rows.append(("Thread", "\(sid)\(backendSuffix)", true))
            }
            if let wt = item.worktreePath, !wt.isEmpty {
                let home = NSHomeDirectory()
                let shortWt = (!home.isEmpty && wt.hasPrefix(home + "/")) ? ("~" + wt.dropFirst(home.count)) : wt
                rows.append(("Worktree", shortWt, true))
            }
            if let gid = item.goalId, !gid.isEmpty {
                let prog = item.goalProgress.map { " · \($0)" } ?? ""
                rows.append(("Goal", "\(gid)\(prog)", true))
            }

            let rowH: Float = 26
            let innerExecW = max(60, width - 28)
            let threadW: Float = min(innerExecW, 96)
            let constW: Float = min(innerExecW, 104)
            let execBtnsWrap = (threadW + 8 + constW > innerExecW)
            let hasFooterBtns = (item.sessionId?.isEmpty == false)
            let footerBtnsH: Float = hasFooterBtns ? (execBtnsWrap ? (12 + 26 + 6 + 26) : 38) : 0
            let boxH: Float = 16 + Float(rows.count) * rowH + footerBtnsH
            UIPrimitives.drawSettingsGroup(ctx: ctx, x: x, y: cy, w: width, h: boxH, radius: 12, opacity: alpha, clipPx: clipPx)

            var iy = cy + 10
            let keyColW: Float = min(80, innerExecW * 0.38)
            let valX = x + 14 + keyColW
            let valMaxW = CGFloat(max(44, width - 28 - keyColW))
            for r in rows {
                ctx.drawLine(r.key, x: x + 14, y: iy + 3, role: .medium, sizePt: 11.4, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clipPx)
                let fitVal = atlas.truncateSingleLine(text: r.value, role: r.mono ? .mono : .regular, sizePt: 11.2, maxWidthPt: valMaxW)
                ctx.drawLine(fitVal, x: valX, y: iy + 3, role: r.mono ? .mono : .regular, sizePt: 11.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
                iy += rowH
            }

            if let sid = item.sessionId, !sid.isEmpty {
                var bx = x + 14
                var by = iy + 6
                let tRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Open Thread",
                    x: bx, y: by, w: threadW, h: 26,
                    tone: .neutral, opacity: alpha, fontSizePt: 11.6, clipPx: clipPx
                )
                appendHit(tRect, action: .selectSession(sid), label: "Open linked thread")
                if execBtnsWrap {
                    bx = x + 14
                    by += 26 + 6
                } else {
                    bx += threadW + 8
                }
                let cRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Constellation",
                    x: bx, y: by, w: constW, h: 26,
                    tone: .subtle, opacity: alpha, fontSizePt: 11.6, clipPx: clipPx
                )
                appendHit(cRect, action: .openFlowGoalConstellation(sessionId: sid), label: "Open Constellation")
            }

            cy += boxH
        }

        return cy - y
    }
}
