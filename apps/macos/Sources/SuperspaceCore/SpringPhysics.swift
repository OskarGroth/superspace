import Foundation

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
