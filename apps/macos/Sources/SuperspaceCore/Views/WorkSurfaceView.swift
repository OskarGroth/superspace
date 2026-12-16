import Foundation
import CoreGraphics
import simd

/// Pure-Metal, AppKit-free ADHD-Calm **Milestones** view & shared calm row/Quick-Capture primitives
/// for the Superspace **Tasks** surface (`Now` · `Milestones`).
///
/// Enforces Superspace's Design Philosophy & Strict 1-Dot Semantic Color Budget:
/// - 100% borderless open-canvas rows (zero boxed dark cards, zero enclosing borders, hover/selection wash `<= 0.05` alpha)
/// - 100% monochrome section & milestone headers (zero colored orange/red dots on headers)
/// - Neutral muted right-side micro-verbs (`>= 4.5:1` WCAG AA contrast in Dark Obsidian & Light Opal)
/// - ONLY the tiny 6pt left status glyph carries semantic color (amber = needs you, muted coral = root stuck,
///   subtle emerald ring = verified/ready, monochrome = moving/queued/done)
/// - Zero `[Status | Project]` pill bar, zero glaring white `Show done` switch, zero permanent input box,
///   zero trailing mutating row buttons, zero shortcut keycaps.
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

    /// Muted coral accent strictly for the 6pt left status glyph of root Stuck items (`>= 4.5:1` contrast in both themes).
    public static func stuckCoralColor(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.878, 0.424, 0.396, 0.96),
            SIMD4<Float>(0.722, 0.231, 0.212, 0.96),
            pal.light
        )
    }

    /// Semantic warm amber ink strictly for human `needs_you` (`>= 4.5:1` WCAG AA in both themes).
    public static func needsYouAmberInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.980, 0.757, 0.420, 0.96),
            SIMD4<Float>(0.604, 0.294, 0.000, 0.98),
            pal.light
        )
    }

    /// Subtle emerald ring accent strictly for the 6pt left status glyph of verified/ready tasks.
    public static func verifiedEmeraldColor(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.34, 0.78, 0.56, 0.92),
            SIMD4<Float>(0.10, 0.54, 0.34, 0.94),
            pal.light
        )
    }

    /// Quiet, WCAG-AA readable (`>= 4.5:1`) monochrome secondary ink for neutral right-side micro-verbs,
    /// milestone progress rollups (`2/4`, `4/4 ✓`), quiet whispers, and `↳ Waiting on:` dependency lines.
    /// Always render at full `alpha` without compounding a second dim opacity multiplier.
    public static func quietReadableInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.74, 0.74, 0.78, 0.92),
            SIMD4<Float>(0.28, 0.28, 0.32, 0.94),
            pal.light
        )
    }

    /// Higher-contrast secondary ink for metadata over a subtle selected row wash (`>= 4.5:1` WCAG AA).
    public static func selectedRowSecondaryInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.82, 0.82, 0.86, 0.96),
            SIMD4<Float>(0.22, 0.22, 0.26, 0.96),
            pal.light
        )
    }

    /// Ultra-subtle open-canvas hover/selection wash (`<= 0.05` alpha, zero enclosing border).
    public static func calmRowWashFill(pal: ThemePalette, selected: Bool) -> SIMD4<Float> {
        if selected {
            return mixColor(
                SIMD4<Float>(1, 1, 1, 0.048),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.046),
                pal.light
            )
        }
        return mixColor(
            SIMD4<Float>(1, 1, 1, 0.032),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.028),
            pal.light
        )
    }

    /// Draws the strictly 6pt left semantic status glyph (ONLY element carrying semantic color on a row!).
    public static func drawCalmStatusGlyph(
        ctx: RenderContext,
        tone: WorkspaceState.CalmGlyphTone,
        isWorking: Bool,
        isDone: Bool,
        isCanceled: Bool = false,
        centerX: Float,
        centerY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>
    ) {
        let pal = ctx.pal
        if isCanceled {
            let dashSize: CGFloat = 11.5
            let dashW = Float(ctx.atlas.measureWidth(text: "–", role: .medium, sizePt: dashSize))
            ctx.drawLine(
                "–",
                x: centerX - dashW * 0.5,
                y: centerY - Float(dashSize) * 0.6,
                role: .medium,
                sizePt: dashSize,
                color: quietReadableInk(pal: pal),
                opacity: alpha * 0.88,
                clipPx: clipPx
            )
            return
        }
        if isDone {
            let checkSize: CGFloat = 11.5
            let checkW = Float(ctx.atlas.measureWidth(text: "✓", role: .medium, sizePt: checkSize))
            ctx.drawLine(
                "✓",
                x: centerX - checkW * 0.5,
                y: centerY - Float(checkSize) * 0.6,
                role: .medium,
                sizePt: checkSize,
                color: quietReadableInk(pal: pal),
                opacity: alpha * 0.88,
                clipPx: clipPx
            )
            return
        }

        let dotSz: Float = 6.0
        let x = centerX - dotSz * 0.5
        let y = centerY - dotSz * 0.5
        switch tone {
        case .amber:
            ctx.addSolidRect(
                x: x, y: y, w: dotSz, h: dotSz,
                radius: dotSz * 0.5, fill: pal.warnAmber,
                border: .zero, borderWidth: 0,
                opacity: alpha * 0.96, clipPx: clipPx
            )
        case .coral:
            ctx.addSolidRect(
                x: x, y: y, w: dotSz, h: dotSz,
                radius: dotSz * 0.5, fill: stuckCoralColor(pal: pal),
                border: .zero, borderWidth: 0,
                opacity: alpha * 0.96, clipPx: clipPx
            )
        case .emeraldRing:
            let ringSz: Float = 6.5
            ctx.addSolidRect(
                x: centerX - ringSz * 0.5,
                y: centerY - ringSz * 0.5,
                w: ringSz,
                h: ringSz,
                radius: ringSz * 0.5,
                fill: .zero,
                border: verifiedEmeraldColor(pal: pal),
                borderWidth: 1.5,
                opacity: alpha * 0.96,
                clipPx: clipPx
            )
        case .monochrome:
            if isWorking {
                ctx.addSolidRect(
                    x: x, y: y, w: dotSz, h: dotSz,
                    radius: dotSz * 0.5, fill: pal.textSecondary,
                    border: .zero, borderWidth: 0,
                    opacity: alpha * 0.70, clipPx: clipPx
                )
            } else {
                ctx.addSolidRect(
                    x: x, y: y, w: dotSz, h: dotSz,
                    radius: dotSz * 0.5, fill: .zero,
                    border: quietReadableInk(pal: pal),
                    borderWidth: 1.25,
                    opacity: alpha * 0.78, clipPx: clipPx
                )
            }
        }
    }

    /// Maps a `FlowWorkItemModel` to its canonical 4-state status glyph spec (kept for WorkDetailView & unit tests).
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

    /// Computes ONE quiet trailing signal per Work row (legacy helper kept for source & unit-test compatibility).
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

    /// Concise relative timestamp (`now`, `2m`, `1h`, `3d`).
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

    // MARK: - On-Demand Quick Capture Drawer (Shared by `Now` & `Milestones`)

    /// Renders the inline Quick Capture well directly below the calm header ONLY when unfolded via `+` or `C`.
    /// Features `New task…` / `New milestone…` placeholder, clean `Task | Milestone` toggle, repo pill,
    /// and (for tasks) optional `Run as Goal` + `Worktree` pills.
    @discardableResult
    public static func renderQuickCaptureDrawer(
        ctx: RenderContext,
        state: WorkspaceState,
        snapshot: FlowSnapshotModel?,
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
        let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
        let wellH: Float = isTouch ? 44 : 36
        let trimmed = state.workQuickCaptureText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isMilestone = (state.workQuickCaptureKind == .milestone)
        let placeholder = isMilestone ? "New milestone…" : "New task…"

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

        let addBtnW: Float = isCompactPhone ? 64 : 56
        let rightReserve: Float = addBtnW + 14
        let textX = x + (isCompactPhone ? 14 : 12)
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
            placeholder: placeholder,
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
                title: isMilestone ? "New milestone" : "New task",
                placeholder: placeholder,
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

        if !state.workQuickCaptureSubmitting {
            appendHit(wellRect, action: .workSurfaceAction(.focusQuickCapture), label: placeholder)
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
        let addHitRect = isTouch
            ? CGRect(x: addRect.minX - 2, y: CGFloat(y), width: max(44, addRect.width + 7), height: CGFloat(max(44, wellH)))
            : addRect
        appendHit(
            addHitRect,
            action: .workSurfaceAction(.submitQuickCapture),
            label: isMilestone ? "Add milestone" : "Add task",
            isEnabled: canSubmit
        )

        // Quiet option row below input well: `Task | Milestone` toggle + Repo pill + (for tasks) `Run as Goal` + `Worktree`
        let chipH: Float = isTouch ? 30 : 24
        let chipRowH: Float = isTouch ? 44 : 26
        let chipGap: Float = isTouch ? 8 : 6
        let rowGap: Float = 6
        var pillsRowY = y + wellH + 6
        var px = x

        // Clean borderless `Task | Milestone` toggle chips
        let taskChip = UIPrimitives.drawQuietChip(
            ctx: ctx,
            label: "Task",
            x: px,
            y: pillsRowY + (chipRowH - chipH) * 0.5,
            maxW: 72,
            selected: !isMilestone,
            amberAccent: false,
            h: chipH,
            clipPx: clipPx
        )
        let taskHit = isTouch
            ? CGRect(x: taskChip.minX, y: CGFloat(pillsRowY), width: max(44, taskChip.width), height: CGFloat(chipRowH))
            : taskChip
        appendHit(
            taskHit,
            action: .workSurfaceAction(.setQuickCaptureKind(.task)),
            label: "Capture as Task",
            semantics: .radioOption(selected: !isMilestone, groupId: "capture-kind"),
            isEnabled: !state.workQuickCaptureSubmitting
        )
        px += Float(max(isTouch ? 44 : 0, taskChip.width)) + 4

        let mileChip = UIPrimitives.drawQuietChip(
            ctx: ctx,
            label: "Milestone",
            x: px,
            y: pillsRowY + (chipRowH - chipH) * 0.5,
            maxW: 100,
            selected: isMilestone,
            amberAccent: false,
            h: chipH,
            clipPx: clipPx
        )
        let mileHit = isTouch
            ? CGRect(x: mileChip.minX, y: CGFloat(pillsRowY), width: max(44, mileChip.width), height: CGFloat(chipRowH))
            : mileChip
        appendHit(
            mileHit,
            action: .workSurfaceAction(.setQuickCaptureKind(.milestone)),
            label: "Capture as Milestone",
            semantics: .radioOption(selected: isMilestone, groupId: "capture-kind"),
            isEnabled: !state.workQuickCaptureSubmitting
        )
        px += Float(mileChip.width) + chipGap + 4

        // Target repo pill
        let repoOptions = state.quickCaptureRepoOptions(in: snapshot)
        if let activeRepo = state.resolvedQuickCaptureRepo(in: snapshot) {
            let canCycle = repoOptions.count > 1
            let repoLabel = canCycle ? "\(activeRepo.label) ▾" : activeRepo.label
            let repoFontPt: CGFloat = 11.5
            let rawRepoTextW = Float(ctx.atlas.measureWidth(text: repoLabel, role: .medium, sizePt: repoFontPt))
            let maxRepoW = min(isCompactPhone ? 180 : 196, max(64, width))
            let estRepoW = min(maxRepoW, max(56, rawRepoTextW + 18))
            if px + estRepoW > x + width && px > x {
                px = x
                pillsRowY += chipRowH + rowGap
            }
            let availRepoW = min(maxRepoW, max(56, (x + width) - px))
            let fitRepoLabel = ctx.atlas.truncateSingleLine(
                text: repoLabel,
                role: .medium,
                sizePt: repoFontPt,
                maxWidthPt: CGFloat(max(24, availRepoW - 18))
            )
            let fitRepoW = min(availRepoW, max(44, Float(ctx.atlas.measureWidth(text: fitRepoLabel, role: .medium, sizePt: repoFontPt)) + 18))
            let pillY = pillsRowY + (chipRowH - chipH) * 0.5
            let repoChip = CGRect(x: CGFloat(px), y: CGFloat(pillY), width: CGFloat(fitRepoW), height: CGFloat(chipH))
            let repoHovered = !isCompactPhone && canCycle && (state.hoverPointPt.map { repoChip.contains($0) } ?? false)
            let repoFill = mixColor(
                SIMD4<Float>(1, 1, 1, repoHovered ? 0.095 : 0.055),
                SIMD4<Float>(0.07, 0.07, 0.08, repoHovered ? 0.082 : 0.048),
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
                x: px + 9,
                y: pillY + (chipH - Float(repoFontPt) * 1.2) * 0.5,
                role: .medium,
                sizePt: repoFontPt,
                color: repoHovered ? pal.textPrimary : quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            let repoHit = isTouch
                ? CGRect(x: repoChip.minX, y: CGFloat(pillsRowY), width: max(44, repoChip.width), height: CGFloat(chipRowH))
                : repoChip
            appendHit(
                repoHit,
                action: .workSurfaceAction(.cycleQuickCaptureRepo),
                label: "Target repository: \(activeRepo.label)",
                isEnabled: canCycle && !state.workQuickCaptureSubmitting
            )
            px += fitRepoW + chipGap
        }

        // Task-only options: `Run as Goal` + `Worktree`
        if !isMilestone {
            let estGoalW: Float = 94
            if px + estGoalW > x + width && px > x {
                px = x
                pillsRowY += chipRowH + rowGap
            }
            let goalChip = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: "Run as Goal",
                x: px,
                y: pillsRowY + (chipRowH - chipH) * 0.5,
                maxW: min(isCompactPhone ? 150 : 132, max(64, (x + width) - px)),
                selected: state.workQuickCaptureStartGoal,
                amberAccent: false,
                h: chipH,
                clipPx: clipPx
            )
            let goalHit = isTouch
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

            let estWtW: Float = 78
            if px + estWtW > x + width && px > x {
                px = x
                pillsRowY += chipRowH + rowGap
            }
            let wtChip = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: "Worktree",
                x: px,
                y: pillsRowY + (chipRowH - chipH) * 0.5,
                maxW: min(isCompactPhone ? 120 : 104, max(56, (x + width) - px)),
                selected: state.workQuickCaptureCreateWorktree,
                amberAccent: false,
                h: chipH,
                clipPx: clipPx
            )
            let wtHit = isTouch
                ? CGRect(x: wtChip.minX, y: CGFloat(pillsRowY), width: max(44, wtChip.width), height: CGFloat(chipRowH))
                : wtChip
            appendHit(
                wtHit,
                action: .workSurfaceAction(.toggleQuickCaptureWorktree),
                label: "Isolated Worktree",
                semantics: .switchToggle(isOn: state.workQuickCaptureCreateWorktree),
                isEnabled: !state.workQuickCaptureSubmitting
            )
        }

        var totalH = (pillsRowY + chipRowH) - y
        if let errText = inlineError {
            let errY = y + totalH + 6
            let fitErr = ctx.atlas.truncateSingleLine(text: errText, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(60, width - 8)))
            let errInk = mixColor(SIMD4<Float>(0.98, 0.54, 0.56, 0.96), pal.badRose, pal.light)
            ctx.drawLine(fitErr, x: x + 4, y: errY, role: .medium, sizePt: 11.2, color: errInk, opacity: alpha * 0.96, clipPx: clipPx)
            totalH += 22
        }

        return totalH
    }

    // MARK: - Shared Calm Borderless Row Renderer (Used by `Now` & `Milestones`)

    /// Renders a 100% borderless open-canvas calm row obeying the Strict 1-Dot Semantic Color Budget:
    /// - Ultra-subtle hover/selection wash (`<= 0.05` alpha, zero border, zero boxed card)
    /// - ONLY the 6pt left glyph carries semantic color
    /// - Right-side micro-verb is ALWAYS calm neutral ink (`>= 4.5:1` WCAG AA)
    /// - Zero trailing action buttons; `>= 44pt` touch target and 2-line wrapped titles on compact phone
    @discardableResult
    public static func renderCalmRow(
        ctx: RenderContext,
        state: WorkspaceState,
        rowId: String,
        title: String,
        subtitleContext: String?,
        presenceText: String?,
        microVerb: String?,
        glyphTone: WorkspaceState.CalmGlyphTone,
        isWorking: Bool,
        isDone: Bool,
        isCanceled: Bool = false,
        isSubItem: Bool,
        isSelected: Bool,
        blockingDeps: [FlowWorkBlockingDependencyModel],
        action: HitAction,
        accessibilityLabel: String,
        peekProof: FlowProofRefModel? = nil,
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
        let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
        let rawTitle = title.isEmpty ? "Untitled task" : title
        let hasDepWhisper = !blockingDeps.isEmpty
        let depH: Float = hasDepWhisper ? (isTouch ? 44 : 20) : 0
        let depBottomPad: Float = (hasDepWhisper && !isCompactPhone) ? 4 : 0

        // Unified calm task-title weight across `Now`, milestone children, and `Other tasks` (Semibold reserved for milestone headers!)
        let compactTitleFontPt: CGFloat = 14.0
        let compactTitleLineH: Float = 19.0
        let compactTitleX = x + (isSubItem ? 24 : 26)
        let compactRightReserve: Float = 6
        let compactMaxTitleW = max(60, width - (compactTitleX - x) - compactRightReserve)
        let compactTitleRole: FontRole = .regular
        let compactTitleLines: [String] = {
            guard isCompactPhone else { return [] }
            let rawWrapped = atlas.wrapLines(
                text: rawTitle,
                role: compactTitleRole,
                sizePt: compactTitleFontPt,
                maxWidthPt: CGFloat(compactMaxTitleW),
                maxLines: 3
            )
            if rawWrapped.count <= 2 { return rawWrapped }
            let line1 = rawWrapped[0]
            let tail = rawWrapped[1...].joined(separator: " ")
            let fitLine2 = atlas.truncateSingleLine(
                text: tail,
                role: compactTitleRole,
                sizePt: compactTitleFontPt,
                maxWidthPt: CGFloat(compactMaxTitleW)
            )
            return [line1, fitLine2]
        }()
        let compactTitleLineCount = max(1, compactTitleLines.count)

        let compactMetaParts: [String] = {
            var parts: [String] = []
            if let pres = presenceText, !pres.isEmpty {
                parts.append(pres)
            } else if let ctxStr = subtitleContext, !ctxStr.isEmpty {
                parts.append(ctxStr)
            }
            if let verb = microVerb, !verb.isEmpty {
                parts.append(verb)
            }
            return parts
        }()
        let hasCompactMeta = !compactMetaParts.isEmpty
        let compactTitleTopPad: Float = isSubItem ? 10.0 : 11.0
        let compactMetaBlockH: Float = hasCompactMeta ? 20.0 : 0.0
        let compactRowH: Float = max(
            isSubItem ? 48.0 : 54.0,
            ceil(compactTitleTopPad + Float(compactTitleLineCount) * compactTitleLineH + compactMetaBlockH + 10.0)
        )

        let hasDesktopPresence = !isCompactPhone && (presenceText != nil)
        let hasDesktopSubtitle = !isCompactPhone && (presenceText != nil || hasDepWhisper)
        let baseRowH: Float = {
            if isCompactPhone { return compactRowH }
            if hasDesktopPresence { return isSubItem ? 48 : 52 }
            if hasDepWhisper { return 27 }
            return isSubItem ? 36 : 40
        }()
        let totalRowH: Float = baseRowH + depH + depBottomPad

        // Record exact content-space Y span before viewport culling so J/K reveals smoothly
        state.workRowFramesById[rowId] = (minY: contentCursorY, maxY: contentCursorY + totalRowH)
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

        // Ultra-subtle borderless hover/selection wash (`<= 0.05` alpha, zero border, zero boxed card!)
        // On touch-first compact phone, omit resting keyboard-selection fill so every row stays 100% open-canvas.
        let showSelectedWash = isSelected && !isCompactPhone
        if showSelectedWash || isHovered {
            ctx.addSolidRect(
                x: x, y: y + 1, w: width, h: max(4, totalRowH - 2),
                radius: isCompactPhone ? 10 : 8,
                fill: calmRowWashFill(pal: pal, selected: showSelectedWash),
                border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
        }

        appendHit(rowRect, action: action, label: accessibilityLabel)

        let mutedInk = isSelected ? selectedRowSecondaryInk(pal: pal) : quietReadableInk(pal: pal)

        func drawInlineDependencyWhisper(at depY: Float) {
            guard let first = blockingDeps.first else { return }
            let indentX: Float = isCompactPhone ? compactTitleX : (x + (isSubItem ? 24 : 26))
            let isArchivedDep = (first.archived == true)
            let depRect = CGRect(x: CGFloat(x), y: CGFloat(depY), width: CGFloat(width), height: CGFloat(depH))
            let depHovered = !isArchivedDep && !isCompactPhone && (state.hoverPointPt.map { depRect.contains($0) } ?? false)
            if depHovered {
                ctx.addSolidRect(
                    x: indentX - 6, y: depY + 1, w: max(20, width - (indentX - x) - 2), h: max(4, depH - 2),
                    radius: 6, fill: calmRowWashFill(pal: pal, selected: false),
                    border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                )
            }
            let extra = blockingDeps.count - 1
            let archivedSuffix = isArchivedDep ? " (archived)" : ""
            let rawLabel = extra > 0
                ? "↳ Waiting on: \(first.title)\(archivedSuffix) +\(extra) more"
                : "↳ Waiting on: \(first.title)\(archivedSuffix)"
            let fontPt: CGFloat = isCompactPhone ? 11.8 : 11.2
            let maxW = CGFloat(max(60, width - (indentX - x) - 10))
            let fitLabel = atlas.truncateSingleLine(text: rawLabel, role: .regular, sizePt: fontPt, maxWidthPt: maxW)
            let depTextY = isTouch ? (depY + (depH - Float(fontPt) * 1.2) * 0.5) : (depY + 1.5)
            ctx.drawLine(
                fitLabel,
                x: indentX,
                y: depTextY,
                role: .regular,
                sizePt: fontPt,
                color: depHovered ? pal.textPrimary : mutedInk,
                opacity: alpha,
                clipPx: clipPx
            )
            if !isArchivedDep {
                appendHit(depRect, action: .workSurfaceAction(.openWorkDetail(first.id)), label: "Waiting on \(first.title)")
            }
        }

        if isCompactPhone {
            // Compact phone row: 6pt semantic glyph + 2-line wrapped title + unified right-aligned neutral micro-verb (zero floating `›` chevron!)
            let titleY = y + compactTitleTopPad
            let line1MidY = titleY + compactTitleLineH * 0.48
            drawCalmStatusGlyph(
                ctx: ctx,
                tone: glyphTone,
                isWorking: isWorking,
                isDone: isDone,
                isCanceled: isCanceled,
                centerX: x + 11.0,
                centerY: line1MidY,
                alpha: alpha,
                clipPx: clipPx
            )

            for (idx, line) in compactTitleLines.enumerated() {
                ctx.drawLine(
                    line,
                    x: compactTitleX,
                    y: titleY + Float(idx) * compactTitleLineH,
                    role: compactTitleRole,
                    sizePt: compactTitleFontPt,
                    color: (isDone || isCanceled) ? mutedInk : pal.textPrimary,
                    opacity: (isDone || isCanceled) ? alpha : alpha * 0.96,
                    clipPx: clipPx
                )
            }

            if hasCompactMeta {
                let metaY = titleY + Float(compactTitleLineCount) * compactTitleLineH + 3.0
                let metaFontPt: CGFloat = 12.0
                let leftMeta: String? = (presenceText?.isEmpty == false) ? presenceText : subtitleContext
                let rightVerb = microVerb

                if let verb = rightVerb, !verb.isEmpty {
                    let maxVerbW = min(136, max(56, compactMaxTitleW * 0.46))
                    let fitVerb = atlas.truncateSingleLine(text: verb, role: .regular, sizePt: metaFontPt, maxWidthPt: CGFloat(maxVerbW))
                    let verbW = Float(atlas.measureWidth(text: fitVerb, role: .regular, sizePt: metaFontPt))
                    if let lm = leftMeta, !lm.isEmpty {
                        let leftAvail = max(40, compactMaxTitleW - verbW - 10)
                        let fitLeft = atlas.truncateSingleLine(text: lm, role: .regular, sizePt: metaFontPt, maxWidthPt: CGFloat(leftAvail))
                        ctx.drawLine(
                            fitLeft,
                            x: compactTitleX,
                            y: metaY,
                            role: .regular,
                            sizePt: metaFontPt,
                            color: mutedInk,
                            opacity: alpha,
                            clipPx: clipPx
                        )
                    }
                    // Unified right-aligned micro-verb placement across `Now`, milestone children, AND `Other tasks`!
                    ctx.drawLine(
                        fitVerb,
                        x: x + width - compactRightReserve - verbW,
                        y: metaY,
                        role: .regular,
                        sizePt: metaFontPt,
                        color: mutedInk,
                        opacity: alpha,
                        clipPx: clipPx
                    )
                } else if let lm = leftMeta, !lm.isEmpty {
                    let fitLeft = atlas.truncateSingleLine(text: lm, role: .regular, sizePt: metaFontPt, maxWidthPt: CGFloat(compactMaxTitleW))
                    ctx.drawLine(
                        fitLeft,
                        x: compactTitleX,
                        y: metaY,
                        role: .regular,
                        sizePt: metaFontPt,
                        color: mutedInk,
                        opacity: alpha,
                        clipPx: clipPx
                    )
                }
            }

            if hasDepWhisper {
                drawInlineDependencyWhisper(at: y + baseRowH)
            }

            // Whisper inset hairline separating rows softly on compact phone
            ctx.addSolidRect(
                x: compactTitleX,
                y: y + totalRowH - 0.5,
                w: max(0, width - (compactTitleX - x)),
                h: 0.5,
                radius: 0,
                fill: pal.hairlineColor,
                opacity: alpha * 0.34,
                clipPx: clipPx
            )

            ctx.addAXStaticText(
                id: "tasks:row:\(rowId)",
                region: .slot,
                text: microVerb.map { "\(rawTitle) — \($0)" } ?? rawTitle,
                rectPt: CGRect(x: CGFloat(compactTitleX), y: CGFloat(y + 4), width: CGFloat(compactMaxTitleW), height: CGFloat(baseRowH - 8))
            )
            return totalRowH
        }

        // Desktop / wide open-canvas row (100% borderless, strict 1-dot color budget)
        let titleFontPt: CGFloat = 13.2
        let line1CenterY: Float = hasDesktopSubtitle
            ? (y + 16.0)
            : (y + baseRowH * 0.5)

        drawCalmStatusGlyph(
            ctx: ctx,
            tone: glyphTone,
            isWorking: isWorking,
            isDone: isDone,
            isCanceled: isCanceled,
            centerX: x + 12.0,
            centerY: line1CenterY,
            alpha: alpha,
            clipPx: clipPx
        )

        // Neutral muted right-side micro-verb (`>= 4.5:1` WCAG AA, NEVER bright orange/red/green!)
        let verbFontPt: CGFloat = 11.6
        var rightReserve: Float = 10
        if let verb = microVerb, !verb.isEmpty {
            let maxVerbW = min(190, max(64, width * 0.34))
            let fitVerb = atlas.truncateSingleLine(text: verb, role: .regular, sizePt: verbFontPt, maxWidthPt: CGFloat(maxVerbW))
            let verbW = Float(atlas.measureWidth(text: fitVerb, role: .regular, sizePt: verbFontPt))
            let verbX = x + width - 10 - verbW
            let verbY = line1CenterY - Float(verbFontPt) * 0.6
            ctx.drawLine(
                fitVerb,
                x: verbX,
                y: verbY,
                role: .regular,
                sizePt: verbFontPt,
                color: mutedInk,
                opacity: alpha,
                clipPx: clipPx
            )
            if let proof = peekProof {
                let sigHitRect = CGRect(
                    x: CGFloat(verbX - 6),
                    y: CGFloat(y + 4),
                    width: CGFloat(verbW + 12),
                    height: CGFloat(max(12, baseRowH - 8))
                )
                appendHit(sigHitRect, action: .peekFlowProof(proof), label: "Peek proof for \(rawTitle)")
            }
            rightReserve = verbW + 24
        }

        // Crisp title + optional quiet muted milestone/repo context (consistent Regular weight; Semibold reserved for milestone headers!)
        let titleX = x + (isSubItem ? 26 : 28)
        let titleRole: FontRole = .regular
        let ctxFontPt: CGFloat = 11.4
        let cleanContext = subtitleContext?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasContext = (cleanContext?.isEmpty == false)
        let rawCtxW: Float = hasContext ? (Float(atlas.measureWidth(text: cleanContext!, role: .regular, sizePt: ctxFontPt)) + 14) : 0
        let availLine1 = max(60, width - (titleX - x) - rightReserve)
        let showInlineContext = hasContext && availLine1 > rawCtxW + 130
        let titleMaxW = CGFloat(max(40, availLine1 - (showInlineContext ? rawCtxW : 0)))
        let fittedTitle = atlas.truncateSingleLine(text: rawTitle, role: titleRole, sizePt: titleFontPt, maxWidthPt: titleMaxW)
        let fittedTitleW = Float(atlas.measureWidth(text: fittedTitle, role: titleRole, sizePt: titleFontPt))
        let titleY = line1CenterY - Float(titleFontPt) * 0.6

        ctx.drawLine(
            fittedTitle,
            x: titleX,
            y: titleY,
            role: titleRole,
            sizePt: titleFontPt,
            color: (isDone || isCanceled) ? mutedInk : pal.textPrimary,
            opacity: (isDone || isCanceled) ? alpha : alpha * 0.96,
            clipPx: clipPx
        )

        if showInlineContext, let ctxText = cleanContext {
            ctx.drawLine(
                ctxText,
                x: titleX + fittedTitleW + 10,
                y: line1CenterY - Float(ctxFontPt) * 0.6 + 0.3,
                role: .regular,
                sizePt: ctxFontPt,
                color: mutedInk,
                opacity: alpha * 0.88,
                clipPx: clipPx
            )
        }

        if let presence = presenceText, !presence.isEmpty {
            let presFontPt: CGFloat = 11.4
            let presMaxW = CGFloat(max(60, width - (titleX - x) - 12))
            let fitPres = atlas.truncateSingleLine(text: presence, role: .regular, sizePt: presFontPt, maxWidthPt: presMaxW)
            ctx.drawLine(
                fitPres,
                x: titleX,
                y: titleY + Float(titleFontPt) * 1.40,
                role: .regular,
                sizePt: presFontPt,
                color: mutedInk,
                opacity: alpha,
                clipPx: clipPx
            )
        }

        if hasDepWhisper {
            drawInlineDependencyWhisper(at: y + baseRowH)
        }

        ctx.addAXStaticText(
            id: "tasks:row:\(rowId)",
            region: .slot,
            text: microVerb.map { "\(rawTitle) — \($0)" } ?? rawTitle,
            rectPt: CGRect(x: CGFloat(titleX), y: CGFloat(y + 4), width: titleMaxW, height: CGFloat(baseRowH - 8))
        )
        return totalRowH
    }

    // MARK: - Strategic `Milestones` View Renderer

    /// Renders the ADHD-Calm `Milestones` projection inside `FlowSurfaceView`'s scrollable body area.
    /// Zero `[Status | Project]` bar, zero white `Show done` switch, zero permanent capture bar.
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

        // 1. Scoped list-level error banner (surfaces rollback/409 errors cleanly)
        let unlinkedSessionIds = Set(snapshot.unlinkedActiveSessions.map(\.sessionId))
        let listErrorEntry: (workId: String, message: String)? = {
            if let sel = state.selectedWorkId,
               let msg = state.workErrorsById[sel]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !msg.isEmpty {
                return (sel, msg)
            }
            for (wid, rawMsg) in state.workErrorsById where !unlinkedSessionIds.contains(wid) {
                let msg = rawMsg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !msg.isEmpty { return (wid, msg) }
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
        }

        // 2. Strategic Milestones Projection
        let projection = state.buildMilestonesProjection(in: snapshot)
        let hasMilestones = !projection.activeMilestones.isEmpty || !projection.quietMilestones.isEmpty
        let hasAnyVisible = hasMilestones || !projection.otherTasks.isEmpty
        let showRepoTagOnLoose = projection.distinctRepos.count > 1 && state.workSelectedRepoFilter == nil

        if !hasAnyVisible && projection.completedCount == 0 && !state.workShowDone {
            let emptyTop = max(cursorY + 36, (bodyH - 120) * 0.34)
            let msg = "All clear"
            let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 15.5))
            ctx.drawLine(
                msg,
                x: x + max(0, (width - mw) * 0.5),
                y: drawY(emptyTop),
                role: .medium,
                sizePt: 15.5,
                color: pal.textPrimary,
                opacity: alpha * 0.94,
                clipPx: clipPx
            )
            let sub = "No active milestones or open tasks right now."
            let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12.4, maxWidthPt: CGFloat(width))
            let subW = Float(atlas.measureWidth(text: fitSub, role: .regular, sizePt: 12.4))
            ctx.drawLine(
                fitSub,
                x: x + max(0, (width - subW) * 0.5),
                y: drawY(emptyTop + 26),
                role: .regular,
                sizePt: 12.4,
                color: quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            cursorY = emptyTop + 66
        } else {
            // 2A. Active Milestones right at top level (expanded by default!)
            for mView in projection.activeMilestones {
                cursorY += renderActiveMilestoneSection(
                    ctx: ctx,
                    state: state,
                    view: mView,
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
                cursorY += compact ? 14 : 18
            }

            // 2B. Auto-collapsed Quiet Milestones (completed or untouched upcoming-only -> 1 whisper line!)
            if !projection.quietMilestones.isEmpty {
                for qView in projection.quietMilestones {
                    cursorY += renderQuietMilestoneWhisper(
                        ctx: ctx,
                        state: state,
                        view: qView,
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
                cursorY += compact ? 12 : 16
            }

            // 2C. Loose non-milestone open tasks (`Other tasks` header ONLY when milestones appear above)
            if !projection.otherTasks.isEmpty {
                if hasMilestones {
                    let headerH: Float = compact ? 32 : 26
                    let hy = drawY(cursorY)
                    if hy + headerH >= viewportMinY && hy <= viewportMaxY {
                        let labelFontPt: CGFloat = compact ? 12.6 : 12.0
                        let titleText = "Other tasks"
                        ctx.drawLine(
                            titleText,
                            x: x + 4,
                            y: hy + (headerH - Float(labelFontPt) * 1.2) * 0.5 - 1,
                            role: .medium,
                            sizePt: labelFontPt,
                            color: quietReadableInk(pal: pal),
                            opacity: alpha,
                            clipPx: clipPx
                        )
                        let titleW = Float(atlas.measureWidth(text: titleText, role: .medium, sizePt: labelFontPt))
                        ctx.drawLine(
                            "\(projection.otherTasks.count)",
                            x: x + 4 + titleW + 8,
                            y: hy + (headerH - Float(labelFontPt) * 1.2) * 0.5 - 1,
                            role: .regular,
                            sizePt: compact ? 11.8 : 11.4,
                            color: quietReadableInk(pal: pal),
                            opacity: alpha * 0.85,
                            clipPx: clipPx
                        )
                        ctx.addSolidRect(
                            x: x + 4, y: hy + headerH - 1.5, w: max(0, width - 8), h: 0.5,
                            radius: 0, fill: pal.hairlineColor,
                            opacity: alpha * 0.65, clipPx: clipPx
                        )
                    }
                    cursorY += headerH + 4
                }

                for task in projection.otherTasks {
                    cursorY += renderWorkItemWithChildren(
                        ctx: ctx,
                        state: state,
                        item: task,
                        showProjectTag: showRepoTagOnLoose,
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
                cursorY += compact ? 14 : 18
            }
        }

        // 3. Quiet bottom-of-list monochrome disclosure row: `▸ Completed · N` (fetches `/api/work?includeDone=1` on demand!)
        let completedDisclosureH: Float = compact ? 44 : 32
        let cdY = drawY(cursorY)
        if cdY + completedDisclosureH >= viewportMinY && cdY <= viewportMaxY {
            let rowRect = CGRect(x: CGFloat(x), y: CGFloat(cdY), width: CGFloat(width), height: CGFloat(completedDisclosureH))
            let hovered = !compact && (state.hoverPointPt.map { rowRect.contains($0) } ?? false)
            if hovered {
                ctx.addSolidRect(
                    x: x, y: cdY + 1, w: width, h: max(4, completedDisclosureH - 2),
                    radius: 8, fill: calmRowWashFill(pal: pal, selected: false),
                    border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                )
            }
            let chev = state.workShowDone ? "▾" : "▸"
            let labelText = projection.completedCount > 0
                ? "\(chev) Completed · \(projection.completedCount)"
                : "\(chev) Completed"
            let fontPt: CGFloat = compact ? 12.8 : 12.0
            ctx.drawLine(
                labelText,
                x: x + 6,
                y: cdY + (completedDisclosureH - Float(fontPt) * 1.2) * 0.5,
                role: .medium,
                sizePt: fontPt,
                color: hovered ? pal.textPrimary : quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(
                rowRect,
                action: .workSurfaceAction(.toggleShowDone),
                label: projection.completedCount > 0 ? "Completed · \(projection.completedCount)" : "Completed",
                semantics: .switchToggle(isOn: state.workShowDone)
            )
        }
        cursorY += completedDisclosureH + 4

        if state.workShowDone {
            if projection.completedTasks.isEmpty {
                let emptyH: Float = 28
                let ey = drawY(cursorY)
                if ey + emptyH >= viewportMinY && ey <= viewportMaxY {
                    ctx.drawLine(
                        "No completed tasks yet.",
                        x: x + 24,
                        y: ey + 6,
                        role: .regular,
                        sizePt: 11.8,
                        color: quietReadableInk(pal: pal),
                        opacity: alpha * 0.85,
                        clipPx: clipPx
                    )
                }
                cursorY += emptyH + 6
            } else {
                for doneItem in projection.completedTasks {
                    let isCanceled = WorkspaceState.isCanceledWorkItem(doneItem)
                    let rowH = renderCalmRow(
                        ctx: ctx,
                        state: state,
                        rowId: doneItem.id,
                        title: doneItem.title,
                        subtitleContext: showRepoTagOnLoose && !doneItem.projectName.isEmpty && doneItem.projectName != "Workspace" ? doneItem.projectName : nil,
                        presenceText: nil,
                        microVerb: isCanceled ? "Canceled" : "Done",
                        glyphTone: .monochrome,
                        isWorking: false,
                        isDone: !isCanceled,
                        isCanceled: isCanceled,
                        isSubItem: false,
                        isSelected: state.selectedWorkId == doneItem.id,
                        blockingDeps: [],
                        action: .workSurfaceAction(.openWorkDetail(doneItem.id)),
                        accessibilityLabel: doneItem.title,
                        peekProof: WorkspaceController.primaryProofRef(for: doneItem),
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
                    cursorY += rowH
                }
                cursorY += 10
            }
        }

        // Generous bottom scroll clearance on compact phone so the last row clears the floating Sky Capsule cleanly
        if compact {
            cursorY += 112
        }

        return cursorY
    }

    // MARK: - Active Milestone Section & Quiet Milestone Whisper

    private static func renderActiveMilestoneSection(
        ctx: RenderContext,
        state: WorkspaceState,
        view: WorkspaceState.MilestoneGroupView,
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
        let isCollapsed = state.collapsedActiveMilestoneIds.contains(view.milestone.id)
        let isMultiRepo = (view.milestone.projectKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || view.milestone.projectName == "Multi-repo"

        func appendHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }

        // Calm monochrome milestone header row (zero colored badges, zero boxed cards!)
        let headerH: Float = isCompactPhone ? 44 : 34
        state.workRowFramesById[view.milestone.id] = (minY: localContentY, maxY: localContentY + headerH)
        if cy + headerH >= viewportMinY && cy <= viewportMaxY {
            let headerRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(headerH))
            let hovered = !isCompactPhone && (state.hoverPointPt.map { headerRect.contains($0) } ?? false)
            if hovered {
                ctx.addSolidRect(
                    x: x, y: cy + 1, w: width, h: max(4, headerH - 3),
                    radius: 8, fill: calmRowWashFill(pal: pal, selected: false),
                    border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                )
            }

            // Inline metadata next to milestone title: progress (`2/4` or `4/4 ✓`) + quiet inline active backends (`· Codex` when running)
            // Never place backends flush-right in the status-verb column so the column stays strictly unambiguous!
            let metaFontPt: CGFloat = isCompactPhone ? 11.8 : 11.4
            let metaY = cy + (headerH - Float(metaFontPt) * 1.2) * 0.5 - 1
            let rightLimitX = x + width - 6

            // Left: disclosure chevron (`▾` / `▸`) with snug 6-7pt gap matching collapsed whisper rows
            let chev = isCollapsed ? "▸" : "▾"
            let chevFontPt: CGFloat = isCompactPhone ? 13.0 : 12.2
            ctx.drawLine(
                chev,
                x: x + 6,
                y: cy + (headerH - Float(chevFontPt) * 1.2) * 0.5 - 1,
                role: .medium,
                sizePt: chevFontPt,
                color: quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )

            let titleX = x + (isCompactPhone ? 21 : 20)
            let titleFontPt: CGFloat = isCompactPhone ? 14.5 : 13.8
            let baseProgress = view.completed ? "\(view.doneCount)/\(view.totalCount) ✓" : "\(view.doneCount)/\(view.totalCount)"
            let backendsText = view.activeBackends.map(WorkspaceState.formatBackendDisplayName).joined(separator: " · ")
            let inlineMeta = backendsText.isEmpty ? baseProgress : "\(baseProgress) · \(backendsText)"
            let maxMetaW = min(180, max(36, (rightLimitX - titleX) * 0.42))
            let fitMeta = atlas.truncateSingleLine(text: inlineMeta, role: .regular, sizePt: metaFontPt, maxWidthPt: CGFloat(maxMetaW))
            let metaW = Float(atlas.measureWidth(text: fitMeta, role: .regular, sizePt: metaFontPt)) + 10
            let maxTitleW = max(56, (rightLimitX - titleX) - metaW - 4)
            let fitTitle = atlas.truncateSingleLine(
                text: view.milestone.title.isEmpty ? "Milestone" : view.milestone.title,
                role: .semibold,
                sizePt: titleFontPt,
                maxWidthPt: CGFloat(maxTitleW)
            )
            let fitTitleW = Float(atlas.measureWidth(text: fitTitle, role: .semibold, sizePt: titleFontPt))
            ctx.drawLine(
                fitTitle,
                x: titleX,
                y: cy + (headerH - Float(titleFontPt) * 1.2) * 0.5 - 1,
                role: .semibold,
                sizePt: titleFontPt,
                color: pal.textPrimary,
                opacity: alpha * 0.96,
                clipPx: clipPx
            )
            ctx.drawLine(
                fitMeta,
                x: titleX + fitTitleW + 9,
                y: metaY,
                role: .regular,
                sizePt: metaFontPt,
                color: quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )

            // Whisper bottom hairline
            ctx.addSolidRect(
                x: x + 4, y: cy + headerH - 1.5, w: max(0, width - 8), h: 0.5,
                radius: 0, fill: pal.hairlineColor,
                opacity: alpha * 0.65, clipPx: clipPx
            )

            // Separate hit targets: chevron toggles collapse (`44pt` wide on touch), title/rest opens Milestone Detail
            let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
            let toggleW: Float = isTouch ? 44 : 24
            let toggleRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(toggleW), height: CGFloat(headerH))
            let titleRect = CGRect(x: CGFloat(x + toggleW), y: CGFloat(cy), width: CGFloat(max(44, width - toggleW)), height: CGFloat(headerH))
            appendHit(
                titleRect,
                action: .workSurfaceAction(.openWorkDetail(view.milestone.id)),
                label: "Open milestone \(view.milestone.title)"
            )
            appendHit(
                toggleRect,
                action: .workSurfaceAction(.toggleActiveMilestoneCollapsed(milestoneId: view.milestone.id)),
                label: isCollapsed ? "Expand \(view.milestone.title)" : "Collapse \(view.milestone.title)",
                semantics: .switchToggle(isOn: !isCollapsed)
            )
        }
        cy += headerH + 2
        localContentY += headerH + 2

        if !isCollapsed && !view.openTasks.isEmpty {
            let subIndent: Float = isCompactPhone ? 18 : 22
            let guideStartY = cy + 4
            for task in view.openTasks {
                let rowH = renderWorkTaskRow(
                    ctx: ctx,
                    state: state,
                    item: task,
                    isSubItem: true,
                    showProjectTag: isMultiRepo,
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
                cy += rowH
                localContentY += rowH
            }
            let guideH = max(0, cy - guideStartY - 8)
            if guideH > 4 && guideStartY + guideH >= viewportMinY && guideStartY <= viewportMaxY {
                ctx.addSolidRect(
                    x: x + 10.5,
                    y: guideStartY,
                    w: 0.5,
                    h: guideH,
                    radius: 0,
                    fill: pal.hairlineColor,
                    opacity: alpha * 0.65,
                    clipPx: clipPx
                )
            }
        }

        return cy - y
    }

    private static func renderQuietMilestoneWhisper(
        ctx: RenderContext,
        state: WorkspaceState,
        view: WorkspaceState.MilestoneGroupView,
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
        let isExpanded = state.expandedCompletedMilestoneIds.contains(view.milestone.id)
        let isMultiRepo = (view.milestone.projectKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || view.milestone.projectName == "Multi-repo"

        func appendHit(_ rect: CGRect, action: HitAction, label: String, semantics: ControlSemantics = .button) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot, semantics: semantics))
        }

        // Single quiet monochrome whisper line (`▸ v0.1 Launch · 4/4 ✓` or `▸ Q3 Polish · 3 tasks`)
        let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
        let rowH: Float = isTouch ? 44 : 30
        state.workRowFramesById[view.milestone.id] = (minY: localContentY, maxY: localContentY + rowH)
        if cy + rowH >= viewportMinY && cy <= viewportMaxY {
            let rowRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(rowH))
            let isSelected = (state.selectedWorkId == view.milestone.id)
            let showSelectedWash = isSelected && !isCompactPhone
            let hovered = !isCompactPhone && (state.hoverPointPt.map { rowRect.contains($0) } ?? false)
            if showSelectedWash || hovered {
                ctx.addSolidRect(
                    x: x, y: cy + 1, w: width, h: max(4, rowH - 2),
                    radius: 8, fill: calmRowWashFill(pal: pal, selected: showSelectedWash),
                    border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                )
            }
            let chev = isExpanded ? "▾" : "▸"
            let suffix: String = {
                if view.completed { return "\(view.doneCount)/\(view.totalCount) ✓" }
                if view.totalCount == 0 { return "0 tasks" }
                return "\(view.totalCount) \(view.totalCount == 1 ? "task" : "tasks")"
            }()
            let fullText = "\(chev) \(view.milestone.title) · \(suffix)"
            let fontPt: CGFloat = isCompactPhone ? 13.0 : 12.2
            let fitText = atlas.truncateSingleLine(text: fullText, role: .regular, sizePt: fontPt, maxWidthPt: CGFloat(max(60, width - 16)))
            ctx.drawLine(
                fitText,
                x: x + 6,
                y: cy + (rowH - Float(fontPt) * 1.2) * 0.5,
                role: .regular,
                sizePt: fontPt,
                color: hovered ? pal.textPrimary : quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            // Direct touch/click route to Milestone Detail: empty milestones open Detail anywhere on the row;
            // non-empty milestones split leading chevron (expand/collapse) vs title/rest (open Detail)!
            if view.allTasks.isEmpty {
                appendHit(
                    rowRect,
                    action: .workSurfaceAction(.openWorkDetail(view.milestone.id)),
                    label: "Open milestone \(view.milestone.title)"
                )
            } else {
                let toggleW: Float = isTouch ? 44 : 24
                let toggleRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(toggleW), height: CGFloat(rowH))
                let titleRect = CGRect(x: CGFloat(x + toggleW), y: CGFloat(cy), width: CGFloat(max(44, width - toggleW)), height: CGFloat(rowH))
                appendHit(
                    titleRect,
                    action: .workSurfaceAction(.openWorkDetail(view.milestone.id)),
                    label: "Open milestone \(view.milestone.title)"
                )
                appendHit(
                    toggleRect,
                    action: .workSurfaceAction(.toggleQuietMilestoneExpanded(milestoneId: view.milestone.id)),
                    label: isExpanded ? "Collapse \(view.milestone.title)" : "Expand \(view.milestone.title)",
                    semantics: .switchToggle(isOn: isExpanded)
                )
            }
        }
        cy += rowH
        localContentY += rowH

        if isExpanded && !view.allTasks.isEmpty {
            let subIndent: Float = isCompactPhone ? 18 : 22
            for task in view.allTasks {
                let taskH = renderWorkTaskRow(
                    ctx: ctx,
                    state: state,
                    item: task,
                    isSubItem: true,
                    showProjectTag: isMultiRepo,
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
                cy += taskH
                localContentY += taskH
            }
        }

        return cy - y
    }

    private static func renderWorkItemWithChildren(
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
        let parentH = renderWorkTaskRow(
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

        let openSubs = item.subItems.filter { $0.archivedAt == nil && !WorkspaceState.isTerminalWorkItem($0) }
        if !openSubs.isEmpty {
            let subIndent: Float = isCompactPhone ? 18 : 22
            for sub in openSubs {
                let subH = renderWorkTaskRow(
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
        }

        return cy - y
    }

    private static func renderWorkTaskRow(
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
        let isDone = WorkspaceState.isTerminalWorkItem(item)
        let isCanceled = WorkspaceState.isCanceledWorkItem(item)
        let tone = WorkspaceState.calmWorkRowGlyphTone(for: item, referenceNowMs: referenceNowMs)
        let verb = WorkspaceState.calmWorkRowMicroVerb(for: item, referenceNowMs: referenceNowMs)
        let presence = WorkspaceState.formatWorkLivePresence(item)
        let ctxLabel: String? = {
            if showProjectTag && !item.projectName.isEmpty && item.projectName != "Workspace" && item.projectName != "Multi-repo" {
                return item.projectName
            }
            return nil
        }()
        let blockingDeps: [FlowWorkBlockingDependencyModel] = isDone ? [] : (item.blockingDependencies ?? [])

        return renderCalmRow(
            ctx: ctx,
            state: state,
            rowId: item.id,
            title: item.title,
            subtitleContext: ctxLabel,
            presenceText: presence,
            microVerb: verb,
            glyphTone: tone,
            isWorking: item.working || item.derivedState.lowercased() == "working",
            isDone: isDone && !isCanceled,
            isCanceled: isCanceled,
            isSubItem: isSubItem,
            isSelected: state.selectedWorkId == item.id,
            blockingDeps: blockingDeps,
            action: .workSurfaceAction(.openWorkDetail(item.id)),
            accessibilityLabel: item.title,
            peekProof: WorkspaceController.primaryProofRef(for: item),
            isCompactPhone: isCompactPhone,
            x: x,
            contentCursorY: contentCursorY,
            y: y,
            width: width,
            viewportMinY: viewportMinY,
            viewportMaxY: viewportMaxY,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit
        )
    }

    // MARK: - Quiet Borderless Unlinked Active Sessions Disclosure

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

        let bandH: Float = isCompactPhone ? 44 : 32
        if cy + bandH >= viewportMinY && cy <= viewportMaxY {
            let bandRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(bandH))
            let hovered = !isCompactPhone && (state.hoverPointPt.map { bandRect.contains($0) } ?? false)
            if hovered {
                ctx.addSolidRect(
                    x: x, y: cy + 1, w: width, h: max(4, bandH - 2),
                    radius: 8, fill: calmRowWashFill(pal: pal, selected: false),
                    border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx
                )
            }
            let chev = state.workUnlinkedSessionsExpanded ? "▾" : "▸"
            let fontPt: CGFloat = isCompactPhone ? 12.8 : 12.0
            let title = "\(chev) Other active sessions · \(sessions.count)"
            ctx.drawLine(
                title,
                x: x + 6, y: cy + (bandH - Float(fontPt) * 1.2) * 0.5,
                role: .medium, sizePt: fontPt,
                color: hovered ? pal.textPrimary : quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx
            )
            appendHit(
                bandRect,
                action: .workSurfaceAction(.toggleUnlinkedSessions),
                label: "Other active sessions · \(sessions.count)",
                semantics: .switchToggle(isOn: state.workUnlinkedSessionsExpanded)
            )
        }
        cy += bandH + 4

        if state.workUnlinkedSessionsExpanded {
            for sess in sessions {
                let errMsg = state.workErrorsById[sess.sessionId]
                let busy = state.workActionInFlightIds.contains(sess.sessionId)
                let promoteLabel = busy ? "Promoting…" : "Promote to Task"

                if isCompactPhone {
                    let effRowH: Float = (errMsg != nil) ? 114 : 96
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
                        label: "Promote \(sess.title) to Task",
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
                        ctx.drawLine(fitErr, x: textX, y: cy + 92, role: .medium, sizePt: 11.0, color: errInk, opacity: alpha * 0.95, clipPx: clipPx)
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
                ctx.drawLine(fitTitle, x: textX, y: cy + 7, role: .medium, sizePt: 12.5, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: clipPx)
                let sub = sess.summary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? "\(sess.projectName) · \(sess.summary!)"
                    : sess.projectName
                let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 11.0, maxWidthPt: textMaxW)
                ctx.drawLine(fitSub, x: textX, y: cy + 25, role: .regular, sizePt: 11.0, color: quietReadableInk(pal: pal), opacity: alpha, clipPx: clipPx)
                if let errMsg {
                    let errInk = mixColor(SIMD4<Float>(0.98, 0.54, 0.56, 0.96), pal.badRose, pal.light)
                    let fitErr = atlas.truncateSingleLine(text: errMsg, role: .medium, sizePt: 10.8, maxWidthPt: CGFloat(max(60, width - 28)))
                    ctx.drawLine(fitErr, x: textX, y: cy + 43, role: .medium, sizePt: 10.8, color: errInk, opacity: alpha * 0.95, clipPx: clipPx)
                }

                let pRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: promoteLabel,
                    x: actionsStartX, y: cy + 10, w: promoteW, h: 26,
                    tone: .neutral, enabled: !busy, opacity: alpha, fontSizePt: 11.5, clipPx: clipPx
                )
                appendHit(
                    pRect,
                    action: .workSurfaceAction(.promoteUnlinkedSession(sessionId: sess.sessionId, title: sess.title)),
                    label: "Promote \(sess.title) to Task",
                    isEnabled: !busy
                )
                let oRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Open",
                    x: actionsStartX + promoteW + 6, y: cy + 10, w: openW, h: 26,
                    tone: .subtle, opacity: alpha, fontSizePt: 11.5, clipPx: clipPx
                )
                appendHit(oRect, action: .selectSession(sess.sessionId), label: "Open \(sess.title)")

                cy += effRowH
            }
        }

        return cy - y
    }
}
