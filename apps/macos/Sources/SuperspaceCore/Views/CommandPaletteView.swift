import Foundation
import CoreGraphics
import simd

/// Stateless Liquid Glass `⌘K` Command Palette view (`.skyTop`).
public enum CommandPaletteView {
    /// Renders the centered Liquid Glass `⌘K` Command Palette and returns its bounds rect in points.
    public static func renderPalette(
        ctx: RenderContext,
        palette: CommandPaletteController,
        state: WorkspaceState,
        windowW: Float,
        windowH: Float
    ) -> CGRect {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        ctx.activeLayer = .skyTop

        if palette.results.isEmpty && palette.query.isEmpty {
            palette.updateQuery("", state: state)
        }

        let scrimCol = mixColor(
            SIMD4<Float>(0.02, 0.02, 0.024, 0.38),
            SIMD4<Float>(0.05, 0.05, 0.06, 0.14),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)

        let isCompactPhone = windowW < 680
        let palW: Float = isCompactPhone ? max(280, min(560, windowW - 24)) : min(560, max(320, windowW - 80))
        let palX: Float = (windowW - palW) * 0.5
        let palY: Float = isCompactPhone ? max(56, state.safeArea.top + 14) : 92
        let isActionPanel = palette.isInActionPanel
        let breadcrumbH: Float = isActionPanel ? 36 : 0
        let searchBarH: Float = 48
        let rowH: Float = isCompactPhone ? 46 : 42

        let items = isActionPanel
            ? Array(palette.filteredSubActions.prefix(10))
            : Array(palette.results.prefix(10))
        let activeSelectedIndex = isActionPanel ? palette.subActionSelectedIndex : palette.selectedIndex
        let activeQuery = isActionPanel ? palette.subActionQuery : palette.query

        let bottomReserve = isCompactPhone ? max(state.safeArea.bottom, state.keyboardHeightPt) + 16 : 36
        let maxListH = max(rowH + 16, windowH - palY - breadcrumbH - searchBarH - bottomReserve)
        let rawListH: Float = items.isEmpty ? 52 : Float(items.count) * rowH + 16
        let listH = min(rawListH, maxListH)
        let palH = breadcrumbH + searchBarH + listH
        let palClip = SIMD4<Float>(palX * scale, palY * scale, palW * scale, palH * scale)

        let boundsRect = CGRect(x: CGFloat(palX), y: CGFloat(palY), width: CGFloat(palW), height: CGFloat(palH))

        ctx.addShadowRect(
            x: palX, y: palY, w: palW, h: palH,
            radius: 20, spread: 40,
            opacity: mixFloat(0.42, 0.18, pal.light),
            offsetY: 16,
            hollow: true
        )
        ctx.addSkyGlassRect(
            x: palX, y: palY, w: palW, h: palH, radius: 20,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )

        // Stage-2 Contextual Action Panel calm breadcrumb header (`← <parentItem.title>`)
        let searchBarTopY = palY + breadcrumbH
        if let sub = palette.subActionContext {
            let catLabel = sub.parentItem.category
            let catW = Float(atlas.measureWidth(text: catLabel, role: .medium, sizePt: 10.5))
            let catX = palX + palW - 18 - catW
            ctx.drawLine(
                catLabel,
                x: catX, y: palY + 12,
                role: .medium, sizePt: 10.5,
                color: pal.skyTextMuted, opacity: 0.72,
                clipPx: palClip
            )

            let backMaxW = CGFloat(max(80, catX - (palX + 16) - 12))
            let backText = atlas.truncateSingleLine(
                text: "← \(sub.parentItem.title)",
                role: .semibold, sizePt: 12.2,
                maxWidthPt: backMaxW
            )
            let backTextW = Float(atlas.measureWidth(text: backText, role: .semibold, sizePt: 12.2))
            let backPillW = min(Float(backMaxW) + 14, backTextW + 16)
            let backPillRect = CGRect(x: CGFloat(palX + 12), y: CGFloat(palY + 7), width: CGFloat(backPillW), height: 22)
            let backFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.065),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.055),
                pal.light
            )
            ctx.addSolidRect(
                x: Float(backPillRect.minX), y: Float(backPillRect.minY),
                w: Float(backPillRect.width), h: Float(backPillRect.height),
                radius: 8, fill: backFill, border: .zero, borderWidth: 0,
                opacity: 1.0, clipPx: palClip
            )
            ctx.drawLine(
                backText,
                x: Float(backPillRect.minX) + 8, y: palY + 11,
                role: .semibold, sizePt: 12.2,
                color: pal.skyTextPrimary, opacity: 0.94,
                clipPx: palClip
            )
            ctx.hitRegions.append(HitRegion(
                rectPt: backPillRect,
                action: .exitPaletteActionPanel,
                accessibilityLabel: "Back to root results from \(sub.parentItem.title)",
                controlKey: "palette:back",
                region: .modal
            ))

            ctx.addSolidRect(
                x: palX + 16, y: searchBarTopY, w: palW - 32, h: 0.5,
                radius: 0, fill: pal.hairlineColor, opacity: 0.72, clipPx: palClip
            )
        }

        // Clean search bar (real TextEditorState with cursor movement, selection, horizontal scroll & IME)
        let queryX = palX + 20
        let queryW = max(80, palW - 40)
        let queryBarRect = CGRect(x: CGFloat(palX + 12), y: CGFloat(searchBarTopY + 6), width: CGFloat(palW - 24), height: CGFloat(searchBarH - 12))
        let queryTextRect = CGRect(x: CGFloat(queryX), y: CGFloat(searchBarTopY + 12), width: CGFloat(queryW), height: CGFloat(searchBarH - 24))
        let activeEditor = isActionPanel ? palette.subActionQueryEditor : palette.queryEditor
        let placeholder: String
        if isActionPanel {
            placeholder = "Filter actions…"
        } else if palette.isFileMode {
            placeholder = "Open file in workspace…"
        } else {
            placeholder = "Search sessions, work, surfaces, commands…"
        }
        let fieldId: SecondaryTextFieldID = isActionPanel ? .commandPaletteSubAction : .commandPaletteQuery
        let isQueryFocused: Bool = {
            if let kb = state.keyboardFocusTarget {
                return kb == .secondaryTextField(fieldId)
            }
            return true
        }()
        let queryRender = TextEditorRenderer.renderSingleLine(
            ctx: ctx,
            editor: activeEditor,
            textRectPt: queryTextRect,
            placeholder: placeholder,
            placeholderColor: pal.skyTextMuted,
            placeholderOpacity: 0.68,
            textColor: pal.skyTextPrimary,
            textOpacity: 1.0,
            focused: isQueryFocused,
            caretBlinkVisible: state.caretBlinkVisible,
            role: .regular,
            fontSizePt: 14.5,
            outerClipPx: palClip
        )
        ctx.secondaryTextFields.append(RenderedSecondaryTextField(
            id: fieldId,
            kind: .search,
            title: isActionPanel ? "Filter Actions" : (palette.isFileMode ? "Open File" : "Command Palette Search"),
            placeholder: placeholder,
            frameRectPt: queryBarRect,
            textRectPt: queryTextRect,
            caretRectPt: queryRender.caretRectPt,
            role: .regular,
            fontSizePt: 14.5,
            lineHeightPt: 19.0,
            isMultiline: false,
            scrollX: queryRender.clampedScrollX,
            scrollY: 0
        ))

        ctx.addSolidRect(
            x: palX + 16, y: searchBarTopY + searchBarH, w: palW - 32, h: 0.75,
            radius: 0, fill: pal.hairlineColor, opacity: 1.0, clipPx: palClip
        )

        let listTop = searchBarTopY + searchBarH + 8
        let listBottom = palY + palH - 8
        let selectedRowFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.10),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.075),
            pal.light
        )
        let microTagFill = mixColor(
            SIMD4<Float>(1, 1, 1, 0.060),
            SIMD4<Float>(0.07, 0.07, 0.08, 0.052),
            pal.light
        )

        if items.isEmpty {
            let emptyMsg: String
            if isActionPanel {
                emptyMsg = "No matching actions"
            } else if palette.isFileMode {
                emptyMsg = activeQuery.isEmpty ? "No files indexed in workspace yet" : "No matching files"
            } else {
                emptyMsg = "No matching sessions, surfaces, or commands"
            }
            ctx.drawLine(
                emptyMsg,
                x: palX + 20, y: listTop + 12,
                role: .regular, sizePt: 12.5,
                color: pal.skyTextMuted, opacity: 0.78,
                clipPx: palClip
            )
            ctx.addAXStaticText(
                id: "palette-empty",
                region: .modal,
                text: emptyMsg,
                rectPt: CGRect(x: CGFloat(palX + 20), y: CGFloat(listTop + 10), width: CGFloat(palW - 40), height: 22)
            )
        } else {
            let maxVisibleRows = max(1, Int(floor((listBottom - listTop + 2) / rowH)))
            let scrollStart: Int = {
                if items.count <= maxVisibleRows { return 0 }
                let clampedSel = max(0, min(items.count - 1, activeSelectedIndex))
                let half = maxVisibleRows / 2
                let candidate = clampedSel - half
                return max(0, min(items.count - maxVisibleRows, candidate))
            }()
            let scrollEnd = min(items.count, scrollStart + maxVisibleRows)
            for idx in scrollStart..<scrollEnd {
                let item = items[idx]
                let ry = listTop + Float(idx - scrollStart) * rowH
                if ry + rowH > listBottom + 2 { break }

                let isSelected = (idx == activeSelectedIndex)
                let rowRect = CGRect(x: CGFloat(palX + 8), y: CGFloat(ry), width: CGFloat(palW - 16), height: CGFloat(rowH - 2))

                if isSelected {
                    ctx.addSolidRect(
                        x: Float(rowRect.minX), y: Float(rowRect.minY),
                        w: Float(rowRect.width), h: Float(rowRect.height),
                        radius: 10, fill: selectedRowFill, border: .zero, borderWidth: 0,
                        opacity: 1.0, clipPx: palClip
                    )
                }

                var rightEdge = palX + palW - 18
                let glassSec = GlyphVibrancy.resolvedGlassSecondary(
                    lightMode: pal.light,
                    contrastFactor: pal.contrastFactor,
                    fallbackColor: pal.skyTextMuted,
                    reduceTransparency: state.reduceTransparencyEnabled
                )

                // Subtle right-aligned quiet `›` chevron indicator for root items that support Stage-2 actions (zero keycap badges!)
                if !isActionPanel && palette.supportsActionPanel(for: item) {
                    let chev = "›"
                    let chevW = Float(atlas.measureWidth(text: chev, role: .medium, sizePt: 13.5))
                    let chevX = rightEdge - chevW
                    ctx.drawLine(
                        chev,
                        x: chevX, y: ry + 11.5,
                        role: .medium, sizePt: 13.5,
                        color: glassSec.color, opacity: isSelected ? 0.96 : 0.62, clipPx: palClip,
                        vibrancy: glassSec.vibrancy
                    )
                    rightEdge = chevX - 8
                }

                if !isActionPanel {
                    let catW = Float(atlas.measureWidth(text: item.category, role: .medium, sizePt: 9.8)) + 12
                    let catX = rightEdge - catW
                    ctx.addSolidRect(
                        x: catX, y: ry + 11, w: catW, h: 18, radius: 9,
                        fill: microTagFill, border: .zero, borderWidth: 0,
                        opacity: 1.0, clipPx: palClip
                    )
                    ctx.drawLine(
                        item.category,
                        x: catX + 6, y: ry + 13.5,
                        role: .medium, sizePt: 9.8,
                        color: glassSec.color, opacity: 0.92, clipPx: palClip,
                        vibrancy: glassSec.vibrancy
                    )
                    rightEdge = catX - 10
                }

                let textAvailW = CGFloat(max(80, rightEdge - (palX + 20)))
                let titleStr = atlas.truncateSingleLine(
                    text: item.title,
                    role: isSelected ? .semibold : .medium,
                    sizePt: 13.0,
                    maxWidthPt: textAvailW
                )
                ctx.drawLine(
                    titleStr,
                    x: palX + 20, y: ry + 5.5,
                    role: isSelected ? .semibold : .medium, sizePt: 13.0,
                    color: pal.skyTextPrimary, opacity: isSelected ? 1.0 : 0.94,
                    clipPx: palClip
                )
                let subStr = atlas.truncateSingleLine(
                    text: item.subtitle,
                    role: .regular,
                    sizePt: 10.8,
                    maxWidthPt: textAvailW
                )
                ctx.drawLine(
                    subStr,
                    x: palX + 20, y: ry + 22.5,
                    role: .regular, sizePt: 10.8,
                    color: pal.skyTextMuted, opacity: isSelected ? 0.90 : 0.74,
                    clipPx: palClip
                )

                ctx.hitRegions.append(HitRegion(
                    rectPt: rowRect,
                    action: .executePaletteItem(item.action),
                    accessibilityLabel: item.title,
                    region: .modal
                ))
            }
        }

        return boundsRect
    }
}
