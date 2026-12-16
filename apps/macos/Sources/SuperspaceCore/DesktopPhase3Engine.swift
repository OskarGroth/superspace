import Foundation
import CoreGraphics

// MARK: - Embodied Desktop Phase 3 Engine (Pure Swift — Zero AppKit / SwiftUI)

// MARK: 1. Cubic-Bezier Cursor Pacing (`DesktopClickPacing`)

/// A single timestamped waypoint along a paced Ari cursor trajectory in global Quartz screen points.
public struct DesktopTrajectoryPoint: Equatable, Sendable, Codable {
    public let point: CGPoint
    /// Normalized eased progression in `0.0 ... 1.0`.
    public let progress: Double
    /// Monotonic time offset in milliseconds from trajectory start (`0.0 ... durationMs`).
    public let offsetMs: Double

    public init(point: CGPoint, progress: Double, offsetMs: Double) {
        self.point = point
        self.progress = progress
        self.offsetMs = offsetMs
    }
}

/// Pure deterministic cubic-bezier pointer trajectory planner for `Desktop` posture.
///
/// Produces smooth, human-readable pointer arcs perpendicular to the travel vector with cubic
/// ease-in-out timing and clamped durations (`80ms ... 450ms`) so the user always sees where
/// Ari is heading with comfortable reaction time to move the mouse or Double-Esc.
public enum DesktopClickPacing {
    public static let minDurationMs: Double = 80.0
    public static let maxDurationMs: Double = 450.0
    public static let minDragDurationMs: Double = 50.0
    public static let maxDragDurationMs: Double = 5000.0
    public static let minSteps: Int = 6
    public static let maxSteps: Int = 60
    public static let maxDragSteps: Int = 120

    /// Clamps a requested trajectory duration to `[80ms, 450ms]`, falling back cleanly on non-finite input.
    public static func clampDurationMs(_ rawMs: Double) -> Double {
        guard rawMs.isFinite else { return 220.0 }
        return max(minDurationMs, min(maxDurationMs, rawMs))
    }

    /// Clamps an explicit drag duration to `[50ms, 5000ms]` matching the Host `drag` schema.
    public static func clampDragDurationMs(_ rawMs: Double) -> Double {
        guard rawMs.isFinite else { return 260.0 }
        return max(minDragDurationMs, min(maxDragDurationMs, rawMs))
    }

    /// Plans a paced drag trajectory with explicit duration clamped to `[50ms, 5000ms]` (matching Host schema).
    public static func planDragTrajectory(
        from start: CGPoint,
        to end: CGPoint,
        durationMs: Double? = nil,
        steps: Int? = nil
    ) -> [DesktopTrajectoryPoint] {
        let resolvedDuration = durationMs.map(clampDragDurationMs) ?? defaultDurationMs(from: start, to: end)
        let autoSteps = Int((resolvedDuration / 16.0).rounded())
        let resolvedSteps: Int
        if let explicitSteps = steps {
            resolvedSteps = max(2, min(maxDragSteps, explicitSteps))
        } else {
            resolvedSteps = max(minSteps, min(maxDragSteps, autoSteps))
        }
        return buildTrajectory(
            from: start,
            to: end,
            resolvedDuration: resolvedDuration,
            stepCount: resolvedSteps
        )
    }

    /// Computes a natural default duration scaled by Euclidean travel distance in points, clamped to `[80ms, 450ms]`.
    public static func defaultDurationMs(from start: CGPoint, to end: CGPoint) -> Double {
        let dx = Double(end.x - start.x)
        let dy = Double(end.y - start.y)
        let dist = hypot(dx, dy)
        guard dist.isFinite else { return minDurationMs }
        // ~80ms for very short moves, smoothly scaling up to 450ms across large displays (~1400pt+)
        let raw = 90.0 + dist * 0.24
        return clampDurationMs(raw)
    }

    /// Standard cubic ease-in-out curve mapping linear `u ∈ [0, 1]` to eased `t ∈ [0, 1]`.
    public static func cubicEaseInOut(_ u: Double) -> Double {
        let clamped = max(0.0, min(1.0, u.isFinite ? u : 0.0))
        if clamped < 0.5 {
            return 4.0 * clamped * clamped * clamped
        }
        let inv = -2.0 * clamped + 2.0
        return 1.0 - (inv * inv * inv) * 0.5
    }

