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
        let hasNotchBand = (state.safeArea.top >= 24 && state.safeArea.topCutoutRectPt.width > 20)
        let nonNotchMenuPush: Float = hasNotchBand ? 0.0 : (Float(clamp01(state.menuBarRevealSpring.position)) * 30.0)
        let bloomLiftY: Float = (state.presentationMode == .osPlane) ? (1.0 - summonRaw) * 28.0 : 0.0
        let workspaceTopOffset: Float = safeTopPt + bloomLiftY
        let ambientPillExpand: Float = (state.presentationMode == .osPlane)
            ? Float(clamp01(state.ambientPillSpring.position))
            : 1.0

        ctx.beginFrame(scale: scale, light: light)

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
        let standaloneBottomClearance = isSettingsSolePosture ? (18 + safeBottomPt) : (composerH + 34 + safeBottomPt)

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
        let chatRect = (companionPresence < 0.999)
            ? lerpRect(soloChatRect, splitChatRect, t: CGFloat(companionPresence))
            : splitChatRect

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
        let splitChatAlpha = rawSplitChatAlpha * (1.0 - smoothstep(0.0, 0.65, standaloneCanvasT))
        state.isChatVisible = (splitChatAlpha > 0.25)
        if voiceT <= 0.55 {
            state.lastVoiceModeVisibleDecisionTarget = nil
        }

        // Compute morphed + 120Hz spring-transitioned rects for each displayed companion slot
        var displaySlotRectsPt: [CGRect] = []
        displaySlotRectsPt.reserveCapacity(displayCount)
        let fullWindowRect = CGRect(x: 0, y: 0, width: CGFloat(W), height: CGFloat(H))
        for i in 0..<displayCount {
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
            let rectPt = displaySlotRectsPt[idx]
            let isFS = (idx == displayFSIdx)
            let presence = state.slotPresence(kind)
            let presenceAlpha = smoothstep(0.0, 0.72, presence)
            let isPeekedSlot = (voicePeekSlotIdx == idx && kind != .settings)
            let slotVoiceAlpha = isPeekedSlot ? max(voiceWorkspaceReveal, voicePeekT) : voiceWorkspaceReveal
            let baseAlpha: Float = (isFS || (isPeekedSlot && voicePeekT > 0.01)) ? workspaceAlpha : splitChromeAlpha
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
                flowMaxScrollY = FlowSurfaceView.render(
                    ctx: ctx,
                    state: state,
                    rectPt: rectPt,
                    isFullscreenSlot: isFS,
                    expClamped: expClamped,
                    safeTopInset: safeTopPt,
                    alpha: slotAlpha
                )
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

        // 1. Sidebar & 2. Split Chat Thread (`.base`)
        let sidebarTopPush: Float = (state.presentationMode == .osPlane) ? nonNotchMenuPush : 0.0
        let sidebarMaxScrollY = SidebarView.render(
            ctx: ctx,
            state: state,
            sidebarRect: sidebarRect,
            windowH: H,
            topInset: workspaceTopOffset + sidebarTopPush,
            expClamped: expClamped,
            splitChromeAlpha: splitChromeAlpha
        )

        let chatResult = ChatView.render(
            ctx: ctx,
            state: state,
            virtualizer: chatVirtualizer,
            chatRect: chatRect,
            windowW: W,
            windowH: H,
            topInset: workspaceTopOffset + nonNotchMenuPush,
            composerH: composerH,
            expClamped: expClamped,
            splitChatAlpha: splitChatAlpha,
            imageCache: imageCache,
            onRequestSessionImage: onRequestSessionImage
        )
        ctx.renderSelectionAndSearchHighlights(
            chatClipPx: chatResult.clipPx,
            diffSlotClipPx: diffSlotClipPx,
            splitChatAlpha: splitChatAlpha,
            selectionDragPreviewPt: selectionDragUpdatePt
        )

        // 2B. Floating 120Hz hover-only column resize handles — drawn strictly AFTER all `.base` ContentBlurLayers
        // so optical blur never dims or bisects either handle.
        ctx.activeLayer = .base
        if splitChromeAlpha > 0.25 {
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
        if displayCount > 0 && companionPresence > 0.25 && splitChatAlpha > 0.25 {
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
            y: CGFloat(H - composerH - 18 - safeBottomPt),
            width: chatRect.width - 32,
            height: CGFloat(composerH)
        )
        let standaloneCapsuleW: CGFloat = min(560, max(300, CGFloat(remainingW) - 64))
        let standaloneCompRect = CGRect(
            x: CGFloat(sidebarW) + (CGFloat(remainingW) - standaloneCapsuleW) * 0.5,
            y: CGFloat(H - composerH - 18 - safeBottomPt),
            width: standaloneCapsuleW,
            height: CGFloat(composerH)
        )
        let baseSplitCompRect = (standaloneCanvasT > 0.001)
            ? lerpRect(splitCompRect, standaloneCompRect, t: CGFloat(standaloneCanvasT))
            : splitCompRect
        let skyCapsuleW: CGFloat = min(520, CGFloat(W) - 48)
        let skyCompRect = CGRect(
            x: (CGFloat(W) - skyCapsuleW) * 0.5,
            y: CGFloat(H - composerH - 24 - safeBottomPt),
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
        let capsuleRect = (state.presentationMode == .osPlane)
            ? lerpRect(ambientCompRect, workspaceCompRect, t: CGFloat(summonRaw))
            : workspaceCompRect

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
        var approvalTopY = Float(capsuleRect.minY) - pendingAttachmentStripH
        var approvalCardRectPt: CGRect? = nil
        if let pendingReq = state.pendingRequests.first {
            let prevTop = approvalTopY
            // When Voice Mode is active, anchor ApprovalCard cleanly above Voice Mode's 56pt bottom dock
            // so approval buttons and the Voice Mode dock never overlap at any window height.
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
                approvalAnchorRect = capsuleRect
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
                expClamped: expClamped,
                splitChatAlpha: splitChatAlpha,
                workspaceAlpha: workspaceAlpha * voiceWorkspaceReveal,
                ambientBlend: ambientBlend,
                ambientPillExpand: ambientPillExpand,
                topInset: workspaceTopOffset,
                useNativeOverlayComposer: useNativeOverlayComposer,
                imageCache: imageCache,
                isCommandPaletteOpen: commandPalette.isOpen,
                hideCapsule: isSettingsSolePosture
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
            let result = ModalSheetsView.renderNewSessionSheet(
                ctx: ctx,
                sheet: state.newSessionSheet,
                hostLabel: hostLabel,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H,
                caretBlinkVisible: state.caretBlinkVisible,
                promptFocused: promptFocused,
                folderSearchFocused: folderSearchFocused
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
            let result = ModalSheetsView.renderPairHostSheet(
                ctx: ctx,
                sheet: state.pairHostSheet,
                hostURLString: state.hostURL.absoluteString,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H,
                caretBlinkVisible: state.caretBlinkVisible,
                textFieldFocused: pairFieldFocused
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
        } else if state.goalLauncherSheet.isOpen {
            let objFocused: Bool = {
                if let kb = state.keyboardFocusTarget { return kb == .secondaryTextField(.goalObjective) }
                return state.goalLauncherSheet.focusedField == .objective
            }()
            let checkFocused: Bool = {
                if let kb = state.keyboardFocusTarget { return kb == .secondaryTextField(.goalCheckCommand) }
                return state.goalLauncherSheet.focusedField == .checkCommand
            }()
            let result = ModalSheetsView.renderGoalLauncherSheet(
                ctx: ctx,
                sheet: state.goalLauncherSheet,
                elapsedTime: state.elapsedTime,
                windowW: W,
                windowH: H,
                caretBlinkVisible: state.caretBlinkVisible,
                objectiveFocused: objFocused,
                checkCommandFocused: checkFocused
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
        let sidebarTrackXPt: Float? = splitChromeAlpha > 0.5 ? (Float(sidebarRect.width) - 56.0 * expClamped) : nil
        let chatTrackXPt: Float? = (displayCount > 0 && companionPresence > 0.25 && splitChatAlpha > 0.5) ? (Float(chatRect.maxX) + 1.5) : nil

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
            slotRectsPt: slotRectsPt,
            activeArtifactRectPt: activeArtifactRectPt,
            staticTexts: ctx.axStaticTexts,
            readOnlyTextAreas: ctx.axReadOnlyTextAreas
        )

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
            sidebarWidthPt: sidebarW,
            webSlotGeo: webSlotGeo,
            shaderSlotGeo: shaderSlotGeo,
            appWindowSlotGeo: appWindowSlotGeo,
            swiftuiSlotGeo: swiftuiSlotGeo,
            glassBandsPx: glassBandsPx,
            cloudRegions: ctx.cloudRegions,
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
        if state.companionSlots.contains(.flow) { return ("Flow", .scrollArea) }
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
}
