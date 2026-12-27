import Foundation
import CoreGraphics
import ZeroKitCore

// MARK: - 1. 12pt Magnetic Center / Edge Snap + 50ms-Cooldown Edge-Triggered Haptic Policy

/// Horizontal magnetic snap guide on the current display's visible frame.
public enum AmbientHorizontalSnapTarget: String, Equatable, Hashable, Sendable {
    case leftEdge
    case center
    case rightEdge
}

/// Vertical magnetic snap guide on the current display's visible frame.
public enum AmbientVerticalSnapTarget: String, Equatable, Hashable, Sendable {
    case topEdge
    case bottomEdge
}

/// Configuration for magnetic snapping & haptic rate limiting during floating Ambient Orb / Sky Capsule drag.
public struct AmbientMagneticSnapPolicy: Equatable, Sendable {
    /// Maximum distance in points from a guide line that triggers magnetic snap (Linear-calibrated 12pt).
    public let thresholdPt: CGFloat
    /// Screen edge margin in points from `visibleFrame` edges.
    public let marginPt: CGFloat
    /// Minimum cooldown in seconds between consecutive alignment haptic ticks (50ms).
    public let hapticCooldownSec: Double

    public static let `default` = AmbientMagneticSnapPolicy(
        thresholdPt: 12.0,
        marginPt: 16.0,
        hapticCooldownSec: 0.050
    )

    public init(
        thresholdPt: CGFloat = 12.0,
        marginPt: CGFloat = 16.0,
        hapticCooldownSec: Double = 0.050
    ) {
        self.thresholdPt = max(0, thresholdPt)
        self.marginPt = max(0, marginPt)
        self.hapticCooldownSec = max(0, hapticCooldownSec)
    }
}

/// Output of one magnetic snap evaluation during ambient capsule dragging.
public struct AmbientMagneticSnapResult: Equatable, Sendable {
    /// Final capsule center in flipped screen-local coordinates (`(0,0)` = top-left of `screenFrame`).
    public let snappedCenter: CGPoint
    /// Normalized `[0...1]` ambient anchor matching `SceneBuilder.computeAmbientCapsuleRect`.
    public let normalizedAnchor: AmbientAnchorPoint
    /// Active horizontal snap guide, if within `thresholdPt`.
    public let horizontalTarget: AmbientHorizontalSnapTarget?
    /// Active vertical snap guide, if within `thresholdPt`.
    public let verticalTarget: AmbientVerticalSnapTarget?
    /// `true` strictly once on entering a new snap target when the `>= 50ms` haptic cooldown has elapsed.
    public let shouldTriggerHaptic: Bool

    public init(
        snappedCenter: CGPoint,
        normalizedAnchor: AmbientAnchorPoint,
        horizontalTarget: AmbientHorizontalSnapTarget?,
        verticalTarget: AmbientVerticalSnapTarget?,
        shouldTriggerHaptic: Bool
    ) {
        self.snappedCenter = snappedCenter
        self.normalizedAnchor = normalizedAnchor
        self.horizontalTarget = horizontalTarget
        self.verticalTarget = verticalTarget
        self.shouldTriggerHaptic = shouldTriggerHaptic
    }
}

/// Pure, AppKit-free state machine that computes 12pt magnetic snapping to the current display's
/// `visibleFrame` horizontal center (`visibleFrame.midX`) and margin edges (`minX + margin`,
/// `maxX - margin`, `minY + margin`, `maxY - margin`) and enforces an edge-triggered,
/// `>= 50ms`-cooldown haptic tick policy so dragging never buzzes continuously.
public struct AmbientMagneticSnapTracker: Equatable, Sendable {
    public let policy: AmbientMagneticSnapPolicy
    public private(set) var lastHorizontalTarget: AmbientHorizontalSnapTarget? = nil
    public private(set) var lastVerticalTarget: AmbientVerticalSnapTarget? = nil
    public private(set) var lastHapticTimestamp: Double? = nil

    public init(policy: AmbientMagneticSnapPolicy = .default) {
        self.policy = policy
    }

    /// Clears active snap target edges between drags while preserving `lastHapticTimestamp`
    /// so the strict `>= 50ms` haptic cooldown is enforced even across rapid consecutive drags.
    public mutating func reset() {
        lastHorizontalTarget = nil
        lastVerticalTarget = nil
    }

