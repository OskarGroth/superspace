import Foundation
import CoreGraphics
import simd

/// Pure-Metal, AppKit-free Linear-clarity **Work** projection (`Flow: Work`).
///
/// Enforces Superspace's Design Philosophy & 5 Anti-Slop Bans:
/// - 100% borderless open-canvas layout (zero enclosing pane boxes, zero ALL-CAPS labels, zero shortcut keycaps)
/// - Inline borderless `Status | Project` grouping, quiet `Show done` toggle switch, and 1-line Quick Capture (`Add work…`)
/// - Quiet status rows: monochrome status glyph (`○` / `◐` / `●` amber / `◎` / `✓`), crisp title, subtle project tag,
///   and ONE quiet trailing monochrome signal (ZERO trailing mutating buttons on rows!)
/// - Invisible Entropy Control: running background work collapses into `"Running in background (N)"` by default
/// - Quiet bottom `"Other active sessions (N)"` band for 1-click Promote to Work + Open
public enum WorkSurfaceView {
    public struct StatusGlyphSpec: Equatable, Sendable {
        public let glyph: String
        public let isAmber: Bool
        public let isStuckCoral: Bool
        public let isVerifiedGreen: Bool
        public let isMuted: Bool

        public init(
            glyph: String,
            isAmber: Bool = false,
            isStuckCoral: Bool = false,
            isVerifiedGreen: Bool = false,
            isMuted: Bool = false
        ) {
            self.glyph = glyph
            self.isAmber = isAmber
            self.isStuckCoral = isStuckCoral
            self.isVerifiedGreen = isVerifiedGreen
            self.isMuted = isMuted
        }
    }

