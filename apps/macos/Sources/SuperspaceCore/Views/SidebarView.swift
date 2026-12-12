import Foundation
import CoreGraphics
import simd

/// Ordered session row in the Lineage Sidebar, pinning `Needs you` threads first and nesting
/// direct child workers / blind reviews beneath their parent session with whisper thread hairlines.
public struct SidebarSessionRow: Equatable, Sendable {
    public let session: SessionItem
    public let depth: Int // 0 = root, 1 = child / blind review
    public let runningChildCount: Int
    public let isReview: Bool
    public let isLastChild: Bool
    public let needsAttention: Bool

    public init(
        session: SessionItem,
        depth: Int,
        runningChildCount: Int,
        isReview: Bool,
        isLastChild: Bool,
        needsAttention: Bool
    ) {
        self.session = session
        self.depth = depth
        self.runningChildCount = runningChildCount
        self.isReview = isReview
        self.isLastChild = isLastChild
        self.needsAttention = needsAttention
    }
}

/// Stateless frameless open-canvas Lineage Sidebar view (`Sessions`, `+ New`, and `Artifacts`).
public enum SidebarView {
    /// Builds deterministic lineage-ordered session rows:
    /// - Recursively traverses grandchildren and deeper worker trees (with cycle protection)
    /// - Aggregates `needsAttention` and `runningChildCount` upward across the entire subtree
    /// - Pins root sessions that need attention (or have any descendant needing attention) at the top
    public static func orderedLineageRows(from sessions: [SessionItem]) -> [SidebarSessionRow] {
        guard !sessions.isEmpty else { return [] }
        let byId = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var childrenByParent: [String: [SessionItem]] = [:]
        var roots: [SessionItem] = []

        for s in sessions {
            if let pid = s.parentOrReviewId, pid != s.id, byId[pid] != nil {
                childrenByParent[pid, default: []].append(s)
            } else {
                roots.append(s)
            }
        }

        // Guard against any cyclic parent references by promoting unvisited cycle nodes to roots.
        var reachable = Set<String>()
        func markReachable(_ id: String) {
            guard reachable.insert(id).inserted else { return }
            for child in childrenByParent[id] ?? [] {
                markReachable(child.id)
            }
        }
        for r in roots { markReachable(r.id) }
        for s in sessions where !reachable.contains(s.id) {
            roots.append(s)
            markReachable(s.id)
        }

        func subtreeStats(_ id: String, seen: inout Set<String>) -> (anyAttention: Bool, runningDescendants: Int) {
            guard seen.insert(id).inserted else { return (false, 0) }
            let node = byId[id]
            var anyAttn = node?.needsAttention ?? false
            var running = 0
            for child in childrenByParent[id] ?? [] {
                if child.status == "working" { running += 1 }
                let sub = subtreeStats(child.id, seen: &seen)
                if sub.anyAttention { anyAttn = true }
                running += sub.runningDescendants
            }
            return (anyAttn, running)
        }

        var urgentRoots: [(SessionItem, Int)] = []
        var normalRoots: [(SessionItem, Int)] = []
        for root in roots {
            var seen = Set<String>()
            let stats = subtreeStats(root.id, seen: &seen)
            if stats.anyAttention {
                urgentRoots.append((root, stats.runningDescendants))
            } else {
                normalRoots.append((root, stats.runningDescendants))
            }
        }

        var rows: [SidebarSessionRow] = []
        rows.reserveCapacity(sessions.count)
        var emitted = Set<String>()

        func appendDescendants(of parentId: String, depth: Int) {
            let kids = childrenByParent[parentId] ?? []
            for (idx, child) in kids.enumerated() {
                guard emitted.insert(child.id).inserted else { continue }
                var seen = Set<String>()
                let childStats = subtreeStats(child.id, seen: &seen)
                rows.append(SidebarSessionRow(
                    session: child,
                    depth: depth,
                    runningChildCount: childStats.runningDescendants,
                    isReview: child.reviewOf != nil,
                    isLastChild: idx == kids.count - 1 && (childrenByParent[child.id]?.isEmpty != false),
                    needsAttention: child.needsAttention
                ))
                appendDescendants(of: child.id, depth: depth + 1)
            }
        }

        for (root, runningCount) in urgentRoots + normalRoots {
            guard emitted.insert(root.id).inserted else { continue }
            rows.append(SidebarSessionRow(
                session: root,
                depth: 0,
                runningChildCount: runningCount,
                isReview: root.reviewOf != nil,
                isLastChild: false,
                needsAttention: root.needsAttention
            ))
            appendDescendants(of: root.id, depth: 1)
        }
        return rows
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        sidebarRect: CGRect,
        windowH: Float,
        topInset: Float = 0,
        expClamped: Float,
        splitChromeAlpha: Float
    ) -> Double {
        guard splitChromeAlpha > 0.01 else { return state.sidebarMaxScrollY }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let sW = Float(sidebarRect.width)
        let sideShift = -56.0 * expClamped
        let sideClip = SIMD4<Float>(0, 0, sW * scale, windowH * scale)

        ctx.activeLayer = .base

        // In borderless OS Space there are no top-left traffic lights, so align cleanly right below the notch (`14 + topInset`)
        let headerBaseY: Float = (state.presentationMode == .osPlane) ? (14 + topInset) : (46 + topInset)
        let listTopY: Float = headerBaseY + 26

        let lineageRows = orderedLineageRows(from: state.sessions)
        let hasArtifacts = !state.spaceArtifacts.isEmpty
        let artifactSectionH: Float = hasArtifacts ? min(228, Float(min(6, state.spaceArtifacts.count)) * 33 + 38) : 0
        let sessionsBottomY: Float = hasArtifacts
            ? max(listTopY + 96, windowH - artifactSectionH - 12)
            : (windowH - 16)
        let sessionsViewportH = max(48, sessionsBottomY - listTopY)

        // Compute total scrollable height across ALL lineage rows (zero flat 8-row cap!)
        let rootRowH: Float = 44
        let rootRowStep: Float = 48
        let childRowH: Float = 38
        let childRowStep: Float = 40
        var totalSessionsH: Float = 0
        for row in lineageRows {
            totalSessionsH += (row.depth > 0 ? childRowStep : rootRowStep)
        }
        let maxScrollY = Double(max(0, totalSessionsH - sessionsViewportH + 6))
        let scrollY = Float(max(0, min(maxScrollY, state.sidebarScrollY)))

        // ContentBlurLayer hugging ONLY the actual drawn Sidebar content (empty bottom stays 100% sharp Contours!)
        let visibleSessionsBottom = min(sessionsBottomY, listTopY + totalSessionsH)
        var contentBottomY = lineageRows.isEmpty ? (headerBaseY + 22) : visibleSessionsBottom
        if hasArtifacts && sessionsBottomY + 48 < windowH {
            contentBottomY = max(contentBottomY, min(windowH - 10, sessionsBottomY + artifactSectionH))
        }
        let blurTopY = max(4, headerBaseY - 8)
        ctx.addContentBlur(
            x: 6 + sideShift, y: blurTopY, w: max(48, sW - 12), h: max(48, (contentBottomY + 6) - blurTopY),
            radius: 16, falloff: 30, opacity: splitChromeAlpha
        )

        let softFrostedRowFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.07, 0.07, 0.08, 0.065), pal.light)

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

        // Scrollable, cleanly clipped lineage session list
        let listClipPx = SIMD4<Float>(0, listTopY * scale, sW * scale, sessionsViewportH * scale)
        var cursorY: Float = listTopY - scrollY

        for row in lineageRows {
            let session = row.session
            let isChild = row.depth > 0
            let rowH = isChild ? childRowH : rootRowH
            let rowStep = isChild ? childRowStep : rootRowStep

            if cursorY + rowH >= listTopY - 8 && cursorY <= sessionsBottomY + 8 {
                let isActive = session.id == state.activeSession?.id
                let visualDepth = min(row.depth, 2)
                let leftInset: Float = isChild ? (10 + Float(visualDepth) * 11) : 10
                let rowRectPt = CGRect(
                    x: CGFloat(leftInset + sideShift),
                    y: CGFloat(cursorY),
                    width: CGFloat(max(40, sW - leftInset - 10)),
                    height: CGFloat(rowH)
                )

                // Whisper 1pt vertical lineage thread hairline for nested child/grandchild sessions (zero boxes)
                if isChild {
                    let railX = (10 + Float(visualDepth) * 11 - 6) + sideShift
                    let railH: Float = row.isLastChild ? (rowH * 0.55) : rowStep
                    ctx.addSolidRect(
                        x: railX, y: cursorY - 2, w: 1.0, h: railH,
                        radius: 0.5, fill: pal.hairlineColor,
                        opacity: splitChromeAlpha * 0.85, clipPx: listClipPx
                    )
                }

                if isActive {
                    ctx.addSolidRect(
                        x: Float(rowRectPt.minX), y: Float(rowRectPt.minY),
                        w: Float(rowRectPt.width), h: Float(rowRectPt.height),
                        radius: isChild ? 8 : 10, fill: softFrostedRowFill, border: .zero, borderWidth: 0,
                        opacity: splitChromeAlpha, clipPx: listClipPx
                    )
                }

                let sDot: SIMD4<Float>
                if row.needsAttention {
                    sDot = pal.warnAmber // Semantic amber strictly for Needs You / pending approval
                } else if session.status == "working" {
                    sDot = pal.accentBlue
                } else {
                    sDot = pal.textMuted
                }
                let dotX = (leftInset + (isChild ? 6 : 10)) + sideShift
                let dotSize: Float = isChild ? 5.5 : 6.5
                ctx.addSolidRect(
                    x: dotX, y: cursorY + (isChild ? 10.5 : 12), w: dotSize, h: dotSize,
                    radius: dotSize * 0.5, fill: sDot, opacity: splitChromeAlpha, clipPx: listClipPx
                )

                let textX = (dotX + dotSize + 5.5)
                let textMaxW = CGFloat(max(40, (sW + sideShift) - textX - 12))
                let titleSize: CGFloat = isChild ? 11.8 : 12.5
                let titleStr = atlas.truncateSingleLine(
                    text: session.title, role: isActive ? .semibold : .medium, sizePt: titleSize,
                    maxWidthPt: textMaxW
                )
                ctx.drawLine(
                    titleStr,
                    x: textX, y: cursorY + (isChild ? 5.5 : 7),
                    role: isActive ? .semibold : .medium, sizePt: titleSize,
                    color: isActive ? pal.textPrimary : pal.textSecondary,
                    opacity: splitChromeAlpha, clipPx: listClipPx
                )

                let subStr: String
                if row.isReview {
                    subStr = "Blind review · \(session.backendBadge)"
                } else if row.runningChildCount > 0 {
                    subStr = "\(session.backendBadge) · \(row.runningChildCount) running"
                } else if isChild {
                    subStr = session.status == "working" ? "\(session.backendBadge) · working" : session.backendBadge
                } else {
                    subStr = "\(session.projectName) · \(session.backendBadge)"
                }
                ctx.drawLine(
                    atlas.truncateSingleLine(text: subStr, role: .regular, sizePt: 10.2, maxWidthPt: textMaxW),
                    x: textX, y: cursorY + (isChild ? 21 : 24),
                    role: .regular, sizePt: 10.2,
                    color: pal.textMuted, opacity: splitChromeAlpha * 0.94, clipPx: listClipPx
                )

                if splitChromeAlpha > 0.5 && cursorY + rowH > listTopY && cursorY < sessionsBottomY {
                    let clippedTop = max(CGFloat(listTopY), rowRectPt.minY)
                    let clippedBottom = min(CGFloat(sessionsBottomY), rowRectPt.maxY)
                    if clippedBottom > clippedTop + 4 {
                        ctx.hitRegions.append(HitRegion(
                            rectPt: CGRect(x: rowRectPt.minX, y: clippedTop, width: rowRectPt.width, height: clippedBottom - clippedTop),
                            action: .selectSession(session.id)
                        ))
                    }
                }
            }
            cursorY += rowStep
        }

        // Auto-fading macOS-style overlay scrollbar for scrollable Lineage Sidebar
        if maxScrollY > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.sidebarScrollActivityTime) * splitChromeAlpha
            let frac = Float(scrollY) / Float(max(1.0, maxScrollY))
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: sideShift,
                viewportY: listTopY,
                viewportW: sW,
                viewportH: sessionsViewportH,
                maxScroll: Float(maxScrollY),
                scrollFraction: frac,
                activityAlpha: sbAlpha,
                clipPx: listClipPx
            )
        }

        // Artifacts section pinned cleanly below the scrollable Sessions list
        if hasArtifacts && sessionsBottomY + 48 < windowH {
            var artY = sessionsBottomY + 8
            ctx.drawLine(
                "Artifacts",
                x: 16 + sideShift, y: artY,
                role: .medium, sizePt: 11.5,
                color: pal.textMuted, opacity: splitChromeAlpha * 0.88, clipPx: sideClip
            )
            artY += 20
            for art in state.spaceArtifacts.prefix(6) {
                if artY + 32 > windowH - 12 { break }
                let isSel = art.id == state.selectedArtifact?.id
                let aRect = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(artY), width: CGFloat(sW - 20), height: 30)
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
                    icon, x: 19 + sideShift, y: artY + 7,
                    role: .medium, sizePt: 11.5, color: pal.textMuted, opacity: splitChromeAlpha, clipPx: sideClip
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(text: art.title, role: isSel ? .semibold : .regular, sizePt: 12, maxWidthPt: CGFloat(max(40, sW - 48))),
                    x: 34 + sideShift, y: artY + 7,
                    role: isSel ? .semibold : .regular, sizePt: 12,
                    color: isSel ? pal.textPrimary : pal.textSecondary,
                    opacity: splitChromeAlpha, clipPx: sideClip
                )
                if splitChromeAlpha > 0.5 {
                    ctx.hitRegions.append(HitRegion(rectPt: aRect, action: .selectArtifact(art.id)))
                }
                artY += 33
            }
        }

        return maxScrollY
    }
}