    /// Plans a smooth cubic-bezier pointer path from `from` to `to`.
    ///
    /// Guarantees:
    /// - Always starts at exact `from` (`progress == 0`, `offsetMs == 0`) and ends at exact `to`
    ///   (`progress == 1`, `offsetMs == clampedDurationMs`).
    /// - Monotonically increasing `progress` and `offsetMs`.
    /// - Subtle perpendicular arc proportional to distance (capped at `36pt`) for legibility without wild overshoot.
    public static func planTrajectory(
        from start: CGPoint,
        to end: CGPoint,
        durationMs: Double? = nil,
        steps: Int? = nil
    ) -> [DesktopTrajectoryPoint] {
        let safeStart = CGPoint(
            x: start.x.isFinite ? start.x : 0,
            y: start.y.isFinite ? start.y : 0
        )
        let safeEnd = CGPoint(
            x: end.x.isFinite ? end.x : safeStart.x,
            y: end.y.isFinite ? end.y : safeStart.y
        )

        let resolvedDuration = durationMs.map(clampDurationMs) ?? defaultDurationMs(from: safeStart, to: safeEnd)
        let autoSteps = Int((resolvedDuration / 12.0).rounded())
        let stepCount: Int
        if let explicitSteps = steps {
            stepCount = max(2, min(maxSteps, explicitSteps))
        } else {
            stepCount = max(minSteps, min(maxSteps, autoSteps))
        }

        return buildTrajectory(
            from: safeStart,
            to: safeEnd,
            resolvedDuration: resolvedDuration,
            stepCount: stepCount
        )
    }

    private static func buildTrajectory(
        from start: CGPoint,
        to end: CGPoint,
        resolvedDuration: Double,
        stepCount: Int
    ) -> [DesktopTrajectoryPoint] {
        let safeStart = CGPoint(
            x: start.x.isFinite ? start.x : 0,
            y: start.y.isFinite ? start.y : 0
        )
        let safeEnd = CGPoint(
            x: end.x.isFinite ? end.x : safeStart.x,
            y: end.y.isFinite ? end.y : safeStart.y
        )
        let dx = Double(safeEnd.x - safeStart.x)
        let dy = Double(safeEnd.y - safeStart.y)
        let dist = hypot(dx, dy)

        if dist < 0.5 {
            return [
                DesktopTrajectoryPoint(point: safeStart, progress: 0.0, offsetMs: 0.0),
                DesktopTrajectoryPoint(point: safeEnd, progress: 1.0, offsetMs: resolvedDuration)
            ]
        }

        // Unit perpendicular normal choosing a calm upward/natural arc direction
        let nx = -dy / dist
        let ny = dx / dist
        let arcSign: Double = (ny <= 0) ? 1.0 : -1.0
        let arcMagnitude = min(36.0, dist * 0.11) * arcSign

        let p0 = safeStart
        let p3 = safeEnd
        let p1 = CGPoint(
            x: Double(p0.x) + dx * 0.28 + nx * arcMagnitude * 0.85,
            y: Double(p0.y) + dy * 0.28 + ny * arcMagnitude * 0.85
        )
        let p2 = CGPoint(
            x: Double(p0.x) + dx * 0.72 + nx * arcMagnitude * 0.65,
            y: Double(p0.y) + dy * 0.72 + ny * arcMagnitude * 0.65
        )

        var waypoints: [DesktopTrajectoryPoint] = []
        waypoints.reserveCapacity(stepCount + 1)

        for i in 0...stepCount {
            if i == 0 {
                waypoints.append(DesktopTrajectoryPoint(point: p0, progress: 0.0, offsetMs: 0.0))
                continue
            }
            if i == stepCount {
                waypoints.append(DesktopTrajectoryPoint(point: p3, progress: 1.0, offsetMs: resolvedDuration))
                continue
            }
            let linearU = Double(i) / Double(stepCount)
            let t = cubicEaseInOut(linearU)
            let pt = evaluateCubicBezier(p0: p0, p1: p1, p2: p2, p3: p3, t: t)
            waypoints.append(DesktopTrajectoryPoint(
                point: pt,
                progress: t,
                offsetMs: linearU * resolvedDuration
            ))
        }

        return waypoints
    }

    private static func evaluateCubicBezier(
        p0: CGPoint,
        p1: CGPoint,
        p2: CGPoint,
        p3: CGPoint,
        t: Double
    ) -> CGPoint {
        let mt = 1.0 - t
        let mt2 = mt * mt
        let mt3 = mt2 * mt
        let t2 = t * t
        let t3 = t2 * t

        let x = mt3 * Double(p0.x)
            + 3.0 * mt2 * t * Double(p1.x)
            + 3.0 * mt * t2 * Double(p2.x)
            + t3 * Double(p3.x)
        let y = mt3 * Double(p0.y)
            + 3.0 * mt2 * t * Double(p1.y)
            + 3.0 * mt * t2 * Double(p2.y)
            + t3 * Double(p3.y)
        return CGPoint(x: x, y: y)
    }
}

// MARK: 2. Physical Human Yield Guard (`DesktopPhysicalYieldGuard`)

/// Pure state machine distinguishing Ari's synthetic events (tagged via session-rotated
/// `CGEventSource.userData`) from physical human mouse/keyboard input.
///
/// The instant physical human input is detected (`>= 6pt` mouse move, mouse click, or non-synthetic
/// keydown), the guard latches into a yielded state for `cooldownSec` (default `2.5s`) so the human
/// physically outranks Ari immediately and without cursor tug-of-war.
public struct DesktopPhysicalYieldGuard: Equatable, Sendable {
    public static let defaultCooldownSec: Double = 2.5
    public static let defaultMoveThresholdPt: Double = 6.0

