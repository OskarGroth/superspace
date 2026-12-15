import Foundation
import simd

// MARK: - Backdrop Style

/// Procedural living backdrop shader styles supported by Superspace's Metal compositor.
public enum BackdropStyle: String, CaseIterable, Codable, Equatable, Sendable {
    case void
    case aurora
    case fold
    case caustics
    case horizon

    public var label: String {
        switch self {
        case .void: return "Void"
        case .aurora: return "Aurora"
        case .fold: return "Fold"
        case .caustics: return "Caustics"
        case .horizon: return "Horizon"
        }
    }

    public var shaderStyleCode: Float {
        switch self {
        case .void: return 2.0
        case .aurora: return 3.0
        case .fold: return 4.0
        case .caustics: return 5.0
        case .horizon: return 6.0
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let parsed = Self.parse(raw) {
            self = parsed
        } else {
            self = .void
        }
    }

    /// Parses canonical raw values as well as friendly agent aliases (e.g. `"obsidian-fold"`, `"opal-horizon"`).
    /// Legacy `"contours"` values migrate cleanly to `.void`.
    public static func parse(_ raw: String) -> BackdropStyle? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .replacingOccurrences(of: " ", with: "-")
        if let exact = BackdropStyle(rawValue: norm) {
            return exact
        }
        switch norm {
        case "contours":
            return .void
        case "obsidian-fold", "liquid-fold", "obsidianfold":
            return .fold
        case "caustic-veil", "caustic", "causticveil":
            return .caustics
        case "opal-horizon", "porcelain-horizon", "opal", "opalhorizon", "porcelainhorizon":
            return .horizon
        default:
            return nil
        }
    }
}

// MARK: - Backdrop Environment

/// Curated Apple-quiet atmospheric color environments with full Dark Obsidian and Nordic Daylight parity.
public enum BackdropEnvironment: String, CaseIterable, Codable, Equatable, Sendable {
    case obsidian
    case twilight
    case midnight
    case dawn

    public var label: String {
        switch self {
        case .obsidian: return "Obsidian"
        case .twilight: return "Twilight"
        case .midnight: return "Midnight"
        case .dawn: return "Dawn"
        }
    }

    /// Returns smoothly interpolated Dark/Light RGB palette channels for `lightMode` in `0...1`.
    public func palette(lightMode: Float) -> (
        bg: SIMD3<Float>,
        primary: SIMD3<Float>,
        secondary: SIMD3<Float>,
        accent: SIMD3<Float>
    ) {
        let t = max(0.0, min(1.0, lightMode))
        let dark = darkPalette
        let light = lightPalette
        return (
            bg: Self.mix3(dark.bg, light.bg, t),
            primary: Self.mix3(dark.primary, light.primary, t),
            secondary: Self.mix3(dark.secondary, light.secondary, t),
            accent: Self.mix3(dark.accent, light.accent, t)
        )
    }

    internal var darkPalette: (
        bg: SIMD3<Float>,
        primary: SIMD3<Float>,
        secondary: SIMD3<Float>,
        accent: SIMD3<Float>
    ) {
        switch self {
        case .obsidian:
            // Pure architectural achromatic obsidian with sculpted graphite depth (zero navy/blue cast)
            return (
                bg: SIMD3<Float>(0.035, 0.036, 0.040),
                primary: SIMD3<Float>(0.088, 0.090, 0.098),
                secondary: SIMD3<Float>(0.118, 0.120, 0.128),
                accent: SIMD3<Float>(0.215, 0.218, 0.230)
            )
        case .twilight:
            // Signature indigo-violet twilight with luminous alpine dusk sheen
            return (
                bg: SIMD3<Float>(0.034, 0.036, 0.068),
                primary: SIMD3<Float>(0.132, 0.142, 0.285),
                secondary: SIMD3<Float>(0.208, 0.142, 0.278),
                accent: SIMD3<Float>(0.335, 0.258, 0.425)
            )
        case .midnight:
            // Deep oceanic sapphire-navy with calm abyssal teal undertones
            return (
                bg: SIMD3<Float>(0.018, 0.034, 0.062),
                primary: SIMD3<Float>(0.058, 0.156, 0.256),
                secondary: SIMD3<Float>(0.082, 0.215, 0.295),
                accent: SIMD3<Float>(0.168, 0.355, 0.445)
            )
        case .dawn:
            // Warm misty dusk-apricot and slate horizon
            return (
                bg: SIMD3<Float>(0.042, 0.035, 0.054),
                primary: SIMD3<Float>(0.172, 0.125, 0.182),
                secondary: SIMD3<Float>(0.278, 0.172, 0.158),
                accent: SIMD3<Float>(0.435, 0.298, 0.232)
            )
        }
    }

