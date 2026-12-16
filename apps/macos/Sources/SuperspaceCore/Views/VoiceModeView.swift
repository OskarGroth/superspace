import Foundation
import CoreGraphics
import simd

/// Dedicated serene full-canvas conversational Voice Mode (`ChatGPT Voice` inspired,
/// crafted strictly in Superspace's Quiet Obsidian / Light Opal aesthetic).
///
/// Features:
/// - Monumental centered Living Glass Companion Orb (120Hz SDF morphs, 3D gaze tracking, live audio waves)
/// - Whisper-quiet top bar (active thread context + live voice persona chip + Captions toggle)
/// - Subtle centered editorial live captions (real-time dictation + latest spoken/streamed reply)
/// - Two sculptural circular bottom controls (Mic / Mute / Interrupt + Close `×`)
///
/// Strictly AppKit-free (`Foundation`, `CoreGraphics`, `simd` only).
public struct VoiceDecisionOptionChoice: Equatable, Sendable {
    public let id: String
    public let label: String
    public let recommended: Bool

    public init(id: String, label: String, recommended: Bool) {
        self.id = id
        self.label = label
        self.recommended = recommended
    }
}

public struct VoiceModeCompanionTarget: Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let kindTag: String
    public let isReadyTone: Bool
    public let projectName: String
    public let title: String
    public let summary: String
    public let revision: String?
    public let isActionableFlowItem: Bool
    public let canCycleNext: Bool
    public let artifactId: String?
    public let artifactRevision: Int?
    public let options: [VoiceDecisionOptionChoice]

    public init(
        id: String,
        sessionId: String,
        kindTag: String,
        isReadyTone: Bool,
        projectName: String,
        title: String,
        summary: String,
        revision: String?,
        isActionableFlowItem: Bool,
        canCycleNext: Bool,
        artifactId: String? = nil,
        artifactRevision: Int? = nil,
        options: [VoiceDecisionOptionChoice] = []
    ) {
        self.id = id
        self.sessionId = sessionId
        self.kindTag = kindTag
        self.isReadyTone = isReadyTone
        self.projectName = projectName
        self.title = title
        self.summary = summary
        self.revision = revision
        self.isActionableFlowItem = isActionableFlowItem
        self.canCycleNext = canCycleNext
        self.artifactId = artifactId
        self.artifactRevision = artifactRevision
        self.options = options
    }
}

public enum VoiceModeView {
    /// Matches explicit, short spoken decision commands when a non-privileged `.decision`
    /// Companion Card is visible in Voice Mode. Never matches runtime tool approvals.
    public static func matchSpokenDecisionCommand(
        transcript: String,
        target: VoiceModeCompanionTarget
    ) -> HitAction? {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60, !trimmed.hasSuffix("?") else { return nil }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s]"#, with: " ", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard !normalized.isEmpty else { return nil }

        if target.isActionableFlowItem {
            if normalized == "snooze" || normalized == "snooze it" || normalized == "snooze that" || normalized == "snooze decision" {
                return .snoozeFlowItem(itemId: target.id, revision: target.revision ?? "1", durationMs: 900_000)
            }
        }
        if target.canCycleNext {
            if normalized == "next decision" || normalized == "skip decision" || normalized == "next item" {
                return .voiceModeNextFlowItem
            }
        }
        guard let artId = target.artifactId,
              let artRev = target.artifactRevision,
              !target.options.isEmpty else {
            return nil
        }