    public private(set) var syntheticEventTag: Int64
    public var cooldownSec: Double
    public var moveThresholdPt: Double

    public private(set) var yieldedUntilSec: Double? = nil
    public private(set) var yieldCount: UInt64 = 0
    public private(set) var lastYieldReason: String? = nil
    public private(set) var lastSyntheticPointerPt: CGPoint? = nil
    public private(set) var lastPhysicalAnchorPt: CGPoint? = nil

    public init(
        syntheticEventTag: Int64,
        cooldownSec: Double = DesktopPhysicalYieldGuard.defaultCooldownSec,
        moveThresholdPt: Double = DesktopPhysicalYieldGuard.defaultMoveThresholdPt
    ) {
        self.syntheticEventTag = syntheticEventTag
        self.cooldownSec = max(0.1, cooldownSec.isFinite ? cooldownSec : Self.defaultCooldownSec)
        self.moveThresholdPt = max(1.0, moveThresholdPt.isFinite ? moveThresholdPt : Self.defaultMoveThresholdPt)
    }

    public mutating func rotateSyntheticEventTag(_ newTag: Int64) {
        syntheticEventTag = newTag
    }

    /// Records the destination of a synthetic pointer move so tiny OS quantization around that point
    /// never triggers a false physical yield.
    public mutating func recordSyntheticPointerLocation(_ point: CGPoint) {
        guard point.x.isFinite && point.y.isFinite else { return }
        lastSyntheticPointerPt = point
        lastPhysicalAnchorPt = point
    }

    /// Returns `true` strictly when `userData` matches the current non-zero session-rotated synthetic tag.
    public func isSyntheticEvent(userData: Int64) -> Bool {
        syntheticEventTag != 0 && userData == syntheticEventTag
    }

    public func isYielded(at nowSec: Double) -> Bool {
        guard nowSec.isFinite, let until = yieldedUntilSec else { return false }
        return nowSec < until
    }

    /// Remaining cooldown in whole milliseconds (`0` when not yielded).
    public func remainingCooldownMs(at nowSec: Double) -> Int {
        guard nowSec.isFinite, let until = yieldedUntilSec else { return 0 }
        let rem = until - nowSec
        guard rem > 0 else { return 0 }
        return Int((rem * 1000.0).rounded(.up))
    }

    /// Observes a mouse movement event.
    /// - Ignores synthetic events matching `syntheticEventTag` (updating synthetic baseline).
    /// - Triggers immediate physical yield when displacement from the last synthetic/anchor point
    ///   meets or exceeds `moveThresholdPt` (`>= 6pt` default).
    @discardableResult
    public mutating func observeMouseMove(
        to point: CGPoint,
        userData: Int64,
        at nowSec: Double
    ) -> Bool {
        guard point.x.isFinite && point.y.isFinite, nowSec.isFinite else { return false }
        if isSyntheticEvent(userData: userData) {
            recordSyntheticPointerLocation(point)
            return false
        }

        let reference = lastSyntheticPointerPt ?? lastPhysicalAnchorPt
        guard let ref = reference else {
            lastPhysicalAnchorPt = point
            return false
        }

        let dist = hypot(Double(point.x - ref.x), Double(point.y - ref.y))
        if dist >= moveThresholdPt {
            lastPhysicalAnchorPt = point
            triggerYield(reason: "physical_mouse_move", at: nowSec)
            return true
        }
        return false
    }

    /// Observes a mouse click event. Any non-synthetic click yields immediately.
    @discardableResult
    public mutating func observeMouseClick(userData: Int64, at nowSec: Double) -> Bool {
        guard nowSec.isFinite else { return false }
        if isSyntheticEvent(userData: userData) {
            return false
        }
        triggerYield(reason: "physical_mouse_click", at: nowSec)
        return true
    }

    /// Observes a key-down event. Any non-synthetic key-down yields immediately.
    @discardableResult
    public mutating func observeKeyDown(userData: Int64, at nowSec: Double) -> Bool {
        guard nowSec.isFinite else { return false }
        if isSyntheticEvent(userData: userData) {
            return false
        }
        triggerYield(reason: "physical_key_down", at: nowSec)
        return true
    }

    /// Observes a modifier key (`flagsChanged`) event. Any non-synthetic modifier press yields immediately.
    @discardableResult
    public mutating func observeFlagsChanged(userData: Int64, at nowSec: Double) -> Bool {
        guard nowSec.isFinite else { return false }
        if isSyntheticEvent(userData: userData) {
            return false
        }
        triggerYield(reason: "physical_flags_changed", at: nowSec)
        return true
    }

