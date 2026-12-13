import Foundation
import simd

/// Cognitive projection states inside Superspace's unified Liquid Glass sphere.
/// Every state shares one universal 3D spherical coordinate frame and transitions via
/// physical signed-distance field (SDF) morphing — never flat alpha cross-fades.
public enum LivingOrbProjection: Int, CaseIterable, Sendable {
    case calm = 0          // Equatorial pearl horizon
    case listening = 1     // Voice-reactive equatorial dispersion wave
    case thinking = 2      // 3D ferrofluid pearl condensation
    case exploring = 3     // Nebula silk dispersion ribbons
    case orchestrating = 4 // 3D depth-of-field orbital resonance
    case converging = 5    // Folded caustic prism convergence
    case needsYou = 6      // Molten amber heartbeat ripple
    case eyes = 7          // Superspace Companion pure luminous 3D eyes
    case progressArc = 8   // Liquid-glass radial progress horizon ring
    case lunarEclipse = 9  // Sculptural obsidian moon & diamond-ring corona
    case raindrop = 10     // Acoustic crystal surface interference ripples
    case helix = 11        // Twin braided 3D depth-of-field resonance helix

    /// Maps legacy 4-state `orbState` scalars (`0=calm, 1=working, 2=waiting, 3=voice`)
    /// onto semantic Living Glass Canvas projections.
    public static func fromLegacyOrbState(_ state: Float) -> LivingOrbProjection {
        switch Int(round(state)) {
        case 3: return .listening
        case 2: return .needsYou
        case 1: return .thinking
        default: return .calm
        }
    }
}

/// Superspace Companion pure luminous eye emotes (`LivingOrbProjection.eyes`).
public enum LivingOrbEmote: Int, CaseIterable, Sendable {
    case curious = 0
    case happy = 1
    case wink = 2
    case skeptical = 3
    case focused = 4
    case amazed = 5
    case sleepy = 6
    case love = 7
    case dizzy = 8
    case confused = 9
    case joyful = 10
}

/// A single timed beat inside a multi-beat Superspace Companion reaction choreography.
public struct LivingOrbBeat: Equatable, Sendable {
    public var projection: LivingOrbProjection
    public var emote: LivingOrbEmote
    public var duration: Float
    public var lookX: Float?
    public var lookY: Float?

    public init(
        projection: LivingOrbProjection,
        emote: LivingOrbEmote = .curious,
        duration: Float,
        lookX: Float? = nil,
        lookY: Float? = nil
    ) {
        self.projection = projection
        self.emote = emote
        self.duration = max(0.15, duration)
        self.lookX = lookX
        self.lookY = lookY
    }
}

/// Named multi-beat reaction arcs that bring the Living Glass Orb to life at key moments
/// without blocking high-priority runtime states (`listening`, `needsYou`, `working`).
public enum LivingOrbReaction: Equatable, Sendable {
    case turnSuccess
    case turnError
    case taskWink
    case userThanks
    case userAmazed
    case userSkeptical
    case userGreeting
    case userFocused
    case dizzyShake

