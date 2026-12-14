import Foundation
import CoreGraphics
import simd

/// Pure-Metal, AppKit-free Quiet Obsidian Sci-Fi Multi-Agent Constellation & Coordination Surface.
///
/// Renders directly on the open canvas with zero enclosing pane boxes:
/// 1. Calm header with live working/idle/needs-you status + optional Goal controls.
/// 2. Spatial Glassen Refractive Orb constellation connected by whisper bezier hairlines & live handoff beads.
/// 3. Compact Replay Scrubber to rewind real `agent_mail`, cohort, and blind-audit choreography step-by-step.
/// 4. Focused node readout + scrollable chronological Coordination Stream.
public enum OrchestrationView {

    public struct EventInspectorReadout: Equatable, Sendable {
        public let kindLabel: String
        public let lineage: String
        public let timestamp: String
        public let label: String
        public let summary: String
    }

    /// Formats an orchestration handoff/coordination event strictly as plain text (never HTML)
    /// for the borderless Constellation Event Inspector card.
    public static func plainTextInspectorReadout(
        for event: OrchestrationEventModel,
        nodes: [OrchestrationNodeModel]
    ) -> EventInspectorReadout {
        func cleanPlain(_ raw: String) -> String {
            raw
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func nodeTitle(_ sid: String?) -> String? {
            guard let sid, !sid.isEmpty else { return nil }
            if let found = nodes.first(where: { $0.id == sid }), !found.title.isEmpty {
                return found.title
            }
            return sid
        }
        let fromTitle = nodeTitle(event.fromSession)
        let toTitle = nodeTitle(event.toSession)
        let lineage: String
        if let f = fromTitle, let t = toTitle {
            lineage = "\(f) → \(t)"
        } else if let t = toTitle {
            lineage = t
        } else if let f = fromTitle {
            lineage = f
        } else {
            lineage = "Constellation"
        }

        let kindLabel: String
        switch event.kind {
        case "spawn": kindLabel = "Spawn"
        case "message": kindLabel = "Handoff"
        case "cohort_settled": kindLabel = "Cohort settled"
        case "audit_started": kindLabel = "Audit started"
        case "audit_verdict": kindLabel = "Audit verdict"
        case "needs_you": kindLabel = "Needs you"
        case "goal_status": kindLabel = "Goal"
        case "stopped": kindLabel = "Stopped"
        default: kindLabel = "Event"
        }

        return EventInspectorReadout(
            kindLabel: kindLabel,
            lineage: lineage,
            timestamp: formatClock(event.at),
            label: cleanPlain(event.label),
            summary: cleanPlain(event.summary)
        )
    }

    /// Returns a concise 1-line live telemetry whisper (status/tool + quiet elapsed duration)
    /// strictly while a node is actively working (`status == "working"`).
    /// Returns `nil` for settled/idle/done nodes so settled orbs never animate or clutter the canvas.
    public static func liveNodeTelemetryWhisper(
        node: OrchestrationNodeModel,
        status: String,
        note: String?,
        state: WorkspaceState,
        nowMs: Double = Date().timeIntervalSince1970 * 1000.0
    ) -> String? {
        guard status == "working" else { return nil }

        let primaryNote: String? = {
            if let n = note?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
                return n
            }
            if let n = node.statusNote?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty {
                return n
            }
            if node.id == state.activeSessionId {
                if let tool = state.liveActiveTools.last {
                    if let s = tool.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        return s
                    }
                    return tool.name
                }
                if let f = state.liveFocus?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty {
                    return f
                }
            }
            return nil
        }()

        var elapsedPart: String? = nil
        if state.orchestrationReplayStep == nil {
            let anchorMs: Double = {
                if node.id == state.activeSessionId, let turnStart = state.liveTurnStartedAt, turnStart > 0 {
                    return turnStart < 1_000_000_000_000 ? turnStart * 1000.0 : turnStart
                }
                if node.createdAt > 1_000_000_000_000 {
                    return node.createdAt
                }
                if node.lastActivity > 1_000_000_000_000 {
                    return node.lastActivity
                }
                return 0
            }()
            if anchorMs > 1_000_000_000_000 && nowMs >= anchorMs && (nowMs - anchorMs) < 86_400_000 {
                elapsedPart = formatElapsed(seconds: Int((nowMs - anchorMs) / 1000.0))
            } else if node.lastActivity > node.createdAt && node.createdAt > 0 {
                elapsedPart = formatElapsed(seconds: max(1, Int((node.lastActivity - node.createdAt) / 1000.0)))
            }
        }

