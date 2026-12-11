import Foundation
import CoreGraphics
import simd

/// Stateless frameless open-canvas Sidebar view (`SESSIONS`, `ARTIFACTS`, `+ New`, and Settings trigger).
public enum SidebarView {
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        sidebarRect: CGRect,
        windowH: Float,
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

        // ContentBlurLayer hugging ONLY the actual drawn Sidebar content (empty bottom stays 100% sharp Contours!)
        let maxSessionsHPreview = state.spaceArtifacts.isEmpty ? (windowH - 20) : min(windowH - 180, windowH * 0.62)
        var simSessionY: Float = 92
        var sessionCountDrawn = 0
        for _ in state.sessions.prefix(8) {
            if simSessionY + 44 > maxSessionsHPreview { break }
            simSessionY += 48
            sessionCountDrawn += 1
        }
        var contentBottomY = sessionCountDrawn > 0 ? (simSessionY - 4) : 88
        if !state.spaceArtifacts.isEmpty && simSessionY + 60 < windowH {
            let artTopY = simSessionY + 8
            var simArtY = artTopY + 18
            for _ in state.spaceArtifacts.prefix(6) {
                if simArtY + 32 > windowH - 14 { break }
                simArtY += 33
            }
            contentBottomY = max(contentBottomY, simArtY)
        }
        ctx.addContentBlur(
            x: 6 + sideShift, y: 32, w: max(48, sW - 12), h: max(48, (contentBottomY + 6) - 32),
            radius: 16, falloff: 30, opacity: splitChromeAlpha
        )

        // Invisible interactive resize splitter along the open Sidebar/Chat edge (visible only on hover/drag)
        let divX = sW + sideShift
        if state.activeResizeDivider == "sidebar" && splitChromeAlpha > 0.3 {
            let divCol = mixColor(SIMD4<Float>(1, 1, 1, 0.22), SIMD4<Float>(0.10, 0.20, 0.38, 0.22), pal.light)
            ctx.addSolidRect(
                x: divX, y: 12, w: 1.5, h: max(40, windowH - 24),
                radius: 0.75, fill: divCol, opacity: splitChromeAlpha
            )
        }
        if splitChromeAlpha > 0.5 {
            state.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(divX - 4), y: 12, width: 9, height: CGFloat(max(40, windowH - 24))),
                action: .startResizeDivider("sidebar")
            ))
        }

        let softFrostedRowFill = mixColor(SIMD4<Float>(1, 1, 1, 0.095), SIMD4<Float>(1, 1, 1, 0.58), pal.light)
        let quietChipFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(1, 1, 1, 0.52), pal.light)

        // Live status dot + `+ New` pill + compact Settings (`⌘,`) icon pill
        let dotCol: SIMD4<Float> = state.connected ? pal.goodGreen : pal.warnAmber
        ctx.addSolidRect(
            x: 16 + sideShift, y: 46, w: 6, h: 6,
            radius: 3, fill: dotCol, opacity: splitChromeAlpha
        )

        let gearW: Float = 22
        let gearRect = CGRect(x: CGFloat(sW - gearW - 10 + sideShift), y: 38, width: CGFloat(gearW), height: 22)
        ctx.addSolidRect(
            x: Float(gearRect.minX), y: Float(gearRect.minY),
            w: gearW, h: 22,
            radius: 11,
            fill: state.settingsOpen ? SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.22) : quietChipFill,
            border: state.settingsOpen ? pal.accentBlue : .zero,
            borderWidth: state.settingsOpen ? 0.75 : 0,
            opacity: splitChromeAlpha
        )
        ctx.drawLine(
            "⚙",
            x: Float(gearRect.minX) + 5.5, y: Float(gearRect.minY) + 3.5,
            role: .medium, sizePt: 11.5,
            color: state.settingsOpen ? pal.accentBlue : pal.textSecondary,
            opacity: splitChromeAlpha * 0.95, clipPx: sideClip
        )
        if splitChromeAlpha > 0.5 {
            state.hitRegions.append(HitRegion(rectPt: gearRect, action: .toggleSettings))
        }

        let newPillW: Float = 48
        let newPillRect = CGRect(x: CGFloat(Float(gearRect.minX) - newPillW - 5), y: 38, width: CGFloat(newPillW), height: 22)
        ctx.addSolidRect(
            x: Float(newPillRect.minX), y: Float(newPillRect.minY),
            w: newPillW, h: 22,
            radius: 11, fill: quietChipFill, border: .zero, borderWidth: 0,
            opacity: splitChromeAlpha
        )
        ctx.drawLine(
            "+ New",
            x: Float(newPillRect.minX) + 7.5, y: Float(newPillRect.minY) + 4.5,
            role: .medium, sizePt: 10.5,
            color: pal.textPrimary, opacity: splitChromeAlpha * 0.92, clipPx: sideClip
        )
        if splitChromeAlpha > 0.5 {
            state.hitRegions.append(HitRegion(rectPt: newPillRect, action: .promptNewSession))
        }

        let statusMaxW = CGFloat(max(32, Float(newPillRect.minX) - (28 + sideShift) - 6))
        ctx.drawLine(
            atlas.truncateSingleLine(text: state.statusLabel, role: .medium, sizePt: 10.5, maxWidthPt: statusMaxW),
            x: 28 + sideShift, y: 42,
            role: .medium, sizePt: 10.5,
            color: pal.textMuted, opacity: splitChromeAlpha, clipPx: sideClip
        )
        if splitChromeAlpha > 0.5 && state.needsPairing {
            state.hitRegions.append(HitRegion(
                rectPt: CGRect(x: CGFloat(12 + sideShift), y: 38, width: CGFloat(max(40, Float(newPillRect.minX) - (12 + sideShift) - 4)), height: 22),
                action: .promptPairing
            ))
        }

        // SESSIONS section
        ctx.drawLine(
            "SESSIONS",
            x: 16 + sideShift, y: 72,
            role: .semibold, sizePt: 10,
            color: pal.textMuted, opacity: splitChromeAlpha * 0.85, clipPx: sideClip
        )

        var rowY: Float = 92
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
                state.hitRegions.append(HitRegion(rectPt: rowRectPt, action: .selectSession(session.id)))
            }
            rowY += 48
        }

        // ARTIFACTS section
        if !state.spaceArtifacts.isEmpty && rowY + 60 < windowH {
            rowY += 10
            ctx.drawLine(
                "ARTIFACTS",
                x: 16 + sideShift, y: rowY,
                role: .semibold, sizePt: 10,
                color: pal.textMuted, opacity: splitChromeAlpha * 0.85, clipPx: sideClip
            )
            rowY += 18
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
                    state.hitRegions.append(HitRegion(rectPt: aRect, action: .selectArtifact(art.id)))
                }
                rowY += 33
            }
        }
    }
}
