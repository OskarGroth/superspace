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
    case eureka = 12       // Sculpted glowing 3D glass lightbulb ("aha!" breakthrough)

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
    case thinking = 4
    case amazed = 5
    case sleepy = 6
    case love = 7
    case dizzy = 8
    case confused = 9
    case joyful = 10
    case proud = 11
    case surprised = 12
}

/// User-customizable Superspace Companion eye color palette (packed in 4 bits of `fillColor.x`; `0` = legacy default).
/// Applies strictly to Companion `Eyes` optics — never alters host-owned `Needs you` semantic amber.
public enum LivingOrbEyeColor: Int, CaseIterable, Codable, Equatable, Sendable {
    case glacier = 0
    case emerald = 1
    case violet = 2
    case rose = 3
    case amber = 4
    case cobalt = 5
    case frost = 6

    public var id: String {
        switch self {
        case .glacier: return "glacier"
        case .emerald: return "emerald"
        case .violet: return "violet"
        case .rose: return "rose"
        case .amber: return "amber"
        case .cobalt: return "cobalt"
        case .frost: return "frost"
        }
    }

    public var label: String {
        switch self {
        case .glacier: return "Glacier"
        case .emerald: return "Emerald"
        case .violet: return "Violet"
        case .rose: return "Rose"
        case .amber: return "Amber"
        case .cobalt: return "Cobalt"
        case .frost: return "Frost"
        }
    }

    /// Quiet studio swatch color used by Settings UI dots.
    public var swatchColor: SIMD4<Float> {
        switch self {
        case .glacier: return SIMD4<Float>(0.32, 0.78, 0.98, 1.0)
        case .emerald: return SIMD4<Float>(0.20, 0.84, 0.62, 1.0)
        case .violet:  return SIMD4<Float>(0.62, 0.46, 0.98, 1.0)
        case .rose:    return SIMD4<Float>(0.96, 0.48, 0.66, 1.0)
        case .amber:   return SIMD4<Float>(0.96, 0.70, 0.24, 1.0)
        case .cobalt:  return SIMD4<Float>(0.28, 0.54, 0.98, 1.0)
        case .frost:   return SIMD4<Float>(0.80, 0.85, 0.92, 1.0)
        }
    }

    public init?(name: String) {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "glacier", "default", "cyan": self = .glacier
        case "emerald", "mint", "green": self = .emerald
        case "violet", "purple", "amethyst": self = .violet
        case "rose", "pink", "sakura": self = .rose
        case "amber", "gold", "honey": self = .amber
        case "cobalt", "blue", "sapphire": self = .cobalt
        case "frost", "silver", "white": self = .frost
        default: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let str = try? single.decode(String.self), let parsed = LivingOrbEyeColor(name: str) {
            self = parsed
            return
        }
        if let raw = try? single.decode(Int.self), let parsed = LivingOrbEyeColor(rawValue: raw) {
            self = parsed
            return
        }
        self = .glacier
    }

    public func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        try single.encode(id)
    }
}

/// User-customizable Living Glass Orb optical vessel material finish
/// (packed in bits `9..10` of `fillColor.x`; `0` = Obsidian default, 100% backwards-compatible).
public enum LivingOrbVesselFinish: Int, CaseIterable, Codable, Equatable, Sendable {
    case obsidian = 0
    case mercury = 1
    case quartz = 2
    case bronze = 3

    public var id: String {
        switch self {
        case .obsidian: return "obsidian"
        case .mercury: return "mercury"
        case .quartz: return "quartz"
        case .bronze: return "bronze"
        }
    }

    public var label: String {
        switch self {
        case .obsidian: return "Obsidian"
        case .mercury: return "Mercury"
        case .quartz: return "Quartz"
        case .bronze: return "Bronze"
        }
    }

    /// Quiet studio swatch color used by Settings UI material pills.
    public var swatchColor: SIMD4<Float> {
        switch self {
        case .obsidian: return SIMD4<Float>(0.18, 0.19, 0.22, 1.0)
        case .mercury:  return SIMD4<Float>(0.76, 0.79, 0.84, 1.0)
        case .quartz:   return SIMD4<Float>(0.88, 0.90, 0.94, 1.0)
        case .bronze:   return SIMD4<Float>(0.58, 0.48, 0.39, 1.0)
        }
    }

    public init?(name: String) {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "obsidian", "default", "dark": self = .obsidian
        case "mercury", "silver", "chrome": self = .mercury
        case "quartz", "crystal", "frost": self = .quartz
        case "bronze", "titanium", "warm": self = .bronze
        default: return nil
        }
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let str = try? single.decode(String.self), let parsed = LivingOrbVesselFinish(name: str) {
            self = parsed
            return
        }
        if let raw = try? single.decode(Int.self), let parsed = LivingOrbVesselFinish(rawValue: raw) {
            self = parsed
            return
        }
        self = .obsidian
    }

    public func encode(to encoder: Encoder) throws {
        var single = encoder.singleValueContainer()
        try single.encode(id)
    }
}

/// Controls how lively or restrained the Companion's autonomous emotes and micro-reactions are.
public enum LivingOrbExpressivity: String, CaseIterable, Codable, Equatable, Sendable {
    case quiet
    case balanced
    case playful

    public var label: String {
        switch self {
        case .quiet: return "Quiet"
        case .balanced: return "Balanced"
        case .playful: return "Playful"
        }
    }

    /// Finite micro-presence envelope amplitude multiplier (`Quiet: 0.35x`, `Balanced: 1.0x`, `Playful: 1.35x`).
    public var envelopeScale: Float {
        switch self {
        case .quiet: return 0.35
        case .balanced: return 1.0
        case .playful: return 1.35
        }
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let raw = try? single.decode(String.self),
           let parsed = LivingOrbExpressivity(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            self = parsed
            return
        }
        self = .balanced
    }
}

/// Controls the calm resting projection displayed inside the Living Glass Orb when agents are idle.
public enum LivingOrbIdleStyle: String, CaseIterable, Codable, Equatable, Sendable {
    case eyes
    case horizon
    case eclipse

    public var label: String {
        switch self {
        case .eyes: return "Eyes"
        case .horizon: return "Horizon"
        case .eclipse: return "Eclipse"
        }
    }

    public init(from decoder: Decoder) throws {
        let single = try decoder.singleValueContainer()
        if let raw = try? single.decode(String.self),
           let parsed = LivingOrbIdleStyle(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            self = parsed
            return
        }
        self = .eyes
    }
}

/// Curated 1-click Superspace Companion Orb studio presets combining vessel finish,
/// resting idle projection, expressivity, and studio cabochon eye tint.
public enum LivingOrbPreset: String, CaseIterable, Equatable, Sendable {
    case obsidianCalm
    case mercuryPlayful
    case quartzMinimal
    case bronzeStudio

    public var label: String {
        switch self {
        case .obsidianCalm: return "Obsidian Calm"
        case .mercuryPlayful: return "Mercury Playful"
        case .quartzMinimal: return "Quartz Minimal"
        case .bronzeStudio: return "Bronze Studio"
        }
    }

    public var vesselFinish: LivingOrbVesselFinish {
        switch self {
        case .obsidianCalm: return .obsidian
        case .mercuryPlayful: return .mercury
        case .quartzMinimal: return .quartz
        case .bronzeStudio: return .bronze
        }
    }

    public var idleStyle: LivingOrbIdleStyle {
        switch self {
        case .obsidianCalm: return .horizon
        case .mercuryPlayful: return .eyes
        case .quartzMinimal: return .eclipse
        case .bronzeStudio: return .eyes
        }
    }

    public var expressivity: LivingOrbExpressivity {
        switch self {
        case .obsidianCalm: return .quiet
        case .mercuryPlayful: return .playful
        case .quartzMinimal: return .quiet
        case .bronzeStudio: return .balanced
        }
    }

    public var eyeColor: LivingOrbEyeColor {
        switch self {
        case .obsidianCalm: return .glacier
        case .mercuryPlayful: return .cobalt
        case .quartzMinimal: return .frost
        case .bronzeStudio: return .amber
        }
    }