    /// Resets both active snap target edges and the haptic cooldown timestamp.
    public mutating func resetIncludingCooldown() {
        lastHorizontalTarget = nil
        lastVerticalTarget = nil
        lastHapticTimestamp = nil
    }

    /// Evaluates magnetic snapping for an ambient drag event.
    ///
    /// - Parameters:
    ///   - localFlippedPt: Pointer location in flipped screen-local coordinates (`(0,0)` at top-left of `screenFrame`).
    ///   - screenFrame: Full display frame in AppKit coordinates (origin bottom-left).
    ///   - visibleFrame: Display visible frame in AppKit coordinates (excluding menu bar & Dock).
    ///     If empty or invalid, falls back to `screenFrame`.
    ///   - capsuleSize: Dimensions of the floating orb / mini capsule being dragged.
    ///   - centerOffset: Grab offset from capsule center at drag start.
    ///   - safeAreaTop: Top hardware safe-area inset (e.g. notch) in points.
    ///   - safeAreaBottom: Bottom hardware safe-area inset in points.
    ///   - now: Monotonic timestamp in seconds (e.g. `CACurrentMediaTime()`).
    public mutating func update(
        localFlippedPt: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        capsuleSize: CGSize,
        centerOffset: CGPoint = .zero,
        safeAreaTop: CGFloat = 0,
        safeAreaBottom: CGFloat = 0,
        now: Double
    ) -> AmbientMagneticSnapResult {
        let W = max(1.0, screenFrame.width.isFinite ? screenFrame.width : 1.0)
        let H = max(1.0, screenFrame.height.isFinite ? screenFrame.height : 1.0)
        let capW = max(0.0, capsuleSize.width.isFinite ? capsuleSize.width : 44.0)
        let capH = max(0.0, capsuleSize.height.isFinite ? capsuleSize.height : 44.0)
        let safeTop = max(0.0, safeAreaTop.isFinite ? safeAreaTop : 0.0)
        let safeBottom = max(0.0, safeAreaBottom.isFinite ? safeAreaBottom : 0.0)
        let margin = policy.marginPt
        let threshold = policy.thresholdPt
        let ox = centerOffset.x.isFinite ? centerOffset.x : 0.0
        let oy = centerOffset.y.isFinite ? centerOffset.y : 0.0
        let px = localFlippedPt.x.isFinite ? localFlippedPt.x : W * 0.5
        let py = localFlippedPt.y.isFinite ? localFlippedPt.y : H * 0.5

        let effectiveVisible: CGRect = (visibleFrame.width > 1 && visibleFrame.height > 1
            && visibleFrame.minX.isFinite && visibleFrame.minY.isFinite
            && visibleFrame.maxX.isFinite && visibleFrame.maxY.isFinite)
            ? visibleFrame
            : screenFrame

        // Convert AppKit bottom-left visibleFrame into flipped top-left screen-local coordinates.
        let visMinX = effectiveVisible.minX - screenFrame.minX
        let visMaxX = effectiveVisible.maxX - screenFrame.minX
        let visMidX = effectiveVisible.midX - screenFrame.minX
        let visMinY = screenFrame.maxY - effectiveVisible.maxY // top of visible area (below menu bar)
        let visMaxY = screenFrame.maxY - effectiveVisible.minY // bottom of visible area (above Dock)

        // Match clamping bounds used by `SceneBuilder.computeAmbientCapsuleRect`.
        let minCenterX = margin + capW * 0.5
        let maxCenterX = max(minCenterX, W - margin - capW * 0.5)
        let minCenterY = max(margin, safeTop + 12.0) + capH * 0.5
        let maxCenterY = max(minCenterY, H - max(margin, safeBottom + 12.0) - capH * 0.5)

        let rawCenterX = max(minCenterX, min(maxCenterX, px - ox))
        let rawCenterY = max(minCenterY, min(maxCenterY, py - oy))

        // Horizontal magnetic guides: visibleFrame.midX, visibleFrame.minX + margin, visibleFrame.maxX - margin
        let leftGuideX = max(minCenterX, min(maxCenterX, visMinX + margin + capW * 0.5))
        let centerGuideX = max(minCenterX, min(maxCenterX, visMidX))
        let rightGuideX = max(minCenterX, min(maxCenterX, visMaxX - margin - capW * 0.5))

        // Evaluate center first so equidistant ties prefer center.
        let hCandidates: [(AmbientHorizontalSnapTarget, CGFloat)] = [
            (.center, centerGuideX),
            (.leftEdge, leftGuideX),
            (.rightEdge, rightGuideX),
        ]
        var bestHTarget: AmbientHorizontalSnapTarget? = nil
        var bestHX: CGFloat = rawCenterX
        var bestHDist: CGFloat = threshold + 0.0001
        for (target, guideX) in hCandidates {
            let d = abs(rawCenterX - guideX)
            if d <= threshold && d < bestHDist {
                bestHDist = d
                bestHTarget = target
                bestHX = guideX
            }
        }

        // Vertical magnetic guides: visibleFrame.maxY - margin (flipped top) & visibleFrame.minY + margin (flipped bottom)
        let topGuideY = max(minCenterY, min(maxCenterY, visMinY + margin + capH * 0.5))
        let bottomGuideY = max(minCenterY, min(maxCenterY, visMaxY - margin - capH * 0.5))

        let vCandidates: [(AmbientVerticalSnapTarget, CGFloat)] = [
            (.topEdge, topGuideY),
            (.bottomEdge, bottomGuideY),
        ]
        var bestVTarget: AmbientVerticalSnapTarget? = nil
        var bestVY: CGFloat = rawCenterY
        var bestVDist: CGFloat = threshold + 0.0001
        for (target, guideY) in vCandidates {
            let d = abs(rawCenterY - guideY)
            if d <= threshold && d < bestVDist {
                bestVDist = d
                bestVTarget = target
                bestVY = guideY
            }
        }

        // Edge-triggered haptic with strict >= 50ms cooldown (never buzzes continuously while held in snap).
        let enteredHorizontal = (bestHTarget != nil && bestHTarget != lastHorizontalTarget)
        let enteredVertical = (bestVTarget != nil && bestVTarget != lastVerticalTarget)
        let enteredSnap = enteredHorizontal || enteredVertical
        let cooldownElapsed: Bool = {
            guard let prevTime = lastHapticTimestamp else { return true }
            return (now - prevTime) >= policy.hapticCooldownSec - 1e-9
        }()
        let shouldTriggerHaptic = enteredSnap && cooldownElapsed
        if shouldTriggerHaptic {
            lastHapticTimestamp = now
        }
        lastHorizontalTarget = bestHTarget
        lastVerticalTarget = bestVTarget

        let snappedCenter = CGPoint(x: bestHX, y: bestVY)
        let anchor = AmbientAnchorPoint(
            x: Double(max(0.0, min(1.0, bestHX / W))),
            y: Double(max(0.0, min(1.0, bestVY / H)))
        )
        return AmbientMagneticSnapResult(
            snappedCenter: snappedCenter,
            normalizedAnchor: anchor,
            horizontalTarget: bestHTarget,
            verticalTarget: bestVTarget,
            shouldTriggerHaptic: shouldTriggerHaptic
        )
    }
}

// MARK: - 2. Stage 2 Force Touch Proof Peek Latch (ZeroKitCore canonical)

/// Canonical edge-triggered Force Touch (`stage == 1 -> stage >= 2`) latch provided by `ZeroKitCore`.
public typealias ForceTouchStageLatch = ZeroKitCore.ForceTouchStageLatch

// MARK: - 3. Two-Finger Trackpad Fluid Swipe-Back Recognizer (ZeroKitCore canonical)

/// Canonical AppKit/UIKit-free scroll gesture phase provided by `ZeroKitCore`.
public typealias TrackpadScrollGesturePhase = ZeroKitCore.TrackpadScrollGesturePhase

/// Canonical two-finger rightward trackpad swipe-back recognizer provided by `ZeroKitCore`
/// (with normalized `progress` in `0...1` and Natural/Traditional scrolling support).
public typealias TrackpadSwipeBackRecognizer = ZeroKitCore.TrackpadSwipeBackRecognizer