    /// Observes a physical trackpad/mouse scroll wheel event. Any non-synthetic scroll yields immediately.
    @discardableResult
    public mutating func observeScrollWheel(userData: Int64, at nowSec: Double) -> Bool {
        guard nowSec.isFinite else { return false }
        if isSyntheticEvent(userData: userData) {
            return false
        }
        triggerYield(reason: "physical_scroll_wheel", at: nowSec)
        return true
    }

    /// Explicitly clears any active yield cooldown and resets pointer anchors so execution can resume.
    public mutating func reset() {
        yieldedUntilSec = nil
        lastYieldReason = nil
        lastSyntheticPointerPt = nil
        lastPhysicalAnchorPt = nil
    }

    /// Alias for explicit resume after human re-authorizes or cooldown expires.
    public mutating func resume() {
        yieldedUntilSec = nil
        lastYieldReason = nil
        lastPhysicalAnchorPt = nil
    }

    private mutating func triggerYield(reason: String, at nowSec: Double) {
        let effectiveCooldown = max(0.1, cooldownSec.isFinite ? cooldownSec : Self.defaultCooldownSec)
        let candidateUntil = nowSec + effectiveCooldown
        if let current = yieldedUntilSec {
            yieldedUntilSec = max(current, candidateUntil)
        } else {
            yieldedUntilSec = candidateUntil
        }
        yieldCount &+= 1
        lastYieldReason = reason
    }
}

// MARK: 3. Bidirectional Desktop Ink Buffer (`DesktopInkState`)

public struct DesktopInkPoint: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double
    public let timestampMs: Double

    public init(x: Double, y: Double, timestampMs: Double = 0) {
        self.x = x.isFinite ? x : 0
        self.y = y.isFinite ? y : 0
        self.timestampMs = timestampMs.isFinite ? timestampMs : 0
    }

    public init(point: CGPoint, timestampMs: Double = 0) {
        self.init(x: Double(point.x), y: Double(point.y), timestampMs: timestampMs)
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public struct DesktopInkStroke: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let rawPoints: [DesktopInkPoint]
    public let smoothedPoints: [DesktopInkPoint]
    public let boundingRectPt: CGRect

    public init(id: String, rawPoints: [DesktopInkPoint]) {
        self.id = id
        self.rawPoints = rawPoints
        let smoothed = DesktopInkState.smoothPoints(rawPoints)
        self.smoothedPoints = smoothed
        self.boundingRectPt = DesktopInkState.computeBoundingRect(of: smoothed.isEmpty ? rawPoints : smoothed)
    }
}

/// Pure, bounded freehand ink state storing smoothed monochrome desktop strokes, bounding rects,
/// monotonic `inkRevision`, and ripple absorption progress (`0...1`) into Ari's orb center.
public struct DesktopInkState: Equatable, Sendable {
    public static let maxStrokes: Int = 24
    public static let maxPointsPerStroke: Int = 512

    public private(set) var strokes: [DesktopInkStroke] = []
    public private(set) var activeStroke: DesktopInkStroke? = nil
    public private(set) var inkRevision: UInt64 = 0
    public private(set) var absorptionProgress: Double = 0.0
    public private(set) var absorptionTargetPt: CGPoint? = nil

    public init() {}

    public var isEmpty: Bool {
        strokes.isEmpty && activeStroke == nil
    }

    /// All committed strokes plus any in-progress stroke for live rendering.
    public var allRenderableStrokes: [DesktopInkStroke] {
        if let active = activeStroke {
            return strokes + [active]
        }
        return strokes
    }

    /// Combined global Quartz bounding rect across all committed and active strokes, or `nil` when empty.
    public var combinedBoundsGlobalPt: CGRect? {
        let all = allRenderableStrokes
        guard let first = all.first else { return nil }
        var unionRect = first.boundingRectPt
        for stroke in all.dropFirst() {
            unionRect = unionRect.union(stroke.boundingRectPt)
        }
        return unionRect
    }

    /// Starts a new freehand stroke at `point` (global Quartz points).
    @discardableResult
    public mutating func beginStroke(
        at point: CGPoint,
        timestampMs: Double = 0,
        id: String = "ink-\(UUID().uuidString.lowercased().prefix(8))"
    ) -> DesktopInkStroke {
        absorptionProgress = 0.0
        absorptionTargetPt = nil
        let initial = DesktopInkPoint(point: point, timestampMs: timestampMs)
        let stroke = DesktopInkStroke(id: id, rawPoints: [initial])
        activeStroke = stroke
        return stroke
    }

    /// Appends a point to the active stroke, filtering sub-pixel jitter and capping at `maxPointsPerStroke`.
    public mutating func appendPoint(_ point: CGPoint, timestampMs: Double = 0) {
        guard let current = activeStroke else { return }
        guard point.x.isFinite && point.y.isFinite else { return }
        guard current.rawPoints.count < Self.maxPointsPerStroke else { return }

        if let last = current.rawPoints.last {
            let dist = hypot(Double(point.x) - last.x, Double(point.y) - last.y)
            if dist < 1.25 {
                return
            }
        }
        var updated = current.rawPoints
        updated.append(DesktopInkPoint(point: point, timestampMs: timestampMs))
        activeStroke = DesktopInkStroke(id: current.id, rawPoints: updated)
    }

