import Foundation
import CoreGraphics
import simd

/// Stateless Sky Overlay view rendering:
/// - Wallet Turn Deck (`.skyBack` + `.skyFront`)
/// - Calm Top-Right Workspace Chrome (`Changes   Terminal   |   ● <host>   (👤)`)
/// - Web Detected-Port Pills & Shader Sub-Mode Pills
/// - Fullscreen Exit Pill & `⌘F` Search Bar
/// - Morphing Sky Capsule + Mic Toggle Pill + Volumetric Pearl Sky Orb (with live `orbState == 3` voice amplitude!)
/// - 120Hz Telemetry HUD
public enum SkyOverlayView {
    /// Returns a clean short host label (stripping `.tail*.ts.net` / `.local` suffixes without hardcoding any hostname).
    private static func shortHostDisplayName(from url: URL) -> String {
        let raw = url.host ?? "localhost"
        if (raw.hasSuffix(".ts.net") || raw.hasSuffix(".local")),
           let firstDot = raw.firstIndex(of: ".") {
            let head = String(raw[..<firstDot])
            if !head.isEmpty { return head }
        }
        return raw
    }

    /// Computes wrapped multi-row chip layout for pending attachments above the Sky Capsule so EVERY
    /// staged attachment remains visible and removable even above the compact 320pt floating desktop bar.
    public struct PendingAttachmentChipPlacement {
        public let attachment: PendingAttachment
        public let row: Int
        public let offsetX: Float
        public let width: Float
    }

    public static func layoutPendingAttachmentChips(
        attachments: [PendingAttachment],
        capsuleWidthPt: Float,
        atlas: CoreTextAtlas
    ) -> (placements: [PendingAttachmentChipPlacement], rowCount: Int, totalHeightPt: Float) {
        guard !attachments.isEmpty else { return ([], 0, 0) }
        let usableW = max(64.0, capsuleWidthPt - 8.0)
        let closeBtnW: Float = 18
        var placements: [PendingAttachmentChipPlacement] = []
        placements.reserveCapacity(attachments.count)
        var row = 0
        var relX: Float = 0

        for att in attachments {
            let thumbW: Float = att.isImage ? 20 : 14
            let truncName = atlas.truncateSingleLine(
                text: att.name,
                role: .medium,
                sizePt: 10.8,
                maxWidthPt: 116
            )
            let nameW = Float(atlas.measureWidth(text: truncName, role: .medium, sizePt: 10.8))
            let rawChipW = 6 + thumbW + 6 + nameW + 6 + closeBtnW + 4
            let chipW = min(rawChipW, usableW)
            if relX > 0 && relX + chipW > usableW {
                row += 1
                relX = 0
            }
            placements.append(PendingAttachmentChipPlacement(
                attachment: att,
                row: row,
                offsetX: relX,
                width: chipW
            ))
            relX += chipW + 6
        }

        let rowCount = row + 1
        let chipH: Float = 28
        let rowGap: Float = 6
        let totalHeightPt = Float(rowCount) * chipH + Float(max(0, rowCount - 1)) * rowGap + 8
        return (placements, rowCount, totalHeightPt)
    }

    /// Whisper-quiet 1-line status caption surfaced inside the expanded Ambient Floating Sky pill when idle.
    public static func ambientStatusCaption(for state: WorkspaceState) -> (text: String, isNeedsYou: Bool) {
        let needsYou = state.flowNeedsYouCount
        if needsYou > 0 {
            return ("\(needsYou) needs you · Flow", true)
        }
        let workingCount: Int = {
            if let snap = state.effectiveFlowSnapshot {
                return snap.workingCount
            }
            let sessionWorking = state.sessions.filter { $0.status == "working" }.count
            if state.livePhase == "working" || state.livePhase == "starting" {
                return max(1, sessionWorking)
            }
            return sessionWorking
        }()
        if workingCount > 0 {
            return ("\(workingCount) working", false)
        }
        return ("\(state.voiceReplyPersona.displayName) ready", false)
    }

    /// Pure hover micro-whisper for the Sky Capsule Companion Orb derived strictly from trusted
    /// host-owned runtime counts (never untrusted agent titles or arbitrary prompt text) and the
    /// actual click action available in the current layout mode.
    public static func orbHoverWhisper(
        state: WorkspaceState,
        actionHint: String = "Quick actions"
    ) -> (text: String, isNeedsYou: Bool) {
        let needsYouCount = state.flowNeedsYouCount
        if needsYouCount > 0 {
            return ("\(needsYouCount) needs you · \(actionHint)", true)
        }
        let openDecisionCount = state.effectiveFlowSnapshot?.openDecisionCount ?? 0
        if openDecisionCount > 0 {
            return ("\(openDecisionCount) open \(openDecisionCount == 1 ? "decision" : "decisions") · \(actionHint)", false)
        }
        let workingCount: Int = {
            if let snap = state.effectiveFlowSnapshot {
                return snap.workingCount
            }
            let sessionWorking = state.sessions.filter { $0.status == "working" }.count
            if state.livePhase == "working" || state.livePhase == "starting" {
                return max(1, sessionWorking)
            }
            return sessionWorking
        }()
        if workingCount > 0 {
            return ("\(workingCount) \(workingCount == 1 ? "agent" : "agents") working · \(actionHint)", false)
        }
        return ("All clear · \(actionHint)", false)
    }
    /// Tail-fits `text` to `maxWidthPt` so the newest spoken words remain visible inside the composer capsule.
    private static func tailFitText(
        _ text: String,
        role: FontRole,
        sizePt: CGFloat,
        maxWidthPt: Float,
        atlas: CoreTextAtlas
    ) -> String {
        guard !text.isEmpty, maxWidthPt > 8 else { return "" }
        let fullW = Float(atlas.measureWidth(text: text, role: role, sizePt: sizePt))
        if fullW <= maxWidthPt { return text }

        let chars = Array(text)
        var lo = 0
        var hi = chars.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let candidate = String(chars[mid...])
            let w = Float(atlas.measureWidth(text: candidate, role: role, sizePt: sizePt))
            if w <= maxWidthPt {
                hi = mid
            } else {
                lo = mid + 1
            }
        }
        guard lo < chars.count else { return "" }

        // Prefer starting on a clean word boundary if it doesn't discard too much of the visible tail.
        if lo > 0 && chars[lo - 1] != " " {
            if let nextSpace = chars[lo...].firstIndex(of: " ") {
                let wordStart = nextSpace + 1
                let remainingAfterSnap = chars.count - wordStart
                let rawRemaining = chars.count - lo
                if remainingAfterSnap > 0 && remainingAfterSnap * 10 >= rawRemaining * 5 {
                    lo = wordStart
                }
            }
        }