    public var beats: [LivingOrbBeat] {
        switch self {
        case .turnSuccess:
            // 2-beat celebration: star-eyed amazement -> warm smile -> settles back
            return [
                LivingOrbBeat(projection: .eyes, emote: .amazed, duration: 1.05, lookX: 0.0, lookY: 0.18),
                LivingOrbBeat(projection: .eyes, emote: .happy, duration: 1.25, lookX: 0.0, lookY: 0.12)
            ]
        case .turnError:
            return [
                LivingOrbBeat(projection: .eyes, emote: .skeptical, duration: 1.55, lookX: 0.25, lookY: 0.10)
            ]
        case .taskWink:
            return [
                LivingOrbBeat(projection: .eyes, emote: .wink, duration: 1.25, lookX: -0.18, lookY: 0.08)
            ]
        case .userThanks:
            return [
                LivingOrbBeat(projection: .eyes, emote: .love, duration: 1.05, lookX: 0.0, lookY: 0.14),
                LivingOrbBeat(projection: .eyes, emote: .happy, duration: 0.90, lookX: 0.0, lookY: 0.10)
            ]
        case .userAmazed:
            return [
                LivingOrbBeat(projection: .eyes, emote: .amazed, duration: 1.05, lookX: 0.0, lookY: 0.16)
            ]
        case .userSkeptical:
            return [
                LivingOrbBeat(projection: .eyes, emote: .confused, duration: 1.15, lookX: 0.24, lookY: 0.10)
            ]
        case .userGreeting:
            return [
                LivingOrbBeat(projection: .eyes, emote: .wink, duration: 0.95, lookX: -0.12, lookY: 0.10)
            ]
        case .userFocused:
            return [
                LivingOrbBeat(projection: .eyes, emote: .focused, duration: 0.70, lookX: 0.0, lookY: -0.12)
            ]
        case .dizzyShake:
            return [
                LivingOrbBeat(projection: .eyes, emote: .dizzy, duration: 1.35, lookX: 0.0, lookY: 0.04),
                LivingOrbBeat(projection: .eyes, emote: .sleepy, duration: 0.60, lookX: 0.0, lookY: -0.10)
            ]
        }
    }
}

/// Zero-latency offline Tier-3 reflex classifiers for immediate user-prompt and tool-telemetry mapping.
public enum LivingOrbReflex {
    /// Classifies active tool names into the cleanest cognitive projection metaphor
    /// (`exploring` for search/read/web, `converging` for test/build/diff/lint, `thinking` otherwise).
    public static func workingProjection(
        toolNames: [String],
        hasConstellation: Bool
    ) -> LivingOrbProjection {
        let joined = toolNames.joined(separator: " ").lowercased()
        if !joined.isEmpty {
            let convergingTokens = ["test", "lint", "typecheck", "build", "verify", "diff", "check", "commit", "review"]
            if convergingTokens.contains(where: { joined.contains($0) }) {
                return .converging
            }
            let exploringTokens = ["search", "grep", "find", "glob", "read", "list", "web", "fetch", "browse", "inspect"]
            if exploringTokens.contains(where: { joined.contains($0) }) {
                return .exploring
            }
        }
        if hasConstellation {
            return .orchestrating
        }
        return .thinking
    }

    /// Lightweight offline lexical reflex on user-submitted prompts so the orb responds the
    /// millisecond the user sends a message (before the LLM even starts streaming).
    public static func reaction(forUserPrompt rawPrompt: String) -> LivingOrbReaction? {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // Short grateful / celebratory messages
        let thanksCues = ["thanks", "thank you", "thx", "ty!", "appreciate it", "cheers", "nice job", "great job", "love it", "love this"]
        if thanksCues.contains(where: { trimmed.contains($0) }) {
            return .userThanks
        }

        // Excited / amazed messages
        let amazedCues = ["awesome", "amazing", "woah", "whoa", "mind blown", "holy", "incredible", "perfect!"]
        if amazedCues.contains(where: { trimmed.contains($0) }) {
            return .userAmazed
        }

        // Skeptical / surprised / bug-questioning messages
        let skepticalCues = ["wtf", "wait what", "huh?", "are you sure", "why did", "broken again", "makes no sense"]
        if skepticalCues.contains(where: { trimmed.contains($0) }) {
            return .userSkeptical
        }

        // Brief direct greetings
        let greetingExact: Set<String> = ["hi", "hey", "hello", "yo", "sup", "good morning", "gm", "hi!", "hey!", "hello!"]
        if greetingExact.contains(trimmed) {
            return .userGreeting
        }

        // Focused lock-in cues
        let focusCues = ["debug", "fix this", "investigate", "audit", "deep dive", "ship it"]
        if focusCues.contains(where: { trimmed.contains($0) }) {
            return .userFocused
        }

        return nil
    }
}

