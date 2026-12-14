import Foundation
import CoreGraphics
import simd

// MARK: - Decoupled Settings Surface Actions (Zero AppKit)

/// Interactive actions emitted by the open-canvas Settings companion surface.
public enum SettingsSurfaceAction: Equatable, Sendable {
    case setLightMode(Bool)
    case setCompanionEyeColor(LivingOrbEyeColor)
    case setPresentationMode(WindowPresentationMode)
    case toggleSpaceSummon
    case toggleAmbientAutoTuck
    case toggleFiveFingerSpaceGesture
    case setBackdropStyle(BackdropStyle)
    case setBackdropEnvironment(BackdropEnvironment)
    case customizeBackdropWithAgent
    case resetBackdropDefaults
    case setPermissionMode(String)
    case setVoiceHoldToTalk(Bool)
    case setVoiceWakePhrase(String?)
    case setVoiceAutoSend(Bool)
    case setVoiceReplyMode(VoiceReplyMode)
    case setVoiceReplyPersona(VoiceReplyPersona)
    case openPairing
    case toggleSlot(CompanionSlotKind)
    case toggleFullscreen
    case toggleVoice
    case toggleHud
    case loadStressTest
    case shutdownOSR
    case closeSettingsSlot
}

/// Hit-testable interactive region emitted by `SettingsSurfaceView.render(...)`.
public struct SettingsSurfaceHitRegion: Equatable, Sendable {
    public let rectPt: CGRect
    public let action: SettingsSurfaceAction

    public init(rectPt: CGRect, action: SettingsSurfaceAction) {
        self.rectPt = rectPt
        self.action = action
    }
}

// MARK: - Open-Canvas Settings Companion Surface

