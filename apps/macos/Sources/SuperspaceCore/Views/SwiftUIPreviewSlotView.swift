import Foundation
import CoreGraphics
import Metal
import simd

/// Layout result returned by `SwiftUIPreviewSlotView.render(...)`.
public struct SwiftUIPreviewSlotRenderResult {
    public let maxScrollY: Double
    /// Exact bounded viewport rect (in points) where `MetalRenderer` should composite `latestTexture`,
    /// or `nil` when showing the approval/code view, `#Previews` picker, Simulator picker, or error panel.
    public let textureViewportRectPt: CGRect?
    /// Canonical run identity expected for `textureViewportRectPt` (prevents cross-mode/stale texture display).
    public let expectedRunKey: String?

    public init(maxScrollY: Double = 0, textureViewportRectPt: CGRect? = nil, expectedRunKey: String? = nil) {
        self.maxScrollY = maxScrollY
        self.textureViewportRectPt = textureViewportRectPt
        self.expectedRunKey = expectedRunKey
    }
}

/// Stateless borderless Gestalt Metal view for the unified `.swiftui` companion slot:
/// - **Mode 1 (`Artifact`):** Agent-authored macOS SwiftUI views compiled & hosted inside a strict
///   deny-by-default Seatbelt sandbox, with explicit per-revision human approval, full wrapped Swift
///   source inspection, 1-click Undo, and 1-click "Send error to agent" diagnostics.
/// - **Mode 2A (`#Previews`):** Real local project `#Preview` & `PreviewProvider` browser with explicit
///   confirmation before SwiftPM package builds.
/// - **Mode 2B (`Simulator`):** Passive live embedded iOS Simulator picker, Dark/Light sync, and PNG attach-to-chat.
///
/// Strictly `SuperspaceCore` (zero AppKit or SwiftUI dependencies).
public enum SwiftUIPreviewSlotView {

    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        provider: SwiftUIPreviewTextureProvider?,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        safeTopInset: Float,
        alpha: Float,
        interactive: Bool = true
    ) -> SwiftUIPreviewSlotRenderResult {
        guard alpha > 0.005, rectPt.width >= 80, rectPt.height >= 80 else {
            return SwiftUIPreviewSlotRenderResult()
        }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let light: Float = ctx.light

        let fsPadTop: Float = (isFullscreenSlot && expClamped > 0.4) ? (14 + safeTopInset) : 0
        let sx = Float(rectPt.minX)
        let sy = Float(rectPt.minY) + fsPadTop
        let sw = Float(rectPt.width)
        let sh = max(60, Float(rectPt.height) - fsPadTop)
        let visibleRectPt = CGRect(x: CGFloat(sx), y: CGFloat(sy), width: CGFloat(sw), height: CGFloat(sh))
        let slotClip = SIMD4<Float>(sx * scale, sy * scale, sw * scale, sh * scale)

        func appendHit(_ rect: CGRect, action: HitAction, bounds: CGRect = visibleRectPt, accessibilityLabel: String? = nil, semantics: ControlSemantics = .button) {
            guard interactive, alpha > 0.45 else { return }
            let clipped = rect.intersection(bounds).intersection(visibleRectPt)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: accessibilityLabel, region: .slot, semantics: semantics))
        }

        let padX: Float = 16
        let topBarH: Float = 38
        let barY = sy + 6
        let subtleBg = mixColor(SIMD4<Float>(1, 1, 1, 0.048), SIMD4<Float>(0.07, 0.07, 0.08, 0.048), light)
        let activeBg = mixColor(SIMD4<Float>(1, 1, 1, 0.13), SIMD4<Float>(1, 1, 1, 0.92), light)

        let bodyTop = sy + topBarH + 8
        let bodyX = sx + padX
        let bodyW = max(60, sw - padX * 2)
        let bodyH = max(48, sh - (bodyTop - sy) - 12)
        let bodyRectPt = CGRect(x: CGFloat(bodyX), y: CGFloat(bodyTop), width: CGFloat(bodyW), height: CGFloat(bodyH))
        let bodyClip = SIMD4<Float>(bodyX * scale, bodyTop * scale, bodyW * scale, bodyH * scale)
        let appendBodyHit: (CGRect, HitAction) -> Void = { rect, action in
            appendHit(rect, action: action, bounds: bodyRectPt)
        }

        // MARK: - Top Whisper Control Strip
        var lx = sx + padX
        let compactTabs = sw < 430
        let modes: [(SwiftUIPreviewMode, String)] = compactTabs
            ? [(.artifact, "UI"), (.projectPreview, "#Prev"), (.simulator, "Sim"), (.macApp, "Mac")]
            : [(.artifact, "Artifact"), (.projectPreview, "#Previews"), (.simulator, "Simulator"), (.macApp, "Mac App")]
        for (mode, label) in modes {
            let isSel = (state.swiftuiPreviewMode == mode)
            let tw = Float(atlas.measureWidth(text: label, role: .medium, sizePt: 11.5))
            let pw = tw + (compactTabs ? 14 : 18)
            let ph: Float = 24
            let py = barY + 4
            if lx + pw <= sx + sw - padX {
                ctx.addSolidRect(
                    x: lx, y: py, w: pw, h: ph,
                    radius: 12,
                    fill: isSel ? activeBg : subtleBg,
                    opacity: alpha,
                    clipPx: slotClip
                )
                ctx.drawLine(
                    label,
                    x: lx + (compactTabs ? 7 : 9), y: py + 5.5,
                    role: .medium, sizePt: 11.5,
                    color: isSel ? pal.textPrimary : pal.textMuted,
                    opacity: alpha * (isSel ? 0.96 : 0.86),
                    clipPx: slotClip
                )
                appendHit(CGRect(x: CGFloat(lx), y: CGFloat(py), width: CGFloat(pw), height: CGFloat(ph)), action: .swiftuiSetMode(mode), semantics: .tab(selected: isSel, groupId: "swiftui-mode"))
                lx += pw + (compactTabs ? 4 : 6)
            }
        }

        // Right-side contextual pills (laid out right-to-left)
        var rx = sx + sw - padX
        func drawRightPill(_ label: String, primary: Bool = false, active: Bool = false, action: HitAction, accessibilityLabel: String? = nil) {
            let role: FontRole = primary ? .semibold : .medium
            let fontSize: CGFloat = primary ? 11.5 : 11.0
            let tw = Float(atlas.measureWidth(text: label, role: role, sizePt: fontSize))
            let pw = tw + (primary ? 28 : 16)
            let ph: Float = 24
            let px = rx - pw
            let py = barY + 4
            guard px >= lx + 8 else { return }
            if primary {
                let r = UIPrimitives.drawPrimaryButton(ctx: ctx, label: label, x: px, y: py, w: pw, h: ph, enabled: true, clipPx: slotClip)
                appendHit(r, action: action, accessibilityLabel: accessibilityLabel)
            } else {
                ctx.addSolidRect(
                    x: px, y: py, w: pw, h: ph,
                    radius: 12,
                    fill: active ? activeBg : subtleBg,
                    opacity: alpha,
                    clipPx: slotClip
                )
                ctx.drawLine(
                    label,
                    x: px + 8, y: py + 5.5,
                    role: .medium, sizePt: 11.0,
                    color: active ? pal.textPrimary : pal.textSecondary,
                    opacity: alpha * 0.92,
                    clipPx: slotClip
                )
                appendHit(CGRect(x: CGFloat(px), y: CGFloat(py), width: CGFloat(pw), height: CGFloat(ph)), action: action, accessibilityLabel: accessibilityLabel)
            }
            rx = px - 6
        }

        let activeArtifact = state.activeSwiftUIArtifact
        let expectedKey = state.expectedSwiftUIRunKey
        let providerMatchesRun = (expectedKey != nil && provider?.activeRunKey == expectedKey)
        let phase: SwiftUIBuildPhase = providerMatchesRun ? (provider?.buildPhase ?? .idle) : .idle
        let hasLiveTex = (expectedKey != nil && provider?.textureRunKey == expectedKey && provider?.latestTexture != nil)

        switch state.swiftuiPreviewMode {
        case .artifact:
            if let art = activeArtifact {
                let digest = SwiftUISourceExtractor.contentDigest(art.content)
                let isApproved = state.isSwiftUIArtifactApproved(art)
                let runLabel: String = {
                    if phase == .compiling { return "Building…" }
                    if isApproved && hasLiveTex { return "Rebuild" }
                    return "Run"
                }()
                let runAction: HitAction = isApproved && expectedKey != nil
                    ? .swiftuiRetryBuild(runKey: expectedKey!)
                    : .swiftuiApproveAndRun(artifactId: art.id, revision: art.revision, contentDigest: digest)
                drawRightPill(runLabel, primary: !isApproved || !hasLiveTex, action: runAction)
                drawRightPill(state.swiftuiShowSource ? "Preview" : "Code", active: state.swiftuiShowSource, action: .swiftuiToggleShowSource)
                if isApproved && !state.swiftuiShowSource && phase == .running && hasLiveTex {
                    drawRightPill("Snap", active: false, action: .snapSwiftUIPreviewToChat, accessibilityLabel: "Snap SwiftUI preview to chat")
                    let isOverridden = state.swiftuiAppearanceOverride != .match
                    let appLabel = isOverridden ? state.swiftuiAppearanceOverride.label : (state.lightModeTarget ? "Light" : "Dark")
                    drawRightPill(appLabel, active: isOverridden, action: .swiftuiCycleAppearanceOverride, accessibilityLabel: "Preview appearance: \(state.swiftuiAppearanceOverride.label)")
                }
                if let undo = state.undoableArtifactEdit, undo.artifactId == art.id {
                    drawRightPill("Undo", active: false, action: .undoArtifactRevision(artifactId: undo.artifactId, targetRevision: undo.previousRevision, expectedRevision: undo.currentRevision))
                }
            }
        case .projectPreview:
            if state.selectedSwiftUIProjectPreviewId != nil {
                // Always provide List recovery navigation (including on first-build error or package confirmation!)
                drawRightPill("List", active: false, action: .swiftuiClearSelectedProjectPreview)
                if let expKey = expectedKey {
                    drawRightPill(phase == .compiling ? "Building…" : "Rebuild", active: false, action: .swiftuiRetryBuild(runKey: expKey))
                }
                if phase == .running && hasLiveTex {
                    drawRightPill("Snap", active: false, action: .snapSwiftUIPreviewToChat, accessibilityLabel: "Snap SwiftUI preview to chat")
                    let isOverridden = state.swiftuiAppearanceOverride != .match
                    let appLabel = isOverridden ? state.swiftuiAppearanceOverride.label : (state.lightModeTarget ? "Light" : "Dark")
                    drawRightPill(appLabel, active: isOverridden, action: .swiftuiCycleAppearanceOverride, accessibilityLabel: "Preview appearance: \(state.swiftuiAppearanceOverride.label)")
                }
            } else {
                drawRightPill("Scan", active: false, action: .swiftuiRefreshProjectPreviews)
            }
        case .simulator:
            if let simId = state.selectedSimulatorUDID, !simId.isEmpty {
                drawRightPill("Devices", active: false, action: .swiftuiClearSelectedSimulator)
            } else {
                drawRightPill("Refresh", active: false, action: .swiftuiRefreshSimulators)
            }
        case .macApp:
            if let target = state.selectedMacAppTarget {
                if state.macAppBuildPhase == .running || state.macAppBuildPhase == .compiling {
                    drawRightPill("Stop", active: false, action: .stopMacApp)
                    if state.macAppBuildPhase == .running {
                        drawRightPill("Rebuild", active: false, action: .buildAndRunMacApp(packageDir: target.packageDir, targetName: target.name))
                    }
                    if state.macAppBuildPhase == .running && hasLiveTex {
                        drawRightPill("Snap", active: false, action: .snapSwiftUIPreviewToChat, accessibilityLabel: "Snap Mac App preview to chat")
                    }
                } else {
                    drawRightPill("Scan", active: false, action: .swiftuiRefreshMacAppTargets)
                }
            } else {
                drawRightPill("Scan", active: false, action: .swiftuiRefreshMacAppTargets)
            }
        }

        // Whisper hairline under control strip
        ctx.addSolidRect(
            x: sx + padX, y: bodyTop - 4, w: max(20, sw - padX * 2), h: 1.0,
            radius: 0, fill: pal.hairlineColor, opacity: alpha * 0.55, clipPx: slotClip
        )

        // MARK: - Mode Routing

        switch state.swiftuiPreviewMode {
        case .artifact:
            guard let art = activeArtifact else {
                return renderEmptyState(
                    ctx: ctx, pal: pal, atlas: atlas,
                    title: "Native SwiftUI Artifacts",
                    body: "Ask an agent to build a macOS SwiftUI view (compiled inside a strict Seatbelt sandbox), switch to #Previews for local repo previews, or open Simulator to embed an iPhone.",
                    primaryLabel: "Scan #Previews",
                    primaryAction: .swiftuiSetMode(.projectPreview),
                    secondaryLabel: "Open Simulator",
                    secondaryAction: .swiftuiSetMode(.simulator),
                    bodyRect: bodyRectPt, clip: bodyClip, alpha: alpha, appendHit: appendBodyHit
                )
            }

            let digest = SwiftUISourceExtractor.contentDigest(art.content)
            let isApproved = state.isSwiftUIArtifactApproved(art)

            // Render error panel for ANY error phase (even when structured diagnostics array is empty!)
            if isApproved && phase == .error && !state.swiftuiShowSource {
                let retryKey = expectedKey ?? SwiftUISourceExtractor.artifactRunKey(artifactId: art.id, revision: art.revision, contentDigest: digest)
                return renderDiagnosticsView(
                    ctx: ctx, pal: pal, atlas: atlas, light: light,
                    title: art.title,
                    statusNote: provider?.statusNote ?? "Compilation failed",
                    diagnostics: provider?.diagnostics ?? [],
                    retryAction: .swiftuiRetryBuild(runKey: retryKey),
                    bodyRect: bodyRectPt, clip: bodyClip, scrollY: Float(state.swiftuiScrollY),
                    alpha: alpha, appendHit: appendBodyHit
                )
            }

            // Live texture viewport when approved, matching activeRunKey, and not viewing code
            if isApproved && !state.swiftuiShowSource && hasLiveTex, let expKey = expectedKey {
                let statusH: Float = 22
                let vpRect = CGRect(
                    x: CGFloat(bodyX),
                    y: CGFloat(bodyTop + 4),
                    width: CGFloat(bodyW),
                    height: CGFloat(max(48, bodyH - statusH - 6))
                )
                let fittedVp = fitTextureViewport(vpRect, texture: provider?.latestTexture, preserveAspect: false)
                ctx.addSolidRect(
                    x: Float(fittedVp.minX) - 1, y: Float(fittedVp.minY) - 1,
                    w: Float(fittedVp.width) + 2, h: Float(fittedVp.height) + 2,
                    radius: 13, fill: .zero, border: pal.hairlineColor, borderWidth: 1.0,
                    opacity: alpha * 0.9, clipPx: bodyClip
                )
                let statusText = "\(art.title) · rev \(art.revision) · \(provider?.statusNote ?? "Live")"
                ctx.drawLine(
                    atlas.truncateSingleLine(text: statusText, role: .regular, sizePt: 11.0, maxWidthPt: CGFloat(bodyW)),
                    x: bodyX + 2, y: Float(vpRect.maxY) + 6,
                    role: .regular, sizePt: 11.0,
                    color: pal.textMuted, opacity: alpha * 0.85, clipPx: bodyClip
                )
                return SwiftUIPreviewSlotRenderResult(maxScrollY: 0, textureViewportRectPt: fittedVp, expectedRunKey: expKey)
            }

            if isApproved && phase == .compiling && !state.swiftuiShowSource {
                return renderCompilingState(
                    ctx: ctx, pal: pal, atlas: atlas,
                    title: "Compiling \(art.title)…",
                    detail: provider?.statusNote ?? "Building inside deny-by-default Seatbelt sandbox",
                    elapsedTime: state.elapsedTime,
                    bodyRect: bodyRectPt, clip: bodyClip, alpha: alpha
                )
            }

            // Approval Gate / Full Wrapped Syntax-Highlighted Swift Source Review (zero hidden lines!)
            return renderArtifactSourceAndApproval(
                ctx: ctx, pal: pal, atlas: atlas, light: light,
                artifact: art,
                contentDigest: digest,
                isApproved: isApproved,
                bodyRect: bodyRectPt, clip: bodyClip, scrollY: Float(state.swiftuiScrollY),
                alpha: alpha, appendHit: appendBodyHit
            )

        case .projectPreview:
            if let selId = state.selectedSwiftUIProjectPreviewId,
               let selItem = state.swiftuiProjectPreviews.first(where: { $0.id == selId }) {
                if selItem.platformHint == .ios {
                    return renderEmptyState(
                        ctx: ctx, pal: pal, atlas: atlas,
                        title: "iOS / UIKit Preview",
                        body: "\(selItem.title) uses iOS/UIKit APIs. Build and run your iOS app in Xcode, then attach it live in the Simulator tab.",
                        primaryLabel: "Open Simulator",
                        primaryAction: .swiftuiSetMode(.simulator),
                        secondaryLabel: "Back to List",
                        secondaryAction: .swiftuiClearSelectedProjectPreview,
                        bodyRect: bodyRectPt, clip: bodyClip, alpha: alpha, appendHit: appendBodyHit
                    )
                }

                if state.swiftuiPendingPackageBuildPreviewId == selId,
                   let targetLabel = selItem.buildTargetLabel {
                    let isXcode = selItem.isXcodeBuildTarget
                    let title = isXcode ? "Build Xcode Scheme “\(targetLabel)”?" : "Build SwiftPM Target “\(targetLabel)”?"
                    let hostDesc = state.swiftuiIsRemoteHost
                        ? "on your paired host Mac over Tailscale (streaming live Retina frames back)"
                        : "in an isolated cache directory outside your repo"
                    let detail = isXcode
                        ? "Running \(selItem.title) invokes xcodebuild for scheme “\(targetLabel)” \(hostDesc) (which runs project build settings and Run Script build phases with your user permissions) and renders the preview inside a Seatbelt sandbox. Confirm to build."
                        : "Running \(selItem.title) compiles the SwiftPM target \(hostDesc) and renders the preview inside a Seatbelt sandbox. Confirm to build."
                    return renderEmptyState(
                        ctx: ctx, pal: pal, atlas: atlas,
                        title: title,
                        body: detail,
                        primaryLabel: "Build & Run",
                        primaryAction: .swiftuiConfirmPackageBuild(selId),
                        secondaryLabel: "Cancel",
                        secondaryAction: .swiftuiClearSelectedProjectPreview,
                        bodyRect: bodyRectPt, clip: bodyClip, alpha: alpha, appendHit: appendBodyHit
                    )
                }

                if phase == .error {
                    let wsKey = state.activeSessionId ?? state.activeSessionCwd ?? ""
                    let retryKey = expectedKey ?? SwiftUISourceExtractor.projectPreviewRunKey(workspaceKey: wsKey, previewId: selId)
                    return renderDiagnosticsView(
                        ctx: ctx, pal: pal, atlas: atlas, light: light,
                        title: selItem.title,
                        statusNote: provider?.statusNote ?? "Preview build failed",
                        diagnostics: provider?.diagnostics ?? [],
                        retryAction: .swiftuiRetryBuild(runKey: retryKey),
                        bodyRect: bodyRectPt, clip: bodyClip, scrollY: Float(state.swiftuiScrollY),
                        alpha: alpha, appendHit: appendBodyHit
                    )
                }

                if phase == .compiling && !hasLiveTex {
                    return renderCompilingState(
                        ctx: ctx, pal: pal, atlas: atlas,
                        title: "Building \(selItem.title)…",
                        detail: provider?.statusNote ?? "Compiling SwiftUI #Preview",
                        elapsedTime: state.elapsedTime,
                        bodyRect: bodyRectPt, clip: bodyClip, alpha: alpha
                    )
                }

                if hasLiveTex, let expKey = expectedKey {
                    let statusH: Float = 22
                    let vpRect = CGRect(x: CGFloat(bodyX), y: CGFloat(bodyTop + 4), width: CGFloat(bodyW), height: CGFloat(max(48, bodyH - statusH - 6)))
                    let fittedVp = fitTextureViewport(vpRect, texture: provider?.latestTexture, preserveAspect: false)
                    ctx.addSolidRect(
                        x: Float(fittedVp.minX) - 1, y: Float(fittedVp.minY) - 1,
                        w: Float(fittedVp.width) + 2, h: Float(fittedVp.height) + 2,
                        radius: 13, fill: .zero, border: pal.hairlineColor, borderWidth: 1.0,
                        opacity: alpha * 0.9, clipPx: bodyClip
                    )
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: provider?.statusNote ?? "Live #Preview", role: .regular, sizePt: 11.0, maxWidthPt: CGFloat(bodyW)),
                        x: bodyX + 2, y: Float(vpRect.maxY) + 6,
                        role: .regular, sizePt: 11.0,
                        color: pal.textMuted, opacity: alpha * 0.85, clipPx: bodyClip
                    )
                    return SwiftUIPreviewSlotRenderResult(maxScrollY: 0, textureViewportRectPt: fittedVp, expectedRunKey: expKey)
                }

                // Stopped/idle after hiding slot: show clean Re-run / Back prompt instead of empty list trap
                return renderEmptyState(
                    ctx: ctx, pal: pal, atlas: atlas,
                    title: selItem.title,
                    body: "Preview stopped while hidden. Click Run to rebuild inside the Seatbelt sandbox.",
                    primaryLabel: "Run Preview",
                    primaryAction: .swiftuiSelectProjectPreview(selId),
                    secondaryLabel: "Back to List",
                    secondaryAction: .swiftuiClearSelectedProjectPreview,
                    bodyRect: bodyRectPt, clip: bodyClip, alpha: alpha, appendHit: appendBodyHit
                )
            }

            return renderProjectPreviewsList(
                ctx: ctx, pal: pal, atlas: atlas, light: light,
                previews: state.swiftuiProjectPreviews,
                bodyRect: bodyRectPt, clip: bodyClip, scrollY: Float(state.swiftuiScrollY),
                alpha: alpha, appendHit: appendBodyHit
            )

        case .simulator:
            if let simId = state.selectedSimulatorUDID, !simId.isEmpty {
                let toolbarH = renderSimulatorToolbar(
                    ctx: ctx,
                    state: state,
                    simId: simId,
                    bodyRect: bodyRectPt,
                    clip: bodyClip,
                    alpha: alpha,
                    appendHit: appendBodyHit
                )
                let simBodyTop = bodyTop + toolbarH + 6
                let simBodyH = max(48, bodyH - toolbarH - 6)
                let simBodyRect = CGRect(
                    x: CGFloat(bodyX),
                    y: CGFloat(simBodyTop),
                    width: CGFloat(bodyW),
                    height: CGFloat(simBodyH)
                )
                let simBodyClip = SIMD4<Float>(bodyX * scale, simBodyTop * scale, bodyW * scale, simBodyH * scale)
                let appendSimBodyHit: (CGRect, HitAction) -> Void = { rect, action in
                    appendHit(rect, action: action, bounds: simBodyRect)
                }

                if providerMatchesRun && provider?.isSimulatorStreaming == true && hasLiveTex, let expKey = expectedKey {
                    let statusH: Float = 22
                    let vpRect = CGRect(
                        x: CGFloat(bodyX),
                        y: CGFloat(simBodyTop + 4),
                        width: CGFloat(bodyW),
                        height: CGFloat(max(48, simBodyH - statusH - 6))
                    )
                    let fittedVp = fitTextureViewport(vpRect, texture: provider?.latestTexture, preserveAspect: true)
                    ctx.addSolidRect(
                        x: Float(fittedVp.minX) - 1, y: Float(fittedVp.minY) - 1,
                        w: Float(fittedVp.width) + 2, h: Float(fittedVp.height) + 2,
                        radius: 22, fill: .zero, border: pal.hairlineColor, borderWidth: 1.0,
                        opacity: alpha * 0.9, clipPx: simBodyClip
                    )
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: provider?.statusNote ?? "Live Simulator", role: .regular, sizePt: 11.0, maxWidthPt: CGFloat(bodyW)),
                        x: bodyX + 2, y: Float(vpRect.maxY) + 6,
                        role: .regular, sizePt: 11.0,
                        color: pal.textMuted, opacity: alpha * 0.85, clipPx: simBodyClip
                    )
                    return SwiftUIPreviewSlotRenderResult(maxScrollY: 0, textureViewportRectPt: fittedVp, expectedRunKey: expKey)
                }
                if providerMatchesRun && phase == .error {
                    return renderEmptyState(
                        ctx: ctx, pal: pal, atlas: atlas,
                        title: "Could Not Attach Simulator",
                        body: provider?.statusNote ?? "Check Screen Recording permission in System Settings and retry.",
                        primaryLabel: "Retry Attach",
                        primaryAction: .swiftuiSelectSimulator(simId),
                        secondaryLabel: "Choose Device",
                        secondaryAction: .swiftuiClearSelectedSimulator,
                        bodyRect: simBodyRect, clip: simBodyClip, alpha: alpha, appendHit: appendSimBodyHit
                    )
                }
                if providerMatchesRun && phase == .compiling {
                    return renderCompilingState(
                        ctx: ctx, pal: pal, atlas: atlas,
                        title: "Connecting iOS Simulator…",
                        detail: provider?.statusNote ?? "Booting device and attaching live GPU capture",
                        elapsedTime: state.elapsedTime,
                        bodyRect: simBodyRect, clip: simBodyClip, alpha: alpha
                    )
                }
                // Stopped/reopened Simulator selection: show explicit Reconnect / Choose Device instead of spinning forever
                let simName = state.swiftuiSimulators.first(where: { $0.udid == simId })?.name ?? "iOS Simulator"
                return renderEmptyState(
                    ctx: ctx, pal: pal, atlas: atlas,
                    title: simName,
                    body: "Live Simulator capture paused. Reconnect to resume streaming or pick another device.",
                    primaryLabel: "Reconnect",
                    primaryAction: .swiftuiSelectSimulator(simId),
                    secondaryLabel: "Choose Device",
                    secondaryAction: .swiftuiClearSelectedSimulator,
                    bodyRect: simBodyRect, clip: simBodyClip, alpha: alpha, appendHit: appendSimBodyHit
                )
            }

            return renderSimulatorsList(
                ctx: ctx, pal: pal, atlas: atlas, light: light,
                simulators: state.swiftuiSimulators,
                bodyRect: bodyRectPt, clip: bodyClip, scrollY: Float(state.swiftuiScrollY),
                alpha: alpha, appendHit: appendBodyHit
            )

        case .macApp:
            return renderMacAppMode(
                ctx: ctx,
                state: state,
                provider: provider,
                expectedKey: expectedKey,
                hasLiveTex: hasLiveTex,
                bodyRect: bodyRectPt,
                clip: bodyClip,
                scrollY: Float(state.swiftuiScrollY),
                alpha: alpha,
                appendHit: appendBodyHit
            )
        }
    }

    // MARK: - Subviews

    private static func fitTextureViewport(_ bounds: CGRect, texture: MTLTexture?, preserveAspect: Bool) -> CGRect {
        guard preserveAspect, let tex = texture, tex.width > 0, tex.height > 0 else {
            return bounds
        }
        let texAspect = CGFloat(tex.width) / CGFloat(tex.height)
        let boxAspect = bounds.width / max(1, bounds.height)
        if boxAspect > texAspect {
            let w = bounds.height * texAspect
            return CGRect(x: bounds.midX - w * 0.5, y: bounds.minY, width: w, height: bounds.height)
        } else {
            let h = bounds.width / max(0.01, texAspect)
            return CGRect(x: bounds.minX, y: bounds.midY - h * 0.5, width: bounds.width, height: h)
        }
    }

    private static func renderEmptyState(
        ctx: RenderContext,
        pal: ThemePalette,
        atlas: CoreTextAtlas,
        title: String,
        body: String,
        primaryLabel: String,
        primaryAction: HitAction,
        secondaryLabel: String?,
        secondaryAction: HitAction?,
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        alpha: Float,
        appendHit: (CGRect, HitAction) -> Void
    ) -> SwiftUIPreviewSlotRenderResult {
        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY)
        let bw = Float(bodyRect.width)
        let bh = Float(bodyRect.height)
        let blockW = min(max(200, bw - 32), 410)
        let titleLines = atlas.wrapLines(text: title, role: .semibold, sizePt: 16.0, maxWidthPt: CGFloat(blockW), maxLines: 2)
        let bodyLines = atlas.wrapLines(text: body, role: .regular, sizePt: 12.8, maxWidthPt: CGFloat(blockW), maxLines: 5)
        let totalH = Float(titleLines.count) * 21.0 + 10 + Float(bodyLines.count) * 18.0 + 22 + 32
        let lx = bx + (bw - blockW) * 0.5
        var y = by + max(20, (bh - totalH) * 0.42)

        for l in titleLines {
            ctx.drawLine(l, x: lx, y: y, role: .semibold, sizePt: 16.0, color: pal.textPrimary, opacity: alpha, clipPx: clip)
            y += 21.0
        }
        y += 10
        for l in bodyLines {
            ctx.drawLine(l, x: lx, y: y, role: .regular, sizePt: 12.8, color: pal.textSecondary, opacity: alpha * 0.88, clipPx: clip)
            y += 18.0
        }
        y += 22
        let pW = min(blockW, max(124, Float(atlas.measureWidth(text: primaryLabel, role: .semibold, sizePt: 12.0)) + 28))
        let pRect = UIPrimitives.drawPrimaryButton(ctx: ctx, label: primaryLabel, x: lx, y: y, w: pW, h: 32, enabled: true, clipPx: clip)
        appendHit(pRect, primaryAction)

        if let sLabel = secondaryLabel, let sAction = secondaryAction {
            let sW = min(blockW, max(108, Float(atlas.measureWidth(text: sLabel, role: .medium, sizePt: 12.0)) + 24))
            let sx2 = lx + pW + 10
            if sx2 + sW <= lx + blockW + 2 {
                let sRect = UIPrimitives.drawQuietButton(ctx: ctx, label: sLabel, x: sx2, y: y, w: sW, h: 32, clipPx: clip)
                appendHit(sRect, sAction)
            } else {
                // Stack cleanly on next row in narrow split slots so recovery actions never disappear
                let sRect = UIPrimitives.drawQuietButton(ctx: ctx, label: sLabel, x: lx, y: y + 40, w: sW, h: 32, clipPx: clip)
                appendHit(sRect, sAction)
            }
        }
        return SwiftUIPreviewSlotRenderResult()
    }

    private static func renderCompilingState(
        ctx: RenderContext,
        pal: ThemePalette,
        atlas: CoreTextAtlas,
        title: String,
        detail: String,
        elapsedTime: Double,
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        alpha: Float
    ) -> SwiftUIPreviewSlotRenderResult {
        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY)
        let bw = Float(bodyRect.width)
        let bh = Float(bodyRect.height)
        let pulse = 0.40 + 0.52 * Float(0.5 + 0.5 * sin(elapsedTime * 4.5))
        let cy = by + bh * 0.44
        let tw = Float(atlas.measureWidth(text: title, role: .medium, sizePt: 14.0))
        let startX = bx + max(16, (bw - (tw + 14)) * 0.5)
        ctx.addSolidRect(x: startX, y: cy + 5, w: 6, h: 6, radius: 3, fill: pal.textPrimary, opacity: alpha * pulse, clipPx: clip)
        ctx.drawLine(title, x: startX + 14, y: cy, role: .medium, sizePt: 14.0, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clip)
        let dFit = atlas.truncateSingleLine(text: detail, role: .regular, sizePt: 12.0, maxWidthPt: CGFloat(max(80, bw - 32)))
        let dw = Float(atlas.measureWidth(text: dFit, role: .regular, sizePt: 12.0))
        ctx.drawLine(dFit, x: bx + max(16, (bw - dw) * 0.5), y: cy + 24, role: .regular, sizePt: 12.0, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clip)
        return SwiftUIPreviewSlotRenderResult()
    }

    private static func renderArtifactSourceAndApproval(
        ctx: RenderContext,
        pal: ThemePalette,
        atlas: CoreTextAtlas,
        light: Float,
        artifact: SpaceArtifact,
        contentDigest: String,
        isApproved: Bool,
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        scrollY: Float,
        alpha: Float,
        appendHit: (CGRect, HitAction) -> Void
    ) -> SwiftUIPreviewSlotRenderResult {
        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY)
        let bw = Float(bodyRect.width)
        let bh = Float(bodyRect.height)

        var y = by + 6
        if !isApproved {
            let bannerBg = mixColor(SIMD4<Float>(1, 1, 1, 0.055), SIMD4<Float>(0.07, 0.07, 0.08, 0.055), light)
            let bannerH: Float = 56
            ctx.addSolidRect(x: bx, y: y, w: bw, h: bannerH, radius: 12, fill: bannerBg, opacity: alpha, clipPx: clip)
            let head = "\(artifact.title) · rev \(artifact.revision) (macOS Sandbox)"
            ctx.drawLine(
                atlas.truncateSingleLine(text: head, role: .semibold, sizePt: 12.5, maxWidthPt: CGFloat(max(60, bw - 140))),
                x: bx + 14, y: y + 10, role: .semibold, sizePt: 12.5, color: pal.textPrimary, opacity: alpha, clipPx: clip
            )
            let sub = "Review all Swift code below · runs in a deny-by-default Seatbelt sandbox."
            ctx.drawLine(
                atlas.truncateSingleLine(text: sub, role: .regular, sizePt: 11.0, maxWidthPt: CGFloat(max(60, bw - 140))),
                x: bx + 14, y: y + 30, role: .regular, sizePt: 11.0, color: pal.textMuted, opacity: alpha * 0.88, clipPx: clip
            )
            let btnW: Float = 108
            let btnRect = UIPrimitives.drawPrimaryButton(ctx: ctx, label: "Run Preview", x: bx + bw - btnW - 12, y: y + 13, w: btnW, h: 30, enabled: true, clipPx: clip)
            appendHit(btnRect, .swiftuiApproveAndRun(artifactId: artifact.id, revision: artifact.revision, contentDigest: contentDigest))
            y += bannerH + 10
        }

        // Scrollable, soft-wrapped full Swift source review (ALL lines & characters inspectable, zero truncation!)
        let codeTop = y
        let codeH = max(40, bh - (codeTop - by))
        let codeClip = SIMD4<Float>(bx * ctx.scale, codeTop * ctx.scale, bw * ctx.scale, codeH * ctx.scale)
        let codeBg = mixColor(SIMD4<Float>(1, 1, 1, 0.032), SIMD4<Float>(0.07, 0.07, 0.08, 0.038), light)
        ctx.addSolidRect(x: bx, y: codeTop, w: bw, h: codeH, radius: 12, fill: codeBg, opacity: alpha, clipPx: codeClip)

        let rawLines = artifact.content.split(separator: "\n", omittingEmptySubsequences: false)
        let lineH: Float = 16.5
        let gutterW: Float = 44
        let usableW = max(80, bw - gutterW - 14)

        // Wrap every source line using measured CoreText glyph advances so wide Unicode/CJK/emoji
        // characters can NEVER push executable code past the viewport clip!
        var visualRows: [(lineNum: Int?, text: String)] = []
        visualRows.reserveCapacity(rawLines.count + 16)
        for (idx, raw) in rawLines.enumerated() {
            let lineStr = String(raw)
            if lineStr.isEmpty {
                visualRows.append((idx + 1, ""))
                continue
            }
            let wrapped = atlas.wrapLines(text: lineStr, role: .mono, sizePt: 11.2, maxWidthPt: CGFloat(usableW), maxLines: Int.max)
            if wrapped.isEmpty {
                visualRows.append((idx + 1, lineStr))
            } else {
                for (chunkIdx, chunk) in wrapped.enumerated() {
                    visualRows.append((chunkIdx == 0 ? (idx + 1) : nil, chunk))
                }
            }
        }

        let totalContentH = Float(visualRows.count) * lineH + 24
        let maxScroll = max(0, Double(totalContentH - codeH))
        let clampedScroll = max(0, min(Float(maxScroll), scrollY))

        let firstVis = max(0, Int(floor((clampedScroll - 16) / lineH)))
        let lastVis = min(visualRows.count - 1, Int(ceil((clampedScroll + codeH + 16) / lineH)))
        if firstVis <= lastVis {
            for r in firstVis...lastVis {
                let row = visualRows[r]
                let ly = codeTop + 12 + Float(r) * lineH - clampedScroll
                if let num = row.lineNum {
                    let numStr = String(format: "%4d", num)
                    ctx.drawLine(numStr, x: bx + 6, y: ly, role: .mono, sizePt: 10.2, color: pal.textMuted, opacity: alpha * 0.45, clipPx: codeClip)
                }
                let spans = DiffSyntaxHighlighter.tokenize(line: row.text, fileExtension: "swift")
                var sxCursor = bx + gutterW
                for sp in spans {
                    let col = DiffSyntaxHighlighter.color(for: sp.kind, lightMode: light)
                    ctx.drawLine(sp.text, x: sxCursor, y: ly, role: .mono, sizePt: 11.2, color: col, opacity: alpha * 0.94, clipPx: codeClip)
                    sxCursor += Float(atlas.measureWidth(text: sp.text, role: .mono, sizePt: 11.2))
                }
            }
        }
        return SwiftUIPreviewSlotRenderResult(maxScrollY: maxScroll, textureViewportRectPt: nil)
    }

    private static func renderDiagnosticsView(
        ctx: RenderContext,
        pal: ThemePalette,
        atlas: CoreTextAtlas,
        light: Float,
        title: String,
        statusNote: String,
        diagnostics: [SwiftUICompileDiagnostic],
        retryAction: HitAction,
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        scrollY: Float,
        alpha: Float,
        appendHit: (CGRect, HitAction) -> Void
    ) -> SwiftUIPreviewSlotRenderResult {
        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY)
        let bw = Float(bodyRect.width)
        let bh = Float(bodyRect.height)

        var y = by + 10
        ctx.drawLine(
            atlas.truncateSingleLine(text: "SwiftUI Build Error · \(title)", role: .semibold, sizePt: 14.0, maxWidthPt: CGFloat(bw)),
            x: bx + 4, y: y, role: .semibold, sizePt: 14.0, color: pal.badRose, opacity: alpha * 0.95, clipPx: clip
        )
        y += 24

        let sendBtnW: Float = 152
        let sendRect = UIPrimitives.drawPrimaryButton(ctx: ctx, label: "Send Error to Agent", x: bx + 4, y: y, w: sendBtnW, h: 30, enabled: true, clipPx: clip)
        appendHit(sendRect, .swiftuiSendDiagnosticsToAgent)

        let retryRect = UIPrimitives.drawQuietButton(ctx: ctx, label: "Retry", x: bx + 4 + sendBtnW + 8, y: y, w: 72, h: 30, clipPx: clip)
        appendHit(retryRect, retryAction)
        y += 42

        let cardBg = mixColor(SIMD4<Float>(1, 1, 1, 0.042), SIMD4<Float>(0.07, 0.07, 0.08, 0.045), light)
        let listTop = y
        let listH = max(40, bh - (listTop - by))
        let listClip = SIMD4<Float>(bx * ctx.scale, listTop * ctx.scale, bw * ctx.scale, listH * ctx.scale)
        var cy = listTop - max(0, scrollY)
        let items = diagnostics.isEmpty ? [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: statusNote)] : diagnostics

        var totalH: Float = 0
        for diag in items {
            let msgLines = atlas.wrapLines(text: diag.message, role: .mono, sizePt: 11.0, maxWidthPt: CGFloat(max(80, bw - 32)), maxLines: 5)
            let rowH: Float = 24 + Float(max(1, msgLines.count)) * 15.5 + 10
            if cy + rowH >= listTop - 10 && cy <= listTop + listH + 10 {
                ctx.addSolidRect(x: bx, y: cy, w: bw, h: rowH, radius: 10, fill: cardBg, opacity: alpha, clipPx: listClip)
                let loc = "Line \(diag.line):\(diag.column) · \(diag.severity)"
                ctx.drawLine(loc, x: bx + 12, y: cy + 8, role: .medium, sizePt: 11.0, color: diag.severity == "error" ? pal.badRose : pal.warnAmber, opacity: alpha * 0.92, clipPx: listClip)
                var my = cy + 25
                for ml in msgLines {
                    ctx.drawLine(ml, x: bx + 12, y: my, role: .mono, sizePt: 11.0, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: listClip)
                    my += 15.5
                }
            }
            cy += rowH + 8
            totalH += rowH + 8
        }
        return SwiftUIPreviewSlotRenderResult(maxScrollY: max(0, Double(totalH - listH)), textureViewportRectPt: nil)
    }

    private static func renderProjectPreviewsList(
        ctx: RenderContext,
        pal: ThemePalette,
        atlas: CoreTextAtlas,
        light: Float,
        previews: [SwiftUIProjectPreviewItem],
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        scrollY: Float,
        alpha: Float,
        appendHit: (CGRect, HitAction) -> Void
    ) -> SwiftUIPreviewSlotRenderResult {
        if previews.isEmpty {
            return renderEmptyState(
                ctx: ctx, pal: pal, atlas: atlas,
                title: "No #Preview Blocks Found",
                body: "No SwiftUI #Preview or PreviewProvider blocks were found in the active session’s folder. Scan again after adding one, or ask an agent to create a SwiftUI artifact.",
                primaryLabel: "Scan Repo",
                primaryAction: .swiftuiRefreshProjectPreviews,
                secondaryLabel: nil,
                secondaryAction: nil,
                bodyRect: bodyRect, clip: clip, alpha: alpha, appendHit: appendHit
            )
        }

        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY)
        let bw = Float(bodyRect.width)
        let bh = Float(bodyRect.height)
        let rowBg = mixColor(SIMD4<Float>(1, 1, 1, 0.044), SIMD4<Float>(0.07, 0.07, 0.08, 0.046), light)
        let rowH: Float = 52
        let gap: Float = 8
        let totalH = Float(previews.count) * (rowH + gap) + 12
        let maxScroll = max(0, Double(totalH - bh))
        let clampedScroll = max(0, min(Float(maxScroll), scrollY))

        var y = by + 6 - clampedScroll
        for item in previews {
            if y + rowH >= by && y <= by + bh {
                ctx.addSolidRect(x: bx, y: y, w: bw, h: rowH, radius: 11, fill: rowBg, opacity: alpha, clipPx: clip)
                let titleFit = atlas.truncateSingleLine(text: item.title, role: .medium, sizePt: 13.0, maxWidthPt: CGFloat(max(60, bw - 96)))
                ctx.drawLine(titleFit, x: bx + 14, y: y + 9, role: .medium, sizePt: 13.0, color: pal.textPrimary, opacity: alpha * 0.96, clipPx: clip)
                let metaParts = [
                    "\(item.relativePath):\(item.line)",
                    item.xcodeScheme ?? item.moduleName,
                    item.platformHint == .ios ? "iOS (Xcode)" : "macOS"
                ].compactMap { $0 }.joined(separator: " · ")
                let metaFit = atlas.truncateSingleLine(text: metaParts, role: .mono, sizePt: 10.5, maxWidthPt: CGFloat(max(60, bw - 96)))
                ctx.drawLine(metaFit, x: bx + 14, y: y + 29, role: .mono, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clip)

                let runStr = (item.platformHint == .ios) ? "Info ›" : "Run ›"
                let rw = Float(atlas.measureWidth(text: runStr, role: .medium, sizePt: 11.5))
                ctx.drawLine(runStr, x: bx + bw - rw - 14, y: y + 18, role: .medium, sizePt: 11.5, color: pal.textSecondary, opacity: alpha * 0.90, clipPx: clip)
                // Strictly intersect with bodyRect via appendHit so scrolled rows can NEVER overlap top toolbar!
                appendHit(CGRect(x: CGFloat(bx), y: CGFloat(y), width: CGFloat(bw), height: CGFloat(rowH)), .swiftuiSelectProjectPreview(item.id))
            }
            y += rowH + gap
        }
        return SwiftUIPreviewSlotRenderResult(maxScrollY: maxScroll, textureViewportRectPt: nil)
    }

    private static func renderSimulatorsList(
        ctx: RenderContext,
        pal: ThemePalette,
        atlas: CoreTextAtlas,
        light: Float,
        simulators: [SimulatorDeviceInfo],
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        scrollY: Float,
        alpha: Float,
        appendHit: (CGRect, HitAction) -> Void
    ) -> SwiftUIPreviewSlotRenderResult {
        if simulators.isEmpty {
            return renderEmptyState(
                ctx: ctx, pal: pal, atlas: atlas,
                title: "No iOS Simulators Found",
                body: "Install an iOS Simulator runtime in Xcode to embed a live interactive iPhone or iPad directly inside Superspace.",
                primaryLabel: "Refresh Devices",
                primaryAction: .swiftuiRefreshSimulators,
                secondaryLabel: nil,
                secondaryAction: nil,
                bodyRect: bodyRect, clip: clip, alpha: alpha, appendHit: appendHit
            )
        }

        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY)
        let bw = Float(bodyRect.width)
        let bh = Float(bodyRect.height)
        let rowBg = mixColor(SIMD4<Float>(1, 1, 1, 0.044), SIMD4<Float>(0.07, 0.07, 0.08, 0.046), light)
        let rowH: Float = 48
        let gap: Float = 8
        let totalH = Float(simulators.count) * (rowH + gap) + 12
        let maxScroll = max(0, Double(totalH - bh))
        let clampedScroll = max(0, min(Float(maxScroll), scrollY))

        var y = by + 6 - clampedScroll
        for dev in simulators {
            if y + rowH >= by && y <= by + bh {
                ctx.addSolidRect(x: bx, y: y, w: bw, h: rowH, radius: 11, fill: rowBg, opacity: alpha, clipPx: clip)
                let dotCol = dev.isBooted ? pal.goodGreen : pal.textMuted
                ctx.addSolidRect(x: bx + 14, y: y + 21, w: 6, h: 6, radius: 3, fill: dotCol, opacity: alpha * (dev.isBooted ? 0.95 : 0.45), clipPx: clip)
                let nameFit = atlas.truncateSingleLine(text: dev.name, role: .medium, sizePt: 13.0, maxWidthPt: CGFloat(max(60, bw - 120)))
                ctx.drawLine(nameFit, x: bx + 28, y: y + 8, role: .medium, sizePt: 13.0, color: pal.textPrimary, opacity: alpha * 0.96, clipPx: clip)
                let sub = "\(dev.osVersion) · \(dev.state)"
                ctx.drawLine(sub, x: bx + 28, y: y + 27, role: .regular, sizePt: 11.0, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clip)

                let actionStr = dev.isBooted ? "Attach ›" : "Boot ›"
                let aw = Float(atlas.measureWidth(text: actionStr, role: .medium, sizePt: 11.5))
                ctx.drawLine(actionStr, x: bx + bw - aw - 14, y: y + 16, role: .medium, sizePt: 11.5, color: pal.textSecondary, opacity: alpha * 0.90, clipPx: clip)
                appendHit(CGRect(x: CGFloat(bx), y: CGFloat(y), width: CGFloat(bw), height: CGFloat(rowH)), .swiftuiSelectSimulator(dev.udid))
            }
            y += rowH + gap
        }
        return SwiftUIPreviewSlotRenderResult(maxScrollY: maxScroll, textureViewportRectPt: nil)
    }

    // MARK: - Simulator Toolbar (Appearance, Home, Lock, Attach PNG, & Human Grant Toggle)

    private static func renderSimulatorToolbar(
        ctx: RenderContext,
        state: WorkspaceState,
        simId: String,
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        alpha: Float,
        appendHit: (CGRect, HitAction) -> Void
    ) -> Float {
        let atlas = ctx.atlas
        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY) + 4
        let bw = Float(bodyRect.width)

        let simLight = state.simulatorAppearanceLight ?? state.lightModeTarget
        let appearanceLabel = simLight ? "Light" : "Dark"

        struct ToolbarItem {
            let label: String
            let tone: ButtonTone
            let action: HitAction
        }

        var items: [ToolbarItem] = [
            ToolbarItem(label: appearanceLabel, tone: .neutral, action: .swiftuiSimulatorToggleAppearance),
            ToolbarItem(label: "Home", tone: .neutral, action: .swiftuiSimulatorButton("home")),
            ToolbarItem(label: "Lock", tone: .neutral, action: .swiftuiSimulatorButton("lock")),
            ToolbarItem(label: "Attach PNG", tone: .neutral, action: .swiftuiCaptureSimulatorScreenshot(simId))
        ]

        if let sid = state.activeSessionId, !sid.isEmpty {
            if let grant = state.activeSimGrant(for: simId, sessionId: sid) {
                let mins = grant.remainingMinutes()
                let grantLabel = bw >= 340
                    ? "Agent granted · \(mins)m · Revoke"
                    : "Agent granted · Revoke"
                items.append(ToolbarItem(
                    label: grantLabel,
                    tone: .neutral,
                    action: .swiftuiRevokeSimGrant(grantId: grant.id)
                ))
            } else {
                items.append(ToolbarItem(
                    label: "Allow agent · 15m",
                    tone: .neutral,
                    action: .swiftuiGrantSimAccess(sessionId: sid, udid: simId)
                ))
            }
        }

        let btnH: Float = 26
        let gapX: Float = 6
        let gapY: Float = 6
        var cx = bx
        var cy = by
        let maxX = bx + bw

        for item in items {
            let tw = Float(atlas.measureWidth(text: item.label, role: .medium, sizePt: 11.5))
            let btnW = min(bw, max(44, tw + 20))
            if cx > bx && cx + btnW > maxX + 0.5 {
                cx = bx
                cy += btnH + gapY
            }
            let rect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: item.label,
                x: cx,
                y: cy,
                w: btnW,
                h: btnH,
                tone: item.tone,
                clipPx: clip
            )
            appendHit(rect, item.action)
            cx += btnW + gapX
        }

        let totalH = (cy + btnH) - Float(bodyRect.minY) + 4
        ctx.addSolidRect(
            x: bx, y: Float(bodyRect.minY) + totalH, w: bw, h: 0.75,
            radius: 0, fill: ctx.pal.hairlineColor, opacity: alpha * 0.45, clipPx: clip
        )
        return totalH + 2
    }

    // MARK: - Live Mac App Mode (Explicit Human-Authorized PID-Exact Capture)

    private static func renderMacAppMode(
        ctx: RenderContext,
        state: WorkspaceState,
        provider: SwiftUIPreviewTextureProvider?,
        expectedKey: String?,
        hasLiveTex: Bool,
        bodyRect: CGRect,
        clip: SIMD4<Float>,
        scrollY: Float,
        alpha: Float,
        appendHit: (CGRect, HitAction) -> Void
    ) -> SwiftUIPreviewSlotRenderResult {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let light = ctx.light
        let bx = Float(bodyRect.minX)
        let by = Float(bodyRect.minY)
        let bw = Float(bodyRect.width)
        let bh = Float(bodyRect.height)

        let targets = state.swiftpmExecutableTargets
        guard let selectedTarget = state.selectedMacAppTarget else {
            return renderEmptyState(
                ctx: ctx, pal: pal, atlas: atlas,
                title: "No SwiftPM Mac Apps Found",
                body: "No executable targets were detected in Package.swift for this session's folder. Scan again after adding an .executableTarget.",
                primaryLabel: "Scan Workspace",
                primaryAction: .swiftuiRefreshMacAppTargets,
                secondaryLabel: nil,
                secondaryAction: nil,
                bodyRect: bodyRect, clip: clip, alpha: alpha, appendHit: appendHit
            )
        }

        // 1. Build failure -> diagnostics panel with "Send Error to Agent" + "Rebuild"
        if state.macAppBuildPhase == .error {
            let statusNote = state.macAppStatusNote.isEmpty ? "SwiftPM build failed" : state.macAppStatusNote
            let diags = state.macAppBuildDiagnostics.isEmpty && !state.macAppRawErrorOutput.isEmpty
                ? [SwiftUICompileDiagnostic(line: 1, column: 1, severity: "error", message: state.macAppRawErrorOutput)]
                : state.macAppBuildDiagnostics
            return renderDiagnosticsView(
                ctx: ctx, pal: pal, atlas: atlas, light: light,
                title: selectedTarget.name,
                statusNote: statusNote,
                diagnostics: diags,
                retryAction: .buildAndRunMacApp(packageDir: selectedTarget.packageDir, targetName: selectedTarget.name),
                bodyRect: bodyRect, clip: clip, scrollY: scrollY,
                alpha: alpha, appendHit: appendHit
            )
        }

        // 2. Compiling state -> calm progress + Cancel button
        if state.macAppBuildPhase == .compiling {
            let result = renderCompilingState(
                ctx: ctx, pal: pal, atlas: atlas,
                title: "Building \(selectedTarget.name)…",
                detail: state.macAppStatusNote.isEmpty
                    ? "Running swift build for \(selectedTarget.name)"
                    : state.macAppStatusNote,
                elapsedTime: state.elapsedTime,
                bodyRect: bodyRect, clip: clip, alpha: alpha
            )
            let cancelW: Float = 84
            let cancelY = by + bh * 0.44 + 54
            let cancelRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: "Stop",
                x: bx + (bw - cancelW) * 0.5,
                y: cancelY,
                w: cancelW,
                h: 28,
                tone: .neutral,
                clipPx: clip
            )
            appendHit(cancelRect, .stopMacApp)
            return result
        }

        // 3. Running state -> bounded 120Hz live Mac app viewport (or waiting-for-window state)
        if state.macAppBuildPhase == .running {
            if hasLiveTex, let expKey = expectedKey {
                let statusH: Float = 22
                let vpRect = CGRect(
                    x: CGFloat(bx),
                    y: CGFloat(by + 4),
                    width: CGFloat(bw),
                    height: CGFloat(max(48, bh - statusH - 6))
                )
                let fittedVp = fitTextureViewport(vpRect, texture: provider?.latestTexture, preserveAspect: true)
                ctx.addSolidRect(
                    x: Float(fittedVp.minX) - 1, y: Float(fittedVp.minY) - 1,
                    w: Float(fittedVp.width) + 2, h: Float(fittedVp.height) + 2,
                    radius: 13, fill: .zero, border: pal.hairlineColor, borderWidth: 1.0,
                    opacity: alpha * 0.9, clipPx: clip
                )
                let pidTag = state.macAppRunningPID.map { "PID \($0)" } ?? "Live"
                let statusText = state.macAppStatusNote.isEmpty
                    ? "\(selectedTarget.name) · \(pidTag) · 120Hz"
                    : "\(selectedTarget.name) · \(pidTag) · \(state.macAppStatusNote)"
                ctx.drawLine(
                    atlas.truncateSingleLine(text: statusText, role: .regular, sizePt: 11.0, maxWidthPt: CGFloat(bw)),
                    x: bx + 2, y: Float(vpRect.maxY) + 6,
                    role: .regular, sizePt: 11.0,
                    color: pal.textMuted, opacity: alpha * 0.85, clipPx: clip
                )
                return SwiftUIPreviewSlotRenderResult(maxScrollY: 0, textureViewportRectPt: fittedVp, expectedRunKey: expKey)
            }

            let pidNote = state.macAppRunningPID.map { "PID \($0)" } ?? "starting"
            let detail = state.macAppStatusNote.isEmpty
                ? "Launched \(selectedTarget.name) (\(pidNote)) — attaching exact process window…"
                : state.macAppStatusNote
            return renderEmptyState(
                ctx: ctx, pal: pal, atlas: atlas,
                title: "\(selectedTarget.name) running",
                body: detail,
                primaryLabel: "Rebuild",
                primaryAction: .buildAndRunMacApp(packageDir: selectedTarget.packageDir, targetName: selectedTarget.name),
                secondaryLabel: "Stop",
                secondaryAction: .stopMacApp,
                bodyRect: bodyRect, clip: clip, alpha: alpha, appendHit: appendHit
            )
        }

        // 4. Default Idle / Explicit Human Authorization Gate (NEVER auto-runs!)
        let contentW = min(bw, 520)
        let leftX = bx + (bw - contentW) * 0.5
        let clampedScroll = max(0, scrollY)
        var cursorY: Float = by + 10 - clampedScroll

        // Optional selectable target list when multiple SwiftPM executable targets exist
        if targets.count > 1 {
            UIPrimitives.drawFieldLabel(
                ctx: ctx,
                text: "Executable targets",
                x: leftX + 2,
                y: cursorY,
                opacity: alpha,
                clipPx: clip
            )
            cursorY += 20

            let rowH: Float = 44
            let groupH = Float(targets.count) * rowH
            UIPrimitives.drawSettingsGroup(
                ctx: ctx,
                x: leftX, y: cursorY, w: contentW, h: groupH,
                radius: 12, opacity: alpha, clipPx: clip
            )

            let activeRowFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.085),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.075),
                light
            )

            for (idx, target) in targets.enumerated() {
                let rowY = cursorY + Float(idx) * rowH
                let isSelected = (target.id == selectedTarget.id)
                if rowY + rowH >= by && rowY <= by + bh {
                    if isSelected {
                        ctx.addSolidRect(
                            x: leftX + 4, y: rowY + 3, w: contentW - 8, h: rowH - 6,
                            radius: 9, fill: activeRowFill, border: .zero, borderWidth: 0,
                            opacity: alpha, clipPx: clip
                        )
                    }
                    let pkgRel = target.displayPackageFolder(relativeTo: state.activeSessionCwd)
                    let nameFit = atlas.truncateSingleLine(
                        text: target.name,
                        role: isSelected ? .semibold : .medium,
                        sizePt: 12.8,
                        maxWidthPt: CGFloat(max(60, contentW - 92))
                    )
                    ctx.drawLine(
                        nameFit,
                        x: leftX + 14, y: rowY + 7,
                        role: isSelected ? .semibold : .medium,
                        sizePt: 12.8,
                        color: pal.textPrimary,
                        opacity: alpha * (isSelected ? 0.98 : 0.88),
                        clipPx: clip
                    )
                    let folderFit = atlas.truncateSingleLine(
                        text: pkgRel,
                        role: .mono,
                        sizePt: 10.5,
                        maxWidthPt: CGFloat(max(60, contentW - 92))
                    )
                    ctx.drawLine(
                        folderFit,
                        x: leftX + 14, y: rowY + 25,
                        role: .mono,
                        sizePt: 10.5,
                        color: pal.textMuted,
                        opacity: alpha * 0.82,
                        clipPx: clip
                    )
                    if isSelected {
                        let checkStr = "Selected"
                        let cw = Float(atlas.measureWidth(text: checkStr, role: .medium, sizePt: 10.8))
                        ctx.drawLine(
                            checkStr,
                            x: leftX + contentW - 14 - cw, y: rowY + 15,
                            role: .medium, sizePt: 10.8,
                            color: pal.textSecondary, opacity: alpha * 0.88, clipPx: clip
                        )
                    }
                    appendHit(
                        CGRect(x: CGFloat(leftX), y: CGFloat(rowY), width: CGFloat(contentW), height: CGFloat(rowH)),
                        .swiftuiSelectMacAppTarget(target.id)
                    )
                }
                if idx + 1 < targets.count {
                    UIPrimitives.drawSettingsRowDivider(
                        ctx: ctx,
                        x: leftX, y: rowY + rowH - 0.5, w: contentW,
                        insetX: 14, opacity: alpha, clipPx: clip
                    )
                }
            }
            cursorY += groupH + 14
        }

        // Explicit Human Authorization Card
        let pkgFolder = selectedTarget.displayPackageFolder(relativeTo: state.activeSessionCwd)
        let noteText = "Builds and runs this local Swift package on your Mac. Review code before running."
        let cardInnerW = max(120, contentW - 32)
        let noteLines = atlas.wrapLines(
            text: noteText,
            role: .regular,
            sizePt: 12.2,
            maxWidthPt: CGFloat(cardInnerW),
            maxLines: 4
        )
        let cardH: Float = 18 + 20 + 18 + 10 + Float(max(1, noteLines.count)) * 17.5 + 18 + 32 + 18

        UIPrimitives.drawSettingsGroup(
            ctx: ctx,
            x: leftX, y: cursorY, w: contentW, h: cardH,
            radius: 12, opacity: alpha, clipPx: clip
        )

        var y = cursorY + 16
        let titleFit = atlas.truncateSingleLine(
            text: selectedTarget.name,
            role: .semibold,
            sizePt: 15.0,
            maxWidthPt: CGFloat(cardInnerW)
        )
        ctx.drawLine(
            titleFit,
            x: leftX + 16, y: y,
            role: .semibold, sizePt: 15.0,
            color: pal.textPrimary, opacity: alpha, clipPx: clip
        )
        y += 22

        let folderFit = atlas.truncateSingleLine(
            text: pkgFolder,
            role: .mono,
            sizePt: 11.0,
            maxWidthPt: CGFloat(cardInnerW)
        )
        ctx.drawLine(
            folderFit,
            x: leftX + 16, y: y,
            role: .mono, sizePt: 11.0,
            color: pal.textMuted, opacity: alpha * 0.86, clipPx: clip
        )
        y += 22

        for line in noteLines {
            ctx.drawLine(
                line,
                x: leftX + 16, y: y,
                role: .regular, sizePt: 12.2,
                color: pal.textSecondary, opacity: alpha * 0.90, clipPx: clip
            )
            y += 17.5
        }
        y += 16

        let runLabel = "Build & Run"
        let runW = min(cardInnerW, max(126, Float(atlas.measureWidth(text: runLabel, role: .semibold, sizePt: 12.0)) + 32))
        let runRect = UIPrimitives.drawPrimaryButton(
            ctx: ctx,
            label: runLabel,
            x: leftX + 16,
            y: y,
            w: runW,
            h: 32,
            enabled: true,
            clipPx: clip
        )
        appendHit(runRect, .buildAndRunMacApp(packageDir: selectedTarget.packageDir, targetName: selectedTarget.name))

        let totalContentH = (cursorY + cardH + 16) - (by - clampedScroll)
        let maxScroll = max(0, Double(totalContentH - bh))
        return SwiftUIPreviewSlotRenderResult(maxScrollY: maxScroll, textureViewportRectPt: nil)
    }
}