    /// Muted coral accent strictly for Stuck items (`#e06c65` Dark Obsidian, `#b83b36` Light Opal; >= 4.5:1 contrast in both themes).
    public static func stuckCoralColor(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.878, 0.424, 0.396, 0.96),
            SIMD4<Float>(0.722, 0.231, 0.212, 0.96),
            pal.light
        )
    }

    /// Semantic warm amber ink strictly for human `needs_you` (`>= 4.5:1` WCAG AA in both Dark Obsidian & Light Opal:
    /// luminous apricot `#fab864` on Dark Obsidian, deep readable amber `#9a4b00` on Light Opal).
    public static func needsYouAmberInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.980, 0.757, 0.420, 0.96),
            SIMD4<Float>(0.604, 0.294, 0.000, 0.98),
            pal.light
        )
    }

    /// Quiet, WCAG-AA readable (>= 4.5:1) monochrome secondary ink for completion rollups (`2/6`, `2/2 ✓`),
    /// completed milestone whispers, and `↳ Waiting on:` dependency lines in both Dark Obsidian & Light Opal.
    /// Always render at full `alpha` without compounding a second dim opacity multiplier.
    public static func quietReadableInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.74, 0.74, 0.78, 0.92),
            SIMD4<Float>(0.28, 0.28, 0.32, 0.94),
            pal.light
        )
    }

    /// Higher-contrast secondary ink for metadata and `↳ Waiting on:` whispers sitting over a selected row tint
    /// (`>= 4.5:1` WCAG AA even over the darkened Light Opal selection surface).
    public static func selectedRowSecondaryInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.82, 0.82, 0.86, 0.96),
            SIMD4<Float>(0.22, 0.22, 0.26, 0.96),
            pal.light
        )
    }

    /// Maps a `FlowWorkItemModel` to its exact calm 4-state status glyph (`●` amber / `●` coral / `◎` / `◐` / `○` / `✓`).
    /// Warm amber is reserved strictly for human `needs_you`; muted coral strictly for agent `stuck`.
    public static func statusGlyph(for item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> StatusGlyphSpec {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        let nowMs = referenceNowMs ?? Date().timeIntervalSince1970 * 1000.0
        if WorkspaceState.isNeedsYouWorkItem(item) {
            return StatusGlyphSpec(glyph: "●", isAmber: true)
        }
        if let until = item.snoozedUntil, until > nowMs {
            return StatusGlyphSpec(glyph: "○", isMuted: true)
        }
        if WorkspaceState.isStuckWorkItem(item, referenceNowMs: nowMs) {
            return StatusGlyphSpec(glyph: "●", isStuckCoral: true)
        }
        if ds == "done" || st == "done" || ds == "canceled" || st == "canceled" {
            return StatusGlyphSpec(glyph: "✓", isMuted: true)
        }
        if ds == "working" || item.working {
            return StatusGlyphSpec(glyph: "◐")
        }
        if ds == "review" || item.hasUnlandedWorktree == true || (item.verified == true && !item.working) {
            return StatusGlyphSpec(glyph: "◎", isVerifiedGreen: item.verified == true)
        }
        if ds == "active" || st == "active" {
            return StatusGlyphSpec(glyph: "◐")
        }
        return StatusGlyphSpec(glyph: "○", isMuted: true)
    }

    /// Computes ONE quiet trailing signal per Work row (zero mutating buttons!).
    public static func trailingSignal(for item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> String? {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        if WorkspaceState.isNeedsYouWorkItem(item) {
            return "Waiting"
        }
        if WorkspaceState.isStuckWorkItem(item, referenceNowMs: referenceNowMs) {
            if let reason = item.stuckReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                return reason
            }
            return "Stuck"
        }
        if item.goalStatus?.lowercased() == "verifying" {
            return "Checking"
        }
        if item.proofs.count > 1 {
            return "\(item.proofs.count) proofs"
        }
        if item.verified == true && !WorkspaceState.isTerminalWorkItem(item) {
            return "Verified"
        }
        if item.proofs.count == 1 {
            return "1 proof"
        }
        if item.working || ds == "working" {
            if let wc = item.activeWorkerCount, wc > 1 {
                return "\(wc) agents"
            }
            let sessionLinks = item.links.filter { $0.kind == "session" }.count
            if sessionLinks > 1 {
                return "\(sessionLinks) agents"
            }
            return "Running"
        }
        if item.hasUnlandedWorktree == true {
            return "Worktree"
        }
        if item.snoozedUntil != nil {
            return "Snoozed"
        }
        if ds == "done" || st == "done" {
            return "Done"
        }
        return nil
    }

    /// Concise relative timestamp for compact phone Work rows (`now`, `2m`, `1h`, `3d`).
    public static func formatCompactRelativeTime(updatedAtMs: Double, referenceNowMs: Double) -> String? {
        guard updatedAtMs > 0 else { return nil }
        let ref = referenceNowMs > 0 ? referenceNowMs : (Date().timeIntervalSince1970 * 1000.0)
        let deltaSec = max(0, (ref - updatedAtMs) / 1000.0)
        if deltaSec < 60 { return "now" }
        let mins = Int(deltaSec / 60.0)
        if mins < 60 { return "\(mins)m" }
        let hrs = Int(deltaSec / 3600.0)
        if hrs < 24 { return "\(hrs)h" }
        let days = Int(deltaSec / 86400.0)
        if days < 30 { return "\(days)d" }
        return "\(max(1, days / 30))mo"
    }

    /// Renders the Work list projection inside `FlowSurfaceView`'s scrollable body area.
    /// Returns the total content height consumed starting from `cursorY`.
    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        snapshot: FlowSnapshotModel,
        x: Float,
        bodyTopY: Float,
        bodyH: Float,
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
        let viewportMinY = bodyTopY - 8
        let viewportMaxY = bodyTopY + bodyH + 8
        let referenceNowMs = snapshot.generatedAt > 0 ? snapshot.generatedAt : (Date().timeIntervalSince1970 * 1000.0)
        state.workRowFramesById.removeAll(keepingCapacity: true)
        state.workViewportHeightPt = bodyH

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

        // 1. Inline calm toolbar: borderless `Status | Project` switcher + quiet `Show done` switch
        let toolbarH: Float = compact ? 44 : 28
        let toolbarY = drawY(cursorY)
        let segH: Float = compact ? 32 : 28
        let segY = toolbarY + (toolbarH - segH) * 0.5
        let segW: Float = min(compact ? 148 : 144, max(120, width * 0.38))
        let groupIdx = (state.workGroupingMode == .status) ? 0 : 1
        let segRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: ["Status", "Project"],
            selectedIndex: groupIdx,
            amberIndex: nil,
            x: x,
            y: segY,
            w: segW,
            h: segH,
            clipPx: clipPx
        )
        if segRects.count == 2 {
            let statusHit = compact
                ? CGRect(x: segRects[0].minX, y: CGFloat(toolbarY), width: segRects[0].width, height: CGFloat(toolbarH))
                : segRects[0]
            let projectHit = compact
                ? CGRect(x: segRects[1].minX, y: CGFloat(toolbarY), width: segRects[1].width, height: CGFloat(toolbarH))
                : segRects[1]
            appendHit(
                statusHit,
                action: .workSurfaceAction(.setGrouping(.status)),
                label: "Group by Status",
                semantics: .tab(selected: groupIdx == 0, groupId: "work-grouping")
            )
            appendHit(
                projectHit,
                action: .workSurfaceAction(.setGrouping(.project)),
                label: "Group by Project",
                semantics: .tab(selected: groupIdx == 1, groupId: "work-grouping")
            )
        }

        // Right-aligned quiet `Show done` boolean toggle switch
        let doneLabel = "Show done"
        let doneFontPt: CGFloat = compact ? 12.2 : 11.5
        let doneLabelW = Float(atlas.measureWidth(text: doneLabel, role: .medium, sizePt: doneFontPt))
        let switchW: Float = compact ? 36 : 32
        let switchH: Float = compact ? 20 : 18
        let toggleTotalW = doneLabelW + 8 + switchW
        let toggleX = x + width - toggleTotalW
        if toggleX >= x + segW + 12 {
            let toggleHitRect = CGRect(
                x: CGFloat(toggleX - 8),
                y: CGFloat(toolbarY),
                width: CGFloat(toggleTotalW + 8),
                height: CGFloat(toolbarH)
            )
            let isHoveringDone = state.hoverPointPt.map { toggleHitRect.contains($0) } ?? false
            ctx.drawLine(
                doneLabel,
                x: toggleX,
                y: toolbarY + (toolbarH - Float(doneFontPt) * 1.2) * 0.5,
                role: .medium,
                sizePt: doneFontPt,
                color: state.workShowDone ? pal.textPrimary : quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            _ = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.workShowDone,
                x: toggleX + doneLabelW + 8,
                y: toolbarY + (toolbarH - switchH) * 0.5,
                w: switchW,
                h: switchH,
                hovered: isHoveringDone,
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(
                toggleHitRect,
                action: .workSurfaceAction(.toggleShowDone),
                label: state.workShowDone ? "Hide done work" : "Show done work",
                semantics: .switchToggle(isOn: state.workShowDone)
            )
        }
        cursorY += toolbarH + (compact ? 10 : 12)

        // 2. Compact 1-line Quick Capture (`+ Add work…` + optional Goal/Worktree/Repo pills when typing)
        let qcStartY = cursorY
        let qcH = renderQuickCapture(
            ctx: ctx,
            state: state,
            snapshot: snapshot,
            x: x,
            y: drawY(cursorY),
            width: width,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit,
            isCompactPhone: compact
        )
        state.workQuickCaptureFrameY = (minY: qcStartY, maxY: qcStartY + qcH)
        cursorY += qcH + 14

        // 2B. Scoped list-level error banner (surfaces rollback/409 errors for items acted on from Work list or after closing Detail)
        let unlinkedSessionIds = Set(snapshot.unlinkedActiveSessions.map(\.sessionId))
        let listErrorEntry: (workId: String, message: String)? = {
            if let sel = state.selectedWorkId,
               let msg = state.workErrorsById[sel]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !msg.isEmpty {
                return (sel, msg)
            }
            for (wid, rawMsg) in state.workErrorsById where !unlinkedSessionIds.contains(wid) {
                let msg = rawMsg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !msg.isEmpty {
                    return (wid, msg)
                }
            }
            return nil
        }()
        if let err = listErrorEntry {
            let errInnerW = max(60, width - (compact ? 60 : 52))
            let errLines = atlas.wrapLines(text: err.message, role: .medium, sizePt: 11.6, maxWidthPt: CGFloat(errInnerW), maxLines: 3)
            let errH: Float = max(compact ? 44 : 32, 16 + Float(errLines.count) * 16.0)
            let ey = drawY(cursorY)
            if ey + errH >= viewportMinY && ey <= viewportMaxY {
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
                appendHit(closeBtnRect, action: .workSurfaceAction(.dismissWorkError(workId: err.workId)), label: "Dismiss error")
            }
            cursorY += errH + 12
        } else {
            cursorY += 2
        }

        // 3. Work Ledger projection groups
        let layout = state.buildWorkProjectionLayout(in: snapshot)
        let hasAnyVisibleWork = !layout.groups.isEmpty || !layout.runningItems.isEmpty || !layout.doneItems.isEmpty
        let hasUnlinked = !snapshot.unlinkedActiveSessions.isEmpty

        if !hasAnyVisibleWork {
            let emptyTop = max(cursorY + 24, (bodyH - 100) * 0.34)
            let msg = "All clear"
            let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 14.8))
            ctx.drawLine(
                msg,
                x: x + max(0, (width - mw) * 0.5),
                y: drawY(emptyTop),
                role: .medium,
                sizePt: 14.8,
                color: pal.textSecondary,
                opacity: alpha * 0.94,
                clipPx: clipPx
            )
            let sub = "Add a work item above or let agents surface what needs your call."
            let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12.0, maxWidthPt: CGFloat(width))
            let subW = Float(atlas.measureWidth(text: fitSub, role: .regular, sizePt: 12.0))
            ctx.drawLine(
                fitSub,
                x: x + max(0, (width - subW) * 0.5),
                y: drawY(emptyTop + 24),
                role: .regular,
                sizePt: 12.0,
                color: quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            cursorY = emptyTop + 62
        } else {
            let showProjectTag = (state.workGroupingMode == .status)
            for group in layout.groups {
                cursorY += renderGroupSection(
                    ctx: ctx,
                    state: state,
                    title: group.title,
                    count: group.items.count,
                    tone: group.tone,
                    projectAltitude: group.projectAltitude,
                    items: group.items,
                    projectRunningItems: group.runningItems,
                    showProjectTag: showProjectTag,
                    referenceNowMs: referenceNowMs,
                    isCompactPhone: compact,
                    x: x,
                    contentCursorY: cursorY,
                    y: drawY(cursorY),
                    width: width,
                    viewportMinY: viewportMinY,
                    viewportMaxY: viewportMaxY,
                    alpha: alpha,
                    clipPx: clipPx,
                    hitClipRect: hitClipRect,
                    canHit: canHit
                )
                cursorY += 16
            }

            // 4. Invisible Entropy Control: Collapsed "Running in background (N)" band (Status grouping only)
            if !layout.runningItems.isEmpty {
                let runningCount = layout.runningItems.count
                let bandH: Float = compact ? 44 : 36
                let bandY = drawY(cursorY)
                if bandY + bandH >= viewportMinY && bandY <= viewportMaxY {
                    let bandRect = CGRect(x: CGFloat(x), y: CGFloat(bandY), width: CGFloat(width), height: CGFloat(bandH))
                    let hovered = state.hoverPointPt.map { bandRect.contains($0) } ?? false
                    let bandFill = mixColor(
                        SIMD4<Float>(1, 1, 1, hovered ? 0.060 : 0.034),
                        SIMD4<Float>(0.07, 0.07, 0.08, hovered ? 0.056 : 0.032),
                        pal.light
                    )
                    ctx.addSolidRect(
                        x: x, y: bandY, w: width, h: bandH,
                        radius: 10, fill: bandFill,
                        border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: clipPx
                    )
                    let chevron = state.collapseRunningWork ? "▸" : "▾"
                    ctx.drawLine(
                        chevron,
                        x: x + 12, y: bandY + (bandH - 15.6) * 0.5,
                        role: .medium, sizePt: 13.0,
                        color: quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                    )
                    let bandFontPt: CGFloat = compact ? 13.0 : 12.2
                    let bandTitle = "Running in background (\(runningCount))"
                    ctx.drawLine(
                        bandTitle,
                        x: x + 28, y: bandY + (bandH - Float(bandFontPt) * 1.2) * 0.5,
                        role: .medium, sizePt: bandFontPt,
                        color: pal.textSecondary, opacity: alpha * 0.94, clipPx: clipPx
                    )
                    let toggleHint = state.collapseRunningWork ? "Show" : "Hide"
                    let hintFontPt: CGFloat = compact ? 12.0 : 11.2
                    let hintW = Float(atlas.measureWidth(text: toggleHint, role: .medium, sizePt: hintFontPt))
                    ctx.drawLine(
                        toggleHint,
                        x: x + width - 14 - hintW, y: bandY + (bandH - Float(hintFontPt) * 1.2) * 0.5,
                        role: .medium, sizePt: hintFontPt,
                        color: quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                    )
                    appendHit(
                        bandRect,
                        action: .workSurfaceAction(.toggleCollapseRunning),
                        label: bandTitle,
                        semantics: .switchToggle(isOn: !state.collapseRunningWork)
                    )
                }
                cursorY += bandH + 6

                if !state.collapseRunningWork {
                    for item in layout.runningItems {
                        cursorY += renderWorkItemAndSubItems(
                            ctx: ctx,
                            state: state,
                            item: item,
                            showProjectTag: showProjectTag,
                            referenceNowMs: referenceNowMs,
                            isCompactPhone: compact,
                            x: x,
                            contentCursorY: cursorY,
                            y: drawY(cursorY),
                            width: width,
                            viewportMinY: viewportMinY,
                            viewportMaxY: viewportMaxY,
                            alpha: alpha,
                            clipPx: clipPx,
                            hitClipRect: hitClipRect,
                            canHit: canHit
                        )
                    }
                }
                cursorY += 12
            }

            // 5. Optional Done section when `Show done` is ON
            if state.workShowDone && !layout.doneItems.isEmpty {
                cursorY += renderGroupSection(
                    ctx: ctx,
                    state: state,
                    title: "Done",
                    count: layout.doneItems.count,
                    tone: .neutral,
                    projectAltitude: nil,
                    items: layout.doneItems,
                    projectRunningItems: [],
                    showProjectTag: showProjectTag,
                    referenceNowMs: referenceNowMs,
                    isCompactPhone: compact,
                    x: x,
                    contentCursorY: cursorY,
                    y: drawY(cursorY),
                    width: width,
                    viewportMinY: viewportMinY,
                    viewportMaxY: viewportMaxY,
                    alpha: alpha,
                    clipPx: clipPx,
                    hitClipRect: hitClipRect,
                    canHit: canHit
                )
                cursorY += 14
            }
        }

        // 6. Quiet Unlinked Active Sessions footer ("Other active sessions (N)")
        if hasUnlinked {
            cursorY += renderUnlinkedSessionsFooter(
                ctx: ctx,
                state: state,
                sessions: snapshot.unlinkedActiveSessions,
                isCompactPhone: compact,
                x: x,
                y: drawY(cursorY),
                width: width,
                viewportMinY: viewportMinY,
                viewportMaxY: viewportMaxY,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cursorY += 14
        }

        // Generous bottom scroll clearance on compact phone so the last Work row scrolls cleanly above the floating Sky Capsule
        if compact {
            cursorY += 108
        }

        return cursorY
    }

    // MARK: - 1-Line Quick Capture

    private static func renderQuickCapture(
        ctx: RenderContext,
        state: WorkspaceState,
        snapshot: FlowSnapshotModel,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isCompactPhone: Bool
    ) -> Float {
        let pal = ctx.pal
        let wellH: Float = isCompactPhone ? 44 : 36
        let trimmed = state.workQuickCaptureText.trimmingCharacters(in: .whitespacesAndNewlines)
        let showOptions = state.workQuickCaptureFocused || !trimmed.isEmpty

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

        let wellRect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(wellH))
        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: x, y: y, w: width, h: wellH,
            focused: state.workQuickCaptureFocused,
            radius: isCompactPhone ? 12 : 10,
            clipPx: clipPx
        )
        if !state.workQuickCaptureFocused, state.hoverPointPt.map({ wellRect.contains($0) }) == true {
            let hoverFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.024),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.022),
                pal.light
            )
            ctx.addSolidRect(
                x: x, y: y, w: width, h: wellH,
                radius: isCompactPhone ? 12 : 10, fill: hoverFill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
        }

        // Leading subtle '+' glyph (single-pass WCAG AA contrast in both Dark Obsidian & Light Opal)
        let plusSize: CGFloat = isCompactPhone ? 15.5 : 14.0
        ctx.drawLine(
            "+",
            x: x + (isCompactPhone ? 14 : 12), y: y + (wellH - Float(plusSize) * 1.15) * 0.5,
            role: .medium, sizePt: plusSize,
            color: state.workQuickCaptureFocused ? pal.textPrimary : quietReadableInk(pal: pal),
            opacity: alpha, clipPx: clipPx
        )

        // Optional inline right-aligned Add CTA when focused/typing
        let addBtnW: Float = showOptions ? (isCompactPhone ? 64 : 56) : 0
        let rightReserve: Float = showOptions ? (addBtnW + 14) : 12
        let textX = x + (isCompactPhone ? 34 : 30)
        let textW = max(60, width - (textX - x) - rightReserve)
        let inputFontPt: CGFloat = isCompactPhone ? 14.0 : 12.8
        let inputLineH: Float = isCompactPhone ? 18.0 : 16.0
        let textRect = CGRect(
            x: CGFloat(textX),
            y: CGFloat(y + (wellH - inputLineH) * 0.5),
            width: CGFloat(textW),
            height: CGFloat(inputLineH)
        )

        let sr = TextEditorRenderer.renderSingleLine(
            ctx: ctx,
            editor: state.workQuickCaptureEditor,
            textRectPt: textRect,
            placeholder: "Add work…",
            placeholderColor: quietReadableInk(pal: pal),
            placeholderOpacity: alpha,
            textColor: pal.textPrimary,
            textOpacity: alpha * 0.96,
            focused: state.workQuickCaptureFocused,
            caretBlinkVisible: state.caretBlinkVisible,
            role: .regular,
            fontSizePt: inputFontPt,
            outerClipPx: clipPx
        )

        let clippedWell = wellRect.intersection(hitClipRect)
        if !state.workQuickCaptureSubmitting && !clippedWell.isNull && clippedWell.height >= 12 {
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: .workQuickCapture,
                kind: .standard,
                title: "Add work",
                placeholder: "Add work…",
                frameRectPt: wellRect,
                textRectPt: textRect,
                caretRectPt: sr.caretRectPt,
                role: .regular,
                fontSizePt: inputFontPt,
                lineHeightPt: inputLineH,
                isMultiline: false,
                scrollX: sr.clampedScrollX,
                scrollY: 0
            ))
        }

        // Register focus hit region before the Add CTA (disabled while submitting so iOS/macOS cannot edit mid-flight)
        if !state.workQuickCaptureSubmitting {
            appendHit(wellRect, action: .workSurfaceAction(.focusQuickCapture), label: "Add work")
        }

        let utf16Count = trimmed.utf16.count
        let exceedsUTF16Limit = utf16Count > WorkspaceState.maxQuickCaptureUTF16Length
        let inlineError: String? = {
            if exceedsUTF16Limit {
                return "Title must be \(WorkspaceState.maxQuickCaptureUTF16Length) characters or fewer (\(utf16Count)/\(WorkspaceState.maxQuickCaptureUTF16Length))."
            }
            if let err = state.workQuickCaptureError?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                return err
            }
            return nil
        }()

        var totalH = wellH
        if showOptions {
            let canSubmit = !trimmed.isEmpty && !exceedsUTF16Limit && !state.workQuickCaptureSubmitting
            let addLabel = state.workQuickCaptureSubmitting ? "…" : "Add"
            let addVisualH: Float = isCompactPhone ? 34 : (wellH - 10)
            let addVisualY = y + (wellH - addVisualH) * 0.5
            let addRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: addLabel,
                x: x + width - addBtnW - 5,
                y: addVisualY,
                w: addBtnW,
                h: addVisualH,
                enabled: canSubmit,
                opacity: alpha,
                clipPx: clipPx
            )
            let addHitRect = isCompactPhone
                ? CGRect(x: addRect.minX - 2, y: CGFloat(y), width: addRect.width + 7, height: CGFloat(wellH))
                : addRect
            appendHit(addHitRect, action: .workSurfaceAction(.submitQuickCapture), label: "Add work item", isEnabled: canSubmit)

            // Quiet option pills directly underneath when focused/typing: `Run as Goal` + `Worktree` + target repo pill
            let chipH: Float = isCompactPhone ? 32 : 24
            let chipRowH: Float = isCompactPhone ? 44 : 24
            let chipGap: Float = isCompactPhone ? 10 : 6
            let rowGap: Float = isCompactPhone ? 6 : 6
            var pillsRowY = y + wellH + 8
            var px = x
            let goalChip = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: "Run as Goal",
                x: px,
                y: pillsRowY + (chipRowH - chipH) * 0.5,
                maxW: min(isCompactPhone ? 160 : 140, width * 0.52),
                selected: state.workQuickCaptureStartGoal,
                amberAccent: false,
                h: chipH,
                clipPx: clipPx
            )
            let goalHit = isCompactPhone
                ? CGRect(x: goalChip.minX, y: CGFloat(pillsRowY), width: max(44, goalChip.width), height: CGFloat(chipRowH))
                : goalChip
            appendHit(
                goalHit,
                action: .workSurfaceAction(.toggleQuickCaptureStartGoal),
                label: "Run as Goal",
                semantics: .switchToggle(isOn: state.workQuickCaptureStartGoal),
                isEnabled: !state.workQuickCaptureSubmitting
            )
            px += Float(goalChip.width) + chipGap

            let wtChip = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: "Worktree",
                x: px,
                y: pillsRowY + (chipRowH - chipH) * 0.5,
                maxW: min(isCompactPhone ? 130 : 110, max(56, (x + width) - px)),
                selected: state.workQuickCaptureCreateWorktree,
                amberAccent: false,
                h: chipH,
                clipPx: clipPx
            )
            let wtHit = isCompactPhone
                ? CGRect(x: wtChip.minX, y: CGFloat(pillsRowY), width: max(44, wtChip.width), height: CGFloat(chipRowH))
                : wtChip
            appendHit(
                wtHit,
                action: .workSurfaceAction(.toggleQuickCaptureWorktree),
                label: "Isolated Worktree",
                semantics: .switchToggle(isOn: state.workQuickCaptureCreateWorktree),
                isEnabled: !state.workQuickCaptureSubmitting
            )
            px += Float(wtChip.width) + chipGap

            let repoOptions = state.quickCaptureRepoOptions(in: snapshot)
            if let activeRepo = state.resolvedQuickCaptureRepo(in: snapshot) {
                let canCycle = repoOptions.count > 1
                let repoLabel = canCycle ? "\(activeRepo.label) ⌄" : activeRepo.label
                let repoFontPt: CGFloat = 11.5
                let rawRepoTextW = Float(ctx.atlas.measureWidth(text: repoLabel, role: .medium, sizePt: repoFontPt))
                let maxRepoW = min(isCompactPhone ? 200 : 210, max(64, width))
                let estRepoW = min(maxRepoW, max(64, rawRepoTextW + 20))
                if px + estRepoW > x + width && px > x {
                    px = x
                    pillsRowY += chipRowH + rowGap
                }
                let availRepoW = min(maxRepoW, max(64, (x + width) - px))
                let fitRepoLabel = ctx.atlas.truncateSingleLine(
                    text: repoLabel,
                    role: .medium,
                    sizePt: repoFontPt,
                    maxWidthPt: CGFloat(max(24, availRepoW - 20))
                )
                let fitRepoW = min(availRepoW, max(44, Float(ctx.atlas.measureWidth(text: fitRepoLabel, role: .medium, sizePt: repoFontPt)) + 20))
                let pillY = pillsRowY + (chipRowH - chipH) * 0.5
                let repoChip = CGRect(x: CGFloat(px), y: CGFloat(pillY), width: CGFloat(fitRepoW), height: CGFloat(chipH))
                let repoHovered = !isCompactPhone && canCycle && (state.hoverPointPt.map { repoChip.contains($0) } ?? false)
                let repoFill = mixColor(
                    SIMD4<Float>(1, 1, 1, repoHovered ? 0.11 : 0.068),
                    SIMD4<Float>(0.07, 0.07, 0.08, repoHovered ? 0.095 : 0.058),
                    pal.light
                )
                ctx.addSolidRect(
                    x: px, y: pillY, w: fitRepoW, h: chipH,
                    radius: chipH * 0.5, fill: repoFill,
                    border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(
                    fitRepoLabel,
                    x: px + 10,
                    y: pillY + (chipH - Float(repoFontPt) * 1.2) * 0.5,
                    role: .medium,
                    sizePt: repoFontPt,
                    color: repoHovered ? pal.textPrimary : quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                let repoHit = isCompactPhone
                    ? CGRect(x: repoChip.minX, y: CGFloat(pillsRowY), width: max(44, repoChip.width), height: CGFloat(chipRowH))
                    : repoChip
                appendHit(
                    repoHit,
                    action: .workSurfaceAction(.cycleQuickCaptureRepo),
                    label: "Target repository: \(activeRepo.label)",
                    isEnabled: canCycle && !state.workQuickCaptureSubmitting
                )
            }
            totalH = (pillsRowY + chipRowH) - y
        }

        if let errText = inlineError {
            let errY = y + totalH + 6
            let fitErr = ctx.atlas.truncateSingleLine(text: errText, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(60, width - 8)))
            let errInk = mixColor(SIMD4<Float>(0.98, 0.54, 0.56, 0.96), pal.badRose, pal.light)
            ctx.drawLine(fitErr, x: x + 4, y: errY, role: .medium, sizePt: 11.2, color: errInk, opacity: alpha * 0.96, clipPx: clipPx)
            totalH += 22
        }

        return totalH
    }

    // MARK: - Group Section & Quiet Status Rows

    private static func renderGroupSection(
        ctx: RenderContext,
        state: WorkspaceState,
        title: String,
        count: Int,
        tone: WorkspaceState.WorkDisplayGroup.Tone,
        projectAltitude: WorkspaceState.WorkProjectAltitudeSummary?,
        items: [FlowWorkItemModel],
        projectRunningItems: [FlowWorkItemModel],
        showProjectTag: Bool,
        referenceNowMs: Double,
        isCompactPhone: Bool,
        x: Float,
        contentCursorY: Float,
        y: Float,
        width: Float,
        viewportMinY: Float,
        viewportMaxY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cy = y
        var localContentY = contentCursorY

        func appendHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }

        if let alt = projectAltitude {
            // Calm borderless 1-line Project Altitude Header (open canvas + whisper hairline, zero boxed cards!)
            let isCollapsed = state.isWorkProjectCollapsed(alt)
            let headerH: Float = isCompactPhone ? 44 : 30
            if cy + headerH >= viewportMinY && cy <= viewportMaxY {
                let headerRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(headerH))
                let hovered = !isCompactPhone && (state.hoverPointPt.map { headerRect.contains($0) } ?? false)
                if hovered {
                    let hFill = mixColor(SIMD4<Float>(1, 1, 1, 0.032), SIMD4<Float>(0.07, 0.07, 0.08, 0.028), pal.light)
                    ctx.addSolidRect(x: x, y: cy, w: width, h: headerH - 2, radius: 8, fill: hFill, opacity: alpha, clipPx: clipPx)
                }

                // Measure right-side signals right-to-left with clean `·` delimiters (zero run-on text!)
                let rightFontPt: CGFloat = isCompactPhone ? 11.4 : 11.2
                let rightY = cy + (headerH - Float(rightFontPt) * 1.2) * 0.5 - 1
                var rightCursorX = x + width - 4
                let delim = " · "
                let delimW = Float(atlas.measureWidth(text: delim, role: .regular, sizePt: rightFontPt))
                var hasTrailingRightSegment = false

                func drawRightDelimiterIfNeeded() {
                    guard hasTrailingRightSegment else { return }
                    rightCursorX -= delimW
                    ctx.drawLine(
                        delim,
                        x: rightCursorX,
                        y: rightY,
                        role: .regular,
                        sizePt: rightFontPt,
                        color: quietReadableInk(pal: pal),
                        opacity: alpha,
                        clipPx: clipPx
                    )
                }

                if alt.stuckCount > 0 {
                    let lbl = "\(alt.stuckCount) stuck"
                    let w = Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: rightFontPt))
                    rightCursorX -= w
                    ctx.drawLine(
                        lbl,
                        x: rightCursorX,
                        y: rightY,
                        role: .medium,
                        sizePt: rightFontPt,
                        color: stuckCoralColor(pal: pal),
                        opacity: alpha * 0.96,
                        clipPx: clipPx
                    )
                    hasTrailingRightSegment = true
                }
                if alt.needsYouCount > 0 {
                    drawRightDelimiterIfNeeded()
                    let lbl = "\(alt.needsYouCount) needs you"
                    let w = Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: rightFontPt))
                    rightCursorX -= w
                    ctx.drawLine(
                        lbl,
                        x: rightCursorX,
                        y: rightY,
                        role: .medium,
                        sizePt: rightFontPt,
                        color: needsYouAmberInk(pal: pal),
                        opacity: alpha,
                        clipPx: clipPx
                    )
                    hasTrailingRightSegment = true
                }

                // Active backends in quiet readable ink with clean `·` delimiter before exception counts
                let backendsText = alt.activeBackends.map(WorkspaceState.formatBackendDisplayName).joined(separator: " · ")
                let leftReserveMin: Float = x + 150
                let delimReserve: Float = hasTrailingRightSegment ? delimW : 0
                if !backendsText.isEmpty && (rightCursorX - delimReserve) > leftReserveMin + 44 {
                    drawRightDelimiterIfNeeded()
                    let maxBackendsW = max(44, rightCursorX - leftReserveMin)
                    let fitBackends = atlas.truncateSingleLine(
                        text: backendsText,
                        role: .regular,
                        sizePt: rightFontPt,
                        maxWidthPt: CGFloat(maxBackendsW)
                    )
                    let bw = Float(atlas.measureWidth(text: fitBackends, role: .regular, sizePt: rightFontPt))
                    rightCursorX -= bw
                    ctx.drawLine(
                        fitBackends,
                        x: rightCursorX,
                        y: rightY,
                        role: .regular,
                        sizePt: rightFontPt,
                        color: quietReadableInk(pal: pal),
                        opacity: alpha,
                        clipPx: clipPx
                    )
                    hasTrailingRightSegment = true
                }
                if hasTrailingRightSegment {
                    rightCursorX -= 10
                }

                // Left: chevron + Project name + quiet completion rollup (`4/6`)
                let chev = isCollapsed ? "▸" : "▾"
                let chevSize: CGFloat = isCompactPhone ? 12.6 : 11.8
                ctx.drawLine(
                    chev,
                    x: x + 4,
                    y: cy + (headerH - Float(chevSize) * 1.2) * 0.5 - 1,
                    role: .medium,
                    sizePt: chevSize,
                    color: quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                let nameFontPt: CGFloat = isCompactPhone ? 13.0 : 12.2
                let rollupStr = alt.totalCount > 0 ? "\(alt.doneCount)/\(alt.totalCount)" : ""
                let rollupW: Float = rollupStr.isEmpty ? 0 : (Float(atlas.measureWidth(text: rollupStr, role: .regular, sizePt: rightFontPt)) + 8)
                let nameX = x + 19
                let maxNameW = max(48, (rightCursorX - nameX) - rollupW - 4)
                let fitName = atlas.truncateSingleLine(
                    text: alt.projectName,
                    role: .semibold,
                    sizePt: nameFontPt,
                    maxWidthPt: CGFloat(maxNameW)
                )
                let fittedNameW = Float(atlas.measureWidth(text: fitName, role: .semibold, sizePt: nameFontPt))
                ctx.drawLine(
                    fitName,
                    x: nameX,
                    y: cy + (headerH - Float(nameFontPt) * 1.2) * 0.5 - 1,
                    role: .semibold,
                    sizePt: nameFontPt,
                    color: pal.textPrimary,
                    opacity: alpha * 0.94,
                    clipPx: clipPx
                )
                if !rollupStr.isEmpty {
                    ctx.drawLine(
                        rollupStr,
                        x: nameX + fittedNameW + 8,
                        y: rightY,
                        role: .regular,
                        sizePt: rightFontPt,
                        color: quietReadableInk(pal: pal),
                        opacity: alpha,
                        clipPx: clipPx
                    )
                }

                // Whisper bottom hairline
                ctx.addSolidRect(
                    x: x + 4, y: cy + headerH - 2, w: max(0, width - 8), h: 0.5,
                    radius: 0, fill: pal.hairlineColor,
                    opacity: alpha * 0.85, clipPx: clipPx
                )

                appendHit(
                    headerRect,
                    action: .workSurfaceAction(.toggleProjectCollapsed(alt.projectKey)),
                    label: "\(alt.projectName) project section",
                    semantics: .switchToggle(isOn: !isCollapsed)
                )
            }
            cy += headerH + 2
            localContentY += headerH + 2
            if isCollapsed {
                return cy - y
            }
        } else {
            // Viewport-cull Status group header & hairline when offscreen
            if cy + 25 >= viewportMinY && cy <= viewportMaxY {
                var labelX = x + 4
                if tone == .amber || tone == .coral {
                    let dotCol = (tone == .amber) ? pal.warnAmber : stuckCoralColor(pal: pal)
                    ctx.addSolidRect(
                        x: labelX, y: cy + 4.5, w: 6.0, h: 6.0,
                        radius: 3.0, fill: dotCol,
                        opacity: alpha * 0.96, clipPx: clipPx
                    )
                    labelX += 12
                }
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: title,
                    x: labelX,
                    y: cy,
                    opacity: alpha * 0.92,
                    clipPx: clipPx
                )
                let titleW = Float(atlas.measureWidth(text: title, role: .medium, sizePt: 11.5))
                ctx.drawLine(
                    "\(count)",
                    x: labelX + titleW + 7,
                    y: cy + 0.3,
                    role: .regular,
                    sizePt: 11.2,
                    color: quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                ctx.addSolidRect(
                    x: x + 4, y: cy + 20, w: max(0, width - 8), h: 0.5,
                    radius: 0, fill: pal.hairlineColor,
                    opacity: alpha * 0.85, clipPx: clipPx
                )
            }
            cy += 25
            localContentY += 25
        }

        for item in items {
            let itemH = renderWorkItemAndSubItems(
                ctx: ctx,
                state: state,
                item: item,
                showProjectTag: showProjectTag,
                referenceNowMs: referenceNowMs,
                isCompactPhone: isCompactPhone,
                x: x,
                contentCursorY: localContentY,
                y: cy,
                width: width,
                viewportMinY: viewportMinY,
                viewportMaxY: viewportMaxY,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit
            )
            cy += itemH
            localContentY += itemH
        }

        // Per-project local running sub-band (`▸ N running` / `▾ N running`) right inside this project!
        if let alt = projectAltitude, !projectRunningItems.isEmpty {
            let isRunningExpanded = state.isProjectRunningExpanded(for: alt.projectKey)
            let subBandH: Float = isCompactPhone ? 44 : 28
            if cy + subBandH >= viewportMinY && cy <= viewportMaxY {
                let bandRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(subBandH))
                let hovered = !isCompactPhone && (state.hoverPointPt.map { bandRect.contains($0) } ?? false)
                if hovered {
                    let hFill = mixColor(SIMD4<Float>(1, 1, 1, 0.036), SIMD4<Float>(0.07, 0.07, 0.08, 0.032), pal.light)
                    ctx.addSolidRect(x: x, y: cy + 1, w: width, h: max(4, subBandH - 2), radius: 8, fill: hFill, opacity: alpha, clipPx: clipPx)
                }
                let chev = isRunningExpanded ? "▾" : "▸"
                let lblFontPt: CGFloat = isCompactPhone ? 12.0 : 11.4
                let lbl = "\(chev) \(projectRunningItems.count) running"
                ctx.drawLine(
                    lbl,
                    x: x + 10,
                    y: cy + (subBandH - Float(lblFontPt) * 1.2) * 0.5,
                    role: .medium,
                    sizePt: lblFontPt,
                    color: hovered ? pal.textPrimary : quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(
                    bandRect,
                    action: .workSurfaceAction(.toggleProjectRunning(alt.projectKey)),
                    label: "\(projectRunningItems.count) running in \(alt.projectName)",
                    semantics: .switchToggle(isOn: isRunningExpanded)
                )
            }
            cy += subBandH
            localContentY += subBandH

            if isRunningExpanded {
                for rItem in projectRunningItems {
                    let rH = renderWorkItemAndSubItems(
                        ctx: ctx,
                        state: state,
                        item: rItem,
                        showProjectTag: false,
                        referenceNowMs: referenceNowMs,
                        isCompactPhone: isCompactPhone,
                        x: x,
                        contentCursorY: localContentY,
                        y: cy,
                        width: width,
                        viewportMinY: viewportMinY,
                        viewportMaxY: viewportMaxY,
                        alpha: alpha,
                        clipPx: clipPx,
                        hitClipRect: hitClipRect,
                        canHit: canHit
                    )
                    cy += rH
                    localContentY += rH
                }
            }
        }

        return cy - y
    }

    private static func renderWorkItemAndSubItems(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        showProjectTag: Bool,
        referenceNowMs: Double,
        isCompactPhone: Bool,
        x: Float,
        contentCursorY: Float,
        y: Float,
        width: Float,
        viewportMinY: Float,
        viewportMaxY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool
    ) -> Float {
        var cy = y
        var localContentY = contentCursorY
        let parentH = renderSingleWorkRow(
            ctx: ctx,
            state: state,
            item: item,
            isSubItem: false,
            showProjectTag: showProjectTag,
            referenceNowMs: referenceNowMs,
            isCompactPhone: isCompactPhone,
            x: x,
            contentCursorY: localContentY,
            y: cy,
            width: width,
            viewportMinY: viewportMinY,
            viewportMaxY: viewportMaxY,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit
        )
        cy += parentH
        localContentY += parentH

        if !item.subItems.isEmpty {
            let subIndent: Float = isCompactPhone ? 20 : 24
            let rollup = WorkspaceState.subItemRollup(for: item)
            let isAllDoneMilestone = (rollup?.allDone == true)
            let isMilestoneExpanded = state.expandedCompletedMilestoneIds.contains(item.id)

            // When all sub-items are done, the inline `▸ N/N ✓` pill on the parent row itself toggles expansion
            // (zero redundant orphaned `▸ N/N done` sub-row!).
            if !isAllDoneMilestone || isMilestoneExpanded {
                let guideStartY = cy + 2
                for sub in item.subItems {
                    let subH = renderSingleWorkRow(
                        ctx: ctx,
                        state: state,
                        item: sub,
                        isSubItem: true,
                        showProjectTag: false,
                        referenceNowMs: referenceNowMs,
                        isCompactPhone: isCompactPhone,
                        x: x + subIndent,
                        contentCursorY: localContentY,
                        y: cy,
                        width: max(80, width - subIndent),
                        viewportMinY: viewportMinY,
                        viewportMaxY: viewportMaxY,
                        alpha: alpha,
                        clipPx: clipPx,
                        hitClipRect: hitClipRect,
                        canHit: canHit
                    )
                    cy += subH
                    localContentY += subH
                }
                let guideH = max(0, cy - guideStartY - 6)
                if guideH > 4 && guideStartY + guideH >= viewportMinY && guideStartY <= viewportMaxY {
                    ctx.addSolidRect(
                        x: x + (isCompactPhone ? 13.5 : 15.5),
                        y: guideStartY,
                        w: 0.5,
                        h: guideH,
                        radius: 0,
                        fill: ctx.pal.hairlineColor,
                        opacity: alpha * 0.95,
                        clipPx: clipPx
                    )
                }
            }
        }

        return cy - y
    }

    private static func renderSingleWorkRow(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        isSubItem: Bool,
        showProjectTag: Bool,
        referenceNowMs: Double,
        isCompactPhone: Bool,
        x: Float,
        contentCursorY: Float,
        y: Float,
        width: Float,
        viewportMinY: Float,
        viewportMaxY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let presenceText = WorkspaceState.formatWorkLivePresence(item)
        let rollup = WorkspaceState.subItemRollup(for: item)
        let isAllDoneMilestone = (rollup?.allDone == true)
        let isMilestoneExpanded = isAllDoneMilestone && state.expandedCompletedMilestoneIds.contains(item.id)
        let isSelected = (state.selectedWorkId == item.id)
        let rawTitle = item.title.isEmpty ? "Untitled work" : item.title
        let blockingDeps: [FlowWorkBlockingDependencyModel] = (!WorkspaceState.isTerminalWorkItem(item))
            ? (item.blockingDependencies ?? [])
            : []
        let hasDepWhisper = !blockingDeps.isEmpty
        let depH: Float = hasDepWhisper ? (isCompactPhone ? 44 : 24) : 0
        let depBottomPad: Float = (hasDepWhisper && !isCompactPhone) ? 4 : 0

        // On compact phone, wrap titles cleanly up to 2 lines so row titles never cut off mid-word!
        let compactTitleFontPt: CGFloat = isSubItem ? 13.2 : 14.0
        let compactTitleLineH: Float = isSubItem ? 17.5 : 18.5
        let compactTitleX = x + (isSubItem ? 30 : 32)
        let compactChevronReserve: Float = 26
        let compactMaxContentW = max(60, width - (compactTitleX - x) - compactChevronReserve)
        let compactTitleRole: FontRole = isSubItem ? .regular : (isSelected ? .semibold : .medium)
        let compactTitleLines: [String] = {
            guard isCompactPhone else { return [] }
            let rawWrapped = atlas.wrapLines(
                text: rawTitle,
                role: compactTitleRole,
                sizePt: compactTitleFontPt,
                maxWidthPt: CGFloat(compactMaxContentW),
                maxLines: 3
            )
            if rawWrapped.count <= 2 { return rawWrapped }
            let line1 = rawWrapped[0]
            let overflowTail = rawWrapped[1...].joined(separator: " ")
            let fitLine2 = atlas.truncateSingleLine(
                text: overflowTail,
                role: compactTitleRole,
                sizePt: compactTitleFontPt,
                maxWidthPt: CGFloat(compactMaxContentW)
            )
            return [line1, fitLine2]
        }()
        let compactTitleLineCount = max(1, compactTitleLines.count)

        let hasDesktopPresence = !isCompactPhone && (presenceText != nil)
        let compactTitleTopPad: Float = isSubItem ? 8.5 : 10.0
        let compactDefaultRowH: Float = isSubItem
            ? (compactTitleLineCount > 1 ? 70 : 52)
            : (compactTitleLineCount > 1 ? 76 : 58)
        // When a compact phone row carries an interactive 44pt `▸ N/N ✓` milestone pill below its title,
        // guarantee the row is tall enough that the 44pt touch target sits strictly BELOW the title bottom (zero overlap!).
        let compactMilestoneMinRowH: Float = isAllDoneMilestone
            ? ceil(compactTitleTopPad + Float(compactTitleLineCount) * compactTitleLineH + 2.0 + 44.0)
            : 0
        let baseRowH: Float = isCompactPhone
            ? max(compactDefaultRowH, compactMilestoneMinRowH)
            : (hasDesktopPresence ? (isSubItem ? 46 : 54) : (isSubItem ? 34 : 42))
        let totalRowH: Float = baseRowH + depH + depBottomPad

        // Record exact content-space Y span BEFORE viewport culling so J/K auto-reveal scrolls cleanly to offscreen rows
        state.workRowFramesById[item.id] = (minY: contentCursorY, maxY: contentCursorY + totalRowH)
        // Strict viewport culling BEFORE any desktop text shaping, truncation, or glyph emission!
        if y + totalRowH < viewportMinY || y > viewportMaxY {
            return totalRowH
        }

        let rowRect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(totalRowH))
        let isHovered = !isCompactPhone && (state.hoverPointPt.map { rowRect.contains($0) } ?? false)

        func appendHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }

        // Open-canvas borderless flat tonal selection / hover highlight (`borderWidth: 0`)
        // Encloses BOTH the row content and its inline `↳ Waiting on:` dependency whisper inside ONE cohesive card!
        if isSelected || isHovered {
            let fill = isSelected
                ? mixColor(SIMD4<Float>(1, 1, 1, isCompactPhone ? 0.068 : 0.082), SIMD4<Float>(0.07, 0.07, 0.08, isCompactPhone ? 0.058 : 0.072), pal.light)
                : mixColor(SIMD4<Float>(1, 1, 1, 0.042), SIMD4<Float>(0.07, 0.07, 0.08, 0.036), pal.light)
            ctx.addSolidRect(
                x: x, y: y + 1, w: width, h: max(4, totalRowH - 2),
                radius: isCompactPhone ? 11 : 9, fill: fill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
        }

        // Row click/tap opens Proof-First WorkDetailView (specific inline pills / dependency whispers append AFTER this so they win hit testing!)
        appendHit(rowRect, action: .workSurfaceAction(.openWorkDetail(item.id)), label: item.title)

        // 4-state status glyph (`●` amber / `●` muted coral / `◎` / `◐` / `○` / `✓`)
        let glyphSpec = statusGlyph(for: item, referenceNowMs: referenceNowMs)
        let glyphColor: SIMD4<Float> = {
            if glyphSpec.isAmber { return pal.warnAmber }
            if glyphSpec.isStuckCoral { return stuckCoralColor(pal: pal) }
            if glyphSpec.isVerifiedGreen { return pal.goodGreen }
            if glyphSpec.isMuted { return quietReadableInk(pal: pal) }
            return pal.textSecondary
        }()
        let signalText = trailingSignal(for: item, referenceNowMs: referenceNowMs)
        let isDone = WorkspaceState.isTerminalWorkItem(item)
        let rollupLabel: String? = rollup.map { r in
            if r.allDone {
                let chev = isMilestoneExpanded ? "▾" : "▸"
                return "\(chev) \(r.doneCount)/\(r.totalCount) ✓"
            }
            return "\(r.doneCount)/\(r.totalCount)"
        }

        func drawInlineDependencyWhisper(at depY: Float) {
            guard let first = blockingDeps.first else { return }
            let indentX: Float = isCompactPhone ? (isSubItem ? 30 : 32) : (isSubItem ? 28 : 30)
            let isArchivedDep = (first.archived == true)
            let depRect = CGRect(x: CGFloat(x), y: CGFloat(depY), width: CGFloat(width), height: CGFloat(depH))
            let depHovered = !isArchivedDep && !isCompactPhone && (state.hoverPointPt.map { depRect.contains($0) } ?? false)
            if depHovered {
                let hFill = mixColor(SIMD4<Float>(1, 1, 1, 0.040), SIMD4<Float>(0.07, 0.07, 0.08, 0.036), pal.light)
                ctx.addSolidRect(x: x + indentX - 6, y: depY + 1, w: max(20, width - indentX - 2), h: max(4, depH - 2), radius: 6, fill: hFill, opacity: alpha, clipPx: clipPx)
            }
            let extra = blockingDeps.count - 1
            let archivedSuffix = isArchivedDep ? " (archived)" : ""
            let rawLabel = extra > 0
                ? "↳ Waiting on: \(first.title)\(archivedSuffix) +\(extra) more"
                : "↳ Waiting on: \(first.title)\(archivedSuffix)"
            let fontPt: CGFloat = isCompactPhone ? 11.6 : 11.0
            let maxW = CGFloat(max(60, width - indentX - 12))
            let fitLabel = atlas.truncateSingleLine(text: rawLabel, role: .regular, sizePt: fontPt, maxWidthPt: maxW)
            ctx.drawLine(
                fitLabel,
                x: x + indentX,
                y: depY + (depH - Float(fontPt) * 1.2) * 0.5,
                role: .regular,
                sizePt: fontPt,
                color: depHovered ? pal.textPrimary : (isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal)),
                opacity: alpha,
                clipPx: clipPx
            )
            if !isArchivedDep {
                appendHit(
                    depRect,
                    action: .workSurfaceAction(.openWorkDetail(first.id)),
                    label: "Waiting on \(first.title)"
                )
            }
        }

        if isCompactPhone {
            // Touch-first compact phone row (`>= 52pt`, ZERO trailing buttons, ZERO overlapping peek targets):
            // Left status glyph + 2-line scannable title & single-line metadata/signal + subtle right chevron `›`.
            let glyphSize: CGFloat = isSubItem ? 12.6 : 13.8
            let metaFontPt: CGFloat = isSubItem ? 11.2 : 11.8
            let titleY = y + compactTitleTopPad
            let titleBottomY = titleY + Float(compactTitleLineCount) * compactTitleLineH
            let metaY: Float = isAllDoneMilestone
                ? (titleBottomY + 2.0 + (44.0 - Float(metaFontPt) * 1.2) * 0.5)
                : (titleBottomY + 3.0)

            ctx.drawLine(
                glyphSpec.glyph,
                x: x + 10,
                y: titleY + (Float(compactTitleFontPt) - Float(glyphSize)) * 0.5,
                role: .medium,
                sizePt: glyphSize,
                color: glyphColor,
                opacity: alpha * (glyphSpec.isAmber || glyphSpec.isStuckCoral || glyphSpec.isVerifiedGreen ? 0.96 : 0.92),
                clipPx: clipPx
            )

            for (idx, line) in compactTitleLines.enumerated() {
                ctx.drawLine(
                    line,
                    x: compactTitleX,
                    y: titleY + Float(idx) * compactTitleLineH,
                    role: compactTitleRole,
                    sizePt: compactTitleFontPt,
                    color: isDone ? quietReadableInk(pal: pal) : pal.textPrimary,
                    opacity: isDone ? alpha : alpha * 0.96,
                    clipPx: clipPx
                )
            }

            // Single-line scannable metadata: [semantic signal or live presence] · [inline ▸ N/N ✓ pill or rollup] · [project] · [relative time]
            var mutedParts: [String] = []
            if let rLbl = rollupLabel, !isAllDoneMilestone {
                mutedParts.append(rLbl)
            }
            if showProjectTag && !isSubItem && !item.projectName.isEmpty {
                mutedParts.append(item.projectName)
            }
            if let rel = formatCompactRelativeTime(updatedAtMs: item.updatedAt, referenceNowMs: referenceNowMs) {
                mutedParts.append(rel)
            }

            let leadingMeta: String? = (glyphSpec.isAmber || glyphSpec.isStuckCoral)
                ? signalText
                : (presenceText ?? signalText)

            // Reserve space for clickable inline `▸ 2/2 ✓` pill on completed milestones
            var milestonePillW: Float = 0
            if isAllDoneMilestone, let rLbl = rollupLabel {
                milestonePillW = Float(atlas.measureWidth(text: rLbl, role: .medium, sizePt: metaFontPt)) + 14
            }
            let metaMaxW = max(48, compactMaxContentW - (milestonePillW > 0 ? (milestonePillW + 8) : 0))
            var metaCursorX = compactTitleX

            if let sig = leadingMeta {
                let sigColor: SIMD4<Float> = {
                    if glyphSpec.isAmber && sig == "Waiting" {
                        return needsYouAmberInk(pal: pal)
                    }
                    if glyphSpec.isStuckCoral {
                        return stuckCoralColor(pal: pal)
                    }
                    if sig == "Verified" {
                        return mixColor(SIMD4<Float>(0.42, 0.88, 0.64, 0.94), pal.goodGreen, pal.light)
                    }
                    if presenceText != nil {
                        return isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal)
                    }
                    return isSelected ? selectedRowSecondaryInk(pal: pal) : pal.textSecondary
                }()
                let sigRole: FontRole = (presenceText != nil && !glyphSpec.isAmber && !glyphSpec.isStuckCoral) ? .regular : .medium
                let fitSig = atlas.truncateSingleLine(text: sig, role: sigRole, sizePt: metaFontPt, maxWidthPt: CGFloat(metaMaxW))
                let sigW = Float(atlas.measureWidth(text: fitSig, role: sigRole, sizePt: metaFontPt))
                ctx.drawLine(
                    fitSig,
                    x: metaCursorX,
                    y: metaY,
                    role: sigRole,
                    sizePt: metaFontPt,
                    color: sigColor,
                    opacity: alpha,
                    clipPx: clipPx
                )
                metaCursorX += sigW
                if !mutedParts.isEmpty {
                    let restText = " · " + mutedParts.joined(separator: " · ")
                    let remW = (compactTitleX + metaMaxW) - metaCursorX
                    if remW > 24 {
                        let fitRest = atlas.truncateSingleLine(text: restText, role: .regular, sizePt: metaFontPt, maxWidthPt: CGFloat(remW))
                        let restW = Float(atlas.measureWidth(text: fitRest, role: .regular, sizePt: metaFontPt))
                        ctx.drawLine(
                            fitRest,
                            x: metaCursorX,
                            y: metaY,
                            role: .regular,
                            sizePt: metaFontPt,
                            color: isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal),
                            opacity: alpha,
                            clipPx: clipPx
                        )
                        metaCursorX += restW
                    }
                }
            } else if !mutedParts.isEmpty {
                let metaStr = mutedParts.joined(separator: " · ")
                let fitMeta = atlas.truncateSingleLine(text: metaStr, role: .regular, sizePt: metaFontPt, maxWidthPt: CGFloat(metaMaxW))
                let metaW = Float(atlas.measureWidth(text: fitMeta, role: .regular, sizePt: metaFontPt))
                ctx.drawLine(
                    fitMeta,
                    x: metaCursorX,
                    y: metaY,
                    role: .regular,
                    sizePt: metaFontPt,
                    color: isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                metaCursorX += metaW
            }

            if isAllDoneMilestone, let r = rollup, let rLbl = rollupLabel {
                let pillX = (metaCursorX > compactTitleX) ? (metaCursorX + 8) : compactTitleX
                let pillH: Float = 22
                let touchYPt = titleBottomY + 2.0
                let pillY = touchYPt + (44.0 - pillH) * 0.5
                let pillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.068), SIMD4<Float>(0.07, 0.07, 0.08, 0.056), pal.light)
                ctx.addSolidRect(x: pillX, y: pillY, w: milestonePillW, h: pillH, radius: 6, fill: pillFill, opacity: alpha, clipPx: clipPx)
                ctx.drawLine(
                    rLbl,
                    x: pillX + 7,
                    y: pillY + (pillH - Float(metaFontPt) * 1.2) * 0.5,
                    role: .medium,
                    sizePt: metaFontPt,
                    color: isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                // Strictly positioned below `titleBottomY + 2` so the 44pt target never overlaps 1-line or 2-line title text!
                let pillHitRect = CGRect(
                    x: CGFloat(pillX - 4),
                    y: CGFloat(touchYPt),
                    width: CGFloat(max(56, milestonePillW + 8)),
                    height: 44.0
                )
                appendHit(
                    pillHitRect,
                    action: .workSurfaceAction(.toggleCompletedSubItems(workId: item.id)),
                    label: "\(r.doneCount) of \(r.totalCount) sub-items done",
                    semantics: .switchToggle(isOn: isMilestoneExpanded)
                )
            }

            // Quiet trailing disclosure chevron (`›`) — zero buttons!
            let chevSize: CGFloat = 15.0
            let chevW = Float(atlas.measureWidth(text: "›", role: .medium, sizePt: chevSize))
            ctx.drawLine(
                "›",
                x: x + width - 10 - chevW,
                y: y + (baseRowH - Float(chevSize) * 1.2) * 0.5,
                role: .medium,
                sizePt: chevSize,
                color: quietReadableInk(pal: pal),
                opacity: alpha * 0.72,
                clipPx: clipPx
            )

            if hasDepWhisper {
                drawInlineDependencyWhisper(at: y + baseRowH)
            }

            // Whisper inset hairline separating rows softly on compact phone (omitted on selected rounded pill)
            if !isSelected {
                ctx.addSolidRect(
                    x: compactTitleX,
                    y: y + totalRowH - 0.5,
                    w: max(0, width - (compactTitleX - x) - 8),
                    h: 0.5,
                    radius: 0,
                    fill: pal.hairlineColor,
                    opacity: alpha * 0.42,
                    clipPx: clipPx
                )
            }

            ctx.addAXStaticText(
                id: "work:row:\(item.id)",
                region: .slot,
                text: signalText.map { "\(rawTitle) — \($0)" } ?? rawTitle,
                rectPt: CGRect(x: CGFloat(compactTitleX), y: CGFloat(y + 4), width: CGFloat(compactMaxContentW), height: CGFloat(baseRowH - 8))
            )
            return totalRowH
        }

        // Desktop / wide canvas row (1 line standard, or 2 calm lines when live agent presence is active)
        let titleFontPt: CGFloat = isSubItem ? 12.2 : 13.0
        let line1CenterY: Float = hasDesktopPresence
            ? (y + (isSubItem ? 15.0 : 18.0))
            : (y + baseRowH * 0.5)
        let glyphSize: CGFloat = isSubItem ? 11.8 : 13.0
        ctx.drawLine(
            glyphSpec.glyph,
            x: x + 10,
            y: line1CenterY - Float(glyphSize) * 0.6,
            role: .medium,
            sizePt: glyphSize,
            color: glyphColor,
            opacity: alpha * (glyphSpec.isAmber || glyphSpec.isStuckCoral || glyphSpec.isVerifiedGreen ? 0.96 : 0.92),
            clipPx: clipPx
        )

        // ONE quiet trailing signal (right-aligned, zero button chrome!)
        let signalFontPt: CGFloat = isSubItem ? 10.8 : 11.4
        var rightReserve: Float = 12
        if let sig = signalText {
            let maxSigW = min(210, max(70, width * 0.36))
            let fitSig = atlas.truncateSingleLine(text: sig, role: .medium, sizePt: signalFontPt, maxWidthPt: CGFloat(maxSigW))
            let sigW = Float(atlas.measureWidth(text: fitSig, role: .medium, sizePt: signalFontPt))
            let sigX = x + width - 12 - sigW
            let sigY = line1CenterY - Float(signalFontPt) * 0.6
            let sigColor: SIMD4<Float> = {
                if glyphSpec.isAmber && sig == "Waiting" {
                    return needsYouAmberInk(pal: pal)
                }
                if glyphSpec.isStuckCoral {
                    return stuckCoralColor(pal: pal)
                }
                if sig == "Verified" {
                    return mixColor(SIMD4<Float>(0.42, 0.88, 0.64, 0.94), pal.goodGreen, pal.light)
                }
                return isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal)
            }()
            ctx.drawLine(
                fitSig,
                x: sigX,
                y: sigY,
                role: .medium,
                sizePt: signalFontPt,
                color: sigColor,
                opacity: alpha,
                clipPx: clipPx
            )
            // Read-only Peek click on proof signal when item has a live proof (non-mutating, zero button chrome)
            if let proof = WorkspaceController.primaryProofRef(for: item) {
                let sigHitRect = CGRect(
                    x: CGFloat(sigX - 6),
                    y: CGFloat(y + 4),
                    width: CGFloat(sigW + 12),
                    height: CGFloat(max(12, baseRowH - 8))
                )
                appendHit(sigHitRect, action: .peekFlowProof(proof), label: "Peek proof for \(item.title)")
            }
            rightReserve = sigW + 24
        }

        // Crisp title + optional quiet parent progress rollup (`2/4` or clickable `▸ 2/2 ✓` pill) + subtle inline project tag
        let titleX = x + (isSubItem ? 28 : 30)
        let titleRole: FontRole = isSubItem ? .regular : (isSelected ? .semibold : .medium)
        let metaFontPt: CGFloat = 11.2
        let rollupPadW: Float = isAllDoneMilestone ? 14 : 0
        let rollupW: Float = rollupLabel.map {
            Float(atlas.measureWidth(text: $0, role: isAllDoneMilestone ? .medium : .regular, sizePt: metaFontPt)) + rollupPadW + 10
        } ?? 0
        let projTag: String? = (showProjectTag && !isSubItem && !item.projectName.isEmpty) ? item.projectName : nil
        let projW: Float = projTag.map { Float(atlas.measureWidth(text: $0, role: .regular, sizePt: metaFontPt)) + 12 } ?? 0
        let availForLine1 = max(48, width - (titleX - x) - rightReserve)
        // Never suppress the interactive `▸ N/N ✓` completed-milestone toggle on narrow desktop widths —
        // reserve its width ahead of truncating the title so collapsed sub-items always remain expandable!
        let shouldDrawRollup = isAllDoneMilestone
            ? (rollupLabel != nil)
            : (rollupLabel != nil && availForLine1 > rollupW + 100)
        let remAfterRollup = max(24, availForLine1 - (shouldDrawRollup ? rollupW : 0))
        let shouldDrawProj = (projTag != nil && remAfterRollup > projW + 110)
        let titleMaxW = CGFloat(max(24, remAfterRollup - (shouldDrawProj ? projW : 0)))
        let fittedTitle = atlas.truncateSingleLine(text: rawTitle, role: titleRole, sizePt: titleFontPt, maxWidthPt: titleMaxW)
        let fittedTitleW = Float(atlas.measureWidth(text: fittedTitle, role: titleRole, sizePt: titleFontPt))
        let titleY = line1CenterY - Float(titleFontPt) * 0.6

        ctx.drawLine(
            fittedTitle,
            x: titleX,
            y: titleY,
            role: titleRole,
            sizePt: titleFontPt,
            color: isDone ? quietReadableInk(pal: pal) : pal.textPrimary,
            opacity: isDone ? alpha : alpha * 0.96,
            clipPx: clipPx
        )

        var inlineMetaX = titleX + fittedTitleW + 10
        let inlineMetaY = line1CenterY - Float(metaFontPt) * 0.6 + 0.4
        if shouldDrawRollup, let rLbl = rollupLabel {
            if isAllDoneMilestone, let r = rollup {
                let textW = Float(atlas.measureWidth(text: rLbl, role: .medium, sizePt: metaFontPt))
                let pillW = textW + 14
                let pillH: Float = 20
                let pillY = line1CenterY - pillH * 0.5
                let pillRect = CGRect(x: CGFloat(inlineMetaX), y: CGFloat(pillY), width: CGFloat(pillW), height: CGFloat(pillH))
                let pillHovered = state.hoverPointPt.map { pillRect.contains($0) } ?? false
                let pillFill = mixColor(
                    SIMD4<Float>(1, 1, 1, pillHovered ? 0.115 : 0.064),
                    SIMD4<Float>(0.07, 0.07, 0.08, pillHovered ? 0.098 : 0.052),
                    pal.light
                )
                ctx.addSolidRect(
                    x: inlineMetaX, y: pillY, w: pillW, h: pillH,
                    radius: 6, fill: pillFill,
                    border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(
                    rLbl,
                    x: inlineMetaX + 7,
                    y: inlineMetaY,
                    role: .medium,
                    sizePt: metaFontPt,
                    color: pillHovered ? pal.textPrimary : quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(
                    pillRect,
                    action: .workSurfaceAction(.toggleCompletedSubItems(workId: item.id)),
                    label: "\(r.doneCount) of \(r.totalCount) sub-items done",
                    semantics: .switchToggle(isOn: isMilestoneExpanded)
                )
                inlineMetaX += pillW + 10
            } else {
                ctx.drawLine(
                    rLbl,
                    x: inlineMetaX,
                    y: inlineMetaY,
                    role: .regular,
                    sizePt: metaFontPt,
                    color: quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                inlineMetaX += Float(atlas.measureWidth(text: rLbl, role: .regular, sizePt: metaFontPt)) + 10
            }
        }
        if shouldDrawProj, let proj = projTag {
            ctx.drawLine(
                proj,
                x: inlineMetaX,
                y: inlineMetaY,
                role: .regular,
                sizePt: metaFontPt,
                color: isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
        }

        // Quiet read-only live agent presence on active rows (`Codex · Running Swift tests…`)
        if let presence = presenceText {
            let presFontPt: CGFloat = 11.2
            let presMaxW = CGFloat(max(60, width - (titleX - x) - 14))
            let fitPres = atlas.truncateSingleLine(text: presence, role: .regular, sizePt: presFontPt, maxWidthPt: presMaxW)
            let presY = titleY + Float(titleFontPt) * 1.38
            ctx.drawLine(
                fitPres,
                x: titleX,
                y: presY,
                role: .regular,
                sizePt: presFontPt,
                color: isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
        }

        if hasDepWhisper {
            drawInlineDependencyWhisper(at: y + baseRowH)
        }

        ctx.addAXStaticText(
            id: "work:row:\(item.id)",
            region: .slot,
            text: signalText.map { "\(rawTitle) — \($0)" } ?? rawTitle,
            rectPt: CGRect(x: CGFloat(titleX), y: CGFloat(y + 4), width: titleMaxW, height: CGFloat(baseRowH - 8))
        )

        return totalRowH
    }

    // MARK: - Quiet Unlinked Active Sessions Footer

    private static func renderUnlinkedSessionsFooter(
        ctx: RenderContext,
        state: WorkspaceState,
        sessions: [FlowUnlinkedSessionModel],
        isCompactPhone: Bool,
        x: Float,
        y: Float,
        width: Float,
        viewportMinY: Float,
        viewportMaxY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cy = y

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

        let bandH: Float = isCompactPhone ? 44 : 36
        if cy + bandH >= viewportMinY && cy <= viewportMaxY {
            let bandRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(bandH))
            let hovered = state.hoverPointPt.map { bandRect.contains($0) } ?? false
            let bandFill = mixColor(
                SIMD4<Float>(1, 1, 1, hovered ? 0.056 : 0.030),
                SIMD4<Float>(0.07, 0.07, 0.08, hovered ? 0.052 : 0.028),
                pal.light
            )
            ctx.addSolidRect(
                x: x, y: cy, w: width, h: bandH,
                radius: 10, fill: bandFill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            let chevron = state.workUnlinkedSessionsExpanded ? "▾" : "▸"
            ctx.drawLine(
                chevron,
                x: x + 12, y: cy + (bandH - 15.6) * 0.5,
                role: .medium, sizePt: 13.0,
                color: quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
            )
            let bandFontPt: CGFloat = isCompactPhone ? 13.0 : 12.2
            let title = "Other active sessions (\(sessions.count))"
            ctx.drawLine(
                title,
                x: x + 28, y: cy + (bandH - Float(bandFontPt) * 1.2) * 0.5,
                role: .medium, sizePt: bandFontPt,
                color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx
            )
            let unlinkedHint = state.workUnlinkedSessionsExpanded ? "Hide" : "Show"
            let hintFontPt: CGFloat = isCompactPhone ? 12.0 : 11.2
            let unlinkedHintW = Float(atlas.measureWidth(text: unlinkedHint, role: .medium, sizePt: hintFontPt))
            ctx.drawLine(
                unlinkedHint,
                x: x + width - 14 - unlinkedHintW, y: cy + (bandH - Float(hintFontPt) * 1.2) * 0.5,
                role: .medium, sizePt: hintFontPt,
                color: quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
            )
            appendHit(
                bandRect,
                action: .workSurfaceAction(.toggleUnlinkedSessions),
                label: title,
                semantics: .switchToggle(isOn: state.workUnlinkedSessionsExpanded)
            )
        }
        cy += bandH + 6

        if state.workUnlinkedSessionsExpanded {
            for sess in sessions {
                let errMsg = state.workErrorsById[sess.sessionId]
                let busy = state.workActionInFlightIds.contains(sess.sessionId)
                let promoteLabel = busy ? "Promoting…" : "Promote to Work"

                if isCompactPhone {
                    let effRowH: Float = (errMsg != nil) ? 116 : 98
                    if cy + effRowH < viewportMinY || cy > viewportMaxY {
                        cy += effRowH
                        continue
                    }
                    let textX = x + 12
                    let textMaxW = CGFloat(max(80, width - 24))
                    let fitTitle = atlas.truncateSingleLine(
                        text: sess.title.isEmpty ? "Session" : sess.title,
                        role: .medium, sizePt: 13.5, maxWidthPt: textMaxW
                    )
                    ctx.drawLine(fitTitle, x: textX, y: cy + 8, role: .medium, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
                    let sub = sess.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? "\(sess.projectName) · \(sess.summary!)"
                        : sess.projectName
                    let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 11.6, maxWidthPt: textMaxW)
                    ctx.drawLine(fitSub, x: textX, y: cy + 28, role: .regular, sizePt: 11.6, color: quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx)

                    let btnRowY = cy + 48
                    let btnVisualH: Float = 36
                    let btnVisualY = btnRowY + (44 - btnVisualH) * 0.5
                    let promoteW = min(width - 96, max(126, Float(atlas.measureWidth(text: promoteLabel, role: .medium, sizePt: 12.2)) + 24))
                    let openW: Float = 68
                    let pRect = UIPrimitives.drawQuietButton(
                        ctx: ctx, label: promoteLabel,
                        x: textX, y: btnVisualY, w: promoteW, h: btnVisualH,
                        tone: .neutral, enabled: !busy, opacity: alpha, fontSizePt: 12.2, clipPx: clipPx
                    )
                    appendHit(
                        CGRect(x: pRect.minX, y: CGFloat(btnRowY), width: pRect.width, height: 44),
                        action: .workSurfaceAction(.promoteUnlinkedSession(sessionId: sess.sessionId, title: sess.title)),
                        label: "Promote \(sess.title) to Work",
                        isEnabled: !busy
                    )
                    let oRect = UIPrimitives.drawQuietButton(
                        ctx: ctx, label: "Open",
                        x: textX + promoteW + 10, y: btnVisualY, w: openW, h: btnVisualH,
                        tone: .subtle, opacity: alpha, fontSizePt: 12.2, clipPx: clipPx
                    )
                    appendHit(
                        CGRect(x: oRect.minX, y: CGFloat(btnRowY), width: oRect.width, height: 44),
                        action: .selectSession(sess.sessionId),
                        label: "Open \(sess.title)"
                    )

                    if let errMsg {
                        let errInk = mixColor(SIMD4<Float>(0.98, 0.54, 0.56, 0.96), pal.badRose, pal.light)
                        let fitErr = atlas.truncateSingleLine(text: errMsg, role: .medium, sizePt: 11.0, maxWidthPt: textMaxW)
                        ctx.drawLine(fitErr, x: textX, y: cy + 94, role: .medium, sizePt: 11.0, color: errInk, opacity: alpha * 0.95, clipPx: clipPx)
                    }
                    cy += effRowH
                    continue
                }

                let rowH: Float = 46
                let effRowH: Float = (errMsg != nil) ? 62 : rowH
                if cy + effRowH < viewportMinY || cy > viewportMaxY {
                    cy += effRowH
                    continue
                }
                let promoteW = max(106, Float(atlas.measureWidth(text: promoteLabel, role: .medium, sizePt: 11.5)) + 18)
                let openW: Float = 52
                let actionsW = promoteW + 6 + openW
                let actionsStartX = x + width - 8 - actionsW

                let textX = x + 14
                let textMaxW = CGFloat(max(60, actionsStartX - textX - 10))
                let fitTitle = atlas.truncateSingleLine(
                    text: sess.title.isEmpty ? "Session" : sess.title,
                    role: .medium, sizePt: 12.5, maxWidthPt: textMaxW
                )
                ctx.drawLine(
                    fitTitle,
                    x: textX, y: cy + 7,
                    role: .medium, sizePt: 12.5,
                    color: pal.textPrimary, opacity: alpha * 0.92, clipPx: clipPx
                )
                let sub = sess.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? "\(sess.projectName) · \(sess.summary!)"
                    : sess.projectName
                let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 11.0, maxWidthPt: textMaxW)
                ctx.drawLine(
                    fitSub,
                    x: textX, y: cy + 25,
                    role: .regular, sizePt: 11.0,
                    color: quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
                )
                if let errMsg {
                    let errInk = mixColor(SIMD4<Float>(0.98, 0.54, 0.56, 0.96), pal.badRose, pal.light)
                    let fitErr = atlas.truncateSingleLine(text: errMsg, role: .medium, sizePt: 10.8, maxWidthPt: CGFloat(max(60, width - 28)))
                    ctx.drawLine(fitErr, x: textX, y: cy + 43, role: .medium, sizePt: 10.8, color: errInk, opacity: alpha * 0.95, clipPx: clipPx)
                }

                let pRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: promoteLabel,
                    x: actionsStartX,
                    y: cy + 10,
                    w: promoteW,
                    h: 26,
                    tone: .neutral,
                    enabled: !busy,
                    opacity: alpha,
                    fontSizePt: 11.5,
                    clipPx: clipPx
                )
                appendHit(
                    pRect,
                    action: .workSurfaceAction(.promoteUnlinkedSession(sessionId: sess.sessionId, title: sess.title)),
                    label: "Promote \(sess.title) to Work",
                    isEnabled: !busy
                )

                let oRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: "Open",
                    x: actionsStartX + promoteW + 6,
                    y: cy + 10,
                    w: openW,
                    h: 26,
                    tone: .subtle,
                    opacity: alpha,
                    fontSizePt: 11.5,
                    clipPx: clipPx
                )
                appendHit(oRect, action: .selectSession(sess.sessionId), label: "Open \(sess.title)")

                cy += effRowH
            }
        }

        return cy - y
    }
}