/// Stateless Apple-quiet open-canvas Settings companion surface.
/// Floats directly on the living backdrop with a `ContentBlurLayer` optical halo hugging
/// only the drawn Settings content — zero dimming scrim, zero modal box, zero vertical divider.
public enum SettingsSurfaceView {
    private static let primaryPermissionModes: [(label: String, id: String)] = [
        ("Super", "super"),
        ("Auto", "auto"),
        ("Ask", "default"),
        ("Plan", "plan")
    ]

    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        backdrop: BackdropConfig,
        slotRect: CGRect,
        scrollY: Float,
        alpha: Float,
        osrRunning: Bool,
        osrStatusNote: String
    ) -> (hitRegions: [SettingsSurfaceHitRegion], maxScrollY: Double) {
        guard alpha > 0.005, slotRect.width >= 20, slotRect.height >= 20 else {
            return ([], 0)
        }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let ax = Float(slotRect.minX)
        let ay = Float(slotRect.minY)
        let aw = Float(slotRect.width)
        let ah = Float(slotRect.height)

        let slotClip = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)
        let contentW = min(max(200, aw - 44), 560)
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = 16

        var scrollVP = FlexLayout.ScrollViewport(
            contentHeight: 0,
            viewportHeight: ah,
            scrollOffset: max(0, scrollY)
        )

        var hits: [SettingsSurfaceHitRegion] = []
        hits.reserveCapacity(24)

        func drawY(_ cy: Float) -> Float {
            ay + cy - scrollVP.scrollOffset
        }

        func appendHit(_ rect: CGRect, action: SettingsSurfaceAction) {
            guard alpha > 0.25 else { return }
            let clipped = rect.intersection(slotRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            hits.append(SettingsSurfaceHitRegion(rectPt: clipped, action: action))
        }

        func drawHairline(at cy: Float) {
            guard scrollVP.isVisible(y: cy, height: 2) else { return }
            ctx.addSolidRect(
                x: leftX,
                y: drawY(cy),
                w: contentW,
                h: 0.75,
                radius: 0,
                fill: pal.hairlineColor,
                opacity: alpha * 0.65,
                clipPx: slotClip
            )
        }

        // Unclipped horizontal ContentBlurLayer hugging only the actual drawn Settings content height
        // so Contours / Aurora / Void remain 100% sharp in the open negative space around and below.
        var blurInstanceIndex: Int? = nil
        if alpha > 0.01 && (contentW + 16) > 4 {
            let initialBlurH = max(80, ah - topOffset - 12)
            if initialBlurH > 4 {
                blurInstanceIndex = ctx.layerUI[ctx.activeLayer.rawValue].count
                ctx.addContentBlur(
                    x: leftX - 8,
                    y: ay + topOffset - 4,
                    w: contentW + 16,
                    h: initialBlurH,
                    radius: 16,
                    falloff: 28,
                    opacity: alpha
                )
            }
        }

        var cursorY: Float = topOffset

        // MARK: 1. Header ("Settings" + quiet borderless "Done")
        do {
            let blockH: Float = 36
            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                let doneW: Float = 62
                let doneH: Float = 28
                let doneX = leftX + contentW - doneW
                let doneY = y + 2
                let titleMaxW = CGFloat(max(60, doneX - leftX - 12))

                ctx.drawLine(
                    atlas.truncateSingleLine(text: "Settings", role: .semibold, sizePt: 17, maxWidthPt: titleMaxW),
                    x: leftX,
                    y: y + 4,
                    role: .semibold,
                    sizePt: 17,
                    color: pal.textPrimary,
                    opacity: alpha,
                    clipPx: slotClip
                )

                let doneRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: "Done",
                    x: doneX,
                    y: doneY,
                    w: doneW,
                    h: doneH,
                    tone: .neutral,
                    clipPx: slotClip
                )
                appendHit(doneRect, action: .closeSettingsSlot)
            }
            cursorY += 48
        }

        // MARK: 2. Appearance (Dark / Light), Companion Eyes & Presence (Window / OS Space + Auto-tuck orb)
        do {
            let blockH: Float = 224
            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Appearance",
                    x: leftX,
                    y: y,
                    opacity: alpha,
                    clipPx: slotClip
                )
                let segRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: ["Dark", "Light"],
                    selectedIndex: state.lightModeTarget ? 1 : 0,
                    amberIndex: nil,
                    x: leftX,
                    y: y + 20,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                if segRects.count == 2 {
                    appendHit(segRects[0], action: .setLightMode(false))
                    appendHit(segRects[1], action: .setLightMode(true))
                }

                // Quiet Companion eye color swatch row (fits cleanly inside narrow 210pt slots incl. ±3pt hit pads)
                let eyeY = y + 64
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Companion eyes · \(state.companionEyeColor.label)",
                    x: leftX,
                    y: eyeY,
                    opacity: alpha,
                    clipPx: slotClip
                )
                let colorCount = Float(LivingOrbEyeColor.allCases.count)
                let hitPad: Float = 3.0
                let usableW = max(120.0, contentW - hitPad * 2.0)
                let dotSize: Float = min(22.0, floor((usableW - max(0.0, colorCount - 1.0) * 6.0) / max(1.0, colorCount)))
                let dotGap: Float = min(10.0, max(4.0, floor((usableW - colorCount * dotSize) / max(1.0, colorCount - 1.0))))
                let dotStartX = leftX + hitPad
                let dotY = eyeY + 21
                for (idx, preset) in LivingOrbEyeColor.allCases.enumerated() {
                    let dx = dotStartX + Float(idx) * (dotSize + dotGap)
                    let selected = (preset == state.companionEyeColor)
                    if selected {
                        ctx.addSolidRect(
                            x: dx - 2.5,
                            y: dotY - 2.5,
                            w: dotSize + 5.0,
                            h: dotSize + 5.0,
                            radius: (dotSize + 5.0) * 0.5,
                            fill: pal.textPrimary,
                            opacity: alpha * 0.90,
                            clipPx: slotClip
                        )
                        ctx.addSolidRect(
                            x: dx - 1.0,
                            y: dotY - 1.0,
                            w: dotSize + 2.0,
                            h: dotSize + 2.0,
                            radius: (dotSize + 2.0) * 0.5,
                            fill: state.lightModeTarget
                                ? SIMD4<Float>(0.95, 0.96, 0.97, 0.96)
                                : SIMD4<Float>(0.06, 0.07, 0.10, 0.96),
                            opacity: alpha,
                            clipPx: slotClip
                        )
                    }
                    ctx.addSolidRect(
                        x: dx,
                        y: dotY,
                        w: dotSize,
                        h: dotSize,
                        radius: dotSize * 0.5,
                        fill: preset.swatchColor,
                        opacity: alpha * (selected ? 1.0 : 0.84),
                        clipPx: slotClip
                    )
                    // Subtle top-left studio catchlight glint on each eye-color bead
                    ctx.addSolidRect(
                        x: dx + 5.0,
                        y: dotY + 4.5,
                        w: 4.5,
                        h: 4.5,
                        radius: 2.25,
                        fill: SIMD4<Float>(1.0, 1.0, 1.0, 0.72),
                        opacity: alpha,
                        clipPx: slotClip
                    )
                    appendHit(
                        CGRect(x: CGFloat(dx - 3), y: CGFloat(dotY - 3), width: CGFloat(dotSize + 6), height: CGFloat(dotSize + 6)),
                        action: .setCompanionEyeColor(preset)
                    )
                }

                let presY = y + 124
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Presence",
                    x: leftX,
                    y: presY,
                    opacity: alpha,
                    clipPx: slotClip
                )
                let presRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: ["Window", "OS Space"],
                    selectedIndex: state.presentationMode == .osPlane ? 1 : 0,
                    amberIndex: nil,
                    x: leftX,
                    y: presY + 20,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                if presRects.count == 2 {
                    appendHit(presRects[0], action: .setPresentationMode(.window))
                    appendHit(presRects[1], action: .setPresentationMode(.osPlane))
                }

                let chipY = presY + 58
                let tuckChipRect = UIPrimitives.drawQuietChip(
                    ctx: ctx,
                    label: state.ambientAutoTuck ? "Auto-tuck orb · On" : "Auto-tuck orb · Off",
                    x: leftX,
                    y: chipY,
                    maxW: min(contentW, 168),
                    selected: state.ambientAutoTuck,
                    clipPx: slotClip
                )
                appendHit(tuckChipRect, action: .toggleAmbientAutoTuck)

                let gestureChipX = Float(tuckChipRect.maxX) + 8
                let gestureChipMaxW = max(60, (leftX + contentW) - gestureChipX)
                let gestureChipRect = UIPrimitives.drawQuietChip(
                    ctx: ctx,
                    label: state.fiveFingerSpaceGesture ? "5-finger Exposé · On" : "5-finger Exposé · Off",
                    x: gestureChipX,
                    y: chipY,
                    maxW: min(gestureChipMaxW, 180),
                    selected: state.fiveFingerSpaceGesture,
                    clipPx: slotClip
                )
                appendHit(gestureChipRect, action: .toggleFiveFingerSpaceGesture)

                let presenceCaption: String
                if state.presentationMode == .osPlane {
                    let backend = state.isSkyLightSpaceActive ? "SkyLight" : "Overlay"
                    presenceCaption = state.fiveFingerSpaceGesture
                        ? "\(backend) · 5-finger swaps Space (pauses Show Desktop while active)"
                        : "\(backend) · ⌥Space swaps Space from any app"
                } else {
                    presenceCaption = state.fiveFingerSpaceGesture
                        ? "⌥Space or 5-finger pinch swaps OS Space (pauses Show Desktop)"
                        : "⌥Space summons OS Space from any app"
                }
                ctx.drawLine(
                    atlas.truncateSingleLine(text: presenceCaption, role: .regular, sizePt: 11.0, maxWidthPt: CGFloat(contentW)),
                    x: leftX,
                    y: chipY + 30.0,
                    role: .regular,
                    sizePt: 11.0,
                    color: pal.textMuted,
                    opacity: alpha * 0.85,
                    clipPx: slotClip
                )
            }
            cursorY += 254
        }

        drawHairline(at: cursorY)
        cursorY += 20

        // MARK: 3. Voice (Hold Right ⌥, Wake Phrase, Auto-send, Voice Reply & Persona)
        do {
            let blockH: Float = 228
            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Voice",
                    x: leftX,
                    y: y,
                    opacity: alpha,
                    clipPx: slotClip
                )

                // Segmented control 1: Hold Right ⌥ to talk
                let holdRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: ["Hold Right ⌥", "Off"],
                    selectedIndex: state.voiceHoldToTalkEnabled ? 0 : 1,
                    amberIndex: nil,
                    x: leftX,
                    y: y + 20,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                if holdRects.count == 2 {
                    appendHit(holdRects[0], action: .setVoiceHoldToTalk(true))
                    appendHit(holdRects[1], action: .setVoiceHoldToTalk(false))
                }

                // Segmented control 2: Wake phrase
                let wakeSelectedIdx: Int = {
                    guard state.wakeWordEnabled else { return 0 }
                    let norm = state.wakePhrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if norm == "ari" || norm == "hey ari" { return 3 }
                    if norm == "superspace" || norm == "super space" { return 2 }
                    return 1
                }()
                let wakeRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: ["Off", "Hey Space", "Superspace", "Ari"],
                    selectedIndex: wakeSelectedIdx,
                    amberIndex: nil,
                    x: leftX,
                    y: y + 58,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                if wakeRects.count == 4 {
                    appendHit(wakeRects[0], action: .setVoiceWakePhrase(nil))
                    appendHit(wakeRects[1], action: .setVoiceWakePhrase("Hey Space"))
                    appendHit(wakeRects[2], action: .setVoiceWakePhrase("Superspace"))
                    appendHit(wakeRects[3], action: .setVoiceWakePhrase("Ari"))
                }

                // Segmented control 3: After speaking
                let sendRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: ["Auto-send", "Draft"],
                    selectedIndex: state.voiceAutoSend ? 0 : 1,
                    amberIndex: nil,
                    x: leftX,
                    y: y + 96,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                if sendRects.count == 2 {
                    appendHit(sendRects[0], action: .setVoiceAutoSend(true))
                    appendHit(sendRects[1], action: .setVoiceAutoSend(false))
                }

                // Segmented control 4: Voice back (Mirror modality)
                let replyIdx: Int = {
                    switch state.voiceReplyMode {
                    case .voiceTurns: return 0
                    case .always: return 1
                    case .off: return 2
                    }
                }()
                let replyRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: ["Speak on voice", "Always speak", "Silent"],
                    selectedIndex: replyIdx,
                    amberIndex: nil,
                    x: leftX,
                    y: y + 134,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                if replyRects.count == 3 {
                    appendHit(replyRects[0], action: .setVoiceReplyMode(.voiceTurns))
                    appendHit(replyRects[1], action: .setVoiceReplyMode(.always))
                    appendHit(replyRects[2], action: .setVoiceReplyMode(.off))
                }

                // Voice persona chips (Ari · Jarvis · Alba · Marius)
                let personaY = y + 172
                var px = leftX
                let personas: [VoiceReplyPersona] = [.ari, .jarvis, .alba, .marius]
                for p in personas {
                    let chipRect = UIPrimitives.drawQuietChip(
                        ctx: ctx,
                        label: p.displayName,
                        x: px,
                        y: personaY,
                        maxW: 96,
                        selected: state.voiceReplyPersona == p,
                        clipPx: slotClip
                    )
                    appendHit(chipRect, action: .setVoiceReplyPersona(p))
                    px = Float(chipRect.maxX) + 8
                }

                ctx.drawLine(
                    atlas.truncateSingleLine(
                        text: "On-device ANE input · Studio MLX voice-back · Zero cloud audio",
                        role: .regular,
                        sizePt: 11.2,
                        maxWidthPt: CGFloat(contentW)
                    ),
                    x: leftX,
                    y: personaY + 32,
                    role: .regular,
                    sizePt: 11.2,
                    color: pal.textMuted,
                    opacity: alpha * 0.86,
                    clipPx: slotClip
                )
            }
            cursorY += 238
        }

        drawHairline(at: cursorY)
        cursorY += 20

        // MARK: 4. Backdrop (Style + Environment + Agent-Editable Artifact Controls)
        do {
            // Keep `Contours` shader intact in code for artifact compatibility, but surface only `Void | Aurora` in UI.
            let styles: [BackdropStyle] = [.void, .aurora]
            let environments = BackdropEnvironment.allCases
            let blockH: Float = 154

            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Backdrop",
                    x: leftX,
                    y: y,
                    opacity: alpha,
                    clipPx: slotClip
                )

                // Style segmented control: Void / Aurora
                let selectedStyleIdx = styles.firstIndex(of: backdrop.style) ?? 0
                let styleRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: styles.map(\.label),
                    selectedIndex: selectedStyleIdx,
                    amberIndex: nil,
                    x: leftX,
                    y: y + 20,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                for (idx, rect) in styleRects.enumerated() where idx < styles.count {
                    appendHit(rect, action: .setBackdropStyle(styles[idx]))
                }

                // Environment segmented control: Obsidian / Twilight / Midnight / Dawn
                let selectedEnvIdx = environments.firstIndex(of: backdrop.environment) ?? 1
                let envRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: environments.map(\.label),
                    selectedIndex: selectedEnvIdx,
                    amberIndex: nil,
                    x: leftX,
                    y: y + 58,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                for (idx, rect) in envRects.enumerated() where idx < environments.count {
                    appendHit(rect, action: .setBackdropEnvironment(environments[idx]))
                }

                // Editable Backdrop artifact status line
                let isArtifactDriven = (backdrop.sourceArtifactId != nil)
                let statusLineY = y + 98
                let statusText = isArtifactDriven
                    ? "Editable via Backdrop artifact"
                    : "Living shader backdrop · editable by agents"
                let dotColor = isArtifactDriven ? pal.goodGreen : pal.textMuted
                ctx.addSolidRect(
                    x: leftX,
                    y: statusLineY + 5,
                    w: 6,
                    h: 6,
                    radius: 3,
                    fill: dotColor,
                    opacity: alpha * (isArtifactDriven ? 0.94 : 0.55),
                    clipPx: slotClip
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(
                        text: statusText,
                        role: .regular,
                        sizePt: 11.8,
                        maxWidthPt: CGFloat(max(60, contentW - 14))
                    ),
                    x: leftX + 13,
                    y: statusLineY,
                    role: .regular,
                    sizePt: 11.8,
                    color: pal.textSecondary,
                    opacity: alpha * 0.90,
                    clipPx: slotClip
                )

                // Borderless quiet action buttons: Customize with Agent + Reset (when customized)
                let actionRowY = y + 122
                let customizeLabel = "Customize with Agent"
                let customizeW = min(
                    contentW,
                    max(146, Float(atlas.measureWidth(text: customizeLabel, role: .medium, sizePt: 12)) + 24)
                )
                let customizeRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: customizeLabel,
                    x: leftX,
                    y: actionRowY,
                    w: customizeW,
                    h: 28,
                    tone: .neutral,
                    clipPx: slotClip
                )
                appendHit(customizeRect, action: .customizeBackdropWithAgent)

                if backdrop.isCustomized {
                    let resetLabel = "Reset"
                    let resetW = max(58, Float(atlas.measureWidth(text: resetLabel, role: .medium, sizePt: 12)) + 20)
                    let resetX = leftX + customizeW + 8
                    if resetX + resetW <= leftX + contentW + 1 {
                        let resetRect = UIPrimitives.drawQuietButton(
                            ctx: ctx,
                            label: resetLabel,
                            x: resetX,
                            y: actionRowY,
                            w: resetW,
                            h: 28,
                            tone: .subtle,
                            clipPx: slotClip
                        )
                        appendHit(resetRect, action: .resetBackdropDefaults)
                    }
                }
            }
            cursorY += 168
        }

        drawHairline(at: cursorY)
        cursorY += 20

        // MARK: 4. Approval mode (Canonical PRIMARY_PERMISSION_MODES: Super / Auto / Ask / Plan)
        do {
            let selectedModeIdx = Self.permissionModeIndex(for: state.activePermissionMode)
            let blockH: Float = 74

            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Approval mode",
                    x: leftX,
                    y: y,
                    opacity: alpha,
                    clipPx: slotClip
                )
                let modeRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: Self.primaryPermissionModes.map(\.label),
                    selectedIndex: selectedModeIdx,
                    amberIndex: 0, // Semantic warm amber strictly for Super mode
                    x: leftX,
                    y: y + 20,
                    w: contentW,
                    h: 30,
                    clipPx: slotClip
                )
                for (idx, rect) in modeRects.enumerated() where idx < Self.primaryPermissionModes.count {
                    appendHit(rect, action: .setPermissionMode(Self.primaryPermissionModes[idx].id))
                }

                let modeCaption = Self.permissionModeCaption(for: Self.primaryPermissionModes[selectedModeIdx].id)
                ctx.drawLine(
                    atlas.truncateSingleLine(
                        text: modeCaption,
                        role: .regular,
                        sizePt: 11.2,
                        maxWidthPt: CGFloat(contentW)
                    ),
                    x: leftX,
                    y: y + 57,
                    role: .regular,
                    sizePt: 11.2,
                    color: pal.textMuted,
                    opacity: alpha * 0.86,
                    clipPx: slotClip
                )
            }
            cursorY += 86
        }

        drawHairline(at: cursorY)
        cursorY += 20

        // MARK: 5. Host
        do {
            let blockH: Float = 76
            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Host",
                    x: leftX,
                    y: y,
                    opacity: alpha,
                    clipPx: slotClip
                )

                // Status dot + full hostURL.absoluteString across full column width
                let urlY = y + 20
                ctx.addSolidRect(
                    x: leftX,
                    y: urlY + 5,
                    w: 6,
                    h: 6,
                    radius: 3,
                    fill: state.connected ? pal.goodGreen : pal.warnAmber,
                    opacity: alpha * 0.96,
                    clipPx: slotClip
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(
                        text: state.hostURL.absoluteString,
                        role: .medium,
                        sizePt: 12.2,
                        maxWidthPt: CGFloat(max(80, contentW - 14))
                    ),
                    x: leftX + 13,
                    y: urlY,
                    role: .medium,
                    sizePt: 12.2,
                    color: pal.textPrimary,
                    opacity: alpha * 0.95,
                    clipPx: slotClip
                )

                // Connection label + quiet "Pair / Switch Host" button
                let subRowY = y + 44
                let pairLabel = "Pair / Switch Host"
                let pairW = min(
                    contentW * 0.56,
                    max(126, Float(atlas.measureWidth(text: pairLabel, role: .medium, sizePt: 12)) + 22)
                )
                let pairH: Float = 28
                let pairX = leftX + contentW - pairW
                let statusMaxW = CGFloat(max(60, pairX - (leftX + 13) - 12))

                let connLabel: String
                if state.connected {
                    connLabel = state.paired ? "Connected · Paired" : "Connected"
                } else {
                    let note = state.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    connLabel = note.isEmpty ? "Offline" : note
                }

                ctx.drawLine(
                    atlas.truncateSingleLine(
                        text: connLabel,
                        role: .regular,
                        sizePt: 11.5,
                        maxWidthPt: statusMaxW
                    ),
                    x: leftX + 13,
                    y: subRowY + 7,
                    role: .regular,
                    sizePt: 11.5,
                    color: pal.textMuted,
                    opacity: alpha * 0.88,
                    clipPx: slotClip
                )

                let pairRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: pairLabel,
                    x: pairX,
                    y: subRowY,
                    w: pairW,
                    h: pairH,
                    tone: .neutral,
                    clipPx: slotClip
                )
                appendHit(pairRect, action: .openPairing)
            }
            cursorY += 88
        }

        drawHairline(at: cursorY)
        cursorY += 20

        // MARK: 6. Workspace (Responsive borderless quiet chips)
        do {
            let isFullscreen = state.expansionSpring.target > 0.5
            let isStressActive = (state.activeSessionId == StressTestFixtures.sessionId)
            let chips: [(label: String, selected: Bool, action: SettingsSurfaceAction)] = [
                ("Surface", state.companionSlots.contains(.surface), .toggleSlot(.surface)),
                ("Web Preview", state.companionSlots.contains(.web), .toggleSlot(.web)),
                ("Fullscreen", isFullscreen, .toggleFullscreen),
                ("Voice", state.voiceRecording, .toggleVoice),
                ("120Hz HUD", state.showHud, .toggleHud),
                ("Stress Test (200t)", isStressActive, .loadStressTest)
            ]

            let chipGapX: Float = 8
            let chipGapY: Float = 8
            let chipH: Float = 24
            let chipPadX: Float = 10

            // Pre-layout chips into wrapped rows so both visibility checks and total height are exact.
            struct PlacedChip {
                let label: String
                let selected: Bool
                let action: SettingsSurfaceAction
                let relX: Float
                let relY: Float
                let maxW: Float
            }

            var placed: [PlacedChip] = []
            placed.reserveCapacity(chips.count)
            var rx: Float = 0
            var ry: Float = 22
            for item in chips {
                let role: FontRole = item.selected ? .semibold : .medium
                let labelW = Float(atlas.measureWidth(text: item.label, role: role, sizePt: 11.5))
                let estW = min(contentW, max(24, labelW + chipPadX * 2))
                if rx > 0 && rx + estW > contentW {
                    rx = 0
                    ry += chipH + chipGapY
                }
                placed.append(PlacedChip(
                    label: item.label,
                    selected: item.selected,
                    action: item.action,
                    relX: rx,
                    relY: ry,
                    maxW: max(24, contentW - rx)
                ))
                rx += estW + chipGapX
            }
            let blockH = ry + chipH

            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Workspace",
                    x: leftX,
                    y: y,
                    opacity: alpha,
                    clipPx: slotClip
                )
                for chip in placed {
                    let chipRect = UIPrimitives.drawQuietChip(
                        ctx: ctx,
                        label: chip.label,
                        x: leftX + chip.relX,
                        y: y + chip.relY,
                        maxW: chip.maxW,
                        selected: chip.selected,
                        amberAccent: false,
                        clipPx: slotClip
                    )
                    appendHit(chipRect, action: chip.action)
                }
            }
            cursorY += blockH + 16
        }

        drawHairline(at: cursorY)
        cursorY += 20

        // MARK: 7. Chromium OSR
        do {
            let blockH: Float = 52
            if scrollVP.isVisible(y: cursorY, height: blockH) {
                let y = drawY(cursorY)
                UIPrimitives.drawFieldLabel(
                    ctx: ctx,
                    text: "Chromium OSR",
                    x: leftX,
                    y: y,
                    opacity: alpha,
                    clipPx: slotClip
                )

                let trimmedNote = osrStatusNote.trimmingCharacters(in: .whitespacesAndNewlines)
                let statusDesc: String
                if osrRunning {
                    if trimmedNote.isEmpty {
                        statusDesc = "Active · IOSurface bridge ready"
                    } else if trimmedNote.lowercased().hasPrefix("active") {
                        statusDesc = trimmedNote
                    } else {
                        statusDesc = "Active · \(trimmedNote)"
                    }
                } else {
                    if trimmedNote.isEmpty {
                        statusDesc = "Asleep · 0 MB on-demand"
                    } else if trimmedNote.lowercased().hasPrefix("asleep") {
                        statusDesc = trimmedNote
                    } else {
                        statusDesc = "Asleep · \(trimmedNote)"
                    }
                }

                let btnLabel = osrRunning ? "Sleep OSR" : "Open Preview"
                let btnW = min(
                    contentW * 0.48,
                    max(96, Float(atlas.measureWidth(text: btnLabel, role: .medium, sizePt: 12)) + 24)
                )
                let btnH: Float = 28
                let btnX = leftX + contentW - btnW
                let btnY = y + 20
                let textMaxW = CGFloat(max(60, btnX - (leftX + 13) - 12))

                ctx.addSolidRect(
                    x: leftX,
                    y: btnY + 11,
                    w: 6,
                    h: 6,
                    radius: 3,
                    fill: osrRunning ? pal.goodGreen : pal.textMuted,
                    opacity: alpha * (osrRunning ? 0.95 : 0.50),
                    clipPx: slotClip
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(
                        text: statusDesc,
                        role: .regular,
                        sizePt: 12.0,
                        maxWidthPt: textMaxW
                    ),
                    x: leftX + 13,
                    y: btnY + 7,
                    role: .regular,
                    sizePt: 12.0,
                    color: pal.textPrimary,
                    opacity: alpha * 0.88,
                    clipPx: slotClip
                )

                let osrRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: btnLabel,
                    x: btnX,
                    y: btnY,
                    w: btnW,
                    h: btnH,
                    tone: osrRunning ? .danger : .neutral,
                    clipPx: slotClip
                )
                appendHit(osrRect, action: osrRunning ? .shutdownOSR : .toggleSlot(.web))
            }
            cursorY += 66
        }

        // Quiet privacy posture caption (zero shortcut legends)
        do {
            if scrollVP.isVisible(y: cursorY, height: 18) {
                ctx.drawLine(
                    atlas.truncateSingleLine(
                        text: "Local-first · Tailscale only · Zero telemetry",
                        role: .regular,
                        sizePt: 11.0,
                        maxWidthPt: CGFloat(contentW)
                    ),
                    x: leftX,
                    y: drawY(cursorY),
                    role: .regular,
                    sizePt: 11.0,
                    color: pal.textMuted,
                    opacity: alpha * 0.68,
                    clipPx: slotClip
                )
            }
            cursorY += 24
        }

        // Tighten ContentBlurLayer to hug the exact drawn Settings content height
        if let idx = blurInstanceIndex, idx < ctx.layerUI[ctx.activeLayer.rawValue].count {
            let blurTop = ay + max(0, topOffset - 4 - scrollVP.scrollOffset)
            let blurBottom = min(ay + ah - 12, ay + cursorY + 6 - scrollVP.scrollOffset)
            let visibleContentH = max(60, blurBottom - blurTop)
            ctx.layerUI[ctx.activeLayer.rawValue][idx].rect.y = blurTop * scale
            ctx.layerUI[ctx.activeLayer.rawValue][idx].rect.w = visibleContentH * scale
        }

        scrollVP.contentHeight = cursorY + 28
        if scrollVP.maxOffset > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.settingsScrollActivityTime) * alpha
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: ax,
                viewportY: ay + topOffset,
                viewportW: aw,
                viewportH: max(60, ah - topOffset),
                maxScroll: scrollVP.maxOffset,
                scrollFraction: scrollVP.scrollOffset / max(1, scrollVP.maxOffset),
                activityAlpha: sbAlpha,
                clipPx: slotClip
            )
        }
        return (hitRegions: hits, maxScrollY: Double(scrollVP.maxOffset))
    }

    // MARK: - Private Helpers

    private static func permissionModeIndex(for mode: String) -> Int {
        switch mode {
        case "super", "bypassPermissions": return 0
        case "auto": return 1
        case "plan": return 3
        default: return 2 // "default" / "Ask"
        }
    }

    private static func permissionModeCaption(for modeId: String) -> String {
        switch modeId {
        case "super":
            return "Runs without tool approval prompts for this session."
        case "auto":
            return "Approves routine actions automatically; asks on high-risk operations."
        case "plan":
            return "Inspects and drafts an explicit plan before making changes."
        default:
            return "Prompts for explicit approval before edits or shell commands."
        }
    }
}