/// GPU-ready snapshot of the Living Glass Canvas for a single frame.
/// Packs cleanly into the existing 96-byte `UIInstanceGPU` layout for `mode == 2`.
public struct LivingOrbParams: Equatable, Sendable {
    public var projA: LivingOrbProjection
    public var projB: LivingOrbProjection
    public var morph: Float            // 0..1 physical SDF morph progress from projA -> projB
    public var emoteA: LivingOrbEmote
    public var emoteB: LivingOrbEmote
    public var emoteMorph: Float       // 0..1 smooth eyelid/contour morph from emoteA -> emoteB
    public var headYaw: Float          // radians (3D spherical rotation Y)
    public var headPitch: Float        // radians (3D spherical rotation X)
    public var headRoll: Float         // radians (3D spherical rotation Z)
    public var blink: Float            // 0..1 explicit biological dual-lid blink (<0 = automatic shader cycle)
    public var eyeGazeX: Float         // -1..1 internal optical caustic gaze lead X
    public var eyeGazeY: Float         // -1..1 internal optical caustic gaze lead Y
    public var audioLevel: Float       // 0..1 live voice/audio amplitude

    public init(
        projA: LivingOrbProjection = .calm,
        projB: LivingOrbProjection = .calm,
        morph: Float = 1.0,
        emoteA: LivingOrbEmote = .curious,
        emoteB: LivingOrbEmote = .curious,
        emoteMorph: Float = 1.0,
        headYaw: Float = 0,
        headPitch: Float = 0,
        headRoll: Float = 0,
        blink: Float = -1.0,
        eyeGazeX: Float = 0,
        eyeGazeY: Float = 0,
        audioLevel: Float = 0
    ) {
        self.projA = projA
        self.projB = projB
        self.morph = morph
        self.emoteA = emoteA
        self.emoteB = emoteB
        self.emoteMorph = emoteMorph
        self.headYaw = headYaw
        self.headPitch = headPitch
        self.headRoll = headRoll
        self.blink = blink
        self.eyeGazeX = eyeGazeX
        self.eyeGazeY = eyeGazeY
        self.audioLevel = audioLevel
    }

    /// Convenience static configuration for a settled projection (no active morph).
    public static func steady(
        _ projection: LivingOrbProjection,
        emote: LivingOrbEmote = .curious,
        headYaw: Float = 0,
        headPitch: Float = 0,
        headRoll: Float = 0,
        blink: Float = 0,
        eyeGaze: SIMD2<Float> = .zero,
        audioLevel: Float = 0
    ) -> LivingOrbParams {
        LivingOrbParams(
            projA: projection,
            projB: projection,
            morph: 1.0,
            emoteA: emote,
            emoteB: emote,
            emoteMorph: 1.0,
            headYaw: headYaw,
            headPitch: headPitch,
            headRoll: headRoll,
            blink: blink,
            eyeGazeX: eyeGaze.x,
            eyeGazeY: eyeGaze.y,
            audioLevel: audioLevel
        )
    }

    /// Packs `emoteA`, `emoteB`, and `emoteMorph` losslessly into a single IEEE-754 float:
    /// `float(emoteA + emoteB * 16) + clamp(emoteMorph, 0, 0.999)`.
    public var packedEmote: Float {
        let a = max(0, min(15, emoteA.rawValue))
        let b = max(0, min(15, emoteB.rawValue))
        let frac = max(0.0, min(0.999, emoteMorph))
        return Float(a + b * 16) + frac
    }
}

/// Spring-driven 120Hz Living Glass Orb animator with 0Hz idle settle semantics.
/// Drives physical SDF projection morphing, 3D spherical head rotation, independent gaze lead,
/// multi-beat reaction choreography, cursor shake reflexes, anticipation blinks, and dual-lid blinking.
public final class LivingOrbAnimator {
    public private(set) var projA: LivingOrbProjection = .calm
    public private(set) var projB: LivingOrbProjection = .calm
    public private(set) var morph: Float = 1.0

