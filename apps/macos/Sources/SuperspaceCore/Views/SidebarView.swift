import Foundation
import CoreGraphics
import simd

/// Ordered session row in the Lineage Sidebar, pinning `Needs you` threads first and nesting
/// direct child workers / blind reviews beneath their parent session with whisper thread hairlines.
public struct SidebarSessionRow: Equatable, Sendable {
    public let session: SessionItem
    public let depth: Int // 0 = root, 1 = child / blind review
    public let runningChildCount: Int
    public let totalChildCount: Int
    public let isCollapsed: Bool
    public let hasAttentionInSubtree: Bool
    public let isReview: Bool
    public let isLastChild: Bool
    public let needsAttention: Bool

    public init(
        session: SessionItem,
        depth: Int,
        runningChildCount: Int,
        totalChildCount: Int = 0,
        isCollapsed: Bool = false,
        hasAttentionInSubtree: Bool = false,
        isReview: Bool,
        isLastChild: Bool,
        needsAttention: Bool
    ) {
        self.session = session
        self.depth = depth
        self.runningChildCount = runningChildCount
        self.totalChildCount = totalChildCount
        self.isCollapsed = isCollapsed
        self.hasAttentionInSubtree = hasAttentionInSubtree
        self.isReview = isReview
        self.isLastChild = isLastChild
        self.needsAttention = needsAttention
    }
}

/// Stateless frameless open-canvas Lineage Sidebar view (`Sessions`, `+ New`, and `Artifacts`).
public enum SidebarView {
    /// Default collapsed visible cap for the Artifacts list before the `Show more` toggle expands all artifacts.
    public static let collapsedArtifactsLimit: Int = 6