    internal var lightPalette: (
        bg: SIMD3<Float>,
        primary: SIMD3<Float>,
        secondary: SIMD3<Float>,
        accent: SIMD3<Float>
    ) {
        switch self {
        case .obsidian:
            // Pure crisp architectural alabaster (Light Opal neutral surface)
            return (
                bg: SIMD3<Float>(0.952, 0.952, 0.958),
                primary: SIMD3<Float>(0.865, 0.867, 0.876),
                secondary: SIMD3<Float>(0.905, 0.907, 0.914),
                accent: SIMD3<Float>(0.992, 0.992, 0.995)
            )
        case .twilight:
            return (
                bg: SIMD3<Float>(0.874, 0.870, 0.946),
                primary: SIMD3<Float>(0.688, 0.652, 0.848),
                secondary: SIMD3<Float>(0.802, 0.742, 0.896),
                accent: SIMD3<Float>(0.962, 0.945, 0.992)
            )
        case .midnight:
            return (
                bg: SIMD3<Float>(0.825, 0.900, 0.942),
                primary: SIMD3<Float>(0.535, 0.748, 0.848),
                secondary: SIMD3<Float>(0.652, 0.825, 0.898),
                accent: SIMD3<Float>(0.948, 0.985, 0.996)
            )
        case .dawn:
            return (
                bg: SIMD3<Float>(0.922, 0.888, 0.870),
                primary: SIMD3<Float>(0.835, 0.718, 0.668),
                secondary: SIMD3<Float>(0.798, 0.742, 0.828),
                accent: SIMD3<Float>(0.992, 0.956, 0.902)
            )
        }
    }

    @inline(__always)
    private static func mix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
        a + (b - a) * t
    }
}

// MARK: - Custom Hex Color Overrides

/// Optional `#RRGGBB` color channel overrides for agent-edited backdrops.
public struct BackdropCustomColors: Codable, Equatable, Sendable {
    public var bg: String?
    public var primary: String?
    public var secondary: String?
    public var accent: String?

    public init(
        bg: String? = nil,
        primary: String? = nil,
        secondary: String? = nil,
        accent: String? = nil
    ) {
        self.bg = bg
        self.primary = primary
        self.secondary = secondary
        self.accent = accent
    }

    public var isEmpty: Bool {
        let channels = [bg, primary, secondary, accent]
        return channels.allSatisfy { val in
            guard let val else { return true }
            return Self.parseHexRGB(val) == nil
        }
    }

    /// Parses `#RRGGBB`, `RRGGBB`, or `#RGB` into normalized linear-range `[0...1]` RGB floats.
    public static func parseHexRGB(_ hex: String) -> SIMD3<Float>? {
        var trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        let expanded: String
        if trimmed.count == 3 {
            expanded = trimmed.map { "\($0)\($0)" }.joined()
        } else if trimmed.count == 6 {
            expanded = trimmed
        } else {
            return nil
        }

        guard expanded.unicodeScalars.allSatisfy({
            ($0.value >= 48 && $0.value <= 57) ||
            ($0.value >= 65 && $0.value <= 70) ||
            ($0.value >= 97 && $0.value <= 102)
        }) else {
            return nil
        }

        guard let value = UInt32(expanded, radix: 16) else { return nil }
        let r = Float((value >> 16) & 0xFF) / 255.0
        let g = Float((value >> 8) & 0xFF) / 255.0
        let b = Float(value & 0xFF) / 255.0
        return SIMD3<Float>(r, g, b)
    }