        let indexPhrases: [(Int, [String])] = [
            (0, ["option 1", "option one", "choose option 1", "choose option one", "pick option 1", "pick option one", "first option", "choose the first", "choose the first one", "pick the first", "pick the first one"]),
            (1, ["option 2", "option two", "choose option 2", "choose option two", "pick option 2", "pick option two", "second option", "choose the second", "choose the second one", "pick the second", "pick the second one"]),
            (2, ["option 3", "option three", "choose option 3", "choose option three", "pick option 3", "pick option three", "third option", "choose the third", "choose the third one", "pick the third", "pick the third one"])
        ]
        for (idx, phrases) in indexPhrases where idx < target.options.count {
            if phrases.contains(normalized) {
                return .submitDecisionChoice(artifactId: artId, optionId: target.options[idx].id, expectedRevision: artRev)
            }
        }
        let recommendedPhrases = ["choose recommended", "pick recommended", "go with recommended", "use recommended", "select recommended"]
        if recommendedPhrases.contains(normalized) {
            let recOpts = target.options.filter(\.recommended)
            if recOpts.count == 1 {
                return .submitDecisionChoice(artifactId: artId, optionId: recOpts[0].id, expectedRevision: artRev)
            }
        }
        return nil
    }

    private struct ResolvedDecisionArtifact {
        let artifactId: String
        let artifactRevision: Int
        let title: String
        let summary: String
        let options: [VoiceDecisionOptionChoice]
    }

    private static func resolvedOpenDecisionArtifact(
        for item: FlowItemModel,
        state: WorkspaceState
    ) -> ResolvedDecisionArtifact? {
        guard item.kind == .decision,
              let artId = item.artifactId,
              let art = state.resolvedSpaceArtifact(id: artId),
              String(art.revision) == item.revision,
              let payload = DecisionPayloadModel.parse(from: art.content),
              payload.resolvedAt == nil && payload.withdrawnAt == nil else {
            return nil
        }
        let resolvedOptions = payload.options.prefix(3).map {
            VoiceDecisionOptionChoice(id: $0.id, label: $0.label, recommended: $0.recommended)
        }
        guard !resolvedOptions.isEmpty else { return nil }
        var resolvedTitle = item.title.isEmpty ? item.sessionTitle : item.title
        var resolvedSummary = item.summary.isEmpty ? item.sessionTitle : item.summary
        if !payload.question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedTitle = payload.question
        }
        if let reason = payload.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            resolvedSummary = reason
        }
        return ResolvedDecisionArtifact(
            artifactId: art.id,
            artifactRevision: art.revision,
            title: resolvedTitle,
            summary: resolvedSummary,
            options: resolvedOptions
        )
    }

    /// Returns strictly the genuinely open `.decision` flow items backed by an unresolved decision artifact
    /// with concrete selectable options (`!options.isEmpty`). Never includes `.outcome` or passive chat replies.
    public static func eligibleCompanionDecisions(state: WorkspaceState) -> [FlowItemModel] {
        guard let snap = state.effectiveFlowSnapshot else { return [] }
        return snap.decisions.filter { resolvedOpenDecisionArtifact(for: $0, state: state) != nil }
    }

    /// Resolves the calm, single-focus Companion Card target for Voice Mode.
    /// Surfaces STRICTLY genuinely open `.decision` items with concrete unresolved `options`
    /// (`!resolvedOptions.isEmpty`). NEVER surfaces `.outcome` items, `"ready"` highlights,
    /// passive chat replies, or runtime tool approvals (which use `ApprovalCardView`).
    public static func resolveCompanionTarget(state: WorkspaceState) -> VoiceModeCompanionTarget? {
        let eligibleFlowItems = eligibleCompanionDecisions(state: state)
        guard !eligibleFlowItems.isEmpty else { return nil }
        guard let focused = state.currentFocusedFlowItem,
              let resolved = resolvedOpenDecisionArtifact(for: focused, state: state) else {
            return nil
        }
        return VoiceModeCompanionTarget(
            id: focused.id,
            sessionId: focused.sessionId,
            kindTag: "Open decision",
            isReadyTone: false,
            projectName: focused.projectName,
            title: resolved.title,
            summary: resolved.summary,
            revision: focused.revision,
            isActionableFlowItem: true,
            canCycleNext: eligibleFlowItems.count > 1,
            artifactId: resolved.artifactId,
            artifactRevision: resolved.artifactRevision,
            options: resolved.options
        )
    }

    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        windowW: Float,
        windowH: Float,
        safeTopPt: Float,
        safeBottomPt: Float,
        voiceT: Float,
        hasApprovalCard: Bool,
        approvalCardRectPt: CGRect? = nil,
        peekT: Float = 0.0,
        voiceColWidth: Float = 0.0
    ) {
        let alpha = smoothstep(0.14, 0.96, voiceT)
        guard alpha > 0.01 else { return }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let light = ctx.light
        let interactive = voiceT > 0.55

        let prevLayer = ctx.activeLayer
        ctx.activeLayer = .skyFront

        // 1. Whisper-quiet top chrome (zero enclosing bar or borders)
        let isCompactPhone = windowW < 680
        let topY = max(18, safeTopPt + (isCompactPhone ? 10 : 14))
        let leftX: Float = isCompactPhone ? 18 : 28

        // Top-right borderless controls: Captions toggle + Voice persona selector (+ Pulse & Stage on wide displays)
        var rightX = windowW - (isCompactPhone ? 18 : 28)
        let hitPadY: CGFloat = isCompactPhone ? -9 : 0

        let capLabel = state.voiceModeShowCaptions ? "Captions" : "Captions off"
        let capTextW = Float(atlas.measureWidth(text: capLabel, role: .medium, sizePt: 11.5))
        let capW = capTextW + 20
        let capRect = CGRect(x: CGFloat(rightX - capW), y: CGFloat(topY), width: CGFloat(capW), height: 26)
        let capFill = state.voiceModeShowCaptions ? pal.activePillFill : .zero
        if state.voiceModeShowCaptions {
            ctx.addSolidRect(
                x: Float(capRect.minX), y: Float(capRect.minY), w: capW, h: 26,
                radius: 13, fill: capFill, border: .zero, borderWidth: 0,
                opacity: 0.85 * alpha
            )
        }
        ctx.drawLine(
            capLabel,
            x: Float(capRect.minX) + 10,
            y: Float(capRect.minY) + 6,
            role: .medium,
            sizePt: 11.5,
            color: state.voiceModeShowCaptions ? pal.textPrimary : pal.textMuted,
            opacity: (state.voiceModeShowCaptions ? 0.90 : 0.74) * alpha
        )
        if interactive {
            ctx.hitRegions.append(HitRegion(rectPt: capRect.insetBy(dx: -2, dy: hitPadY), action: .voiceModeToggleCaptions, region: .voiceMode, semantics: .switchToggle(isOn: state.voiceModeShowCaptions)))
        }
        rightX -= (capW + 8)

        let personaLabel = state.voiceReplyPersona.displayName
        let personaTextW = Float(atlas.measureWidth(text: personaLabel, role: .medium, sizePt: 11.5))
        let personaW = personaTextW + 20
        let personaRect = CGRect(x: CGFloat(rightX - personaW), y: CGFloat(topY), width: CGFloat(personaW), height: 26)
        ctx.addSolidRect(
            x: Float(personaRect.minX), y: Float(personaRect.minY), w: personaW, h: 26,
            radius: 13, fill: pal.activePillFill, border: .zero, borderWidth: 0,
            opacity: 0.76 * alpha
        )
        ctx.drawLine(
            personaLabel,
            x: Float(personaRect.minX) + 10,
            y: Float(personaRect.minY) + 6,
            role: .medium,
            sizePt: 11.5,
            color: pal.textSecondary,
            opacity: 0.88 * alpha
        )
        if interactive {
            ctx.hitRegions.append(HitRegion(rectPt: personaRect.insetBy(dx: -2, dy: hitPadY), action: .voiceModeCyclePersona, accessibilityLabel: "Voice persona: \(personaLabel)", region: .voiceMode))
        }
        rightX -= (personaW + 8)

        // Quiet borderless "Pulse" chip beside the persona cycler (triggers spoken Ari Voice Pulse brief)
        let pulseLabel = "Pulse"
        let pulseTextW = Float(atlas.measureWidth(text: pulseLabel, role: .medium, sizePt: 11.5))
        let pulseW = pulseTextW + 20
        if !isCompactPhone || (rightX - pulseW - leftX >= 96) {
            let pulseRect = CGRect(x: CGFloat(rightX - pulseW), y: CGFloat(topY), width: CGFloat(pulseW), height: 26)
            ctx.addSolidRect(
                x: Float(pulseRect.minX), y: Float(pulseRect.minY), w: pulseW, h: 26,
                radius: 13, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                opacity: 0.76 * alpha
            )
            ctx.drawLine(
                pulseLabel,
                x: Float(pulseRect.minX) + 10,
                y: Float(pulseRect.minY) + 6,
                role: .medium,
                sizePt: 11.5,
                color: pal.textPrimary,
                opacity: 0.90 * alpha
            )
            if interactive {
                ctx.hitRegions.append(HitRegion(rectPt: pulseRect.insetBy(dx: -2, dy: hitPadY), action: .triggerVoicePulse, accessibilityLabel: "Voice Pulse brief", region: .voiceMode))
            }
            rightX -= (pulseW + 8)
        }

        // Quiet borderless "Stage" / "Stage · Peek" / "Hide stage" visual peek toggle (wide displays only)
        let hasPendingOffer = (state.pendingPeekOffer != nil)
        if !isCompactPhone && (state.hasPeekableCompanionSlot || hasPendingOffer) {
            let showPeekCue = hasPendingOffer && !state.voiceModePeekVisible
            let peekLabel = state.voiceModePeekVisible ? "Hide stage" : (showPeekCue ? "Stage · Peek" : "Stage")
            let peekTextW = Float(atlas.measureWidth(text: peekLabel, role: .medium, sizePt: 11.5))
            let dotPad: Float = showPeekCue ? 11 : 0
            let peekW = peekTextW + 20 + dotPad
            let peekRect = CGRect(x: CGFloat(rightX - peekW), y: CGFloat(topY), width: CGFloat(peekW), height: 26)
            if state.voiceModePeekVisible || showPeekCue {
                ctx.addSolidRect(
                    x: Float(peekRect.minX), y: Float(peekRect.minY), w: peekW, h: 26,
                    radius: 13, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                    opacity: (state.voiceModePeekVisible ? 0.85 : 0.78) * alpha
                )
            }
            if showPeekCue {
                let pulse = 0.45 + 0.55 * (0.5 + 0.5 * sin(Float(state.elapsedTime) * 4.5))
                ctx.addSolidRect(
                    x: Float(peekRect.minX) + 10,
                    y: Float(peekRect.minY) + 10,
                    w: 6, h: 6, radius: 3,
                    fill: pal.textPrimary, border: .zero, borderWidth: 0,
                    opacity: pulse * alpha
                )
            }
            ctx.drawLine(
                peekLabel,
                x: Float(peekRect.minX) + 10 + dotPad,
                y: Float(peekRect.minY) + 6,
                role: .medium,
                sizePt: 11.5,
                color: (state.voiceModePeekVisible || showPeekCue) ? pal.textPrimary : pal.textMuted,
                opacity: ((state.voiceModePeekVisible || showPeekCue) ? 0.92 : 0.78) * alpha
            )
            if interactive {
                ctx.hitRegions.append(HitRegion(rectPt: peekRect, action: .voiceModeTogglePeek, accessibilityLabel: peekLabel, region: .voiceMode, semantics: .switchToggle(isOn: state.voiceModePeekVisible)))
            }
            rightX -= (peekW + 8)
        }

        // Left-aligned session title bounded strictly by `rightX` so phone widths never collide
        let sessionTitle = state.activeSession?.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleText = (sessionTitle?.isEmpty == false) ? sessionTitle! : "Voice"
        let backendRaw = state.activeSession?.backend ?? "claude"
        let backendLabel = displayBackendName(backendRaw)
        let availLeftW = max(56, rightX - leftX - 8)
        let backendSuffix = "· \(backendLabel)"
        let backendW = Float(atlas.measureWidth(text: backendSuffix, role: .regular, sizePt: 12.0))
        let showBackend = !isCompactPhone || (availLeftW > backendW + 72)
        let titleBudget = showBackend ? max(40, availLeftW - backendW - 8) : availLeftW
        let clippedTitle = truncateText(titleText, maxWidth: titleBudget, role: .medium, sizePt: 12.5, atlas: atlas)
        ctx.drawLine(
            clippedTitle,
            x: leftX,
            y: topY + 5,
            role: .medium,
            sizePt: 12.5,
            color: pal.textSecondary,
            opacity: 0.86 * alpha
        )
        if showBackend {
            let titleW = Float(atlas.measureWidth(text: clippedTitle, role: .medium, sizePt: 12.5))
            ctx.drawLine(
                backendSuffix,
                x: leftX + titleW + 6,
                y: topY + 5.5,
                role: .regular,
                sizePt: 12.0,
                color: pal.textMuted,
                opacity: 0.72 * alpha
            )
        }

        // Whisper hairline separating left Voice Companion column from right live Stage Peek
        let effColW = (voiceColWidth > 0) ? voiceColWidth : min(440, max(300, windowW * 0.42))
        let stageW = mixFloat(windowW, effColW, peekT)
        if peekT > 0.04 {
            ctx.addSolidRect(
                x: effColW,
                y: topY + 34,
                w: 1.0,
                h: max(40, windowH - (topY + 34) - max(22, safeBottomPt + 18)),
                radius: 0,
                fill: pal.hairlineColor,
                border: .zero,
                borderWidth: 0,
                opacity: 0.45 * peekT * alpha
            )
        }

        // 2. Monumental Centered Living Glass Companion Orb (smoothly glides left when Stage Peek opens)
        let hasLiveDictation = state.voiceRecording && (
            !state.voiceLiveFinalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            !state.voiceLiveVolatileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
        let companionCandidate: VoiceModeCompanionTarget? =
            (!hasApprovalCard && !hasLiveDictation && peekT < 0.35)
                ? resolveCompanionTarget(state: state)
                : nil

        let dockY = windowH - 96 - safeBottomPt
        let usableTop = topY + 34
        let statusReserveH: Float = 28
        let approvalCeilY: Float = approvalCardRectPt.map { Float($0.minY) - 12 } ?? dockY
        let orbRegionBottom = hasApprovalCard ? min(dockY, approvalCeilY) : dockY
        let rawAvailableH = orbRegionBottom - usableTop
        let orbAvailableH = hasApprovalCard ? (rawAvailableH - statusReserveH) : rawAvailableH
        let hasRoomForOrb = !hasApprovalCard || orbAvailableH >= 52
        let clampedOrbH = max(44, orbAvailableH)
        let baseOrbSize: Float = hasApprovalCard
            ? min(184, max(44, min(stageW * 0.46, clampedOrbH * 0.86)))
            : (isCompactPhone
                ? min(224, max(152, min(stageW * 0.56, clampedOrbH * 0.44)))
                : min(244, max(148, min(stageW * (peekT > 0.2 ? 0.50 : 0.30), clampedOrbH * 0.44))))
        let entranceScale: Float = 0.86 + 0.14 * smoothstep(0.25, 1.0, voiceT)
        let effectiveAudio = state.effectiveAudioLevelForDisplayedOrb()
        // Subtle organic breath swell when speaking or listening live (kept calm during connecting/error/showcase beats)
        let activelyVoicing = !state.skyOrbAnimator.isShowcaseRunning && (
            state.hasLiveVoiceTranscript
                || state.isSpeakingReply
                || (state.voiceRecording && state.voiceCaptureActive && !state.voiceModeMuted && state.voiceModeErrorMessage == nil && state.livePhase != "working")
        )
        let audioSwell: Float = activelyVoicing ? (1.0 + min(0.055, effectiveAudio * 0.055)) : 1.0
        let tapRecoil: Float = max(0.88, min(1.10, 1.0 + Float(state.orbTapRecoilSpring.position) * 0.075))
        let orbSize = min(clampedOrbH * 0.90, baseOrbSize * entranceScale * audioSwell * tapRecoil)
        let orbCenterX = mixFloat(windowW * 0.5, effColW * 0.5, peekT)
        let orbCenterYFraction: Float = (companionCandidate != nil)
            ? 0.33
            : (state.voiceModeShowCaptions ? 0.39 : 0.48)
        let orbCenterY: Float = hasApprovalCard
            ? (usableTop + clampedOrbH * 0.50)
            : (usableTop + clampedOrbH * orbCenterYFraction)
        let orbX = orbCenterX - orbSize * 0.5
        let orbY = orbCenterY - orbSize * 0.5
        let orbRect = CGRect(x: CGFloat(orbX), y: CGFloat(orbY), width: CGFloat(orbSize), height: CGFloat(orbSize))

        let orbIntersectsApproval = approvalCardRectPt.map { orbRect.intersects($0.insetBy(dx: -4, dy: -4)) } ?? false

        // Strictly mutually exclusive orb handoff at voiceT == 0.25 (zero frames ever draw two orbs)
        let voiceOrbAlpha = (voiceT >= 0.25) ? smoothstep(0.25, 0.65, voiceT) : 0.0
        let drawVoiceOrb = (voiceT >= 0.25) && hasRoomForOrb && !orbIntersectsApproval
        if drawVoiceOrb {
            state.lastSkyOrbCenterPt = CGPoint(x: CGFloat(orbCenterX), y: CGFloat(orbCenterY))
            state.lastSkyOrbSizePt = orbSize

            // Soft ambient lift shadow beneath the crystal sphere
            let shadowOpacity = mixFloat(0.24, 0.12, light) * voiceOrbAlpha
            ctx.addShadowRect(
                x: orbX + orbSize * 0.08,
                y: orbY + orbSize * 0.14,
                w: orbSize * 0.84,
                h: orbSize * 0.84,
                radius: orbSize * 0.42,
                spread: 36,
                opacity: shadowOpacity
            )

            ctx.addLivingOrb(
                x: orbX,
                y: orbY,
                size: orbSize,
                time: Float(state.elapsedTime),
                params: state.skyOrbAnimator.params(audioLevel: effectiveAudio),
                opacity: voiceOrbAlpha
            )

            if interactive {
                ctx.hitRegions.append(HitRegion(rectPt: orbRect, action: .voiceModeOrbTap, region: .voiceMode))
            }
        }

        // 3. Calm sentence-case status whisper beneath the orb (suppressed when an approval card fills the viewport)
        let statusY: Float = hasApprovalCard
            ? (drawVoiceOrb ? (orbY + orbSize + 10) : (usableTop + 6))
            : (orbY + orbSize + 24)
        let hasRoomForStatus = !hasApprovalCard || (rawAvailableH >= 24 && (statusY + 18 <= orbRegionBottom))
        var statusExtraBottomH: Float = 0
        if hasRoomForStatus {
            let statusInfo = resolvedStatusLine(state: state)
            let maxStatusW = max(120, stageW - 56)
            let clippedStatus = truncateText(statusInfo.text, maxWidth: maxStatusW - 16, role: .medium, sizePt: 13.0, atlas: atlas)
            let statusW = Float(atlas.measureWidth(text: clippedStatus, role: .medium, sizePt: 13.0))
            let dotColor: SIMD4<Float>? = {
                if statusInfo.isAmber {
                    return SIMD4<Float>(0.98, 0.68, 0.24, 1.0)
                }
                if statusInfo.isError {
                    return mixColor(SIMD4<Float>(1.00, 0.52, 0.42, 1.0), SIMD4<Float>(0.84, 0.24, 0.18, 1.0), light)
                }
                if statusInfo.hasListeningDot {
                    return SIMD4<Float>(0.98, 0.44, 0.36, 1.0)
                }
                return nil
            }()
            let dotSpan: Float = (dotColor != nil) ? 13 : 0
            let totalStatusW = statusW + dotSpan
            let statusX = orbCenterX - totalStatusW * 0.5
            if let dotCol = dotColor {
                ctx.addSolidRect(
                    x: statusX,
                    y: statusY + 5.5,
                    w: 6,
                    h: 6,
                    radius: 3,
                    fill: dotCol,
                    border: .zero,
                    borderWidth: 0,
                    opacity: 0.92 * alpha
                )
            }
            let statusTextColor: SIMD4<Float> = {
                if statusInfo.isAmber { return pal.warnAmber }
                if statusInfo.isError {
                    return mixColor(SIMD4<Float>(1.00, 0.64, 0.54, 1.0), SIMD4<Float>(0.78, 0.22, 0.16, 1.0), light)
                }
                return pal.textMuted
            }()
            ctx.drawLine(
                clippedStatus,
                x: statusX + dotSpan,
                y: statusY,
                role: .medium,
                sizePt: 13.0,
                color: statusTextColor,
                opacity: (statusInfo.isAmber || statusInfo.isError ? 0.96 : 0.90) * alpha
            )
            ctx.addAXStaticText(
                id: "voice:status",
                region: .voiceMode,
                text: statusInfo.text,
                rectPt: CGRect(x: CGFloat(statusX), y: CGFloat(statusY), width: CGFloat(totalStatusW), height: 18),
                isHeading: false
            )

            // Quiet borderless "Open Settings" pill right below status when microphone permission is denied
            if statusInfo.showsOpenSettingsAction && !hasApprovalCard && (statusY + 54 <= dockY) {
                let settingsLabel = "Open Settings"
                let pillW = Float(atlas.measureWidth(text: settingsLabel, role: .medium, sizePt: 12.0)) + 24
                let pillH: Float = 26
                let pillX = orbCenterX - pillW * 0.5
                let pillY = statusY + 24
                let pillFill = mixColor(
                    SIMD4<Float>(1.0, 1.0, 1.0, 0.12),
                    SIMD4<Float>(0.07, 0.07, 0.08, 0.09),
                    light
                )
                ctx.addSolidRect(
                    x: pillX,
                    y: pillY,
                    w: pillW,
                    h: pillH,
                    radius: 13,
                    fill: pillFill,
                    border: .zero,
                    borderWidth: 0,
                    opacity: 0.95 * alpha
                )
                ctx.drawLine(
                    settingsLabel,
                    x: pillX + 12,
                    y: pillY + 6,
                    role: .medium,
                    sizePt: 12.0,
                    color: pal.textPrimary,
                    opacity: 0.94 * alpha
                )
                if interactive {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(pillX), y: CGFloat(pillY), width: CGFloat(pillW), height: CGFloat(pillH)),
                        action: .openMicrophoneSettings,
                        accessibilityLabel: "Open Settings",
                        region: .voiceMode
                    ))
                }
                statusExtraBottomH = 34
            }
        }

        // 4. Live Dictation, Subtle Editorial Captions & Floating Liquid Glass Companion Focus Card
        // Always show live user dictation while speaking (even if general Captions are toggled off) so the user
        // always gets immediate visual confirmation of what Superspace is hearing!
        let hasDirectOptions = (companionCandidate?.artifactId != nil && !(companionCandidate?.options.isEmpty ?? true))
        let directOptionCount = hasDirectOptions ? min(3, companionCandidate?.options.count ?? 0) : 0
        let companionCardH: Float = hasDirectOptions ? (96 + Float(directOptionCount) * 38 + 38) : 106
        let effectiveStatusBottomY = statusY + statusExtraBottomH
        let showCompanionCard = (companionCandidate != nil) && (dockY - effectiveStatusBottomY >= (companionCardH + 32))
        let captionTopY = effectiveStatusBottomY + 28
        let companionMinBottomGap: Float = 22
        let maxCaptionBottomY = showCompanionCard ? (dockY - companionCardH - companionMinBottomGap - 16) : (dockY - 20)
        var drawnCaptionBottomY: Float? = nil

        if (state.voiceModeShowCaptions || hasLiveDictation) && !hasApprovalCard {
            let captionMaxH = max(0, maxCaptionBottomY - captionTopY)
            if captionMaxH >= 48 {
                drawnCaptionBottomY = renderEditorialCaptions(
                    ctx: ctx,
                    state: state,
                    centerX: orbCenterX,
                    topY: captionTopY,
                    maxWidth: min(560, max(200, stageW - 64)),
                    maxHeight: captionMaxH,
                    alpha: alpha
                )
            }
        }

        // 4B. Calm, single-focus Apple Liquid Glass Companion Card (NEVER renders Allow; hidden during dictation/approvals)
        var visibleCardTarget: VoiceModeCompanionTarget? = nil
        if showCompanionCard, let target = companionCandidate {
            let cardAlpha = alpha * (1.0 - smoothstep(0.15, 0.35, peekT))
            if cardAlpha > 0.01 {
                if interactive && cardAlpha > 0.5 {
                    visibleCardTarget = target
                }
                let cardW = hasDirectOptions
                    ? min(540, max(240, stageW - 48))
                    : min(460, max(220, stageW - 56))
                let cardX = orbCenterX - cardW * 0.5
                let maxCardY = dockY - companionCardH - companionMinBottomGap
                let preferredCardY: Float = {
                    if let capBottom = drawnCaptionBottomY {
                        return min(maxCardY, max(effectiveStatusBottomY + 24, capBottom + 18))
                    }
                    let freeSpace = max(0, dockY - effectiveStatusBottomY - companionCardH - companionMinBottomGap)
                    return min(maxCardY, effectiveStatusBottomY + min(68, max(24, freeSpace * 0.34)))
                }()
                renderCompanionFocusCard(
                    ctx: ctx,
                    target: target,
                    x: cardX,
                    y: preferredCardY,
                    width: cardW,
                    height: companionCardH,
                    alpha: cardAlpha,
                    interactive: interactive
                )
            }
        }
        state.lastVoiceModeVisibleDecisionTarget = visibleCardTarget

        // 5. Iconic Minimal Bottom Dock: two sculptural 56×56pt circular controls (Mic/Mute + Close ×)
        let btnSize: Float = 56
        let btnGap: Float = 36
        let totalDockW = btnSize * 2 + btnGap
        let dockLeft = orbCenterX - totalDockW * 0.5

        // Left button: Mic / Mute / Interrupt
        let micRect = CGRect(x: CGFloat(dockLeft), y: CGFloat(dockY), width: CGFloat(btnSize), height: CGFloat(btnSize))
        let isHotMic = state.voiceRecording && state.voiceCaptureActive && !state.voiceModeMuted && state.voiceModeErrorMessage == nil
        let showCoralMic = state.hasLiveVoiceTranscript || (isHotMic && !state.isSpeakingReply && state.livePhase != "working" && state.livePhase != "starting")
        let micBg: SIMD4<Float>
        if showCoralMic {
            micBg = mixColor(
                SIMD4<Float>(0.96, 0.34, 0.28, 0.26),
                SIMD4<Float>(0.96, 0.28, 0.24, 0.15),
                light
            )
        } else if state.isSpeakingReply {
            micBg = mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.13),
                SIMD4<Float>(1.0, 1.0, 1.0, 0.92),
                light
            )
        } else if state.voiceModeMuted {
            micBg = mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.08),
                SIMD4<Float>(1.0, 1.0, 1.0, 0.86),
                light
            )
        } else {
            micBg = mixColor(
                SIMD4<Float>(1.0, 1.0, 1.0, 0.11),
                SIMD4<Float>(1.0, 1.0, 1.0, 0.92),
                light
            )
        }

        ctx.addShadowRect(
            x: Float(micRect.minX) + 5, y: Float(micRect.minY) + 7,
            w: btnSize - 10, h: btnSize - 10,
            radius: (btnSize - 10) * 0.5, spread: 16,
            opacity: mixFloat(0.24, 0.08, light) * alpha
        )
        ctx.addSolidRect(
            x: Float(micRect.minX), y: Float(micRect.minY), w: btnSize, h: btnSize,
            radius: btnSize * 0.5, fill: micBg, border: .zero, borderWidth: 0,
            opacity: alpha
        )

        let micGlyphCol: SIMD4<Float> = showCoralMic
            ? mixColor(SIMD4<Float>(1.00, 0.58, 0.50, 1.0), SIMD4<Float>(0.84, 0.20, 0.16, 1.0), light)
            : (state.voiceModeMuted ? pal.textMuted : pal.textPrimary)

        if showCoralMic || state.isSpeakingReply {
            drawAcousticBars(
                ctx: ctx,
                centerX: Float(micRect.midX),
                centerY: Float(micRect.midY),
                level: effectiveAudio,
                time: Float(state.elapsedTime),
                color: micGlyphCol,
                opacity: 0.95 * alpha
            )
        } else {
            drawMicrophoneGlyph(
                ctx: ctx,
                centerX: Float(micRect.midX),
                centerY: Float(micRect.midY),
                muted: state.voiceModeMuted,
                color: micGlyphCol,
                opacity: (state.voiceModeMuted ? 0.62 : 0.90) * alpha
            )
        }

        if interactive {
            ctx.hitRegions.append(HitRegion(rectPt: micRect, action: .voiceModeToggleMute, region: .voiceMode, semantics: .switchToggle(isOn: !state.voiceModeMuted)))
        }

        // Right button: Close (`×`)
        let closeRect = CGRect(x: CGFloat(dockLeft + btnSize + btnGap), y: CGFloat(dockY), width: CGFloat(btnSize), height: CGFloat(btnSize))
        let closeBg = mixColor(
            SIMD4<Float>(1.0, 1.0, 1.0, 0.09),
            SIMD4<Float>(1.0, 1.0, 1.0, 0.90),
            light
        )
        ctx.addShadowRect(
            x: Float(closeRect.minX) + 5, y: Float(closeRect.minY) + 7,
            w: btnSize - 10, h: btnSize - 10,
            radius: (btnSize - 10) * 0.5, spread: 16,
            opacity: mixFloat(0.24, 0.08, light) * alpha
        )
        ctx.addSolidRect(
            x: Float(closeRect.minX), y: Float(closeRect.minY), w: btnSize, h: btnSize,
            radius: btnSize * 0.5, fill: closeBg, border: .zero, borderWidth: 0,
            opacity: alpha
        )
        let closeGlyph = "×"
        let closeW = Float(atlas.measureWidth(text: closeGlyph, role: .regular, sizePt: 22))
        ctx.drawLine(
            closeGlyph,
            x: Float(closeRect.midX) - closeW * 0.5,
            y: Float(closeRect.midY) - 13.5,
            role: .regular,
            sizePt: 22,
            color: pal.textPrimary,
            opacity: 0.86 * alpha
        )
        if interactive {
            ctx.hitRegions.append(HitRegion(rectPt: closeRect, action: .exitVoiceMode, region: .voiceMode))
        }

        ctx.activeLayer = prevLayer
    }

    // MARK: - Floating Liquid Glass Companion Focus Card

    private static func renderCompanionFocusCard(
        ctx: RenderContext,
        target: VoiceModeCompanionTarget,
        x: Float,
        y: Float,
        width: Float,
        height: Float,
        alpha: Float,
        interactive: Bool
    ) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let light = ctx.light
        let scale = ctx.scale
        let cardClip = SIMD4<Float>(x * scale, y * scale, width * scale, height * scale)

        // Subtle ambient lift shadow underneath the Liquid Glass card
        ctx.addShadowRect(
            x: x + 8,
            y: y + 12,
            w: max(12, width - 16),
            h: max(12, height - 10),
            radius: 18,
            spread: 24,
            opacity: mixFloat(0.28, 0.11, light) * alpha
        )

        // Apple Liquid Glass elevated card (`mode == 1`, zero border on card shell & interior controls)
        ctx.addSkyGlassRect(
            x: x,
            y: y,
            w: width,
            h: height,
            radius: 18,
            fill: pal.glassFill,
            border: .zero,
            borderWidth: 0,
            opacity: alpha,
            glassStrength: 1.0
        )

        let padX: Float = 16
        let innerW = max(60, width - padX * 2)

        // Row 1: semantic dot + sentence-case tag (`Open decision` / `Ready to review`) + right-aligned muted projectName
        let row1Y = y + 12
        let dotColor: SIMD4<Float> = target.isReadyTone ? pal.goodGreen : pal.textSecondary
        ctx.addSolidRect(
            x: x + padX,
            y: row1Y + 4.0,
            w: 6,
            h: 6,
            radius: 3,
            fill: dotColor,
            border: .zero,
            borderWidth: 0,
            opacity: 0.92 * alpha,
            clipPx: cardClip
        )
        let projText = target.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let projW: Float = projText.isEmpty ? 0 : Float(atlas.measureWidth(text: projText, role: .regular, sizePt: 11.2))
        let tagMaxW = CGFloat(max(40, innerW - 14 - (projW > 0 ? (projW + 10) : 0)))
        let fittedTag = atlas.truncateSingleLine(text: target.kindTag, role: .medium, sizePt: 11.2, maxWidthPt: tagMaxW)
        ctx.drawLine(
            fittedTag,
            x: x + padX + 12,
            y: row1Y,
            role: .medium,
            sizePt: 11.2,
            color: pal.skyTextMuted,
            opacity: 0.90 * alpha,
            clipPx: cardClip
        )
        if !projText.isEmpty {
            let fittedProj = atlas.truncateSingleLine(text: projText, role: .regular, sizePt: 11.2, maxWidthPt: CGFloat(max(40, innerW * 0.42)))
            let actualProjW = Float(atlas.measureWidth(text: fittedProj, role: .regular, sizePt: 11.2))
            ctx.drawLine(
                fittedProj,
                x: x + width - padX - actualProjW,
                y: row1Y,
                role: .regular,
                sizePt: 11.2,
                color: pal.skyTextMuted,
                opacity: 0.76 * alpha,
                clipPx: cardClip
            )
        }

        // Row 2: concise 1-line title (`13.5pt .semibold`)
        let fittedTitle = atlas.truncateSingleLine(
            text: target.title.isEmpty ? "Update" : target.title,
            role: .semibold,
            sizePt: 13.5,
            maxWidthPt: CGFloat(innerW)
        )
        ctx.drawLine(
            fittedTitle,
            x: x + padX,
            y: y + 30,
            role: .semibold,
            sizePt: 13.5,
            color: pal.skyTextPrimary,
            opacity: 0.96 * alpha,
            clipPx: cardClip
        )
        ctx.addAXStaticText(
            id: "voice:card-title:\(target.id)",
            region: .voiceMode,
            text: target.title.isEmpty ? "Update" : target.title,
            rectPt: CGRect(x: CGFloat(x + padX), y: CGFloat(y + 28), width: CGFloat(innerW), height: 20),
            isHeading: true
        )

        // Row 3: concise 1–2 line summary (`11.8pt .regular`, muted — never clips mid-sentence)
        let summaryText = target.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDirectOptions = (target.artifactId != nil && target.artifactRevision != nil && !target.options.isEmpty)
        var cursorY: Float = y + 49.5
        if !summaryText.isEmpty {
            let sumLines = atlas.wrapLines(
                text: summaryText,
                role: .regular,
                sizePt: 11.8,
                maxWidthPt: CGFloat(innerW),
                maxLines: hasDirectOptions ? 2 : 1
            )
            for ln in sumLines {
                ctx.drawLine(
                    ln,
                    x: x + padX,
                    y: cursorY,
                    role: .regular,
                    sizePt: 11.8,
                    color: pal.skyTextMuted,
                    opacity: 0.90 * alpha,
                    clipPx: cardClip
                )
                cursorY += 16.5
            }
        }

        // Row 4 (optional): Stacked full-width decision options (zero truncation, 1-click or voice selectable)
        var nextBtnY = max(y + 71, cursorY + 8)
        if hasDirectOptions, let artId = target.artifactId, let artRev = target.artifactRevision {
            let optH: Float = 32
            let gap: Float = 6
            let recText = "Recommended"
            let recW = Float(atlas.measureWidth(text: recText, role: .medium, sizePt: 10.6))
            for (idx, opt) in target.options.prefix(3).enumerated() {
                let oy = nextBtnY
                let rowRect = CGRect(x: CGFloat(x + padX), y: CGFloat(oy), width: CGFloat(innerW), height: CGFloat(optH))
                let rowFill: SIMD4<Float>
                let inkColor: SIMD4<Float>
                if opt.recommended {
                    rowFill = mixColor(
                        SIMD4<Float>(1.0, 1.0, 1.0, 0.94),
                        SIMD4<Float>(0.08, 0.085, 0.095, 0.94),
                        light
                    )
                    inkColor = mixColor(
                        SIMD4<Float>(0.05, 0.055, 0.065, 1.0),
                        SIMD4<Float>(0.98, 0.985, 0.995, 1.0),
                        light
                    )
                } else {
                    rowFill = mixColor(
                        SIMD4<Float>(1.0, 1.0, 1.0, 0.085),
                        SIMD4<Float>(0.07, 0.07, 0.08, 0.072),
                        light
                    )
                    inkColor = pal.skyTextPrimary
                }
                ctx.addSolidRect(
                    x: x + padX, y: oy, w: innerW, h: optH,
                    radius: 9, fill: rowFill,
                    border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: cardClip
                )
                let numbered = "\(idx + 1). \(opt.label)"
                let availLabelW = innerW - 24 - (opt.recommended ? (recW + 12) : 0)
                let fittedOpt = atlas.truncateSingleLine(
                    text: numbered,
                    role: opt.recommended ? .semibold : .medium,
                    sizePt: 12.2,
                    maxWidthPt: CGFloat(max(40, availLabelW))
                )
                ctx.drawLine(
                    fittedOpt,
                    x: x + padX + 12,
                    y: oy + (optH - 14.5) * 0.5,
                    role: opt.recommended ? .semibold : .medium,
                    sizePt: 12.2,
                    color: inkColor,
                    opacity: alpha * (opt.recommended ? 0.98 : 0.92),
                    clipPx: cardClip
                )
                if opt.recommended {
                    ctx.drawLine(
                        recText,
                        x: x + padX + innerW - 12 - recW,
                        y: oy + (optH - 12.6) * 0.5,
                        role: .medium,
                        sizePt: 10.6,
                        color: inkColor,
                        opacity: alpha * 0.72,
                        clipPx: cardClip
                    )
                }
                if interactive {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: rowRect,
                        action: .submitDecisionChoice(artifactId: artId, optionId: opt.id, expectedRevision: artRev),
                        accessibilityLabel: "Choose option \(idx + 1): \(opt.label)",
                        region: .voiceMode
                    ))
                }
                nextBtnY += optH + gap
            }
            nextBtnY += 4
        }

        // Row 5 (or 4): 100% borderless quiet interior pills (`Open`, optional `Snooze 15m`, optional `Next`) — NEVER `Allow`!
        let btnY = nextBtnY
        let btnH: Float = 25
        var bx = x + padX
        var actions: [(label: String, tone: ButtonTone, action: HitAction, a11y: String)] = [
            (
                label: "Open",
                tone: .neutral,
                action: .voiceModeOpenFlowItem(sessionId: target.sessionId, itemId: target.id),
                a11y: "Open \(target.title)"
            )
        ]
        if target.isActionableFlowItem {
            actions.append((
                label: "Snooze 15m",
                tone: .neutral,
                action: .snoozeFlowItem(itemId: target.id, revision: target.revision ?? "1", durationMs: 900_000),
                a11y: "Snooze 15m"
            ))
        }
        if target.canCycleNext {
            actions.append((
                label: "Next",
                tone: .subtle,
                action: .voiceModeNextFlowItem,
                a11y: "Next open decision"
            ))
        }

        for item in actions {
            let bw = Float(atlas.measureWidth(text: item.label, role: .medium, sizePt: 12.0)) + 20
            if bx + bw > x + width - padX { break }
            let rect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: item.label,
                x: bx,
                y: btnY,
                w: bw,
                h: btnH,
                tone: item.tone,
                clipPx: cardClip
            )
            if interactive {
                ctx.hitRegions.append(HitRegion(rectPt: rect, action: item.action, accessibilityLabel: item.a11y, region: .voiceMode))
            }
            bx += bw + 8
        }
    }

    // MARK: - Editorial Captions

    @discardableResult
    private static func renderEditorialCaptions(
        ctx: RenderContext,
        state: WorkspaceState,
        centerX: Float,
        topY: Float,
        maxWidth: Float,
        maxHeight: Float,
        alpha: Float
    ) -> Float? {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let sizePt: CGFloat = 15.5
        let lineH: Float = 23.0
        let maxLines = max(1, min(4, Int(floor(maxHeight / lineH))))

        let liveFinal = state.voiceLiveFinalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let liveVolatile = state.voiceLiveVolatileText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Priority 1: Live spoken user dictation while listening (distinct bright finalized text + softer volatile tail)
        if state.voiceRecording && (!liveFinal.isEmpty || !liveVolatile.isEmpty) {
            let combined: String
            if !liveFinal.isEmpty && !liveVolatile.isEmpty {
                combined = liveFinal + " " + liveVolatile
            } else {
                combined = liveFinal.isEmpty ? liveVolatile : liveFinal
            }
            let dictSizePt: CGFloat = 16.0
            let dictLineH: Float = 24.0
            let lines = wrapCaptionLines(combined, maxWidth: maxWidth, role: .medium, sizePt: dictSizePt, atlas: atlas)
            let visible = Array(lines.suffix(maxLines))
            let finalCharCount = liveFinal.count
            // Compute character offset where the visible slice starts so finalized vs volatile spans style accurately
            var charsBeforeVisible = 0
            let skippedLines = max(0, lines.count - visible.count)
            for sIdx in 0..<skippedLines {
                charsBeforeVisible += lines[sIdx].count + 1
            }
            var runningChars = charsBeforeVisible
            for (idx, line) in visible.enumerated() {
                let lw = Float(atlas.measureWidth(text: line, role: .medium, sizePt: dictSizePt))
                let fade: Float = (lines.count > maxLines && idx == 0) ? 0.55 : 1.0
                let lineStartX = centerX - lw * 0.5
                let lineY = topY + Float(idx) * dictLineH

                if finalCharCount <= runningChars {
                    // Pure volatile (in-progress) words
                    ctx.drawLine(
                        line,
                        x: lineStartX,
                        y: lineY,
                        role: .regular,
                        sizePt: dictSizePt,
                        color: pal.textSecondary,
                        opacity: 0.84 * fade * alpha
                    )
                } else if finalCharCount >= runningChars + line.count {
                    // Pure confirmed words
                    ctx.drawLine(
                        line,
                        x: lineStartX,
                        y: lineY,
                        role: .medium,
                        sizePt: dictSizePt,
                        color: pal.textPrimary,
                        opacity: 0.96 * fade * alpha
                    )
                } else {
                    // Split line: bright confirmed prefix + softer live volatile suffix
                    let splitOffset = max(0, min(line.count, finalCharCount - runningChars))
                    let splitIdx = line.index(line.startIndex, offsetBy: splitOffset)
                    let confirmedPart = String(line[..<splitIdx])
                    let volatilePart = String(line[splitIdx...])
                    let confirmedW = Float(atlas.measureWidth(text: confirmedPart, role: .medium, sizePt: dictSizePt))
                    if !confirmedPart.isEmpty {
                        ctx.drawLine(
                            confirmedPart,
                            x: lineStartX,
                            y: lineY,
                            role: .medium,
                            sizePt: dictSizePt,
                            color: pal.textPrimary,
                            opacity: 0.96 * fade * alpha
                        )
                    }
                    if !volatilePart.isEmpty {
                        ctx.drawLine(
                            volatilePart,
                            x: lineStartX + confirmedW,
                            y: lineY,
                            role: .regular,
                            sizePt: dictSizePt,
                            color: pal.textSecondary,
                            opacity: 0.80 * fade * alpha
                        )
                    }
                }
                // Subtle pulsing coral dictation caret on the final visible line
                if idx == visible.count - 1 {
                    let pulse = 0.45 + 0.55 * (0.5 + 0.5 * sin(Float(state.elapsedTime) * 6.5))
                    ctx.addSolidRect(
                        x: lineStartX + lw + 5,
                        y: lineY + 4,
                        w: 2.0,
                        h: 15.0,
                        radius: 1.0,
                        fill: SIMD4<Float>(0.98, 0.44, 0.36, 1.0),
                        border: .zero,
                        borderWidth: 0,
                        opacity: pulse * alpha
                    )
                }
                runningChars += line.count + 1
            }
            return visible.isEmpty ? nil : (topY + Float(visible.count) * dictLineH)
        }

        // Priority 2: Active spoken brief, pending voice prompt, or latest current-turn caption
        // (NEVER fall back past a newer user turn to display an old assistant reply while thinking!)
        enum CaptionKind {
            case spoken(String)
            case assistant(String)
            case userPrompt(String)
        }
        let resolvedCaption: CaptionKind?
        if state.isSpeakingReply,
           let spoken = state.voiceModeLastSpokenText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !spoken.isEmpty {
            resolvedCaption = .spoken(spoken)
        } else if let pendingPrompt = state.voiceModePendingPromptCaption?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !pendingPrompt.isEmpty {
            resolvedCaption = .userPrompt(pendingPrompt)
        } else if let turnCaption = latestTurnCaption(in: state.entries) {
            switch turnCaption {
            case .assistant(let text):
                resolvedCaption = .assistant(text)
            case .userPrompt(let text):
                resolvedCaption = .userPrompt(text)
            }
        } else if let spoken = state.voiceModeLastSpokenText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !spoken.isEmpty {
            resolvedCaption = .spoken(spoken)
        } else {
            resolvedCaption = nil
        }

        guard let resolved = resolvedCaption else { return nil }
        let text: String
        let baseOpacity: Float
        let col: SIMD4<Float>
        switch resolved {
        case .spoken(let s):
            text = s
            baseOpacity = state.isSpeakingReply ? 0.90 : 0.66
            col = state.isSpeakingReply ? pal.textPrimary : pal.textSecondary
        case .assistant(let s):
            text = s
            let isFresh = state.isSpeakingReply || state.livePhase == "working"
            baseOpacity = isFresh ? 0.90 : 0.66
            col = isFresh ? pal.textPrimary : pal.textSecondary
        case .userPrompt(let s):
            // Calmly echo back what the user just asked while Ari thinks — never confusingly showing an old reply
            text = "“\(s)”"
            baseOpacity = 0.64
            col = pal.textMuted
        }

        guard !text.isEmpty else { return nil }
        let lines = wrapCaptionLines(text, maxWidth: maxWidth, role: .regular, sizePt: sizePt, atlas: atlas)
        let visible = Array(lines.suffix(maxLines))
        for (idx, line) in visible.enumerated() {
            let lw = Float(atlas.measureWidth(text: line, role: .regular, sizePt: sizePt))
            let fade: Float = (lines.count > maxLines && idx == 0) ? 0.52 : 1.0
            ctx.drawLine(
                line,
                x: centerX - lw * 0.5,
                y: topY + Float(idx) * lineH,
                role: .regular,
                sizePt: sizePt,
                color: col,
                opacity: baseOpacity * fade * alpha
            )
        }
        return visible.isEmpty ? nil : (topY + Float(visible.count) * lineH)
    }

    // MARK: - Pure-Metal Vector Glyphs

    /// Computes the 3 acoustic bar heights for a given perceptual audio level `[0, 1]` and time.
    /// When `level <= 0.015`, returns calm flat static dot-bars (~2.6–3.0pt) with ZERO fake sine-wave motion.
    public static func acousticBarHeights(
        level: Float,
        time: Float,
        barWidth: Float = 2.6,
        maxBarHeight: Float = 18.0
    ) -> [Float] {
        let clamped = max(0.0, min(1.0, level))
        let flatH = max(barWidth, min(3.0, maxBarHeight * 0.17))
        if clamped <= 0.015 {
            return [flatH, flatH, flatH]
        }
        let active = min(1.0, (clamped - 0.015) / 0.985)
        let p0 = 0.5 + 0.5 * sin(time * 7.2)
        let p1 = 0.5 + 0.5 * sin(time * 8.6 + 1.4)
        let p2 = 0.5 + 0.5 * sin(time * 6.8 + 2.7)
        let minActiveH = max(flatH, maxBarHeight * 0.24)
        let h0 = minActiveH + (maxBarHeight * 0.68 - minActiveH) * active * (0.55 + 0.45 * p0)
        let h1 = minActiveH + (maxBarHeight - minActiveH) * active * (0.58 + 0.42 * p1)
        let h2 = minActiveH + (maxBarHeight * 0.68 - minActiveH) * active * (0.55 + 0.45 * p2)
        return [h0, h1, h2]
    }

    /// Draws 3 minimalist rounded acoustic bars (shared aesthetic for Voice Mode button & active mic).
    public static func drawAcousticBars(
        ctx: RenderContext,
        centerX: Float,
        centerY: Float,
        level: Float,
        time: Float,
        color: SIMD4<Float>,
        opacity: Float,
        barWidth: Float = 2.6,
        barSpacing: Float = 5.6,
        maxBarHeight: Float = 18.0
    ) {
        let heights = acousticBarHeights(
            level: level,
            time: time,
            barWidth: barWidth,
            maxBarHeight: maxBarHeight
        )
        let r = barWidth * 0.5
        for i in 0..<3 {
            let h = heights[i]
            let bx = centerX + Float(i - 1) * barSpacing - barWidth * 0.5
            let by = centerY - h * 0.5
            ctx.addSolidRect(
                x: bx, y: by, w: barWidth, h: h,
                radius: r, fill: color, border: .zero, borderWidth: 0,
                opacity: opacity
            )
        }
    }

    /// Draws a clean pure-Metal microphone silhouette (capsule + base stem, plus subtle mute bar when muted).
    private static func drawMicrophoneGlyph(
        ctx: RenderContext,
        centerX: Float,
        centerY: Float,
        muted: Bool,
        color: SIMD4<Float>,
        opacity: Float
    ) {
        // Capsule head
        let capW: Float = 7.5
        let capH: Float = 12.5
        ctx.addSolidRect(
            x: centerX - capW * 0.5,
            y: centerY - 9.0,
            w: capW,
            h: capH,
            radius: capW * 0.5,
            fill: color,
            border: .zero,
            borderWidth: 0,
            opacity: muted ? opacity * 0.55 : opacity
        )
        // Cradle horizontal bar + stem + foot
        ctx.addSolidRect(
            x: centerX - 6.5,
            y: centerY + 4.5,
            w: 13.0,
            h: 1.8,
            radius: 0.9,
            fill: color,
            border: .zero,
            borderWidth: 0,
            opacity: opacity * 0.85
        )
        ctx.addSolidRect(
            x: centerX - 0.9,
            y: centerY + 5.5,
            w: 1.8,
            h: 4.5,
            radius: 0.9,
            fill: color,
            border: .zero,
            borderWidth: 0,
            opacity: opacity * 0.85
        )
        ctx.addSolidRect(
            x: centerX - 4.0,
            y: centerY + 9.2,
            w: 8.0,
            h: 1.8,
            radius: 0.9,
            fill: color,
            border: .zero,
            borderWidth: 0,
            opacity: opacity * 0.85
        )
        if muted {
            // Smooth overlapping diagonal mute slash
            let steps = 22
            for i in 0..<steps {
                let t = Float(i) / Float(steps - 1)
                let sx = (centerX - 8.5) + t * 17.0
                let sy = (centerY - 8.5) + t * 17.0
                ctx.addSolidRect(
                    x: sx - 1.0, y: sy - 1.0, w: 2.0, h: 2.0,
                    radius: 1.0, fill: color, border: .zero, borderWidth: 0,
                    opacity: opacity
                )
            }
        }
    }

    // MARK: - Helpers

    public struct StatusLine: Equatable, Sendable {
        public let text: String
        public let hasListeningDot: Bool
        public let isAmber: Bool
        public let isError: Bool
        public let showsOpenSettingsAction: Bool

        public init(
            text: String,
            hasListeningDot: Bool = false,
            isAmber: Bool = false,
            isError: Bool = false,
            showsOpenSettingsAction: Bool = false
        ) {
            self.text = text
            self.hasListeningDot = hasListeningDot
            self.isAmber = isAmber
            self.isError = isError
            self.showsOpenSettingsAction = showsOpenSettingsAction
        }
    }

    /// Resolves the honest Voice Mode status line:
    /// - Never claims red `● Listening` until `voiceCaptureActive == true` (real mic frames flowing) or live dictation arrived.
    /// - Surfaces setup progress (`Connecting…`, `Preparing on-device voice model…`) and persistent errors directly.
    public static func resolvedStatusLine(state: WorkspaceState) -> StatusLine {
        if !state.pendingRequests.isEmpty || state.livePendingCount > 0 {
            return StatusLine(text: "Needs your input", isAmber: true)
        }
        if state.hasLiveVoiceTranscript {
            return StatusLine(text: "Listening · Tap orb to send", hasListeningDot: true)
        }
        if let beatLabel = state.skyOrbAnimator.activeBeatLabel, !beatLabel.isEmpty {
            return StatusLine(text: beatLabel)
        }
        // Persistent capture errors (including Microphone permission denied) take precedence over
        // speaking/working hints so `Open Settings` is never hidden and we never tell the user "Talk to interrupt" without a mic!
        if let errorMsg = state.voiceModeErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
           !errorMsg.isEmpty {
            return StatusLine(
                text: errorMsg,
                isError: true,
                showsOpenSettingsAction: state.voiceModeNeedsMicPermission
            )
        }
        let canSpeakToInterrupt = !state.voiceModeMuted && state.voiceCaptureActive
        let interruptHint = canSpeakToInterrupt ? "Talk to interrupt" : "Tap orb to interrupt"
        if state.isSpeakingReply {
            return StatusLine(
                text: canSpeakToInterrupt ? "Speaking · Just talk to interrupt" : "Speaking · Tap orb to interrupt"
            )
        }
        if state.livePhase == "working" || state.livePhase == "starting" {
            if let tool = state.liveActiveTools.last {
                let label = humanizeToolName(tool.name)
                return StatusLine(text: "\(label) · \(interruptHint)")
            }
            if let firstActive = state.activeToolNames.last {
                return StatusLine(text: "\(humanizeToolName(firstActive)) · \(interruptHint)")
            }
            return StatusLine(text: "Thinking… · \(interruptHint)")
        }
        if state.voiceModeMuted {
            return StatusLine(text: "Muted · Tap mic to talk")
        }
        let setupNote = state.voiceModeSetupStatus?.trimmingCharacters(in: .whitespacesAndNewlines)
        if state.voiceRecording {
            if !state.voiceCaptureActive {
                let connectingText = (setupNote?.isEmpty == false) ? setupNote! : "Connecting…"
                return StatusLine(text: connectingText, hasListeningDot: false)
            }
            if let note = setupNote, !note.isEmpty {
                return StatusLine(text: "Listening · \(note)", hasListeningDot: true)
            }
            return StatusLine(text: "Listening", hasListeningDot: true)
        }
        if let note = setupNote, !note.isEmpty {
            return StatusLine(text: note)
        }
        return StatusLine(text: "Ready · Tap orb or mic")
    }

    private static func humanizeToolName(_ raw: String) -> String {
        let clean = raw
            .replacingOccurrences(of: "mcp__superspace__", with: "")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "Working…" }
        return clean.prefix(1).uppercased() + clean.dropFirst() + "…"
    }

    private static func displayBackendName(_ raw: String) -> String {
        switch raw.lowercased() {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity", "gemini": return "Gemini"
        default: return raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }

    /// Strips hidden voice-context tags, fenced code blocks, inline `[orb:...]` cues & markdown punctuation.
    public static func sanitizeCaptionText(_ raw: String) -> String {
        var s = LivingOrbSpeechCueParser.stripInlineTags(SuperspaceClient.stripVoiceContextTag(raw))
        // Remove fenced code blocks completely
        if let re = try? NSRegularExpression(pattern: #"```[\s\S]*?```"#, options: []) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: " ")
        }
        // Strip markdown links `[label](url)` -> `label`
        if let re = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^\)]+\)"#, options: []) {
            s = re.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "$1")
        }
        // Strip heading/emphasis/code markers
        for token in ["**", "__", "`", "### ", "## ", "# "] {
            s = s.replacingOccurrences(of: token, with: "")
        }
        let collapsed = s
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed
    }

    public enum TurnCaption: Equatable, Sendable {
        case assistant(String)
        case userPrompt(String)
    }

    /// Walks entries from newest to oldest, stopping at the first non-empty assistant OR user entry
    /// so an older assistant reply is NEVER displayed after the user has spoken a new prompt.
    public static func latestTurnCaption(in entries: [ChatEntry]) -> TurnCaption? {
        for entry in entries.reversed() {
            if entry.kind == "assistant" {
                let cleaned = sanitizeCaptionText(entry.text)
                if !cleaned.isEmpty {
                    return .assistant(cleaned)
                }
            } else if entry.kind == "user" {
                let cleaned = sanitizeCaptionText(entry.text)
                if !cleaned.isEmpty {
                    return .userPrompt(cleaned)
                }
            }
        }
        return nil
    }

    private static func wrapCaptionLines(
        _ text: String,
        maxWidth: Float,
        role: FontRole,
        sizePt: CGFloat,
        atlas: CoreTextAtlas
    ) -> [String] {
        let words = text.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        var lines: [String] = []
        var current = ""
        for word in words {
            let candidate = current.isEmpty ? word : (current + " " + word)
            let w = Float(atlas.measureWidth(text: candidate, role: role, sizePt: sizePt))
            if w <= maxWidth || current.isEmpty {
                current = candidate
            } else {
                lines.append(current)
                current = word
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines
    }

    private static func truncateText(
        _ text: String,
        maxWidth: Float,
        role: FontRole,
        sizePt: CGFloat,
        atlas: CoreTextAtlas
    ) -> String {
        if Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt)) <= maxWidth {
            return text
        }
        var s = text
        while s.count > 1 && Float(atlas.measureWidth(text: s + "…", role: role, sizePt: sizePt)) > maxWidth {
            s.removeLast()
        }
        return s + "…"
    }
}
