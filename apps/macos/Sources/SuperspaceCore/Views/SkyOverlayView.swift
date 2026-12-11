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
    public static func renderTurnDeck(
        ctx: RenderContext,
        state: WorkspaceState,
        capsuleRect: CGRect,
        approvalTopY: Float,
        expClamped: Float
    ) {
        let cardsReveal = smoothstep(0.24, 0.84, expClamped) * Float(clamp01(state.skyCardsSpring.position))
        guard cardsReveal > 0.01 && state.pendingRequests.isEmpty else { return }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let light = ctx.light

        let turns = state.skyTurnCards()
        guard let frontTurn = turns.last else { return }
        let backTurn = turns.count > 1 ? turns[turns.count - 2] : nil

        let cardW = Float(capsuleRect.width)
        let cardX = Float(capsuleRect.minX)

        let replyMaxW = CGFloat(max(80, cardW - 46))
        let frontReplyLines = atlas.wrapLines(text: frontTurn.reply, role: .regular, sizePt: 13.0, maxWidthPt: replyMaxW, maxLines: 5)
        let hasTools = !frontTurn.tools.isEmpty
        let frontH: Float = 36 + (hasTools ? 28 : 0) + Float(max(1, frontReplyLines.count)) * 18.5 + 14

        let morphLift = (1.0 - cardsReveal) * 28.0
        let frontY = approvalTopY - 10 - frontH + morphLift

        // Layer `.skyBack`: Peeking / Fanned Back Turn Card
        if let back = backTurn {
            ctx.activeLayer = .skyBack
            let fanT = Float(clamp01(state.deckFanSpring.position))
            let backReplyLines = atlas.wrapLines(text: back.reply, role: .regular, sizePt: 12.5, maxWidthPt: replyMaxW, maxLines: 3)
            let backFullH: Float = 34 + Float(max(1, backReplyLines.count)) * 17.5 + 12
            let backH = mixFloat(42, backFullH, fanT)
            let backScale = mixFloat(0.945, 1.0, fanT)
            let backW = cardW * backScale
            let backX = cardX + (cardW - backW) * 0.5
            let backY = frontY - mixFloat(28, backH + 10, fanT)
            let backOpacity = cardsReveal * mixFloat(0.88, 1.0, fanT)
            let backClip = SIMD4<Float>(backX * scale, backY * scale, backW * scale, backH * scale)

            ctx.addShadowRect(x: backX, y: backY + 5, w: backW, h: backH, radius: 16, spread: 18, opacity: backOpacity * 0.24)
            ctx.addSkyGlassRect(
                x: backX, y: backY, w: backW, h: backH, radius: 16,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.8,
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

            if cardsReveal > 0.6 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(backX), y: CGFloat(backY), width: CGFloat(backW), height: CGFloat(max(26, backH))),
                    action: .toggleDeckFan
                ))
            }
        }

        // Layer `.skyFront`: Borderless Feathered Atmospheric Smoke Halo + Active Front Sky Turn Card
        ctx.activeLayer = .skyFront
        let frontClip = SIMD4<Float>(cardX * scale, frontY * scale, cardW * scale, frontH * scale)
        // Strictly gated to Fullscreen Sky (`expClamped > 0.05`; `cardsReveal` activates above 0.24):
        // soft atmospheric smoke blur blooming seamlessly behind the floating Sky stack over live content.
        if expClamped > 0.05 {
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
            x: cardX, y: frontY, w: cardW, h: frontH, radius: 16,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.75,
            opacity: cardsReveal, glassStrength: 1.0
        )

        let statusMarkCol: SIMD4<Float> = state.livePendingCount > 0
            ? pal.warnAmber
            : (frontTurn.streaming ? pal.accentBlue : pal.skyTextMuted)
        ctx.addSolidRect(
            x: cardX + 16, y: frontY + 15, w: 8, h: 8,
            radius: 2.5, fill: statusMarkCol, opacity: cardsReveal
        )
        let promptLine = atlas.truncateSingleLine(text: frontTurn.prompt, role: .medium, sizePt: 12.5, maxWidthPt: CGFloat(max(40, cardW - 48)))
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
                let tw = Float(atlas.measureWidth(text: tool, role: .monoMedium, sizePt: 10.5)) + 20
                if tx + tw > cardX + cardW - 14 { break }
                let pillBg = mixColor(SIMD4<Float>(0, 0, 0, 0.28), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), light)
                ctx.addSolidRect(x: tx, y: cy, w: tw, h: 20, radius: 10, fill: pillBg, border: pal.hairlineColor, borderWidth: 0.5, opacity: cardsReveal)
                ctx.addSolidRect(x: tx + 7, y: cy + 7.5, w: 5, h: 5, radius: 2.5, fill: pal.goodGreen, opacity: cardsReveal)
                ctx.drawLine(tool, x: tx + 15, y: cy + 3.5, role: .monoMedium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: cardsReveal * 0.9, clipPx: frontClip)
                tx += tw + 6
            }
            cy += 28
        }

        for line in frontReplyLines {
            ctx.drawLine(line, x: cardX + 32, y: cy, role: .regular, sizePt: 13.0, color: pal.skyTextPrimary, opacity: cardsReveal, clipPx: frontClip)
            cy += 18.5
        }
    }

    public struct ComposerRenderOutput {
        public let inputRectPt: CGRect
        public let caretRectPt: CGRect
        public let desiredHeightPt: CGFloat
        public let clampedScrollY: Float
        public let layout: TextEditorLayout?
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
        imageCache: ChatImageTextureCache? = nil
    ) -> ComposerRenderOutput {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let selection = ctx.selection
        let scale = ctx.scale
        let light = ctx.light

        ctx.activeLayer = .skyTop

        // 5A. Next-Gen Vision AI Hover-Animated Top Menu Bar Strip (hidden in Ambient Floating Sky)
        // At rest: pure uninterrupted canvas with a whisper-quiet centered top cue.
        // On top-edge hover: a floating Dual-Kawase Liquid Glass capsule glides smoothly down
        // with macOS-inspired calm chrome (`Superspace | Changes Terminal Surface Preview   ● host (👤) | Fri 15:46`).
        let menuReveal = Float(clamp01(state.menuBarRevealSpring.position))
        if workspaceAlpha > 0.05 {
            // Subtle resting top grabber cue (fades out cleanly as the glass menu bar blooms down)
            let cueAlpha = (1.0 - smoothstep(0.0, 0.55, menuReveal)) * workspaceAlpha
            if cueAlpha > 0.01 {
                let cueW: Float = 44
                let cueH: Float = 3.0
                let cueX = (windowW - cueW) * 0.5
                let cueY: Float = topInset + 5.0
                let cueFill = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.18),
                    SIMD4<Float>(0.08, 0.12, 0.22, 0.16),
                    light
                )
                ctx.addSolidRect(
                    x: cueX, y: cueY, w: cueW, h: cueH,
                    radius: cueH * 0.5, fill: cueFill, opacity: cueAlpha
                )
                if (!state.connected && !state.demoMode) || state.livePendingCount > 0 {
                    ctx.addSolidRect(
                        x: cueX + cueW + 8, y: cueY - 1.0, w: 5, h: 5,
                        radius: 2.5, fill: pal.warnAmber, opacity: cueAlpha * 0.92
                    )
                }
            }

            // Floating Liquid Glass Menu Bar Strip (zero GPU glass cost when tucked at `menuReveal <= 0.01`)
            if menuReveal > 0.01 {
                let easeAlpha = smoothstep(0.04, 0.86, menuReveal) * workspaceAlpha
                let barH: Float = 34
                let baseY: Float = topInset + 8
                let slideY: Float = (1.0 - menuReveal) * -28.0
                let bloomInset: Float = (1.0 - menuReveal) * 18.0
                let leftAnchor: Float = (state.presentationMode == .osPlane) ? 16 : 84
                let rightAnchor: Float = windowW - 16
                let barX = leftAnchor + bloomInset
                let barW = max(260, (rightAnchor - leftAnchor) - bloomInset * 2)
                let barY = baseY + slideY
                let barRadius: Float = barH * 0.5
                let barClip = SIMD4<Float>(barX * scale, barY * scale, barW * scale, barH * scale)
                let canHit = (menuReveal > 0.45 && workspaceAlpha > 0.3)

                // Soft atmospheric elevation + 4-pass Dual-Kawase refracted glass + whisper top specular glint
                ctx.addShadowRect(
                    x: barX, y: barY + 4, w: barW, h: barH,
                    radius: barRadius, spread: 18,
                    opacity: easeAlpha * mixFloat(0.24, 0.11, light)
                )
                ctx.addSkyGlassRect(
                    x: barX, y: barY, w: barW, h: barH, radius: barRadius,
                    fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.75,
                    opacity: easeAlpha * 0.96, glassStrength: 0.96
                )
                let sheenCol = mixColor(SIMD4<Float>(1, 1, 1, 0.13), SIMD4<Float>(1, 1, 1, 0.44), light)
                ctx.addSolidRect(
                    x: barX + 18, y: barY + 0.75, w: max(20, barW - 36), h: 0.5,
                    radius: 0.25, fill: sheenCol, opacity: easeAlpha
                )

                let controlH: Float = 24
                let controlY: Float = barY + (barH - controlH) * 0.5
                let activeTextCol = pal.skyTextPrimary
                let mutedTextCol = pal.skyTextMuted
                let hairlineCol = mixColor(SIMD4<Float>(1, 1, 1, 0.14), SIMD4<Float>(0.08, 0.12, 0.22, 0.14), light)

                // --- Right Cluster (right-to-left: Live Clock | Settings | [Pair] | ● host) ---
                var rx = barX + barW - 14

                // 1. Calm macOS-inspired Live Clock (`Fri 15:46`)
                let clockStr = state.menuBarClockText.isEmpty
                    ? WorkspaceState.formatMenuBarClock()
                    : state.menuBarClockText
                let clockW = Float(atlas.measureWidth(text: clockStr, role: .medium, sizePt: 11.5))
                rx -= clockW
                ctx.drawLine(
                    clockStr,
                    x: rx, y: controlY + 4.5,
                    role: .medium, sizePt: 11.5,
                    color: activeTextCol, opacity: easeAlpha * 0.94, clipPx: barClip
                )

                // Whisper vertical divider
                rx -= 10
                ctx.addSolidRect(
                    x: rx, y: barY + (barH - 13) * 0.5, w: 0.75, h: 13,
                    radius: 0, fill: hairlineCol, opacity: easeAlpha, clipPx: barClip
                )
                rx -= 10

                // 2. Settings circular avatar button (`24×24` borderless person silhouette)
                let avatarSize: Float = 24
                rx -= avatarSize
                let isSettingsOpen = state.companionSlots.contains(.settings)
                let avatarY = barY + (barH - avatarSize) * 0.5
                let avatarRect = CGRect(x: CGFloat(rx), y: CGFloat(avatarY), width: CGFloat(avatarSize), height: CGFloat(avatarSize))
                let avatarFill = isSettingsOpen
                    ? mixColor(SIMD4<Float>(1, 1, 1, 0.20), SIMD4<Float>(0.08, 0.12, 0.22, 0.16), light)
                    : pal.activePillFill
                ctx.addSolidRect(
                    x: rx, y: avatarY, w: avatarSize, h: avatarSize,
                    radius: avatarSize * 0.5, fill: avatarFill, border: .zero, borderWidth: 0,
                    opacity: easeAlpha * 0.95, clipPx: barClip
                )
                let avatarCx = rx + avatarSize * 0.5
                let avatarCy = avatarY + avatarSize * 0.5
                let glyphCol = isSettingsOpen ? activeTextCol : mutedTextCol
                ctx.addSolidRect(
                    x: avatarCx - 2.75, y: avatarCy - 5.5, w: 5.5, h: 5.5,
                    radius: 2.75, fill: glyphCol, opacity: easeAlpha * 0.94, clipPx: barClip
                )
                ctx.addSolidRect(
                    x: avatarCx - 5.5, y: avatarCy + 1.0, w: 11, h: 5.0,
                    radius: 2.5, fill: glyphCol, opacity: easeAlpha * 0.94, clipPx: barClip
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(rectPt: avatarRect.insetBy(dx: -2, dy: -2), action: .toggleSettings))
                }

                // 3. Optional `Pair` pill (only when pairing is required or disconnected)
                let showPairChip = state.needsPairing || (!state.connected && !state.demoMode)
                if showPairChip {
                    rx -= 8
                    let pairChipLabel = "Pair"
                    let pairChipW = Float(atlas.measureWidth(text: pairChipLabel, role: .semibold, sizePt: 10.5)) + 16
                    rx -= pairChipW
                    let chipH: Float = 20
                    let chipY: Float = barY + (barH - chipH) * 0.5
                    let chipFill = mixColor(
                        SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.22),
                        SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.16),
                        light
                    )
                    let chipBorder = SIMD4<Float>(pal.warnAmber.x, pal.warnAmber.y, pal.warnAmber.z, 0.60)
                    let chipTextCol = mixColor(pal.warnAmber, SIMD4<Float>(0.58, 0.34, 0.04, 1.0), light)
                    ctx.addSolidRect(
                        x: rx, y: chipY, w: pairChipW, h: chipH,
                        radius: chipH * 0.5, fill: chipFill, border: chipBorder, borderWidth: 0.75,
                        opacity: easeAlpha * 0.98, clipPx: barClip
                    )
                    let pairLW = Float(atlas.measureWidth(text: pairChipLabel, role: .semibold, sizePt: 10.5))
                    ctx.drawLine(
                        pairChipLabel,
                        x: rx + (pairChipW - pairLW) * 0.5, y: chipY + 3.5,
                        role: .semibold, sizePt: 10.5, color: chipTextCol, opacity: easeAlpha * 0.98, clipPx: barClip
                    )
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(rx), y: CGFloat(controlY), width: CGFloat(pairChipW), height: CGFloat(controlH)),
                            action: .promptPairing
                        ))
                    }
                }

                // 4. Connection status dot + clean short host name
                rx -= 10
                let rawShortHost = shortHostDisplayName(from: state.hostURL)
                let hostText = atlas.truncateSingleLine(text: rawShortHost, role: .medium, sizePt: 11.5, maxWidthPt: 150)
                let hostTextW = Float(atlas.measureWidth(text: hostText, role: .medium, sizePt: 11.5))
                let dotSize: Float = 5.5
                let dotGap: Float = 6
                let hostGroupW = dotSize + dotGap + hostTextW
                rx -= hostGroupW
                let hostDotCol = state.connected ? pal.goodGreen : pal.warnAmber
                ctx.addSolidRect(
                    x: rx, y: barY + (barH - dotSize) * 0.5, w: dotSize, h: dotSize,
                    radius: dotSize * 0.5, fill: hostDotCol, opacity: easeAlpha * 0.96, clipPx: barClip
                )
                ctx.drawLine(
                    hostText,
                    x: rx + dotSize + dotGap, y: controlY + 4.5,
                    role: .medium, sizePt: 11.5, color: mutedTextCol, opacity: easeAlpha * 0.92, clipPx: barClip
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(rx - 4), y: CGFloat(controlY), width: CGFloat(hostGroupW + 8), height: CGFloat(controlH)),
                        action: .promptPairing
                    ))
                }
                let rightClusterMinX = rx - 14

                // --- Left Cluster (Brand · [← Split] | Space Surfaces: Changes  Terminal  Surface  Preview) ---
                var lx = barX + 14

                // Brand mark (`● Superspace` — opens `⌘K` Command Palette)
                let brandLabel = "Superspace"
                let brandDotSize: Float = 6.0
                let brandDotGap: Float = 7.0
                let brandW = Float(atlas.measureWidth(text: brandLabel, role: .semibold, sizePt: 12.0))
                let brandGroupW = brandDotSize + brandDotGap + brandW
                let brandDotCol: SIMD4<Float> = (state.livePendingCount > 0 || !state.pendingRequests.isEmpty)
                    ? pal.warnAmber
                    : (state.livePhase == "working" ? pal.accentBlue : mutedTextCol)
                ctx.addSolidRect(
                    x: lx, y: barY + (barH - brandDotSize) * 0.5, w: brandDotSize, h: brandDotSize,
                    radius: brandDotSize * 0.5, fill: brandDotCol, opacity: easeAlpha * 0.95, clipPx: barClip
                )
                ctx.drawLine(
                    brandLabel,
                    x: lx + brandDotSize + brandDotGap, y: controlY + 4.0,
                    role: .semibold, sizePt: 12.0, color: activeTextCol, opacity: easeAlpha * 0.96, clipPx: barClip
                )
                if canHit {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(lx - 4), y: CGFloat(controlY), width: CGFloat(brandGroupW + 8), height: CGFloat(controlH)),
                        action: .toggleCommandPalette
                    ))
                }
                lx += brandGroupW + 10

                // In Fullscreen Sky, offer calm `← Split` directly inside the Vision Menu Bar
                if expClamped > 0.35 {
                    let splitLabel = "← Split"
                    let splitW = Float(atlas.measureWidth(text: splitLabel, role: .medium, sizePt: 11.5)) + 18
                    if lx + splitW < rightClusterMinX {
                        ctx.addSolidRect(
                            x: lx, y: controlY, w: splitW, h: controlH,
                            radius: 12, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                            opacity: easeAlpha * 0.95, clipPx: barClip
                        )
                        ctx.drawLine(
                            splitLabel,
                            x: lx + 9, y: controlY + 4.5,
                            role: .medium, sizePt: 11.5, color: activeTextCol, opacity: easeAlpha, clipPx: barClip
                        )
                        if canHit {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: CGRect(x: CGFloat(lx), y: CGFloat(controlY), width: CGFloat(splitW), height: CGFloat(controlH)),
                                action: .toggleFullscreen
                            ))
                        }
                        lx += splitW + 8
                    }
                }

                // Whisper hairline separating brand/mode from surface toggles
                if lx + 16 < rightClusterMinX {
                    ctx.addSolidRect(
                        x: lx, y: barY + (barH - 13) * 0.5, w: 0.75, h: 13,
                        radius: 0, fill: hairlineCol, opacity: easeAlpha, clipPx: barClip
                    )
                    lx += 10
                }

                // Space Surface Toggles (borderless text; active items lift softly with `pal.activePillFill`)
                let surfaceControls: [CompanionSlotKind] = [.diffs, .terminal, .surface, .web]
                let controlPadX: Float = 10
                for kind in surfaceControls {
                    let w = Float(atlas.measureWidth(text: kind.shortLabel, role: .medium, sizePt: 11.5)) + controlPadX * 2
                    if lx + w > rightClusterMinX { break }
                    let isActive = slots.contains(kind)
                    if isActive {
                        ctx.addSolidRect(
                            x: lx, y: controlY, w: w, h: controlH,
                            radius: 12, fill: pal.activePillFill, border: .zero, borderWidth: 0,
                            opacity: easeAlpha * 0.96, clipPx: barClip
                        )
                    }
                    ctx.drawLine(
                        kind.shortLabel,
                        x: lx + controlPadX, y: controlY + 4.5,
                        role: .medium, sizePt: 11.5,
                        color: isActive ? activeTextCol : mutedTextCol,
                        opacity: easeAlpha * (isActive ? 1.0 : 0.90),
                        clipPx: barClip
                    )
                    if canHit {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: CGFloat(lx), y: CGFloat(controlY), width: CGFloat(w), height: CGFloat(controlH)),
                            action: .toggleSlot(kind)
                        ))
                    }
                    lx += w + 3
                }
            }
        }

        // 5B. Compact Detected-Port Pill Bar over `.web` slot when local dev servers are detected
        if let wsRect = webSlotRectPt, webSlotOpacity > 0.3 {
            if !state.previewStatus.ports.isEmpty {
                let exitOffset: Float = expClamped > 0.5 ? 16 : 12
                var px = Float(wsRect.minX) + exitOffset
                let py = expClamped > 0.5 ? (Float(12) + topInset + menuReveal * 42) : (Float(wsRect.minY) + 12)
                for p in state.previewStatus.ports.prefix(3) {
                    let isAct = state.previewStatus.activePort == p.port
                    let lbl = ":\(p.port) \(p.command)"
                    let shortLbl = atlas.truncateSingleLine(text: lbl, role: .monoMedium, sizePt: 10.5, maxWidthPt: 110)
                    let pw = Float(atlas.measureWidth(text: shortLbl, role: .monoMedium, sizePt: 10.5)) + 18
                    if px + pw > Float(wsRect.maxX) - 16 { break }
                    let pRect = CGRect(x: CGFloat(px), y: CGFloat(py), width: CGFloat(pw), height: 24)
                    ctx.addSkyGlassRect(
                        x: px, y: py, w: pw, h: 24, radius: 12,
                        fill: pal.glassFill,
                        border: pal.glassBorder,
                        borderWidth: 0.75,
                        opacity: 0.94 * webSlotOpacity, glassStrength: 0.95
                    )
                    ctx.drawLine(shortLbl, x: px + 9, y: py + 5.5, role: .monoMedium, sizePt: 10.5, color: isAct ? pal.goodGreen : pal.skyTextPrimary, opacity: webSlotOpacity)
                    ctx.hitRegions.append(HitRegion(rectPt: pRect, action: .activatePreviewPort(p.port)))
                    px += pw + 6
                }
            }

            if webProvider.latestTexture == nil {
                let msg = webProvider.isRunning ? "Booting Chromium GPU IOSurface…" : webProvider.statusNote
                let mw = Float(atlas.measureWidth(text: msg, role: .medium, sizePt: 12.5))
                let mx = Float(wsRect.midX) - mw * 0.5
                let my = Float(wsRect.midY) - 8
                ctx.drawLine(msg, x: mx, y: my, role: .medium, sizePt: 12.5, color: pal.textMuted, opacity: 0.85 * webSlotOpacity)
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
                ctx.hitRegions.append(HitRegion(rectPt: mRect, action: .selectScene(mode)))
                px += w + 5
            }
        }

        // 5E. Sleek Sky Glass `⌘F` Search Bar at top-right of Chat column
        if selection.searchOpen && splitChatAlpha > 0.3 {
            let chatX = Float(chatRect.minX)
            let chatW = Float(chatRect.width)
            let barW: Float = min(240, max(160, chatW - 36))
            let barH: Float = 30
            let bx = chatX + chatW - barW - 18
            let by: Float = 52 + topInset
            ctx.addShadowRect(x: bx, y: by + 4, w: barW, h: barH, radius: 12, spread: 14, opacity: 0.24 * splitChatAlpha)
            ctx.addSkyGlassRect(
                x: bx, y: by, w: barW, h: barH, radius: 12,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.85,
                opacity: splitChatAlpha, glassStrength: 0.95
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

            let queryMaxW = CGFloat(max(40, barW - countW - 34))
            let displayQuery = selection.searchQuery.isEmpty ? "Find in thread…" : selection.searchQuery
            ctx.drawLine(
                "⌕  " + atlas.truncateSingleLine(text: displayQuery, role: .regular, sizePt: 12, maxWidthPt: queryMaxW),
                x: bx + 10, y: by + 7.5,
                role: .regular, sizePt: 12,
                color: selection.searchQuery.isEmpty ? pal.skyTextMuted : pal.skyTextPrimary,
                opacity: splitChatAlpha
            )
        }

        // 5F-pre. Frosted Pending Attachment Chip Strip right above the Sky Capsule
        if !state.pendingAttachments.isEmpty {
            let chipH: Float = 28
            let chipY = Float(capsuleRect.minY) - chipH - 8
            let maxX = Float(capsuleRect.maxX) - 4
            var chipX = Float(capsuleRect.minX) + 4
            let closeBtnW: Float = 18

            for att in state.pendingAttachments {
                let thumbW: Float = att.isImage ? 20 : 14
                let truncName = atlas.truncateSingleLine(
                    text: att.name,
                    role: .medium,
                    sizePt: 10.8,
                    maxWidthPt: 116
                )
                let nameW = Float(atlas.measureWidth(text: truncName, role: .medium, sizePt: 10.8))
                let chipW = 6 + thumbW + 6 + nameW + 6 + closeBtnW + 4
                if chipX + chipW > maxX && chipX > Float(capsuleRect.minX) + 8 {
                    break
                }
                let clampedChipW = min(chipW, max(64, maxX - chipX))
                let chipClip = SIMD4<Float>(chipX * scale, chipY * scale, clampedChipW * scale, chipH * scale)

                ctx.addSkyGlassRect(
                    x: chipX, y: chipY, w: clampedChipW, h: chipH, radius: 10,
                    fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.75,
                    opacity: 0.96, glassStrength: 0.90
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
                let dismissBg = mixColor(SIMD4<Float>(1, 1, 1, 0.12), SIMD4<Float>(0.08, 0.12, 0.22, 0.10), light)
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
                ctx.hitRegions.append(HitRegion(rectPt: dismissRect, action: .removePendingAttachment(att.id)))

                chipX += clampedChipW + 6
            }
        }

        // 5F. Morphing Sky Capsule / Composer Pill (Volumetric Pearl Sky Orb + Pure-Metal TextEditor + Mic + Send)
        var computedComposerInputRectPt: CGRect = .zero
        var computedCaretRectPt: CGRect = .zero
        var computedDesiredHeightPt: CGFloat = 44
        var computedClampedScrollY: Float = 0
        var computedComposerLayout: TextEditorLayout? = nil
        do {
            let cx = Float(capsuleRect.minX)
            let cy = Float(capsuleRect.minY)
            let cw = Float(capsuleRect.width)
            let ch = Float(capsuleRect.height)
            let capsuleRadius = min(22.0, ch * 0.5)

            let capsuleBorder: SIMD4<Float> = state.composerFocused
                ? mixColor(SIMD4<Float>(1, 1, 1, 0.26), SIMD4<Float>(0.08, 0.12, 0.22, 0.24), light)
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
            let ambientShadowBoost = mixFloat(1.0, 1.45, ambientBlend)
            let splitShadowAlpha = (1.0 - skySmokeAlpha) * mixFloat(0.22, 0.14, light) * ambientShadowBoost
            if splitShadowAlpha > 0.005 {
                ctx.addShadowRect(
                    x: cx, y: cy + 4, w: cw, h: ch,
                    radius: capsuleRadius, spread: mixFloat(14, 22, ambientBlend), opacity: min(0.45, splitShadowAlpha)
                )
            }
            let ambientGlassOpacity = mixFloat(1.0, mixFloat(0.90, 0.94, light), ambientBlend)
            ctx.addSkyGlassRect(
                x: cx, y: cy, w: cw, h: ch, radius: capsuleRadius,
                fill: pal.glassFill,
                border: capsuleBorder,
                borderWidth: (state.composerFocused || state.voiceRecording) ? 1.15 : 0.75,
                opacity: ambientGlassOpacity,
                glassStrength: mixFloat(0.75, 1.0, max(expClamped, ambientBlend))
            )

            // Volumetric 3D Pearl Sky Orb (Mode 2): smoothly glides to dead-center when tucked into circular medallion!
            let orbState: Float = state.voiceRecording
                ? 3
                : ((state.livePendingCount > 0 || !state.pendingRequests.isEmpty) ? 2 : (state.livePhase == "working" ? 1 : 0))
            let orbTuckT = ambientBlend * (1.0 - smoothstep(0.0, 0.75, ambientPillExpand))
            let orbX = cx + mixFloat(12, max(12, (cw - 20) * 0.5), orbTuckT)
            let orbY = cy + mixFloat(ch - 32, (ch - 20) * 0.5, orbTuckT)
            let orbRect = CGRect(x: CGFloat(orbX), y: CGFloat(orbY), width: 20, height: 20)
            ctx.addPearlOrb(
                x: Float(orbRect.minX), y: Float(orbRect.minY), size: 20,
                time: Float(state.elapsedTime),
                orbState: orbState,
                audioLevel: state.voiceRecording ? state.voiceAudioLevel : 0,
                opacity: 1.0
            )
            if ambientBlend > 0.5 {
                let summonHitRect = (ambientPillExpand < 0.4)
                    ? capsuleRect.insetBy(dx: -4, dy: -4)
                    : orbRect.insetBy(dx: -6, dy: -6)
                ctx.hitRegions.append(HitRegion(rectPt: summonHitRect, action: .toggleSpaceSummon))
            } else if expClamped > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: orbRect.insetBy(dx: -4, dy: -4), action: .toggleSkyCards))
            }

            let pillContentReveal = (ambientBlend > 0.05) ? smoothstep(0.32, 0.88, ambientPillExpand) : 1.0
            let hasDraft = !state.composerText.isEmpty || !state.markedText.isEmpty || !state.pendingAttachments.isEmpty
            var rightEdge = cx + cw - 10
            let microBg = mixColor(SIMD4<Float>(1, 1, 1, 0.12), SIMD4<Float>(0.08, 0.12, 0.22, 0.08), light)

            if pillContentReveal > 0.04 {
                if hasDraft {
                    let sendRect = CGRect(x: CGFloat(rightEdge - 26), y: CGFloat(cy + ch - 35), width: 26, height: 26)
                    ctx.addSolidRect(
                        x: Float(sendRect.minX), y: Float(sendRect.minY), w: 26, h: 26,
                        radius: 13, fill: SIMD4<Float>(0.32, 0.60, 0.98, 0.88),
                        border: SIMD4<Float>(1, 1, 1, 0.35), borderWidth: 0.75, opacity: pillContentReveal
                    )
                    ctx.drawLine("↑", x: Float(sendRect.minX) + 9, y: Float(sendRect.minY) + 5, role: .semibold, sizePt: 13, color: SIMD4<Float>(1, 1, 1, 0.98), opacity: pillContentReveal)
                    if pillContentReveal > 0.5 {
                        ctx.hitRegions.append(HitRegion(rectPt: sendRect, action: .sendPrompt))
                    }
                    rightEdge -= 32
                } else {
                    let badge = state.activeSession?.backendBadge ?? "Claude"
                    let badgeW = Float(atlas.measureWidth(text: badge, role: .medium, sizePt: 10.5)) + 16
                    let badgeRect = CGRect(x: CGFloat(rightEdge - badgeW), y: CGFloat(cy + ch - 33), width: CGFloat(badgeW), height: 22)
                    ctx.addSolidRect(
                        x: Float(badgeRect.minX), y: Float(badgeRect.minY), w: badgeW, h: 22,
                        radius: 7, fill: microBg, border: pal.glassBorder, borderWidth: 0.5, opacity: 0.92 * pillContentReveal
                    )
                    ctx.drawLine(badge, x: Float(badgeRect.minX) + 8, y: Float(badgeRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.9 * pillContentReveal)
                    rightEdge -= (badgeW + 6)

                    if ambientBlend > 0.5 {
                        let spaceLbl = "Space"
                        let sW = Float(atlas.measureWidth(text: spaceLbl, role: .medium, sizePt: 10.5)) + 16
                        let sRect = CGRect(x: CGFloat(rightEdge - sW), y: CGFloat(cy + ch - 33), width: CGFloat(sW), height: 22)
                        ctx.addSolidRect(
                            x: Float(sRect.minX), y: Float(sRect.minY), w: sW, h: 22,
                            radius: 7, fill: microBg, border: .zero, borderWidth: 0, opacity: 0.92 * pillContentReveal
                        )
                        ctx.drawLine(spaceLbl, x: Float(sRect.minX) + 8, y: Float(sRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92 * pillContentReveal)
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(rectPt: sRect, action: .toggleSpaceSummon))
                        }
                        rightEdge -= (sW + 6)
                    } else if expClamped > 0.5 {
                        let cardsLbl = state.skyCardsVisible ? (state.skyDeckFanned ? "Stack" : "Deck") : "Cards"
                        let cW = Float(atlas.measureWidth(text: cardsLbl, role: .medium, sizePt: 10.5)) + 16
                        let cRect = CGRect(x: CGFloat(rightEdge - cW), y: CGFloat(cy + ch - 33), width: CGFloat(cW), height: 22)
                        ctx.addSolidRect(
                            x: Float(cRect.minX), y: Float(cRect.minY), w: cW, h: 22,
                            radius: 7, fill: microBg, border: pal.glassBorder, borderWidth: 0.5, opacity: 0.92 * pillContentReveal
                        )
                        ctx.drawLine(cardsLbl, x: Float(cRect.minX) + 8, y: Float(cRect.minY) + 4, role: .medium, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.9 * pillContentReveal)
                        if pillContentReveal > 0.5 {
                            ctx.hitRegions.append(HitRegion(
                                rectPt: cRect,
                                action: state.skyCardsVisible ? .toggleDeckFan : .toggleSkyCards
                            ))
                        }
                        rightEdge -= (cW + 6)
                    }
                }

                // Compact Voice Mic toggle pill (`●` coral live indicator when recording, `◎` when calm)
                let micW: Float = 24
                let micRect = CGRect(x: CGFloat(rightEdge - micW), y: CGFloat(cy + ch - 33), width: CGFloat(micW), height: 22)
                let micFill = state.voiceRecording
                    ? SIMD4<Float>(0.98, 0.36, 0.30, 0.28)
                    : microBg
                let micCol = state.voiceRecording
                    ? SIMD4<Float>(1.00, 0.56, 0.48, 1.0)
                    : pal.skyTextMuted
                ctx.addSolidRect(
                    x: Float(micRect.minX), y: Float(micRect.minY), w: micW, h: 22,
                    radius: 11, fill: micFill, border: .zero, borderWidth: 0, opacity: 0.95 * pillContentReveal
                )
                ctx.drawLine(
                    state.voiceRecording ? "●" : "◎",
                    x: Float(micRect.minX) + 6.5, y: Float(micRect.minY) + 4.0,
                    role: .medium, sizePt: 11, color: micCol, opacity: 0.96 * pillContentReveal
                )
                if pillContentReveal > 0.5 {
                    ctx.hitRegions.append(HitRegion(rectPt: micRect, action: .toggleVoice))
                }
                rightEdge -= (micW + 6)

                let inputLeft = cx + 42
                let inputMaxW = max(60, rightEdge - inputLeft - 4)
                let inputRectPt = CGRect(x: CGFloat(inputLeft), y: CGFloat(cy + 12), width: CGFloat(inputMaxW), height: CGFloat(max(20, ch - 22)))
                computedComposerInputRectPt = inputRectPt

                let placeholder: String
                if state.voiceRecording {
                    placeholder = "Listening… speak your prompt"
                } else if let note = state.composerStatusNote, state.elapsedTime < state.composerStatusExpiry {
                    placeholder = note
                } else {
                    let rawTitle = (state.activeSession?.title ?? "Superspace").replacingOccurrences(of: "\n", with: " ")
                    let truncated = atlas.truncateSingleLine(text: rawTitle, role: .regular, sizePt: 13.5, maxWidthPt: CGFloat(max(40, inputMaxW - 44)))
                    placeholder = (truncated == rawTitle && !truncated.hasSuffix("…")) ? "Ask \(truncated)…" : "Ask \(truncated)"
                }

                let editorResult = TextEditorRenderer.render(
                    ctx: ctx,
                    editor: state.composerEditor,
                    viewportRectPt: inputRectPt,
                    placeholder: placeholder,
                    placeholderColor: state.voiceRecording ? SIMD4<Float>(1.0, 0.72, 0.64, 0.94) : pal.skyTextMuted,
                    placeholderOpacity: (state.voiceRecording ? 0.95 : 0.78) * pillContentReveal,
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

                if pillContentReveal > 0.5 {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: CGRect(x: CGFloat(inputLeft - 4), y: CGFloat(cy), width: CGFloat(inputMaxW + 8), height: CGFloat(ch)),
                        action: .focusComposer
                    ))
                }
            }
        }

        // 5G. Optional 120Hz Telemetry HUD (Toggle with Cmd+I / Cmd+Shift+H or --hud) — sits cleanly below hardware notch!
        if state.showHud && workspaceAlpha > 0.05 {
            let hz = state.lastPresentedIntervalMs > 0.1 ? Int((1000.0 / state.lastPresentedIntervalMs).rounded()) : 120
            let osrTag = state.osrFramesReceived > 0 ? " · OSR \(state.osrFramesReceived)f" : ""
            let hudText = String(format: "%d Hz · Pres %.2f ms · GPU %.2f ms · Idle %d%@", hz, state.lastPresentedIntervalMs, state.lastGpuTimeMs, state.idleSuspensionCount, osrTag)
            let hudW = Float(atlas.measureWidth(text: hudText, role: .mono, sizePt: 10.5)) + 20
            let hudX = (windowW - hudW) * 0.5
            let hudY: Float = 10 + topInset + menuReveal * 42
            ctx.addSkyGlassRect(
                x: hudX, y: hudY, w: hudW, h: 24, radius: 12,
                fill: pal.glassFill, border: pal.glassBorder, borderWidth: 0.75,
                opacity: 0.92 * workspaceAlpha, glassStrength: 0.95
            )
            ctx.drawLine(hudText, x: hudX + 10, y: hudY + 5, role: .mono, sizePt: 10.5, color: pal.skyTextPrimary, opacity: 0.92 * workspaceAlpha)
        }

        return ComposerRenderOutput(
            inputRectPt: computedComposerInputRectPt,
            caretRectPt: computedCaretRectPt,
            desiredHeightPt: computedDesiredHeightPt,
            clampedScrollY: computedClampedScrollY,
            layout: computedComposerLayout
        )
    }
}