    /// Extracts a concise 1-line active status whisper for a working child session (never empty/whitespace).
    public static func activeChildWhisper(for session: SessionItem) -> String? {
        guard session.status == "working" else { return nil }
        if let g = session.glance?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            return g
        }
        if let n = session.agentNote?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
            return n
        }
        return nil
    }

    private static let lineageCacheLock = NSLock()
    private static var cachedLineageSessions: [SessionItem] = []
    private static var cachedLineageCollapsed: Set<String> = []
    private static var cachedLineageRows: [SidebarSessionRow] = []

    private static func sameSessionStorage(_ a: [SessionItem], _ b: [SessionItem]) -> Bool {
        guard a.count == b.count else { return false }
        if a.isEmpty { return true }
        return a.withUnsafeBufferPointer { bufA in
            b.withUnsafeBufferPointer { bufB in
                bufA.baseAddress == bufB.baseAddress
            }
        }
    }

    /// Builds deterministic lineage-ordered session rows:
    /// - Recursively traverses grandchildren and deeper worker trees (with cycle protection)
    /// - Aggregates `needsAttention`, `runningChildCount`, and `totalChildCount` upward across the entire subtree
    /// - Supports collapsible root subtrees (`collapsedRootIds`), rolling up child attention to the collapsed root
    /// - Pins root sessions that need attention (or have any descendant needing attention) at the top
    public static func orderedLineageRows(
        from sessions: [SessionItem],
        collapsedRootIds: Set<String> = []
    ) -> [SidebarSessionRow] {
        guard !sessions.isEmpty else { return [] }

        lineageCacheLock.lock()
        if collapsedRootIds == cachedLineageCollapsed,
           sameSessionStorage(sessions, cachedLineageSessions) || sessions == cachedLineageSessions {
            let hit = cachedLineageRows
            lineageCacheLock.unlock()
            return hit
        }
        lineageCacheLock.unlock()

        var byId: [String: SessionItem] = [:]
        byId.reserveCapacity(sessions.count)
        for s in sessions { byId[s.id] = s }

        var childrenByParent: [String: [SessionItem]] = [:]
        var roots: [SessionItem] = []
        roots.reserveCapacity(sessions.count)

        for s in sessions {
            if let pid = s.parentOrReviewId, pid != s.id, byId[pid] != nil {
                childrenByParent[pid, default: []].append(s)
            } else {
                roots.append(s)
            }
        }

        // Build a single acyclic spanning forest first (promoting unvisited cycle nodes to roots)
        // so both subtree aggregates and emitted descendant rows follow the exact same cycle-free edges.
        var reachable = Set<String>()
        reachable.reserveCapacity(sessions.count)
        var forestChildrenByParent: [String: [SessionItem]] = [:]
        forestChildrenByParent.reserveCapacity(childrenByParent.count)

        func buildForest(from id: String) {
            var accepted: [SessionItem] = []
            for child in childrenByParent[id] ?? [] {
                guard reachable.insert(child.id).inserted else { continue }
                accepted.append(child)
                buildForest(from: child.id)
            }
            if !accepted.isEmpty {
                forestChildrenByParent[id] = accepted
            }
        }
        var acceptedRoots: [SessionItem] = []
        acceptedRoots.reserveCapacity(roots.count)
        for r in roots where reachable.insert(r.id).inserted {
            acceptedRoots.append(r)
            buildForest(from: r.id)
        }
        for s in sessions where reachable.insert(s.id).inserted {
            acceptedRoots.append(s)
            buildForest(from: s.id)
        }

        // Memoized O(N) subtree aggregation exclusively over the acyclic spanning forest.
        typealias SubtreeStat = (anyAttention: Bool, runningDescendants: Int, totalDescendants: Int)
        var statsMemo: [String: SubtreeStat] = [:]
        statsMemo.reserveCapacity(sessions.count)

        func subtreeStats(_ id: String) -> SubtreeStat {
            if let cached = statsMemo[id] { return cached }
            let node = byId[id]
            var anyAttn = node?.needsAttention ?? false
            var running = 0
            var total = 0
            for child in forestChildrenByParent[id] ?? [] {
                total += 1
                if child.status == "working" { running += 1 }
                let sub = subtreeStats(child.id)
                if sub.anyAttention { anyAttn = true }
                running += sub.runningDescendants
                total += sub.totalDescendants
            }
            let result: SubtreeStat = (anyAttn, running, total)
            statsMemo[id] = result
            return result
        }

        var urgentRoots: [(SessionItem, Int, Int, Bool)] = []
        var normalRoots: [(SessionItem, Int, Int, Bool)] = []
        normalRoots.reserveCapacity(acceptedRoots.count)
        for root in acceptedRoots {
            let stats = subtreeStats(root.id)
            if stats.anyAttention {
                urgentRoots.append((root, stats.runningDescendants, stats.totalDescendants, stats.anyAttention))
            } else {
                normalRoots.append((root, stats.runningDescendants, stats.totalDescendants, stats.anyAttention))
            }
        }

        var rows: [SidebarSessionRow] = []
        rows.reserveCapacity(sessions.count)

        func appendDescendants(of parentId: String, depth: Int) {
            let kids = forestChildrenByParent[parentId] ?? []
            for (idx, child) in kids.enumerated() {
                let childStats = subtreeStats(child.id)
                rows.append(SidebarSessionRow(
                    session: child,
                    depth: depth,
                    runningChildCount: childStats.runningDescendants,
                    totalChildCount: childStats.totalDescendants,
                    isCollapsed: false,
                    hasAttentionInSubtree: childStats.anyAttention,
                    isReview: child.reviewOf != nil,
                    isLastChild: idx == kids.count - 1 && (forestChildrenByParent[child.id]?.isEmpty != false),
                    needsAttention: child.needsAttention
                ))
                appendDescendants(of: child.id, depth: depth + 1)
            }
        }

        for (root, runningCount, totalCount, anyAttn) in urgentRoots + normalRoots {
            let isCollapsed = (totalCount > 0 && collapsedRootIds.contains(root.id))
            rows.append(SidebarSessionRow(
                session: root,
                depth: 0,
                runningChildCount: runningCount,
                totalChildCount: totalCount,
                isCollapsed: isCollapsed,
                hasAttentionInSubtree: anyAttn,
                isReview: root.reviewOf != nil,
                isLastChild: false,
                needsAttention: root.needsAttention || (isCollapsed && anyAttn)
            ))
            if !isCollapsed {
                appendDescendants(of: root.id, depth: 1)
            }
        }

        lineageCacheLock.lock()
        cachedLineageSessions = sessions
        cachedLineageCollapsed = collapsedRootIds
        cachedLineageRows = rows
        lineageCacheLock.unlock()

        return rows
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        sidebarRect: CGRect,
        windowH: Float,
        topInset: Float = 0,
        bottomInset: Float = 12,
        expClamped: Float,
        splitChromeAlpha: Float,
        isSlideOverDrawer: Bool = false
    ) -> Double {
        guard splitChromeAlpha > 0.01 else { return state.sidebarMaxScrollY }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale
        let sW = Float(sidebarRect.width)
        let originX = Float(sidebarRect.minX)
        let sideShift = originX + (isSlideOverDrawer ? 0.0 : (-56.0 * expClamped))
        let clipX = max(0, originX)
        let clipW = max(1, (originX + sW) - clipX)
        let sideClip = SIMD4<Float>(clipX * scale, 0, clipW * scale, windowH * scale)

        ctx.activeLayer = isSlideOverDrawer ? .skyTop : .base

        // In borderless OS Space or iOS slide-over drawer there are no macOS traffic lights, so align cleanly below safe top
        let headerBaseY: Float = (isSlideOverDrawer || state.presentationMode == .osPlane) ? (14 + topInset) : (46 + topInset)
        let listTopY: Float = headerBaseY + (isSlideOverDrawer ? 38 : 26)
        let footerReserveH: Float = isSlideOverDrawer ? (46 + bottomInset) : bottomInset

        let lineageRows = orderedLineageRows(from: state.sessions, collapsedRootIds: state.collapsedSidebarRootIds)
        let hasArtifacts = !state.spaceArtifacts.isEmpty
        let visibleArtifacts: [SpaceArtifact] = state.sidebarArtifactsExpanded
            ? state.spaceArtifacts
            : Array(state.spaceArtifacts.prefix(collapsedArtifactsLimit))
        let hiddenArtifactCount = max(0, state.spaceArtifacts.count - collapsedArtifactsLimit)

        let viewportBottomY: Float = windowH - footerReserveH
        let viewportH = max(48, viewportBottomY - listTopY)
        let sidebarViewportRect = CGRect(
            x: CGFloat(max(0, sideShift)),
            y: CGFloat(listTopY),
            width: CGFloat(max(40, sW)),
            height: CGFloat(viewportH)
        )

        func appendClippedHit(
            _ rect: CGRect,
            clipTo clipRect: CGRect,
            action: HitAction,
            label: String? = nil,
            semantics: ControlSemantics = .button
        ) {
            guard splitChromeAlpha > 0.5 else { return }
            let clipped = rect.intersection(clipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(
                rectPt: clipped,
                action: action,
                accessibilityLabel: label,
                region: .sidebar,
                semantics: semantics
            ))
        }

        // Compute exact scrollable height across ALL lineage rows + expandable Artifacts section (zero silent caps!)
        let rootRowH: Float = isSlideOverDrawer ? 48 : 44
        let rootRowStep: Float = isSlideOverDrawer ? 52 : 48
        let childRowH: Float = isSlideOverDrawer ? 42 : 38
        let childRowStep: Float = isSlideOverDrawer ? 45 : 40
        let childWhisperRowH: Float = 54
        let childWhisperRowStep: Float = 56

        func rowMetrics(for row: SidebarSessionRow) -> (height: Float, step: Float, whisper: String?) {
            if row.depth == 0 {
                return (rootRowH, rootRowStep, nil)
            }
            if let whisper = activeChildWhisper(for: row.session) {
                return (childWhisperRowH, childWhisperRowStep, whisper)
            }
            return (childRowH, childRowStep, nil)
        }

        var totalContentH: Float = 0
        for row in lineageRows {
            totalContentH += rowMetrics(for: row).step
        }
        if hasArtifacts {
            if !lineageRows.isEmpty { totalContentH += 14 }
            totalContentH += 22 // "Artifacts" header
            totalContentH += Float(visibleArtifacts.count) * 33
            if hiddenArtifactCount > 0 {
                totalContentH += 26 // Show more / Show less toggle
            }
        }
        let maxScrollY = Double(max(0, totalContentH - viewportH + 8))
        let scrollY = Float(max(0, min(maxScrollY, state.sidebarScrollY)))

        // Unified content-column mist region (desktop open-canvas only; slide-over drawer already sits on Liquid Glass)
        if !isSlideOverDrawer {
            let cloudTopY = headerBaseY - 10
            let cloudH = min(max(44, windowH - cloudTopY - 8), max(44, (listTopY - cloudTopY) + totalContentH + 12))
            ctx.addCloudRegion(
                x: 8 + sideShift, y: cloudTopY, w: max(48, sW - 16), h: cloudH,
                radius: 28, opacity: splitChromeAlpha
            )
        }

        let softFrostedRowFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.07, 0.07, 0.08, 0.065), pal.light)
        let childWhisperColor = mixColor(SIMD4<Float>(1, 1, 1, 0.62), SIMD4<Float>(0.10, 0.11, 0.14, 0.62), pal.light)

        // Sessions header row with quiet borderless `+ New` (and `Goal` in phone drawer) buttons on the right
        let newBtnW: Float = isSlideOverDrawer ? 60 : 54
        let newBtnH: Float = isSlideOverDrawer ? 30 : 24
        let newBtnX = sW - newBtnW - 12 + sideShift
        let newBtnY: Float = isSlideOverDrawer ? (headerBaseY - 4) : (headerBaseY - 5)
        ctx.drawLine(
            "Sessions",
            x: 16 + sideShift, y: isSlideOverDrawer ? (headerBaseY + 2) : headerBaseY,
            role: isSlideOverDrawer ? .semibold : .medium,
            sizePt: isSlideOverDrawer ? 15.0 : 11.5,
            color: isSlideOverDrawer ? pal.skyTextPrimary : WorkSurfaceView.quietReadableInk(pal: pal),
            opacity: splitChromeAlpha * (isSlideOverDrawer ? 0.96 : 0.96),
            clipPx: sideClip
        )
        let drawerClipRect = CGRect(x: CGFloat(clipX), y: 0, width: CGFloat(clipW), height: CGFloat(windowH))
        if splitChromeAlpha > 0.25 {
            let newPillRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: "+ New",
                x: newBtnX,
                y: newBtnY,
                w: newBtnW,
                h: newBtnH,
                tone: .neutral,
                opacity: splitChromeAlpha,
                fontSizePt: isSlideOverDrawer ? 12.0 : 11.5,
                clipPx: sideClip
            )
            appendClippedHit(
                isSlideOverDrawer ? newPillRect.insetBy(dx: -2, dy: -7) : newPillRect,
                clipTo: drawerClipRect,
                action: .promptNewSession,
                label: "New Session"
            )
            if isSlideOverDrawer {
                let goalBtnW: Float = 54
                let goalBtnX = newBtnX - goalBtnW - 6
                let goalPillRect = UIPrimitives.drawQuietButton(
                    ctx: ctx,
                    label: "Goal",
                    x: goalBtnX,
                    y: newBtnY,
                    w: goalBtnW,
                    h: newBtnH,
                    tone: .neutral,
                    opacity: splitChromeAlpha,
                    fontSizePt: 12.0,
                    clipPx: sideClip
                )
                appendClippedHit(
                    goalPillRect.insetBy(dx: -2, dy: -7),
                    clipTo: drawerClipRect,
                    action: .executePaletteItem(.openGoalLauncher),
                    label: "Start Goal"
                )
            }
        }

        // Scrollable, cleanly clipped lineage session list + Artifacts
        let listClipPx = SIMD4<Float>(clipX * scale, listTopY * scale, clipW * scale, viewportH * scale)
        var cursorY: Float = listTopY - scrollY

        for row in lineageRows {
            let session = row.session
            let isChild = row.depth > 0
            let metrics = rowMetrics(for: row)
            let rowH = metrics.height
            let rowStep = metrics.step
            let hasToggleChevron = (!isChild && row.totalChildCount > 0)

            if cursorY + rowH >= listTopY - 8 && cursorY <= viewportBottomY + 8 {
                let isActive = session.id == state.activeSession?.id
                let visualDepth = min(row.depth, 2)
                let leftInset: Float = isChild ? (10 + Float(visualDepth) * 11) : 10
                let rowRectPt = CGRect(
                    x: CGFloat(leftInset + sideShift),
                    y: CGFloat(cursorY),
                    width: CGFloat(max(40, sW - leftInset - 10)),
                    height: CGFloat(rowH)
                )

                // Pre-measure visible row text so its snug ContentBlurLayer hugs the actual text silhouette
                // before any fills, dots, or glyphs are drawn on top.
                let dotX = (leftInset + (isChild ? 6 : (hasToggleChevron ? 20 : 10))) + sideShift
                let dotSize: Float = isChild ? 5.5 : 6.5
                let textX = (dotX + dotSize + 5.5)
                let textMaxW = CGFloat(max(40, (sW + sideShift) - textX - 12))
                let titleSize: CGFloat = isChild ? 11.8 : 12.5
                let titleRole: FontRole = isActive ? .semibold : .medium
                let titleStr = atlas.truncateSingleLine(
                    text: session.title, role: titleRole, sizePt: titleSize,
                    maxWidthPt: textMaxW
                )
                let truncWhisper = metrics.whisper.map {
                    atlas.truncateSingleLine(text: $0, role: .regular, sizePt: 10.2, maxWidthPt: textMaxW)
                }
                let showMainProf = state.startOptions.profiles.count > 1
                let badgeWithProf = session.backendBadgeWithProfile(showMainProfile: showMainProf)
                let subStr: String
                if row.isCollapsed {
                    let countText = "\(row.totalChildCount) \(row.totalChildCount == 1 ? "worker" : "workers")"
                    if row.runningChildCount > 0 {
                        subStr = "\(countText) · \(row.runningChildCount) running"
                    } else {
                        subStr = "\(session.projectName) · \(countText)"
                    }
                } else if row.isReview {
                    subStr = "Blind review · \(badgeWithProf)"
                } else if row.runningChildCount > 0 {
                    subStr = "\(badgeWithProf) · \(row.runningChildCount) running"
                } else if isChild {
                    subStr = session.status == "working" ? "\(badgeWithProf) · working" : badgeWithProf
                } else {
                    subStr = "\(session.projectName) · \(badgeWithProf)"
                }
                let truncSubStr = atlas.truncateSingleLine(text: subStr, role: .regular, sizePt: 10.2, maxWidthPt: textMaxW)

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

                // Subtle collapsible chevron (`▾` / `▸`) for root sessions with child workers
                var chevronHitMaxX: CGFloat = rowRectPt.minX
                if hasToggleChevron {
                    let chevGlyph = row.isCollapsed ? "▸" : "▾"
                    let chevX = leftInset + 4 + sideShift
                    let chevY = cursorY + 8.5
                    ctx.drawLine(
                        chevGlyph,
                        x: chevX, y: chevY,
                        role: .medium, sizePt: 11.5,
                        color: pal.textMuted, opacity: splitChromeAlpha * 0.86, clipPx: listClipPx
                    )
                    let chevRect = CGRect(
                        x: CGFloat(leftInset + sideShift),
                        y: CGFloat(cursorY + 2),
                        width: 18,
                        height: CGFloat(rowH - 4)
                    )
                    chevronHitMaxX = chevRect.maxX
                    appendClippedHit(
                        chevRect,
                        clipTo: sidebarViewportRect,
                        action: .toggleSidebarSubtree(session.id),
                        label: row.isCollapsed ? "Expand \(session.title) workers" : "Collapse \(session.title) workers",
                        semantics: .disclosure(expanded: !row.isCollapsed)
                    )
                }

                let sDot: SIMD4<Float>
                if row.needsAttention || (row.isCollapsed && row.hasAttentionInSubtree) {
                    sDot = pal.warnAmber // Semantic amber strictly for Needs You / pending approval (including rolled-up collapsed children)
                } else if session.status == "working" {
                    sDot = pal.accentBlue
                } else {
                    sDot = pal.textMuted
                }
                ctx.addSolidRect(
                    x: dotX, y: cursorY + (isChild ? 10.5 : 12), w: dotSize, h: dotSize,
                    radius: dotSize * 0.5, fill: sDot, opacity: splitChromeAlpha, clipPx: listClipPx
                )

                ctx.drawLine(
                    titleStr,
                    x: textX, y: cursorY + (isChild ? 5.5 : 7),
                    role: titleRole, sizePt: titleSize,
                    color: isActive ? pal.textPrimary : pal.textSecondary,
                    opacity: splitChromeAlpha, clipPx: listClipPx
                )

                if let truncWhisper {
                    ctx.drawLine(
                        truncWhisper,
                        x: textX, y: cursorY + 20.5,
                        role: .regular, sizePt: 10.2,
                        color: childWhisperColor, opacity: splitChromeAlpha * 0.94, clipPx: listClipPx
                    )
                }

                let subY: Float = (metrics.whisper != nil) ? (cursorY + 35.0) : (cursorY + (isChild ? 21 : 24))
                ctx.drawLine(
                    truncSubStr,
                    x: textX, y: subY,
                    role: .regular, sizePt: 10.2,
                    color: pal.textMuted, opacity: splitChromeAlpha * 0.94, clipPx: listClipPx
                )

                let selectRect = CGRect(
                    x: chevronHitMaxX,
                    y: rowRectPt.minY,
                    width: max(0, rowRectPt.maxX - chevronHitMaxX),
                    height: rowRectPt.height
                )
                let hasExplicitProfile = (session.profile?.isEmpty == false && session.profile != "main")
                let axRowLabel = (showMainProf || hasExplicitProfile)
                    ? "\(session.title), \(badgeWithProf)"
                    : session.title
                appendClippedHit(
                    selectRect,
                    clipTo: sidebarViewportRect,
                    action: .selectSession(session.id),
                    label: axRowLabel,
                    semantics: .tab(selected: isActive, groupId: "sidebar-sessions")
                )
            }
            cursorY += rowStep
        }

        // Expandable Artifacts section cleanly inside the unified Sidebar scroll region (zero silent 6-item loss!)
        if hasArtifacts {
            if !lineageRows.isEmpty { cursorY += 14 }
            if cursorY + 20 >= listTopY - 6 && cursorY <= viewportBottomY + 6 {
                ctx.drawLine(
                    "Artifacts",
                    x: 16 + sideShift, y: cursorY,
                    role: .medium, sizePt: 11.5,
                    color: pal.textMuted, opacity: splitChromeAlpha * 0.88, clipPx: listClipPx
                )
            }
            cursorY += 22

            for art in visibleArtifacts {
                if cursorY + 30 >= listTopY - 6 && cursorY <= viewportBottomY + 6 {
                    let isSel = art.id == state.selectedArtifact?.id
                    let aRect = CGRect(x: CGFloat(10 + sideShift), y: CGFloat(cursorY), width: CGFloat(max(40, sW - 20)), height: 30)
                    let artRole: FontRole = isSel ? .semibold : .regular
                    let truncArtTitle = atlas.truncateSingleLine(text: art.title, role: artRole, sizePt: 12, maxWidthPt: CGFloat(max(40, sW - 48)))
                    if isSel {
                        ctx.addSolidRect(
                            x: Float(aRect.minX), y: Float(aRect.minY),
                            w: Float(aRect.width), h: Float(aRect.height),
                            radius: 8, fill: softFrostedRowFill, border: .zero, borderWidth: 0,
                            opacity: splitChromeAlpha, clipPx: listClipPx
                        )
                    }
                    let icon = art.kind == "visual" || art.kind == "preview" ? "◈" : (art.kind == "surface" ? "▤" : "≡")
                    ctx.drawLine(
                        icon, x: 19 + sideShift, y: cursorY + 7,
                        role: .medium, sizePt: 11.5, color: pal.textMuted, opacity: splitChromeAlpha, clipPx: listClipPx
                    )
                    ctx.drawLine(
                        truncArtTitle,
                        x: 34 + sideShift, y: cursorY + 7,
                        role: artRole, sizePt: 12,
                        color: isSel ? pal.textPrimary : pal.textSecondary,
                        opacity: splitChromeAlpha, clipPx: listClipPx
                    )
                    appendClippedHit(
                        aRect,
                        clipTo: sidebarViewportRect,
                        action: .selectArtifact(art.id),
                        label: art.title,
                        semantics: .tab(selected: isSel, groupId: "sidebar-artifacts")
                    )
                }
                cursorY += 33
            }

            if hiddenArtifactCount > 0 {
                if cursorY + 20 >= listTopY - 6 && cursorY <= viewportBottomY + 6 {
                    let toggleRect = UIPrimitives.drawOverflowToggle(
                        ctx: ctx,
                        hiddenLineCount: hiddenArtifactCount,
                        isExpanded: state.sidebarArtifactsExpanded,
                        x: 14 + sideShift,
                        y: cursorY + 2,
                        maxW: max(80, sW - 28),
                        opacity: splitChromeAlpha,
                        clipPx: listClipPx,
                        singularUnit: "artifact",
                        pluralUnit: "artifacts"
                    )
                    appendClippedHit(
                        toggleRect,
                        clipTo: sidebarViewportRect,
                        action: .toggleSidebarArtifactsExpanded,
                        label: state.sidebarArtifactsExpanded ? "Show fewer artifacts" : "Show more · \(hiddenArtifactCount) artifacts",
                        semantics: .disclosure(expanded: state.sidebarArtifactsExpanded)
                    )
                }
                cursorY += 26
            }
        }

        // Auto-fading macOS-style overlay scrollbar for unified scrollable Lineage Sidebar
        if maxScrollY > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.sidebarScrollActivityTime) * splitChromeAlpha
            let frac = Float(scrollY) / Float(max(1.0, maxScrollY))
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: sideShift,
                viewportY: listTopY,
                viewportW: sW,
                viewportH: viewportH,
                maxScroll: Float(maxScrollY),
                scrollFraction: frac,
                activityAlpha: sbAlpha,
                clipPx: listClipPx
            )
        }

        // Quiet drawer footer: host connection dot + name + Pair Host button
        if isSlideOverDrawer {
            let footerY = viewportBottomY + 6
            ctx.addSolidRect(
                x: sideShift + 14, y: footerY - 6, w: max(20, sW - 28), h: 0.5,
                radius: 0, fill: pal.hairlineColor, opacity: splitChromeAlpha * 0.85, clipPx: sideClip
            )
            let dotCol = state.connected ? pal.goodGreen : pal.warnAmber
            ctx.addSolidRect(
                x: sideShift + 16, y: footerY + 13, w: 6, h: 6,
                radius: 3, fill: dotCol, opacity: splitChromeAlpha * 0.92, clipPx: sideClip
            )
            let hostRaw = state.hostURL.host ?? "localhost"
            let pairBtnW: Float = 58
            let hostMaxW = CGFloat(max(40, sW - 28 - pairBtnW - 22))
            let fittedHost = atlas.truncateSingleLine(text: hostRaw, role: .medium, sizePt: 12.0, maxWidthPt: hostMaxW)
            ctx.drawLine(
                fittedHost,
                x: sideShift + 28, y: footerY + 8,
                role: .medium, sizePt: 12.0,
                color: pal.skyTextMuted, opacity: splitChromeAlpha * 0.90, clipPx: sideClip
            )
            let pairRect = UIPrimitives.drawQuietButton(
                ctx: ctx,
                label: "Pair",
                x: sideShift + sW - pairBtnW - 12,
                y: footerY + 1,
                w: pairBtnW,
                h: 30,
                tone: state.connected ? .neutral : .amber,
                opacity: splitChromeAlpha,
                fontSizePt: 12.0,
                clipPx: sideClip
            )
            appendClippedHit(
                pairRect.insetBy(dx: -4, dy: -7),
                clipTo: drawerClipRect,
                action: .promptPairing,
                label: "Pair Host"
            )
        }

        return maxScrollY
    }
}
