import Foundation
import CoreGraphics
import simd

/// Interruptible 120Hz velocity-preserving damped harmonic spring (`F = -k(x - target) - c*v`).
///
/// Key guarantees for native Apple-grade feel:
/// - Changing `target` mid-flight NEVER resets `velocity` — momentum carries smoothly through reversals.
/// - Sub-stepped integration (<= 2ms internal substep) keeps stiff springs unconditionally stable even on frame drops.
/// - Supports direct 1:1 gesture tracking (`beginGesture` / `updateGesture` / `endGesture`) that measures
///   exponentially-smoothed gesture velocity and injects it seamlessly into the release spring.
public struct Spring1D {
    public var position: Double
    public var velocity: Double
    public var target: Double
    public var stiffness: Double
    public var damping: Double

    /// When true, a user gesture directly controls `position` and spring forces pause until release.
    public private(set) var isGestureDriven: Bool = false
    private var lastGestureTime: Double = 0

    public init(position: Double = 0, target: Double = 0, stiffness: Double = 280, damping: Double = 28) {
        self.position = position
        self.velocity = 0
        self.target = target
        self.stiffness = stiffness
        self.damping = damping
    }

    /// Creates a spring parameterized by intuitive perceptual `response` (seconds) and `dampingFraction` (zeta).
    public static func apple(response: Double = 0.36, dampingFraction: Double = 0.86, initial: Double = 0) -> Spring1D {
        let omega = (2.0 * .pi) / max(response, 0.05)
        let k = omega * omega
        let c = 2.0 * dampingFraction * omega
        return Spring1D(position: initial, target: initial, stiffness: k, damping: c)
    }

    /// Interruptible retarget: keeps exact current position & velocity intact.
    public mutating func animate(to newTarget: Double, impulseVelocity: Double? = nil) {
        isGestureDriven = false
        target = newTarget
        if let v = impulseVelocity {
            velocity = v
        }
    }

    public mutating func snap(to value: Double) {
        isGestureDriven = false
        position = value
        target = value
        velocity = 0
    }

    public mutating func beginGesture(timestamp: Double) {
        isGestureDriven = true
        lastGestureTime = timestamp
        // Preserve existing velocity if interrupting an active spring mid-flight!
    }

    /// Direct 1:1 gesture tracking with rubber-banding beyond `[minVal, maxVal]` and EMA velocity tracking.
    public mutating func trackGesture(delta: Double, timestamp: Double, minVal: Double = 0.0, maxVal: Double = 1.0) {
        if !isGestureDriven {
            beginGesture(timestamp: timestamp)
        }
        let dt = max(0.002, min(0.05, timestamp - lastGestureTime))
        lastGestureTime = timestamp

        // Gentle bounded rubber-band resistance outside [minVal, maxVal] (capped at ±0.06 so
        // over-pinching never extrapolates overlays or feels sluggish snapping back).
        let resistance: Double
        if (position < minVal && delta < 0) || (position > maxVal && delta > 0) {
            resistance = 0.22
        } else {
            resistance = 1.0
        }
        let applied = delta * resistance
        let maxOvershoot = 0.06
        position = max(minVal - maxOvershoot, min(maxVal + maxOvershoot, position + applied))

        let instVel = applied / dt
        // Smooth velocity slightly to filter trackpad quantization while staying ultra-responsive
        velocity = velocity * 0.42 + instVel * 0.58
    }

    /// Releases the gesture and launches the spring toward the predicted target using preserved release velocity.
    public mutating func endGesture(snapTargets: (Double, Double) = (0.0, 1.0), velocityProjectionSec: Double = 0.14) -> Double {
        isGestureDriven = false
        let projected = position + velocity * velocityProjectionSec
        let mid = (snapTargets.0 + snapTargets.1) * 0.5
        let chosen = projected >= mid ? snapTargets.1 : snapTargets.0
        target = chosen
        // Clamp extreme trackpad flick velocity to keep motion sculptural
        velocity = max(-9.0, min(9.0, velocity))
        return chosen
    }

