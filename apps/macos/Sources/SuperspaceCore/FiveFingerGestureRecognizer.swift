import Foundation

// MARK: - 5-Finger Trackpad Exposé Gesture Recognizer (AppKit-Free, Unit-Testable)

/// A single normalized trackpad finger contact (`x`, `y` in `0...1`).
public struct FiveFingerTouchPoint: Equatable, Sendable {
    public let x: Float
    public let y: Float

    public init(x: Float, y: Float) {
        self.x = x
        self.y = y
    }
}

/// High-level state transitions emitted by `FiveFingerGestureRecognizer`.
public enum FiveFingerGestureEvent: Equatable, Sendable {
    case none
    /// Five active fingers moved past deadzone and started scrubbing the OS Space.
    case began
    /// Live 1:1 scrub progress (`0.0` = spread out / desktop, `1.0` = pinched in / Space summoned).
    case changed(progress: Float, deltaRadius: Float)
    /// Gesture committed (`summon == true` = 5-finger pinch in to enter Space; `false` = 5-finger spread out to exit Space).
    case ended(summon: Bool, velocity: Float)
    /// Gesture released before threshold without committing; snap smoothly back to starting state.
    case cancelled
}

/// Pure geometric state machine recognizing global 5-finger Exposé pinch-in / spread-out gestures
/// with 1:1 continuous spring tracking, finger-lift hysteresis, and anti-bounce cooldown.
///
/// Gesture semantics (matching native macOS Exposé / Show Desktop muscle memory):
/// - **5-finger Pinch IN** (mean finger radius shrinks) -> `summon = true` (pull Superspace OS Space onto screen).
/// - **5-finger Spread OUT** (mean finger radius expands) -> `summon = false` (push OS Space away to macOS Desktop + Ambient Orb).
public struct FiveFingerGestureRecognizer: Sendable {
    public static let deadzoneRadius: Float = 0.014
    public static let commitRadiusThreshold: Float = 0.036
    public static let commitVelocityThreshold: Float = 0.24
    public static let fullTravelRadius: Float = 0.135
    public static let fingerDropGraceSeconds: Double = 0.12
    public static let postCommitCooldownSeconds: Double = 0.42

    private enum Phase {
        case idle
        case priming(frames: Int, lastRadius: Float, lastTimestamp: Double)
        case tracking(
            baselineRadius: Float,
            startSummon: Float,
            lastRadius: Float,
            lastTimestamp: Double,
            smoothedRadialVelocity: Float,
            isScrubbing: Bool,
            lastFiveFingerTime: Double
        )
    }

    private var phase: Phase = .idle
    private var cooldownUntil: Double = 0

    public init() {}

    public var isActivelyScrubbing: Bool {
        if case .tracking(_, _, _, _, _, let scrubbing, _) = phase {
            return scrubbing
        }
        return false
    }

    public mutating func reset() {
        phase = .idle
        cooldownUntil = 0
    }

    /// Computes mean Euclidean distance from the centroid of `points`.
    public static func meanRadialSpread(of points: [FiveFingerTouchPoint]) -> Float {
        guard !points.isEmpty else { return 0 }
        let invN = 1.0 / Float(points.count)
        var cx: Float = 0
        var cy: Float = 0
        for p in points {
            cx += p.x
            cy += p.y
        }
        cx *= invN
        cy *= invN

        var sumDist: Float = 0
        for p in points {
            let dx = p.x - cx
            let dy = p.y - cy
            sumDist += sqrt(dx * dx + dy * dy)
        }
        return sumDist * invN
    }