    /// Commits the active stroke into the bounded stroke ring (`maxStrokes`) and increments `inkRevision`.
    @discardableResult
    public mutating func endStroke() -> DesktopInkStroke? {
        guard let finished = activeStroke else { return nil }
        activeStroke = nil
        strokes.append(finished)
        while strokes.count > Self.maxStrokes {
            strokes.removeFirst()
        }
        inkRevision &+= 1
        return finished
    }

    /// Discards the in-progress stroke without committing it (e.g. stray clicks with < 3 points).
    public mutating func discardActiveStroke() {
        activeStroke = nil
    }

    /// Updates ripple absorption animation progress (`0.0 ... 1.0`) toward Ari's orb center.
    public mutating func setAbsorption(progress: Double, targetOrbCenter: CGPoint? = nil) {
        let clamped = max(0.0, min(1.0, progress.isFinite ? progress : 0.0))
        absorptionProgress = clamped
        if let targetOrbCenter, targetOrbCenter.x.isFinite, targetOrbCenter.y.isFinite {
            absorptionTargetPt = targetOrbCenter
        }
    }

    /// Instantly clears all strokes and active drawing state, bumping `inkRevision` if non-empty.
    public mutating func clear() {
        let hadContent = !strokes.isEmpty || activeStroke != nil
        strokes.removeAll()
        activeStroke = nil
        absorptionProgress = 0.0
        absorptionTargetPt = nil
        if hadContent {
            inkRevision &+= 1
        }
    }
}

/// Pure, AppKit-free geometry & status helpers for Liquid Ink crop capture and deictic whispers.
public enum DesktopInkCropGeometry {
    public static let defaultPaddingPt: CGFloat = 96.0
    public static let defaultMinWidthPt: CGFloat = 320.0
    public static let defaultMinHeightPt: CGFloat = 220.0

    /// Computes a generous padded capture rect around `strokeBoundsGlobalPt`, enforcing minimum
    /// `minWidthPt × minHeightPt` dimensions and clamping strictly inside `screenBoundsGlobalPt`.
    public static func computePaddedCropRect(
        strokeBoundsGlobalPt: CGRect,
        screenBoundsGlobalPt: CGRect,
        paddingPt: CGFloat = defaultPaddingPt,
        minWidthPt: CGFloat = defaultMinWidthPt,
        minHeightPt: CGFloat = defaultMinHeightPt
    ) -> CGRect {
        let screen = screenBoundsGlobalPt.standardized
        guard screen.origin.x.isFinite,
              screen.origin.y.isFinite,
              screen.width.isFinite,
              screen.height.isFinite,
              screen.width > 0,
              screen.height > 0 else {
            return .zero
        }

        let stroke = strokeBoundsGlobalPt.standardized
        guard stroke.origin.x.isFinite,
              stroke.origin.y.isFinite,
              stroke.width.isFinite,
              stroke.height.isFinite else {
            let fallbackW = min(screen.width, max(1, minWidthPt))
            let fallbackH = min(screen.height, max(1, minHeightPt))
            return CGRect(
                x: screen.midX - fallbackW * 0.5,
                y: screen.midY - fallbackH * 0.5,
                width: fallbackW,
                height: fallbackH
            )
        }

        let pad = max(0, paddingPt.isFinite ? paddingPt : 0)
        let targetW = min(screen.width, max(stroke.width + pad * 2.0, max(1, minWidthPt)))
        let targetH = min(screen.height, max(stroke.height + pad * 2.0, max(1, minHeightPt)))

        let centerX = stroke.midX
        let centerY = stroke.midY

        let rawX = centerX - targetW * 0.5
        let rawY = centerY - targetH * 0.5

        let maxX = screen.maxX - targetW
        let maxY = screen.maxY - targetH
        let clampedX = min(max(rawX, screen.minX), maxX)
        let clampedY = min(max(rawY, screen.minY), maxY)

        return CGRect(x: clampedX, y: clampedY, width: targetW, height: targetH)
    }

    /// Computes aspect-preserving capture pixel dimensions capped at `maxEdgePx` (preventing
    /// ScreenCaptureKit letterboxing on 5K/6K displays when `scalesToFit = true`).
    public static func proportionalCaptureDimensions(
        frameSizePt: CGSize,
        backingScale: CGFloat,
        maxEdgePx: Int = 4096
    ) -> (width: Int, height: Int) {
        let safeScale = (backingScale.isFinite && backingScale > 0) ? backingScale : 1.0
        let safeW = (frameSizePt.width.isFinite && frameSizePt.width > 0) ? frameSizePt.width : 1.0
        let safeH = (frameSizePt.height.isFinite && frameSizePt.height > 0) ? frameSizePt.height : 1.0
        let nativeW = max(1, Int((safeW * safeScale).rounded()))
        let nativeH = max(1, Int((safeH * safeScale).rounded()))
        let cap = max(1, maxEdgePx)
        let longest = max(nativeW, nativeH)
        if longest <= cap {
            return (nativeW, nativeH)
        }
        let ratio = Double(cap) / Double(longest)
        return (
            width: max(1, Int((Double(nativeW) * ratio).rounded())),
            height: max(1, Int((Double(nativeH) * ratio).rounded()))
        )
    }

