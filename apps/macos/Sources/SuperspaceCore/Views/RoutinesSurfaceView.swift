import Foundation
import CoreGraphics
import simd

/// Pure-Metal, AppKit-free **Routines** Surface (`Tasks` · 3rd quiet tab beside `Now` & `Milestones`).
///
/// Enforces Superspace's Design Philosophy & UI Craft standard:
/// - 100% borderless open-canvas routine rows separated strictly by whisper `0.5pt` hairlines
/// - Strict 1-dot semantic color budget (amber = surfaced/needs-you/draft, muted coral = failed,
///   emerald ring = quiet healthy enabled, monochrome = running/paused/deferred)
/// - Full Dark Obsidian & Light Opal WCAG AA (`>= 4.5:1`) contrast parity across ALL inks, inactive segments, & subtle actions
/// - On-demand inline Routine Composer (unfolded via `+` or `⌘K → New Routine`, hidden at rest)
/// - Touch-first `>= 44pt` unclipped hit targets for every interactive control on iPhone.
public enum RoutinesSurfaceView {
    /// High-contrast rose ink for validation/API errors (`>= 4.5:1` WCAG AA in Dark Obsidian & Light Opal).
    public static func errorInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.980, 0.540, 0.560, 0.96),
            SIMD4<Float>(0.720, 0.160, 0.180, 0.98),
            pal.light
        )
    }

    /// Quiet readable muted title ink for paused routines (`>= 4.5:1` WCAG AA in both themes).
    public static func pausedTitleInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.76, 0.76, 0.80, 0.94),
            SIMD4<Float>(0.26, 0.26, 0.30, 0.95),
            pal.light
        )
    }

    /// High-contrast WCAG-AA (`>= 4.5:1`) ink for inactive segmented control labels and quiet `Open thread` links
    /// in BOTH Dark Obsidian and Light Opal (never washed out by compounded low alpha).
    public static func inactiveControlInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.78, 0.78, 0.82, 0.94),
            SIMD4<Float>(0.22, 0.22, 0.26, 0.96),
            pal.light
        )
    }

    /// High-contrast WCAG-AA (`>= 4.5:1`) danger button ink (e.g. `Archive`) across BOTH normal and hovered
    /// danger fills in Dark Obsidian and Light Opal.
    public static func dangerControlInk(pal: ThemePalette) -> SIMD4<Float> {
        mixColor(
            SIMD4<Float>(0.98, 0.56, 0.58, 0.98),
            SIMD4<Float>(0.58, 0.11, 0.14, 1.00),
            pal.light
        )
    }

    /// Renders the complete Routines tab body (on-demand composer, drafts banner, active/paused list,
    /// expandable recent-runs timeline, and calm empty/loading/error states). Returns final content `cursorY`.
    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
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
        isCompactPhone: Bool,
        referenceNowMs: Double? = nil
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
        let nowMs = referenceNowMs ?? (Date().timeIntervalSince1970 * 1000.0)
        let nowDate = Date(timeIntervalSince1970: nowMs / 1000.0)
        var cursorY = startCursorY

        state.routineRowFramesById.removeAll(keepingCapacity: true)
        state.routinesViewportHeightPt = bodyH

        func drawY(_ cy: Float) -> Float { bodyTopY + cy - scrollOffset }

        func appendHit(
            _ rect: CGRect,
            action: HitAction,
            label: String,
            semantics: ControlSemantics = .button,
            isEnabled: Bool = true
        ) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            // On touch-first iPhone, never register tiny partially-scrolled slivers (< 44pt) as accidental hit targets!
            if isTouch && (clipped.height < 43.9 || clipped.width < 43.9) {
                return
            }
            ctx.hitRegions.append(HitRegion(
                rectPt: clipped,
                action: action,
                accessibilityLabel: label,
                isEnabled: isEnabled,
                region: .slot,
                semantics: semantics
            ))
        }

        // 0. Unsupported host graceful degradation FIRST (never show composer or creation chrome on older 404 hosts!)
        if !state.routinesSupported {
            if state.routineComposer.isOpen {
                state.routineComposer.reset()
            }
            let emptyY = drawY(max(cursorY + 28, (bodyH - 64) * 0.34))
            let title = "Routines unavailable on this host"
            let tw = Float(atlas.measureWidth(text: title, role: .medium, sizePt: 14.5))
            ctx.drawLine(
                title,
                x: x + max(0, (width - tw) * 0.5),
                y: emptyY,
                role: .medium,
                sizePt: 14.5,
                color: pal.textPrimary,
                opacity: alpha * 0.94,
                clipPx: clipPx
            )
            let sub = "Update your Superspace host to schedule background routines."
            let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12.2, maxWidthPt: CGFloat(width))
            let sw = Float(atlas.measureWidth(text: fitSub, role: .regular, sizePt: 12.2))
            ctx.drawLine(
                fitSub,
                x: x + max(0, (width - sw) * 0.5),
                y: emptyY + 26,
                role: .regular,
                sizePt: 12.2,
                color: WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            return cursorY + 120
        }

        // 1. On-demand inline Routine Composer (unfolded via `+`, `⌘K → New Routine`, or `Edit`)
        if state.routineComposer.isOpen {
            let compH = renderComposer(
                ctx: ctx,
                state: state,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit,
                isCompactPhone: isCompactPhone,
                nowDate: nowDate
            )
            cursorY += compH + 18
        }

        // 2. Scoped surface error banner with 1-click Retry + Dismiss (never shown for 404 unsupported hosts)
        if let rawErr = state.routinesError?.trimmingCharacters(in: .whitespacesAndNewlines), !rawErr.isEmpty {
            let bannerH: Float = isTouch ? 44 : 32
            let by = drawY(cursorY)
            let dismissSz: Float = isTouch ? 44 : 24
            let retryW: Float = isTouch ? 68 : 54
            let retryVisualH: Float = isTouch ? 34 : 24
            let controlsReserve = retryW + 6 + dismissSz + 8
            let fitErr = atlas.truncateSingleLine(
                text: rawErr,
                role: .medium,
                sizePt: 12.0,
                maxWidthPt: CGFloat(max(60, width - controlsReserve - 8))
            )
            ctx.drawLine(
                fitErr,
                x: x + 4,
                y: by + (bannerH - 14.4) * 0.5,
                role: .medium,
                sizePt: 12.0,
                color: errorInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )

            let dismissX = x + width - dismissSz
            let dismissY = by + (bannerH - dismissSz) * 0.5
            let retryX = dismissX - 6 - retryW
            let retryVisualY = by + (bannerH - retryVisualH) * 0.5
            let retryRect = CGRect(x: CGFloat(retryX), y: CGFloat(retryVisualY), width: CGFloat(retryW), height: CGFloat(retryVisualH))
            let retryHovered = !isTouch && (state.hoverPointPt.map { retryRect.contains($0) } ?? false)
            _ = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: "Retry",
                x: retryX,
                y: retryVisualY,
                w: retryW,
                h: retryVisualH,
                tone: .neutral,
                hovered: retryHovered,
                opacity: alpha,
                fontSizePt: 11.6,
                clipPx: clipPx
            )
            let retryHit = isTouch
                ? CGRect(x: CGFloat(retryX), y: CGFloat(by), width: CGFloat(max(44, retryW)), height: CGFloat(max(44, bannerH)))
                : retryRect
            appendHit(
                retryHit,
                action: .routineSurfaceAction(.retryFetchRoutines),
                label: "Retry loading routines"
            )

            let xW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 13.0))
            ctx.drawLine(
                "×",
                x: dismissX + (dismissSz - xW) * 0.5,
                y: dismissY + (dismissSz - 15.6) * 0.5,
                role: .medium,
                sizePt: 13.0,
                color: WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(
                CGRect(x: CGFloat(dismissX), y: CGFloat(dismissY), width: CGFloat(dismissSz), height: CGFloat(dismissSz)),
                action: .routineSurfaceAction(.dismissRoutineError(routineId: nil)),
                label: "Dismiss routines error"
            )
            cursorY += bannerH + 8
        }

        let drafts = state.draftRoutines
        let routines = state.nonDraftRoutines

        // 3. Loading / disconnected / empty states
        if drafts.isEmpty && routines.isEmpty {
            if !state.routineComposer.isOpen {
                let emptyY = drawY(max(cursorY + 28, (bodyH - 80) * 0.34))
                let isLoading = state.routinesLoading || (!state.routinesLoaded && state.connected)
                let headline: String = {
                    if isLoading { return "Loading routines…" }
                    if !state.routinesLoaded && !state.connected { return "Not connected" }
                    return "No routines yet"
                }()
                let hw = Float(atlas.measureWidth(text: headline, role: .medium, sizePt: 14.8))
                ctx.drawLine(
                    headline,
                    x: x + max(0, (width - hw) * 0.5),
                    y: emptyY,
                    role: .medium,
                    sizePt: 14.8,
                    color: (!isLoading && state.routinesLoaded) ? pal.textPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha * 0.94,
                    clipPx: clipPx
                )
                if state.routinesLoaded && !isLoading {
                    let sub = "Schedule quiet background checks across your repos."
                    let fitSub = atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12.4, maxWidthPt: CGFloat(width))
                    let sw = Float(atlas.measureWidth(text: fitSub, role: .regular, sizePt: 12.4))
                    ctx.drawLine(
                        fitSub,
                        x: x + max(0, (width - sw) * 0.5),
                        y: emptyY + 26,
                        role: .regular,
                        sizePt: 12.4,
                        color: WorkSurfaceView.quietReadableInk(pal: pal),
                        opacity: alpha,
                        clipPx: clipPx
                    )
                    let btnW: Float = isTouch ? 136 : 118
                    let btnH: Float = isTouch ? 44 : 32
                    let btnX = x + (width - btnW) * 0.5
                    let btnY = emptyY + 56
                    let btnRect = UIPrimitives.drawPrimaryButton(
                        ctx: ctx,
                        label: "New routine",
                        x: btnX,
                        y: btnY,
                        w: btnW,
                        h: btnH,
                        enabled: true,
                        opacity: alpha,
                        clipPx: clipPx
                    )
                    appendHit(
                        btnRect,
                        action: .routineSurfaceAction(.toggleComposerOpen),
                        label: "New routine"
                    )
                }
                return cursorY + 140
            }
            return cursorY
        }

        // 4. Drafts awaiting explicit human approval (`draftedBy != nil && !enabled`)
        // Always displays the actual prompt + Edit action BEFORE Enable so users inspect unattended instructions!
        if !drafts.isEmpty {
            let sectionY = drawY(cursorY)
            let headingText = drafts.count == 1 ? "Draft awaiting approval" : "Drafts awaiting approval"
            ctx.drawLine(
                headingText,
                x: x + 2,
                y: sectionY + 2,
                role: .medium,
                sizePt: 12.2,
                color: WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            cursorY += 24
            drawWhisperHairline(ctx: ctx, x: x, y: drawY(cursorY), width: width, alpha: alpha, clipPx: clipPx)
            cursorY += 2

            for (idx, draft) in drafts.enumerated() {
                let rowH = renderDraftRow(
                    ctx: ctx,
                    state: state,
                    routine: draft,
                    x: x,
                    y: drawY(cursorY),
                    width: width,
                    alpha: alpha,
                    clipPx: clipPx,
                    hitClipRect: hitClipRect,
                    canHit: canHit,
                    isTouch: isTouch,
                    isCompactPhone: isCompactPhone
                )
                cursorY += rowH
                if idx + 1 < drafts.count {
                    drawWhisperHairline(ctx: ctx, x: x + 22, y: drawY(cursorY), width: max(20, width - 22), alpha: alpha, clipPx: clipPx)
                }
            }
            drawWhisperHairline(ctx: ctx, x: x, y: drawY(cursorY), width: width, alpha: alpha, clipPx: clipPx)
            cursorY += 18
        }

        // 5. Active & Paused Routines List (borderless open-canvas rows separated by whisper hairlines)
        for (idx, routine) in routines.enumerated() {
            let isExpanded = (state.expandedRoutineId == routine.id)
            let isSelected = (state.selectedRoutineId == routine.id)
            let runs = state.routineRecentRunsById[routine.id] ?? []
            let rowStartCursorY = cursorY
            let rowH = renderRoutineRow(
                ctx: ctx,
                state: state,
                routine: routine,
                recentRuns: runs,
                isExpanded: isExpanded,
                isSelected: isSelected,
                x: x,
                y: drawY(cursorY),
                width: width,
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit,
                isTouch: isTouch,
                isCompactPhone: isCompactPhone,
                nowMs: nowMs,
                nowDate: nowDate
            )
            state.routineRowFramesById[routine.id] = (minY: rowStartCursorY, maxY: rowStartCursorY + rowH)
            cursorY += rowH
            if idx + 1 < routines.count {
                drawWhisperHairline(ctx: ctx, x: x + 22, y: drawY(cursorY), width: max(20, width - 22), alpha: alpha, clipPx: clipPx)
            }
        }

        return cursorY + (isCompactPhone ? 24 : 16)
    }

    // MARK: - On-Demand Inline Routine Composer

    @discardableResult
    private static func renderComposer(
        ctx: RenderContext,
        state: WorkspaceState,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isCompactPhone: Bool,
        nowDate: Date
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let isTouch = isCompactPhone || !state.supportsLocalDesktopPreviews
        let composer = state.routineComposer
        let padX: Float = isCompactPhone ? 12 : 16
        let padY: Float = isCompactPhone ? 12 : 14
        let innerX = x + padX
        let innerW = max(120, width - padX * 2)

        func appendHit(
            _ rect: CGRect,
            action: HitAction,
            label: String,
            semantics: ControlSemantics = .button,
            isEnabled: Bool = true
        ) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            if isTouch && (clipped.height < 43.9 || clipped.width < 43.9) {
                return
            }
            ctx.hitRegions.append(HitRegion(
                rectPt: clipped,
                action: action,
                accessibilityLabel: label,
                isEnabled: isEnabled,
                region: .slot,
                semantics: semantics
            ))
        }

        // Pre-measure Config Row 1 (Repo + Profile + Backend segmented control) accurately so backend NEVER overlaps chips!
        let headerH: Float = isTouch ? 44 : 26
        let wellH: Float = isTouch ? 44 : 36
        let chipH: Float = isTouch ? 30 : 24
        let chipRowH: Float = isTouch ? 44 : 28
        let segH: Float = isTouch ? 44 : 30
        let toggleRowH: Float = isTouch ? 48 : 38
        let footerH: Float = isTouch ? 44 : 32
        let hasPreview = !composer.effectiveScheduleInputForPreview.isEmpty
            || (composer.parsedSchedulePreview != nil)
        let previewH: Float = hasPreview ? 20 : 0
        let errText = composer.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasErr = (errText?.isEmpty == false)
        let errH: Float = hasErr ? 22 : 0

        let repoOptions = state.routineRepoOptions()
        let activeCwd = state.resolvedRoutineComposerCwd()
        let activeRepoLabel: String = {
            if let matched = repoOptions.first(where: { $0.path == activeCwd }) {
                return matched.label
            }
            let leaf = (activeCwd as NSString).lastPathComponent
            return leaf.isEmpty ? "Workspace" : leaf
        }()
        let canCycleRepo = repoOptions.count > 1
        let repoChipLabel = canCycleRepo ? "\(activeRepoLabel) ▾" : activeRepoLabel

        let profiles = state.availableProfilesForRoutineBackend(composer.selectedBackend)
        let activeProfileLabel: String? = {
            if profiles.count > 1 {
                let pName = composer.selectedProfile ?? profiles.first?.name ?? "main"
                return "\(pName) ▾"
            }
            if let explicit = composer.selectedProfile, !explicit.isEmpty, explicit != "main" {
                return explicit
            }
            return nil
        }()

        let chipPadX: Float = chipH >= 30 ? 24 : 20
        let chipFontPt: CGFloat = chipH >= 30 ? 12.2 : 11.5
        let estRepoW = min(min(168, innerW * 0.55), max(isTouch ? 44 : 24, Float(atlas.measureWidth(text: repoChipLabel, role: .medium, sizePt: chipFontPt)) + chipPadX))
        let estProfW: Float = {
            guard let profLabel = activeProfileLabel else { return 0 }
            let role: FontRole = (composer.selectedProfile != nil && composer.selectedProfile != "main") ? .semibold : .medium
            let w = min(116, max(isTouch ? 44 : 24, Float(atlas.measureWidth(text: profLabel, role: role, sizePt: chipFontPt)) + chipPadX))
            return w + 6
        }()
        let minBackendSegW: Float = 186
        let wrapBackendRow = (innerW < 420) || (estRepoW + estProfW + 10 + minBackendSegW > innerW)
        let metaRowH: Float = wrapBackendRow ? (chipRowH + 8 + segH) : max(chipRowH, segH)

        let totalH: Float = padY
            + headerH + 10
            + wellH + 8          // Prompt / NL well
            + wellH + 6          // Schedule well
            + chipRowH + 4       // Preset chips
            + (hasPreview ? previewH + 6 : 0)
            + metaRowH + 10      // Repo + Profile + Backend
            + segH + 10          // Session mode (`Fresh worktree` | `Rolling session`)
            + toggleRowH + 8     // Skip when quota tight toggle
            + wellH + 12         // Optional check command well
            + (hasErr ? errH + 6 : 0)
            + footerH
            + padY

        UIPrimitives.drawSettingsGroup(
            ctx: ctx,
            x: x,
            y: y,
            w: width,
            h: totalH,
            radius: 12,
            opacity: alpha,
            clipPx: clipPx
        )

        var cy = y + padY

        // Header line: `New routine` / `Edit routine` + close button
        let titleText = composer.editingRoutineId != nil ? "Edit routine" : "New routine"
        ctx.drawLine(
            titleText,
            x: innerX,
            y: cy + (headerH - 16.2) * 0.5,
            role: .semibold,
            sizePt: 13.5,
            color: pal.textPrimary,
            opacity: alpha,
            clipPx: clipPx
        )
        let closeSz: Float = isTouch ? 44 : 24
        let closeX = innerX + innerW - closeSz
        let closeY = cy + (headerH - closeSz) * 0.5
        let xW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 14.0))
        ctx.drawLine(
            "×",
            x: closeX + (closeSz - xW) * 0.5,
            y: closeY + (closeSz - 16.8) * 0.5,
            role: .medium,
            sizePt: 14.0,
            color: WorkSurfaceView.quietReadableInk(pal: pal),
            opacity: alpha,
            clipPx: clipPx
        )
        appendHit(
            CGRect(x: CGFloat(closeX), y: CGFloat(closeY), width: CGFloat(closeSz), height: CGFloat(closeSz)),
            action: .routineSurfaceAction(.closeComposer),
            label: "Close routine composer"
        )
        cy += headerH + 10

        // Field 1: Natural-language or prompt input well
        renderComposerTextField(
            ctx: ctx,
            state: state,
            field: .prompt,
            editor: composer.promptEditor,
            title: "Routine prompt",
            placeholder: "Every weekday at 9, check flaky tests",
            focused: composer.focusedField == .prompt,
            disabled: composer.isSubmitting,
            x: innerX,
            y: cy,
            w: innerW,
            h: wellH,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit,
            isCompactPhone: isCompactPhone,
            isTouch: isTouch
        )
        cy += wellH + 8

        // Field 2: Dedicated Schedule input well
        renderComposerTextField(
            ctx: ctx,
            state: state,
            field: .schedule,
            editor: composer.scheduleEditor,
            title: "Schedule",
            placeholder: "Schedule (e.g. Weekdays at 9:00, Every 4h)",
            focused: composer.focusedField == .schedule,
            disabled: composer.isSubmitting,
            x: innerX,
            y: cy,
            w: innerW,
            h: wellH,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit,
            isCompactPhone: isCompactPhone,
            isTouch: isTouch
        )
        cy += wellH + 6

        // Quick preset chips (`Weekdays 9:00`, `Nightly 2:00`, `Every 4h`)
        var chipX = innerX
        let currentSchedLower = composer.effectiveScheduleInputForPreview.lowercased()
        for preset in RoutineScheduleHelper.quickPresets {
            let isSelected = (currentSchedLower == preset.scheduleText.lowercased() || currentSchedLower == preset.chip.lowercased())
            let availW = max(44, (innerX + innerW) - chipX)
            let chipRect = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: preset.chip,
                x: chipX,
                y: cy + (chipRowH - chipH) * 0.5,
                maxW: min(140, availW),
                selected: isSelected,
                amberAccent: false,
                h: chipH,
                clipPx: clipPx
            )
            let hitRect = isTouch
                ? CGRect(x: chipRect.minX, y: CGFloat(cy), width: max(44, chipRect.width), height: CGFloat(chipRowH))
                : chipRect
            appendHit(
                hitRect,
                action: .routineSurfaceAction(.applySchedulePreset(preset.scheduleText)),
                label: "Preset schedule: \(preset.chip)",
                isEnabled: !composer.isSubmitting
            )
            chipX += Float(max(isTouch ? 44 : 0, chipRect.width)) + (isTouch ? 8 : 6)
        }
        cy += chipRowH + 4

        // Live schedule preview whisper (`"Weekdays at 9:00 · Next Mon 9:00"`)
        if hasPreview {
            let previewSource = composer.effectiveScheduleInputForPreview
            let previewDisplay: (text: String, isError: Bool) = {
                if let server = composer.parsedSchedulePreview,
                   composer.parsedScheduleSourceText.lowercased() == previewSource.lowercased() {
                    if server.ok {
                        let lbl = server.scheduleSpec?.label ?? server.scheduleText ?? previewSource
                        let formatted = RoutineScheduleHelper.formatScheduleAndNextRun(
                            label: lbl,
                            nextRunAtMs: server.nextRunAt,
                            enabled: true,
                            now: nowDate
                        )
                        return (formatted, false)
                    } else if let err = server.error, !err.isEmpty {
                        return (err, true)
                    }
                }
                if let local = RoutineScheduleHelper.previewLocally(previewSource, now: nowDate) {
                    let formatted = RoutineScheduleHelper.formatScheduleAndNextRun(
                        label: local.label,
                        nextRunAtMs: local.nextRunAtMs,
                        enabled: true,
                        now: nowDate
                    )
                    return (formatted, false)
                }
                if composer.isParsingSchedule {
                    return ("Checking schedule…", false)
                }
                return ("Enter a schedule like Weekdays at 9:00 or Every 4h", false)
            }()
            let fitPreview = atlas.truncateSingleLine(
                text: previewDisplay.text,
                role: .medium,
                sizePt: 11.6,
                maxWidthPt: CGFloat(innerW - 4)
            )
            ctx.drawLine(
                fitPreview,
                x: innerX + 2,
                y: cy + 2,
                role: .medium,
                sizePt: 11.6,
                color: previewDisplay.isError ? errorInk(pal: pal) : WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            cy += previewH + 6
        }

        // Config Row 1: Repo selector + Profile selector + Backend segmented control (zero overlap at ALL widths!)
        var leftChipX = innerX
        let repoChipY = cy + (chipRowH - chipH) * 0.5
        let repoChip = UIPrimitives.drawQuietChip(
            ctx: ctx,
            label: repoChipLabel,
            x: leftChipX,
            y: repoChipY,
            maxW: min(168, innerW * 0.55),
            selected: false,
            amberAccent: false,
            h: chipH,
            clipPx: clipPx
        )
        let repoHit = isTouch
            ? CGRect(x: repoChip.minX, y: CGFloat(cy), width: max(44, repoChip.width), height: CGFloat(chipRowH))
            : repoChip
        appendHit(
            repoHit,
            action: .routineSurfaceAction(.cycleComposerRepo),
            label: "Target repository: \(activeRepoLabel)",
            isEnabled: canCycleRepo && !composer.isSubmitting
        )
        leftChipX += Float(max(isTouch ? 44 : 0, repoChip.width)) + 6

        if let profLabel = activeProfileLabel {
            let profChip = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: profLabel,
                x: leftChipX,
                y: repoChipY,
                maxW: min(116, max(54, (innerX + innerW) - leftChipX)),
                selected: composer.selectedProfile != nil && composer.selectedProfile != "main",
                amberAccent: false,
                h: chipH,
                clipPx: clipPx
            )
            let profHit = isTouch
                ? CGRect(x: profChip.minX, y: CGFloat(cy), width: max(44, profChip.width), height: CGFloat(chipRowH))
                : profChip
            appendHit(
                profHit,
                action: .routineSurfaceAction(.cycleComposerProfile),
                label: "Account profile: \(profLabel)",
                isEnabled: profiles.count > 1 && !composer.isSubmitting
            )
            leftChipX += Float(max(isTouch ? 44 : 0, profChip.width)) + 6
        }

        let backendIds = ["claude", "codex", "antigravity"]
        let backendLabels = ["Claude", "Codex", "Gemini"]
        let selectedBackendIdx = backendIds.firstIndex(of: composer.selectedBackend.lowercased()) ?? 0
        let actualWrapBackend = wrapBackendRow || (leftChipX + minBackendSegW + 4 > innerX + innerW)
        let backendSegW: Float = actualWrapBackend
            ? innerW
            : min(226, max(minBackendSegW, (innerX + innerW) - leftChipX - 4))
        let backendSegX: Float = actualWrapBackend ? innerX : (innerX + innerW - backendSegW)
        let backendSegY: Float = actualWrapBackend ? (cy + chipRowH + 8) : (cy + (metaRowH - segH) * 0.5)
        let segInactiveInk = inactiveControlInk(pal: pal)
        let backendRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: backendLabels,
            selectedIndex: selectedBackendIdx,
            amberIndex: nil,
            x: backendSegX,
            y: backendSegY,
            w: backendSegW,
            h: segH,
            inactiveInkOverride: segInactiveInk,
            clipPx: clipPx
        )
        for (idx, rect) in backendRects.enumerated() where idx < backendIds.count {
            appendHit(
                rect,
                action: .routineSurfaceAction(.selectComposerBackend(backendIds[idx])),
                label: "Backend: \(backendLabels[idx])",
                semantics: .radioOption(selected: idx == selectedBackendIdx, groupId: "routine-backend"),
                isEnabled: !composer.isSubmitting
            )
        }
        cy += metaRowH + 10

        // Config Row 2: Session mode segmented control (`Fresh worktree` | `Rolling session`)
        let modeIds = ["fresh_worktree", "rolling_session"]
        let modeLabels = ["Fresh worktree", "Rolling session"]
        let selectedModeIdx = (composer.sessionMode == "rolling_session") ? 1 : 0
        let modeSegW: Float = (innerW < 420) ? innerW : min(286, innerW)
        let modeRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: modeLabels,
            selectedIndex: selectedModeIdx,
            amberIndex: nil,
            x: innerX,
            y: cy,
            w: modeSegW,
            h: segH,
            inactiveInkOverride: segInactiveInk,
            clipPx: clipPx
        )
        for (idx, rect) in modeRects.enumerated() where idx < modeIds.count {
            appendHit(
                rect,
                action: .routineSurfaceAction(.setComposerSessionMode(modeIds[idx])),
                label: "Session mode: \(modeLabels[idx])",
                semantics: .radioOption(selected: idx == selectedModeIdx, groupId: "routine-session-mode"),
                isEnabled: !composer.isSubmitting
            )
        }
        cy += segH + 10

        // Config Row 3: `Skip when quota tight` native ToggleSwitch row (default ON)
        let toggleW: Float = 54
        let toggleH: Float = 24
        let toggleX = innerX + innerW - toggleW
        let toggleY = cy + (toggleRowH - toggleH) * 0.5
        let labelMaxW = CGFloat(max(80, innerW - toggleW - 18))
        let qTitle = atlas.truncateSingleLine(
            text: "Skip when quota tight",
            role: .medium,
            sizePt: 12.6,
            maxWidthPt: labelMaxW
        )
        ctx.drawLine(
            qTitle,
            x: innerX,
            y: cy + 3,
            role: .medium,
            sizePt: 12.6,
            color: pal.textPrimary,
            opacity: alpha * 0.96,
            clipPx: clipPx
        )
        let qSub = atlas.truncateSingleLine(
            text: "Defer scheduled runs when plan headroom is low",
            role: .regular,
            sizePt: 11.2,
            maxWidthPt: labelMaxW
        )
        ctx.drawLine(
            qSub,
            x: innerX,
            y: cy + 20,
            role: .regular,
            sizePt: 11.2,
            color: WorkSurfaceView.quietReadableInk(pal: pal),
            opacity: alpha,
            clipPx: clipPx
        )
        let toggleRect = CGRect(x: CGFloat(toggleX), y: CGFloat(toggleY), width: CGFloat(toggleW), height: CGFloat(toggleH))
        let toggleHovered = !isTouch && (state.hoverPointPt.map { toggleRect.contains($0) } ?? false)
        let toggleHitRect = isTouch
            ? CGRect(x: CGFloat(toggleX - 8), y: CGFloat(cy), width: max(44, CGFloat(toggleW + 8)), height: CGFloat(max(44, toggleRowH)))
            : toggleRect.insetBy(dx: -4, dy: -6)
        let togglePressed = !isTouch && !composer.isSubmitting && (state.pressedPointPt.map { toggleHitRect.contains($0) } ?? false)
        _ = UIPrimitives.drawToggleSwitch(
            ctx: ctx,
            isOn: composer.skipWhenQuotaTight,
            x: toggleX,
            y: toggleY,
            w: toggleW,
            h: toggleH,
            hovered: toggleHovered,
            opacity: alpha,
            clipPx: clipPx,
            id: "routine-composer-skip-quota",
            springs: state.controlSprings,
            isPressed: togglePressed,
            isEnabled: !composer.isSubmitting,
            reduceMotion: state.reduceMotionEnabled
        )
        appendHit(
            toggleHitRect,
            action: .routineSurfaceAction(.toggleComposerSkipWhenQuotaTight),
            label: "Skip when quota tight",
            semantics: .switchToggle(isOn: composer.skipWhenQuotaTight),
            isEnabled: !composer.isSubmitting
        )
        cy += toggleRowH + 8

        // Field 3: Optional verification command well
        renderComposerTextField(
            ctx: ctx,
            state: state,
            field: .checkCommand,
            editor: composer.checkCommandEditor,
            title: "Verification command",
            placeholder: "Optional check command (e.g. npm test)",
            focused: composer.focusedField == .checkCommand,
            disabled: composer.isSubmitting,
            x: innerX,
            y: cy,
            w: innerW,
            h: wellH,
            alpha: alpha,
            clipPx: clipPx,
            hitClipRect: hitClipRect,
            canHit: canHit,
            isCompactPhone: isCompactPhone,
            isTouch: isTouch
        )
        cy += wellH + 12

        if let errText, !errText.isEmpty {
            let fitErr = atlas.truncateSingleLine(text: errText, role: .medium, sizePt: 11.6, maxWidthPt: CGFloat(innerW))
            ctx.drawLine(
                fitErr,
                x: innerX + 2,
                y: cy,
                role: .medium,
                sizePt: 11.6,
                color: errorInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            cy += errH + 6
        }

        // Footer: Cancel + Save
        let saveLabel: String = {
            if composer.isSubmitting { return "Saving…" }
            return composer.editingRoutineId != nil ? "Save changes" : "Save"
        }()
        let saveW: Float = isTouch ? (composer.editingRoutineId != nil ? 124 : 92) : (composer.editingRoutineId != nil ? 108 : 78)
        let cancelW: Float = isTouch ? 86 : 72
        let saveX = innerX + innerW - saveW
        let cancelX = saveX - cancelW - 8
        let btnVisualH: Float = isTouch ? 38 : footerH
        let btnVisualY = cy + (footerH - btnVisualH) * 0.5

        let cancelRect = CGRect(x: CGFloat(cancelX), y: CGFloat(btnVisualY), width: CGFloat(cancelW), height: CGFloat(btnVisualH))
        let cancelHovered = !isTouch && (state.hoverPointPt.map { cancelRect.contains($0) } ?? false)
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Cancel",
            x: cancelX,
            y: btnVisualY,
            w: cancelW,
            h: btnVisualH,
            tone: .neutral,
            hovered: cancelHovered,
            enabled: !composer.isSubmitting,
            opacity: alpha,
            clipPx: clipPx
        )
        let cancelHit = isTouch
            ? CGRect(x: CGFloat(cancelX), y: CGFloat(cy), width: CGFloat(max(44, cancelW)), height: CGFloat(max(44, footerH)))
            : cancelRect
        appendHit(
            cancelHit,
            action: .routineSurfaceAction(.closeComposer),
            label: "Cancel routine",
            isEnabled: !composer.isSubmitting
        )

        let saveRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: saveLabel,
            x: saveX,
            y: btnVisualY,
            w: saveW,
            h: btnVisualH,
            enabled: composer.canSubmit,
            opacity: alpha,
            clipPx: clipPx
        )
        let saveHit = isTouch
            ? CGRect(x: CGFloat(saveX), y: CGFloat(cy), width: CGFloat(max(44, saveW)), height: CGFloat(max(44, footerH)))
            : saveRect
        appendHit(
            saveHit,
            action: .routineSurfaceAction(.submitComposer),
            label: saveLabel,
            isEnabled: composer.canSubmit
        )

        return totalH
    }

    private static func renderComposerTextField(
        ctx: RenderContext,
        state: WorkspaceState,
        field: RoutineComposerField,
        editor: TextEditorState,
        title: String,
        placeholder: String,
        focused: Bool,
        disabled: Bool,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isCompactPhone: Bool,
        isTouch: Bool
    ) {
        let pal = ctx.pal
        let wellRect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(w), height: CGFloat(h))
        UIPrimitives.drawTextWell(
            ctx: ctx,
            x: x,
            y: y,
            w: w,
            h: h,
            focused: focused,
            radius: isCompactPhone ? 10 : 8,
            clipPx: clipPx
        )
        let padX: Float = isCompactPhone ? 12 : 10
        let fontPt: CGFloat = isCompactPhone ? 13.6 : 12.6
        let lineH: Float = isCompactPhone ? 17.6 : 15.8
        let textRect = CGRect(
            x: CGFloat(x + padX),
            y: CGFloat(y + (h - lineH) * 0.5),
            width: CGFloat(max(40, w - padX * 2)),
            height: CGFloat(lineH)
        )
        let sr = TextEditorRenderer.renderSingleLine(
            ctx: ctx,
            editor: editor,
            textRectPt: textRect,
            placeholder: placeholder,
            placeholderColor: WorkSurfaceView.quietReadableInk(pal: pal),
            placeholderOpacity: alpha,
            textColor: pal.textPrimary,
            textOpacity: alpha * 0.96,
            focused: focused,
            caretBlinkVisible: state.caretBlinkVisible,
            role: field == .checkCommand ? .mono : .regular,
            fontSizePt: fontPt,
            outerClipPx: clipPx
        )
        let clippedWell = wellRect.intersection(hitClipRect)
        let allowSecondaryField = isTouch
            ? (!clippedWell.isNull && clippedWell.height >= 43.9 && clippedWell.width >= 43.9)
            : (!clippedWell.isNull && clippedWell.height >= 12)
        if !disabled && allowSecondaryField {
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: field.secondaryFieldID,
                kind: .standard,
                title: title,
                placeholder: placeholder,
                frameRectPt: clippedWell,
                textRectPt: textRect,
                caretRectPt: sr.caretRectPt,
                role: field == .checkCommand ? .mono : .regular,
                fontSizePt: fontPt,
                lineHeightPt: lineH,
                isMultiline: false,
                scrollX: sr.clampedScrollX,
                scrollY: 0
            ))
        }
        if canHit && !disabled {
            let clippedHit = wellRect.intersection(hitClipRect)
            if !clippedHit.isNull && clippedHit.width >= 4 && clippedHit.height >= 4 {
                if !isTouch || (clippedHit.height >= 43.9 && clippedHit.width >= 43.9) {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: clippedHit,
                        action: .routineSurfaceAction(.focusComposerField(field)),
                        accessibilityLabel: title,
                        region: .slot
                    ))
                }
            }
        }
    }

    // MARK: - Draft Approval Row (Shows Full Prompt Preview + Edit + Enable + Dismiss + Inline Errors)

    @discardableResult
    private static func renderDraftRow(
        ctx: RenderContext,
        state: WorkspaceState,
        routine: RoutineRecordModel,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isTouch: Bool,
        isCompactPhone: Bool
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let isInFlight = state.routineActionInFlightIds.contains(routine.id)
        let stackedControls = isCompactPhone || width < 490
        let enableW: Float = isTouch ? 80 : 68
        let editW: Float = isTouch ? 64 : 52
        let dismissW: Float = isTouch ? 80 : 68
        let btnVisualH: Float = isTouch ? 36 : 28
        let btnRowH: Float = isTouch ? 44 : 28
        let rightControlsW: Float = stackedControls ? 0 : (enableW + 8 + editW + 8 + dismissW + 12)

        func appendHit(_ rect: CGRect, action: HitAction, label: String, isEnabled: Bool = true) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            if isTouch && (clipped.height < 43.9 || clipped.width < 43.9) {
                return
            }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, isEnabled: isEnabled, region: .slot))
        }

        // Left 6pt warm amber dot strictly signaling human approval required
        let dotSz: Float = 6.0
        ctx.addSolidRect(
            x: x + 8,
            y: y + 18,
            w: dotSz,
            h: dotSz,
            radius: dotSz * 0.5,
            fill: pal.warnAmber,
            border: .zero,
            borderWidth: 0,
            opacity: alpha * 0.96,
            clipPx: clipPx
        )

        let textX = x + 22
        let textMaxW = CGFloat(max(80, width - 26 - rightControlsW))
        let fitTitle = atlas.truncateSingleLine(
            text: routine.title.isEmpty ? "Untitled routine" : routine.title,
            role: .medium,
            sizePt: 13.8,
            maxWidthPt: textMaxW
        )
        ctx.drawLine(
            fitTitle,
            x: textX,
            y: y + 12,
            role: .medium,
            sizePt: 13.8,
            color: pal.textPrimary,
            opacity: alpha * 0.96,
            clipPx: clipPx
        )

        let author = routine.draftedBy ?? "agent"
        let subText = "\(routine.scheduleLabel) · Drafted by \(author) · \(routine.repoBasename) · \(routine.backendDisplayLabel)"
        let fitSub = atlas.truncateSingleLine(
            text: subText,
            role: .regular,
            sizePt: 11.8,
            maxWidthPt: textMaxW
        )
        ctx.drawLine(
            fitSub,
            x: textX,
            y: y + 32,
            role: .regular,
            sizePt: 11.8,
            color: WorkSurfaceView.quietReadableInk(pal: pal),
            opacity: alpha,
            clipPx: clipPx
        )

        // Always display the actual prompt preview BEFORE Enable so users review what will run unattended!
        var textBottomY: Float = y + 50
        let promptPreview = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !promptPreview.isEmpty {
            let promptMaxW = CGFloat(max(80, width - 26 - (stackedControls ? 0 : rightControlsW)))
            let wrapped = wrapWithEllipsis(
                text: promptPreview,
                atlas: atlas,
                role: .regular,
                sizePt: 11.8,
                maxWidthPt: promptMaxW,
                maxLines: 3
            )
            var py = y + 50
            for line in wrapped {
                ctx.drawLine(
                    line,
                    x: textX,
                    y: py,
                    role: .regular,
                    sizePt: 11.8,
                    color: WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                py += 16.0
            }
            textBottomY = py + 4
        }

        let enableX: Float = stackedControls ? textX : (x + width - dismissW - 8 - editW - 8 - enableW)
        let editX: Float = stackedControls ? (enableX + enableW + 8) : (x + width - dismissW - 8 - editW)
        let dismissX: Float = stackedControls ? (editX + editW + 8) : (x + width - dismissW)
        let btnTopY: Float = stackedControls ? (textBottomY + 4) : (y + 14)
        let btnVisualY = btnTopY + (btnRowH - btnVisualH) * 0.5

        let enableRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: isInFlight ? "…" : "Enable",
            x: enableX,
            y: btnVisualY,
            w: enableW,
            h: btnVisualH,
            enabled: !isInFlight,
            opacity: alpha,
            clipPx: clipPx
        )
        let enableHit = isTouch
            ? CGRect(x: CGFloat(enableX), y: CGFloat(btnTopY), width: CGFloat(max(44, enableW)), height: CGFloat(max(44, btnRowH)))
            : enableRect
        appendHit(
            enableHit,
            action: .routineSurfaceAction(.toggleRoutineEnabled(routineId: routine.id, enabled: true, expectedRevision: routine.revision)),
            label: "Enable draft routine \(routine.title)",
            isEnabled: !isInFlight
        )

        let editRect = CGRect(x: CGFloat(editX), y: CGFloat(btnVisualY), width: CGFloat(editW), height: CGFloat(btnVisualH))
        let editHovered = !isTouch && (state.hoverPointPt.map { editRect.contains($0) } ?? false)
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Edit",
            x: editX,
            y: btnVisualY,
            w: editW,
            h: btnVisualH,
            tone: .neutral,
            hovered: editHovered,
            enabled: !isInFlight,
            opacity: alpha,
            clipPx: clipPx
        )
        let editHit = isTouch
            ? CGRect(x: CGFloat(editX), y: CGFloat(btnTopY), width: CGFloat(max(44, editW)), height: CGFloat(max(44, btnRowH)))
            : editRect
        appendHit(
            editHit,
            action: .routineSurfaceAction(.editRoutine(routineId: routine.id)),
            label: "Edit draft routine \(routine.title)",
            isEnabled: !isInFlight
        )

        let dismissRect = CGRect(x: CGFloat(dismissX), y: CGFloat(btnVisualY), width: CGFloat(dismissW), height: CGFloat(btnVisualH))
        let dismissHovered = !isTouch && (state.hoverPointPt.map { dismissRect.contains($0) } ?? false)
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Dismiss",
            x: dismissX,
            y: btnVisualY,
            w: dismissW,
            h: btnVisualH,
            tone: .neutral,
            hovered: dismissHovered,
            enabled: !isInFlight,
            opacity: alpha,
            clipPx: clipPx
        )
        let dismissHit = isTouch
            ? CGRect(x: CGFloat(dismissX), y: CGFloat(btnTopY), width: CGFloat(max(44, dismissW)), height: CGFloat(max(44, btnRowH)))
            : dismissRect
        appendHit(
            dismissHit,
            action: .routineSurfaceAction(.dismissRoutineDraft(routineId: routine.id, expectedRevision: routine.revision)),
            label: "Dismiss draft routine \(routine.title)",
            isEnabled: !isInFlight
        )

        var totalH = max(stackedControls ? (btnTopY + btnRowH + 8 - y) : (textBottomY + 8 - y), 64)

        // Surface failed Enable/Dismiss errors inline on the Draft row too!
        if let draftErr = state.routineErrorsById[routine.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !draftErr.isEmpty {
            let fitErr = atlas.truncateSingleLine(
                text: draftErr,
                role: .medium,
                sizePt: 11.4,
                maxWidthPt: CGFloat(max(80, width - 28))
            )
            ctx.drawLine(
                fitErr,
                x: textX,
                y: y + totalH,
                role: .medium,
                sizePt: 11.4,
                color: errorInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            totalH += 20
        }

        return totalH
    }

    // MARK: - Active / Paused Routine Row + Expandable Recent Runs Timeline

    @discardableResult
    private static func renderRoutineRow(
        ctx: RenderContext,
        state: WorkspaceState,
        routine: RoutineRecordModel,
        recentRuns: [RoutineRunRecordModel],
        isExpanded: Bool,
        isSelected: Bool,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isTouch: Bool,
        isCompactPhone: Bool,
        nowMs: Double,
        nowDate: Date
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let isInFlight = state.routineActionInFlightIds.contains(routine.id)
        let isRunning = routine.isRunning
        let stackedControls = isCompactPhone || width < 440

        let runBtnW: Float = isTouch ? 86 : 74
        let runBtnVisualH: Float = isTouch ? 34 : 26
        let toggleW: Float = 36
        let toggleH: Float = 20
        let rightControlsW: Float = stackedControls ? 0 : (runBtnW + 12 + toggleW + 12)
        let baseRowH: Float = stackedControls ? 116 : 72

        func appendHit(
            _ rect: CGRect,
            action: HitAction,
            label: String,
            semantics: ControlSemantics = .button,
            isEnabled: Bool = true
        ) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            if isTouch && (clipped.height < 43.9 || clipped.width < 43.9) {
                return
            }
            ctx.hitRegions.append(HitRegion(
                rectPt: clipped,
                action: action,
                accessibilityLabel: label,
                isEnabled: isEnabled,
                region: .slot,
                semantics: semantics
            ))
        }

        let headerRowRect = CGRect(x: CGFloat(x), y: CGFloat(y), width: CGFloat(width), height: CGFloat(baseRowH))
        let isHovered = !isTouch && (state.hoverPointPt.map { headerRowRect.contains($0) } ?? false)
        let showSelectedWash = !isTouch && (isExpanded || isSelected)
        if isHovered || showSelectedWash {
            ctx.addSolidRect(
                x: x,
                y: y + 1,
                w: width,
                h: max(4, baseRowH - 2),
                radius: 8,
                fill: WorkSurfaceView.calmRowWashFill(pal: pal, selected: showSelectedWash),
                border: .zero,
                borderWidth: 0,
                opacity: alpha,
                clipPx: clipPx
            )
        }

        // Row body hit region (registered before right controls so Run now & ToggleSwitch win hit-testing!)
        appendHit(
            headerRowRect,
            action: .routineSurfaceAction(.toggleExpandRoutine(routineId: routine.id)),
            label: "\(routine.title), \(isExpanded ? "collapse recent runs" : "expand recent runs")"
        )

        // Left 6pt semantic status glyph (strict 1-dot semantic color budget)
        drawRoutineStatusGlyph(
            ctx: ctx,
            status: routine.lastRunStatus,
            enabled: routine.enabled,
            centerX: x + 11,
            centerY: y + 20,
            alpha: alpha,
            clipPx: clipPx
        )

        let textX = x + 24
        let textMaxW = CGFloat(max(80, width - 28 - rightControlsW))

        // Line 1: Routine Title
        let fitTitle = atlas.truncateSingleLine(
            text: routine.title.isEmpty ? "Untitled routine" : routine.title,
            role: .medium,
            sizePt: 13.8,
            maxWidthPt: textMaxW
        )
        ctx.drawLine(
            fitTitle,
            x: textX,
            y: y + 11,
            role: .medium,
            sizePt: 13.8,
            color: routine.enabled ? pal.textPrimary : pausedTitleInk(pal: pal),
            opacity: alpha * 0.96,
            clipPx: clipPx
        )

        // Line 2: Schedule & Next run (`Weekdays at 9:00 · Next Mon 9:00`)
        let scheduleLine = RoutineScheduleHelper.formatScheduleAndNextRun(
            label: routine.scheduleLabel,
            nextRunAtMs: routine.nextRunAt,
            enabled: routine.enabled,
            now: nowDate
        )
        let fitSchedule = atlas.truncateSingleLine(
            text: scheduleLine,
            role: .regular,
            sizePt: 12.0,
            maxWidthPt: textMaxW
        )
        ctx.drawLine(
            fitSchedule,
            x: textX,
            y: y + 31,
            role: .regular,
            sizePt: 12.0,
            color: WorkSurfaceView.quietReadableInk(pal: pal),
            opacity: alpha,
            clipPx: clipPx
        )

        // Line 3: Repo basename + backend/profile + calm plain-English last run summary
        let lastRunSummary = RoutineScheduleHelper.formatLastRunSummary(
            routine: routine,
            recentRuns: recentRuns,
            referenceNowMs: nowMs
        )
        let metaLine = "\(routine.repoBasename) · \(routine.backendDisplayLabel) · \(lastRunSummary)"
        let fitMeta = atlas.truncateSingleLine(
            text: metaLine,
            role: .regular,
            sizePt: 11.6,
            maxWidthPt: textMaxW
        )
        ctx.drawLine(
            fitMeta,
            x: textX,
            y: y + 49,
            role: .regular,
            sizePt: 11.6,
            color: WorkSurfaceView.quietReadableInk(pal: pal),
            opacity: alpha,
            clipPx: clipPx
        )

        // Right-aligned controls: `Run now` + Enable/Pause ToggleSwitch (`>= 44pt` touch targets on iPhone!)
        let controlsRowH: Float = isTouch ? 44 : 32
        let controlsTopY: Float = stackedControls ? (y + 68) : (y + (baseRowH - controlsRowH) * 0.5)
        let runX: Float = stackedControls ? textX : (x + width - toggleW - 12 - runBtnW)
        let runVisualY = controlsTopY + (controlsRowH - runBtnVisualH) * 0.5
        let runRect = CGRect(x: CGFloat(runX), y: CGFloat(runVisualY), width: CGFloat(runBtnW), height: CGFloat(runBtnVisualH))
        let runHovered = !isTouch && !isRunning && !isInFlight && (state.hoverPointPt.map { runRect.contains($0) } ?? false)
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: isRunning ? "Running…" : "Run now",
            x: runX,
            y: runVisualY,
            w: runBtnW,
            h: runBtnVisualH,
            tone: .neutral,
            hovered: runHovered,
            enabled: !isRunning && !isInFlight,
            opacity: alpha,
            fontSizePt: 11.8,
            clipPx: clipPx
        )
        let runHit = isTouch
            ? CGRect(x: CGFloat(runX), y: CGFloat(controlsTopY), width: CGFloat(max(44, runBtnW)), height: CGFloat(max(44, controlsRowH)))
            : runRect
        appendHit(
            runHit,
            action: .routineSurfaceAction(.runRoutineNow(routineId: routine.id)),
            label: "Run \(routine.title) now",
            isEnabled: !isRunning && !isInFlight
        )

        let toggleX: Float = stackedControls ? (x + width - toggleW - 4) : (x + width - toggleW)
        let toggleY = controlsTopY + (controlsRowH - toggleH) * 0.5
        let toggleVisualRect = CGRect(x: CGFloat(toggleX), y: CGFloat(toggleY), width: CGFloat(toggleW), height: CGFloat(toggleH))
        let toggleHovered = !isTouch && !isInFlight && (state.hoverPointPt.map { toggleVisualRect.contains($0) } ?? false)
        let routineSwitchID = "routine-toggle-\(routine.id)"
        state.noteTrackedRoutineSwitchID(routineSwitchID)
        _ = UIPrimitives.drawToggleSwitch(
            ctx: ctx,
            isOn: routine.enabled,
            x: toggleX,
            y: toggleY,
            w: toggleW,
            h: toggleH,
            hovered: toggleHovered,
            opacity: alpha,
            clipPx: clipPx,
            id: routineSwitchID,
            springs: state.controlSprings,
            isEnabled: !isInFlight,
            reduceMotion: state.reduceMotionEnabled
        )
        let toggleHit = isTouch
            ? CGRect(x: CGFloat(toggleX - 6), y: CGFloat(controlsTopY), width: 44, height: CGFloat(max(44, controlsRowH)))
            : toggleVisualRect.insetBy(dx: -4, dy: -6)
        appendHit(
            toggleHit,
            action: .routineSurfaceAction(.toggleRoutineEnabled(routineId: routine.id, enabled: !routine.enabled, expectedRevision: routine.revision)),
            label: routine.enabled ? "Pause \(routine.title)" : "Enable \(routine.title)",
            semantics: .switchToggle(isOn: routine.enabled),
            isEnabled: !isInFlight
        )

        var totalH = baseRowH

        // Scoped row error if a toggle / run / archive failed on this routine
        if let rowErr = state.routineErrorsById[routine.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !rowErr.isEmpty {
            let errY = y + totalH + 2
            let fitRowErr = atlas.truncateSingleLine(
                text: rowErr,
                role: .medium,
                sizePt: 11.4,
                maxWidthPt: CGFloat(max(80, width - 28))
            )
            ctx.drawLine(
                fitRowErr,
                x: textX,
                y: errY,
                role: .medium,
                sizePt: 11.4,
                color: errorInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            totalH += 20
        }

        // Expanded quiet Recent Runs timeline + Edit & Archive actions
        if isExpanded {
            let detailH = renderExpandedTimeline(
                ctx: ctx,
                state: state,
                routine: routine,
                recentRuns: recentRuns,
                x: textX,
                y: y + totalH + 4,
                width: max(120, width - (textX - x)),
                alpha: alpha,
                clipPx: clipPx,
                hitClipRect: hitClipRect,
                canHit: canHit,
                isTouch: isTouch,
                nowMs: nowMs
            )
            totalH += detailH + 12
        }

        return totalH
    }

    @discardableResult
    private static func renderExpandedTimeline(
        ctx: RenderContext,
        state: WorkspaceState,
        routine: RoutineRecordModel,
        recentRuns: [RoutineRunRecordModel],
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        canHit: Bool,
        isTouch: Bool,
        nowMs: Double
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cy = y

        func appendHit(_ rect: CGRect, action: HitAction, label: String, isEnabled: Bool = true) {
            guard canHit else { return }
            let clipped = rect.intersection(hitClipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            if isTouch && (clipped.height < 43.9 || clipped.width < 43.9) {
                return
            }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, isEnabled: isEnabled, region: .slot))
        }

        // Prompt preview (up to 2 lines with clean ellipsis if longer)
        let promptText = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !promptText.isEmpty && promptText != routine.title {
            let wrapped = wrapWithEllipsis(
                text: promptText,
                atlas: atlas,
                role: .regular,
                sizePt: 12.0,
                maxWidthPt: CGFloat(width),
                maxLines: 2
            )
            for line in wrapped {
                ctx.drawLine(
                    line,
                    x: x,
                    y: cy,
                    role: .regular,
                    sizePt: 12.0,
                    color: WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )
                cy += 16.5
            }
            cy += 4
        }

        // Optional check command + session mode whisper
        var specParts: [String] = [routine.sessionMode == "rolling_session" ? "Rolling session" : "Fresh worktree"]
        if routine.skipWhenQuotaTight {
            specParts.append("Quota-aware")
        }
        if let cmd = routine.checkCommand, !cmd.isEmpty {
            specParts.append("Check: \(cmd)")
        }
        let fitSpec = atlas.truncateSingleLine(
            text: specParts.joined(separator: " · "),
            role: .regular,
            sizePt: 11.4,
            maxWidthPt: CGFloat(width)
        )
        ctx.drawLine(
            fitSpec,
            x: x,
            y: cy,
            role: .regular,
            sizePt: 11.4,
            color: WorkSurfaceView.quietReadableInk(pal: pal),
            opacity: alpha,
            clipPx: clipPx
        )
        cy += 22

        // Recent runs header
        ctx.drawLine(
            "Recent runs",
            x: x,
            y: cy,
            role: .medium,
            sizePt: 11.8,
            color: pal.textPrimary,
            opacity: alpha * 0.90,
            clipPx: clipPx
        )
        cy += 20

        let visibleRuns = Array(recentRuns.prefix(5))
        if visibleRuns.isEmpty {
            ctx.drawLine(
                "No runs yet.",
                x: x,
                y: cy,
                role: .regular,
                sizePt: 11.8,
                color: WorkSurfaceView.quietReadableInk(pal: pal),
                opacity: alpha,
                clipPx: clipPx
            )
            cy += 22
        } else {
            let subtleLinkInk = inactiveControlInk(pal: pal)
            for run in visibleRuns {
                let runRowH: Float = isTouch ? 44 : 28
                drawRoutineStatusGlyph(
                    ctx: ctx,
                    status: run.status,
                    enabled: true,
                    centerX: x + 5,
                    centerY: cy + runRowH * 0.5,
                    alpha: alpha,
                    clipPx: clipPx
                )

                let hasSession = (run.sessionId?.isEmpty == false)
                let openLabel = "Open thread"
                let measuredOpenW = ceil(Float(atlas.measureWidth(text: openLabel, role: .medium, sizePt: 11.4))) + 20
                let openBtnW: Float = hasSession ? max(isTouch ? 100 : 94, measuredOpenW) : 0
                let textMaxW = CGFloat(max(60, width - 16 - (hasSession ? openBtnW + 8 : 0)))
                let statusLbl = RoutineScheduleHelper.formatRunStatusLabel(run.status)
                let ts = run.finishedAt ?? run.startedAt
                let agoStr = ts > 0 ? RoutineScheduleHelper.compactAgo(epochMs: ts, nowMs: nowMs) : ""
                let detail = run.summary ?? run.reason
                var parts: [String] = [statusLbl]
                if !agoStr.isEmpty { parts.append(agoStr) }
                if let d = detail, !d.isEmpty { parts.append(d) }
                let runLine = atlas.truncateSingleLine(
                    text: parts.joined(separator: " · "),
                    role: .regular,
                    sizePt: 11.8,
                    maxWidthPt: textMaxW
                )
                ctx.drawLine(
                    runLine,
                    x: x + 16,
                    y: cy + (runRowH - 14.2) * 0.5,
                    role: .regular,
                    sizePt: 11.8,
                    color: WorkSurfaceView.quietReadableInk(pal: pal),
                    opacity: alpha,
                    clipPx: clipPx
                )

                if let sid = run.sessionId, !sid.isEmpty {
                    let btnX = x + width - openBtnW
                    let btnVisualH: Float = isTouch ? 34 : 24
                    let btnVisualY = cy + (runRowH - btnVisualH) * 0.5
                    let btnRect = CGRect(x: CGFloat(btnX), y: CGFloat(btnVisualY), width: CGFloat(openBtnW), height: CGFloat(btnVisualH))
                    let btnHovered = !isTouch && (state.hoverPointPt.map { btnRect.contains($0) } ?? false)
                    _ = UIPrimitives.drawQuietButton(
                        ctx: ctx,
                        label: openLabel,
                        x: btnX,
                        y: btnVisualY,
                        w: openBtnW,
                        h: btnVisualH,
                        tone: .subtle,
                        hovered: btnHovered,
                        opacity: alpha,
                        fontSizePt: 11.4,
                        subtleInkOverride: subtleLinkInk,
                        clipPx: clipPx
                    )
                    let btnHit = isTouch
                        ? CGRect(x: CGFloat(btnX), y: CGFloat(cy), width: CGFloat(max(44, openBtnW)), height: CGFloat(max(44, runRowH)))
                        : btnRect
                    appendHit(
                        btnHit,
                        action: .routineSurfaceAction(.openRoutineRunSession(sessionId: sid)),
                        label: "Open thread for run \(statusLbl)"
                    )
                }

                cy += runRowH
            }
        }

        // Quiet action footer: `Edit` + `Archive`
        cy += 6
        let actRowH: Float = isTouch ? 44 : 28
        let actVisualH: Float = isTouch ? 34 : 26
        let actVisualY = cy + (actRowH - actVisualH) * 0.5
        let editW: Float = isTouch ? 68 : 54
        let archiveW: Float = isTouch ? 82 : 68
        let isInFlight = state.routineActionInFlightIds.contains(routine.id)
        let isEditingThisWhileSubmitting = state.routineComposer.isSubmitting && state.routineComposer.editingRoutineId == routine.id

        let editRect = CGRect(x: CGFloat(x), y: CGFloat(actVisualY), width: CGFloat(editW), height: CGFloat(actVisualH))
        let editHovered = !isTouch && !isInFlight && !isEditingThisWhileSubmitting && (state.hoverPointPt.map { editRect.contains($0) } ?? false)
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Edit",
            x: x,
            y: actVisualY,
            w: editW,
            h: actVisualH,
            tone: .neutral,
            hovered: editHovered,
            enabled: !isInFlight && !isEditingThisWhileSubmitting,
            opacity: alpha,
            fontSizePt: 11.6,
            clipPx: clipPx
        )
        let editHit = isTouch
            ? CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(max(44, editW)), height: CGFloat(max(44, actRowH)))
            : editRect
        appendHit(
            editHit,
            action: .routineSurfaceAction(.editRoutine(routineId: routine.id)),
            label: "Edit \(routine.title)",
            isEnabled: !isInFlight && !isEditingThisWhileSubmitting
        )

        let archiveX = x + editW + 8
        let archiveRect = CGRect(x: CGFloat(archiveX), y: CGFloat(actVisualY), width: CGFloat(archiveW), height: CGFloat(actVisualH))
        let archiveHovered = !isTouch && (state.hoverPointPt.map { archiveRect.contains($0) } ?? false)
        _ = UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: "Archive",
            x: archiveX,
            y: actVisualY,
            w: archiveW,
            h: actVisualH,
            tone: .danger,
            hovered: archiveHovered,
            enabled: !isInFlight,
            opacity: alpha,
            fontSizePt: 11.6,
            dangerInkOverride: dangerControlInk(pal: pal),
            clipPx: clipPx
        )
        let archiveHit = isTouch
            ? CGRect(x: CGFloat(archiveX), y: CGFloat(cy), width: CGFloat(max(44, archiveW)), height: CGFloat(max(44, actRowH)))
            : archiveRect
        appendHit(
            archiveHit,
            action: .routineSurfaceAction(.archiveRoutine(routineId: routine.id, expectedRevision: routine.revision)),
            label: "Archive \(routine.title)",
            isEnabled: !isInFlight
        )

        cy += actRowH
        return cy - y
    }

    // MARK: - Helpers

    private static func wrapWithEllipsis(
        text: String,
        atlas: CoreTextAtlas,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: CGFloat,
        maxLines: Int
    ) -> [String] {
        guard maxLines > 0 else { return [] }
        let singleLineNormalized = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rawWrapped = atlas.wrapLines(
            text: singleLineNormalized,
            role: role,
            sizePt: sizePt,
            maxWidthPt: maxWidthPt,
            maxLines: maxLines + 1
        )
        if rawWrapped.count <= maxLines {
            return rawWrapped
        }
        var out = Array(rawWrapped.prefix(maxLines - 1))
        let tail = rawWrapped[(maxLines - 1)...].joined(separator: " ")
        out.append(atlas.truncateSingleLine(text: tail, role: role, sizePt: sizePt, maxWidthPt: maxWidthPt))
        return out
    }

    private static func drawWhisperHairline(
        ctx: RenderContext,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>
    ) {
        ctx.addSolidRect(
            x: x,
            y: y,
            w: width,
            h: 0.5,
            radius: 0,
            fill: ctx.pal.hairlineColor,
            border: .zero,
            borderWidth: 0,
            opacity: alpha * 0.72,
            clipPx: clipPx
        )
    }

    private static func drawRoutineStatusGlyph(
        ctx: RenderContext,
        status: String?,
        enabled: Bool,
        centerX: Float,
        centerY: Float,
        alpha: Float,
        clipPx: SIMD4<Float>
    ) {
        let pal = ctx.pal
        let st = (status ?? "").lowercased()
        let dotSz: Float = 6.0
        let x = centerX - dotSz * 0.5
        let y = centerY - dotSz * 0.5

        if st == "needs_human" || st == "surfaced" {
            ctx.addSolidRect(
                x: x, y: y, w: dotSz, h: dotSz,
                radius: dotSz * 0.5, fill: pal.warnAmber,
                border: .zero, borderWidth: 0,
                opacity: alpha * 0.96, clipPx: clipPx
            )
            return
        }
        if st == "failed" {
            ctx.addSolidRect(
                x: x, y: y, w: dotSz, h: dotSz,
                radius: dotSz * 0.5, fill: WorkSurfaceView.stuckCoralColor(pal: pal),
                border: .zero, borderWidth: 0,
                opacity: alpha * 0.96, clipPx: clipPx
            )
            return
        }
        if st == "running" {
            ctx.addSolidRect(
                x: x, y: y, w: dotSz, h: dotSz,
                radius: dotSz * 0.5, fill: pal.textPrimary,
                border: .zero, borderWidth: 0,
                opacity: alpha * 0.84, clipPx: clipPx
            )
            return
        }
        if enabled && st == "completed_quiet" {
            let ringSz: Float = 6.5
            ctx.addSolidRect(
                x: centerX - ringSz * 0.5, y: centerY - ringSz * 0.5,
                w: ringSz, h: ringSz, radius: ringSz * 0.5,
                fill: .zero,
                border: WorkSurfaceView.verifiedEmeraldColor(pal: pal),
                borderWidth: 1.5,
                opacity: alpha * 0.96, clipPx: clipPx
            )
            return
        }
        // Paused, deferred_quota, skipped_overlap, or never run yet: hollow monochrome ring
        ctx.addSolidRect(
            x: x, y: y, w: dotSz, h: dotSz,
            radius: dotSz * 0.5, fill: .zero,
            border: WorkSurfaceView.quietReadableInk(pal: pal),
            borderWidth: 1.25,
            opacity: alpha * (enabled ? 0.85 : 0.62), clipPx: clipPx
        )
    }
}