    /// Processes a single trackpad contact frame.
    /// - Parameters:
    ///   - activePoints: Currently touching fingers (typically `state == 3 || state == 4` from `MultitouchSupport`).
    ///   - timestamp: Monotonic timestamp in seconds.
    ///   - currentSummonPosition: Current OS Space summon position in `0...1` (`0` = desktop/ambient, `1` = Space summoned).
    public mutating func processFrame(
        activePoints: [FiveFingerTouchPoint],
        timestamp: Double,
        currentSummonPosition: Float
    ) -> FiveFingerGestureEvent {
        let count = activePoints.count

        // Ignore post-commit finger-lift tail until fingers drop to <=2 or cooldown expires
        if timestamp < cooldownUntil {
            if count == 0 {
                cooldownUntil = min(cooldownUntil, timestamp + 0.08)
            } else if count >= 4 {
                // Keep suppressing while the user's remaining fingers are still lifting off
                cooldownUntil = max(cooldownUntil, timestamp + 0.14)
            }
            phase = .idle
            return .none
        }

        switch phase {
        case .idle:
            guard count == 5 else { return .none }
            let r = Self.meanRadialSpread(of: activePoints)
            phase = .priming(frames: 1, lastRadius: r, lastTimestamp: timestamp)
            return .none

        case .priming(let frames, _, _):
            guard count == 5 else {
                phase = .idle
                return .none
            }
            let r = Self.meanRadialSpread(of: activePoints)
            if frames >= 1 {
                let startPos = max(0.0, min(1.0, currentSummonPosition))
                phase = .tracking(
                    baselineRadius: r,
                    startSummon: startPos,
                    lastRadius: r,
                    lastTimestamp: timestamp,
                    smoothedRadialVelocity: 0,
                    isScrubbing: false,
                    lastFiveFingerTime: timestamp
                )
            } else {
                phase = .priming(frames: frames + 1, lastRadius: r, lastTimestamp: timestamp)
            }
            return .none

        case .tracking(
            let baseline,
            let startSummon,
            let lastR,
            let lastT,
            let prevVel,
            let wasScrubbing,
            let lastFiveTime
        ):
            if count == 5 {
                let r = Self.meanRadialSpread(of: activePoints)
                let dt = max(1.0 / 240.0, min(0.10, timestamp - lastT))
                let instVel = (r - lastR) / Float(dt)
                let vel = prevVel * 0.55 + instVel * 0.45
                let deltaR = r - baseline

                if !wasScrubbing {
                    if abs(deltaR) < Self.deadzoneRadius {
                        phase = .tracking(
                            baselineRadius: baseline,
                            startSummon: startSummon,
                            lastRadius: r,
                            lastTimestamp: timestamp,
                            smoothedRadialVelocity: vel,
                            isScrubbing: false,
                            lastFiveFingerTime: timestamp
                        )
                        return .none
                    }
                    // Crossed deadzone: engage 1:1 live scrub
                    let adjustedDelta = deltaR - (deltaR > 0 ? Self.deadzoneRadius : -Self.deadzoneRadius)
                    let progress = max(0.0, min(1.0, startSummon - adjustedDelta / Self.fullTravelRadius))
                    phase = .tracking(
                        baselineRadius: baseline,
                        startSummon: startSummon,
                        lastRadius: r,
                        lastTimestamp: timestamp,
                        smoothedRadialVelocity: vel,
                        isScrubbing: true,
                        lastFiveFingerTime: timestamp
                    )
                    return .changed(progress: progress, deltaRadius: deltaR)
                } else {
                    let adjustedDelta = deltaR - (deltaR > 0 ? Self.deadzoneRadius : -Self.deadzoneRadius)
                    let progress = max(0.0, min(1.0, startSummon - adjustedDelta / Self.fullTravelRadius))
                    phase = .tracking(
                        baselineRadius: baseline,
                        startSummon: startSummon,
                        lastRadius: r,
                        lastTimestamp: timestamp,
                        smoothedRadialVelocity: vel,
                        isScrubbing: true,
                        lastFiveFingerTime: timestamp
                    )
                    return .changed(progress: progress, deltaRadius: deltaR)
                }
            }

            // Momentary 4-finger hysteresis during fast spread/pinch or staggered lift
            if count == 4 && (timestamp - lastFiveTime) <= Self.fingerDropGraceSeconds {
                return .none
            }

            // Gesture ended (fingers lifted)
            let finalDelta = lastR - baseline
            phase = .idle

            guard wasScrubbing || abs(finalDelta) >= Self.commitRadiusThreshold else {
                return .none
            }

            // Commit if displacement or release velocity crossed threshold
            let didCommitByDist = abs(finalDelta) >= Self.commitRadiusThreshold
            let didCommitByVel = abs(prevVel) >= Self.commitVelocityThreshold && abs(finalDelta) >= Self.deadzoneRadius
            if didCommitByDist || didCommitByVel {
                let effectiveSignal = didCommitByVel ? prevVel : finalDelta
                // Negative delta/velocity = fingers pinched IN -> summon Space (`true`)
                // Positive delta/velocity = fingers spread OUT -> dismiss Space to Desktop (`false`)
                let shouldSummon = effectiveSignal < 0
                let impulseVel = max(-10.0, min(10.0, -prevVel / Self.fullTravelRadius))
                cooldownUntil = timestamp + Self.postCommitCooldownSeconds
                return .ended(summon: shouldSummon, velocity: impulseVel)
            }

            return .cancelled
        }
    }
}