    public var isSettled: Bool {
        if isGestureDriven { return false }
        return abs(position - target) < 0.0004 && abs(velocity) < 0.0008
    }

    /// Advances the damped harmonic oscillator by `dt` seconds using sub-stepped semi-implicit Euler.
    public mutating func step(dt: Double) {
        guard !isGestureDriven else { return }
        if isSettled {
            position = target
            velocity = 0
            return
        }
        let clampedDt = min(max(dt, 0.0), 0.05)
        let maxSubstep = 0.002 // <= 2ms substep for rock-solid stability at any Hz
        let steps = max(1, Int(ceil(clampedDt / maxSubstep)))
        let h = clampedDt / Double(steps)

        for _ in 0..<steps {
            let displacement = position - target
            let accel = -stiffness * displacement - damping * velocity
            velocity += accel * h
            position += velocity * h
        }

        if isSettled {
            position = target
            velocity = 0
        }
    }
}

// MARK: - Dominant-Axis Trackpad Scroll Lock (ZeroKit Phase 2)

/// Dominant-axis lock for trackpad scroll gestures so diagonal swipes never jitter an orthogonal axis.
public enum ScrollAxisLock: Equatable, Sendable {
    case undecided
    case vertical
    case horizontal(zoneID: String)
}

/// Stateful, AppKit-free gesture axis-lock filter for trackpad scroll streams.
///
/// Behavior:
/// - Resets to `.undecided` on `.began`, `.cancelled`, or non-momentum discrete mouse-wheel events.
/// - Preserves the committed axis across `.ended` into macOS momentum (`isMomentum == true`).
/// - Once accumulated displacement crosses `thresholdPt` (default `4 pt`), locks to `.horizontal`
///   if `accumX >= accumY * dominanceRatio` (default `1.25`), or `.vertical` otherwise.
/// - Suppresses orthogonal jitter once locked (`vertical` zeroes `deltaX`, `horizontal` zeroes `deltaY`).
public struct ScrollAxisLockTracker: Equatable, Sendable {
    public private(set) var lock: ScrollAxisLock = .undecided
    private var accumX: Double = 0
    private var accumY: Double = 0
    public let thresholdPt: Double
    public let dominanceRatio: Double

    public init(thresholdPt: Double = 4.0, dominanceRatio: Double = 1.25) {
        self.thresholdPt = max(0.5, thresholdPt)
        self.dominanceRatio = max(1.0, dominanceRatio)
    }

    public mutating func reset() {
        lock = .undecided
        accumX = 0
        accumY = 0
    }

    public mutating func filter(
        deltaX: Double,
        deltaY: Double,
        hasPreciseDeltas: Bool,
        phase: TrackpadScrollGesturePhase,
        isMomentum: Bool,
        horizontalZoneID: String = "workspace"
    ) -> (deltaX: Double, deltaY: Double, lock: ScrollAxisLock) {
        // Discrete mouse wheels do not carry a multi-event touch gesture — pass straight through.
        if !hasPreciseDeltas {
            reset()
            return (deltaX, deltaY, .undecided)
        }

        if phase == .began {
            reset()
        } else if phase == .cancelled {
            reset()
            return (0, 0, .undecided)
        } else if phase == .none && !isMomentum {
            // Standalone non-momentum synthetic or scroll-wheel event: evaluate statelessly.
            reset()
        }

        if lock == .undecided {
            accumX += abs(deltaX)
            accumY += abs(deltaY)
            if max(accumX, accumY) >= thresholdPt {
                if accumX >= accumY * dominanceRatio {
                    lock = .horizontal(zoneID: horizontalZoneID)
                } else if accumY >= accumX * dominanceRatio || (accumX + accumY) >= thresholdPt * 2.5 {
                    // Require genuine horizontal dominance (>= dominanceRatio) before locking horizontal;
                    // ambiguous diagonal gestures (e.g. 5.1, 5.0) bias vertical so 1D vertical panes never stall.
                    lock = .vertical
                }
            }
        }

        switch lock {
        case .vertical:
            return (0, deltaY, .vertical)
        case .horizontal(let zoneID):
            return (deltaX, 0, .horizontal(zoneID: zoneID))
        case .undecided:
            // Before crossing the 4pt lock threshold, suppress minor cross-axis wobble if one axis leads.
            if abs(deltaX) > abs(deltaY) * dominanceRatio {
                return (deltaX, 0, .undecided)
            }
            return (0, deltaY, .undecided)
        }
    }
}

