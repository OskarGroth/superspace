import Foundation
import CoreGraphics
import simd

/// Pure CPU layout + view-building pass (`Store -> SceneBuilder -> RenderScene`).
/// Strictly AppKit-free and guarantees ZERO mutations to `WorkspaceState` and ZERO OSR/PTY resize side effects.
public enum SceneBuilder {
    /// Computes the exact bounded Live Web Preview viewport rect inside `slotRect`.
    /// - `.desktop`: fills `slotRect` 1:1.
    /// - `.iphone`: centers a crisp `390pt`-wide viewport (clamped to `<= slotRect.width`) horizontally inside `slotRect`.
    public static func computeWebViewportRect(in slotRect: CGRect, mode: WebPreviewViewportMode) -> CGRect {
        guard mode == .iphone else { return slotRect }
        let targetW = min(WebPreviewViewportMode.iPhoneViewportWidthPt, slotRect.width)
        let centeredX = slotRect.minX + (slotRect.width - targetW) * 0.5
        return CGRect(x: centeredX, y: slotRect.minY, width: targetW, height: slotRect.height)
    }

    public static func build(
        ctx: RenderContext,
        state: WorkspaceState,
        chatVirtualizer: ChatVirtualizer,
        commandPalette: CommandPaletteController,
        webProvider: WebTextureProvider,
        terminalProvider: TerminalSurfaceProvider,
        imageCache: ChatImageTextureCache,
        isRemoteTerminalConnected: Bool,
        remoteTerminalStatusLabel: String?,
        windowW: Float,
        windowH: Float,
        scale: Float,
        useNativeOverlayComposer: Bool,
        onRequestSessionImage: ((String, String) -> Void)?,
        appWindowProvider: AppWindowTextureProvider? = nil,
        swiftuiProvider: SwiftUIPreviewTextureProvider? = nil,
        selectionDragUpdatePt: CGPoint? = nil
    ) -> RenderScene {
        let W = max(1, windowW)
        let H = max(1, windowH)
        let pxW = max(4, Int((CGFloat(W) * CGFloat(scale)).rounded()))
        let pxH = max(4, Int((CGFloat(H) * CGFloat(scale)).rounded()))
        let light = Float(clamp01(state.themeSpring.position))
        let expClamped = Float(clamp01(state.expansionSpring.position))
        let summonRaw = (state.presentationMode == .osPlane) ? Float(clamp01(state.spaceSummonSpring.position)) : 1.0
        // Animate in smoothly over real OS-level WindowServer background blur, then settle at 1.0 (100% opaque).
        let backdropAlpha = (state.presentationMode == .osPlane) ? smoothstep(0.06, 0.94, summonRaw) : 1.0
        let workspaceAlpha = (state.presentationMode == .osPlane) ? smoothstep(0.12, 0.94, summonRaw) : 1.0
        let ambientBlend = (state.presentationMode == .osPlane) ? (1.0 - smoothstep(0.05, 0.85, summonRaw)) : 0.0
        let safeTopPt: Float = max(0, state.safeArea.top)
        let safeBottomPt: Float = max(0, state.safeArea.bottom)
        let safeLeftPt: Float = max(0, state.safeArea.left)
        let safeRightPt: Float = max(0, state.safeArea.right)
        let isCompactPhone = (W < 680)
        state.isCompactPhoneLayout = isCompactPhone
        // Honor live software keyboard lift across ALL viewport widths (iPhone portrait, landscape, and iPad)
        let keyboardPt: Float = max(0, state.keyboardHeightPt)
        let bottomLiftPt: Float = max(safeBottomPt, keyboardPt)
        let compactHeaderTopPt: Float = max(12, safeTopPt)
        let compactHeaderH: Float = isCompactPhone ? 44.0 : 0.0
        let compactStageTopPt: Float = compactHeaderTopPt + compactHeaderH
        let compactStageW: Float = max(320, W - safeLeftPt - safeRightPt)
        let hasNotchBand = !isCompactPhone && (state.safeArea.top >= 24 && state.safeArea.topCutoutRectPt.width > 20)
        let nonNotchMenuPush: Float = (hasNotchBand || isCompactPhone) ? 0.0 : (Float(clamp01(state.menuBarRevealSpring.position)) * 30.0)
        let bloomLiftY: Float = (state.presentationMode == .osPlane) ? (1.0 - summonRaw) * 28.0 : 0.0
        let workspaceTopOffset: Float = safeTopPt + bloomLiftY
        let ambientPillExpand: Float = (state.presentationMode == .osPlane)
            ? Float(clamp01(state.ambientPillSpring.position))
            : 1.0

        ctx.beginFrame(
            scale: scale,
            light: light,
            contrast: state.paletteContrast,
            contrastFactor: Float(state.contrastSpring.position)
        )

        let slots: [CompanionSlotKind] = Array(state.companionSlots.prefix(2))
        let fsIdx = slots.isEmpty ? 0 : max(0, min(state.activeFullscreenSlotIndex, slots.count - 1))
        let activeFSKind: CompanionSlotKind? = slots.isEmpty ? nil : slots[fsIdx]

        // Include active + smoothly exiting companion slots for 120Hz Apple spring space transitions
        var displaySlots: [CompanionSlotKind] = state.slotTransitionOrder.filter { kind in
            slots.contains(kind) || state.slotPresence(kind) > 0.01
        }
        for kind in slots where !displaySlots.contains(kind) {
            displaySlots.append(kind)
        }
        let displayCount = displaySlots.count
        let displayFSIdx = activeFSKind.flatMap { displaySlots.firstIndex(of: $0) } ?? 0
        let totalPresence = displaySlots.reduce(Float(0)) { $0 + state.slotPresence($1) }
        let companionPresence = min(1.0, max(0.0, totalPresence))
        let effectiveSlotReserve: Float = 260 + min(1.0, max(0.0, totalPresence - 1.0)) * 220

        // Full-Canvas Adaptive Postures: when Flow, Constellation, or Settings is active,
        // smoothly dissolve the dead empty Chat column on 120Hz springs so the active posture
        // (and any Peeked proof beside Flow) owns the entire calm canvas to the right of Sidebar.
        let hasStandalonePosture = displaySlots.contains(where: { $0.isStandaloneCanvasPosture })
        let standalonePresence: Float = hasStandalonePosture
            ? (displaySlots.filter(\.isStandaloneCanvasPosture).map { state.slotPresence($0) }.max() ?? 0)
            : 0.0
        let standaloneCanvasT: Float = hasStandalonePosture
            ? smoothstep(0.0, 0.92, min(1.0, standalonePresence))
            : 0.0

        // Responsive FlexLayout honoring interactive column splitter widths (`sidebarWidthPt` & `chatSplitRatio`)
        let sidebarW = max(168, min(state.sidebarWidthPt, W * 0.28))
        let remainingW = max(360, W - sidebarW)
        let ratio = max(0.26, min(0.62, state.chatSplitRatio))
        let chatTargetW = max(290, min(remainingW - effectiveSlotReserve, remainingW * ratio))
        let composerH = Float(max(44, min(124, state.composerHeightPt)))
        let isSettingsSolePosture = (slots == [.settings] && expClamped < 0.05 && ambientBlend < 0.25 && state.slotPresence(.settings) > 0.35)
        let standaloneBottomClearance = isSettingsSolePosture ? (18 + bottomLiftPt) : (composerH + 34 + bottomLiftPt)

        var companionBoxes: [LayoutBox] = []
        companionBoxes.reserveCapacity(displayCount)
        for i in 0..<displayCount {
            let p = state.slotPresence(displaySlots[i])
            companionBoxes.append(LayoutBox(
                id: "slot-\(i)",
                minWidth: max(0, 210 * p),
                flexGrow: max(0.001, p),
                flexShrink: 1.0
            ))
        }

        let rootBox = LayoutBox(
            id: "root",
            axis: .horizontal,
            gap: 0,
            align: .stretch,
            children: [
                LayoutBox(id: "sidebar", width: sidebarW, minWidth: 168, flexGrow: 0, flexShrink: 0),
                LayoutBox(
                    id: "chat",
                    width: chatTargetW,
                    minWidth: 290,
                    maxWidth: max(320, remainingW - 260),
                    flexGrow: 0,
                    flexShrink: 1.0
                ),
                LayoutBox(
                    id: "companions",
                    axis: .horizontal,
                    gap: 12,
                    padding: EdgeInsets(top: 14 + workspaceTopOffset + nonNotchMenuPush, right: 14, bottom: 14 + safeBottomPt, left: 10),
                    align: .stretch,
                    minWidth: 250,
                    flexGrow: 1.0,
                    flexShrink: 1.0,
                    children: companionBoxes
                )
            ]
        )
        let resolved = FlexLayout.compute(rootBox, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)))
        let standaloneResolved: ResolvedRect?
        if standaloneCanvasT > 0.001 {
            let standaloneRootBox = LayoutBox(
                id: "standalone-root",
                axis: .horizontal,
                gap: 0,
                align: .stretch,
                children: [
                    LayoutBox(id: "sidebar", width: sidebarW, minWidth: 168, flexGrow: 0, flexShrink: 0),
                    LayoutBox(
                        id: "companions",
                        axis: .horizontal,
                        gap: 16,
                        padding: EdgeInsets(
                            top: 14 + workspaceTopOffset + nonNotchMenuPush,
                            right: 18,
                            bottom: standaloneBottomClearance,
                            left: 16
                        ),
                        align: .stretch,
                        minWidth: 260,
                        flexGrow: 1.0,
                        flexShrink: 1.0,
                        children: companionBoxes
                    )
                ]
            )
            standaloneResolved = FlexLayout.compute(standaloneRootBox, in: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)))
        } else {
            standaloneResolved = nil
        }
        let sidebarRect = resolved.rect(for: "sidebar") ?? CGRect(x: 0, y: 0, width: CGFloat(sidebarW), height: CGFloat(H))
        let splitChatRect = resolved.rect(for: "chat") ?? CGRect(x: CGFloat(sidebarW), y: 0, width: 380, height: CGFloat(H))
        // When no companion slots are open, center Chat calmly on the open obsidian canvas;
        // smoothly glide into split layout via 120Hz spring presence when a companion slot opens.
        let soloChatW = min(760, max(320, remainingW - 80))
        let soloChatRect = CGRect(
            x: CGFloat(sidebarW + (remainingW - soloChatW) * 0.5),
            y: 0,
            width: CGFloat(soloChatW),
            height: CGFloat(H)
        )
        let chatRect: CGRect
        if isCompactPhone {
            chatRect = CGRect(x: CGFloat(safeLeftPt), y: 0, width: CGFloat(compactStageW), height: CGFloat(H))
        } else {
            chatRect = (companionPresence < 0.999)
                ? lerpRect(soloChatRect, splitChatRect, t: CGFloat(companionPresence))
                : splitChatRect
        }

        let rawVoiceT = Float(clamp01(state.voiceModeSpring.position))
        // When collapsed in Ambient Floating Sky (`osPlane` hidden), smoothly fold full-canvas Voice Mode
        // down into the draggable floating Ambient Orb / Voice Capsule instead of floating a full-screen overlay over macOS.
        let voiceT = (state.presentationMode == .osPlane) ? (rawVoiceT * smoothstep(0.06, 0.94, summonRaw)) : rawVoiceT
        let voiceWorkspaceReveal = 1.0 - smoothstep(0.0, 0.72, voiceT)
        let voicePeekSlotIdx: Int? = (displayFSIdx < displayCount && displaySlots[displayFSIdx] != .settings)
            ? displayFSIdx
            : displaySlots.lastIndex(where: { $0 != .settings })
        let voicePeekT: Float = (voicePeekSlotIdx != nil && W >= 680)
            ? (Float(clamp01(state.voiceModePeekSpring.position)) * smoothstep(0.15, 0.85, voiceT))
            : 0.0
        let voiceColW: Float = min(440, max(300, W * 0.42))
        let voicePeekSlotRect = CGRect(
            x: CGFloat(voiceColW + 18),
            y: CGFloat(max(54, safeTopPt + 48)),
            width: max(220, CGFloat(W - voiceColW - 38)),
            height: max(180, CGFloat(H - max(54, safeTopPt + 48) - max(22, safeBottomPt + 18)))
        )
        let splitChromeAlpha = (1.0 - smoothstep(0.04, 0.48, expClamped)) * workspaceAlpha * voiceWorkspaceReveal
        let rawSplitChatAlpha = (1.0 - smoothstep(0.08, 0.56, expClamped)) * workspaceAlpha * voiceWorkspaceReveal
        let compactActiveSlotKind: CompanionSlotKind? = isCompactPhone
            ? (slots.contains(.settings) ? .settings : (activeFSKind ?? slots.last))
            : nil
        let splitChatAlpha: Float = isCompactPhone
            ? ((compactActiveSlotKind == nil) ? (workspaceAlpha * voiceWorkspaceReveal) : 0.0)
            : (rawSplitChatAlpha * (1.0 - smoothstep(0.0, 0.65, standaloneCanvasT)))
        state.isChatVisible = (splitChatAlpha > 0.25)
        if voiceT <= 0.55 {
            state.lastVoiceModeVisibleDecisionTarget = nil
        }

        // Compute morphed + 120Hz spring-transitioned rects for each displayed companion slot
        var displaySlotRectsPt: [CGRect] = []
        displaySlotRectsPt.reserveCapacity(displayCount)
        let fullWindowRect = CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H))
        let isCompactQuickCaptureEditing = isCompactPhone && compactActiveSlotKind == .flow && state.workQuickCaptureFocused
        let compactSlotBottomClearance: Float = (compactActiveSlotKind == .settings)
            ? (14 + safeBottomPt)
            : (isCompactQuickCaptureEditing ? (12 + bottomLiftPt) : (composerH + bottomLiftPt + 20))
        let compactStageSlotRect = CGRect(
            x: CGFloat(safeLeftPt),
            y: CGFloat(compactStageTopPt),
            width: CGFloat(compactStageW),
            height: CGFloat(max(120, H - compactStageTopPt - compactSlotBottomClearance))
        )
        for i in 0..<displayCount {
            if isCompactPhone {
                displaySlotRectsPt.append(compactStageSlotRect)
                continue
            }
            let kind = displaySlots[i]
            let p = state.slotPresence(kind)
            let splitSlotRect = resolved.rect(for: "slot-\(i)") ?? CGRect(x: splitChatRect.maxX + 10, y: 46, width: 420, height: CGFloat(H - 60))
            let fullStageSlotRect = standaloneResolved?.rect(for: "slot-\(i)") ?? splitSlotRect
            let baseSlotRect = (standaloneCanvasT > 0.001)
                ? lerpRect(splitSlotRect, fullStageSlotRect, t: CGFloat(standaloneCanvasT))
                : splitSlotRect
            let isPeekTarget = (voicePeekSlotIdx == i && voicePeekT > 0.005)
            if i == displayFSIdx {
                let morphed = lerpRect(baseSlotRect, fullWindowRect, t: CGFloat(expClamped))
                let slideX = CGFloat((1.0 - p) * 20.0 * (1.0 - expClamped))
                let normalRect = CGRect(
                    x: max(0, morphed.origin.x + slideX),
                    y: max(0, morphed.origin.y),
                    width: min(CGFloat(W), max(60, morphed.width)),
                    height: min(CGFloat(H), max(120, morphed.height))
                )
                displaySlotRectsPt.append(isPeekTarget ? lerpRect(normalRect, voicePeekSlotRect, t: CGFloat(voicePeekT)) : normalRect)
            } else {
                let slideX = CGFloat((1.0 - p) * 20.0)
                let normalRect = CGRect(
                    x: baseSlotRect.origin.x + slideX,
                    y: baseSlotRect.origin.y,
                    width: max(40, baseSlotRect.width),
                    height: baseSlotRect.height
                )
                displaySlotRectsPt.append(isPeekTarget ? lerpRect(normalRect, voicePeekSlotRect, t: CGFloat(voicePeekT)) : normalRect)
            }
        }
        // Map active `state.companionSlots` order into `slotRectsPt` so slot indices stay 100% stable
        var slotRectsPt: [CGRect] = []
        slotRectsPt.reserveCapacity(slots.count)
        for kind in slots {
            if let dIdx = displaySlots.firstIndex(of: kind) {
                slotRectsPt.append(displaySlotRectsPt[dIdx])
            } else {
                slotRectsPt.append(CGRect(x: splitChatRect.maxX + 10, y: 46, width: 420, height: CGFloat(H - 60)))
            }
        }
        let activeArtifactRectPt: CGRect = (displayFSIdx < displaySlotRectsPt.count) ? displaySlotRectsPt[displayFSIdx] : .zero

        let fsRadiusPt = max(0, 14.0 * (1.0 - smoothstep(0.0, 0.96, expClamped)))
        var webSlotGeo: Pass0SlotGeometry? = nil
        var shaderSlotGeo: Pass0SlotGeometry? = nil
        var appWindowSlotGeo: Pass0SlotGeometry? = nil
        var swiftuiSlotGeo: Pass0SlotGeometry? = nil
        var webSlotRectPt: CGRect? = nil
        var terminalSlotRectPt: CGRect? = nil
        var diffsSlotRectPt: CGRect? = nil
        var surfaceSlotRectPt: CGRect? = nil
        var appWindowSlotRectPt: CGRect? = nil
        var appWindowSlotOpacity: Float = 0
        var orchestrationSlotRectPt: CGRect? = nil
        var flowSlotRectPt: CGRect? = nil
        var swiftuiSlotRectPt: CGRect? = nil
        var swiftuiTextureViewportRectPt: CGRect? = nil
        var swiftuiExpectedRunKey: String? = nil
        var fileViewerSlotRectPt: CGRect? = nil
        var diffSlotClipPx: SIMD4<Float> = .zero

        var diffMaxScrollY: Double? = nil
        var artifactMaxScrollY: Double? = nil
        var settingsMaxScrollY: Double? = nil
        var appWindowMaxScrollY: Double? = nil
        var orchestrationMaxScrollY: Double? = nil
        var flowMaxScrollY: Double? = nil
        var routinesMaxScrollY: Double? = nil
        var swiftuiMaxScrollY: Double? = nil
        var fileViewerMaxScrollY: Double? = nil
        var desiredTerminalGrid: (cols: Int, rows: Int)? = nil
        var clampedTerminalScrollLines: Int? = nil

        // 0. Companion Slots (Pass 0B: Diffs / Terminal / Surface / Web / Shader / Settings)
        ctx.activeLayer = .nativeArtifact
        var drawOrder: [Int] = []
        for i in 0..<displayCount where i != displayFSIdx { drawOrder.append(i) }
        if displayFSIdx < displayCount {
            drawOrder.append(displayFSIdx)
        }

        for idx in drawOrder {
            let kind = displaySlots[idx]
            if isCompactPhone && kind != compactActiveSlotKind {
                continue
            }
            let rectPt = displaySlotRectsPt[idx]
            let isFS = (idx == displayFSIdx)
            let presence = state.slotPresence(kind)
            let presenceAlpha = isCompactPhone ? 1.0 : smoothstep(0.0, 0.72, presence)
            let isPeekedSlot = (voicePeekSlotIdx == idx && kind != .settings)
            let slotVoiceAlpha = isPeekedSlot ? max(voiceWorkspaceReveal, voicePeekT) : voiceWorkspaceReveal
            let baseAlpha: Float = (isCompactPhone || isFS || (isPeekedSlot && voicePeekT > 0.01)) ? workspaceAlpha : splitChromeAlpha
            let slotAlpha: Float = baseAlpha * presenceAlpha * slotVoiceAlpha
            if slotAlpha <= 0.01 || rectPt.width < 48 { continue }

            let slotRadiusPt: Float = isFS ? fsRadiusPt : 14.0
            let slotRectPx = SIMD4<Float>(
                Float(rectPt.minX) * scale,
                Float(rectPt.minY) * scale,
                Float(rectPt.width) * scale,
                Float(rectPt.height) * scale
            )

            let hitRectPt: CGRect = (kind == .web)
                ? Self.computeWebViewportRect(in: rectPt, mode: state.webPreviewViewportMode)
                : rectPt
            if let activeIdx = slots.firstIndex(of: kind), presence > 0.45 {
                ctx.hitRegions.append(HitRegion(rectPt: hitRectPt, action: .focusSlot(activeIdx), region: .slot))
            }
            if isFS && presence > 0.45 {
                ctx.hitRegions.append(HitRegion(rectPt: hitRectPt, action: .artifactArea, region: .slot))
            }

            switch kind {
            case .flow:
                flowSlotRectPt = rectPt
                let flowScrollResult = FlowSurfaceView.render(
                    ctx: ctx,
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha,
                    isCompactPhone: isCompactPhone
                )
                if state.flowDisplayMode == .routines {
                    routinesMaxScrollY = flowScrollResult
                } else {
                    flowMaxScrollY = flowScrollResult
                }
            case .diffs:
                diffsSlotRectPt = rectPt
                diffSlotClipPx = slotRectPx
                diffMaxScrollY = DiffsView.render(
                    ctx: ctx,
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha
                )
            case .terminal:
                terminalSlotRectPt = rectPt
                let termMetrics = TerminalView.render(
                    ctx: ctx,
                    state: state,
                    terminalProvider: terminalProvider,
                    isRemoteConnected: isRemoteTerminalConnected,
                    remoteStatusLabel: remoteTerminalStatusLabel,
                    rectPt: rectPt,
                    radiusPt: slotRadiusPt,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha,
                    hoverPointPt: state.hoverPointPt
                )
                clampedTerminalScrollLines = termMetrics.clampedScrollLines
                if state.expansionSpring.isSettled {
                    desiredTerminalGrid = termMetrics.gridSize
                }
            case .surface:
                surfaceSlotRectPt = rectPt
                artifactMaxScrollY = NativeSurfaceView.render(
                    ctx: ctx,
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha
                )
            case .web:
                let webViewportRect = Self.computeWebViewportRect(in: rectPt, mode: state.webPreviewViewportMode)
                let webViewportPx = SIMD4<Float>(
                    Float(webViewportRect.minX) * scale,
                    Float(webViewportRect.minY) * scale,
                    Float(webViewportRect.width) * scale,
                    Float(webViewportRect.height) * scale
                )
                let webRadiusPt: Float = (state.webPreviewViewportMode == .iphone) ? 20.0 : slotRadiusPt
                webSlotRectPt = webViewportRect
                webSlotGeo = Pass0SlotGeometry(
                    rectPt: webViewportRect,
                    rectPx: webViewportPx,
                    radiusPx: webRadiusPt * scale,
                    opacity: slotAlpha
                )
                if state.webPreviewViewportMode == .iphone {
                    let frameBorder = mixColor(
                        SIMD4<Float>(1, 1, 1, 0.14),
                        SIMD4<Float>(0.07, 0.07, 0.08, 0.14),
                        light
                    )
                    ctx.addSolidRect(
                        x: Float(webViewportRect.minX),
                        y: Float(webViewportRect.minY),
                        w: Float(webViewportRect.width),
                        h: Float(webViewportRect.height),
                        radius: webRadiusPt,
                        fill: .zero,
                        border: frameBorder,
                        borderWidth: 1.0,
                        opacity: slotAlpha
                    )
                }
            case .shader:
                shaderSlotGeo = Pass0SlotGeometry(
                    rectPt: rectPt,
                    rectPx: slotRectPx,
                    radiusPx: slotRadiusPt * scale,
                    opacity: slotAlpha
                )
            case .settings:
                let fsPadTop: CGFloat = (isFS && expClamped > 0.4) ? CGFloat(14 + safeTopPt) : 0
                let settingsRect = fsPadTop > 0
                    ? CGRect(x: rectPt.minX, y: rectPt.minY + fsPadTop, width: rectPt.width, height: max(80, rectPt.height - fsPadTop))
                    : rectPt
                let settingsResult = SettingsSurfaceView.render(
                    ctx: ctx,
                    state: state,
                    backdrop: state.backdropConfig,
                    slotRect: settingsRect,
                    scrollY: Float(state.settingsScrollY),
                    alpha: slotAlpha,
                    osrRunning: webProvider.isRunning,
                    osrStatusNote: webProvider.statusNote,
                    hoverPointPt: state.hoverPointPt
                )
                for hit in settingsResult.hitRegions {
                    ctx.hitRegions.append(HitRegion(
                        rectPt: hit.rectPt,
                        action: .settingsSurfaceAction(hit.action),
                        accessibilityLabel: hit.accessibilityLabel,
                        region: .slot,
                        semantics: hit.semantics
                    ))
                }
                settingsMaxScrollY = settingsResult.maxScrollY
            case .appWindow:
                appWindowSlotRectPt = rectPt
                appWindowSlotOpacity = slotAlpha
                if appWindowProvider?.latestTexture != nil {
                    appWindowSlotGeo = Pass0SlotGeometry(
                        rectPt: rectPt,
                        rectPx: slotRectPx,
                        radiusPx: slotRadiusPt * scale,
                        opacity: slotAlpha
                    )
                } else {
                    let prevLayer = ctx.activeLayer
                    ctx.activeLayer = .base
                    appWindowMaxScrollY = AppWindowSlotView.render(
                        ctx: ctx,
                        state: state,
                        appWindowProvider: appWindowProvider,
                        rectPt: rectPt,
                        isFullscreenSlot: isFS,
                        expClamped: expClamped,
                        safeTopInset: safeTopPt,
                        alpha: slotAlpha
                    )
                    ctx.activeLayer = prevLayer
                }
            case .orchestration:
                orchestrationSlotRectPt = rectPt
                orchestrationMaxScrollY = OrchestrationView.render(
                    ctx: ctx,
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha
                )
            case .swiftui:
                let isActiveSwiftUISlot = state.companionSlots.contains(.swiftui)
                if isActiveSwiftUISlot {
                    swiftuiSlotRectPt = rectPt
                }
                let prevLayer = ctx.activeLayer
                ctx.activeLayer = .base
                let swResult = SwiftUIPreviewSlotView.render(
                    ctx: ctx,
                    state: state,
                    provider: swiftuiProvider,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha,
                    interactive: isActiveSwiftUISlot
                )
                ctx.activeLayer = prevLayer
                if isActiveSwiftUISlot {
                    swiftuiMaxScrollY = swResult.maxScrollY
                    swiftuiExpectedRunKey = swResult.expectedRunKey
                }
                if let texRect = swResult.textureViewportRectPt,
                   let expKey = swResult.expectedRunKey,
                   swiftuiProvider?.textureRunKey == expKey,
                   swiftuiProvider?.latestTexture != nil {
                    if isActiveSwiftUISlot {
                        swiftuiTextureViewportRectPt = texRect
                    }
                    let texPx = SIMD4<Float>(
                        Float(texRect.minX) * scale,
                        Float(texRect.minY) * scale,
                        Float(texRect.width) * scale,
                        Float(texRect.height) * scale
                    )
                    let texRadius: Float = (swiftuiProvider?.isSimulatorStreaming == true) ? 20.0 : 12.0
                    swiftuiSlotGeo = Pass0SlotGeometry(
                        rectPt: texRect,
                        rectPx: texPx,
                        radiusPx: texRadius * scale,
                        opacity: slotAlpha
                    )
                }
            case .fileViewer:
                fileViewerSlotRectPt = rectPt
                fileViewerMaxScrollY = FileViewerView.render(
                    ctx: ctx,
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha
                )
            }
        }

        // 1. Sidebar (desktop) & 2. Split Chat Thread (`.base`)
        let sidebarTopPush: Float = (state.presentationMode == .osPlane) ? nonNotchMenuPush : 0.0
        var sidebarMaxScrollY: Double = state.sidebarMaxScrollY
        if !isCompactPhone {
            sidebarMaxScrollY = SidebarView.render(
                ctx: ctx,
                state: state,
                sidebarRect: sidebarRect,
                windowH: H,
                topInset: workspaceTopOffset + sidebarTopPush,
                expClamped: expClamped,
                splitChromeAlpha: splitChromeAlpha
            )
        }

        let chatResult = ChatView.render(
            ctx: ctx,
            state: state,
            virtualizer: chatVirtualizer,
            chatRect: chatRect,
            windowW: W,
            windowH: H,
            topInset: isCompactPhone ? compactStageTopPt : (workspaceTopOffset + nonNotchMenuPush),
            bottomInset: (isCompactPhone || keyboardPt > 0) ? bottomLiftPt : 0,
            composerH: composerH,
            expClamped: isCompactPhone ? 0 : expClamped,
            splitChatAlpha: splitChatAlpha,
            imageCache: imageCache,
            onRequestSessionImage: onRequestSessionImage,
            isCompactPhone: isCompactPhone
        )
        ctx.renderSelectionAndSearchHighlights(
            chatClipPx: chatResult.clipPx,
            diffSlotClipPx: diffSlotClipPx,
            splitChatAlpha: splitChatAlpha,
            selectionDragPreviewPt: selectionDragUpdatePt
        )

        // 2B. Floating 120Hz hover-only column resize handles — desktop only
        ctx.activeLayer = .base
        if !isCompactPhone && splitChromeAlpha > 0.25 {
            let sideTrackX = Float(sidebarRect.width) - 56.0 * expClamped
            let isDragging = (state.activeResizeDivider == "sidebar")
            let focus = Float(max(0.0, min(1.0, state.sidebarHandleFocusSpring.position)))
            let baseAlpha: Float = isDragging ? 0.68 : (focus * 0.44)
            if baseAlpha > 0.008 {
                let handleW: Float = 3.0 + focus * 0.8
                let handleH: Float = 28.0 + focus * 18.0
                let centerY = Float(max(72.0, min(Double(max(144.0, H - 72)), state.sidebarHandleYSpring.position)))
                let handleCol = mixColor(SIMD4<Float>(1, 1, 1, baseAlpha), SIMD4<Float>(0.08, 0.14, 0.26, baseAlpha), light)
                ctx.addSolidRect(
                    x: sideTrackX - handleW * 0.5, y: centerY - handleH * 0.5,
                    w: handleW, h: handleH,
                    radius: handleW * 0.5, fill: handleCol, opacity: splitChromeAlpha
                )
            }
            if splitChromeAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(sideTrackX - 5), y: 12, width: 10, height: CGFloat(max(40, H - 24))),
                    action: .startResizeDivider("sidebar")
                ))
            }
        }
        if !isCompactPhone && displayCount > 0 && companionPresence > 0.25 && splitChatAlpha > 0.25 {
            let chatTrackX = Float(chatRect.maxX) + 1.5
            let isDragging = (state.activeResizeDivider == "chat")
            let focus = Float(max(0.0, min(1.0, state.chatHandleFocusSpring.position)))
            let baseAlpha: Float = isDragging ? 0.68 : (focus * 0.44)
            if baseAlpha > 0.008 {
                let handleW: Float = 3.0 + focus * 0.8
                let handleH: Float = 28.0 + focus * 18.0
                let centerY = Float(max(72.0, min(Double(max(144.0, H - 72)), state.chatHandleYSpring.position)))
                let handleCol = mixColor(SIMD4<Float>(1, 1, 1, baseAlpha), SIMD4<Float>(0.08, 0.14, 0.26, baseAlpha), light)
                ctx.addSolidRect(
                    x: chatTrackX - handleW * 0.5, y: centerY - handleH * 0.5,
                    w: handleW, h: handleH,
                    radius: handleW * 0.5, fill: handleCol, opacity: splitChatAlpha
                )
            }
            if splitChatAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(chatTrackX - 5), y: 46, width: 10, height: CGFloat(max(60, H - 60))),
                    action: .startResizeDivider("chat")
                ))
            }
        }

        // 3. Morphing Composer Anchor Rect (Split <-> Full-Canvas Posture <-> Fullscreen Sky <-> Ambient Floating Sky over macOS)
        let splitCompRect = CGRect(
            x: chatRect.minX + 16,
            y: CGFloat(H - composerH - 18 - bottomLiftPt),
            width: chatRect.width - 32,
            height: CGFloat(composerH)
        )
        let standaloneCapsuleW: CGFloat = min(560, max(300, CGFloat(remainingW) - 64))
        let standaloneCompRect = CGRect(
            x: CGFloat(sidebarW) + (CGFloat(remainingW) - standaloneCapsuleW) * 0.5,
            y: CGFloat(H - composerH - 18 - bottomLiftPt),
            width: standaloneCapsuleW,
            height: CGFloat(composerH)
        )
        let baseSplitCompRect = (standaloneCanvasT > 0.001)
            ? lerpRect(splitCompRect, standaloneCompRect, t: CGFloat(standaloneCanvasT))
            : splitCompRect
        let skyCapsuleW: CGFloat = min(520, CGFloat(W) - 48)
        let skyCompRect = CGRect(
            x: (CGFloat(W) - skyCapsuleW) * 0.5,
            y: CGFloat(H - composerH - 24 - bottomLiftPt),
            width: skyCapsuleW,
            height: CGFloat(composerH)
        )
        let workspaceCompRect = lerpRect(baseSplitCompRect, skyCompRect, t: CGFloat(expClamped))
        let fullAmbientW: CGFloat = min(320, CGFloat(W) - 48)
        let tuckedOrbSize: CGFloat = 44
        let ambientCapsuleW: CGFloat = tuckedOrbSize + (fullAmbientW - tuckedOrbSize) * CGFloat(ambientPillExpand)
        let ambientCapsuleH: CGFloat = tuckedOrbSize + (CGFloat(composerH) - tuckedOrbSize) * CGFloat(ambientPillExpand)
        let ambientCompRect = Self.computeAmbientCapsuleRect(
            windowW: CGFloat(W),
            windowH: CGFloat(H),
            capsuleW: ambientCapsuleW,
            capsuleH: ambientCapsuleH,
            safeTopPt: CGFloat(safeTopPt),
            safeBottomPt: CGFloat(safeBottomPt),
            anchorNormX: state.ambientAnchorNormX,
            anchorNormY: state.ambientAnchorNormY
        )
        let capsuleRect: CGRect
        if isCompactPhone {
            let phoneCapW = max(240, CGFloat(compactStageW) - 24)
            capsuleRect = CGRect(
                x: CGFloat(safeLeftPt) + 12,
                y: CGFloat(H - composerH - bottomLiftPt - 10),
                width: phoneCapW,
                height: CGFloat(composerH)
            )
        } else {
            capsuleRect = (state.presentationMode == .osPlane)
                ? lerpRect(ambientCompRect, workspaceCompRect, t: CGFloat(summonRaw))
                : workspaceCompRect
        }

        // 4. Approval Card & Wallet Turn Deck (`.skyBack` / `.skyFront`)
        let ambientHitPad: CGFloat = (ambientPillExpand < 0.5) ? 8 : 12
        var ambientInteractiveRectsPt: [CGRect] = [capsuleRect.insetBy(dx: -ambientHitPad, dy: -ambientHitPad)]
        let pendingAttachmentStripH: Float = state.pendingAttachments.isEmpty
            ? 0
            : SkyOverlayView.layoutPendingAttachmentChips(
                attachments: state.pendingAttachments,
                capsuleWidthPt: Float(capsuleRect.width),
                atlas: ctx.atlas
            ).totalHeightPt
        if pendingAttachmentStripH > 0 {
            ambientInteractiveRectsPt.append(CGRect(
                x: capsuleRect.minX - 6,
                y: capsuleRect.minY - CGFloat(pendingAttachmentStripH) - 2,
                width: capsuleRect.width + 12,
                height: CGFloat(pendingAttachmentStripH)
            ))
        }
        let usesTouchTargets = state.usesTouchTargets || isCompactPhone
        let wantsMentionWhisperOrRecovery = !state.isMentionPopupEffectivelyVisible
            && (state.activeLeadingMentionParse != nil || state.activeFailedMentionDraft != nil)
        let whisperStripH: Float = usesTouchTargets ? 48.0 : 36.0
        // P1 #6: On tight vertical viewports (e.g. 844x390 landscape iPhone + 162pt keyboard), approval safety
        // always wins over the whisper hint — suppress whisper strip whenever clearance cannot fit both without overlap!
        let hasPendingApproval = (state.pendingRequests.first != nil)
        let clearanceForApprovalAndWhisper = Float(capsuleRect.minY) - pendingAttachmentStripH - whisperStripH
        var suppressMentionWhisperForApproval = hasPendingApproval && wantsMentionWhisperOrRecovery && (clearanceForApprovalAndWhisper < 190.0)
        let mentionWhisperReserveH: Float = (wantsMentionWhisperOrRecovery && !suppressMentionWhisperForApproval) ? whisperStripH : 0.0
        let proposedWhisperTopY: Float = Float(capsuleRect.minY) - pendingAttachmentStripH - whisperStripH
        var approvalTopY = Float(capsuleRect.minY) - pendingAttachmentStripH - mentionWhisperReserveH
        var approvalCardRectPt: CGRect? = nil
        if let pendingReq = state.pendingRequests.first {
            let prevTop = approvalTopY
            // When Voice Mode is active, anchor ApprovalCard cleanly above Voice Mode's 56pt bottom dock;
            // otherwise lift `approvalAnchorRect` strictly ABOVE pending attachments AND any mention whisper/recovery strip
            // so the whisper chip can NEVER overlap or conceal an interactive Allow/Deny button!
            let approvalAnchorRect: CGRect
            if voiceT > 0.05 {
                let voiceDockTopY = CGFloat(H) - CGFloat(96 + safeBottomPt)
                let colW: CGFloat = (voicePeekT > 0.25) ? CGFloat(voiceColW) : CGFloat(W)
                let cardAnchorW = min(520, max(240, colW - 36))
                approvalAnchorRect = CGRect(
                    x: (colW - cardAnchorW) * 0.5,
                    y: voiceDockTopY - 8,
                    width: cardAnchorW,
                    height: 44
                )
            } else {
                approvalAnchorRect = CGRect(
                    x: capsuleRect.minX,
                    y: capsuleRect.minY - CGFloat(pendingAttachmentStripH + mentionWhisperReserveH),
                    width: capsuleRect.width,
                    height: capsuleRect.height
                )
            }
            let approvalOut = ApprovalCardView.render(
                ctx: ctx,
                req: pendingReq,
                state: state,
                capsuleRect: approvalAnchorRect,
                windowW: W
            )
            approvalTopY = approvalOut.topY
            approvalCardRectPt = approvalOut.cardRectPt
            // Hard mathematical post-render safety invariant: if ApprovalCard clamped top at 44pt and still
            // reached down into the proposed whisper strip, suppress the whisper strip completely!
            if let cardRect = approvalCardRectPt,
               wantsMentionWhisperOrRecovery,
               cardRect.maxY > CGFloat(proposedWhisperTopY) - 2.0 {
                suppressMentionWhisperForApproval = true
            }
            if let cardRect = approvalCardRectPt {
                ambientInteractiveRectsPt.append(cardRect.insetBy(dx: -10, dy: -10))
            } else if approvalTopY < prevTop {
                ambientInteractiveRectsPt.append(CGRect(
                    x: capsuleRect.minX - 12,
                    y: CGFloat(approvalTopY) - 10,
                    width: capsuleRect.width + 24,
                    height: CGFloat(prevTop - approvalTopY) + 18
                ))
            }
        }
        let isAmbientDialogueMode = (state.presentationMode == .osPlane && !state.isSummonedTarget && state.ambientDialogueOpen)
        let ambientDeckReveal: Float = isAmbientDialogueMode ? Float(clamp01(state.ambientPillSpring.position)) : 0.0
        let turnDeckReveal: Float = max(expClamped * workspaceAlpha, ambientDeckReveal)
        if let deckBounds = SkyOverlayView.renderTurnDeck(
            ctx: ctx,
            state: state,
            capsuleRect: capsuleRect,
            approvalTopY: approvalTopY,
            expClamped: turnDeckReveal,
            windowW: W,
            windowH: H,
            safeTopPt: safeTopPt,
            isAmbientSky: isAmbientDialogueMode
        ) {
            if isAmbientDialogueMode {
                ambientInteractiveRectsPt.append(deckBounds.insetBy(dx: -8, dy: -8))
            }
        }

        // 5. Top Chrome, Stage Bar, Port/Shader Pills, Search Bar, Morphing Sky Capsule & HUD (`.skyTop`)
        let drawerT: Float = isCompactPhone ? Float(clamp01(state.compactDrawerSpring.position)) : 0.0
        let hideCompactSettingsCapsule = isCompactPhone ? (compactActiveSlotKind == .settings || isCompactQuickCaptureEditing || drawerT > 0.25) : isSettingsSolePosture
        let composerOut: SkyOverlayView.ComposerRenderOutput
        if voiceWorkspaceReveal > 0.02 {
            composerOut = SkyOverlayView.renderTopChromeAndCapsule(
                ctx: ctx,
                state: state,
                slots: slots,
                fsIdx: fsIdx,
                webSlotRectPt: webSlotGeo?.rectPt,
                webSlotOpacity: webSlotGeo?.opacity ?? 0,
                shaderSlotRectPt: shaderSlotGeo?.rectPt,
                shaderSlotOpacity: shaderSlotGeo?.opacity ?? 0,
                appWindowSlotRectPt: appWindowSlotRectPt,
                appWindowSlotOpacity: appWindowSlotOpacity,
                webProvider: webProvider,
                chatRect: chatRect,
                capsuleRect: capsuleRect,
                windowW: W,
                expClamped: isCompactPhone ? 0 : expClamped,
                splitChatAlpha: splitChatAlpha,
                workspaceAlpha: workspaceAlpha * voiceWorkspaceReveal,
                ambientBlend: isCompactPhone ? 0 : ambientBlend,
                ambientPillExpand: isCompactPhone ? 1.0 : ambientPillExpand,
                topInset: isCompactPhone ? compactStageTopPt : workspaceTopOffset,
                useNativeOverlayComposer: useNativeOverlayComposer,
                imageCache: imageCache,
                isCommandPaletteOpen: commandPalette.isOpen,
                hideCapsule: hideCompactSettingsCapsule
            )
        } else {
            composerOut = SkyOverlayView.ComposerRenderOutput(
                inputRectPt: .zero,
                caretRectPt: .zero,
                desiredHeightPt: CGFloat(composerH),
                clampedScrollY: 0,
                layout: nil
            )
        }

        // 5P. Compact Phone Top Header Bar & Liquid Glass Slide-Over Threads Drawer (`W < 680`)
        var compactDrawerRectPt: CGRect = .zero
        if isCompactPhone && voiceWorkspaceReveal > 0.02 {
            let underDrawerHeaderAlpha = workspaceAlpha * voiceWorkspaceReveal * (1.0 - smoothstep(0.05, 0.45, drawerT))
            if underDrawerHeaderAlpha > 0.02 {
                Self.renderCompactPhoneHeader(
                    ctx: ctx,
                    state: state,
                    activeSlotKind: compactActiveSlotKind,
                    safeLeftPt: safeLeftPt,
                    headerTopPt: compactHeaderTopPt,
                    stageW: compactStageW,
                    headerH: compactHeaderH,
                    alpha: underDrawerHeaderAlpha
                )
            }
            if drawerT > 0.01 {
                let drawerRes = Self.renderCompactPhoneDrawer(
                    ctx: ctx,
                    state: state,
                    windowW: W,
                    windowH: H,
                    safeTopPt: compactHeaderTopPt,
                    safeBottomPt: safeBottomPt,
                    drawerT: drawerT * workspaceAlpha * voiceWorkspaceReveal
                )
                compactDrawerRectPt = drawerRes.drawerRectPt
                sidebarMaxScrollY = drawerRes.maxScrollY
            }
        }

        // 5V. Dedicated Serene Full-Canvas Voice Mode (ChatGPT-style Living Glass Companion stage)
        if voiceT > 0.01 {
            if voiceT > 0.55 {
                // Keep pending approval/question hit regions AND non-obscured peeked slot hit regions interactive!
                ctx.hitRegions.removeAll { hit in
                    switch hit.action {
                    case .approveRequest, .denyRequest, .selectQuestionOption, .submitQuestionAnswers:
                        return false
                    default:
                        if let appRect = approvalCardRectPt, hit.rectPt.intersects(appRect) {
                            return true
                        }
                        if voicePeekT > 0.45 && hit.rectPt.intersects(voicePeekSlotRect) {
                            return false
                        }
                        return true
                    }
                }
            }
            VoiceModeView.render(
                ctx: ctx,
                state: state,
                windowW: W,
                windowH: H,
                safeTopPt: safeTopPt,
                safeBottomPt: safeBottomPt,
                voiceT: voiceT,
                hasApprovalCard: approvalCardRectPt != nil,
                approvalCardRectPt: approvalCardRectPt,
                peekT: voicePeekT,
                voiceColWidth: voiceColW
            )
        }

        // 5G2. Quiet transient borderless Undo pill after an agent live-patches the active visual/surface/document.
        if let undo = state.undoableArtifactEdit,
           let art = state.selectedArtifact,
           art.id == undo.artifactId,
           art.revision == undo.currentRevision,
           art.previousRevision == undo.previousRevision {
            let livePreviewOverridesVisual = (art.kind == "visual" && state.previewStatus.activePort != nil)
            let targetSlotRect: CGRect? = livePreviewOverridesVisual
                ? nil
                : ((art.kind == "visual")
                    ? webSlotRectPt
                    : ((art.kind == "surface" || art.kind == "document") ? surfaceSlotRectPt : nil))
            if let sRect = targetSlotRect, sRect.width > 120, sRect.height > 80 {
                let prevLayer = ctx.activeLayer
                ctx.activeLayer = .skyTop
                let pillW: Float = 52
                let pillH: Float = 24
                let pillX = Float(sRect.maxX) - pillW - 12
                let pillY = Float(sRect.minY) + 12
                let fill = mixColor(
                    SIMD4<Float>(0.11, 0.12, 0.14, 0.88),
                    SIMD4<Float>(1.0, 1.0, 1.0, 0.88),
                    light
                )
                ctx.addSolidRect(
                    x: pillX, y: pillY, w: pillW, h: pillH, radius: 12,
                    fill: fill, border: .zero, borderWidth: 0,
                    opacity: 1.0
                )
                let label = "Undo"
                let lw = Float(ctx.atlas.measureWidth(text: label, role: .medium, sizePt: 11.5))
                ctx.drawLine(
                    label,
                    x: pillX + (pillW - lw) * 0.5,
                    y: pillY + 5,
                    role: .medium,
                    sizePt: 11.5,
                    color: ctx.pal.textPrimary,
                    opacity: 0.94
                )
                ctx.hitRegions.append(HitRegion(
                    rectPt: CGRect(x: CGFloat(pillX), y: CGFloat(pillY), width: CGFloat(pillW), height: CGFloat(pillH)),
                    action: .undoArtifactRevision(
                        artifactId: undo.artifactId,
                        targetRevision: undo.previousRevision,
                        expectedRevision: undo.currentRevision
                    ),
                    region: .slot
                ))
                ctx.activeLayer = prevLayer
            }
        }

        // 5G3. Quiet dismissible Liquid Glass Peek Offer pill when a background agent presents an artifact
        // while both companion slots are already occupied (focus ownership invariant: never clobber user's layout!).
        if let offer = state.pendingPeekOffer,
           !state.newSessionSheet.isOpen,
           !state.pairHostSheet.isOpen,
           !commandPalette.isOpen,
           voiceT < 0.3,
           workspaceAlpha > 0.25 {
            let prevLayer = ctx.activeLayer
            ctx.activeLayer = .skyTop
            let pal = ctx.pal
            let atlas = ctx.atlas

            let prefix = "New · "
            let peekLabel = "Peek"
            let peekBtnW = Float(atlas.measureWidth(text: peekLabel, role: .semibold, sizePt: 11.5)) + 16
            let closeSz: Float = 20
            let maxPillW = min(380, max(200, W - 40))
            let titleMaxW = CGFloat(max(60, maxPillW - 24 - peekBtnW - closeSz - 24 - Float(atlas.measureWidth(text: prefix, role: .medium, sizePt: 11.8))))
            let fittedTitle = atlas.truncateSingleLine(text: offer.title, role: .medium, sizePt: 11.8, maxWidthPt: titleMaxW)
            let labelText = "\(prefix)\(fittedTitle)"
            let labelW = Float(atlas.measureWidth(text: labelText, role: .medium, sizePt: 11.8))
            let pillH: Float = 34
            let pillW = min(maxPillW, 14 + labelW + 10 + peekBtnW + 6 + closeSz + 10)
            let pillX = max(16, W - pillW - 18)
            let pillY = max(46, workspaceTopOffset + nonNotchMenuPush + 12)
            let pillClip = SIMD4<Float>(pillX * scale, pillY * scale, pillW * scale, pillH * scale)

            ctx.addShadowRect(
                x: pillX, y: pillY + 6, w: pillW, h: pillH,
                radius: 17, spread: 22, opacity: mixFloat(0.32, 0.14, light) * workspaceAlpha
            )
            ctx.addSkyGlassRect(
                x: pillX, y: pillY, w: pillW, h: pillH,
                radius: 17,
                fill: pal.glassFill,
                border: pal.glassBorder,
                borderWidth: 1.0,
                opacity: workspaceAlpha,
                glassStrength: 1.0
            )
            ctx.drawLine(
                labelText,
                x: pillX + 14, y: pillY + 9.5,
                role: .medium, sizePt: 11.8,
                color: pal.skyTextPrimary, opacity: workspaceAlpha * 0.94, clipPx: pillClip
            )
            let peekX = pillX + 14 + labelW + 10
            let peekFill = mixColor(
                SIMD4<Float>(0.96, 0.96, 0.97, 0.96),
                SIMD4<Float>(0.09, 0.09, 0.10, 0.94),
                light
            )
            let peekInk = mixColor(
                SIMD4<Float>(0.05, 0.05, 0.06, 0.98),
                SIMD4<Float>(0.98, 0.98, 0.99, 0.98),
                light
            )
            let peekRect = CGRect(x: CGFloat(peekX), y: CGFloat(pillY + 5), width: CGFloat(peekBtnW), height: 24)
            ctx.addSolidRect(
                x: peekX, y: pillY + 5, w: peekBtnW, h: 24,
                radius: 12, fill: peekFill, border: .zero, borderWidth: 0,
                opacity: workspaceAlpha, clipPx: pillClip
            )
            let peekTextW = Float(atlas.measureWidth(text: peekLabel, role: .semibold, sizePt: 11.5))
            ctx.drawLine(
                peekLabel,
                x: peekX + (peekBtnW - peekTextW) * 0.5, y: pillY + 10,
                role: .semibold, sizePt: 11.5,
                color: peekInk, opacity: workspaceAlpha, clipPx: pillClip
            )
            let closeX = peekX + peekBtnW + 6
            let closeY = pillY + 7
            let closeFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.09),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.08),
                light
            )
            let closeRect = CGRect(x: CGFloat(closeX), y: CGFloat(closeY), width: CGFloat(closeSz), height: CGFloat(closeSz))
            ctx.addSolidRect(
                x: closeX, y: closeY, w: closeSz, h: closeSz,
                radius: closeSz * 0.5, fill: closeFill, border: .zero, borderWidth: 0,
                opacity: workspaceAlpha, clipPx: pillClip
            )
            let xW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 12.5))
            ctx.drawLine(
                "×",
                x: closeX + (closeSz - xW) * 0.5, y: closeY + 2,
                role: .medium, sizePt: 12.5,
                color: pal.skyTextMuted, opacity: workspaceAlpha * 0.92, clipPx: pillClip
            )
            if workspaceAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: peekRect, action: .acceptPendingPeekOffer, accessibilityLabel: "Peek \(offer.title)", region: .topBar))
                ctx.hitRegions.append(HitRegion(rectPt: closeRect, action: .dismissPendingPeekOffer, accessibilityLabel: "Dismiss peek offer", region: .topBar))
            }
            ctx.activeLayer = prevLayer
        }

        // 5G3. Live `@` Mention Autocomplete Popover & Whisper Indicator / Failed-Draft Strip above Sky Capsule
        var mentionPopupRectPt: CGRect? = nil
        var mentionWhisperRectPt: CGRect? = nil
        state.mentionPopupRectPt = .zero
        state.mentionPopupMaxScrollY = 0
        // P2 #11: Share the exact same `effectiveMentionOverlayAlpha()` curve as `WorkspaceState.isMentionPopupEffectivelyVisible`.
        let mentionOverlayAlpha = state.effectiveMentionOverlayAlpha()
        if !hideCompactSettingsCapsule && mentionOverlayAlpha > 0.5 && !commandPalette.isOpen && !state.showOrbQuickMenu {
            if let mentionPopRect = SkyOverlayView.renderMentionAutocompletePopover(
                ctx: ctx,
                state: state,
                capsuleRect: capsuleRect,
                pendingAttachmentStripH: pendingAttachmentStripH,
                windowW: W,
                windowH: H,
                safeTopPt: isCompactPhone ? compactStageTopPt : safeTopPt,
                isCompactPhone: isCompactPhone,
                isTouchLayout: usesTouchTargets,
                workspaceAlpha: mentionOverlayAlpha
            ) {
                mentionPopupRectPt = mentionPopRect
                state.mentionPopupRectPt = mentionPopRect
                ambientInteractiveRectsPt.append(mentionPopRect.insetBy(dx: -6, dy: -6))
            } else if !suppressMentionWhisperForApproval,
                      let whisperRect = SkyOverlayView.renderMentionWhisperChip(
                ctx: ctx,
                state: state,
                capsuleRect: capsuleRect,
                pendingAttachmentStripH: pendingAttachmentStripH,
                windowW: W,
                isCompactPhone: isCompactPhone,
                isTouchLayout: usesTouchTargets,
                workspaceAlpha: mentionOverlayAlpha
            ) {
                mentionWhisperRectPt = whisperRect
                ambientInteractiveRectsPt.append(whisperRect.insetBy(dx: -4, dy: -4))
            }
        }
        // P0 #1: Enforce strict pointer & AX occlusion — strip ANY approval/question hit region (both floating
        // `.approval` cards AND inline `.slot` approval cards in Flow/Constellation!) plus occluded `.approval`/`.slot`
        // AX static texts whenever their rect intersects the foreground mention autocomplete popup or whisper strip!
        let occludingMentionRects = [mentionPopupRectPt, mentionWhisperRectPt].compactMap { $0 }.filter { !$0.isEmpty }
        if !occludingMentionRects.isEmpty {
            Self.stripOccludedApprovalControls(ctx: ctx, occludingRects: occludingMentionRects)
        }

        // 5G4. Compact Apple Liquid Glass Living Companion Orb Quick-Actions Popover
        // Anchored beside the orb, strictly clamped inside window viewport (`inset 12pt`), with a click-absorbing backdrop.
        var orbQuickMenuRectPt: CGRect? = nil
        if state.showOrbQuickMenu,
           !state.voiceModeActive,
           voiceT < 0.05,
           !state.newSessionSheet.isOpen,
           !state.pairHostSheet.isOpen,
           !commandPalette.isOpen,
           workspaceAlpha > 0.25 {
            orbQuickMenuRectPt = SkyOverlayView.renderOrbQuickMenu(
                ctx: ctx,
                state: state,
                capsuleRect: capsuleRect,
                windowW: W,
                windowH: H,
                workspaceAlpha: workspaceAlpha
            )
        }

        // 5H. Liquid Glass `⌘K` Command Palette or Modal Sheets (`⌘N` / `⌘P`)
        var modalPromptRectPt: CGRect? = nil
        var commandPaletteRectPt: CGRect = .zero
        let settingsSheetRectPt: CGRect = .zero

        if state.newSessionSheet.isOpen {
            let hostLabel = state.hostURL.host ?? "localhost"
            let folderSearchFocused: Bool = {
                guard state.newSessionSheet.folderBrowserOpen && !state.newSessionSheet.browsingLocalDisk else { return false }
                if let kb = state.keyboardFocusTarget { return kb == .secondaryTextField(.newSessionFolderSearch) }
                return true
            }()
            let promptFocused: Bool = {
                guard !state.newSessionSheet.folderBrowserOpen else { return false }
                if let kb = state.keyboardFocusTarget { return kb == .secondaryTextField(.newSessionPrompt) }
                return true
            }()
            let modalSafeTop: Float = isCompactPhone ? compactHeaderTopPt : (keyboardPt > 0 ? safeTopPt : 0)
            let modalBottomInset: Float = (isCompactPhone || keyboardPt > 0) ? bottomLiftPt : 0
            let result = ModalSheetsView.renderNewSessionSheet(
                ctx: ctx,
                sheet: state.newSessionSheet,
                hostLabel: hostLabel,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H,
                caretBlinkVisible: state.caretBlinkVisible,
                promptFocused: promptFocused,
                folderSearchFocused: folderSearchFocused,
                safeTopInset: modalSafeTop,
                bottomKeyboardInset: modalBottomInset
            )
            state.newSessionSheet.folderListViewportH = result.folderListViewportH
            for hit in result.hitRegions {
                ctx.hitRegions.append(HitRegion(
                    rectPt: hit.rectPt,
                    action: .modalSheetAction(hit.action),
                    accessibilityLabel: hit.accessibilityLabel,
                    isEnabled: hit.isEnabled,
                    controlKey: hit.controlKey,
                    region: .modal,
                    semantics: hit.semantics
                ))
            }
            modalPromptRectPt = result.promptFieldRectPt
        } else if state.pairHostSheet.isOpen {
            let pairFieldFocused: Bool = {
                if let kb = state.keyboardFocusTarget {
                    return kb == .secondaryTextField(.pairHostURL) || kb == .secondaryTextField(.pairHostCode)
                }
                return true
            }()
            let modalSafeTop: Float = isCompactPhone ? compactHeaderTopPt : (keyboardPt > 0 ? safeTopPt : 0)
            let modalBottomInset: Float = (isCompactPhone || keyboardPt > 0) ? bottomLiftPt : 0
            let result = ModalSheetsView.renderPairHostSheet(
                ctx: ctx,
                sheet: state.pairHostSheet,
                hostURLString: state.hostURL.absoluteString,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H,
                caretBlinkVisible: state.caretBlinkVisible,
                textFieldFocused: pairFieldFocused,
                safeTopInset: modalSafeTop,
                bottomKeyboardInset: modalBottomInset,
                showScanQRButton: state.supportsQRScanner
            )
            for hit in result.hitRegions {
                ctx.hitRegions.append(HitRegion(
                    rectPt: hit.rectPt,
                    action: .modalSheetAction(hit.action),
                    accessibilityLabel: hit.accessibilityLabel,
                    isEnabled: hit.isEnabled,
                    controlKey: hit.controlKey,
                    region: .modal,
                    semantics: hit.semantics
                ))
            }
            if let qrRect = result.scanQRButtonRectPt {
                ctx.hitRegions.append(HitRegion(
                    rectPt: qrRect,
                    action: .openQRScanner,
                    accessibilityLabel: "Scan QR Code",
                    controlKey: "modal:pair-qr",
                    region: .modal
                ))
            }
            modalPromptRectPt = result.promptFieldRectPt
        } else if state.goalLauncherSheet.isOpen {
            let objFocused: Bool = {
                if let kb = state.keyboardFocusTarget { return kb == .secondaryTextField(.goalObjective) }
                return state.goalLauncherSheet.focusedField == .objective
            }()
            let checkFocused: Bool = {
                if let kb = state.keyboardFocusTarget { return kb == .secondaryTextField(.goalCheckCommand) }
                return state.goalLauncherSheet.focusedField == .checkCommand
            }()
            let modalSafeTop: Float = isCompactPhone ? compactHeaderTopPt : (keyboardPt > 0 ? safeTopPt : 0)
            let modalBottomInset: Float = (isCompactPhone || keyboardPt > 0) ? bottomLiftPt : 0
            let result = ModalSheetsView.renderGoalLauncherSheet(
                ctx: ctx,
                sheet: state.goalLauncherSheet,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H,
                caretBlinkVisible: state.caretBlinkVisible,
                objectiveFocused: objFocused,
                checkCommandFocused: checkFocused,
                safeTopInset: modalSafeTop,
                bottomKeyboardInset: modalBottomInset
            )
            for hit in result.hitRegions {
                ctx.hitRegions.append(HitRegion(
                    rectPt: hit.rectPt,
                    action: .modalSheetAction(hit.action),
                    accessibilityLabel: hit.accessibilityLabel,
                    isEnabled: hit.isEnabled,
                    controlKey: hit.controlKey,
                    region: .modal,
                    semantics: hit.semantics
                ))
            }
            modalPromptRectPt = result.promptFieldRectPt
        } else if commandPalette.isOpen {
            commandPaletteRectPt = CommandPaletteView.renderPalette(
                ctx: ctx,
                palette: commandPalette,
                state: state,
                windowW: W,
                windowH: H
            )
        }

        let glassBandsPx = ctx.mergedGlassBands(pxW: pxW, pxH: pxH)

        let fullyCoveredByOpaqueSlot: Bool = {
            guard backdropAlpha >= 0.999 else { return false }
            if let ws = webSlotGeo, webProvider.latestTexture != nil,
               ws.rectPx.x <= 0.5 && ws.rectPx.y <= 0.5 &&
               ws.rectPx.z >= Float(pxW) - 0.5 && ws.rectPx.w >= Float(pxH) - 0.5 &&
               ws.radiusPx < 0.25 {
                return true
            }
            if let ss = shaderSlotGeo,
               ss.rectPx.x <= 0.5 && ss.rectPx.y <= 0.5 &&
               ss.rectPx.z >= Float(pxW) - 0.5 && ss.rectPx.w >= Float(pxH) - 0.5 &&
               ss.radiusPx < 0.25 {
                return true
            }
            if let aw = appWindowSlotGeo, appWindowProvider?.latestTexture != nil,
               aw.rectPx.x <= 0.5 && aw.rectPx.y <= 0.5 &&
               aw.rectPx.z >= Float(pxW) - 0.5 && aw.rectPx.w >= Float(pxH) - 0.5 &&
               aw.radiusPx < 0.25 {
                return true
            }
            return false
        }()

        let desiredWebSlotSizePt: CGSize? = {
            guard let ws = webSlotGeo, state.expansionSpring.isSettled else { return nil }
            return ws.rectPt.size
        }()

        let shaderIdx: Float = state.sceneMode.isContinuouslyAnimatedShader ? Float(state.sceneMode.rawValue) : 0.0
        let sidebarTrackXPt: Float? = (!isCompactPhone && splitChromeAlpha > 0.5) ? (Float(sidebarRect.width) - 56.0 * expClamped) : nil
        let chatTrackXPt: Float? = (!isCompactPhone && displayCount > 0 && companionPresence > 0.25 && splitChatAlpha > 0.5) ? (Float(chatRect.maxX) + 1.5) : nil

        let accessibilitySnapshot = Self.buildAccessibilitySnapshot(
            state: state,
            commandPalette: commandPalette,
            windowRectPt: CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H)),
            sidebarRectPt: sidebarRect,
            chatRectPt: chatRect,
            chatViewportRectPt: chatResult.viewportRectPt,
            composerRectPt: composerOut.inputRectPt,
            capsuleRectPt: capsuleRect,
            approvalCardRectPt: approvalCardRectPt,
            commandPaletteRectPt: commandPaletteRectPt,
            orbQuickMenuRectPt: orbQuickMenuRectPt,
            mentionPopupRectPt: mentionPopupRectPt,
            slotRectsPt: slotRectsPt,
            activeArtifactRectPt: activeArtifactRectPt,
            staticTexts: ctx.axStaticTexts,
            readOnlyTextAreas: ctx.axReadOnlyTextAreas
        )

        // Analytical erfc top scroll-edge optical blur pocket over scrolled open-canvas Chat thread.
        // `threadScrollY` is measured from the bottom (0 = newest at bottom, `maxScrollY` = oldest at top),
        // so `overflowAboveTop = max(0, maxScrollY - effectiveScrollY)` is positive strictly when transcript
        // content actually overflows above `chatResult.viewportRectPt.minY` (keeping the Chat Header 100% crisp!).
        if workspaceAlpha > 0.25,
           !isCompactPhone,
           expClamped < 0.45,
           splitChatAlpha > 0.2,
           chatResult.viewportRectPt.height > 80 {
            let effectiveScrollY = max(0.0, min(chatResult.maxScrollY, chatResult.anchoredScrollY ?? state.threadScrollY))
            let overflowAboveTop = max(0.0, chatResult.maxScrollY - effectiveScrollY)
            if overflowAboveTop > 2.0 {
                let scrollFade = smoothstep(2.0, 28.0, Float(overflowAboveTop))
                let pocketIntensity = scrollFade * splitChatAlpha * workspaceAlpha * (1.0 - smoothstep(0.05, 0.45, expClamped))
                if pocketIntensity > 0.004 {
                    let pocketTint = mixColor(
                        SIMD4<Float>(0.024, 0.028, 0.036, 0.34),
                        SIMD4<Float>(0.935, 0.942, 0.955, 0.36),
                        light
                    )
                    let pocketMinX = max(0.0, Float(chatResult.viewportRectPt.minX))
                    let pocketMaxX = min(W, Float(chatResult.viewportRectPt.maxX))
                    if pocketMaxX > pocketMinX + 4.0 {
                        ctx.scrollEdgePocket = ScrollEdgePocketConfig(
                            leadingInsetPt: pocketMinX,
                            trailingInsetPt: max(0.0, W - pocketMaxX),
                            topInsetPt: max(0.0, Float(chatResult.viewportRectPt.minY)),
                            barHeightPt: 10.0,
                            pocketExtentPt: 44.0,
                            maskSigmaPt: 10.0,
                            intensity: pocketIntensity,
                            tintColor: pocketTint
                        )
                    }
                }
            }
        }

        let scene = RenderScene(
            hitRegions: ctx.hitRegions,
            secondaryTextFields: ctx.secondaryTextFields,
            accessibilitySnapshot: accessibilitySnapshot,
            composerRectPt: composerOut.inputRectPt,
            composerCaretRectPt: composerOut.caretRectPt,
            composerDesiredHeightPt: composerOut.desiredHeightPt,
            composerClampedScrollY: composerOut.clampedScrollY,
            composerLayout: composerOut.layout,
            capsuleRectPt: capsuleRect,
            approvalCardRectPt: approvalCardRectPt,
            modalPromptRectPt: modalPromptRectPt,
            findBarRectPt: composerOut.findBarRectPt,
            commandPaletteRectPt: commandPaletteRectPt,
            settingsSheetRectPt: settingsSheetRectPt,
            orbQuickMenuRectPt: orbQuickMenuRectPt,
            mentionPopupRectPt: mentionPopupRectPt,
            mentionWhisperRectPt: mentionWhisperRectPt,
            webSlotRectPt: webSlotRectPt,
            terminalSlotRectPt: terminalSlotRectPt,
            diffsSlotRectPt: diffsSlotRectPt,
            surfaceSlotRectPt: surfaceSlotRectPt,
            appWindowSlotRectPt: appWindowSlotRectPt,
            appWindowSlotOpacity: appWindowSlotOpacity,
            orchestrationSlotRectPt: orchestrationSlotRectPt,
            flowSlotRectPt: flowSlotRectPt,
            swiftuiSlotRectPt: swiftuiSlotRectPt,
            swiftuiTextureViewportRectPt: swiftuiTextureViewportRectPt,
            swiftuiExpectedRunKey: swiftuiExpectedRunKey,
            fileViewerSlotRectPt: fileViewerSlotRectPt,
            slotRectsPt: slotRectsPt,
            activeArtifactRectPt: activeArtifactRectPt,
            chatColumnRectPt: chatRect,
            chatThreadViewportRectPt: chatResult.viewportRectPt,
            activeSessionId: state.activeSessionId,
            sidebarWidthPt: isCompactPhone ? 0 : sidebarW,
            compactDrawerRectPt: compactDrawerRectPt,
            webSlotGeo: webSlotGeo,
            shaderSlotGeo: shaderSlotGeo,
            appWindowSlotGeo: appWindowSlotGeo,
            swiftuiSlotGeo: swiftuiSlotGeo,
            glassBandsPx: glassBandsPx,
            cloudRegions: ctx.cloudRegions,
            scrollEdgePocket: ctx.scrollEdgePocket,
            fullyCoveredByOpaqueSlot: fullyCoveredByOpaqueSlot,
            webSlotSizePt: desiredWebSlotSizePt,
            terminalGridSize: desiredTerminalGrid,
            threadMaxScrollY: splitChatAlpha > 0.01 ? chatResult.maxScrollY : nil,
            anchoredThreadScrollY: splitChatAlpha > 0.01 ? chatResult.anchoredScrollY : nil,
            artifactMaxScrollY: artifactMaxScrollY,
            diffMaxScrollY: diffMaxScrollY,
            settingsMaxScrollY: settingsMaxScrollY,
            sidebarMaxScrollY: sidebarMaxScrollY,
            appWindowMaxScrollY: appWindowMaxScrollY,
            orchestrationMaxScrollY: orchestrationMaxScrollY,
            flowMaxScrollY: flowMaxScrollY,
            routinesMaxScrollY: routinesMaxScrollY,
            swiftuiMaxScrollY: swiftuiMaxScrollY,
            fileViewerMaxScrollY: fileViewerMaxScrollY,
            clampedTerminalScrollLines: clampedTerminalScrollLines,
            backdropConfig: state.backdropConfig,
            backdropAlpha: backdropAlpha,
            ambientInteractiveRectsPt: ambientInteractiveRectsPt,
            sidebarTrackXPt: sidebarTrackXPt,
            chatTrackXPt: chatTrackXPt,
            windowSizePx: (width: pxW, height: pxH),
            scale: scale,
            lightMode: light,
            expansion: expClamped,
            elapsedTime: state.elapsedTime,
            isWorking: state.livePhase == "working",
            shaderSceneIndex: shaderIdx
        )
        KeyboardFocusNavigator.renderFocusRingIfActive(
            ctx: ctx,
            scene: scene,
            state: state,
            commandPalette: commandPalette
        )
        return scene
    }

    /// Computes the on-screen rect for the collapsed Ambient Floating Orb / Sky Capsule.
    /// Defaults to bottom-center when `anchorNormX`/`anchorNormY` are `nil`, and smoothly clamps
    /// custom dragged positions inside safe screen margins as the capsule tucks or blooms.
    public static func computeAmbientCapsuleRect(
        windowW: CGFloat,
        windowH: CGFloat,
        capsuleW: CGFloat,
        capsuleH: CGFloat,
        safeTopPt: CGFloat,
        safeBottomPt: CGFloat,
        anchorNormX: Double?,
        anchorNormY: Double?
    ) -> CGRect {
        let edgePad: CGFloat = 16
        let minX = edgePad
        let maxX = max(minX, windowW - capsuleW - edgePad)
        let minY = max(edgePad, safeTopPt + 12)
        let maxY = max(minY, windowH - capsuleH - max(edgePad, safeBottomPt + 12))

        if let nx = anchorNormX, let ny = anchorNormY, nx.isFinite, ny.isFinite {
            let clampedNX = max(0.0, min(1.0, nx))
            let clampedNY = max(0.0, min(1.0, ny))
            let desiredX = CGFloat(clampedNX) * windowW - capsuleW * 0.5
            let desiredY = CGFloat(clampedNY) * windowH - capsuleH * 0.5
            return CGRect(
                x: max(minX, min(maxX, desiredX)),
                y: max(minY, min(maxY, desiredY)),
                width: capsuleW,
                height: capsuleH
            )
        }

        let defaultX = max(minX, min(maxX, (windowW - capsuleW) * 0.5))
        let defaultY = max(minY, min(maxY, windowH - capsuleH - (28 + safeBottomPt)))
        return CGRect(x: defaultX, y: defaultY, width: capsuleW, height: capsuleH)
    }

    private static func activeSlotDisplayLabel(for state: WorkspaceState) -> (label: String, role: AXContainerRole) {
        if state.companionSlots.contains(.settings) { return ("Settings", .scrollArea) }
        if state.companionSlots.contains(.diffs) { return ("Changes", .scrollArea) }
        if state.companionSlots.contains(.fileViewer) { return ("File Viewer", .scrollArea) }
        if state.companionSlots.contains(.terminal) { return ("Terminal", .group) }
        if state.companionSlots.contains(.surface) { return ("Artifact", .scrollArea) }
        if state.companionSlots.contains(.flow) { return ("Tasks", .scrollArea) }
        if state.companionSlots.contains(.web) { return ("Web Preview", .group) }
        if state.companionSlots.contains(.appWindow) { return ("Live macOS App", .scrollArea) }
        if state.companionSlots.contains(.orchestration) { return ("Constellation", .scrollArea) }
        if state.companionSlots.contains(.swiftui) { return ("SwiftUI Preview", .scrollArea) }
        return ("Companion Slot", .group)
    }

    private static func buildAccessibilitySnapshot(
        state: WorkspaceState,
        commandPalette: CommandPaletteController,
        windowRectPt: CGRect,
        sidebarRectPt: CGRect,
        chatRectPt: CGRect,
        chatViewportRectPt: CGRect,
        composerRectPt: CGRect,
        capsuleRectPt: CGRect,
        approvalCardRectPt: CGRect?,
        commandPaletteRectPt: CGRect,
        orbQuickMenuRectPt: CGRect?,
        mentionPopupRectPt: CGRect? = nil,
        slotRectsPt: [CGRect],
        activeArtifactRectPt: CGRect,
        staticTexts: [AXStaticTextDescriptor],
        readOnlyTextAreas: [AXReadOnlyTextAreaDescriptor]
    ) -> AccessibilitySnapshot {
        let scope = KeyboardFocusNavigator.activeScope(state: state, commandPalette: commandPalette)
        var containers: [AXContainerDescriptor] = []

        switch scope {
        case .newSession:
            containers.append(AXContainerDescriptor(
                id: "container:modal:new-session",
                region: .modal,
                role: .sheet,
                label: "New Session",
                rectPt: windowRectPt
            ))
        case .pairHost:
            containers.append(AXContainerDescriptor(
                id: "container:modal:pair-host",
                region: .modal,
                role: .sheet,
                label: "Connect Host",
                rectPt: windowRectPt
            ))
        case .goalLauncher:
            containers.append(AXContainerDescriptor(
                id: "container:modal:goal-launcher",
                region: .modal,
                role: .sheet,
                label: "Start Goal",
                rectPt: windowRectPt
            ))
        case .commandPalette:
            let rect = commandPaletteRectPt.isEmpty ? windowRectPt : commandPaletteRectPt
            containers.append(AXContainerDescriptor(
                id: "container:modal:palette",
                region: .modal,
                role: .sheet,
                label: "Command Palette",
                rectPt: rect
            ))
        case .orbQuickMenu:
            let rect = orbQuickMenuRectPt ?? capsuleRectPt
            containers.append(AXContainerDescriptor(
                id: "container:popover:orb-quick",
                region: .popover,
                role: .popover,
                label: "Companion Quick Menu",
                rectPt: rect
            ))
        case .voiceMode:
            containers.append(AXContainerDescriptor(
                id: "container:voice-mode",
                region: .voiceMode,
                role: .group,
                label: "Voice Mode",
                rectPt: windowRectPt
            ))
            if let approvalRect = approvalCardRectPt, !approvalRect.isEmpty {
                containers.append(AXContainerDescriptor(
                    id: "container:approval",
                    region: .approval,
                    role: .group,
                    label: "Pending Approval",
                    rectPt: approvalRect
                ))
            }
            if state.voiceModePeekVisible && !activeArtifactRectPt.isEmpty {
                let slotInfo = activeSlotDisplayLabel(for: state)
                containers.append(AXContainerDescriptor(
                    id: "container:slot",
                    region: .slot,
                    role: slotInfo.role,
                    label: slotInfo.label,
                    rectPt: activeArtifactRectPt
                ))
            }
        case .settings:
            let slotRect = activeArtifactRectPt.isEmpty ? windowRectPt : activeArtifactRectPt
            containers.append(AXContainerDescriptor(
                id: "container:slot:settings",
                region: .slot,
                role: .scrollArea,
                label: "Settings",
                rectPt: slotRect
            ))
        case .documentReview:
            let slotRect = activeArtifactRectPt.isEmpty ? windowRectPt : activeArtifactRectPt
            containers.append(AXContainerDescriptor(
                id: "container:slot:document-review",
                region: .slot,
                role: .group,
                label: "Document Review",
                rectPt: slotRect
            ))
        case .main:
            // Strict visual reading order: Top Bar -> Sidebar -> Chat Header -> Chat Stream -> Approval Card -> Composer -> Companion Slot
            let topBarRect = CGRect(x: 0, y: 0, width: windowRectPt.width, height: 48)
            containers.append(AXContainerDescriptor(
                id: "container:top-bar",
                region: .topBar,
                role: .group,
                label: "Top Bar",
                rectPt: topBarRect
            ))
            if sidebarRectPt.width > 12 {
                containers.append(AXContainerDescriptor(
                    id: "container:sidebar",
                    region: .sidebar,
                    role: .list,
                    label: "Sessions",
                    rectPt: sidebarRectPt
                ))
            }
            if chatRectPt.width > 24 {
                let headerRect = CGRect(x: chatRectPt.minX, y: chatRectPt.minY, width: chatRectPt.width, height: 52)
                containers.append(AXContainerDescriptor(
                    id: "container:chat-header",
                    region: .chatHeader,
                    role: .group,
                    label: "Thread Header",
                    rectPt: headerRect
                ))
                let streamRect = chatViewportRectPt.isEmpty ? chatRectPt : chatViewportRectPt
                containers.append(AXContainerDescriptor(
                    id: "container:chat-body",
                    region: .chatBody,
                    role: .scrollArea,
                    label: "Conversation",
                    rectPt: streamRect
                ))
            }
            if let approvalRect = approvalCardRectPt, !approvalRect.isEmpty {
                containers.append(AXContainerDescriptor(
                    id: "container:approval",
                    region: .approval,
                    role: .group,
                    label: "Pending Approval",
                    rectPt: approvalRect
                ))
            }
            let compContainerRect = capsuleRectPt.isEmpty ? composerRectPt : capsuleRectPt
            if !compContainerRect.isEmpty {
                containers.append(AXContainerDescriptor(
                    id: "container:composer",
                    region: .composer,
                    role: .group,
                    label: "Composer",
                    rectPt: compContainerRect
                ))
            }
            if let mPopRect = mentionPopupRectPt, !mPopRect.isEmpty {
                containers.append(AXContainerDescriptor(
                    id: "container:popover:mention-autocomplete",
                    region: .popover,
                    role: .popover,
                    label: "Mention models",
                    rectPt: mPopRect
                ))
            }
            let combinedSlotRect = slotRectsPt.reduce(CGRect.null) { $0.union($1) }
            let resolvedSlotRect = combinedSlotRect.isNull ? activeArtifactRectPt : combinedSlotRect
            if !resolvedSlotRect.isEmpty && !state.companionSlots.isEmpty {
                let slotInfo = activeSlotDisplayLabel(for: state)
                containers.append(AXContainerDescriptor(
                    id: "container:slot",
                    region: .slot,
                    role: slotInfo.role,
                    label: slotInfo.label,
                    rectPt: resolvedSlotRect
                ))
            }
        }

        return AccessibilitySnapshot(
            scope: scope,
            containers: containers,
            staticTexts: staticTexts,
            readOnlyTextAreas: readOnlyTextAreas
        )
    }

    // MARK: - Compact Phone Header Bar & Liquid Glass Slide-Over Drawer (`W < 680pt`)

    private static func renderCompactPhoneHeader(
        ctx: RenderContext,
        state: WorkspaceState,
        activeSlotKind: CompanionSlotKind?,
        safeLeftPt: Float,
        headerTopPt: Float,
        stageW: Float,
        headerH: Float,
        alpha: Float
    ) {
        guard alpha > 0.02 else { return }
        let pal = ctx.pal
        let light = ctx.light
        let prevLayer = ctx.activeLayer
        // Render on `.skyFront` so `.skyTop` Slide-Over Drawer & Modal Sheets layer cleanly above with zero text bleed!
        ctx.activeLayer = .skyFront

        let canHit = (alpha > 0.5 && state.compactDrawerSpring.position < 0.2)
        let headerMidY = headerTopPt + headerH * 0.5

        // Whisper hairline separation below compact header (zero enclosing box or dark bar)
        ctx.addSolidRect(
            x: safeLeftPt + 14, y: headerTopPt + headerH - 0.5,
            w: max(20, stageW - 28), h: 0.5,
            radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.45
        )

        // 1. Left: Drawer Toggle (`☰`, 3 crisp geometric rounded bars inside a 44×44pt touch target)
        let drawerBtnX = safeLeftPt + 4
        let drawerBtnW: Float = 44
        let drawerHitRect = CGRect(x: CGFloat(drawerBtnX), y: CGFloat(headerTopPt), width: CGFloat(drawerBtnW), height: CGFloat(headerH))
        let iconCenterX = drawerBtnX + drawerBtnW * 0.5
        let barW: Float = 16.0
        let barH: Float = 1.65
        let barColor = pal.textPrimary
        for i in -1...1 {
            let by = headerMidY + Float(i) * 5.0 - barH * 0.5
            ctx.addSolidRect(
                x: iconCenterX - barW * 0.5, y: by,
                w: barW, h: barH, radius: barH * 0.5,
                fill: barColor, opacity: alpha * 0.88
            )
        }
        // Semantic amber dot ONLY when another thread needs attention
        let otherSessionNeedsYou = state.sessions.contains { $0.needsAttention && $0.id != state.activeSessionId }
        if otherSessionNeedsYou {
            ctx.addSolidRect(
                x: iconCenterX + 8.5, y: headerMidY - 9.5,
                w: 5.5, h: 5.5, radius: 2.75,
                fill: pal.warnAmber, opacity: alpha * 0.96
            )
        }
        if canHit {
            ctx.hitRegions.append(HitRegion(
                rectPt: drawerHitRect,
                action: .toggleCompactDrawer,
                accessibilityLabel: "Sessions drawer",
                region: .topBar
            ))
        }

        // 2. Right: Settings button + Voice Mode orb/waveform button (each 40×44pt touch target)
        let rightBtnW: Float = 38
        let rightEdge = safeLeftPt + stageW - 6
        let settingsBtnX = rightEdge - rightBtnW
        let voiceBtnX = settingsBtnX - rightBtnW - 2

        let isSettingsOpen = (activeSlotKind == .settings)
        let circleSz: Float = 30
        let circleY = headerMidY - circleSz * 0.5
        let quietCircleFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.075),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.062),
            light
        )
        let activeCircleFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.16),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.13),
            light
        )

        // Voice Mode button (crisp 4-bar audio waveform inside borderless circular well)
        let voiceCircleX = voiceBtnX + (rightBtnW - circleSz) * 0.5
        ctx.addSolidRect(
            x: voiceCircleX, y: circleY, w: circleSz, h: circleSz,
            radius: circleSz * 0.5, fill: quietCircleFill,
            border: .zero, borderWidth: 0, opacity: alpha
        )
        let waveHeights: [Float] = [6.0, 12.0, 14.0, 8.0]
        let waveBarW: Float = 1.8
        let waveGap: Float = 2.6
        let waveTotalW = Float(waveHeights.count) * waveBarW + Float(waveHeights.count - 1) * waveGap
        let waveStartX = voiceCircleX + (circleSz - waveTotalW) * 0.5
        for (i, wh) in waveHeights.enumerated() {
            let wx = waveStartX + Float(i) * (waveBarW + waveGap)
            ctx.addSolidRect(
                x: wx, y: headerMidY - wh * 0.5,
                w: waveBarW, h: wh, radius: waveBarW * 0.5,
                fill: pal.textPrimary, opacity: alpha * 0.90
            )
        }
        if canHit {
            ctx.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(voiceBtnX), y: CGFloat(headerTopPt), width: CGFloat(rightBtnW), height: CGFloat(headerH)),
                action: .enterVoiceMode,
                accessibilityLabel: "Voice Mode",
                region: .topBar
            ))
        }

        // Settings button (clean 2-slider monochrome icon; lifted neutral fill when active)
        let setCircleX = settingsBtnX + (rightBtnW - circleSz) * 0.5
        if isSettingsOpen {
            ctx.addSolidRect(
                x: setCircleX, y: circleY, w: circleSz, h: circleSz,
                radius: circleSz * 0.5, fill: activeCircleFill,
                border: .zero, borderWidth: 0, opacity: alpha
            )
        }
        let setCenterX = setCircleX + circleSz * 0.5
        let sliderW: Float = 14.0
        let sliderH: Float = 1.5
        let sliderCol = isSettingsOpen ? pal.textPrimary : pal.textSecondary
        ctx.addSolidRect(x: setCenterX - sliderW * 0.5, y: headerMidY - 3.6 - sliderH * 0.5, w: sliderW, h: sliderH, radius: 0.75, fill: sliderCol, opacity: alpha * 0.88)
        ctx.addSolidRect(x: setCenterX + 1.5, y: headerMidY - 3.6 - 2.1, w: 4.2, h: 4.2, radius: 2.1, fill: sliderCol, opacity: alpha * 0.96)
        ctx.addSolidRect(x: setCenterX - sliderW * 0.5, y: headerMidY + 3.6 - sliderH * 0.5, w: sliderW, h: sliderH, radius: 0.75, fill: sliderCol, opacity: alpha * 0.88)
        ctx.addSolidRect(x: setCenterX - 5.2, y: headerMidY + 3.6 - 2.1, w: 4.2, h: 4.2, radius: 2.1, fill: sliderCol, opacity: alpha * 0.96)
        if canHit {
            ctx.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(settingsBtnX), y: CGFloat(headerTopPt), width: CGFloat(rightBtnW), height: CGFloat(headerH)),
                action: .toggleSettings,
                accessibilityLabel: "Settings",
                region: .topBar,
                semantics: .switchToggle(isOn: isSettingsOpen)
            ))
        }

        // 3. Center: Calm borderless posture switcher (`Tasks | Chat | Diffs | Orbit`)
        let leftLimit = drawerBtnX + drawerBtnW + 4
        let rightLimit = voiceBtnX - 6
        let availCenterW = max(140, rightLimit - leftLimit)
        let segW = min(228, availCenterW)
        let segX = leftLimit + (availCenterW - segW) * 0.5
        let segH: Float = 30
        let segY = headerMidY - segH * 0.5

        let postures: [CompactPhonePosture] = [.flow, .chat, .diffs, .orbit]
        let selectedIdx: Int = {
            guard let slot = activeSlotKind else { return 1 } // Chat
            switch slot {
            case .flow: return 0
            case .diffs: return 2
            case .orchestration: return 3
            default: return -1
            }
        }()

        let segRects = UIPrimitives.drawSegmentedControl(
            ctx: ctx,
            labels: postures.map(\.label),
            selectedIndex: selectedIdx,
            amberIndex: nil,
            x: segX, y: segY, w: segW, h: segH,
            clipPx: .zero
        )
        // Semantic warm-amber speck on `Tasks` segment ONLY when Tasks has items needing attention AND is NOT already the active tab
        if state.flowNeedsYouCount > 0 && selectedIdx != 0 && segRects.count == 4 {
            let flowRect = segRects[0]
            ctx.addSolidRect(
                x: Float(flowRect.maxX) - 9.0,
                y: Float(flowRect.minY) + 6.0,
                w: 4.5, h: 4.5, radius: 2.25,
                fill: pal.warnAmber, opacity: alpha * 0.96
            )
        }
        if canHit && segRects.count == postures.count {
            for (idx, posture) in postures.enumerated() {
                let r = segRects[idx]
                let touchRect = CGRect(x: r.minX, y: CGFloat(headerTopPt), width: r.width, height: CGFloat(headerH))
                ctx.hitRegions.append(HitRegion(
                    rectPt: touchRect,
                    action: .selectCompactPosture(posture),
                    accessibilityLabel: posture.label,
                    region: .topBar,
                    semantics: .tab(selected: idx == selectedIdx, groupId: "compact-posture")
                ))
            }
        }

        ctx.activeLayer = prevLayer
    }

    private static func renderCompactPhoneDrawer(
        ctx: RenderContext,
        state: WorkspaceState,
        windowW: Float,
        windowH: Float,
        safeTopPt: Float,
        safeBottomPt: Float,
        drawerT: Float
    ) -> (drawerRectPt: CGRect, maxScrollY: Double) {
        let pal = ctx.pal
        let light = ctx.light
        let prevLayer = ctx.activeLayer
        // Render on `.skyFront` so `.skyTop` Slide-Over Drawer & Modal Sheets layer cleanly above with zero text bleed!
        ctx.activeLayer = .skyFront

        // Full-screen translucent tap-to-close scrim
        let scrimCol = mixColor(
            SIMD4<Float>(0.015, 0.016, 0.020, 0.50 * drawerT),
            SIMD4<Float>(0.05, 0.05, 0.06, 0.20 * drawerT),
            light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)
        if drawerT > 0.35 {
            ctx.hitRegions.append(HitRegion(
                rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
                action: .closeCompactDrawer,
                accessibilityLabel: "Close Sessions drawer",
                region: .sidebar
            ))
        }

        // 120Hz spring Liquid Glass slide-over drawer card flush with left edge, curved right corners
        let drawerW: Float = min(320, max(264, windowW * 0.84))
        let drawerX: Float = -drawerW * (1.0 - drawerT)
        let drawerRect = CGRect(x: CGFloat(drawerX), y: 0, width: CGFloat(drawerW), height: CGFloat(windowH))

        ctx.addShadowRect(
            x: drawerX, y: 0, w: drawerW, h: windowH,
            radius: 24, spread: 36,
            opacity: mixFloat(0.46, 0.20, light) * drawerT
        )
        let drawerBackingFill = mixColor(
            SIMD4<Float>(0.042, 0.045, 0.052, 0.90),
            SIMD4<Float>(0.960, 0.964, 0.972, 0.92),
            light
        )
        ctx.addSolidRect(
            x: drawerX - 24, y: 0, w: drawerW + 24, h: windowH,
            radius: 24, fill: drawerBackingFill,
            border: .zero, borderWidth: 0,
            opacity: min(1.0, drawerT * 1.15)
        )
        ctx.addSkyGlassRect(
            x: drawerX - 24, y: 0, w: drawerW + 24, h: windowH,
            radius: 24,
            fill: pal.glassFill,
            border: pal.glassBorder,
            borderWidth: 1.0,
            opacity: min(1.0, drawerT * 1.15),
            glassStrength: 1.0
        )
        if drawerT > 0.35 {
            ctx.hitRegions.append(HitRegion(
                rectPt: drawerRect,
                action: .artifactArea,
                accessibilityLabel: "Sessions drawer",
                region: .sidebar
            ))
        }

        let maxScrollY = SidebarView.render(
            ctx: ctx,
            state: state,
            sidebarRect: drawerRect,
            windowH: windowH,
            topInset: safeTopPt,
            bottomInset: max(16, safeBottomPt),
            expClamped: 0,
            splitChromeAlpha: drawerT,
            isSlideOverDrawer: true
        )

        ctx.activeLayer = prevLayer
        return (drawerRectPt: drawerRect, maxScrollY: maxScrollY)
    }

    /// True for any approval/permission/question/plan-decision hit action regardless of whether it was emitted
    /// by a floating `.approval` card or an inline `.slot` approval card (`ApprovalCardView.renderInline`).
    public static func isApprovalOrQuestionAction(_ action: HitAction) -> Bool {
        switch action {
        case .approveRequest, .denyRequest, .selectQuestionOption, .submitQuestionAnswers:
            return true
        default:
            return false
        }
    }

    /// P0 #1: Strips any approval/question hit region (both `.approval` AND inline `.slot` cards) and any
    /// occluded `.approval`/`.slot` AX static text intersecting the foreground mention popup or whisper strip.
    public static func stripOccludedApprovalControls(ctx: RenderContext, occludingRects: [CGRect]) {
        guard !occludingRects.isEmpty else { return }
        ctx.hitRegions.removeAll { region in
            guard region.region == .approval || isApprovalOrQuestionAction(region.action) else { return false }
            let rect = region.effectiveClickableRectPt
            return occludingMentionRectsIntersect(occludingRects, rect: rect)
        }
        ctx.axStaticTexts.removeAll { st in
            guard st.region == .approval || st.region == .slot else { return false }
            return occludingMentionRectsIntersect(occludingRects, rect: st.rectPt)
        }
    }

    private static func occludingMentionRectsIntersect(_ rects: [CGRect], rect: CGRect) -> Bool {
        rects.contains(where: { $0.intersects(rect) })
    }
}