    public private(set) var emoteA: LivingOrbEmote = .curious
    public private(set) var emoteB: LivingOrbEmote = .curious
    public private(set) var emoteMorph: Float = 1.0

    public private(set) var headYaw: Float = 0
    public private(set) var headPitch: Float = 0
    public private(set) var headRoll: Float = 0
    private var yawVel: Float = 0
    private var pitchVel: Float = 0
    private var rollVel: Float = 0

    public private(set) var eyeGazeX: Float = 0
    public private(set) var eyeGazeY: Float = 0
    private var gazeVelX: Float = 0
    private var gazeVelY: Float = 0

    private var targetLookX: Float = 0
    private var targetLookY: Float = 0
    public private(set) var blink: Float = 0
    private var blinkTimer: Float = 0
    private var nextBlinkIn: Float = 3.2

    // Choreography beat queue
    private var beatQueue: [LivingOrbBeat] = []
    private var activeBeat: LivingOrbBeat? = nil
    private var activeBeatRemaining: Float = 0

    // Playful cursor-shake reflex state
    private var lastSampleX: Float = 0
    private var lastSampleTime: Double = -10
    private var lastSampleDir: Float = 0
    private var shakeEnergy: Float = 0
    private var shakeCooldownUntil: Double = 0

    public init(initialProjection: LivingOrbProjection = .calm) {
        self.projA = initialProjection
        self.projB = initialProjection
    }

    public var hasActiveChoreography: Bool {
        activeBeat != nil || !beatQueue.isEmpty
    }

    /// Queues a choreographed reaction arc (replaces any lower-priority reaction in progress).
    public func playReaction(_ reaction: LivingOrbReaction) {
        playChoreography(reaction.beats)
    }

    /// Plays an ordered sequence of timed beats, automatically punctuating transitions with anticipation blinks.
    public func playChoreography(_ beats: [LivingOrbBeat]) {
        guard !beats.isEmpty else { return }
        beatQueue = Array(beats.dropFirst())
        activateBeat(beats[0])
    }

    /// Cancels any active reaction choreography (e.g. when a high-priority runtime state like `needsYou` or `listening` takes over).
    public func clearChoreography() {
        activeBeat = nil
        activeBeatRemaining = 0
        beatQueue.removeAll(keepingCapacity: true)
    }

    /// Sets the desired cognitive projection from runtime telemetry.
    /// High-priority states (`listening`, `needsYou`) immediately preempt reactions;
    /// calm/idle projections wait until an active celebration/reaction beat completes naturally.
    public func setTargetProjection(_ next: LivingOrbProjection, immediate: Bool = false) {
        if immediate {
            clearChoreography()
            projA = next
            projB = next
            morph = 1.0
            return
        }
        if hasActiveChoreography {
            if next == .listening || next == .needsYou {
                clearChoreography()
            } else {
                // Allow reaction beats (e.g., turnSuccess Amazed -> Happy) to finish smoothly before settling
                return
            }
        }
        applyProjectionTarget(next)
    }

    /// Sets the desired eye emote, triggering a brief anticipation blink on change.
    public func setTargetEmote(_ next: LivingOrbEmote, immediate: Bool = false) {
        if immediate {
            emoteA = next
            emoteB = next
            emoteMorph = 1.0
            return
        }
        guard next != emoteB else { return }
        emoteA = (emoteMorph >= 0.5) ? emoteB : emoteA
        emoteB = next
        emoteMorph = 0.0
        triggerAnticipationBlink()
    }

    /// Updates normalized gaze target in `[-1, 1]` relative to the orb center.
    public func setLookTarget(x: Float, y: Float) {
        targetLookX = max(-1.0, min(1.0, x))
        targetLookY = max(-1.0, min(1.0, y))
    }

