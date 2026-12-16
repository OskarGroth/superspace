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
        public let isVerifiedGreen: Bool
        public let isMuted: Bool

        public init(glyph: String, isAmber: Bool = false, isVerifiedGreen: Bool = false, isMuted: Bool = false) {
            self.glyph = glyph
            self.isAmber = isAmber
            self.isVerifiedGreen = isVerifiedGreen
            self.isMuted = isMuted
        }
    }

    /// Maps a `FlowWorkItemModel` to its exact calm status glyph (`○` / `◐` / `●` / `◎` / `✓`).
    /// Warm amber is reserved strictly for `needs_you` and `blocked`.
    public static func statusGlyph(for item: FlowWorkItemModel) -> StatusGlyphSpec {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        if item.needsYouCount > 0 || ds == "needs_you" || ds == "blocked" || st == "blocked" {
            return StatusGlyphSpec(glyph: "●", isAmber: true)
        }
        if ds == "done" || st == "done" || ds == "canceled" || st == "canceled" {
            return StatusGlyphSpec(glyph: "✓", isMuted: true)
        }
        if ds == "review" || item.hasUnlandedWorktree == true || (item.verified == true && !item.working) {
            return StatusGlyphSpec(glyph: "◎", isVerifiedGreen: item.verified == true)
        }
        if ds == "working" || item.working || ds == "active" || st == "active" {
            return StatusGlyphSpec(glyph: "◐")
        }
        return StatusGlyphSpec(glyph: "○", isMuted: true)
    }

    /// Computes ONE quiet trailing monochrome signal per Work row (zero mutating buttons!).
    public static func trailingSignal(for item: FlowWorkItemModel) -> String? {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        if item.needsYouCount > 0 || ds == "needs_you" {
            return "Waiting"
        }
        if ds == "blocked" || st == "blocked" {
            return "Blocked"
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
            let sessionLinks = item.links.filter { $0.kind == "session" }.count
            if sessionLinks > 1 {
                return "\(sessionLinks) agents"
            }
            return "Running"
        }
        if item.hasUnlandedWorktree == true {
            return "Worktree"
        }
        if !item.subItems.isEmpty {
            let doneCount = item.subItems.filter { WorkspaceState.isTerminalWorkItem($0) }.count
            return "\(doneCount)/\(item.subItems.count)"
        }
        if item.snoozedUntil != nil {
            return "Snoozed"
        }
        if ds == "done" || st == "done" {
            return "Done"
        }
        return nil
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
        canHit: Bool
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cursorY = startCursorY
        let viewportMinY = bodyTopY - 8
        let viewportMaxY = bodyTopY + bodyH + 8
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
        let toolbarH: Float = 28
        let toolbarY = drawY(cursorY)
        let segW: Float = min(144, max(116, width * 0.34))
        let groupIdx = (state.workGroupingMode == .status) ? 0 : 1
        let segRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: ["Status", "Project"],
            selectedIndex: groupIdx,
            amberIndex: nil,
            x: x,
            y: toolbarY,
            w: segW,
            h: toolbarH,
            clipPx: clipPx
        )
        if segRects.count == 2 {
            appendHit(
                segRects[0],
                action: .workSurfaceAction(.setGrouping(.status)),
                label: "Group by Status",
                semantics: .tab(selected: groupIdx == 0, groupId: "work-grouping")
            )
            appendHit(
                segRects[1],
                action: .workSurfaceAction(.setGrouping(.project)),
                label: "Group by Project",
                semantics: .tab(selected: groupIdx == 1, groupId: "work-grouping")
            )
        }

        // Right-aligned quiet `Show done` boolean toggle switch
        let doneLabel = "Show done"
        let doneLabelW = Float(atlas.measureWidth(text: doneLabel, role: .medium, sizePt: 11.5))
        let switchW: Float = 32
        let switchH: Float = 18
        let toggleTotalW = doneLabelW + 8 + switchW
        let toggleX = x + width - toggleTotalW
        if toggleX >= x + segW + 12 {
            let toggleHitRect = CGRect(
                x: CGFloat(toggleX - 6),
                y: CGFloat(toolbarY),
                width: CGFloat(toggleTotalW + 6),
                height: CGFloat(toolbarH)
            )
            let isHoveringDone = state.hoverPointPt.map { toggleHitRect.contains($0) } ?? false
            ctx.drawLine(
                doneLabel,
                x: toggleX,
                y: toolbarY + (toolbarH - 13.8) * 0.5,
                role: .medium,
                sizePt: 11.5,
                color: state.workShowDone ? pal.textPrimary : pal.textMuted,
                opacity: alpha * (state.workShowDone ? 0.94 : 0.84),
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
        cursorY += toolbarH + 12

        // 2. Compact 1-line Quick Capture (`+ Add work…` + optional Goal/Worktree pills when typing)
        cursorY += renderQuickCapture(
            ctx: ctx,
            state: state,
            x: x,
            y: drawY(cursorY),
            width: width,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit
        )
        cursorY += 16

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
                color: pal.textMuted,
                opacity: alpha * 0.84,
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
                    items: group.items,
                    showProjectTag: showProjectTag,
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

            // 4. Invisible Entropy Control: Collapsed "Running in background (N)" band
            if !layout.runningItems.isEmpty {
                let runningCount = max(layout.runningItems.count, snapshot.runningWorkCount)
                let bandH: Float = 36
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
                        x: x + 12, y: bandY + 9.5,
                        role: .medium, sizePt: 13.0,
                        color: pal.textMuted, opacity: alpha * 0.90, clipPx: clipPx
                    )
                    let bandTitle = "Running in background (\(runningCount))"
                    ctx.drawLine(
                        bandTitle,
                        x: x + 28, y: bandY + 10.0,
                        role: .medium, sizePt: 12.2,
                        color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx
                    )
                    let toggleHint = state.collapseRunningWork ? "Show" : "Hide"
                    let hintW = Float(atlas.measureWidth(text: toggleHint, role: .medium, sizePt: 11.2))
                    ctx.drawLine(
                        toggleHint,
                        x: x + width - 14 - hintW, y: bandY + 10.8,
                        role: .medium, sizePt: 11.2,
                        color: pal.textMuted, opacity: alpha * 0.78, clipPx: clipPx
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
                    items: layout.doneItems,
                    showProjectTag: showProjectTag,
                    x: x,
                    contentCursorY: cursorY,
                    y: drawY(cursorY),
                    width: width,
                    viewportMinY: viewportMinY,
                    viewportMaxY: viewportMaxY,
                    alpha: alpha * 0.88,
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

        return cursorY
    }

    // MARK: - 1-Line Quick Capture

    private static func renderQuickCapture(
        ctx: RenderContext,
        state: WorkspaceState,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool
    ) -> Float {
        let pal = ctx.pal
        let wellH: Float = 36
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
            radius: 10,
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
                radius: 10, fill: hoverFill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
        }

        // Leading subtle '+' glyph
        ctx.drawLine(
            "+",
            x: x + 12, y: y + (wellH - 16.0) * 0.5,
            role: .medium, sizePt: 14.0,
            color: state.workQuickCaptureFocused ? pal.textSecondary : pal.textMuted,
            opacity: alpha * 0.86, clipPx: clipPx
        )

        // Optional inline right-aligned Add CTA when text is present
        let addBtnW: Float = showOptions ? 56 : 0
        let rightReserve: Float = showOptions ? (addBtnW + 14) : 12
        let textX = x + 30
        let textW = max(60, width - (textX - x) - rightReserve)
        let textRect = CGRect(
            x: CGFloat(textX),
            y: CGFloat(y + 9),
            width: CGFloat(textW),
            height: CGFloat(max(16, wellH - 18))
        )

        let sr = TextEditorRenderer.renderSingleLine(
            ctx: ctx,
            editor: state.workQuickCaptureEditor,
            textRectPt: textRect,
            placeholder: "Add work…",
            placeholderColor: pal.textMuted,
            placeholderOpacity: alpha * 0.72,
            textColor: pal.textPrimary,
            textOpacity: alpha * 0.96,
            focused: state.workQuickCaptureFocused,
            caretBlinkVisible: state.caretBlinkVisible,
            role: .regular,
            fontSizePt: 12.8,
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
                fontSizePt: 12.8,
                lineHeightPt: 16.0,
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
            let addRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: addLabel,
                x: x + width - addBtnW - 6,
                y: y + 5,
                w: addBtnW,
                h: wellH - 10,
                enabled: canSubmit,
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(addRect, action: .workSurfaceAction(.submitQuickCapture), label: "Add work item", isEnabled: canSubmit)

            // Quiet option pills directly underneath when focused/typing: `Run as Goal` + `Worktree`
            let pillsY = y + wellH + 8
            var px = x
            let goalChip = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: "Run as Goal",
                x: px,
                y: pillsY,
                maxW: min(140, width * 0.5),
                selected: state.workQuickCaptureStartGoal,
                amberAccent: false,
                clipPx: clipPx
            )
            appendHit(
                goalChip,
                action: .workSurfaceAction(.toggleQuickCaptureStartGoal),
                label: "Run as Goal",
                semantics: .switchToggle(isOn: state.workQuickCaptureStartGoal),
                isEnabled: !state.workQuickCaptureSubmitting
            )
            px += Float(goalChip.width) + 6

            let wtChip = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: "Worktree",
                x: px,
                y: pillsY,
                maxW: min(110, max(48, (x + width) - px)),
                selected: state.workQuickCaptureCreateWorktree,
                amberAccent: false,
                clipPx: clipPx
            )
            appendHit(
                wtChip,
                action: .workSurfaceAction(.toggleQuickCaptureWorktree),
                label: "Isolated Worktree",
                semantics: .switchToggle(isOn: state.workQuickCaptureCreateWorktree),
                isEnabled: !state.workQuickCaptureSubmitting
            )
            totalH = wellH + 8 + 24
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
        items: [FlowWorkItemModel],
        showProjectTag: Bool,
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

        // Viewport-cull group header & hairline when offscreen
        if cy + 25 >= viewportMinY && cy <= viewportMaxY {
            UIPrimitives.drawFieldLabel(
                ctx: ctx,
                text: title,
                x: x + 4,
                y: cy,
                opacity: alpha * 0.92,
                clipPx: clipPx
            )
            let titleW = Float(atlas.measureWidth(text: title, role: .medium, sizePt: 11.5))
            ctx.drawLine(
                "\(count)",
                x: x + 4 + titleW + 7,
                y: cy + 0.3,
                role: .regular,
                sizePt: 11.2,
                color: pal.textMuted,
                opacity: alpha * 0.68,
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

        for item in items {
            let itemH = renderWorkItemAndSubItems(
                ctx: ctx,
                state: state,
                item: item,
                showProjectTag: showProjectTag,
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

        return cy - y
    }

    private static func renderWorkItemAndSubItems(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        showProjectTag: Bool,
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
            let guideStartY = cy + 2
            let subIndent: Float = 24
            for sub in item.subItems {
                let subH = renderSingleWorkRow(
                    ctx: ctx,
                    state: state,
                    item: sub,
                    isSubItem: true,
                    showProjectTag: false,
                    x: x + subIndent,
                    contentCursorY: localContentY,
                    y: cy,
                    width: max(80, width - subIndent),
                    viewportMinY: viewportMinY,
                    viewportMaxY: viewportMaxY,
                    alpha: alpha * 0.94,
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
                    x: x + 15.5,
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

        return cy - y
    }

    private static func renderSingleWorkRow(
        ctx: RenderContext,
        state: WorkspaceState,
        item: FlowWorkItemModel,
        isSubItem: Bool,
        showProjectTag: Bool,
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
        let rowH: Float = isSubItem ? 34 : 42
        // Record exact content-space Y span BEFORE viewport culling so J/K auto-reveal scrolls cleanly to offscreen rows
        state.workRowFramesById[item.id] = (minY: contentCursorY, maxY: contentCursorY + rowH)
        // Strict viewport culling BEFORE any text shaping, truncation, or glyph emission!
        if y + rowH < viewportMinY || y > viewportMaxY {
            return rowH
        }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let rowRect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(rowH))
        let isSelected = (state.selectedWorkId == item.id)
        let isHovered = state.hoverPointPt.map { rowRect.contains($0) } ?? false

        func appendHit(_ rect: CGRect, action: HitAction, label: String) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot))
        }

        // Open-canvas borderless flat tonal selection / hover highlight (`borderWidth: 0`)
        if isSelected || isHovered {
            let fill = isSelected
                ? mixColor(SIMD4<Float>(1, 1, 1, 0.082), SIMD4<Float>(0.07, 0.07, 0.08, 0.072), pal.light)
                : mixColor(SIMD4<Float>(1, 1, 1, 0.042), SIMD4<Float>(0.07, 0.07, 0.08, 0.036), pal.light)
            ctx.addSolidRect(
                x: x, y: y + 1, w: width, h: max(4, rowH - 2),
                radius: 9, fill: fill,
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
        }

        // Row click opens Proof-First WorkDetailView (registered before optional proof-signal peek so signal wins if clicked directly)
        appendHit(rowRect, action: .workSurfaceAction(.openWorkDetail(item.id)), label: item.title)

        // Status glyph (`○` / `◐` / `●` amber / `◎` / `✓`)
        let glyphSpec = statusGlyph(for: item)
        let glyphSize: CGFloat = isSubItem ? 11.8 : 13.0
        let glyphColor: SIMD4<Float> = {
            if glyphSpec.isAmber { return pal.warnAmber }
            if glyphSpec.isVerifiedGreen { return pal.goodGreen }
            if glyphSpec.isMuted { return pal.textMuted }
            return pal.textSecondary
        }()
        ctx.drawLine(
            glyphSpec.glyph,
            x: x + 10,
            y: y + (rowH - Float(glyphSize) * 1.2) * 0.5,
            role: .medium,
            sizePt: glyphSize,
            color: glyphColor,
            opacity: alpha * (glyphSpec.isAmber || glyphSpec.isVerifiedGreen ? 0.96 : 0.88),
            clipPx: clipPx
        )

        // ONE quiet trailing monochrome signal (right-aligned, zero button chrome!)
        let signalText = trailingSignal(for: item)
        let signalFontPt: CGFloat = isSubItem ? 10.8 : 11.4
        var rightReserve: Float = 12
        if let sig = signalText {
            let sigW = Float(atlas.measureWidth(text: sig, role: .medium, sizePt: signalFontPt))
            let sigX = x + width - 12 - sigW
            let sigY = y + (rowH - Float(signalFontPt) * 1.2) * 0.5
            let sigColor: SIMD4<Float> = {
                if glyphSpec.isAmber && (sig == "Waiting" || sig == "Blocked") {
                    return mixColor(SIMD4<Float>(0.98, 0.76, 0.42, 0.94), pal.warnAmber, pal.light)
                }
                if sig == "Verified" {
                    return mixColor(SIMD4<Float>(0.42, 0.88, 0.64, 0.92), pal.goodGreen, pal.light)
                }
                return pal.textMuted
            }()
            ctx.drawLine(
                sig,
                x: sigX,
                y: sigY,
                role: .medium,
                sizePt: signalFontPt,
                color: sigColor,
                opacity: alpha * 0.88,
                clipPx: clipPx
            )
            // Read-only Peek click on proof signal when item has a live proof (non-mutating, zero button chrome)
            if let proof = WorkspaceController.primaryProofRef(for: item) {
                let sigHitRect = CGRect(
                    x: CGFloat(sigX - 6),
                    y: CGFloat(y + 4),
                    width: CGFloat(sigW + 12),
                    height: CGFloat(max(12, rowH - 8))
                )
                appendHit(sigHitRect, action: .peekFlowProof(proof), label: "Peek proof for \(item.title)")
            }
            rightReserve = sigW + 24
        }

        // Crisp title + subtle inline project tag (when grouped by Status)
        let titleX = x + (isSubItem ? 28 : 30)
        let titleFontPt: CGFloat = isSubItem ? 12.2 : 13.0
        let isDone = WorkspaceState.isTerminalWorkItem(item)
        let titleRole: FontRole = isSubItem ? .regular : (isSelected ? .semibold : .medium)
        let projTag: String? = (showProjectTag && !isSubItem && !item.projectName.isEmpty) ? item.projectName : nil
        let projFontPt: CGFloat = 11.2
        let projW: Float = projTag.map { Float(atlas.measureWidth(text: $0, role: .regular, sizePt: projFontPt)) + 12 } ?? 0
        let availForTitleAndProj = max(48, width - (titleX - x) - rightReserve)
        let shouldDrawProj = (projTag != nil && availForTitleAndProj > projW + 120)
        let titleMaxW = CGFloat(max(44, availForTitleAndProj - (shouldDrawProj ? projW : 0)))
        let rawTitle = item.title.isEmpty ? "Untitled work" : item.title
        let fittedTitle = atlas.truncateSingleLine(text: rawTitle, role: titleRole, sizePt: titleFontPt, maxWidthPt: titleMaxW)
        let fittedTitleW = Float(atlas.measureWidth(text: fittedTitle, role: titleRole, sizePt: titleFontPt))
        let titleY = y + (rowH - Float(titleFontPt) * 1.2) * 0.5

        ctx.drawLine(
            fittedTitle,
            x: titleX,
            y: titleY,
            role: titleRole,
            sizePt: titleFontPt,
            color: isDone ? pal.textMuted : pal.textPrimary,
            opacity: alpha * (isDone ? 0.80 : 0.96),
            clipPx: clipPx
        )

        if shouldDrawProj, let proj = projTag {
            ctx.drawLine(
                proj,
                x: titleX + fittedTitleW + 10,
                y: y + (rowH - Float(projFontPt) * 1.2) * 0.5 + 0.4,
                role: .regular,
                sizePt: projFontPt,
                color: pal.textMuted,
                opacity: alpha * 0.72,
                clipPx: clipPx
            )
        }

        ctx.addAXStaticText(
            id: "work:row:\(item.id)",
            region: .slot,
            text: signalText.map { "\(rawTitle) — \($0)" } ?? rawTitle,
            rectPt: CGRect(x: CGFloat(titleX), y: CGFloat(y + 4), width: titleMaxW, height: CGFloat(rowH - 8))
        )

        return rowH
    }

    // MARK: - Quiet Unlinked Active Sessions Footer

    private static func renderUnlinkedSessionsFooter(
        ctx: RenderContext,
        state: WorkspaceState,
        sessions: [FlowUnlinkedSessionModel],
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

        let bandH: Float = 36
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
                x: x + 12, y: cy + 9.5,
                role: .medium, sizePt: 13.0,
                color: pal.textMuted, opacity: alpha * 0.90, clipPx: clipPx
            )
            let title = "Other active sessions (\(sessions.count))"
            ctx.drawLine(
                title,
                x: x + 28, y: cy + 10.0,
                role: .medium, sizePt: 12.2,
                color: pal.textSecondary, opacity: alpha * 0.90, clipPx: clipPx
            )
            let unlinkedHint = state.workUnlinkedSessionsExpanded ? "Hide" : "Show"
            let unlinkedHintW = Float(atlas.measureWidth(text: unlinkedHint, role: .medium, sizePt: 11.2))
            ctx.drawLine(
                unlinkedHint,
                x: x + width - 14 - unlinkedHintW, y: cy + 10.8,
                role: .medium, sizePt: 11.2,
                color: pal.textMuted, opacity: alpha * 0.82, clipPx: clipPx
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
            let rowH: Float = 46
            for sess in sessions {
                let errMsg = state.workErrorsById[sess.sessionId]
                let effRowH: Float = (errMsg != nil) ? 62 : rowH
                if cy + effRowH < viewportMinY || cy > viewportMaxY {
                    cy += effRowH
                    continue
                }
                let busy = state.workActionInFlightIds.contains(sess.sessionId)
                let promoteLabel = busy ? "Promoting…" : "Promote to Work"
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
                    color: pal.textMuted, opacity: alpha * 0.80, clipPx: clipPx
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