    /// Formats a `[0...1]` RGB vector as uppercase `#RRGGBB`.
    public static func formatHexRGB(_ rgb: SIMD3<Float>) -> String {
        let r = Int(round(max(0.0, min(1.0, rgb.x)) * 255.0))
        let g = Int(round(max(0.0, min(1.0, rgb.y)) * 255.0))
        let b = Int(round(max(0.0, min(1.0, rgb.z)) * 255.0))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

// MARK: - Agent-Editable Backdrop Config

/// Complete configuration for Superspace's living procedural backdrop.
/// Can be driven interactively via Settings or live-edited via a `"Backdrop"` Space artifact.
public struct BackdropConfig: Codable, Equatable, Sendable {
    public static let speedRange: ClosedRange<Float> = 0.0...3.0
    public static let zoomRange: ClosedRange<Float> = 0.7...3.0
    public static let ribbonIntensityRange: ClosedRange<Float> = 0.0...2.0

    public var style: BackdropStyle
    public var environment: BackdropEnvironment
    public var speed: Float {
        didSet {
            let clamped = Self.clamp(speed, to: Self.speedRange)
            if clamped != speed { speed = clamped }
        }
    }
    public var zoom: Float {
        didSet {
            let clamped = Self.clamp(zoom, to: Self.zoomRange)
            if clamped != zoom { zoom = clamped }
        }
    }
    public var ribbonIntensity: Float {
        didSet {
            let clamped = Self.clamp(ribbonIntensity, to: Self.ribbonIntensityRange)
            if clamped != ribbonIntensity { ribbonIntensity = clamped }
        }
    }
    public var customColors: BackdropCustomColors?
    public var sourceArtifactId: String?

    public static let `default` = BackdropConfig()

    public init(
        style: BackdropStyle = .void,
        environment: BackdropEnvironment = .obsidian,
        speed: Float = 1.0,
        zoom: Float = 1.55,
        ribbonIntensity: Float = 1.0,
        customColors: BackdropCustomColors? = nil,
        sourceArtifactId: String? = nil
    ) {
        self.style = style
        self.environment = environment
        self.speed = Self.clamp(speed, to: Self.speedRange)
        self.zoom = Self.clamp(zoom, to: Self.zoomRange)
        self.ribbonIntensity = Self.clamp(ribbonIntensity, to: Self.ribbonIntensityRange)
        self.customColors = (customColors?.isEmpty ?? true) ? nil : customColors
        self.sourceArtifactId = sourceArtifactId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let style = try container.decodeIfPresent(BackdropStyle.self, forKey: .style) ?? .void
        let environment = try container.decodeIfPresent(BackdropEnvironment.self, forKey: .environment) ?? .obsidian
        let speed = try container.decodeIfPresent(Float.self, forKey: .speed) ?? 1.0
        let zoom = try container.decodeIfPresent(Float.self, forKey: .zoom) ?? 1.55
        let ribbonIntensity = try container.decodeIfPresent(Float.self, forKey: .ribbonIntensity) ?? 1.0
        let customColors = try container.decodeIfPresent(BackdropCustomColors.self, forKey: .customColors)
        let sourceArtifactId = try container.decodeIfPresent(String.self, forKey: .sourceArtifactId)
        self.init(
            style: style,
            environment: environment,
            speed: speed,
            zoom: zoom,
            ribbonIntensity: ribbonIntensity,
            customColors: customColors,
            sourceArtifactId: sourceArtifactId
        )
    }

    /// True when driven by a Backdrop artifact or modified away from factory defaults.
    public var isCustomized: Bool {
        sourceArtifactId != nil ||
        customColors != nil ||
        style != Self.default.style ||
        environment != Self.default.environment ||
        abs(speed - Self.default.speed) > 0.001 ||
        abs(zoom - Self.default.zoom) > 0.001 ||
        abs(ribbonIntensity - Self.default.ribbonIntensity) > 0.001
    }

    /// Resolves final `(bg, primary, secondary, accent)` RGB channels for `lightMode` in `0...1`.
    /// Custom hex overrides apply directly in dark mode and gently lift with hue preservation in light mode.
    public func resolvedColors(lightMode: Float) -> (
        bg: SIMD3<Float>,
        primary: SIMD3<Float>,
        secondary: SIMD3<Float>,
        accent: SIMD3<Float>
    ) {
        let t = max(0.0, min(1.0, lightMode))
        let envPalette = environment.palette(lightMode: t)
        guard let custom = customColors else {
            return envPalette
        }

        let envDark = environment.darkPalette
        let envLight = environment.lightPalette

        func resolveChannel(
            hex: String?,
            envBase: SIMD3<Float>,
            envDarkChannel: SIMD3<Float>,
            envLightChannel: SIMD3<Float>,
            targetLightLuma: Float,
            chromaKeep: Float
        ) -> SIMD3<Float> {
            guard let hex, let parsed = BackdropCustomColors.parseHexRGB(hex) else {
                return envBase
            }
            // If the custom hex matches the active environment's dark preset within 8-bit quantization,
            // fall through to the hand-tuned dark/light environment palette.
            let diff = abs(parsed - envDarkChannel)
            if max(diff.x, max(diff.y, diff.z)) < 0.006 {
                return envBase
            }
            let lightLifted = Self.liftForLightMode(
                darkColor: parsed,
                envLightFallback: envLightChannel,
                targetLuma: targetLightLuma,
                chromaKeep: chromaKeep
            )
            return parsed + (lightLifted - parsed) * t
        }

        return (
            bg: resolveChannel(
                hex: custom.bg,
                envBase: envPalette.bg,
                envDarkChannel: envDark.bg,
                envLightChannel: envLight.bg,
                targetLightLuma: 0.89,
                chromaKeep: 0.35
            ),
            primary: resolveChannel(
                hex: custom.primary,
                envBase: envPalette.primary,
                envDarkChannel: envDark.primary,
                envLightChannel: envLight.primary,
                targetLightLuma: 0.69,
                chromaKeep: 0.55
            ),
            secondary: resolveChannel(
                hex: custom.secondary,
                envBase: envPalette.secondary,
                envDarkChannel: envDark.secondary,
                envLightChannel: envLight.secondary,
                targetLightLuma: 0.78,
                chromaKeep: 0.50
            ),
            accent: resolveChannel(
                hex: custom.accent,
                envBase: envPalette.accent,
                envDarkChannel: envDark.accent,
                envLightChannel: envLight.accent,
                targetLightLuma: 0.94,
                chromaKeep: 0.38
            )
        )
    }

    /// Parses a `BackdropConfig` from a `"Backdrop"` Space artifact (raw JSON or fenced ```json block).
    public static func parse(fromArtifact art: SpaceArtifact) -> BackdropConfig? {
        let lowerId = art.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerTitle = art.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isBackdropArtifact = (
            lowerId == "backdrop" ||
            lowerTitle == "backdrop" ||
            lowerTitle.hasPrefix("backdrop")
        )
        guard isBackdropArtifact else { return nil }

        guard let jsonString = extractJSONObject(from: art.content),
              let data = jsonString.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data, options: []),
              let dict = raw as? [String: Any] else {
            return nil
        }

        var style: BackdropStyle = .void
        if let rawStyle = dict["style"] as? String,
           let parsedStyle = BackdropStyle.parse(rawStyle) {
            style = parsedStyle
        }

        var environment: BackdropEnvironment = .obsidian
        let rawEnv = (dict["environment"] as? String) ?? (dict["preset"] as? String)
        if let envStr = rawEnv?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let parsedEnv = BackdropEnvironment(rawValue: envStr) {
            environment = parsedEnv
        }

        let speed = Self.extractFloat(dict["speed"]) ?? Self.default.speed
        let zoom = Self.extractFloat(dict["zoom"]) ?? Self.default.zoom
        let ribbonIntensity = Self.extractFloat(dict["ribbonIntensity"] ?? dict["ribbon_intensity"])
            ?? Self.default.ribbonIntensity

        var customColors: BackdropCustomColors? = nil
        if let colorDict = (dict["colors"] as? [String: Any]) ?? (dict["customColors"] as? [String: Any]) {
            let bg = Self.validatedHex(colorDict["bg"])
            let primary = Self.validatedHex(colorDict["primary"])
            let secondary = Self.validatedHex(colorDict["secondary"])
            let accent = Self.validatedHex(colorDict["accent"])
            let parsed = BackdropCustomColors(bg: bg, primary: primary, secondary: secondary, accent: accent)
            if !parsed.isEmpty {
                customColors = parsed
            }
        }

        return BackdropConfig(
            style: style,
            environment: environment,
            speed: speed,
            zoom: zoom,
            ribbonIntensity: ribbonIntensity,
            customColors: customColors,
            sourceArtifactId: art.id
        )
    }

    /// Returns a clean, deterministic, pretty-printed JSON representation suitable for a `"Backdrop"` Space artifact.
    public func toArtifactJSON() -> String {
        let darkBase = environment.darkPalette
        let bgHex = Self.normalizedHex(customColors?.bg) ?? BackdropCustomColors.formatHexRGB(darkBase.bg)
        let primaryHex = Self.normalizedHex(customColors?.primary) ?? BackdropCustomColors.formatHexRGB(darkBase.primary)
        let secondaryHex = Self.normalizedHex(customColors?.secondary) ?? BackdropCustomColors.formatHexRGB(darkBase.secondary)
        let accentHex = Self.normalizedHex(customColors?.accent) ?? BackdropCustomColors.formatHexRGB(darkBase.accent)

        return """
        {
          "style": "\(style.rawValue)",
          "environment": "\(environment.rawValue)",
          "speed": \(Self.formatJSONFloat(speed)),
          "zoom": \(Self.formatJSONFloat(zoom)),
          "ribbonIntensity": \(Self.formatJSONFloat(ribbonIntensity)),
          "colors": {
            "bg": "\(bgHex)",
            "primary": "\(primaryHex)",
            "secondary": "\(secondaryHex)",
            "accent": "\(accentHex)"
          }
        }
        """
    }

    // MARK: - Private Helpers

    @inline(__always)
    private static func clamp(_ value: Float, to range: ClosedRange<Float>) -> Float {
        guard value.isFinite else { return range.lowerBound }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    private static func liftForLightMode(
        darkColor: SIMD3<Float>,
        envLightFallback: SIMD3<Float>,
        targetLuma: Float,
        chromaKeep: Float
    ) -> SIMD3<Float> {
        let luma = darkColor.x * 0.2126 + darkColor.y * 0.7152 + darkColor.z * 0.0722
        let chroma = darkColor - SIMD3<Float>(repeating: luma)
        let lifted = SIMD3<Float>(repeating: targetLuma) + chroma * chromaKeep
        let clampedLifted = simd_clamp(lifted, SIMD3<Float>(repeating: 0.0), SIMD3<Float>(repeating: 1.0))
        // Blend gently with the environment's Nordic Daylight palette for crisp typography contrast.
        return envLightFallback * 0.35 + clampedLifted * 0.65
    }

    private static func extractFloat(_ raw: Any?) -> Float? {
        if let n = raw as? NSNumber {
            // Avoid treating JSON booleans as numeric 0/1
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.floatValue
        }
        if let s = raw as? String, let f = Float(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return f
        }
        return nil
    }

    private static func validatedHex(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        return normalizedHex(str)
    }

    private static func normalizedHex(_ raw: String?) -> String? {
        guard let raw, let rgb = BackdropCustomColors.parseHexRGB(raw) else { return nil }
        return BackdropCustomColors.formatHexRGB(rgb)
    }

    private static func formatJSONFloat(_ value: Float) -> String {
        let rounded = (Double(value) * 100.0).rounded() / 100.0
        var formatted = String(format: "%.2f", rounded)
        while formatted.hasSuffix("0") && !formatted.hasSuffix(".0") {
            formatted.removeLast()
        }
        return formatted
    }

    private static func extractJSONObject(from content: String) -> String? {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 1. Prefer an explicit ```json ... ``` (or generic ``` ... ```) fenced block.
        if let fenced = extractFencedJSON(from: trimmed) {
            return fenced
        }

        // 2. Direct JSON object.
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") {
            return trimmed
        }

        // 3. Fallback: first balanced `{ ... }` span inside surrounding markdown/prose.
        if let startIdx = trimmed.firstIndex(of: "{"),
           let endIdx = trimmed.lastIndex(of: "}"),
           startIdx < endIdx {
            return String(trimmed[startIdx...endIdx])
        }

        return nil
    }

    private static func extractFencedJSON(from text: String) -> String? {
        let lines = text.components(separatedBy: .newlines)
        var inFence = false
        var fenceMatchesJSON = false
        var collected: [String] = []
        var firstGenericJSON: String? = nil

        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.hasPrefix("```") {
                if !inFence {
                    let lang = trimmedLine.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                    inFence = true
                    fenceMatchesJSON = (lang == "json" || lang == "jsonc")
                    collected.removeAll(keepingCapacity: true)
                } else {
                    let candidate = collected.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if candidate.hasPrefix("{") && candidate.hasSuffix("}") {
                        if fenceMatchesJSON {
                            return candidate
                        }
                        if firstGenericJSON == nil {
                            firstGenericJSON = candidate
                        }
                    }
                    inFence = false
                    fenceMatchesJSON = false
                    collected.removeAll(keepingCapacity: true)
                }
            } else if inFence {
                collected.append(line)
            }
        }

        return firstGenericJSON
    }
}