    /// Records a pointer coordinate sample near the orb to detect playful rapid horizontal cursor shakes.
    /// Returns true if a dizzy reflex was triggered.
    @discardableResult
    public func recordPointerSample(normX: Float, normY: Float, time: Double, nearOrb: Bool) -> Bool {
        setLookTarget(x: normX, y: normY)
        let dt = time - lastSampleTime
        defer {
            lastSampleX = normX
            lastSampleTime = time
        }
        guard nearOrb, dt > 0.001, dt < 0.25 else {
            shakeEnergy = max(0, shakeEnergy - 0.35)
            lastSampleDir = 0
            return false
        }
        let dx = normX - lastSampleX
        let speed = abs(dx) / Float(dt)
        let dir: Float = dx > 0.015 ? 1.0 : (dx < -0.015 ? -1.0 : 0.0)
        if dir != 0 && lastSampleDir != 0 && dir != lastSampleDir && speed > 1.8 {
            shakeEnergy = min(2.0, shakeEnergy + 0.45)
        } else {
            shakeEnergy = max(0, shakeEnergy - Float(dt) * 1.4)
        }
        if dir != 0 { lastSampleDir = dir }

        if shakeEnergy >= 1.25 && time >= shakeCooldownUntil && !hasActiveChoreography {
            shakeEnergy = 0
            shakeCooldownUntil = time + 3.0
            playReaction(.dizzyShake)
            return true
        }
        return false
    }

    public func triggerAnticipationBlink() {
        if blinkTimer <= 0.001 {
            blinkTimer = 0.19
        }
    }

    /// True when all choreography beats, SDF morphs, emote blends, head springs, and blink impulses
    /// have settled so the native compositor can suspend cleanly to 0Hz idle.
    public var isSettled: Bool {
        if hasActiveChoreography { return false }
        if projA != projB && morph < 0.999 { return false }
        if emoteA != emoteB && emoteMorph < 0.999 { return false }
        if blinkTimer > 0.001 || blink > 0.004 { return false }
        let velMag = abs(yawVel) + abs(pitchVel) + abs(rollVel) + abs(gazeVelX) + abs(gazeVelY)
        if velMag > 0.01 { return false }
        let (effLookX, effLookY) = effectiveLookTarget
        let tgtYaw = effLookX * 0.42
        let tgtPitch = effLookY * 0.28
        let tgtRoll = desiredRoll(for: emoteB) + effLookX * 0.06
        if abs(headYaw - tgtYaw) > 0.005 || abs(headPitch - tgtPitch) > 0.005 || abs(headRoll - tgtRoll) > 0.005 {
            return false
        }
        return true
    }