    /// Returns the curated preset matching all four Companion attributes, or `nil` for custom blends.
    public static func matching(
        vessel: LivingOrbVesselFinish,
        idleStyle: LivingOrbIdleStyle,
        expressivity: LivingOrbExpressivity,
        eyeColor: LivingOrbEyeColor
    ) -> LivingOrbPreset? {
        allCases.first {
            $0.vesselFinish == vessel
                && $0.idleStyle == idleStyle
                && $0.expressivity == expressivity
                && $0.eyeColor == eyeColor
        }
    }
}

/// A single timed beat inside a multi-beat Superspace Companion reaction choreography.
public struct LivingOrbBeat: Equatable, Sendable {
    public var projection: LivingOrbProjection
    public var emote: LivingOrbEmote
    public var duration: Float
    public var lookX: Float?
    public var lookY: Float?
    public var label: String?
    public var progress: Float?

    public init(
        projection: LivingOrbProjection,
        emote: LivingOrbEmote = .curious,
        duration: Float,
        lookX: Float? = nil,
        lookY: Float? = nil,
        label: String? = nil,
        progress: Float? = nil
    ) {
        self.projection = projection
        self.emote = emote
        self.duration = max(0.15, duration)
        self.lookX = lookX
        self.lookY = lookY
        self.label = label
        self.progress = progress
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
    case showcase

    public var isProtectedShowcase: Bool {
        self == .showcase
    }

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
                LivingOrbBeat(projection: .eyes, emote: .thinking, duration: 0.75, lookX: 0.16, lookY: 0.14)
            ]
        case .dizzyShake:
            return [
                LivingOrbBeat(projection: .eyes, emote: .dizzy, duration: 1.35, lookX: 0.0, lookY: 0.04),
                LivingOrbBeat(projection: .eyes, emote: .sleepy, duration: 0.60, lookX: 0.0, lookY: -0.10)
            ]
        case .showcase:
            // Bounded 13.92s tour: 12 projection-morphing beats × 0.76s (> 0.72s projection morph) +
            // 12 in-place face emote beats × 0.40s (> 0.34s emote morph) — every morph reaches 100% cleanly within 15s.
            return [
                // Act 1: All 11 Living Glass Cognitive & Ambient Art Modes (each >= 0.76s so 0.72s SDF morph completes 100%)
                LivingOrbBeat(projection: .calm, emote: .happy, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Calm Horizon"),
                LivingOrbBeat(projection: .listening, emote: .curious, duration: 0.76, lookX: 0.0, lookY: 0.04, label: "Mode · Acoustic Wave"),
                LivingOrbBeat(projection: .thinking, emote: .thinking, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Ferrofluid"),
                LivingOrbBeat(projection: .exploring, emote: .curious, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Nebula Exploring"),
                LivingOrbBeat(projection: .orchestrating, emote: .thinking, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Orbital Orchestrating"),
                LivingOrbBeat(projection: .converging, emote: .thinking, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Caustic Converging"),
                LivingOrbBeat(projection: .progressArc, emote: .thinking, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Progress Horizon", progress: 0.78),
                LivingOrbBeat(projection: .lunarEclipse, emote: .curious, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Lunar Eclipse"),
                LivingOrbBeat(projection: .raindrop, emote: .curious, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Raindrop Ripples"),
                LivingOrbBeat(projection: .helix, emote: .curious, duration: 0.76, lookX: 0.0, lookY: 0.0, label: "Mode · Resonance Helix"),
                LivingOrbBeat(projection: .eureka, emote: .curious, duration: 0.76, lookX: 0.0, lookY: 0.06, label: "Mode · Eureka Lightbulb"),
                // Act 2: All 13 Companion Luminous Face Emotes (first `.eyes` entry gets 0.76s for 0.72s projection morph; remaining 12 get 0.40s for 0.34s emote morph)
                LivingOrbBeat(projection: .eyes, emote: .curious, duration: 0.76, lookX: 0.14, lookY: 0.08, label: "Emote · Curious"),
                LivingOrbBeat(projection: .eyes, emote: .happy, duration: 0.40, lookX: 0.0, lookY: 0.12, label: "Emote · Happy"),
                LivingOrbBeat(projection: .eyes, emote: .wink, duration: 0.40, lookX: -0.16, lookY: 0.08, label: "Emote · Wink"),
                LivingOrbBeat(projection: .eyes, emote: .proud, duration: 0.40, lookX: 0.08, lookY: 0.14, label: "Emote · Proud"),
                LivingOrbBeat(projection: .eyes, emote: .surprised, duration: 0.40, lookX: 0.0, lookY: 0.14, label: "Emote · Surprised"),
                LivingOrbBeat(projection: .eyes, emote: .amazed, duration: 0.40, lookX: 0.0, lookY: 0.18, label: "Emote · Amazed"),
                LivingOrbBeat(projection: .eyes, emote: .joyful, duration: 0.40, lookX: 0.0, lookY: 0.16, label: "Emote · Joyful"),
                LivingOrbBeat(projection: .eyes, emote: .love, duration: 0.40, lookX: 0.08, lookY: 0.14, label: "Emote · Love"),
                LivingOrbBeat(projection: .eyes, emote: .thinking, duration: 0.40, lookX: 0.18, lookY: 0.15, label: "Emote · Thinking"),
                LivingOrbBeat(projection: .eyes, emote: .skeptical, duration: 0.40, lookX: 0.24, lookY: 0.08, label: "Emote · Skeptical"),
                LivingOrbBeat(projection: .eyes, emote: .confused, duration: 0.40, lookX: -0.22, lookY: 0.10, label: "Emote · Confused"),
                LivingOrbBeat(projection: .eyes, emote: .dizzy, duration: 0.40, lookX: 0.0, lookY: 0.04, label: "Emote · Dizzy"),
                LivingOrbBeat(projection: .eyes, emote: .sleepy, duration: 0.40, lookX: 0.0, lookY: -0.14, label: "Emote · Sleepy")
            ]
        }
    }
}

/// Zero-latency offline Tier-3 reflex classifiers for immediate user-prompt and tool-telemetry mapping.
public enum LivingOrbReflex {
    /// Classifies active tool telemetry (names + summaries) and current-turn user prompt intent
    /// into the most expressive semantic Living Glass projection — resting naturally on Companion `.eyes`
    /// (with the contemplative `.thinking` face) during reasoning, coding, and ordinary tool calls,
    /// and morphing briefly into specialized cognitive modes only for unmistakable multi-agent,
    /// verification/build, or active search telemetry:
    /// - `.orchestrating` (Orbital Planes): multi-agent / subagent / council / messaging
    /// - `.converging` (Caustic Converging): active tests, builds, lint, typecheck, audits
    /// - `.exploring` (Nebula Satin Silk): active search, grep, web browsing/fetching
    /// - `.eyes` (Companion Thinking Face): resting default while thinking, editing, reading, or running shell steps
    public static func workingProjection(
        toolNames: [String],
        toolSummaries: [String] = [],
        userPrompt: String? = nil,
        hasConstellation: Bool
    ) -> LivingOrbProjection {
        let maxCount = max(toolNames.count, toolSummaries.count)
        let orchestratingToolNames = ["agent", "task", "spawn_agent", "send_message", "list_sessions", "read_session", "subagent", "swarm", "council"]
        let shellToolNames = ["bash", "shell", "run_command", "terminal", "command"]
        let convergingToolNames = ["test", "vitest", "lint", "typecheck", "tsc", "build", "xcodebuild", "verify", "audit", "codesign"]
        let exploringToolNames = ["search", "grep", "grep_search", "rg", "find", "find_by_name", "glob", "websearch", "webfetch", "web_search", "web_fetch", "fetch", "browse"]
        let exploringCmdHeads = Set(["rg", "grep", "find", "ag", "fd", "curl"])
        let convergingCmdHeads = Set(["vitest", "jest", "pytest", "oxlint", "eslint", "tsc", "xcodebuild", "codesign"])

        var hasConverging = false
        var hasExploring = false

        for i in 0..<maxCount {
            let name = (i < toolNames.count ? toolNames[i] : "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let summary = (i < toolSummaries.count ? toolSummaries[i] : "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if name.isEmpty && summary.isEmpty { continue }

            // 1. Multi-agent orchestration (strictly on tool identity so `Agent("Audit ...")` always stays `.orchestrating`)
            if !name.isEmpty && matchesAnyToken(name, tokens: orchestratingToolNames) {
                return .orchestrating
            }
            if !name.isEmpty && matchesAnyToken(name, tokens: convergingToolNames) {
                hasConverging = true
                continue
            }
            if !name.isEmpty && matchesAnyToken(name, tokens: exploringToolNames) {
                hasExploring = true
                continue
            }

            // 2. Shell commands (`Bash`, Codex `Command`, etc.): classify strictly from THIS tool's own command heads
            // so `Edit("test/presence.test.ts") + Bash("git status")` never leaks file paths, and `rg foo test/bar.ts` stays `.exploring`
            let isShell = name.isEmpty || matchesAnyToken(name, tokens: shellToolNames)
            if isShell && !summary.isEmpty {
                let segments = summary
                    .replacingOccurrences(of: "&&", with: ";")
                    .replacingOccurrences(of: "||", with: ";")
                    .replacingOccurrences(of: "|", with: ";")
                    .split(separator: ";")
                for seg in segments {
                    let words = seg.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                    guard !words.isEmpty else { continue }
                    // Skip leading env assignments (`FOO=1`) and runners (`npx`, `pnpm`, `yarn`, `env`)
                    var idx = 0
                    while idx < words.count && (words[idx].contains("=") || words[idx] == "env" || words[idx] == "npx" || words[idx] == "pnpm" || words[idx] == "yarn") {
                        idx += 1
                    }
                    guard idx < words.count else { continue }
                    let cmd = (words[idx] as NSString).lastPathComponent
                    let sub1 = (idx + 1 < words.count) ? words[idx + 1] : ""
                    let sub2 = (idx + 2 < words.count) ? words[idx + 2] : ""

                    if exploringCmdHeads.contains(cmd) {
                        hasExploring = true
                    } else if convergingCmdHeads.contains(cmd)
                        || (cmd == "swift" && (sub1 == "test" || sub1 == "build"))
                        || (cmd == "cargo" && (sub1 == "test" || sub1 == "build" || sub1 == "check" || sub1 == "clippy"))
                        || (cmd == "npm" && (sub1 == "test" || (sub1 == "run" && (sub2 == "test" || sub2 == "lint" || sub2 == "typecheck" || sub2 == "build" || sub2 == "check"))))
                        || (cmd == "go" && (sub1 == "test" || sub1 == "build" || sub1 == "vet")) {
                        hasConverging = true
                    }
                }
            }
        }

        if hasConstellation {
            return .orchestrating
        }
        if hasConverging {
            return .converging
        }
        if hasExploring {
            return .exploring
        }

        // Before tools fire, rest warmly on Companion Eyes (`.thinking` face), shifting only for explicit multi-agent orchestration
        if let prompt = userPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !prompt.isEmpty {
            let promptOrchestrate = ["spawn", "subagent", "council", "orchestrate", "delegate", "swarm"]
            if matchesAnyToken(prompt, tokens: promptOrchestrate) {
                return .orchestrating
            }
        }

        return .eyes
    }

    private static func matchesAnyToken(_ haystack: String, tokens: [String]) -> Bool {
        let words = Set(
            haystack
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
        for token in tokens {
            if token.contains(" ") || token.contains("_") || token.contains(":") {
                if haystack.contains(token) { return true }
            } else if words.contains(token) {
                return true
            }
        }
        return false
    }

    /// Lightweight offline lexical reflex on user-submitted prompts so the orb responds the
    /// millisecond the user sends a message (before the LLM even starts streaming).
    public static func reaction(forUserPrompt rawPrompt: String) -> LivingOrbReaction? {
        let trimmed = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // Enthusiastic quick wink when the user asks to see modes/emotes — the full tour
        // runs in exact lockstep with the agent's spoken reply via `LivingOrbSpeechCueParser`!
        if isShowcaseRequest(trimmed) {
            return .userGreeting
        }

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

    /// Detects natural user requests asking the Companion to show off its modes / expressions / emotes.
    /// Uses whole-word token matching so unrelated phrases like "list remote branches" never false-match "emote".
    public static func isShowcaseRequest(_ rawPrompt: String) -> Bool {
        let lower = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let tokens = Set(
            lower
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
        )
        let showWords: Set<String> = ["show", "demo", "demonstrate", "walk", "cycle", "tour", "display", "list", "preview", "showcase"]
        let orbNouns: Set<String> = ["emote", "emotes", "expression", "expressions", "face", "faces", "modes", "projections", "moods", "emotions"]
        let hasVerb = !showWords.isDisjoint(with: tokens)
            || lower.contains("see all")
            || lower.contains("see your")
            || lower.contains("what can you")
        let hasNoun = !orbNouns.isDisjoint(with: tokens)
        return hasVerb && hasNoun
    }
}

/// A single Living Glass Orb visual state synchronized to a spoken TTS segment.
public struct LivingOrbSpeechCue: Equatable, Sendable {
    public let key: String
    public let projection: LivingOrbProjection
    public let emote: LivingOrbEmote
    public let label: String
    public let progress: Float?
    public let lookX: Float?
    public let lookY: Float?

    public init(
        key: String,
        projection: LivingOrbProjection,
        emote: LivingOrbEmote,
        label: String,
        progress: Float? = nil,
        lookX: Float? = nil,
        lookY: Float? = nil
    ) {
        self.key = key
        self.projection = projection
        self.emote = emote
        self.label = label
        self.progress = progress
        self.lookX = lookX
        self.lookY = lookY
    }
}

/// One speakable sentence/clause paired with its optional real-time synchronized orb cue.
public struct LivingOrbSpeechSegment: Equatable, Sendable {
    public let spokenText: String
    public let cue: LivingOrbSpeechCue?

    public init(spokenText: String, cue: LivingOrbSpeechCue?) {
        self.spokenText = spokenText
        self.cue = cue
    }
}

/// Pure-Swift parser that splits an assistant walkthrough into tightly synchronized
/// `(spokenText, LivingOrbSpeechCue?)` segments for real-time audio-locked orb transitions.
/// Supports both explicit `[orb:<name>]` inline tags and natural mentions of all 10 Living Glass
/// cognitive/ambient modes and all 11 Companion face emotes.
public enum LivingOrbSpeechCueParser {
    public struct ParseResult: Equatable, Sendable {
        public let segments: [LivingOrbSpeechSegment]
        public let hasExplicitTags: Bool
        public let distinctCueCount: Int

        public var shouldUseSyncedPlayback: Bool {
            hasExplicitTags || distinctCueCount >= 2
        }
    }

    private struct CueRule {
        let cue: LivingOrbSpeechCue
        let tagKeys: [String]
        let phrases: [String]
    }

    private static let rules: [CueRule] = [
        // 10 Living Glass ambient & cognitive modes
        CueRule(
            cue: LivingOrbSpeechCue(key: "calm", projection: .calm, emote: .curious, label: "Mode · Calm Horizon"),
            tagKeys: ["calm", "calm_horizon", "horizon", "idle"],
            phrases: ["calm horizon", "calm mode", "calm state", "at rest"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "listening", projection: .listening, emote: .curious, label: "Mode · Acoustic Wave"),
            tagKeys: ["listening", "acoustic", "acoustic_wave"],
            phrases: ["acoustic wave", "listening mode", "listening state"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "ferrofluid", projection: .thinking, emote: .thinking, label: "Mode · Ferrofluid"),
            tagKeys: ["ferrofluid", "ferrofluid_thinking"],
            phrases: ["ferrofluid thinking", "ferrofluid"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "exploring", projection: .exploring, emote: .curious, label: "Mode · Nebula Exploring"),
            tagKeys: ["exploring", "nebula", "nebula_exploring"],
            phrases: ["nebula exploring", "nebula mode", "nebula", "exploring mode"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "orchestrating", projection: .orchestrating, emote: .thinking, label: "Mode · Orbital Orchestrating"),
            tagKeys: ["orchestrating", "orbital", "orbital_orchestrating"],
            phrases: ["orbital orchestrating", "orbital mode", "orchestrating mode", "orchestrating"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "converging", projection: .converging, emote: .thinking, label: "Mode · Caustic Converging"),
            tagKeys: ["converging", "caustic", "caustic_converging"],
            phrases: ["caustic converging", "caustic mode", "converging mode", "caustic", "converging"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "progress", projection: .progressArc, emote: .thinking, label: "Mode · Progress Horizon", progress: 0.78),
            tagKeys: ["progress", "progress_arc", "progress_horizon"],
            phrases: ["progress horizon", "progress arc", "progress mode", "progress ring"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "eclipse", projection: .lunarEclipse, emote: .curious, label: "Mode · Lunar Eclipse"),
            tagKeys: ["eclipse", "lunar_eclipse"],
            phrases: ["lunar eclipse", "eclipse mode", "eclipse"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "raindrop", projection: .raindrop, emote: .curious, label: "Mode · Raindrop Ripples"),
            tagKeys: ["raindrop", "raindrop_ripples", "ripples"],
            phrases: ["raindrop ripples", "raindrop mode", "raindrop", "raindrops"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "helix", projection: .helix, emote: .curious, label: "Mode · Resonance Helix"),
            tagKeys: ["helix", "resonance_helix"],
            phrases: ["resonance helix", "helix mode", "helix"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "eureka", projection: .eureka, emote: .curious, label: "Mode · Eureka Lightbulb", lookX: 0.0, lookY: 0.06),
            tagKeys: ["eureka", "lightbulb", "bulb", "idea", "aha"],
            phrases: ["eureka lightbulb", "eureka mode", "lightbulb mode", "light bulb", "lightbulb", "eureka"]
        ),
        // 13 Companion luminous face emotes
        CueRule(
            cue: LivingOrbSpeechCue(key: "curious", projection: .eyes, emote: .curious, label: "Emote · Curious", lookX: 0.14, lookY: 0.08),
            tagKeys: ["curious"],
            phrases: ["curious"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "happy", projection: .eyes, emote: .happy, label: "Emote · Happy", lookX: 0.0, lookY: 0.12),
            tagKeys: ["happy"],
            phrases: ["happy"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "wink", projection: .eyes, emote: .wink, label: "Emote · Wink", lookX: -0.16, lookY: 0.08),
            tagKeys: ["wink"],
            phrases: ["wink", "winking"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "amazed", projection: .eyes, emote: .amazed, label: "Emote · Amazed", lookX: 0.0, lookY: 0.18),
            tagKeys: ["amazed"],
            phrases: ["amazed", "starstruck"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "joyful", projection: .eyes, emote: .joyful, label: "Emote · Joyful", lookX: 0.0, lookY: 0.16),
            tagKeys: ["joyful"],
            phrases: ["joyful", "overjoyed"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "proud", projection: .eyes, emote: .proud, label: "Emote · Proud", lookX: 0.08, lookY: 0.14),
            tagKeys: ["proud", "smug"],
            phrases: ["proud emote", "proud face", "proud eyes", "proud", "smug"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "surprised", projection: .eyes, emote: .surprised, label: "Emote · Surprised", lookX: 0.0, lookY: 0.14),
            tagKeys: ["surprised", "whoa"],
            phrases: ["surprised emote", "surprised face", "surprised eyes", "surprised"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "love", projection: .eyes, emote: .love, label: "Emote · Love", lookX: 0.08, lookY: 0.14),
            tagKeys: ["love", "hearts"],
            phrases: ["love emote", "love face", "love eyes", "heart eyes", "love"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "thinking_face", projection: .eyes, emote: .thinking, label: "Emote · Thinking", lookX: 0.18, lookY: 0.15),
            tagKeys: ["thinking", "pondering", "thoughtful", "focused"],
            phrases: ["thinking face", "thinking emote", "thinking eyes", "pondering", "thoughtful"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "skeptical", projection: .eyes, emote: .skeptical, label: "Emote · Skeptical", lookX: 0.24, lookY: 0.08),
            tagKeys: ["skeptical"],
            phrases: ["skeptical", "sceptical"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "confused", projection: .eyes, emote: .confused, label: "Emote · Confused", lookX: -0.22, lookY: 0.10),
            tagKeys: ["confused"],
            phrases: ["confused", "puzzled"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "dizzy", projection: .eyes, emote: .dizzy, label: "Emote · Dizzy", lookX: 0.0, lookY: 0.04),
            tagKeys: ["dizzy"],
            phrases: ["dizzy"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "sleepy", projection: .eyes, emote: .sleepy, label: "Emote · Sleepy", lookX: 0.0, lookY: -0.14),
            tagKeys: ["sleepy"],
            phrases: ["sleepy", "drowsy"]
        ),
        CueRule(
            cue: LivingOrbSpeechCue(key: "eyes", projection: .eyes, emote: .curious, label: "Mode · Companion Face"),
            tagKeys: ["eyes", "face", "companion"],
            phrases: ["companion face", "eyes mode"]
        )
    ]

    /// Strips any inline `[orb:...]` cue tags so captions and fallback speech never read raw brackets aloud.
    public static func stripInlineTags(_ text: String) -> String {
        guard text.contains("[orb:") else { return text }
        var out = text
        while let start = out.range(of: "[orb:", options: .caseInsensitive),
              let end = out.range(of: "]", range: start.upperBound..<out.endIndex) {
            out.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return out
            .replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func cue(forTagKey rawKey: String) -> LivingOrbSpeechCue? {
        let normalized = rawKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        for rule in rules {
            if rule.tagKeys.contains(normalized) {
                return rule.cue
            }
        }
        return nil
    }

    /// Parses an assistant response into audio-syncable segments.
    /// When `preferShowcasing` is true (e.g. user explicitly asked to see an emote or mode),
    /// even a single matched mode/emote cue produces a synced cue segment.
    public static func parse(from rawText: String, preferShowcasing: Bool = false) -> ParseResult {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParseResult(segments: [], hasExplicitTags: false, distinctCueCount: 0)
        }

        // 1. Explicit `[orb:<name>]` inline tags take exact precedence when present.
        if trimmed.range(of: "[orb:", options: .caseInsensitive) != nil {
            let tagged = parseExplicitTagSegments(trimmed)
            let distinctKeys = Set(tagged.compactMap { $0.cue?.key })
            if !tagged.isEmpty && !distinctKeys.isEmpty {
                return ParseResult(
                    segments: tagged,
                    hasExplicitTags: true,
                    distinctCueCount: distinctKeys.count
                )
            }
        }

        // 2. Natural-language walkthrough parser (sentences, bullets, and comma-separated lists).
        let rawChunks = splitIntoNaturalChunks(trimmed)
        var segments: [LivingOrbSpeechSegment] = []
        var distinctKeys = Set<String>()

        for chunk in rawChunks {
            let cleaned = cleanSpeakableChunk(chunk)
            guard !cleaned.isEmpty, cleaned.rangeOfCharacter(from: .alphanumerics) != nil else { continue }
            let subSegments = splitChunkByNaturalCues(cleaned, allowSingleWordModeNouns: preferShowcasing)
            for seg in subSegments {
                if let key = seg.cue?.key {
                    distinctKeys.insert(key)
                }
                segments.append(seg)
            }
        }

        if preferShowcasing && distinctKeys.count == 1 && !segments.isEmpty {
            return ParseResult(segments: segments, hasExplicitTags: true, distinctCueCount: 1)
        }
        return ParseResult(
            segments: segments,
            hasExplicitTags: false,
            distinctCueCount: distinctKeys.count
        )
    }

    private static func parseExplicitTagSegments(_ text: String) -> [LivingOrbSpeechSegment] {
        var result: [LivingOrbSpeechSegment] = []
        var cursor = text.startIndex
        var pendingCue: LivingOrbSpeechCue? = nil

        while cursor < text.endIndex {
            if let tagStart = text.range(of: "[orb:", options: .caseInsensitive, range: cursor..<text.endIndex),
               let tagEnd = text.range(of: "]", range: tagStart.upperBound..<text.endIndex) {
                let before = cleanSpeakableChunk(String(text[cursor..<tagStart.lowerBound]))
                if !before.isEmpty && before.rangeOfCharacter(from: .alphanumerics) != nil {
                    result.append(LivingOrbSpeechSegment(spokenText: before, cue: pendingCue))
                }
                let rawKey = String(text[tagStart.upperBound..<tagEnd.lowerBound])
                pendingCue = cue(forTagKey: rawKey)
                cursor = tagEnd.upperBound
            } else {
                let tail = cleanSpeakableChunk(String(text[cursor..<text.endIndex]))
                if !tail.isEmpty && tail.rangeOfCharacter(from: .alphanumerics) != nil {
                    result.append(LivingOrbSpeechSegment(spokenText: tail, cue: pendingCue))
                }
                break
            }
        }
        return result
    }

    private static func splitIntoNaturalChunks(_ text: String) -> [String] {
        var chunks: [String] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            // Split long paragraphs on sentence boundaries (. ! ?) followed by whitespace
            var current = ""
            let chars = Array(line)
            for i in 0..<chars.count {
                let c = chars[i]
                current.append(c)
                let isEnd = (c == "." || c == "!" || c == "?")
                let nextIsSpace = (i + 1 < chars.count && chars[i + 1].isWhitespace)
                // Avoid splitting on numbered list prefixes like "1. "
                let isNumberPrefix = (c == "." && current.trimmingCharacters(in: .whitespaces).allSatisfy { $0.isNumber || $0 == "." })
                if isEnd && nextIsSpace && !isNumberPrefix {
                    let s = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !s.isEmpty { chunks.append(s) }
                    current = ""
                }
            }
            let rem = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rem.isEmpty { chunks.append(rem) }
        }
        return chunks
    }

    private static func cleanSpeakableChunk(_ raw: String) -> String {
        var s = stripInlineTags(raw)
        // Strip leading markdown headers, bullets, and list numbering
        s = s.replacingOccurrences(of: #"^\s*(?:#{1,6}\s+|[-*•]\s+|\d+[\.)]\s+)"#, with: "", options: .regularExpression)
        // Strip inline markdown styling markers without dropping text
        s = s.replacingOccurrences(of: "**", with: "")
        s = s.replacingOccurrences(of: "__", with: "")
        s = s.replacingOccurrences(of: "`", with: "")
        s = s.replacingOccurrences(of: "  +", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct CueHit {
        let range: Range<String.Index>
        let cue: LivingOrbSpeechCue
    }

    private static func splitChunkByNaturalCues(_ chunk: String, allowSingleWordModeNouns: Bool) -> [LivingOrbSpeechSegment] {
        let hits = findNaturalCueHits(in: chunk, allowSingleWordModeNouns: allowSingleWordModeNouns)
        guard !hits.isEmpty else {
            return [LivingOrbSpeechSegment(spokenText: chunk, cue: nil)]
        }
        if hits.count == 1 {
            return [LivingOrbSpeechSegment(spokenText: chunk, cue: hits[0].cue)]
        }

        // Multiple distinct cues in a single sentence (e.g. "Curious, Happy, Wink, and Dizzy"):
        // split cleanly at the delimiter right before each subsequent cue so every mode/emote
        // flips in real-time lockstep as its name is spoken!
        var result: [LivingOrbSpeechSegment] = []
        var segmentStart = chunk.startIndex
        for idx in 0..<hits.count {
            let hit = hits[idx]
            let segmentEnd: String.Index
            if idx + 1 < hits.count {
                let nextHit = hits[idx + 1]
                segmentEnd = findSplitBoundary(in: chunk, between: hit.range.upperBound, and: nextHit.range.lowerBound)
            } else {
                segmentEnd = chunk.endIndex
            }
            let slice = String(chunk[segmentStart..<segmentEnd])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;—–-")))
            if !slice.isEmpty && slice.rangeOfCharacter(from: .alphanumerics) != nil {
                result.append(LivingOrbSpeechSegment(spokenText: slice, cue: hit.cue))
            }
            segmentStart = segmentEnd
        }
        return result.isEmpty ? [LivingOrbSpeechSegment(spokenText: chunk, cue: hits[0].cue)] : result
    }

    private static func findNaturalCueHits(in text: String, allowSingleWordModeNouns: Bool) -> [CueHit] {
        let lower = text.lowercased()
        var rawHits: [CueHit] = []
        let singleWordModeExtras: [(String, LivingOrbSpeechCue)] = allowSingleWordModeNouns ? [
            ("calm", LivingOrbSpeechCue(key: "calm", projection: .calm, emote: .curious, label: "Mode · Calm Horizon")),
            ("listening", LivingOrbSpeechCue(key: "listening", projection: .listening, emote: .curious, label: "Mode · Acoustic Wave")),
            ("thinking", LivingOrbSpeechCue(key: "thinking_face", projection: .eyes, emote: .thinking, label: "Emote · Thinking", lookX: 0.18, lookY: 0.15)),
            ("exploring", LivingOrbSpeechCue(key: "exploring", projection: .exploring, emote: .curious, label: "Mode · Nebula Exploring")),
            ("progress", LivingOrbSpeechCue(key: "progress", projection: .progressArc, emote: .thinking, label: "Mode · Progress Horizon", progress: 0.78))
        ] : []

        func scanPhrase(_ phrase: String, cue: LivingOrbSpeechCue) {
            var searchStart = lower.startIndex
            while let r = lower.range(of: phrase, range: searchStart..<lower.endIndex) {
                if isWholeWordBoundary(in: lower, range: r) {
                    // Convert lower index bounds cleanly back to original string offsets
                    let startDist = lower.distance(from: lower.startIndex, to: r.lowerBound)
                    let endDist = lower.distance(from: lower.startIndex, to: r.upperBound)
                    if startDist <= text.count && endDist <= text.count {
                        let sIdx = text.index(text.startIndex, offsetBy: startDist)
                        let eIdx = text.index(text.startIndex, offsetBy: endDist)
                        rawHits.append(CueHit(range: sIdx..<eIdx, cue: cue))
                    }
                }
                searchStart = r.upperBound
            }
        }

        for rule in rules {
            for phrase in rule.phrases {
                scanPhrase(phrase, cue: rule.cue)
            }
        }
        for (phrase, cue) in singleWordModeExtras {
            scanPhrase(phrase, cue: cue)
        }

        // Sort by start offset (longer match wins on ties), deduplicate overlaps and consecutive identical cues
        rawHits.sort { a, b in
            if a.range.lowerBound != b.range.lowerBound {
                return a.range.lowerBound < b.range.lowerBound
            }
            return text.distance(from: a.range.lowerBound, to: a.range.upperBound)
                > text.distance(from: b.range.lowerBound, to: b.range.upperBound)
        }

        var filtered: [CueHit] = []
        for hit in rawHits {
            if let last = filtered.last {
                if hit.range.lowerBound < last.range.upperBound {
                    continue
                }
                if hit.cue.key == last.cue.key {
                    continue
                }
            }
            filtered.append(hit)
        }
        return filtered
    }

    private static func isWholeWordBoundary(in text: String, range: Range<String.Index>) -> Bool {
        let beforeOK: Bool = {
            guard range.lowerBound > text.startIndex else { return true }
            let prev = text[text.index(before: range.lowerBound)]
            return !prev.isLetter && !prev.isNumber
        }()
        let afterOK: Bool = {
            guard range.upperBound < text.endIndex else { return true }
            let next = text[range.upperBound]
            return !next.isLetter && !next.isNumber
        }()
        return beforeOK && afterOK
    }

    private static func findSplitBoundary(
        in text: String,
        between afterPrev: String.Index,
        and beforeNext: String.Index
    ) -> String.Index {
        guard afterPrev < beforeNext else { return beforeNext }
        let gap = text[afterPrev..<beforeNext]
        // Prefer splitting right after punctuation (comma, semicolon, em-dash)
        for delim in [",", ";", "—", "–", ":"] {
            if let r = gap.range(of: delim, options: .backwards) {
                return r.upperBound
            }
        }
        // Otherwise split right before "and " / "then " / "or "
        let lowerGap = gap.lowercased()
        for conj in [" then ", " and ", " or "] {
            if let r = lowerGap.range(of: conj, options: .backwards) {
                let offset = lowerGap.distance(from: lowerGap.startIndex, to: r.lowerBound)
                return text.index(afterPrev, offsetBy: offset)
            }
        }
        return beforeNext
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
    public var eyeSquash: Float        // 0.68..1.32 area-preserving Pixar squash-and-stretch (1.0 = neutral)
    public var eyeColor: LivingOrbEyeColor // 0..6 user-customizable Companion eye color palette (0 = Glacier)
    public var vesselFinish: LivingOrbVesselFinish // 0..3 optical vessel material finish (0 = Obsidian)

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
        audioLevel: Float = 0,
        eyeSquash: Float = 1.0,
        eyeColor: LivingOrbEyeColor = .glacier,
        vesselFinish: LivingOrbVesselFinish = .obsidian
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
        self.eyeSquash = eyeSquash
        self.eyeColor = eyeColor
        self.vesselFinish = vesselFinish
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
        audioLevel: Float = 0,
        eyeSquash: Float = 1.0,
        eyeColor: LivingOrbEyeColor = .glacier,
        vesselFinish: LivingOrbVesselFinish = .obsidian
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
            audioLevel: audioLevel,
            eyeSquash: eyeSquash,
            eyeColor: eyeColor,
            vesselFinish: vesselFinish
        )
    }

    /// Packs `projA` (bits 0..3), `eyeColor` (bits 4..7), explicit payload-presence marker (bit 8 = 256),
    /// and `vesselFinish` (bits 9..10) into a single exact integer float (`256..2047`).
    /// Eliminates zero-valued payload ambiguity while keeping Obsidian (`0`) 100% backwards-compatible.
    public var packedProjAAndEyeColor: Float {
        let p = max(0, min(15, projA.rawValue))
        let c = max(0, min(15, eyeColor.rawValue))
        let v = max(0, min(3, vesselFinish.rawValue))
        return Float(256 | p | (c << 4) | (v << 9))
    }

    /// Packs exact integer `emoteA` (bits 0..3), `emoteB` (bits 4..7), 6-bit quantized `eyeSquash`
    /// (`0` = neutral 1.0, `1..63` = [0.68, 1.32] in bits 8..13), and bounded-precision `emoteMorph`
    /// (`<= 0.002` fractional quantization error at max squash; 5-ULP safety margin below the next integer).
    public var packedEmote: Float {
        let a = max(0, min(15, emoteA.rawValue))
        let b = max(0, min(15, emoteB.rawValue))
        let squashBits: Int
        if abs(eyeSquash - 1.0) < 0.003 {
            squashBits = 0
        } else {
            let clamped = max(0.68, min(1.32, eyeSquash))
            let q = Int(round((clamped - 0.68) / 0.64 * 62.0)) + 1
            squashBits = max(1, min(63, q))
        }
        let frac = max(0.0, min(0.995, emoteMorph * 0.995))
        return Float(a + b * 16 + squashBits * 256) + frac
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
    public var eyeColor: LivingOrbEyeColor = .glacier
    public var vesselFinish: LivingOrbVesselFinish = .obsidian
    public var expressivity: LivingOrbExpressivity = .balanced
    public private(set) var emoteMorph: Float = 1.0

    // Finite micro-presence envelopes (strictly <= 1.2s, decaying cleanly to 0 for 0Hz idle suspension)
    public private(set) var decisionZeroPulseRemaining: Float = 0
    public private(set) var decisionZeroPulseDuration: Float = 0
    private var decisionZeroPulseScale: Float = 1.0
    public private(set) var errorWinceRemaining: Float = 0
    public private(set) var errorWinceDuration: Float = 0
    private var errorWinceScale: Float = 1.0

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
    private var blinkDuration: Float = 0.19
    private var nextBlinkIn: Float = 3.2
    private var blinkOpeningBounceFired: Bool = false
    private var blinkCycleCount: Int = 0
    private var pendingDoubleBlinkDelay: Float = 0

    // Area-preserving playful eye squash-and-stretch spring (1.0 = neutral, <1 = squish, >1 = pop stretch)
    public private(set) var eyeSquash: Float = 1.0
    private var squashVel: Float = 0

    // Choreography beat queue
    private var beatQueue: [LivingOrbBeat] = []
    private var activeBeat: LivingOrbBeat? = nil
    private var activeBeatRemaining: Float = 0
    private var choreographyProtectedFromListening: Bool = false
    /// Monotonic token incremented whenever a new choreography starts or clears so callers can bind
    /// TTL/protection strictly to the originating reaction and never transfer it to unrelated beats.
    public private(set) var choreographyGeneration: UInt64 = 0
    // Audio-locked speech-synced cue (held exactly as long as the spoken segment plays)
    private var syncedSpeechCue: LivingOrbSpeechCue? = nil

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
        activeBeat != nil || !beatQueue.isEmpty || syncedSpeechCue != nil
    }

    public var hasSyncedSpeechCue: Bool {
        syncedSpeechCue != nil
    }

    public var isShowcaseRunning: Bool {
        (activeBeat != nil || !beatQueue.isEmpty) && choreographyProtectedFromListening
    }

    /// True while an interruptible local reaction/affect/poke beat is running (not a protected showcase or synced cue).
    public var hasInterruptibleLocalChoreography: Bool {
        (activeBeat != nil || !beatQueue.isEmpty) && !choreographyProtectedFromListening && !hasSyncedSpeechCue
    }

    public var activeBeatLabel: String? {
        syncedSpeechCue?.label ?? activeBeat?.label
    }

    public var activeBeatProgress: Float? {
        syncedSpeechCue?.progress ?? activeBeat?.progress
    }

    /// Locks the orb to an exact mode/emote in real-time synchronization with spoken audio.
    /// Held cleanly until the next spoken cue starts, `clearSyncedSpeechCue()` is called, or `.needsYou` preempts.
    public func setSyncedSpeechCue(_ cue: LivingOrbSpeechCue) {
        choreographyGeneration &+= 1
        activeBeat = nil
        activeBeatRemaining = 0
        choreographyProtectedFromListening = false
        beatQueue.removeAll(keepingCapacity: true)
        syncedSpeechCue = cue
        applyProjectionTarget(cue.projection)
        setTargetEmote(cue.emote)
    }

    /// Releases the active audio-synced speech cue so normal runtime telemetry resumes cleanly.
    public func clearSyncedSpeechCue() {
        guard syncedSpeechCue != nil else { return }
        choreographyGeneration &+= 1
        syncedSpeechCue = nil
    }

    /// Queues a choreographed reaction arc.
    /// While a protected `.showcase` or audio-synced speech cue is active, ignore ordinary reactions
    /// (e.g. automatic `.turnSuccess`) and duplicate `.showcase` triggers so the walkthrough completes cleanly.
    /// Explicit `clearChoreography()` (user barge-in) and `.needsYou` still preempt immediately.
    public func playReaction(_ reaction: LivingOrbReaction) {
        if isShowcaseRunning || hasSyncedSpeechCue {
            return
        }
        playChoreography(reaction.beats, protectFromListening: reaction.isProtectedShowcase)
    }

    /// Plays an ordered sequence of timed beats, automatically punctuating transitions with anticipation blinks.
    public func playChoreography(
        _ beats: [LivingOrbBeat],
        protectFromListening: Bool = false,
        suppressExpressionImpulse: Bool = false
    ) {
        guard !beats.isEmpty else { return }
        choreographyGeneration &+= 1
        syncedSpeechCue = nil
        choreographyProtectedFromListening = protectFromListening
        beatQueue = Array(beats.dropFirst())
        activateBeat(beats[0], applyExpressionImpulse: !suppressExpressionImpulse)
    }

    /// Cancels only interruptible local beats (pokes, local affect directives, turn reactions)
    /// while leaving protected voice showcases and synced speech cues intact.
    public func clearLocalChoreography() {
        guard hasInterruptibleLocalChoreography else { return }
        choreographyGeneration &+= 1
        activeBeat = nil
        activeBeatRemaining = 0
        beatQueue.removeAll(keepingCapacity: true)
    }

    /// Cancels any active reaction choreography or synced speech cue (e.g. on `.needsYou` or user barge-in).
    public func clearChoreography() {
        choreographyGeneration &+= 1
        activeBeat = nil
        activeBeatRemaining = 0
        choreographyProtectedFromListening = false
        syncedSpeechCue = nil
        beatQueue.removeAll(keepingCapacity: true)
    }

    /// Sets the desired cognitive projection from runtime telemetry.
    /// High-priority states (`listening`, `needsYou`) immediately preempt reactions;
    /// protected showcases and audio-synced speech cues continue smoothly during narration
    /// until finished, preempted only by `.needsYou` or explicit `clearChoreography()` on user barge-in.
    public func setTargetProjection(_ next: LivingOrbProjection, immediate: Bool = false) {
        if immediate {
            clearChoreography()
            projA = next
            projB = next
            morph = 1.0
            return
        }
        if hasSyncedSpeechCue {
            if next == .needsYou {
                clearChoreography()
            } else {
                return
            }
        }
        if hasActiveChoreography {
            if next == .needsYou || (next == .listening && !choreographyProtectedFromListening) {
                clearChoreography()
            } else {
                // Allow reaction/showcase beats to finish smoothly before settling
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
        // Consumes any pending inter-blink follow-up and defers the next organic cycle so
        // an anticipation blink immediately before or during a double-blink never produces a triple-blink.
        pendingDoubleBlinkDelay = 0
        nextBlinkIn = max(nextBlinkIn, 2.2)
        if blinkTimer <= 0.001 {
            blinkDuration = 0.19
            blinkTimer = blinkDuration
            blinkOpeningBounceFired = false
        }
    }

    /// Applies a directional 3D physical poke impulse to the sphere's head/roll springs
    /// (`normX`/`normY` in `[-1, 1]` relative to orb center, `+Y` up) plus playful squash-and-stretch
    /// so tapping any edge nudges the liquid crystal cleanly away before rebounding to 0Hz settle.
    public func applyPokeImpulse(normX: Float, normY: Float, intensity: Float = 1.0) {
        let nx = max(-1.0, min(1.0, normX))
        let ny = max(-1.0, min(1.0, normY))
        let mult = max(0.5, min(1.5, intensity))
        yawVel = max(-4.5, min(4.5, yawVel - nx * 2.4 * mult))
        pitchVel = max(-3.5, min(3.5, pitchVel - ny * 2.1 * mult))
        rollVel = max(-3.5, min(3.5, rollVel + nx * 1.6 * mult))
        squashVel = max(-5.0, min(5.0, squashVel - 2.8 * mult))
        triggerAnticipationBlink()
    }

    /// Subtle Pixar hover anticipation perk when the cursor glides onto the idle Eyes orb.
    public func applyHoverPerk(normX: Float) {
        let nx = max(-1.0, min(1.0, normX))
        squashVel = max(-5.0, min(5.0, squashVel + 0.85))
        rollVel = max(-3.5, min(3.5, rollVel - nx * 0.55))
    }

    /// Whisper-subtle curious head-cock & tiny perk (e.g. when the user types `?` while composing).
    public func applyCuriousHeadCock(direction: Float = 1.0) {
        let dir: Float = direction >= 0 ? 1.0 : -1.0
        rollVel = max(-3.5, min(3.5, rollVel + dir * 0.72))
        squashVel = max(-5.0, min(5.0, squashVel + 0.55))
    }

    /// Warm serene breathe envelope (`<= 1.2s`) when Flow reaches Decision Zero ("All clear").
    /// Amplitude scales by `expressivity` (`.quiet`: 0.35x, `.balanced`: 1.0x, `.playful`: 1.35x)
    /// and decays strictly to 0 so `isAnimating` returns `false` and 0Hz idle suspension stays intact.
    public func triggerDecisionZeroPulse(expressivity overrideExpressivity: LivingOrbExpressivity? = nil) {
        let scale = (overrideExpressivity ?? expressivity).envelopeScale
        let duration: Float = 1.05
        decisionZeroPulseDuration = duration
        decisionZeroPulseRemaining = duration
        decisionZeroPulseScale = scale
        pitchVel = max(-3.5, min(3.5, pitchVel + 0.55 * scale))
        squashVel = max(-5.0, min(5.0, squashVel + 0.95 * scale))
    }

    /// Gentle empathetic micro-dip envelope (`<= 1.2s`) when a command or build enters an error state.
    /// Amplitude scales by `expressivity` (`.quiet`: 0.35x, `.balanced`: 1.0x, `.playful`: 1.35x)
    /// and decays strictly to 0 so `isAnimating` returns `false` and 0Hz idle suspension stays intact.
    public func triggerErrorWince(expressivity overrideExpressivity: LivingOrbExpressivity? = nil) {
        let scale = (overrideExpressivity ?? expressivity).envelopeScale
        let duration: Float = 0.85
        errorWinceDuration = duration
        errorWinceRemaining = duration
        errorWinceScale = scale
        pitchVel = max(-3.5, min(3.5, pitchVel - 0.95 * scale))
        rollVel = max(-3.5, min(3.5, rollVel + 0.65 * scale))
        squashVel = max(-5.0, min(5.0, squashVel - 1.35 * scale))
        triggerAnticipationBlink()
    }

    /// Current `[0...1]` normalized Decision Zero breathe envelope amplitude (0 when settled).
    public var decisionZeroPulseLevel: Float {
        guard decisionZeroPulseRemaining > 0.001, decisionZeroPulseDuration > 0.001 else { return 0 }
        let u = max(0.0, min(1.0, 1.0 - (decisionZeroPulseRemaining / decisionZeroPulseDuration)))
        return sin(u * Float.pi) * decisionZeroPulseScale
    }

    /// Current `[0...1]` normalized Error Wince micro-dip envelope amplitude (0 when settled).
    public var errorWinceLevel: Float {
        guard errorWinceRemaining > 0.001, errorWinceDuration > 0.001 else { return 0 }
        let u = max(0.0, min(1.0, 1.0 - (errorWinceRemaining / errorWinceDuration)))
        return sin(u * Float.pi) * errorWinceScale
    }

    /// True while any morph, choreography, finite micro-presence envelope, blink, or physical spring is active.
    public var isAnimating: Bool {
        !isSettled
    }

    /// True when all choreography beats, SDF morphs, emote blends, finite envelopes, head springs, squash spring, and blink impulses
    /// have settled so the native compositor can suspend cleanly to 0Hz idle.
    public var isSettled: Bool {
        if hasActiveChoreography { return false }
        if decisionZeroPulseRemaining > 0.001 || errorWinceRemaining > 0.001 { return false }
        if projA != projB && morph < 0.999 { return false }
        if emoteA != emoteB && emoteMorph < 0.999 { return false }
        if blinkTimer > 0.001 || blink > 0.004 || pendingDoubleBlinkDelay > 0.001 { return false }
        if abs(eyeSquash - 1.0) > 0.005 || abs(squashVel) > 0.01 { return false }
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
        guard rawDt.isFinite && rawDt > 0 else { return }
        let wallDt = Float(rawDt)
        let dt = Float(min(rawDt, 1.0 / 24.0))
        guard dt > 0 else { return }

        // 0. Advance active choreography beat queue
        if activeBeat != nil {
            activeBeatRemaining -= wallDt
            if activeBeatRemaining <= 0 {
                if !beatQueue.isEmpty {
                    let nextBeat = beatQueue.removeFirst()
                    activateBeat(nextBeat)
                } else {
                    activeBeat = nil
                    activeBeatRemaining = 0
                    choreographyProtectedFromListening = false
                    // Return naturally to calm neutral `.curious` eyes once a transient beat finishes
                    // so expired wink/amazed pokes never freeze at 0Hz on idle `.eyes` surfaces.
                    if emoteB != .curious {
                        setTargetEmote(.curious)
                    }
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

        // 2B. Advance finite micro-presence envelopes using real wall-clock `wallDt` (NOT physics-clamped `dt`)
        // so envelopes strictly complete within their <= 1.2s budget even under dropped/15fps frames!
        if decisionZeroPulseRemaining > 0 {
            decisionZeroPulseRemaining = max(0, decisionZeroPulseRemaining - wallDt)
            if decisionZeroPulseRemaining <= 0.0005 {
                decisionZeroPulseRemaining = 0
                decisionZeroPulseDuration = 0
            }
        }
        if errorWinceRemaining > 0 {
            errorWinceRemaining = max(0, errorWinceRemaining - wallDt)
            if errorWinceRemaining <= 0.0005 {
                errorWinceRemaining = 0
                errorWinceDuration = 0
            }
        }

        // 3. 2nd-order spring physics: fast gaze lead (k=185) ahead of 3D head turn (k=68)
        let dzEnv = decisionZeroPulseLevel
        let ewEnv = errorWinceLevel
        let (effLookX, effLookY) = effectiveLookTarget
        let tgtYaw = effLookX * 0.42
        let tgtPitch = effLookY * 0.28 + dzEnv * 0.045 - ewEnv * 0.075
        let tgtRoll = desiredRoll(for: emoteB) + effLookX * 0.06 + ewEnv * 0.055
        let tgtSquash = max(0.75, min(1.25, 1.0 + dzEnv * 0.055 - ewEnv * 0.065))
        stepSpring(pos: &headYaw, vel: &yawVel, target: tgtYaw, k: 68.0, d: 13.5, dt: dt)
        stepSpring(pos: &headPitch, vel: &pitchVel, target: tgtPitch, k: 68.0, d: 13.5, dt: dt)
        stepSpring(pos: &headRoll, vel: &rollVel, target: tgtRoll, k: 54.0, d: 12.0, dt: dt)

        stepSpring(pos: &eyeGazeX, vel: &gazeVelX, target: effLookX, k: 185.0, d: 21.0, dt: dt)
        stepSpring(pos: &eyeGazeY, vel: &gazeVelY, target: effLookY, k: 185.0, d: 21.0, dt: dt)
        stepSpring(pos: &eyeSquash, vel: &squashVel, target: tgtSquash, k: 215.0, d: 14.5, dt: dt)
        eyeSquash = max(0.70, min(1.30, eyeSquash))

        // 4. Organic biological dual-lid blink cycle with occasional Pixar double-blink (active while Eyes visible)
        if projB == .eyes || projA == .eyes {
            if blinkTimer > 0 {
                blinkTimer = max(0, blinkTimer - dt)
                let u = 1.0 - (blinkTimer / max(0.05, blinkDuration))
                if u < 0.38 {
                    let s = u / 0.38
                    blink = s * s * (3.0 - 2.0 * s)
                } else {
                    if !blinkOpeningBounceFired {
                        blinkOpeningBounceFired = true
                        squashVel = max(-5.0, min(5.0, squashVel + 1.35))
                    }
                    let s = (u - 0.38) / 0.62
                    blink = 1.0 - s * s * (3.0 - 2.0 * s)
                }
                if blinkTimer <= 0 {
                    blink = 0
                    blinkOpeningBounceFired = false
                }
            } else if pendingDoubleBlinkDelay > 0 {
                blink = 0
                pendingDoubleBlinkDelay = max(0, pendingDoubleBlinkDelay - dt)
                if pendingDoubleBlinkDelay <= 0 {
                    blinkDuration = 0.15
                    blinkTimer = blinkDuration
                    blinkOpeningBounceFired = false
                }
            } else {
                blink = 0
                blinkOpeningBounceFired = false
                nextBlinkIn -= dt
                if nextBlinkIn <= 0 {
                    blinkCycleCount &+= 1
                    blinkDuration = 0.19
                    blinkTimer = blinkDuration
                    blinkOpeningBounceFired = false
                    if blinkCycleCount % 4 == 0 {
                        pendingDoubleBlinkDelay = 0.11
                    }
                    nextBlinkIn = 3.4 + 1.8 * sin(Float(audioLevel * 5.0 + headYaw * 7.0)).magnitude
                }
            }
        } else {
            blink = 0
            blinkTimer = 0
            pendingDoubleBlinkDelay = 0
            blinkOpeningBounceFired = false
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
            audioLevel: audioLevel,
            eyeSquash: eyeSquash,
            eyeColor: eyeColor,
            vesselFinish: vesselFinish
        )
    }

    private var effectiveLookTarget: (Float, Float) {
        if let cue = syncedSpeechCue {
            return (cue.lookX ?? targetLookX, cue.lookY ?? targetLookY)
        }
        if let beat = activeBeat {
            return (beat.lookX ?? targetLookX, beat.lookY ?? targetLookY)
        }
        return (targetLookX, targetLookY)
    }

    private func activateBeat(_ beat: LivingOrbBeat, applyExpressionImpulse: Bool = true) {
        activeBeat = beat
        activeBeatRemaining = beat.duration
        applyProjectionTarget(beat.projection)
        setTargetEmote(beat.emote)
        // Subtle physically weighted spring nod/tilt & squash-pop impulse on expression beats (always settles back to 0Hz)
        if applyExpressionImpulse && beat.projection == .eyes {
            switch beat.emote {
            case .joyful, .amazed, .love:
                pitchVel = max(-3.5, min(3.5, pitchVel + 1.25))
                squashVel = max(-5.0, min(5.0, squashVel + 1.85))
            case .surprised:
                pitchVel = max(-3.5, min(3.5, pitchVel + 1.05))
                squashVel = max(-5.0, min(5.0, squashVel + 2.25))
            case .proud:
                pitchVel = max(-3.5, min(3.5, pitchVel + 0.90))
                rollVel = max(-3.5, min(3.5, rollVel - 0.70))
                squashVel = max(-5.0, min(5.0, squashVel + 0.85))
            case .happy, .wink:
                pitchVel = max(-3.5, min(3.5, pitchVel + 0.75))
                rollVel = max(-3.5, min(3.5, rollVel + (beat.emote == .wink ? 0.95 : -0.55)))
                squashVel = max(-5.0, min(5.0, squashVel + 1.15))
            case .skeptical, .confused:
                rollVel = max(-3.5, min(3.5, rollVel + 1.05))
                squashVel = max(-5.0, min(5.0, squashVel + 0.65))
            case .thinking:
                pitchVel = max(-3.5, min(3.5, pitchVel + 0.65))
                rollVel = max(-3.5, min(3.5, rollVel + 0.75))
                squashVel = max(-5.0, min(5.0, squashVel + 0.55))
            case .sleepy:
                pitchVel = max(-3.5, min(3.5, pitchVel - 0.85))
                squashVel = max(-5.0, min(5.0, squashVel - 1.05))
            default:
                break
            }
        }
    }

    private func applyProjectionTarget(_ next: LivingOrbProjection) {
        guard next != projB else { return }
        projA = (morph >= 0.5) ? projB : projA
        projB = next
        morph = 0.0
        if next == .eyes {
            triggerAnticipationBlink()
        } else if next == .eureka {
            pitchVel = max(-3.5, min(3.5, pitchVel + 1.10))
        }
    }

    private func desiredRoll(for emote: LivingOrbEmote) -> Float {
        guard projB == .eyes else { return 0.0 }
        switch emote {
        case .skeptical: return 0.11
        case .thinking: return 0.10
        case .confused: return 0.19
        case .wink: return -0.08
        case .proud: return -0.10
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