    /// Formats a calm 1-line status whisper for a completed Liquid Ink stroke and frozen AX snapshot.
    public static func statusNote(for snapshot: DesktopDeicticSnapshot) -> String {
        let cleanApp = snapshot.appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawTitle = snapshot.elementTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanTitle = (rawTitle == "[redacted]") ? "" : rawTitle

        if !cleanTitle.isEmpty && !cleanApp.isEmpty {
            let clippedTitle = cleanTitle.count > 36 ? String(cleanTitle.prefix(35)) + "…" : cleanTitle
            return "Pointed at \(clippedTitle) in \(cleanApp)"
        }
        if !cleanApp.isEmpty {
            return "Pointed in \(cleanApp)"
        }
        return "Ink attached to Ari"
    }
}

extension DesktopInkState {

    /// Applies 3-point weighted moving-average smoothing plus Catmull-Rom midpoint refinement while
    /// preserving exact start and end coordinates.
    public static func smoothPoints(_ points: [DesktopInkPoint]) -> [DesktopInkPoint] {
        guard points.count >= 3 else { return points }

        // Pass 1: 3-point Gaussian-like moving average `[0.25, 0.5, 0.25]` preserving endpoints.
        var avg: [DesktopInkPoint] = []
        avg.reserveCapacity(points.count)
        avg.append(points[0])
        for i in 1..<(points.count - 1) {
            let pPrev = points[i - 1]
            let pCurr = points[i]
            let pNext = points[i + 1]
            let sx = 0.25 * pPrev.x + 0.5 * pCurr.x + 0.25 * pNext.x
            let sy = 0.25 * pPrev.y + 0.5 * pCurr.y + 0.25 * pNext.y
            avg.append(DesktopInkPoint(x: sx, y: sy, timestampMs: pCurr.timestampMs))
        }
        avg.append(points[points.count - 1])

        // Pass 2: Catmull-Rom midpoint subdivision for fluid curves (bounded so point count stays light).
        guard avg.count >= 4, avg.count <= 256 else { return avg }
        var refined: [DesktopInkPoint] = []
        refined.reserveCapacity(avg.count * 2 - 1)
        refined.append(avg[0])

        for i in 0..<(avg.count - 1) {
            let p0 = avg[max(0, i - 1)]
            let p1 = avg[i]
            let p2 = avg[i + 1]
            let p3 = avg[min(avg.count - 1, i + 2)]

            // Catmull-Rom at t = 0.5
            let mx = 0.5 * ((2.0 * p1.x)
                + (-p0.x + p2.x) * 0.5
                + (2.0 * p0.x - 5.0 * p1.x + 4.0 * p2.x - p3.x) * 0.25
                + (-p0.x + 3.0 * p1.x - 3.0 * p2.x + p3.x) * 0.125)
            let my = 0.5 * ((2.0 * p1.y)
                + (-p0.y + p2.y) * 0.5
                + (2.0 * p0.y - 5.0 * p1.y + 4.0 * p2.y - p3.y) * 0.25
                + (-p0.y + 3.0 * p1.y - 3.0 * p2.y + p3.y) * 0.125)
            let mt = 0.5 * (p1.timestampMs + p2.timestampMs)
            refined.append(DesktopInkPoint(x: mx, y: my, timestampMs: mt))
            refined.append(p2)
        }
        return refined
    }

    public static func computeBoundingRect(of points: [DesktopInkPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for pt in points.dropFirst() {
            if pt.x < minX { minX = pt.x }
            if pt.x > maxX { maxX = pt.x }
            if pt.y < minY { minY = pt.y }
            if pt.y > maxY { maxY = pt.y }
        }
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }
}

// MARK: 4. Deictic Pointer+Ink Freeze & `<1ms` Local Reflex Matcher

/// Frozen deictic target context captured at the exact millisecond of speech onset or ink stroke start.
public struct DesktopDeicticSnapshot: Equatable, Sendable, Codable {
    public let capturedAtMs: Double
    public let pointerGlobalPt: CGPoint
    public let windowId: UInt32?
    public let appName: String?
    public let bundleId: String?
    public let elementRole: String?
    public let elementTitle: String?
    public let inkRevision: UInt64
    public let strokeBoundsGlobalPt: CGRect?