    /// Advances choreography beats, SDF morphing, 2nd-order head/gaze springs, and biological blinks.
    public func step(dt rawDt: Double, audioLevel: Float = 0) {
        let dt = Float(max(0.0, min(rawDt, 1.0 / 24.0)))
        guard dt > 0 else { return }

        // 0. Advance active choreography beat queue
        if activeBeat != nil {
            activeBeatRemaining -= dt
            if activeBeatRemaining <= 0 {
                if !beatQueue.isEmpty {
                    let nextBeat = beatQueue.removeFirst()
                    activateBeat(nextBeat)
                } else {
                    activeBeat = nil
                    activeBeatRemaining = 0
                }
            }
        }

        // 1. Physical SDF morph progression (~0.72s cubic smooth curve)
        if projA != projB {
            morph = min(1.0, morph + dt / 0.72)
            if morph >= 1.0 {
                projA = projB
                morph = 1.0
            }
        }

        // 2. Smooth emote morph progression (~0.34s)
        if emoteA != emoteB {
            emoteMorph = min(1.0, emoteMorph + dt / 0.34)
            if emoteMorph >= 1.0 {
                emoteA = emoteB
                emoteMorph = 1.0
            }
        }

        // 3. 2nd-order spring physics: fast gaze lead (k=185) ahead of 3D head turn (k=68)
        let (effLookX, effLookY) = effectiveLookTarget
        let tgtYaw = effLookX * 0.42
        let tgtPitch = effLookY * 0.28
        let tgtRoll = desiredRoll(for: emoteB) + effLookX * 0.06
        stepSpring(pos: &headYaw, vel: &yawVel, target: tgtYaw, k: 68.0, d: 13.5, dt: dt)
        stepSpring(pos: &headPitch, vel: &pitchVel, target: tgtPitch, k: 68.0, d: 13.5, dt: dt)
        stepSpring(pos: &headRoll, vel: &rollVel, target: tgtRoll, k: 54.0, d: 12.0, dt: dt)

        stepSpring(pos: &eyeGazeX, vel: &gazeVelX, target: effLookX, k: 185.0, d: 21.0, dt: dt)
        stepSpring(pos: &eyeGazeY, vel: &gazeVelY, target: effLookY, k: 185.0, d: 21.0, dt: dt)

        // 4. Organic biological dual-lid blink cycle (active while Eyes projection is visible)
        if projB == .eyes || projA == .eyes {
            if blinkTimer > 0 {
                blinkTimer = max(0, blinkTimer - dt)
                let u = 1.0 - (blinkTimer / 0.19)
                if u < 0.38 {
                    let s = u / 0.38
                    blink = s * s * (3.0 - 2.0 * s)
                } else {
                    let s = (u - 0.38) / 0.62
                    blink = 1.0 - s * s * (3.0 - 2.0 * s)
                }
            } else {
                blink = 0
                nextBlinkIn -= dt
                if nextBlinkIn <= 0 {
                    blinkTimer = 0.19
                    nextBlinkIn = 3.4 + 1.8 * sin(Float(audioLevel * 5.0 + headYaw * 7.0)).magnitude
                }
            }
        } else {
            blink = 0
            blinkTimer = 0
        }
    }

    public func params(audioLevel: Float) -> LivingOrbParams {
        let smoothM = morph * morph * (3.0 - 2.0 * morph)
        let smoothE = emoteMorph * emoteMorph * (3.0 - 2.0 * emoteMorph)
        return LivingOrbParams(
            projA: projA,
            projB: projB,
            morph: smoothM,
            emoteA: emoteA,
            emoteB: emoteB,
            emoteMorph: smoothE,
            headYaw: headYaw,
            headPitch: headPitch,
            headRoll: headRoll,
            blink: blink,
            eyeGazeX: eyeGazeX,
            eyeGazeY: eyeGazeY,
            audioLevel: audioLevel
        )
    }

    private var effectiveLookTarget: (Float, Float) {
        if let beat = activeBeat {
            return (beat.lookX ?? targetLookX, beat.lookY ?? targetLookY)
        }
        return (targetLookX, targetLookY)
    }

    private func activateBeat(_ beat: LivingOrbBeat) {
        activeBeat = beat
        activeBeatRemaining = beat.duration
        applyProjectionTarget(beat.projection)
        setTargetEmote(beat.emote)
    }

    private func applyProjectionTarget(_ next: LivingOrbProjection) {
        guard next != projB else { return }
        projA = (morph >= 0.5) ? projB : projA
        projB = next
        morph = 0.0
        if next == .eyes {
            triggerAnticipationBlink()
        }
    }

    private func desiredRoll(for emote: LivingOrbEmote) -> Float {
        guard projB == .eyes else { return 0.0 }
        switch emote {
        case .skeptical: return 0.11
        case .confused: return 0.19
        case .wink: return -0.08
        case .curious: return 0.03
        case .love: return -0.05
        default: return 0.0
        }
    }

    private func stepSpring(pos: inout Float, vel: inout Float, target: Float, k: Float, d: Float, dt: Float) {
        let accel = (target - pos) * k - vel * d
        vel += accel * dt
        pos += vel * dt
        if abs(target - pos) < 0.0005 && abs(vel) < 0.0005 {
            pos = target
            vel = 0
        }
    }
}