// MARK: - Spring-Damped Hover & Subtle Tilt Bank with 0 Hz Idle Pruning (ZeroKit Phase 2)

/// Per-element damped spring hover & subtle 2D pointer-tilt bank that automatically prunes
/// settled entries once they return to `0`, guaranteeing zero wasted CPU/GPU frames at idle (0 Hz).
public final class HoverAnimator {
    public struct ElementState {
        public var hover = Spring1D.apple(response: 0.16, dampingFraction: 0.88, initial: 0)
        public var tiltX = Spring1D.apple(response: 0.24, dampingFraction: 0.90, initial: 0)
        public var tiltY = Spring1D.apple(response: 0.24, dampingFraction: 0.90, initial: 0)

        public init() {}
    }

    private var states: [String: ElementState] = [:]

    public init() {}

    /// Number of currently tracked non-idle hover entries (returns `0` once all springs settle at rest).
    public var activeCount: Int { states.count }

    /// Updates targets for the currently hovered element (`hoveredID`) and returns all others to rest.
    public func update(hoveredID: String?, pointerPt: CGPoint?, rectsByID: [String: CGRect]) {
        for key in states.keys where key != hoveredID {
            states[key]?.hover.animate(to: 0)
            states[key]?.tiltX.animate(to: 0)
            states[key]?.tiltY.animate(to: 0)
        }
        if let id = hoveredID, let rect = rectsByID[id], rect.width > 1, rect.height > 1 {
            var st = states[id] ?? ElementState()
            st.hover.animate(to: 1)
            if let pt = pointerPt {
                let nx = max(-1.0, min(1.0, Double((pt.x - rect.midX) / (rect.width * 0.5))))
                let ny = max(-1.0, min(1.0, Double((pt.y - rect.midY) / (rect.height * 0.5))))
                st.tiltX.animate(to: nx)
                st.tiltY.animate(to: ny)
            }
            states[id] = st
        }
    }

    /// Advances all active springs by `dt` seconds, pruning settled rest-state entries for 0 Hz silence.
    /// Returns `true` if any spring is still animating and another frame is needed.
    @discardableResult
    public func step(dt: Double) -> Bool {
        guard !states.isEmpty else { return false }
        var anyActive = false
        var deadKeys: [String] = []
        for (key, var st) in states {
            st.hover.step(dt: dt)
            st.tiltX.step(dt: dt)
            st.tiltY.step(dt: dt)
            states[key] = st
            let settled = st.hover.isSettled && st.tiltX.isSettled && st.tiltY.isSettled
            if !settled {
                anyActive = true
            } else if st.hover.position < 0.001 {
                deadKeys.append(key)
            }
        }
        for k in deadKeys {
            states.removeValue(forKey: k)
        }
        return anyActive
    }

    public func hoverAmount(for id: String) -> Float {
        Float(states[id]?.hover.position ?? 0)
    }

    public func tiltNorm(for id: String) -> SIMD2<Float> {
        guard let st = states[id] else { return .zero }
        return SIMD2<Float>(Float(st.tiltX.position), Float(st.tiltY.position))
    }

    public func reset() {
        states.removeAll(keepingCapacity: false)
    }
}
