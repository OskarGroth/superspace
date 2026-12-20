import Foundation
import CoreGraphics
import simd

/// Stateless open-canvas Declarative Tier-1 Native Surface & Markdown Document view (`Surface` companion slot).
public enum NativeSurfaceView {
    /// True when a `document` artifact exposes the native `Proceed` / `Request changes` review bar.
    public static func isDocumentReviewable(_ artifact: SpaceArtifact) -> Bool {
        guard artifact.kind == "document", artifact.reviewState != "withdrawn" else { return false }
        return artifact.requestFeedback || artifact.reviewState != nil
    }

    /// Renders a calm, borderless monochrome review bar (`Proceed` / `Request changes` / feedback note editor
    /// / revision-scoped `delivered == false` retry banner) below a reviewable `document` artifact.
    /// Returns the total vertical height consumed in points.
    @discardableResult
    public static func renderDocumentReviewBar(
        ctx: RenderContext,
        state: WorkspaceState,
        artifact: SpaceArtifact,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect,
        interactive: Bool = true
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cy = y

        func appendClippedHit(
            _ rect: CGRect,
            action: HitAction,
            label: String,
            isEnabled: Bool = true,
            semantics: ControlSemantics = .button
        ) {
            guard interactive && alpha > 0.5 else { return }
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

        // Subtle hairline separating document prose from review controls
        ctx.addSolidRect(
            x: x, y: cy, w: width, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.9, clipPx: clipPx
        )
        cy += 14

        let revKey = "\(artifact.id)#\(artifact.revision)"
        let isFeedbackOpen = (state.documentReviewFeedbackOpenForKey == revKey)
        let isSubmitting = (state.documentReviewSubmittingKey == revKey)
        let matchingRetry: DocumentReviewPendingRetry? = {
            if let banner = state.documentReviewRetryBanner,
               banner.artifactId == artifact.id,
               banner.revision == artifact.revision {
                return banner
            }
            return nil
        }()
        let showRetryBanner = (matchingRetry != nil) || artifact.reviewPendingDelivery

        // 1. Calm revision-scoped retry banner when `delivered == false`
        if showRetryBanner {
            let retryBtnLabel = isSubmitting ? "Retrying…" : "Retry delivery"
            let retryBtnW = min(width * 0.45, max(94, Float(atlas.measureWidth(text: retryBtnLabel, role: .medium, sizePt: 11.2)) + 20))
            let bannerH: Float = 36
            let bannerFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.058),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.055),
                pal.light
            )
            ctx.addSolidRect(
                x: x, y: cy, w: width, h: bannerH, radius: 10,
                fill: bannerFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            ctx.addSolidRect(
                x: x + 12, y: cy + 14.5, w: 7, h: 7, radius: 3.5,
                fill: pal.warnAmber, opacity: alpha * 0.92, clipPx: clipPx
            )
            let rawMsg = matchingRetry?.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
            let bannerText = (rawMsg?.isEmpty == false)
                ? "Saved · \(rawMsg!)"
                : "Review saved — waiting for agent delivery"
            let textMaxW = CGFloat(max(40, width - retryBtnW - 42))
            ctx.drawLine(
                atlas.truncateSingleLine(text: bannerText, role: .regular, sizePt: 11.5, maxWidthPt: textMaxW),
                x: x + 25, y: cy + 11.0,
                role: .regular, sizePt: 11.5,
                color: pal.textSecondary, opacity: alpha * 0.94, clipPx: clipPx
            )
            let clippedBanner = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(bannerH)).intersection(hitClipRect)
            if !clippedBanner.isNull {
                ctx.addAXStaticText(
                    id: "doc-review-retry-banner-\(artifact.id)",
                    region: .slot,
                    text: bannerText,
                    rectPt: clippedBanner,
                    isError: rawMsg?.isEmpty == false
                )
            }
            let retryBtnRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: retryBtnLabel,
                x: x + width - retryBtnW - 6,
                y: cy + 5,
                w: retryBtnW,
                h: 26,
                tone: .neutral,
                clipPx: clipPx
            )
            appendClippedHit(
                retryBtnRect,
                action: .retryDocumentReviewDelivery(artifactId: artifact.id, revision: artifact.revision),
                label: "Retry delivery to agent",
                isEnabled: !isSubmitting
            )
            cy += bannerH + 12
        }

        // 2. State-aware badge + action buttons
        let badgeFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.070),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.060),
            pal.light
        )
        let btnH: Float = 32
        let gap: Float = 8

        if artifact.reviewState == "approved" {
            let badgeText = "✓ Approved"
            let badgeW = min(width, Float(atlas.measureWidth(text: badgeText, role: .medium, sizePt: 11.8)) + 28)
            ctx.addSolidRect(
                x: x, y: cy + 4, w: badgeW, h: 24, radius: 12,
                fill: badgeFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            ctx.addSolidRect(
                x: x + 9, y: cy + 12.5, w: 6.5, h: 6.5, radius: 3.25,
                fill: pal.goodGreen, opacity: alpha * 0.94, clipPx: clipPx
            )
            ctx.drawLine(
                badgeText,
                x: x + 20, y: cy + 9.0,
                role: .medium, sizePt: 11.8,
                color: pal.textPrimary, opacity: alpha * 0.95, clipPx: clipPx
            )

            let reqLabel = "Request changes"
            let reqW = min(width, max(124, Float(atlas.measureWidth(text: reqLabel, role: .medium, sizePt: 12.0)) + 24))
            if x + badgeW + 10 + reqW <= x + width {
                let reqRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: reqLabel,
                    x: x + badgeW + 10, y: cy, w: reqW, h: btnH,
                    tone: .neutral,
                    clipPx: clipPx
                )
                if !isSubmitting {
                    appendClippedHit(
                        reqRect,
                        action: .openDocumentReviewFeedback(artifactId: artifact.id, revision: artifact.revision),
                        label: reqLabel
                    )
                }
                cy += btnH + 10
            } else {
                cy += 32
                let reqRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: reqLabel,
                    x: x, y: cy, w: reqW, h: btnH,
                    tone: .neutral,
                    clipPx: clipPx
                )
                if !isSubmitting {
                    appendClippedHit(
                        reqRect,
                        action: .openDocumentReviewFeedback(artifactId: artifact.id, revision: artifact.revision),
                        label: reqLabel
                    )
                }
                cy += btnH + 10
            }
        } else if artifact.reviewState == "changes_requested" {
            let badgeText = "Changes requested"
            let badgeW = min(width, Float(atlas.measureWidth(text: badgeText, role: .medium, sizePt: 11.8)) + 22)
            ctx.addSolidRect(
                x: x, y: cy, w: badgeW, h: 24, radius: 12,
                fill: badgeFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            ctx.drawLine(
                badgeText,
                x: x + 11, y: cy + 5.0,
                role: .medium, sizePt: 11.8,
                color: pal.textSecondary, opacity: alpha * 0.95, clipPx: clipPx
            )
            cy += 30

            if let note = artifact.reviewNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                let noteLines = atlas.wrapLines(
                    text: note,
                    role: .regular, sizePt: 12.0,
                    maxWidthPt: CGFloat(max(60, width - 16)),
                    maxLines: 3
                )
                let noteBoxH = Float(max(1, noteLines.count)) * 17.0 + 14
                let noteFill = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.042),
                    SIMD4<Float>(0.07, 0.07, 0.08, 0.045),
                    pal.light
                )
                ctx.addSolidRect(
                    x: x, y: cy, w: width, h: noteBoxH, radius: 10,
                    fill: noteFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                var ny = cy + 7
                for ln in noteLines {
                    ctx.drawLine(ln, x: x + 10, y: ny, role: .regular, sizePt: 12.0, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx)
                    ny += 17.0
                }
                cy += noteBoxH + 10
            }

            let proceedLabel = isSubmitting ? "Submitting…" : "Proceed"
            let proceedW = min(width, max(96, Float(atlas.measureWidth(text: proceedLabel, role: .semibold, sizePt: 12.0)) + 28))
            let reqLabel = "Request changes"
            let reqW = min(width, max(124, Float(atlas.measureWidth(text: reqLabel, role: .medium, sizePt: 12.0)) + 24))

            let proceedRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: proceedLabel,
                x: x, y: cy, w: proceedW, h: btnH,
                enabled: !isSubmitting,
                clipPx: clipPx
            )
            appendClippedHit(
                proceedRect,
                action: .submitDocumentReview(artifactId: artifact.id, action: "approve", expectedRevision: artifact.revision),
                label: "Proceed",
                isEnabled: !isSubmitting
            )
            if x + proceedW + gap + reqW <= x + width {
                let reqRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: reqLabel,
                    x: x + proceedW + gap, y: cy, w: reqW, h: btnH,
                    tone: .neutral,
                    clipPx: clipPx
                )
                if !isSubmitting {
                    appendClippedHit(
                        reqRect,
                        action: .openDocumentReviewFeedback(artifactId: artifact.id, revision: artifact.revision),
                        label: reqLabel
                    )
                }
                cy += btnH + 10
            } else {
                cy += btnH + gap
                let reqRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: reqLabel,
                    x: x, y: cy, w: reqW, h: btnH,
                    tone: .neutral,
                    clipPx: clipPx
                )
                if !isSubmitting {
                    appendClippedHit(
                        reqRect,
                        action: .openDocumentReviewFeedback(artifactId: artifact.id, revision: artifact.revision),
                        label: reqLabel
                    )
                }
                cy += btnH + 10
            }
        } else {
            // Open (`reviewState == nil` or `"review"` or `"draft"`)
            let proceedLabel = isSubmitting ? "Submitting…" : "Proceed"
            let proceedW = min(width, max(96, Float(atlas.measureWidth(text: proceedLabel, role: .semibold, sizePt: 12.0)) + 28))
            let reqLabel = "Request changes"
            let reqW = min(width, max(124, Float(atlas.measureWidth(text: reqLabel, role: .medium, sizePt: 12.0)) + 24))

            let proceedRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: proceedLabel,
                x: x, y: cy, w: proceedW, h: btnH,
                enabled: !isSubmitting,
                clipPx: clipPx
            )
            appendClippedHit(
                proceedRect,
                action: .submitDocumentReview(artifactId: artifact.id, action: "approve", expectedRevision: artifact.revision),
                label: "Proceed",
                isEnabled: !isSubmitting
            )

            if x + proceedW + gap + reqW <= x + width {
                let reqRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: reqLabel,
                    x: x + proceedW + gap, y: cy, w: reqW, h: btnH,
                    tone: .neutral,
                    clipPx: clipPx
                )
                if !isSubmitting {
                    appendClippedHit(
                        reqRect,
                        action: .openDocumentReviewFeedback(artifactId: artifact.id, revision: artifact.revision),
                        label: reqLabel
                    )
                }
                cy += btnH + 10
            } else {
                cy += btnH + gap
                let reqRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: reqLabel,
                    x: x, y: cy, w: reqW, h: btnH,
                    tone: .neutral,
                    clipPx: clipPx
                )
                if !isSubmitting {
                    appendClippedHit(
                        reqRect,
                        action: .openDocumentReviewFeedback(artifactId: artifact.id, revision: artifact.revision),
                        label: reqLabel
                    )
                }
                cy += btnH + 10
            }
        }

        // 3. Inline borderless feedback note editor when `Request changes` is toggled open
        if isFeedbackOpen {
            let isFocused = (state.focusTarget == .documentReviewNote && state.keyboardFocusTarget == nil)
                || state.keyboardFocusTarget == .secondaryTextField(.documentReviewNote)
            let noteText = state.documentReviewNoteEditor.text
            let trimmedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
            let innerW = max(60, width - 24)
            let noteLayout = TextEditorLayout.compute(
                text: noteText,
                atlas: atlas,
                role: .regular,
                fontSizePt: 12.2,
                lineHeightPt: 17.5,
                maxWidthPt: innerW
            )
            let visibleLineCount = max(1, min(4, noteLayout.lines.count))
            let wellH: Float = max(48, Float(visibleLineCount) * 17.5 + 20)
            let wellRect = CGRect(x: CGFloat(x), y: CGFloat(cy), width: CGFloat(width), height: CGFloat(wellH))
            let visibleWellRect: CGRect = {
                if clipPx.z > 0 && clipPx.w > 0 {
                    let clipPt = CGRect(
                        x: CGFloat(clipPx.x / ctx.scale),
                        y: CGFloat(clipPx.y / ctx.scale),
                        width: CGFloat(clipPx.z / ctx.scale),
                        height: CGFloat(clipPx.w / ctx.scale)
                    )
                    return wellRect.intersection(clipPt)
                }
                return wellRect
            }()
            let isWellVisible = !visibleWellRect.isNull && visibleWellRect.width >= 4 && visibleWellRect.height >= 4

            if isWellVisible {
                UIPrimitives.drawTextWell(
                    ctx: ctx,
                    x: x, y: cy, w: width, h: wellH,
                    focused: isFocused,
                    radius: 10,
                    clipPx: clipPx
                )
                appendClippedHit(wellRect, action: .focusDocumentReviewNote, label: "Feedback note input")

                let innerRect = CGRect(
                    x: CGFloat(x + 12),
                    y: CGFloat(cy + 10),
                    width: CGFloat(innerW),
                    height: CGFloat(max(18, wellH - 20))
                )
                let noteRender = TextEditorRenderer.render(
                    ctx: ctx,
                    editor: state.documentReviewNoteEditor,
                    viewportRectPt: innerRect,
                    placeholder: "Describe the changes you want…",
                    placeholderColor: pal.textMuted,
                    placeholderOpacity: alpha * 0.72,
                    textColor: pal.textPrimary,
                    textOpacity: alpha * 0.95,
                    focused: isFocused,
                    caretBlinkVisible: state.caretBlinkVisible,
                    role: .regular,
                    fontSizePt: 12.2,
                    lineHeightPt: 17.5,
                    outerClipPx: clipPx,
                    precomputedLayout: noteLayout
                )
                let visibleCaretRect: CGRect = {
                    let clipped = noteRender.caretRectPt.intersection(visibleWellRect)
                    return (!clipped.isNull && clipped.height >= 2) ? clipped : .zero
                }()
                ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                    id: .documentReviewNote,
                    kind: .standard,
                    title: "Feedback Note",
                    placeholder: "Describe the changes you want…",
                    frameRectPt: visibleWellRect,
                    textRectPt: innerRect,
                    caretRectPt: visibleCaretRect,
                    role: .regular,
                    fontSizePt: 12.2,
                    lineHeightPt: 17.5,
                    isMultiline: true,
                    scrollX: 0,
                    scrollY: noteRender.clampedScrollY,
                    layout: noteRender.layout
                ))
            }
            cy += wellH + 8

            let sendLabel = isSubmitting ? "Sending…" : "Send feedback"
            let sendW = min(width, max(116, Float(atlas.measureWidth(text: sendLabel, role: .semibold, sizePt: 12.0)) + 26))
            let cancelLabel = "Cancel"
            let cancelW = min(width, max(72, Float(atlas.measureWidth(text: cancelLabel, role: .medium, sizePt: 12.0)) + 22))
            let utf16Count = trimmedNote.utf16.count
            let isTooLong = utf16Count > SuperspaceClient.maxDocumentReviewNoteUTF16
            let canSend = !trimmedNote.isEmpty && !isTooLong && !isSubmitting

            let sendRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: sendLabel,
                x: x, y: cy, w: sendW, h: 30,
                enabled: canSend,
                clipPx: clipPx
            )
            appendClippedHit(
                sendRect,
                action: .submitDocumentReview(artifactId: artifact.id, action: "changes_requested", expectedRevision: artifact.revision),
                label: "Send feedback",
                isEnabled: canSend
            )

            let cancelX = (x + sendW + gap + cancelW <= x + width) ? (x + sendW + gap) : x
            let cancelY = (x + sendW + gap + cancelW <= x + width) ? cy : (cy + 36)
            let cancelRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: cancelLabel,
                x: cancelX, y: cancelY, w: cancelW, h: 30,
                tone: .subtle,
                clipPx: clipPx
            )
            appendClippedHit(cancelRect, action: .cancelDocumentReviewFeedback, label: "Cancel feedback")

            if utf16Count >= 1_600 {
                let countLabel = isTooLong
                    ? "\(utf16Count) / 2,000 · too long"
                    : "\(utf16Count) / 2,000"
                let countW = Float(atlas.measureWidth(text: countLabel, role: .mono, sizePt: 10.6))
                let countColor = isTooLong ? pal.badRose : pal.textMuted
                if cancelX + cancelW + 10 + countW <= x + width {
                    ctx.drawLine(
                        countLabel,
                        x: x + width - countW, y: cancelY + 8.5,
                        role: .mono, sizePt: 10.6,
                        color: countColor, opacity: alpha * 0.92, clipPx: clipPx
                    )
                }
            }
            cy = cancelY + 38
        }

        return cy - y
    }

    /// Clean lowercase/sentence-case code language label (never ALL-CAPS — enforces Anti-Slop Ban #1).
    public static func formatCodeLanguageLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Plain text" }
        return trimmed.lowercased()
    }

    /// Renders an Apple-quiet Interactive Decision Card directly on the open canvas (zero raw Markdown).
    /// Shared by both `NativeSurfaceView` (`Surface` slot) and `FlowSurfaceView` (`Flow` Focus mode).
    /// Returns the total height consumed in points.
    @discardableResult
    public static func renderDecisionCard(
        ctx: RenderContext,
        state: WorkspaceState,
        artifact: SpaceArtifact,
        payload: DecisionPayloadModel,
        x: Float,
        y: Float,
        width: Float,
        alpha: Float,
        clipPx: SIMD4<Float>,
        hitClipRect: CGRect? = nil,
        interactive: Bool = true
    ) -> Float {
        let pal = ctx.pal
        let atlas = ctx.atlas
        var cy = y

        func appendClippedHit(
            _ rect: CGRect,
            action: HitAction,
            label: String,
            isEnabled: Bool = true,
            semantics: ControlSemantics = .button
        ) {
            guard interactive && alpha > 0.5 else { return }
            let clipped = hitClipRect.map { rect.intersection($0) } ?? rect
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

        let isWithdrawn = (artifact.reviewState == "withdrawn") || (payload.withdrawnAt != nil)
        let isResolved = !isWithdrawn && (artifact.reviewState == "approved" || (payload.selectedOptionId?.isEmpty == false))
        // Bind draft selection strictly to (artifact.id, artifact.revision) so option edits at a new revision clear stale choices.
        let revSelectionKey = "\(artifact.id)#\(artifact.revision)"
        let chosenOptionId: String? = isResolved
            ? payload.selectedOptionId
            : state.selectedDecisionOptions[revSelectionKey]

        // 1. Status badge for withdrawn or decided state
        if isWithdrawn {
            let statusText = "Resolved by worker"
            let pillPadX: Float = 10
            let pillW = min(width, Float(atlas.measureWidth(text: statusText, role: .medium, sizePt: 11.2)) + pillPadX * 2)
            let pillFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.068),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.062),
                pal.light
            )
            ctx.addSolidRect(
                x: x, y: cy, w: pillW, h: 22, radius: 11,
                fill: pillFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            ctx.drawLine(
                statusText,
                x: x + pillPadX, y: cy + 4.2,
                role: .medium, sizePt: 11.2,
                color: pal.textSecondary, opacity: alpha * 0.92, clipPx: clipPx
            )
            cy += 28

            if let wReason = payload.withdrawnReason?.trimmingCharacters(in: .whitespacesAndNewlines), !wReason.isEmpty {
                let wLines = atlas.wrapLines(text: wReason, role: .regular, sizePt: 12.0, maxWidthPt: CGFloat(width), maxLines: 3)
                for ln in wLines {
                    ctx.drawLine(ln, x: x, y: cy, role: .regular, sizePt: 12.0, color: pal.textMuted, opacity: alpha * 0.90, clipPx: clipPx)
                    cy += 17
                }
                cy += 6
            }
        } else if isResolved {
            let resolvedLabel: String = {
                if let pickedId = payload.selectedOptionId,
                   let match = payload.options.first(where: { $0.id == pickedId }) {
                    return "Decided · \(match.label)"
                }
                if let pickedId = payload.selectedOptionId, !pickedId.isEmpty {
                    return "Decided · \(pickedId)"
                }
                return "Decided"
            }()
            let fittedBadge = atlas.truncateSingleLine(text: resolvedLabel, role: .medium, sizePt: 11.5, maxWidthPt: CGFloat(max(40, width - 30)))
            let badgeTextW = Float(atlas.measureWidth(text: fittedBadge, role: .medium, sizePt: 11.5))
            let badgeW = min(width, badgeTextW + 28)
            let badgeFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.075),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.065),
                pal.light
            )
            ctx.addSolidRect(
                x: x, y: cy, w: badgeW, h: 24, radius: 12,
                fill: badgeFill, border: .zero, borderWidth: 0,
                opacity: alpha, clipPx: clipPx
            )
            ctx.addSolidRect(
                x: x + 9, y: cy + 8.5, w: 7, h: 7, radius: 3.5,
                fill: pal.goodGreen, opacity: alpha * 0.94, clipPx: clipPx
            )
            ctx.drawLine(
                fittedBadge,
                x: x + 21, y: cy + 4.8,
                role: .medium, sizePt: 11.5,
                color: pal.textPrimary, opacity: alpha * 0.95, clipPx: clipPx
            )
            cy += 32
        }

        // 2. Question (`15pt .semibold`)
        let qStartY = cy
        let qLines = atlas.wrapLines(
            text: payload.question,
            role: .semibold,
            sizePt: 15.0,
            maxWidthPt: CGFloat(max(80, width)),
            maxLines: 4
        )
        for ln in qLines {
            ctx.drawLine(
                ln, x: x, y: cy,
                role: .semibold, sizePt: 15.0,
                color: pal.textPrimary,
                opacity: alpha * (isWithdrawn ? 0.68 : 0.98),
                clipPx: clipPx
            )
            cy += 21.5
        }
        let qRect = CGRect(x: CGFloat(x), y: CGFloat(qStartY), width: CGFloat(width), height: CGFloat(max(18, cy - qStartY)))
        let clippedQ = hitClipRect.map { qRect.intersection($0) } ?? qRect
        if !clippedQ.isNull && clippedQ.height >= 4 {
            ctx.addAXStaticText(
                id: "decision-q-\(artifact.id)",
                region: .slot,
                text: payload.question,
                rectPt: clippedQ,
                isHeading: true
            )
        }
        cy += 4

        // 3. Optional quiet reason (`12.4pt` secondary)
        if let reason = payload.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            let rStartY = cy
            let rLines = atlas.wrapLines(
                text: reason,
                role: .regular,
                sizePt: 12.4,
                maxWidthPt: CGFloat(max(80, width)),
                maxLines: 5
            )
            for ln in rLines {
                ctx.drawLine(
                    ln, x: x, y: cy,
                    role: .regular, sizePt: 12.4,
                    color: pal.textSecondary,
                    opacity: alpha * (isWithdrawn ? 0.58 : 0.92),
                    clipPx: clipPx
                )
                cy += 18.0
            }
            let rRect = CGRect(x: CGFloat(x), y: CGFloat(rStartY), width: CGFloat(width), height: CGFloat(max(16, cy - rStartY)))
            let clippedR = hitClipRect.map { rRect.intersection($0) } ?? rRect
            if !clippedR.isNull && clippedR.height >= 4 {
                ctx.addAXStaticText(
                    id: "decision-reason-\(artifact.id)",
                    region: .slot,
                    text: reason,
                    rectPt: clippedR
                )
            }
            cy += 8
        }

        // 4. Optional borderless "Peek comparison" chip when `artifactId` is present
        if let compId = payload.artifactId?.trimmingCharacters(in: .whitespacesAndNewlines), !compId.isEmpty {
            let chipRect = UIPrimitives.drawQuietChip(
                ctx: ctx,
                label: "Peek comparison",
                x: x,
                y: cy,
                maxW: min(width, 180),
                selected: false,
                amberAccent: false,
                clipPx: clipPx
            )
            appendClippedHit(chipRect, action: .peekComparisonArtifact(compId), label: "Peek comparison")
            cy += 32
        }

        // 5. Selectable option rows inside `UIPrimitives.drawSettingsGroup` with inset `0.5pt` hairlines
        let options = payload.options
        if !options.isEmpty {
            let rowPadX: Float = 14
            let textInsetX: Float = 36
            let textMaxW = max(60, width - textInsetX - rowPadX)
            let recText = "Recommended"
            let recW = Float(atlas.measureWidth(text: recText, role: .medium, sizePt: 10.8))

            struct MeasuredOption {
                let option: DecisionOptionModel
                let labelLines: [String]
                let descLines: [String]
                let rowHeight: Float
            }

            var measured: [MeasuredOption] = []
            measured.reserveCapacity(options.count)
            var totalGroupH: Float = 0

            for opt in options {
                let lblAvail = opt.recommended ? max(40, textMaxW - recW - 12) : textMaxW
                let lblLines = atlas.wrapLines(text: opt.label, role: .medium, sizePt: 13.0, maxWidthPt: CGFloat(lblAvail), maxLines: 2)
                let dLines: [String] = {
                    guard let desc = opt.description, !desc.isEmpty else { return [] }
                    return atlas.wrapLines(text: desc, role: .regular, sizePt: 11.6, maxWidthPt: CGFloat(textMaxW), maxLines: 3)
                }()
                let h: Float = 12 + Float(max(1, lblLines.count)) * 18.0 + (dLines.isEmpty ? 0 : (3 + Float(dLines.count) * 16.0)) + 12
                measured.append(MeasuredOption(option: opt, labelLines: lblLines, descLines: dLines, rowHeight: h))
                totalGroupH += h
            }

            let rowAlpha = alpha * (isWithdrawn ? 0.50 : 1.0)
            UIPrimitives.drawSettingsGroup(
                ctx: ctx,
                x: x, y: cy, w: width, h: totalGroupH,
                radius: 12, opacity: rowAlpha, clipPx: clipPx
            )

            let selectedRowFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.068),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.058),
                pal.light
            )
            let radioRingBorder = mixColor(
                SIMD4<Float>(1, 1, 1, 0.36),
                SIMD4<Float>(0.07, 0.08, 0.10, 0.32),
                pal.light
            )
            let radioSelectedOuter = mixColor(
                SIMD4<Float>(0.96, 0.96, 0.97, 0.96),
                SIMD4<Float>(0.09, 0.09, 0.10, 0.95),
                pal.light
            )
            let radioSelectedInner = mixColor(
                SIMD4<Float>(0.05, 0.05, 0.06, 0.98),
                SIMD4<Float>(0.98, 0.98, 0.99, 0.98),
                pal.light
            )

            var ry = cy
            for (idx, item) in measured.enumerated() {
                if idx > 0 {
                    UIPrimitives.drawSettingsRowDivider(
                        ctx: ctx, x: x, y: ry, w: width,
                        insetX: 14, opacity: rowAlpha, clipPx: clipPx
                    )
                }

                let isSelected = (chosenOptionId == item.option.id)
                if isSelected {
                    let rowRadius: Float = (measured.count == 1) ? 12 : 8
                    ctx.addSolidRect(
                        x: x + 3, y: ry + 3, w: max(4, width - 6), h: max(4, item.rowHeight - 6),
                        radius: rowRadius, fill: selectedRowFill,
                        border: .zero, borderWidth: 0,
                        opacity: rowAlpha, clipPx: clipPx
                    )
                }

                // Crisp monochrome selection indicator dot
                let dotSize: Float = 14
                let dotX = x + rowPadX
                let dotY = ry + 14
                if isSelected {
                    ctx.addSolidRect(
                        x: dotX, y: dotY, w: dotSize, h: dotSize,
                        radius: dotSize * 0.5, fill: radioSelectedOuter,
                        border: .zero, borderWidth: 0,
                        opacity: rowAlpha, clipPx: clipPx
                    )
                    ctx.addSolidRect(
                        x: dotX + 4.5, y: dotY + 4.5, w: 5, h: 5,
                        radius: 2.5, fill: radioSelectedInner,
                        border: .zero, borderWidth: 0,
                        opacity: rowAlpha, clipPx: clipPx
                    )
                } else {
                    ctx.addSolidRect(
                        x: dotX, y: dotY, w: dotSize, h: dotSize,
                        radius: dotSize * 0.5, fill: .zero,
                        border: radioRingBorder, borderWidth: 1.1,
                        opacity: rowAlpha, clipPx: clipPx
                    )
                }

                // Option label + quiet muted "Recommended" tag (never ALL-CAPS, never amber!)
                var ty = ry + 12
                for (lIdx, ln) in item.labelLines.enumerated() {
                    ctx.drawLine(
                        ln, x: x + textInsetX, y: ty,
                        role: isSelected ? .semibold : .medium, sizePt: 13.0,
                        color: pal.textPrimary, opacity: rowAlpha * (isSelected ? 0.98 : 0.92), clipPx: clipPx
                    )
                    if lIdx == 0 && item.option.recommended {
                        ctx.drawLine(
                            recText,
                            x: x + width - rowPadX - recW,
                            y: ty + 1.5,
                            role: .medium, sizePt: 10.8,
                            color: pal.textMuted,
                            opacity: rowAlpha * 0.86,
                            clipPx: clipPx
                        )
                    }
                    ty += 18.0
                }
                if !item.descLines.isEmpty {
                    ty += 3
                    for dln in item.descLines {
                        ctx.drawLine(
                            dln, x: x + textInsetX, y: ty,
                            role: .regular, sizePt: 11.6,
                            color: pal.textMuted, opacity: rowAlpha * 0.88, clipPx: clipPx
                        )
                        ty += 16.0
                    }
                }

                if !isWithdrawn && !isResolved {
                    let rowRect = CGRect(x: CGFloat(x), y: CGFloat(ry), width: CGFloat(width), height: CGFloat(item.rowHeight))
                    appendClippedHit(
                        rowRect,
                        action: .selectDecisionOption(artifactId: revSelectionKey, optionId: item.option.id),
                        label: item.option.label,
                        semantics: .radioOption(selected: isSelected, groupId: "decision-\(revSelectionKey)")
                    )
                }

                ry += item.rowHeight
            }

            cy += totalGroupH + 14
        }

        // 6. Primary monochrome CTA "Confirm choice" (strictly omitted when withdrawn or already resolved)
        if !isWithdrawn && !isResolved {
            let ctaLabel = "Confirm choice"
            let ctaW = min(width, max(124, Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12.0)) + 32))
            let ctaH: Float = 32
            let canSubmit = (chosenOptionId?.isEmpty == false)
            let ctaRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: ctaLabel,
                x: x, y: cy, w: ctaW, h: ctaH,
                enabled: canSubmit,
                clipPx: clipPx
            )
            appendClippedHit(
                ctaRect,
                action: .submitDecisionChoice(
                    artifactId: artifact.id,
                    optionId: chosenOptionId ?? "",
                    expectedRevision: artifact.revision
                ),
                label: ctaLabel,
                isEnabled: canSubmit
            )
            cy += ctaH + 10
        }

        return cy - y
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
        let scale = ctx.scale

        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)

        let whisperWash = mixColor(SIMD4<Float>(1, 1, 1, 0.036), SIMD4<Float>(0.06, 0.10, 0.18, 0.038), pal.light)
        let artClip = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        // Open-canvas rule: zero permanent vertical column divider or enclosing box in split mode;
        // subtle obsidian wash only when morphing fullscreen.
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.88
            let washBg = mixColor(SIMD4<Float>(0.032, 0.040, 0.066, 1.0), SIMD4<Float>(0.962, 0.974, 0.992, 1.0), pal.light)
            ctx.addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha)
        }

        let isNativeArtifact: (SpaceArtifact) -> Bool = { art in
            art.kind == "surface" || art.kind == "document" || art.kind == "decision"
        }
        let resolvedArtifact: SpaceArtifact?
        if let selected = state.selectedArtifact, isNativeArtifact(selected) {
            resolvedArtifact = selected
        } else if let firstNative = state.spaceArtifacts.first(where: isNativeArtifact) {
            resolvedArtifact = firstNative
        } else if state.demoMode {
            resolvedArtifact = WorkspaceState.defaultNativeSurface
        } else {
            resolvedArtifact = nil
        }
        let contentW = min(max(180, aw - 36), 760)
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = (isFullscreenSlot && expClamped > 0.4) ? (16 + safeTopInset) : 12

        guard let art = resolvedArtifact else {
            // Calm, borderless, quiet obsidian empty state in production mode (zero fake telemetry).
            let emptyH: Float = 72
            let emptyY = ay + max(topOffset + 12, (ah - emptyH) * 0.42)
            let cloudOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
            ctx.addCloudRegion(x: leftX - 8, y: emptyY - 12, w: contentW + 16, h: emptyH + 24, radius: 26, opacity: cloudOpacity)
            let titleText = atlas.truncateSingleLine(
                text: "No active surface yet",
                role: .medium,
                sizePt: 15,
                maxWidthPt: CGFloat(contentW)
            )
            let subtitleText = atlas.truncateSingleLine(
                text: "Ask an agent to materialize a surface or artifact.",
                role: .regular,
                sizePt: 12,
                maxWidthPt: CGFloat(contentW)
            )
            let titleW = Float(atlas.measureWidth(text: titleText, role: .medium, sizePt: 15))
            let subtitleW = Float(atlas.measureWidth(text: subtitleText, role: .regular, sizePt: 12))
            ctx.drawLine(
                titleText,
                x: leftX + max(0, (contentW - titleW) * 0.5),
                y: emptyY + 12,
                role: .medium,
                sizePt: 15,
                color: pal.textSecondary,
                opacity: alpha * 0.92,
                clipPx: artClip
            )
            ctx.drawLine(
                subtitleText,
                x: leftX + max(0, (contentW - subtitleW) * 0.5),
                y: emptyY + 38,
                role: .regular,
                sizePt: 12,
                color: pal.textMuted,
                opacity: alpha * 0.85,
                clipPx: artClip
            )
            return 0
        }

        var scrollVP = ScrollViewport(contentHeight: 0, viewportHeight: ah, scrollOffset: Float(state.artifactScrollY))
        var cursorY: Float = topOffset

        func drawY(_ cy: Float) -> Float { ay + cy - scrollVP.scrollOffset }

        func toneColor(_ tone: String) -> SIMD4<Float> {
            switch tone {
            case "good": return pal.goodGreen
            case "warn": return pal.warnAmber
            case "bad": return pal.badRose
            case "accent": return pal.accentBlue
            default: return pal.textSecondary
            }
        }

        // Header (clean restrained title without ALL-CAPS eyebrow)
        if scrollVP.isVisible(y: cursorY, height: 32) {
            let y = drawY(cursorY)
            ctx.drawLine(
                atlas.truncateSingleLine(text: art.title, role: .semibold, sizePt: 18, maxWidthPt: CGFloat(contentW)),
                x: leftX, y: y + 2, role: .semibold, sizePt: 18, color: pal.textPrimary, opacity: alpha, clipPx: artClip
            )
            let clippedTitle = CGRect(x: CGFloat(leftX), y: CGFloat(y), width: CGFloat(contentW), height: 28).intersection(rectPt)
            if !clippedTitle.isNull {
                ctx.addAXStaticText(id: "surface-title-\(art.id)", region: .slot, text: art.title, rectPt: clippedTitle, isHeading: true)
            }
        }
        cursorY += 32

        if let payload = art.surfacePayload {
            if let sub = payload.subtitle {
                if scrollVP.isVisible(y: cursorY, height: 22) {
                    let sy = drawY(cursorY)
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 12, maxWidthPt: CGFloat(contentW)),
                        x: leftX, y: sy, role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha, clipPx: artClip
                    )
                    let clippedSub = CGRect(x: CGFloat(leftX), y: CGFloat(sy), width: CGFloat(contentW), height: 20).intersection(rectPt)
                    if !clippedSub.isNull {
                        ctx.addAXStaticText(id: "surface-sub-\(art.id)", region: .slot, text: sub, rectPt: clippedSub)
                    }
                }
                cursorY += 24
            }

            for block in payload.blocks {
                switch block {
                case .metrics(let title, let items):
                    let cols = max(1, min(items.count, contentW < 360 ? 2 : 3))
                    let rows = (items.count + cols - 1) / cols
                    let titleH: Float = title != nil ? 18 : 0
                    let itemH: Float = 66
                    let gapY: Float = 8
                    let gridH = Float(rows) * itemH + Float(max(0, rows - 1)) * gapY
                    let blockH = titleH + gridH + 14

                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var by = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: by, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            by += 18
                        }
                        let rects = FlexLayout.computeGrid(
                            itemCount: items.count,
                            columns: cols,
                            gapX: 10,
                            gapY: gapY,
                            itemHeight: itemH,
                            in: CGRect(x: CGFloat(leftX), y: CGFloat(by), width: CGFloat(contentW), height: CGFloat(gridH))
                        )
                        for (idx, it) in items.enumerated() where idx < rects.count {
                            let r = rects[idx]
                            let ix = Float(r.minX)
                            let iy = Float(r.minY)
                            let iw = Float(r.width)
                            ctx.addSolidRect(x: ix, y: iy, w: iw, h: itemH, radius: 10, fill: whisperWash, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                            let deltaW: Float = it.delta != nil ? (Float(atlas.measureWidth(text: it.delta!, role: .monoMedium, sizePt: 10)) + 8) : 0
                            let labelMaxW = CGFloat(max(24, iw - 22 - deltaW))
                            ctx.drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 10.5, maxWidthPt: labelMaxW), x: ix + 12, y: iy + 10, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: it.value, role: .semibold, sizePt: 19, maxWidthPt: CGFloat(max(24, iw - 22))), x: ix + 12, y: iy + 28, role: .semibold, sizePt: 19, color: pal.textPrimary, opacity: alpha, clipPx: artClip)
                            if let d = it.delta {
                                let dw = Float(atlas.measureWidth(text: d, role: .monoMedium, sizePt: 10))
                                ctx.drawLine(d, x: ix + iw - dw - 10, y: iy + 10.5, role: .monoMedium, sizePt: 10, color: toneColor(it.tone), opacity: alpha * 0.95, clipPx: artClip)
                            }
                        }
                    }
                    cursorY += blockH

                case .bars(let title, let items):
                    let titleH: Float = title != nil ? 20 : 0
                    let boxH = Float(items.count) * 28 + 6
                    let blockH = titleH + boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 20
                        }
                        ctx.addSolidRect(x: leftX, y: cy - 3, w: contentW, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                        var by = cy + 4
                        for it in items {
                            ctx.drawLine(atlas.truncateSingleLine(text: it.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(40, contentW - 76))), x: leftX, y: by, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: artClip)
                            let valW = Float(atlas.measureWidth(text: it.display, role: .monoMedium, sizePt: 10.5))
                            ctx.drawLine(it.display, x: leftX + contentW - valW, y: by, role: .monoMedium, sizePt: 10.5, color: pal.textSecondary, opacity: alpha * 0.9, clipPx: artClip)
                            let trackW = contentW
                            let frac = Float(max(0.04, min(1.0, it.value / max(it.maxVal, 0.001))))
                            ctx.addSolidRect(x: leftX, y: by + 16, w: trackW, h: 4.0, radius: 2.0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                            ctx.addSolidRect(x: leftX, y: by + 16, w: trackW * frac, h: 4.0, radius: 2.0, fill: toneColor(it.tone), opacity: alpha * 0.92, clipPx: artClip)
                            by += 28
                        }
                    }
                    cursorY += blockH

                case .compare(let title, let cols, let rows):
                    let titleH: Float = title != nil ? 20 : 0
                    let boxH = 24 + Float(rows.count) * 25 + 4
                    let blockH = titleH + boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 20
                        }
                        let colCount = max(1, cols.count + 1)
                        let colW = contentW / Float(colCount)
                        var ry = cy + 4
                        ctx.drawLine("Item", x: leftX, y: ry, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        for (ci, col) in cols.enumerated() {
                            ctx.drawLine(atlas.truncateSingleLine(text: col, role: .medium, sizePt: 10.5, maxWidthPt: CGFloat(max(20, colW - 6))), x: leftX + Float(ci + 1) * colW, y: ry, role: .medium, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        }
                        ry += 18
                        for row in rows {
                            ctx.addSolidRect(x: leftX, y: ry - 3, w: contentW, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: row.label, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(20, colW - 8))), x: leftX, y: ry + 2, role: .medium, sizePt: 11.2, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip)
                            for (ci, cell) in row.cells.enumerated() {
                                ctx.drawLine(atlas.truncateSingleLine(text: cell, role: .regular, sizePt: 11.2, maxWidthPt: CGFloat(max(20, colW - 8))), x: leftX + Float(ci + 1) * colW, y: ry + 2, role: .regular, sizePt: 11.2, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: artClip)
                            }
                            ry += 25
                        }
                    }
                    cursorY += blockH

                case .steps(let title, let items):
                    let titleH: Float = title != nil ? 17 : 0
                    let itemsH: Float = items.reduce(0) { $0 + ($1.detail != nil ? 33 : 21) }
                    let blockH = titleH + itemsH + 8
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 17
                        }
                        for st in items {
                            let stepH: Float = st.detail != nil ? 33 : 21
                            let dotC: SIMD4<Float> = st.status == "done" ? pal.goodGreen : (st.status == "active" ? pal.accentBlue : (st.status == "blocked" ? pal.badRose : pal.textMuted))
                            ctx.addSolidRect(x: leftX + 4, y: cy + 5, w: 7.5, h: 7.5, radius: 3.75, fill: dotC, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: st.title, role: .medium, sizePt: 11.8, maxWidthPt: CGFloat(max(40, contentW - 24))), x: leftX + 20, y: cy, role: .medium, sizePt: 11.8, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip)
                            if let det = st.detail {
                                ctx.drawLine(atlas.truncateSingleLine(text: det, role: .regular, sizePt: 10.8, maxWidthPt: CGFloat(max(40, contentW - 24))), x: leftX + 20, y: cy + 15, role: .regular, sizePt: 10.8, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            }
                            cy += stepH
                        }
                    }
                    cursorY += blockH

                case .kv(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let blockH = titleH + Float(items.count) * 22 + 10
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 18
                        }
                        for (idx, kv) in items.enumerated() {
                            if idx > 0 {
                                ctx.addSolidRect(x: leftX, y: cy - 3, w: contentW, h: 0.5, radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.85, clipPx: artClip)
                            }
                            ctx.drawLine(kv.key, x: leftX, y: cy, role: .medium, sizePt: 12, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            ctx.drawLine(atlas.truncateSingleLine(text: kv.value, role: kv.mono ? .mono : .regular, sizePt: 12, maxWidthPt: CGFloat(max(40, contentW - 140))), x: leftX + 140, y: cy, role: kv.mono ? .mono : .regular, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.95, clipPx: artClip)
                            cy += 22
                        }
                    }
                    cursorY += blockH

                case .callout(let title, let body, let tone):
                    let lines = atlas.wrapLines(text: body, role: .regular, sizePt: 12, maxWidthPt: CGFloat(max(40, contentW - 28)), maxLines: 5)
                    let boxH = (title != nil ? 22 : 8) + Float(max(1, lines.count)) * 17.5 + 14
                    let blockH = boxH + 14
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let y = drawY(cursorY)
                        let accent = toneColor(tone)
                        ctx.addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 10, fill: whisperWash, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                        ctx.addSolidRect(x: leftX, y: y + 6, w: 2.5, h: max(12, boxH - 12), radius: 1.25, fill: SIMD4<Float>(accent.x, accent.y, accent.z, 0.72), opacity: alpha, clipPx: artClip)
                        var cy = y + 10
                        if let t = title {
                            ctx.drawLine(t, x: leftX + 14, y: cy, role: .semibold, sizePt: 12, color: accent, opacity: alpha, clipPx: artClip)
                            cy += 19
                        }
                        for ln in lines {
                            ctx.drawLine(ln, x: leftX + 14, y: cy, role: .regular, sizePt: 12, color: pal.textPrimary, opacity: alpha * 0.92, clipPx: artClip)
                            cy += 17.5
                        }
                    }
                    cursorY += blockH

                case .code(let title, let language, let lines):
                    let titleH: Float = title != nil ? 18 : 0
                    let cappedLines = Array(lines.prefix(16))
                    let boxH = 22 + Float(max(1, cappedLines.count)) * 16.0 + 10
                    let blockH = titleH + boxH + 14
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 18
                        }
                        let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.54), SIMD4<Float>(0.07, 0.10, 0.18, 0.055), pal.light)
                        ctx.addSolidRect(x: leftX, y: cy, w: contentW, h: boxH, radius: 10, fill: codeBg, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                        ctx.drawLine(Self.formatCodeLanguageLabel(language), x: leftX + 12, y: cy + 5.5, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        var ly = cy + 22
                        for ln in cappedLines {
                            let trunc = atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(max(40, contentW - 24)))
                            ctx.drawSyntaxHighlightedLine(trunc, fileExtension: language, x: leftX + 12, y: ly, sizePt: 11.2, opacity: alpha * 0.95, clipPx: artClip)
                            ly += 16.0
                        }
                    }
                    cursorY += blockH

                case .actions(let title, let items):
                    let titleH: Float = title != nil ? 18 : 0
                    let blockH = titleH + 34 + 10
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        var cy = drawY(cursorY)
                        if let t = title {
                            ctx.drawLine(t, x: leftX, y: cy, role: .medium, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.9, clipPx: artClip)
                            cy += 18
                        }
                        var px = leftX
                        for item in items {
                            let pw = Float(atlas.measureWidth(text: item.label, role: .medium, sizePt: 11.5)) + 22
                            if px + pw > leftX + contentW { break }
                            let accent = toneColor(item.tone)
                            let pillFill = item.tone == "accent" || item.tone == "good"
                                ? SIMD4<Float>(accent.x, accent.y, accent.z, 0.18)
                                : pal.activePillFill
                            let rect = CGRect(x: CGFloat(px), y: CGFloat(cy), width: CGFloat(pw), height: 28)
                            ctx.addSolidRect(x: px, y: cy, w: pw, h: 28, radius: 14, fill: pillFill, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                            ctx.drawLine(item.label, x: px + 11, y: cy + 7, role: .medium, sizePt: 11.5, color: pal.textPrimary, opacity: alpha, clipPx: artClip)
                            if alpha > 0.5 && cy + 28 >= ay && cy <= ay + ah {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: rect,
                                    action: .triggerSurfaceAction(action: item.action, label: item.label),
                                    accessibilityLabel: item.label,
                                    region: .slot
                                ))
                            }
                            px += pw + 8
                        }
                    }
                    cursorY += blockH
                }
            }

            // Calm borderless monochrome Document & Plan Review Bar (`Proceed` / `Request changes`)
            if Self.isDocumentReviewable(art) {
                cursorY += 8
                let reviewConsumed = Self.renderDocumentReviewBar(
                    ctx: ctx,
                    state: state,
                    artifact: art,
                    x: leftX,
                    y: drawY(cursorY),
                    width: contentW,
                    alpha: alpha,
                    clipPx: artClip,
                    hitClipRect: rectPt,
                    interactive: true
                )
                cursorY += reviewConsumed
            }
        } else if art.kind == "decision", let decisionPayload = DecisionPayloadModel.parse(from: art.content) {
            let consumed = Self.renderDecisionCard(
                ctx: ctx,
                state: state,
                artifact: art,
                payload: decisionPayload,
                x: leftX,
                y: drawY(cursorY),
                width: contentW,
                alpha: alpha,
                clipPx: artClip,
                hitClipRect: rectPt,
                interactive: true
            )
            cursorY += consumed + 12
        } else if art.content.utf8.count >= LargeDocumentVirtualizer.activationThresholdBytes {
            // Large Markdown document artifact: zero-copy `LargeDocumentVirtualizer` with
            // O(N/256) live resize reflow, exact revision-bound invalidation, two-pass MVCP
            // measurement + draw, and line-virtualized code blocks.
            let digestKey = "\(art.id):rev\(art.revision):\(art.updatedAt):\(art.content.utf8.count)"
            let docVirt = state.surfaceDocumentVirtualizer
            docVirt.loadStringIfNeeded(art.content, key: digestKey, displayName: art.title)

            let docBaseY = cursorY
            let localPrevScroll = max(0.0, state.artifactScrollY - Double(docBaseY))
            if let reflowedLocalY = docVirt.ensureLayout(
                widthPt: contentW,
                fontScale: 1.0,
                preserveAnchorScrollY: localPrevScroll > 1.0 ? localPrevScroll : nil
            ) {
                let nextScroll = max(0.0, Double(docBaseY) + reflowedLocalY)
                state.artifactScrollY = nextScroll
                state.artifactScrollSpring.snap(to: nextScroll)
                scrollVP.scrollOffset = Float(nextScroll)
            }

            var localScroll = max(0.0, Double(scrollVP.scrollOffset - docBaseY))
            // Capture the TRUE viewport top anchor BEFORE measuring overscanned blocks above the fold!
            let topAnchorIdx = docVirt.locateBlock(atY: Float(localScroll))
            let visRange = docVirt.visibleBlockRange(
                scrollY: Float(localScroll),
                viewportHeight: scrollVP.viewportHeight,
                overscan: 160
            )

            struct PreparedDocBlock {
                let blockIndex: Int
                let kind: LargeDocumentVirtualizer.BlockKind
                let text: String
                let wrappedLines: [String]
                let lang: String
                let totalCodeLines: Int
                let measuredH: Float
            }

            // Pass 1: Measure visible blocks and patch prefix sums + MVCP scroll BEFORE drawing.
            var prepared: [PreparedDocBlock] = []
            prepared.reserveCapacity(visRange.count)
            for bIdx in visRange {
                let blk = docVirt.blocks[bIdx]
                let measuredH: Float
                let entry: PreparedDocBlock

                switch blk.kind {
                case .h1, .h2, .h3:
                    let sz: CGFloat = blk.kind == .h1 ? 16 : (blk.kind == .h2 ? 14.5 : 13.5)
                    let txt = docVirt.displayText(at: bIdx)
                    let lines = atlas.wrapLines(text: txt, role: .semibold, sizePt: sz, maxWidthPt: CGFloat(contentW), maxLines: 16)
                    let lineH = Float(sz + 7)
                    measuredH = Float(max(1, lines.count)) * lineH + 4
                    entry = PreparedDocBlock(blockIndex: bIdx, kind: blk.kind, text: txt, wrappedLines: lines, lang: "", totalCodeLines: 0, measuredH: measuredH)

                case .paragraph:
                    let txt = docVirt.displayText(at: bIdx)
                    let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(contentW), maxLines: 128)
                    measuredH = Float(max(1, lines.count)) * 20 + 8
                    entry = PreparedDocBlock(blockIndex: bIdx, kind: blk.kind, text: txt, wrappedLines: lines, lang: "", totalCodeLines: 0, measuredH: measuredH)

                case .bullet:
                    let txt = docVirt.displayText(at: bIdx)
                    let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(max(40, contentW - 20)), maxLines: 128)
                    measuredH = Float(max(1, lines.count)) * 20 + 4
                    entry = PreparedDocBlock(blockIndex: bIdx, kind: blk.kind, text: txt, wrappedLines: lines, lang: "", totalCodeLines: 0, measuredH: measuredH)

                case .quote:
                    let txt = docVirt.displayText(at: bIdx)
                    let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.0, maxWidthPt: CGFloat(max(40, contentW - 18)), maxLines: 128)
                    measuredH = Float(max(1, lines.count)) * 20 + 8
                    entry = PreparedDocBlock(blockIndex: bIdx, kind: blk.kind, text: txt, wrappedLines: lines, lang: "", totalCodeLines: 0, measuredH: measuredH)

                case .divider:
                    measuredH = 16
                    entry = PreparedDocBlock(blockIndex: bIdx, kind: .divider, text: "", wrappedLines: [], lang: "", totalCodeLines: 0, measuredH: measuredH)

                case .codeBlock:
                    let lang = docVirt.languageName(for: blk)
                    let totalCodeLines = max(1, Int(blk.lineCount))
                    let boxH = 24 + Float(totalCodeLines) * 16.5 + 10
                    measuredH = boxH + 12
                    entry = PreparedDocBlock(blockIndex: bIdx, kind: .codeBlock, text: "", wrappedLines: [], lang: lang, totalCodeLines: totalCodeLines, measuredH: measuredH)
                }

                prepared.append(entry)
                localScroll = docVirt.patchMeasuredHeight(
                    blockIndex: bIdx,
                    measuredHeight: measuredH,
                    currentScrollY: localScroll,
                    topVisibleBlockIndex: topAnchorIdx
                )
            }

            let reconciledScroll = max(0.0, Double(docBaseY) + localScroll)
            if abs(reconciledScroll - state.artifactScrollY) > 0.25 {
                state.artifactScrollY = reconciledScroll
                state.artifactScrollSpring.snap(to: reconciledScroll)
                scrollVP.scrollOffset = Float(reconciledScroll)
            }

            // Pass 2: Draw using exact post-patch coordinates (and line-virtualized code blocks!).
            for item in prepared {
                let bIdx = item.blockIndex
                let blockContentY = docBaseY + docVirt.blockTopY(at: bIdx)
                guard scrollVP.isVisible(y: blockContentY, height: item.measuredH) else { continue }
                let startY = drawY(blockContentY)

                switch item.kind {
                case .h1, .h2, .h3:
                    let sz: CGFloat = item.kind == .h1 ? 16 : (item.kind == .h2 ? 14.5 : 13.5)
                    let lineH = Float(sz + 7)
                    var ly = startY
                    for ln in item.wrappedLines {
                        ctx.drawLine(ln, x: leftX, y: ly, role: .semibold, sizePt: sz, color: pal.textPrimary, opacity: alpha, clipPx: artClip)
                        ly += lineH
                    }
                    let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(item.measuredH)).intersection(rectPt)
                    if !clipped.isNull {
                        ctx.addAXStaticText(id: "surface-md-\(art.id)-\(bIdx)", region: .slot, text: item.text, rectPt: clipped, isHeading: true)
                    }

                case .paragraph:
                    var ly = startY
                    for ln in item.wrappedLines {
                        ctx.drawLine(ln, x: leftX, y: ly, role: .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip)
                        ly += 20
                    }
                    let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(item.measuredH)).intersection(rectPt)
                    if !clipped.isNull {
                        ctx.addAXStaticText(id: "surface-md-\(art.id)-\(bIdx)", region: .slot, text: item.text, rectPt: clipped)
                    }

                case .bullet:
                    var ly = startY
                    ctx.drawLine("•", x: leftX + 2, y: ly, role: .semibold, sizePt: 13.5, color: pal.accentBlue, opacity: alpha, clipPx: artClip)
                    for ln in item.wrappedLines {
                        ctx.drawLine(ln, x: leftX + 18, y: ly, role: .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip)
                        ly += 20
                    }
                    let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(item.measuredH)).intersection(rectPt)
                    if !clipped.isNull {
                        ctx.addAXStaticText(id: "surface-md-\(art.id)-\(bIdx)", region: .slot, text: "• \(item.text)", rectPt: clipped)
                    }

                case .quote:
                    ctx.addSolidRect(x: leftX + 2, y: startY + 2, w: 2.0, h: max(12, item.measuredH - 10), radius: 1.0, fill: pal.textMuted, opacity: alpha * 0.45, clipPx: artClip)
                    var ly = startY
                    for ln in item.wrappedLines {
                        ctx.drawLine(ln, x: leftX + 14, y: ly, role: .regular, sizePt: 13.0, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: artClip)
                        ly += 20
                    }
                    let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(item.measuredH)).intersection(rectPt)
                    if !clipped.isNull {
                        ctx.addAXStaticText(id: "surface-md-\(art.id)-\(bIdx)", region: .slot, text: item.text, rectPt: clipped)
                    }

                case .divider:
                    ctx.addSolidRect(x: leftX, y: startY + 7.5, w: contentW, h: 0.75, radius: 0, fill: pal.hairlineColor, opacity: alpha, clipPx: artClip)

                case .codeBlock:
                    let boxH = item.measuredH - 12
                    let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.54), SIMD4<Float>(0.07, 0.10, 0.18, 0.055), pal.light)
                    ctx.addSolidRect(x: leftX, y: startY, w: contentW, h: boxH, radius: 10, fill: codeBg, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                    ctx.drawLine(Self.formatCodeLanguageLabel(item.lang), x: leftX + 12, y: startY + 6, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)

                    // Virtualize code lines so even a 100,000-line fenced code block decodes & highlights ONLY visible lines!
                    let codeContentStartY = blockContentY + 23
                    let visTopInCode = max(0, scrollVP.scrollOffset - codeContentStartY)
                    let visBotInCode = max(visTopInCode + 16.5, (scrollVP.scrollOffset + scrollVP.viewportHeight) - codeContentStartY)
                    let firstLine = max(0, min(item.totalCodeLines - 1, Int(floor(visTopInCode / 16.5))))
                    let lastLineExclusive = max(firstLine + 1, min(item.totalCodeLines, Int(ceil(visBotInCode / 16.5)) + 1))
                    let visibleCodeLines = docVirt.decodedCodeLines(at: bIdx, lineRange: firstLine..<lastLineExclusive)
                    var ly = startY + 23 + Float(firstLine) * 16.5
                    for ln in visibleCodeLines {
                        let trunc = atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.5, maxWidthPt: CGFloat(max(40, contentW - 24)))
                        ctx.drawSyntaxHighlightedLine(trunc, fileExtension: item.lang, x: leftX + 12, y: ly, sizePt: 11.5, opacity: alpha * 0.94, clipPx: artClip)
                        ly += 16.5
                    }
                    let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(boxH)).intersection(rectPt)
                    if !clipped.isNull {
                        ctx.addAXStaticText(id: "surface-md-\(art.id)-\(bIdx)", region: .slot, text: visibleCodeLines.joined(separator: "\n"), rectPt: clipped)
                    }
                }
            }

            cursorY = docBaseY + docVirt.totalContentHeight

            // Calm borderless monochrome Document & Plan Review Bar (`Proceed` / `Request changes`)
            if Self.isDocumentReviewable(art) {
                cursorY += 8
                let reviewConsumed = Self.renderDocumentReviewBar(
                    ctx: ctx,
                    state: state,
                    artifact: art,
                    x: leftX,
                    y: drawY(cursorY),
                    width: contentW,
                    alpha: alpha,
                    clipPx: artClip,
                    hitClipRect: rectPt,
                    interactive: true
                )
                cursorY += reviewConsumed
            }
        } else {
            // Markdown `document` artifact (or fallback when decision JSON is absent)
            let mdBlocks = MarkdownParser.parse(art.content.isEmpty ? "Empty artifact." : art.content)
            for (mbIdx, mb) in mdBlocks.enumerated() {
                switch mb {
                case .heading(let lvl, let txt):
                    let sz: CGFloat = lvl == 1 ? 16 : (lvl == 2 ? 14.5 : 13.5)
                    let lines = atlas.wrapLines(text: txt, role: .semibold, sizePt: sz, maxWidthPt: CGFloat(contentW), maxLines: 4)
                    let lineH = Float(sz + 7)
                    let blockH = Float(lines.count) * lineH + 4
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let startY = drawY(cursorY)
                        var ly = startY
                        for ln in lines {
                            ctx.drawLine(ln, x: leftX, y: ly, role: .semibold, sizePt: sz, color: pal.textPrimary, opacity: alpha, clipPx: artClip)
                            ly += lineH
                        }
                        let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(blockH)).intersection(rectPt)
                        if !clipped.isNull {
                            ctx.addAXStaticText(id: "surface-md-\(art.id)-\(mbIdx)", region: .slot, text: txt, rectPt: clipped, isHeading: true)
                        }
                    }
                    cursorY += blockH
                case .paragraph(let txt, let isBold):
                    let lines = atlas.wrapLines(text: txt, role: isBold ? .medium : .regular, sizePt: 13.5, maxWidthPt: CGFloat(contentW), maxLines: 16)
                    let blockH = Float(lines.count) * 20 + 8
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let startY = drawY(cursorY)
                        var ly = startY
                        for ln in lines {
                            ctx.drawLine(ln, x: leftX, y: ly, role: isBold ? .medium : .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip)
                            ly += 20
                        }
                        let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(blockH)).intersection(rectPt)
                        if !clipped.isNull {
                            ctx.addAXStaticText(id: "surface-md-\(art.id)-\(mbIdx)", region: .slot, text: txt, rectPt: clipped)
                        }
                    }
                    cursorY += blockH
                case .bullet(let txt, let marker):
                    let lines = atlas.wrapLines(text: txt, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(max(40, contentW - 20)), maxLines: 8)
                    let blockH = Float(lines.count) * 20 + 4
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let startY = drawY(cursorY)
                        var ly = startY
                        ctx.drawLine(marker, x: leftX + 2, y: ly, role: .semibold, sizePt: 13.5, color: pal.accentBlue, opacity: alpha, clipPx: artClip)
                        for ln in lines {
                            ctx.drawLine(ln, x: leftX + 18, y: ly, role: .regular, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.93, clipPx: artClip)
                            ly += 20
                        }
                        let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(startY), width: CGFloat(contentW), height: CGFloat(blockH)).intersection(rectPt)
                        if !clipped.isNull {
                            ctx.addAXStaticText(id: "surface-md-\(art.id)-\(mbIdx)", region: .slot, text: "\(marker) \(txt)", rectPt: clipped)
                        }
                    }
                    cursorY += blockH
                case .codeBlock(let lang, let lines):
                    let boxH = 24 + Float(max(1, lines.count)) * 16.5 + 10
                    let blockH = boxH + 12
                    if scrollVP.isVisible(y: cursorY, height: blockH) {
                        let y = drawY(cursorY)
                        let codeBg = mixColor(SIMD4<Float>(0.02, 0.03, 0.06, 0.54), SIMD4<Float>(0.07, 0.10, 0.18, 0.055), pal.light)
                        ctx.addSolidRect(x: leftX, y: y, w: contentW, h: boxH, radius: 10, fill: codeBg, border: .zero, borderWidth: 0, opacity: alpha, clipPx: artClip)
                        ctx.drawLine(Self.formatCodeLanguageLabel(lang), x: leftX + 12, y: y + 6, role: .monoMedium, sizePt: 9.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: artClip)
                        var ly = y + 23
                        for ln in lines {
                            let trunc = atlas.truncateSingleLine(text: ln, role: .mono, sizePt: 11.5, maxWidthPt: CGFloat(max(40, contentW - 24)))
                            ctx.drawSyntaxHighlightedLine(trunc, fileExtension: lang, x: leftX + 12, y: ly, sizePt: 11.5, opacity: alpha * 0.94, clipPx: artClip)
                            ly += 16.5
                        }
                        let clipped = CGRect(x: CGFloat(leftX), y: CGFloat(y), width: CGFloat(contentW), height: CGFloat(boxH)).intersection(rectPt)
                        if !clipped.isNull {
                            ctx.addAXStaticText(id: "surface-md-\(art.id)-\(mbIdx)", region: .slot, text: lines.joined(separator: "\n"), rectPt: clipped)
                        }
                    }
                    cursorY += blockH
                }
            }

            // Calm borderless monochrome Document & Plan Review Bar (`Proceed` / `Request changes`)
            if Self.isDocumentReviewable(art) {
                cursorY += 8
                let reviewConsumed = Self.renderDocumentReviewBar(
                    ctx: ctx,
                    state: state,
                    artifact: art,
                    x: leftX,
                    y: drawY(cursorY),
                    width: contentW,
                    alpha: alpha,
                    clipPx: artClip,
                    hitClipRect: rectPt,
                    interactive: true
                )
                cursorY += reviewConsumed
            }
        }

        let cloudOpacity = alpha * (1.0 - smoothstep(0.35, 0.75, isFullscreenSlot ? expClamped : 0))
        let visibleSurfaceH = max(84, min(ah - topOffset - 10, cursorY + 24 - scrollVP.scrollOffset))
        ctx.addCloudRegion(x: leftX - 10, y: ay + topOffset - 4, w: contentW + 20, h: visibleSurfaceH, radius: 28, opacity: cloudOpacity)

        scrollVP.contentHeight = cursorY + 84
        let isLargeMarkdownDocument = (
            art.surfacePayload == nil
            && !(art.kind == "decision" && DecisionPayloadModel.parse(from: art.content) != nil)
            && art.content.utf8.count >= LargeDocumentVirtualizer.activationThresholdBytes
        )
        let effectiveMaxScroll: Float = (isLargeMarkdownDocument ? state.surfaceDocumentVirtualizer.dragFrozenMaxOffset : nil) ?? scrollVP.maxOffset
        if effectiveMaxScroll > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.surfaceScrollActivityTime) * alpha
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: ax,
                viewportY: ay + topOffset,
                viewportW: aw,
                viewportH: max(60, ah - topOffset),
                maxScroll: effectiveMaxScroll,
                scrollFraction: max(0, min(1, scrollVP.scrollOffset / max(1, effectiveMaxScroll))),
                activityAlpha: sbAlpha,
                clipPx: artClip
            )
        }
        return Double(effectiveMaxScroll)
    }
}