        while lo < chars.count && chars[lo] == " " {
            lo += 1
        }
        guard lo < chars.count else { return "" }
        return String(chars[lo...])
    }

    @discardableResult
    public static func renderTurnDeck(
        ctx: RenderContext,
        state: WorkspaceState,
        capsuleRect: CGRect,
        approvalTopY: Float,
        expClamped: Float,
        windowW: Float = 0,
        windowH: Float = 0,
        safeTopPt: Float = 0,
        isAmbientSky: Bool = false
    ) -> CGRect? {
        let cardsReveal = smoothstep(0.24, 0.84, expClamped) * Float(clamp01(state.skyCardsSpring.position))
        guard cardsReveal > 0.01 && state.pendingRequests.isEmpty else { return nil }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let light = ctx.light

        let turns = state.skyTurnCards()
        guard let frontTurn = turns.last else { return nil }
        let backTurn = turns.count > 1 ? turns[turns.count - 2] : nil

        let cardW: Float = (isAmbientSky && windowW > 0)
            ? min(380, max(Float(capsuleRect.width), min(360, windowW - 32)))
            : Float(capsuleRect.width)
        let rawCardX = Float(capsuleRect.midX) - cardW * 0.5
        let cardX: Float = (windowW > 0)
            ? max(16, min(max(16, windowW - cardW - 16), rawCardX))
            : Float(capsuleRect.minX)

        let replyMaxW = CGFloat(max(80, cardW - 46))
        let maxFrontLines: Int = {
            guard isAmbientSky && windowH > 0 else { return 12 }
            // Reserve space for the floating capsule, optional back card, and safe top margin
            let usableH = max(140, windowH * 0.52 - 92)
            return max(6, min(16, Int(floor(usableH / 18.5))))
        }()
        let frontReplyLines = atlas.wrapLines(
            text: frontTurn.reply,
            role: .regular,
            sizePt: 13.0,
            maxWidthPt: replyMaxW,
            maxLines: maxFrontLines,
            ellipsisOnTruncate: true
        )
        let hasTools = !frontTurn.tools.isEmpty
        let frontH: Float = 36 + (hasTools ? 28 : 0) + Float(max(1, frontReplyLines.count)) * 18.5 + 14

        // Pre-compute back turn card geometry so total stack height (including fanned back card)
        // governs above vs. below placement and keeps both cards strictly onscreen!
        let fanT = Float(clamp01(state.deckFanSpring.position))
        let backReplyLines: [String] = backTurn.map {
            atlas.wrapLines(
                text: $0.reply,
                role: .regular,
                sizePt: 12.5,
                maxWidthPt: replyMaxW,
                maxLines: 6,
                ellipsisOnTruncate: true
            )
        } ?? []
        let backFullH: Float = 34 + Float(max(1, backReplyLines.count)) * 17.5 + 12
        let backH: Float = mixFloat(42, backFullH, fanT)
        let backAboveSpan: Float = (backTurn != nil) ? mixFloat(28, backH + 10, fanT) : 0
        let backBelowExtraH: Float = (backTurn != nil) ? mixFloat(28, backH + 10, fanT) : 0

        let morphLift = (1.0 - cardsReveal) * 28.0
        let preferredAboveY = approvalTopY - 10 - frontH + morphLift
        let minTopY = max(16, safeTopPt + 16)
        let totalStackAboveTopY = preferredAboveY - backAboveSpan
        let flipBelowCapsule = isAmbientSky && windowH > 0 && totalStackAboveTopY < minTopY
        let frontY: Float
        if flipBelowCapsule {
            let maxFrontY = max(minTopY, windowH - 16 - frontH - backBelowExtraH)
            frontY = min(maxFrontY, max(minTopY, Float(capsuleRect.maxY) + 10 - morphLift))
        } else if isAmbientSky && windowH > 0 {
            frontY = max(minTopY + backAboveSpan, preferredAboveY)
        } else {
            frontY = preferredAboveY
        }

        var boundsRect = CGRect(x: CGFloat(cardX), y: CGFloat(frontY), width: CGFloat(cardW), height: CGFloat(frontH))

        // Layer `.skyBack`: Peeking / Fanned Back Turn Card
        if let back = backTurn {
            ctx.activeLayer = .skyBack
            let backScale = mixFloat(0.945, 1.0, fanT)
            let backW = cardW * backScale
            let backX = cardX + (cardW - backW) * 0.5
            let rawBackY: Float = flipBelowCapsule
                ? (frontY + frontH + mixFloat(28 - backH, 10, fanT))
                : (frontY - mixFloat(28, backH + 10, fanT))
            let backY: Float = (isAmbientSky && windowH > 0)
                ? max(minTopY, min(max(minTopY, windowH - 16 - backH), rawBackY))
                : rawBackY
            let backOpacity = cardsReveal * mixFloat(0.88, 1.0, fanT)
            let backClip = SIMD4<Float>(backX * scale, backY * scale, backW * scale, backH * scale)

            ctx.addShadowRect(
                x: backX, y: backY, w: backW, h: backH,
                radius: 18, spread: 24,
                opacity: backOpacity * mixFloat(0.26, 0.14, light),
                offsetY: 7,
                hollow: true
            )
            ctx.addSkyGlassRect(
                x: backX, y: backY, w: backW, h: backH, radius: 18,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
                opacity: backOpacity, glassStrength: 1.0
            )

            let backPrompt = atlas.truncateSingleLine(text: back.prompt, role: .medium, sizePt: 12, maxWidthPt: CGFloat(max(40, backW - 56)))
            ctx.drawLine(
                "⌃  \(backPrompt)",
                x: backX + 16, y: backY + 10,
                role: .medium, sizePt: 12, color: pal.skyTextMuted,
                opacity: backOpacity, clipPx: backClip
            )

            if fanT > 0.25 {
                var by = backY + 32
                for line in backReplyLines {
                    ctx.drawLine(line, x: backX + 30, y: by, role: .regular, sizePt: 12.5, color: pal.skyTextPrimary, opacity: backOpacity * smoothstep(0.25, 0.8, fanT), clipPx: backClip)
                    by += 17.5
                }
            }

            let backRect = CGRect(x: CGFloat(backX), y: CGFloat(backY), width: CGFloat(backW), height: CGFloat(max(26, backH)))
            boundsRect = boundsRect.union(backRect)

            if cardsReveal > 0.6 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: backRect,
                    action: .toggleDeckFan,
                    region: .composer,
                    semantics: .disclosure(expanded: state.skyDeckFanned)
                ))
            }
        }

        // Layer `.skyFront`: Borderless Feathered Atmospheric Smoke Halo + Active Front Sky Turn Card
        ctx.activeLayer = .skyFront
        let frontClip = SIMD4<Float>(cardX * scale, frontY * scale, cardW * scale, frontH * scale)
        if isAmbientSky {
            ctx.addShadowRect(
                x: cardX + 4, y: frontY + 8, w: max(12, cardW - 8), h: max(12, frontH - 4),
                radius: 18, spread: 24,
                opacity: cardsReveal * mixFloat(0.28, 0.14, light)
            )
        } else if expClamped > 0.05 {
            // Strictly gated to Fullscreen Sky (`expClamped > 0.05`; `cardsReveal` activates above 0.24):
            // soft atmospheric smoke blur blooming seamlessly behind the floating Sky stack over live content.
            let deckSmokeAlpha = cardsReveal * smoothstep(0.05, 0.72, expClamped) * 0.95
            if deckSmokeAlpha > 0.01 {
                ctx.addSmokeHalo(
                    x: cardX - 6, y: frontY - 4, w: cardW + 12, h: frontH + Float(capsuleRect.height) + 18,
                    radius: 26, feather: 46,
                    fill: pal.glassFill, opacity: deckSmokeAlpha, smokeIntensity: 0.92
                )
            }
        }
        ctx.addSkyGlassRect(
            x: cardX, y: frontY, w: cardW, h: frontH, radius: 18,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: cardsReveal, glassStrength: 1.0
        )

        var headerRightReserve: Float = 16
        if isAmbientSky {
            let microBg = mixColor(SIMD4<Float>(1, 1, 1, 0.09), SIMD4<Float>(0.07, 0.07, 0.08, 0.07), light)
            let dismissW: Float = 22
            let dismissH: Float = 20
            let dismissX = cardX + cardW - 12 - dismissW
            let dismissY = frontY + 9
            ctx.addSolidRect(
                x: dismissX, y: dismissY, w: dismissW, h: dismissH,
                radius: 10, fill: microBg, border: .zero, borderWidth: 0,
                opacity: 0.92 * cardsReveal, clipPx: frontClip
            )
            ctx.drawLine(
                "×",
                x: dismissX + 6.5, y: dismissY + 2.5,
                role: .medium, sizePt: 12.5, color: pal.skyTextMuted,
                opacity: 0.92 * cardsReveal, clipPx: frontClip
            )
            if cardsReveal > 0.6 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(dismissX), y: CGFloat(dismissY), width: CGFloat(dismissW), height: CGFloat(dismissH)),
                    action: .dismissAmbientDialogue,
                    accessibilityLabel: "Dismiss dialogue",
                    region: .composer
                ))
            }

            let spaceLbl = "Space"
            let spaceW = Float(atlas.measureWidth(text: spaceLbl, role: .medium, sizePt: 10.5)) + 14
            let spaceX = dismissX - 6 - spaceW
            ctx.addSolidRect(
                x: spaceX, y: dismissY, w: spaceW, h: dismissH,
                radius: 10, fill: microBg, border: .zero, borderWidth: 0,
                opacity: 0.92 * cardsReveal, clipPx: frontClip
            )
            ctx.drawLine(
                spaceLbl,
                x: spaceX + 7, y: dismissY + 3.5,
                role: .medium, sizePt: 10.5, color: pal.skyTextPrimary,
                opacity: 0.92 * cardsReveal, clipPx: frontClip
            )
            if cardsReveal > 0.6 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(spaceX), y: CGFloat(dismissY), width: CGFloat(spaceW), height: CGFloat(dismissH)),
                    action: .toggleSpaceSummon,
                    accessibilityLabel: "Open Space",
                    region: .composer
                ))
            }
            headerRightReserve = (cardX + cardW - spaceX) + 10
        }

        let statusMarkCol: SIMD4<Float> = state.livePendingCount > 0
            ? pal.warnAmber
            : (frontTurn.streaming ? pal.accentBlue : pal.skyTextMuted)
        ctx.addSolidRect(
            x: cardX + 16, y: frontY + 15, w: 8, h: 8,
            radius: 2.5, fill: statusMarkCol, opacity: cardsReveal
        )
        let promptLine = atlas.truncateSingleLine(
            text: frontTurn.prompt,
            role: .medium,
            sizePt: 12.5,
            maxWidthPt: CGFloat(max(40, cardW - 32 - headerRightReserve))
        )
        ctx.drawLine(
            promptLine,
            x: cardX + 32, y: frontY + 11,
            role: .medium, sizePt: 12.5, color: pal.skyTextMuted,
            opacity: cardsReveal, clipPx: frontClip
        )

        var cy = frontY + 35
        if hasTools {
            var tx = cardX + 32
            for tool in frontTurn.tools.prefix(4) {
                let displayTool = Self.displayLabelForDeckTool(tool)
                let tw = Float(atlas.measureWidth(text: displayTool, role: .monoMedium, sizePt: 10.5)) + 20
                if tx + tw > cardX + cardW - 14 { break }
                let pillBg = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.07, 0.07, 0.08, 0.055), light)
                ctx.addSolidRect(x: tx, y: cy, w: tw, h: 20, radius: 10, fill: pillBg, border: .zero, borderWidth: 0, opacity: cardsReveal)
                ctx.addSolidRect(x: tx + 7, y: cy + 7.5, w: 5, h: 5, radius: 2.5, fill: pal.goodGreen, opacity: cardsReveal)
                ctx.drawLine(displayTool, x: tx + 15, y: cy + 3.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: cardsReveal * 0.9, clipPx: frontClip)
                tx += tw + 6
            }
            cy += 28
        }

        for line in frontReplyLines {
            ctx.drawLine(line, x: cardX + 32, y: cy, role: .regular, sizePt: 13.0, color: pal.skyTextPrimary, opacity: cardsReveal, clipPx: frontClip)
            cy += 18.5
        }
        return boundsRect
    }

    private static func displayLabelForDeckTool(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "desktop_observe": return "Observed screen"
        case "desktop_act": return "Desktop action"
        case "desktop_point": return "Located target"
        case "desktop_targets": return "Checked apps"
        case "desktop_request_grant": return "Access request"
        default: return raw
        }
    }

    public struct ComposerRenderOutput {
        public let inputRectPt: CGRect
        public let caretRectPt: CGRect
        public let desiredHeightPt: CGFloat
        public let clampedScrollY: Float
        public let layout: TextEditorLayout?
        public let findBarRectPt: CGRect?

        public init(
            inputRectPt: CGRect,
            caretRectPt: CGRect,
            desiredHeightPt: CGFloat,
            clampedScrollY: Float,
            layout: TextEditorLayout?,
            findBarRectPt: CGRect? = nil
        ) {
            self.inputRectPt = inputRectPt
            self.caretRectPt = caretRectPt
            self.desiredHeightPt = desiredHeightPt
            self.clampedScrollY = clampedScrollY
            self.layout = layout
            self.findBarRectPt = findBarRectPt
        }
    }

    @discardableResult
    public static func renderTopChromeAndCapsule(
        ctx: RenderContext,
        state: WorkspaceState,
        slots: [CompanionSlotKind],
        fsIdx: Int,
        webSlotRectPt: CGRect?,
        webSlotOpacity: Float,
        shaderSlotRectPt: CGRect?,
        shaderSlotOpacity: Float,
        appWindowSlotRectPt: CGRect? = nil,
        appWindowSlotOpacity: Float = 0,
        webProvider: WebTextureProvider,
        chatRect: CGRect,
        capsuleRect: CGRect,
        windowW: Float,
        expClamped: Float,
        splitChatAlpha: Float,
        workspaceAlpha: Float = 1.0,
        ambientBlend: Float = 0.0,
        ambientPillExpand: Float = 1.0,
        topInset: Float = 0.0,
        useNativeOverlayComposer: Bool,
        imageCache: ChatImageTextureCache? = nil,
        isCommandPaletteOpen: Bool = false,
        hideCapsule: Bool = false
    ) -> ComposerRenderOutput {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let selection = ctx.selection
        let scale = ctx.scale
        let light = ctx.light

        ctx.activeLayer = .skyTop

        // 5A. Flush Next-Gen Atmospheric Glass Top Ribbon (hidden in Ambient Floating Sky)
        // Zero Waybar capsule, zero wireframe border, zero nested grey lozenges, zero ASCII pipes.
        // At rest: pure uninterrupted canvas with an almost-imperceptible whisper breath line.
        // On top-edge hover: a borderless Dual-Kawase atmospheric glass mist blooms flush from y = 0,
        // flanking the MacBook Pro notch natively with airy SF Pro typography & luminous micro-light indicators.
        let menuReveal = Float(clamp01(state.menuBarRevealSpring.position))
        // On compact phone (`windowW < 680`), the dedicated calm compact header bar owns top navigation.
        if workspaceAlpha > 0.05 && windowW >= 680 {
            let hasNotchBand = (state.safeArea.top >= 24 && state.safeArea.topCutoutRectPt.width > 20)
            let ribbonH: Float = hasNotchBand ? max(32, state.safeArea.top) : 36

            // Pure uninterrupted top edge at rest (zero grey handle bar); surface only a tiny warm-amber
            // status speck quietly at top-center when disconnected or waiting on an approval.
            let cueAlpha = (1.0 - smoothstep(0.0, 0.45, menuReveal)) * workspaceAlpha
            if cueAlpha > 0.01 && ((!state.connected && !state.demoMode) || state.livePendingCount > 0) {
                let speckSize: Float = 4.5
                let speckX = (windowW - speckSize) * 0.5
                let speckY: Float = hasNotchBand ? (state.safeArea.top + 2.0) : 6.0
                ctx.addSolidRect(
                    x: speckX, y: speckY, w: speckSize, h: speckSize,
                    radius: speckSize * 0.5, fill: pal.warnAmber, opacity: cueAlpha * 0.88
                )
            }

            // Flush Borderless Atmospheric Glass Ribbon (`0.00 ms` GPU cost when tucked at `menuReveal <= 0.01`)
            if menuReveal > 0.01 {
                let easeAlpha = smoothstep(0.04, 0.86, menuReveal) * workspaceAlpha
                let contentSlideY: Float = (1.0 - menuReveal) * -8.0
                let canHit = (menuReveal > 0.45 && workspaceAlpha > 0.3)

                // Full-bleed edge-to-edge feathered Dual-Kawase smoked glass mist flush with y = 0 (zero outline!)
                ctx.addSmokeHalo(
                    x: -24, y: -24, w: windowW + 48, h: ribbonH + 22,
                    radius: 0, feather: 26,
                    fill: pal.glassFill, opacity: easeAlpha * 0.90, smokeIntensity: 0.78
                )

                // Ultra-subtle optical shimmer at top edge only (barely perceptible airiness, never a box stroke)
                let topGlint = mixColor(SIMD4<Float>(1, 1, 1, 0.06), SIMD4<Float>(1, 1, 1, 0.32), light)
                ctx.addSolidRect(
                    x: 0, y: 0, w: windowW, h: 0.5,
                    radius: 0, fill: topGlint, opacity: easeAlpha
                )

                let rowMidY: Float = ribbonH * 0.5 + contentSlideY
                let textY: Float = rowMidY - 7.5
                let hitH: Float = ribbonH
                let activeTextCol = pal.skyTextPrimary
                let quietTextCol = pal.skyTextMuted
                let lightBarCol = mixColor(SIMD4<Float>(1, 1, 1, 0.72), SIMD4<Float>(0.07, 0.07, 0.08, 0.58), light)

                let leftStartX: Float = (state.presentationMode == .osPlane) ? 20 : 84
                let notchMinX: Float = hasNotchBand ? Float(state.safeArea.topCutoutRectPt.minX) - 20 : windowW
                let notchMaxX: Float = hasNotchBand ? Float(state.safeArea.topCutoutRectPt.maxX) + 20 : 0

                // --- Right Cluster (right-to-left: Clock   TelemetryIcon   Settings   [Pair]   ● host   Terminal   Changes) ---
                var rx: Float = windowW - 20

                // 1. Calm macOS-inspired Live Clock (`Fri 17:15`)
                let clockStr = state.menuBarClockText.isEmpty
                    ? WorkspaceState.formatMenuBarClock()
                    : state.menuBarClockText
                let clockW = Float(atlas.measureWidth(text: clockStr, role: .medium, sizePt: 12.0))
                rx -= clockW
                ctx.drawLine(
                    clockStr,
                    x: rx, y: textY,
                    role: .medium, sizePt: 12.0,
                    color: activeTextCol, opacity: easeAlpha * 0.92
                )

                // 2. Single minimal 3-bar Performance / Telemetry icon (toggles compact top-right HUD popover)
                rx -= 20
                let hudIconW: Float = 12
                if rx - hudIconW > notchMaxX {
                    rx -= hudIconW
                    let hudActive = state.showHud
                    let hudCol = hudActive ? activeTextCol : quietTextCol
                    let hudAlpha = easeAlpha * (hudActive ? 0.96 : 0.56)
                    let baseLineY = rowMidY + 5.0
                    let barHeights: [Float] = [5.0, 10.0, 7.0]
                    for (i, bh) in barHeights.enumerated() {
                        let bx = rx + Float(i) * 4.5
                        ctx.addSolidRect(
                            x: bx, y: baseLineY - bh, w: 2.0, h: bh,
                            radius: 1.0, fill: hudCol, opacity: hudAlpha
                        )
                    }
                    if hudActive {
                        let barW: Float = 10
                        ctx.addSolidRect(
                            x: rx + (hudIconW - barW) * 0.5, y: rowMidY + 9.0, w: barW, h: 1.5,
                            radius: 0.75, fill: lightBarCol, opacity: easeAlpha
                        )
                    }
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(rx - 8), y: 0, width: CGFloat(hudIconW + 16), height: CGFloat(hitH)),
                            action: .executePaletteItem(.toggleHud),
                            accessibilityLabel: "Toggle Telemetry HUD",
                            controlKey: "topbar:hud",
                            region: .topBar,
                            semantics: .switchToggle(isOn: hudActive)
                        ))
                    }
                }

                // 3. Calm borderless `Settings` label (bright + delicate light-bar underline when open)
                rx -= 20
                let isSettingsOpen = state.companionSlots.contains(.settings)
                let settingsLabel = "Settings"
                let settingsRole: FontRole = isSettingsOpen ? .medium : .regular
                let settingsW = Float(atlas.measureWidth(text: settingsLabel, role: settingsRole, sizePt: 12.0))
                if rx - settingsW > notchMaxX {
                    rx -= settingsW
                    ctx.drawLine(
                        settingsLabel,
                        x: rx, y: textY,
                        role: settingsRole, sizePt: 12.0,
                        color: isSettingsOpen ? activeTextCol : quietTextCol,
                        opacity: easeAlpha * (isSettingsOpen ? 0.96 : 0.62)
                    )
                    if isSettingsOpen {
                        let barW: Float = 12
                        ctx.addSolidRect(
                            x: rx + (settingsW - barW) * 0.5, y: rowMidY + 9.0, w: barW, h: 1.5,
                            radius: 0.75, fill: lightBarCol, opacity: easeAlpha
                        )
                    }
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(rx - 8), y: 0, width: CGFloat(settingsW + 16), height: CGFloat(hitH)),
                            action: .toggleSettings,
                            accessibilityLabel: "Settings",
                            region: .topBar,
                            semantics: .switchToggle(isOn: isSettingsOpen)
                        ))
                    }
                }

                // 3B. Optional understated monochrome whisper pill when a verified update is available or staged
                let updatePillSpec: (label: String, action: HitAction, axLabel: String, key: String, ready: Bool)? = {
                    switch state.updateStatus {
                    case .available(let manifest):
                        let safeVer = atlas.truncateSingleLine(text: manifest.version, role: .medium, sizePt: 11.2, maxWidthPt: 64)
                        return ("Update v\(safeVer)", .downloadAvailableUpdate, "Download Update v\(manifest.version)", "topbar:update-available", false)
                    case .readyToInstall(let manifest, _):
                        return ("Restart to update", .installReadyUpdate, "Restart to Update to v\(manifest.version)", "topbar:update-ready", true)
                    default:
                        return nil
                    }
                }()
                if let spec = updatePillSpec {
                    rx -= 16
                    let pillPadX: Float = 9.5
                    let pillH: Float = 21.0
                    let pillTextW = Float(atlas.measureWidth(text: spec.label, role: .medium, sizePt: 11.2))
                    let pillW = pillTextW + pillPadX * 2
                    if rx - pillW > notchMaxX {
                        rx -= pillW
                        let pillY = rowMidY - pillH * 0.5
                        let pillFill = spec.ready
                            ? mixColor(SIMD4<Float>(1, 1, 1, 0.90), SIMD4<Float>(0.08, 0.08, 0.09, 0.90), light)
                            : mixColor(SIMD4<Float>(1, 1, 1, 0.11), SIMD4<Float>(0.07, 0.07, 0.08, 0.085), light)
                        let pillInk = spec.ready
                            ? mixColor(SIMD4<Float>(0.05, 0.05, 0.06, 1.0), SIMD4<Float>(0.98, 0.98, 0.99, 1.0), light)
                            : activeTextCol
                        ctx.addSolidRect(
                            x: rx, y: pillY, w: pillW, h: pillH,
                            radius: pillH * 0.5, fill: pillFill,
                            border: .zero, borderWidth: 0,
                            opacity: easeAlpha
                        )
                        ctx.drawLine(
                            spec.label,
                            x: rx + pillPadX, y: pillY + 3.8,
                            role: .medium, sizePt: 11.2,
                            color: pillInk, opacity: easeAlpha * 0.96
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(rx - 4), y: 0, width: CGFloat(pillW + 8), height: CGFloat(hitH)),
                                action: spec.action,
                                accessibilityLabel: spec.axLabel,
                                controlKey: spec.key,
                                region: .topBar
                            ))
                        }
                    }
                }

                // 4. Optional quiet amber `Pair` action (zero stroked box — only when pairing is needed)
                let showPairAction = state.needsPairing || (!state.connected && !state.demoMode)
                if showPairAction {
                    rx -= 20
                    let pairLabel = "Pair"
                    let pairW = Float(atlas.measureWidth(text: pairLabel, role: .medium, sizePt: 12.0))
                    if rx - pairW > notchMaxX {
                        rx -= pairW
                        let pairCol = mixColor(pal.warnAmber, SIMD4<Float>(0.68, 0.38, 0.04, 1.0), light)
                        ctx.drawLine(
                            pairLabel,
                            x: rx, y: textY,
                            role: .medium, sizePt: 12.0,
                            color: pairCol, opacity: easeAlpha * 0.96
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(rx - 8), y: 0, width: CGFloat(pairW + 16), height: CGFloat(hitH)),
                                action: .promptPairing,
                                accessibilityLabel: "Pair Host",
                                controlKey: "topbar:pair",
                                region: .topBar
                            ))
                        }
                    }
                }

                // 5. Quiet Host Presence (tiny 4.5pt status speck + muted host name)
                rx -= 20
                let rawShortHost = shortHostDisplayName(from: state.hostURL)
                let hostText = atlas.truncateSingleLine(text: rawShortHost, role: .regular, sizePt: 12.0, maxWidthPt: 140)
                let hostTextW = Float(atlas.measureWidth(text: hostText, role: .regular, sizePt: 12.0))
                let dotSize: Float = 4.5
                let dotGap: Float = 7
                let hostGroupW = dotSize + dotGap + hostTextW
                if rx - hostGroupW > notchMaxX {
                    rx -= hostGroupW
                    let hostDotCol = state.connected ? pal.goodGreen : pal.warnAmber
                    ctx.addSolidRect(
                        x: rx, y: rowMidY - dotSize * 0.5, w: dotSize, h: dotSize,
                        radius: dotSize * 0.5, fill: hostDotCol, opacity: easeAlpha * 0.88
                    )
                    ctx.drawLine(
                        hostText,
                        x: rx + dotSize + dotGap, y: textY,
                        role: .regular, sizePt: 12.0,
                        color: quietTextCol, opacity: easeAlpha * 0.58
                    )
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(rx - 6), y: 0, width: CGFloat(hostGroupW + 12), height: CGFloat(hitH)),
                            action: .promptPairing,
                            accessibilityLabel: "Host: \(rawShortHost) (\(state.connected ? "Connected" : "Offline"))",
                            controlKey: "topbar:host",
                            region: .topBar
                        ))
                    }
                }

                // 6. Calm surface toggles (`Flow` / `Changes` / `Terminal` / `App`) on the right — pure typography + micro-light underline
                let rightSurfaces: [CompanionSlotKind] = [.appWindow, .terminal, .diffs, .flow]
                rx -= 4
                for kind in rightSurfaces {
                    let isActive = slots.contains(kind)
                    let role: FontRole = isActive ? .medium : .regular
                    let label: String = {
                        if kind == .appWindow, let captured = state.capturedAppWindow, !captured.appName.isEmpty {
                            return atlas.truncateSingleLine(text: captured.appName, role: role, sizePt: 12.0, maxWidthPt: 88)
                        }
                        return kind.shortLabel
                    }()
                    let showFlowDot = (kind == .flow && state.flowNeedsYouCount > 0)
                    let dotExtraW: Float = showFlowDot ? 10.0 : 0.0
                    let w = Float(atlas.measureWidth(text: label, role: role, sizePt: 12.0))
                    let totalW = w + dotExtraW
                    if rx - 20 - totalW <= notchMaxX { break }
                    rx -= (20 + totalW)
                    var labelX = rx
                    if showFlowDot {
                        ctx.addSolidRect(
                            x: rx, y: rowMidY - 2.5, w: 5.0, h: 5.0,
                            radius: 2.5, fill: pal.warnAmber, opacity: easeAlpha * 0.94
                        )
                        labelX += dotExtraW
                    }
                    ctx.drawLine(
                        label,
                        x: labelX, y: textY,
                        role: role, sizePt: 12.0,
                        color: isActive ? activeTextCol : quietTextCol,
                        opacity: easeAlpha * (isActive ? 0.96 : mixFloat(0.56, 0.76, light))
                    )
                    if isActive {
                        let barW: Float = 10
                        ctx.addSolidRect(
                            x: labelX + (w - barW) * 0.5, y: rowMidY + 9.0, w: barW, h: 1.5,
                            radius: 0.75, fill: lightBarCol, opacity: easeAlpha
                        )
                    }
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(rx - 8), y: 0, width: CGFloat(totalW + 16), height: CGFloat(hitH)),
                            action: .toggleSlot(kind),
                            accessibilityLabel: kind.label,
                            region: .topBar,
                            semantics: .switchToggle(isOn: isActive)
                        ))
                    }
                }

                let leftMaxX = hasNotchBand ? notchMinX : (rx - 28)

                // --- Left Cluster: Pure minimal context (no fake macOS app menu!) ---
                var lx: Float = leftStartX
                if expClamped > 0.35 {
                    let splitLabel = "← Split"
                    let splitW = Float(atlas.measureWidth(text: splitLabel, role: .medium, sizePt: 12.0))
                    if lx + splitW < leftMaxX {
                        ctx.drawLine(
                            splitLabel,
                            x: lx, y: textY,
                            role: .medium, sizePt: 12.0,
                            color: activeTextCol, opacity: easeAlpha * 0.94
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(lx - 8), y: 0, width: CGFloat(splitW + 16), height: CGFloat(hitH)),
                                action: .toggleFullscreen,
                                accessibilityLabel: "Exit Fullscreen",
                                region: .topBar
                            ))
                        }
                        lx += splitW + 22
                    }
                } else {
                    // Calm active workspace/project context (clicking opens `⌘K` Command Palette)
                    let rawProject: String = {
                        if let p = state.activeSession?.projectName, !p.isEmpty { return p }
                        if let cwd = state.activeSessionCwd, !cwd.isEmpty { return (cwd as NSString).lastPathComponent }
                        return ""
                    }()
                    if !rawProject.isEmpty && lx + 40 < leftMaxX {
                        let hasActivePulse = (state.livePendingCount > 0 || !state.pendingRequests.isEmpty || state.livePhase == "working")
                        if hasActivePulse {
                            let speckCol: SIMD4<Float> = (state.livePendingCount > 0 || !state.pendingRequests.isEmpty)
                                ? pal.warnAmber
                                : activeTextCol
                            ctx.addSolidRect(
                                x: lx, y: rowMidY - 2.0, w: 4.0, h: 4.0,
                                radius: 2.0, fill: speckCol, opacity: easeAlpha * 0.88
                            )
                            lx += 10
                        }
                        let projLabel = atlas.truncateSingleLine(
                            text: rawProject,
                            role: .medium,
                            sizePt: 12.0,
                            maxWidthPt: CGFloat(max(40, leftMaxX - lx))
                        )
                        let projW = Float(atlas.measureWidth(text: projLabel, role: .medium, sizePt: 12.0))
                        ctx.drawLine(
                            projLabel,
                            x: lx, y: textY,
                            role: .medium, sizePt: 12.0,
                            color: quietTextCol, opacity: easeAlpha * 0.72
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(lx - 8), y: 0, width: CGFloat(projW + 16), height: CGFloat(hitH)),
                                action: .toggleCommandPalette,
                                accessibilityLabel: "Command Palette · \(rawProject)",
                                region: .topBar
                            ))
                        }
                        lx += projW + 22
                    }
                }

                // When Live Web Preview (`.web`) is open, surface detected dev ports, borderless responsive
                // viewport switcher (`Desktop | iPhone`), and 1-click `Snap to Chat` cleanly inside the
                // hover-revealed top ribbon (never floating on top of or clipping the webpage itself!).
                // Reserve width for viewport + snapshot controls FIRST so optional dev port labels never crowd them out.
                if webSlotRectPt != nil && webSlotOpacity > 0.3 {
                    let modes: [WebPreviewViewportMode] = [.desktop, .iphone]
                    let segPadX: Float = 9.0
                    let segWidths: [Float] = modes.map { mode in
                        Float(atlas.measureWidth(text: mode.label, role: .medium, sizePt: 11.2)) + segPadX * 2
                    }
                    let trackPad: Float = 2.0
                    let trackW: Float = segWidths.reduce(0, +) + trackPad * 2
                    let snapLabel = "Snap to Chat"
                    let snapTextW = Float(atlas.measureWidth(text: snapLabel, role: .medium, sizePt: 11.2))
                    let snapW = snapTextW + 18.0
                    let reservedControlsW = trackW + 10.0 + snapW + 12.0
                    let portsMaxX = leftMaxX - reservedControlsW

                    if !state.previewStatus.ports.isEmpty {
                        let filteredPorts = state.previewStatus.ports.filter {
                            !$0.command.localizedCaseInsensitiveContains("ControlCenter")
                        }
                        let portsToShow = filteredPorts.isEmpty ? state.previewStatus.ports : filteredPorts
                        for p in portsToShow.prefix(3) {
                            let isAct = state.previewStatus.activePort == p.port
                            let lbl = ":\(p.port) \(p.command)"
                            let shortLbl = atlas.truncateSingleLine(text: lbl, role: .monoMedium, sizePt: 11.0, maxWidthPt: 110)
                            let pw = Float(atlas.measureWidth(text: shortLbl, role: .monoMedium, sizePt: 11.0))
                            if lx + pw > portsMaxX { break }
                            ctx.drawLine(
                                shortLbl,
                                x: lx, y: textY + 0.5,
                                role: .monoMedium, sizePt: 11.0,
                                color: isAct ? pal.goodGreen : quietTextCol,
                                opacity: easeAlpha * (isAct ? 0.96 : 0.62)
                            )
                            if isAct {
                                let barW: Float = 10
                                ctx.addSolidRect(
                                    x: lx + (pw - barW) * 0.5, y: rowMidY + 9.0, w: barW, h: 1.5,
                                    radius: 0.75, fill: pal.goodGreen, opacity: easeAlpha * 0.90
                                )
                            }
                            if canHit {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: CGRect(x: CGFloat(lx - 6), y: 0, width: CGFloat(pw + 12), height: CGFloat(hitH)),
                                    action: .activatePreviewPort(p.port),
                                    accessibilityLabel: "Preview Port \(p.port)",
                                    region: .topBar,
                                    semantics: .radioOption(selected: isAct, groupId: "preview-ports")
                                ))
                            }
                            lx += pw + 16
                        }
                    }

                    // Compact borderless `Desktop | iPhone` responsive viewport toggle
                    let trackH: Float = 22.0
                    let trackY: Float = rowMidY - trackH * 0.5
                    let trackFill = mixColor(
                        SIMD4<Float>(1, 1, 1, 0.065),
                        SIMD4<Float>(0.07, 0.07, 0.08, 0.060),
                        light
                    )
                    let activeSegFill = mixColor(
                        SIMD4<Float>(1, 1, 1, 0.16),
                        SIMD4<Float>(1, 1, 1, 0.88),
                        light
                    )
                    if lx + trackW <= leftMaxX {
                        ctx.addSolidRect(
                            x: lx, y: trackY, w: trackW, h: trackH,
                            radius: trackH * 0.5, fill: trackFill,
                            border: .zero, borderWidth: 0,
                            opacity: easeAlpha
                        )
                        var segX = lx + trackPad
                        for (idx, mode) in modes.enumerated() {
                            let sw = segWidths[idx]
                            let isSelected = (state.webPreviewViewportMode == mode)
                            let segRect = CGRect(x: CGFloat(segX), y: CGFloat(trackY + trackPad), width: CGFloat(sw), height: CGFloat(trackH - trackPad * 2))
                            if isSelected {
                                ctx.addSolidRect(
                                    x: segX, y: trackY + trackPad, w: sw, h: trackH - trackPad * 2,
                                    radius: (trackH - trackPad * 2) * 0.5, fill: activeSegFill,
                                    border: .zero, borderWidth: 0,
                                    opacity: easeAlpha
                                )
                            }
                            ctx.drawLine(
                                mode.label,
                                x: segX + segPadX, y: trackY + 4.2,
                                role: isSelected ? .medium : .regular, sizePt: 11.2,
                                color: isSelected ? activeTextCol : quietTextCol,
                                opacity: easeAlpha * (isSelected ? 0.96 : 0.72)
                            )
                            if canHit {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: CGRect(x: segRect.minX, y: 0, width: segRect.width, height: CGFloat(hitH)),
                                    action: .setWebPreviewViewportMode(mode),
                                    accessibilityLabel: "\(mode.label) viewport",
                                    region: .topBar,
                                    semantics: .radioOption(selected: isSelected, groupId: "web-viewport")
                                ))
                            }
                            segX += sw
                        }
                        lx += trackW + 10
                    }

                    // Quiet borderless `Snap to Chat` pill (single-shot IOSurface PNG capture -> pending attachments, NEVER auto-sends)
                    let snapH: Float = 22.0
                    let snapY: Float = rowMidY - snapH * 0.5
                    if lx + snapW <= leftMaxX {
                        ctx.addSolidRect(
                            x: lx, y: snapY, w: snapW, h: snapH,
                            radius: snapH * 0.5, fill: trackFill,
                            border: .zero, borderWidth: 0,
                            opacity: easeAlpha
                        )
                        ctx.drawLine(
                            snapLabel,
                            x: lx + 9.0, y: snapY + 4.2,
                            role: .medium, sizePt: 11.2,
                            color: activeTextCol, opacity: easeAlpha * 0.90
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(lx - 4), y: 0, width: CGFloat(snapW + 8), height: CGFloat(hitH)),
                                action: .snapWebPreviewToChat,
                                accessibilityLabel: "Snap web preview to chat",
                                region: .topBar
                            ))
                        }
                        lx += snapW + 14
                    }
                }

                // When a live macOS app window (`.appWindow`) is actively streaming, surface quiet
                // borderless `Switch`, `Focus`, `Snap to Chat`, and `Let Ari help` / `<Posture> <N>m · Stop`
                // controls inside the hover top ribbon (zero chrome over app pixels!).
                if appWindowSlotRectPt != nil && appWindowSlotOpacity > 0.3 && state.capturedAppWindow != nil {
                    let ribbon = AppWindowSlotView.renderCapturedWindowRibbon(
                        ctx: ctx,
                        state: state,
                        startX: lx,
                        maxX: leftMaxX,
                        textY: textY,
                        hitH: hitH,
                        easeAlpha: easeAlpha,
                        canHit: canHit
                    )
                    lx = ribbon.endX
                } else if state.desktopControlActive {
                    if let badge = state.formattedDesktopGrantBadge() {
                        let badgeW = Float(atlas.measureWidth(text: badge, role: .medium, sizePt: 11.2)) + 18.0
                        let badgeH: Float = 22.0
                        let badgeY = (textY + 7.5) - badgeH * 0.5
                        if lx + badgeW <= leftMaxX {
                            let badgeFill = mixColor(
                                SIMD4<Float>(1.0, 1.0, 1.0, 0.08),
                                SIMD4<Float>(0.07, 0.08, 0.10, 0.065),
                                light
                            )
                            ctx.addSolidRect(
                                x: lx, y: badgeY, w: badgeW, h: badgeH,
                                radius: badgeH * 0.5, fill: badgeFill,
                                border: .zero, borderWidth: 0,
                                opacity: easeAlpha
                            )
                            ctx.drawLine(
                                badge,
                                x: lx + 9.0, y: badgeY + 4.2,
                                role: .medium, sizePt: 11.2,
                                color: activeTextCol, opacity: easeAlpha * 0.90
                            )
                            lx += badgeW + 12
                        }
                    }
                    let revokeLabel = "Stop"
                    let rw = Float(atlas.measureWidth(text: revokeLabel, role: .semibold, sizePt: 12.0))
                    if lx + rw <= leftMaxX {
                        ctx.drawLine(
                            revokeLabel,
                            x: lx, y: textY,
                            role: .semibold, sizePt: 12.0,
                            color: pal.badRose, opacity: easeAlpha * 0.94
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(lx - 8), y: 0, width: CGFloat(rw + 16), height: CGFloat(hitH)),
                                action: .revokeDesktopControl,
                                accessibilityLabel: "Stop and revoke desktop control",
                                region: .topBar
                            ))
                        }
                        lx += rw + 18
                    }
                }
            }
        }

        // 5B. Only surface an actual OSR error note when Chromium is NOT running (never flash
        // a "Booting Chromium…" loading screen during normal 100ms artifact switches).
        if let wsRect = webSlotRectPt, webSlotOpacity > 0.3 {
            if webProvider.latestTexture == nil && !webProvider.isRunning {
                let msg = webProvider.statusNote.trimmingCharacters(in: .whitespacesAndNewlines)
                if !msg.isEmpty && !msg.lowercased().contains("booting") && !msg.lowercased().contains("starting") {
                    let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 12.5))
                    let mx = Float(wsRect.midX) - mw * 0.5
                    let my = Float(wsRect.midY) - 8
                    ctx.drawLine(msg, x: mx, y: my, role: .medium, sizePt: 12.5, color: pal.textMuted, opacity: 0.85 * webSlotOpacity)
                }
            }
        }

        // 5C. Compact Shader Sub-Mode Pills (`Vivid / White / Dark / Quad`) inside `.shader` slot
        if let ssRect = shaderSlotRectPt, shaderSlotOpacity > 0.3 {
            let modes: [ArtifactSceneMode] = [.vivid, .white, .dark, .quad]
            var px = Float(ssRect.minX) + 12
            let py = Float(ssRect.minY) + (expClamped > 0.5 ? (14 + topInset + menuReveal * 42) : 12)
            for mode in modes {
                let isSel = (mode == state.sceneMode) || (!state.sceneMode.isContinuouslyAnimatedShader && mode == .vivid)
                let w = Float(atlas.measureWidth(text: mode.shortLabel, role: .medium, sizePt: 10.5)) + 16
                let mRect = CGRect(x: CGFloat(px), y: CGFloat(py), width: CGFloat(w), height: 24)
                ctx.addSkyGlassRect(
                    x: px, y: py, w: w, h: 24, radius: 12,
                    fill: pal.glassFill,
                    border: isSel ? SIMD4<Float>(1, 1, 1, 0.45) : pal.glassBorder,
                    borderWidth: isSel ? 1.1 : 0.75,
                    opacity: (isSel ? 0.96 : 0.80) * shaderSlotOpacity,
                    glassStrength: 0.92
                )
                ctx.drawLine(mode.shortLabel, x: px + 8, y: py + 5.5, role: isSel ? .semibold : .medium, sizePt: 10.5, color: isSel ? pal.skyTextPrimary : pal.skyTextMuted, opacity: shaderSlotOpacity)
                ctx.hitRegions.append(HitRegion(
                    rectPt: mRect,
                    action: .selectScene(mode),
                    region: .slot,
                    semantics: .radioOption(selected: isSel, groupId: "shader-mode")
                ))
                px += w + 5
            }
        }

        // 5E. Sleek Sky Glass `⌘F` Search Bar at top-right of Chat column
        var computedFindBarRectPt: CGRect? = nil
        if selection.searchOpen && splitChatAlpha > 0.3 {
            let chatX = Float(chatRect.minX)
            let chatW = Float(chatRect.width)
            let barW: Float = min(240, max(160, chatW - 36))
            let barH: Float = 30
            let bx = chatX + chatW - barW - 18
            let by: Float = 52 + topInset
            computedFindBarRectPt = CGRect(x: CGFloat(bx), y: CGFloat(by), width: CGFloat(barW), height: CGFloat(barH))
            ctx.addGlassPillShadow(
                x: bx, y: by, w: barW, h: barH,
                radius: 14,
                opacity: splitChatAlpha
            )
            ctx.addSkyGlassRect(
                x: bx, y: by, w: barW, h: barH, radius: 14,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
                opacity: splitChatAlpha, glassStrength: 1.0
            )
            let docCount = selection.documentSearchMatches.count
            let visCount = selection.searchMatches.count
            let countStr: String
            if docCount > 0 {
                if visCount > 0 && docCount > visCount {
                    countStr = "\(selection.activeSearchMatchIndex + 1)/\(visCount) (\(docCount))"
                } else if visCount > 0 {
                    countStr = "\(selection.activeSearchMatchIndex + 1) / \(visCount)"
                } else {
                    countStr = "\(selection.activeDocumentSearchMatchIndex + 1) / \(docCount)"
                }
            } else if visCount > 0 {
                countStr = "\(selection.activeSearchMatchIndex + 1) / \(visCount)"
            } else {
                countStr = "0 / 0"
            }
            let countW = Float(atlas.measureWidth(text: countStr, role: .monoMedium, sizePt: 10.5))
            ctx.drawLine(countStr, x: bx + barW - countW - 10, y: by + 8.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextMuted, opacity: splitChatAlpha)

            let iconStr = "⌕"
            ctx.drawLine(
                iconStr,
                x: bx + 10, y: by + 7.5,
                role: .regular, sizePt: 12.0,
                color: pal.skyTextMuted,
                opacity: splitChatAlpha * 0.80
            )
            let prefixW = Float(atlas.measureWidth(text: "⌕  ", role: .regular, sizePt: 12.0))
            let findTextX = bx + 10 + prefixW
            let findTextW = max(40, barW - countW - 22 - prefixW)
            let findTextRect = CGRect(
                x: CGFloat(findTextX),
                y: CGFloat(by + 5),
                width: CGFloat(findTextW),
                height: CGFloat(max(16, barH - 10))
            )
            let isFindFocused = (state.focusTarget == .findBar || (selection.searchOpen && !state.composerFocused && state.keyboardFocusTarget == nil))
                && (state.keyboardFocusTarget == nil || state.keyboardFocusTarget == .secondaryTextField(.findInThread))
            let findRender = TextEditorRenderer.renderSingleLine(
                ctx: ctx,
                editor: selection.searchEditor,
                textRectPt: findTextRect,
                placeholder: "Find in thread…",
                placeholderColor: pal.skyTextMuted,
                placeholderOpacity: splitChatAlpha * 0.78,
                textColor: pal.skyTextPrimary,
                textOpacity: splitChatAlpha,
                focused: isFindFocused,
                caretBlinkVisible: state.caretBlinkVisible,
                role: .regular,
                fontSizePt: 12.0
            )
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: .findInThread,
                kind: .search,
                title: "Find in Thread",
                placeholder: "Find in thread…",
                frameRectPt: computedFindBarRectPt!,
                textRectPt: findTextRect,
                caretRectPt: findRender.caretRectPt,
                role: .regular,
                fontSizePt: 12.0,
                lineHeightPt: 16.0,
                isMultiline: false,
                scrollX: findRender.clampedScrollX,
                scrollY: 0
            ))
        }

        // 5F-pre. Frosted Pending Attachment Chip Strip right above the Sky Capsule (wraps cleanly into rows
        // so every staged attachment remains visible and removable even above the compact 320pt desktop bar).
        var pendingAttachmentStripH: Float = 0
        if !state.pendingAttachments.isEmpty {
            let chipH: Float = 28
            let rowGap: Float = 6
            let closeBtnW: Float = 18
            let layout = Self.layoutPendingAttachmentChips(
                attachments: state.pendingAttachments,
                capsuleWidthPt: Float(capsuleRect.width),
                atlas: atlas
            )
            pendingAttachmentStripH = layout.totalHeightPt
            let baseStartX = Float(capsuleRect.minX) + 4

            for item in layout.placements {
                let att = item.attachment
                let thumbW: Float = att.isImage ? 20 : 14
                let chipX = baseStartX + item.offsetX
                // Row 0 sits closest to the capsule; additional rows stack smoothly upward.
                let chipY = Float(capsuleRect.minY) - chipH - 8 - Float(item.row) * (chipH + rowGap)
                let clampedChipW = item.width
                let chipClip = SIMD4<Float>(chipX * scale, chipY * scale, clampedChipW * scale, chipH * scale)

                ctx.addSkyGlassRect(
                    x: chipX, y: chipY, w: clampedChipW, h: chipH, radius: 14,
                    fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
                    opacity: 0.96, glassStrength: 1.0
                )

                if att.isImage, let cached = imageCache?.texture(forKey: "pending/\(att.id)") {
                    ctx.addImageQuad(
                        texture: cached.texture,
                        x: chipX + 4, y: chipY + 4, w: 20, h: 20,
                        radius: 5, opacity: 1.0, clipPx: chipClip
                    )
                } else {
                    let glyph = att.isImage ? "▣" : (att.mimeType == "application/pdf" ? "▤" : "≡")
                    ctx.drawLine(
                        glyph,
                        x: chipX + 7, y: chipY + 7,
                        role: .medium, sizePt: 11.5,
                        color: pal.accentBlue, opacity: 0.92, clipPx: chipClip
                    )
                }

                let textX = chipX + 6 + thumbW + 6
                let availNameW = CGFloat(max(24, clampedChipW - (textX - chipX) - closeBtnW - 8))
                let fittedName = atlas.truncateSingleLine(text: att.name, role: .medium, sizePt: 10.8, maxWidthPt: availNameW)
                ctx.drawLine(
                    fittedName,
                    x: textX, y: chipY + 7.5,
                    role: .medium, sizePt: 10.8,
                    color: pal.skyTextPrimary, opacity: 0.95, clipPx: chipClip
                )

                let dismissX = chipX + clampedChipW - closeBtnW - 4
                let dismissY = chipY + (chipH - 18) * 0.5
                let dismissRect = CGRect(x: CGFloat(dismissX), y: CGFloat(dismissY), width: CGFloat(closeBtnW), height: 18)
                let dismissBg = mixColor(SIMD4<Float>(1, 1, 1, 0.10), SIMD4<Float>(0.07, 0.07, 0.08, 0.07), light)
                ctx.addSolidRect(
                    x: dismissX, y: dismissY, w: closeBtnW, h: 18,
                    radius: 9, fill: dismissBg, border: .zero, borderWidth: 0,
                    opacity: 0.92, clipPx: chipClip
                )
                ctx.drawLine(
                    "×",
                    x: dismissX + 5.5, y: dismissY + 2,
                    role: .semibold, sizePt: 11.5,
                    color: pal.skyTextMuted, opacity: 0.95, clipPx: chipClip
                )
                ctx.hitRegions.append(HitRegion(
                    rectPt: dismissRect,
                    action: .removePendingAttachment(att.id),
                    accessibilityLabel: "Remove \(att.name)",
                    region: .composer
                ))
            }
        }

        // 5F. Morphing Sky Capsule / Composer Pill (Volumetric Pearl Sky Orb + Pure-Metal TextEditor + Mic + Send)
        var computedComposerInputRectPt: CGRect = .zero
        var computedCaretRectPt: CGRect = .zero
        var computedDesiredHeightPt: CGFloat = 44
        var computedClampedScrollY: Float = 0
        var computedComposerLayout: TextEditorLayout? = nil
        if !hideCapsule {
            let cx = Float(capsuleRect.minX)
            let cy = Float(capsuleRect.minY)
            let cw = Float(capsuleRect.width)
            let ch = Float(capsuleRect.height)
            let capsuleRadius = min(22.0, ch * 0.5)

            // True optical Apple Liquid Glass floating composer capsule: convex inward edge refraction,
            // razor-thin diagonal corner specular catchlights, and dual-layer ambient + contact lift shadow.
            let capsuleBorder: SIMD4<Float> = state.composerFocused
                ? mixColor(SIMD4<Float>(1, 1, 1, 0.78), SIMD4<Float>(1, 1, 1, 1.00), light)
                : pal.glassBorder

            // Unified Two-Regime Blur Rule:
            // - Split Mode (`expClamped <= 0.05`) & Ambient Floating Sky (`ambientBlend > 0.5`): ZERO `Sky Smoke` halo.
            // - Fullscreen Sky (`expClamped > 0.05` & summoned): adaptive luminance-clamping `Sky Smoke` fades in smoothly.
            let skySmokeAlpha = (expClamped > 0.05 ? smoothstep(0.05, 0.72, expClamped) : 0.0) * workspaceAlpha
            if skySmokeAlpha > 0.01 {
                ctx.addSmokeHalo(
                    x: cx - 4, y: cy - 2, w: cw + 8, h: ch + 4,
                    radius: capsuleRadius, feather: mixFloat(22, 38, expClamped),
                    fill: pal.glassFill, opacity: skySmokeAlpha * 0.96, smokeIntensity: 0.88
                )
            }
            let ambientShadowBoost = mixFloat(1.0, 1.35, ambientBlend)
            let wideShadowAlpha = min(0.38, (1.0 - skySmokeAlpha) * mixFloat(0.28, 0.15, light) * ambientShadowBoost)
            if wideShadowAlpha > 0.005 {
                // Wide airy ambient lift shadow (hollow so interior glass stays luminous)
                ctx.addShadowRect(
                    x: cx, y: cy, w: cw, h: ch,
                    radius: capsuleRadius, spread: mixFloat(24, 30, ambientBlend), opacity: wideShadowAlpha,
                    offsetY: 8, hollow: true
                )
            }
            let contactShadowScale = min(1.0, (1.0 - skySmokeAlpha * 0.72) * ambientShadowBoost)
            if contactShadowScale > 0.005 {
                // QuartzCore-calibrated hollow downward glass pill shadow (ZeroKit fe4a1dc)
                ctx.addGlassPillShadow(
                    x: cx, y: cy, w: cw, h: ch,
                    radius: capsuleRadius,
                    opacity: contactShadowScale
                )
            }
            let ambientGlassOpacity = mixFloat(1.0, mixFloat(0.92, 0.96, light), ambientBlend)
            ctx.addSkyGlassRect(
                x: cx, y: cy, w: cw, h: ch, radius: capsuleRadius,
                fill: pal.glassFill,
                border: capsuleBorder,
                borderWidth: (state.composerFocused || state.voiceRecording) ? 1.15 : 1.0,
                opacity: ambientGlassOpacity,
                glassStrength: 1.0
            )

            // Living Glass Canvas Sky Orb (Mode 2): ONE unified 3D sphere smoothly flying between:
            // - 20pt seated inside the expanded Sky Capsule
            // - 34pt inside the tucked 44pt floating desktop medallion
            // - 116pt centered Empty-Stage Hero Companion (zero duplicate orbs during flight!)
            // Uses a C1-continuous envelope during fullscreen & ambient transitions so flight never snaps,
            // and yields ownership cleanly to VoiceModeView during Voice Mode entrance.
            let orbTuckT = ambientBlend * (1.0 - smoothstep(0.0, 0.75, ambientPillExpand))
            let baseCapsuleOrbSize = mixFloat(20, 34, orbTuckT)
            // Keep the orb anchored to the fixed 44pt tucked medallion inset (5pt -> 12pt) rather than
            // `(cw - size) * 0.5` against the dynamically widening capsule, which swung the orb into the center during summon.
            let tuckedOrbInsetX: Float = max(5.0, (44.0 - baseCapsuleOrbSize) * 0.5)
            let baseCapsuleOrbX = cx + mixFloat(12, tuckedOrbInsetX, orbTuckT)
            let baseCapsuleOrbY = cy + mixFloat(ch - 32, (ch - baseCapsuleOrbSize) * 0.5, orbTuckT)

            let voiceT = Float(clamp01(state.voiceModeSpring.position)) * (1.0 - ambientBlend)
            // Strictly mutually exclusive Voice Mode handoff at `voiceT == 0.25`:
            // SkyOverlay renders while `voiceT < 0.25` (including when Voice Mode is active while collapsed in Ambient Sky!);
            // VoiceModeView renders its full-canvas orb ONLY when `voiceT >= 0.25`.
            let voiceHandoffAlpha = (voiceT < 0.25) ? (1.0 - smoothstep(0.0, 0.25, voiceT)) : 0.0
            let hasApprovalCard = !state.pendingRequests.isEmpty || state.livePendingCount > 0
            let heroEnvelope: Float = (state.heroOrbAnchorRectPt.width > 1 && !hasApprovalCard)
                ? (1.0 - smoothstep(0.0, 0.35, ambientBlend)) * (1.0 - smoothstep(0.0, 0.35, expClamped)) * voiceHandoffAlpha
                : 0.0
            let flightT: Float = Float(clamp01(state.heroOrbFlightSpring.position)) * heroEnvelope
            let heroRect = state.heroOrbAnchorRectPt
            let arcLift: Float = -sin(flightT * Float.pi) * 14.0

            let rawOrbSize = mixFloat(baseCapsuleOrbSize, Float(heroRect.width), flightT)
            let recoilScale = max(0.86, min(1.12, 1.0 + Float(state.orbTapRecoilSpring.position) * 0.095))
            let orbSize = rawOrbSize * recoilScale
            let rawCenterX = mixFloat(baseCapsuleOrbX + baseCapsuleOrbSize * 0.5, Float(heroRect.midX), flightT)
            let rawCenterY = mixFloat(baseCapsuleOrbY + baseCapsuleOrbSize * 0.5, Float(heroRect.midY), flightT) + arcLift
            let orbX = rawCenterX - orbSize * 0.5
            let orbY = rawCenterY - orbSize * 0.5
            let orbRect = CGRect(x: CGFloat(orbX), y: CGFloat(orbY), width: CGFloat(orbSize), height: CGFloat(orbSize))

            // Single owner of gaze center & hit-testing: yield to full-canvas VoiceModeView only when summoned
            let ownsOrb = (!state.voiceModeActive || ambientBlend > 0.25) && voiceT < 0.25
            if ownsOrb {
                state.lastSkyOrbCenterPt = CGPoint(x: orbRect.midX, y: orbRect.midY)
                state.lastSkyOrbSizePt = orbSize
            }

            if voiceHandoffAlpha > 0.001 {
                if flightT > 0.04 {
                    let heroShadowAlpha = mixFloat(0.18, 0.14, light) * flightT * workspaceAlpha * voiceHandoffAlpha
                    ctx.addShadowRect(
                        x: orbX + orbSize * 0.08, y: orbY + orbSize * 0.14,
                        w: orbSize * 0.84, h: orbSize * 0.84,
                        radius: orbSize * 0.42, spread: 24, opacity: heroShadowAlpha
                    )
                }

                ctx.addLivingOrb(
                    x: orbX, y: orbY, size: orbSize,
                    time: Float(state.elapsedTime),
                    params: state.skyOrbAnimator.params(audioLevel: state.effectiveAudioLevelForDisplayedOrb()),
                    opacity: voiceHandoffAlpha
                )
            }
            var orbHitRect: CGRect? = nil
            if ownsOrb {
                if ambientBlend > 0.5 {
                    let summonHitRect = (ambientPillExpand < 0.4)
                        ? capsuleRect.insetBy(dx: -4, dy: -4)
                        : orbRect.insetBy(dx: -6, dy: -6)
                    orbHitRect = summonHitRect
                    ctx.hitRegions.append(HitRegion(
                        rectPt: summonHitRect,
                        action: state.voiceModeActive ? .voiceModeOrbTap : .toggleSpaceSummon,
                        region: .composer
                    ))
                } else if expClamped > 0.5 {
                    let fsHitRect = orbRect.insetBy(dx: -4, dy: -4)
                    orbHitRect = fsHitRect
                    ctx.hitRegions.append(HitRegion(
                        rectPt: fsHitRect,
                        action: .toggleSkyCards,
                        region: .composer,
                        semantics: .switchToggle(isOn: state.skyCardsVisible)
                    ))
                } else if !hasApprovalCard {
                    let pokePad: CGFloat = (flightT > 0.4) ? 6 : 4
                    let pokeHitRect = orbRect.insetBy(dx: -pokePad, dy: -pokePad)
                    orbHitRect = pokeHitRect
                    ctx.hitRegions.append(HitRegion(rectPt: pokeHitRect, action: .tapCompanionOrb, region: .composer))
                }
            }

            // Functional Hover Micro-Whisper directly above the Sky Capsule Companion Orb
            // (zero permanent badge, zero continuous animation — 0Hz idle preserved!).
            if ownsOrb,
               voiceHandoffAlpha > 0.5,
               let hoverPt = state.hoverPointPt,
               let activeOrbHitRect = orbHitRect,
               activeOrbHitRect.contains(hoverPt),
               !state.isRepositioningAmbientOrb,
               !state.showOrbQuickMenu,
               !state.voiceModeActive,
               !state.newSessionSheet.isOpen,
               !state.pairHostSheet.isOpen,
               !isCommandPaletteOpen {
                let actionHint: String = {
                    if ambientBlend > 0.5 { return "Open Space" }
                    if expClamped > 0.5 { return "Toggle cards" }
                    return "Quick actions"
                }()
                let whisper = Self.orbHoverWhisper(state: state, actionHint: actionHint)
                let padX: Float = 10.0
                let dotSize: Float = 5.5
                let dotGap: Float = 6.0
                let dotReserve: Float = whisper.isNeedsYou ? (dotSize + dotGap) : 0.0
                let maxPillW = min(max(60, windowW - 24), 320)
                let maxTextW = max(24, maxPillW - padX * 2 - dotReserve)
                let fitted = atlas.truncateSingleLine(
                    text: whisper.text,
                    role: .medium,
                    sizePt: 11.0,
                    maxWidthPt: CGFloat(maxTextW)
                )
                let textW = Float(atlas.measureWidth(text: fitted, role: .medium, sizePt: 11.0))
                let pillW = min(maxPillW, textW + padX * 2 + dotReserve)
                let pillH: Float = 24
                let pillX = max(12, min(max(12, windowW - pillW - 12), Float(orbRect.midX) - pillW * 0.5))
                // Reserve vertical clearance above pending attachment chips when staged above the capsule.
                let hasStagedChips = !state.pendingAttachments.isEmpty && (ambientBlend <= 0.5)
                let anchorTopY = min(Float(orbRect.minY), Float(capsuleRect.minY))
                let pillY = max(12, anchorTopY - (hasStagedChips ? 66.0 : 32.0))
                let whisperAlpha = 0.96 * voiceHandoffAlpha

                ctx.addGlassPillShadow(
                    x: pillX, y: pillY, w: pillW, h: pillH,
                    radius: 12,
                    opacity: voiceHandoffAlpha
                )
                ctx.addSkyGlassRect(
                    x: pillX, y: pillY, w: pillW, h: pillH,
                    radius: 12, fill: pal.glassFill,
                    border: .zero, borderWidth: 0,
                    opacity: whisperAlpha, glassStrength: 1.0
                )
                if whisper.isNeedsYou {
                    ctx.addSolidRect(
                        x: pillX + padX, y: pillY + (pillH - dotSize) * 0.5,
                        w: dotSize, h: dotSize, radius: dotSize * 0.5,
                        fill: pal.warnAmber, opacity: 0.95 * voiceHandoffAlpha
                    )
                }
                ctx.drawLine(
                    fitted,
                    x: pillX + padX + dotReserve, y: pillY + 5.0,
                    role: .medium, sizePt: 11.0,
                    color: pal.skyTextPrimary, opacity: 0.94 * voiceHandoffAlpha
                )
            }

            let pillContentReveal = (ambientBlend > 0.05) ? smoothstep(0.32, 0.88, ambientPillExpand) : 1.0
            let hasDraft = !state.composerText.isEmpty || !state.markedText.isEmpty || !state.pendingAttachments.isEmpty
            var rightEdge = cx + cw - 10
            let microBg = mixColor(SIMD4<Float>(1, 1, 1, 0.10), SIMD4<Float>(0.07, 0.07, 0.08, 0.065), light)

            if pillContentReveal > 0.04 {
                if state.desktopPilotActive {
                    // Dedicated Skydive-style Desktop Pilot controls: Close (`×`), `Space`, and active live pulse dot (`●`)
                    let closeW: Float = 22
                    let closeRect = CGRect(x: CGFloat(rightEdge - closeW), y: CGFloat(cy + ch - 33), width: CGFloat(closeW), height: 22)
                    ctx.addSolidRect(
                        x: Float(closeRect.minX), y: Float(closeRect.minY), w: closeW, h: 22,
                        radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                    )
                    ctx.drawLine("×", x: Float(closeRect.minX) + 6.5, y: Float(closeRect.minY) + 3.5, role: .medium, sizePt: 12.5, color: pal.skyTextMuted, opacity: 0.92 * pillContentReveal)
                    if pillContentReveal > 0.5 {
                        ctx.hitRegions.append(HitRegion(rectPt: closeRect, action: .exitDesktopPilotMode, accessibilityLabel: "Exit Desktop Pilot", region: .composer))
                    }
                    rightEdge -= (closeW + 6)

                    if ambientBlend > 0.5 {
                        let spaceLbl = "Space"
                        let sW = Float(atlas.measureWidth(text: spaceLbl, role: .medium, sizePt: 10.5)) + 16
                        let sRect = CGRect(x: CGFloat(rightEdge - sW), y: CGFloat(cy + ch - 33), width: CGFloat(sW), height: 22)
                        ctx.addSolidRect(
                            x: Float(sRect.minX), y: Float(sRect.minY), w: sW, h: 22,
                            radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                        )
                        ctx.drawLine(spaceLbl, x: Float(sRect.minX) + 8, y: Float(sRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92 * pillContentReveal)
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(rectPt: sRect, action: .toggleSpaceSummon, region: .composer))
                        }
                        rightEdge -= (sW + 6)
                    }

                    let pilotLbl = "● Pilot"
                    let pW = Float(atlas.measureWidth(text: pilotLbl, role: .medium, sizePt: 10.5)) + 16
                    let pRect = CGRect(x: CGFloat(rightEdge - pW), y: CGFloat(cy + ch - 33), width: CGFloat(pW), height: 22)
                    let activeFill = mixColor(
                        SIMD4<Float>(0.24, 0.82, 0.56, 0.22),
                        SIMD4<Float>(0.10, 0.62, 0.38, 0.14),
                        light
                    )
                    let activeInk = mixColor(
                        SIMD4<Float>(0.56, 0.96, 0.76, 1.0),
                        SIMD4<Float>(0.08, 0.52, 0.32, 1.0),
                        light
                    )
                    ctx.addSolidRect(
                        x: Float(pRect.minX), y: Float(pRect.minY), w: pW, h: 22,
                        radius: 11, fill: activeFill, border: .zero, borderWidth: 0, opacity: 0.96 * pillContentReveal
                    )
                    ctx.drawLine(pilotLbl, x: Float(pRect.minX) + 8, y: Float(pRect.minY) + 4, role: .medium, sizePt: 10.5, color: activeInk, opacity: 0.98 * pillContentReveal)
                    if pillContentReveal > 0.5 {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: pRect,
                            action: .toggleDesktopPilotMode,
                            accessibilityLabel: "Desktop Pilot active",
                            region: .composer,
                            semantics: .switchToggle(isOn: true)
                        ))
                    }
                    rightEdge -= (pW + 6)
                } else if state.voiceModeActive && ambientBlend > 0.5 {
                    // Collapsed Ambient Voice Mode controls: Close (`×`), `Space` (expand full Voice Mode), Mute/Mic toggle
                    let closeW: Float = 22
                    let closeRect = CGRect(x: CGFloat(rightEdge - closeW), y: CGFloat(cy + ch - 33), width: CGFloat(closeW), height: 22)
                    ctx.addSolidRect(
                        x: Float(closeRect.minX), y: Float(closeRect.minY), w: closeW, h: 22,
                        radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                    )
                    ctx.drawLine("×", x: Float(closeRect.minX) + 6.5, y: Float(closeRect.minY) + 3.5, role: .medium, sizePt: 12.5, color: pal.skyTextMuted, opacity: 0.92 * pillContentReveal)
                    if pillContentReveal > 0.5 {
                        ctx.hitRegions.append(HitRegion(rectPt: closeRect, action: .exitVoiceMode, region: .composer))
                    }
                    rightEdge -= (closeW + 6)

                    let spaceLbl = "Space"
                    let sW = Float(atlas.measureWidth(text: spaceLbl, role: .medium, sizePt: 10.5)) + 16
                    let sRect = CGRect(x: CGFloat(rightEdge - sW), y: CGFloat(cy + ch - 33), width: CGFloat(sW), height: 22)
                    ctx.addSolidRect(
                        x: Float(sRect.minX), y: Float(sRect.minY), w: sW, h: 22,
                        radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                    )
                    ctx.drawLine(spaceLbl, x: Float(sRect.minX) + 8, y: Float(sRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92 * pillContentReveal)
                    if pillContentReveal > 0.5 {
                        ctx.hitRegions.append(HitRegion(rectPt: sRect, action: .toggleSpaceSummon, region: .composer))
                    }
                    rightEdge -= (sW + 6)

                    let pilotLbl = "Pilot"
                    let pW = Float(atlas.measureWidth(text: pilotLbl, role: .medium, sizePt: 10.5)) + 16
                    let pRect = CGRect(x: CGFloat(rightEdge - pW), y: CGFloat(cy + ch - 33), width: CGFloat(pW), height: 22)
                    ctx.addSolidRect(
                        x: Float(pRect.minX), y: Float(pRect.minY), w: pW, h: 22,
                        radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                    )
                    ctx.drawLine(pilotLbl, x: Float(pRect.minX) + 8, y: Float(pRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.90 * pillContentReveal)
                    if pillContentReveal > 0.5 {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: pRect,
                            action: .toggleDesktopPilotMode,
                            accessibilityLabel: "Switch to Desktop Pilot",
                            region: .composer,
                            semantics: .switchToggle(isOn: false)
                        ))
                    }
                    rightEdge -= (pW + 6)

                    if state.voiceModeNeedsMicPermission {
                        let settingsLbl = "Settings"
                        let setW = Float(atlas.measureWidth(text: settingsLbl, role: .medium, sizePt: 10.5)) + 16
                        let setRect = CGRect(x: CGFloat(rightEdge - setW), y: CGFloat(cy + ch - 33), width: CGFloat(setW), height: 22)
                        ctx.addSolidRect(
                            x: Float(setRect.minX), y: Float(setRect.minY), w: setW, h: 22,
                            radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                        )
                        ctx.drawLine(settingsLbl, x: Float(setRect.minX) + 8, y: Float(setRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.94 * pillContentReveal)
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: setRect,
                                action: .openMicrophoneSettings,
                                accessibilityLabel: "Open Settings",
                                region: .composer
                            ))
                        }
                        rightEdge -= (setW + 6)
                    } else {
                        let muteW: Float = 24
                        let muteRect = CGRect(x: CGFloat(rightEdge - muteW), y: CGFloat(cy + ch - 33), width: CGFloat(muteW), height: 22)
                        let isHot = state.voiceRecording && state.voiceCaptureActive && !state.voiceModeMuted && state.voiceModeErrorMessage == nil
                        if isHot {
                            let recBg = mixColor(
                                SIMD4<Float>(0.98, 0.36, 0.30, 0.26),
                                SIMD4<Float>(0.88, 0.24, 0.20, 0.16),
                                light
                            )
                            ctx.addSolidRect(
                                x: Float(muteRect.minX), y: Float(muteRect.minY), w: muteW, h: 22,
                                radius: 11, fill: recBg, border: .zero, borderWidth: 0, opacity: 0.96 * pillContentReveal
                            )
                        }
                        let muteCol: SIMD4<Float> = isHot
                            ? mixColor(SIMD4<Float>(1.00, 0.56, 0.48, 1.0), SIMD4<Float>(0.84, 0.22, 0.18, 1.0), light)
                            : pal.skyTextMuted
                        ctx.drawLine(
                            state.voiceModeMuted ? "◌" : "●",
                            x: Float(muteRect.minX) + 6.5, y: Float(muteRect.minY) + 4.0,
                            role: .medium, sizePt: 11, color: muteCol, opacity: (isHot ? 0.98 : 0.72) * pillContentReveal
                        )
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: muteRect,
                                action: .voiceModeToggleMute,
                                region: .composer,
                                semantics: .switchToggle(isOn: !state.voiceModeMuted)
                            ))
                        }
                        rightEdge -= (muteW + 6)
                    }
                } else {
                if hasDraft {
                    let sendRect = CGRect(x: CGFloat(rightEdge - 26), y: CGFloat(cy + ch - 35), width: 26, height: 26)
                    let sendFill = mixColor(SIMD4<Float>(0.96, 0.96, 0.97, 0.97), SIMD4<Float>(0.08, 0.08, 0.09, 0.95), light)
                    let sendInk = mixColor(SIMD4<Float>(0.05, 0.05, 0.06, 0.98), SIMD4<Float>(0.98, 0.98, 0.99, 0.98), light)
                    ctx.addSolidRect(
                        x: Float(sendRect.minX), y: Float(sendRect.minY), w: 26, h: 26,
                        radius: 13, fill: sendFill,
                        border: .zero, borderWidth: 0, opacity: pillContentReveal
                    )
                    ctx.drawLine("↑", x: Float(sendRect.minX) + 9, y: Float(sendRect.minY) + 5, role: .semibold, sizePt: 13, color: sendInk, opacity: pillContentReveal)
                    if pillContentReveal > 0.5 {
                        ctx.hitRegions.append(HitRegion(rectPt: sendRect, action: .sendPrompt, region: .composer))
                    }
                    rightEdge -= 32
                } else {
                    if ambientBlend <= 0.5 {
                        let badge = state.activeSession?.backendBadge ?? "Claude"
                        let badgeW = Float(atlas.measureWidth(text: badge, role: .medium, sizePt: 11.0)) + 10
                        let badgeX = rightEdge - badgeW
                        ctx.drawLine(
                            badge,
                            x: badgeX + 5, y: cy + ch - 29,
                            role: .medium, sizePt: 11.0,
                            color: pal.skyTextMuted, opacity: 0.78 * pillContentReveal
                        )
                        rightEdge -= (badgeW + 4)
                    }

                    if ambientBlend > 0.5 {
                        let spaceLbl = "Space"
                        let sW = Float(atlas.measureWidth(text: spaceLbl, role: .medium, sizePt: 10.5)) + 16
                        let sRect = CGRect(x: CGFloat(rightEdge - sW), y: CGFloat(cy + ch - 33), width: CGFloat(sW), height: 22)
                        ctx.addSolidRect(
                            x: Float(sRect.minX), y: Float(sRect.minY), w: sW, h: 22,
                            radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                        )
                        ctx.drawLine(spaceLbl, x: Float(sRect.minX) + 8, y: Float(sRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92 * pillContentReveal)
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(rectPt: sRect, action: .toggleSpaceSummon, region: .composer))
                        }
                        rightEdge -= (sW + 6)

                        let pilotLbl = "Pilot"
                        let pW = Float(atlas.measureWidth(text: pilotLbl, role: .medium, sizePt: 10.5)) + 16
                        let pRect = CGRect(x: CGFloat(rightEdge - pW), y: CGFloat(cy + ch - 33), width: CGFloat(pW), height: 22)
                        ctx.addSolidRect(
                            x: Float(pRect.minX), y: Float(pRect.minY), w: pW, h: 22,
                            radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                        )
                        ctx.drawLine(pilotLbl, x: Float(pRect.minX) + 8, y: Float(pRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.90 * pillContentReveal)
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: pRect,
                                action: .toggleDesktopPilotMode,
                                accessibilityLabel: "Start Desktop Pilot",
                                region: .composer,
                                semantics: .switchToggle(isOn: false)
                            ))
                        }
                        rightEdge -= (pW + 6)
                    } else if expClamped > 0.5 {
                        let cardsLbl = state.skyCardsVisible ? (state.skyDeckFanned ? "Stack" : "Deck") : "Cards"
                        let cW = Float(atlas.measureWidth(text: cardsLbl, role: .medium, sizePt: 10.5)) + 16
                        let cRect = CGRect(x: CGFloat(rightEdge - cW), y: CGFloat(cy + ch - 33), width: CGFloat(cW), height: 22)
                        ctx.addSolidRect(
                            x: Float(cRect.minX), y: Float(cRect.minY), w: cW, h: 22,
                            radius: 11, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                        )
                        ctx.drawLine(cardsLbl, x: Float(cRect.minX) + 8, y: Float(cRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.9 * pillContentReveal)
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: cRect,
                                action: state.skyCardsVisible ? .toggleDeckFan : .toggleSkyCards,
                                region: .composer
                            ))
                        }
                        rightEdge -= (cW + 6)
                    }
                }

                // Expanded Ambient Floating Sky quick context chips (`Clipboard` & `Snap app` — borderless, clipped, never auto-sends)
                if ambientBlend > 0.5 {
                    let capsuleClipPx = SIMD4<Float>(cx * scale, cy * scale, cw * scale, ch * scale)
                    let ambientChips: [(label: String, action: HitAction, axLabel: String)] = [
                        ("Snap app", .snapFrontmostExternalApp, "Snap frontmost app window"),
                        ("Clipboard", .stageClipboardContext, "Stage clipboard context")
                    ]
                    for chip in ambientChips {
                        let chipW = Float(atlas.measureWidth(text: chip.label, role: .medium, sizePt: 10.5)) + 16
                        // Reserve room for Orb + text input + Voice + Mic so compact 320pt pills stay uncluttered
                        // while wider ambient capsules (>= 420pt) still surface Snap app & Clipboard chips.
                        if cw < 420 || rightEdge - chipW <= cx + 150 { break }
                        let chipRect = CGRect(
                            x: CGFloat(rightEdge - chipW),
                            y: CGFloat(cy + ch - 33),
                            width: CGFloat(chipW),
                            height: 22
                        )
                        ctx.addSolidRect(
                            x: Float(chipRect.minX), y: Float(chipRect.minY), w: chipW, h: 22,
                            radius: 11, fill: microBg, border: .zero, borderWidth: 0,
                            opacity: 0.92 * pillContentReveal, clipPx: capsuleClipPx
                        )
                        ctx.drawLine(
                            chip.label,
                            x: Float(chipRect.minX) + 8, y: Float(chipRect.minY) + 4,
                            role: .medium, sizePt: 10.5,
                            color: pal.skyTextPrimary, opacity: 0.92 * pillContentReveal,
                            clipPx: capsuleClipPx
                        )
                        if pillContentReveal > 0.5 {
                            let clipped = chipRect.intersection(capsuleRect)
                            if !clipped.isNull && clipped.width >= 4 && clipped.height >= 4 {
                                ctx.hitRegions.append(HitRegion(
                                    rectPt: clipped,
                                    action: chip.action,
                                    accessibilityLabel: chip.axLabel,
                                    region: .composer
                                ))
                            }
                        }
                        rightEdge -= (chipW + 6)
                    }
                }

                // Quiet borderless Voice Mic toggle (subtle coral halo while recording; whisper-quiet dot when wake-word standby is armed)
                let micW: Float = 24
                let micRect = CGRect(x: CGFloat(rightEdge - micW), y: CGFloat(cy + ch - 33), width: CGFloat(micW), height: 22)
                let isStandbyWake = (!state.voiceRecording && state.voiceListeningMode == .standbyWake)
                if state.voiceRecording {
                    let recBg = mixColor(
                        SIMD4<Float>(0.98, 0.36, 0.30, 0.26),
                        SIMD4<Float>(0.88, 0.24, 0.20, 0.16),
                        light
                    )
                    ctx.addSolidRect(
                        x: Float(micRect.minX), y: Float(micRect.minY), w: micW, h: 22,
                        radius: 11, fill: recBg, border: .zero, borderWidth: 0, opacity: 0.96 * pillContentReveal
                    )
                }
                let micCol: SIMD4<Float> = state.voiceRecording
                    ? mixColor(SIMD4<Float>(1.00, 0.56, 0.48, 1.0), SIMD4<Float>(0.84, 0.22, 0.18, 1.0), light)
                    : (isStandbyWake ? pal.skyTextPrimary : pal.skyTextMuted)
                let micOpacity: Float = state.voiceRecording ? 0.98 : (isStandbyWake ? 0.85 : 0.72)
                ctx.drawLine(
                    state.voiceRecording ? "●" : "◎",
                    x: Float(micRect.minX) + 6.5, y: Float(micRect.minY) + 4.0,
                    role: .medium, sizePt: 11, color: micCol, opacity: micOpacity * pillContentReveal
                )
                if isStandbyWake {
                    let standbyDotCol = mixColor(
                        SIMD4<Float>(0.76, 0.94, 0.82, 0.92),
                        SIMD4<Float>(0.18, 0.62, 0.36, 0.90),
                        light
                    )
                    ctx.addSolidRect(
                        x: Float(micRect.maxX) - 5.0,
                        y: Float(micRect.minY) + 4.0,
                        w: 4.0,
                        h: 4.0,
                        radius: 2.0,
                        fill: standbyDotCol,
                        border: .zero,
                        borderWidth: 0,
                        opacity: 0.92 * pillContentReveal
                    )
                }
                if pillContentReveal > 0.5 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: micRect,
                        action: .toggleVoice,
                        region: .composer,
                        semantics: .switchToggle(isOn: state.voiceRecording)
                    ))
                }
                rightEdge -= (micW + 4)

                // Dedicated ChatGPT-style Voice Mode trigger (3 minimalist vertical acoustic bars, borderless)
                let vmW: Float = 24
                let vmRect = CGRect(x: CGFloat(rightEdge - vmW), y: CGFloat(cy + ch - 33), width: CGFloat(vmW), height: 22)
                VoiceModeView.drawAcousticBars(
                    ctx: ctx,
                    centerX: Float(vmRect.midX),
                    centerY: Float(vmRect.midY),
                    level: state.isSpeakingReply ? max(0.35, state.speakingAudioLevel) : 0.32,
                    time: state.isSpeakingReply ? Float(state.elapsedTime) : 0.4,
                    color: state.isSpeakingReply ? pal.skyTextPrimary : pal.skyTextMuted,
                    opacity: (state.isSpeakingReply ? 0.94 : 0.74) * pillContentReveal,
                    barWidth: 1.9,
                    barSpacing: 3.8,
                    maxBarHeight: 11.5
                )
                if pillContentReveal > 0.5 {
                    ctx.hitRegions.append(HitRegion(rectPt: vmRect, action: .enterVoiceMode, region: .composer))
                }
                rightEdge -= (vmW + 6)
                } // end !ambientVoiceMode

                let inputLeft = cx + 42
                let inputMaxW = max(60, rightEdge - inputLeft - 4)
                let inputRectPt = CGRect(x: CGFloat(inputLeft), y: CGFloat(cy + 12), width: CGFloat(inputMaxW), height: CGFloat(max(20, ch - 22)))
                computedComposerInputRectPt = inputRectPt

                let liveFinal = state.voiceLiveFinalText
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespaces)
                let liveVolatile = state.voiceLiveVolatileText
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespaces)
                let hasLiveVoiceTranscript = state.voiceRecording && (!liveFinal.isEmpty || !liveVolatile.isEmpty)

                let isAmbientIdleWhisper = (
                    ambientBlend > 0.5
                    && !state.voiceModeActive
                    && !hasDraft
                    && !state.voiceRecording
                    && !state.composerFocused
                    && (state.composerStatusNote == nil || state.elapsedTime >= state.composerStatusExpiry)
                )
                let ambientWhisper = isAmbientIdleWhisper ? ambientStatusCaption(for: state) : nil

                if hasLiveVoiceTranscript {
                    let vpX = Float(inputRectPt.minX)
                    let vpY = Float(inputRectPt.minY)
                    let vpW = max(32, Float(inputRectPt.width))
                    let vpH = max(18.5, Float(inputRectPt.height))
                    let liveClip = SIMD4<Float>(
                        (vpX - 2) * scale,
                        (vpY - 2) * scale,
                        (vpW + 4) * scale,
                        (vpH + 4) * scale
                    )
                    let fontSize: CGFloat = 13.5
                    let textY = vpY + 1.0

                    let finalSeg = (!liveFinal.isEmpty && !liveVolatile.isEmpty) ? (liveFinal + " ") : liveFinal
                    let finalW = finalSeg.isEmpty ? 0 : Float(atlas.measureWidth(text: finalSeg, role: .regular, sizePt: fontSize))
                    let volatileW = liveVolatile.isEmpty ? 0 : Float(atlas.measureWidth(text: liveVolatile, role: .italic, sizePt: fontSize))

                    if finalW + volatileW <= vpW {
                        var cursorX = vpX
                        if !finalSeg.isEmpty {
                            ctx.drawLine(
                                finalSeg,
                                x: cursorX, y: textY,
                                role: .regular, sizePt: fontSize,
                                color: pal.skyTextPrimary, opacity: pillContentReveal, clipPx: liveClip
                            )
                            cursorX += finalW
                        }
                        if !liveVolatile.isEmpty {
                            ctx.drawLine(
                                liveVolatile,
                                x: cursorX, y: textY,
                                role: .italic, sizePt: fontSize,
                                color: pal.skyTextMuted, opacity: 0.68 * pillContentReveal, clipPx: liveClip
                            )
                        }
                    } else {
                        let ellipsis = "… "
                        let ellipsisW = Float(atlas.measureWidth(text: ellipsis, role: .regular, sizePt: fontSize))
                        let availW = max(20, vpW - ellipsisW)
                        var cursorX = vpX

                        ctx.drawLine(
                            ellipsis,
                            x: cursorX, y: textY,
                            role: .regular, sizePt: fontSize,
                            color: pal.skyTextMuted, opacity: 0.55 * pillContentReveal, clipPx: liveClip
                        )
                        cursorX += ellipsisW

                        if volatileW >= availW {
                            let fittedVolatile = tailFitText(liveVolatile, role: .italic, sizePt: fontSize, maxWidthPt: availW, atlas: atlas)
                            if !fittedVolatile.isEmpty {
                                ctx.drawLine(
                                    fittedVolatile,
                                    x: cursorX, y: textY,
                                    role: .italic, sizePt: fontSize,
                                    color: pal.skyTextMuted, opacity: 0.68 * pillContentReveal, clipPx: liveClip
                                )
                            }
                        } else {
                            let remainingForFinal = availW - volatileW
                            if !finalSeg.isEmpty && remainingForFinal > 8 {
                                let fittedFinal = tailFitText(finalSeg, role: .regular, sizePt: fontSize, maxWidthPt: remainingForFinal, atlas: atlas)
                                if !fittedFinal.isEmpty {
                                    ctx.drawLine(
                                        fittedFinal,
                                        x: cursorX, y: textY,
                                        role: .regular, sizePt: fontSize,
                                        color: pal.skyTextPrimary, opacity: pillContentReveal, clipPx: liveClip
                                    )
                                    cursorX += Float(atlas.measureWidth(text: fittedFinal, role: .regular, sizePt: fontSize))
                                }
                            }
                            if !liveVolatile.isEmpty {
                                ctx.drawLine(
                                    liveVolatile,
                                    x: cursorX, y: textY,
                                    role: .italic, sizePt: fontSize,
                                    color: pal.skyTextMuted, opacity: 0.68 * pillContentReveal, clipPx: liveClip
                                )
                            }
                        }
                    }

                    computedCaretRectPt = .zero
                    computedClampedScrollY = 0
                    computedComposerLayout = nil
                    computedDesiredHeightPt = 44
                } else if let whisper = ambientWhisper, whisper.isNeedsYou {
                    // Ambient Floating Sky whisper-quiet needs-you status caption (clicking opens `.flow` cleanly)
                    let vpX = Float(inputRectPt.minX)
                    let vpY = Float(inputRectPt.minY)
                    let vpW = max(32, Float(inputRectPt.width))
                    let vpH = max(18.5, Float(inputRectPt.height))
                    let whisperClip = SIMD4<Float>(
                        (vpX - 2) * scale,
                        (vpY - 2) * scale,
                        (vpW + 4) * scale,
                        (vpH + 4) * scale
                    )
                    let dotSize: Float = 5.0
                    let dotY = cy + (ch - dotSize) * 0.5
                    ctx.addSolidRect(
                        x: vpX,
                        y: dotY,
                        w: dotSize,
                        h: dotSize,
                        radius: dotSize * 0.5,
                        fill: pal.warnAmber,
                        opacity: 0.94 * pillContentReveal,
                        clipPx: whisperClip
                    )
                    let textX = vpX + dotSize + 7.0
                    let maxTextW = CGFloat(max(24, vpW - (dotSize + 9.0)))
                    let fitted = atlas.truncateSingleLine(
                        text: whisper.text,
                        role: .medium,
                        sizePt: 12.6,
                        maxWidthPt: maxTextW
                    )
                    let textW = Float(atlas.measureWidth(text: fitted, role: .medium, sizePt: 12.6))
                    ctx.drawLine(
                        fitted,
                        x: textX,
                        y: cy + (ch - 15.2) * 0.5,
                        role: .medium,
                        sizePt: 12.6,
                        color: pal.skyTextPrimary,
                        opacity: 0.90 * pillContentReveal,
                        clipPx: whisperClip
                    )
                    if pillContentReveal > 0.5 {
                        let hitW = min(vpW + 8, (textX - vpX) + textW + 10)
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(vpX - 4), y: CGFloat(cy), width: CGFloat(hitW), height: CGFloat(ch)),
                            action: .toggleSlot(.flow),
                            accessibilityLabel: whisper.text
                        ))
                        let remX = vpX - 4 + hitW
                        let remW = (vpX + vpW + 4) - remX
                        if remW > 20 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(remX), y: CGFloat(cy), width: CGFloat(remW), height: CGFloat(ch)),
                                action: .focusComposer
                            ))
                        }
                    }
                    computedCaretRectPt = .zero
                    computedClampedScrollY = 0
                    computedComposerLayout = nil
                    computedDesiredHeightPt = 44
                } else {
                    let placeholder = Self.resolvedComposerPlaceholder(
                        state: state,
                        ambientBlend: ambientBlend,
                        ambientWhisper: ambientWhisper
                    )

                    let voicePlaceholderCol = mixColor(
                        SIMD4<Float>(1.0, 0.72, 0.64, 0.94),
                        SIMD4<Float>(0.76, 0.24, 0.18, 0.92),
                        light
                    )
                    let useCoralPlaceholder = (state.voiceModeActive && state.voiceModeErrorMessage != nil)
                        || (state.voiceRecording && state.voiceCaptureActive)
                    let editorResult = TextEditorRenderer.render(
                        ctx: ctx,
                        editor: state.composerEditor,
                        viewportRectPt: inputRectPt,
                        placeholder: placeholder,
                        placeholderColor: useCoralPlaceholder ? voicePlaceholderCol : pal.skyTextMuted,
                        placeholderOpacity: (useCoralPlaceholder ? 0.95 : 0.78) * pillContentReveal,
                        focused: state.composerFocused,
                        caretBlinkVisible: state.caretBlinkVisible,
                        role: .regular,
                        fontSizePt: 13.5,
                        lineHeightPt: 18.5
                    )
                    computedCaretRectPt = editorResult.caretRectPt
                    computedClampedScrollY = editorResult.clampedScrollY
                    computedComposerLayout = editorResult.layout
                    computedDesiredHeightPt = state.composerEditor.isEmpty
                        ? 44
                        : min(124, max(44, CGFloat(editorResult.layout.totalHeightPt) + 25.5))
                }

                if pillContentReveal > 0.5 && !(ambientWhisper?.isNeedsYou ?? false) {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(inputLeft - 4), y: CGFloat(cy), width: CGFloat(inputMaxW + 8), height: CGFloat(ch)),
                        action: .focusComposer,
                        region: .composer
                    ))
                }

            }

            // Surface transient status/permission whispers (e.g. empty clipboard, Screen Recording denial,
            // "Draw on screen · Esc to cancel", or "Snapped Safari") above the orb/capsule whenever the
            // composer holds a draft OR the orb is tucked so user feedback is NEVER silently dropped!
            let effectiveToastNote = Self.resolvedAmbientToastNote(state: state)
            if let statusNote = effectiveToastNote,
               (state.desktopInkDrawingActive || !state.composerEditor.isEmpty || pillContentReveal <= 0.5),
               !state.isRepositioningAmbientOrb {
                let maxToastW = min(max(80, windowW - 24), max(280, cw - 20))
                let noteText = atlas.truncateSingleLine(
                    text: statusNote,
                    role: .medium,
                    sizePt: 11.0,
                    maxWidthPt: CGFloat(max(60, maxToastW - 20))
                )
                let noteW = Float(atlas.measureWidth(text: noteText, role: .medium, sizePt: 11.0)) + 20
                let noteH: Float = 22
                let rawNoteX = cx + (cw - noteW) * 0.5
                let noteX = max(12, min(max(12, windowW - noteW - 12), rawNoteX))
                let aboveY = cy - pendingAttachmentStripH - noteH - 8
                let noteY = (aboveY >= 12) ? aboveY : (cy + ch + 8)
                let toastAlpha: Float = (pillContentReveal <= 0.5) ? 0.96 : pillContentReveal
                let toastFill = mixColor(
                    SIMD4<Float>(0.10, 0.11, 0.14, 0.90),
                    SIMD4<Float>(0.96, 0.96, 0.98, 0.94),
                    light
                )
                ctx.addSolidRect(
                    x: noteX, y: noteY, w: noteW, h: noteH, radius: 11,
                    fill: toastFill, border: .zero, borderWidth: 0,
                    opacity: toastAlpha
                )
                ctx.drawLine(
                    noteText,
                    x: noteX + 10,
                    y: noteY + 4.5,
                    role: .medium,
                    sizePt: 11.0,
                    color: pal.textSecondary,
                    opacity: toastAlpha
                )
            }
        }

        // 5G. Compact Top-Right Liquid Glass Telemetry & Quota Usage-Pace Popover (toggled via the 3-bar top-right icon or Cmd+I)
        if state.showHud && workspaceAlpha > 0.05 {
            let hz = state.lastPresentedIntervalMs > 0.1 ? Int((1000.0 / state.lastPresentedIntervalMs).rounded()) : 120
            var rows: [(String, String)] = [
                ("Refresh", "\(hz) Hz"),
                ("Frame", String(format: "%.2f ms", state.lastPresentedIntervalMs)),
                ("GPU", String(format: "%.2f ms", state.lastGpuTimeMs)),
                ("Idle sleeps", "\(state.idleSuspensionCount)")
            ]
            if state.osrFramesReceived > 0 {
                rows.append(("Web frames", "\(state.osrFramesReceived)"))
            }
            if let affectSrc = state.lastAffectSource {
                let shortSrc: String
                switch affectSrc {
                case "foundation_models": shortSrc = "Apple FM"
                case "nl_embedding":      shortSrc = "NLEmbed"
                default:                  shortSrc = "Reflex"
                }
                rows.append(("Affect", String(format: "%@ · %.1f ms", shortSrc, state.lastAffectLatencyMs)))
            }
            let moodVal = state.decayedMoodValence()
            if abs(moodVal) > 0.05 {
                rows.append(("Mood", String(format: "%+.2f", moodVal)))
            }

            // Build concise quota entries when live provider quota windows exist
            struct QuotaDisplayGroup {
                let providerLabel: String
                let windows: [QuotaWindowModel]
            }
            let quotaGroups: [QuotaDisplayGroup] = state.providerQuotas.compactMap { q in
                if !q.windows.isEmpty {
                    return QuotaDisplayGroup(providerLabel: q.displayLabel, windows: Array(q.windows.prefix(3)))
                }
                if q.remainingPercent != nil || q.status != "unknown" {
                    let fallbackWin = QuotaWindowModel(
                        label: "Usage",
                        remainingPercent: q.remainingPercent,
                        resetsAt: q.resetsAt,
                        status: q.status
                    )
                    return QuotaDisplayGroup(providerLabel: q.displayLabel, windows: [fallbackWin])
                }
                return nil
            }

            let hasQuotas = !quotaGroups.isEmpty
            let popW: Float = hasQuotas
                ? min(max(248, windowW - 36), 276)
                : ((state.lastAffectSource != nil) ? 208 : 188)
            let rowH: Float = 22
            let padX: Float = 14
            let padY: Float = 12
            let innerW = popW - padX * 2

            var quotaBlockH: Float = 0
            if hasQuotas {
                for (gIdx, grp) in quotaGroups.enumerated() {
                    if gIdx > 0 { quotaBlockH += 8 }
                    quotaBlockH += 17 // provider label
                    for win in grp.windows {
                        quotaBlockH += 24.5
                        if let pl = win.pace?.paceLabel, !pl.isEmpty {
                            quotaBlockH += 14.0
                        }
                        quotaBlockH += 5.0
                    }
                }
                quotaBlockH += 10 // hairline gap before perf rows
            }

            let popH: Float = padY * 2 + quotaBlockH + Float(rows.count) * rowH
            let hasNotchBand = (state.safeArea.top >= 24 && state.safeArea.topCutoutRectPt.width > 20)
            let popX = max(16, windowW - popW - 18)
            let popY: Float = (hasNotchBand ? max(32, state.safeArea.top) : (menuReveal > 0.05 ? 36 : 10)) + 8

            ctx.addShadowRect(
                x: popX, y: popY, w: popW, h: popH,
                radius: 16, spread: 22, opacity: mixFloat(0.28, 0.14, light) * workspaceAlpha,
                offsetY: 6.5, hollow: true
            )
            ctx.addSkyGlassRect(
                x: popX, y: popY, w: popW, h: popH, radius: 16,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
                opacity: 0.96 * workspaceAlpha, glassStrength: 1.0
            )
            let popClip = SIMD4<Float>(popX * scale, popY * scale, popW * scale, popH * scale)

            var ry = popY + padY
            if hasQuotas {
                for (gIdx, grp) in quotaGroups.enumerated() {
                    if gIdx > 0 { ry += 8 }
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: grp.providerLabel, role: .semibold, sizePt: 11.4, maxWidthPt: CGFloat(innerW)),
                        x: popX + padX, y: ry,
                        role: .semibold, sizePt: 11.4,
                        color: pal.skyTextPrimary, opacity: 0.95 * workspaceAlpha,
                        clipPx: popClip
                    )
                    ry += 17
                    for win in grp.windows {
                        let usedH = UIPrimitives.drawQuotaWindowBar(
                            ctx: ctx,
                            window: win,
                            x: popX + padX,
                            y: ry,
                            width: innerW,
                            opacity: workspaceAlpha,
                            clipPx: popClip
                        )
                        ry += usedH + 5.0
                    }
                }
                UIPrimitives.drawSettingsRowDivider(
                    ctx: ctx,
                    x: popX + padX,
                    y: ry + 2,
                    w: innerW,
                    opacity: workspaceAlpha * 0.9,
                    clipPx: popClip
                )
                ry += 10
            }

            for (label, value) in rows {
                ctx.drawLine(
                    label,
                    x: popX + padX, y: ry + 3.5,
                    role: .regular, sizePt: 11.5,
                    color: pal.skyTextMuted, opacity: 0.85 * workspaceAlpha,
                    clipPx: popClip
                )
                let valW = Float(atlas.measureWidth(text: value, role: .monoMedium, sizePt: 11.0))
                ctx.drawLine(
                    value,
                    x: popX + popW - padX - valW, y: ry + 4.0,
                    role: .monoMedium, sizePt: 11.0,
                    color: pal.skyTextPrimary, opacity: 0.95 * workspaceAlpha,
                    clipPx: popClip
                )
                ry += rowH
            }
            ctx.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(popX), y: CGFloat(popY), width: CGFloat(popW), height: CGFloat(popH)),
                action: .executePaletteItem(.toggleHud),
                accessibilityLabel: "Dismiss Telemetry & Usage HUD",
                controlKey: "hud-popover:dismiss",
                region: .topBar
            ))
        }

        return ComposerRenderOutput(
            inputRectPt: computedComposerInputRectPt,
            caretRectPt: computedCaretRectPt,
            desiredHeightPt: computedDesiredHeightPt,
            clampedScrollY: computedClampedScrollY,
            layout: computedComposerLayout,
            findBarRectPt: computedFindBarRectPt
        )
    }

    /// Resolves the single composer input placeholder string cleanly (never duplicating Liquid Ink's floating whisper pill).
    public static func resolvedComposerPlaceholder(
        state: WorkspaceState,
        ambientBlend: Float,
        ambientWhisper: (text: String, isNeedsYou: Bool)? = nil
    ) -> String {
        if state.desktopPilotActive {
            if let note = state.composerStatusNote?.trimmingCharacters(in: .whitespacesAndNewlines),
               !note.isEmpty,
               state.elapsedTime < state.composerStatusExpiry {
                return note
            }
            let live = state.desktopPilotLiveText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !live.isEmpty {
                return live
            }
            return "Pilot · listening"
        }
        if state.voiceModeActive && ambientBlend > 0.5 {
            if let err = state.voiceModeErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !err.isEmpty {
                return err
            }
            if let note = state.composerStatusNote?.trimmingCharacters(in: .whitespacesAndNewlines),
               !note.isEmpty,
               state.elapsedTime < state.composerStatusExpiry {
                return note
            }
            if !state.pendingRequests.isEmpty || state.livePendingCount > 0 {
                return "Waiting for approval"
            }
            if state.isSpeakingReply {
                return "\(state.voiceReplyPersona.displayName) is speaking…"
            }
            if state.livePhase == "working" || state.livePhase == "starting" {
                return "Thinking…"
            }
            if state.voiceModeMuted {
                return "Muted · tap orb"
            }
            if state.voiceRecording && !state.voiceCaptureActive {
                let setup = state.voiceModeSetupStatus?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (setup?.isEmpty == false) ? setup! : "Connecting…"
            }
            if state.voiceRecording && state.voiceCaptureActive {
                if let setup = state.voiceModeSetupStatus?.trimmingCharacters(in: .whitespacesAndNewlines), !setup.isEmpty {
                    return "Listening · \(setup)"
                }
                return "Listening…"
            }
            if let setup = state.voiceModeSetupStatus?.trimmingCharacters(in: .whitespacesAndNewlines), !setup.isEmpty {
                return setup
            }
            return "Ready · tap mic"
        }
        if state.voiceRecording {
            if !state.voiceCaptureActive {
                let setup = state.voiceModeSetupStatus?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (setup?.isEmpty == false) ? setup! : "Connecting…"
            }
            return "Listening… speak your prompt"
        }
        if let note = state.composerStatusNote, state.elapsedTime < state.composerStatusExpiry {
            return note
        }
        if let whisper = ambientWhisper {
            return whisper.text
        }
        if state.activeSession != nil && !state.entries.isEmpty {
            return "Ask Ari…"
        }
        return "Ask Ari anything…"
    }

    /// Resolves the single floating whisper toast pill shown above the orb/capsule (including Liquid Ink).
    public static func resolvedAmbientToastNote(state: WorkspaceState) -> String? {
        if state.desktopInkDrawingActive {
            return "Draw on screen · Esc to cancel"
        }
        if let note = state.composerStatusNote, !note.isEmpty, state.elapsedTime < state.composerStatusExpiry {
            return note
        }
        return nil
    }

    // MARK: - Living Companion Orb Quick-Actions Popover

    /// Renders a compact Apple Liquid Glass (`mode == 1`, `borderWidth: 0` interior rows) quick-actions popover
    /// anchored beside the Living Companion Orb, strictly clamped inside the window viewport (`inset 12pt`)
    /// with a full-viewport click-absorbing backdrop so clicks never pass through to chat or artifacts underneath.
    @discardableResult
    public static func renderOrbQuickMenu(
        ctx: RenderContext,
        state: WorkspaceState,
        capsuleRect: CGRect,
        windowW: Float,
        windowH: Float,
        workspaceAlpha: Float
    ) -> CGRect {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let light = ctx.light

        let prevLayer = ctx.activeLayer
        ctx.activeLayer = .skyTop
        defer { ctx.activeLayer = prevLayer }

        let inset: Float = min(12.0, max(4.0, min(windowW, windowH) * 0.06))
        let maxAvailW = max(80.0, windowW - inset * 2.0)
        let maxAvailH = max(80.0, windowH - inset * 2.0)
        let popW: Float = min(232.0, maxAvailW)
        let rowCount: Int = 4
        let padY: Float = min(6.0, max(2.0, maxAvailH * 0.04))
        let rowH: Float = min(32.0, max(16.0, (maxAvailH - padY * 2.0) / Float(rowCount)))
        let popH: Float = min(maxAvailH, padY * 2.0 + Float(rowCount) * rowH)

        let orbCenter = state.lastSkyOrbCenterPt ?? CGPoint(x: capsuleRect.minX + 22, y: capsuleRect.midY)
        let orbSize = max(20.0, state.lastSkyOrbSizePt)
        let orbRadius = orbSize * 0.5

        let desiredX: Float
        let desiredY: Float
        if orbSize > 48.0 {
            // Hero Companion Orb: anchor cleanly beside right edge (flip left if overflowing)
            let rightCandidate = Float(orbCenter.x) + orbRadius + 14.0
            if rightCandidate + popW <= windowW - inset {
                desiredX = rightCandidate
            } else {
                desiredX = Float(orbCenter.x) - orbRadius - 14.0 - popW
            }
            desiredY = Float(orbCenter.y) - popH * 0.5
        } else {
            // Sky Capsule Orb: anchor cleanly above the orb & capsule left edge
            desiredX = Float(orbCenter.x) - 16.0
            desiredY = Float(capsuleRect.minY) - popH - 10.0
        }

        let maxX = max(inset, windowW - popW - inset)
        let maxY = max(inset, windowH - popH - inset)
        let popX = max(inset, min(maxX, desiredX))
        let popY = max(inset, min(maxY, desiredY))
        let popRect = CGRect(x: CGFloat(popX), y: CGFloat(popY), width: CGFloat(popW), height: CGFloat(popH))
        let popClip = SIMD4<Float>(popX * scale, popY * scale, popW * scale, popH * scale)

        // 1. Click-absorbing full-viewport backdrop hit region (dismisses popover on click-outside; blocks pass-through!)
        ctx.hitRegions.append(HitRegion(
            rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
            action: .dismissOrbQuickMenu,
            accessibilityLabel: "Dismiss Companion quick actions",
            controlKey: "orb-quick:scrim",
            region: .popover
        ))

        // 2. Apple Liquid Glass (`mode == 1`) popover shell with soft ambient lift shadow
        ctx.addShadowRect(
            x: popX, y: popY, w: popW, h: popH,
            radius: 14, spread: 24, opacity: mixFloat(0.32, 0.14, light) * workspaceAlpha,
            offsetY: 6.5, hollow: true
        )
        ctx.addSkyGlassRect(
            x: popX, y: popY, w: popW, h: popH,
            radius: 14,
            fill: pal.glassFill,
            border: pal.glassBorder,
            borderWidth: 1.0,
            opacity: 0.98 * workspaceAlpha,
            glassStrength: 1.0
        )

        enum RowTrailing {
            case none
            case flowBadge(count: Int, needsYou: Bool)
            case quietText(String)
            case toggleBadge(on: Bool)
            case swatch(SIMD4<Float>)
        }

        let flowNeedsYou = state.flowNeedsYouCount
        let flowTrailing: RowTrailing = {
            if flowNeedsYou > 0 {
                return .flowBadge(count: flowNeedsYou, needsYou: true)
            }
            if let snap = state.effectiveFlowSnapshot, !snap.decisions.isEmpty {
                return .flowBadge(count: snap.decisions.count, needsYou: false)
            }
            return .none
        }()

        let rows: [(label: String, trailing: RowTrailing, action: HitAction, axLabel: String)] = [
            ("Tasks", flowTrailing, .toggleSlot(.flow), "Open Tasks"),
            ("Voice", .quietText(state.voiceReplyPersona.displayName), .enterVoiceMode, "Start Voice Mode"),
            ("Follow", .toggleBadge(on: state.followProofEnabled), .toggleFollowProof, state.followProofEnabled ? "Follow On" : "Follow Off"),
            ("Companion settings", .none, .openCompanionSettings, "Open Companion Settings")
        ]

        let hoverFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.095),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.075),
            light
        )
        let onPillFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.145),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.11),
            light
        )

        for (idx, row) in rows.enumerated() {
            let ry = popY + padY + Float(idx) * rowH
            let rowRect = CGRect(
                x: CGFloat(popX + 6),
                y: CGFloat(ry),
                width: CGFloat(max(40, popW - 12)),
                height: CGFloat(rowH)
            )
            let isHovered = state.hoverPointPt.map { rowRect.contains($0) } ?? false
            if isHovered {
                ctx.addSolidRect(
                    x: Float(rowRect.minX), y: Float(rowRect.minY) + 1,
                    w: Float(rowRect.width), h: rowH - 2,
                    radius: 8, fill: hoverFill,
                    border: .zero, borderWidth: 0,
                    opacity: workspaceAlpha, clipPx: popClip
                )
            }

            // Right-aligned quiet indicator
            var rightReserve: Float = 14
            switch row.trailing {
            case .none:
                break
            case .flowBadge(let count, let needsYou):
                let countStr = "\(count)"
                let countW = Float(atlas.measureWidth(text: countStr, role: .medium, sizePt: 11.2))
                let countX = popX + popW - 14 - countW
                ctx.drawLine(
                    countStr,
                    x: countX, y: ry + 9.0,
                    role: .medium, sizePt: 11.2,
                    color: pal.skyTextMuted, opacity: 0.88 * workspaceAlpha, clipPx: popClip
                )
                rightReserve += countW + 8
                if needsYou {
                    let dotSz: Float = 5.5
                    ctx.addSolidRect(
                        x: countX - dotSz - 6.0, y: ry + (rowH - dotSz) * 0.5,
                        w: dotSz, h: dotSz, radius: dotSz * 0.5,
                        fill: pal.warnAmber, opacity: 0.94 * workspaceAlpha, clipPx: popClip
                    )
                    rightReserve += dotSz + 8
                }
            case .quietText(let text):
                let tw = Float(atlas.measureWidth(text: text, role: .regular, sizePt: 11.2))
                ctx.drawLine(
                    text,
                    x: popX + popW - 14 - tw, y: ry + 9.0,
                    role: .regular, sizePt: 11.2,
                    color: pal.skyTextMuted, opacity: 0.78 * workspaceAlpha, clipPx: popClip
                )
                rightReserve += tw + 8
            case .toggleBadge(let isOn):
                let badgeStr = isOn ? "On" : "Off"
                let role: FontRole = isOn ? .medium : .regular
                let bw = Float(atlas.measureWidth(text: badgeStr, role: role, sizePt: 11.0))
                if isOn {
                    let pillW = bw + 12
                    let pillH: Float = 18
                    let px = popX + popW - 12 - pillW
                    let py = ry + (rowH - pillH) * 0.5
                    ctx.addSolidRect(
                        x: px, y: py, w: pillW, h: pillH,
                        radius: 9, fill: onPillFill,
                        border: .zero, borderWidth: 0,
                        opacity: workspaceAlpha, clipPx: popClip
                    )
                    ctx.drawLine(
                        badgeStr,
                        x: px + 6, y: py + 2.5,
                        role: role, sizePt: 11.0,
                        color: pal.skyTextPrimary, opacity: 0.95 * workspaceAlpha, clipPx: popClip
                    )
                    rightReserve += pillW + 8
                } else {
                    ctx.drawLine(
                        badgeStr,
                        x: popX + popW - 14 - bw, y: ry + 9.0,
                        role: role, sizePt: 11.0,
                        color: pal.skyTextMuted, opacity: 0.72 * workspaceAlpha, clipPx: popClip
                    )
                    rightReserve += bw + 8
                }
            case .swatch(let col):
                let sz: Float = 8.0
                ctx.addSolidRect(
                    x: popX + popW - 14 - sz, y: ry + (rowH - sz) * 0.5,
                    w: sz, h: sz, radius: sz * 0.5,
                    fill: col, border: .zero, borderWidth: 0,
                    opacity: 0.94 * workspaceAlpha, clipPx: popClip
                )
                rightReserve += sz + 10
            }

            let labelMaxW = CGFloat(max(40, popW - 22 - rightReserve))
            let fittedLabel = atlas.truncateSingleLine(
                text: row.label,
                role: .medium,
                sizePt: 12.5,
                maxWidthPt: labelMaxW
            )
            ctx.drawLine(
                fittedLabel,
                x: popX + 14, y: ry + 8.5,
                role: .medium, sizePt: 12.5,
                color: pal.skyTextPrimary, opacity: 0.96 * workspaceAlpha, clipPx: popClip
            )

            let rowSemantics: ControlSemantics = {
                if case .toggleFollowProof = row.action {
                    return .switchToggle(isOn: state.followProofEnabled)
                }
                return .menuItem(checked: false)
            }()
            ctx.hitRegions.append(HitRegion(
                rectPt: rowRect,
                action: row.action,
                accessibilityLabel: row.axLabel,
                region: .popover,
                semantics: rowSemantics
            ))
        }

        return popRect
    }

    // MARK: - Live `@` Mention Autocomplete Popover & Whisper Indicator Chip

    /// Renders the floating Apple Liquid Glass `@` mention autocomplete popover directly above the
    /// Sky Capsule composer (strictly clamped onscreen; `44pt` tall rows on touch/iPhone portrait & landscape,
    /// `34pt` on Mac; smooth scrolling across all 10 candidates; full-shell click-absorbing hit region).
    @discardableResult
    public static func renderMentionAutocompletePopover(
        ctx: RenderContext,
        state: WorkspaceState,
        capsuleRect: CGRect,
        pendingAttachmentStripH: Float,
        windowW: Float,
        windowH: Float,
        safeTopPt: Float,
        isCompactPhone: Bool,
        isTouchLayout: Bool = false,
        workspaceAlpha: Float
    ) -> CGRect? {
        guard workspaceAlpha > 0.5,
              state.isMentionPopupEffectivelyVisible,
              let match = state.activeMentionAutocomplete,
              !match.candidates.isEmpty else {
            state.mentionPopupMaxScrollY = 0
            return nil
        }

        let pal = ctx.pal
        let mPal = InlineMentionVisualPalette.resolve(light: ctx.light)
        let atlas = ctx.atlas
        let scale = ctx.scale
        let light = ctx.light
        let touchSized = isTouchLayout || isCompactPhone

        let prevLayer = ctx.activeLayer
        ctx.activeLayer = .skyTop
        defer { ctx.activeLayer = prevLayer }

        let inset: Float = 12.0
        let padY: Float = 6.0
        let rowH: Float = touchSized ? 44.0 : 34.0
        let anchorBottomY = Float(capsuleRect.minY) - pendingAttachmentStripH - 8.0
        let minTopY = max(inset, safeTopPt + 8.0)
        let availH = max(rowH + padY * 2, anchorBottomY - minTopY)
        let maxVisibleRows = max(1, min(6, min(match.candidates.count, Int(floor((availH - padY * 2) / rowH)))))

        let selectedIdx = max(0, min(match.candidates.count - 1, state.mentionPopupSelectedIndex))
        let totalListH = Float(match.candidates.count) * rowH
        let viewportListH = Float(maxVisibleRows) * rowH
        let maxScrollY = max(0.0, totalListH - viewportListH)
        state.mentionPopupMaxScrollY = maxScrollY
        let scrollY = max(0.0, min(maxScrollY, state.mentionPopupScrollY))
        state.mentionPopupScrollY = scrollY

        let desiredW: Float = isCompactPhone
            ? min(Float(capsuleRect.width), max(220.0, windowW - inset * 2))
            : min(356.0, max(272.0, Float(capsuleRect.width)))
        let popW = min(desiredW, max(160.0, windowW - inset * 2))
        let popH = padY * 2 + viewportListH
        let popX = max(inset, min(max(inset, windowW - popW - inset), Float(capsuleRect.minX)))
        let popY = max(minTopY, anchorBottomY - popH)
        let popRect = CGRect(x: CGFloat(popX), y: CGFloat(popY), width: CGFloat(popW), height: CGFloat(popH))
        let listViewportRect = CGRect(
            x: CGFloat(popX),
            y: CGFloat(popY + padY),
            width: CGFloat(popW),
            height: CGFloat(viewportListH)
        )
        let listClip = SIMD4<Float>(
            Float(listViewportRect.minX) * scale,
            Float(listViewportRect.minY) * scale,
            Float(listViewportRect.width) * scale,
            Float(listViewportRect.height) * scale
        )

        // Elevated Apple Liquid Glass (`mode == 1`) popover shell with soft ambient lift shadow
        ctx.addShadowRect(
            x: popX, y: popY, w: popW, h: popH,
            radius: 14, spread: 24,
            opacity: mixFloat(0.34, 0.14, light) * workspaceAlpha,
            offsetY: 6.5, hollow: true
        )
        ctx.addSkyGlassRect(
            x: popX, y: popY, w: popW, h: popH,
            radius: 14,
            fill: pal.glassFill,
            border: pal.glassBorder,
            borderWidth: 1.0,
            opacity: 0.98 * workspaceAlpha,
            glassStrength: 1.0
        )

        // Full-shell click-absorbing hit region registered BEFORE candidate rows so tapping outer padding
        // or edges NEVER passes through to occluded approval/chat controls underneath!
        ctx.hitRegions.append(HitRegion(
            rectPt: popRect,
            action: .inlineMentionAction(.consumeBackdrop),
            accessibilityLabel: "Mention autocomplete menu",
            region: .popover
        ))

        for (absoluteIdx, candidate) in match.candidates.enumerated() {
            let ry = popY + padY + Float(absoluteIdx) * rowH - scrollY
            let rowBottom = ry + rowH
            if rowBottom < popY + padY - 2.0 || ry > popY + padY + viewportListH + 2.0 {
                continue
            }
            let rowRect = CGRect(
                x: CGFloat(popX + 6),
                y: CGFloat(ry),
                width: CGFloat(max(44, popW - 12)),
                height: CGFloat(rowH)
            )
            let isSelected = (absoluteIdx == selectedIdx)
            let isHovered = state.hoverPointPt.map { rowRect.contains($0) && listViewportRect.contains($0) } ?? false
            if isSelected || isHovered {
                ctx.addSolidRect(
                    x: Float(rowRect.minX), y: Float(rowRect.minY) + 1.5,
                    w: Float(rowRect.width), h: rowH - 3.0,
                    radius: 9.0, fill: mPal.popoverRowHoverFill,
                    border: .zero, borderWidth: 0,
                    opacity: workspaceAlpha, clipPx: listClip
                )
            }

            // Quiet semantic accent dot on left of row
            let dotCol = InlineMentionVisualPalette.accentHairlineColor(for: candidate.backend, status: "completed", light: light)
            let dotSz: Float = 5.5
            ctx.addSolidRect(
                x: popX + 16, y: ry + (rowH - dotSz) * 0.5,
                w: dotSz, h: dotSz, radius: dotSz * 0.5,
                fill: dotCol, border: .zero, borderWidth: 0,
                opacity: workspaceAlpha * 0.95, clipPx: listClip
            )

            let handleFontPt: CGFloat = touchSized ? 13.0 : 12.4
            let subFontPt: CGFloat = touchSized ? 11.4 : 11.0
            let handleX = popX + 28
            let rightPad: Float = 16
            let rawHandleW = Float(atlas.measureWidth(text: candidate.handle, role: .semibold, sizePt: handleFontPt))
            let maxSubW = max(0.0, popW - (handleX - popX) - rawHandleW - rightPad - 14.0)
            let fittedSub: String = maxSubW > 42.0
                ? atlas.truncateSingleLine(text: candidate.subtitle, role: .regular, sizePt: subFontPt, maxWidthPt: CGFloat(maxSubW))
                : ""
            let subW = fittedSub.isEmpty ? 0.0 : Float(atlas.measureWidth(text: fittedSub, role: .regular, sizePt: subFontPt))
            let handleMaxW = max(56.0, popW - (handleX - popX) - subW - rightPad - 12.0)

            let fittedHandle = atlas.truncateSingleLine(
                text: candidate.handle,
                role: .semibold,
                sizePt: handleFontPt,
                maxWidthPt: CGFloat(handleMaxW)
            )
            ctx.drawLine(
                fittedHandle,
                x: handleX, y: ry + (rowH - Float(handleFontPt) - 2.6) * 0.5,
                role: .semibold, sizePt: handleFontPt,
                color: mPal.primaryInk, opacity: workspaceAlpha, clipPx: listClip
            )

            if !fittedSub.isEmpty {
                ctx.drawLine(
                    fittedSub,
                    x: popX + popW - rightPad - subW,
                    y: ry + (rowH - Float(subFontPt) - 2.4) * 0.5,
                    role: .regular, sizePt: subFontPt,
                    color: mPal.mutedInk, opacity: workspaceAlpha, clipPx: listClip
                )
            }

            let clippedRow = rowRect.intersection(listViewportRect)
            let minHitH: CGFloat = touchSized ? 43.9 : 16.0
            if !clippedRow.isNull && clippedRow.height >= minHitH && clippedRow.width >= 44.0 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: clippedRow,
                    action: .inlineMentionAction(.selectAutocomplete(handle: candidate.handle)),
                    accessibilityLabel: "Mention \(candidate.handle), \(candidate.subtitle)",
                    region: .popover,
                    semantics: .menuItem(checked: isSelected)
                ))
            }
        }

        return popRect
    }

    /// Renders the whisper-quiet 1-line inline mention indicator strip (OR session-scoped failed-draft recovery strip)
    /// directly above the composer, with a full-footprint click-absorbing hit region so occluded controls underneath
    /// can NEVER receive click-throughs!
    @discardableResult
    public static func renderMentionWhisperChip(
        ctx: RenderContext,
        state: WorkspaceState,
        capsuleRect: CGRect,
        pendingAttachmentStripH: Float,
        windowW: Float,
        isCompactPhone: Bool,
        isTouchLayout: Bool = false,
        workspaceAlpha: Float
    ) -> CGRect? {
        guard workspaceAlpha > 0.5,
              !state.isMentionPopupEffectivelyVisible,
              !state.showOrbQuickMenu,
              !state.newSessionSheet.isOpen,
              !state.pairHostSheet.isOpen,
              !state.goalLauncherSheet.isOpen else {
            return nil
        }

        let parsed = state.activeLeadingMentionParse
        let failedDraft = (parsed == nil) ? state.activeFailedMentionDraft : nil
        guard parsed != nil || failedDraft != nil else { return nil }

        let mPal = InlineMentionVisualPalette.resolve(light: ctx.light)
        let atlas = ctx.atlas
        let scale = ctx.scale
        let light = ctx.light
        let touchSized = isTouchLayout || isCompactPhone

        let prevLayer = ctx.activeLayer
        ctx.activeLayer = .skyTop
        defer { ctx.activeLayer = prevLayer }

        let hitH: Float = touchSized ? 44.0 : 28.0
        let visualH: Float = touchSized ? 36.0 : 28.0
        let stripW = min(Float(capsuleRect.width), max(200.0, windowW - 24.0))
        let stripX = max(12.0, min(max(12.0, windowW - stripW - 12.0), Float(capsuleRect.minX)))
        let stripHitY = Float(capsuleRect.minY) - pendingAttachmentStripH - hitH - (touchSized ? 4.0 : 8.0)
        let stripVisualY = stripHitY + (hitH - visualH) * 0.5
        let stripRect = CGRect(x: CGFloat(stripX), y: CGFloat(stripHitY), width: CGFloat(stripW), height: CGFloat(hitH))
        let stripClip = SIMD4<Float>(stripX * scale, stripVisualY * scale, stripW * scale, visualH * scale)

        // Borderless tonal strip (`borderWidth: 0`)
        ctx.addSolidRect(
            x: stripX, y: stripVisualY, w: stripW, h: visualH,
            radius: 11.0, fill: mPal.chipFill, border: .zero, borderWidth: 0,
            opacity: workspaceAlpha, clipPx: stripClip
        )

        // P0: Full-footprint click-absorbing hit region registered BEFORE strip buttons so clicks on
        // the strip body can NEVER fall through to an approval Allow button or chat control underneath!
        ctx.hitRegions.append(HitRegion(
            rectPt: stripRect,
            action: .inlineMentionAction(.consumeBackdrop),
            accessibilityLabel: failedDraft != nil ? "Failed mention recovery bar" : "Inline mention indicator",
            region: .composer
        ))

        let fontPt: CGFloat = touchSized ? 11.4 : 11.2

        if let failed = failedDraft {
            // Session-scoped failed-draft recovery strip (`Retry`, `Restore`, `×`) preserving stable clientId!
            var rightX = stripX + stripW - 4.0
            let dismissW: Float = touchSized ? 44.0 : 24.0
            let dismissRect = CGRect(x: CGFloat(rightX - dismissW), y: CGFloat(stripHitY), width: CGFloat(dismissW), height: CGFloat(hitH))
            let xw = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 13.0))
            ctx.drawLine("×", x: Float(dismissRect.minX) + (dismissW - xw) * 0.5, y: stripVisualY + (visualH - 15.0) * 0.5, role: .medium, sizePt: 13.0, color: mPal.mutedInk, opacity: workspaceAlpha, clipPx: stripClip)
            ctx.hitRegions.append(HitRegion(rectPt: dismissRect, action: .inlineMentionAction(.dismissFailedDraft), accessibilityLabel: "Dismiss failed mention notice", region: .composer))
            rightX -= (dismissW + 2.0)

            let restoreLbl = "Restore"
            let restoreW = max(touchSized ? 44.0 : 52.0, Float(atlas.measureWidth(text: restoreLbl, role: .medium, sizePt: fontPt)) + 14.0)
            let restoreRect = CGRect(x: CGFloat(rightX - restoreW), y: CGFloat(stripHitY), width: CGFloat(restoreW), height: CGFloat(hitH))
            let rlw = Float(atlas.measureWidth(text: restoreLbl, role: .medium, sizePt: fontPt))
            ctx.drawLine(restoreLbl, x: Float(restoreRect.minX) + (restoreW - rlw) * 0.5, y: stripVisualY + (visualH - Float(fontPt) - 2.4) * 0.5, role: .medium, sizePt: fontPt, color: mPal.secondaryInk, opacity: workspaceAlpha, clipPx: stripClip)
            ctx.hitRegions.append(HitRegion(rectPt: restoreRect, action: .inlineMentionAction(.restoreFailedDraft), accessibilityLabel: "Restore failed mention draft", region: .composer))
            rightX -= (restoreW + 4.0)

            let retryLbl = "Retry"
            let retryW = max(touchSized ? 44.0 : 48.0, Float(atlas.measureWidth(text: retryLbl, role: .semibold, sizePt: fontPt)) + 14.0)
            let retryRect = CGRect(x: CGFloat(rightX - retryW), y: CGFloat(stripHitY), width: CGFloat(retryW), height: CGFloat(hitH))
            let rtw = Float(atlas.measureWidth(text: retryLbl, role: .semibold, sizePt: fontPt))
            ctx.drawLine(retryLbl, x: Float(retryRect.minX) + (retryW - rtw) * 0.5, y: stripVisualY + (visualH - Float(fontPt) - 2.4) * 0.5, role: .semibold, sizePt: fontPt, color: mPal.primaryInk, opacity: workspaceAlpha, clipPx: stripClip)
            ctx.hitRegions.append(HitRegion(rectPt: retryRect, action: .inlineMentionAction(.retryFailedDraft), accessibilityLabel: "Retry failed mention", region: .composer))
            rightX -= (retryW + 6.0)

            let errMaxW = max(40.0, rightX - (stripX + 12.0))
            let fittedErr = atlas.truncateSingleLine(text: failed.errorMessage, role: .medium, sizePt: fontPt, maxWidthPt: CGFloat(errMaxW))
            ctx.drawLine(fittedErr, x: stripX + 12.0, y: stripVisualY + (visualH - Float(fontPt) - 2.4) * 0.5, role: .medium, sizePt: fontPt, color: mPal.badInk, opacity: workspaceAlpha, clipPx: stripClip)
            return stripRect
        }

        guard let parsed else { return nil }

        let parentBackend = InlineMentionHelper.backendDisplayName(state.exactActiveSession?.backend)
        let handlesLabel = parsed.targetHandlesLabel
        let hasAttachmentsBlock = !state.pendingAttachments.isEmpty
        let missingSessionMeta = (state.exactActiveSession == nil)
        let bypassLabel: String
        let statusLabel: String
        if state.mentionBypassActive {
            statusLabel = missingSessionMeta ? "Sending normally" : "Sending literally to \(parentBackend)"
            bypassLabel = isCompactPhone ? "Use \(handlesLabel)" : "Use \(handlesLabel) inline"
        } else if missingSessionMeta {
            statusLabel = isCompactPhone ? "Loading session…" : "Loading session — wait or send normally"
            bypassLabel = isCompactPhone ? "Send normally ×" : "Send normally instead ×"
        } else if hasAttachmentsBlock {
            statusLabel = isCompactPhone ? "No attachments in @mentions" : "Inline @mentions don’t support attachments"
            bypassLabel = isCompactPhone ? "To \(parentBackend) ×" : "Send to \(parentBackend) instead ×"
        } else if !state.inlineMentionsSupported {
            statusLabel = isCompactPhone ? "@mentions unavailable" : "Inline @mentions unavailable on this host"
            bypassLabel = isCompactPhone ? "To \(parentBackend) ×" : "Send to \(parentBackend) instead ×"
        } else {
            statusLabel = isCompactPhone
                ? "Asking \(handlesLabel) · Inline"
                : "Asking \(handlesLabel) · Read-only inline"
            bypassLabel = isCompactPhone
                ? "To \(parentBackend) ×"
                : "Send to \(parentBackend) instead ×"
        }

        let bypassTextW = Float(atlas.measureWidth(text: bypassLabel, role: .medium, sizePt: fontPt))
        let bypassBtnW = max(touchSized ? 44.0 : 48.0, min(stripW * 0.52, bypassTextW + 18.0))
        let bypassX = stripX + stripW - bypassBtnW - 4.0
        let bypassHitRect = CGRect(
            x: CGFloat(bypassX),
            y: CGFloat(stripHitY),
            width: CGFloat(bypassBtnW),
            height: CGFloat(hitH)
        )
        let bypassHovered = state.hoverPointPt.map { bypassHitRect.contains($0) } ?? false
        if bypassHovered {
            ctx.addSolidRect(
                x: bypassX, y: stripVisualY + 3.0, w: bypassBtnW, h: visualH - 6.0,
                radius: 8.0, fill: mPal.buttonHoverFill, border: .zero, borderWidth: 0,
                opacity: workspaceAlpha, clipPx: stripClip
            )
        }
        let fittedBypass = atlas.truncateSingleLine(
            text: bypassLabel,
            role: .medium,
            sizePt: fontPt,
            maxWidthPt: CGFloat(max(28.0, bypassBtnW - 12.0))
        )
        let fittedBypassW = Float(atlas.measureWidth(text: fittedBypass, role: .medium, sizePt: fontPt))
        ctx.drawLine(
            fittedBypass,
            x: bypassX + (bypassBtnW - fittedBypassW) * 0.5,
            y: stripVisualY + (visualH - Float(fontPt) - 2.4) * 0.5,
            role: .medium, sizePt: fontPt,
            color: mPal.mutedInk, opacity: workspaceAlpha, clipPx: stripClip
        )
        ctx.hitRegions.append(HitRegion(
            rectPt: bypassHitRect,
            action: .inlineMentionAction(.toggleBypass),
            accessibilityLabel: state.mentionBypassActive
                ? "Use \(handlesLabel) inline"
                : "Send to \(parentBackend) instead",
            region: .composer
        ))

        // Left dot + status label
        var leftX = stripX + 12.0
        if !state.mentionBypassActive, !hasAttachmentsBlock, !missingSessionMeta, state.inlineMentionsSupported, let firstBackend = parsed.targets.first?.backend {
            let dotCol = InlineMentionVisualPalette.accentHairlineColor(for: firstBackend, status: "completed", light: light)
            let dotSz: Float = 5.0
            ctx.addSolidRect(
                x: leftX, y: stripVisualY + (visualH - dotSz) * 0.5,
                w: dotSz, h: dotSz, radius: dotSz * 0.5,
                fill: dotCol, border: .zero, borderWidth: 0,
                opacity: workspaceAlpha * 0.95, clipPx: stripClip
            )
            leftX += dotSz + 7.0
        }
        let leftMaxW = max(40.0, bypassX - leftX - 8.0)
        let fittedStatus = atlas.truncateSingleLine(
            text: statusLabel,
            role: .medium,
            sizePt: fontPt,
            maxWidthPt: CGFloat(leftMaxW)
        )
        ctx.drawLine(
            fittedStatus,
            x: leftX, y: stripVisualY + (visualH - Float(fontPt) - 2.4) * 0.5,
            role: .medium, sizePt: fontPt,
            color: (state.mentionBypassActive || !state.inlineMentionsSupported) ? mPal.mutedInk : mPal.primaryInk,
            opacity: workspaceAlpha, clipPx: stripClip
        )

        return stripRect
    }
}