    public init(
        capturedAtMs: Double,
        pointerGlobalPt: CGPoint,
        windowId: UInt32? = nil,
        appName: String? = nil,
        bundleId: String? = nil,
        elementRole: String? = nil,
        elementTitle: String? = nil,
        inkRevision: UInt64 = 0,
        strokeBoundsGlobalPt: CGRect? = nil
    ) {
        self.capturedAtMs = capturedAtMs.isFinite ? capturedAtMs : 0
        self.pointerGlobalPt = CGPoint(
            x: pointerGlobalPt.x.isFinite ? pointerGlobalPt.x : 0,
            y: pointerGlobalPt.y.isFinite ? pointerGlobalPt.y : 0
        )
        self.windowId = windowId
        self.appName = appName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bundleId = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.elementRole = elementRole?.trimmingCharacters(in: .whitespacesAndNewlines)
        // Defense-in-depth: never store raw title if role is secure
        if DesktopTargetDenylist.isSecureRole(elementRole) {
            self.elementTitle = "[redacted]"
        } else if let rawTitle = elementTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTitle.isEmpty {
            self.elementTitle = String(rawTitle.prefix(120))
        } else {
            self.elementTitle = nil
        }
        self.inkRevision = inkRevision
        self.strokeBoundsGlobalPt = strokeBoundsGlobalPt
    }

    /// Compact, human-readable element summary for the Host RPC `deicticContext` wire field.
    public var elementSummary: String {
        var parts: [String] = []
        if let role = elementRole, !role.isEmpty {
            parts.append(role)
        }
        if let title = elementTitle, !title.isEmpty {
            parts.append("\"\(title)\"")
        }
        if let app = appName, !app.isEmpty {
            parts.append("in \(app)")
        }
        return parts.isEmpty ? "Desktop" : parts.joined(separator: " ")
    }

    /// Wire dictionary matching the Phase 3 cross-PR Host contract:
    /// `{ inkRevision, pointerX, pointerY, elementSummary }`.
    public var wireDictionary: [String: Any] {
        [
            "inkRevision": Int(inkRevision),
            "pointerX": Double(pointerGlobalPt.x),
            "pointerY": Double(pointerGlobalPt.y),
            "elementSummary": elementSummary
        ]
    }
}

/// Pure container holding the latest frozen deictic pointer/AX/ink snapshot.
public struct DesktopDeicticFreeze: Equatable, Sendable {
    public private(set) var latestSnapshot: DesktopDeicticSnapshot? = nil

    public init(latestSnapshot: DesktopDeicticSnapshot? = nil) {
        self.latestSnapshot = latestSnapshot
    }

    @discardableResult
    public mutating func freeze(_ snapshot: DesktopDeicticSnapshot) -> DesktopDeicticSnapshot {
        latestSnapshot = snapshot
        return snapshot
    }

    public mutating func clear() {
        latestSnapshot = nil
    }
}

/// Deterministic local Swift reflex actions that resolve in `<1ms` without waiting for an LLM turn.
public enum DesktopLocalReflexAction: Equatable, Sendable {
    case emergencyStop
    case scroll(deltaY: Double)
    case openApp(name: String)
}

/// Deterministic `<1ms` local voice reflex matcher.
///
/// Matches unambiguous high-priority control reflexes (`stop` / `abort` / `cancel desktop`,
/// `scroll down` / `scroll up`, `open <AppName>`) while returning `nil` for regular conversational
/// prompts so normal agent turns are never hijacked.
public enum DesktopLocalReflexMatcher {
    public static let defaultScrollDeltaY: Double = 360.0

    private static let emergencyStopPhrases: Set<String> = [
        "stop",
        "abort",
        "halt",
        "freeze",
        "cancel desktop",
        "stop desktop",
        "stop desktop control",
        "stop control",
        "emergency stop",
        "ari stop",
        "stop ari",
        "hey ari stop"
    ]

    private static let scrollDownPhrases: Set<String> = [
        "scroll down",
        "scroll down more",
        "page down"
    ]

    private static let scrollUpPhrases: Set<String> = [
        "scroll up",
        "scroll up more",
        "page up"
    ]

    /// Words that indicate an "open ..." utterance is a conversational request rather than an app launch.
    private static let nonAppOpenLeadWords: Set<String> = [
        "a", "an", "the", "my", "this", "that", "these", "those",
        "it", "them", "up", "in", "on", "to", "for", "with", "pull",
        "pr", "issue", "file", "tab", "link", "url", "window", "modal",
        "dialog", "menu", "settings", "preferences"
    ]

    public static func match(_ utterance: String) -> DesktopLocalReflexAction? {
        let stripped = stripTrailingPunctuation(utterance)
        guard !stripped.isEmpty else { return nil }

        let words = stripped.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return nil }
        let rawNormalized = words.map { $0.lowercased() }.joined(separator: " ")

