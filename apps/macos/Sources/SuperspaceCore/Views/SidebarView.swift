import Foundation
import CoreGraphics
import simd

/// Stateless frameless open-canvas Sidebar view (`Sessions`, `+ New`, and `Artifacts`).
public enum SidebarView {
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        sidebarRect: CGRect,
        windowH: Float,
        topInset: Float = 0,
        expClamped: Float,
        splitChromeAlpha: Float
    ) {
        guard splitChromeAlpha > 0.01 else { return }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let sW = Float(sidebarRect.width)
        let sideShift = -56.0 * expClamped
        let sideClip = SIMD4<Float>(0, 0, sW * scale, windowH * scale)

        ctx.activeLayer = .base

        // In borderless OS Space there are no top-left traffic lights, so align cleanly right below the notch (`14 + topInset`)
        let headerBaseY: Float = (state.presentationMode == .osPlane) ? (14 + topInset) : (46 + topInset)
        let firstRowY: Float = headerBaseY + 26

        // ContentBlurLayer hugging ONLY the actual drawn Sidebar content (empty bottom stays 100% sharp Contours!)
        let maxSessionsHPreview = state.spaceArtifacts.isEmpty ? (windowH - 20) : min(windowH - 180, windowH * 0.62)
        var simSessionY: Float = firstRowY
        var sessionCountDrawn = 0
        for _ in state.sessions.prefix(8) {
            if simSessionY + 44 > maxSessionsHPreview { break }
            simSessionY += 48
            sessionCountDrawn += 1
        }
        var contentBottomY = sessionCountDrawn > 0 ? (simSessionY - 4) : (headerBaseY + 22)
        if !state.spaceArtifacts.isEmpty && simSessionY + 60 < windowH {
            let artTopY = simSessionY + 8
            var simArtY = artTopY + 20
            for _ in state.spaceArtifacts.prefix(6) {
                if simArtY + 32 > windowH - 14 { break }
                simArtY += 33
            }
            contentBottomY = max(contentBottomY, simArtY)
        }
        let blurTopY = max(4, headerBaseY - 8)
        ctx.addContentBlur(
            x: 6 + sideShift, y: blurTopY, w: max(48, sW - 12), h: max(48, (contentBottomY + 6) - blurTopY),
            radius: 16, falloff: 30, opacity: splitChromeAlpha
        )

        // Whisper-quiet 120Hz spring-tracked floating resize handle along the open Sidebar/Chat track.
        // Completely invisible at rest (`0.0`); smoothly fades in & glides to the pointer on hover/drag.
        let trackX = sW + sideShift
        if splitChromeAlpha > 0.25 {
            let isDragging = (state.activeResizeDivider == "sidebar")
            let focus = Float(max(0.0, min(1.0, state.sidebarHandleFocusSpring.position)))
            let baseAlpha: Float = isDragging ? 0.68 : (focus * 0.44)
            if baseAlpha > 0.008 {
                let handleW: Float = 3.0 + focus * 0.8
                let handleH: Float = 28.0 + focus * 18.0
                let centerY = Float(max(72.0, min(Double(max(144.0, windowH - 72)), state.sidebarHandleYSpring.position)))
                let handleCol = mixColor(SIMD4<Float>(1, 1, 1, baseAlpha), SIMD4<Float>(0.08, 0.14, 0.26, baseAlpha), pal.light)
                ctx.addSolidRect(
                    x: trackX - handleW * 0.5, y: centerY - handleH * 0.5,
                    w: handleW, h: handleH,
                    radius: handleW * 0.5, fill: handleCol, opacity: splitChromeAlpha
                )
            }
        }
        if splitChromeAlpha > 0.5 {
            ctx.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(trackX - 5), y: 12, width: 10, height: CGFloat(max(40, windowH - 24))),
                action: .startResizeDivider("sidebar")
            ))
        }

        let softFrostedRowFill = mixColor(SIMD4<Float>(1, 1, 1, 0.095), SIMD4<Float>(1, 1, 1, 0.58), pal.light)

        // Sessions header row with quiet borderless `+ New` button on the right
        ctx.drawLine(
            "Sessions",
            x: 16 + sideShift, y: headerBaseY,
            role: .medium, sizePt: 11.5,
            color: pal.textMuted, opacity: splitChromeAlpha * 0.88, clipPx: sideClip
        )

        let newBtnW: Float = 54
        let newBtnH: Float = 24
        let newBtnX = sW - newBtnW - 10 + sideShift
        let newBtnY: Float = headerBaseY - 5
        if splitChromeAlpha > 0.25 {
            let newPillRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: "+ New",
                x: newBtnX,
                y: newBtnY,
                w: newBtnW,
                h: newBtnH,
                tone: .neutral,
                clipPx: sideClip
            )
            if splitChromeAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: newPillRect, action: .promptNewSession))
            }
        }

        var rowY: Float = firstRowY
        let maxSessionsH = state.spaceArtifacts.isEmpty ? (windowH - 20) : min(windowH - 180, windowH * 0.62)
        for session in state.sessions.prefix(8) {
            if rowY + 44 > maxSessionsH { break }
            let isActive = session.id == state.activeSession?.id
            let rowRectPt = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(rowY), width: CGFloat(sW - 20), height: 44)

            if isActive {
                ctx.addSolidRect(
                    x: Float(rowRectPt.minX), y: Float(rowRectPt.minY),
                    w: Float(rowRectPt.width), h: Float(rowRectPt.height),
                    radius: 10, fill: softFrostedRowFill, border: .zero, borderWidth: 0,
                    opacity: splitChromeAlpha
                )
            }

            let sDot: SIMD4<Float>
            if session.status == "waiting" || session.pendingCount > 0 {
                sDot = pal.warnAmber
            } else if session.status == "working" {
                sDot = pal.accentBlue
            } else {
                sDot = pal.textMuted
            }
            ctx.addSolidRect(
                x: 20 + sideShift, y: rowY + 12, w: 6.5, h: 6.5,
                radius: 3.25, fill: sDot, opacity: splitChromeAlpha
            )

            let titleStr = atlas.truncateSingleLine(
                text: session.title, role: isActive ? .semibold : .medium, sizePt: 12.5,
                maxWidthPt: CGFloat(max(40, sW - 46))
            )
            ctx.drawLine(
                titleStr,
                x: 33 + sideShift, y: rowY + 7,
                role: isActive ? .semibold : .medium, sizePt: 12.5,
                color: isActive ? pal.textPrimary : pal.textSecondary,
                opacity: splitChromeAlpha, clipPx: sideClip
            )

            let subStr = "\(session.projectName) · \(session.backendBadge)"
            ctx.drawLine(
                atlas.truncateSingleLine(text: subStr, role: .regular, sizePt: 10.5, maxWidthPt: CGFloat(max(40, sW - 46))),
                x: 33 + sideShift, y: rowY + 24,
                role: .regular, sizePt: 10.5,
                color: pal.textMuted, opacity: splitChromeAlpha, clipPx: sideClip
            )

            if splitChromeAlpha > 0.5 {
                ctx.hitRegions.append(HitRegion(rectPt: rowRectPt, action: .selectSession(session.id)))
            }
            rowY += 48
        }

        // Artifacts section
        if !state.spaceArtifacts.isEmpty && rowY + 60 < windowH {
            rowY += 10
            ctx.drawLine(
                "Artifacts",
                x: 16 + sideShift, y: rowY,
                role: .medium, sizePt: 11.5,
                color: pal.textMuted, opacity: splitChromeAlpha * 0.88, clipPx: sideClip
            )
            rowY += 20
            for art in state.spaceArtifacts.prefix(6) {
                if rowY + 32 > windowH - 14 { break }
                let isSel = art.id == state.selectedArtifact?.id
                let aRect = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(rowY), width: CGFloat(sW - 20), height: 30)
                if isSel {
                    ctx.addSolidRect(
                        x: Float(aRect.minX), y: Float(aRect.minY),
                        w: Float(aRect.width), h: Float(aRect.height),
                        radius: 8, fill: softFrostedRowFill, border: .zero, borderWidth: 0,
                        opacity: splitChromeAlpha
                    )
                }
                let icon = art.kind == "visual" || art.kind == "preview" ? "◈" : (art.kind == "surface" ? "▤" : "≡")
                ctx.drawLine(
                    icon, x: 19 + sideShift, y: rowY + 7,
                    role: .medium, sizePt: 11.5, color: pal.textMuted, opacity: splitChromeAlpha, clipPx: sideClip
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(text: art.title, role: isSel ? .semibold : .regular, sizePt: 12, maxWidthPt: CGFloat(max(40, sW - 48))),
                    x: 34 + sideShift, y: rowY + 7,
                    role: isSel ? .semibold : .regular, sizePt: 12,
                    color: isSel ? pal.textPrimary : pal.textSecondary,
                    opacity: splitChromeAlpha, clipPx: sideClip
                )
                if splitChromeAlpha > 0.5 {
                    ctx.hitRegions.append(HitRegion(rectPt: aRect, action: .selectArtifact(art.id)))
                }
                rowY += 33
            }
        }
    }
}