        if let whisper = primaryNote, let elapsed = elapsedPart {
            return "\(whisper) · \(elapsed)"
        }
        if let whisper = primaryNote {
            return whisper
        }
        if let elapsed = elapsedPart {
            return "Working · \(elapsed)"
        }
        return "Working…"
    }

    private static func formatElapsed(seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped < 60 { return "\(clamped)s" }
        let mins = clamped / 60
        let rem = clamped % 60
        if mins < 60 {
            return rem == 0 ? "\(mins)m" : "\(mins)m \(rem)s"
        }
        let hrs = mins / 60
        let remMins = mins % 60
        return remMins == 0 ? "\(hrs)h" : "\(hrs)h \(remMins)m"
    }

    public struct NodeLayout: Equatable {
        public let nodeId: String
        public let centerPt: CGPoint
        public let radiusPt: Float
    }

    public struct HistoricalFrame {
        public let statuses: [String: String]
        public let activeEvent: OrchestrationEventModel?
        public let notes: [String: String]
    }

    /// Computes calm, symmetrical spatial positions for 1..N lineage nodes inside `canvasRect`:
    /// - Orchestrator sits cleanly on the left focal anchor.
    /// - Parallel workers fan smoothly down the central band (wrapping into 2 columns if >4 workers).
    /// - Blind cross-model auditors anchor cleanly on the right verification band.
    public static func computeLayout(
        nodes: [OrchestrationNodeModel],
        in canvasRect: CGRect
    ) -> [NodeLayout] {
        guard !nodes.isEmpty else { return [] }
        let w = Float(canvasRect.width)
        let h = Float(canvasRect.height)
        let ox = Float(canvasRect.minX)
        let oy = Float(canvasRect.minY)

        let orchestrators = nodes.filter { $0.role == "orchestrator" }
        let auditors = nodes.filter { $0.role == "auditor" }
        let workers = nodes.filter { $0.role != "orchestrator" && $0.role != "auditor" }

        let hasWorkers = !workers.isEmpty
        let hasAuditors = !auditors.isEmpty

        let padX: Float = max(48, min(72, w * 0.14))
        let topPad: Float = 34
        let bottomPad: Float = 56 // leaves clean breathing room for orb labels + live working whisper
        let usableH = max(48, h - topPad - bottomPad)

        let orchX: Float = (!hasWorkers && !hasAuditors) ? (ox + w * 0.5) : (ox + padX)
        let audX: Float = ox + w - padX
        let workerCenterX: Float = hasAuditors ? (ox + w * 0.52) : (ox + w - padX)

        var out: [NodeLayout] = []
        out.reserveCapacity(nodes.count)

        func distributedY(index: Int, count: Int) -> Float {
            if count <= 1 { return oy + topPad + usableH * 0.5 }
            let frac = Float(index) / Float(max(1, count - 1))
            return oy + topPad + frac * usableH
        }

        for (i, n) in orchestrators.enumerated() {
            out.append(NodeLayout(
                nodeId: n.id,
                centerPt: CGPoint(x: CGFloat(orchX), y: CGFloat(distributedY(index: i, count: orchestrators.count))),
                radiusPt: 22
            ))
        }

        // Use two staggered columns whenever workers >= 4 OR single-column spacing would crowd captions/hit-targets.
        let singleColSpacing = workers.count <= 1 ? usableH : (usableH / Float(workers.count - 1))
        if workers.count <= 3 && singleColSpacing >= 66 {
            let r: Float = workers.count >= 3 ? 16 : 17
            for (i, n) in workers.enumerated() {
                out.append(NodeLayout(
                    nodeId: n.id,
                    centerPt: CGPoint(x: CGFloat(workerCenterX), y: CGFloat(distributedY(index: i, count: workers.count))),
                    radiusPt: r
                ))
            }
        } else {
            // Split larger or compact-height swarms cleanly into two staggered central columns.
            let leftCount = (workers.count + 1) / 2
            let rightCount = workers.count - leftCount
            let spread = min(96, max(54, (audX - orchX) * 0.34))
            for (i, n) in workers.enumerated() {
                let isLeft = i < leftCount
                let colIdx = isLeft ? i : (i - leftCount)
                let colTotal = isLeft ? leftCount : rightCount
                let x = workerCenterX + (isLeft ? -spread * 0.55 : spread * 0.55)
                out.append(NodeLayout(
                    nodeId: n.id,
                    centerPt: CGPoint(x: CGFloat(x), y: CGFloat(distributedY(index: colIdx, count: colTotal))),
                    radiusPt: 14
                ))
            }
        }

        for (i, n) in auditors.enumerated() {
            out.append(NodeLayout(
                nodeId: n.id,
                centerPt: CGPoint(x: CGFloat(audX), y: CGFloat(distributedY(index: i, count: auditors.count))),
                radiusPt: 19
            ))
        }

        return out
    }

    /// Reconstructs per-node statuses and notes at a specific historical replay index (`0..<events.count`),
    /// or returns live statuses when `replayStep == nil`.
    public static func frameState(
        snapshot: OrchestrationSnapshotModel,
        replayStep: Int?
    ) -> HistoricalFrame {
        guard let step = replayStep, !snapshot.events.isEmpty else {
            var statuses: [String: String] = [:]
            var notes: [String: String] = [:]
            for n in snapshot.nodes {
                statuses[n.id] = n.status
                if let note = n.statusNote { notes[n.id] = note }
            }
            return HistoricalFrame(statuses: statuses, activeEvent: snapshot.events.last, notes: notes)
        }

        let clamped = max(0, min(snapshot.events.count - 1, step))
        var statuses: [String: String] = [:]
        var notes: [String: String] = [:]
        for n in snapshot.nodes {
            statuses[n.id] = "idle"
            notes[n.id] = "Idle · 0 tokens"
        }
        statuses[snapshot.rootSessionId] = "working"

        for i in 0...clamped {
            let ev = snapshot.events[i]
            switch ev.kind {
            case "spawn", "audit_started":
                if let from = ev.fromSession {
                    statuses[from] = "working"
                    notes[from] = ev.label
                }
                if let to = ev.toSession {
                    statuses[to] = "working"
                    notes[to] = ev.summary.isEmpty ? ev.label : ev.summary
                }
            case "message":
                if let from = ev.fromSession {
                    statuses[from] = "idle"
                    notes[from] = ev.label
                }
                if let to = ev.toSession {
                    statuses[to] = "working"
                    notes[to] = ev.summary.isEmpty ? ev.label : ev.summary
                }
            case "cohort_settled":
                if let cid = ev.cohortId, !cid.isEmpty {
                    for n in snapshot.nodes where n.cohortId == cid {
                        statuses[n.id] = "done"
                        notes[n.id] = "Settled"
                    }
                } else if let from = ev.fromSession {
                    statuses[from] = "done"
                    notes[from] = "Settled"
                }
                if let to = ev.toSession {
                    statuses[to] = "working"
                    notes[to] = ev.summary.isEmpty ? ev.label : ev.summary
                }
            case "audit_verdict":
                if let from = ev.fromSession {
                    statuses[from] = "done"
                    notes[from] = ev.label
                }
                if let to = ev.toSession {
                    statuses[to] = ev.stateHint ?? "done"
                    notes[to] = ev.summary.isEmpty ? ev.label : ev.summary
                }
            case "needs_you":
                if let from = ev.fromSession {
                    statuses[from] = "needs_you"
                    notes[from] = ev.summary.isEmpty ? ev.label : ev.summary
                }
                if let to = ev.toSession {
                    statuses[to] = "needs_you"
                    notes[to] = ev.summary.isEmpty ? ev.label : ev.summary
                }
            case "stopped":
                if let to = ev.toSession {
                    statuses[to] = "exited"
                    notes[to] = ev.summary.isEmpty ? "Stopped" : ev.summary
                }
            case "goal_status":
                let target = ev.toSession ?? snapshot.rootSessionId
                statuses[target] = ev.stateHint ?? "working"
                notes[target] = ev.summary.isEmpty ? ev.label : ev.summary
                if ev.stateHint == "done" {
                    for n in snapshot.nodes where statuses[n.id] == "working" {
                        statuses[n.id] = "done"
                    }
                }
            default:
                if let to = ev.toSession, let hint = ev.stateHint {
                    statuses[to] = hint
                    notes[to] = ev.summary
                }
            }
        }
        return HistoricalFrame(statuses: statuses, activeEvent: snapshot.events[clamped], notes: notes)
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        rectPt: CGRect,
        isFullscreenSlot: Bool,
        expClamped: Float,
        safeTopInset: Float = 0,
        alpha: Float
    ) -> Double {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let ax = Float(rectPt.minX)
        let ay = Float(rectPt.minY)
        let aw = Float(rectPt.width)
        let ah = Float(rectPt.height)
        let clipPx = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)

        func appendClippedHit(_ rect: CGRect, clipTo clipRect: CGRect, action: HitAction, label: String? = nil) {
            guard alpha > 0.5 else { return }
            let clipped = rect.intersection(clipRect)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            ctx.hitRegions.append(HitRegion(rectPt: clipped, action: action, accessibilityLabel: label, region: .slot))
        }

        // Subtle wash strictly when morphing into fullscreen (never a boxed pane in Split Mode).
        if isFullscreenSlot && expClamped > 0.04 {
            let washAlpha = smoothstep(0.04, 0.55, expClamped) * 0.88
            let washBg = mixColor(SIMD4<Float>(0.032, 0.040, 0.066, 1.0), SIMD4<Float>(0.962, 0.974, 0.992, 1.0), pal.light)
            ctx.addSolidRect(x: ax, y: ay, w: aw, h: ah, radius: 0, fill: washBg, opacity: washAlpha)
        }

        let contentW = min(max(120, aw - 44), min(max(120, aw), 880))
        let leftX = ax + (aw - contentW) * 0.5
        let topOffset: Float = (isFullscreenSlot && expClamped > 0.4) ? (16 + safeTopInset) : 10
        var curY = ay + topOffset

        // Resolve live snapshot or demo fixture (production solo chat gets calm empty state).
        let snapshot: OrchestrationSnapshotModel? = {
            if let live = state.orchestrationSnapshot, !live.nodes.isEmpty {
                return live
            }
            if state.demoMode {
                return WorkspaceState.demoOrchestrationSnapshot
            }
            return nil
        }()

        // 1. Quiet Open-Canvas Header (sentence case, zero ALL-CAPS, zero border)
        let headerH: Float = 34
        ctx.addContentBlur(x: leftX - 6, y: curY - 4, w: contentW + 12, h: headerH + 6, radius: 12, falloff: 14, opacity: alpha * 0.88, clipPx: clipPx)

        // Borderless circular `×` close button on top-right
        let closeSize: Float = 24
        let closeX = leftX + contentW - closeSize
        let closeY = curY + 2
        let closeFill = mixColor(SIMD4<Float>(1, 1, 1, 0.07), SIMD4<Float>(0.07, 0.07, 0.08, 0.06), pal.light)
        ctx.addSolidRect(x: closeX, y: closeY, w: closeSize, h: closeSize, radius: closeSize * 0.5, fill: closeFill, opacity: alpha, clipPx: clipPx)
        ctx.drawLine("×", x: closeX + 7.5, y: closeY + 2.5, role: .medium, sizePt: 14, color: pal.textSecondary, opacity: alpha, clipPx: clipPx)
        appendClippedHit(
            CGRect(x: CGFloat(closeX - 2), y: CGFloat(closeY - 2), width: CGFloat(closeSize + 4), height: CGFloat(closeSize + 4)),
            clipTo: rectPt,
            action: .closeOrchestrationSlot,
            label: "Close Constellation"
        )

        ctx.drawLine("Constellation", x: leftX, y: curY + 3, role: .semibold, sizePt: 15, color: pal.textPrimary, opacity: alpha, clipPx: clipPx)
        let titleW = Float(atlas.measureWidth(text: "Constellation", role: .semibold, sizePt: 15))
        let headerLeftMinX = leftX + titleW + 12
        var headerRightX = closeX - 10

        // Quiet borderless 1-click Cross-Model Council pill — visible ONLY on active non-review sessions
        if let activeSess = state.activeSession,
           (activeSess.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false) {
            let isLaunching = state.councilLaunchingSessionIds.contains(activeSess.id)
            let councilLabel = isLaunching ? "Launching…" : "Council"
            let councilTextW = Float(atlas.measureWidth(text: councilLabel, role: .medium, sizePt: 11.0))
            let councilW = councilTextW + 20
            let councilX = headerRightX - councilW
            if councilX >= headerLeftMinX {
                let councilY = curY + 2
                let councilH: Float = 24
                let councilFill = mixColor(
                    SIMD4<Float>(1, 1, 1, isLaunching ? 0.045 : 0.072),
                    SIMD4<Float>(0.07, 0.07, 0.08, isLaunching ? 0.042 : 0.062),
                    pal.light
                )
                ctx.addSolidRect(
                    x: councilX, y: councilY, w: councilW, h: councilH,
                    radius: 12, fill: councilFill, border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: clipPx
                )
                ctx.drawLine(
                    councilLabel,
                    x: councilX + 10, y: councilY + 5.5,
                    role: .medium, sizePt: 11.0,
                    color: isLaunching ? pal.textMuted : pal.textPrimary,
                    opacity: alpha * (isLaunching ? 0.80 : 0.92),
                    clipPx: clipPx
                )
                if !isLaunching {
                    appendClippedHit(
                        CGRect(x: CGFloat(councilX), y: CGFloat(councilY), width: CGFloat(councilW), height: CGFloat(councilH)),
                        clipTo: rectPt,
                        action: .launchCouncil(sessionId: activeSess.id),
                        label: "Launch cross-model council"
                    )
                }
                headerRightX = councilX - 10
            }
        }

        guard let snap = snapshot else {
            curY += headerH + 28
            ctx.addContentBlur(x: leftX - 6, y: curY - 8, w: contentW + 12, h: 66, radius: 14, falloff: 16, opacity: alpha * 0.85, clipPx: clipPx)
            ctx.drawLine(
                "Single-agent thread",
                x: leftX, y: curY,
                role: .medium, sizePt: 13.5, color: pal.textPrimary, opacity: alpha * 0.88, clipPx: clipPx
            )
            ctx.drawLine(
                "When this session delegates to sub-agents, launches a blind audit, or starts a Goal,",
                x: leftX, y: curY + 22,
                role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clipPx
            )
            ctx.drawLine(
                "its live orb topology and handoff timeline appear here.",
                x: leftX, y: curY + 39,
                role: .regular, sizePt: 12, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clipPx
            )
            return 0
        }

        // Right-aligned live summary text beside Council / close button (cleanly clipped so it never crowds title)
        let statusLine: String
        let statusColor: SIMD4<Float>
        if state.orchestrationReplayStep != nil {
            statusLine = "Replaying history"
            statusColor = pal.textSecondary
        } else if snap.needsYouCount > 0 {
            statusLine = snap.needsYouCount == 1 ? "1 needs you" : "\(snap.needsYouCount) need you"
            statusColor = pal.warnAmber
        } else if snap.activeCount > 0 {
            let idleCount = max(0, snap.nodes.count - snap.activeCount)
            statusLine = idleCount > 0 ? "\(snap.activeCount) working · \(idleCount) idle" : "\(snap.activeCount) working"
            statusColor = pal.textPrimary
        } else {
            statusLine = "\(snap.nodes.count) agents · idle"
            statusColor = pal.textMuted
        }
        let statusAvailW = headerRightX - headerLeftMinX
        if statusAvailW >= 48 {
            let fittedStatus = atlas.truncateSingleLine(
                text: statusLine,
                role: .medium, sizePt: 11.5,
                maxWidthPt: CGFloat(statusAvailW)
            )
            let statusW = Float(atlas.measureWidth(text: fittedStatus, role: .medium, sizePt: 11.5))
            ctx.drawLine(fittedStatus, x: headerRightX - statusW, y: curY + 6, role: .medium, sizePt: 11.5, color: statusColor, opacity: alpha * 0.90, clipPx: clipPx)
        }
        curY += headerH

        // Optional compact Goal strip (zero ALL-CAPS, borderless flat tonal actions)
        if let goal = snap.goal {
            let goalH: Float = 32
            let goalFill = mixColor(SIMD4<Float>(1, 1, 1, 0.042), SIMD4<Float>(0.07, 0.07, 0.08, 0.040), pal.light)
            ctx.addContentBlur(x: leftX - 4, y: curY, w: contentW + 8, h: goalH, radius: 10, falloff: 12, opacity: alpha * 0.86, clipPx: clipPx)
            ctx.addSolidRect(x: leftX, y: curY, w: contentW, h: goalH, radius: 10, fill: goalFill, opacity: alpha, clipPx: clipPx)

            var goalRightX = leftX + contentW - 8
            let isGoalRunning = (goal.status == "active" || goal.status == "verifying")
            let isGoalPaused = (goal.status == "paused" || goal.status == "needs_human")
            if isGoalRunning || isGoalPaused {
                let stopW: Float = 44
                let stopRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: "Stop", x: goalRightX - stopW, y: curY + 4, w: stopW, h: 24,
                    tone: .danger, clipPx: clipPx
                )
                appendClippedHit(
                    stopRect,
                    clipTo: rectPt,
                    action: .orchestrationGoalAction(goalId: goal.id, action: "stop", expectedRevision: goal.revision),
                    label: "Stop Goal"
                )
                goalRightX -= (stopW + 6)

                let toggleLabel = isGoalRunning ? "Pause" : "Resume"
                let toggleAction = isGoalRunning ? "pause" : "resume"
                let toggleW: Float = isGoalRunning ? 52 : 60
                let toggleRect = UIPrimitives.drawQuietButton(
                    ctx: ctx, label: toggleLabel, x: goalRightX - toggleW, y: curY + 4, w: toggleW, h: 24,
                    tone: .neutral, clipPx: clipPx
                )
                appendClippedHit(
                    toggleRect,
                    clipTo: rectPt,
                    action: .orchestrationGoalAction(goalId: goal.id, action: toggleAction, expectedRevision: goal.revision),
                    label: "\(toggleLabel) Goal"
                )
                goalRightX -= (toggleW + 10)
            }

            let turnsText = "\(goal.turnsUsed)/\(goal.maxTurns) turns"
            let turnsW = Float(atlas.measureWidth(text: turnsText, role: .mono, sizePt: 10.5))
            ctx.drawLine(turnsText, x: goalRightX - turnsW, y: curY + 9, role: .mono, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.85, clipPx: clipPx)
            goalRightX -= (turnsW + 10)

            let goalDotCol: SIMD4<Float> = (goal.status == "needs_human")
                ? pal.warnAmber
                : (isGoalRunning ? pal.textPrimary : pal.textMuted)
            ctx.addSolidRect(x: leftX + 10, y: curY + 12.5, w: 6.5, h: 6.5, radius: 3.25, fill: goalDotCol, opacity: alpha, clipPx: clipPx)
            let objMaxW = CGFloat(max(60, goalRightX - (leftX + 24)))
            let objLabel = atlas.truncateSingleLine(text: goal.objective, role: .medium, sizePt: 11.5, maxWidthPt: objMaxW)
            ctx.drawLine(objLabel, x: leftX + 24, y: curY + 8.5, role: .medium, sizePt: 11.5, color: pal.textPrimary, opacity: alpha * 0.94, clipPx: clipPx)
            curY += goalH + 8
        }

        // 2. Spatial Constellation Canvas (real GPU 3D Glassen Orbs + whisper bezier hairlines)
        let remainingAfterHeader = max(180, (ay + ah) - curY)
        let canvasH: Float = min(272, max(172, remainingAfterHeader * 0.43))
        let canvasRect = CGRect(x: CGFloat(leftX), y: CGFloat(curY), width: CGFloat(contentW), height: CGFloat(canvasH))

        let frame = frameState(snapshot: snap, replayStep: state.orchestrationReplayStep)
        let layouts = computeLayout(nodes: snap.nodes, in: canvasRect)
        var posById: [String: NodeLayout] = [:]
        for item in layouts { posById[item.nodeId] = item }

        // Determine active pulsing handoff edges
        let activeEv = frame.activeEvent
        let isLiveAnimating = (state.orchestrationReplayStep == nil && (snap.activeCount > 0 || snap.needsYouCount > 0))
        let isReplaying = (state.orchestrationReplayStep != nil)
        let shouldPulseBead = isLiveAnimating || state.orchestrationReplayPlaying || isReplaying

        // Draw smooth whisper quadratic bezier edges
        let hairlineIdle = mixColor(SIMD4<Float>(1, 1, 1, 0.12), SIMD4<Float>(0.07, 0.08, 0.11, 0.13), pal.light)
        let hairlineActive = mixColor(SIMD4<Float>(1, 1, 1, 0.36), SIMD4<Float>(0.07, 0.08, 0.11, 0.34), pal.light)
        let beadInk = mixColor(SIMD4<Float>(0.96, 0.98, 1.0, 0.96), SIMD4<Float>(0.09, 0.10, 0.12, 0.92), pal.light)

        var drawnPairs = Set<String>()
        for edge in snap.edges {
            let pairKey = "\(edge.from)->\(edge.to)"
            if drawnPairs.contains(pairKey) { continue }
            drawnPairs.insert(pairKey)
            guard let a = posById[edge.from], let b = posById[edge.to] else { continue }
            let isEvEdge = (activeEv?.fromSession == edge.from && activeEv?.toSession == edge.to)
                || (activeEv?.fromSession == edge.to && activeEv?.toSession == edge.from)
            let isWorkingEdge = (frame.statuses[edge.to] == "working" || frame.statuses[edge.from] == "working")
            let highlighted = isEvEdge || (state.orchestrationReplayStep == nil && isWorkingEdge)

            let ctrl = controlPoint(from: a.centerPt, to: b.centerPt, isReturn: edge.from == snap.nodes.last?.id && edge.to == snap.rootSessionId)
            drawQuadraticCurve(
                ctx: ctx,
                p0: a.centerPt,
                p1: ctrl,
                p2: b.centerPt,
                startTrimPt: a.radiusPt + 4.5,
                endTrimPt: b.radiusPt + 4.5,
                thickness: highlighted ? 1.5 : 1.1,
                color: highlighted ? hairlineActive : hairlineIdle,
                opacity: alpha,
                clipPx: clipPx
            )

            // Traveling luminous bead strictly along the active handoff edge (or pearl bead on working edges)
            if shouldPulseBead && highlighted {
                let travelForward = (activeEv?.fromSession == edge.from && activeEv?.toSession == edge.to)
                    || !(activeEv?.fromSession == edge.to && activeEv?.toSession == edge.from)
                let rawU = Float(state.elapsedTime.truncatingRemainder(dividingBy: 1.85) / 1.85)
                // Keep bead strictly between the two orb outer rims (0.14...0.86)
                let clampedU = 0.14 + rawU * 0.72
                let u = travelForward ? clampedU : (1.0 - clampedU)
                let pt = evalQuadratic(p0: a.centerPt, p1: ctrl, p2: b.centerPt, t: u)
                let isAmberBead = isEvEdge
                    ? (activeEv?.kind == "needs_you" || activeEv?.stateHint == "needs_you")
                    : (frame.statuses[edge.to] == "needs_you")
                let bCol = isAmberBead ? pal.warnAmber : beadInk
                ctx.addSolidRect(x: Float(pt.x) - 5.5, y: Float(pt.y) - 5.5, w: 11, h: 11, radius: 5.5, fill: bCol, opacity: alpha * 0.24, clipPx: clipPx)
                ctx.addSolidRect(x: Float(pt.x) - 2.6, y: Float(pt.y) - 2.6, w: 5.2, h: 5.2, radius: 2.6, fill: bCol, opacity: alpha * 0.96, clipPx: clipPx)
            }
        }

        // Clickable whisper handoff caption pills at agent-to-agent edge midpoints
        if contentW >= 280 {
            var drawnPillRects: [CGRect] = []

            func drawEdgePill(ev: OrchestrationEventModel, fId: String, tId: String, isPrimary: Bool, extraCount: Int = 1) {
                guard let a = posById[fId], let b = posById[tId] else { return }
                let ctrl = controlPoint(from: a.centerPt, to: b.centerPt, isReturn: fId == snap.nodes.last?.id && tId == snap.rootSessionId)
                let mid = evalQuadratic(p0: a.centerPt, p1: ctrl, p2: b.centerPt, t: 0.5)
                let rawLabel = (extraCount > 1 && !isPrimary) ? "\(ev.label) · \(extraCount)" : ev.label
                let maxCapW: CGFloat = isPrimary ? 170 : 126
                let capText = atlas.truncateSingleLine(text: rawLabel, role: .medium, sizePt: 10.5, maxWidthPt: maxCapW)
                let capW = Float(atlas.measureWidth(text: capText, role: .medium, sizePt: 10.5)) + 16
                let capH: Float = 20
                let capX = max(leftX + 4, min(leftX + contentW - capW - 4, Float(mid.x) - capW * 0.5))
                let capY = max(curY + 4, min(curY + canvasH - capH - 4, Float(mid.y) - (isPrimary ? 22 : 10)))
                let pillRect = CGRect(x: CGFloat(capX), y: CGFloat(capY), width: CGFloat(capW), height: CGFloat(capH))

                // Avoid overlapping previously drawn edge midpoint pills
                if drawnPillRects.contains(where: { $0.insetBy(dx: -4, dy: -3).intersects(pillRect) }) {
                    return
                }
                drawnPillRects.append(pillRect)

                let isInspected = (state.selectedOrchestrationEventId == ev.id)
                let capBg: SIMD4<Float>
                if isInspected {
                    capBg = mixColor(SIMD4<Float>(1, 1, 1, 0.16), SIMD4<Float>(0.09, 0.10, 0.12, 0.14), pal.light)
                } else if isPrimary {
                    capBg = mixColor(SIMD4<Float>(0.08, 0.09, 0.12, 0.84), SIMD4<Float>(0.97, 0.98, 0.99, 0.90), pal.light)
                } else {
                    capBg = mixColor(SIMD4<Float>(0.08, 0.09, 0.12, 0.64), SIMD4<Float>(0.96, 0.97, 0.99, 0.76), pal.light)
                }
                let isNeedsYouEv = (ev.kind == "needs_you" || ev.stateHint == "needs_you")
                let capInk: SIMD4<Float> = isNeedsYouEv
                    ? pal.warnAmber
                    : (isInspected ? pal.textPrimary : pal.textSecondary)
                ctx.addSolidRect(x: capX, y: capY, w: capW, h: capH, radius: 10, fill: capBg, border: .zero, borderWidth: 0, opacity: alpha, clipPx: clipPx)
                ctx.drawLine(capText, x: capX + 8, y: capY + 3.5, role: .medium, sizePt: 10.5, color: capInk, opacity: alpha * (isPrimary || isInspected ? 1.0 : 0.82), clipPx: clipPx)

                appendClippedHit(
                    pillRect.insetBy(dx: -2, dy: -2),
                    clipTo: rectPt,
                    action: .selectOrchestrationEvent(ev.id),
                    label: "Inspect handoff: \(ev.label)"
                )
            }

            if let ev = activeEv, let fId = ev.fromSession, let tId = ev.toSession {
                drawEdgePill(ev: ev, fId: fId, tId: tId, isPrimary: true)
            }
            for edge in snap.edges {
                if let ev = snap.events.last(where: {
                    ($0.fromSession == edge.from && $0.toSession == edge.to) ||
                    ($0.fromSession == edge.to && $0.toSession == edge.from)
                }) {
                    drawEdgePill(ev: ev, fId: edge.from, tId: edge.to, isPrimary: false, extraCount: edge.count)
                }
            }
        }

        // Draw Real GPU Glassen Refractive Orbs + sentence-case captions
        let selectedId = state.selectedOrchestrationNodeId ?? state.activeSessionId ?? snap.rootSessionId
        let selRingCol = mixColor(SIMD4<Float>(1, 1, 1, 0.42), SIMD4<Float>(0.08, 0.09, 0.11, 0.38), pal.light)
        let activeThreadRingCol = mixColor(SIMD4<Float>(1, 1, 1, 0.16), SIMD4<Float>(0.08, 0.09, 0.11, 0.16), pal.light)

        for node in snap.nodes {
            guard let item = posById[node.id] else { continue }
            let cx = Float(item.centerPt.x)
            let cy = Float(item.centerPt.y)
            let r = item.radiusPt
            let st = frame.statuses[node.id] ?? node.status
            let isSelected = (node.id == selectedId)
            let isActiveThread = (node.id == state.activeSessionId)

            // Neutral selection focus ring (strictly monochrome — never colored perimeter!)
            if isSelected || isActiveThread {
                let ringPad: Float = isSelected ? 5.5 : 4.0
                let ringD = (r + ringPad) * 2
                ctx.addSolidRect(
                    x: cx - r - ringPad, y: cy - r - ringPad, w: ringD, h: ringD,
                    radius: r + ringPad,
                    fill: .zero,
                    border: isSelected ? selRingCol : activeThreadRingCol,
                    borderWidth: isSelected ? 1.25 : 1.0,
                    opacity: alpha,
                    clipPx: clipPx
                )
            }

            // Living Glass Canvas Orb (`needsYou`, `orchestrating`, `thinking`, or `calm`)
            let orbProj: LivingOrbProjection = {
                switch st {
                case "needs_you", "error": return .needsYou
                case "working": return (node.role == "root" || node.role == "orchestrator") ? .orchestrating : .thinking
                default: return .calm
                }
            }()
            let orbOpacity: Float = (st == "idle" || st == "exited") ? (alpha * 0.72) : alpha
            let animTime = (orbProj != .calm) ? Float(state.elapsedTime) : 0.0
            ctx.addLivingOrb(
                x: cx - r, y: cy - r, size: r * 2,
                time: animTime,
                params: .steady(orbProj),
                opacity: orbOpacity,
                clipPx: clipPx
            )

            // Centered 2-line sentence-case caption underneath orb
            let titleMaxW: CGFloat = CGFloat(min(136, max(76, contentW * 0.28)))
            let titleStr = atlas.truncateSingleLine(text: node.title, role: .medium, sizePt: 11.5, maxWidthPt: titleMaxW)
            let titleW = Float(atlas.measureWidth(text: titleStr, role: .medium, sizePt: 11.5))
            let titleX = max(leftX + 2, min(leftX + contentW - titleW - 2, cx - titleW * 0.5))
            let titleY = cy + r + 8
            ctx.drawLine(
                titleStr, x: titleX, y: titleY,
                role: .medium, sizePt: 11.5,
                color: (st == "idle" || st == "exited") ? pal.textMuted : pal.textPrimary,
                opacity: alpha, clipPx: clipPx
            )

            let subBase = node.model.map { "\(node.backendDisplay) · \($0)" } ?? node.backendDisplay
            let subStr = atlas.truncateSingleLine(text: subBase, role: .regular, sizePt: 10, maxWidthPt: titleMaxW)
            let subW = Float(atlas.measureWidth(text: subStr, role: .regular, sizePt: 10))
            let subX = max(leftX + 2, min(leftX + contentW - subW - 2, cx - subW * 0.5))
            let subCol: SIMD4<Float> = (st == "needs_you") ? pal.warnAmber : (st == "error" ? pal.badRose : pal.textMuted)
            ctx.drawLine(
                subStr, x: subX, y: titleY + 14.5,
                role: .regular, sizePt: 10,
                color: subCol,
                opacity: alpha * 0.88, clipPx: clipPx
            )

            // Concise 1-line live telemetry whisper directly beneath actively working orbs only
            if let liveWhisper = liveNodeTelemetryWhisper(node: node, status: st, note: frame.notes[node.id], state: state) {
                let whisperMaxW = CGFloat(min(156, max(84, contentW * 0.30)))
                let whisperStr = atlas.truncateSingleLine(text: liveWhisper, role: .regular, sizePt: 9.5, maxWidthPt: whisperMaxW)
                let whisperW = Float(atlas.measureWidth(text: whisperStr, role: .regular, sizePt: 9.5))
                let whisperX = max(leftX + 2, min(leftX + contentW - whisperW - 2, cx - whisperW * 0.5))
                let whisperCol = mixColor(SIMD4<Float>(1, 1, 1, 0.64), SIMD4<Float>(0.10, 0.11, 0.14, 0.64), pal.light)
                ctx.drawLine(
                    whisperStr, x: whisperX, y: titleY + 27.0,
                    role: .regular, sizePt: 9.5,
                    color: whisperCol,
                    opacity: alpha * 0.92, clipPx: clipPx
                )
            }

            let hitPad: Float = 8
            let hitW = (r + hitPad) * 2
            let hitTop = cy - r - hitPad
            let hitH = (r + hitPad) * 2 + 16
            let hitAction: HitAction = isSelected ? .openOrchestrationThread(node.id) : .selectOrchestrationNode(node.id)
            appendClippedHit(
                CGRect(x: CGFloat(cx - r - hitPad), y: CGFloat(hitTop), width: CGFloat(hitW), height: CGFloat(hitH)),
                clipTo: rectPt,
                action: hitAction,
                label: "\(node.title) (\(node.backendDisplay))"
            )
        }
        curY += canvasH + 4

        // 3. Compact Replay Scrubber Row (single quiet horizontal bar)
        let scrubH: Float = 30
        ctx.addContentBlur(x: leftX - 4, y: curY - 2, w: contentW + 8, h: scrubH + 4, radius: 10, falloff: 12, opacity: alpha * 0.85, clipPx: clipPx)
        let isLiveMode = (state.orchestrationReplayStep == nil)
        let playLabel = state.orchestrationReplayPlaying ? "Pause" : (isLiveMode ? "Replay" : "Play")
        let playW: Float = 58
        let playRect = UIPrimitives.drawQuietButton(
            ctx: ctx, label: playLabel, x: leftX, y: curY + 3, w: playW, h: 24,
            tone: .neutral, clipPx: clipPx
        )
        if !snap.events.isEmpty {
            appendClippedHit(playRect, clipTo: rectPt, action: .toggleOrchestrationReplayPlay, label: playLabel)
        }

        var scrubLeftX = leftX + playW + 8
        if !isLiveMode {
            let liveW: Float = 44
            let liveRect = UIPrimitives.drawQuietButton(
                ctx: ctx, label: "Live", x: scrubLeftX, y: curY + 3, w: liveW, h: 24,
                tone: .subtle, clipPx: clipPx
            )
            appendClippedHit(liveRect, clipTo: rectPt, action: .setOrchestrationReplayStep(nil), label: "Return to live")
            scrubLeftX += liveW + 8
        }

        let stepCaption: String
        if snap.events.isEmpty {
            stepCaption = "Live"
        } else if let step = state.orchestrationReplayStep {
            let clamped = max(0, min(snap.events.count - 1, step))
            let ts = formatClock(snap.events[clamped].at)
            stepCaption = "Step \(clamped + 1)/\(snap.events.count) · \(ts)"
        } else {
            stepCaption = "Live · \(snap.events.count) events"
        }
        let stepCapW = Float(atlas.measureWidth(text: stepCaption, role: .mono, sizePt: 10.5))
        let stepCapX = leftX + contentW - stepCapW
        ctx.drawLine(stepCaption, x: stepCapX, y: curY + 8.5, role: .mono, sizePt: 10.5, color: pal.textMuted, opacity: alpha * 0.88, clipPx: clipPx)

        // Clickable timeline track with milestone dots
        let trackX = scrubLeftX + 4
        let trackW = max(48, (stepCapX - 12) - trackX)
        let trackY = curY + 14.5
        let trackBg = mixColor(SIMD4<Float>(1, 1, 1, 0.12), SIMD4<Float>(0.07, 0.08, 0.11, 0.14), pal.light)
        let trackFill = mixColor(SIMD4<Float>(1, 1, 1, 0.55), SIMD4<Float>(0.07, 0.08, 0.11, 0.52), pal.light)
        ctx.addSolidRect(x: trackX, y: trackY, w: trackW, h: 2.0, radius: 1.0, fill: trackBg, opacity: alpha, clipPx: clipPx)

        if !snap.events.isEmpty {
            let activeIdx = state.orchestrationReplayStep ?? (snap.events.count - 1)
            let progressFrac: Float = snap.events.count <= 1 ? 1.0 : Float(activeIdx) / Float(snap.events.count - 1)
            ctx.addSolidRect(x: trackX, y: trackY, w: trackW * progressFrac, h: 2.0, radius: 1.0, fill: trackFill, opacity: alpha, clipPx: clipPx)

            // Milestone tick hit targets (evenly distributed along track)
            let count = snap.events.count
            let segW = trackW / Float(max(1, count))
            for i in 0..<count {
                let frac = count <= 1 ? 1.0 : Float(i) / Float(count - 1)
                let tx = trackX + trackW * frac
                let ev = snap.events[i]
                let isCurrent = (i == activeIdx)
                let dotR: Float = isCurrent ? 4.5 : 2.3
                let dotCol: SIMD4<Float> = (ev.kind == "needs_you")
                    ? pal.warnAmber
                    : (i <= activeIdx ? pal.textPrimary : pal.textMuted)
                ctx.addSolidRect(
                    x: tx - dotR, y: trackY + 1.0 - dotR, w: dotR * 2, h: dotR * 2,
                    radius: dotR, fill: dotCol, opacity: alpha * (isCurrent ? 1.0 : 0.72), clipPx: clipPx
                )
                let hitX = trackX + Float(i) * segW
                appendClippedHit(
                    CGRect(x: CGFloat(hitX), y: CGFloat(curY + 2), width: CGFloat(max(8, segW)), height: 26),
                    clipTo: rectPt,
                    action: .setOrchestrationReplayStep(i),
                    label: "Step \(i + 1): \(ev.label)"
                )
            }
        }
        curY += scrubH + 6

        // Whisper hairline separating Constellation Canvas + Scrubber from the scrollable lower observation body
        let sepCol = mixColor(SIMD4<Float>(1, 1, 1, 0.08), SIMD4<Float>(0.07, 0.08, 0.11, 0.09), pal.light)
        ctx.addSolidRect(x: leftX, y: curY, w: contentW, h: 1, radius: 0, fill: sepCol, opacity: alpha, clipPx: clipPx)
        curY += 8

        // 4. Scrollable Lower Observation Body (Focused Node + Inline Child Approval + Plain-Text Event Inspector + Coordination Stream)
        let bodyTop = curY
        let bodyBottom = ay + ah - 10
        let bodyH = max(48, bodyBottom - bodyTop)
        let rawBodyRect = CGRect(x: CGFloat(leftX), y: CGFloat(bodyTop), width: CGFloat(contentW), height: CGFloat(bodyH))
        let bodyViewportRect = rawBodyRect.intersection(rectPt)
        let bodyClipPx = SIMD4<Float>(
            Float(bodyViewportRect.minX) * scale,
            Float(bodyViewportRect.minY) * scale,
            Float(max(0, bodyViewportRect.width)) * scale,
            Float(max(0, bodyViewportRect.height)) * scale
        )
        let prevMaxScroll = max(0.0, state.orchestrationMaxScrollY)
        let scrollY = Float(max(0.0, prevMaxScroll > 0 ? min(prevMaxScroll, state.orchestrationScrollY) : state.orchestrationScrollY))
        var bodyY = bodyTop - scrollY

        // 4A. Focused Node Readout + Inline Approval / Review CTA
        if let focused = snap.nodes.first(where: { $0.id == selectedId }) ?? snap.nodes.first {
            let focusH: Float = 44
            let fSt = frame.statuses[focused.id] ?? focused.status
            let focusedMatchesActiveSession = (state.activeSessionId != nil && focused.id == state.activeSessionId)
            let focusedNeedsAttention = (fSt == "needs_you") || (state.sessions.first(where: { $0.id == focused.id })?.needsAttention == true)

            if bodyY + focusH >= bodyTop - 6 && bodyY <= bodyBottom + 6 {
                ctx.addContentBlur(x: leftX - 4, y: bodyY - 4, w: contentW + 8, h: focusH + 6, radius: 12, falloff: 14, opacity: alpha * 0.88, clipPx: bodyClipPx)
                let fDot: SIMD4<Float> = (fSt == "needs_you") ? pal.warnAmber : (fSt == "error" ? pal.badRose : (fSt == "working" ? pal.textPrimary : pal.textMuted))
                ctx.addSolidRect(x: leftX, y: bodyY + 5, w: 7, h: 7, radius: 3.5, fill: fDot, opacity: alpha, clipPx: bodyClipPx)

                let ctaRightLimitX: Float
                if !focusedMatchesActiveSession {
                    if focusedNeedsAttention {
                        let reviewW: Float = 122
                        let reviewX = leftX + contentW - reviewW
                        let reviewRect = UIPrimitives.drawPrimaryButton(
                            ctx: ctx, label: "Review in thread", x: reviewX, y: bodyY + 1, w: reviewW, h: 26,
                            enabled: true, clipPx: bodyClipPx
                        )
                        appendClippedHit(
                            reviewRect,
                            clipTo: bodyViewportRect,
                            action: .openOrchestrationThread(focused.id),
                            label: "Review in thread for \(focused.title)"
                        )
                        ctaRightLimitX = reviewX
                    } else {
                        let openW: Float = 94
                        let openBtnX = leftX + contentW - openW
                        let openRect = UIPrimitives.drawQuietButton(
                            ctx: ctx, label: "Open thread", x: openBtnX, y: bodyY + 2, w: openW, h: 24,
                            tone: .neutral, clipPx: bodyClipPx
                        )
                        appendClippedHit(
                            openRect,
                            clipTo: bodyViewportRect,
                            action: .openOrchestrationThread(focused.id),
                            label: "Open thread for \(focused.title)"
                        )
                        ctaRightLimitX = openBtnX
                    }
                } else {
                    let hereStr = "Active thread"
                    let hw = Float(atlas.measureWidth(text: hereStr, role: .regular, sizePt: 11))
                    ctx.drawLine(hereStr, x: leftX + contentW - hw, y: bodyY + 6, role: .regular, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.78, clipPx: bodyClipPx)
                    ctaRightLimitX = leftX + contentW - hw
                }

                let headMaxW = CGFloat(max(80, ctaRightLimitX - (leftX + 16) - 8))
                let stateWord = humanStatusLabel(fSt)
                let headLine = atlas.truncateSingleLine(
                    text: "\(focused.title) · \(focused.roleDisplay) · \(stateWord)",
                    role: .semibold, sizePt: 12.5, maxWidthPt: headMaxW
                )
                ctx.drawLine(headLine, x: leftX + 14, y: bodyY + 1, role: .semibold, sizePt: 12.5, color: pal.textPrimary, opacity: alpha, clipPx: bodyClipPx)

                let noteText = frame.notes[focused.id] ?? focused.statusNote ?? "\(focused.backendDisplay) · ready"
                let noteStr = atlas.truncateSingleLine(text: noteText, role: .regular, sizePt: 11.5, maxWidthPt: CGFloat(max(80, contentW - 18)))
                ctx.drawLine(noteStr, x: leftX + 14, y: bodyY + 21, role: .regular, sizePt: 11.5, color: pal.textSecondary, opacity: alpha * 0.88, clipPx: bodyClipPx)
            }
            bodyY += focusH + 6

            // 4B. Inline Approval Resolution strictly when focused node matches active session AND has an exact live PendingRequestModel
            if focusedMatchesActiveSession, let liveReq = state.pendingRequests.first {
                let inlineH = ApprovalCardView.renderInline(
                    ctx: ctx,
                    req: liveReq,
                    state: state,
                    x: leftX,
                    y: bodyY,
                    width: contentW,
                    alpha: alpha,
                    clipPx: bodyClipPx,
                    hitClipRect: bodyViewportRect,
                    interactive: alpha > 0.5
                )
                bodyY += inlineH + 10
            }
        }

        // 4C. Plain-Text Handoff Event Inspector Card (strictly plain text, never HTML)
        if let selEvId = state.selectedOrchestrationEventId,
           let inspectedEv = snap.events.first(where: { $0.id == selEvId }) {
            let readout = plainTextInspectorReadout(for: inspectedEv, nodes: snap.nodes)
            let padX: Float = 14
            let innerW = max(80, contentW - padX * 2)
            let labelLines = readout.label.isEmpty
                ? []
                : atlas.wrapLines(text: readout.label, role: .semibold, sizePt: 12.0, maxWidthPt: CGFloat(innerW), maxLines: 3)
            let summaryLines = readout.summary.isEmpty
                ? []
                : atlas.wrapLines(text: readout.summary, role: .regular, sizePt: 11.5, maxWidthPt: CGFloat(innerW), maxLines: 8)
            let cardH: Float = 36 + Float(labelLines.count) * 17 + (summaryLines.isEmpty ? 0 : (4 + Float(summaryLines.count) * 16.5)) + 12

            if bodyY + cardH >= bodyTop - 6 && bodyY <= bodyBottom + 6 {
                ctx.addContentBlur(x: leftX - 4, y: bodyY - 2, w: contentW + 8, h: cardH + 4, radius: 12, falloff: 12, opacity: alpha * 0.86, clipPx: bodyClipPx)
                UIPrimitives.drawSettingsGroup(
                    ctx: ctx,
                    x: leftX, y: bodyY, w: contentW, h: cardH,
                    radius: 12, opacity: alpha, clipPx: bodyClipPx
                )

                let closeSz: Float = 20
                let closeBtnX = leftX + contentW - padX - closeSz
                let closeBtnY = bodyY + 10
                let dismissFill = mixColor(SIMD4<Float>(1, 1, 1, 0.08), SIMD4<Float>(0.07, 0.07, 0.08, 0.07), pal.light)
                ctx.addSolidRect(x: closeBtnX, y: closeBtnY, w: closeSz, h: closeSz, radius: closeSz * 0.5, fill: dismissFill, border: .zero, borderWidth: 0, opacity: alpha, clipPx: bodyClipPx)
                ctx.drawLine("×", x: closeBtnX + 6.2, y: closeBtnY + 1.5, role: .medium, sizePt: 13, color: pal.textSecondary, opacity: alpha, clipPx: bodyClipPx)
                appendClippedHit(
                    CGRect(x: CGFloat(closeBtnX - 2), y: CGFloat(closeBtnY - 2), width: CGFloat(closeSz + 4), height: CGFloat(closeSz + 4)),
                    clipTo: bodyViewportRect,
                    action: .selectOrchestrationEvent(nil),
                    label: "Close event inspector"
                )

                let tsW = Float(atlas.measureWidth(text: readout.timestamp, role: .mono, sizePt: 10.2))
                let tsX = closeBtnX - tsW - 8
                ctx.drawLine(readout.timestamp, x: tsX, y: bodyY + 13.5, role: .mono, sizePt: 10.2, color: pal.textMuted, opacity: alpha * 0.82, clipPx: bodyClipPx)

                let metaStr = atlas.truncateSingleLine(
                    text: "\(readout.kindLabel) · \(readout.lineage)",
                    role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(max(60, tsX - (leftX + padX) - 8))
                )
                let metaCol: SIMD4<Float> = (inspectedEv.kind == "needs_you" || inspectedEv.stateHint == "needs_you") ? pal.warnAmber : pal.textMuted
                ctx.drawLine(metaStr, x: leftX + padX, y: bodyY + 12.5, role: .medium, sizePt: 11.2, color: metaCol, opacity: alpha * 0.94, clipPx: bodyClipPx)

                var iy = bodyY + 34
                for ln in labelLines {
                    ctx.drawLine(ln, x: leftX + padX, y: iy, role: .semibold, sizePt: 12.0, color: pal.textPrimary, opacity: alpha, clipPx: bodyClipPx)
                    iy += 17
                }
                if !summaryLines.isEmpty {
                    iy += 4
                    for ln in summaryLines {
                        ctx.drawLine(ln, x: leftX + padX, y: iy, role: .regular, sizePt: 11.5, color: pal.textSecondary, opacity: alpha * 0.92, clipPx: bodyClipPx)
                        iy += 16.5
                    }
                }
            }
            bodyY += cardH + 10
        }

        // 5. Unified Coordination Stream (inside the same scrollable lower body viewport)
        let rowH: Float = 44
        let rowGap: Float = 4

        if snap.events.isEmpty {
            ctx.drawLine(
                "No handoff events recorded yet — new delegations and reviews appear here live.",
                x: leftX, y: bodyY + 6,
                role: .regular, sizePt: 11.5, color: pal.textMuted, opacity: alpha * 0.82, clipPx: bodyClipPx
            )
            bodyY += 28
        } else {
            let activeStepIdx = state.orchestrationReplayStep ?? (snap.events.count - 1)
            let selectedRowFill = mixColor(SIMD4<Float>(1, 1, 1, 0.105), SIMD4<Float>(0.07, 0.08, 0.11, 0.095), pal.light)
            let activeRowFill = mixColor(SIMD4<Float>(1, 1, 1, 0.068), SIMD4<Float>(0.07, 0.08, 0.11, 0.065), pal.light)
            let normalRowFill = mixColor(SIMD4<Float>(1, 1, 1, 0.026), SIMD4<Float>(0.07, 0.08, 0.11, 0.025), pal.light)

            for (i, ev) in snap.events.enumerated() {
                let ry = bodyY
                if ry + rowH >= bodyTop - 4 && ry <= bodyBottom + 4 {
                    let isInspected = (state.selectedOrchestrationEventId == ev.id)
                    let isActive = (i == activeStepIdx)
                    ctx.addContentBlur(x: leftX, y: ry, w: contentW, h: rowH, radius: 10, falloff: 10, opacity: alpha * 0.82, clipPx: bodyClipPx)
                    ctx.addSolidRect(
                        x: leftX, y: ry, w: contentW, h: rowH, radius: 10,
                        fill: isInspected ? selectedRowFill : (isActive ? activeRowFill : normalRowFill),
                        border: .zero, borderWidth: 0,
                        opacity: alpha, clipPx: bodyClipPx
                    )

                    let numStr = String(format: "%02d", i + 1)
                    let dotCol: SIMD4<Float> = (ev.kind == "needs_you")
                        ? pal.warnAmber
                        : (ev.kind == "audit_verdict" && ev.stateHint == "done" ? pal.goodGreen : ((isActive || isInspected) ? pal.textPrimary : pal.textMuted))
                    ctx.drawLine(numStr, x: leftX + 10, y: ry + 7, role: .mono, sizePt: 10.5, color: dotCol, opacity: alpha * 0.90, clipPx: bodyClipPx)

                    let timeStr = formatClock(ev.at)
                    let timeW = Float(atlas.measureWidth(text: timeStr, role: .mono, sizePt: 10))
                    ctx.drawLine(timeStr, x: leftX + contentW - timeW - 10, y: ry + 7.5, role: .mono, sizePt: 10, color: pal.textMuted, opacity: alpha * 0.78, clipPx: bodyClipPx)

                    let labelMaxW = CGFloat(max(80, contentW - timeW - 52))
                    let labelStr = atlas.truncateSingleLine(text: ev.label, role: .medium, sizePt: 12, maxWidthPt: labelMaxW)
                    ctx.drawLine(labelStr, x: leftX + 34, y: ry + 6.5, role: .medium, sizePt: 12, color: pal.textPrimary, opacity: alpha * ((isActive || isInspected) ? 1.0 : 0.90), clipPx: bodyClipPx)

                    let sumStr = atlas.truncateSingleLine(text: ev.summary, role: .regular, sizePt: 11, maxWidthPt: CGFloat(max(80, contentW - 44)))
                    ctx.drawLine(sumStr, x: leftX + 34, y: ry + 23.5, role: .regular, sizePt: 11, color: pal.textMuted, opacity: alpha * 0.88, clipPx: bodyClipPx)

                    appendClippedHit(
                        CGRect(x: CGFloat(leftX), y: CGFloat(ry), width: CGFloat(contentW), height: CGFloat(rowH)),
                        clipTo: bodyViewportRect,
                        action: .selectOrchestrationEvent(ev.id),
                        label: "Inspect step \(i + 1): \(ev.label)"
                    )
                }
                bodyY += rowH + rowGap
            }
        }

        let totalBodyH = (bodyY + scrollY) - bodyTop
        let maxScroll = max(0.0, Double(totalBodyH - bodyH + 8))

        if maxScroll > 2 {
            let frac = Float(min(maxScroll, Double(scrollY))) / Float(maxScroll)
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: leftX, viewportY: bodyTop, viewportW: min(aw - 4, contentW + 14), viewportH: bodyH,
                maxScroll: Float(maxScroll), scrollFraction: frac,
                activityAlpha: alpha * 0.55, clipPx: clipPx
            )
        }

        return maxScroll
    }

    // MARK: - Curve & Formatting Helpers

    private static func controlPoint(from p0: CGPoint, to p2: CGPoint, isReturn: Bool) -> CGPoint {
        let mx = (p0.x + p2.x) * 0.5
        let my = (p0.y + p2.y) * 0.5
        let dy = p2.y - p0.y
        let bend: CGFloat = isReturn ? -34 : (dy >= 0 ? 14 : -14)
        return CGPoint(x: mx - dy * 0.05, y: my + bend)
    }

    private static func evalQuadratic(p0: CGPoint, p1: CGPoint, p2: CGPoint, t: Float) -> CGPoint {
        let u = CGFloat(max(0, min(1, t)))
        let inv = 1.0 - u
        return CGPoint(
            x: inv * inv * p0.x + 2 * inv * u * p1.x + u * u * p2.x,
            y: inv * inv * p0.y + 2 * inv * u * p1.y + u * u * p2.y
        )
    }

    private static func drawQuadraticCurve(
        ctx: RenderContext,
        p0: CGPoint,
        p1: CGPoint,
        p2: CGPoint,
        startTrimPt: Float,
        endTrimPt: Float,
        thickness: Float,
        color: SIMD4<Float>,
        opacity: Float,
        clipPx: SIMD4<Float>
    ) {
        let dx = Float(p2.x - p0.x)
        let dy = Float(p2.y - p0.y)
        let chord = hypot(dx, dy)
        let steps = max(44, min(260, Int(chord / 1.15)))
        let half = thickness * 0.5
        let startSq = CGFloat(startTrimPt * startTrimPt)
        let endSq = CGFloat(endTrimPt * endTrimPt)
        for i in 0...steps {
            let t = Float(i) / Float(steps)
            let pt = evalQuadratic(p0: p0, p1: p1, p2: p2, t: t)
            let d0x = pt.x - p0.x
            let d0y = pt.y - p0.y
            if d0x * d0x + d0y * d0y < startSq { continue }
            let d2x = pt.x - p2.x
            let d2y = pt.y - p2.y
            if d2x * d2x + d2y * d2y < endSq { continue }
            ctx.addSolidRect(
                x: Float(pt.x) - half, y: Float(pt.y) - half,
                w: thickness, h: thickness,
                radius: half, fill: color, opacity: opacity, clipPx: clipPx
            )
        }
    }

    private static func humanStatusLabel(_ status: String) -> String {
        switch status {
        case "working": return "Working"
        case "needs_you": return "Needs you"
        case "done": return "Settled"
        case "error": return "Error"
        case "exited": return "Ended"
        default: return "Idle · 0 tokens"
        }
    }

    private static func formatClock(_ epochMs: Double) -> String {
        guard epochMs > 0 else { return "now" }
        let date = Date(timeIntervalSince1970: epochMs / 1000.0)
        let cal = Calendar.current
        let comps = cal.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }
}