        // Stardive-style filler + immediate-stutter normalization for unambiguous stop/scroll reflexes
        // ("please stop", "stop stop stop", "um scroll down") without altering app names!
        let fillerWords: Set<String> = ["please", "ok", "okay", "now", "just", "um", "uh"]
        var dedupedWords: [String] = []
        for w in words.map({ $0.lowercased() }) where !fillerWords.contains(w) && w != dedupedWords.last {
            dedupedWords.append(w)
        }
        let cleanedNormalized = dedupedWords.joined(separator: " ")

        if emergencyStopPhrases.contains(rawNormalized) || emergencyStopPhrases.contains(cleanedNormalized) {
            return .emergencyStop
        }
        if scrollDownPhrases.contains(rawNormalized) || scrollDownPhrases.contains(cleanedNormalized) {
            return .scroll(deltaY: -defaultScrollDeltaY)
        }
        if scrollUpPhrases.contains(rawNormalized) || scrollUpPhrases.contains(cleanedNormalized) {
            return .scroll(deltaY: defaultScrollDeltaY)
        }

        // Match exact `"open <AppName>"` / `"launch <AppName>"` (1..3 concise words, no clauses)
        if words.count >= 2 && words.count <= 4 {
            let lead = words[0].lowercased()
            if lead == "open" || lead == "launch" {
                let candidateWords = Array(words.dropFirst())
                let lowerCandidateWords = candidateWords.map { $0.lowercased() }
                if let firstWord = lowerCandidateWords.first, nonAppOpenLeadWords.contains(firstWord) {
                    return nil
                }
                let forbiddenClauseWords: Set<String> = ["and", "then", "or", "to", "for", "with", "from", "please", "because"]
                if lowerCandidateWords.contains(where: { forbiddenClauseWords.contains($0) }) {
                    return nil
                }
                let appName = candidateWords.joined(separator: " ")
                guard appName.count >= 2 && appName.count <= 48 else { return nil }
                return .openApp(name: appName)
            }
        }

        return nil
    }

    private static func stripTrailingPunctuation(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let punct = CharacterSet(charactersIn: ".!?,;:\"'")
        return trimmed.trimmingCharacters(in: punct).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: 5. 6-Clock Sanitized Local Telemetry (`DesktopClockTelemetry`)

/// Pure 6-clock execution timing record for `~/Library/Logs/Superspace/desktop-clocks.jsonl`.
///
/// Hard privacy invariant: contains ONLY numeric timestamps, sanitized posture/action-type tokens,
/// and boolean outcomes — **ZERO PII, ZERO raw typed text, ZERO element titles, ZERO screenshots**.
public struct DesktopClockTelemetry: Equatable, Sendable, Codable {
    public let observeStartMs: Double
    public let frameCapturedMs: Double
    public let axSnapshotMs: Double
    public let rpcSentMs: Double
    public let actionStartMs: Double
    public let actionEndMs: Double
    public let posture: String
    public let actionType: String
    public let ok: Bool
    public let physicalYielded: Bool

    public init(
        observeStartMs: Double,
        frameCapturedMs: Double,
        axSnapshotMs: Double,
        rpcSentMs: Double,
        actionStartMs: Double,
        actionEndMs: Double,
        posture: String,
        actionType: String,
        ok: Bool,
        physicalYielded: Bool
    ) {
        self.observeStartMs = observeStartMs.isFinite ? observeStartMs : 0
        self.frameCapturedMs = frameCapturedMs.isFinite ? frameCapturedMs : 0
        self.axSnapshotMs = axSnapshotMs.isFinite ? axSnapshotMs : 0
        self.rpcSentMs = rpcSentMs.isFinite ? rpcSentMs : 0
        self.actionStartMs = actionStartMs.isFinite ? actionStartMs : 0
        self.actionEndMs = actionEndMs.isFinite ? actionEndMs : 0
        self.posture = Self.sanitizePosture(posture)
        self.actionType = Self.sanitizeActionType(actionType)
        self.ok = ok
        self.physicalYielded = physicalYielded
    }

    private static let allowedPostures: Set<String> = [
        "guide", "app", "desktop"
    ]

    private static let allowedActionTypes: Set<String> = [
        "observe",
        "el_press", "el_type", "el_focus", "scroll",
        "wait_for_change", "assert_text", "wait",
        "callout", "request_focus_escalation", "scripting",
        "move", "click", "double", "drag", "type", "press", "hold", "release", "confirm"
    ]

    /// Serializes a compact single-line JSONL record (no embedded newlines, sorted keys).
    public func toJSONLine() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              let raw = String(data: data, encoding: .utf8) else {
            return nil
        }
        return raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
    }

    /// Strict posture allowlist so arbitrary text can NEVER leak into telemetry.
    private static func sanitizePosture(_ raw: String) -> String {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedPostures.contains(token) ? token : "unknown"
    }

    /// Strict action-type allowlist so arbitrary typed text or titles can NEVER leak into telemetry.
    private static func sanitizeActionType(_ raw: String) -> String {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allowedActionTypes.contains(token) ? token : "unknown"
    }
}
