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
        if WorkspaceState.isNeedsYouWorkItem(item) || WorkspaceState.isStuckWorkItem(item) {
            return true
        }
        if ds == "blocked" || st == "blocked" {
            return true
        }
        if gs == "needs_human" || gs == "exhausted" || gs == "paused" {
            return true
        }
        if !(item.blockingDependencies ?? []).isEmpty {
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

    /// True if EITHER the displayed `item` OR the authoritative un-overridden host snapshot
    /// reports unmet `blockingDependencies` — ensuring unconfirmed optimistic local blocker
    /// completions can NEVER unlock Goal launch, Resume Goal, or Continue +5 before host confirmation.
    public static func hasAuthoritativeBlockingDependencies(
        for item: FlowWorkItemModel,
        in state: WorkspaceState
    ) -> Bool {
        if !(item.blockingDependencies ?? []).isEmpty { return true }
        if let snap = state.effectiveFlowSnapshot,
           let raw = state.findRawWorkItem(id: item.id, in: snap),
           !(raw.blockingDependencies ?? []).isEmpty {
            return true
        }
        return false
    }

    public static func statusLabel(for item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> String {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        let nowMs = referenceNowMs ?? Date().timeIntervalSince1970 * 1000.0
        if WorkspaceState.isNeedsYouWorkItem(item) { return "Needs you" }
        if let until = item.snoozedUntil, until > nowMs { return "Snoozed" }
        if WorkspaceState.isStuckWorkItem(item, referenceNowMs: nowMs) { return "Stuck" }
        if ds == "done" || st == "done" { return "Done" }
        if ds == "canceled" || st == "canceled" { return "Canceled" }
        if ds == "working" || item.working { return "Running" }
        if ds == "review" || item.hasUnlandedWorktree == true || (item.verified == true && !item.working) {
            return item.verified == true ? "Ready · Verified" : "Ready to review"
        }
        if ds == "active" || st == "active" { return "In progress" }
        return "Up next"
    }

    /// Returns `true` for live local macOS preview proofs (SwiftUI `#Preview`, `CoreSimulator`,
    /// local Chromium OSR / desktop app previews) that cannot run natively on iOS remote clients.
    public static func isMacOnlyLiveProof(
        rawKind: String,
        artifactKind: String?,
        proofRef: FlowProofRefModel?
    ) -> Bool {
        let rk = rawKind.lowercased()
        if rk == "swiftui" || rk == "simulator" || rk == "preview" || rk == "macapp" || rk == "appwindow" {
            return true
        }
        if let ak = artifactKind?.lowercased(), ak == "swiftui" || ak == "preview" || ak == "visual" {
            return true
        }
        if let refKind = proofRef?.kind {
            switch refKind {
            case .swiftui, .simulator, .preview:
                return true
            default:
                break
            }
        }
        return false
    }

    /// Returns `true` when an artifact proof can actually be rendered inside `NativeSurfaceView`
    /// (`surface`, `document`, `decision`) AND its exact `artifactId` is present locally so `.surface`
    /// never falls back to displaying an unrelated artifact.
    public static func canRenderArtifactInNativeSurface(
        rawKind: String,
        artifactKind: String?,
        proofRef: FlowProofRefModel?,
        state: WorkspaceState
    ) -> Bool {
        let rk = rawKind.lowercased()
        if rk == "file" { return false }
        guard let aid = proofRef?.artifactId, !aid.isEmpty else { return false }
        let localArt = state.spaceArtifacts.first(where: { $0.id == aid })
            ?? (state.demoMode ? state.resolvedSpaceArtifact(id: aid) : nil)
        guard let art = localArt else { return false }
        let ak = (artifactKind ?? art.kind).lowercased()
        return ak == "surface" || ak == "document" || ak == "decision"
    }

    /// Returns `true` when an artifact proof has a valid, supported viewer on the current platform:
    /// - macOS (`supportsLocalDesktopPreviews == true`): allows `swiftui`, `visual`, `preview` in addition to `diff` and locally-present native artifacts.
    /// - iOS (`supportsLocalDesktopPreviews == false`): allows `diff` and locally-present native artifacts (`swiftui`/`visual`/`preview` render as `"Available on Mac"`).
    /// - Never allows `.file` proofs or missing native artifacts to open an unrelated fallback in `.surface`.
    public static func canPreviewArtifactProof(
        rawKind: String,
        artifactKind: String?,
        proofRef: FlowProofRefModel?,
        sessionId: String?,
        state: WorkspaceState
    ) -> Bool {
        let rk = rawKind.lowercased()
        if rk == "file" { return false }
        let resolvedKind = (artifactKind ?? proofRef?.artifactId.flatMap { state.resolvedSpaceArtifact(id: $0)?.kind })?.lowercased()
        if let k = resolvedKind {
            if k == "file" { return false }
            if k == "swiftui" || k == "visual" || k == "preview" {
                return state.supportsLocalDesktopPreviews
            }
            if k == "diff" {
                return sessionId?.isEmpty == false
            }
        }
        return canRenderArtifactInNativeSurface(rawKind: rawKind, artifactKind: artifactKind, proofRef: proofRef, state: state)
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
        canHit: Bool,
        isCompactPhone: Bool? = nil
    ) -> Float {
        let compact = (isCompactPhone ?? state.isCompactPhoneLayout) || !state.supportsLocalDesktopPreviews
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

        // 0. Calm top bar: `← Tasks` / `← Back` button | status glyph + label · canonical project name
        let navH: Float = compact ? 44 : 28
        let navY = drawY(cursorY)
        let hasBackStack = !state.workDetailBackStack.isEmpty
        let backLabel = hasBackStack ? "← Back" : "← Tasks"
        let backFontPt: CGFloat = compact ? 13.0 : 12.0
        let backVisualH: Float = compact ? 34 : 28
        let backVisualY = navY + (navH - backVisualH) * 0.5
        let backW = max(compact ? 88 : 72, Float(atlas.measureWidth(text: backLabel, role: .medium, sizePt: backFontPt)) + (compact ? 24 : 20))
        let backRect = CGRect(x: CGFloat(x), y: CGFloat(navY), width: CGFloat(backW), height: CGFloat(navH))
        let backHovered = !compact && (state.hoverPointPt.map { backRect.contains($0) } ?? false)
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: backLabel,
            x: x, y: backVisualY, w: backW, h: backVisualH,
            tone: .neutral,
            hovered: backHovered,
            opacity: alpha,
            fontSizePt: backFontPt,
            clipPx: clipPx
        )
        appendHit(
            backRect,
            action: .workSurfaceAction(.closeWorkDetail),
            label: hasBackStack ? "Back to previous task" : "Back to Tasks"
        )

        // Right-aligned status badge + canonical project name (monochrome; amber strictly for needs_you, coral for stuck)
        let referenceNowMs: Double = {
            if let gen = state.effectiveFlowSnapshot?.generatedAt, gen > 0 { return gen }
            return Date().timeIntervalSince1970 * 1000.0
        }()
        let glyphSpec = WorkSurfaceView.statusGlyph(for: item, referenceNowMs: referenceNowMs)
        let stLabel = statusLabel(for: item, referenceNowMs: referenceNowMs)
        let proj = item.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let rightMeta = proj.isEmpty ? stLabel : "\(stLabel) · \(proj)"
        let metaFontPt: CGFloat = compact ? 12.2 : 11.8
        let availMetaW = max(60, width - backW - 28)
        let fitMeta = atlas.truncateSingleLine(text: rightMeta, role: .medium, sizePt: metaFontPt, maxWidthPt: CGFloat(availMetaW))
        let metaW = Float(atlas.measureWidth(text: fitMeta, role: .medium, sizePt: metaFontPt))
        let metaX = x + width - metaW
        let glyphColor: SIMD4<Float> = {
            if glyphSpec.isAmber { return pal.warnAmber }
            if glyphSpec.isStuckCoral { return WorkSurfaceView.stuckCoralColor(pal: pal) }
            if glyphSpec.isVerifiedGreen { return pal.goodGreen }
            return WorkSurfaceView.quietReadableInk(pal: pal)
        }()
        let metaColor: SIMD4<Float> = {
            if glyphSpec.isAmber { return WorkSurfaceView.needsYouAmberInk(pal: pal) }
            if glyphSpec.isStuckCoral { return WorkSurfaceView.stuckCoralColor(pal: pal) }
            return WorkSurfaceView.quietReadableInk(pal: pal)
        }()
        ctx.drawLine(
            glyphSpec.glyph,
            x: metaX - 15,
            y: navY + (navH - 14.4) * 0.5,
            role: .medium, sizePt: 12.0,
            color: glyphColor, opacity: alpha, clipPx: clipPx
        )
        ctx.drawLine(
            fitMeta,
            x: metaX,
            y: navY + (navH - Float(metaFontPt) * 1.2) * 0.5,
            role: .medium, sizePt: metaFontPt,
            color: metaColor,
            opacity: alpha, clipPx: clipPx
        )
        cursorY += navH + (compact ? 10 : 16)

        // Crisp title + optional description
        let titleLines = atlas.wrapLines(
            text: item.title.isEmpty ? "Untitled work" : item.title,
            role: .semibold,
            sizePt: compact ? 18.0 : 19.0,
            maxWidthPt: CGFloat(width),
            maxLines: 3
        )
        let titleStartY = drawY(cursorY)
        let titleFontPt: CGFloat = compact ? 18.0 : 19.0
        let titleLineStep: Float = compact ? 24.0 : 25.5
        for ln in titleLines {
            ctx.drawLine(
                ln,
                x: x, y: drawY(cursorY),
                role: .semibold, sizePt: titleFontPt,
                color: pal.textPrimary, opacity: alpha * 0.98, clipPx: clipPx
            )
            cursorY += titleLineStep
        }
        ctx.addAXStaticText(
            id: "work-detail:title:\(item.id)",
            region: .slot,
            text: item.title,
            rectPt: CGRect(x: CGFloat(x), y: CGFloat(titleStartY), width: CGFloat(width), height: CGFloat(max(24, titleLines.count * 25))),
            isHeading: true
        )

        if let presence = WorkspaceState.formatWorkLivePresence(item) {
            cursorY += 2
            let fitPres = atlas.truncateSingleLine(text: presence, role: .regular, sizePt: 12.2, maxWidthPt: CGFloat(width))
            ctx.drawLine(
                fitPres,
                x: x, y: drawY(cursorY),
                role: .regular, sizePt: 12.2,
                color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
            )
            cursorY += 18.0
        }

        if let desc = item.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            cursorY += 4
            let descLines = atlas.wrapLines(
                text: desc,
                role: .regular,
                sizePt: 13.0,
                maxWidthPt: CGFloat(width),
                maxLines: compact ? 3 : 4
            )
            for ln in descLines {
                ctx.drawLine(
                    ln,
                    x: x, y: drawY(cursorY),
                    role: .regular, sizePt: 13.0,
                    color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx
                )
                cursorY += 18.8
            }
        }
        cursorY += (compact ? 12 : 18)

        let hasCheck = (item.goalCheckCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) || item.goalCheckPassed != nil
        let hasAudit = (item.goalAuditVerdict?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let hasOutcomeNote = (item.outcomeNote?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)

        func renderPrimaryActionsAndGuards() {
            cursorY += renderActionBar(
                ctx: ctx,
                state: state,
                item: item,
                isCompactPhone: compact,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cursorY += 10

            // Per-item scoped error banner (never leaks to other work items!)
            if let errMsg = state.workErrorsById[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !errMsg.isEmpty {
                let errInnerW = max(60, width - (compact ? 60 : 52))
                let errLines = atlas.wrapLines(text: errMsg, role: .medium, sizePt: 11.6, maxWidthPt: CGFloat(errInnerW), maxLines: 3)
                let errH: Float = max(compact ? 44 : 32, 16 + Float(errLines.count) * 16.0)
                let ey = drawY(cursorY)
                let errFill = mixColor(
                    SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.14),
                    SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.10),
                    pal.light
                )
                let errInk = mixColor(SIMD4<Float>(0.98, 0.56, 0.58, 0.98), pal.badRose, pal.light)
                ctx.addSolidRect(x: x, y: ey, w: width, h: errH, radius: 10, fill: errFill, border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx)
                var lty = ey + (errH - Float(errLines.count) * 16.0) * 0.5
                for ln in errLines {
                    ctx.drawLine(ln, x: x + 12, y: lty, role: .medium, sizePt: 11.6, color: errInk, opacity: alpha * 0.96, clipPx: clipPx)
                    lty += 16.0
                }
                let closeBtnRect = compact
                    ? CGRect(x: CGFloat(x + width - 44), y: CGFloat(ey), width: 44, height: CGFloat(max(44, errH)))
                    : CGRect(x: CGFloat(x + width - 30), y: CGFloat(ey + (errH - 22) * 0.5), width: 22, height: 22)
                ctx.drawLine("×", x: x + width - (compact ? 26 : 23), y: ey + (errH - 16) * 0.5, role: .medium, sizePt: 13.5, color: errInk, opacity: alpha * 0.85, clipPx: clipPx)
                appendHit(closeBtnRect, action: .workSurfaceAction(.dismissWorkError(workId: item.id)), label: "Dismiss error")
                cursorY += errH + 10
            }

            // Guarded Land-to-Branch confirmation strip (strictly bound to workId + sessionId!)
            if state.workDetailFinishConfirmOpen,
               state.workDetailFinishPreviewWorkId == item.id,
               let sid = item.sessionId, !sid.isEmpty {
                let boundSid = state.workDetailFinishPreviewSessionId
                let sessionMatches = (boundSid == nil || boundSid == sid)
                cursorY += renderLandConfirmationStrip(
                    ctx: ctx,
                    state: state,
                    workId: item.id,
                    sessionId: boundSid ?? sid,
                    sessionMatches: sessionMatches,
                    isCompactPhone: compact,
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
        }

        // =========================================================================
        // 1. PROOF FIRST (Verification receipt, typed proofs, explicit actions)
        // On compact phone, hoist the primary action bar cleanly ABOVE the Proofs list
        // (right beneath title + verification receipt) so users never scroll past proofs to act!
        // =========================================================================
        let displayProofs = buildDisplayProofs(for: item, state: state, isCompactPhone: compact)
        if compact {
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
            renderPrimaryActionsAndGuards()
            if !displayProofs.isEmpty || (!hasCheck && !hasAudit && !hasOutcomeNote) {
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Proof",
                    x: x,
                    y: drawY(cursorY),
                    opacity: alpha * 0.92,
                    clipPx: clipPx
                )
                cursorY += 22
            }
        } else {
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
        }

        // 1B. Typed Proof Outputs (`Diffs / Uncommitted Changes`, `PR`, `Artifacts`, `Previews`)
        if !displayProofs.isEmpty {
            let rowH: Float = compact ? 58 : 46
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
                let kindTag = proofKindLabel(p.rawKind, artifactKind: p.artifactKind)
                let displayTitle = formattedProofTitle(p, kindTag: kindTag)
                let displayDetail = formattedProofDetail(p, displayTitle: displayTitle)
                let isPRProof = (p.rawKind == "pullRequest")
                let prURL = isPRProof ? p.proofRef?.url : nil
                let isCommitProof = (p.rawKind == "commits")
                let isWorkingDiffProof = (p.rawKind == "uncommittedChanges")
                let macOnlyUnavailable = !state.supportsLocalDesktopPreviews
                    && isMacOnlyLiveProof(rawKind: p.rawKind, artifactKind: p.artifactKind, proofRef: p.proofRef)
                let isArtifactProof = (p.rawKind == "artifact" || p.rawKind == "file")
                let artifactActionable = !isArtifactProof
                    || canPreviewArtifactProof(
                        rawKind: p.rawKind,
                        artifactKind: p.artifactKind,
                        proofRef: p.proofRef,
                        sessionId: p.sessionId,
                        state: state
                    )

                let textX = x + 14
                let titleFontPt: CGFloat = compact ? 13.4 : 12.6
                let subFontPt: CGFloat = compact ? 11.6 : 11.2
                let titleY = compact ? (ry + 11) : (ry + 8)
                let subY = compact ? (ry + 31) : (ry + 26)

                if macOnlyUnavailable {
                    // Calm, honest remote state on iOS — zero dead button, zero blank viewport!
                    let noteText = "Available on Mac"
                    let noteFontPt: CGFloat = compact ? 11.4 : 11.2
                    let noteW = Float(atlas.measureWidth(text: noteText, role: .medium, sizePt: noteFontPt))
                    let showTrailingNote = (width >= 280)
                    let rightReserve: Float = showTrailingNote ? (noteW + 24) : 14
                    let textMaxW = CGFloat(max(60, width - 28 - rightReserve))

                    let fitLabel = atlas.truncateSingleLine(
                        text: displayTitle,
                        role: .medium, sizePt: titleFontPt, maxWidthPt: textMaxW
                    )
                    ctx.drawLine(
                        fitLabel,
                        x: textX, y: titleY,
                        role: .medium, sizePt: titleFontPt,
                        color: pal.textPrimary, opacity: alpha * 0.90, clipPx: clipPx
                    )
                    let baseSub = displayDetail.isEmpty ? kindTag : "\(kindTag) · \(displayDetail)"
                    let subLine = showTrailingNote ? baseSub : "\(baseSub) · \(noteText)"
                    let fitSub = atlas.truncateSingleLine(text: subLine, role: .regular, sizePt: subFontPt, maxWidthPt: textMaxW)
                    ctx.drawLine(
                        fitSub,
                        x: textX, y: subY,
                        role: .regular, sizePt: subFontPt,
                        color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                    )
                    if showTrailingNote {
                        ctx.drawLine(
                            noteText,
                            x: x + width - 14 - noteW,
                            y: ry + (rowH - Float(noteFontPt) * 1.2) * 0.5,
                            role: .medium, sizePt: noteFontPt,
                            color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                        )
                    }
                    ctx.addAXStaticText(
                        id: "work-detail:proof-mac-only:\(item.id):\(idx)",
                        region: .slot,
                        text: "\(displayTitle) — Available on Mac",
                        rectPt: CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(rowH))
                    )
                    continue
                }

                if compact {
                    // Touch-first compact phone proof row: ONE clear action pill + full 58pt row tap (zero button clusters!)
                    var singleAction: (label: String, hitAction: HitAction, axLabel: String)? = nil
                    if isPRProof, let urlStr = prURL {
                        singleAction = ("Open PR", .openURL(urlStr), "Open pull request \(displayTitle)")
                    } else if isCommitProof, let sid = p.sessionId, !sid.isEmpty {
                        singleAction = ("Open Diffs", .workSurfaceAction(.openWorkBranchDiffs(sessionId: sid)), "Open Diffs for \(item.title)")
                    } else if isWorkingDiffProof, let sid = p.sessionId, !sid.isEmpty {
                        // Route uncommitted-change proofs through Work proof peek so Flow + WorkDetail stay in the unwind stack!
                        let diffRef = FlowProofRefModel(kind: .diffs, label: displayTitle, sessionId: sid)
                        singleAction = ("Open Diffs", .workSurfaceAction(.peekWorkProof(workId: item.id, proof: diffRef)), "Open Diffs for \(item.title)")
                    } else if artifactActionable, let ref = p.proofRef {
                        singleAction = ("View", .workSurfaceAction(.peekWorkProof(workId: item.id, proof: ref)), "View \(displayTitle)")
                    }

                    let btnVisualH: Float = 32
                    let btnW: Float = singleAction.map {
                        max(68, Float(atlas.measureWidth(text: $0.label, role: .medium, sizePt: 12.0)) + 22)
                    } ?? 0
                    let textMaxW = CGFloat(max(60, width - 28 - (btnW > 0 ? btnW + 12 : 0)))

                    let fitLabel = atlas.truncateSingleLine(
                        text: displayTitle,
                        role: .medium, sizePt: titleFontPt, maxWidthPt: textMaxW
                    )
                    ctx.drawLine(
                        fitLabel,
                        x: textX, y: titleY,
                        role: .medium, sizePt: titleFontPt,
                        color: pal.textPrimary, opacity: alpha * 0.96, clipPx: clipPx
                    )
                    let subLine = displayDetail.isEmpty ? kindTag : "\(kindTag) · \(displayDetail)"
                    let fitSub = atlas.truncateSingleLine(text: subLine, role: .regular, sizePt: subFontPt, maxWidthPt: textMaxW)
                    ctx.drawLine(
                        fitSub,
                        x: textX, y: subY,
                        role: .regular, sizePt: subFontPt,
                        color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                    )

                    if let act = singleAction {
                        let bx = x + width - 12 - btnW
                        let by = ry + (rowH - btnVisualH) * 0.5
                        _ = UIPrimitives.drawQuietButton(
                            ctx: ctx, label: act.label,
                            x: bx, y: by, w: btnW, h: btnVisualH,
                            tone: .neutral, hovered: false,
                            opacity: alpha, fontSizePt: 12.0, clipPx: clipPx
                        )
                        // Entire 58pt proof row is a single comfortable touch target
                        let fullRowRect = CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(rowH))
                        appendHit(fullRowRect, action: act.hitAction, label: act.axLabel)
                    }
                    continue
                }

                // Desktop / wide canvas proof row: ONE clear action per row (zero redundant `[Peek]` + `Open Diffs` fork!)
                var desktopAction: (label: String, hitAction: HitAction, axLabel: String)? = nil
                if isPRProof, let urlStr = prURL {
                    desktopAction = ("Open PR", .openURL(urlStr), "Open pull request \(p.label)")
                } else if isWorkingDiffProof || isCommitProof {
                    if let ref = p.proofRef {
                        desktopAction = ("Peek", .workSurfaceAction(.peekWorkProof(workId: item.id, proof: ref)), "Peek \(p.label)")
                    } else if let sid = p.sessionId, !sid.isEmpty {
                        let ref = FlowProofRefModel(kind: isCommitProof ? .branchDiffs : .diffs, label: displayTitle, sessionId: sid)
                        desktopAction = ("Peek", .workSurfaceAction(.peekWorkProof(workId: item.id, proof: ref)), "Peek \(p.label)")
                    }
                } else if artifactActionable, let ref = p.proofRef {
                    desktopAction = ("Peek", .workSurfaceAction(.peekWorkProof(workId: item.id, proof: ref)), "Peek \(p.label)")
                }

                let primaryBtnW: Float = desktopAction.map {
                    max(62, Float(atlas.measureWidth(text: $0.label, role: .medium, sizePt: 11.6)) + 20)
                } ?? 0
                let textMaxW = CGFloat(max(44, width - 28 - primaryBtnW - (primaryBtnW > 0 ? 10 : 0)))

                let fitLabel = atlas.truncateSingleLine(
                    text: displayTitle,
                    role: .medium, sizePt: titleFontPt, maxWidthPt: textMaxW
                )
                ctx.drawLine(
                    fitLabel,
                    x: textX, y: titleY,
                    role: .medium, sizePt: titleFontPt,
                    color: pal.textPrimary, opacity: alpha * 0.96, clipPx: clipPx
                )
                let subLine = displayDetail.isEmpty ? kindTag : "\(kindTag) · \(displayDetail)"
                let fitSub = atlas.truncateSingleLine(text: subLine, role: .regular, sizePt: subFontPt, maxWidthPt: textMaxW)
                ctx.drawLine(
                    fitSub,
                    x: textX, y: subY,
                    role: .regular, sizePt: subFontPt,
                    color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                )

                if let act = desktopAction {
                    let bx = x + width - 12 - primaryBtnW
                    let pRect = CGRect(x: CGFloat(bx), y: CGFloat(ry + 10), width: CGFloat(primaryBtnW), height: 26)
                    let hovered = state.hoverPointPt.map { pRect.contains($0) } ?? false
                    _ = UIPrimitives.drawQuietButton(
                        ctx: ctx, label: act.label,
                        x: bx, y: ry + 10, w: primaryBtnW, h: 26,
                        tone: .neutral, hovered: hovered,
                        opacity: alpha, fontSizePt: 11.6, clipPx: clipPx
                    )
                    appendHit(pRect, action: act.hitAction, label: act.axLabel)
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
                color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
            )
            cursorY += emptyProofH + 14
        }

        // 1C. Explicit Mutating Action Bar on Desktop (strictly here in WorkDetailView — NEVER on list rows!)
        if !compact {
            renderPrimaryActionsAndGuards()
        }

        // =========================================================================
        // 2. BLOCKERS / DECISIONS WAITING (Semantic amber strictly when blocked/waiting)
        // =========================================================================
        if hasActiveBlockerOrWaiting(item) {
            cursorY += renderBlockersSection(
                ctx: ctx,
                state: state,
                item: item,
                referenceNowMs: referenceNowMs,
                isCompactPhone: compact,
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
                isCompactPhone: compact,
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
                isCompactPhone: compact,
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

        // Generous bottom scroll clearance on compact phone so WorkDetail scrolls cleanly above the floating Sky Capsule
        if compact {
            cursorY += 108
        }

        return cursorY
    }

    // MARK: - Section Helpers

    private struct DisplayProof {
        let rawKind: String
        let artifactKind: String?
        let label: String
        let detail: String
        let sessionId: String?
        let proofRef: FlowProofRefModel?
    }

    private static func buildDisplayProofs(
        for item: FlowWorkItemModel,
        state: WorkspaceState,
        isCompactPhone: Bool
    ) -> [DisplayProof] {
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
                artifactKind: p.artifactKind,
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
                artifactKind: nil,
                label: "Worktree branch changes",
                detail: wtName,
                sessionId: sid,
                proofRef: FlowProofRefModel(kind: .branchDiffs, label: "Branch diff", sessionId: sid)
            ), at: 0)
        }
        if out.isEmpty, let direct = item.proof {
            out.append(DisplayProof(
                rawKind: direct.kind.rawValue,
                artifactKind: direct.artifactKind,
                label: direct.label,
                detail: "",
                sessionId: direct.sessionId,
                proofRef: direct
            ))
        }

        // Filter unactionable raw-UUID artifact links with no viewer on compact phone / iOS,
        // and stably prioritize actionable proofs above non-actionable / Mac-only proofs!
        var actionable: [DisplayProof] = []
        var secondary: [DisplayProof] = []
        let remoteOrCompact = isCompactPhone || !state.supportsLocalDesktopPreviews
        for p in out {
            let isPR = (p.rawKind == "pullRequest")
            let isDiffOrCommit = (p.rawKind == "uncommittedChanges" || p.rawKind == "commits")
            let isArtifactOrFile = (p.rawKind == "artifact" || p.rawKind == "file")
            let macOnly = !state.supportsLocalDesktopPreviews
                && isMacOnlyLiveProof(rawKind: p.rawKind, artifactKind: p.artifactKind, proofRef: p.proofRef)
            let isActionable: Bool = {
                if macOnly { return false }
                if isPR { return p.proofRef?.url != nil }
                if isDiffOrCommit { return p.sessionId?.isEmpty == false }
                if isArtifactOrFile {
                    return canPreviewArtifactProof(
                        rawKind: p.rawKind,
                        artifactKind: p.artifactKind,
                        proofRef: p.proofRef,
                        sessionId: p.sessionId,
                        state: state
                    )
                }
                return p.proofRef != nil
            }()
            if isActionable {
                actionable.append(p)
            } else {
                let rawTrim = p.label.trimmingCharacters(in: .whitespacesAndNewlines)
                let isRawUUIDArtifact = isArtifactOrFile && (rawTrim.isEmpty || UUID(uuidString: rawTrim) != nil)
                if remoteOrCompact && isRawUUIDArtifact {
                    continue
                }
                secondary.append(p)
            }
        }
        return actionable + secondary
    }

    private static func proofKindLabel(_ rawKind: String, artifactKind: String? = nil) -> String {
        if let ak = artifactKind?.lowercased() {
            switch ak {
            case "swiftui": return "SwiftUI preview"
            case "preview", "visual": return "Live preview"
            case "file": return "File"
            default: break
            }
        }
        switch rawKind {
        case "uncommittedChanges": return "Diffs"
        case "commits": return "Commits"
        case "pullRequest": return "Pull request"
        case "artifact": return "Artifact"
        case "file": return "File"
        case "preview": return "Live preview"
        case "diffs": return "Diffs"
        case "swiftui": return "SwiftUI preview"
        case "simulator": return "Simulator"
        case "constellation": return "Constellation"
        default: return "Proof"
        }
    }

    /// Formats a proof title cleanly: turns GitHub PR URLs into `PR #N · org/repo` and replaces raw
    /// 36-char UUIDs with a compact `<Kind> · <short8>` label so raw UUIDs never clutter the proof card.
    public static func formattedProofTitle(rawKind: String, rawLabel: String, kindTag: String) -> String {
        let raw = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return kindTag }
        if rawKind == "pullRequest", let url = URL(string: raw), let host = url.host {
            let comps = url.pathComponents.filter { $0 != "/" }
            if comps.count >= 4 && comps[2] == "pull" {
                return "PR #\(comps[3]) · \(comps[0])/\(comps[1])"
            }
            return "\(host)\(url.path)"
        }
        if UUID(uuidString: raw) != nil {
            return "\(kindTag) · \(raw.prefix(8).lowercased())"
        }
        return raw
    }

    private static func formattedProofTitle(_ p: DisplayProof, kindTag: String) -> String {
        formattedProofTitle(rawKind: p.rawKind, rawLabel: p.label, kindTag: kindTag)
    }

    private static func formattedProofDetail(_ p: DisplayProof, displayTitle: String) -> String {
        let raw = p.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if raw == p.label || raw == displayTitle {
            if p.rawKind == "pullRequest", let url = URL(string: raw), let host = url.host {
                return host
            }
            return ""
        }
        if UUID(uuidString: raw) != nil {
            return ""
        }
        if p.rawKind == "commits" && raw.hasPrefix("/") {
            return (raw as NSString).lastPathComponent
        }
        return raw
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
        let outcomeIndent: Float = (hasCheckLine || auditText != nil) ? 13 : 0
        let outcomeMaxW = max(60, innerW - outcomeIndent)
        let outcomeLines = outcomeText.isEmpty ? [] : atlas.wrapLines(
            text: outcomeText, role: .regular, sizePt: 12.2, maxWidthPt: CGFloat(outcomeMaxW), maxLines: 3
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
            let prefixDisplay = checkCmd.isEmpty ? prefix : "\(prefix) · "
            ctx.addSolidRect(x: ix, y: cy + 5.0, w: 6.0, h: 6.0, radius: 3.0, fill: cDot, opacity: alpha * 0.96, clipPx: clipPx)
            let availLineW = max(40, innerW - 14)
            let fitPrefix = atlas.truncateSingleLine(text: prefixDisplay, role: .medium, sizePt: 11.6, maxWidthPt: CGFloat(availLineW))
            let prefixW = Float(atlas.measureWidth(text: fitPrefix, role: .medium, sizePt: 11.6))
            ctx.drawLine(fitPrefix, x: ix + 13, y: cy + 0.5, role: .medium, sizePt: 11.6, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
            if !checkCmd.isEmpty && availLineW - prefixW > 32 {
                let fitCmd = atlas.truncateSingleLine(text: checkCmd, role: .mono, sizePt: 11.0, maxWidthPt: CGFloat(availLineW - prefixW))
                ctx.drawLine(fitCmd, x: ix + 13 + prefixW, y: cy + 1.0, role: .mono, sizePt: 11.0, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
            }
            cy += 18

            if hasCheckOut {
                let fitOut = atlas.truncateSingleLine(text: checkOut, role: .mono, sizePt: 10.6, maxWidthPt: CGFloat(max(40, innerW - 14)))
                ctx.drawLine(fitOut, x: ix + 13, y: cy + 0.5, role: .mono, sizePt: 10.6, color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx)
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
                ctx.drawLine(ln, x: ix + outcomeIndent, y: cy, role: .regular, sizePt: 12.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
                cy += 17.5
            }
        }

        return totalH
    }

    private static func renderActionBar(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        isCompactPhone: Bool,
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
        let isRunning = item.working || item.derivedState.lowercased() == "working"
        let hasBlockingDeps = hasAuthoritativeBlockingDependencies(for: item, in: state)
        // Only treat an item as having an existing delegatable thread when `delegateThread` is explicitly claimed
        // (never suppress worktree creation merely because `sessionId != nil` without `delegateThread`!).
        let hasExistingDelegate = (item.delegateThread?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let goalId = item.goalId ?? ""
        let gs = item.goalStatus?.lowercased() ?? ""
        let canResumeGoal = !hasBlockingDeps && !goalId.isEmpty && item.goalRevision != nil && (gs == "needs_human" || gs == "paused")

        if !isTerminal && !isRunning && item.hasUnlandedWorktree == true, let sid = item.sessionId, !sid.isEmpty {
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
        } else if !isTerminal && isCompactPhone && canResumeGoal, let rev = item.goalRevision {
            actions.append(DetailAction(
                label: "Resume Goal",
                action: .resumeFlowGoal(goalId: goalId, expectedRevision: rev),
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
        } else if !isTerminal && !item.isMilestone && !hasActiveGoal && !hasBlockingDeps && (item.status.lowercased() == "pending" || item.goalId == nil) {
            if hasExistingDelegate {
                actions.append(DetailAction(
                    label: "Start Goal",
                    action: .workSurfaceAction(.openGoalLauncherForWork(workId: item.id, createWorktree: false)),
                    primary: true,
                    tone: .neutral,
                    enabled: !isBusy
                ))
            } else {
                actions.append(DetailAction(
                    label: "Run as Goal in Worktree",
                    action: .workSurfaceAction(.openGoalLauncherForWork(workId: item.id, createWorktree: true)),
                    primary: true,
                    tone: .neutral,
                    enabled: !isBusy
                ))
            }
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
                    tone: .neutral,
                    enabled: !isBusy
                ))
            } else {
                actions.append(DetailAction(
                    label: "Snooze 15m",
                    action: .workSurfaceAction(.snoozeWorkItem(workId: item.id, expectedRevision: item.revision, durationMs: 900_000)),
                    primary: false,
                    tone: .neutral,
                    enabled: !isBusy
                ))
            }
        }

        actions.append(DetailAction(
            label: "Archive",
            action: .workSurfaceAction(.archiveWorkItem(workId: item.id, expectedRevision: item.revision)),
            primary: false,
            tone: .neutral,
            enabled: !isBusy
        ))

        let btnH: Float = isCompactPhone ? 40 : 30
        let hitRowH: Float = isCompactPhone ? 44 : 30
        let gap: Float = isCompactPhone ? 10 : 8
        let rowGap: Float = isCompactPhone ? 10 : 8
        let fontPt: CGFloat = isCompactPhone ? 13.0 : 12.0
        var bx = x
        var by = y
        for act in actions {
            let fontRole: FontRole = act.primary ? .semibold : .medium
            let bw = min(width, max(isCompactPhone ? 76 : 64, Float(atlas.measureWidth(text: act.label, role: fontRole, sizePt: fontPt)) + (isCompactPhone ? 28 : 24)))
            if bx > x && bx + bw > x + width {
                bx = x
                by += hitRowH + rowGap
            }
            let visualY = by + (hitRowH - btnH) * 0.5
            let hitRect = CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(bw), height: CGFloat(hitRowH))
            let hovered = !isCompactPhone && act.enabled && (state.hoverPointPt.map { hitRect.contains($0) } ?? false)
            if act.primary {
                _ = UIPrimitives.drawPrimaryButton(
                    ctx: ctx, label: act.label,
                    x: bx, y: visualY, w: bw, h: btnH,
                    enabled: act.enabled, opacity: alpha, clipPx: clipPx
                )
            } else {
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: act.label,
                    x: bx, y: visualY, w: bw, h: btnH,
                    tone: act.tone, hovered: hovered, enabled: act.enabled,
                    opacity: alpha, fontSizePt: fontPt, clipPx: clipPx
                )
            }
            if canHit {
                let clipped = hitRect.intersection(hitClipRect)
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

        return (by + hitRowH) - y
    }

    private static func renderLandConfirmationStrip(
        ctx: RenderContext,
        state: WorkspaceState,
        workId: String,
        sessionId: String,
        sessionMatches: Bool,
        isCompactPhone: Bool,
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
        } else if !sessionMatches {
            summary = "Worktree session changed — re-inspecting branch state…"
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
        let btnVisualH: Float = isCompactPhone ? 38 : 28
        let btnHitH: Float = isCompactPhone ? 44 : 28
        let btnRowGap: Float = isCompactPhone ? 8 : 6
        let confirmLabel = state.workDetailLandingInFlight ? "Landing…" : "Confirm Land"
        let confirmW = canConfirm ? min(innerW, max(isCompactPhone ? 124 : 106, Float(atlas.measureWidth(text: confirmLabel, role: .semibold, sizePt: 12.0)) + 26)) : 0
        let cancelLabel = canConfirm ? "Cancel" : "Dismiss"
        let cancelW: Float = min(innerW, isCompactPhone ? 84 : 72)
        let btnsWrap = canConfirm && (confirmW + 8 + cancelW > innerW)
        let btnsH: Float = btnsWrap ? (btnHitH + btnRowGap + btnHitH) : btnHitH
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
            let visualY = by + (btnHitH - btnVisualH) * 0.5
            _ = UIPrimitives.drawPrimaryButton(
                ctx: ctx, label: confirmLabel,
                x: bx, y: visualY, w: confirmW, h: btnVisualH,
                enabled: !state.workDetailLandingInFlight, opacity: alpha, clipPx: clipPx
            )
            appendHit(
                CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(confirmW), height: CGFloat(btnHitH)),
                action: .workSurfaceAction(.confirmLandWorktree(workId: workId, sessionId: sessionId)),
                label: "Confirm Land to Branch",
                isEnabled: !state.workDetailLandingInFlight
            )
            if btnsWrap {
                bx = x + padX
                by += btnHitH + btnRowGap
            } else {
                bx += confirmW + 8
            }
        }
        let cancelVisualY = by + (btnHitH - btnVisualH) * 0.5
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx, label: cancelLabel,
            x: bx, y: cancelVisualY, w: cancelW, h: btnVisualH,
            tone: .neutral, opacity: alpha, fontSizePt: isCompactPhone ? 12.4 : 11.8, clipPx: clipPx
        )
        appendHit(
            CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(cancelW), height: CGFloat(btnHitH)),
            action: .workSurfaceAction(.cancelLandWorktree),
            label: cancelLabel
        )

        return cardH
    }

    private static func renderBlockersSection(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        referenceNowMs: Double,
        isCompactPhone: Bool,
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

        let isNeedsYou = WorkspaceState.isNeedsYouWorkItem(item)
        let isSnoozed = !isNeedsYou && (item.snoozedUntil.map { $0 > referenceNowMs } ?? false)
        let isStuck = !isNeedsYou && !isSnoozed && WorkspaceState.isStuckWorkItem(item, referenceNowMs: referenceNowMs)
        let sectionTitle = isNeedsYou ? "Waiting on you" : (isStuck ? "Stuck" : (isSnoozed ? "Snoozed" : "Paused"))
        UIPrimitives.drawFieldLabel(ctx: ctx, text: sectionTitle, x: x, y: cy, opacity: alpha * 0.92, clipPx: clipPx)
        cy += 22

        let rawNote = item.blockedNote?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawReason = item.stuckReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let note: String = {
            if let r = rawReason, !r.isEmpty, let n = rawNote, !n.isEmpty, r != n {
                return "\(r) — \(n)"
            }
            if let r = rawReason, !r.isEmpty { return r }
            if let n = rawNote, !n.isEmpty { return n }
            if item.needsYouCount > 0 {
                return "\(item.needsYouCount) \(item.needsYouCount == 1 ? "decision" : "decisions") waiting in the linked thread."
            }
            if !(item.blockingDependencies ?? []).isEmpty {
                return "Blocked by dependency."
            }
            return "Goal is paused or blocked and needs your call."
        }()
        let blockingDeps = item.blockingDependencies ?? []
        let padX: Float = 14
        let innerW = max(80, width - padX * 2)
        let lines = atlas.wrapLines(text: note, role: .regular, sizePt: 12.4, maxWidthPt: CGFloat(innerW - 16), maxLines: 4)

        let goalId = item.goalId ?? ""
        let gs = item.goalStatus?.lowercased() ?? ""
        let hasBlockingDeps = hasAuthoritativeBlockingDependencies(for: item, in: state)
        let hasBlockedResumableGoal = hasBlockingDeps && !goalId.isEmpty && (item.goalCanResume == true || gs == "exhausted" || gs == "needs_human" || gs == "paused")
        // Blocked Goals MUST NOT offer Resume Goal or Continue +5 while unmet blocking dependencies remain (including unconfirmed optimistic completions)!
        let canResumeGoal = !hasBlockingDeps && !goalId.isEmpty && item.goalRevision != nil && (gs == "needs_human" || gs == "paused")
        let canExtendGoal = !hasBlockingDeps && !goalId.isEmpty && item.goalRevision != nil && (item.goalCanResume == true || gs == "exhausted" || gs == "needs_human" || gs == "paused")

        struct BlockerAction {
            let label: String
            let action: HitAction
            let tone: ButtonTone
            let axLabel: String
            let width: Float
        }
        let btnFontPt: CGFloat = isCompactPhone ? 12.6 : 11.8
        let btnPadW: Float = isCompactPhone ? 24 : 20
        var blockerActions: [BlockerAction] = []
        if let sid = item.sessionId, !sid.isEmpty {
            let lbl = "Open Thread"
            let bw = min(innerW, max(92, Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: btnFontPt)) + btnPadW))
            blockerActions.append(BlockerAction(label: lbl, action: .selectSession(sid), tone: isNeedsYou ? .amber : .neutral, axLabel: "Open Thread", width: bw))
        }
        if canResumeGoal, let rev = item.goalRevision {
            let lbl = "Resume Goal"
            let bw = min(innerW, max(96, Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: btnFontPt)) + btnPadW))
            blockerActions.append(BlockerAction(label: lbl, action: .resumeFlowGoal(goalId: goalId, expectedRevision: rev), tone: .neutral, axLabel: "Resume Goal", width: bw))
        }
        if canExtendGoal, let rev = item.goalRevision {
            let lbl = "Continue +5"
            let bw = min(innerW, max(90, Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: btnFontPt)) + btnPadW))
            blockerActions.append(BlockerAction(
                label: lbl,
                action: .continueFlowGoal(goalId: goalId, addTurns: 5, expectedRevision: rev, shouldChainResume: gs == "needs_human" || gs == "paused"),
                tone: .neutral,
                axLabel: "Continue Goal +5 turns",
                width: bw
            ))
        }

        // Pre-measure clickable `Waiting on` dependency links when present
        let depRowH: Float = isCompactPhone ? 44 : 28
        let depSectionH: Float = blockingDeps.isEmpty ? 0 : (10 + 18 + Float(blockingDeps.count) * depRowH)
        let blockedGoalHintH: Float = hasBlockedResumableGoal ? 22 : 0

        // Pre-measure wrapped rows so narrow slots (down to 200pt) NEVER clip blocker actions!
        let btnVisualH: Float = isCompactPhone ? 38 : 28
        let btnHitH: Float = isCompactPhone ? 44 : 28
        let btnGap: Float = isCompactPhone ? 10 : 8
        let rowGap: Float = isCompactPhone ? 8 : 6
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
            ? (10 + Float(btnRows) * btnHitH + Float(max(0, btnRows - 1)) * rowGap)
            : 0

        let cardH: Float = 24 + Float(max(1, lines.count)) * 18.0 + depSectionH + blockedGoalHintH + actionsTotalH
        UIPrimitives.drawSettingsGroup(ctx: ctx, x: x, y: cy, w: width, h: cardH, radius: 12, opacity: alpha, clipPx: clipPx)

        // Semantic dot: amber strictly for human needs_you, muted coral strictly for agent stuck, calm monochrome for snoozed/paused
        let beaconDotColor: SIMD4<Float> = isNeedsYou
            ? pal.warnAmber
            : (isStuck ? WorkSurfaceView.stuckCoralColor(pal: pal) : pal.textMuted)
        ctx.addSolidRect(
            x: x + padX, y: cy + 17.5, w: 6.5, h: 6.5,
            radius: 3.25, fill: beaconDotColor,
            opacity: alpha * 0.96, clipPx: clipPx
        )
        var ty = cy + 12
        for ln in lines {
            ctx.drawLine(ln, x: x + padX + 14, y: ty, role: .regular, sizePt: 12.4, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
            ty += 18.0
        }

        if !blockingDeps.isEmpty {
            ty += 10
            ctx.drawLine(
                "Waiting on",
                x: x + padX,
                y: ty,
                role: .medium,
                sizePt: 11.2,
                color: WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            ty += 18
            for dep in blockingDeps {
                let isArchivedDep = (dep.archived == true)
                let dRect = CGRect(x: CGFloat(x + padX), y: CGFloat(ty), width: CGFloat(innerW), height: CGFloat(depRowH))
                let hovered = !isArchivedDep && !isCompactPhone && (state.hoverPointPt.map { dRect.contains($0) } ?? false)
                let rowFill = mixColor(
                    SIMD4<Float>(1, 1, 1, hovered ? 0.075 : 0.040),
                    SIMD4<Float>(0.07, 0.07, 0.08, hovered ? 0.070 : 0.036),
                    pal.light
                )
                let visualH: Float = isCompactPhone ? 36 : 24
                let visualY = ty + (depRowH - visualH) * 0.5
                ctx.addSolidRect(
                    x: x + padX, y: visualY, w: innerW, h: visualH,
                    radius: 8, fill: rowFill,
                    opacity: alpha, clipPx: clipPx
                )
                let dFontPt: CGFloat = isCompactPhone ? 12.6 : 11.8
                let depDisplay = isArchivedDep ? "↳ \(dep.title) (archived)" : "↳ \(dep.title)"
                let fitDep = atlas.truncateSingleLine(
                    text: depDisplay,
                    role: isArchivedDep ? .regular : .medium,
                    sizePt: dFontPt,
                    maxWidthPt: CGFloat(max(40, innerW - 20))
                )
                ctx.drawLine(
                    fitDep,
                    x: x + padX + 10,
                    y: visualY + (visualH - Float(dFontPt) * 1.2) * 0.5,
                    role: isArchivedDep ? .regular : .medium,
                    sizePt: dFontPt,
                    color: isArchivedDep ? WorkSurfaceView.quietReadableInk(pal: pal) : pal.textPrimary,
                    opacity: isArchivedDep ? alpha : alpha * 0.92,
                    clipPx: clipPx
                )
                if !isArchivedDep {
                    appendHit(
                        dRect,
                        action: .workSurfaceAction(.openWorkDetail(dep.id)),
                        label: "Open blocking work item \(dep.title)"
                    )
                }
                ty += depRowH
            }
        }

        if hasBlockedResumableGoal {
            ty += 6
            let hintText = "Waiting on dependencies before resuming"
            let fitHint = atlas.truncateSingleLine(text: hintText, role: .regular, sizePt: 11.4, maxWidthPt: CGFloat(innerW))
            ctx.drawLine(
                fitHint,
                x: x + padX,
                y: ty,
                role: .regular,
                sizePt: 11.4,
                color: WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            ctx.addAXStaticText(
                id: "work-detail:blocked-goal-hint:\(item.id)",
                region: .slot,
                text: hintText,
                rectPt: CGRect(x: CGFloat(x + padX), y: CGFloat(ty), width: CGFloat(innerW), height: 16)
            )
            ty += 16
        }

        if !blockerActions.isEmpty {
            var bx = x + padX
            var by = ty + 10
            for ba in blockerActions {
                if bx > x + padX && bx + ba.width > x + padX + innerW {
                    bx = x + padX
                    by += btnHitH + rowGap
                }
                let visualY = by + (btnHitH - btnVisualH) * 0.5
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: ba.label,
                    x: bx, y: visualY, w: ba.width, h: btnVisualH,
                    tone: ba.tone, opacity: alpha, fontSizePt: btnFontPt, clipPx: clipPx
                )
                appendHit(
                    CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(ba.width), height: CGFloat(btnHitH)),
                    action: ba.action,
                    label: ba.axLabel
                )
                bx += ba.width + btnGap
            }
        }

        return (cy + cardH) - y
    }

    private static func renderSubItemsSection(
        ctx: RenderContext,
        state: WorkspaceState,
        subItems: [FlowWorkItemModel],
        isCompactPhone: Bool,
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
            color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
        )
        cy += 22

        let rowH: Float = isCompactPhone ? 52 : 38
        let groupH = Float(subItems.count) * rowH
        UIPrimitives.drawSettingsGroup(ctx: ctx, x: x, y: cy, w: width, h: groupH, radius: 12, opacity: alpha, clipPx: clipPx)

        for (idx, sub) in subItems.enumerated() {
            let ry = cy + Float(idx) * rowH
            if idx > 0 {
                UIPrimitives.drawSettingsRowDivider(ctx: ctx, x: x, y: ry, w: width, insetX: 14, opacity: alpha, clipPx: clipPx)
            }
            let rowRect = CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(rowH))
            if !isCompactPhone, state.hoverPointPt.map({ rowRect.contains($0) }) == true {
                let hoverFill = mixColor(SIMD4<Float>(1, 1, 1, 0.045), SIMD4<Float>(0.07, 0.07, 0.08, 0.040), pal.light)
                ctx.addSolidRect(x: x + 3, y: ry + 2, w: max(4, width - 6), h: max(4, rowH - 4), radius: 8, fill: hoverFill, opacity: alpha, clipPx: clipPx)
            }

            let g = WorkSurfaceView.statusGlyph(for: sub)
            let gCol: SIMD4<Float> = g.isAmber
                ? pal.warnAmber
                : (g.isStuckCoral ? WorkSurfaceView.stuckCoralColor(pal: pal) : (g.isVerifiedGreen ? pal.goodGreen : (g.isMuted ? pal.textMuted : pal.textSecondary)))
            let glyphPt: CGFloat = isCompactPhone ? 13.0 : 12.2
            ctx.drawLine(g.glyph, x: x + 14, y: ry + (rowH - Float(glyphPt) * 1.2) * 0.5, role: .medium, sizePt: glyphPt, color: gCol, opacity: alpha * 0.94, clipPx: clipPx)

            let sig = WorkSurfaceView.trailingSignal(for: sub)
            let chevReserve: Float = isCompactPhone ? 20 : 0
            let sigFontPt: CGFloat = isCompactPhone ? 11.4 : 11.0
            let sigW: Float = sig.map { Float(atlas.measureWidth(text: $0, role: .medium, sizePt: sigFontPt)) + 16 } ?? 12
            let titleFontPt: CGFloat = isCompactPhone ? 13.2 : 12.6
            let fitTitle = atlas.truncateSingleLine(
                text: sub.title.isEmpty ? "Untitled sub-item" : sub.title,
                role: .regular, sizePt: titleFontPt,
                maxWidthPt: CGFloat(max(60, width - 34 - sigW - chevReserve - 10))
            )
            let isDone = WorkspaceState.isTerminalWorkItem(sub)
            ctx.drawLine(fitTitle, x: x + 34, y: ry + (rowH - Float(titleFontPt) * 1.2) * 0.5, role: .regular, sizePt: titleFontPt, color: isDone ? WorkSurfaceView.quietReadableInk(pal: pal) : pal.textPrimary, opacity: isDone ? alpha : alpha * 0.95, clipPx: clipPx)

            if let s = sig {
                let sw = Float(atlas.measureWidth(text: s, role: .medium, sizePt: sigFontPt))
                let sigColor: SIMD4<Float> = {
                    if g.isStuckCoral { return WorkSurfaceView.stuckCoralColor(pal: pal) }
                    if g.isAmber && s == "Waiting" { return WorkSurfaceView.needsYouAmberInk(pal: pal) }
                    if s == "Verified" { return mixColor(SIMD4<Float>(0.42, 0.88, 0.64, 0.94), pal.goodGreen, pal.light) }
                    return WorkSurfaceView.quietReadableInk(pal: pal)
                }()
                ctx.drawLine(s, x: x + width - 14 - chevReserve - sw, y: ry + (rowH - Float(sigFontPt) * 1.2) * 0.5, role: .medium, sizePt: sigFontPt, color: sigColor, opacity: alpha, clipPx: clipPx)
            }
            if isCompactPhone {
                let chevW = Float(atlas.measureWidth(text: "›", role: .medium, sizePt: 14.5))
                ctx.drawLine("›", x: x + width - 12 - chevW, y: ry + (rowH - 17.4) * 0.5, role: .medium, sizePt: 14.5, color: pal.textMuted, opacity: alpha * 0.52, clipPx: clipPx)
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
        isCompactPhone: Bool,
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

        let bandH: Float = isCompactPhone ? 44 : 36
        let bandRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(bandH))
        let hovered = !isCompactPhone && (state.hoverPointPt.map { bandRect.contains($0) } ?? false)
        let bandFill = mixColor(
            SIMD4<Float>(1, 1, 1, hovered ? 0.056 : 0.032),
            SIMD4<Float>(0.07, 0.07, 0.08, hovered ? 0.052 : 0.030),
            pal.light
        )
        ctx.addSolidRect(x: x, y: cy, w: width, h: bandH, radius: 10, fill: bandFill, opacity: alpha, clipPx: clipPx)
        let chevron = state.workDetailExecutionExpanded ? "▾" : "▸"
        ctx.drawLine(chevron, x: x + 12, y: cy + (bandH - 15.6) * 0.5, role: .medium, sizePt: 13.0, color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx)
        let bandFontPt: CGFloat = isCompactPhone ? 13.0 : 12.2
        ctx.drawLine("Execution history", x: x + 28, y: cy + (bandH - Float(bandFontPt) * 1.2) * 0.5, role: .medium, sizePt: bandFontPt, color: pal.textSecondary, opacity: alpha * 0.94, clipPx: clipPx)
        if !summaryRight.isEmpty {
            let maxSumW = max(40, width - 170)
            let sumFontPt: CGFloat = isCompactPhone ? 11.6 : 11.2
            let fitSum = atlas.truncateSingleLine(text: summaryRight, role: .regular, sizePt: sumFontPt, maxWidthPt: CGFloat(maxSumW))
            let sw = Float(atlas.measureWidth(text: fitSum, role: .regular, sizePt: sumFontPt))
            ctx.drawLine(fitSum, x: x + width - 14 - sw, y: cy + (bandH - Float(sumFontPt) * 1.2) * 0.5, role: .regular, sizePt: sumFontPt, color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx)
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
            let btnVisualH: Float = isCompactPhone ? 36 : 26
            let btnHitH: Float = isCompactPhone ? 44 : 26
            let btnRowGap: Float = isCompactPhone ? 8 : 6
            let threadW: Float = min(innerExecW, isCompactPhone ? 112 : 96)
            let constW: Float = min(innerExecW, isCompactPhone ? 118 : 104)
            let execBtnsWrap = (threadW + 10 + constW > innerExecW)
            let hasFooterBtns = (item.sessionId?.isEmpty == false)
            let footerBtnsH: Float = hasFooterBtns ? (execBtnsWrap ? (12 + btnHitH + btnRowGap + btnHitH) : (12 + btnHitH)) : 0
            let boxH: Float = 16 + Float(rows.count) * rowH + footerBtnsH
            UIPrimitives.drawSettingsGroup(ctx: ctx, x: x, y: cy, w: width, h: boxH, radius: 12, opacity: alpha, clipPx: clipPx)

            var iy = cy + 10
            let keyColW: Float = min(80, innerExecW * 0.38)
            let valX = x + 14 + keyColW
            let valMaxW = CGFloat(max(44, width - 28 - keyColW))
            for r in rows {
                ctx.drawLine(r.key, x: x + 14, y: iy + 3, role: .medium, sizePt: 11.4, color: WorkSurfaceView.quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx)
                let fitVal = atlas.truncateSingleLine(text: r.value, role: r.mono ? .mono : .regular, sizePt: 11.2, maxWidthPt: valMaxW)
                ctx.drawLine(fitVal, x: valX, y: iy + 3, role: r.mono ? .mono : .regular, sizePt: 11.2, color: pal.textSecondary, opacity: alpha * 0.94, clipPx: clipPx)
                iy += rowH
            }

            if let sid = item.sessionId, !sid.isEmpty {
                var bx = x + 14
                var by = iy + 6
                let tVisY = by + (btnHitH - btnVisualH) * 0.5
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Open Thread",
                    x: bx, y: tVisY, w: threadW, h: btnVisualH,
                    tone: .neutral, opacity: alpha, fontSizePt: isCompactPhone ? 12.2 : 11.6, clipPx: clipPx
                )
                appendHit(
                    CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(threadW), height: CGFloat(btnHitH)),
                    action: .selectSession(sid),
                    label: "Open linked thread"
                )
                if execBtnsWrap {
                    bx = x + 14
                    by += btnHitH + btnRowGap
                } else {
                    bx += threadW + 10
                }
                let cVisY = by + (btnHitH - btnVisualH) * 0.5
                _ = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Constellation",
                    x: bx, y: cVisY, w: constW, h: btnVisualH,
                    tone: .subtle, opacity: alpha, fontSizePt: isCompactPhone ? 12.2 : 11.6, clipPx: clipPx
                )
                appendHit(
                    CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(constW), height: CGFloat(btnHitH)),
                    action: .openFlowGoalConstellation(sessionId: sid),
                    label: "Open Constellation"
                )
            }

            cy += boxH
        }

        return cy - y
    }
}
