import Foundation
import CoreGraphics
import ZeroKitUI

public enum WindowPresentationMode: String, CaseIterable, Codable, Equatable, Sendable {
    /// Standard movable macOS desktop window.
    case window
    /// Summonable full-bleed OS Plane (`1.0`) <-> transparent click-through Ambient Floating Sky (`0.0`).
    case osPlane

    public var label: String {
        switch self {
        case .window: return "Window"
        case .osPlane: return "OS Space"
        }
    }
}

/// Controls how the collapsed Ambient Floating Desktop Orb behaves when OS Space is hidden.
public enum AmbientOrbMode: String, Codable, Equatable, Sendable, CaseIterable {
    /// Pure 44pt floating Pearl Orb; never expands on hover (expands only for active voice, pending approval, or explicit staging).
    case orbOnly
    /// 44pt floating Pearl Orb that expands on intentional hover dwell into a compact 320pt bar and tucks back when idle.
    case autoTuck
    /// Always-visible compact 320pt floating desktop bar.
    case alwaysBar

    public var label: String {
        switch self {
        case .orbOnly: return "Orb only"
        case .autoTuck: return "Auto-tuck"
        case .alwaysBar: return "Bar"
        }
    }
}

/// Persisted lightweight local UI preferences (`~/Library/Application Support/Superspace/preferences.json`,
/// with seamless read-fallback from legacy `SuperspaceMetal/preferences.json`).
/// Controls when Superspace automatically speaks concise agent replies aloud.
public enum VoiceReplyMode: String, Codable, Equatable, Sendable {
    /// Mirror modality: speaks automatically when the prompt came from voice/wake word; silent when typed.
    case voiceTurns
    /// Speaks concise verdicts for every completed assistant reply.
    case always
    /// Never speaks automatically (manual Speak button on any turn remains available).
    case off
}

/// Voice persona synthesized by the Mac Studio Swift MLX TTS daemon.
public enum VoiceReplyPersona: String, Codable, Equatable, Sendable {
    case ari
    case jarvis
    case alba
    case marius

    public var displayName: String {
        switch self {
        case .ari: return "Ari"
        case .jarvis: return "Jarvis"
        case .alba: return "Alba"
        case .marius: return "Marius"
        }
    }
}

/// Normalized `[0...1]` screen-space anchor for the draggable Ambient Floating Orb / Capsule.
public struct AmbientAnchorPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x.isFinite ? max(0.0, min(1.0, x)) : 0.5
        self.y = y.isFinite ? max(0.0, min(1.0, y)) : 0.92
    }

    private enum CodingKeys: String, CodingKey {
        case x
        case y
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawX = try container.decode(Double.self, forKey: .x)
        let rawY = try container.decode(Double.self, forKey: .y)
        self.init(x: rawX, y: rawY)
    }
}

public struct AppPreferences: Codable, Equatable, Sendable {
    public var presentationMode: WindowPresentationMode
    public var ambientOrbMode: AmbientOrbMode
    public var ambientAutoTuck: Bool {
        get { ambientOrbMode != .alwaysBar }
        set { ambientOrbMode = newValue ? (ambientOrbMode == .orbOnly ? .orbOnly : .autoTuck) : .alwaysBar }
    }
    public var wakeWordEnabled: Bool
    public var wakePhrase: String
    public var voiceAutoSend: Bool
    public var voiceHoldToTalkEnabled: Bool
    public var fiveFingerSpaceGesture: Bool
    public var voiceReplyMode: VoiceReplyMode
    public var voiceReplyPersona: VoiceReplyPersona
    public var lightMode: Bool
    public var paletteContrast: PaletteContrast
    public var backdropStyle: BackdropStyle
    public var backdropEnvironment: BackdropEnvironment?
    public var ambientAnchorNormX: Double?
    public var ambientAnchorNormY: Double?
    public var ambientOrbPositionsByDisplay: [String: AmbientAnchorPoint]?
    public var lastAmbientDisplayKey: String?
    public var companionEyeColor: LivingOrbEyeColor
    public var companionVesselFinish: LivingOrbVesselFinish
    public var companionExpressivity: LivingOrbExpressivity
    public var companionIdleStyle: LivingOrbIdleStyle
    public var autoCheckUpdates: Bool
    public var allowDesktopMode: Bool
    public var mlxPointerEnabled: Bool
    public var mlxPointerURL: String

    public init(
        presentationMode: WindowPresentationMode = .window,
        ambientAutoTuck: Bool = true,
        ambientOrbMode: AmbientOrbMode? = nil,
        wakeWordEnabled: Bool = false,
        wakePhrase: String = "Hey Space",
        voiceAutoSend: Bool = true,
        voiceHoldToTalkEnabled: Bool = true,
        fiveFingerSpaceGesture: Bool = true,
        voiceReplyMode: VoiceReplyMode = .voiceTurns,
        voiceReplyPersona: VoiceReplyPersona = .ari,
        lightMode: Bool = false,
        paletteContrast: PaletteContrast = .standard,
        backdropStyle: BackdropStyle = .void,
        backdropEnvironment: BackdropEnvironment? = nil,
        ambientAnchorNormX: Double? = nil,
        ambientAnchorNormY: Double? = nil,
        ambientOrbPositionsByDisplay: [String: AmbientAnchorPoint]? = nil,
        lastAmbientDisplayKey: String? = nil,
        companionEyeColor: LivingOrbEyeColor = .glacier,
        companionVesselFinish: LivingOrbVesselFinish = .obsidian,
        companionExpressivity: LivingOrbExpressivity = .balanced,
        companionIdleStyle: LivingOrbIdleStyle = .eyes,
        autoCheckUpdates: Bool = true,
        allowDesktopMode: Bool = true,
        mlxPointerEnabled: Bool = false,
        mlxPointerURL: String = ""
    ) {
        self.presentationMode = presentationMode
        self.ambientOrbMode = ambientOrbMode ?? (ambientAutoTuck ? .autoTuck : .alwaysBar)
        self.wakeWordEnabled = wakeWordEnabled
        self.wakePhrase = wakePhrase
        self.voiceAutoSend = voiceAutoSend
        self.voiceHoldToTalkEnabled = voiceHoldToTalkEnabled
        self.fiveFingerSpaceGesture = fiveFingerSpaceGesture
        self.voiceReplyMode = voiceReplyMode
        self.voiceReplyPersona = voiceReplyPersona
        self.lightMode = lightMode
        self.paletteContrast = paletteContrast
        self.backdropStyle = backdropStyle
        self.backdropEnvironment = backdropEnvironment
        self.ambientAnchorNormX = ambientAnchorNormX.flatMap { $0.isFinite ? max(0.0, min(1.0, $0)) : nil }
        self.ambientAnchorNormY = ambientAnchorNormY.flatMap { $0.isFinite ? max(0.0, min(1.0, $0)) : nil }
        if let rawPositions = ambientOrbPositionsByDisplay {
            var sanitized: [String: AmbientAnchorPoint] = [:]
            for (k, pt) in rawPositions {
                let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedKey.isEmpty else { continue }
                sanitized[trimmedKey] = AmbientAnchorPoint(x: pt.x, y: pt.y)
            }
            self.ambientOrbPositionsByDisplay = sanitized.isEmpty ? nil : sanitized
        } else {
            self.ambientOrbPositionsByDisplay = nil
        }
        let trimmedLastDisplay = lastAmbientDisplayKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastAmbientDisplayKey = (trimmedLastDisplay?.isEmpty == false) ? trimmedLastDisplay : nil
        self.companionEyeColor = companionEyeColor
        self.companionVesselFinish = companionVesselFinish
        self.companionExpressivity = companionExpressivity
        self.companionIdleStyle = companionIdleStyle
        self.autoCheckUpdates = autoCheckUpdates
        self.allowDesktopMode = allowDesktopMode
        self.mlxPointerEnabled = mlxPointerEnabled
        self.mlxPointerURL = mlxPointerURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private enum CodingKeys: String, CodingKey {
        case presentationMode
        case ambientOrbMode
        case ambientAutoTuck
        case wakeWordEnabled
        case wakePhrase
        case voiceAutoSend
        case voiceHoldToTalkEnabled
        case fiveFingerSpaceGesture
        case voiceReplyMode
        case voiceReplyPersona
        case lightMode
        case paletteContrast
        case backdropStyle
        case backdropEnvironment
        case ambientAnchorNormX
        case ambientAnchorNormY
        case ambientOrbPositionsByDisplay
        case lastAmbientDisplayKey
        case companionEyeColor
        case companionVesselFinish
        case companionExpressivity
        case companionIdleStyle
        case autoCheckUpdates
        case allowDesktopMode
        case mlxPointerEnabled
        case mlxPointerURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.presentationMode = try container.decodeIfPresent(WindowPresentationMode.self, forKey: .presentationMode) ?? .window
        if let rawOrbMode = try? container.decodeIfPresent(String.self, forKey: .ambientOrbMode),
           let decodedOrbMode = AmbientOrbMode(rawValue: rawOrbMode) {
            self.ambientOrbMode = decodedOrbMode
        } else {
            let legacyAutoTuck = try container.decodeIfPresent(Bool.self, forKey: .ambientAutoTuck) ?? true
            self.ambientOrbMode = legacyAutoTuck ? .autoTuck : .alwaysBar
        }
        self.wakeWordEnabled = try container.decodeIfPresent(Bool.self, forKey: .wakeWordEnabled) ?? false
        let decodedPhrase = try container.decodeIfPresent(String.self, forKey: .wakePhrase)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.wakePhrase = (decodedPhrase?.isEmpty == false) ? decodedPhrase! : "Hey Space"
        self.voiceAutoSend = try container.decodeIfPresent(Bool.self, forKey: .voiceAutoSend) ?? true
        self.voiceHoldToTalkEnabled = try container.decodeIfPresent(Bool.self, forKey: .voiceHoldToTalkEnabled) ?? true
        self.fiveFingerSpaceGesture = try container.decodeIfPresent(Bool.self, forKey: .fiveFingerSpaceGesture) ?? true
        self.voiceReplyMode = try container.decodeIfPresent(VoiceReplyMode.self, forKey: .voiceReplyMode) ?? .voiceTurns
        self.voiceReplyPersona = try container.decodeIfPresent(VoiceReplyPersona.self, forKey: .voiceReplyPersona) ?? .ari
        self.lightMode = try container.decodeIfPresent(Bool.self, forKey: .lightMode) ?? false
        self.paletteContrast = try container.decodeIfPresent(PaletteContrast.self, forKey: .paletteContrast) ?? .standard
        self.backdropStyle = try container.decodeIfPresent(BackdropStyle.self, forKey: .backdropStyle) ?? .void
        self.backdropEnvironment = try container.decodeIfPresent(BackdropEnvironment.self, forKey: .backdropEnvironment)
        let rawAX = try container.decodeIfPresent(Double.self, forKey: .ambientAnchorNormX)
        let rawAY = try container.decodeIfPresent(Double.self, forKey: .ambientAnchorNormY)
        self.ambientAnchorNormX = rawAX.flatMap { $0.isFinite ? max(0.0, min(1.0, $0)) : nil }
        self.ambientAnchorNormY = rawAY.flatMap { $0.isFinite ? max(0.0, min(1.0, $0)) : nil }
        if let rawPositions = try container.decodeIfPresent([String: AmbientAnchorPoint].self, forKey: .ambientOrbPositionsByDisplay) {
            var sanitized: [String: AmbientAnchorPoint] = [:]
            for (k, pt) in rawPositions {
                let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedKey.isEmpty else { continue }
                sanitized[trimmedKey] = AmbientAnchorPoint(x: pt.x, y: pt.y)
            }
            self.ambientOrbPositionsByDisplay = sanitized.isEmpty ? nil : sanitized
        } else {
            self.ambientOrbPositionsByDisplay = nil
        }
        let decodedLastDisplay = try container.decodeIfPresent(String.self, forKey: .lastAmbientDisplayKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.lastAmbientDisplayKey = (decodedLastDisplay?.isEmpty == false) ? decodedLastDisplay : nil
        self.companionEyeColor = try container.decodeIfPresent(LivingOrbEyeColor.self, forKey: .companionEyeColor) ?? .glacier
        self.companionVesselFinish = try container.decodeIfPresent(LivingOrbVesselFinish.self, forKey: .companionVesselFinish) ?? .obsidian
        self.companionExpressivity = try container.decodeIfPresent(LivingOrbExpressivity.self, forKey: .companionExpressivity) ?? .balanced
        self.companionIdleStyle = try container.decodeIfPresent(LivingOrbIdleStyle.self, forKey: .companionIdleStyle) ?? .eyes
        self.autoCheckUpdates = try container.decodeIfPresent(Bool.self, forKey: .autoCheckUpdates) ?? true
        self.allowDesktopMode = try container.decodeIfPresent(Bool.self, forKey: .allowDesktopMode) ?? true
        self.mlxPointerEnabled = try container.decodeIfPresent(Bool.self, forKey: .mlxPointerEnabled) ?? false
        self.mlxPointerURL = (try container.decodeIfPresent(String.self, forKey: .mlxPointerURL) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(presentationMode, forKey: .presentationMode)
        try container.encode(ambientOrbMode, forKey: .ambientOrbMode)
        try container.encode(ambientOrbMode != .alwaysBar, forKey: .ambientAutoTuck)
        try container.encode(wakeWordEnabled, forKey: .wakeWordEnabled)
        try container.encode(wakePhrase, forKey: .wakePhrase)
        try container.encode(voiceAutoSend, forKey: .voiceAutoSend)
        try container.encode(voiceHoldToTalkEnabled, forKey: .voiceHoldToTalkEnabled)
        try container.encode(fiveFingerSpaceGesture, forKey: .fiveFingerSpaceGesture)
        try container.encode(voiceReplyMode, forKey: .voiceReplyMode)
        try container.encode(voiceReplyPersona, forKey: .voiceReplyPersona)
        try container.encode(lightMode, forKey: .lightMode)
        try container.encode(paletteContrast, forKey: .paletteContrast)
        try container.encode(backdropStyle, forKey: .backdropStyle)
        try container.encodeIfPresent(backdropEnvironment, forKey: .backdropEnvironment)
        try container.encodeIfPresent(ambientAnchorNormX, forKey: .ambientAnchorNormX)
        try container.encodeIfPresent(ambientAnchorNormY, forKey: .ambientAnchorNormY)
        try container.encodeIfPresent(ambientOrbPositionsByDisplay, forKey: .ambientOrbPositionsByDisplay)
        try container.encodeIfPresent(lastAmbientDisplayKey, forKey: .lastAmbientDisplayKey)
        try container.encode(companionEyeColor, forKey: .companionEyeColor)
        try container.encode(companionVesselFinish, forKey: .companionVesselFinish)
        try container.encode(companionExpressivity, forKey: .companionExpressivity)
        try container.encode(companionIdleStyle, forKey: .companionIdleStyle)
        try container.encode(autoCheckUpdates, forKey: .autoCheckUpdates)
        try container.encode(allowDesktopMode, forKey: .allowDesktopMode)
        try container.encode(mlxPointerEnabled, forKey: .mlxPointerEnabled)
        try container.encode(mlxPointerURL, forKey: .mlxPointerURL)
    }

    private static var fallbackApplicationSupportDirectory: URL {
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        #else
        return URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        #endif
    }

    public static var defaultFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fallbackApplicationSupportDirectory
        return base
            .appendingPathComponent("Superspace", isDirectory: true)
            .appendingPathComponent("preferences.json")
    }

    public static var legacyFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fallbackApplicationSupportDirectory
        return base
            .appendingPathComponent("SuperspaceMetal", isDirectory: true)
            .appendingPathComponent("preferences.json")
    }

    /// Returns `<stateDir>/preferences.json` when an explicit isolated `stateDir` is configured, or `nil` for default production storage.
    public static func preferencesFileURL(stateDir: String?) -> URL? {
        guard let raw = stateDir?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: raw, isDirectory: true).appendingPathComponent("preferences.json")
    }

    private static func isRegularFileInRealDir(_ url: URL) -> Bool {
        var dirSt = stat()
        guard lstat(url.deletingLastPathComponent().path, &dirSt) == 0,
              (dirSt.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    public static func load(from url: URL? = nil) -> AppPreferences {
        if let explicit = url {
            if isRegularFileInRealDir(explicit),
               let data = try? Data(contentsOf: explicit),
               let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) {
                return decoded
            }
            return AppPreferences()
        }
        if isRegularFileInRealDir(defaultFileURL),
           let data = try? Data(contentsOf: defaultFileURL),
           let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) {
            return decoded
        }
        if isRegularFileInRealDir(legacyFileURL),
           let legacyData = try? Data(contentsOf: legacyFileURL),
           let decoded = try? JSONDecoder().decode(AppPreferences.self, from: legacyData) {
            return decoded
        }
        return AppPreferences()
    }

    public func save(to url: URL? = nil) {
        let target = url ?? Self.defaultFileURL
        let dir = target.deletingLastPathComponent()
        var dirSt = stat()
        if lstat(dir.path, &dirSt) == 0 {
            guard (dirSt.st_mode & S_IFMT) == S_IFDIR else { return }
        } else {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard lstat(dir.path, &dirSt) == 0 && (dirSt.st_mode & S_IFMT) == S_IFDIR else { return }
        }
        var leafSt = stat()
        if lstat(target.path, &leafSt) == 0 && (leafSt.st_mode & S_IFMT) != S_IFREG { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(self) else { return }
        let tmp = dir.appendingPathComponent(".preferences.\(UUID().uuidString).tmp")
        do {
            try data.write(to: tmp, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
            _ = try FileManager.default.replaceItemAt(target, withItemAt: tmp)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
        }
    }

    public static func parkedFileURL(for preferencesURL: URL? = nil) -> URL {
        let base = (preferencesURL ?? defaultFileURL).deletingLastPathComponent()
        return base.appendingPathComponent("preferences.parked.json")
    }

    public static func hasParkedPreferences(for preferencesURL: URL? = nil) -> Bool {
        let parked = parkedFileURL(for: preferencesURL)
        return isRegularFileInRealDir(parked)
    }

    /// Parks current preferences into `preferences.parked.json` (refusing to overwrite an existing parked backup)
    /// and removes `preferences.json` so the app can run with clean first-run defaults until unparked.
    @discardableResult
    public static func park(current preferences: AppPreferences, at preferencesURL: URL? = nil) -> Bool {
        let target = preferencesURL ?? defaultFileURL
        let parked = parkedFileURL(for: preferencesURL)
        let dir = parked.deletingLastPathComponent()
        var dirSt = stat()
        if lstat(dir.path, &dirSt) == 0 && (dirSt.st_mode & S_IFMT) != S_IFDIR {
            return false
        }
        var st = stat()
        if lstat(parked.path, &st) == 0 {
            return false
        }
        preferences.save(to: parked)
        guard hasParkedPreferences(for: preferencesURL) else { return false }
        if isRegularFileInRealDir(target) {
            try? FileManager.default.removeItem(at: target)
        }
        return true
    }

    /// Atomically restores `preferences.parked.json` back to `preferences.json` and returns the restored preferences.
    @discardableResult
    public static func unpark(at preferencesURL: URL? = nil) -> AppPreferences? {
        let target = preferencesURL ?? defaultFileURL
        let parked = parkedFileURL(for: preferencesURL)
        guard isRegularFileInRealDir(parked),
              let data = try? Data(contentsOf: parked),
              let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            return nil
        }
        let dir = target.deletingLastPathComponent()
        var dirSt = stat()
        if lstat(dir.path, &dirSt) == 0 {
            guard (dirSt.st_mode & S_IFMT) == S_IFDIR else { return nil }
        } else {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard lstat(dir.path, &dirSt) == 0 && (dirSt.st_mode & S_IFMT) == S_IFDIR else { return nil }
        }
        var targetSt = stat()
        if lstat(target.path, &targetSt) == 0 && (targetSt.st_mode & S_IFMT) != S_IFREG {
            return nil
        }
        do {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: parked)
        } catch {
            // Fallback: write atomically to target then remove parked backup only if target exists as regular file
            decoded.save(to: target)
            if isRegularFileInRealDir(target) {
                try? FileManager.default.removeItem(at: parked)
            }
        }
        return decoded
    }
}

public enum ArtifactSceneMode: Int, CaseIterable, Sendable {
    case vivid = 0
    case white = 1
    case dark = 2
    case quad = 3
    case webOSR = 4
    case nativeSurface = 5

    public var label: String {
        switch self {
        case .vivid: return "Vivid Prism"
        case .white: return "Stark White"
        case .dark: return "Obsidian Void"
        case .quad: return "Quad Stress"
        case .webOSR: return "Live Web · IOSurface"
        case .nativeSurface: return "Native Surface"
        }
    }

    public var shortLabel: String {
        switch self {
        case .vivid: return "Vivid"
        case .white: return "White"
        case .dark: return "Dark"
        case .quad: return "Quad"
        case .webOSR: return "Web"
        case .nativeSurface: return "Surface"
        }
    }

    /// True if this mode continuously animates a procedural GPU shader every frame.
    public var isContinuouslyAnimatedShader: Bool {
        switch self {
        case .vivid, .white, .dark, .quad: return true
        case .webOSR, .nativeSurface: return false
        }
    }
}

// MARK: - Multi-Slot Living Canvas

public enum CompanionSlotKind: String, CaseIterable, Equatable, Sendable {
    case flow
    case diffs
    case terminal
    case surface
    case web
    case shader
    case settings
    case appWindow
    case orchestration
    case swiftui
    case fileViewer

    public var isStandaloneCanvasPosture: Bool {
        self == .flow || self == .settings || self == .orchestration
    }

    public var label: String {
        switch self {
        case .flow: return "Tasks"
        case .diffs: return "Changes"
        case .terminal: return "Terminal"
        case .surface: return "Surface"
        case .web: return "Preview"
        case .shader: return "Shaders"
        case .settings: return "Settings"
        case .appWindow: return "App"
        case .orchestration: return "Constellation"
        case .swiftui: return "SwiftUI"
        case .fileViewer: return "File"
        }
    }

    public var shortLabel: String {
        switch self {
        case .flow: return "Tasks"
        case .diffs: return "Changes"
        case .terminal: return "Terminal"
        case .surface: return "Surface"
        case .web: return "Preview"
        case .shader: return "Shaders"
        case .settings: return "Settings"
        case .appWindow: return "App"
        case .orchestration: return "Constellation"
        case .swiftui: return "SwiftUI"
        case .fileViewer: return "File"
        }
    }

    public var isBoundedViewport: Bool {
        switch self {
        case .terminal, .web, .shader, .appWindow, .swiftui: return true
        case .flow, .diffs, .surface, .settings, .orchestration, .fileViewer: return false
        }
    }
}

/// Responsive viewport preset for the Live Web Preview (`.web`) companion slot.
public enum WebPreviewViewportMode: String, CaseIterable, Equatable, Sendable {
    case desktop
    case iphone

    public static let iPhoneViewportWidthPt: CGFloat = 390

    public var label: String {
        switch self {
        case .desktop: return "Desktop"
        case .iphone: return "iPhone"
        }
    }
}

/// Read-only workspace file preview model populated by `GET /api/sessions/:id/file?meta=1`.
public struct FilePreviewModel: Equatable, Sendable {
    public let path: String
    public let name: String
    public let kind: String
    public let mime: String
    public let language: String
    public let size: Int
    public let truncated: Bool
    public let lines: [String]
    public let error: String?

    public init(
        path: String,
        name: String? = nil,
        kind: String,
        mime: String = "text/plain",
        language: String? = nil,
        size: Int = 0,
        truncated: Bool = false,
        lines: [String] = [],
        error: String? = nil
    ) {
        self.path = path
        self.name = (name?.isEmpty == false) ? name! : (path as NSString).lastPathComponent
        self.kind = kind
        self.mime = mime
        let ext = (path as NSString).pathExtension.lowercased()
        if let explicitLang = language?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitLang.isEmpty {
            self.language = explicitLang.lowercased()
        } else if !ext.isEmpty {
            self.language = ext
        } else if kind == "html" || kind == "svg" || kind == "mermaid" {
            self.language = kind
        } else {
            self.language = "text"
        }
        self.size = max(0, size)
        self.truncated = truncated
        self.lines = lines
        self.error = error
    }

    public var isInlineTextKind: Bool {
        kind == "code" || kind == "html" || kind == "svg" || kind == "mermaid"
    }
}

// MARK: - Structured Review Findings & Revision-Bound Fix Selected (Matches shared/types.ts)

public struct ReviewFindingAnchorModel: Equatable, Sendable, Codable {
    public let path: String
    public let startLine: Int
    public let endLine: Int
    public let lineHash: String?
    public let revisionDigest: String?

    public init(
        path: String,
        startLine: Int,
        endLine: Int,
        lineHash: String? = nil,
        revisionDigest: String? = nil
    ) {
        self.path = path
        self.startLine = max(1, startLine)
        self.endLine = max(self.startLine, endLine)
        self.lineHash = lineHash
        self.revisionDigest = revisionDigest
    }

    public var formattedLocation: String {
        startLine == endLine ? "\(path):\(startLine)" : "\(path):\(startLine)-\(endLine)"
    }
}

public struct ReviewFindingVoteModel: Equatable, Sendable, Codable {
    public let backend: String
    public let verdict: String // "agree" | "disagree"
    public let note: String?

    public init(backend: String, verdict: String, note: String? = nil) {
        self.backend = backend
        self.verdict = verdict
        let trimmed = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.note = (trimmed?.isEmpty == false) ? trimmed : nil
    }
}

public struct ReviewFindingModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let reviewId: String
    public let sourceSessionId: String
    public let title: String
    public let body: String
    public let priority: Int // 0..3
    public let category: String?
    public let tags: [String]
    public let confidence: Double
    public let anchor: ReviewFindingAnchorModel?
    public let outdated: Bool
    public let excerpt: String?
    public let suggestion: String?
    public let raisedBy: [String]
    public let votes: [ReviewFindingVoteModel]
    public var state: String // "open" | "sent" | "addressed" | "dismissed"
    public let mergedIds: [String]?
    public let reviewIds: [String]?
    public let createdAt: Double
    public var updatedAt: Double

    public init(
        id: String,
        reviewId: String,
        sourceSessionId: String = "",
        title: String,
        body: String,
        priority: Int = 2,
        category: String? = nil,
        tags: [String] = [],
        confidence: Double = 1.0,
        anchor: ReviewFindingAnchorModel? = nil,
        outdated: Bool = false,
        excerpt: String? = nil,
        suggestion: String? = nil,
        raisedBy: [String] = [],
        votes: [ReviewFindingVoteModel] = [],
        state: String = "open",
        mergedIds: [String]? = nil,
        reviewIds: [String]? = nil,
        createdAt: Double = 0,
        updatedAt: Double = 0
    ) {
        self.id = id
        self.reviewId = reviewId
        self.sourceSessionId = sourceSessionId
        self.title = title
        self.body = body
        self.priority = max(0, min(3, priority))
        self.category = category
        self.tags = tags
        self.confidence = confidence
        self.anchor = anchor
        self.outdated = outdated
        self.excerpt = excerpt
        self.suggestion = suggestion
        self.raisedBy = raisedBy
        self.votes = votes
        self.state = state
        self.mergedIds = mergedIds
        self.reviewIds = reviewIds
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, reviewId, sourceSessionId, title, body, priority, category, tags
        case confidence, anchor, outdated, excerpt, suggestion, raisedBy, votes
        case state, mergedIds, reviewIds, createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let reviewId = try c.decodeIfPresent(String.self, forKey: .reviewId) ?? ""
        let sourceSessionId = try c.decodeIfPresent(String.self, forKey: .sourceSessionId) ?? ""
        let title = try c.decode(String.self, forKey: .title)
        let body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        let priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 2
        let category = try c.decodeIfPresent(String.self, forKey: .category)
        let tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        let confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1.0
        let anchor = try c.decodeIfPresent(ReviewFindingAnchorModel.self, forKey: .anchor)
        let outdated = try c.decodeIfPresent(Bool.self, forKey: .outdated) ?? false
        let excerpt = try c.decodeIfPresent(String.self, forKey: .excerpt)
        let suggestion = try c.decodeIfPresent(String.self, forKey: .suggestion)
        let raisedBy = try c.decodeIfPresent([String].self, forKey: .raisedBy) ?? []
        let votes = try c.decodeIfPresent([ReviewFindingVoteModel].self, forKey: .votes) ?? []
        let state = try c.decodeIfPresent(String.self, forKey: .state) ?? "open"
        let mergedIds = try c.decodeIfPresent([String].self, forKey: .mergedIds)
        let reviewIds = try c.decodeIfPresent([String].self, forKey: .reviewIds)
        let createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        let updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        self.init(
            id: id,
            reviewId: reviewId,
            sourceSessionId: sourceSessionId,
            title: title,
            body: body,
            priority: priority,
            category: category,
            tags: tags,
            confidence: confidence,
            anchor: anchor,
            outdated: outdated,
            excerpt: excerpt,
            suggestion: suggestion,
            raisedBy: raisedBy,
            votes: votes,
            state: state,
            mergedIds: mergedIds,
            reviewIds: reviewIds,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    public var priorityTag: String { "P\(priority)" }

    public static func formatBackendLabel(_ backend: String) -> String {
        switch backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        default:
            let trimmed = backend.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Reviewer" : trimmed
        }
    }

    public var disagreeVotes: [ReviewFindingVoteModel] {
        votes.filter { $0.verdict.lowercased() == "disagree" }
    }

    public var provenanceSummary: String {
        var parts: [String] = []
        let raised = raisedBy.map(Self.formatBackendLabel).filter { !$0.isEmpty }
        if !raised.isEmpty {
            parts.append(raised.joined(separator: " · "))
        }
        let dCount = disagreeVotes.count
        if dCount > 0 {
            parts.append("\(dCount) disagrees")
        }
        return parts.joined(separator: " · ")
    }

    public var disagreementWhisper: String? {
        guard let first = disagreeVotes.first else { return nil }
        let label = Self.formatBackendLabel(first.backend)
        if let note = first.note, !note.isEmpty {
            return "\(label) disagrees — \(note)"
        }
        return "\(label) disagrees"
    }

    public var statusPillLabel: String? {
        switch state {
        case "sent": return "Fix requested"
        case "addressed": return "Addressed"
        case "dismissed": return "Dismissed"
        default: return nil
        }
    }
}

public struct ForwardSelectedFindingsResultModel: Equatable, Sendable, Codable {
    public let ok: Bool
    public let targetId: String
    public let findingIds: [String]
    public let sentCount: Int
    public let omittedIds: [String]?
    public let stale: Bool?

    public init(
        ok: Bool = true,
        targetId: String,
        findingIds: [String],
        sentCount: Int,
        omittedIds: [String]? = nil,
        stale: Bool? = nil
    ) {
        self.ok = ok
        self.targetId = targetId
        self.findingIds = findingIds
        self.sentCount = sentCount
        self.omittedIds = omittedIds
        self.stale = stale
    }
}

/// Authoritative host snapshot returned by `GET /api/sessions/:id/review-info` for
/// two-step human confirmation before forwarding blind second-opinion findings to the builder session.
public struct ReviewForwardInfoModel: Equatable, Sendable, Codable {
    public let sessionId: String
    public let reviewOf: String
    public let replyDigest: String?
    public let replyPreview: String?
    public let replyChars: Int
    public let auditorPhase: String
    public let targetExists: Bool
    public let targetArchived: Bool
    public let targetTitle: String
    public let targetPhase: String
    public let targetPendingCount: Int
    public var findings: [ReviewFindingModel]
    public let disagreementCount: Int
    public let councilReviewIds: [String]?
    public let stale: Bool
    public let staleReason: String?
    public let reviewedHeadOid: String?
    public let currentHeadOid: String?
    public let reviewedDiffDigest: String?
    public let currentDiffDigest: String?

    public init(
        sessionId: String,
        reviewOf: String,
        replyDigest: String? = nil,
        replyPreview: String? = nil,
        replyChars: Int = 0,
        auditorPhase: String = "idle",
        targetExists: Bool = true,
        targetArchived: Bool = false,
        targetTitle: String = "Original session",
        targetPhase: String = "idle",
        targetPendingCount: Int = 0,
        findings: [ReviewFindingModel] = [],
        disagreementCount: Int = 0,
        councilReviewIds: [String]? = nil,
        stale: Bool = false,
        staleReason: String? = nil,
        reviewedHeadOid: String? = nil,
        currentHeadOid: String? = nil,
        reviewedDiffDigest: String? = nil,
        currentDiffDigest: String? = nil
    ) {
        self.sessionId = sessionId
        self.reviewOf = reviewOf
        let trimmedDigest = replyDigest?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.replyDigest = (trimmedDigest?.isEmpty == false) ? trimmedDigest : nil
        let trimmedPreview = replyPreview?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.replyPreview = (trimmedPreview?.isEmpty == false) ? replyPreview : nil
        self.replyChars = max(0, replyChars)
        self.auditorPhase = auditorPhase
        self.targetExists = targetExists
        self.targetArchived = targetArchived
        self.targetTitle = targetTitle
        self.targetPhase = targetPhase
        self.targetPendingCount = max(0, targetPendingCount)
        self.findings = findings
        self.disagreementCount = max(0, disagreementCount)
        self.councilReviewIds = councilReviewIds
        self.stale = stale
        let cleanStaleReason = staleReason?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.staleReason = (cleanStaleReason?.isEmpty == false) ? cleanStaleReason : nil
        let cleanRevHead = reviewedHeadOid?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reviewedHeadOid = (cleanRevHead?.isEmpty == false) ? cleanRevHead : nil
        let cleanCurHead = currentHeadOid?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentHeadOid = (cleanCurHead?.isEmpty == false) ? cleanCurHead : nil
        let cleanRevDiff = reviewedDiffDigest?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.reviewedDiffDigest = (cleanRevDiff?.isEmpty == false) ? cleanRevDiff : nil
        let cleanCurDiff = currentDiffDigest?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.currentDiffDigest = (cleanCurDiff?.isEmpty == false) ? cleanCurDiff : nil
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId
        case reviewOf
        case replyDigest
        case replyPreview
        case replyChars
        case auditorPhase
        case targetExists
        case targetArchived
        case targetTitle
        case targetPhase
        case targetPendingCount
        case findings
        case disagreementCount
        case councilReviewIds
        case stale
        case staleReason
        case reviewedHeadOid
        case currentHeadOid
        case reviewedDiffDigest
        case currentDiffDigest
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let sid = try c.decodeIfPresent(String.self, forKey: .sessionId) ?? ""
        let reviewOf = try c.decode(String.self, forKey: .reviewOf)
        let replyDigest = try c.decodeIfPresent(String.self, forKey: .replyDigest)
        let replyPreview = try c.decodeIfPresent(String.self, forKey: .replyPreview)
        let replyChars = try c.decodeIfPresent(Int.self, forKey: .replyChars) ?? 0
        let auditorPhase = try c.decodeIfPresent(String.self, forKey: .auditorPhase) ?? "exited"
        let targetExists = try c.decodeIfPresent(Bool.self, forKey: .targetExists) ?? false
        let targetArchived = try c.decodeIfPresent(Bool.self, forKey: .targetArchived) ?? false
        let targetTitle = try c.decodeIfPresent(String.self, forKey: .targetTitle) ?? "Original session"
        let targetPhase = try c.decodeIfPresent(String.self, forKey: .targetPhase) ?? "exited"
        let targetPendingCount = try c.decodeIfPresent(Int.self, forKey: .targetPendingCount) ?? 0
        let findings = try c.decodeIfPresent([ReviewFindingModel].self, forKey: .findings) ?? []
        let disagreementCount = try c.decodeIfPresent(Int.self, forKey: .disagreementCount)
            ?? findings.filter { !$0.disagreeVotes.isEmpty }.count
        let councilReviewIds = try c.decodeIfPresent([String].self, forKey: .councilReviewIds)
        let stale = try c.decodeIfPresent(Bool.self, forKey: .stale) ?? false
        let staleReason = try c.decodeIfPresent(String.self, forKey: .staleReason)
        let reviewedHeadOid = try c.decodeIfPresent(String.self, forKey: .reviewedHeadOid)
        let currentHeadOid = try c.decodeIfPresent(String.self, forKey: .currentHeadOid)
        let reviewedDiffDigest = try c.decodeIfPresent(String.self, forKey: .reviewedDiffDigest)
        let currentDiffDigest = try c.decodeIfPresent(String.self, forKey: .currentDiffDigest)
        self.init(
            sessionId: sid,
            reviewOf: reviewOf,
            replyDigest: replyDigest,
            replyPreview: replyPreview,
            replyChars: replyChars,
            auditorPhase: auditorPhase,
            targetExists: targetExists,
            targetArchived: targetArchived,
            targetTitle: targetTitle,
            targetPhase: targetPhase,
            targetPendingCount: targetPendingCount,
            findings: findings,
            disagreementCount: disagreementCount,
            councilReviewIds: councilReviewIds,
            stale: stale,
            staleReason: staleReason,
            reviewedHeadOid: reviewedHeadOid,
            currentHeadOid: currentHeadOid,
            reviewedDiffDigest: reviewedDiffDigest,
            currentDiffDigest: currentDiffDigest
        )
    }

    /// Decodes a host `GET /api/sessions/:id/review-info` JSON payload and binds it to `sessionId`.
    public static func decode(from data: Data, sessionId: String) -> ReviewForwardInfoModel? {
        guard let raw = try? JSONDecoder().decode(ReviewForwardInfoModel.self, from: data) else {
            return nil
        }
        let resolvedSessionId = sessionId.isEmpty ? raw.sessionId : sessionId
        return ReviewForwardInfoModel(
            sessionId: resolvedSessionId,
            reviewOf: raw.reviewOf,
            replyDigest: raw.replyDigest,
            replyPreview: raw.replyPreview,
            replyChars: raw.replyChars,
            auditorPhase: raw.auditorPhase,
            targetExists: raw.targetExists,
            targetArchived: raw.targetArchived,
            targetTitle: raw.targetTitle,
            targetPhase: raw.targetPhase,
            targetPendingCount: raw.targetPendingCount,
            findings: raw.findings,
            disagreementCount: raw.disagreementCount,
            councilReviewIds: raw.councilReviewIds,
            stale: raw.stale,
            staleReason: raw.staleReason,
            reviewedHeadOid: raw.reviewedHeadOid,
            currentHeadOid: raw.currentHeadOid,
            reviewedDiffDigest: raw.reviewedDiffDigest,
            currentDiffDigest: raw.currentDiffDigest
        )
    }

    public var hasStructuredFindings: Bool { !findings.isEmpty }
    public var activeFindings: [ReviewFindingModel] { findings.filter { $0.state != "dismissed" } }
    public var dismissedFindings: [ReviewFindingModel] { findings.filter { $0.state == "dismissed" } }

    /// Exact parity with `web/src/state/reviewConsent.ts` (`staleConsentFingerprint`).
    /// Any change to this fingerprint invalidates prior `allowStale` opt-in so consent cannot survive a revision flip.
    public var staleConsentFingerprint: String {
        [
            stale ? "1" : "0",
            staleReason ?? "",
            reviewedHeadOid ?? "",
            currentHeadOid ?? "",
            reviewedDiffDigest ?? "",
            currentDiffDigest ?? ""
        ].joined(separator: "|")
    }

    /// Reconciles prior `allowStale` opt-in across a `review-info` update.
    /// Preserves opt-in ONLY when the new snapshot is STILL stale with the exact same staleness reason and revision digests.
    public static func reconcileStaleConsent(
        prev: ReviewForwardInfoModel?,
        next: ReviewForwardInfoModel?,
        prevAllowStale: Bool
    ) -> Bool {
        guard prevAllowStale, let next, next.stale else { return false }
        return prev?.staleConsentFingerprint == next.staleConsentFingerprint
    }

    /// Only authorizes stale dispatch when the currently loaded snapshot is stale AND explicitly opted in.
    public func effectiveAllowStale(_ optIn: Bool) -> Bool {
        stale && optIn
    }

    /// Concise summary header matching `web/src/ReviewForwardBar.tsx` (e.g. `"3 findings · 1 P1 · 1 disagreement"`).
    public var summaryLine: String {
        let active = activeFindings
        var counts = [0, 0, 0, 0]
        for f in active {
            let p = max(0, min(3, f.priority))
            counts[p] += 1
        }
        var parts: [String] = ["\(active.count) \(active.count == 1 ? "finding" : "findings")"]
        for p in 0...3 where counts[p] > 0 {
            parts.append("\(counts[p]) P\(p)")
        }
        let dCount = max(disagreementCount, active.filter { !$0.disagreeVotes.isEmpty }.count)
        if dCount > 0 {
            parts.append("\(dCount) \(dCount == 1 ? "disagreement" : "disagreements")")
        }
        return parts.joined(separator: " · ")
    }

    public var staleWarningMessage: String {
        switch staleReason {
        case "workspace_changed":
            return "Workspace changed since this review — findings may be outdated."
        case "mid_review_drift":
            return "Files changed while this review ran — double-check before sending."
        case "unverified_revision":
            return "Could not verify current workspace against the reviewed revision."
        default:
            return "Review is stale against the current workspace."
        }
    }

    /// Exact parity with `web/src/ReviewForwardBar.tsx`.
    public var blockedReason: String? {
        if !hasStructuredFindings && ((replyDigest?.isEmpty != false) || (replyPreview?.isEmpty != false)) {
            return "No completed findings to forward yet."
        }
        if !targetExists {
            return "The original session no longer exists."
        }
        if targetArchived {
            return "The original session is archived — unarchive it before sending."
        }
        if targetPhase == "working" || targetPhase == "starting" {
            return "Wait for the original session to finish its current turn first."
        }
        if targetPendingCount > 0 {
            return "Answer open prompts in the original session before sending findings."
        }
        return nil
    }

    /// True when the builder session has exited and requires explicit `"Resume <builder> & send"` consent.
    public var needsResume: Bool {
        targetPhase == "exited"
    }

    /// Single-line cleaned target session title for UI labels.
    public var cleanTargetTitle: String {
        let collapsed = targetTitle
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? "original session" : collapsed
    }
}

/// Scoped retry state when a document/plan review persisted on the host (`200`) but
/// session delivery returned `delivered == false`. Strictly scoped to `(artifactId, revision)`.
public struct DocumentReviewPendingRetry: Equatable, Sendable {
    public let artifactId: String
    public let revision: Int
    public let action: String
    public let note: String?
    public let clientId: String
    public let errorMessage: String?

    public init(
        artifactId: String,
        revision: Int,
        action: String,
        note: String? = nil,
        clientId: String,
        errorMessage: String? = nil
    ) {
        self.artifactId = artifactId
        self.revision = revision
        self.action = action
        self.note = note
        self.clientId = clientId
        self.errorMessage = errorMessage
    }
}

public enum FlowDisplayMode: String, CaseIterable, Equatable, Sendable {
    case focus
    case overview
    case routines

    /// Canonical alias for the ADHD-calm tactical `Now` view.
    public static let now: FlowDisplayMode = .focus
    /// Canonical alias for the strategic `Milestones` / Work Ledger projection.
    public static let milestones: FlowDisplayMode = .overview
    /// Legacy alias kept for source compatibility with Work Ledger callers.
    public static let work: FlowDisplayMode = .overview

    public var label: String {
        switch self {
        case .focus: return "Now"
        case .overview: return "Milestones"
        case .routines: return "Routines"
        }
    }
}

public enum RoutineComposerField: String, CaseIterable, Equatable, Sendable {
    case prompt
    case schedule
    case checkCommand

    public var secondaryFieldID: SecondaryTextFieldID {
        switch self {
        case .prompt: return .routinePrompt
        case .schedule: return .routineSchedule
        case .checkCommand: return .routineCheckCommand
        }
    }
}

public struct RoutineComposerState {
    public var isOpen: Bool = false
    public var composerGen: UInt64 = 0
    public var editingRoutineId: String? = nil
    public var editingExpectedRevision: Int? = nil
    public var originalTitle: String? = nil
    public var originalPrompt: String? = nil
    public var originalScheduleText: String? = nil
    public var originalCheckCommand: String? = nil
    public var originalCwd: String? = nil
    public var originalBackend: String? = nil
    public var originalProfile: String? = nil
    public var originalSessionMode: String? = nil
    public var originalSkipWhenQuotaTight: Bool? = nil
    public var focusedField: RoutineComposerField? = nil
    public var promptEditor = TextEditorState()
    public var scheduleEditor = TextEditorState()
    public var checkCommandEditor = TextEditorState()
    public var selectedCwd: String? = nil
    public var selectedBackend: String = "claude"
    public var selectedProfile: String? = nil
    public var sessionMode: String = "fresh_worktree" // fresh_worktree | rolling_session
    public var skipWhenQuotaTight: Bool = true
    public var parsedSchedulePreview: ParseRoutineScheduleResponseModel? = nil
    public var parsedScheduleSourceText: String = ""
    public var isParsingSchedule: Bool = false
    public var isSubmitting: Bool = false
    public var errorMessage: String? = nil
    public var scheduleParseSeq: UInt64 = 0

    public init() {}

    public var promptText: String {
        get { promptEditor.text }
        set { promptEditor.setText(newValue, selectEnd: true, recordUndo: false) }
    }

    public var scheduleText: String {
        get { scheduleEditor.text }
        set { scheduleEditor.setText(TextEditorState.sanitizeSingleLine(newValue), selectEnd: true, recordUndo: false) }
    }

    public var checkCommandText: String {
        get { checkCommandEditor.text }
        set { checkCommandEditor.setText(newValue, selectEnd: true, recordUndo: false) }
    }

    /// Resolves effective `(title, prompt, scheduleText)` honoring either dedicated Schedule + Prompt inputs
    /// OR a natural-language prompt like `"every weekday at 9, check flaky tests"`, while preserving explicit
    /// titles and multiline prompts when editing an existing routine.
    public func resolvedSubmissionFields() -> (title: String, prompt: String, scheduleText: String) {
        let rawPrompt = promptEditor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawSchedule = scheduleEditor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if editingRoutineId == nil, rawSchedule.isEmpty, let split = RoutineScheduleHelper.splitNaturalLanguage(rawPrompt) {
            return (title: split.title, prompt: split.prompt, scheduleText: split.scheduleText)
        }
        let resolvedTitle: String = {
            if editingRoutineId != nil,
               let origTitle = originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !origTitle.isEmpty {
                let origPromptTrimmed = (originalPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let wasExplicitCustomTitle = (origTitle != RoutineScheduleHelper.deriveTitle(from: origPromptTrimmed))
                if rawPrompt == origPromptTrimmed || wasExplicitCustomTitle {
                    return origTitle
                }
            }
            return RoutineScheduleHelper.deriveTitle(from: rawPrompt)
        }()
        return (title: resolvedTitle, prompt: rawPrompt, scheduleText: rawSchedule)
    }

    /// The schedule text currently being previewed (explicit Schedule field, or natural-language prefix).
    public var effectiveScheduleInputForPreview: String {
        let rawSchedule = scheduleEditor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawSchedule.isEmpty { return rawSchedule }
        let rawPrompt = promptEditor.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let split = RoutineScheduleHelper.splitNaturalLanguage(rawPrompt) {
            return split.scheduleText
        }
        return ""
    }

    public var canSubmit: Bool {
        guard !isSubmitting else { return false }
        let fields = resolvedSubmissionFields()
        return !fields.prompt.isEmpty && !fields.scheduleText.isEmpty
    }

    public mutating func reset(defaultCwd: String? = nil, defaultBackend: String = "claude") {
        composerGen &+= 1
        isOpen = false
        editingRoutineId = nil
        editingExpectedRevision = nil
        originalTitle = nil
        originalPrompt = nil
        originalScheduleText = nil
        originalCheckCommand = nil
        originalCwd = nil
        originalBackend = nil
        originalProfile = nil
        originalSessionMode = nil
        originalSkipWhenQuotaTight = nil
        focusedField = nil
        promptEditor.reset(text: "")
        scheduleEditor.reset(text: "")
        checkCommandEditor.reset(text: "")
        selectedCwd = defaultCwd
        selectedBackend = defaultBackend
        selectedProfile = nil
        sessionMode = "fresh_worktree"
        skipWhenQuotaTight = true
        parsedSchedulePreview = nil
        parsedScheduleSourceText = ""
        isParsingSchedule = false
        isSubmitting = false
        errorMessage = nil
        scheduleParseSeq &+= 1
    }

    public mutating func populateForEditing(_ routine: RoutineRecordModel) {
        composerGen &+= 1
        isOpen = true
        editingRoutineId = routine.id
        editingExpectedRevision = routine.revision
        let displayPrompt = routine.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? routine.title : routine.prompt
        let displaySchedule = routine.scheduleText.isEmpty ? routine.scheduleLabel : routine.scheduleText
        let displayCheck = routine.checkCommand ?? ""
        originalTitle = routine.title
        originalPrompt = displayPrompt
        originalScheduleText = displaySchedule
        originalCheckCommand = routine.checkCommand
        originalCwd = routine.cwd
        originalBackend = routine.backend.isEmpty ? "claude" : routine.backend.lowercased()
        originalProfile = routine.profile
        originalSessionMode = (routine.sessionMode == "rolling_session") ? "rolling_session" : "fresh_worktree"
        originalSkipWhenQuotaTight = routine.skipWhenQuotaTight
        focusedField = .prompt
        // Preserve exact multiline prompt & checkCommand without flattening newlines!
        promptEditor.reset(text: displayPrompt)
        scheduleEditor.reset(text: TextEditorState.sanitizeSingleLine(displaySchedule))
        checkCommandEditor.reset(text: displayCheck)
        selectedCwd = routine.cwd.isEmpty ? nil : routine.cwd
        selectedBackend = originalBackend ?? "claude"
        selectedProfile = routine.profile
        sessionMode = originalSessionMode ?? "fresh_worktree"
        skipWhenQuotaTight = routine.skipWhenQuotaTight
        parsedSchedulePreview = ParseRoutineScheduleResponseModel(
            ok: true,
            scheduleText: routine.scheduleLabel,
            scheduleSpec: routine.scheduleSpec,
            nextRunAt: routine.nextRunAt,
            error: nil
        )
        parsedScheduleSourceText = scheduleEditor.text
        isParsingSchedule = false
        isSubmitting = false
        errorMessage = nil
        scheduleParseSeq &+= 1
    }
}

public struct OptimisticRoutineOverride: Equatable, Sendable {
    public var enabled: Bool?
    public var archived: Bool
    public var running: Bool
    public var baseRevision: Int
    public var mutationSeq: UInt64

    public init(
        enabled: Bool? = nil,
        archived: Bool = false,
        running: Bool = false,
        baseRevision: Int = 0,
        mutationSeq: UInt64 = 0
    ) {
        self.enabled = enabled
        self.archived = archived
        self.running = running
        self.baseRevision = baseRevision
        self.mutationSeq = mutationSeq
    }
}

public enum RoutineSurfaceHitAction: Equatable, Sendable {
    case toggleComposerOpen
    case closeComposer
    case focusComposerField(RoutineComposerField)
    case applySchedulePreset(String)
    case cycleComposerRepo
    case selectComposerBackend(String)
    case cycleComposerProfile
    case setComposerSessionMode(String)
    case toggleComposerSkipWhenQuotaTight
    case submitComposer
    case toggleExpandRoutine(routineId: String)
    case toggleRoutineEnabled(routineId: String, enabled: Bool, expectedRevision: Int)
    case runRoutineNow(routineId: String)
    case editRoutine(routineId: String)
    case archiveRoutine(routineId: String, expectedRevision: Int)
    case dismissRoutineDraft(routineId: String, expectedRevision: Int)
    case openRoutineRunSession(sessionId: String)
    case dismissRoutineError(routineId: String?)
    case retryFetchRoutines

    public var isComposerAction: Bool {
        switch self {
        case .toggleComposerOpen,
             .focusComposerField,
             .applySchedulePreset,
             .cycleComposerRepo,
             .selectComposerBackend,
             .cycleComposerProfile,
             .setComposerSessionMode,
             .toggleComposerSkipWhenQuotaTight,
             .submitComposer,
             .editRoutine:
            return true
        default:
            return false
        }
    }
}

public enum WorkQuickCaptureKind: String, CaseIterable, Equatable, Sendable {
    case task
    case milestone

    public var label: String {
        switch self {
        case .task: return "Task"
        case .milestone: return "Milestone"
        }
    }
}

/// Proof arrival kinds for opt-in "Follow Living Proof" adaptive choreography,
/// ordered by deterministic visual priority (`swiftuiPreview`/`macApp` > `simulator` > `artifact` > `diffs`).
public enum ProofSignalKind: String, CaseIterable, Equatable, Sendable {
    case swiftuiPreview
    case macApp
    case simulator
    case artifact
    case diffs

    /// Deterministic priority rank (`swiftuiPreview`/`macApp`: 4 > `simulator`: 3 > `artifact`: 2 > `diffs`: 1).
    public var priorityRank: Int {
        switch self {
        case .swiftuiPreview, .macApp: return 4
        case .simulator: return 3
        case .artifact: return 2
        case .diffs: return 1
        }
    }

    /// Canonical `pendingPeekOffer.kind` tag when Follow mode is OFF.
    public var pendingOfferKind: String {
        switch self {
        case .swiftuiPreview: return "swiftui"
        case .macApp: return "macApp"
        case .simulator: return "simulator"
        case .artifact: return "surface"
        case .diffs: return "diffs"
        }
    }

    public static func fromPendingOfferKind(_ raw: String) -> ProofSignalKind {
        switch raw.lowercased() {
        case "swiftui": return .swiftuiPreview
        case "macapp": return .macApp
        case "simulator": return .simulator
        case "diffs", "diff": return .diffs
        default: return .artifact
        }
    }
}

// MARK: - Pending Approval / Question / Plan Models (Matches shared/types.ts PendingRequest)

public struct PendingQuestionOption: Equatable, Sendable, Codable {
    public let label: String
    public let description: String?

    public init(label: String, description: String?) {
        self.label = label
        self.description = description
    }
}

public struct PendingQuestion: Equatable, Sendable, Codable {
    public let question: String
    public let header: String?
    public let multiSelect: Bool
    public let options: [PendingQuestionOption]

    public init(question: String, header: String?, multiSelect: Bool, options: [PendingQuestionOption]) {
        self.question = question
        self.header = header
        self.multiSelect = multiSelect
        self.options = options
    }
}

public struct PendingRequestModel: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let requestId: String
    public let kind: String // "permission", "question", "plan"
    public let toolName: String
    public let title: String?
    public let description: String?
    public let blockedPath: String?
    public let decisionReason: String?
    public let defaultToNo: Bool
    public let suppressAlwaysAllowRule: Bool
    public let canCancelTurn: Bool
    public let ended: Bool
    public let revision: String?
    public let plan: String?
    public let sessionRule: String?
    public let alwaysRule: String?
    public let inputSummary: String
    public let questions: [PendingQuestion]
    public let mcpBadge: String?
    public let mcpUntrusted: Bool
    public let networkBadge: String?
    public let inputCwd: String?
    public var requiresBiometric: Bool = false

    /// True when this pending request represents a sandbox proxy held-domain decision (`sandbox:<id>`).
    public var isSandboxHeldDomain: Bool {
        requestId.hasPrefix("sandbox:")
    }

    /// Extracts `<id>` from a `"sandbox:<id>"` request ID, or `nil` for non-sandbox requests.
    public var sandboxHeldId: String? {
        guard requestId.hasPrefix("sandbox:") else { return nil }
        let raw = String(requestId.dropFirst("sandbox:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : raw
    }

    public init(
        id: String? = nil,
        requestId: String,
        kind: String,
        toolName: String,
        title: String? = nil,
        description: String? = nil,
        blockedPath: String? = nil,
        decisionReason: String? = nil,
        defaultToNo: Bool = false,
        suppressAlwaysAllowRule: Bool = false,
        canCancelTurn: Bool = false,
        ended: Bool = false,
        revision: String? = nil,
        plan: String? = nil,
        sessionRule: String? = nil,
        alwaysRule: String? = nil,
        inputSummary: String = "",
        questions: [PendingQuestion] = [],
        mcpBadge: String? = nil,
        mcpUntrusted: Bool = false,
        networkBadge: String? = nil,
        inputCwd: String? = nil,
        requiresBiometric: Bool = false
    ) {
        self.id = id ?? requestId
        self.requestId = requestId
        self.kind = kind
        self.toolName = toolName
        self.title = title
        self.description = description
        self.blockedPath = blockedPath
        self.decisionReason = decisionReason
        self.defaultToNo = defaultToNo
        self.suppressAlwaysAllowRule = suppressAlwaysAllowRule
        self.canCancelTurn = canCancelTurn
        self.ended = ended
        self.revision = revision
        self.plan = plan
        self.sessionRule = sessionRule
        self.alwaysRule = alwaysRule
        self.inputSummary = inputSummary
        self.questions = questions
        self.mcpBadge = mcpBadge
        self.mcpUntrusted = mcpUntrusted
        self.networkBadge = networkBadge
        self.inputCwd = inputCwd
        self.requiresBiometric = requiresBiometric
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case requestId
        case kind
        case toolName
        case title
        case description
        case blockedPath
        case decisionReason
        case defaultToNo
        case suppressAlwaysAllowRule
        case canCancelTurn
        case ended
        case revision
        case plan
        case sessionRule
        case alwaysRule
        case inputSummary
        case questions
        case mcpBadge
        case mcpUntrusted
        case networkBadge
        case inputCwd
        case requiresBiometric
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let reqId = try c.decode(String.self, forKey: .requestId)
        self.requestId = reqId
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? reqId
        self.kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "permission"
        self.toolName = try c.decodeIfPresent(String.self, forKey: .toolName) ?? "Tool"
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
        self.blockedPath = try c.decodeIfPresent(String.self, forKey: .blockedPath)
        self.decisionReason = try c.decodeIfPresent(String.self, forKey: .decisionReason)
        self.defaultToNo = try c.decodeIfPresent(Bool.self, forKey: .defaultToNo) ?? false
        self.suppressAlwaysAllowRule = try c.decodeIfPresent(Bool.self, forKey: .suppressAlwaysAllowRule) ?? false
        self.canCancelTurn = try c.decodeIfPresent(Bool.self, forKey: .canCancelTurn) ?? false
        self.ended = try c.decodeIfPresent(Bool.self, forKey: .ended) ?? false
        self.revision = try c.decodeIfPresent(String.self, forKey: .revision)
        self.plan = try c.decodeIfPresent(String.self, forKey: .plan)
        self.sessionRule = try c.decodeIfPresent(String.self, forKey: .sessionRule)
        self.alwaysRule = try c.decodeIfPresent(String.self, forKey: .alwaysRule)
        self.inputSummary = try c.decodeIfPresent(String.self, forKey: .inputSummary) ?? ""
        self.questions = try c.decodeIfPresent([PendingQuestion].self, forKey: .questions) ?? []
        self.mcpBadge = try c.decodeIfPresent(String.self, forKey: .mcpBadge)
        self.mcpUntrusted = try c.decodeIfPresent(Bool.self, forKey: .mcpUntrusted) ?? false
        self.networkBadge = try c.decodeIfPresent(String.self, forKey: .networkBadge)
        self.inputCwd = try c.decodeIfPresent(String.self, forKey: .inputCwd)
        self.requiresBiometric = try c.decodeIfPresent(Bool.self, forKey: .requiresBiometric) ?? false
    }
}

// MARK: - Git Diff / Changes Models (Matches GET /api/sessions/:id/changes)

public struct DiffHunkModel: Equatable, Sendable {
    public let oldStart: Int
    public let oldLines: Int
    public let newStart: Int
    public let newLines: Int
    public let lines: [String]

    public init(oldStart: Int, oldLines: Int, newStart: Int, newLines: Int, lines: [String]) {
        self.oldStart = oldStart
        self.oldLines = oldLines
        self.newStart = newStart
        self.newLines = newLines
        self.lines = lines
    }
}

public struct ChangedFileModel: Identifiable, Equatable, Sendable {
    public var id: String { path }
    public let path: String
    public let oldPath: String?
    public let status: String
    public let hunks: [DiffHunkModel]
    public let added: Int
    public let removed: Int
    public let binary: Bool
    public let tier: String?

    public init(path: String, oldPath: String?, status: String, hunks: [DiffHunkModel], added: Int, removed: Int, binary: Bool, tier: String?) {
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.hunks = hunks
        self.added = added
        self.removed = removed
        self.binary = binary
        self.tier = tier
    }
}

public struct SessionChangesModel: Equatable, Sendable {
    public let git: Bool
    public let branch: String?
    public let files: [ChangedFileModel]
    public let note: String?

    public init(git: Bool, branch: String?, files: [ChangedFileModel], note: String?) {
        self.git = git
        self.branch = branch
        self.files = files
        self.note = note
    }
}

/// Deterministic FNV-1a 64-bit content hash for changed diff files so reviewed state
/// automatically invalidates whenever an agent modifies a file again.
public enum DiffFileHash {
    private static let fnvOffsetBasis: UInt64 = 14_695_981_039_346_656_037
    private static let fnvPrime: UInt64 = 1_099_511_628_211

    private static func update(_ hash: inout UInt64, string: String) {
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* fnvPrime
        }
        hash ^= 0
        hash = hash &* fnvPrime
    }

    /// True iff this diff file has verifiable content loaded (never binary or unloaded on-demand placeholders).
    public static func hasVerifiableContent(for file: ChangedFileModel) -> Bool {
        if file.binary { return false }
        if !file.hunks.isEmpty { return true }
        return file.added == 0 && file.removed == 0
    }

    public static func contentHash(for file: ChangedFileModel) -> String {
        var h = fnvOffsetBasis
        update(&h, string: file.path)
        update(&h, string: file.oldPath ?? "")
        update(&h, string: file.status)
        update(&h, string: file.binary ? "1" : "0")
        update(&h, string: "\(file.added)")
        update(&h, string: "\(file.removed)")
        for hunk in file.hunks {
            update(&h, string: "@@ -\(hunk.oldStart),\(hunk.oldLines) +\(hunk.newStart),\(hunk.newLines) @@")
            for line in hunk.lines {
                update(&h, string: line)
            }
        }
        return String(format: "%016llx", h)
    }

    public static func reviewKey(sessionId: String?, filePath: String) -> String {
        let sid = (sessionId?.isEmpty == false) ? sessionId! : "local"
        return "\(sid)::\(filePath)"
    }
}

// MARK: - Live Preview & Session Options Models

public struct DetectedPortModel: Identifiable, Equatable, Sendable {
    public var id: Int { port }
    public let port: Int
    public let command: String
    public let sessionTitle: String?

    public init(port: Int, command: String, sessionTitle: String?) {
        self.port = port
        self.command = command
        self.sessionTitle = sessionTitle
    }
}

public struct PreviewStatusModel: Equatable, Sendable {
    public let enabled: Bool
    public let activePort: Int?
    public let origin: String?
    public let ports: [DetectedPortModel]

    public init(enabled: Bool, activePort: Int?, origin: String?, ports: [DetectedPortModel]) {
        self.enabled = enabled
        self.activePort = activePort
        self.origin = origin
        self.ports = ports
    }
}

public struct BackendOptionModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let ready: Bool
    public let reason: String?

    public init(id: String, ready: Bool, reason: String?) {
        self.id = id
        self.ready = ready
        self.reason = reason
    }
}

public struct ProfileOptionModel: Identifiable, Equatable, Sendable, Codable {
    public let name: String
    public let backend: String // "claude" | "codex" (default "claude")
    public let ready: Bool
    public let reason: String?
    public let login: String?

    public var normalizedBackend: String {
        let trimmed = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? "claude" : trimmed
    }

    public var id: String { "\(normalizedBackend):\(name)" }

    public var displayLabel: String {
        name == "main" ? "Main" : name
    }

    public var backendDisplayLabel: String {
        switch normalizedBackend {
        case "codex": return "Codex"
        case "antigravity": return "Gemini"
        default: return "Claude"
        }
    }

    public static func backendSupportsNamedProfiles(_ backend: String) -> Bool {
        let b = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return b == "claude" || b == "codex"
    }

    public init(
        name: String,
        backend: String = "claude",
        ready: Bool,
        reason: String? = nil,
        login: String? = nil
    ) {
        self.name = name
        let cleanBackend = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.backend = cleanBackend.isEmpty ? "claude" : cleanBackend
        self.ready = ready
        self.reason = reason
        self.login = login
    }

    private enum CodingKeys: String, CodingKey {
        case name, backend, ready, reason, login
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .name)
        let backend = try c.decodeIfPresent(String.self, forKey: .backend) ?? "claude"
        let ready = try c.decodeIfPresent(Bool.self, forKey: .ready) ?? false
        let reason = try c.decodeIfPresent(String.self, forKey: .reason)
        let login = try c.decodeIfPresent(String.self, forKey: .login)
        self.init(name: name, backend: backend, ready: ready, reason: reason, login: login)
    }
}

public struct UsagePaceModel: Equatable, Sendable, Codable {
    public let elapsedFraction: Double
    public let projectedPercent: Double?
    public let runsOutAt: Double?
    public let paceLabel: String?

    public init(
        elapsedFraction: Double,
        projectedPercent: Double? = nil,
        runsOutAt: Double? = nil,
        paceLabel: String? = nil
    ) {
        self.elapsedFraction = max(0.0, min(1.0, elapsedFraction))
        self.projectedPercent = projectedPercent
        self.runsOutAt = runsOutAt
        let trimmed = paceLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.paceLabel = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    private enum CodingKeys: String, CodingKey {
        case elapsedFraction, projectedPercent, runsOutAt, paceLabel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let elapsedFraction = try c.decode(Double.self, forKey: .elapsedFraction)
        let projectedPercent = try c.decodeIfPresent(Double.self, forKey: .projectedPercent)
        let runsOutAt = try c.decodeIfPresent(Double.self, forKey: .runsOutAt)
        let paceLabel = try c.decodeIfPresent(String.self, forKey: .paceLabel)
        self.init(
            elapsedFraction: elapsedFraction,
            projectedPercent: projectedPercent,
            runsOutAt: runsOutAt,
            paceLabel: paceLabel
        )
    }
}

public struct QuotaWindowModel: Equatable, Sendable, Codable {
    public let label: String
    public let remainingPercent: Double?
    public let resetsAt: Double?
    public let windowDurationMins: Double?
    public let updatedAt: Double?
    public let tone: String? // "green" | "orange" | "red"
    public let pace: UsagePaceModel?
    public let status: String

    public init(
        label: String,
        remainingPercent: Double? = nil,
        resetsAt: Double? = nil,
        windowDurationMins: Double? = nil,
        updatedAt: Double? = nil,
        tone: String? = nil,
        pace: UsagePaceModel? = nil,
        status: String = "unknown"
    ) {
        self.label = label
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.windowDurationMins = windowDurationMins
        self.updatedAt = updatedAt
        let cleanTone = tone?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.tone = (cleanTone == "green" || cleanTone == "orange" || cleanTone == "red") ? cleanTone : nil
        self.pace = pace
        self.status = status
    }

    private enum CodingKeys: String, CodingKey {
        case label, remainingPercent, resetsAt, windowDurationMins, updatedAt, tone, pace, status
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        let remainingPercent = try c.decodeIfPresent(Double.self, forKey: .remainingPercent)
        let resetsAt = try c.decodeIfPresent(Double.self, forKey: .resetsAt)
        let windowDurationMins = try c.decodeIfPresent(Double.self, forKey: .windowDurationMins)
        let updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
        let tone = try c.decodeIfPresent(String.self, forKey: .tone)
        let pace = try c.decodeIfPresent(UsagePaceModel.self, forKey: .pace)
        let status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        self.init(
            label: label,
            remainingPercent: remainingPercent,
            resetsAt: resetsAt,
            windowDurationMins: windowDurationMins,
            updatedAt: updatedAt,
            tone: tone,
            pace: pace,
            status: status
        )
    }

    /// Fraction of the window used [0..1], or nil when remainingPercent is unknown.
    public var usedFraction: Float? {
        guard let rem = remainingPercent else { return nil }
        let used = max(0.0, min(100.0, 100.0 - rem))
        return Float(used / 100.0)
    }

    /// Semantic severity tone matching `shared/types.ts` (>=95 red, >=85 orange, else green).
    public var resolvedTone: String {
        if let explicit = tone { return explicit }
        if status == "limited" { return "red" }
        if let rem = remainingPercent {
            let used = 100.0 - rem
            if used >= 95.0 { return "red" }
            if used >= 85.0 { return "orange" }
        }
        return status == "warning" ? "orange" : "green"
    }
}

public struct ProviderQuotaModel: Equatable, Sendable, Codable {
    public let backend: String
    public let profile: String?
    public let status: String
    public let remainingPercent: Double?
    public let resetsAt: Double?
    public let stale: Bool
    public let windows: [QuotaWindowModel]
    public let updatedAt: Double?
    public let source: String?

    public init(
        backend: String,
        profile: String? = nil,
        status: String,
        remainingPercent: Double? = nil,
        resetsAt: Double? = nil,
        stale: Bool = false,
        windows: [QuotaWindowModel] = [],
        updatedAt: Double? = nil,
        source: String? = nil
    ) {
        self.backend = backend
        let trimmed = profile?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.profile = (trimmed?.isEmpty == false) ? trimmed : nil
        self.status = status
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.stale = stale
        self.windows = windows
        self.updatedAt = updatedAt
        self.source = source
    }

    private enum CodingKeys: String, CodingKey {
        case backend, profile, status, remainingPercent, resetsAt, stale, windows, updatedAt, source
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let backend = try c.decode(String.self, forKey: .backend)
        let profile = try c.decodeIfPresent(String.self, forKey: .profile)
        let status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        let remainingPercent = try c.decodeIfPresent(Double.self, forKey: .remainingPercent)
        let resetsAt = try c.decodeIfPresent(Double.self, forKey: .resetsAt)
        let stale = try c.decodeIfPresent(Bool.self, forKey: .stale) ?? false
        let windows = try c.decodeIfPresent([QuotaWindowModel].self, forKey: .windows) ?? []
        let updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt)
        let source = try c.decodeIfPresent(String.self, forKey: .source)
        self.init(
            backend: backend,
            profile: profile,
            status: status,
            remainingPercent: remainingPercent,
            resetsAt: resetsAt,
            stale: stale,
            windows: windows,
            updatedAt: updatedAt,
            source: source
        )
    }

    public var displayLabel: String {
        let base: String
        switch backend.lowercased() {
        case "codex": base = "Codex"
        case "antigravity": base = "Gemini"
        default: base = "Claude"
        }
        if let p = profile, !p.isEmpty, p != "main" {
            return "\(base) (\(p))"
        }
        return base
    }

    /// Decodes a `GET /api/quota` payload (`{ providers: [...] }`) cleanly.
    public static func decodeSnapshot(from data: Data) -> [ProviderQuotaModel]? {
        struct Envelope: Decodable {
            let providers: [ProviderQuotaModel]
        }
        return try? JSONDecoder().decode(Envelope.self, from: data).providers
    }
}

public struct CarryOverCandidateModel: Equatable, Sendable {
    public let backend: String
    public let profile: String?
    public let label: String
    public let remainingPercent: Double?

    public init(backend: String, profile: String? = nil, label: String, remainingPercent: Double? = nil) {
        self.backend = backend
        self.profile = profile
        self.label = label
        self.remainingPercent = remainingPercent
    }
}

public struct StartOptionsModel: Equatable, Sendable {
    public let folders: [String]
    public let backends: [BackendOptionModel]
    public let profiles: [ProfileOptionModel]

    public init(folders: [String], backends: [BackendOptionModel], profiles: [ProfileOptionModel] = []) {
        self.folders = folders
        self.backends = backends
        self.profiles = profiles
    }
}

// MARK: - Tier-1 Native Surface Artifact Schema (Matches shared/types.ts)

public struct NativeSurfaceMetric: Equatable, Sendable {
    public let label: String
    public let value: String
    public let delta: String?
    public let tone: String

    public init(label: String, value: String, delta: String?, tone: String) {
        self.label = label
        self.value = value
        self.delta = delta
        self.tone = tone
    }
}

public struct NativeSurfaceBar: Equatable, Sendable {
    public let label: String
    public let value: Double
    public let maxVal: Double
    public let display: String
    public let tone: String

    public init(label: String, value: Double, maxVal: Double, display: String, tone: String) {
        self.label = label
        self.value = value
        self.maxVal = maxVal
        self.display = display
        self.tone = tone
    }
}

public struct NativeSurfaceStep: Equatable, Sendable {
    public let title: String
    public let detail: String?
    public let status: String // done, active, pending, blocked

    public init(title: String, detail: String?, status: String) {
        self.title = title
        self.detail = detail
        self.status = status
    }
}

public struct NativeSurfaceKv: Equatable, Sendable {
    public let key: String
    public let value: String
    public let mono: Bool

    public init(key: String, value: String, mono: Bool) {
        self.key = key
        self.value = value
        self.mono = mono
    }
}

public struct NativeSurfaceCompareRow: Equatable, Sendable {
    public let label: String
    public let cells: [String]

    public init(label: String, cells: [String]) {
        self.label = label
        self.cells = cells
    }
}

public enum NativeSurfaceBlock: Equatable, Sendable {
    case metrics(title: String?, items: [NativeSurfaceMetric])
    case bars(title: String?, items: [NativeSurfaceBar])
    case steps(title: String?, items: [NativeSurfaceStep])
    case kv(title: String?, items: [NativeSurfaceKv])
    case compare(title: String?, columns: [String], rows: [NativeSurfaceCompareRow])
    case callout(title: String?, body: String, tone: String)
    case code(title: String?, language: String, lines: [String])
    case actions(title: String?, items: [(label: String, action: String, tone: String)])

    public static func == (lhs: NativeSurfaceBlock, rhs: NativeSurfaceBlock) -> Bool {
        switch (lhs, rhs) {
        case let (.metrics(t1, i1), .metrics(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.bars(t1, i1), .bars(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.steps(t1, i1), .steps(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.kv(t1, i1), .kv(t2, i2)):
            return t1 == t2 && i1 == i2
        case let (.compare(t1, c1, r1), .compare(t2, c2, r2)):
            return t1 == t2 && c1 == c2 && r1 == r2
        case let (.callout(t1, b1, n1), .callout(t2, b2, n2)):
            return t1 == t2 && b1 == b2 && n1 == n2
        case let (.code(t1, l1, s1), .code(t2, l2, s2)):
            return t1 == t2 && l1 == l2 && s1 == s2
        case let (.actions(t1, a1), .actions(t2, a2)):
            guard t1 == t2 && a1.count == a2.count else { return false }
            return zip(a1, a2).allSatisfy {
                $0.label == $1.label && $0.action == $1.action && $0.tone == $1.tone
            }
        default:
            return false
        }
    }
}

public struct NativeSurfacePayload: Equatable, Sendable {
    public let subtitle: String?
    public let blocks: [NativeSurfaceBlock]

    public init(subtitle: String?, blocks: [NativeSurfaceBlock]) {
        self.subtitle = subtitle
        self.blocks = blocks
    }
}

public struct SpaceArtifact: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String // "surface", "document", "visual", "preview", "decision", "diff"
    public let title: String
    public let content: String
    public let sessionId: String?
    public let updatedAt: Double
    public let surfacePayload: NativeSurfacePayload?
    public let interactive: Bool
    public let appearance: String? // "system" | "custom"
    public let revision: Int
    public let previousRevision: Int?
    public let reviewState: String? // "draft" | "review" | "approved" | "changes_requested" | "withdrawn"
    public let requestFeedback: Bool
    public let reviewNote: String?
    public let reviewClientId: String?
    public let reviewPendingDelivery: Bool

    public init(
        id: String,
        kind: String,
        title: String,
        content: String,
        sessionId: String?,
        updatedAt: Double,
        surfacePayload: NativeSurfacePayload?,
        interactive: Bool = false,
        appearance: String? = nil,
        revision: Int = 1,
        previousRevision: Int? = nil,
        reviewState: String? = nil,
        requestFeedback: Bool = false,
        reviewNote: String? = nil,
        reviewClientId: String? = nil,
        reviewPendingDelivery: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.content = content
        self.sessionId = sessionId
        self.updatedAt = updatedAt
        self.surfacePayload = surfacePayload
        self.interactive = interactive
        self.appearance = appearance
        self.revision = revision
        self.previousRevision = previousRevision
        self.reviewState = reviewState
        self.requestFeedback = requestFeedback
        self.reviewNote = reviewNote
        self.reviewClientId = reviewClientId
        self.reviewPendingDelivery = reviewPendingDelivery
    }
}

public enum ToolCategory: String, Equatable, Hashable, Sendable {
    case command
    case read
    case edit
    case search
    case mcp
    case subagent
    case other
}

public struct AgentSourceModel: Equatable, Hashable, Sendable {
    public let session: String
    public let title: String?
    public let notice: String?

    public init(session: String, title: String? = nil, notice: String? = nil) {
        self.session = session
        self.title = title
        self.notice = notice
    }
}

public struct ToolPatchStats: Equatable, Hashable, Sendable {
    public let added: Int
    public let removed: Int

    public init(added: Int, removed: Int) {
        self.added = added
        self.removed = removed
    }
}

public struct ChecklistItemModel: Equatable, Hashable, Sendable {
    public let text: String
    public let state: String // "todo" | "doing" | "done"

    public init(text: String, state: String) {
        self.text = text
        self.state = state
    }
}

public struct LiveActiveToolModel: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let summary: String?
    public let outputTail: String?
    public let startedAt: Double

    public init(id: String, name: String, summary: String? = nil, outputTail: String? = nil, startedAt: Double = 0) {
        self.id = id
        self.name = name
        self.summary = summary
        self.outputTail = outputTail
        self.startedAt = startedAt
    }
}

public struct TurnCheckpointModel: Identifiable, Equatable, Hashable, Sendable {
    public var id: Int { turn }
    public let turn: Int
    public let ref: String
    public let oid: String
    public let headOid: String
    public let branch: String?
    public let reason: String // "turn" | "pre-revert" | "manual"
    public let createdAt: Double
    public let filesChanged: Int
    public let added: Int
    public let removed: Int

    public init(
        turn: Int,
        ref: String,
        oid: String,
        headOid: String,
        branch: String? = nil,
        reason: String = "turn",
        createdAt: Double = 0,
        filesChanged: Int = 0,
        added: Int = 0,
        removed: Int = 0
    ) {
        self.turn = turn
        self.ref = ref
        self.oid = oid
        self.headOid = headOid
        self.branch = branch
        self.reason = reason
        self.createdAt = createdAt
        self.filesChanged = filesChanged
        self.added = added
        self.removed = removed
    }
}

public struct SessionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public var title: String
    public let projectName: String
    public let cwd: String
    public let backend: String      // "claude", "codex", "antigravity"
    public let status: String       // "working", "waiting", "idle", "not-running"
    public let attention: String?
    public let outcome: String?
    public let glance: String?
    public let lastActivity: Double
    public let pendingCount: Int
    public let checklist: [ChecklistItemModel]
    public let checklistStale: Bool
    public let parent: String?
    public let handoffFrom: String?
    public let reviewOf: String?
    public let profile: String?
    public let waitingFor: String?
    public let error: String?
    public let agentNote: String?

    public init(
        id: String,
        title: String,
        projectName: String,
        cwd: String = "",
        backend: String,
        status: String,
        attention: String?,
        outcome: String?,
        glance: String?,
        lastActivity: Double,
        pendingCount: Int,
        checklist: [ChecklistItemModel] = [],
        checklistStale: Bool = false,
        parent: String? = nil,
        handoffFrom: String? = nil,
        reviewOf: String? = nil,
        profile: String? = nil,
        waitingFor: String? = nil,
        error: String? = nil,
        agentNote: String? = nil
    ) {
        self.id = id
        self.title = title
        self.projectName = projectName
        self.cwd = cwd
        self.backend = backend
        self.status = status
        self.attention = attention
        self.outcome = outcome
        self.glance = glance
        self.lastActivity = lastActivity
        self.pendingCount = pendingCount
        self.checklist = checklist
        self.checklistStale = checklistStale
        self.parent = parent
        self.handoffFrom = handoffFrom
        self.reviewOf = reviewOf
        self.profile = profile
        self.waitingFor = waitingFor
        self.error = error
        self.agentNote = agentNote
    }

    public var needsAttention: Bool {
        status == "waiting" || pendingCount > 0 || (error?.isEmpty == false) || (agentNote?.isEmpty == false)
    }

    public var parentOrReviewId: String? {
        if let p = parent, !p.isEmpty { return p }
        if let r = reviewOf, !r.isEmpty { return r }
        return nil
    }

    public var backendBadge: String {
        switch backend {
        case "codex": return "Codex"
        case "antigravity": return "Gemini"
        default: return "Claude"
        }
    }

    /// Formats the backend badge with an optional profile tag when non-main or when multiple profiles exist.
    public func backendBadgeWithProfile(showMainProfile: Bool = false) -> String {
        guard ProfileOptionModel.backendSupportsNamedProfiles(backend) else { return backendBadge }
        let rawProfile = profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !rawProfile.isEmpty && rawProfile != "main" {
            return "\(backendBadge) (\(rawProfile))"
        }
        if showMainProfile {
            return "\(backendBadge) (Main)"
        }
        return backendBadge
    }
}

public struct ChatEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: String // "user", "assistant", "tool", "thinking", "notice"
    public let text: String
    public let toolName: String?
    public let isError: Bool
    public let toolUseId: String?
    public let imageKeys: [String]
    public let ts: String?
    public let fromAgent: AgentSourceModel?
    public let command: String?
    public let files: [String]
    public let toolVerb: String?
    public let toolTarget: String?
    public let toolCategory: ToolCategory
    public let hostTool: String?

    public init(
        id: String,
        kind: String,
        text: String,
        toolName: String?,
        isError: Bool,
        toolUseId: String? = nil,
        imageKeys: [String] = [],
        ts: String? = nil,
        fromAgent: AgentSourceModel? = nil,
        command: String? = nil,
        files: [String] = [],
        toolVerb: String? = nil,
        toolTarget: String? = nil,
        toolCategory: ToolCategory = .other,
        hostTool: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.toolName = toolName
        self.isError = isError
        self.toolUseId = toolUseId
        self.imageKeys = imageKeys
        self.ts = ts
        self.fromAgent = fromAgent
        self.command = command
        self.files = files
        self.toolVerb = toolVerb
        self.toolTarget = toolTarget
        self.toolCategory = toolCategory
        self.hostTool = hostTool
    }
}

public struct SkyTurnCardModel: Equatable, Sendable {
    public let id: String
    public let prompt: String
    public let reply: String
    public let tools: [String]
    public let streaming: Bool

    public init(id: String, prompt: String, reply: String, tools: [String], streaming: Bool) {
        self.id = id
        self.prompt = prompt
        self.reply = reply
        self.tools = tools
        self.streaming = streaming
    }
}

/// Hit-testable interactive UI regions emitted by the Metal layout pass each frame.
public enum HitAction: Equatable {
    case selectSession(String)
    case carryOverActiveThread(sourceSessionId: String, backend: String, profile: String?)
    case selectArtifact(String)
    case focusComposer
    case selectScene(ArtifactSceneMode)
    case toggleFullscreen
    case toggleTheme
    case toggleDeckFan
    case toggleSkyCards
    case promptPairing
    case artifactArea
    case sendPrompt

    // Multi-slot & interactive session actions
    case toggleSlot(CompanionSlotKind)
    case focusSlot(Int)
    case undoArtifactRevision(artifactId: String, targetRevision: Int, expectedRevision: Int)
    case approveRequest(requestId: String, remember: String?, mode: String?, revision: String?, ended: Bool)
    case denyRequest(requestId: String, cancel: Bool, revision: String?, ended: Bool)
    case selectQuestionOption(requestId: String, question: String, option: String, revision: String? = nil, ended: Bool = false)
    case submitQuestionAnswers(requestId: String, revision: String?, ended: Bool)
    case selectDiffFile(String)
    case refreshDiffs
    case toggleDiffFilesExpanded
    case toggleDiffFileReviewed(String)
    case stepDiffHunk(Int)
    case jumpToNextUnreviewedDiffFile
    case askAgentDiffHunk(filePath: String, hunkIndex: Int)
    case toggleDiffChapter(String)
    case mentionDiffFileInChat(String)
    case toggleDiffCollapseUnchanged
    case stageClipboardContext
    case snapFrontmostExternalApp
    case cyclePermissionMode
    case interruptTurn
    case promptNewSession
    case archiveActiveSession
    case activatePreviewPort(Int)
    case triggerSurfaceAction(action: String, label: String)
    case focusTerminal
    case copyTerminalBlockOutput(UInt64)
    case askAgentTerminalBlock(UInt64)
    case copyText(String)
    case copyTextWithBadge(text: String, badgeId: String)
    case scrollToLatest
    case speakEntry(entryId: String, text: String)
    case stopSpeaking
    case openURL(String)
    case executePaletteItem(PaletteAction)

    // Flagship UX hooks: Expandable tools, Activity groups, Live status, Steps, Checkpoints, Voice Orb, Settings Sheet, OSR shutdown & Column Splitters
    case toggleToolExpand(String)
    case toggleActivityGroup(String)
    case toggleOverflowExpand(String)
    case toggleLiveThoughtPreview
    case toggleChecklistExpanded
    case revertCheckpoint(Int)
    case toggleVoice
    case enterVoiceMode
    case exitVoiceMode
    case toggleDesktopPilotMode
    case exitDesktopPilotMode
    case voiceModeToggleMute
    case voiceModeOrbTap
    case tapCompanionOrb
    case voiceModeToggleCaptions
    case voiceModeTogglePeek
    case voiceModeCyclePersona
    case triggerVoicePulse
    case openMicrophoneSettings
    case dismissAmbientDialogue
    case toggleSettings
    case closeSettings
    case shutdownOSR
    case startResizeDivider(String)
    case modalSheetAction(ModalSheetHitAction)
    case settingsSurfaceAction(SettingsSurfaceAction)
    case removePendingAttachment(String)
    case retryOutbox
    case setPresentationMode(WindowPresentationMode)
    case toggleSpaceSummon
    case toggleAmbientAutoTuck
    case setAmbientOrbMode(AmbientOrbMode)
    case resetAmbientAnchor
    case toggleCommandPalette
    case exitPaletteActionPanel
    case toggleSidebarSubtree(String)
    case toggleSidebarArtifactsExpanded

    // Live macOS App Window Capture actions
    case selectAppWindow(UInt32)
    case refreshAppWindows
    case requestScreenCapturePermission
    case focusCapturedApp
    case clearSelectedAppWindow
    case snapCapturedAppWindowToChat
    case grantCapturedAppWindow
    case focusAppWindowFilter
    case clearAppWindowFilter
    case revokeDesktopControl

    // Constellation (Multi-Agent Orchestration) actions
    case selectOrchestrationNode(String)
    case selectOrchestrationEvent(String?)
    case openOrchestrationThread(String)
    case setOrchestrationReplayStep(Int?)
    case toggleOrchestrationReplayPlay
    case orchestrationGoalAction(goalId: String, action: String, expectedRevision: Int)
    case closeOrchestrationSlot

    // Native SwiftUI Preview & Embedded iOS Simulator actions
    case swiftuiSetMode(SwiftUIPreviewMode)
    case swiftuiApproveAndRun(artifactId: String, revision: Int, contentDigest: String)
    case swiftuiRetryBuild(runKey: String)
    case swiftuiToggleShowSource
    case swiftuiRefreshProjectPreviews
    case swiftuiSelectProjectPreview(String)
    case swiftuiConfirmPackageBuild(String)
    case swiftuiClearSelectedProjectPreview
    case swiftuiRefreshSimulators
    case swiftuiSelectSimulator(String)
    case swiftuiClearSelectedSimulator
    case swiftuiCaptureSimulatorScreenshot(String)
    case swiftuiSimulatorButton(String)
    case swiftuiSimulatorToggleAppearance
    case swiftuiGrantSimAccess(sessionId: String, udid: String)
    case swiftuiRevokeSimGrant(grantId: String)
    case swiftuiRefreshMacAppTargets
    case swiftuiSelectMacAppTarget(String)
    case buildAndRunMacApp(packageDir: String, targetName: String)
    case stopMacApp
    case swiftuiSendDiagnosticsToAgent

    // Adaptive Flow Surface, Interactive Decision Cards & Non-Destructive Peek Offer actions
    case setFlowDisplayMode(FlowDisplayMode)
    case selectFlowItem(String)
    case snoozeFlowItem(itemId: String, revision: String, durationMs: Int)
    case unsnoozeFlowItem(String)
    case peekFlowProof(FlowProofRefModel)
    case selectDecisionOption(artifactId: String, optionId: String)
    case submitDecisionChoice(artifactId: String, optionId: String, expectedRevision: Int)
    case peekComparisonArtifact(String)
    case acceptPendingPeekOffer
    case dismissPendingPeekOffer
    case closeFlowSlot
    case toggleFlowShowSnoozed
    case toggleFlowCatchUp
    case speakFlowCatchUp
    case selectFlowProjectFilter(String?)
    case launchFlowBlindAudit(sessionId: String, sourceBackend: String?)
    case resumeFlowGoal(goalId: String, expectedRevision: Int)
    case continueFlowGoal(goalId: String, addTurns: Int, expectedRevision: Int, shouldChainResume: Bool)
    case stopFlowGoal(goalId: String, expectedRevision: Int)
    case openFlowGoalDiffs(sessionId: String)
    case openFlowGoalConstellation(sessionId: String)
    case voiceModeOpenFlowItem(sessionId: String, itemId: String)
    case voiceModeNextFlowItem

    // Follow Living Proof & Living Companion Orb Quick-Actions Popover
    case toggleFollowProof
    case toggleOrbQuickMenu
    case dismissOrbQuickMenu
    case cycleOrbVesselFinish
    case openCompanionSettings

    // Quick File Viewer, Document Review Bar & Responsive Web Preview actions
    case openWorkspaceFile(String)
    case openWorkspaceFileAtLine(path: String, line: Int)
    case askAgentFileViewer(startLine: Int, endLine: Int)
    case closeFileViewer
    case submitDocumentReview(artifactId: String, action: String, expectedRevision: Int)
    case openDocumentReviewFeedback(artifactId: String, revision: Int)
    case cancelDocumentReviewFeedback
    case focusDocumentReviewNote
    case retryDocumentReviewDelivery(artifactId: String, revision: Int)
    case setWebPreviewViewportMode(WebPreviewViewportMode)
    case snapWebPreviewToChat
    case snapSwiftUIPreviewToChat

    // Native Two-Step Forward Review Bar, Structured Fix Selected Checklist & 1-Click Cross-Model Council
    case openReviewForwardPanel
    case closeReviewForwardPanel
    case refreshReviewForwardInfo
    case confirmReviewForward(sessionId: String, targetId: String, replyDigest: String, allowResume: Bool)
    case toggleReviewFindingSelected(String)
    case toggleReviewFindingExpanded(String)
    case toggleReviewSelectAll
    case toggleReviewAllowStale
    case toggleReviewShowDismissed
    case setReviewFindingState(findingId: String, state: String)
    case confirmReviewFixSelected(sessionId: String, targetId: String, findingIds: [String], allowResume: Bool, allowStale: Bool)
    case launchCouncil(sessionId: String)

    // Multi-Line Gutter Review Pinning & Batched Draft Tray (`DiffsView` + `FileViewerView`)
    case toggleReviewLinePin(sessionId: String, source: ReviewPinModel.Source, path: String, lineSide: String, lineNumber: Int, snippet: String)
    case insertReviewPinsToDraft
    case clearReviewPins
    case swiftuiCycleAppearanceOverride

    // Native macOS Self-Updater actions
    case checkForUpdates
    case downloadAvailableUpdate
    case installReadyUpdate
    case openUpdateReleaseNotes
    case toggleAutoCheckUpdates

    // Compact Phone Posture (iOS / narrow viewport < 680pt) actions
    case toggleCompactDrawer
    case closeCompactDrawer
    case selectCompactPosture(CompactPhonePosture)
    case openQRScanner

    // Work Surface & Proof-First Work Detail actions (Wave 2A-Mac)
    case workSurfaceAction(WorkSurfaceHitAction)
    // Pure-Metal Routines Surface actions (`Tasks · Routines`)
    case routineSurfaceAction(RoutineSurfaceHitAction)
    // Pure-Metal Inline @Mentions actions (autocomplete, composer bypass, reply card footer)
    case inlineMentionAction(InlineMentionHitAction)
}

public enum InlineMentionHitAction: Equatable, Sendable {
    case selectAutocomplete(handle: String)
    case dismissAutocomplete
    case consumeBackdrop
    case toggleBypass
    case retryFailedDraft
    case restoreFailedDraft
    case dismissFailedDraft
    case forward(mentionId: String, allowResume: Bool)
    case openThread(childSessionId: String)
    case dismiss(mentionId: String)
}

public enum WorkSurfaceHitAction: Equatable, Sendable {
    case setGrouping(WorkGroupingMode)
    case toggleShowDone
    case toggleCollapseRunning
    case toggleUnlinkedSessions
    case toggleQuickCaptureOpen
    case closeQuickCapture
    case setQuickCaptureKind(WorkQuickCaptureKind)
    case focusQuickCapture
    case toggleQuickCaptureStartGoal
    case toggleQuickCaptureWorktree
    case submitQuickCapture
    case cycleMilestonesRepoFilter
    case toggleActiveMilestoneCollapsed(milestoneId: String)
    case toggleQuietMilestoneExpanded(milestoneId: String)
    case toggleNowRunningExpanded
    case openNowTriageFlowItem(String)
    case closeNowTriageFlowItem
    case dismissBriefWhisper(String)
    case selectWorkItem(String)
    case openWorkDetail(String)
    case closeWorkDetail
    case peekWorkProof(workId: String, proof: FlowProofRefModel)
    case markWorkDone(workId: String, expectedRevision: Int)
    case reopenWorkItem(workId: String, expectedRevision: Int)
    case snoozeWorkItem(workId: String, expectedRevision: Int, durationMs: Int)
    case unsnoozeWorkItem(workId: String, expectedRevision: Int)
    case archiveWorkItem(workId: String, expectedRevision: Int)
    case openGoalLauncherForWork(workId: String, createWorktree: Bool)
    case requestLandWorktree(workId: String, sessionId: String)
    case confirmLandWorktree(workId: String, sessionId: String)
    case cancelLandWorktree
    case toggleDetailExecutionHistory
    case promoteUnlinkedSession(sessionId: String, title: String)
    case openWorkBranchDiffs(sessionId: String)
    case dismissWorkError(workId: String)
    case undoWorkMutation
    case dismissWorkUndoToast
    case toggleProjectCollapsed(String)
    case toggleCompletedSubItems(workId: String)

    /// True for state-mutating actions that must ignore rapid double-clicks (`clickCount > 1`)
    /// so a fast completion never immediately reverses the user's intent.
    public var isMutatingAction: Bool {
        switch self {
        case .submitQuickCapture,
             .markWorkDone,
             .reopenWorkItem,
             .snoozeWorkItem,
             .unsnoozeWorkItem,
             .archiveWorkItem,
             .confirmLandWorktree,
             .promoteUnlinkedSession,
             .undoWorkMutation:
            return true
        default:
            return false
        }
    }

    /// True for Quick Capture actions that should preserve keyboard focus while editing the capture bar.
    public var isQuickCaptureAction: Bool {
        switch self {
        case .toggleQuickCaptureOpen,
             .setQuickCaptureKind,
             .focusQuickCapture,
             .toggleQuickCaptureStartGoal,
             .toggleQuickCaptureWorktree,
             .submitQuickCapture:
            return true
        case .toggleProjectCollapsed(let token):
            return token == Self.quickCaptureCycleRepoToken
        default:
            return false
        }
    }

    /// Namespaced helper tokens carried over `.toggleProjectCollapsed` so `KeyboardFocusNavigation`
    /// gets unique focus keys without introducing new top-level `HitAction` cases.
    public static let quickCaptureCycleRepoToken: String = "__ss_quick_capture_cycle_repo__"
    public static let projectRunningTogglePrefix: String = "__ss_project_running__:"

    public static var cycleQuickCaptureRepo: WorkSurfaceHitAction {
        .toggleProjectCollapsed(quickCaptureCycleRepoToken)
    }

    public static func toggleProjectRunning(_ projectKey: String) -> WorkSurfaceHitAction {
        .toggleProjectCollapsed(projectRunningTogglePrefix + projectKey)
    }
}

/// Primary single-surface postures shown in the compact phone header switcher (`W < 680pt`).
public enum CompactPhonePosture: String, CaseIterable, Equatable, Sendable {
    case flow
    case chat
    case diffs
    case orbit

    public var label: String {
        switch self {
        case .flow: return "Tasks"
        case .chat: return "Chat"
        case .diffs: return "Diffs"
        case .orbit: return "Orbit"
        }
    }
}

public enum SwiftUIPreviewAppearanceMode: String, Codable, Equatable, CaseIterable, Sendable {
    case match
    case dark
    case light

    public var label: String {
        switch self {
        case .match: return "Match"
        case .dark: return "Dark"
        case .light: return "Light"
        }
    }

    /// Smart 1-click cycle: from `.match`, jumps immediately to the OPPOSITE of the workspace theme
    /// so click 1 always produces an instant visible preview change with zero no-op clicks.
    public func next(workspaceIsLight: Bool) -> SwiftUIPreviewAppearanceMode {
        switch self {
        case .match:
            return workspaceIsLight ? .dark : .light
        case .light:
            return workspaceIsLight ? .match : .dark
        case .dark:
            return workspaceIsLight ? .light : .match
        }
    }
}

// MARK: - Multi-Line Review Pinning Models

public enum ReviewPinToggleResult: Equatable, Sendable {
    case pinned
    case unpinned
    case capacityReached
    case invalid
}

public struct ReviewPinModel: Identifiable, Equatable, Hashable, Sendable {
    public enum Source: String, Equatable, Hashable, Sendable {
        case diff
        case file
    }

    public let id: String
    public let source: Source
    /// Exact original source path for collision-free identity.
    public let rawPath: String
    /// Display- and Markdown-safe sanitized path.
    public let path: String
    public let lineNumber: Int
    public let lineSide: String
    public let snippet: String

    public static let maxSnippetChars: Int = 140
    public static let maxPinsPerSession: Int = 20
    public static let maxDraftChars: Int = 4_000

    public init(source: Source, path: String, lineSide: String, lineNumber: Int, snippet: String) {
        self.source = source
        self.rawPath = path
        let cleanPath = Self.sanitizeInline(path, maxChars: 240)
        let cleanSide: String = {
            switch lineSide {
            case "+", "-", " ", "L": return lineSide
            default: return source == .file ? "L" : " "
            }
        }()
        self.path = cleanPath
        self.lineSide = cleanSide
        self.lineNumber = max(1, lineNumber)
        self.snippet = Self.sanitizeInline(snippet, maxChars: Self.maxSnippetChars)
        self.id = Self.makeId(source: source, rawPath: path, lineSide: cleanSide, lineNumber: self.lineNumber)
    }

    public static func makeId(source: Source, rawPath: String, lineSide: String, lineNumber: Int) -> String {
        "\(source.rawValue)|\(rawPath)|\(lineSide)|\(lineNumber)"
    }

    /// Single-pass O(n) inline sanitizer with strict Unicode scalar AND UTF-8 byte budgets.
    /// Strips C0/C1 controls (including U+009B CSI) and Bidi overrides, normalizes newlines/tabs
    /// and U+2028/U+2029 line/paragraph separators into single spaces, and neutralizes backticks
    /// so untrusted file paths or source lines can never escape Markdown inline code spans.
    public static func sanitizeInline(_ raw: String, maxChars: Int = maxSnippetChars) -> String {
        guard maxChars > 0 else { return "" }
        let maxBytes = maxChars * 4
        var out = ""
        out.reserveCapacity(min(raw.utf8.count, maxBytes))
        var scalarCount = 0
        var byteCount = 0
        var lastWasSpace = true
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Collapse ASCII whitespace, NBSP, and Unicode line/paragraph separators (U+2028/U+2029)
            if v == 0x09 || v == 0x0A || v == 0x0D || v == 0x20 || v == 0x00A0 || v == 0x2028 || v == 0x2029 {
                if !lastWasSpace {
                    if scalarCount + 1 > maxChars || byteCount + 1 > maxBytes { break }
                    out.append(" ")
                    scalarCount += 1
                    byteCount += 1
                    lastWasSpace = true
                }
                continue
            }
            // Strip C0, DEL, C1 (including 0x009B CSI), and Unicode Bidi controls
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F)
                || v == 0x061C || (v >= 0x200E && v <= 0x200F)
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            // Neutralize backticks so untrusted code cannot close inline code spans
            let emitted: UnicodeScalar = (v == 0x60) ? UnicodeScalar(0x27)! : scalar
            let emittedBytes = emitted.utf8.count
            if scalarCount + 1 > maxChars || byteCount + emittedBytes > maxBytes {
                break
            }
            out.unicodeScalars.append(emitted)
            scalarCount += 1
            byteCount += emittedBytes
            lastWasSpace = false
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Formats a bounded (`<= 4,000` char) structured Markdown review note list, ALWAYS reserving
    /// truncation marker space before appending each complete bullet so closing backticks are never
    /// sliced. Returns both the formatted draft and the exact count of pins included.
    public static func formatDraftWithCount(pins: [ReviewPinModel]) -> (draft: String, insertedCount: Int) {
        guard !pins.isEmpty else { return ("", 0) }
        let header = "Review notes:"
        let truncationMarker = "\n… (truncated)"
        var result = header
        var inserted = 0
        for (idx, pin) in pins.enumerated() {
            let safePath = pin.path.isEmpty ? sanitizeInline(pin.rawPath, maxChars: 240) : pin.path
            guard !safePath.isEmpty else { continue }
            let safeSnippet = sanitizeInline(pin.snippet, maxChars: maxSnippetChars)
            let sideTag: String
            if pin.source == .diff {
                if pin.lineSide == "+" {
                    sideTag = " (added)"
                } else if pin.lineSide == "-" {
                    sideTag = " (removed)"
                } else {
                    sideTag = ""
                }
            } else {
                sideTag = ""
            }
            let bullet = safeSnippet.isEmpty
                ? "\n- `\(safePath):L\(pin.lineNumber)`\(sideTag)"
                : "\n- `\(safePath):L\(pin.lineNumber)`\(sideTag): `\(safeSnippet)`"
            let hasMoreAfter = (idx + 1) < pins.count
            let needed = bullet.count + (hasMoreAfter ? truncationMarker.count : 0)
            if result.count + needed <= maxDraftChars {
                result += bullet
                inserted += 1
            } else {
                if inserted > 0 && result.count + truncationMarker.count <= maxDraftChars {
                    result += truncationMarker
                }
                break
            }
        }
        guard inserted > 0 else { return ("", 0) }
        return (result, inserted)
    }

    /// Convenience wrapper returning only the formatted draft string.
    public static func formatDraft(pins: [ReviewPinModel]) -> String {
        formatDraftWithCount(pins: pins).draft
    }
}

// MARK: - Multi-Agent Constellation Models

public struct OrchestrationNodeModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let backend: String
    public let model: String?
    public let role: String       // "orchestrator" | "worker" | "auditor"
    public let parentId: String?
    public let reviewOf: String?
    public let status: String     // "working" | "idle" | "needs_you" | "done" | "error" | "exited"
    public let statusNote: String?
    public let cohortId: String?
    public let createdAt: Double
    public let lastActivity: Double

    public init(
        id: String,
        title: String,
        backend: String,
        model: String? = nil,
        role: String,
        parentId: String? = nil,
        reviewOf: String? = nil,
        status: String,
        statusNote: String? = nil,
        cohortId: String? = nil,
        createdAt: Double = 0,
        lastActivity: Double = 0
    ) {
        self.id = id
        self.title = title
        self.backend = backend
        self.model = model
        self.role = role
        self.parentId = parentId
        self.reviewOf = reviewOf
        self.status = status
        self.statusNote = statusNote
        self.cohortId = cohortId
        self.createdAt = createdAt
        self.lastActivity = lastActivity
    }

    public var backendDisplay: String {
        switch backend.lowercased() {
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        default: return "Claude"
        }
    }

    public var roleDisplay: String {
        switch role {
        case "orchestrator": return "Orchestrator"
        case "auditor": return "Blind Auditor"
        default: return "Worker"
        }
    }
}

public struct OrchestrationEdgeModel: Equatable, Sendable {
    public let from: String
    public let to: String
    public let kind: String // "spawn" | "message" | "audit"
    public let count: Int
    public let lastAt: Double

    public init(from: String, to: String, kind: String, count: Int, lastAt: Double) {
        self.from = from
        self.to = to
        self.kind = kind
        self.count = count
        self.lastAt = lastAt
    }
}

public struct OrchestrationEventModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let rootSessionId: String
    public let at: Double
    public let kind: String
    public let fromSession: String?
    public let toSession: String?
    public let cohortId: String?
    public let label: String
    public let summary: String
    public let stateHint: String?

    public init(
        id: String,
        rootSessionId: String,
        at: Double,
        kind: String,
        fromSession: String? = nil,
        toSession: String? = nil,
        cohortId: String? = nil,
        label: String,
        summary: String,
        stateHint: String? = nil
    ) {
        self.id = id
        self.rootSessionId = rootSessionId
        self.at = at
        self.kind = kind
        self.fromSession = fromSession
        self.toSession = toSession
        self.cohortId = cohortId
        self.label = label
        self.summary = summary
        self.stateHint = stateHint
    }
}

public struct OrchestrationGoalModel: Equatable, Sendable {
    public let id: String
    public let sessionId: String
    public let objective: String
    public let status: String
    public let turnsUsed: Int
    public let maxTurns: Int
    public let verifyBackend: String?
    public let revision: Int
    public let summary: String?
    public let pauseReason: String?

    public init(
        id: String,
        sessionId: String,
        objective: String,
        status: String,
        turnsUsed: Int,
        maxTurns: Int,
        verifyBackend: String? = nil,
        revision: Int,
        summary: String? = nil,
        pauseReason: String? = nil
    ) {
        self.id = id
        self.sessionId = sessionId
        self.objective = objective
        self.status = status
        self.turnsUsed = turnsUsed
        self.maxTurns = maxTurns
        self.verifyBackend = verifyBackend
        self.revision = revision
        self.summary = summary
        self.pauseReason = pauseReason
    }
}

public struct OrchestrationSnapshotModel: Equatable, Sendable {
    public let rootSessionId: String
    public let nodes: [OrchestrationNodeModel]
    public let edges: [OrchestrationEdgeModel]
    public let events: [OrchestrationEventModel]
    public let goal: OrchestrationGoalModel?
    public let activeCount: Int
    public let needsYouCount: Int

    public init(
        rootSessionId: String,
        nodes: [OrchestrationNodeModel],
        edges: [OrchestrationEdgeModel],
        events: [OrchestrationEventModel],
        goal: OrchestrationGoalModel? = nil,
        activeCount: Int,
        needsYouCount: Int
    ) {
        self.rootSessionId = rootSessionId
        self.nodes = nodes
        self.edges = edges
        self.events = events
        self.goal = goal
        self.activeCount = activeCount
        self.needsYouCount = needsYouCount
    }
}

/// Explicit semantic UI region for deterministic keyboard focus ordering, `Ctrl+Tab` region cycling,
/// and hierarchical VoiceOver/AX tree projection (eliminating brittle pixel-coordinate heuristics).
public enum FocusRegion: String, Equatable, Hashable, Sendable {
    case topBar
    case sidebar
    case chatHeader
    case chatBody
    case composer
    case approval
    case slot
    case modal
    case popover
    case voiceMode
}

/// Native macOS control semantics projected into both keyboard navigation (`←`/`→`, `Space`/`Return`)
/// and true `NSAccessibility` roles (`AXButton`, `AXCheckBox`/`AXSwitch`, `AXRadioButton`,
/// `AXDisclosureTriangle`, `AXTabButton`, `AXLink`, `AXSlider`, `AXPopUpButton`, `AXMenuItem`,
/// `AXProgressIndicator`, `AXImage`).
public enum ControlSemantics: Equatable, Hashable, Sendable {
    case button
    case switchToggle(isOn: Bool)
    case radioOption(selected: Bool, groupId: String? = nil)
    case disclosure(expanded: Bool)
    case tab(selected: Bool, groupId: String? = nil)
    case link
    case slider(value: Double, min: Double = 0.0, max: Double = 1.0)
    case popUpButton(selectedValue: String)
    case menuItem(checked: Bool = false)
    case progressIndicator(value: Double, min: Double = 0.0, max: Double = 1.0)
    case image
}

public enum AXContainerRole: String, Equatable, Sendable {
    case group
    case list
    case scrollArea
    case sheet
    case popover
    case menu
    case table
    case row
    case cell
}

public struct AXStaticTextDescriptor: Equatable, Sendable {
    public let id: String
    public let region: FocusRegion
    public let text: String
    public let rectPt: CGRect
    public let isHeading: Bool
    public let isError: Bool

    public init(
        id: String,
        region: FocusRegion,
        text: String,
        rectPt: CGRect,
        isHeading: Bool = false,
        isError: Bool = false
    ) {
        self.id = id
        self.region = region
        self.text = text
        self.rectPt = rectPt
        self.isHeading = isHeading
        self.isError = isError
    }
}

public struct AXReadOnlyTextAreaDescriptor: Equatable, Sendable {
    public let id: String
    public let region: FocusRegion
    public let label: String
    public let text: String
    public let rectPt: CGRect

    public init(id: String, region: FocusRegion, label: String, text: String, rectPt: CGRect) {
        self.id = id
        self.region = region
        self.label = label
        self.text = text
        self.rectPt = rectPt
    }
}

public struct AXContainerDescriptor: Equatable, Sendable {
    public let id: String
    public let region: FocusRegion
    public let role: AXContainerRole
    public let label: String
    public let rectPt: CGRect

    public init(id: String, region: FocusRegion, role: AXContainerRole, label: String, rectPt: CGRect) {
        self.id = id
        self.region = region
        self.role = role
        self.label = label
        self.rectPt = rectPt
    }
}

public struct AccessibilitySnapshot: Equatable, Sendable {
    public let scope: ActiveNavigationScope
    public let containers: [AXContainerDescriptor]
    public let staticTexts: [AXStaticTextDescriptor]
    public let readOnlyTextAreas: [AXReadOnlyTextAreaDescriptor]

    public static let empty = AccessibilitySnapshot(
        scope: .main,
        containers: [],
        staticTexts: [],
        readOnlyTextAreas: []
    )

    public init(
        scope: ActiveNavigationScope,
        containers: [AXContainerDescriptor],
        staticTexts: [AXStaticTextDescriptor],
        readOnlyTextAreas: [AXReadOnlyTextAreaDescriptor] = []
    ) {
        self.scope = scope
        self.containers = containers
        self.staticTexts = staticTexts
        self.readOnlyTextAreas = readOnlyTextAreas
    }
}

public struct HitRegion: Equatable {
    public let id: String?
    public let rectPt: CGRect // top-left origin in points
    public let clipRectPt: CGRect?
    public let zOrder: Int?
    public let action: HitAction
    public let accessibilityLabel: String?
    public let isEnabled: Bool
    public let controlKey: String?
    public let region: FocusRegion
    public let semantics: ControlSemantics

    public init(
        id: String? = nil,
        rectPt: CGRect,
        clipRectPt: CGRect? = nil,
        zOrder: Int? = nil,
        action: HitAction,
        accessibilityLabel: String? = nil,
        isEnabled: Bool = true,
        controlKey: String? = nil,
        region: FocusRegion = .chatBody,
        semantics: ControlSemantics = .button
    ) {
        self.id = id
        self.rectPt = rectPt
        self.clipRectPt = clipRectPt
        self.zOrder = zOrder
        self.action = action
        self.accessibilityLabel = accessibilityLabel
        self.isEnabled = isEnabled
        self.controlKey = controlKey
        self.region = region
        self.semantics = semantics
    }
}

/// Strictly mutually exclusive focus target across the native Metal workspace.
public enum FocusTarget: Equatable, Sendable {
    case none
    case composer
    case terminal
    case diffs
    case webPreview
    case swiftuiPreview
    case commandPalette
    case findBar
    case newSessionSheet
    case pairHostSheet
    case goalLauncherSheet
    case settings
    case documentReviewNote
}

/// GPU slot geometry computed during CPU scene layout for Pass 0B web IOSurface / shader rendering.
public struct Pass0SlotGeometry: Equatable, Sendable {
    public let rectPt: CGRect
    public let rectPx: SIMD4<Float>
    public let radiusPx: Float
    public let opacity: Float

    public init(rectPt: CGRect, rectPx: SIMD4<Float>, radiusPx: Float, opacity: Float) {
        self.rectPt = rectPt
        self.rectPx = rectPx
        self.radiusPx = radiusPx
        self.opacity = opacity
    }
}

/// Immutable per-frame output of `SceneBuilder.build(...)`.
/// Guarantees `MetalRenderer.encode(scene:...)` is strictly read-only with zero mutations back to `WorkspaceState`.
public struct RenderScene {
    public let hitRegions: [HitRegion]
    public let secondaryTextFields: [RenderedSecondaryTextField]
    public let accessibilitySnapshot: AccessibilitySnapshot
    public let composerRectPt: CGRect
    public let composerCaretRectPt: CGRect
    public let composerDesiredHeightPt: CGFloat
    public let composerClampedScrollY: Float
    public let composerLayout: TextEditorLayout?
    public let capsuleRectPt: CGRect
    public let approvalCardRectPt: CGRect?
    public let modalPromptRectPt: CGRect?
    public let findBarRectPt: CGRect?
    public let commandPaletteRectPt: CGRect
    public let settingsSheetRectPt: CGRect
    public let orbQuickMenuRectPt: CGRect?
    public let mentionPopupRectPt: CGRect?
    public let mentionWhisperRectPt: CGRect?
    public let webSlotRectPt: CGRect?
    public let terminalSlotRectPt: CGRect?
    public let diffsSlotRectPt: CGRect?
    public let surfaceSlotRectPt: CGRect?
    public let appWindowSlotRectPt: CGRect?
    public let appWindowSlotOpacity: Float
    public let orchestrationSlotRectPt: CGRect?
    public let flowSlotRectPt: CGRect?
    public let swiftuiSlotRectPt: CGRect?
    public let swiftuiTextureViewportRectPt: CGRect?
    public let swiftuiExpectedRunKey: String?
    public let fileViewerSlotRectPt: CGRect?
    public let slotRectsPt: [CGRect]
    public let activeArtifactRectPt: CGRect
    public let chatColumnRectPt: CGRect
    public let chatThreadViewportRectPt: CGRect
    public let activeSessionId: String?
    public let sidebarWidthPt: Float
    public let compactDrawerRectPt: CGRect
    public let webSlotGeo: Pass0SlotGeometry?
    public let shaderSlotGeo: Pass0SlotGeometry?
    public let appWindowSlotGeo: Pass0SlotGeometry?
    public let swiftuiSlotGeo: Pass0SlotGeometry?
    public let glassBandsPx: [CGRect]
    public let cloudRegions: [CloudRegionGPU]
    public let scrollEdgePocket: ScrollEdgePocketConfig?
    public let fullyCoveredByOpaqueSlot: Bool
    public let webSlotSizePt: CGSize?
    public let terminalGridSize: (cols: Int, rows: Int)?
    public let threadMaxScrollY: Double?
    public let anchoredThreadScrollY: Double?
    public let artifactMaxScrollY: Double?
    public let diffMaxScrollY: Double?
    public let settingsMaxScrollY: Double?
    public let sidebarMaxScrollY: Double?
    public let appWindowMaxScrollY: Double?
    public let orchestrationMaxScrollY: Double?
    public let flowMaxScrollY: Double?
    public let routinesMaxScrollY: Double?
    public let swiftuiMaxScrollY: Double?
    public let fileViewerMaxScrollY: Double?
    public let clampedTerminalScrollLines: Int?
    public let backdropConfig: BackdropConfig
    public let backdropAlpha: Float
    public let ambientInteractiveRectsPt: [CGRect]
    public let sidebarTrackXPt: Float?
    public let chatTrackXPt: Float?
    public let windowSizePx: (width: Int, height: Int)
    public let scale: Float
    public let lightMode: Float
    public let expansion: Float
    public let elapsedTime: Double
    public let isWorking: Bool
    public let shaderSceneIndex: Float
    /// Monotonic identity assigned by `MetalRenderer.prepareScene` (`0` for manually constructed synthetic scenes).
    public var sceneID: UInt64 = 0

    public init(
        hitRegions: [HitRegion],
        secondaryTextFields: [RenderedSecondaryTextField] = [],
        accessibilitySnapshot: AccessibilitySnapshot = .empty,
        composerRectPt: CGRect,
        composerCaretRectPt: CGRect = .zero,
        composerDesiredHeightPt: CGFloat = 44,
        composerClampedScrollY: Float = 0,
        composerLayout: TextEditorLayout? = nil,
        capsuleRectPt: CGRect,
        approvalCardRectPt: CGRect? = nil,
        modalPromptRectPt: CGRect?,
        findBarRectPt: CGRect? = nil,
        commandPaletteRectPt: CGRect = .zero,
        settingsSheetRectPt: CGRect = .zero,
        orbQuickMenuRectPt: CGRect? = nil,
        mentionPopupRectPt: CGRect? = nil,
        mentionWhisperRectPt: CGRect? = nil,
        webSlotRectPt: CGRect?,
        terminalSlotRectPt: CGRect?,
        diffsSlotRectPt: CGRect?,
        surfaceSlotRectPt: CGRect?,
        appWindowSlotRectPt: CGRect? = nil,
        appWindowSlotOpacity: Float = 0,
        orchestrationSlotRectPt: CGRect? = nil,
        flowSlotRectPt: CGRect? = nil,
        swiftuiSlotRectPt: CGRect? = nil,
        swiftuiTextureViewportRectPt: CGRect? = nil,
        swiftuiExpectedRunKey: String? = nil,
        fileViewerSlotRectPt: CGRect? = nil,
        slotRectsPt: [CGRect],
        activeArtifactRectPt: CGRect,
        chatColumnRectPt: CGRect,
        chatThreadViewportRectPt: CGRect = .zero,
        activeSessionId: String? = nil,
        sidebarWidthPt: Float,
        compactDrawerRectPt: CGRect = .zero,
        webSlotGeo: Pass0SlotGeometry?,
        shaderSlotGeo: Pass0SlotGeometry?,
        appWindowSlotGeo: Pass0SlotGeometry? = nil,
        swiftuiSlotGeo: Pass0SlotGeometry? = nil,
        glassBandsPx: [CGRect],
        cloudRegions: [CloudRegionGPU] = [],
        scrollEdgePocket: ScrollEdgePocketConfig? = nil,
        fullyCoveredByOpaqueSlot: Bool,
        webSlotSizePt: CGSize?,
        terminalGridSize: (cols: Int, rows: Int)?,
        threadMaxScrollY: Double? = nil,
        anchoredThreadScrollY: Double? = nil,
        artifactMaxScrollY: Double? = nil,
        diffMaxScrollY: Double? = nil,
        settingsMaxScrollY: Double? = nil,
        sidebarMaxScrollY: Double? = nil,
        appWindowMaxScrollY: Double? = nil,
        orchestrationMaxScrollY: Double? = nil,
        flowMaxScrollY: Double? = nil,
        routinesMaxScrollY: Double? = nil,
        swiftuiMaxScrollY: Double? = nil,
        fileViewerMaxScrollY: Double? = nil,
        clampedTerminalScrollLines: Int? = nil,
        backdropConfig: BackdropConfig = .default,
        backdropAlpha: Float = 1.0,
        ambientInteractiveRectsPt: [CGRect] = [],
        sidebarTrackXPt: Float? = nil,
        chatTrackXPt: Float? = nil,
        windowSizePx: (width: Int, height: Int) = (4, 4),
        scale: Float = 2.0,
        lightMode: Float = 0.0,
        expansion: Float = 0.0,
        elapsedTime: Double = 0.0,
        isWorking: Bool = false,
        shaderSceneIndex: Float = 0.0
    ) {
        self.hitRegions = hitRegions
        self.secondaryTextFields = secondaryTextFields
        self.accessibilitySnapshot = accessibilitySnapshot
        self.composerRectPt = composerRectPt
        self.composerCaretRectPt = composerCaretRectPt
        self.composerDesiredHeightPt = composerDesiredHeightPt
        self.composerClampedScrollY = composerClampedScrollY
        self.composerLayout = composerLayout
        self.capsuleRectPt = capsuleRectPt
        self.approvalCardRectPt = approvalCardRectPt
        self.modalPromptRectPt = modalPromptRectPt
        self.findBarRectPt = findBarRectPt
        self.commandPaletteRectPt = commandPaletteRectPt
        self.settingsSheetRectPt = settingsSheetRectPt
        self.orbQuickMenuRectPt = orbQuickMenuRectPt
        self.mentionPopupRectPt = mentionPopupRectPt
        self.mentionWhisperRectPt = mentionWhisperRectPt
        self.webSlotRectPt = webSlotRectPt
        self.terminalSlotRectPt = terminalSlotRectPt
        self.diffsSlotRectPt = diffsSlotRectPt
        self.surfaceSlotRectPt = surfaceSlotRectPt
        self.appWindowSlotRectPt = appWindowSlotRectPt
        self.appWindowSlotOpacity = appWindowSlotOpacity
        self.orchestrationSlotRectPt = orchestrationSlotRectPt
        self.flowSlotRectPt = flowSlotRectPt
        self.swiftuiSlotRectPt = swiftuiSlotRectPt
        self.swiftuiTextureViewportRectPt = swiftuiTextureViewportRectPt
        self.swiftuiExpectedRunKey = swiftuiExpectedRunKey
        self.fileViewerSlotRectPt = fileViewerSlotRectPt
        self.slotRectsPt = slotRectsPt
        self.activeArtifactRectPt = activeArtifactRectPt
        self.chatColumnRectPt = chatColumnRectPt
        self.chatThreadViewportRectPt = chatThreadViewportRectPt
        self.activeSessionId = activeSessionId
        self.sidebarWidthPt = sidebarWidthPt
        self.compactDrawerRectPt = compactDrawerRectPt
        self.webSlotGeo = webSlotGeo
        self.shaderSlotGeo = shaderSlotGeo
        self.appWindowSlotGeo = appWindowSlotGeo
        self.swiftuiSlotGeo = swiftuiSlotGeo
        self.glassBandsPx = glassBandsPx
        self.cloudRegions = cloudRegions
        self.scrollEdgePocket = scrollEdgePocket
        self.fullyCoveredByOpaqueSlot = fullyCoveredByOpaqueSlot
        self.webSlotSizePt = webSlotSizePt
        self.terminalGridSize = terminalGridSize
        self.threadMaxScrollY = threadMaxScrollY
        self.anchoredThreadScrollY = anchoredThreadScrollY
        self.artifactMaxScrollY = artifactMaxScrollY
        self.diffMaxScrollY = diffMaxScrollY
        self.settingsMaxScrollY = settingsMaxScrollY
        self.sidebarMaxScrollY = sidebarMaxScrollY
        self.appWindowMaxScrollY = appWindowMaxScrollY
        self.orchestrationMaxScrollY = orchestrationMaxScrollY
        self.flowMaxScrollY = flowMaxScrollY
        self.routinesMaxScrollY = routinesMaxScrollY
        self.swiftuiMaxScrollY = swiftuiMaxScrollY
        self.fileViewerMaxScrollY = fileViewerMaxScrollY
        self.clampedTerminalScrollLines = clampedTerminalScrollLines
        self.backdropConfig = backdropConfig
        self.backdropAlpha = backdropAlpha
        self.ambientInteractiveRectsPt = ambientInteractiveRectsPt
        self.sidebarTrackXPt = sidebarTrackXPt
        self.chatTrackXPt = chatTrackXPt
        self.windowSizePx = windowSizePx
        self.scale = scale
        self.lightMode = lightMode
        self.expansion = expansion
        self.elapsedTime = elapsedTime
        self.isWorking = isWorking
        self.shaderSceneIndex = shaderSceneIndex
    }

    public func topHitRegionIndex(at pt: CGPoint, enabledOnly: Bool = false) -> Int? {
        var bestIdx: Int = -1
        var bestZ: Int = Int.min
        for (idx, region) in hitRegions.enumerated() {
            if enabledOnly && !region.isEnabled { continue }
            if let clip = region.clipRectPt, !clip.contains(pt) { continue }
            guard region.rectPt.contains(pt) else { continue }
            let effZ = region.zOrder ?? idx
            if bestIdx < 0 || effZ > bestZ || (effZ == bestZ && idx > bestIdx) {
                bestIdx = idx
                bestZ = effZ
            }
        }
        return bestIdx >= 0 ? bestIdx : nil
    }

    public func topHitRegion(at pt: CGPoint, enabledOnly: Bool = false) -> HitRegion? {
        guard let idx = topHitRegionIndex(at: pt, enabledOnly: enabledOnly) else { return nil }
        return hitRegions[idx]
    }

    public func secondaryTextField(_ id: SecondaryTextFieldID) -> RenderedSecondaryTextField? {
        secondaryTextFields.first { $0.id == id }
    }

    public func slotKindAndRect(
        at pt: CGPoint,
        slots: [CompanionSlotKind],
        activeFullscreenSlotIndex: Int
    ) -> (index: Int, kind: CompanionSlotKind, rect: CGRect)? {
        let count = min(slots.count, slotRectsPt.count)
        guard count > 0 else { return nil }
        let fsIdx = max(0, min(activeFullscreenSlotIndex, count - 1))
        if slotRectsPt[fsIdx].contains(pt) {
            return (fsIdx, slots[fsIdx], slotRectsPt[fsIdx])
        }
        for i in 0..<count where i != fsIdx {
            if slotRectsPt[i].contains(pt) {
                return (i, slots[i], slotRectsPt[i])
            }
        }
        return nil
    }
}

/// Complete reactive state for the 120Hz native Metal workspace.
public final class WorkspaceState: @unchecked Sendable {
    // Connection & data
    public var hostURL: URL
    public var demoMode: Bool = SuperspaceClient.cliRequestsDemoMode()
    public var connected: Bool = false
    public var paired: Bool = false
    public var statusLabel: String = "Connecting…"
    public var needsPairing: Bool = false

    // Strictly mutually exclusive keyboard/surface focus target
    public var focusTarget: FocusTarget = .none

    public var sessions: [SessionItem] = []
    public var activeSessionId: String? = nil {
        didSet {
            if oldValue != activeSessionId {
                swiftuiProjectPreviews = []
                selectedSwiftUIProjectPreviewId = nil
                swiftuiPendingPackageBuildPreviewId = nil
                invalidatePendingAffect()
                agentPresenceProjection = nil
                agentPresenceEmote = nil
                agentPresenceProgress = nil
                agentPresenceExpiresAt = 0
                if agentPresenceReactionGen != 0 && skyOrbAnimator.choreographyGeneration == agentPresenceReactionGen {
                    skyOrbAnimator.clearChoreography()
                } else {
                    skyOrbAnimator.clearLocalChoreography()
                }
                agentPresenceReactionExpiresAt = 0
                agentPresenceReactionGen = 0
                resetPokeCombo(includeAlternation: true)
                wasNearOrbPointer = false
                lastQuestionCockUptime = -10
                lastEvaluatedAssistantEntryId = nil
                turnBaselineAssistantIds.removeAll(keepingCapacity: true)
                pendingTurnFinishAffectSessionId = nil
                pendingTurnFinishAffectDeadline = 0
                companionMoodValence = 0
                companionMoodUpdatedUptime = ProcessInfo.processInfo.systemUptime
                recentMoodArc.removeAll(keepingCapacity: true)
                lastAffectSource = nil
                lastAffectLatencyMs = 0
                // Session-isolate composer draft & undo history so pinned repository snippets
                // from session A can never leak into session B (even via Cmd+Z undo).
                if let prevSid = oldValue, !prevSid.isEmpty {
                    let prevText = composerEditor.text
                    if prevText.isEmpty {
                        composerDraftBySession.removeValue(forKey: prevSid)
                        composerDraftContainsRepoCodeBySession.removeValue(forKey: prevSid)
                    } else {
                        composerDraftBySession[prevSid] = prevText
                        composerDraftContainsRepoCodeBySession[prevSid] = composerContainsRepoCode
                    }
                    if pendingAttachments.isEmpty {
                        pendingAttachmentsBySession.removeValue(forKey: prevSid)
                    } else {
                        pendingAttachmentsBySession[prevSid] = pendingAttachments
                    }
                }
                if let nextSid = activeSessionId, !nextSid.isEmpty {
                    let restored = composerDraftBySession[nextSid] ?? ""
                    composerEditor.reset(text: restored)
                    composerContainsRepoCode = restored.isEmpty ? false : (composerDraftContainsRepoCodeBySession[nextSid] ?? false)
                    pendingAttachments = pendingAttachmentsBySession[nextSid] ?? []
                } else {
                    loadingSessionHistory = false
                    composerEditor.reset(text: "")
                    composerContainsRepoCode = false
                    pendingAttachments = []
                }
                resetReviewForwardPanelState()
                resetInlineMentionsForSessionSwitch(nextSessionId: activeSessionId)
                fileViewerHighlightPath = nil
                fileViewerHighlightLine = nil
                onSwiftUISessionChanged?()
            }
        }
    }
    public var activeSessionCwd: String? = nil
    public var activeSessionDeviceId: String? = nil
    public var currentStreamId: String? = nil
    public var earlierCursor: String? = nil
    public var loadingEarlier: Bool = false
    /// True from `SuperspaceClient.start` / host switch until the initial `sessions` SSE list arrives (or pairing/offline resolves).
    public var loadingInitialSessions: Bool = false
    /// True from `selectSession` until the newly selected thread's initial SSE transcript snapshot (`reset` / `missing`) arrives.
    public var loadingSessionHistory: Bool = false
    public var entries: [ChatEntry] = []
    public var livePartialText: String? = nil
    public var livePhase: String = "idle" {
        didSet {
            if livePhase == "working" || livePhase == "starting" {
                resetReviewForwardPanelState()
            }
        }
    }
    public var livePendingCount: Int = 0
    public var activeToolNames: [String] = []
    public var liveFocus: String? = nil
    public var liveThoughtPreview: String? = nil
    public var liveThinking: Bool = false
    public var liveTurnStartedAt: Double? = nil
    public var livePhaseStartedAt: Double? = nil
    public var liveActiveTools: [LiveActiveToolModel] = []
    public var liveQueuedMessages: [String] = []
    public var liveAgentNote: String? = nil
    public var liveModel: String? = nil
    public var liveError: String? = nil
    public var liveLimit: String? = nil
    public var liveMcpServers: [String] = []
    public var liveThoughtExpanded: Bool = false
    public var checklistExpanded: Bool = false
    public var turnCheckpoints: [TurnCheckpointModel] = []

    // Voice, Settings, Expandable Tools, Modal Sheets, Attachments & Column Split Ratios
    public var voiceRecording: Bool = false
    /// True strictly once `AVAudioEngine` has started and delivered real audio tap frames for the active capture.
    public var voiceCaptureActive: Bool = false
    public var voiceAudioLevel: Float = 0
    public var voiceLiveFinalText: String = ""
    public var voiceLiveVolatileText: String = ""
    public var voiceListeningMode: VoiceListeningMode = .idle
    public var wakeWordEnabled: Bool = false
    public var wakePhrase: String = "Hey Space"
    public var voiceAutoSend: Bool = true
    public var voiceHoldToTalkEnabled: Bool = true
    public var voiceReplyMode: VoiceReplyMode = .voiceTurns
    public var voiceReplyPersona: VoiceReplyPersona = .ari
    public var isSpeakingReply: Bool = false
    public var speakingEntryId: String? = nil
    public var speakingAudioLevel: Float = 0.0
    // Dedicated ChatGPT-style conversational Voice Mode state
    public var voiceModeActive: Bool = false
    // Dedicated Skydive / OpenDive Desktop Pilot Mode (Earlybird-29M -> BiencWhen -> Valen-2B, zero Ari chat spam)
    public var desktopPilotActive: Bool = false
    public var desktopPilotLiveText: String = ""
    public var desktopPilotLiveGuess: String = ""
    public var voiceModeMuted: Bool = false
    public var voiceModeShowCaptions: Bool = true
    public var voiceModePeekVisible: Bool = false
    public var voiceModeLastSpokenText: String? = nil
    /// Displays the user's just-committed spoken prompt while awaiting interrupt settlement before the user turn entry lands.
    public var voiceModePendingPromptCaption: String? = nil
    /// Calm setup progress whisper shown in Voice Mode while connecting or preparing the on-device speech model.
    public var voiceModeSetupStatus: String? = nil
    /// Persistent honest error message shown directly in Voice Mode (never auto-expires after 2.5s).
    public var voiceModeErrorMessage: String? = nil
    /// True when microphone permission is denied/restricted and Voice Mode should offer `Open Settings`.
    public var voiceModeNeedsMicPermission: Bool = false
    /// True while the stacking Apple-Wallet-style Sky Dialogue cards are unfolded above the floating Ambient Sky bar.
    public var ambientDialogueOpen: Bool = false
    public var voiceModeSpring: Spring1D = Spring1D(position: 0, target: 0, stiffness: 280, damping: 28)
    public var voiceModePeekSpring: Spring1D = Spring1D(position: 0, target: 0, stiffness: 220, damping: 26)

    public var hasPeekableCompanionSlot: Bool {
        companionSlots.contains(where: { $0 != .settings })
    }

    public func syncVoiceModePeekSpring() {
        voiceModePeekSpring.target = (voiceModeActive && voiceModePeekVisible && hasPeekableCompanionSlot) ? 1.0 : 0.0
    }
    public var onVoicePreferencesChanged: (() -> Void)?
    public var onSpeakEntry: ((String, String) -> Void)?
    public var onStopSpeaking: (() -> Void)?
    public var onAuditionVoicePersona: ((VoiceReplyPersona) -> Void)?
    public var onTriggerVoicePulse: ((String) -> Void)?
    /// Read-only spoken brief callback used by Flow Catch-Up `Speak brief` (falls back to `onTriggerVoicePulse`).
    public var onSpeakVoicePulse: ((String) -> Void)?
    /// Exact Companion Decision target visibly rendered on screen in the latest Voice Mode frame (nil when hidden/peeked/collapsed).
    public var lastVoiceModeVisibleDecisionTarget: VoiceModeCompanionTarget? = nil
    /// True when the split/centered Chat column is visibly rendered (false in fullscreen or standalone Flow/Settings/Constellation postures).
    public var isChatVisible: Bool = true
    public var selectedSettingsCategory: SettingsCategory = .general
    public var settingsSearchEditor = TextEditorState()
    public var settingsSearchQuery: String {
        get { settingsSearchEditor.text }
        set {
            let clamped = String(TextEditorState.sanitizeSingleLine(newValue).prefix(80))
            if clamped != settingsSearchEditor.text {
                settingsSearchEditor.setText(clamped, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var settingsSearchFocused: Bool = false
    /// Active keyboard-navigation focus target (non-nil ONLY while navigating by keyboard; cleared on pointer click).
    public var keyboardFocusTarget: KeyboardFocusTarget? = nil
    public var keyboardFocusKey: String? { keyboardFocusTarget?.keyString }
    /// Monotonic generation bumped on modal/sheet/palette/review ownership transitions to invalidate retained AX handles.
    public private(set) var modalInstanceEpoch: UInt64 = 0

    public func bumpModalInstanceEpoch() {
        modalInstanceEpoch &+= 1
    }

    public func clearKeyboardFocus() {
        var changed = false
        if keyboardFocusTarget != nil {
            keyboardFocusTarget = nil
            changed = true
        }
        if menuBarKeyboardPinned {
            menuBarKeyboardPinned = false
            syncMenuBarSpring()
            changed = true
        }
        if changed {
            markDirty()
        }
    }
    /// Most recent pointer coordinate in flipped window points (nil when pointer leaves window), used for hover highlights.
    public var hoverPointPt: CGPoint? = nil
    /// Active mouse-down coordinate in flipped window points (nil when released or window resigns key), driving ZeroKit `LiftLayer` glass press feedback.
    public var pressedPointPt: CGPoint? = nil
    /// Shared 120 Hz velocity-preserving spring store for `ZeroKitUI.MacOSControls` switches and sliders.
    public let controlSprings = ControlStateStore()
    /// Mirrors macOS `NSWorkspace.accessibilityDisplayShouldReduceMotion` / iOS `UIAccessibility.isReduceMotionEnabled`.
    public var reduceMotionEnabled: Bool = false
    /// Mirrors macOS `NSWorkspace.accessibilityDisplayShouldReduceTransparency` / iOS `UIAccessibility.isReduceTransparencyEnabled`.
    public var reduceTransparencyEnabled: Bool = false
    /// Mirrors macOS `NSWorkspace.accessibilityDisplayShouldIncreaseContrast` / iOS `UIAccessibility.isDarkerSystemColorsEnabled`.
    public var increaseContrastEnabled: Bool = false
    /// Active routine switch spring IDs tracked for automatic pruning when routines are deleted or hosts switch.
    private var trackedRoutineSwitchIDs: Set<String> = []

    public func noteTrackedRoutineSwitchID(_ id: String) {
        trackedRoutineSwitchIDs.insert(id)
    }

    public func pruneRoutineControlSprings() {
        guard !trackedRoutineSwitchIDs.isEmpty else { return }
        let activeIDs = Set(routines.map { "routine-toggle-\($0.id)" })
        for id in trackedRoutineSwitchIDs where !activeIDs.contains(id) {
            controlSprings.remove(id: id)
            trackedRoutineSwitchIDs.remove(id)
        }
    }
    public var newSessionSheet = NewSessionSheetState()
    public var pairHostSheet = PairHostSheetState()
    public var goalLauncherSheet = GoalLauncherSheetState()
    public var goalActionInFlightIds: Set<String> = []
    public var flowGoalActionCooldownUntil: Double = 0
    public var pendingAttachments: [PendingAttachment] = []
    /// Per-session staged attachment isolation so screenshots never leak across sessions or hosts.
    public var pendingAttachmentsBySession: [String: [PendingAttachment]] = [:]
    public var activeResizeDivider: String? = nil
    public var hoverResizeDivider: String? = nil
    public var modalPromptRectPt: CGRect? = nil
    public var expandedToolIds: Set<String> = []
    public var expandedActivityGroupIds: Set<String> = []
    public var expandedOverflowIds: Set<String> = []
    public var sidebarWidthPt: Float = 228
    public var chatSplitRatio: Float = 0.44
    public var toolOutputsById: [String: String] = [:]
    public var toolInputsById: [String: String] = [:]
    public var toolDiffHunksById: [String: [String]] = [:]
    public var toolMetadataVersion: UInt64 = 0
    public var toolErrorsById: Set<String> = []
    public var toolPatchStatsById: [String: ToolPatchStats] = [:]
    public var toolAgentIdsById: [String: String] = [:]
    public var toolChildSessionIdsById: [String: String] = [:]
    public var copiedBadgeId: String? = nil
    public var copiedBadgeExpiry: Double = 0

    // Live Pending Requests, Permission Mode, Diffs, Terminal, Options & Previews
    public var pendingRequests: [PendingRequestModel] = []
    public var questionDraftAnswers: [String: [String: String]] = [:] // requestId -> [question: selectedLabel]
    public var defaultPermissionMode: String = "super"
    public var activePermissionMode: String = "super"
    /// Tracks which diff endpoint currently backs `sessionChanges` so lazy file hunk loads,
    /// refreshes, and late-arriving HTTP responses never mix working-tree (`/changes`) with branch (`/branch`) diffs.
    public enum SessionDiffSource: String, Equatable, Sendable {
        case workingTree
        case branch
    }

    public var sessionChanges: SessionChangesModel? = nil {
        didSet {
            sessionChangesVersion &+= 1
            cachedDiffGuidanceEntry = nil
        }
    }
    /// Monotonic generation incremented whenever `sessionChanges` is assigned, enabling strict O(1)
    /// memoization of risk-chapter classification & lint-suppression counts during 120Hz `DiffsView.render`.
    public private(set) var sessionChangesVersion: UInt64 = 0
    private var cachedDiffGuidanceEntry: (version: UInt64, isDemo: Bool, fileCount: Int, snapshot: DiffGuidanceSnapshot)? = nil

    /// Returns the memoized `DiffGuidanceSnapshot` for `changes` in strict O(1) time per 120Hz frame,
    /// computing risk classification and lint suppression counts at most once per changes snapshot.
    public func cachedDiffGuidance(for changes: SessionChangesModel) -> DiffGuidanceSnapshot {
        let isDemo = (sessionChanges == nil && demoMode)
        let fileCount = changes.files.count
        if let entry = cachedDiffGuidanceEntry,
           entry.version == sessionChangesVersion,
           entry.isDemo == isDemo,
           entry.fileCount == fileCount {
            return entry.snapshot
        }
        let snapshot = DiffGuidance.analyze(changes)
        cachedDiffGuidanceEntry = (
            version: sessionChangesVersion,
            isDemo: isDemo,
            fileCount: fileCount,
            snapshot: snapshot
        )
        return snapshot
    }
    /// The diff source currently requested/active for `sessionChanges`.
    public var sessionChangesSource: SessionDiffSource = .workingTree
    /// The diff source of the payload actually loaded in `sessionChanges` (nil while cleared/loading),
    /// ensuring single-file lazy hunk responses never merge into files loaded from a different diff source.
    public var sessionChangesLoadedSource: SessionDiffSource? = nil
    public var sessionChangesRequestGen: UInt64 = 0

    /// Returns `true` only when a diff HTTP response still matches the active session, requested diff source,
    /// and latest monotonic request generation (preventing late `/changes` responses from clobbering `/branch` proofs).
    public func shouldApplySessionChangesResponse(
        sessionId: String,
        source: SessionDiffSource,
        requestGen: UInt64
    ) -> Bool {
        guard activeSessionId == sessionId else { return false }
        guard sessionChangesSource == source else { return false }
        guard sessionChangesRequestGen == requestGen else { return false }
        return true
    }

    /// Returns `true` only when `sessionChanges` is already loaded from `source`, so a single-file
    /// lazy hunk fetch can safely merge into `sessionChanges.files` without mixing diff sources.
    public func canMergeSingleFileChanges(source: SessionDiffSource) -> Bool {
        sessionChanges != nil && sessionChangesLoadedSource == source
    }
    public var selectedDiffFilePath: String? = nil
    public var diffFilesExpanded: Bool = false
    public var collapsedDiffChapters: Set<String> = []
    public var diffCollapseUnchanged: Bool = false
    public var activeDiffHunkIndex: Int = 0
    /// Content-hash-keyed diff review memory (`"\(sessionId)::\(filePath)" -> fnv1aHexHash`).
    public var reviewedDiffFiles: [String: String] = [:]
    /// Session-scoped multi-line review pins shared across `DiffsView` and `FileViewerView`.
    public var reviewPinsBySession: [String: [ReviewPinModel]] = [:]
    /// Per-session composer draft isolation (cleared on host switch).
    public var composerDraftBySession: [String: String] = [:]
    /// Tracks whether a session's composer draft includes untrusted repository code excerpts/pins
    /// so the native app-window intent matcher is strictly disabled on submission.
    public var composerDraftContainsRepoCodeBySession: [String: Bool] = [:]
    public var composerContainsRepoCode: Bool = false
    public var diffScrollY: Double = 0
    public var diffMaxScrollY: Double = 0
    public var diffScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)

    // Quick File Switcher (`⌘P`) & Pure-Metal File Viewer (`.fileViewer`)
    public var sessionFiles: [String] = []
    public var sessionFilesSessionId: String? = nil
    public var filePreview: FilePreviewModel? = nil
    public var filePreviewLoadingPath: String? = nil
    public var fileViewerHighlightPath: String? = nil
    public var fileViewerHighlightLine: Int? = nil
    public var fileViewerScrollY: Double = 0
    public var fileViewerMaxScrollY: Double = 0
    public var fileViewerScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)
    public var fileViewerScrollActivityTime: Double = -10.0

    // Native Document & Plan Review Bar (`NativeSurfaceView`)
    public var documentReviewFeedbackOpenForKey: String? = nil
    public var documentReviewNoteEditor = TextEditorState()
    public var documentReviewSubmittingKey: String? = nil
    public var documentReviewRetryBanner: DocumentReviewPendingRetry? = nil

    // Responsive Web Preview (`Desktop` / `iPhone` 390pt) + Snap to Chat
    public var webPreviewViewportMode: WebPreviewViewportMode = .desktop
    public var onSnapWebPreviewToChat: (() -> Void)?
    public var onSnapSwiftUIPreviewToChat: (() -> Void)?

    public var diffsSlotFocused: Bool {
        get { focusTarget == .diffs }
        set {
            if newValue {
                focusTarget = .diffs
            } else if focusTarget == .diffs {
                focusTarget = .none
            }
        }
    }

    public func resolvedSessionChanges() -> SessionChangesModel? {
        let allowDemoFallback = demoMode || (activeSessionId?.hasPrefix("offline-") == true)
        return sessionChanges ?? (allowDemoFallback ? Self.offlineSyntheticChanges : nil)
    }

    public func diffReviewKey(for filePath: String) -> String {
        let sid = activeSessionId ?? sessions.first?.id
        return DiffFileHash.reviewKey(sessionId: sid, filePath: filePath)
    }

    public var pendingDiffSelectLastHunkPath: String? = nil

    public func isDiffFileReviewed(_ file: ChangedFileModel) -> Bool {
        guard DiffFileHash.hasVerifiableContent(for: file) else { return false }
        let key = diffReviewKey(for: file.path)
        guard let stored = reviewedDiffFiles[key] else { return false }
        return stored == DiffFileHash.contentHash(for: file)
    }

    public func reviewedDiffFileCount(in changes: SessionChangesModel) -> Int {
        changes.files.reduce(0) { $0 + (isDiffFileReviewed($1) ? 1 : 0) }
    }

    public var activeReviewPinSessionKey: String? {
        if let sid = activeSessionId, !sid.isEmpty {
            return sid
        }
        return demoMode ? sessions.first?.id : nil
    }

    public var currentReviewPins: [ReviewPinModel] {
        guard let sid = activeReviewPinSessionKey else { return [] }
        return reviewPinsBySession[sid] ?? []
    }

    public func isReviewLinePinned(
        source: ReviewPinModel.Source,
        path: String,
        lineSide: String,
        lineNumber: Int
    ) -> Bool {
        guard lineNumber >= 1, let sid = activeReviewPinSessionKey else { return false }
        let id = ReviewPinModel.makeId(source: source, rawPath: path, lineSide: lineSide, lineNumber: lineNumber)
        return reviewPinsBySession[sid]?.contains(where: { $0.id == id }) ?? false
    }

    @discardableResult
    public func toggleReviewPin(
        source: ReviewPinModel.Source,
        path: String,
        lineSide: String,
        lineNumber: Int,
        snippet: String
    ) -> ReviewPinToggleResult {
        guard lineNumber >= 1,
              let sid = activeReviewPinSessionKey else {
            return .invalid
        }
        let pin = ReviewPinModel(source: source, path: path, lineSide: lineSide, lineNumber: lineNumber, snippet: snippet)
        guard !pin.path.isEmpty else { return .invalid }
        var list = reviewPinsBySession[sid] ?? []
        if let existingIdx = list.firstIndex(where: { $0.id == pin.id }) {
            list.remove(at: existingIdx)
            if list.isEmpty {
                reviewPinsBySession.removeValue(forKey: sid)
            } else {
                reviewPinsBySession[sid] = list
            }
            return .unpinned
        }
        if list.count >= ReviewPinModel.maxPinsPerSession {
            return .capacityReached
        }
        list.append(pin)
        reviewPinsBySession[sid] = list
        return .pinned
    }

    public func clearCurrentReviewPins() {
        guard let sid = activeReviewPinSessionKey else { return }
        reviewPinsBySession.removeValue(forKey: sid)
    }

    public func dropInsertedReviewPins(count: Int) {
        guard count > 0, let sid = activeReviewPinSessionKey else { return }
        guard var list = reviewPinsBySession[sid], !list.isEmpty else { return }
        if count >= list.count {
            reviewPinsBySession.removeValue(forKey: sid)
        } else {
            list.removeFirst(count)
            reviewPinsBySession[sid] = list
        }
    }

    // Constellation (Multi-Agent Orchestration) state
    public var orchestrationSnapshot: OrchestrationSnapshotModel? = nil
    public var selectedOrchestrationNodeId: String? = nil
    public var selectedOrchestrationEventId: String? = nil
    public var orchestrationReplayStep: Int? = nil // nil = Live; 0..<events.count = scrubbing historical step
    public var orchestrationReplayPlaying: Bool = false
    public var orchestrationReplayAdvanceAt: Double = 0
    public var orchestrationScrollY: Double = 0
    public var orchestrationMaxScrollY: Double = 0
    public var orchestrationScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)

    // Lineage Sidebar collapsible subtrees & expandable Artifacts state
    public var collapsedSidebarRootIds: Set<String> = []
    public var sidebarArtifactsExpanded: Bool = false

    // Adaptive Flow Surface & Interactive Decision Card state (stable-ID cursor, never list index!)
    public var flowSnapshot: FlowSnapshotModel? = nil
    public var flowDisplayMode: FlowDisplayMode = .focus
    public var selectedFlowItemId: String? = nil
    public var selectedDecisionOptions: [String: String] = [:] // artifactId -> optionId
    public var withdrawnBannerItem: (id: String, title: String, shownAt: Double)? = nil
    public var pendingPeekOffer: (artifactId: String, title: String, kind: String)? = nil
    /// Strictly opt-in "Follow Living Proof" adaptive choreography toggle (OFF by default).
    public var followProofEnabled: Bool = false
    /// Deduplication key, priority rank, and arrival time for the most recently handled proof signal.
    public var lastFollowedProofKey: String? = nil
    public var lastFollowedProofPriority: Int = 0
    public var lastFollowedProofTime: Double = -100
    /// Compact Apple Liquid Glass quick-actions popover anchored beside the Companion Orb.
    public var showOrbQuickMenu: Bool = false {
        didSet {
            if oldValue != showOrbQuickMenu {
                bumpModalInstanceEpoch()
            }
        }
    }
    public var flowShowSnoozed: Bool = false
    public var flowCatchUpExpanded: Bool = false
    /// Digest signature dismissed by the user for the ephemeral 1-line away-recap Brief whisper atop `Now`.
    public var dismissedBriefSignature: String? = nil
    /// Explicit inline triage drill-in inside `Now` for a `FlowItemModel` (approval/plan/question/decision/goal).
    public var activeNowTriageFlowItemId: String? = nil
    /// Single collapsed monochrome footer at the bottom of `Now` (`N running quietly ▸`).
    public var nowRunningExpanded: Bool = false
    public var flowSelectedProjectFilter: String? = nil
    public var blindAuditLaunchingSessionIds: Set<String> = []
    public var councilLaunchingSessionIds: Set<String> = []

    // Canonical Work Surface & Proof-First Work Detail state (stable `workId` cursor, never session IDs!)
    public static let maxQuickCaptureUTF16Length: Int = 160
    public var workGroupingMode: WorkGroupingMode = .status
    public var workShowDone: Bool = false
    /// Selected repo filter in `Milestones` (`nil` = All repos; rendered ONLY when > 1 distinct repo has active items).
    public var workSelectedRepoFilter: String? = nil
    /// Cached `/api/work?includeDone=1` items used strictly to supplement done items when `workShowDone` / `Completed · N ▸` is expanded (never freezes live Flow items!).
    public var workItemsWithDone: [FlowWorkItemModel]? = nil
    /// Invisible Entropy Control: actively running background work collapses into a calm band by default.
    public var collapseRunningWork: Bool = true
    /// Quiet bottom band for unlinked active sessions (collapsed by default).
    public var workUnlinkedSessionsExpanded: Bool = false
    /// Per-project collapse state in Project altitude grouping (keyed by canonical `projectKey`, reset on host switch).
    public var collapsedWorkProjectNames: Set<String> = []
    /// Per-project running sub-band expansion overrides in Project grouping (`projectKey -> expanded`, reset on host switch).
    public var projectRunningExpandedOverrides: [String: Bool] = [:]
    /// Per-milestone collapse state for active milestones in `Milestones` (expanded by default; reset on host switch).
    public var collapsedActiveMilestoneIds: Set<String> = []
    /// Per-parent expanded state for auto-collapsed completed/upcoming milestones (reset on host switch).
    public var expandedCompletedMilestoneIds: Set<String> = []
    /// Selected stable `workId` in `WorkSurfaceView` (navigated by J/K/↑/↓, peeked by Space, opened by Return).
    public var selectedWorkId: String? = nil
    /// Non-nil when full-canvas Proof-First `WorkDetailView` is open for a specific `workId`.
    public var activeWorkDetailId: String? = nil
    /// Navigation back-stack when drilling into blocking dependencies or sub-items inside `WorkDetailView` (reset on host switch or returning to list).
    public var workDetailBackStack: [String] = []
    /// Saved list scroll offset restored cleanly when returning from `WorkDetailView` (`Esc` or `← Work`).
    public var workDetailSavedScrollY: Double = 0
    /// Saved Work list selection & scroll offset captured when entering Space Proof Peek and restored on `Esc`.
    public var flowPeekSavedWorkId: String? = nil
    public var flowPeekSavedScrollY: Double? = nil
    /// Rendered Work row content-space Y spans (`workId -> (minY, maxY)`) and visible viewport height for J/K auto-reveal scrolling.
    public var workRowFramesById: [String: (minY: Float, maxY: Float)] = [:]
    /// Rendered Quick Capture content-space Y span (`minY`, `maxY`) inside `WorkSurfaceView` for accurate keyboard reveal scrolling.
    public var workQuickCaptureFrameY: (minY: Float, maxY: Float)? = nil
    public var workViewportHeightPt: Float = 0
    /// Execution History section inside `WorkDetailView` (collapsed by default).
    public var workDetailExecutionExpanded: Bool = false
    /// Guarded fast-forward worktree landing state inside `WorkDetailView`.
    public var workDetailFinishPreviewWorkId: String? = nil
    public var workDetailFinishPreviewSessionId: String? = nil
    public var workDetailFinishPreview: FinishPreviewModel? = nil
    public var workDetailFinishConfirmOpen: Bool = false
    public var workDetailFinishLoading: Bool = false
    public var workDetailLandingInFlight: Bool = false
    /// Monotonic generation counter invalidating stale `GET /finish/preview` callbacks across cancel/reopen/close/host switch.
    public var workLandPreviewRequestGen: UInt64 = 0
    /// In-flight mutation guard keyed by `workId` or unlinked `sessionId`.
    public var workActionInFlightIds: Set<String> = []
    /// Post-settle double-click reversal guard (`workId -> elapsedTime deadline`).
    public var workActionCooldownUntilById: [String: Double] = [:]
    /// Per-item scoped error messages (`workId` or unlinked `sessionId` -> error message) so errors never leak across items.
    public var workErrorsById: [String: String] = [:]

    /// 0ms optimistic display overlay for in-flight Work mutations (`Mark Done` / `Reopen`, `Snooze` / `Unsnooze`, `Archive`).
    /// Strictly separated from server snapshot truth so SSE updates reconcile cleanly and NEVER corrupt real `revision`s!
    public struct OptimisticWorkOverride: Equatable, Sendable {
        public var status: String?
        public var derivedState: String?
        /// Epoch ms when optimistically snoozed, `0` when optimistically unsnoozed, or `nil` when unchanged.
        public var snoozeUntilMs: Double?
        public var archived: Bool
        public var baseRevision: Int
        public var seq: UInt64

        public init(
            status: String? = nil,
            derivedState: String? = nil,
            snoozeUntilMs: Double? = nil,
            archived: Bool = false,
            baseRevision: Int,
            seq: UInt64
        ) {
            self.status = status
            self.derivedState = derivedState
            self.snoozeUntilMs = snoozeUntilMs
            self.archived = archived
            self.baseRevision = baseRevision
            self.seq = seq
        }
    }

    /// Quiet floating Undo toast state for reversible Work mutations (~5s auto-dismiss, `⌘Z` when not editing text).
    public struct WorkUndoToast: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case status(previousStatus: String, previousDerivedState: String, appliedStatus: String)
            case snooze(previousSnoozedUntil: Double?, appliedDurationMs: Int?)
            case archive(previousSnoozedUntil: Double?)
        }

        public let id: UInt64
        public let workId: String
        public let title: String
        public let label: String
        public let kind: Kind
        public let baseRevision: Int
        public var settledRevision: Int?
        public var settledSnoozeVersion: Int?
        public var forwardInFlight: Bool
        public var expiresAt: Double

        public init(
            id: UInt64,
            workId: String,
            title: String,
            label: String,
            kind: Kind,
            baseRevision: Int,
            settledRevision: Int? = nil,
            settledSnoozeVersion: Int? = nil,
            forwardInFlight: Bool = false,
            expiresAt: Double
        ) {
            self.id = id
            self.workId = workId
            self.title = title
            self.label = label
            self.kind = kind
            self.baseRevision = baseRevision
            self.settledRevision = settledRevision
            self.settledSnoozeVersion = settledSnoozeVersion
            self.forwardInFlight = forwardInFlight
            self.expiresAt = expiresAt
        }
    }

    public var optimisticWorkOverridesById: [String: OptimisticWorkOverride] = [:]
    public var optimisticWorkOverrideSeq: UInt64 = 0
    public var activeWorkUndoToast: WorkUndoToast? = nil
    public var workUndoToastSeq: UInt64 = 0
    public var workUndoToastSpring = Spring1D.apple(response: 0.28, dampingFraction: 0.90, initial: 0.0)
    /// Pending undo requests queued when the user hits Undo before the forward mutation HTTP response settles.
    public var pendingWorkUndosByToastId: [UInt64: WorkUndoToast] = [:]

    public var activeWorkUndoToastIfVisible: WorkUndoToast? {
        guard let toast = activeWorkUndoToast else { return nil }
        return elapsedTime < toast.expiresAt ? toast : nil
    }
    /// On-demand Quick Capture inline editor (hidden by default; opened via `+` or pressing `C`).
    public var workQuickCaptureOpen: Bool = false
    public var workQuickCaptureKind: WorkQuickCaptureKind = .task
    public var workQuickCaptureEditor = TextEditorState()
    public var workQuickCaptureFocused: Bool = false
    public var workQuickCaptureStartGoal: Bool = false
    public var workQuickCaptureCreateWorktree: Bool = false
    /// Explicitly chosen target repository path (`cwd` / `projectKey`) for Quick Capture (defaults to active session's repo when nil).
    public var workQuickCaptureRepoPath: String? = nil
    public var workQuickCaptureSubmitting: Bool = false
    /// Stable per-draft idempotency key (`operationId`) reused on network retry until draft succeeds or changes.
    public var pendingQuickCaptureOperationId: String? = nil
    public var pendingQuickCaptureSignature: String? = nil
    /// Inline Quick Capture validation/submission error (scoped strictly to the capture bar).
    public var workQuickCaptureError: String? = nil
    public var workQuickCaptureText: String {
        get { workQuickCaptureEditor.text }
        set {
            let clean = TextEditorState.sanitizeSingleLine(newValue, stripNewlines: true)
            if clean != workQuickCaptureEditor.text {
                workQuickCaptureEditor.setText(clean, selectEnd: true, recordUndo: false)
                invalidateQuickCaptureOperation()
            }
        }
    }

    public var workQuickCaptureExceedsUTF16Limit: Bool {
        workQuickCaptureText.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count > Self.maxQuickCaptureUTF16Length
    }

    public func invalidateQuickCaptureOperation() {
        pendingQuickCaptureOperationId = nil
        pendingQuickCaptureSignature = nil
        workQuickCaptureError = nil
    }

    /// Resets all Work Ledger UI, draft, mutation, and preview state cleanly on host switch (zero cross-host leakage).
    public func resetWorkStateForHostSwitch() {
        workItemsWithDone = nil
        workShowDone = false
        workSelectedRepoFilter = nil
        dismissedBriefSignature = nil
        activeNowTriageFlowItemId = nil
        nowRunningExpanded = false
        collapseRunningWork = true
        workUnlinkedSessionsExpanded = false
        collapsedWorkProjectNames.removeAll()
        projectRunningExpandedOverrides.removeAll()
        collapsedActiveMilestoneIds.removeAll()
        expandedCompletedMilestoneIds.removeAll()
        selectedWorkId = nil
        activeWorkDetailId = nil
        workDetailBackStack.removeAll()
        workDetailSavedScrollY = 0
        flowPeekSavedWorkId = nil
        flowPeekSavedScrollY = nil
        workRowFramesById.removeAll()
        workDetailExecutionExpanded = false
        workLandPreviewRequestGen &+= 1
        workDetailFinishPreviewWorkId = nil
        workDetailFinishPreviewSessionId = nil
        workDetailFinishPreview = nil
        workQuickCaptureFrameY = nil
        workDetailFinishConfirmOpen = false
        workDetailFinishLoading = false
        workDetailLandingInFlight = false
        workActionInFlightIds.removeAll()
        workActionCooldownUntilById.removeAll()
        workErrorsById.removeAll()
        optimisticWorkOverridesById.removeAll()
        activeWorkUndoToast = nil
        pendingWorkUndosByToastId.removeAll()
        workUndoToastSpring.snap(to: 0.0)
        workQuickCaptureOpen = false
        workQuickCaptureKind = .task
        workQuickCaptureEditor.reset(text: "")
        workQuickCaptureFocused = false
        workQuickCaptureStartGoal = false
        workQuickCaptureCreateWorktree = false
        workQuickCaptureRepoPath = nil
        workQuickCaptureSubmitting = false
        newSessionSheet.folders = []
        newSessionSheet.selectedFolderIndex = 0
        newSessionSheet.folderHighlightIndex = 0
        pendingQuickCaptureOperationId = nil
        pendingQuickCaptureSignature = nil
        workQuickCaptureError = nil
        resetRoutinesStateForHostSwitch()
        resetInlineMentionsStateForHostSwitch()
        sessionChangesSource = .workingTree
        sessionChangesLoadedSource = nil
        sessionChangesRequestGen &+= 1
    }

    // Native Two-Step Digest-Bound Forward Review Confirmation Bar & Fix Selected Checklist state
    public var reviewForwardOpen: Bool = false
    public var reviewForwardOpenedAt: Double = -10.0
    public var reviewForwardLoading: Bool = false
    public var reviewForwardSending: Bool = false
    public var reviewForwardInfoStale: Bool = false
    public var reviewForwardInfo: ReviewForwardInfoModel? = nil
    public var reviewForwardError: String? = nil
    public var reviewForwardSentDigestBySession: [String: String] = [:]
    /// Stable per-operation clientId map so retries after lost responses honor server idempotency.
    public var reviewForwardClientIdByOpKey: [String: String] = [:]
    public var reviewForwardSelectedFindingIds: Set<String> = []
    public var reviewForwardExpandedFindingIds: Set<String> = []
    public var reviewForwardShowDismissed: Bool = false
    public var reviewForwardAllowStale: Bool = false
    public var reviewForwardUpdatingFindingId: String? = nil
    public var reviewForwardInitializedSelectionForSession: String? = nil
    public var reviewForwardSentSelectedSummary: (sentCount: Int, omittedCount: Int)? = nil
    public var reviewForwardScrollY: Float = 0
    public var reviewForwardMaxScrollY: Float = 0
    public var reviewForwardChecklistRect: CGRect = .zero
    /// Monotonic sequence bumped on every `review-info` fetch start AND every finding state / fix-selected mutation,
    /// ensuring an overlapping `review-info` response can never resurrect a finding dismissed mid-flight.
    public var reviewInfoFetchSeq: UInt64 = 0
    /// Sequence of the currently active in-flight `review-info` fetch (if any), so invalidated fetches
    /// always clear `reviewForwardLoading` cleanly instead of leaving Refresh / Fix Selected stuck disabled.
    public var activeReviewInfoFetchSeq: UInt64? = nil

    @discardableResult
    public func bumpReviewInfoFetchSeq(invalidatingLoading: Bool = false) -> UInt64 {
        reviewInfoFetchSeq &+= 1
        if invalidatingLoading {
            activeReviewInfoFetchSeq = nil
            reviewForwardLoading = false
        }
        return reviewInfoFetchSeq
    }

    /// Marks the start of an active `review-info` fetch and returns its assigned sequence.
    @discardableResult
    public func beginActiveReviewInfoFetch() -> UInt64 {
        let seq = bumpReviewInfoFetchSeq(invalidatingLoading: false)
        activeReviewInfoFetchSeq = seq
        reviewForwardLoading = true
        return seq
    }

    /// Clears `reviewForwardLoading` if `seq` is still the active fetch (never clearing a newer fetch).
    public func finishActiveReviewInfoFetch(seq: UInt64) {
        if activeReviewInfoFetchSeq == seq {
            activeReviewInfoFetchSeq = nil
            reviewForwardLoading = false
        }
    }

    /// Routes scroll-wheel or touch pan deltas inside the rendered review-findings checklist viewport
    /// to `reviewForwardScrollY`, returning `true` when consumed so background chat does not scroll.
    @discardableResult
    public func scrollReviewForwardChecklist(deltaY: Float, at pt: CGPoint) -> Bool {
        guard reviewForwardOpen,
              reviewForwardMaxScrollY > 0.5,
              !reviewForwardChecklistRect.isEmpty,
              reviewForwardChecklistRect.contains(pt) else {
            return false
        }
        let next = max(0, min(reviewForwardMaxScrollY, reviewForwardScrollY + deltaY))
        if abs(next - reviewForwardScrollY) > 0.01 {
            reviewForwardScrollY = next
            markDirty()
        }
        return true
    }

    /// Merges newly created or refreshed profiles for `backend` (`"claude"` | `"codex"`) into
    /// `startOptions.profiles` without disturbing the other backend's profiles, syncing `newSessionSheet` if open.
    public func mergeProfiles(_ incoming: [ProfileOptionModel], forBackend backend: String) {
        let normBackend = backend.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ProfileOptionModel.backendSupportsNamedProfiles(normBackend), !incoming.isEmpty else { return }
        var preserved = startOptions.profiles.filter { $0.normalizedBackend != normBackend }
        var seen: Set<String> = Set(preserved.map(\.id))
        for p in incoming {
            let normalized = ProfileOptionModel(
                name: p.name,
                backend: p.normalizedBackend == normBackend ? normBackend : p.normalizedBackend,
                ready: p.ready,
                reason: p.reason,
                login: p.login
            )
            if !seen.contains(normalized.id) {
                seen.insert(normalized.id)
                preserved.append(normalized)
            }
        }
        startOptions = StartOptionsModel(
            folders: startOptions.folders,
            backends: startOptions.backends,
            profiles: preserved
        )
        if newSessionSheet.isOpen {
            newSessionSheet.syncHostReadiness(backends: startOptions.backends, profiles: preserved)
        }
        markDirty()
    }

    /// Applies an authoritative `ReviewForwardInfoModel` snapshot, automatically reconciling revision-bound
    /// stale consent (`reviewForwardAllowStale` resets to `false` on any change to `stale` / `currentDiffDigest` / `currentHeadOid`)
    /// and syncing default finding selections for the session.
    /// When `expectedSeq` is supplied, stale overlapping responses whose sequence no longer matches `reviewInfoFetchSeq`
    /// are discarded cleanly so a dismissed or fixed finding is never resurrected.
    @discardableResult
    public func applyReviewForwardInfo(_ nextInfo: ReviewForwardInfoModel, ifMatchingSeq expectedSeq: UInt64? = nil) -> Bool {
        if let expectedSeq {
            defer { finishActiveReviewInfoFetch(seq: expectedSeq) }
            if expectedSeq != reviewInfoFetchSeq {
                return false
            }
        }
        let prevInfo = reviewForwardInfo
        reviewForwardAllowStale = ReviewForwardInfoModel.reconcileStaleConsent(
            prev: prevInfo,
            next: nextInfo,
            prevAllowStale: reviewForwardAllowStale
        )
        reviewForwardInfo = nextInfo
        reviewForwardInfoStale = false
        reviewForwardLoading = false
        activeReviewInfoFetchSeq = nil

        let findings = nextInfo.findings
        if findings.isEmpty {
            reviewForwardSelectedFindingIds.removeAll()
        } else if reviewForwardInitializedSelectionForSession != nextInfo.sessionId {
            reviewForwardInitializedSelectionForSession = nextInfo.sessionId
            reviewForwardSelectedFindingIds = Set(findings.filter { $0.state == "open" }.map(\.id))
        } else {
            let validIds = Set(findings.filter { $0.state != "dismissed" }.map(\.id))
            reviewForwardSelectedFindingIds = reviewForwardSelectedFindingIds.intersection(validIds)
        }
        return true
    }

    public func resetReviewForwardPanelState() {
        reviewForwardOpen = false
        reviewForwardOpenedAt = -10.0
        reviewForwardLoading = false
        reviewForwardSending = false
        reviewForwardInfoStale = false
        reviewForwardInfo = nil
        reviewForwardError = nil
        reviewForwardSelectedFindingIds.removeAll()
        reviewForwardExpandedFindingIds.removeAll()
        reviewForwardShowDismissed = false
        reviewForwardAllowStale = false
        reviewForwardUpdatingFindingId = nil
        reviewForwardInitializedSelectionForSession = nil
        reviewForwardSentSelectedSummary = nil
        reviewForwardScrollY = 0
        reviewForwardMaxScrollY = 0
        reviewForwardChecklistRect = .zero
        activeReviewInfoFetchSeq = nil
    }
    public var flowScrollY: Double = 0
    public var flowMaxScrollY: Double = 0
    public var flowScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)
    public var flowScrollActivityTime: Double = -10
    public var routinesScrollY: Double = 0
    public var routinesMaxScrollY: Double = 0
    public var routinesScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)
    public var routinesScrollActivityTime: Double = -10

    // Canonical Routines Surface state (`Tasks · Routines`)
    public var routines: [RoutineRecordModel] = [] {
        didSet {
            pruneRoutineControlSprings()
        }
    }
    public var routineRecentRunsById: [String: [RoutineRunRecordModel]] = [:]
    public var routinesLoaded: Bool = false
    public var routinesLoading: Bool = false
    public var routinesSupported: Bool = true
    public var routinesError: String? = nil
    public var expandedRoutineId: String? = nil
    public var selectedRoutineId: String? = nil
    public var routineRowFramesById: [String: (minY: Float, maxY: Float)] = [:]
    public var routinesViewportHeightPt: Float = 0
    public var routineActionInFlightIds: Set<String> = []
    public var routineErrorsById: [String: String] = [:]
    public var optimisticRoutineOverridesById: [String: OptimisticRoutineOverride] = [:]
    public var routineMutationSeq: UInt64 = 0
    public var lastRoutineMutationSeqById: [String: UInt64] = [:]
    public var lastAppliedRoutinesFetchGen: UInt64 = 0
    public var routineComposer = RoutineComposerState()

    public func resetRoutinesStateForHostSwitch() {
        routines = []
        routineRecentRunsById.removeAll()
        routinesLoaded = false
        routinesLoading = false
        routinesSupported = true
        routinesError = nil
        expandedRoutineId = nil
        selectedRoutineId = nil
        routineRowFramesById.removeAll()
        routinesViewportHeightPt = 0
        routineActionInFlightIds.removeAll()
        routineErrorsById.removeAll()
        optimisticRoutineOverridesById.removeAll()
        routineMutationSeq = 0
        lastRoutineMutationSeqById.removeAll()
        lastAppliedRoutinesFetchGen = 0
        routinesScrollY = 0
        routinesMaxScrollY = 0
        routinesScrollSpring.snap(to: 0)
        routineComposer.reset()
        pruneRoutineControlSprings()
        controlSprings.remove(id: "routine-composer-skip-quota")
    }

    // MARK: - Canonical Inline @Mentions State (100% AppKit-Free)

    public var inlineMentions: [InlineMentionRecordModel] = []
    public var inlineMentionsSessionId: String? = nil
    public var inlineMentionsSupported: Bool = true
    public var inlineMentionsLoading: Bool = false
    public var inlineMentionDismissedIds: Set<String> = []
    public var inlineMentionActionInFlightIds: Set<String> = []
    public var inlineMentionErrorsById: [String: String] = [:]
    public var inlineMentionNeedsResumeIds: Set<String> = []
    public var inlineMentionOptimisticByClientId: [String: [InlineMentionRecordModel]] = [:]
    public var pendingDismissMentionTargets: Set<PendingDismissMentionTargetKey> = []
    public var failedMentionDraftsBySession: [String: [FailedInlineMentionDraft]] = [:]
    public var restoredMentionClientId: RestoredMentionClientId? = nil
    /// System uptime timestamp of the most recent mention autocomplete selection; enforces a 350ms
    /// approval-button cooldown so double-clicking a candidate row can NEVER accidentally fire Allow/Deny underneath.
    public var lastMentionPopupSelectionUptime: TimeInterval = 0
    public var lastAppliedMentionsFetchGen: UInt64 = 0
    public var mentionPopupDismissedForQuery: String? = nil
    public var mentionPopupSelectedIndex: Int = 0
    public var mentionPopupScrollY: Float = 0
    public var mentionPopupMaxScrollY: Float = 0
    public var mentionPopupRectPt: CGRect = .zero
    public var mentionBypassActive: Bool = false
    /// Optional VoiceOver / accessibility announcement hook wired by the platform bridge.
    public var onVoiceOverAnnouncement: ((String) -> Void)? = nil
    /// Platform touch-interaction flag (`true` on iOS in BOTH portrait and landscape so touch targets stay >= 44pt!).
    #if os(iOS)
    public var isTouchInteraction: Bool = true
    #else
    public var isTouchInteraction: Bool = false
    #endif

    /// True whenever touch-sized (`>= 44pt`) controls must be rendered (iOS portrait & landscape + compact phone layout).
    public var usesTouchTargets: Bool {
        isTouchInteraction || !supportsLocalDesktopPreviews || isCompactPhoneLayout
    }

    public func resetInlineMentionsForSessionSwitch(nextSessionId: String?) {
        if inlineMentionsSessionId != nextSessionId {
            inlineMentions = []
            inlineMentionsSessionId = nextSessionId
            inlineMentionsLoading = false
            inlineMentionDismissedIds.removeAll()
            inlineMentionActionInFlightIds.removeAll()
            inlineMentionErrorsById.removeAll()
            inlineMentionNeedsResumeIds.removeAll()
            inlineMentionOptimisticByClientId.removeAll()
            // NOTE (P2 #7): Keep `pendingDismissMentionTargets` intact across session switches — it is keyed by `(sessionId, clientId, handle)`.
            lastAppliedMentionsFetchGen = 0
        }
        mentionPopupDismissedForQuery = nil
        mentionPopupSelectedIndex = 0
        mentionPopupScrollY = 0
        mentionPopupMaxScrollY = 0
        mentionPopupRectPt = .zero
        mentionBypassActive = false
    }

    public func resetInlineMentionsStateForHostSwitch() {
        inlineMentions = []
        inlineMentionsSessionId = nil
        inlineMentionsSupported = true
        inlineMentionsLoading = false
        inlineMentionDismissedIds.removeAll()
        inlineMentionActionInFlightIds.removeAll()
        inlineMentionErrorsById.removeAll()
        inlineMentionNeedsResumeIds.removeAll()
        inlineMentionOptimisticByClientId.removeAll()
        pendingDismissMentionTargets.removeAll()
        failedMentionDraftsBySession.removeAll()
        restoredMentionClientId = nil
        lastMentionPopupSelectionUptime = 0
        lastAppliedMentionsFetchGen = 0
        mentionPopupDismissedForQuery = nil
        mentionPopupSelectedIndex = 0
        mentionPopupScrollY = 0
        mentionPopupMaxScrollY = 0
        mentionPopupRectPt = .zero
        mentionBypassActive = false
    }

    /// Strict exact lookup for `activeSessionId` in `sessions` (NEVER falls back to `sessions.first`).
    public var exactActiveSession: SessionItem? {
        guard let sid = activeSessionId, !sid.isEmpty else { return nil }
        return sessions.first(where: { $0.id == sid })
    }

    /// True ONLY when the exact active session record is present, live (non-offline), and NOT a read-only `reviewOf` child.
    /// Fails closed (`false`) whenever the exact session metadata is missing or archived.
    public var exactActiveSessionEligibleForMentions: Bool {
        guard let sess = exactActiveSession else { return false }
        guard !sess.id.hasPrefix("offline-") else { return false }
        if let rev = sess.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines), !rev.isEmpty {
            return false
        }
        if sess.status.lowercased() == "archived" {
            return false
        }
        return true
    }

    /// True when the active session is eligible for inline cross-model `@mentions` AND host supports them.
    public var activeSessionSupportsInlineMentions: Bool {
        inlineMentionsSupported && exactActiveSessionEligibleForMentions
    }

    /// Composer text strictly preceding the current caret head (UTF-16 safe).
    public var composerTextBeforeCaret: String {
        let caret = max(0, min(composerEditor.utf16Length, composerEditor.caretUTF16))
        guard caret > 0 else { return "" }
        let idx = composerEditor.stringIndex(forUTF16: caret)
        return String(composerEditor.text[..<idx])
    }

    /// Active `@` mention autocomplete match right before the caret, or `nil` when suppressed/dismissed/ineligible.
    public var activeMentionAutocomplete: MentionAutocompleteMatch? {
        guard activeSessionSupportsInlineMentions else { return nil }
        guard !voiceModeActive, !desktopPilotActive else { return nil }
        guard !composerEditor.hasMarkedText else { return nil }
        let prefix = composerTextBeforeCaret
        guard let match = InlineMentionHelper.matchMentionAutocomplete(textBeforeCaret: prefix) else {
            return nil
        }
        if mentionPopupDismissedForQuery == match.fullPrefixBeforeCaret {
            return nil
        }
        return match
    }

    /// Base gating predicate: composer focused, matching `@` query active, no blocking modal/menu open.
    public var isMentionPopupVisible: Bool {
        guard focusTarget == .composer else { return false }
        guard !showOrbQuickMenu,
              !newSessionSheet.isOpen,
              !pairHostSheet.isOpen,
              !goalLauncherSheet.isOpen,
              !voiceModeActive,
              !desktopPilotActive,
              !blocksComposerForWorkQuickCapture,
              !blocksComposerForRoutines else {
            return false
        }
        return activeMentionAutocomplete != nil
    }

    /// True during the 350ms post-autocomplete-selection safety cooldown so a double-click on a candidate
    /// row that closes the popup can NEVER accidentally activate an approval Allow/Deny button revealed beneath it.
    public func isApprovalTapGuardedByRecentMentionSelection(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard lastMentionPopupSelectionUptime > 0 else { return false }
        let elapsed = now - lastMentionPopupSelectionUptime
        return elapsed >= 0 && elapsed < 0.35
    }

    /// Exact shared mention overlay opacity curve used by BOTH `SceneBuilder`/`SkyOverlayView`
    /// AND `isMentionPopupEffectivelyVisible` (`> 0.5`) so rendering and keyboard interception
    /// can NEVER disagree during `osPlane` summon or Voice Mode animations.
    public func effectiveMentionOverlayAlpha() -> Float {
        let summonRaw = (presentationMode == .osPlane) ? Float(clamp01(spaceSummonSpring.position)) : 1.0
        let wsAlpha = (presentationMode == .osPlane) ? smoothstep(0.12, 0.94, summonRaw) : 1.0
        let rawVoiceT = Float(clamp01(voiceModeSpring.position))
        let voiceT = (presentationMode == .osPlane) ? (rawVoiceT * smoothstep(0.06, 0.94, summonRaw)) : rawVoiceT
        let voiceReveal = 1.0 - smoothstep(0.0, 0.72, voiceT)
        return wsAlpha * voiceReveal
    }

    /// Canonical shared visibility predicate used by BOTH the renderer (`SceneBuilder`/`SkyOverlayView`)
    /// AND `KeyEventRouter` so keyboard keys are NEVER intercepted before the popup is visually rendered.
    public var isMentionPopupEffectivelyVisible: Bool {
        guard isMentionPopupVisible else { return false }
        guard effectiveMentionOverlayAlpha() > 0.5 else { return false }
        if isCompactPhoneLayout && (compactDrawerOpen || compactDrawerSpring.position > 0.25) {
            return false
        }
        if companionSlots.count == 1 && companionSlots.first == .settings {
            return false
        }
        return true
    }

    /// True ONLY when the active session is definitively known to be a read-only `reviewOf` child session.
    /// When `activeSessionId == nil`, metadata is missing, archived, or offline, this returns `false` so
    /// explicit leading `@Model <question>` drafts are NEVER silently rerouted to `sendMessage()`.
    public var isExactActiveSessionKnownReviewChild: Bool {
        guard let sess = exactActiveSession,
              let rev = sess.reviewOf?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rev.isEmpty else {
            return false
        }
        return true
    }

    /// Parsed leading `@Handle <question>` from the current composer draft whenever the active session
    /// is NOT a known `reviewOf` child (still parses when `activeSessionId == nil`, metadata is loading,
    /// attachments are pending, or host lacks support so the whisper strip & submit path block cleanly
    /// with an explicit bypass option rather than silently rerouting to the parent session!).
    public var activeLeadingMentionParse: ParsedLeadingMentions? {
        guard !isExactActiveSessionKnownReviewChild else { return nil }
        guard !voiceModeActive, !desktopPilotActive else { return nil }
        return InlineMentionHelper.parseLeadingMentions(composerEditor.text)
    }

    /// Active session's head failed mention draft recovery banner (FIFO queue per session — never clobbered or silently dropped).
    public var activeFailedMentionDraft: FailedInlineMentionDraft? {
        guard let sid = activeSessionId, !sid.isEmpty else { return nil }
        return failedMentionDraftsBySession[sid]?.first
    }

    public func enqueueFailedMentionDraft(_ draft: FailedInlineMentionDraft) {
        var queue = failedMentionDraftsBySession[draft.sessionId] ?? []
        if let existingIdx = queue.firstIndex(where: { $0.clientId == draft.clientId }) {
            queue[existingIdx] = draft
        } else {
            queue.append(draft)
        }
        failedMentionDraftsBySession[draft.sessionId] = queue
    }

    @discardableResult
    public func popFirstFailedMentionDraft(for sessionId: String) -> FailedInlineMentionDraft? {
        guard var queue = failedMentionDraftsBySession[sessionId], !queue.isEmpty else { return nil }
        let first = queue.removeFirst()
        if queue.isEmpty {
            failedMentionDraftsBySession.removeValue(forKey: sessionId)
        } else {
            failedMentionDraftsBySession[sessionId] = queue
        }
        return first
    }

    public func removeFailedMentionDraft(sessionId: String, clientId: String) {
        guard var queue = failedMentionDraftsBySession[sessionId] else { return }
        queue.removeAll { $0.clientId == clientId }
        if queue.isEmpty {
            failedMentionDraftsBySession.removeValue(forKey: sessionId)
        } else {
            failedMentionDraftsBySession[sessionId] = queue
        }
    }

    /// Non-dismissed inline mentions for the active session (combining server records with any
    /// in-flight optimistic placeholders, sorted chronologically by `createdAt`).
    public var visibleInlineMentions: [InlineMentionRecordModel] {
        guard let activeSid = activeSessionId, !activeSid.isEmpty else { return [] }
        var combined: [InlineMentionRecordModel] = []
        var seenIds = Set<String>()
        for m in inlineMentions {
            guard !m.isDismissed, !inlineMentionDismissedIds.contains(m.id) else { continue }
            if !m.parentSessionId.isEmpty && m.parentSessionId != activeSid { continue }
            seenIds.insert(m.id)
            combined.append(m)
        }
        for (cid, list) in inlineMentionOptimisticByClientId {
            for m in list {
                let targetKey = PendingDismissMentionTargetKey(
                    sessionId: activeSid,
                    clientId: cid,
                    handle: m.handle
                )
                guard !pendingDismissMentionTargets.contains(targetKey) else { continue }
                guard !m.isDismissed, !inlineMentionDismissedIds.contains(m.id) else { continue }
                if !m.parentSessionId.isEmpty && m.parentSessionId != activeSid { continue }
                if !seenIds.contains(m.id) {
                    seenIds.insert(m.id)
                    combined.append(m)
                }
            }
        }
        combined.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
        return combined
    }

    /// Reconciles a fresh server fetch for `sessionId`, protecting against:
    /// - stale/out-of-order fetch generations
    /// - resurrecting optimistically dismissed mentions
    /// - losing in-flight dismiss rollback records
    /// - regressing terminal (`completed`/`failed`/`dismissed`) or `forwarded` mentions back to `running` / unforwarded.
    @discardableResult
    public func applyFetchedInlineMentions(
        _ fetched: [InlineMentionRecordModel],
        sessionId: String,
        fetchGen: UInt64
    ) -> Bool {
        guard activeSessionId == sessionId else { return false }
        guard fetchGen >= lastAppliedMentionsFetchGen else { return false }
        lastAppliedMentionsFetchGen = fetchGen
        inlineMentionsSessionId = sessionId
        inlineMentionsLoading = false

        let existingById = Dictionary(uniqueKeysWithValues: inlineMentions.map { ($0.id, $0) })
        var merged: [InlineMentionRecordModel] = []
        merged.reserveCapacity(fetched.count + 2)
        var includedIds = Set<String>()

        for incoming in fetched {
            if incoming.isDismissed {
                continue
            }
            if inlineMentionDismissedIds.contains(incoming.id) {
                // Keep authoritative record intact while dismiss is in flight so rollback restores it cleanly.
                if inlineMentionActionInFlightIds.contains(incoming.id) {
                    let reconciled = existingById[incoming.id].map { Self.reconcileInlineMention(existing: $0, incoming: incoming) } ?? incoming
                    merged.append(reconciled)
                    includedIds.insert(reconciled.id)
                }
                continue
            }
            if let existing = existingById[incoming.id] {
                let reconciled = Self.reconcileInlineMention(existing: existing, incoming: incoming)
                notifyMentionStateTransition(previous: existing, updated: reconciled)
                merged.append(reconciled)
                includedIds.insert(reconciled.id)
            } else {
                merged.append(incoming)
                includedIds.insert(incoming.id)
            }
        }

        // Preserve any local record whose dismiss is currently in-flight even if omitted, so failed dismiss rollback never loses it.
        for existing in inlineMentions where !includedIds.contains(existing.id) {
            if inlineMentionActionInFlightIds.contains(existing.id) && inlineMentionDismissedIds.contains(existing.id) {
                merged.append(existing)
                includedIds.insert(existing.id)
            }
        }

        merged.sort { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
        inlineMentions = merged
        markDirty()
        return true
    }

    /// Upserts a single inline mention from a create/forward/dismiss response without regressing terminal states
    /// or resurrecting locally dismissed records.
    public func upsertInlineMentionIfFresh(_ incoming: InlineMentionRecordModel) {
        if inlineMentionDismissedIds.contains(incoming.id) || incoming.isDismissed {
            if !inlineMentionActionInFlightIds.contains(incoming.id) {
                inlineMentions.removeAll { $0.id == incoming.id }
            }
            markDirty()
            return
        }
        if let activeSid = activeSessionId, !incoming.parentSessionId.isEmpty, incoming.parentSessionId != activeSid {
            return
        }
        if let idx = inlineMentions.firstIndex(where: { $0.id == incoming.id }) {
            let prev = inlineMentions[idx]
            let reconciled = Self.reconcileInlineMention(existing: prev, incoming: incoming)
            notifyMentionStateTransition(previous: prev, updated: reconciled)
            inlineMentions[idx] = reconciled
        } else {
            inlineMentions.append(incoming)
            inlineMentions.sort { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id < rhs.id
            }
        }
        markDirty()
    }

    private func notifyMentionStateTransition(previous: InlineMentionRecordModel, updated: InlineMentionRecordModel) {
        guard previous.isRunning && !updated.isRunning else { return }
        if updated.isCompleted {
            onVoiceOverAnnouncement?("\(updated.headerTitle) finished replying")
        } else if updated.isFailed {
            let detail = updated.error ?? "request failed"
            onVoiceOverAnnouncement?("\(updated.headerTitle) failed: \(detail)")
        }
    }

    private static func reconcileInlineMention(
        existing: InlineMentionRecordModel,
        incoming: InlineMentionRecordModel
    ) -> InlineMentionRecordModel {
        // Never regress a terminal mention back to `running`.
        if existing.isSettled && incoming.isRunning {
            return existing
        }
        // Never overwrite with strictly older `updatedAt`.
        if existing.updatedAt > incoming.updatedAt && existing.status == incoming.status {
            return existing
        }
        // Never clear `forwardedAt` once forwarded locally.
        if existing.isForwarded && !incoming.isForwarded && incoming.updatedAt <= existing.updatedAt {
            return existing
        }
        return incoming
    }

    public var isRoutinesTabActive: Bool {
        companionSlots.contains(.flow) && flowDisplayMode == .routines
    }

    /// True ONLY when the Routines tab is active AND the inline Routine Composer is open with an actively focused field,
    /// so clicking the chat composer even during an in-flight save immediately restores chat typing/paste!
    public var blocksComposerForRoutines: Bool {
        isRoutinesTabActive && routineComposer.isOpen && routineComposer.focusedField != nil
    }

    /// Upserts a single routine record strictly if it is at least as fresh as any existing local copy,
    /// ensuring older mutation responses NEVER clobber fresher list/SSE refreshes or regress a terminal run back to `running`.
    public func upsertRoutineIfFresh(_ updated: RoutineRecordModel) {
        if let ov = optimisticRoutineOverridesById[updated.id], ov.archived {
            return
        }
        if let idx = routines.firstIndex(where: { $0.id == updated.id }) {
            let existing = routines[idx]
            guard updated.revision >= existing.revision else { return }
            if updated.revision == existing.revision {
                if existing.updatedAt > updated.updatedAt {
                    return
                }
                if let existingRunId = existing.lastRunId,
                   existingRunId == updated.lastRunId,
                   existing.lastRunStatus != "running",
                   updated.lastRunStatus == "running" {
                    return
                }
            }
            routines[idx] = updated
        } else {
            routines.insert(updated, at: 0)
        }
        markDirty()
    }

    public var effectiveRoutines: [RoutineRecordModel] {
        var out: [RoutineRecordModel] = []
        out.reserveCapacity(routines.count)
        for r in routines {
            if let ov = optimisticRoutineOverridesById[r.id] {
                if ov.archived { continue }
                let nextStatus: String? = ov.running ? "running" : r.lastRunStatus
                out.append(r.withOverrides(
                    enabled: ov.enabled,
                    archivedAt: nil,
                    lastRunStatus: nextStatus
                ))
            } else {
                if r.archivedAt != nil { continue }
                out.append(r)
            }
        }
        return out
    }

    public var draftRoutines: [RoutineRecordModel] {
        effectiveRoutines.filter { $0.isDraft }
    }

    public var nonDraftRoutines: [RoutineRecordModel] {
        effectiveRoutines.filter { !$0.isDraft && $0.archivedAt == nil }
    }

    public var hasPendingRoutineDrafts: Bool {
        effectiveRoutines.contains { $0.isDraft }
    }

    /// Quiet dot indicator on the `Routines` tab ONLY when a routine is actively running or a draft awaits approval.
    public var hasQuietRoutinesDot: Bool {
        effectiveRoutines.contains { $0.isRunning || $0.isDraft }
    }

    /// Monotonically applies a fetched routines list without overwriting in-flight mutations or resurrecting archived routines.
    @discardableResult
    public func applyFetchedRoutines(
        _ fetched: [RoutineRecordModel],
        recentRuns: [String: [RoutineRunRecordModel]],
        fetchGen: UInt64
    ) -> Bool {
        guard fetchGen >= lastAppliedRoutinesFetchGen else { return false }
        lastAppliedRoutinesFetchGen = fetchGen
        routinesSupported = true
        routinesLoaded = true
        routinesLoading = false
        routinesError = nil
        routines = fetched

        // Merge recent runs so individually fetched run histories aren't unnecessarily wiped when empty
        for (rid, runs) in recentRuns {
            routineRecentRunsById[rid] = runs
        }
        let fetchedById = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })

        // Reconcile optimistic overrides: keep overrides for in-flight mutations or where server revision hasn't caught up yet
        if !optimisticRoutineOverridesById.isEmpty {
            var nextOverrides = optimisticRoutineOverridesById
            for (rid, ov) in optimisticRoutineOverridesById {
                guard !routineActionInFlightIds.contains(rid) else { continue }
                if let server = fetchedById[rid] {
                    if ov.archived {
                        if server.archivedAt != nil {
                            nextOverrides.removeValue(forKey: rid)
                        }
                    } else if server.revision > ov.baseRevision {
                        nextOverrides.removeValue(forKey: rid)
                    } else if let targetEnabled = ov.enabled, server.enabled == targetEnabled {
                        nextOverrides.removeValue(forKey: rid)
                    } else if ov.running && server.isRunning {
                        nextOverrides.removeValue(forKey: rid)
                    }
                } else if ov.archived {
                    nextOverrides.removeValue(forKey: rid)
                }
            }
            optimisticRoutineOverridesById = nextOverrides
        }

        if let expanded = expandedRoutineId,
           !effectiveRoutines.contains(where: { $0.id == expanded }) {
            expandedRoutineId = nil
        }
        if let sel = selectedRoutineId,
           !effectiveRoutines.contains(where: { $0.id == sel }) {
            selectedRoutineId = nonDraftRoutines.first?.id
        }
        markDirty()
        return true
    }

    /// Available repository/folder choices for the Routine Composer.
    public func routineRepoOptions() -> [(path: String, label: String)] {
        var seen = Set<String>()
        var out: [(path: String, label: String)] = []
        func appendPath(_ raw: String?) {
            guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return }
            let norm = Self.normalizedCanonicalPath(raw)
            guard !norm.isEmpty, seen.insert(norm).inserted else { return }
            let leaf = (norm as NSString).lastPathComponent
            out.append((path: norm, label: leaf.isEmpty ? norm : leaf))
        }
        appendPath(activeSessionCwd)
        for folder in startOptions.folders {
            appendPath(folder)
        }
        for s in sessions {
            appendPath(s.cwd)
        }
        for r in routines {
            appendPath(r.cwd)
        }
        return out
    }

    public func resolvedRoutineComposerCwd() -> String {
        if let explicit = routineComposer.selectedCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if let first = routineRepoOptions().first {
            return first.path
        }
        return activeSessionCwd ?? ""
    }

    public func availableProfilesForRoutineBackend(_ backend: String) -> [ProfileOptionModel] {
        let lower = backend.lowercased()
        return startOptions.profiles.filter { $0.backend.lowercased() == lower }
    }
    public var flowBannerSpring = Spring1D.apple(response: 0.30, dampingFraction: 0.88, initial: 0.0)
    /// Stable Flow item IDs explicitly acted on locally so local snooze/submit advances cleanly without flashing "Resolved by worker".
    public var recentlyActedFlowItemIds: Set<String> = []

    // Native SwiftUI Preview & Embedded iOS Simulator state
    public struct ApprovedSwiftUIRevision: Equatable, Sendable {
        public let revision: Int
        public let contentDigest: String

        public init(revision: Int, contentDigest: String) {
            self.revision = revision
            self.contentDigest = contentDigest
        }
    }

    public var swiftuiPreviewMode: SwiftUIPreviewMode = .artifact
    public var selectedSwiftUIArtifactId: String? = nil
    public var swiftuiShowSource: Bool = false
    /// Strictly human-approved artifact revisions (`artifactId -> (revision, sha256)`). Never set by agent output.
    public var approvedSwiftUIRevisions: [String: ApprovedSwiftUIRevision] = [:]
    public var swiftuiProjectPreviews: [SwiftUIProjectPreviewItem] = []
    public var selectedSwiftUIProjectPreviewId: String? = nil
    /// Explicit human confirmation gate before running `swift build --target` on a local SwiftPM package.
    public var swiftuiPendingPackageBuildPreviewId: String? = nil
    /// Affirmative human-approved SwiftPM package targets (`"<packageRoot>|<moduleName>"`).
    public var approvedSwiftPMPackageTargets: Set<String> = []
    public var swiftuiIsRemoteHost: Bool = false
    public var swiftuiSimulators: [SimulatorDeviceInfo] = []
    public var selectedSimulatorUDID: String? = nil
    public var simulatorAppearanceLight: Bool? = nil
    /// Live appearance override for SwiftUI Artifacts and `#Previews` (`.match` follows workspace theme).
    public var swiftuiAppearanceOverride: SwiftUIPreviewAppearanceMode = .match

    /// Effective Dark/Light appearance sent to `SwiftUIPreviewBridge` without clobbering user overrides.
    /// Simulator uses its own independent `simulatorAppearanceLight ?? lightModeTarget` so toolbar and device always agree.
    public var effectiveSwiftUIPreviewLightMode: Bool {
        if swiftuiPreviewMode == .simulator {
            return simulatorAppearanceLight ?? lightModeTarget
        }
        switch swiftuiAppearanceOverride {
        case .match: return lightModeTarget
        case .dark: return false
        case .light: return true
        }
    }
    /// Active host-owned human Simulator grants (`GET /api/swiftui/simulators/grants`).
    public var simGrants: [SimGrantModel] = []
    /// Discovered local SwiftPM `.executableTarget` items for the active session's cwd (never auto-executed).
    public var swiftpmExecutableTargets: [SwiftPMExecutableTarget] = []
    public var selectedMacAppTargetId: String? = nil
    public var macAppBuildPhase: SwiftUIBuildPhase = .idle
    public var macAppRunningPID: Int32? = nil
    public var macAppStatusNote: String = ""
    public var macAppBuildDiagnostics: [SwiftUICompileDiagnostic] = []
    public var macAppRawErrorOutput: String = ""
    public var swiftuiBuildPhase: SwiftUIBuildPhase = .idle
    public var swiftuiScrollY: Double = 0
    public var swiftuiMaxScrollY: Double = 0

    /// Returns the active, unrevoked, non-expired human Simulator grant for the given UDID & session (if any).
    public func activeSimGrant(
        for udid: String,
        sessionId: String? = nil,
        nowMs: Double = Date().timeIntervalSince1970 * 1000.0
    ) -> SimGrantModel? {
        guard let sid = sessionId ?? activeSessionId, !sid.isEmpty, !udid.isEmpty else { return nil }
        return simGrants.first {
            $0.sessionId == sid &&
            $0.udid.caseInsensitiveCompare(udid) == .orderedSame &&
            $0.isActive(nowMs: nowMs)
        }
    }

    /// Currently selected SwiftPM executable target in `.macApp` mode (defaults to the first discovered target).
    public var selectedMacAppTarget: SwiftPMExecutableTarget? {
        if let selId = selectedMacAppTargetId,
           let match = swiftpmExecutableTargets.first(where: { $0.id == selId }) {
            return match
        }
        return swiftpmExecutableTargets.first
    }
    /// Fired whenever `.swiftui` leaves `companionSlots` so the host stops helper/capture processes immediately.
    public var onSwiftUISlotClosed: (() -> Void)?
    /// Fired whenever `activeSessionId` changes so any live workspace `#Preview` is stopped centrally.
    public var onSwiftUISessionChanged: (() -> Void)?

    public var swiftuiSlotFocused: Bool {
        get { focusTarget == .swiftuiPreview }
        set {
            if newValue {
                focusTarget = .swiftuiPreview
            } else if focusTarget == .swiftuiPreview {
                focusTarget = .none
            }
        }
    }

    public var activeSwiftUIArtifact: SpaceArtifact? {
        if let selId = selectedSwiftUIArtifactId,
           let match = spaceArtifacts.first(where: { $0.id == selId && $0.kind == "swiftui" }) {
            return match
        }
        return spaceArtifacts.first(where: { $0.kind == "swiftui" })
    }

    public func isSwiftUIArtifactApproved(_ artifact: SpaceArtifact) -> Bool {
        guard let approved = approvedSwiftUIRevisions[artifact.id] else { return false }
        return approved.revision == artifact.revision &&
            approved.contentDigest == SwiftUISourceExtractor.contentDigest(artifact.content)
    }

    /// Canonical approval key scoped to the active host origin so approvals never carry across paired Macs.
    public static func swiftpmTargetApprovalKey(
        hostOrigin: String = "",
        packageRoot: String,
        moduleName: String,
        resolveLocalSymlinks: Bool = true
    ) -> String {
        let canonicalRoot = resolveLocalSymlinks
            ? URL(fileURLWithPath: packageRoot).resolvingSymlinksInPath().path
            : packageRoot
        return "\(hostOrigin)|spm:\(canonicalRoot)|\(moduleName)"
    }

    public static func xcodeTargetApprovalKey(
        hostOrigin: String = "",
        containerPath: String,
        scheme: String,
        resolveLocalSymlinks: Bool = true
    ) -> String {
        let canonical = resolveLocalSymlinks
            ? URL(fileURLWithPath: containerPath).resolvingSymlinksInPath().path
            : containerPath
        return "\(hostOrigin)|xcode:\(canonical)|\(scheme)"
    }

    public func projectBuildApprovalKey(for item: SwiftUIProjectPreviewItem) -> String? {
        let origin = hostURL.absoluteString
        let resolveLocal = !swiftuiIsRemoteHost
        if let ws = item.xcodeWorkspace, !ws.isEmpty {
            let scheme = item.xcodeScheme ?? item.buildTargetLabel ?? ""
            return Self.xcodeTargetApprovalKey(hostOrigin: origin, containerPath: ws, scheme: scheme, resolveLocalSymlinks: resolveLocal)
        }
        if let proj = item.xcodeProject, !proj.isEmpty {
            let scheme = item.xcodeScheme ?? item.buildTargetLabel ?? ""
            return Self.xcodeTargetApprovalKey(hostOrigin: origin, containerPath: proj, scheme: scheme, resolveLocalSymlinks: resolveLocal)
        }
        if let pkg = item.packageRoot, !pkg.isEmpty, let mod = item.moduleName, !mod.isEmpty {
            return Self.swiftpmTargetApprovalKey(hostOrigin: origin, packageRoot: pkg, moduleName: mod, resolveLocalSymlinks: resolveLocal)
        }
        return nil
    }

    public func isSwiftPMTargetApproved(for item: SwiftUIProjectPreviewItem) -> Bool {
        guard let key = projectBuildApprovalKey(for: item) else { return true }
        return approvedSwiftPMPackageTargets.contains(key)
    }

    public var expectedSwiftUIRunKey: String? {
        switch swiftuiPreviewMode {
        case .artifact:
            guard let art = activeSwiftUIArtifact, isSwiftUIArtifactApproved(art) else { return nil }
            return SwiftUISourceExtractor.artifactRunKey(
                artifactId: art.id,
                revision: art.revision,
                contentDigest: SwiftUISourceExtractor.contentDigest(art.content)
            )
        case .projectPreview:
            guard let selId = selectedSwiftUIProjectPreviewId,
                  let item = swiftuiProjectPreviews.first(where: { $0.id == selId }),
                  swiftuiPendingPackageBuildPreviewId != selId,
                  isSwiftPMTargetApproved(for: item) else { return nil }
            let wsKey = activeSessionId ?? activeSessionCwd ?? ""
            return SwiftUISourceExtractor.projectPreviewRunKey(workspaceKey: wsKey, previewId: selId)
        case .simulator:
            guard let udid = selectedSimulatorUDID else { return nil }
            return SwiftUISourceExtractor.simulatorRunKey(udid: udid)
        case .macApp:
            guard macAppBuildPhase == .running, let target = selectedMacAppTarget else { return nil }
            return SwiftUISourceExtractor.macAppRunKey(packageDir: target.packageDir, targetName: target.name)
        }
    }
    public var terminalScrollLines: Int = 0
    public var terminalFocused: Bool {
        get { focusTarget == .terminal }
        set {
            if newValue {
                focusTarget = .terminal
            } else if focusTarget == .terminal {
                focusTarget = .none
            }
        }
    }
    public var webSlotFocused: Bool {
        get { focusTarget == .webPreview }
        set {
            if newValue {
                focusTarget = .webPreview
            } else if focusTarget == .webPreview {
                focusTarget = .none
            }
        }
    }
    public var previewStatus: PreviewStatusModel = PreviewStatusModel(enabled: false, activePort: nil, origin: nil, ports: [])
    public var startOptions: StartOptionsModel = StartOptionsModel(folders: [], backends: [], profiles: [])
    public var providerQuotas: [ProviderQuotaModel] = []
    public var settingsNewProfileBackend: String = "codex" // "claude" | "codex"
    public var settingsNewProfileEditor: TextEditorState = TextEditorState()
    public var settingsNewProfileFocused: Bool = false
    public var settingsNewProfileSubmitting: Bool = false
    /// Tracks in-flight `/api/threads/:id/switch` carry-over calls per session to prevent A->B->A re-entrancy.
    public var threadSwitchInFlightSessionIds: Set<String> = []

    /// Atomically transfers an unsent composer draft (text + pending attachments) from `sourceSid` to `targetSid`
    /// ONLY when `targetSid` has neither existing draft text nor staged attachments (never merges unrelated drafts).
    /// Returns `true` if the draft was transferred, `false` if skipped or empty.
    @discardableResult
    public func transferCarryOverDraft(from sourceSid: String, to targetSid: String) -> Bool {
        guard sourceSid != targetSid, activeSessionId == sourceSid else { return false }
        let sourceText = composerEditor.text
        let hasSourceText = !sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let sourceAttachments = pendingAttachments
        let hasSourceAttachments = !sourceAttachments.isEmpty
        guard hasSourceText || hasSourceAttachments else { return false }

        let targetHasText = !(composerDraftBySession[targetSid]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let targetHasAttachments = !(pendingAttachmentsBySession[targetSid]?.isEmpty ?? true)
        guard !targetHasText && !targetHasAttachments else { return false }

        if hasSourceText {
            composerDraftBySession[targetSid] = sourceText
            composerDraftContainsRepoCodeBySession[targetSid] = composerContainsRepoCode
            composerEditor.reset(text: "")
            composerContainsRepoCode = false
        }
        if hasSourceAttachments {
            pendingAttachmentsBySession[targetSid] = sourceAttachments
            pendingAttachments = []
        }
        return true
    }

    /// Selects the highest-headroom ready carry-over target for `session` (excluding current backend/profile and fresh limited providers).
    /// Respects `resetsAt` expiration and discounts `stale` quota readings so stale observations never outrank fresh headroom.
    public func bestCarryOverCandidate(
        for session: SessionItem? = nil,
        nowMs: Double = Date().timeIntervalSince1970 * 1000.0
    ) -> CarryOverCandidateModel? {
        guard let sess = session ?? activeSession else { return nil }
        // Read-only second-opinion / blind review sessions cannot be switched on the host.
        if let rev = sess.reviewOf, !rev.isEmpty { return nil }
        let currentBackend = sess.backend.lowercased()
        let currentProfile: String = {
            let p = sess.profile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return p.isEmpty ? "main" : p
        }()

        func quota(for backend: String, profile: String?) -> ProviderQuotaModel? {
            let normProf = (profile?.isEmpty == false && profile != "main") ? profile : nil
            return providerQuotas.first { q in
                q.backend.lowercased() == backend &&
                ((q.profile?.isEmpty == false && q.profile != "main") ? q.profile : nil) == normProf
            }
        }

        func isCurrentlyLimited(_ q: ProviderQuotaModel?) -> Bool {
            guard let q else { return false }
            guard q.status == "limited" && !q.stale else { return false }
            if let resetsAt = q.resetsAt, resetsAt > 0, resetsAt <= nowMs {
                return false
            }
            return true
        }

        // Freshness strictly outranks stale/unknown observations (tier 2 = fresh known %, tier 1 = unknown, tier 0 = stale).
        func effectiveRank(_ q: ProviderQuotaModel?) -> (freshnessTier: Int, score: Double) {
            guard let q else { return (1, 50.0) }
            if q.stale {
                return (0, q.remainingPercent ?? 0.0)
            }
            if let resetsAt = q.resetsAt, resetsAt > 0, resetsAt <= nowMs, q.status == "limited" {
                return (1, 50.0)
            }
            if let rem = q.remainingPercent {
                return (2, rem)
            }
            return (1, 50.0)
        }

        var candidates: [(candidate: CarryOverCandidateModel, freshnessTier: Int, score: Double, sameFamily: Bool)] = []

        // 1. Alternate ready named profiles for backends that support named profiles (Claude + Codex)
        var backendsHandledViaProfiles: Set<String> = []
        for bid in ["claude", "codex"] {
            let backendProfiles = startOptions.profiles.filter { $0.normalizedBackend == bid }
            guard !backendProfiles.isEmpty else { continue }
            backendsHandledViaProfiles.insert(bid)
            let backendOpt = startOptions.backends.first(where: { $0.id.lowercased() == bid })
            let backendAvailable = (backendOpt?.ready ?? true) || backendProfiles.contains(where: \.ready)
            guard backendAvailable else { continue }
            let baseName = (bid == "codex") ? "Codex" : "Claude"
            for prof in backendProfiles where prof.ready {
                if currentBackend == bid && prof.name == currentProfile { continue }
                let q = quota(for: bid, profile: prof.name)
                if isCurrentlyLimited(q) { continue }
                let ranked = effectiveRank(q)
                let label = backendProfiles.count > 1 ? "\(baseName) (\(prof.displayLabel))" : baseName
                candidates.append((
                    CarryOverCandidateModel(backend: bid, profile: prof.name, label: label, remainingPercent: q?.stale == true ? nil : q?.remainingPercent),
                    ranked.freshnessTier,
                    ranked.score,
                    currentBackend == bid
                ))
            }
        }

        // 2. Alternate ready backends (Gemini/Antigravity, or Claude/Codex when no profiles list was returned for them)
        for b in startOptions.backends where b.ready {
            let bid = b.id.lowercased()
            if backendsHandledViaProfiles.contains(bid) { continue }
            if bid == currentBackend { continue }
            let q = quota(for: bid, profile: nil)
            if isCurrentlyLimited(q) { continue }
            let ranked = effectiveRank(q)
            let label: String
            switch bid {
            case "codex": label = "Codex"
            case "antigravity": label = "Gemini"
            default: label = "Claude"
            }
            candidates.append((
                CarryOverCandidateModel(backend: bid, profile: nil, label: label, remainingPercent: q?.stale == true ? nil : q?.remainingPercent),
                ranked.freshnessTier,
                ranked.score,
                false
            ))
        }

        candidates.sort { a, b in
            if a.freshnessTier != b.freshnessTier { return a.freshnessTier > b.freshnessTier }
            if abs(a.score - b.score) > 0.01 { return a.score > b.score }
            if a.sameFamily != b.sameFamily { return a.sameFamily }
            return a.candidate.label < b.candidate.label
        }
        return candidates.first?.candidate
    }

    // Multi-Slot Living Canvas state (0, 1, or 2 simultaneous companion slots beside Chat — clean open canvas by default)
    public var companionSlots: [CompanionSlotKind] = [] {
        didSet {
            if oldValue != companionSlots {
                syncSpaceSlotTransitions(previous: oldValue)
                if oldValue.contains(.swiftui) && !companionSlots.contains(.swiftui) {
                    if focusTarget == .swiftuiPreview {
                        focusTarget = .none
                    }
                    onSwiftUISlotClosed?()
                }
                if oldValue.contains(.appWindow) && !companionSlots.contains(.appWindow) {
                    appWindowFilterFocused = false
                }
            }
        }
    }
    public var activeFullscreenSlotIndex: Int = 0
    public var currentSlotRectsPt: [CGRect] = []
    /// Ordered active + exiting companion slots currently animating on the Space.
    public private(set) var slotTransitionOrder: [CompanionSlotKind] = []
    /// 120Hz Apple spring presence (`0.0` hidden -> `1.0` settled) per companion surface kind.
    public var slotPresenceSprings: [CompanionSlotKind: Spring1D] = {
        var map: [CompanionSlotKind: Spring1D] = [:]
        for kind in CompanionSlotKind.allCases {
            map[kind] = Spring1D.apple(response: 0.34, dampingFraction: 0.85, initial: 0.0)
        }
        return map
    }()

    // Real Space artifacts fetched from GET /api/spaces?space=main (+ inline superspace-ui visuals)
    public struct ArtifactUndoState: Equatable, Sendable {
        public let artifactId: String
        public let previousRevision: Int
        public let currentRevision: Int

        public init(artifactId: String, previousRevision: Int, currentRevision: Int) {
            self.artifactId = artifactId
            self.previousRevision = previousRevision
            self.currentRevision = currentRevision
        }
    }

    public var spaceArtifacts: [SpaceArtifact] = []
    public var selectedArtifactId: String? = nil
    public var undoableArtifactEdit: ArtifactUndoState? = nil
    public var pendingUndoArtifactId: String? = nil
    public var inlineVisualHTML: (title: String, html: String)? = nil

    // Pure-Metal composer text editor state (driven by NSTextInputClient — zero NSTextView!)
    public var composerEditor = TextEditorState() {
        didSet {
            if composerEditor.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if mentionBypassActive { mentionBypassActive = false }
                if mentionPopupDismissedForQuery != nil { mentionPopupDismissedForQuery = nil }
                if mentionPopupSelectedIndex != 0 { mentionPopupSelectedIndex = 0 }
                if mentionPopupScrollY != 0 { mentionPopupScrollY = 0 }
            } else if let dismissed = mentionPopupDismissedForQuery,
                      dismissed != composerTextBeforeCaret {
                mentionPopupDismissedForQuery = nil
                mentionPopupSelectedIndex = 0
                mentionPopupScrollY = 0
            }
            if let match = activeMentionAutocomplete {
                if mentionPopupSelectedIndex >= match.candidates.count {
                    mentionPopupSelectedIndex = max(0, match.candidates.count - 1)
                }
            } else {
                if mentionPopupSelectedIndex != 0 { mentionPopupSelectedIndex = 0 }
                if mentionPopupScrollY != 0 { mentionPopupScrollY = 0 }
            }
        }
    }
    public var caretBlinkVisible: Bool = true
    public var composerText: String {
        get { composerEditor.text }
        set {
            if composerEditor.text != newValue {
                composerEditor.setText(newValue, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var markedText: String {
        get { composerEditor.markedTextString }
        set {
            if newValue.isEmpty {
                composerEditor.unmarkText()
            } else {
                let len = newValue.utf16.count
                composerEditor.setMarkedText(newValue, selectedRangeUTF16: NSRange(location: len, length: 0))
            }
        }
    }
    public var composerFocused: Bool {
        get { focusTarget == .composer }
        set {
            if newValue {
                focusTarget = .composer
            } else if focusTarget == .composer {
                focusTarget = .none
            }
        }
    }
    public var composerHeightPt: CGFloat = 44
    private var _composerStatusNote: String? = nil
    /// Transient composer whisper note. Suppresses debug-sounding `"Paired with <ip>"` / `"Connected to <ip>"`
    /// strings on compact phone / iOS when paired & idle so the floating Sky Capsule stays calmly `"Ask Ari…"`.
    public var composerStatusNote: String? {
        get {
            if let note = _composerStatusNote,
               (paired || connected),
               (isCompactPhoneLayout || !supportsLocalDesktopPreviews),
               (note.hasPrefix("Paired with ") || note.hasPrefix("Connected to ")) {
                return nil
            }
            return _composerStatusNote
        }
        set {
            if let note = newValue,
               (paired || connected),
               (isCompactPhoneLayout || !supportsLocalDesktopPreviews),
               (note.hasPrefix("Paired with ") || note.hasPrefix("Connected to ")) {
                _composerStatusNote = nil
                return
            }
            _composerStatusNote = newValue
        }
    }
    public var composerStatusExpiry: Double = 0
    public var currentCapsuleRectPt: CGRect = .zero
    public var currentComposerInputRectPt: CGRect = .zero

    // Visual & interaction state
    public var sceneMode: ArtifactSceneMode = .nativeSurface
    public var backdropConfig = BackdropConfig()
    /// True once the user explicitly chooses a local backdrop environment (prevents server workspace fetch from clobbering it).
    public var hasLocalEnvironmentPreference: Bool = false
    public var presentationMode: WindowPresentationMode = .window
    /// Updated by the macOS host shell when `SpaceSurfaceController` attaches via SkyLight `SLSSpace`.
    public var isSkyLightSpaceActive: Bool = false
    /// First-class hardware safe-area insets (macOS MacBook Pro notch, iOS Dynamic Island / Home Indicator).
    public var safeArea = SafeAreaInsets.zero
    public var safeTopInsetPt: Float {
        get { safeArea.top }
        set { safeArea.top = max(0, newValue) }
    }
    /// Live software keyboard height in points on iOS (`0` on macOS or when keyboard is hidden).
    public var keyboardHeightPt: Float = 0
    /// Updated by `SceneBuilder` whenever viewport width `< 680pt` (compact phone posture).
    public var isCompactPhoneLayout: Bool = false
    /// Compact phone slide-over Threads & Projects drawer state (`W < 680pt`).
    public var compactDrawerOpen: Bool = false
    /// 120Hz Apple spring driving the Liquid Glass slide-over Threads drawer (`0.0` closed -> `1.0` open).
    public var compactDrawerSpring = Spring1D.apple(response: 0.34, dampingFraction: 0.88, initial: 0.0)
    /// Set to `true` by the iOS host shell so Pair Host offers native camera QR scanning.
    public var supportsQRScanner: Bool = false
    /// True when running on macOS with local Xcode/CoreSimulator/Chromium preview engines;
    /// `false` on iOS / remote-only shells so macOS-only live proofs render an honest calm remote fallback.
    public var supportsLocalDesktopPreviews: Bool = {
        #if os(iOS)
        return false
        #else
        return true
        #endif
    }()

    public func setCompactDrawerOpen(_ open: Bool, immediate: Bool = false) {
        compactDrawerOpen = open
        let target: Double = open ? 1.0 : 0.0
        if immediate {
            compactDrawerSpring.snap(to: target)
        } else {
            compactDrawerSpring.animate(to: target)
        }
        markDirty()
    }

    public func toggleCompactDrawer() {
        setCompactDrawerOpen(!compactDrawerOpen)
    }
    /// Controls collapsed Ambient Floating Sky behavior (`orbOnly`, `autoTuck`, or `alwaysBar`).
    public var ambientOrbMode: AmbientOrbMode = .autoTuck
    /// True while actively dragging/repositioning the floating desktop orb (keeps it tucked to 44pt so all screen corners are reachable).
    public var isRepositioningAmbientOrb: Bool = false
    /// Backwards-compatible computed bridge to `ambientOrbMode` (`true` when `.orbOnly` or `.autoTuck`; `false` when `.alwaysBar`).
    public var ambientAutoTuck: Bool {
        get { ambientOrbMode != .alwaysBar }
        set { ambientOrbMode = newValue ? (ambientOrbMode == .orbOnly ? .orbOnly : .autoTuck) : .alwaysBar }
    }
    /// When true, global 5-finger trackpad Exposé pinch-in / spread-out swaps smoothly into and out of OS Space.
    public var fiveFingerSpaceGesture: Bool = true
    public var onGesturePreferencesChanged: (() -> Void)?
    /// Native macOS self-updater state (background checks/downloads stay calm; installing ALWAYS requires user click).
    public var autoCheckUpdates: Bool = true
    public var preferencesParked: Bool = false
    public var updateStatus: UpdateStatus = .idle
    public var appVersionString: String = "0.2.0"
    public var appBuildNumber: Int = 0
    /// Transient flag toggled during live macOS window resize (never persisted) so chat virtualizer uses lean 80pt overscan while dragging and pre-materializes 420pt once resize settles.
    public var isLiveResizing: Bool = false
    /// Live pointer hover signal over the Ambient Floating Sky Orb/Capsule.
    public var ambientPointerHovering: Bool = false
    /// Normalized `[0...1]` desktop anchor center for the draggable Ambient Floating Orb / Capsule (`nil` = default bottom-center).
    public var ambientAnchorNormX: Double? = nil
    public var ambientAnchorNormY: Double? = nil
    /// Opaque stable display identifier populated by the macOS shell (zero AppKit in `SuperspaceCore`).
    public var activeDisplayKey: String = ""
    /// Per-display normalized anchor map (`displayKey -> AmbientAnchorPoint`), persisted in `AppPreferences`.
    public var ambientOrbPositionsByDisplay: [String: AmbientAnchorPoint] = [:]
    /// Display key most recently chosen by the user for the Ambient Floating Orb / Sky Capsule.
    public var lastAmbientDisplayKey: String? = nil

    /// Updates the live `[0...1]` orb anchor while dragging WITHOUT writing to `ambientOrbPositionsByDisplay`,
    /// so dragging across Display A onto Display B never clobbers Display A's saved position.
    public func setLiveAmbientAnchor(normX: Double, normY: Double) {
        let pt = AmbientAnchorPoint(x: normX, y: normY)
        ambientAnchorNormX = pt.x
        ambientAnchorNormY = pt.y
    }

    /// Commits a normalized `[0...1]` orb anchor for the active display (if known), records it as the
    /// user's chosen ambient display (`lastAmbientDisplayKey`), and updates live state.
    public func commitAmbientAnchor(normX: Double, normY: Double) {
        let pt = AmbientAnchorPoint(x: normX, y: normY)
        ambientAnchorNormX = pt.x
        ambientAnchorNormY = pt.y
        let key = activeDisplayKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            ambientOrbPositionsByDisplay[key] = pt
            lastAmbientDisplayKey = key
        }
    }

    /// Resets the floating desktop orb anchor for the active display back to default bottom-center.
    public func resetAmbientAnchor() {
        ambientAnchorNormX = nil
        ambientAnchorNormY = nil
        let key = activeDisplayKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            ambientOrbPositionsByDisplay.removeValue(forKey: key)
        }
        markDirty()
    }

    /// Updates `activeDisplayKey` and (unless `restoreSavedAnchor == false` or an active ambient drag is
    /// in progress) restores that display's saved ambient orb anchor.
    public func setActiveDisplayKey(_ rawKey: String, restoreSavedAnchor: Bool = true) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != activeDisplayKey else { return }
        let previousKey = activeDisplayKey
        activeDisplayKey = trimmed
        guard restoreSavedAnchor && !isDraggingAmbientCapsule else {
            return
        }
        if let saved = ambientOrbPositionsByDisplay[trimmed] {
            ambientAnchorNormX = saved.x
            ambientAnchorNormY = saved.y
            markDirty()
        } else if previousKey.isEmpty && ambientOrbPositionsByDisplay.isEmpty,
                  let legacyX = ambientAnchorNormX,
                  let legacyY = ambientAnchorNormY {
            // Preserve legacy single-display preference on first launch after upgrade AND seed the per-display map
            // so switching Display A -> Display B -> Display A retains Display A's original anchor.
            let pt = AmbientAnchorPoint(x: legacyX, y: legacyY)
            ambientAnchorNormX = pt.x
            ambientAnchorNormY = pt.y
            ambientOrbPositionsByDisplay[trimmed] = pt
        } else {
            ambientAnchorNormX = nil
            ambientAnchorNormY = nil
            markDirty()
        }
    }
    /// True while the user is actively dragging the collapsed Ambient Floating Orb / Capsule across the screen.
    public var isDraggingAmbientCapsule: Bool = false
    /// Last rendered Sky Orb center and diameter in flipped window points (used for 3D pointer gaze & directional pokes).
    public var lastSkyOrbCenterPt: CGPoint? = nil
    public var lastSkyOrbSizePt: Float = 20
    /// True during frames when the centered 116pt Empty-Stage Hero Companion is visible on the open canvas.
    public var heroCompanionVisible: Bool = false
    /// Target flipped-window rect for the Empty-Stage Hero Companion, computed by `ChatView` and flown smoothly by `SkyOverlayView`.
    public var heroOrbAnchorRectPt: CGRect = .zero
    /// Temporary stage-aware 3D eye glance target (e.g., looking toward a newly opened artifact on the right stage).
    public var stageGlanceTarget: CGPoint? = nil
    public var stageGlanceExpiresAt: Double = 0
    /// Monotonic counter used to vary tactile orb-poke expressions organically without back-to-back repeats.
    private var lastPokeVariant: Int = -1
    /// Rapid multi-poke escalation state (1-2 varied beats -> 3 giggling joyful -> 4+ playful dizzy/love with cooldown).
    private var pokeComboCount: Int = 0
    private var lastPokeUptime: TimeInterval = -10
    private var pokeEscalationCooldownUntil: TimeInterval = -10
    private var pokeEscalationToggle: Bool = false
    /// Tracks edge-triggered hover entry onto the Companion orb for subtle anticipation micro-perk.
    private var wasNearOrbPointer: Bool = false
    /// Debounces subtle curious head-cock when typing `?` in the composer.
    private var lastQuestionCockUptime: TimeInterval = -10
    /// Optional host-validated agent presence override (from `set_presence` MCP tool -> SSE `presence` event).
    public var agentPresenceProjection: LivingOrbProjection? = nil
    public var agentPresenceEmote: LivingOrbEmote? = nil
    public var agentPresenceProgress: Float? = nil
    public var agentPresenceExpiresAt: Double = 0
    /// Expiration timestamp & originating choreography generation protecting explicit `set_presence(reaction:)`
    /// playback from premature poke/affect override without ever leaking to unrelated choreography.
    public var agentPresenceReactionExpiresAt: Double = 0
    public var agentPresenceReactionGen: UInt64 = 0
    /// True while either an explicit projection/emote/progress `set_presence` or the originating explicit
    /// `set_presence(reaction:)` choreography is still active within its TTL.
    public var hasActiveExplicitAgentPresence: Bool {
        if agentPresenceProjection != nil && elapsedTime < agentPresenceExpiresAt {
            return true
        }
        if agentPresenceReactionGen != 0
            && skyOrbAnimator.hasActiveChoreography
            && skyOrbAnimator.choreographyGeneration == agentPresenceReactionGen
            && elapsedTime < agentPresenceReactionExpiresAt {
            return true
        }
        return false
    }
    /// Unified Living Glass Canvas animator driving smooth SDF morphs, 3D gaze, & reaction beats for the Sky Orb.
    public let skyOrbAnimator = LivingOrbAnimator()
    /// User-chosen Companion eye color palette (persisted in `AppPreferences`, mirrored to `skyOrbAnimator.eyeColor`).
    public private(set) var companionEyeColor: LivingOrbEyeColor = .glacier
    /// User-chosen Living Glass Orb optical vessel material finish (persisted in `AppPreferences`, mirrored to `skyOrbAnimator.vesselFinish`).
    public private(set) var companionVesselFinish: LivingOrbVesselFinish = .obsidian
    /// Controls how lively or restrained autonomous companion emotes and hover micro-pokes are.
    public var companionExpressivity: LivingOrbExpressivity = .balanced {
        didSet {
            skyOrbAnimator.expressivity = companionExpressivity
        }
    }
    /// Controls the calm resting projection displayed when agents are idle.
    public var companionIdleStyle: LivingOrbIdleStyle = .eyes

    public func setCompanionEyeColor(_ color: LivingOrbEyeColor, triggerFeedback: Bool = false) {
        companionEyeColor = color
        skyOrbAnimator.eyeColor = color
        if triggerFeedback && skyOrbAnimator.projB == .eyes && !isCompanionOrbProtected {
            skyOrbAnimator.triggerAnticipationBlink()
        }
        markDirty()
    }

    public func setCompanionVesselFinish(_ finish: LivingOrbVesselFinish) {
        companionVesselFinish = finish
        skyOrbAnimator.vesselFinish = finish
        markDirty()
    }

    public func applyCompanionPreset(_ preset: LivingOrbPreset, triggerFeedback: Bool = true) {
        companionVesselFinish = preset.vesselFinish
        skyOrbAnimator.vesselFinish = preset.vesselFinish
        companionIdleStyle = preset.idleStyle
        companionExpressivity = preset.expressivity
        companionEyeColor = preset.eyeColor
        skyOrbAnimator.eyeColor = preset.eyeColor
        if triggerFeedback && !isCompanionOrbProtected {
            skyOrbAnimator.triggerDecisionZeroPulse(expressivity: preset.expressivity)
            if preset.idleStyle == .eyes || skyOrbAnimator.projB == .eyes {
                skyOrbAnimator.applyHoverPerk(normX: 0.35)
                skyOrbAnimator.triggerAnticipationBlink()
            }
        }
        markDirty()
    }
    /// On-device non-deterministic affect director (`FoundationModels` on macOS 26+ with `< 1 ms` `NLEmbedding` fallback).
    public let affectDirector = LivingOrbAffectDirector()
    /// Monotonic main-thread generation invalidated on session switch, higher-priority transitions, or new turns.
    public private(set) var affectContextGeneration: UInt64 = 0
    /// Last assistant entry ID already classified by the Affect Director (prevents classifying historical replies).
    public var lastEvaluatedAssistantEntryId: String? = nil
    /// Snapshot/turn-start boundary of historical assistant entry IDs that must NEVER be re-classified as a new turn reply.
    public var turnBaselineAssistantIds: Set<String> = []
    /// Deferred turn-completion correlation when `working -> idle` arrives slightly before final transcript append.
    public var pendingTurnFinishAffectSessionId: String? = nil
    public var pendingTurnFinishAffectDeadline: Double = 0
    /// Analytical decaying conversational mood memory (`[-1, 1]`, positive = warm/delighted, negative = tense/focused).
    /// Decays purely analytically with monotonic `systemUptime` — continues decaying across 0Hz sleep with zero wake cost.
    public var companionMoodValence: Float = 0
    public var companionMoodUpdatedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    /// Rolling last 3 affect emote names giving `FoundationModels` lightweight conversational arc context.
    public var recentMoodArc: [String] = []
    /// Most recent on-device Affect Director engine label & latency (for optional Cmd+I telemetry HUD).
    public var lastAffectSource: String? = nil
    public var lastAffectLatencyMs: Double = 0
    /// Live pointer hover signal near the top edge to animate the Vision AI Menu Bar Strip.
    public var menuBarPointerHovering: Bool = false
    /// Explicit pin override (used by `--show-menubar` / visual verification harnesses).
    public var menuBarPinnedOpen: Bool = false
    /// Keyboard/AX navigation pin so Top Bar controls (`Desktop|iPhone`, dev ports, `Snap to Chat`, Settings, etc.)
    /// remain revealed and reachable without a mouse while keyboard or VoiceOver focus sits inside `.topBar`.
    public var menuBarKeyboardPinned: Bool = false
    /// Cached calm macOS-inspired clock string (`EEE HH:mm`, e.g. `Fri 15:46`) updated lazily at minute boundaries.
    public var menuBarClockText: String = WorkspaceState.formatMenuBarClock(date: Date())
    public var lightModeTarget: Bool = false
    public var skyCardsVisible: Bool = true
    public var skyDeckFanned: Bool = false
    public var showHud: Bool = false

    // Scroll offsets (in points, 0 = pinned to bottom of thread)
    public var threadScrollY: Double = 0
    public var threadMaxScrollY: Double = 0
    public var artifactScrollY: Double = 0
    public var artifactMaxScrollY: Double = 0
    /// Zero-copy, 256-block chunked virtualizer used by `NativeSurfaceView` for large Markdown artifacts.
    public let surfaceDocumentVirtualizer = LargeDocumentVirtualizer()
    public var settingsScrollY: Double = 0
    public var settingsMaxScrollY: Double = 0
    public var sidebarScrollY: Double = 0
    public var sidebarMaxScrollY: Double = 0
    /// Elapsed timestamps of most recent scroll activity per scrollable view (drives auto-fading macOS overlay scrollbars)
    public var chatScrollActivityTime: Double = -10.0
    public var diffScrollActivityTime: Double = -10.0
    public var surfaceScrollActivityTime: Double = -10.0
    public var settingsScrollActivityTime: Double = -10.0
    public var sidebarScrollActivityTime: Double = -10.0

    /// Returns `[0.0, 1.0]` overlay scrollbar opacity: crisp `1.0` for `0.75s` after scrolling,
    /// then smoothly fades to `0.0` by `1.20s` (completing cleanly before 0Hz idle suspension).
    public func scrollbarAlpha(lastActivityTime: Double) -> Float {
        let age = elapsedTime - lastActivityTime
        if age < 0 || age >= 1.20 { return 0.0 }
        if age <= 0.75 { return 1.0 }
        let t = Float((age - 0.75) / 0.45)
        return max(0.0, 1.0 - t * t * (3.0 - 2.0 * t))
    }

    // === 120Hz Velocity-Preserving Spring Bank ===
    /// 0.0 = Ambient Floating Sky over macOS, 1.0 = Summoned Full-Bleed OS Plane
    public var spaceSummonSpring = Spring1D.apple(response: 0.34, dampingFraction: 0.86, initial: 1.0)
    /// 0.0 = Tucked circular Pearl Orb medallion, 1.0 = Full Ambient Sky Capsule
    public var ambientPillSpring = Spring1D.apple(response: 0.28, dampingFraction: 0.84, initial: 1.0)
    /// 0.0 = Tucked top grabber cue, 1.0 = Vision AI Liquid Glass Menu Bar Strip revealed
    public var menuBarRevealSpring = Spring1D.apple(response: 0.28, dampingFraction: 0.86, initial: 0.0)
    /// 0.0 = Split Workspace, 1.0 = Full-Bleed Artifact + Sky Overlay
    public var expansionSpring = Spring1D.apple(response: 0.38, dampingFraction: 0.84, initial: 0.0)
    /// 0.0 = Dark Obsidian, 1.0 = Light Nordic Daylight
    public var themeSpring = Spring1D.apple(response: 0.45, dampingFraction: 0.94, initial: 0.0)
    public var paletteContrast: PaletteContrast = .standard
    public var contrastSpring = Spring1D.apple(response: 0.24, dampingFraction: 1.0, initial: 1.0)
    /// 0.0 = Sky deck tucked (peeking back card), 1.0 = Fanned open
    public var deckFanSpring = Spring1D.apple(response: 0.34, dampingFraction: 0.80, initial: 0.0)
    /// 0.0 = Sky cards collapsed to capsule, 1.0 = Cards expanded
    public var skyCardsSpring = Spring1D.apple(response: 0.32, dampingFraction: 0.84, initial: 1.0)
    /// Crisp critically-damped scroll spring (used for discrete mouse wheels & `⌘F` jumps; trackpads scroll 1:1 directly)
    public var scrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)
    /// Crisp critically-damped native artifact scroll spring
    public var artifactScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)
    /// Crisp critically-damped Settings surface scroll spring
    public var settingsScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)
    /// Crisp critically-damped Lineage Sidebar scroll spring
    public var sidebarScrollSpring = Spring1D.apple(response: 0.13, dampingFraction: 1.0, initial: 0.0)
    /// 120Hz floating resize handle position & hover focus springs
    public var sidebarHandleYSpring = Spring1D.apple(response: 0.16, dampingFraction: 0.88, initial: 420.0)
    public var chatHandleYSpring = Spring1D.apple(response: 0.16, dampingFraction: 0.88, initial: 420.0)
    public var sidebarHandleFocusSpring = Spring1D.apple(response: 0.20, dampingFraction: 0.90, initial: 0.0)
    public var chatHandleFocusSpring = Spring1D.apple(response: 0.20, dampingFraction: 0.90, initial: 0.0)
    /// 0.0 = Living Glass Companion seated in Sky Capsule (20pt), 1.0 = Flown to centered Empty-Stage Hero (116pt).
    /// Critically damped (`dampingFraction = 1.0`) so trajectory stays strictly monotonic in `[0, 1]` with C1 velocity continuity.
    public var heroOrbFlightSpring = Spring1D.apple(response: 0.40, dampingFraction: 1.0, initial: 0.0)
    /// Tactile liquid-glass recoil impulse when the user pokes/clicks the Companion orb.
    public var orbTapRecoilSpring = Spring1D.apple(response: 0.22, dampingFraction: 0.54, initial: 0.0)

    // Latest hit regions rebuilt during layout
    public var hitRegions: [HitRegion] = []
    public var currentArtifactRectPt: CGRect = .zero

    // Monotonic clock & idle-suspension hooks
    public var elapsedTime: Double = 0
    public var lastActivityWallTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    /// Monotonic uptime of the last genuine user interaction (never reset by passive background refreshes or clock wakes).
    public var lastUserInputUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    public var isDisplaySuspended: Bool = false
    public var idleSuspensionCount: Int = 0
    /// When false (interactive default), living `Contours`/`Aurora` backdrops drift smoothly even when the pointer stops.
    /// Benchmarks and explicit power-save modes can set this true to test/force 0Hz idle suspension.
    public var allowLivingBackdropIdleSuspend: Bool = false
    public var onNeedsDisplay: (() -> Void)?
    public var onFlowSnapshotApplied: (() -> Void)?
    public var onWebContentChanged: (() -> Void)?
    public var onArtifactPresented: ((SpaceArtifact) -> Void)?

    // Chromium OSR status
    public var osrAvailable: Bool = false
    public var osrFramesReceived: UInt64 = 0
    public var osrStatusNote: String = ""

    // Live macOS App Window Capture (ScreenCaptureKit IOSurface -> Metal Pass 0B)
    public var availableAppWindows: [CapturedAppWindowInfo] = []
    public var selectedAppWindowID: UInt32? = nil
    public var capturedAppWindow: CapturedAppWindowInfo? = nil
    public var appWindowPermissionGranted: Bool = true
    public var appWindowFilterEditor = TextEditorState()
    public var appWindowFilterQuery: String {
        get { appWindowFilterEditor.text }
        set {
            let clamped = String(TextEditorState.sanitizeSingleLine(newValue).prefix(80))
            if clamped != appWindowFilterEditor.text {
                appWindowFilterEditor.setText(clamped, selectEnd: true, recordUndo: false)
            }
        }
    }
    public var appWindowFilterFocused: Bool = false
    public var appWindowScrollY: Float = 0
    public var appWindowMaxScrollY: Float = 0
    public var hasAppWindowSlotOpen: Bool { companionSlots.contains(.appWindow) }
    public var onSelectAppWindow: ((UInt32) -> Void)?
    public var onRefreshAppWindows: (() -> Void)?
    public var onRequestScreenCapturePermission: (() -> Void)?
    public var onFocusCapturedApp: (() -> Void)?
    public var onStopAppWindowCapture: (() -> Void)?
    public var onSnapCapturedAppWindow: (() -> Void)?

    // Embodied Desktop active grant, Phase 3/4 opt-in & emergency revoke state
    public var desktopControlActive: Bool = false
    public var activeDesktopGrantId: String? = nil
    public var activeDesktopGrantExpiresAtMs: Int64? = nil
    public var activeDesktopGrantAppName: String? = nil
    public var activeDesktopGrantPosture: String? = nil
    public var activeDesktopGrantSummary: String? = nil
    public var desktopInkDrawingActive: Bool = false
    public var allowDesktopMode: Bool = true
    public var mlxPointerEnabled: Bool = false
    public var mlxPointerURL: String = ""
    /// Monotonic generation counter incremented on every local Settings toggle for Embodied Desktop,
    /// so stale in-flight `GET /api/desktop/settings` responses can never overwrite a user's opt-out.
    public var desktopSettingsMutationGen: UInt64 = 0
    public var onGrantCapturedAppWindow: (() -> Void)?
    public var onRevokeDesktopControl: (() -> Void)?
    public var onDesktopSettingsChanged: ((Bool) -> Void)?
    public var onSyncDesktopGrantStatus: (() -> Void)?

    /// Formats the active desktop grant badge (e.g. `"App 14m"`, `"Desktop 12m"`, `"Guide 15m"`),
    /// returning `nil` automatically if inactive or expired.
    public func formattedDesktopGrantBadge(
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) -> String? {
        guard desktopControlActive,
              let expiresAtMs = activeDesktopGrantExpiresAtMs else {
            return nil
        }
        let remainingMs = expiresAtMs - nowMs
        guard remainingMs > 0 else { return nil }
        let remainingMinutes = max(1, Int((remainingMs + 59_999) / 60_000))
        let rawPosture = (activeDesktopGrantPosture ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let postureLabel: String
        switch rawPosture {
        case "desktop": postureLabel = "Desktop"
        case "guide": postureLabel = "Guide"
        case "app", "": postureLabel = "App"
        default:
            postureLabel = rawPosture.prefix(1).uppercased() + rawPosture.dropFirst()
        }
        return "\(postureLabel) \(remainingMinutes)m"
    }

    /// Applies an active host-returned desktop grant snapshot, or clears state if `nil`/expired/revoked.
    public func applyDesktopGrant(
        _ grant: DesktopGrantInfo?,
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) {
        guard let grant, grant.isActive(nowMs: nowMs) else {
            clearDesktopGrantState()
            return
        }
        desktopControlActive = true
        activeDesktopGrantId = grant.id
        activeDesktopGrantExpiresAtMs = grant.expiresAtMs
        activeDesktopGrantAppName = grant.appName
        activeDesktopGrantPosture = grant.posture
        activeDesktopGrantSummary = "\(grant.appName) · \(grant.posture)"
    }

    /// Clears all active Embodied Desktop grant fields cleanly.
    public func clearDesktopGrantState() {
        desktopControlActive = false
        activeDesktopGrantId = nil
        activeDesktopGrantExpiresAtMs = nil
        activeDesktopGrantAppName = nil
        activeDesktopGrantPosture = nil
        activeDesktopGrantSummary = nil
    }

    /// Clears desktop control state if the tracked active grant has expired locally.
    @discardableResult
    public func expireDesktopGrantIfNeeded(
        nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000.0)
    ) -> Bool {
        guard desktopControlActive,
              let expiresAtMs = activeDesktopGrantExpiresAtMs,
              expiresAtMs <= nowMs else {
            return false
        }
        clearDesktopGrantState()
        return true
    }

    // Frame telemetry (for live HUD & benchmark report)
    public var lastFrameIntervalMs: Double = 8.33
    public var lastPresentedIntervalMs: Double = 8.33
    public var lastGpuTimeMs: Double = 1.0
    public var recentFrameIntervalsMs: [Double] = []
    public var recentPresentedIntervalsMs: [Double] = []
    public var recentGpuTimesMs: [Double] = []

    public init(hostURL: URL, demoMode: Bool = SuperspaceClient.cliRequestsDemoMode()) {
        self.hostURL = hostURL
        self.demoMode = demoMode
        self.recentFrameIntervalsMs.reserveCapacity(1024)
        self.recentPresentedIntervalsMs.reserveCapacity(1024)
        self.recentGpuTimesMs.reserveCapacity(1024)
        if demoMode {
            self.companionSlots = [.surface]
            self.snapSpaceSlotTransitions()
        }
    }

    /// Synchronizes layout-derived scroll bounds from the latest immutable `RenderScene`.
    /// Called by the host between `prepareScene` and `encode` (never inside `SceneBuilder` or GPU encoding).
    public func applyScrollMetrics(from scene: RenderScene) {
        if let maxThread = scene.threadMaxScrollY {
            threadMaxScrollY = maxThread
            if let anchored = scene.anchoredThreadScrollY {
                let clamped = max(0, min(threadMaxScrollY, anchored))
                if scrollSpring.isSettled {
                    scrollSpring.snap(to: clamped)
                } else {
                    let delta = clamped - scrollSpring.position
                    scrollSpring.position = clamped
                    scrollSpring.target = max(0, min(threadMaxScrollY, scrollSpring.target + delta))
                }
                threadScrollY = clamped
            } else {
                threadScrollY = max(0, min(threadMaxScrollY, threadScrollY))
            }
        }
        if let maxArt = scene.artifactMaxScrollY {
            artifactMaxScrollY = maxArt
            artifactScrollY = max(0, min(artifactMaxScrollY, artifactScrollY))
        }
        if let maxDiff = scene.diffMaxScrollY {
            diffMaxScrollY = maxDiff
            diffScrollY = max(0, min(diffMaxScrollY, diffScrollY))
            if diffScrollSpring.target > diffMaxScrollY { diffScrollSpring.target = diffMaxScrollY }
            if diffScrollSpring.position > diffMaxScrollY { diffScrollSpring.snap(to: diffMaxScrollY) }
        }
        if let maxSettings = scene.settingsMaxScrollY {
            settingsMaxScrollY = maxSettings
            settingsScrollY = max(0, min(settingsMaxScrollY, settingsScrollY))
        }
        if let maxSidebar = scene.sidebarMaxScrollY {
            sidebarMaxScrollY = maxSidebar
            sidebarScrollY = max(0, min(sidebarMaxScrollY, sidebarScrollY))
        }
        if let maxApp = scene.appWindowMaxScrollY {
            appWindowMaxScrollY = Float(maxApp)
            appWindowScrollY = max(0, min(appWindowMaxScrollY, appWindowScrollY))
        }
        if let maxOrch = scene.orchestrationMaxScrollY {
            orchestrationMaxScrollY = maxOrch
            orchestrationScrollY = max(0, min(orchestrationMaxScrollY, orchestrationScrollY))
        }
        if let maxFlow = scene.flowMaxScrollY {
            flowMaxScrollY = maxFlow
            flowScrollY = max(0, min(flowMaxScrollY, flowScrollY))
        }
        if let maxRoutines = scene.routinesMaxScrollY {
            routinesMaxScrollY = maxRoutines
            routinesScrollY = max(0, min(routinesMaxScrollY, routinesScrollY))
        }
        if let maxSwiftUI = scene.swiftuiMaxScrollY {
            swiftuiMaxScrollY = maxSwiftUI
            swiftuiScrollY = max(0, min(swiftuiMaxScrollY, swiftuiScrollY))
        }
        if let maxFileViewer = scene.fileViewerMaxScrollY {
            fileViewerMaxScrollY = maxFileViewer
            fileViewerScrollY = max(0, min(fileViewerMaxScrollY, fileViewerScrollY))
            if fileViewerScrollSpring.target > fileViewerMaxScrollY { fileViewerScrollSpring.target = fileViewerMaxScrollY }
            if fileViewerScrollSpring.position > fileViewerMaxScrollY { fileViewerScrollSpring.snap(to: fileViewerMaxScrollY) }
        }
        if let clampedTermScroll = scene.clampedTerminalScrollLines {
            terminalScrollLines = clampedTermScroll
        }
        if abs(composerHeightPt - scene.composerDesiredHeightPt) > 0.5 {
            composerHeightPt = scene.composerDesiredHeightPt
            markDirty()
        } else {
            composerHeightPt = scene.composerDesiredHeightPt
        }
        composerEditor.scrollY = scene.composerClampedScrollY
        for field in scene.secondaryTextFields {
            switch field.id {
            case .settingsSearch:
                settingsSearchEditor.scrollX = field.scrollX
            case .settingsNewProfileName:
                settingsNewProfileEditor.scrollX = field.scrollX
            case .appWindowFilter:
                appWindowFilterEditor.scrollX = field.scrollX
            case .documentReviewNote:
                documentReviewNoteEditor.scrollY = field.scrollY
            case .newSessionFolderSearch:
                newSessionSheet.folderSearchEditor.scrollX = field.scrollX
            case .newSessionPrompt:
                newSessionSheet.promptEditor.scrollY = field.scrollY
            case .pairHostURL:
                pairHostSheet.hostURLEditor.scrollX = field.scrollX
            case .goalObjective:
                goalLauncherSheet.objectiveEditor.scrollY = field.scrollY
            case .goalCheckCommand:
                goalLauncherSheet.checkCommandEditor.scrollX = field.scrollX
            case .workQuickCapture:
                workQuickCaptureEditor.scrollX = field.scrollX
            case .routinePrompt:
                routineComposer.promptEditor.scrollX = field.scrollX
            case .routineSchedule:
                routineComposer.scheduleEditor.scrollX = field.scrollX
            case .routineCheckCommand:
                routineComposer.checkCommandEditor.scrollX = field.scrollX
            case .commandPaletteQuery, .commandPaletteSubAction, .findInThread, .pairHostCode:
                break
            }
        }
    }

    // MARK: - 120Hz Space Surface Spring Transitions

    public func slotPresence(_ kind: CompanionSlotKind) -> Float {
        let raw = slotPresenceSprings[kind]?.position ?? (companionSlots.contains(kind) ? 1.0 : 0.0)
        return Float(max(0.0, min(1.0, raw)))
    }

    private func syncSpaceSlotTransitions(previous: [CompanionSlotKind]) {
        // Build combined display order preserving exiting slots in their former positions
        var combined: [CompanionSlotKind] = []
        let prevOrder = slotTransitionOrder.isEmpty ? previous : slotTransitionOrder
        for kind in prevOrder {
            if !combined.contains(kind) {
                combined.append(kind)
            }
        }
        for kind in companionSlots where !combined.contains(kind) {
            combined.append(kind)
        }
        slotTransitionOrder = combined

        for kind in CompanionSlotKind.allCases {
            var sp = slotPresenceSprings[kind] ?? Spring1D.apple(response: 0.34, dampingFraction: 0.85, initial: 0.0)
            let wantActive = companionSlots.contains(kind)
            if wantActive {
                sp.animate(to: 1.0)
            } else {
                sp.animate(to: 0.0)
            }
            slotPresenceSprings[kind] = sp
        }
        markDirty()
    }

    /// Snaps all companion slot presence springs immediately (used for deterministic captures & benchmarks).
    public func snapSpaceSlotTransitions() {
        for kind in CompanionSlotKind.allCases {
            var sp = slotPresenceSprings[kind] ?? Spring1D.apple(response: 0.34, dampingFraction: 0.85, initial: 0.0)
            sp.snap(to: companionSlots.contains(kind) ? 1.0 : 0.0)
            slotPresenceSprings[kind] = sp
        }
        slotTransitionOrder = companionSlots
    }

    public func recordGpuTime(_ gpuMs: Double) {
        lastGpuTimeMs = gpuMs
        if gpuMs > 0 {
            recentGpuTimesMs.append(gpuMs)
            if recentGpuTimesMs.count > 720 {
                recentGpuTimesMs.removeFirst(recentGpuTimesMs.count - 720)
            }
        }
    }

    public func markDirty() {
        lastActivityWallTime = CFAbsoluteTimeGetCurrent()
        onNeedsDisplay?()
    }

    /// Records genuine user interaction (mouse, keyboard, scroll, tap) for the 60s sleepy wind-down timer
    /// without conflating passive background SSE/space polls with user activity.
    public func noteUserInput(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lastUserInputUptime = uptime
    }

    /// Wakes the display for a passive timer-driven transition (e.g. menu bar clock tick or sleepy wind-down)
    /// WITHOUT resetting `lastUserInputUptime` or shortening a newer genuine-activity grace window.
    public func wakeDisplaySilently() {
        let passiveStamp = CFAbsoluteTimeGetCurrent() - 0.85
        lastActivityWallTime = max(lastActivityWallTime, passiveStamp)
        onNeedsDisplay?()
    }

    public var hasWebSlotOpen: Bool {
        companionSlots.contains(.web)
    }

    public func toggleCompanionSlot(_ kind: CompanionSlotKind) {
        let hadWeb = hasWebSlotOpen
        if let idx = companionSlots.firstIndex(of: kind) {
            companionSlots.remove(at: idx)
            if companionSlots.isEmpty && (expansionSpring.target > 0.5 || expansionSpring.position > 0.05) {
                expansionSpring.animate(to: 0.0)
                skyDeckFanned = false
                deckFanSpring.animate(to: 0.0)
            }
        } else if companionSlots.count < 2 {
            companionSlots.append(kind)
        } else {
            companionSlots[1] = kind
        }
        activeFullscreenSlotIndex = max(0, min(activeFullscreenSlotIndex, max(0, companionSlots.count - 1)))

        if kind == .web && hasWebSlotOpen {
            sceneMode = .webOSR
        } else if kind == .shader && companionSlots.contains(.shader) && !sceneMode.isContinuouslyAnimatedShader {
            sceneMode = .vivid
        } else if kind == .surface && companionSlots.contains(.surface) && !hasWebSlotOpen && !companionSlots.contains(.shader) {
            sceneMode = .nativeSurface
        }

        if hadWeb != hasWebSlotOpen || (kind == .web && hasWebSlotOpen) {
            onWebContentChanged?()
        }
        markDirty()
    }

    public func setPrimarySlot(_ kind: CompanionSlotKind) {
        let hadWeb = hasWebSlotOpen
        companionSlots = [kind]
        activeFullscreenSlotIndex = 0
        switch kind {
        case .web:
            sceneMode = .webOSR
        case .surface:
            sceneMode = .nativeSurface
        case .shader:
            if !sceneMode.isContinuouslyAnimatedShader {
                sceneMode = .vivid
            }
        case .flow, .diffs, .terminal, .settings, .appWindow, .orchestration, .swiftui, .fileViewer:
            if sceneMode.isContinuouslyAnimatedShader {
                sceneMode = .nativeSurface
            }
        }
        if hadWeb != hasWebSlotOpen || kind == .web {
            onWebContentChanged?()
        }
        markDirty()
    }

    public func selectQuestionOption(requestId: String, question: String, option: String) {
        var draft = questionDraftAnswers[requestId] ?? [:]
        let isMulti = pendingRequests
            .first(where: { $0.requestId == requestId })?
            .questions
            .first(where: { $0.question == question })?
            .multiSelect ?? false
        if isMulti {
            var current = (draft[question] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if let existingIdx = current.firstIndex(of: option) {
                current.remove(at: existingIdx)
            } else {
                current.append(option)
            }
            draft[question] = current.joined(separator: ", ")
        } else {
            draft[question] = option
        }
        questionDraftAnswers[requestId] = draft
        markDirty()
    }

    public var allSpringsSettled: Bool {
        let slotsSettled = slotPresenceSprings.values.allSatisfy { $0.isSettled }
        return spaceSummonSpring.isSettled &&
        ambientPillSpring.isSettled &&
        menuBarRevealSpring.isSettled &&
        expansionSpring.isSettled &&
        themeSpring.isSettled &&
        contrastSpring.isSettled &&
        deckFanSpring.isSettled &&
        skyCardsSpring.isSettled &&
        scrollSpring.isSettled &&
        artifactScrollSpring.isSettled &&
        diffScrollSpring.isSettled &&
        fileViewerScrollSpring.isSettled &&
        settingsScrollSpring.isSettled &&
        sidebarScrollSpring.isSettled &&
        orchestrationScrollSpring.isSettled &&
        flowScrollSpring.isSettled &&
        routinesScrollSpring.isSettled &&
        flowBannerSpring.isSettled &&
        workUndoToastSpring.isSettled &&
        sidebarHandleYSpring.isSettled &&
        chatHandleYSpring.isSettled &&
        sidebarHandleFocusSpring.isSettled &&
        chatHandleFocusSpring.isSettled &&
        heroOrbFlightSpring.isSettled &&
        orbTapRecoilSpring.isSettled &&
        voiceModeSpring.isSettled &&
        voiceModePeekSpring.isSettled &&
        compactDrawerSpring.isSettled &&
        skyOrbAnimator.isSettled &&
        controlSprings.isSettled &&
        slotsSettled
    }

    /// True when live dictation has non-empty spoken user words right now.
    public var hasLiveVoiceTranscript: Bool {
        !voiceLiveFinalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !voiceLiveVolatileText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Maps the current live workspace cognitive state, active tools, and optional host-validated agent presence
    /// to a semantic Living Glass Orb projection (semantic `listening` & `needsYou` ALWAYS take top priority).
    public var desiredSkyOrbProjection: LivingOrbProjection {
        resolveSkyOrbState().projection
    }

    /// Unified projection + amplitude resolver shared across Sky Capsule, Empty-Stage Hero, Voice Mode, and `stepSprings`.
    /// Ensures `audioLevel` only feeds projections that actually consume it (`listening`, `progressArc`, or voicing `eyes`)
    /// and never leaks checklist progress ratios as fake voice amplitude into `.thinking` or `.exploring`.
    public func resolveSkyOrbState() -> (projection: LivingOrbProjection, audioLevel: Float) {
        if livePendingCount > 0 || !pendingRequests.isEmpty {
            return (.needsYou, 0)
        }
        if desktopPilotActive {
            return (.listening, voiceAudioLevel)
        }
        if voiceModeActive {
            if hasLiveVoiceTranscript {
                return (.listening, voiceAudioLevel)
            }
            if skyOrbAnimator.isShowcaseRunning {
                return (skyOrbAnimator.projB, skyOrbAnimator.activeBeatProgress ?? 0)
            }
            if isSpeakingReply {
                let level = max(0.20, speakingAudioLevel)
                if skyOrbAnimator.hasSyncedSpeechCue {
                    return (skyOrbAnimator.projB, skyOrbAnimator.activeBeatProgress ?? level)
                }
                return (.listening, level)
            }
            if let agentProj = agentPresenceProjection, elapsedTime < agentPresenceExpiresAt {
                let level = (agentProj == .progressArc) ? (agentPresenceProgress ?? 0) : 0
                return (agentProj, level)
            }
            if livePhase == "working" || livePhase == "starting" {
                return resolveWorkingOrbState(promptOverride: voiceModePendingPromptCaption)
            }
            if voiceRecording && voiceCaptureActive && !voiceModeMuted && voiceModeErrorMessage == nil {
                return (.listening, voiceAudioLevel)
            }
            switch companionIdleStyle {
            case .eyes: return (.eyes, 0)
            case .horizon: return (.calm, 0)
            case .eclipse: return (.lunarEclipse, 0)
            }
        }
        if voiceRecording {
            return (.listening, voiceAudioLevel)
        }
        if isSpeakingReply {
            let level = max(0.20, speakingAudioLevel)
            if skyOrbAnimator.hasSyncedSpeechCue {
                return (skyOrbAnimator.projB, skyOrbAnimator.activeBeatProgress ?? level)
            }
            return (.listening, level)
        }
        if let agentProj = agentPresenceProjection, elapsedTime < agentPresenceExpiresAt {
            let level = (agentProj == .progressArc) ? (agentPresenceProgress ?? 0) : 0
            return (agentProj, level)
        }
        if livePhase == "working" || livePhase == "starting" {
            return resolveWorkingOrbState(promptOverride: nil)
        }
        if ambientPointerHovering || heroCompanionVisible {
            switch companionIdleStyle {
            case .eyes: return (.eyes, 0)
            case .horizon: return (.calm, 0)
            case .eclipse: return (.lunarEclipse, 0)
            }
        }
        switch companionIdleStyle {
        case .eyes, .horizon: return (.calm, 0)
        case .eclipse: return (.lunarEclipse, 0)
        }
    }

    private func resolveWorkingOrbState(promptOverride: String?) -> (projection: LivingOrbProjection, audioLevel: Float) {
        let toolList = liveActiveTools.isEmpty ? activeToolNames : liveActiveTools.map(\.name)
        let toolSummaries = liveActiveTools.isEmpty ? [] : liveActiveTools.map { $0.summary ?? "" }
        let latestPrompt = promptOverride ?? entries.last(where: { $0.kind == "user" })?.text
        let mapped = LivingOrbReflex.workingProjection(
            toolNames: toolList,
            toolSummaries: toolSummaries,
            userPrompt: latestPrompt,
            hasConstellation: activeSessionHasConstellation
        )
        // Explicitly select `.progressArc` with real fresh checklist progress when working through
        // an in-progress plan and no more specialized visual projection (e.g. orchestrating/exploring/converging) took precedence.
        if let freshProgress = activeFreshChecklistProgress,
           (mapped == .eyes || mapped == .thinking || mapped == .progressArc) {
            return (.progressArc, freshProgress)
        }
        if mapped == .progressArc {
            return (.progressArc, activeFreshChecklistProgress ?? 0)
        }
        return (mapped, 0)
    }

    /// Invalidates all in-flight asynchronous on-device affect evaluations and clears any deferred
    /// turn-finish deadline so obsolete turns/errors/sessions/presence cues can never land late.
    public func invalidatePendingAffect() {
        affectContextGeneration &+= 1
        pendingTurnFinishAffectSessionId = nil
        pendingTurnFinishAffectDeadline = 0
        affectDirector.cancel()
    }

    /// Records all currently visible assistant entries as historical turn-boundary IDs so reconnect snapshots
    /// or deferred turn-finish paths can never classify an older reply as the newly completed turn.
    public func recordAssistantTurnBoundary() {
        for entry in entries where entry.kind == "assistant" {
            turnBaselineAssistantIds.insert(entry.id)
        }
    }

    /// Resolves the live audio/progress scalar strictly against the *currently displayed* projection
    /// so task progress never leaks as fake vocal lift/brightness into `.eyes`, `.thinking`, or `.exploring`.
    public func effectiveAudioLevelForDisplayedOrb() -> Float {
        let displayed = skyOrbAnimator.projB
        if let beatProg = skyOrbAnimator.activeBeatProgress {
            return (displayed == .progressArc) ? beatProg : 0
        }
        if displayed == .listening {
            if desktopPilotActive {
                return voiceAudioLevel
            }
            if hasLiveVoiceTranscript || (voiceRecording && !voiceModeActive) {
                return voiceAudioLevel
            }
            if isSpeakingReply {
                return max(0.20, speakingAudioLevel)
            }
            if voiceModeActive && voiceRecording && voiceCaptureActive && !voiceModeMuted && voiceModeErrorMessage == nil {
                return voiceAudioLevel
            }
            return 0
        }
        if displayed == .progressArc {
            if let explicitProgress = agentPresenceProgress, elapsedTime < agentPresenceExpiresAt {
                return explicitProgress
            }
            if (livePhase == "working" || livePhase == "starting"), let fresh = activeFreshChecklistProgress {
                return fresh
            }
            return 0
        }
        if displayed == .eyes {
            // Only drive subtle vocal eye breath when genuinely voicing/listening live
            if hasLiveVoiceTranscript {
                return voiceAudioLevel
            }
            if isSpeakingReply {
                return max(0.18, speakingAudioLevel)
            }
            return 0
        }
        return 0
    }

    /// True while any host-priority or protected companion state (needsYou, voice, explicit presence,
    /// protected showcase, or speech-synced cue) owns the Companion orb.
    private var isCompanionOrbProtected: Bool {
        livePendingCount > 0 || !pendingRequests.isEmpty
            || voiceRecording || isSpeakingReply
            || hasActiveExplicitAgentPresence
            || skyOrbAnimator.isShowcaseRunning || skyOrbAnimator.hasSyncedSpeechCue
    }

    private func resetPokeCombo(includeAlternation: Bool = false) {
        pokeComboCount = 0
        lastPokeUptime = -10
        if includeAlternation {
            pokeEscalationCooldownUntil = -10
            pokeEscalationToggle = false
        }
    }

    /// Applies a host-validated agent presence cue (`set_presence` MCP -> SSE `presence`).
    /// Never allows spoofing `.needsYou` (semantic amber stays strictly host-owned).
    public func applyAgentPresence(
        projection: LivingOrbProjection?,
        emote: LivingOrbEmote?,
        reaction: LivingOrbReaction?,
        progress: Float?,
        durationSeconds: Double
    ) {
        invalidatePendingAffect()
        let clampedDuration = max(0.5, min(15.0, durationSeconds))
        if let reaction {
            // Preserve existing explicit showcase ownership & TTL if replacement is rejected (e.g. during an active showcase).
            if triggerSkyOrbReaction(reaction) {
                resetPokeCombo()
                agentPresenceProjection = nil
                agentPresenceEmote = nil
                agentPresenceProgress = nil
                agentPresenceExpiresAt = 0
                agentPresenceReactionExpiresAt = elapsedTime + clampedDuration
                agentPresenceReactionGen = skyOrbAnimator.choreographyGeneration
            }
            return
        }
        // Security/semantic invariant: agents can never spoof `.needsYou` amber alerts.
        // Also never let stray `set_presence(emote:)` calls overwrite an active showcase or speech-synced walkthrough.
        let safeProj: LivingOrbProjection? = (projection == .needsYou) ? nil : projection
        if safeProj != nil || emote != nil || progress != nil {
            if skyOrbAnimator.isShowcaseRunning || skyOrbAnimator.hasSyncedSpeechCue {
                return
            }
            // Explicit agent presence takes priority over interruptible local poke/affect beats and clears poke combos.
            resetPokeCombo()
            skyOrbAnimator.clearLocalChoreography()
            agentPresenceReactionExpiresAt = 0
            agentPresenceReactionGen = 0
            agentPresenceProjection = safeProj ?? ((emote != nil) ? .eyes : ((progress != nil) ? .progressArc : nil))
            agentPresenceEmote = emote
            agentPresenceProgress = progress.map { max(0.0, min(1.0, $0)) }
            agentPresenceExpiresAt = elapsedTime + clampedDuration
            if let e = emote {
                skyOrbAnimator.setTargetEmote(e)
            }
            markDirty()
        }
    }

    /// Triggers a choreographed multi-beat reaction on the Sky Orb and wakes the compositor cleanly.
    /// Returns `true` when accepted and played; skips protected states (needsYou, voice, showcase) without
    /// injecting head velocity or expression impulses.
    @discardableResult
    public func triggerSkyOrbReaction(_ reaction: LivingOrbReaction) -> Bool {
        invalidatePendingAffect()
        if companionExpressivity == .quiet && !reaction.isProtectedShowcase {
            return false
        }
        let canPlayReaction = !skyOrbAnimator.isShowcaseRunning
            && !skyOrbAnimator.hasSyncedSpeechCue
            && livePendingCount == 0
            && pendingRequests.isEmpty
            && !voiceRecording
            && !isSpeakingReply
        guard canPlayReaction else {
            return false
        }
        // Clear any prior explicit reaction protection so an ordinary reaction never inherits it.
        agentPresenceReactionExpiresAt = 0
        agentPresenceReactionGen = 0
        recordMoodSignal(forReaction: reaction)
        skyOrbAnimator.playReaction(reaction)
        markDirty()
        return true
    }

    /// Purely analytical monotonic mood decay (`tau = 45s`, snaps cleanly to `0` below `0.08`).
    /// Uses `ProcessInfo.processInfo.systemUptime` so mood continues decaying accurately while suspended at 0Hz.
    public func decayedMoodValence(at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Float {
        let age = max(0.0, uptime - companionMoodUpdatedUptime)
        let decayed = companionMoodValence * Float(exp(-age / 45.0))
        return abs(decayed) < 0.08 ? 0 : decayed
    }

    /// Nudges conversational mood valence and appends to the bounded 3-element mood arc.
    public func recordMoodSignal(forEmote emote: LivingOrbEmote, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let base = decayedMoodValence(at: uptime)
        let delta: Float
        switch emote {
        case .love, .amazed, .joyful:          delta = 0.55
        case .happy, .wink:                    delta = 0.35
        case .skeptical, .confused:            delta = -0.40
        case .thinking:                        delta = -0.05
        case .curious, .sleepy, .dizzy, .surprised: delta = 0.0
        }
        if abs(delta) > 0.001 {
            companionMoodValence = max(-1.0, min(1.0, base + delta))
            companionMoodUpdatedUptime = uptime
        }
        let name = LivingOrbAffectDirector.emoteName(emote)
        if recentMoodArc.last != name {
            recentMoodArc.append(name)
            if recentMoodArc.count > 3 {
                recentMoodArc.removeFirst(recentMoodArc.count - 3)
            }
        }
    }

    private func recordMoodSignal(forReaction reaction: LivingOrbReaction) {
        switch reaction {
        case .userThanks:
            recordMoodSignal(forEmote: .love)
        case .turnSuccess, .userAmazed:
            recordMoodSignal(forEmote: .amazed)
        case .taskWink, .userGreeting:
            recordMoodSignal(forEmote: .wink)
        case .turnError, .userSkeptical:
            recordMoodSignal(forEmote: .skeptical)
        case .userFocused:
            recordMoodSignal(forEmote: .thinking)
        default:
            break
        }
    }

    /// Single source of truth for non-choreographed `.eyes` expression (shared by `stepSprings`, `canSuspendTo0Hz`, and `refreshMenuBarClock`).
    /// Yields to explicit `agentPresenceEmote`, shows the contemplative `.thinking` face while working/starting,
    /// winds down gently to `.sleepy` after 60s of genuine user inactivity on Empty-Stage Hero, holds a warm `.happy`
    /// glow briefly after positive breakthroughs, and otherwise settles on `.curious`.
    public func desiredIdleEyeEmote(nowUptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> LivingOrbEmote {
        if agentPresenceProjection != nil && elapsedTime < agentPresenceExpiresAt {
            return agentPresenceEmote ?? .curious
        }
        if livePhase == "working" || livePhase == "starting" {
            return .thinking
        }
        let isQuietIdle = (livePendingCount == 0 && pendingRequests.isEmpty
            && !voiceRecording && !isSpeakingReply && !voiceModeActive)
        if isQuietIdle && heroCompanionVisible && (nowUptime - lastUserInputUptime) >= 60.0 {
            return .sleepy
        }
        if decayedMoodValence(at: nowUptime) >= 0.42 {
            return .happy
        }
        return .curious
    }

    /// Briefly directs the Companion's 3D gaze toward a normalized stage direction (e.g. `+0.72` right when an artifact materializes).
    public func triggerStageGlance(normX: Float, normY: Float, duration: Double = 2.2) {
        let clampedX = CGFloat(max(-0.85, min(0.85, normX)))
        let clampedY = CGFloat(max(-0.55, min(0.55, normY)))
        stageGlanceTarget = CGPoint(x: clampedX, y: clampedY)
        stageGlanceExpiresAt = elapsedTime + max(0.5, min(5.0, duration))
        skyOrbAnimator.setLookTarget(x: Float(clampedX), y: Float(clampedY))
        markDirty()
    }

    /// Glances briefly right toward newly arrived proof/artifacts with a subtle completion nod,
    /// then settles cleanly back to center and 0Hz idle suspension.
    public func triggerProofReadyGlance(duration: Double = 1.6) {
        guard !isCompanionOrbProtected else { return }
        triggerStageGlance(normX: 0.64, normY: 0.08, duration: duration)
        if companionExpressivity != .quiet && skyOrbAnimator.projB == .eyes && !skyOrbAnimator.hasActiveChoreography {
            skyOrbAnimator.applyCuriousHeadCock(direction: 0.7)
        }
    }

    /// Warm serene breathe envelope (`<= 1.2s`) when Flow transitions into Decision Zero ("All clear").
    public func triggerDecisionZeroPulse() {
        guard !isCompanionOrbProtected else { return }
        skyOrbAnimator.expressivity = companionExpressivity
        skyOrbAnimator.triggerDecisionZeroPulse(expressivity: companionExpressivity)
        markDirty()
    }

    /// Gentle empathetic micro-dip envelope (`<= 1.2s`) when a command or build enters an error state.
    public func triggerErrorWince() {
        guard !isCompanionOrbProtected else { return }
        skyOrbAnimator.expressivity = companionExpressivity
        skyOrbAnimator.triggerErrorWince(expressivity: companionExpressivity)
        markDirty()
    }

    /// Converts a pointer-originated window coordinate (flipped AppKit Y) into a normalized
    /// `[-1, 1]` offset (`+Y` up) relative to the last rendered Sky Orb center and diameter.
    public func normalizedOrbPokeOffset(forPointerPoint pt: CGPoint) -> CGPoint? {
        guard let center = lastSkyOrbCenterPt else { return nil }
        let rad = max(10.0, CGFloat(lastSkyOrbSizePt) * 0.5)
        let nx = max(-1.0, min(1.0, (pt.x - center.x) / rad))
        let ny = max(-1.0, min(1.0, -(pt.y - center.y) / rad))
        return CGPoint(x: nx, y: ny)
    }

    /// Tactile direct-click / poke physics on the Companion orb: injects a springy liquid-glass recoil,
    /// escalates playfully on rapid multi-pokes (3 taps -> giggling joyful, 4+ taps -> tickled dizzy/love),
    /// and never overrides host `needsYou`, `listening`, active explicit `set_presence`, or synced voice showcase.
    @discardableResult
    public func pokeCompanionOrb(
        atNormalizedOffset offset: CGPoint? = nil,
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> LivingOrbEmote {
        noteUserInput(at: uptime)
        orbTapRecoilSpring.velocity = -4.2
        orbTapRecoilSpring.animate(to: 0.0)

        if isCompanionOrbProtected {
            resetPokeCombo()
            markDirty()
            return skyOrbAnimator.emoteB
        }

        // In Quiet expressivity mode, keep tactile recoil subtle without unsolicited playful emotes
        if companionExpressivity == .quiet {
            resetPokeCombo()
            if skyOrbAnimator.projB == .eyes {
                skyOrbAnimator.triggerAnticipationBlink()
            }
            markDirty()
            return skyOrbAnimator.emoteB
        }

        // Rapid multi-poke combo tracking (1.8s window)
        if (uptime - lastPokeUptime) <= 1.8 {
            pokeComboCount += 1
        } else {
            pokeComboCount = 1
        }
        lastPokeUptime = uptime

        // Only inject 3D directional head impulse & anticipation blink when the orb is not in a protected state.
        // Pointer clicks pass their exact normalized offset (`+Y` up); VoiceOver/keyboard passes `nil` (gentle upward perk).
        let normOffset: (Float, Float) = offset.map { (Float($0.x), Float($0.y)) } ?? (0, -0.28)
        let impulseIntensity: Float = (pokeComboCount >= 3) ? 1.22 : 1.0
        skyOrbAnimator.applyPokeImpulse(normX: normOffset.0, normY: normOffset.1, intensity: impulseIntensity)

        invalidatePendingAffect()

        let beat: LivingOrbBeat
        if pokeComboCount >= 4 && uptime >= pokeEscalationCooldownUntil {
            pokeComboCount = 0
            pokeEscalationCooldownUntil = uptime + 3.5
            let escalatedEmote: LivingOrbEmote = pokeEscalationToggle ? .love : .dizzy
            pokeEscalationToggle.toggle()
            beat = LivingOrbBeat(
                projection: .eyes,
                emote: escalatedEmote,
                duration: 1.45,
                lookX: 0.0,
                lookY: escalatedEmote == .love ? 0.14 : 0.04
            )
        } else if pokeComboCount == 3 {
            beat = LivingOrbBeat(
                projection: .eyes,
                emote: .joyful,
                duration: 1.25,
                lookX: 0.0,
                lookY: 0.16
            )
        } else {
            let variants: [(LivingOrbProjection, LivingOrbEmote, Float, Float)] = [
                (.eyes, .wink, -0.14, 0.10),
                (.eyes, .joyful, 0.0, 0.16),
                (.raindrop, .curious, 0.0, 0.0),
                (.eyes, .amazed, 0.0, 0.18),
                (.eyes, .happy, 0.12, 0.12)
            ]
            var nextIdx = Int.random(in: 0..<variants.count)
            if nextIdx == lastPokeVariant {
                nextIdx = (nextIdx + 1) % variants.count
            }
            lastPokeVariant = nextIdx
            let pick = variants[nextIdx]
            beat = LivingOrbBeat(
                projection: pick.0,
                emote: pick.1,
                duration: (pick.0 == .raindrop) ? 1.55 : 1.15,
                lookX: pick.2,
                lookY: pick.3
            )
        }
        // Suppress the synchronous expression nod so it never cancels or reverses the directional physical poke recoil.
        skyOrbAnimator.playChoreography([beat], suppressExpressionImpulse: true)
        markDirty()
        return beat.emote
    }

    /// Dispatches an async on-device affect evaluation (`FoundationModels` on macOS 26+ with `< 1 ms` `NLEmbedding` fallback).
    /// Non-blocking, zero cloud, strictly presentation-only; invalidates stale work immediately before throttling.
    public func evaluateAffect(text: String, trigger: LivingOrbAffectTrigger) {
        invalidatePendingAffect()
        guard companionExpressivity != .quiet else { return }
        guard !voiceRecording, !isSpeakingReply, livePendingCount == 0, pendingRequests.isEmpty else { return }
        guard !skyOrbAnimator.isShowcaseRunning, !skyOrbAnimator.hasSyncedSpeechCue else { return }
        let expectedSessionId = activeSessionId
        let capturedGen = affectContextGeneration
        let arcSnapshot = recentMoodArc
        affectDirector.evaluate(text: text, trigger: trigger, recentMoodArc: arcSnapshot) { [weak self] directive in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.affectContextGeneration == capturedGen,
                      self.activeSessionId == expectedSessionId else { return }
                self.applyLocalAffectDirective(directive)
            }
        }
    }

    /// Applies an ephemeral on-device affect cue if no higher-priority runtime state or explicit agent cue is active.
    public func applyLocalAffectDirective(_ directive: LivingOrbAffectDirective) {
        if companionExpressivity == .quiet {
            return
        }
        if livePendingCount > 0 || !pendingRequests.isEmpty || voiceRecording || isSpeakingReply {
            return
        }
        if skyOrbAnimator.isShowcaseRunning || skyOrbAnimator.hasSyncedSpeechCue {
            return
        }
        if hasActiveExplicitAgentPresence {
            return
        }
        lastAffectSource = directive.source
        lastAffectLatencyMs = directive.latencyMs
        recordMoodSignal(forEmote: directive.emote)
        let safeProj = (directive.projection == .needsYou) ? .eyes : directive.projection
        let beat = LivingOrbBeat(
            projection: safeProj,
            emote: directive.emote,
            duration: Float(directive.durationSeconds),
            lookX: directive.lookX,
            lookY: directive.lookY
        )
        skyOrbAnimator.playChoreography([beat])
        markDirty()
    }

    /// Computes `[0.08, 0.98]` task progress strictly from a fresh, in-progress session checklist.
    /// Excludes stale retained checklists (`checklistStale == true`) and already-100%-complete plans,
    /// and deliberately does NOT conflate Goal turn-budget consumption with task completion.
    public var activeFreshChecklistProgress: Float? {
        guard activeSession?.checklistStale != true else { return nil }
        let items = activeChecklist
        guard items.count >= 2 else { return nil }
        let doneCount = items.filter { $0.state == "done" }.count
        let doingCount = items.filter { $0.state == "doing" }.count
        guard (doneCount > 0 || doingCount > 0), doneCount < items.count else { return nil }
        let frac = (Float(doneCount) + 0.35 * Float(doingCount)) / Float(items.count)
        return max(0.08, min(0.98, frac))
    }

    /// Unified audio/progress level feeding the Living Glass Companion across Sky Capsule, Hero, and Voice Mode.
    public var effectiveSkyOrbAudioLevel: Float {
        resolveSkyOrbState().audioLevel
    }

    /// Gently sweeps the Companion's 3D gaze across the composer caret as the user types,
    /// adding a whisper-subtle curious head-cock when a `?` is newly inserted at the caret
    /// (debounced, zero API calls, never fights active pointer hover or protected states).
    public func noteComposerTyping(
        text: String,
        caretUTF16: Int,
        previousText: String = "",
        at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard composerFocused else { return }
        guard !ambientPointerHovering, !wasNearOrbPointer, !isCompanionOrbProtected else {
            return
        }
        if stageGlanceTarget != nil && elapsedTime < stageGlanceExpiresAt {
            return
        }
        if text.isEmpty {
            skyOrbAnimator.setLookTarget(x: 0, y: 0)
            markDirty()
            return
        }
        let newU = Array(text.utf16)
        let oldU = Array(previousText.utf16)
        let pos = max(0, min(newU.count, caretUTF16))
        let charRatio = min(1.0, Float(pos) / 72.0)
        let lookX: Float = heroCompanionVisible ? (-0.26 + 0.52 * charRatio) : (0.24 + 0.24 * charRatio)
        let lookY: Float = heroCompanionVisible ? -0.24 : 0.04
        skyOrbAnimator.setLookTarget(x: lookX, y: lookY)
        // Detect `?` (UTF-16 0x3F) inside the actual changed UTF-16 span right before the caret
        // (works for mid-draft insertions, equal-length `!`->`?` replacements, AND shorter selection replacements,
        // while ignoring unrelated edits on drafts that already ended with `?`).
        var pref = 0
        while pref < oldU.count && pref < newU.count && oldU[pref] == newU[pref] {
            pref += 1
        }
        var suff = 0
        while suff < (oldU.count - pref) && suff < (newU.count - pref)
            && oldU[oldU.count - 1 - suff] == newU[newU.count - 1 - suff] {
            suff += 1
        }
        let changedEnd = newU.count - suff
        let insertedAtCaret = pos > pref && pos <= changedEnd && newU[pos - 1] == 0x3F
        if companionExpressivity != .quiet
            && skyOrbAnimator.projB == .eyes && !skyOrbAnimator.hasActiveChoreography
            && insertedAtCaret && (uptime - lastQuestionCockUptime) >= 1.2 {
            lastQuestionCockUptime = uptime
            skyOrbAnimator.applyCuriousHeadCock(direction: 1.0)
        }
        markDirty()
    }

    /// Re-centers composer-driven gaze on composer blur WITHOUT simulating a pointer exit or clearing `wasNearOrbPointer`.
    public func noteComposerFocusChanged(focused: Bool) {
        guard !focused, !ambientPointerHovering, !wasNearOrbPointer else { return }
        if stageGlanceTarget != nil && elapsedTime < stageGlanceExpiresAt {
            return
        }
        skyOrbAnimator.setLookTarget(x: 0, y: 0)
        markDirty()
    }

    /// Feeds live flipped-point pointer coordinates into the Sky Orb's 3D spherical gaze & shake-reflex springs.
    public func updateSkyOrbPointer(at pt: CGPoint?) {
        guard let pt, let center = lastSkyOrbCenterPt else {
            wasNearOrbPointer = false
            if let glance = stageGlanceTarget, elapsedTime < stageGlanceExpiresAt {
                skyOrbAnimator.setLookTarget(x: Float(glance.x), y: Float(glance.y))
                return
            }
            // Gently glance toward the composer caret when focused & typing
            if composerFocused && !composerText.isEmpty && !isCompanionOrbProtected {
                let caretPos = max(0, min(composerText.utf16.count, composerEditor.selectedNSRange.location))
                let charRatio = min(1.0, Float(caretPos) / 72.0)
                let lookX: Float = heroCompanionVisible ? (-0.26 + 0.52 * charRatio) : (0.24 + 0.24 * charRatio)
                let lookY: Float = heroCompanionVisible ? -0.24 : 0.04
                skyOrbAnimator.setLookTarget(x: lookX, y: lookY)
            } else {
                skyOrbAnimator.setLookTarget(x: 0, y: 0)
            }
            return
        }
        let dx = Float(pt.x - center.x)
        let dy = Float(pt.y - center.y)
        let dist = hypot(dx, dy)
        // Smooth radial normalization (~240pt reach = full 3D head turn; flip Y because AppKit view isFlipped)
        let normX = max(-1.0, min(1.0, dx / 240.0))
        let normY = max(-1.0, min(1.0, -dy / 200.0))
        let nearOrb = dist <= 130.0
        let enteredNearOrb = nearOrb && !wasNearOrbPointer
        wasNearOrbPointer = nearOrb
        // Never allow pointer hover perks or shake-to-dizzy reflexes to hijack protected / explicit agent presence states.
        if isCompanionOrbProtected {
            return
        }
        if companionExpressivity == .quiet {
            skyOrbAnimator.setLookTarget(x: normX, y: normY)
            return
        }
        if enteredNearOrb
            && skyOrbAnimator.projB == .eyes
            && !skyOrbAnimator.hasActiveChoreography {
            skyOrbAnimator.applyHoverPerk(normX: normX)
            markDirty()
        }
        if skyOrbAnimator.recordPointerSample(normX: normX, normY: normY, time: elapsedTime, nearOrb: nearOrb) {
            markDirty()
        }
    }

    /// Applies a full `AppPreferences` snapshot onto live `WorkspaceState` (used on launch and Debug Park/Unpark).
    public func applyPreferences(_ prefs: AppPreferences, immediate: Bool = false) {
        ambientOrbMode = prefs.ambientOrbMode
        ambientAnchorNormX = prefs.ambientAnchorNormX
        ambientAnchorNormY = prefs.ambientAnchorNormY
        ambientOrbPositionsByDisplay = prefs.ambientOrbPositionsByDisplay ?? [:]
        lastAmbientDisplayKey = prefs.lastAmbientDisplayKey
        fiveFingerSpaceGesture = prefs.fiveFingerSpaceGesture
        autoCheckUpdates = prefs.autoCheckUpdates
        allowDesktopMode = prefs.allowDesktopMode
        mlxPointerEnabled = prefs.mlxPointerEnabled
        mlxPointerURL = prefs.mlxPointerURL
        wakeWordEnabled = prefs.wakeWordEnabled
        wakePhrase = prefs.wakePhrase
        voiceAutoSend = prefs.voiceAutoSend
        voiceHoldToTalkEnabled = prefs.voiceHoldToTalkEnabled
        voiceReplyMode = prefs.voiceReplyMode
        voiceReplyPersona = prefs.voiceReplyPersona
        setLightMode(prefs.lightMode, immediate: immediate)
        setPaletteContrast(prefs.paletteContrast, immediate: immediate)
        setCompanionEyeColor(prefs.companionEyeColor)
        companionExpressivity = prefs.companionExpressivity
        companionIdleStyle = prefs.companionIdleStyle
        backdropConfig.style = prefs.backdropStyle
        if let savedEnv = prefs.backdropEnvironment {
            backdropConfig.environment = savedEnv
            hasLocalEnvironmentPreference = true
        } else {
            hasLocalEnvironmentPreference = false
            backdropConfig.environment = .obsidian
        }
        setPresentationMode(prefs.presentationMode, summoned: true, immediate: immediate)
    }

    public var currentPreferences: AppPreferences {
        AppPreferences(
            presentationMode: presentationMode,
            ambientAutoTuck: ambientAutoTuck,
            ambientOrbMode: ambientOrbMode,
            wakeWordEnabled: wakeWordEnabled,
            wakePhrase: wakePhrase,
            voiceAutoSend: voiceAutoSend,
            voiceHoldToTalkEnabled: voiceHoldToTalkEnabled,
            fiveFingerSpaceGesture: fiveFingerSpaceGesture,
            voiceReplyMode: voiceReplyMode,
            voiceReplyPersona: voiceReplyPersona,
            lightMode: lightModeTarget,
            paletteContrast: paletteContrast,
            backdropStyle: backdropConfig.style,
            backdropEnvironment: hasLocalEnvironmentPreference ? backdropConfig.environment : nil,
            ambientAnchorNormX: ambientAnchorNormX,
            ambientAnchorNormY: ambientAnchorNormY,
            ambientOrbPositionsByDisplay: ambientOrbPositionsByDisplay.isEmpty ? nil : ambientOrbPositionsByDisplay,
            lastAmbientDisplayKey: lastAmbientDisplayKey,
            companionEyeColor: companionEyeColor,
            companionVesselFinish: companionVesselFinish,
            companionExpressivity: companionExpressivity,
            companionIdleStyle: companionIdleStyle,
            autoCheckUpdates: autoCheckUpdates,
            allowDesktopMode: allowDesktopMode,
            mlxPointerEnabled: mlxPointerEnabled,
            mlxPointerURL: mlxPointerURL
        )
    }

    /// Returns true if the compositor can safely enter true 0Hz idle suspension right now.
    public var canSuspendTo0Hz: Bool {
        if !allSpringsSettled { return false }
        if livePhase == "working" || livePhase == "starting" { return false }
        if visibleInlineMentions.contains(where: { $0.isRunning }) { return false }
        if companionSlots.contains(.swiftui) && (swiftuiBuildPhase == .compiling || macAppBuildPhase == .compiling) { return false }
        if companionSlots.contains(.settings) {
            switch updateStatus {
            case .checking, .verifying, .installing:
                let trimmedQuery = settingsSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                if SettingsSurfaceView.filteredRows(category: selectedSettingsCategory, query: trimmedQuery)
                    .contains(where: { $0.id == .softwareUpdate }) {
                    return false
                }
            default:
                break
            }
        }
        // Keep 120Hz active for the live coral audio-reactive ring during active recording
        // or while the monumental Voice Mode companion orb is breathing on stage;
        // `.standbyWake` runs off-GPU on the audio thread and intentionally allows 0Hz idle suspension.
        if voiceRecording || voiceModeActive || isSpeakingReply { return false }
        if composerStatusNote != nil && elapsedTime < composerStatusExpiry {
            return false
        }
        if withdrawnBannerItem != nil {
            return false
        }
        if activeWorkUndoToast != nil {
            return false
        }
        if copiedBadgeId != nil && elapsedTime < copiedBadgeExpiry {
            return false
        }
        if agentPresenceProjection != nil && elapsedTime < agentPresenceExpiresAt {
            return false
        }
        if stageGlanceTarget != nil && elapsedTime < stageGlanceExpiresAt {
            return false
        }
        if pendingTurnFinishAffectSessionId != nil && elapsedTime < pendingTurnFinishAffectDeadline {
            return false
        }
        // Never suspend to 0Hz if a choreography beat just expired and the orb hasn't morphed back to desired projection/emote yet
        if !skyOrbAnimator.hasActiveChoreography && !skyOrbAnimator.hasSyncedSpeechCue {
            if skyOrbAnimator.projB != desiredSkyOrbProjection {
                return false
            }
            if skyOrbAnimator.projB == .eyes && skyOrbAnimator.emoteB != desiredIdleEyeEmote() {
                return false
            }
        }
        // Keep living animated backdrops (`Contours` / `Aurora`) drifting smoothly in foreground unless explicitly suspended or collapsed to Ambient Sky
        let inCollapsedAmbientSky = (presentationMode == .osPlane && spaceSummonSpring.target < 0.5 && spaceSummonSpring.position < 0.02)
        if !inCollapsedAmbientSky && !allowLivingBackdropIdleSuspend && backdropConfig.style != .void && backdropConfig.speed > 0.001 {
            return false
        }
        // Keep animating when a continuous GPU shader slot is actually visible
        if companionSlots.contains(.shader) && sceneMode.isContinuouslyAnimatedShader {
            return false
        }
        // Keep 120Hz alive while Constellation is open AND has live motion (actively working orbs or active replay);
        // suspend cleanly to 0Hz idle once springs/replay/orb motion settle — never spin 120Hz purely for static needsYouCount!
        if companionSlots.contains(.orchestration) {
            if orchestrationReplayPlaying { return false }
            if let snap = orchestrationSnapshot, snap.activeCount > 0 {
                return false
            }
        }
        // Require a brief calm settle window after last user input (1.2s)
        let sinceActivity = CFAbsoluteTimeGetCurrent() - lastActivityWallTime
        return sinceActivity >= 1.2
    }

    public var activeSession: SessionItem? {
        if let id = activeSessionId, let found = sessions.first(where: { $0.id == id }) {
            return found
        }
        return sessions.first
    }

    public var activeChecklist: [ChecklistItemModel] {
        activeSession?.checklist ?? []
    }

    /// True when the active thread belongs to a multi-agent lineage (parent, children, blind auditors, or Goal).
    public var activeSessionHasConstellation: Bool {
        if let snap = orchestrationSnapshot, (snap.nodes.count > 1 || snap.goal != nil) {
            return true
        }
        guard let active = activeSession else { return false }
        if active.parentOrReviewId != nil { return true }
        return sessions.contains { $0.parent == active.id || $0.reviewOf == active.id }
    }

    /// Applies a refreshed Space artifact snapshot and, when `autoPresentArtifactId` is supplied
    /// (from an agent-initiated `present_artifact` `event: space`), immediately presents the artifact
    /// on the right stage (ignoring Backdrop config artifacts).
    public func applySpaceSnapshot(
        _ parsed: [SpaceArtifact],
        autoPresentArtifactId: String? = nil,
        sourceSessionId: String? = nil
    ) {
        var snapshotChanged = false
        let parsedBackdrop = parsed.compactMap(BackdropConfig.parse(fromArtifact:)).first
        if let backdrop = parsedBackdrop {
            if backdropConfig != backdrop {
                backdropConfig = backdrop
                snapshotChanged = true
            }
        } else if backdropConfig.sourceArtifactId != nil {
            backdropConfig.sourceArtifactId = nil
            snapshotChanged = true
        }

        if parsed.isEmpty {
            if demoMode {
                if spaceArtifacts.isEmpty {
                    spaceArtifacts = [WorkspaceState.defaultNativeSurface]
                    selectedArtifactId = WorkspaceState.defaultNativeSurface.id
                    snapshotChanged = true
                }
            } else {
                if !spaceArtifacts.isEmpty || selectedArtifactId != nil {
                    spaceArtifacts = []
                    selectedArtifactId = nil
                    snapshotChanged = true
                }
            }
            if snapshotChanged {
                markDirty()
            }
            return
        }

        let prevSelected = selectedArtifact
        let prevSelectedId = selectedArtifactId
        let prevUndo = undoableArtifactEdit
        let prevRevisionsById = Dictionary(uniqueKeysWithValues: spaceArtifacts.map { ($0.id, $0.revision) })
        if spaceArtifacts != parsed {
            snapshotChanged = true
        }
        spaceArtifacts = parsed

        // Surface a quiet transient Undo pill ONLY when an agent live-patches an existing visual/document/surface
        // AND the host confirms an actual restorable snapshot revision (`previousRevision`) exists.
        let editedTargetId = autoPresentArtifactId ?? prevSelected?.id
        if let tid = editedTargetId,
           let nextArt = parsed.first(where: { $0.id == tid }),
           let prevRev = prevRevisionsById[tid],
           (nextArt.kind == "visual" || nextArt.kind == "swiftui" || nextArt.kind == "document" || nextArt.kind == "surface"),
           nextArt.revision > prevRev,
           let snapshotRev = nextArt.previousRevision, snapshotRev >= 1 {
            if pendingUndoArtifactId == tid {
                pendingUndoArtifactId = nil
                undoableArtifactEdit = nil
            } else {
                undoableArtifactEdit = ArtifactUndoState(
                    artifactId: tid,
                    previousRevision: snapshotRev,
                    currentRevision: nextArt.revision
                )
            }
        } else if let curUndo = undoableArtifactEdit {
            let stillValid = parsed.first(where: {
                $0.id == curUndo.artifactId &&
                $0.revision == curUndo.currentRevision &&
                $0.previousRevision == curUndo.previousRevision
            }) != nil
            if !stillValid {
                undoableArtifactEdit = nil
            }
        }

        let sessionMatches = (sourceSessionId == nil || sourceSessionId!.isEmpty || sourceSessionId == activeSessionId)
        if sessionMatches,
           let targetId = autoPresentArtifactId, !targetId.isEmpty,
           let art = parsed.first(where: { $0.id == targetId }),
           BackdropConfig.parse(fromArtifact: art) == nil {
            // Focus ownership & safety invariant (P1-1): NEVER hijack blocking runtime approvals, Settings,
            // modal sheets, Voice Mode, or Orb Quick Menu when an artifact snapshot arrives!
            let hasProtectedOverlay = !pendingRequests.isEmpty
                || livePendingCount > 0
                || companionSlots.contains(.settings)
                || newSessionSheet.isOpen
                || pairHostSheet.isOpen
                || goalLauncherSheet.isOpen
                || voiceModeActive
                || showOrbQuickMenu
            if hasProtectedOverlay {
                if let existing = pendingPeekOffer,
                   ProofSignalKind.fromPendingOfferKind(existing.kind).priorityRank > ProofSignalKind.fromPendingOfferKind(art.kind).priorityRank {
                    markDirty()
                    return
                }
                pendingPeekOffer = (artifactId: art.id, title: art.title, kind: art.kind)
                markDirty()
                return
            }

            let isShowingScratchpad = (
                prevSelected == nil ||
                prevSelected?.id == Self.defaultNativeSurface.id ||
                prevSelected?.title.lowercased().contains("scratchpad") == true
            )
            // Focus ownership invariant: when both companion slots are already occupied and the
            // incoming artifact needs a different slot kind, NEVER clobber `companionSlots[0]`!
            // Surface a quiet dismissible Peek pill (`pendingPeekOffer`) instead.
            let targetSlotKind: CompanionSlotKind? = {
                if art.kind == "swiftui" { return .swiftui }
                if art.kind == "visual" || art.kind == "preview" { return .web }
                if art.kind == "surface" || art.kind == "document" || art.kind == "decision" { return .surface }
                return nil
            }()
            // Focus ownership invariant: NEVER silently clobber an occupied slot or a user's currently open
            // non-scratchpad artifact when a different background artifact arrives — offer a quiet Peek pill instead.
            if let needed = targetSlotKind {
                let isSameArtifact = (selectedArtifactId == art.id) || (needed == .swiftui && selectedSwiftUIArtifactId == art.id)
                let slotAlreadyOccupiedByOtherContent: Bool = {
                    guard companionSlots.contains(needed), !isSameArtifact else { return false }
                    if needed == .surface && isShowingScratchpad { return false }
                    return true
                }()
                let canReplaceScratchpad = (needed == .web && companionSlots.contains(.surface) && isShowingScratchpad)
                let wouldOverflowSlots = !companionSlots.contains(needed) && companionSlots.count >= 2 && !canReplaceScratchpad
                if wouldOverflowSlots || slotAlreadyOccupiedByOtherContent {
                    if let existing = pendingPeekOffer,
                       ProofSignalKind.fromPendingOfferKind(existing.kind).priorityRank > ProofSignalKind.fromPendingOfferKind(art.kind).priorityRank {
                        markDirty()
                        return
                    }
                    pendingPeekOffer = (artifactId: art.id, title: art.title, kind: art.kind)
                    triggerProofReadyGlance()
                    markDirty()
                    return
                }
            }

            selectedArtifactId = art.id
            if pendingPeekOffer?.artifactId == art.id {
                pendingPeekOffer = nil
            }
            // Finite proof-ready glance + completion nod toward the newly materialized artifact
            triggerProofReadyGlance()
            if undoableArtifactEdit?.artifactId != art.id {
                undoableArtifactEdit = nil
            }
            artifactScrollSpring.snap(to: 0)
            artifactScrollY = 0

            if art.kind == "swiftui" {
                selectedSwiftUIArtifactId = art.id
                swiftuiPreviewMode = .artifact
                swiftuiScrollY = 0
                if !companionSlots.contains(.swiftui) {
                    if companionSlots.isEmpty {
                        companionSlots = [.swiftui]
                        activeFullscreenSlotIndex = 0
                    } else {
                        companionSlots.append(.swiftui)
                        activeFullscreenSlotIndex = companionSlots.count - 1
                    }
                } else if let idx = companionSlots.firstIndex(of: .swiftui) {
                    activeFullscreenSlotIndex = idx
                }
            } else if art.kind == "visual" || art.kind == "preview" {
                if !companionSlots.contains(.web) {
                    if companionSlots.isEmpty || (companionSlots == [.surface] && isShowingScratchpad) {
                        companionSlots = [.web]
                        activeFullscreenSlotIndex = 0
                    } else if let surfIdx = companionSlots.firstIndex(of: .surface), isShowingScratchpad {
                        companionSlots[surfIdx] = .web
                        activeFullscreenSlotIndex = surfIdx
                    } else {
                        companionSlots.append(.web)
                        activeFullscreenSlotIndex = companionSlots.count - 1
                    }
                } else if let webIdx = companionSlots.firstIndex(of: .web) {
                    activeFullscreenSlotIndex = webIdx
                }
                sceneMode = .webOSR
                onWebContentChanged?()
                onArtifactPresented?(art)
                markDirty()
                return
            } else if art.kind == "surface" || art.kind == "document" || art.kind == "decision" {
                if !companionSlots.contains(.surface) {
                    if companionSlots.isEmpty {
                        companionSlots = [.surface]
                        activeFullscreenSlotIndex = 0
                    } else {
                        companionSlots.append(.surface)
                        activeFullscreenSlotIndex = companionSlots.count - 1
                    }
                } else if let surfIdx = companionSlots.firstIndex(of: .surface) {
                    activeFullscreenSlotIndex = surfIdx
                }
                sceneMode = .nativeSurface
                onArtifactPresented?(art)
                markDirty()
                return
            }
        }

        if selectedArtifactId == nil || !parsed.contains(where: { $0.id == selectedArtifactId }) {
            let preferredNative = parsed.first(where: {
                ($0.kind == "surface" || $0.kind == "document" || $0.kind == "decision") &&
                BackdropConfig.parse(fromArtifact: $0) == nil
            })
            selectedArtifactId = preferredNative?.id ?? parsed.first(where: { BackdropConfig.parse(fromArtifact: $0) == nil })?.id ?? parsed.first?.id
        }
        let nextSelected = selectedArtifact
        if hasWebSlotOpen,
           let next = nextSelected,
           (next.kind == "visual" || next.kind == "preview"),
           (prevSelected?.id != next.id || prevSelected?.updatedAt != next.updatedAt || prevSelected?.content != next.content) {
            onWebContentChanged?()
            snapshotChanged = true
        }
        if snapshotChanged || selectedArtifactId != prevSelectedId || undoableArtifactEdit != prevUndo {
            markDirty()
        }
    }

    public var selectedArtifact: SpaceArtifact? {
        if let id = selectedArtifactId, let found = spaceArtifacts.first(where: { $0.id == id }) {
            return found
        }
        return spaceArtifacts.first(where: { $0.kind == "surface" || $0.kind == "document" }) ?? spaceArtifacts.first
    }

    public var isFullscreenTarget: Bool {
        expansionSpring.target > 0.5
    }

    public var isSummonedTarget: Bool {
        presentationMode == .window || spaceSummonSpring.target > 0.5
    }

    public var isAmbientSkyMode: Bool {
        presentationMode == .osPlane && spaceSummonSpring.position < 0.5
    }

    public var wantsAmbientPillExpanded: Bool {
        if presentationMode == .window || isSummonedTarget {
            return true
        }
        if isRepositioningAmbientOrb && ambientOrbMode != .alwaysBar {
            return false
        }
        let hoverExpands = (ambientOrbMode == .autoTuck) && ambientPointerHovering
        return ambientOrbMode == .alwaysBar
            || hoverExpands
            || ambientDialogueOpen
            || composerFocused
            || !composerEditor.isEmpty
            || !pendingAttachments.isEmpty
            || !pendingRequests.isEmpty
            || desktopPilotActive
            || (voiceModeActive ? (hasLiveVoiceTranscript || isSpeakingReply || voiceModeErrorMessage != nil) : voiceRecording)
    }

    public func syncAmbientPillSpring(immediate: Bool = false) {
        let target: Double = wantsAmbientPillExpanded ? 1.0 : 0.0
        if immediate {
            ambientPillSpring.snap(to: target)
        } else if abs(ambientPillSpring.target - target) > 0.001 {
            ambientPillSpring.animate(to: target)
            markDirty()
        }
    }

    private static let menuBarClockFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "EEE HH:mm"
        return fmt
    }()

    public static func formatMenuBarClock(date: Date = Date(), timeZone: TimeZone = .current) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = timeZone
        fmt.dateFormat = "EEE HH:mm"
        return fmt.string(from: date)
    }

    public var wantsMenuBarVisible: Bool {
        guard isSummonedTarget else { return false }
        return menuBarPointerHovering || menuBarPinnedOpen || menuBarKeyboardPinned || needsPairing
    }

    public func syncMenuBarSpring(immediate: Bool = false, date: Date = Date()) {
        let target: Double = wantsMenuBarVisible ? 1.0 : 0.0
        let transitioning = abs(menuBarRevealSpring.target - target) > 0.001
        if target > 0.5 && (immediate || transitioning) {
            menuBarClockText = Self.menuBarClockFormatter.string(from: date)
        }
        if immediate {
            menuBarRevealSpring.snap(to: target)
        } else if transitioning {
            menuBarRevealSpring.animate(to: target)
            markDirty()
        }
    }

    public func refreshMenuBarClock(date: Date = Date()) {
        let next = Self.menuBarClockFormatter.string(from: date)
        if next != menuBarClockText {
            menuBarClockText = next
            if menuBarRevealSpring.position > 0.02 || menuBarRevealSpring.target > 0.5 {
                wakeDisplaySilently()
            }
        }
        // Coalesced low-power 15s check: gracefully wind Empty-Stage Hero eyes down to `.sleepy`
        // after 60s of inactivity (or relax warm mood back to `.curious`), waking only for the ~0.35s morph.
        if !skyOrbAnimator.hasActiveChoreography && !skyOrbAnimator.hasSyncedSpeechCue
            && skyOrbAnimator.projB == .eyes {
            let targetIdleEmote = desiredIdleEyeEmote()
            if skyOrbAnimator.emoteB != targetIdleEmote {
                skyOrbAnimator.setTargetEmote(targetIdleEmote)
                wakeDisplaySilently()
            }
        }
    }

    public func setPresentationMode(_ mode: WindowPresentationMode, summoned: Bool = true, immediate: Bool = false) {
        presentationMode = mode
        let target: Double = (mode == .window || summoned) ? 1.0 : 0.0
        if target > 0.5 {
            ambientDialogueOpen = false
        }
        if immediate {
            spaceSummonSpring.snap(to: target)
        } else {
            spaceSummonSpring.animate(to: target)
        }
        syncAmbientPillSpring(immediate: immediate)
        markDirty()
    }

    public func toggleSpaceSummon(immediate: Bool = false) {
        if presentationMode == .window {
            setPresentationMode(.osPlane, summoned: true, immediate: immediate)
            return
        }
        let nextTarget: Double = spaceSummonSpring.target > 0.5 ? 0.0 : 1.0
        if nextTarget > 0.5 {
            ambientDialogueOpen = false
        }
        if immediate {
            spaceSummonSpring.snap(to: nextTarget)
        } else {
            spaceSummonSpring.animate(to: nextTarget)
        }
        syncAmbientPillSpring(immediate: immediate)
        markDirty()
    }

    public func toggleFullscreen() {
        let next = expansionSpring.target < 0.5 ? 1.0 : 0.0
        expansionSpring.animate(to: next)
        if next > 0.5 {
            skyCardsVisible = true
            skyCardsSpring.animate(to: 1.0)
        } else {
            skyDeckFanned = false
            deckFanSpring.animate(to: 0.0)
        }
        markDirty()
    }

    public func setFullscreen(_ full: Bool, immediate: Bool = false) {
        let target = full ? 1.0 : 0.0
        if immediate {
            expansionSpring.snap(to: target)
        } else {
            expansionSpring.animate(to: target)
        }
        if !full {
            skyDeckFanned = false
            if immediate { deckFanSpring.snap(to: 0.0) } else { deckFanSpring.animate(to: 0.0) }
        }
        markDirty()
    }

    public func toggleTheme() {
        lightModeTarget.toggle()
        themeSpring.animate(to: lightModeTarget ? 1.0 : 0.0)
        markDirty()
    }

    public func setLightMode(_ light: Bool, immediate: Bool = false) {
        lightModeTarget = light
        if immediate {
            themeSpring.snap(to: light ? 1.0 : 0.0)
        } else {
            themeSpring.animate(to: light ? 1.0 : 0.0)
        }
        markDirty()
    }

    public func setPaletteContrast(_ contrast: PaletteContrast, immediate: Bool = false) {
        paletteContrast = contrast
        if immediate {
            contrastSpring.snap(to: Double(contrast.factor))
        } else {
            contrastSpring.animate(to: Double(contrast.factor))
        }
        markDirty()
    }

    public func toggleDeckFan() {
        skyDeckFanned.toggle()
        deckFanSpring.animate(to: skyDeckFanned ? 1.0 : 0.0)
        markDirty()
    }

    public func toggleSkyCards() {
        skyCardsVisible.toggle()
        skyCardsSpring.animate(to: skyCardsVisible ? 1.0 : 0.0)
        if !skyCardsVisible {
            skyDeckFanned = false
            deckFanSpring.animate(to: 0.0)
        }
        markDirty()
    }

    public func selectScene(_ mode: ArtifactSceneMode) {
        let hadWeb = hasWebSlotOpen
        sceneMode = mode
        switch mode {
        case .webOSR:
            if !companionSlots.contains(.web) {
                if companionSlots.isEmpty {
                    companionSlots = [.web]
                } else {
                    companionSlots[0] = .web
                }
            }
        case .nativeSurface:
            if !companionSlots.contains(.surface) {
                if companionSlots.isEmpty {
                    companionSlots = [.surface]
                } else {
                    companionSlots[0] = .surface
                }
            }
        case .vivid, .white, .dark, .quad:
            if !companionSlots.contains(.shader) {
                if companionSlots.isEmpty {
                    companionSlots = [.shader]
                } else {
                    companionSlots[0] = .shader
                }
            }
        }
        if hadWeb != hasWebSlotOpen || mode == .webOSR {
            onWebContentChanged?()
        }
        markDirty()
    }

    public func selectArtifact(_ id: String) {
        let hadWeb = hasWebSlotOpen
        selectedArtifactId = id
        if undoableArtifactEdit?.artifactId != id {
            undoableArtifactEdit = nil
        }
        artifactScrollSpring.snap(to: 0)
        artifactScrollY = 0
        if let art = spaceArtifacts.first(where: { $0.id == id }) {
            if art.kind == "swiftui" {
                selectedSwiftUIArtifactId = art.id
                swiftuiPreviewMode = .artifact
                swiftuiScrollY = 0
                if !companionSlots.contains(.swiftui) {
                    if companionSlots.isEmpty {
                        companionSlots = [.swiftui]
                        activeFullscreenSlotIndex = 0
                    } else if companionSlots.count < 2 {
                        companionSlots.append(.swiftui)
                        activeFullscreenSlotIndex = companionSlots.count - 1
                    } else {
                        companionSlots[0] = .swiftui
                        activeFullscreenSlotIndex = 0
                    }
                } else if let idx = companionSlots.firstIndex(of: .swiftui) {
                    activeFullscreenSlotIndex = idx
                }
            } else if art.kind == "visual" || art.kind == "preview" {
                sceneMode = .webOSR
                if !companionSlots.contains(.web) {
                    if companionSlots.isEmpty {
                        companionSlots = [.web]
                    } else {
                        companionSlots[0] = .web
                    }
                }
                onWebContentChanged?()
            } else {
                sceneMode = .nativeSurface
                if !companionSlots.contains(.surface) {
                    if companionSlots.isEmpty {
                        companionSlots = [.surface]
                    } else {
                        companionSlots[0] = .surface
                    }
                }
                if hadWeb != hasWebSlotOpen {
                    onWebContentChanged?()
                }
            }
        }
        markDirty()
    }

    public func stepSprings(dt: Double) {
        elapsedTime += dt
        syncAmbientPillSpring(immediate: false)
        syncMenuBarSpring(immediate: false)
        spaceSummonSpring.step(dt: dt)
        ambientPillSpring.step(dt: dt)
        menuBarRevealSpring.step(dt: dt)
        expansionSpring.step(dt: dt)
        themeSpring.step(dt: dt)
        contrastSpring.step(dt: dt)
        deckFanSpring.step(dt: dt)
        skyCardsSpring.step(dt: dt)
        scrollSpring.step(dt: dt)
        artifactScrollSpring.step(dt: dt)
        diffScrollSpring.step(dt: dt)
        fileViewerScrollSpring.step(dt: dt)
        settingsScrollSpring.step(dt: dt)
        sidebarScrollSpring.step(dt: dt)
        orchestrationScrollSpring.step(dt: dt)
        flowScrollSpring.step(dt: dt)
        routinesScrollSpring.step(dt: dt)
        if let banner = withdrawnBannerItem {
            if elapsedTime - banner.shownAt >= 2.4 && flowBannerSpring.target > 0.5 {
                flowBannerSpring.animate(to: 0.0)
            }
            flowBannerSpring.step(dt: dt)
            if flowBannerSpring.target < 0.1 && flowBannerSpring.position < 0.02 && flowBannerSpring.isSettled {
                withdrawnBannerItem = nil
                flowBannerSpring.snap(to: 0.0)
            }
        } else {
            flowBannerSpring.step(dt: dt)
        }
        if let toast = activeWorkUndoToast {
            if elapsedTime >= toast.expiresAt && workUndoToastSpring.target > 0.5 {
                workUndoToastSpring.animate(to: 0.0)
            }
            workUndoToastSpring.step(dt: dt)
            if workUndoToastSpring.target < 0.1 && workUndoToastSpring.position < 0.02 && workUndoToastSpring.isSettled {
                activeWorkUndoToast = nil
                workUndoToastSpring.snap(to: 0.0)
            }
        } else {
            workUndoToastSpring.step(dt: dt)
        }
        if orchestrationReplayPlaying, let snap = orchestrationSnapshot, !snap.events.isEmpty {
            if elapsedTime >= orchestrationReplayAdvanceAt {
                let current = orchestrationReplayStep ?? -1
                let next = current + 1
                if next >= snap.events.count {
                    orchestrationReplayStep = nil
                    orchestrationReplayPlaying = false
                } else {
                    orchestrationReplayStep = next
                    if let focus = snap.events[next].toSession ?? snap.events[next].fromSession {
                        selectedOrchestrationNodeId = focus
                    }
                    orchestrationReplayAdvanceAt = elapsedTime + 2.4
                }
            }
        }
        sidebarHandleYSpring.step(dt: dt)
        chatHandleYSpring.step(dt: dt)
        sidebarHandleFocusSpring.step(dt: dt)
        chatHandleFocusSpring.step(dt: dt)
        let wantsHeroFlight = heroCompanionVisible
            && !voiceModeActive
            && pendingRequests.isEmpty
            && livePendingCount == 0
            && expansionSpring.target < 0.5
            && isSummonedTarget
            && heroOrbAnchorRectPt.width > 1
        let heroFlightTarget: Double = wantsHeroFlight ? 1.0 : 0.0
        if abs(heroOrbFlightSpring.target - heroFlightTarget) > 0.001 {
            heroOrbFlightSpring.animate(to: heroFlightTarget)
        }
        heroOrbFlightSpring.step(dt: dt)
        orbTapRecoilSpring.step(dt: dt)
        voiceModeSpring.step(dt: dt)
        syncVoiceModePeekSpring()
        voiceModePeekSpring.step(dt: dt)
        compactDrawerSpring.step(dt: dt)
        controlSprings.step(dt: Float(dt), reduceMotion: reduceMotionEnabled)
        if stageGlanceTarget != nil && elapsedTime >= stageGlanceExpiresAt {
            stageGlanceTarget = nil
            stageGlanceExpiresAt = 0
            if !ambientPointerHovering {
                skyOrbAnimator.setLookTarget(x: 0, y: 0)
            }
        }
        if agentPresenceProjection != nil && elapsedTime >= agentPresenceExpiresAt {
            agentPresenceProjection = nil
            agentPresenceEmote = nil
            agentPresenceProgress = nil
            agentPresenceExpiresAt = 0
        }
        if agentPresenceReactionGen != 0 {
            let sameOrigin = (skyOrbAnimator.choreographyGeneration == agentPresenceReactionGen)
            if !sameOrigin || !skyOrbAnimator.hasActiveChoreography {
                agentPresenceReactionExpiresAt = 0
                agentPresenceReactionGen = 0
            } else if elapsedTime >= agentPresenceReactionExpiresAt {
                // Enforce the explicit `set_presence(reaction:, durationMs:)` TTL by terminating originating playback cleanly.
                skyOrbAnimator.clearChoreography()
                agentPresenceReactionExpiresAt = 0
                agentPresenceReactionGen = 0
            }
        }
        if let pendingSid = pendingTurnFinishAffectSessionId, elapsedTime >= pendingTurnFinishAffectDeadline {
            pendingTurnFinishAffectSessionId = nil
            pendingTurnFinishAffectDeadline = 0
            if pendingSid == activeSessionId
                && livePhase != "working" && livePhase != "starting"
                && pendingRequests.isEmpty && liveError == nil
                && !hasActiveExplicitAgentPresence {
                triggerSkyOrbReaction(.turnSuccess)
            }
        }
        let resolvedOrb = resolveSkyOrbState()
        if isCompanionOrbProtected && pokeComboCount > 0 {
            resetPokeCombo()
        }
        skyOrbAnimator.setTargetProjection(resolvedOrb.projection)
        skyOrbAnimator.step(dt: dt, audioLevel: effectiveAudioLevelForDisplayedOrb())
        // Reconcile immediately after step so an expiring choreography beat starts morphing back
        // on the very same frame and can never suspend to 0Hz stuck on the expired projection or emote.
        if !skyOrbAnimator.hasActiveChoreography && !skyOrbAnimator.hasSyncedSpeechCue {
            if skyOrbAnimator.projB != resolvedOrb.projection {
                skyOrbAnimator.setTargetProjection(resolvedOrb.projection)
            }
            if skyOrbAnimator.projB == .eyes {
                let idleEmote = desiredIdleEyeEmote()
                if skyOrbAnimator.emoteB != idleEmote {
                    skyOrbAnimator.setTargetEmote(idleEmote)
                }
            }
        }
        for kind in CompanionSlotKind.allCases {
            if var sp = slotPresenceSprings[kind] {
                sp.step(dt: dt)
                slotPresenceSprings[kind] = sp
            }
        }
        // Prune fully exited companion slots once their spring has settled near 0
        if slotTransitionOrder.count != companionSlots.count || slotTransitionOrder != companionSlots {
            slotTransitionOrder.removeAll { kind in
                if companionSlots.contains(kind) { return false }
                let sp = slotPresenceSprings[kind]
                return (sp?.position ?? 0) < 0.015 && (sp?.isSettled ?? true)
            }
            if slotTransitionOrder.isEmpty && !companionSlots.isEmpty {
                slotTransitionOrder = companionSlots
            }
        }
        threadScrollY = max(0, min(threadMaxScrollY, scrollSpring.position))
        artifactScrollY = max(0, min(artifactMaxScrollY, artifactScrollSpring.position))
        diffScrollY = max(0, min(diffMaxScrollY, diffScrollSpring.position))
        fileViewerScrollY = max(0, min(fileViewerMaxScrollY, fileViewerScrollSpring.position))
        settingsScrollY = max(0, min(settingsMaxScrollY, settingsScrollSpring.position))
        sidebarScrollY = max(0, min(sidebarMaxScrollY, sidebarScrollSpring.position))
        orchestrationScrollY = max(0, min(orchestrationMaxScrollY, orchestrationScrollSpring.position))
        flowScrollY = max(0, min(flowMaxScrollY, flowScrollSpring.position))
        routinesScrollY = max(0, min(routinesMaxScrollY, routinesScrollSpring.position))
    }

    /// Extracts the latest 1–2 turns for the Wallet-style Sky Turn Card Deck in O(recent entries)
    /// without running Markdown regex normalization across historical turns.
    public func skyTurnCards() -> [SkyTurnCardModel] {
        // Scan backwards to find the start of the last 2 user turns so long conversations stay O(1) per frame!
        var userTurnsFound = 0
        var startIdx = 0
        for idx in stride(from: entries.count - 1, through: 0, by: -1) {
            if entries[idx].kind == "user" {
                userTurnsFound += 1
                startIdx = idx
                if userTurnsFound >= 2 {
                    break
                }
            }
        }

        var turns: [SkyTurnCardModel] = []
        var currentPrompt: String? = nil
        var currentReplyParts: [String] = []
        var currentTools: [String] = []
        var currentId = "turn-0"

        if userTurnsFound > 0 {
            for idx in startIdx..<entries.count {
                let entry = entries[idx]
                if entry.kind == "user" {
                    if let p = currentPrompt {
                        turns.append(SkyTurnCardModel(
                            id: currentId,
                            prompt: SuperspaceClient.stripVoiceContextTag(p),
                            reply: MarkdownParser.cleanInlineMarkdown(currentReplyParts.joined(separator: "\n\n")),
                            tools: currentTools,
                            streaming: false
                        ))
                    }
                    currentPrompt = entry.text
                    currentReplyParts = []
                    currentTools = []
                    currentId = entry.id
                } else if entry.kind == "assistant" {
                    currentReplyParts.append(entry.text)
                } else if entry.kind == "tool", let tName = entry.toolName {
                    if !currentTools.contains(tName) {
                        currentTools.append(tName)
                    }
                }
            }
        }

        let isTurnWorking = (livePhase == "working" || livePhase == "starting")
        let pendingVoicePrompt = voiceModePendingPromptCaption?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPendingVoicePrompt = (pendingVoicePrompt?.isEmpty == false)
        let liveStreaming = (livePartialText != nil && !(livePartialText ?? "").isEmpty) || isTurnWorking || hasPendingVoicePrompt
        let liveToolNames = liveActiveTools.map(\.name)
        let combinedActiveTools = Array(Set(activeToolNames + liveToolNames)).sorted()
        let activeToolSummary: String? = {
            if let lastTool = liveActiveTools.last {
                if let summary = lastTool.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                    return summary
                }
                let clean = lastTool.name
                    .replacingOccurrences(of: "mcp__superspace__", with: "")
                    .replacingOccurrences(of: "_", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty {
                    return "Running \(clean)…"
                }
            }
            return nil
        }()

        if let p = currentPrompt {
            let cleanPrompt = SuperspaceClient.stripVoiceContextTag(p)
            if hasPendingVoicePrompt, let pendingPrompt = pendingVoicePrompt {
                turns.append(SkyTurnCardModel(
                    id: currentId,
                    prompt: cleanPrompt,
                    reply: MarkdownParser.cleanInlineMarkdown(currentReplyParts.joined(separator: "\n\n")),
                    tools: currentTools,
                    streaming: false
                ))
                turns.append(SkyTurnCardModel(
                    id: "pending-voice-turn",
                    prompt: pendingPrompt,
                    reply: activeToolSummary ?? "Thinking…",
                    tools: combinedActiveTools,
                    streaming: true
                ))
            } else {
                var reply = currentReplyParts.joined(separator: "\n\n")
                if let partial = livePartialText, !partial.isEmpty {
                    reply = reply.isEmpty ? partial : "\(reply)\n\n\(partial)"
                } else if reply.isEmpty && isTurnWorking {
                    if let toolDesc = activeToolSummary {
                        reply = toolDesc
                    } else if let thought = liveThoughtPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !thought.isEmpty {
                        reply = thought
                    } else if livePhase == "working",
                              let glance = activeSession?.glance?.trimmingCharacters(in: .whitespacesAndNewlines),
                              !glance.isEmpty {
                        reply = glance
                    } else {
                        reply = "Thinking…"
                    }
                }
                let mergedTools = Array(Set(currentTools + combinedActiveTools)).sorted()
                turns.append(SkyTurnCardModel(
                    id: currentId,
                    prompt: cleanPrompt,
                    reply: MarkdownParser.cleanInlineMarkdown(reply),
                    tools: mergedTools,
                    streaming: liveStreaming
                ))
            }
        } else if hasPendingVoicePrompt, let pendingPrompt = pendingVoicePrompt {
            turns.append(SkyTurnCardModel(
                id: "pending-voice-turn",
                prompt: pendingPrompt,
                reply: activeToolSummary ?? "Thinking…",
                tools: combinedActiveTools,
                streaming: true
            ))
        } else if let s = activeSession {
            let fallbackReply: String
            if let partial = livePartialText, !partial.isEmpty {
                fallbackReply = partial
            } else if isTurnWorking {
                fallbackReply = activeToolSummary ?? "Thinking…"
            } else {
                fallbackReply = s.outcome ?? s.glance ?? "Connected to Superspace session."
            }
            turns.append(SkyTurnCardModel(
                id: s.id,
                prompt: s.title,
                reply: MarkdownParser.cleanInlineMarkdown(fallbackReply),
                tools: combinedActiveTools,
                streaming: liveStreaming
            ))
        }

        if turns.isEmpty {
            guard demoMode else { return [] }
            return [
                SkyTurnCardModel(
                    id: "demo-prev",
                    prompt: "Audit 120Hz frame pacing and Chromium IOSurface bridge",
                    reply: "Dual-Kawase quarter-res blur + hardware dfdx Contours cut GPU frame time below 2.5ms p99 while sampling real Chromium GPU pixels.",
                    tools: ["Metal", "IOSurface"],
                    streaming: false
                ),
                SkyTurnCardModel(
                    id: "demo-front",
                    prompt: "Pinch the artifact tile or press ⌘↵ to test live Sky morph",
                    reply: "Sky Smoke dynamically clamps real framebuffer luminance behind floating cards — even over live interactive Chromium HTML/DOM pixels.",
                    tools: ["ChromiumOSR", "SkyGlass"],
                    streaming: false
                )
            ]
        }

        return Array(turns.suffix(2))
    }

    public func recordTelemetry(frameIntervalMs: Double, gpuMs: Double) {
        lastFrameIntervalMs = frameIntervalMs
        recentFrameIntervalsMs.append(frameIntervalMs)
        if recentFrameIntervalsMs.count > 720 {
            recentFrameIntervalsMs.removeFirst(recentFrameIntervalsMs.count - 720)
        }
        if gpuMs > 0 {
            lastGpuTimeMs = gpuMs
        }
    }

    public func recordPresentedInterval(_ ms: Double) {
        guard ms > 1.0 && ms < 200.0 else { return }
        lastPresentedIntervalMs = ms
        recentPresentedIntervalsMs.append(ms)
        if recentPresentedIntervalsMs.count > 720 {
            recentPresentedIntervalsMs.removeFirst(recentPresentedIntervalsMs.count - 720)
        }
    }

    /// Built-in Tier-1 Native Surface payload displayed when the connected Space has no `surface` artifacts yet.
    public static let defaultNativeSurface = SpaceArtifact(
        id: "builtin-surface",
        kind: "surface",
        title: "Workspace Overview",
        content: "",
        sessionId: nil,
        updatedAt: 0,
        surfacePayload: NativeSurfacePayload(
            subtitle: "Zero-DOM Tier-1 Surface rendered natively via Metal + CoreText",
            blocks: [
                .metrics(title: "Frame Budget (120Hz ProMotion)", items: [
                    NativeSurfaceMetric(label: "Target Budget", value: "8.33 ms", delta: "120 Hz", tone: "accent"),
                    NativeSurfaceMetric(label: "Web Bridge", value: "IOSurface", delta: "On-demand 0 MB", tone: "good"),
                    NativeSurfaceMetric(label: "Idle Power", value: "0 Hz", delta: "Damage-driven", tone: "good")
                ]),
                .bars(title: "Pipeline Pass Breakdown", items: [
                    NativeSurfaceBar(label: "Pass 0A · Contours (30Hz cached, dfdx)", value: 0.35, maxVal: 2.5, display: "~0.35 ms", tone: "accent"),
                    NativeSurfaceBar(label: "Pass 0B · Squircle / IOSurface Tile", value: 0.28, maxVal: 2.5, display: "~0.28 ms", tone: "good"),
                    NativeSurfaceBar(label: "Pass 1–2 · Kawase Half→Quarter→Eighth", value: 0.42, maxVal: 2.5, display: "~0.42 ms", tone: "accent"),
                    NativeSurfaceBar(label: "Pass 3 · Z-Layered Sky Glass + Text", value: 0.38, maxVal: 2.5, display: "~0.38 ms", tone: "good")
                ]),
                .compare(title: "Rendering Architecture Comparison", columns: ["Blur Over Web", "Idle Hz", "Pinch Morph"], rows: [
                    NativeSurfaceCompareRow(label: "Electron DOM", cells: ["OOPIF Wall", "15-60 Hz", "FLIP Transform"]),
                    NativeSurfaceCompareRow(label: "WKWebView", cells: ["CALayerHost Wall", "0 Hz", "Remount Flash"]),
                    NativeSurfaceCompareRow(label: "Metal + OSR", cells: ["Real IOSurface", "0 Hz", "120Hz SDF Spring"])
                ]),
                .steps(title: "Prototype Verification Gates", items: [
                    NativeSurfaceStep(title: "Cut GPU p99 below 2.5ms + 0Hz idle suspension", detail: "Scissored Kawase bands, dfdx Contours, tight artifact quad", status: "done"),
                    NativeSurfaceStep(title: "Zero-copy Chromium GPU IOSurface -> MTLTexture", detail: "On-demand Mach port IPC + real Sky Smoke blur over live HTML/DOM", status: "done"),
                    NativeSurfaceStep(title: "Native Markdown chat + Diffs + Terminal PTY", detail: "Syntax highlighting, VT100 forkpty, cross-block selection, ⌘F", status: "done")
                ]),
                .code(title: "Scissored Dual-Kawase Glass Pass", language: "swift", lines: [
                    "if !glassBandsPx.isEmpty {",
                    "    encodeBlurPass(cmdBuf: cmdBuf, pipeline: kawaseDownPipeline,",
                    "                   src: sceneTex, dst: blurHalf, bandsPx: glassBandsPx)",
                    "}"
                ]),
                .actions(title: "Quick Actions", items: [
                    (label: "Run Latency Audit", action: "Run full 120Hz frame pacing audit", tone: "accent"),
                    (label: "Open Diffs", action: "Review uncommitted git diff hunks", tone: "good"),
                    (label: "Inspect Memory", action: "Report RSS with Chromium OSR asleep", tone: "neutral")
                ]),
                .callout(title: "Try it live", body: "Toggle Preview to interact with live Chromium HTML/JS rendered inside Metal, then pinch outward or press ⌘↵ to float Sky Smoke glass directly over the live webpage.", tone: "accent")
            ]
        )
    )

    public static let offlineSyntheticChanges = SessionChangesModel(
        git: true,
        branch: "feat/macos-native-flagship",
        files: [
            ChangedFileModel(
                path: "apps/macos/Sources/SuperspaceMetal/ChromiumOSRBridge.swift",
                oldPath: nil,
                status: "modified",
                hunks: [
                    DiffHunkModel(
                        oldStart: 148,
                        oldLines: 7,
                        newStart: 148,
                        newLines: 12,
                        lines: [
                            "     var isRunning: Bool {",
                            "         lock.lock()",
                            "         defer { lock.unlock() }",
                            "         return running",
                            "     }",
                            "+    func ensureStarted(widthPt: Int, heightPt: Int) {",
                            "+        cancelIdleShutdown()",
                            "+        if isRunning { updateViewportSize(widthPt: widthPt, heightPt: heightPt); return }",
                            "+        start(initialWidthPt: widthPt, initialHeightPt: heightPt)",
                            "+    }",
                            "-    // Previously started eagerly at app launch (~120 MB idle RAM)",
                            "     func start(initialWidthPt: Int = 820, initialHeightPt: Int = 760) {"
                        ]
                    )
                ],
                added: 5,
                removed: 1,
                binary: false,
                tier: "auto"
            ),
            ChangedFileModel(
                path: "server/preview.ts",
                oldPath: nil,
                status: "modified",
                hunks: [
                    DiffHunkModel(
                        oldStart: 798,
                        oldLines: 6,
                        newStart: 798,
                        newLines: 8,
                        lines: [
                            "   /** Cryptographically unique per-activation loopback host. */",
                            "   private activeLocalHost(): string | undefined {",
                            "-    return this.activeTarget ? `127.0.0.1:${this.boundLocalPort}` : undefined;",
                            "+    if (!this.activeTarget || !this.boundLocalPort) return undefined;",
                            "+    return `p${this.activeTarget.token}.localhost:${this.boundLocalPort}`;",
                            "+  }",
                            "   }"
                        ]
                    )
                ],
                added: 3,
                removed: 1,
                binary: false,
                tier: "auto"
            )
        ],
        note: nil
    )

    /// Restores synthetic offline demo transcript entries when switching between `offline-*` demo sessions.
    public func restoreOfflineFallbackEntries(for sessionId: String) {
        entries = Self.offlineDemoEntries
        toolOutputsById = [
            "o2": "1. [done] Benchmark Claude SDK WAL commit latency\n2. [done] Benchmark Codex App-Server Seatbelt p50/p99\n3. [done] Verify Antigravity ACP host MCP bridge",
            "o5": "Mach port IOSurface bound (BGRA8Unorm zero-copy MTLTexture)\nFrame pacing: 120.0 Hz · GPU pass: 1.42 ms",
        ]
        toolAgentIdsById = [:]
        toolChildSessionIdsById = ["o-spawn": "offline-4"]
        liveModel = (sessionId == "offline-4") ? "gpt-6.3-astra" : (sessionId == "offline-3" ? "gemini-4-neon" : "claude-opus-4-6")
    }

    private static let offlineDemoEntries: [ChatEntry] = [
        ChatEntry(
            id: "o1",
            kind: "user",
            text: "Coordinate a cross-model latency audit and verify the Metal IOSurface web compositor.",
            toolName: nil,
            isError: false
        ),
        ChatEntry(
            id: "o-spawn",
            kind: "tool",
            text: "Started codex · Benchmark WAL p99",
            toolName: "mcp__superspace__start_session",
            isError: false,
            toolUseId: "o-spawn",
            toolVerb: "Started",
            toolTarget: "codex · Benchmark WAL p99",
            toolCategory: .subagent
        ),
        ChatEntry(
            id: "o2",
            kind: "tool",
            text: "TodoWrite · 3 steps tracked",
            toolName: "TodoWrite",
            isError: false
        ),
        ChatEntry(
            id: "o3",
            kind: "assistant",
            text: """
            ## Cross-Model Audit Summary
            > All three local backends pass Seatbelt & deny-rule isolation checks.

            | Backend | Median WAL | Sandbox |
            | :--- | :---: | ---: |
            | Claude SDK | 1.4 ms | deny-rules |
            | Codex App-Server | 1.8 ms | Seatbelt |
            | Antigravity ACP | 1.6 ms | MCP bridge |

            - [x] Verify zero-copy `IOSurface` binding
            - [x] Confirm 120Hz lazy resize virtualizer

            ```swift
            let tex = device.makeTexture(descriptor: desc, iosurface: ioSurface, plane: 0)
            // Zero-copy Chromium GPU -> Metal Pass 0B -> Kawase Blur -> Sky Smoke
            ```
            """,
            toolName: nil,
            isError: false
        ),
        ChatEntry(
            id: "o4",
            kind: "user",
            text: "Pinch into the live Chromium artifact and confirm Sky Smoke clamps pure white DOM pixels.",
            toolName: nil,
            isError: false
        ),
        ChatEntry(
            id: "o5",
            kind: "tool",
            text: "ChromiumOSR · Mach port IOSurface bound",
            toolName: "ChromiumOSR",
            isError: false
        ),
        ChatEntry(
            id: "o6",
            kind: "assistant",
            text: "Pinch outward on the right tile (or press `⌘↵`) to morph at 120Hz into fullscreen Sky mode over live Chromium HTML/CSS/JS. Press `1–6` to switch between Live Web, Native Surface, and GPU stress scenes.",
            toolName: nil,
            isError: false
        )
    ]

    public func populateOfflineFallbackIfEmpty() {
        guard sessions.isEmpty else { return }
        let defaultCwd = FileManager.default.currentDirectoryPath
        sessions = [
            SessionItem(
                id: "offline-1",
                title: "Cross-model latency audit",
                projectName: "acme-app",
                cwd: defaultCwd,
                backend: "claude",
                status: "idle",
                attention: nil,
                outcome: "Spawned Codex benchmark worker and Gemini visual reviewer.",
                glance: nil,
                lastActivity: Date().timeIntervalSince1970 * 1000,
                pendingCount: 0
            ),
            SessionItem(
                id: "offline-4",
                title: "Benchmark WAL p99",
                projectName: "acme-app",
                cwd: defaultCwd,
                backend: "codex",
                status: "working",
                attention: nil,
                outcome: nil,
                glance: "Profiling SQLite WAL fsync latency",
                lastActivity: Date().timeIntervalSince1970 * 1000 - 15_000,
                pendingCount: 0,
                parent: "offline-1"
            ),
            SessionItem(
                id: "offline-2",
                title: "Archive old orders migration",
                projectName: "acme-app",
                cwd: defaultCwd,
                backend: "claude",
                status: "waiting",
                attention: "approval",
                outcome: "Migration ready; awaiting explicit approval before applying.",
                glance: nil,
                lastActivity: Date().timeIntervalSince1970 * 1000 - 120_000,
                pendingCount: 1
            ),
            SessionItem(
                id: "offline-3",
                title: "Backend p50/p99 visual & audit",
                projectName: "acme-app",
                cwd: defaultCwd,
                backend: "antigravity",
                status: "idle",
                attention: nil,
                outcome: "Verified all three backends pass Seatbelt & deny-rule guards.",
                glance: nil,
                lastActivity: Date().timeIntervalSince1970 * 1000 - 300_000,
                pendingCount: 0,
                reviewOf: "offline-1"
            )
        ]
        activeSessionId = "offline-1"
        activeSessionCwd = defaultCwd
        restoreOfflineFallbackEntries(for: "offline-1")
        if spaceArtifacts.isEmpty {
            spaceArtifacts = [Self.defaultNativeSurface]
            selectedArtifactId = Self.defaultNativeSurface.id
        }
        if sessionChanges == nil {
            sessionChanges = Self.offlineSyntheticChanges
            selectedDiffFilePath = Self.offlineSyntheticChanges.files.first?.path
        }
        if CommandLine.arguments.contains("--demo-approval") && pendingRequests.isEmpty {
            pendingRequests = [
                PendingRequestModel(
                    requestId: "demo-req-1",
                    kind: "permission",
                    toolName: "Bash",
                    title: "Run database archival migration script",
                    description: "Applies the pending archival migration against the local staging database.",
                    blockedPath: nil,
                    decisionReason: "Shell execution requires explicit approval",
                    defaultToNo: true,
                    suppressAlwaysAllowRule: true,
                    canCancelTurn: true,
                    ended: false,
                    revision: "demo-rev-1",
                    plan: nil,
                    sessionRule: nil,
                    alwaysRule: nil,
                    inputSummary: "npm run migrate -- --apply",
                    questions: []
                )
            ]
            livePendingCount = pendingRequests.count
        }
        if CommandLine.arguments.contains("--demo-constellation") {
            orchestrationSnapshot = Self.demoOrchestrationSnapshot
            selectedOrchestrationNodeId = "demo-orch"
            companionSlots = [.orchestration]
            snapSpaceSlotTransitions()
        }
        markDirty()
    }

    public static let demoOrchestrationSnapshot: OrchestrationSnapshotModel = {
        let baseTs: Double = 1797092400000 // 2026-12-12 16:20 UTC
        return OrchestrationSnapshotModel(
            rootSessionId: "demo-orch",
            nodes: [
                OrchestrationNodeModel(
                    id: "demo-orch",
                    title: "Constellation rollout",
                    backend: "claude",
                    model: "Opus 4.6",
                    role: "orchestrator",
                    status: "working",
                    statusNote: "Coordinating parallel cohort & blind cross-model verification.",
                    createdAt: baseTs,
                    lastActivity: baseTs + 240_000
                ),
                OrchestrationNodeModel(
                    id: "demo-res",
                    title: "Prior art scout",
                    backend: "antigravity",
                    model: "Gemini 3",
                    role: "worker",
                    parentId: "demo-orch",
                    status: "done",
                    statusNote: "Settled — surveyed swarm topology & replay UX patterns.",
                    cohortId: "cohort-1",
                    createdAt: baseTs + 15_000,
                    lastActivity: baseTs + 120_000
                ),
                OrchestrationNodeModel(
                    id: "demo-bld",
                    title: "Metal orb canvas",
                    backend: "claude",
                    model: "Sonnet 4.6",
                    role: "worker",
                    parentId: "demo-orch",
                    status: "working",
                    statusNote: "Rendering smooth bezier filaments & 0Hz idle suspension.",
                    cohortId: "cohort-1",
                    createdAt: baseTs + 20_000,
                    lastActivity: baseTs + 225_000
                ),
                OrchestrationNodeModel(
                    id: "demo-aud",
                    title: "Blind security audit",
                    backend: "codex",
                    model: "Astra 6.3",
                    role: "auditor",
                    reviewOf: "demo-orch",
                    status: "needs_you",
                    statusNote: "Waiting for review: confirm redaction scope for mail summaries.",
                    createdAt: baseTs + 180_000,
                    lastActivity: baseTs + 240_000
                ),
            ],
            edges: [
                OrchestrationEdgeModel(from: "demo-orch", to: "demo-res", kind: "spawn", count: 1, lastAt: baseTs + 15_000),
                OrchestrationEdgeModel(from: "demo-orch", to: "demo-bld", kind: "spawn", count: 1, lastAt: baseTs + 20_000),
                OrchestrationEdgeModel(from: "demo-bld", to: "demo-aud", kind: "audit", count: 1, lastAt: baseTs + 180_000),
                OrchestrationEdgeModel(from: "demo-aud", to: "demo-orch", kind: "audit", count: 1, lastAt: baseTs + 235_000),
            ],
            events: [
                OrchestrationEventModel(
                    id: "demo-ev-1",
                    rootSessionId: "demo-orch",
                    at: baseTs + 5_000,
                    kind: "goal_status",
                    toSession: "demo-orch",
                    label: "Goal started",
                    summary: "Build native 120Hz Constellation orchestration surface with Dark & Light parity.",
                    stateHint: "working"
                ),
                OrchestrationEventModel(
                    id: "demo-ev-2",
                    rootSessionId: "demo-orch",
                    at: baseTs + 15_000,
                    kind: "spawn",
                    fromSession: "demo-orch",
                    toSession: "demo-res",
                    label: "Spawned worker (antigravity)",
                    summary: "Research multi-agent visualization patterns and host telemetry contracts.",
                    stateHint: "working"
                ),
                OrchestrationEventModel(
                    id: "demo-ev-3",
                    rootSessionId: "demo-orch",
                    at: baseTs + 20_000,
                    kind: "spawn",
                    fromSession: "demo-orch",
                    toSession: "demo-bld",
                    label: "Spawned worker (claude)",
                    summary: "Implement pure-Metal OrchestrationView using Glassen Orbs and replay scrubber.",
                    stateHint: "working"
                ),
                OrchestrationEventModel(
                    id: "demo-ev-4",
                    rootSessionId: "demo-orch",
                    at: baseTs + 130_000,
                    kind: "cohort_settled",
                    fromSession: "demo-res",
                    toSession: "demo-orch",
                    cohortId: "cohort-1",
                    label: "Cohort settled (2/2)",
                    summary: "Prior art scout & Metal canvas finished; 45 Swift tests green.",
                    stateHint: "done"
                ),
                OrchestrationEventModel(
                    id: "demo-ev-5",
                    rootSessionId: "demo-orch",
                    at: baseTs + 185_000,
                    kind: "audit_started",
                    fromSession: "demo-bld",
                    toSession: "demo-aud",
                    label: "Audit round 1 started",
                    summary: "Host launched blind read-only Codex Astra review on the working tree.",
                    stateHint: "working"
                ),
                OrchestrationEventModel(
                    id: "demo-ev-6",
                    rootSessionId: "demo-orch",
                    at: baseTs + 235_000,
                    kind: "needs_you",
                    fromSession: "demo-aud",
                    toSession: "demo-orch",
                    label: "Blind security audit needs you",
                    summary: "1 policy choice before merge: cap mail summaries at 220 chars and strip tokens.",
                    stateHint: "needs_you"
                ),
            ],
            goal: OrchestrationGoalModel(
                id: "demo-goal-1",
                sessionId: "demo-orch",
                objective: "Ship native 120Hz Constellation orchestration surface",
                status: "active",
                turnsUsed: 4,
                maxTurns: 10,
                verifyBackend: "codex",
                revision: 3
            ),
            activeCount: 2,
            needsYouCount: 1
        )
    }()

    // MARK: - Adaptive Flow Surface State Helpers

    public var effectiveFlowSnapshot: FlowSnapshotModel? {
        flowSnapshot ?? (demoMode ? SuperspaceClient.demoFlowSnapshot : nil)
    }

    /// Host-owned runtime needs-you count ONLY (never merges agent-authored structured decisions into amber attention).
    public var flowNeedsYouCount: Int {
        if let snap = effectiveFlowSnapshot {
            return snap.needsYouCount
        }
        let sessionWaiting = sessions.filter { $0.needsAttention }.count
        return max(sessionWaiting, pendingRequests.count)
    }

    /// Composes a concise spoken Ari Voice Pulse briefing from the host-owned Flow snapshot
    /// (or falls back cleanly to live session/request counts when Flow has not hydrated yet).
    public func composeVoicePulseBrief() -> String {
        if let snap = effectiveFlowSnapshot {
            return snap.composeVoicePulseBrief()
        }
        let workingStreams = sessions.filter { $0.status == "working" }.map { s in
            FlowStreamModel(
                sessionId: s.id,
                title: s.title,
                projectName: s.projectName,
                backend: s.backend,
                state: .working,
                summary: s.glance ?? s.agentNote ?? "",
                ephemeralStep: s.glance
            )
        }
        let syntheticFocus: FlowItemModel? = pendingRequests.first.map { req in
            FlowItemModel(
                id: "req:\(req.requestId)",
                kind: req.kind == "plan" ? .plan : (req.kind == "question" ? .question : .approval),
                sessionId: activeSessionId ?? "",
                sessionTitle: activeSession?.title ?? "Session",
                projectName: activeSession?.projectName ?? "Superspace",
                backend: activeSession?.backend,
                revision: req.revision ?? "1",
                title: ApprovalCardView.formattedHeaderTitle(for: req),
                summary: req.description ?? req.inputSummary,
                createdAt: 0,
                defaultToNo: req.defaultToNo,
                requestId: req.requestId
            )
        }
        let fallback = FlowSnapshotModel(
            generatedAt: 0,
            focus: syntheticFocus,
            decisions: syntheticFocus.map { [$0] } ?? [],
            snoozed: [],
            streams: workingStreams,
            outcomes: [],
            workingCount: workingStreams.count,
            needsYouCount: flowNeedsYouCount,
            openDecisionCount: 0
        )
        return fallback.composeVoicePulseBrief()
    }

    /// Companion slot kind opened specifically as a Flow proof peek so Escape only closes Flow-owned proof slots.
    public var flowPeekedSlotKind: CompanionSlotKind? = nil

    /// Exact item announced by the most recent Ari Voice Pulse briefing so follow-up commands
    /// (`show proof`, `snooze`, `open thread`) bind strictly to what Ari announced and never silently retarget!
    public var lastAnnouncedPulseItem: (id: String, sessionId: String, revision: String, proof: FlowProofRefModel?)? = nil

    /// Pinned 1-based ordinal -> `workId` map captured when Ari speaks a Catch-Up Brief so follow-up
    /// ordinal commands (`"open the second one"`) stay bound to the spoken brief even across background refreshes.
    public var lastSpokenWorkBriefOrdinals: [Int: String] = [:]

    /// Dedicated focus-only callback for focusing a running macOS app window WITHOUT starting screen capture.
    public var onFocusAppWindowOnly: ((UInt32) -> Void)?

    public func resolvedSpaceArtifact(id: String) -> SpaceArtifact? {
        if let found = spaceArtifacts.first(where: { $0.id == id }) {
            return found
        }
        if demoMode {
            if id == SuperspaceClient.demoDecisionArtifactId {
                return SuperspaceClient.demoDecisionArtifact
            }
            if id == SuperspaceClient.demoComparisonArtifactId {
                return SuperspaceClient.demoComparisonArtifact
            }
        }
        return nil
    }

    /// Current focused Flow item resolved strictly by stable item ID (`selectedFlowItemId`).
    public var currentFocusedFlowItem: FlowItemModel? {
        guard let snap = effectiveFlowSnapshot else { return nil }
        return resolvedFocusedFlowItem(in: snap)
    }

    /// Returns the active Overview project filter ONLY when multiple distinct projects exist
    /// and the selected filter is still present; otherwise auto-falls back to `nil` (`All`).
    public func resolvedFlowProjectFilter(in snapshot: FlowSnapshotModel) -> String? {
        let projects = snapshot.digest?.distinctProjects ?? []
        guard projects.count > 1,
              let selected = flowSelectedProjectFilter,
              projects.contains(selected) else {
            return nil
        }
        return selected
    }

    /// Resolves the active Focus item strictly by stable item ID (`selectedFlowItemId`),
    /// falling back to `snapshot.focus ?? snapshot.decisions.first`. Never indexes by list position!
    /// Returns `nil` when `selectedFlowItemId` explicitly targets a concrete Work task (`work:<id>`)
    /// or unlinked session (`session:<id>`) so keyboard actions NEVER silently fall back to an unrelated decision!
    public func resolvedFocusedFlowItem(in snapshot: FlowSnapshotModel) -> FlowItemModel? {
        if let selId = selectedFlowItemId {
            if selId.hasPrefix("work:") || selId.hasPrefix("session:") {
                return nil
            }
            if let match = snapshot.decisions.first(where: { $0.id == selId }) {
                return match
            }
            if flowShowSnoozed, let snoozedMatch = snapshot.snoozed.first(where: { $0.id == selId }) {
                return snoozedMatch
            }
        }
        if let focus = snapshot.focus, snapshot.decisions.contains(where: { $0.id == focus.id }) {
            return focus
        }
        return snapshot.decisions.first
    }

    // MARK: - Work Ledger Projection & Stable-ID Navigation Helpers

    public struct WorkProjectAltitudeSummary: Equatable, Sendable {
        public let projectKey: String
        public let projectName: String
        public let doneCount: Int
        public let totalCount: Int
        public let activeBackends: [String]
        public let needsYouCount: Int
        public let stuckCount: Int

        public init(
            projectKey: String? = nil,
            projectName: String,
            doneCount: Int,
            totalCount: Int,
            activeBackends: [String] = [],
            needsYouCount: Int = 0,
            stuckCount: Int = 0
        ) {
            self.projectKey = (projectKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? projectKey!.trimmingCharacters(in: .whitespacesAndNewlines)
                : projectName
            self.projectName = projectName
            self.doneCount = doneCount
            self.totalCount = totalCount
            self.activeBackends = activeBackends
            self.needsYouCount = needsYouCount
            self.stuckCount = stuckCount
        }
    }

    public struct QuickCaptureRepoOption: Equatable, Sendable {
        public let path: String
        public let label: String

        public init(path: String, label: String) {
            self.path = path
            self.label = label
        }
    }

    public struct WorkSubItemRollup: Equatable, Sendable {
        public let doneCount: Int
        public let totalCount: Int
        public var allDone: Bool { totalCount > 0 && doneCount == totalCount }

        public init(doneCount: Int, totalCount: Int) {
            self.doneCount = doneCount
            self.totalCount = totalCount
        }
    }

    public struct WorkDisplayGroup: Equatable, Sendable {
        public enum Tone: Equatable, Sendable {
            case neutral
            case amber
            case coral
        }

        public let id: String
        public let title: String
        public let items: [FlowWorkItemModel]
        public let runningItems: [FlowWorkItemModel]
        public let tone: Tone
        public let projectAltitude: WorkProjectAltitudeSummary?

        public init(
            id: String,
            title: String,
            items: [FlowWorkItemModel],
            runningItems: [FlowWorkItemModel] = [],
            tone: Tone = .neutral,
            projectAltitude: WorkProjectAltitudeSummary? = nil
        ) {
            self.id = id
            self.title = title
            self.items = items
            self.runningItems = runningItems
            self.tone = tone
            self.projectAltitude = projectAltitude
        }
    }

    public struct WorkProjectionLayout: Equatable, Sendable {
        public let groups: [WorkDisplayGroup]
        public let runningItems: [FlowWorkItemModel]
        public let doneItems: [FlowWorkItemModel]

        public init(groups: [WorkDisplayGroup], runningItems: [FlowWorkItemModel], doneItems: [FlowWorkItemModel]) {
            self.groups = groups
            self.runningItems = runningItems
            self.doneItems = doneItems
        }
    }

    /// Human bottleneck state (amber): runtime pending approval/plan/question or Goal waiting on human.
    public static func isNeedsYouWorkItem(_ item: FlowWorkItemModel) -> Bool {
        if isTerminalWorkItem(item) || item.archivedAt != nil { return false }
        let ds = item.derivedState.lowercased()
        let gs = item.goalStatus?.lowercased() ?? ""
        return item.needsYouCount > 0 || ds == "needs_you" || gs == "needs_human"
    }

    /// Agent-hit-a-wall state (muted coral): strictly distinct from human `needs_you` and snoozed/terminal items.
    public static func isStuckWorkItem(_ item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> Bool {
        if isTerminalWorkItem(item) || item.archivedAt != nil { return false }
        if let until = item.snoozedUntil {
            let nowMs = referenceNowMs ?? (Date().timeIntervalSince1970 * 1000.0)
            if until > nowMs { return false }
        }
        if isNeedsYouWorkItem(item) { return false }
        if let explicitStuck = item.stuck {
            return explicitStuck
        }
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        let gs = item.goalStatus?.lowercased() ?? ""
        let audit = item.goalAuditVerdict?.lowercased() ?? ""
        return ds == "blocked"
            || st == "blocked"
            || item.stale == true
            || gs == "exhausted"
            || item.goalCheckPassed == false
            || audit == "changes_required"
            || !(item.blockingDependencies ?? []).isEmpty
    }

    /// Computes quiet completion rollup across non-archived, non-canceled sub-items.
    public static func subItemRollup(for item: FlowWorkItemModel) -> WorkSubItemRollup? {
        let validSubs = item.subItems.filter { $0.archivedAt == nil && $0.status.lowercased() != "canceled" }
        guard !validSubs.isEmpty else { return nil }
        let done = validSubs.filter { $0.status.lowercased() == "done" }.count
        return WorkSubItemRollup(doneCount: done, totalCount: validSubs.count)
    }

    /// Human-readable display label for any host-reported backend id (zero hardcoded model roles).
    public static func formatBackendDisplayName(_ raw: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "Agent" }
        switch clean.lowercased() {
        case "claude": return "Claude"
        case "codex": return "Codex"
        case "antigravity": return "Antigravity"
        default:
            return clean.prefix(1).uppercased() + clean.dropFirst()
        }
    }

    /// Formats quiet read-only live agent presence for an actively working Work item:
    /// e.g. `"Codex · Running Swift tests…"` or `"Claude + 2 workers · Auditing PR…"`.
    /// Returns `nil` when `working == false` so ephemeral chatter vanishes cleanly.
    public static func formatWorkLivePresence(_ item: FlowWorkItemModel) -> String? {
        guard item.working && !isTerminalWorkItem(item) else { return nil }
        let backends: [String] = {
            if let active = item.activeBackends, !active.isEmpty { return active }
            if let b = item.backend?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty { return [b] }
            return []
        }()
        let workers = item.activeWorkerCount ?? 0
        var who = ""
        if backends.count == 1 {
            let label = formatBackendDisplayName(backends[0])
            if workers > 1 {
                let extra = workers - 1
                who = "\(label) + \(extra) \(extra == 1 ? "worker" : "workers")"
            } else {
                who = label
            }
        } else if backends.count > 1 {
            let joined = backends.map(formatBackendDisplayName).joined(separator: ", ")
            who = workers > backends.count ? "\(joined) (\(workers))" : joined
        } else if workers > 1 {
            who = "\(workers) workers"
        }

        let step = item.ephemeralStep?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !who.isEmpty && !step.isEmpty { return "\(who) · \(step)" }
        if !who.isEmpty { return who }
        if !step.isEmpty { return step }
        return nil
    }

    /// Returns true when the work item is actively running in the background (eligible for the collapsed
    /// "Running in background (N)" band) without needing human attention, being stuck, being ready for review,
    /// or having any visible sub-item that needs human attention or is stuck.
    public static func isBackgroundRunningWorkItem(_ item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> Bool {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        if isNeedsYouWorkItem(item) || isStuckWorkItem(item, referenceNowMs: referenceNowMs) || ds == "review" || st == "done" || st == "canceled" {
            return false
        }
        if item.subItems.contains(where: { sub in
            sub.archivedAt == nil && (isNeedsYouWorkItem(sub) || isStuckWorkItem(sub, referenceNowMs: referenceNowMs))
        }) {
            return false
        }
        return ds == "working" || item.working
    }

    public static func isTerminalWorkItem(_ item: FlowWorkItemModel) -> Bool {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        return ds == "done" || ds == "canceled" || st == "done" || st == "canceled"
    }

    public static func isCanceledWorkItem(_ item: FlowWorkItemModel) -> Bool {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        return ds == "canceled" || st == "canceled"
    }

    public static func isActivelyWorkingWorkItem(_ item: FlowWorkItemModel) -> Bool {
        if isTerminalWorkItem(item) || item.archivedAt != nil { return false }
        return item.working || item.derivedState.lowercased() == "working"
    }

    /// Ready for human review / landing: strictly excludes terminal, archived, actively working,
    /// downstream-blocked-only, needs-you, and stuck tasks so working or reopened-dependency tasks
    /// NEVER falsely claim readiness!
    public static func isReadyForReviewOrLanding(_ item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> Bool {
        if isTerminalWorkItem(item) || item.archivedAt != nil { return false }
        if isActivelyWorkingWorkItem(item) { return false }
        if item.isDownstreamBlockedOnly == true { return false }
        if isNeedsYouWorkItem(item) || isStuckWorkItem(item, referenceNowMs: referenceNowMs) { return false }
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        return ds == "review" || st == "review" || item.hasUnlandedWorktree == true || item.verified == true
    }

    public static func hasChildNeedsYou(_ item: FlowWorkItemModel) -> Bool {
        item.subItems.contains(where: { $0.archivedAt == nil && isNeedsYouWorkItem($0) })
    }

    public static func hasChildStuck(_ item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> Bool {
        item.subItems.contains(where: { $0.archivedAt == nil && isStuckWorkItem($0, referenceNowMs: referenceNowMs) })
    }

    /// Parent urgency including active child `needs_you` escalation (identical across Status & Project views).
    public static func effectiveIsNeedsYou(_ item: FlowWorkItemModel) -> Bool {
        isNeedsYouWorkItem(item) || (!isTerminalWorkItem(item) && hasChildNeedsYou(item))
    }

    /// Parent urgency including active child `stuck` escalation (strictly distinct from `needs_you`).
    public static func effectiveIsStuck(_ item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> Bool {
        if effectiveIsNeedsYou(item) { return false }
        return isStuckWorkItem(item, referenceNowMs: referenceNowMs) || (!isTerminalWorkItem(item) && hasChildStuck(item, referenceNowMs: referenceNowMs))
    }

    public static func workUrgencyRank(_ item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> Int {
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        if effectiveIsNeedsYou(item) { return 0 }
        if item.isDownstreamBlockedOnly == true { return 4 }
        if effectiveIsStuck(item, referenceNowMs: referenceNowMs) { return 1 }
        if (ds == "working" || item.working) && isBackgroundRunningWorkItem(item, referenceNowMs: referenceNowMs) { return 5 }
        if ds == "review" || (item.hasUnlandedWorktree == true && !item.working && ds != "working") || (item.verified == true && !isTerminalWorkItem(item) && !item.working && ds != "working") { return 2 }
        if ds == "working" || item.working || ds == "active" || st == "active" { return 3 }
        if ds == "pending" || st == "pending" { return 4 }
        return 6
    }

    /// Deterministic comparator shared identically by both `Status` and `Project` Work projections.
    public static func compareWorkItems(_ a: FlowWorkItemModel, _ b: FlowWorkItemModel, referenceNowMs: Double? = nil) -> Bool {
        let ra = workUrgencyRank(a, referenceNowMs: referenceNowMs)
        let rb = workUrgencyRank(b, referenceNowMs: referenceNowMs)
        if ra != rb { return ra < rb }
        if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        let titleCmp = a.title.localizedStandardCompare(b.title)
        if titleCmp != .orderedSame { return titleCmp == .orderedAscending }
        let idCmp = a.id.localizedStandardCompare(b.id)
        if idCmp != .orderedSame { return idCmp == .orderedAscending }
        return a.id < b.id
    }

    /// Normalizes a filesystem path or canonical project key (strips trailing slashes except `/`).
    public static func normalizedCanonicalPath(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// Canonical project identity (`projectKey ?? projectName`) for grouping & disambiguation.
    public static func canonicalWorkProjectKey(for item: FlowWorkItemModel, fallback: FlowWorkItemModel? = nil) -> String {
        if let pk = item.projectKey {
            let norm = normalizedCanonicalPath(pk)
            if !norm.isEmpty { return norm }
        }
        let pn = item.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pn.isEmpty { return pn }
        if let fb = fallback {
            return canonicalWorkProjectKey(for: fb)
        }
        return "Workspace"
    }

    /// Base display label for a project before duplicate-basename disambiguation.
    public static func workProjectBaseName(for item: FlowWorkItemModel, fallback: FlowWorkItemModel? = nil) -> String {
        let pn = item.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pn.isEmpty { return pn }
        if let pk = item.projectKey {
            let norm = normalizedCanonicalPath(pk)
            if !norm.isEmpty {
                let last = (norm as NSString).lastPathComponent
                return last.isEmpty ? norm : last
            }
        }
        if let fb = fallback {
            return workProjectBaseName(for: fb)
        }
        return "Workspace"
    }

    /// Disambiguates distinct canonical `projectKey`s that share the same basename
    /// (e.g. `/foo/app` and `/bar/app` become `"foo/app"` and `"bar/app"`).
    public static func disambiguatedProjectLabels(keysAndBaseNames: [(key: String, baseName: String)]) -> [String: String] {
        var baseNameByKey: [String: String] = [:]
        var keysByBase: [String: [String]] = [:]
        for entry in keysAndBaseNames {
            if baseNameByKey[entry.key] != nil { continue }
            baseNameByKey[entry.key] = entry.baseName
            keysByBase[entry.baseName.lowercased(), default: []].append(entry.key)
        }

        var result: [String: String] = [:]
        for (_, collidingKeys) in keysByBase {
            if collidingKeys.count <= 1 {
                if let k = collidingKeys.first {
                    result[k] = baseNameByKey[k] ?? k
                }
                continue
            }
            // Start with 2 path segments (`parent/base`) and walk all the way up until every colliding key is unique,
            // falling back to the full canonical key if any collision remains.
            let maxSegments = collidingKeys.map { $0.split(separator: "/").count }.max() ?? 2
            var depth = 2
            var resolved: [String: String] = [:]
            var allUnique = false
            while depth <= max(2, maxSegments) {
                var seen = Set<String>()
                allUnique = true
                resolved.removeAll(keepingCapacity: true)
                for key in collidingKeys {
                    let comps = key.split(separator: "/").map(String.init)
                    let label: String
                    if comps.count >= 2 {
                        let tail = comps.suffix(min(depth, comps.count))
                        label = tail.joined(separator: "/")
                    } else {
                        label = key
                    }
                    resolved[key] = label
                    if !seen.insert(label.lowercased()).inserted {
                        allUnique = false
                    }
                }
                if allUnique { break }
                depth += 1
            }
            if !allUnique {
                // Disambiguate any still-colliding labels with their full canonical key.
                var counts: [String: Int] = [:]
                for v in resolved.values {
                    counts[v.lowercased(), default: 0] += 1
                }
                for key in collidingKeys {
                    if let cur = resolved[key], (counts[cur.lowercased()] ?? 0) > 1 {
                        resolved[key] = key
                    }
                }
            }
            for (k, v) in resolved {
                result[k] = v
            }
        }
        return result
    }

    /// True when the given Project Altitude section is collapsed by the user.
    public func isWorkProjectCollapsed(_ summary: WorkProjectAltitudeSummary) -> Bool {
        collapsedWorkProjectNames.contains(summary.projectKey) || collapsedWorkProjectNames.contains(summary.projectName)
    }

    /// True when the per-project `▸ N running` sub-band inside Project grouping is expanded.
    public func isProjectRunningExpanded(for projectKey: String) -> Bool {
        projectRunningExpandedOverrides[projectKey] ?? !collapseRunningWork
    }

    /// Known workspace repositories available for the Quick Capture repo selector pill,
    /// prioritized by active session repo, host start options, session repos, and Work item paths.
    public func quickCaptureRepoOptions(in snapshot: FlowSnapshotModel? = nil) -> [QuickCaptureRepoOption] {
        var orderedPaths: [String] = []
        var seen = Set<String>()
        func addPath(_ raw: String?) {
            guard let raw else { return }
            let norm = Self.normalizedCanonicalPath(raw)
            guard !norm.isEmpty, (norm.hasPrefix("/") || norm.hasPrefix("~")) else { return }
            if seen.insert(norm).inserted {
                orderedPaths.append(norm)
            }
        }

        addPath(activeSession?.cwd)
        for f in startOptions.folders { addPath(f) }
        for f in newSessionSheet.folders { addPath(f) }
        for s in sessions { addPath(s.cwd) }
        if let snap = snapshot ?? effectiveFlowSnapshot {
            for item in snap.workItems {
                addPath(item.projectKey)
                for sub in item.subItems {
                    addPath(sub.projectKey)
                }
            }
        }

        guard !orderedPaths.isEmpty else { return [] }
        let pairs = orderedPaths.map { p -> (key: String, baseName: String) in
            let last = (p as NSString).lastPathComponent
            return (key: p, baseName: last.isEmpty ? p : last)
        }
        let labels = Self.disambiguatedProjectLabels(keysAndBaseNames: pairs)
        return orderedPaths.map { path in
            QuickCaptureRepoOption(path: path, label: labels[path] ?? (path as NSString).lastPathComponent)
        }
    }

    /// Resolves the active Quick Capture target repository (explicit user choice if still present in host options,
    /// else active session repo, else first known repo). Never gets stuck on a removed repository.
    public func resolvedQuickCaptureRepo(in snapshot: FlowSnapshotModel? = nil) -> QuickCaptureRepoOption? {
        let options = quickCaptureRepoOptions(in: snapshot)
        if let explicit = workQuickCaptureRepoPath.map(Self.normalizedCanonicalPath), !explicit.isEmpty {
            if let match = options.first(where: { $0.path == explicit }) {
                return match
            }
            // Stale explicit path no longer exists in known host options; fall through cleanly to active/first option.
        }
        if let rawCwd = activeSession?.cwd {
            let activeCwd = Self.normalizedCanonicalPath(rawCwd)
            if !activeCwd.isEmpty, let match = options.first(where: { $0.path == activeCwd }) {
                return match
            }
        }
        return options.first
    }

    /// Applies 0ms optimistic display overrides onto a Work Ledger item tree WITHOUT ever mutating server `revision`s.
    public func applyingOptimisticOverrides(to items: [FlowWorkItemModel]) -> [FlowWorkItemModel] {
        guard !optimisticWorkOverridesById.isEmpty else { return items }
        var optimisticallyDoneIds = Set<String>()
        var optimisticallyArchivedIds = Set<String>()
        for (id, ov) in optimisticWorkOverridesById {
            if ov.status == "done" {
                optimisticallyDoneIds.insert(id)
            } else if ov.archived {
                optimisticallyArchivedIds.insert(id)
            }
        }
        return applyingOptimisticOverrides(
            to: items,
            optimisticallyDoneIds: optimisticallyDoneIds,
            optimisticallyArchivedIds: optimisticallyArchivedIds
        )
    }

    private func applyingOptimisticOverrides(
        to items: [FlowWorkItemModel],
        optimisticallyDoneIds: Set<String>,
        optimisticallyArchivedIds: Set<String>
    ) -> [FlowWorkItemModel] {
        var out: [FlowWorkItemModel] = []
        out.reserveCapacity(items.count)
        for item in items {
            let mappedSubs = item.subItems.isEmpty
                ? item.subItems
                : applyingOptimisticOverrides(
                    to: item.subItems,
                    optimisticallyDoneIds: optimisticallyDoneIds,
                    optimisticallyArchivedIds: optimisticallyArchivedIds
                )
            let ov = optimisticWorkOverridesById[item.id]
            if let ov, ov.archived {
                // Promote non-archived children to top-level visibility (matching `server/flow.ts` & terminal parent promotion).
                for sub in mappedSubs where !Self.isTerminalWorkItem(sub) || workShowDone {
                    out.append(sub)
                }
                continue
            }

            let nextStatus = ov?.status ?? item.status
            let nextDerived = ov?.derivedState ?? item.derivedState
            let becameTerminal = (nextStatus == "done" || nextStatus == "canceled")

            var nextDeps = item.blockingDependencies
            var depsChanged = false
            if !becameTerminal, let existingDeps = item.blockingDependencies, !existingDeps.isEmpty {
                var updated: [FlowWorkBlockingDependencyModel] = []
                for dep in existingDeps {
                    if optimisticallyDoneIds.contains(dep.id) {
                        depsChanged = true
                        continue
                    }
                    let depOv = optimisticWorkOverridesById[dep.id]
                    let nextDepStatus = depOv?.status ?? dep.status
                    let nextDepArchived = optimisticallyArchivedIds.contains(dep.id) ? true : dep.archived
                    if nextDepStatus != dep.status || nextDepArchived != dep.archived {
                        depsChanged = true
                        updated.append(FlowWorkBlockingDependencyModel(
                            id: dep.id,
                            title: dep.title,
                            status: nextDepStatus,
                            archived: nextDepArchived
                        ))
                    } else {
                        updated.append(dep)
                    }
                }
                if depsChanged {
                    nextDeps = updated.isEmpty ? nil : updated
                }
            }

            let subsChanged = (mappedSubs != item.subItems)
            if ov == nil && !subsChanged && !depsChanged {
                out.append(item)
                continue
            }

            let nextWorking = becameTerminal ? false : item.working
            let nextSnoozedUntil: Double? = {
                if let s = ov?.snoozeUntilMs {
                    return s > 0 ? s : nil
                }
                return item.snoozedUntil
            }()
            let clearStuck = becameTerminal || ((ov?.snoozeUntilMs ?? 0) > 0)

            var nextStuck = item.stuck
            var nextStuckReason = item.stuckReason
            if clearStuck {
                nextStuck = nil
                nextStuckReason = nil
            } else if depsChanged {
                let hasDeps = !(nextDeps?.isEmpty ?? true)
                let ds = nextDerived.lowercased()
                let st = nextStatus.lowercased()
                let gs = item.goalStatus?.lowercased() ?? ""
                let hasOtherStuckCause =
                    st == "blocked" ||
                    ds == "blocked" ||
                    item.stale == true ||
                    gs == "exhausted" ||
                    item.goalCheckPassed == false ||
                    item.goalAuditVerdict?.lowercased() == "changes_required"
                if !hasDeps && !hasOtherStuckCause {
                    nextStuck = nil
                    nextStuckReason = nil
                } else {
                    nextStuck = true
                    if item.goalCheckPassed == false {
                        nextStuckReason = "Check failed"
                    } else if item.goalAuditVerdict?.lowercased() == "changes_required" {
                        nextStuckReason = "Audit requested changes"
                    } else if gs == "exhausted" {
                        nextStuckReason = "Turn budget exhausted"
                    } else if hasDeps {
                        nextStuckReason = "Blocked by dependency"
                    } else if item.stale == true {
                        nextStuckReason = "Session stalled"
                    } else if let note = item.blockedNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
                        nextStuckReason = String(note.prefix(72))
                    } else if item.stuckReason == "Blocked by dependency" {
                        nextStuckReason = nil
                    }
                }
            }

            // Reconcile derived milestone counts when children change optimistically so auto-collapse reacts at 0ms.
            var nextMilestoneTotal = item.milestoneTotalCount
            var nextMilestoneDone = item.milestoneDoneCount
            var nextMilestoneCompleted = item.milestoneCompleted
            if subsChanged && (item.kind == "milestone" || item.milestoneTotalCount != nil) {
                let validSubs = mappedSubs.filter { $0.archivedAt == nil && $0.status.lowercased() != "canceled" }
                if !validSubs.isEmpty || item.kind == "milestone" {
                    let prevValid = item.subItems.filter { $0.archivedAt == nil && $0.status.lowercased() != "canceled" }
                    let hiddenBaseTotal = max(0, (item.milestoneTotalCount ?? prevValid.count) - prevValid.count)
                    let prevVisibleDone = prevValid.filter { $0.status.lowercased() == "done" }.count
                    let hiddenBaseDone = max(0, (item.milestoneDoneCount ?? prevVisibleDone) - prevVisibleDone)
                    let curVisibleDone = validSubs.filter { $0.status.lowercased() == "done" }.count
                    let total = hiddenBaseTotal + validSubs.count
                    let done = min(total, hiddenBaseDone + curVisibleDone)
                    nextMilestoneTotal = total
                    nextMilestoneDone = done
                    nextMilestoneCompleted = (total >= 1 && done == total)
                }
            }

            out.append(FlowWorkItemModel(
                id: item.id,
                spaceId: item.spaceId,
                kind: item.kind,
                projectKey: item.projectKey,
                projectName: item.projectName,
                parentId: item.parentId,
                milestoneId: item.milestoneId,
                milestoneTitle: item.milestoneTitle,
                title: item.title,
                description: item.description,
                status: nextStatus,
                derivedState: nextDerived,
                verified: item.verified,
                stale: item.stale,
                snoozedUntil: nextSnoozedUntil,
                snoozeVersion: item.snoozeVersion,
                needsYouCount: item.needsYouCount,
                working: nextWorking,
                ephemeralStep: becameTerminal ? nil : item.ephemeralStep,
                activeBackends: becameTerminal ? nil : item.activeBackends,
                activeWorkerCount: becameTerminal ? nil : item.activeWorkerCount,
                stuck: nextStuck,
                stuckReason: nextStuckReason,
                isDownstreamBlockedOnly: clearStuck ? false : item.isDownstreamBlockedOnly,
                milestoneTotalCount: nextMilestoneTotal,
                milestoneDoneCount: nextMilestoneDone,
                milestoneCompleted: nextMilestoneCompleted,
                blockingDependencies: becameTerminal ? nil : nextDeps,
                sessionId: item.sessionId,
                delegateThread: item.delegateThread,
                backend: item.backend,
                goalId: item.goalId,
                goalRevision: item.goalRevision,
                goalStatus: item.goalStatus,
                goalCheckPassed: item.goalCheckPassed,
                goalCheckCommand: item.goalCheckCommand,
                goalCheckOutput: item.goalCheckOutput,
                goalAuditVerdict: item.goalAuditVerdict,
                goalAuditBackend: item.goalAuditBackend,
                goalProgress: item.goalProgress,
                goalCanResume: item.goalCanResume,
                hasUnlandedWorktree: item.hasUnlandedWorktree,
                worktreePath: item.worktreePath,
                proofs: item.proofs,
                proof: item.proof,
                dependsOn: item.dependsOn,
                outcomeNote: item.outcomeNote,
                blockedNote: item.blockedNote,
                revision: item.revision,
                shippedAt: item.shippedAt,
                shippedBy: item.shippedBy,
                archivedAt: item.archivedAt,
                createdAt: item.createdAt,
                updatedAt: item.updatedAt,
                subItems: mappedSubs,
                links: item.links
            ))
        }
        return out
    }

    /// Monotonic sequence guarding `includeDone=1` completed-items fetches against late responses
    /// arriving after `Completed` was collapsed (`workShowDone == false`) or an item was archived.
    public var workCompletedFetchSeq: Int = 0

    /// True when Quick Capture owns input or is mid-submission inside Tasks, so typing/paste must NEVER
    /// fall through to the active chat composer.
    public var blocksComposerForWorkQuickCapture: Bool {
        companionSlots.contains(.flow)
            && (workQuickCaptureFocused || workQuickCaptureSubmitting || (workQuickCaptureOpen && !composerFocused))
    }

    /// Applies fetched `/api/work?includeDone=1` items strictly when `Completed` is still expanded
    /// and the monotonic `fetchSeq` still matches `workCompletedFetchSeq`.
    @discardableResult
    public func applyCompletedWorkItemsIfCurrent(_ items: [FlowWorkItemModel], fetchSeq: Int) -> Bool {
        guard workShowDone, fetchSeq == workCompletedFetchSeq else { return false }
        workItemsWithDone = items
        return true
    }
    /// Raw server-truth Work Ledger items (without optimistic overrides), used to capture baseline state before mutating.
    public func rawWorkItems(in snapshot: FlowSnapshotModel) -> [FlowWorkItemModel] {
        guard workShowDone, let withDone = workItemsWithDone, !withDone.isEmpty else {
            return snapshot.workItems
        }
        var liveIds = Set<String>()
        func collectIds(_ list: [FlowWorkItemModel]) {
            for item in list {
                liveIds.insert(item.id)
                if !item.subItems.isEmpty {
                    collectIds(item.subItems)
                }
            }
        }
        collectIds(snapshot.workItems)
        let archivedIds = Set(optimisticWorkOverridesById.compactMap { $0.value.archived ? $0.key : nil })

        func pruneCachedItem(_ cached: FlowWorkItemModel) -> FlowWorkItemModel? {
            guard cached.archivedAt == nil,
                  !liveIds.contains(cached.id),
                  !archivedIds.contains(cached.id) else {
                return nil
            }
            let prunedSubs = cached.subItems.compactMap { sub -> FlowWorkItemModel? in
                guard sub.archivedAt == nil,
                      !liveIds.contains(sub.id),
                      !archivedIds.contains(sub.id),
                      Self.isTerminalWorkItem(sub) else {
                    return nil
                }
                return pruneCachedItem(sub)
            }
            guard Self.isTerminalWorkItem(cached) else { return nil }
            if prunedSubs.count == cached.subItems.count {
                return cached
            }
            return Self.copyWorkItem(cached, subItems: prunedSubs)
        }

        var merged = snapshot.workItems
        var seenCachedIds = Set<String>()
        for cached in withDone {
            guard seenCachedIds.insert(cached.id).inserted else { continue }
            if let clean = pruneCachedItem(cached) {
                merged.append(clean)
            }
        }
        return merged
    }

    /// Creates a copy of a `FlowWorkItemModel` replacing only its `subItems` (preserving every other field).
    public static func copyWorkItem(_ item: FlowWorkItemModel, subItems: [FlowWorkItemModel]) -> FlowWorkItemModel {
        FlowWorkItemModel(
            id: item.id,
            spaceId: item.spaceId,
            kind: item.kind,
            projectKey: item.projectKey,
            projectName: item.projectName,
            parentId: item.parentId,
            milestoneId: item.milestoneId,
            milestoneTitle: item.milestoneTitle,
            title: item.title,
            description: item.description,
            status: item.status,
            derivedState: item.derivedState,
            verified: item.verified,
            stale: item.stale,
            snoozedUntil: item.snoozedUntil,
            snoozeVersion: item.snoozeVersion,
            needsYouCount: item.needsYouCount,
            working: item.working,
            ephemeralStep: item.ephemeralStep,
            activeBackends: item.activeBackends,
            activeWorkerCount: item.activeWorkerCount,
            stuck: item.stuck,
            stuckReason: item.stuckReason,
            isDownstreamBlockedOnly: item.isDownstreamBlockedOnly,
            milestoneTotalCount: item.milestoneTotalCount,
            milestoneDoneCount: item.milestoneDoneCount,
            milestoneCompleted: item.milestoneCompleted,
            blockingDependencies: item.blockingDependencies,
            sessionId: item.sessionId,
            delegateThread: item.delegateThread,
            backend: item.backend,
            goalId: item.goalId,
            goalRevision: item.goalRevision,
            goalStatus: item.goalStatus,
            goalCheckPassed: item.goalCheckPassed,
            goalCheckCommand: item.goalCheckCommand,
            goalCheckOutput: item.goalCheckOutput,
            goalAuditVerdict: item.goalAuditVerdict,
            goalAuditBackend: item.goalAuditBackend,
            goalProgress: item.goalProgress,
            goalCanResume: item.goalCanResume,
            hasUnlandedWorktree: item.hasUnlandedWorktree,
            worktreePath: item.worktreePath,
            proofs: item.proofs,
            proof: item.proof,
            dependsOn: item.dependsOn,
            outcomeNote: item.outcomeNote,
            blockedNote: item.blockedNote,
            revision: item.revision,
            shippedAt: item.shippedAt,
            shippedBy: item.shippedBy,
            archivedAt: item.archivedAt,
            createdAt: item.createdAt,
            updatedAt: item.updatedAt,
            subItems: subItems,
            links: item.links
        )
    }

    /// Recursively removes an archived or deleted `workId` from cached `workItemsWithDone`.
    public func evictFromCompletedCache(workId: String) {
        guard let cached = workItemsWithDone, !cached.isEmpty else { return }
        func filterList(_ list: [FlowWorkItemModel]) -> [FlowWorkItemModel] {
            list.compactMap { item in
                guard item.id != workId else { return nil }
                if item.subItems.isEmpty { return item }
                let nextSubs = filterList(item.subItems)
                return nextSubs.count == item.subItems.count ? item : Self.copyWorkItem(item, subItems: nextSubs)
            }
        }
        let filtered = filterList(cached)
        workItemsWithDone = filtered.isEmpty ? nil : filtered
    }

    /// Finds the raw (pre-override) server-truth work item by stable `workId`.
    public func findRawWorkItem(id: String, in snapshot: FlowSnapshotModel) -> FlowWorkItemModel? {
        guard !id.isEmpty else { return nil }
        for item in rawWorkItems(in: snapshot) {
            if item.id == id { return item }
            if let sub = item.subItems.first(where: { $0.id == id }) {
                return sub
            }
        }
        return nil
    }

    /// Canonical list of top-level Work Ledger items for rendering & navigation.
    /// Live `snapshot.workItems` ALWAYS wins for active/updated items so Show Done never freezes live data;
    /// cached `/api/work?includeDone=1` items only supplement additional terminal items not present in `snapshot.workItems`.
    /// 0ms optimistic overrides are layered cleanly on top without mutating server `revision`s.
    public func effectiveWorkItems(in snapshot: FlowSnapshotModel) -> [FlowWorkItemModel] {
        applyingOptimisticOverrides(to: rawWorkItems(in: snapshot))
    }

    /// Finds a work item by stable `workId` across both top-level items and nested 1-level `subItems`.
    public func findWorkItem(id: String, in snapshot: FlowSnapshotModel) -> FlowWorkItemModel? {
        guard !id.isEmpty else { return nil }
        for item in effectiveWorkItems(in: snapshot) {
            if item.id == id { return item }
            if let sub = item.subItems.first(where: { $0.id == id }) {
                return sub
            }
        }
        return nil
    }

    /// Computes canonical display groups (`Status | Project`), collapsed running band, and optional Done group.
    /// Matches `server/flow.ts:974-998`: when `workShowDone == false` and a terminal parent has unfinished children,
    /// those unfinished children are promoted to top-level rows so open work is never hidden.
    public func buildWorkProjectionLayout(in snapshot: FlowSnapshotModel) -> WorkProjectionLayout {
        let allItems = effectiveWorkItems(in: snapshot)
        let refNowMs: Double? = snapshot.generatedAt > 0 ? snapshot.generatedAt : nil
        var runningItems: [FlowWorkItemModel] = []
        var doneItems: [FlowWorkItemModel] = []
        var foregroundItems: [FlowWorkItemModel] = []

        func classifyActiveItem(_ item: FlowWorkItemModel) {
            if Self.isBackgroundRunningWorkItem(item, referenceNowMs: refNowMs) {
                runningItems.append(item)
            } else {
                foregroundItems.append(item)
            }
        }

        for item in allItems {
            if Self.isTerminalWorkItem(item) {
                if workShowDone {
                    doneItems.append(item)
                } else {
                    for child in item.subItems where !Self.isTerminalWorkItem(child) {
                        classifyActiveItem(child)
                    }
                }
            } else {
                classifyActiveItem(item)
            }
        }

        var groups: [WorkDisplayGroup] = []
        switch workGroupingMode {
        case .status:
            let needsYou = foregroundItems
                .filter { Self.effectiveIsNeedsYou($0) }
                .sorted { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }
            let needsYouIds = Set(needsYou.map(\.id))
            let stuck = foregroundItems
                .filter { !needsYouIds.contains($0.id) && Self.effectiveIsStuck($0, referenceNowMs: refNowMs) }
                .sorted { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }
            let stuckIds = Set(stuck.map(\.id))
            let ready = foregroundItems.filter {
                !needsYouIds.contains($0.id) && !stuckIds.contains($0.id) && !$0.working && $0.derivedState.lowercased() != "working" && (
                    $0.derivedState.lowercased() == "review" ||
                    $0.hasUnlandedWorktree == true ||
                    $0.verified == true
                )
            }.sorted { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }
            let readyIds = Set(ready.map(\.id))
            let active = foregroundItems.filter {
                !needsYouIds.contains($0.id) && !stuckIds.contains($0.id) && !readyIds.contains($0.id) &&
                ($0.derivedState.lowercased() == "working" || $0.working || $0.derivedState.lowercased() == "active" || $0.status.lowercased() == "active")
            }.sorted { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }
            let activeIds = Set(active.map(\.id))
            let pending = foregroundItems.filter {
                !needsYouIds.contains($0.id) && !stuckIds.contains($0.id) && !readyIds.contains($0.id) && !activeIds.contains($0.id)
            }.sorted { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }

            runningItems.sort { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }
            doneItems.sort { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }

            if !needsYou.isEmpty { groups.append(WorkDisplayGroup(id: "status:needs_you", title: "Needs you", items: needsYou, tone: .amber)) }
            if !stuck.isEmpty { groups.append(WorkDisplayGroup(id: "status:stuck", title: "Stuck", items: stuck, tone: .coral)) }
            if !ready.isEmpty { groups.append(WorkDisplayGroup(id: "status:review", title: "Ready to review", items: ready, tone: .neutral)) }
            if !active.isEmpty { groups.append(WorkDisplayGroup(id: "status:active", title: "In progress", items: active, tone: .neutral)) }
            if !pending.isEmpty { groups.append(WorkDisplayGroup(id: "status:pending", title: "Up next", items: pending, tone: .neutral)) }

        case .project:
            struct ProjectRollupBuilder {
                var doneCount: Int = 0
                var totalCount: Int = 0
                var activeBackends: [String] = []
                var activeBackendSet: Set<String> = []
                var needsYouCount: Int = 0
                var stuckCount: Int = 0
                var countedLeafIds: Set<String> = []
                var countedExceptionIds: Set<String> = []

                mutating func recordPresenceAndExceptions(_ w: FlowWorkItemModel, refNowMs: Double?) {
                    guard w.archivedAt == nil && w.status.lowercased() != "canceled" else { return }
                    if w.working && !WorkspaceState.isTerminalWorkItem(w) {
                        let bList: [String] = {
                            if let active = w.activeBackends, !active.isEmpty { return active }
                            if let b = w.backend?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty { return [b] }
                            return []
                        }()
                        for b in bList where activeBackendSet.insert(b).inserted {
                            activeBackends.append(b)
                        }
                    }
                    if countedExceptionIds.insert(w.id).inserted {
                        if WorkspaceState.isNeedsYouWorkItem(w) {
                            needsYouCount += 1
                        } else if WorkspaceState.isStuckWorkItem(w, referenceNowMs: refNowMs) {
                            stuckCount += 1
                        }
                    }
                }
            }

            // Collect canonical `(projectKey, baseName)` pairs for all rendered project sections
            var keyBasePairs: [(key: String, baseName: String)] = []
            for item in allItems {
                let isPromotedOnlyParent = item.archivedAt != nil
                    || item.status.lowercased() == "canceled"
                    || (Self.isTerminalWorkItem(item) && !workShowDone)
                if isPromotedOnlyParent {
                    for sub in item.subItems where sub.archivedAt == nil && !Self.isTerminalWorkItem(sub) {
                        keyBasePairs.append((
                            key: Self.canonicalWorkProjectKey(for: sub, fallback: item),
                            baseName: Self.workProjectBaseName(for: sub, fallback: item)
                        ))
                    }
                } else {
                    keyBasePairs.append((
                        key: Self.canonicalWorkProjectKey(for: item),
                        baseName: Self.workProjectBaseName(for: item)
                    ))
                }
            }
            let displayNameByKey = Self.disambiguatedProjectLabels(keysAndBaseNames: keyBasePairs)

            var altitudeByProjectKey: [String: ProjectRollupBuilder] = [:]
            for item in allItems {
                let validSubs = item.subItems.filter { $0.archivedAt == nil && $0.status.lowercased() != "canceled" }
                if item.archivedAt != nil || item.status.lowercased() == "canceled" {
                    // Canceled/archived parents hide themselves and promote open children to top-level under each child's own project.
                    for sub in validSubs where !Self.isTerminalWorkItem(sub) {
                        let subKey = Self.canonicalWorkProjectKey(for: sub, fallback: item)
                        var subBuilder = altitudeByProjectKey[subKey] ?? ProjectRollupBuilder()
                        subBuilder.recordPresenceAndExceptions(sub, refNowMs: refNowMs)
                        if subBuilder.countedLeafIds.insert(sub.id).inserted {
                            subBuilder.totalCount += 1
                            if sub.status.lowercased() == "done" { subBuilder.doneCount += 1 }
                        }
                        altitudeByProjectKey[subKey] = subBuilder
                    }
                    continue
                }
                if Self.isTerminalWorkItem(item) && !workShowDone && !validSubs.isEmpty {
                    // Terminal parent hidden while Show Done is OFF: count promoted open children under their own project
                    // and done children under parent's project so rollups always match rendered sections.
                    let parentKey = Self.canonicalWorkProjectKey(for: item)
                    for sub in validSubs {
                        let targetKey = Self.isTerminalWorkItem(sub)
                            ? parentKey
                            : Self.canonicalWorkProjectKey(for: sub, fallback: item)
                        var subBuilder = altitudeByProjectKey[targetKey] ?? ProjectRollupBuilder()
                        subBuilder.recordPresenceAndExceptions(sub, refNowMs: refNowMs)
                        if subBuilder.countedLeafIds.insert(sub.id).inserted {
                            subBuilder.totalCount += 1
                            if sub.status.lowercased() == "done" { subBuilder.doneCount += 1 }
                        }
                        altitudeByProjectKey[targetKey] = subBuilder
                    }
                    continue
                }
                // Visible parent: attribute both the parent and its nested children strictly to the parent's project
                // section (where those children actually render!) so rollups, backends, and exceptions always reconcile 1:1.
                let key = Self.canonicalWorkProjectKey(for: item)
                var builder = altitudeByProjectKey[key] ?? ProjectRollupBuilder()
                builder.recordPresenceAndExceptions(item, refNowMs: refNowMs)
                if !validSubs.isEmpty {
                    for sub in validSubs {
                        builder.recordPresenceAndExceptions(sub, refNowMs: refNowMs)
                        if builder.countedLeafIds.insert(sub.id).inserted {
                            builder.totalCount += 1
                            if sub.status.lowercased() == "done" { builder.doneCount += 1 }
                        }
                    }
                    altitudeByProjectKey[key] = builder
                } else {
                    if builder.countedLeafIds.insert(item.id).inserted {
                        builder.totalCount += 1
                        if item.status.lowercased() == "done" { builder.doneCount += 1 }
                    }
                    altitudeByProjectKey[key] = builder
                }
            }

            // In Project grouping, keep each project's running Work items LOCAL to that project
            // (never exiled to a detached global bottom drawer!) so header rollups & active backends
            // always reconcile visually with the rows right underneath.
            var order: [String] = []
            var seenOrder = Set<String>()
            var foregroundByKey: [String: [FlowWorkItemModel]] = [:]
            var runningByKey: [String: [FlowWorkItemModel]] = [:]

            for item in foregroundItems {
                let key = Self.canonicalWorkProjectKey(for: item)
                if seenOrder.insert(key).inserted { order.append(key) }
                foregroundByKey[key, default: []].append(item)
            }
            for item in runningItems {
                let key = Self.canonicalWorkProjectKey(for: item)
                if seenOrder.insert(key).inserted { order.append(key) }
                runningByKey[key, default: []].append(item)
            }
            // Global bottom running drawer is strictly for Status grouping.
            runningItems.removeAll()
            doneItems.sort { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }

            for key in order {
                let sortedForeground = (foregroundByKey[key] ?? []).sorted { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }
                let sortedRunning = (runningByKey[key] ?? []).sorted { Self.compareWorkItems($0, $1, referenceNowMs: refNowMs) }
                if !sortedForeground.isEmpty || !sortedRunning.isEmpty {
                    let b = altitudeByProjectKey[key] ?? ProjectRollupBuilder()
                    let displayLabel = displayNameByKey[key] ?? key
                    let summary = WorkProjectAltitudeSummary(
                        projectKey: key,
                        projectName: displayLabel,
                        doneCount: b.doneCount,
                        totalCount: b.totalCount,
                        activeBackends: b.activeBackends,
                        needsYouCount: b.needsYouCount,
                        stuckCount: b.stuckCount
                    )
                    let tone: WorkDisplayGroup.Tone =
                        summary.needsYouCount > 0 ? .amber : (summary.stuckCount > 0 ? .coral : .neutral)
                    groups.append(WorkDisplayGroup(
                        id: "project:\(key)",
                        title: displayLabel,
                        items: sortedForeground,
                        runningItems: sortedRunning,
                        tone: tone,
                        projectAltitude: summary
                    ))
                }
            }
        }

        return WorkProjectionLayout(groups: groups, runningItems: runningItems, doneItems: doneItems)
    }

    /// True when `Flow: Work` should render the canonical `WorkSurfaceView` rather than legacy stream lanes.
    public func shouldRenderWorkSurface(in snapshot: FlowSnapshotModel) -> Bool {
        if activeWorkDetailId != nil { return true }
        if !effectiveWorkItems(in: snapshot).isEmpty || !snapshot.unlinkedActiveSessions.isEmpty {
            return true
        }
        // Empty workspace with no legacy streams/goals renders WorkSurfaceView (+ Add work…)
        let hasLegacyGoals = snapshot.decisions.contains(where: { $0.kind == .goal })
        return snapshot.streams.isEmpty && !hasLegacyGoals
    }

    /// Ordered stable `workId`s currently visible & navigable via `J`/`K` (and `↑`/`↓`) in `WorkSurfaceView`.
    /// Respects collapsed Project Altitude sections and auto-collapsed completed milestone sub-items.
    /// Never returns session IDs!
    public func navigableWorkIds(in snapshot: FlowSnapshotModel) -> [String] {
        let layout = buildWorkProjectionLayout(in: snapshot)
        var ids: [String] = []
        func appendItemAndSubItems(_ item: FlowWorkItemModel) {
            ids.append(item.id)
            if let rollup = Self.subItemRollup(for: item), rollup.allDone, !expandedCompletedMilestoneIds.contains(item.id) {
                return
            }
            for sub in item.subItems {
                ids.append(sub.id)
            }
        }
        for group in layout.groups {
            if let alt = group.projectAltitude, isWorkProjectCollapsed(alt) {
                continue
            }
            for item in group.items {
                appendItemAndSubItems(item)
            }
            if let alt = group.projectAltitude, !group.runningItems.isEmpty, isProjectRunningExpanded(for: alt.projectKey) {
                for item in group.runningItems {
                    appendItemAndSubItems(item)
                }
            }
        }
        if !collapseRunningWork {
            for item in layout.runningItems {
                appendItemAndSubItems(item)
            }
        }
        if workShowDone {
            for item in layout.doneItems {
                appendItemAndSubItems(item)
            }
        }
        return ids
    }

    // MARK: - ADHD-Calm Tasks Projections (`Now` · `Milestones`)

    public enum CalmGlyphTone: Equatable, Sendable {
        case amber
        case coral
        case emeraldRing
        case monochrome
    }

    public enum NowPriorityTier: Int, Comparable, Equatable, Sendable {
        case needsYou = 0
        case stuck = 1
        case ready = 2

        public static func < (lhs: NowPriorityTier, rhs: NowPriorityTier) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public struct NowEntry: Identifiable, Equatable, Sendable {
        public let id: String
        public let tier: NowPriorityTier
        public let title: String
        public let contextLabel: String?
        public let verb: String
        public let glyphTone: CalmGlyphTone
        public let flowItem: FlowItemModel?
        public let workItem: FlowWorkItemModel?
        public let createdAt: Double

        public init(
            id: String,
            tier: NowPriorityTier,
            title: String,
            contextLabel: String?,
            verb: String,
            glyphTone: CalmGlyphTone,
            flowItem: FlowItemModel? = nil,
            workItem: FlowWorkItemModel? = nil,
            createdAt: Double = 0
        ) {
            self.id = id
            self.tier = tier
            self.title = title
            self.contextLabel = contextLabel
            self.verb = verb
            self.glyphTone = glyphTone
            self.flowItem = flowItem
            self.workItem = workItem
            self.createdAt = createdAt
        }
    }

    public struct NowProjection: Equatable, Sendable {
        public let entries: [NowEntry]
        public let splitIntoSections: Bool
        public let actionNeeded: [NowEntry]
        public let readyToLand: [NowEntry]
        public let runningTasks: [FlowWorkItemModel]
        public let runningUnlinkedSessions: [FlowUnlinkedSessionModel]
        public let runningCount: Int

        public init(
            entries: [NowEntry],
            splitIntoSections: Bool,
            actionNeeded: [NowEntry],
            readyToLand: [NowEntry],
            runningTasks: [FlowWorkItemModel],
            runningUnlinkedSessions: [FlowUnlinkedSessionModel] = [],
            runningCount: Int
        ) {
            self.entries = entries
            self.splitIntoSections = splitIntoSections
            self.actionNeeded = actionNeeded
            self.readyToLand = readyToLand
            self.runningTasks = runningTasks
            self.runningUnlinkedSessions = runningUnlinkedSessions
            self.runningCount = runningCount
        }
    }

    public struct MilestoneRepoOption: Equatable, Sendable {
        public let key: String
        public let label: String

        public init(key: String, label: String) {
            self.key = key
            self.label = label
        }
    }

    public struct MilestoneGroupView: Equatable, Sendable {
        public let milestone: FlowWorkItemModel
        public let doneCount: Int
        public let totalCount: Int
        public let completed: Bool
        public let untouchedUpcoming: Bool
        public let autoCollapsed: Bool
        public let activeBackends: [String]
        public let openTasks: [FlowWorkItemModel]
        public let allTasks: [FlowWorkItemModel]

        public init(
            milestone: FlowWorkItemModel,
            doneCount: Int,
            totalCount: Int,
            completed: Bool,
            untouchedUpcoming: Bool,
            autoCollapsed: Bool,
            activeBackends: [String],
            openTasks: [FlowWorkItemModel],
            allTasks: [FlowWorkItemModel]
        ) {
            self.milestone = milestone
            self.doneCount = doneCount
            self.totalCount = totalCount
            self.completed = completed
            self.untouchedUpcoming = untouchedUpcoming
            self.autoCollapsed = autoCollapsed
            self.activeBackends = activeBackends
            self.openTasks = openTasks
            self.allTasks = allTasks
        }
    }

    public struct MilestonesProjection: Equatable, Sendable {
        public let distinctRepos: [MilestoneRepoOption]
        public let activeMilestones: [MilestoneGroupView]
        public let quietMilestones: [MilestoneGroupView]
        public let otherTasks: [FlowWorkItemModel]
        public let completedTasks: [FlowWorkItemModel]
        public let completedCount: Int

        public init(
            distinctRepos: [MilestoneRepoOption],
            activeMilestones: [MilestoneGroupView],
            quietMilestones: [MilestoneGroupView],
            otherTasks: [FlowWorkItemModel],
            completedTasks: [FlowWorkItemModel],
            completedCount: Int
        ) {
            self.distinctRepos = distinctRepos
            self.activeMilestones = activeMilestones
            self.quietMilestones = quietMilestones
            self.otherTasks = otherTasks
            self.completedTasks = completedTasks
            self.completedCount = completedCount
        }
    }

    /// Strict 1-Dot Color Budget: returns concise 1-2 word neutral right-side micro-verb (ALWAYS drawn in muted neutral ink!).
    public static func calmWorkRowMicroVerb(for item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> String? {
        let nowMs = referenceNowMs ?? (Date().timeIntervalSince1970 * 1000.0)
        if isCanceledWorkItem(item) { return "Canceled" }
        if isTerminalWorkItem(item) { return "Done" }
        if isNeedsYouWorkItem(item) { return "Approve" }
        if let until = item.snoozedUntil, until > nowMs { return "Snoozed" }
        if item.isDownstreamBlockedOnly == true { return "Queued" }
        if isStuckWorkItem(item, referenceNowMs: nowMs) {
            if let reason = item.stuckReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                return reason
            }
            if item.goalCheckPassed == false { return "Check failed" }
            return "Stuck"
        }
        if item.goalStatus?.lowercased() == "verifying" { return "Checking" }
        // Check active work BEFORE review/unlanded/verified so actively running tasks NEVER falsely claim Ready to land!
        if isActivelyWorkingWorkItem(item) { return "Running" }
        if isReadyForReviewOrLanding(item, referenceNowMs: nowMs) {
            return "Ready to land"
        }
        let ds = item.derivedState.lowercased()
        let st = item.status.lowercased()
        if st == "pending" || ds == "pending" { return "Queued" }
        return nil
    }

    /// Strict 1-Dot Color Budget: ONLY the 6pt left glyph carries semantic color.
    public static func calmWorkRowGlyphTone(for item: FlowWorkItemModel, referenceNowMs: Double? = nil) -> CalmGlyphTone {
        let nowMs = referenceNowMs ?? (Date().timeIntervalSince1970 * 1000.0)
        if isCanceledWorkItem(item) { return .monochrome }
        if isTerminalWorkItem(item) { return .emeraldRing }
        if isNeedsYouWorkItem(item) { return .amber }
        if let until = item.snoozedUntil, until > nowMs { return .monochrome }
        if item.isDownstreamBlockedOnly == true { return .monochrome }
        if isStuckWorkItem(item, referenceNowMs: nowMs) { return .coral }
        if isActivelyWorkingWorkItem(item) { return .monochrome }
        if isReadyForReviewOrLanding(item, referenceNowMs: nowMs) { return .emeraldRing }
        return .monochrome
    }

    public static func nowVerb(for flowItem: FlowItemModel) -> String {
        switch flowItem.kind {
        case .approval: return "Approve"
        case .plan: return "Review plan"
        case .question: return "Answer"
        case .decision: return "Decide"
        case .hold: return "Needs input"
        case .goal:
            let gs = flowItem.goalStatus?.lowercased() ?? ""
            if gs == "met" { return flowItem.goalVerified == true ? "Ready to land" : "Review" }
            if gs == "exhausted" { return "Turn budget" }
            if gs == "paused" { return "Paused" }
            return "Needs input"
        case .outcome, .unknown:
            return "Review"
        }
    }

    /// Projects ADHD-Calm `Now` (tactical, human-actionable only):
    /// - Priority order: runtime approvals/plans/questions/decisions (`needsYou`) -> root `Stuck` tasks -> `Ready to review`/`Ready to land`.
    /// - NEVER includes raw `kind == "milestone"` containers.
    /// - NEVER includes `isDownstreamBlockedOnly == true` tasks (they stay calmly queued in `Milestones`).
    /// - ZERO section headers when `<= 7` items; splits into 2 monochrome headers (`Action needed` / `Ready to land`) only when `> 7`.
    /// - Quietly running concrete tasks collect cleanly into `runningTasks` for the collapsed monochrome footer (`N running quietly ▸`).
    public func buildNowProjection(in snapshot: FlowSnapshotModel) -> NowProjection {
        let nowMs = snapshot.generatedAt > 0 ? snapshot.generatedAt : (Date().timeIntervalSince1970 * 1000.0)
        let allItems = effectiveWorkItems(in: snapshot)
        var flatTasks: [FlowWorkItemModel] = []
        func collectTasks(_ list: [FlowWorkItemModel]) {
            for item in list {
                if item.archivedAt != nil { continue }
                if !item.isMilestone {
                    flatTasks.append(item)
                }
                if !item.subItems.isEmpty {
                    collectTasks(item.subItems)
                }
            }
        }
        collectTasks(allItems)

        var taskById: [String: FlowWorkItemModel] = [:]
        for t in flatTasks { taskById[t.id] = t }

        func taskContextLabel(_ task: FlowWorkItemModel) -> String? {
            if let mt = task.milestoneTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !mt.isEmpty {
                return mt
            }
            let pn = task.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pn.isEmpty && pn != "Workspace" && pn != "Multi-repo" {
                return pn
            }
            return nil
        }

        func isSnoozed(_ item: FlowWorkItemModel) -> Bool {
            if let until = item.snoozedUntil, until > nowMs { return true }
            return false
        }

        var entries: [NowEntry] = []
        var representedWorkIds = Set<String>()

        // Index all live & snoozed runtime decisions by workId and sessionId so parent tasks whose
        // attention is purely inherited from a child task or descendant session never emit phantom `Approve` rows.
        var decisionWorkIds = Set<String>()
        var decisionSessionIds = Set<String>()
        for fi in snapshot.decisions + snapshot.snoozed {
            if let wid = fi.workId, !wid.isEmpty { decisionWorkIds.insert(wid) }
            if !fi.sessionId.isEmpty { decisionSessionIds.insert(fi.sessionId) }
        }
        var childSessionsByParent: [String: [String]] = [:]
        for s in sessions {
            if let p = s.parent, !p.isEmpty {
                childSessionsByParent[p, default: []].append(s.id)
            }
            if let r = s.reviewOf, !r.isEmpty {
                childSessionsByParent[r, default: []].append(s.id)
            }
        }
        func descendantSessionIds(of rootId: String) -> Set<String> {
            var visited = Set<String>()
            var queue = childSessionsByParent[rootId] ?? []
            while let cur = queue.popLast() {
                if visited.insert(cur).inserted {
                    if let more = childSessionsByParent[cur] {
                        queue.append(contentsOf: more)
                    }
                }
            }
            return visited
        }
        func hasAnyChildTaskNeedingAttention(_ item: FlowWorkItemModel) -> Bool {
            for sub in item.subItems {
                if Self.isNeedsYouWorkItem(sub) || decisionWorkIds.contains(sub.id) {
                    return true
                }
                if let sid = sub.sessionId, !sid.isEmpty, decisionSessionIds.contains(sid) {
                    return true
                }
                if let dt = sub.delegateThread, !dt.isEmpty, decisionSessionIds.contains(dt) {
                    return true
                }
                if !sub.subItems.isEmpty && hasAnyChildTaskNeedingAttention(sub) {
                    return true
                }
            }
            return false
        }
        func isInheritedAttentionOnly(_ task: FlowWorkItemModel) -> Bool {
            // Direct Goal waiting on human always needs attention on this task itself.
            if task.goalStatus?.lowercased() == "needs_human" { return false }
            let ownSessions = [task.sessionId, task.delegateThread].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            // If this task's own session already has a live or snoozed decision in the snapshot, it is already represented.
            if ownSessions.contains(where: { decisionSessionIds.contains($0) }) {
                return true
            }
            if hasAnyChildTaskNeedingAttention(task) {
                return true
            }
            for sid in ownSessions {
                if !descendantSessionIds(of: sid).isDisjoint(with: decisionSessionIds) {
                    return true
                }
            }
            return false
        }

        // 1. Runtime approvals / plans / questions / holds / decisions / goals from `snapshot.decisions`
        for fi in snapshot.decisions {
            if let until = fi.snoozedUntil, until > nowMs { continue }
            let isRuntimeOrDecision: Bool = {
                switch fi.kind {
                case .approval, .plan, .question, .hold, .decision: return true
                default: return false
                }
            }()
            let linkedTask = fi.workId.flatMap { taskById[$0] }
            // NEVER drop live human runtime requests (`approval`/`plan`/`question`/`hold`/`decision`)
            // just because their linked work item was snoozed or marked terminal!
            if !isRuntimeOrDecision, let lt = linkedTask, Self.isTerminalWorkItem(lt) || isSnoozed(lt) { continue }
            if !isRuntimeOrDecision && fi.kind == .goal && linkedTask != nil {
                continue
            }
            let isMetGoal = (fi.kind == .goal && fi.goalStatus?.lowercased() == "met")
            let tier: NowPriorityTier = isMetGoal ? .ready : .needsYou
            let glyphTone: CalmGlyphTone = isMetGoal
                ? .emeraldRing
                : (fi.kind == .decision ? .monochrome : .amber)
            if let wid = fi.workId, !wid.isEmpty {
                representedWorkIds.insert(wid)
            }
            let ctxLabel: String? = {
                var parts: [String] = []
                if let mt = linkedTask?.milestoneTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !mt.isEmpty {
                    parts.append(mt)
                } else {
                    let pn = fi.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !pn.isEmpty && pn != "Workspace" {
                        parts.append(pn)
                    }
                }
                let rawTitle = (fi.title.isEmpty ? fi.sessionTitle : fi.title).trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanSummary = fi.summary
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                let cleanSession = fi.sessionTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                let genericSummaries: Set<String> = [
                    "permission prompt", "approval requested", "waiting for approval",
                    "tool approval", "needs approval", "needs input", "action needed",
                ]
                let hasSpecificSummary = !cleanSummary.isEmpty
                    && cleanSummary.caseInsensitiveCompare(rawTitle) != .orderedSame
                    && !genericSummaries.contains(cleanSummary.lowercased())
                if hasSpecificSummary {
                    parts.append(cleanSummary)
                } else if !cleanSession.isEmpty
                    && cleanSession.caseInsensitiveCompare(rawTitle) != .orderedSame
                    && cleanSession.caseInsensitiveCompare(parts.first ?? "") != .orderedSame {
                    parts.append(cleanSession)
                } else if !cleanSummary.isEmpty && cleanSummary.caseInsensitiveCompare(rawTitle) != .orderedSame {
                    parts.append(cleanSummary)
                }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            }()
            entries.append(NowEntry(
                id: fi.id,
                tier: tier,
                title: fi.title.isEmpty ? fi.sessionTitle : fi.title,
                contextLabel: ctxLabel,
                verb: Self.nowVerb(for: fi),
                glyphTone: glyphTone,
                flowItem: fi,
                workItem: isRuntimeOrDecision ? nil : linkedTask,
                createdAt: fi.createdAt
            ))
        }

        // 2. Concrete tasks directly needing human input (not already represented above or inherited from children)
        for task in flatTasks {
            if Self.isTerminalWorkItem(task) || isSnoozed(task) || representedWorkIds.contains(task.id) { continue }
            if Self.isNeedsYouWorkItem(task) {
                if isInheritedAttentionOnly(task) { continue }
                representedWorkIds.insert(task.id)
                entries.append(NowEntry(
                    id: "work:\(task.id)",
                    tier: .needsYou,
                    title: task.title.isEmpty ? "Untitled task" : task.title,
                    contextLabel: taskContextLabel(task),
                    verb: "Approve",
                    glyphTone: .amber,
                    workItem: task,
                    createdAt: task.updatedAt
                ))
            }
        }

        // 3. Root Stuck concrete tasks (strictly excluding `isDownstreamBlockedOnly == true` and milestones!)
        for task in flatTasks {
            if Self.isTerminalWorkItem(task) || isSnoozed(task) || representedWorkIds.contains(task.id) { continue }
            if task.isDownstreamBlockedOnly == true { continue }
            if Self.isStuckWorkItem(task, referenceNowMs: nowMs) {
                representedWorkIds.insert(task.id)
                let verb: String = {
                    if let reason = task.stuckReason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
                        return reason
                    }
                    if task.goalCheckPassed == false { return "Check failed" }
                    return "Stuck"
                }()
                entries.append(NowEntry(
                    id: "work:\(task.id)",
                    tier: .stuck,
                    title: task.title.isEmpty ? "Untitled task" : task.title,
                    contextLabel: taskContextLabel(task),
                    verb: verb,
                    glyphTone: .coral,
                    workItem: task,
                    createdAt: task.updatedAt
                ))
            }
        }

        // 4. Ready to review / Ready to land concrete tasks (strictly excluding working, downstream-blocked, and milestones!)
        for task in flatTasks {
            if Self.isTerminalWorkItem(task) || isSnoozed(task) || representedWorkIds.contains(task.id) { continue }
            if Self.isReadyForReviewOrLanding(task, referenceNowMs: nowMs) {
                representedWorkIds.insert(task.id)
                entries.append(NowEntry(
                    id: "work:\(task.id)",
                    tier: .ready,
                    title: task.title.isEmpty ? "Untitled task" : task.title,
                    contextLabel: taskContextLabel(task),
                    verb: "Ready to land",
                    glyphTone: .emeraldRing,
                    workItem: task,
                    createdAt: task.updatedAt
                ))
            }
        }

        var decisionOrder: [String: Int] = [:]
        for (idx, fi) in snapshot.decisions.enumerated() {
            decisionOrder[fi.id] = idx
        }
        entries.sort { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.tier == .needsYou {
                let da = decisionOrder[a.id]
                let db = decisionOrder[b.id]
                if let da, let db, da != db { return da < db }
                if (da != nil) != (db != nil) { return da != nil }
                return a.createdAt != b.createdAt ? a.createdAt < b.createdAt : a.id < b.id
            }
            return a.createdAt != b.createdAt ? a.createdAt > b.createdAt : a.id < b.id
        }

        let runningTasks = flatTasks.filter { task in
            !Self.isTerminalWorkItem(task)
                && !representedWorkIds.contains(task.id)
                && Self.isActivelyWorkingWorkItem(task)
        }.sorted { Self.compareWorkItems($0, $1, referenceNowMs: nowMs) }

        // Include actively working unlinked sessions so `N running quietly ▸` ALWAYS equals the exact expanded list count!
        var seenRunningSessionIds = Set<String>()
        for rt in runningTasks {
            if let sid = rt.sessionId, !sid.isEmpty { seenRunningSessionIds.insert(sid) }
            if let dt = rt.delegateThread, !dt.isEmpty { seenRunningSessionIds.insert(dt) }
        }
        for e in entries {
            if let sid = e.flowItem?.sessionId, !sid.isEmpty { seenRunningSessionIds.insert(sid) }
            if let sid = e.workItem?.sessionId, !sid.isEmpty { seenRunningSessionIds.insert(sid) }
            if let dt = e.workItem?.delegateThread, !dt.isEmpty { seenRunningSessionIds.insert(dt) }
        }
        var runningUnlinkedSessions: [FlowUnlinkedSessionModel] = []
        for u in snapshot.unlinkedActiveSessions where !u.sessionId.isEmpty {
            let stLower = u.status.lowercased()
            guard stLower == "working" || stLower == "running" else { continue }
            if seenRunningSessionIds.insert(u.sessionId).inserted {
                runningUnlinkedSessions.append(u)
            }
        }
        if runningTasks.isEmpty && runningUnlinkedSessions.isEmpty {
            for st in snapshot.streams where st.state == .working && !st.sessionId.isEmpty {
                if seenRunningSessionIds.insert(st.sessionId).inserted {
                    runningUnlinkedSessions.append(FlowUnlinkedSessionModel(
                        sessionId: st.sessionId,
                        title: st.title,
                        projectName: st.projectName,
                        backend: st.backend,
                        status: "working",
                        lastActivity: st.lastActivity,
                        summary: st.summary
                    ))
                }
            }
        }

        let actionNeeded = entries.filter { $0.tier == .needsYou || $0.tier == .stuck }
        let readyToLand = entries.filter { $0.tier == .ready }

        return NowProjection(
            entries: entries,
            splitIntoSections: entries.count > 7,
            actionNeeded: actionNeeded,
            readyToLand: readyToLand,
            runningTasks: runningTasks,
            runningUnlinkedSessions: runningUnlinkedSessions,
            runningCount: runningTasks.count + runningUnlinkedSessions.count
        )
    }

    /// Projects ADHD-Calm `Milestones` (strategic big picture):
    /// - Active milestones at top level with progress (`done/total`) + active backends + open child tasks nested beneath.
    /// - Completed (`milestoneCompleted`) & untouched upcoming-only milestones auto-collapsed to 1 quiet whisper line.
    /// - Loose non-milestone open tasks in `Other tasks`.
    /// - Completed loose tasks in `completedTasks` for the quiet bottom disclosure `Completed · N ▸`.
    /// - Distinct active repos computed for borderless `All repos ▾` filter (shown ONLY when `> 1` repo).
    public func buildMilestonesProjection(in snapshot: FlowSnapshotModel) -> MilestonesProjection {
        let nowMs = snapshot.generatedAt > 0 ? snapshot.generatedAt : (Date().timeIntervalSince1970 * 1000.0)
        let items = effectiveWorkItems(in: snapshot)

        // Collect canonical `(key, baseName)` pairs for disambiguated repo labels (including unfinished children of canceled/archived milestones)
        var keyBasePairs: [(key: String, baseName: String)] = []
        for item in items {
            if item.archivedAt == nil && item.status.lowercased() != "canceled" {
                if !(item.isMilestone && (item.projectKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)) {
                    keyBasePairs.append((key: Self.canonicalWorkProjectKey(for: item), baseName: Self.workProjectBaseName(for: item)))
                }
            }
            for sub in item.subItems where sub.archivedAt == nil && sub.status.lowercased() != "canceled" {
                keyBasePairs.append((key: Self.canonicalWorkProjectKey(for: sub, fallback: item), baseName: Self.workProjectBaseName(for: sub, fallback: item)))
            }
        }
        let labelsByKey = Self.disambiguatedProjectLabels(keysAndBaseNames: keyBasePairs)

        var activeRepoMap: [String: String] = [:]
        func registerActiveRepo(_ w: FlowWorkItemModel, fallback: FlowWorkItemModel? = nil) {
            guard w.archivedAt == nil && w.status.lowercased() != "canceled" && !Self.isTerminalWorkItem(w) else { return }
            let rawPK = w.projectKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rawPN = w.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
            if w.isMilestone && rawPK.isEmpty { return }
            if rawPK.isEmpty && (rawPN.isEmpty || rawPN == "Workspace" || rawPN == "Multi-repo") { return }
            let key = Self.canonicalWorkProjectKey(for: w, fallback: fallback)
            if activeRepoMap[key] == nil {
                activeRepoMap[key] = labelsByKey[key] ?? (rawPN.isEmpty ? key : rawPN)
            }
        }
        for item in items {
            if item.archivedAt == nil && item.status.lowercased() != "canceled" {
                registerActiveRepo(item)
            }
            // Even if a parent milestone/task was canceled or archived, keep its unfinished children's repos active!
            for sub in item.subItems {
                registerActiveRepo(sub, fallback: item)
            }
        }
        let distinctRepos = activeRepoMap.map { MilestoneRepoOption(key: $0.key, label: $0.value) }.sorted {
            let cmp = $0.label.localizedStandardCompare($1.label)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return $0.key < $1.key
        }

        let activeFilter: String? = {
            guard distinctRepos.count > 1, let sel = workSelectedRepoFilter, distinctRepos.contains(where: { $0.key == sel }) else {
                return nil
            }
            return sel
        }()

        func itemMatchesRepo(_ w: FlowWorkItemModel, fallback: FlowWorkItemModel? = nil) -> Bool {
            guard let filter = activeFilter else { return true }
            return Self.canonicalWorkProjectKey(for: w, fallback: fallback) == filter
        }

        var activeMilestones: [MilestoneGroupView] = []
        var quietMilestones: [MilestoneGroupView] = []
        var otherTasks: [FlowWorkItemModel] = []
        var completedTasks: [FlowWorkItemModel] = []

        for item in items {
            if item.archivedAt != nil {
                // Promote unfinished non-archived children of archived milestones/parents so open work never vanishes!
                for sub in item.subItems where sub.archivedAt == nil && itemMatchesRepo(sub, fallback: item) {
                    if Self.isTerminalWorkItem(sub) {
                        completedTasks.append(sub)
                    } else {
                        otherTasks.append(sub)
                    }
                }
                continue
            }

            if item.isMilestone {
                if item.status.lowercased() == "canceled" {
                    // Promote unfinished children of canceled milestones into `Other tasks` so open work never hides!
                    for sub in item.subItems where sub.archivedAt == nil && itemMatchesRepo(sub, fallback: item) {
                        if Self.isTerminalWorkItem(sub) {
                            completedTasks.append(sub)
                        } else {
                            otherTasks.append(sub)
                        }
                    }
                    continue
                }
                let validSubs = item.subItems.filter { $0.archivedAt == nil && $0.status.lowercased() != "canceled" }
                // Strictly filter children by `activeFilter` even when the milestone itself matches the repo
                // so multi-repo milestones NEVER leak other-repo children!
                let filteredSubs: [FlowWorkItemModel] = activeFilter == nil
                    ? validSubs
                    : validSubs.filter { itemMatchesRepo($0, fallback: item) }
                if activeFilter != nil && !itemMatchesRepo(item) && filteredSubs.isEmpty {
                    continue
                }

                let openTasks = filteredSubs
                    .filter { !Self.isTerminalWorkItem($0) }
                    .sorted { Self.compareWorkItems($0, $1, referenceNowMs: nowMs) }
                let totalCount = (activeFilter == nil ? item.milestoneTotalCount : nil) ?? filteredSubs.count
                let doneCount = (activeFilter == nil ? item.milestoneDoneCount : nil) ?? filteredSubs.filter { $0.status.lowercased() == "done" }.count
                let completed = (activeFilter == nil ? item.milestoneCompleted : nil) ?? (totalCount >= 1 && doneCount == totalCount)

                let hasStartedOrHotTask = openTasks.contains { t in
                    let st = t.status.lowercased()
                    return st == "active" || st == "review" || st == "blocked"
                        || t.working
                        || Self.isNeedsYouWorkItem(t)
                        || Self.isStuckWorkItem(t, referenceNowMs: nowMs)
                        || t.hasUnlandedWorktree == true
                }
                let untouchedUpcoming = !completed && doneCount == 0 && !hasStartedOrHotTask
                let autoCollapsed = completed || untouchedUpcoming

                var backendSet = Set<String>()
                var activeBackends: [String] = []
                for t in openTasks where t.working {
                    let bList: [String] = {
                        if let active = t.activeBackends, !active.isEmpty { return active }
                        if let b = t.backend?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty { return [b] }
                        return []
                    }()
                    for b in bList where backendSet.insert(b).inserted {
                        activeBackends.append(b)
                    }
                }

                let view = MilestoneGroupView(
                    milestone: item,
                    doneCount: doneCount,
                    totalCount: totalCount,
                    completed: completed,
                    untouchedUpcoming: untouchedUpcoming,
                    autoCollapsed: autoCollapsed,
                    activeBackends: activeBackends,
                    openTasks: openTasks,
                    allTasks: filteredSubs
                )
                if autoCollapsed {
                    quietMilestones.append(view)
                } else {
                    activeMilestones.append(view)
                }
                continue
            }

            // Loose non-milestone task
            if !itemMatchesRepo(item) {
                if activeFilter != nil {
                    for sub in item.subItems where sub.archivedAt == nil && itemMatchesRepo(sub, fallback: item) {
                        if Self.isTerminalWorkItem(sub) {
                            completedTasks.append(sub)
                        } else {
                            otherTasks.append(sub)
                        }
                    }
                }
                continue
            }

            if Self.isTerminalWorkItem(item) {
                completedTasks.append(item)
                for sub in item.subItems where sub.archivedAt == nil && !Self.isTerminalWorkItem(sub) && itemMatchesRepo(sub, fallback: item) {
                    otherTasks.append(sub)
                }
            } else {
                // Strictly filter nested sub-items by `activeFilter` so ordinary parent tasks never leak other-repo children!
                if activeFilter != nil && !item.subItems.isEmpty {
                    let matchedSubs = item.subItems.filter { $0.archivedAt == nil && itemMatchesRepo($0, fallback: item) }
                    otherTasks.append(matchedSubs.count == item.subItems.count ? item : Self.copyWorkItem(item, subItems: matchedSubs))
                } else {
                    otherTasks.append(item)
                }
            }
        }

        quietMilestones.sort { a, b in
            if a.completed != b.completed { return !a.completed }
            if a.milestone.updatedAt != b.milestone.updatedAt { return a.milestone.updatedAt > b.milestone.updatedAt }
            return a.milestone.id < b.milestone.id
        }
        otherTasks.sort { Self.compareWorkItems($0, $1, referenceNowMs: nowMs) }
        completedTasks.sort { Self.compareWorkItems($0, $1, referenceNowMs: nowMs) }

        return MilestonesProjection(
            distinctRepos: distinctRepos,
            activeMilestones: activeMilestones,
            quietMilestones: quietMilestones,
            otherTasks: otherTasks,
            completedTasks: completedTasks,
            completedCount: completedTasks.count
        )
    }

    /// Ordered stable IDs currently navigable via `J`/`K` in `Now`.
    public func navigableNowIds(in snapshot: FlowSnapshotModel) -> [String] {
        let proj = buildNowProjection(in: snapshot)
        var ids = proj.entries.map(\.id)
        if nowRunningExpanded {
            for t in proj.runningTasks {
                ids.append("work:\(t.id)")
            }
            for u in proj.runningUnlinkedSessions {
                ids.append("session:\(u.sessionId)")
            }
        }
        return ids
    }

    /// Ordered stable `workId`s currently visible & navigable via `J`/`K` in `Milestones`.
    public func navigableMilestonesWorkIds(in snapshot: FlowSnapshotModel) -> [String] {
        let proj = buildMilestonesProjection(in: snapshot)
        var ids: [String] = []
        for m in proj.activeMilestones {
            ids.append(m.milestone.id)
            if !collapsedActiveMilestoneIds.contains(m.milestone.id) {
                for t in m.openTasks { ids.append(t.id) }
            }
        }
        for m in proj.quietMilestones {
            ids.append(m.milestone.id)
            if expandedCompletedMilestoneIds.contains(m.milestone.id) {
                for t in m.allTasks { ids.append(t.id) }
            }
        }
        for t in proj.otherTasks {
            ids.append(t.id)
            if let rollup = Self.subItemRollup(for: t), rollup.allDone, !expandedCompletedMilestoneIds.contains(t.id) {
                continue
            }
            for sub in t.subItems where sub.archivedAt == nil && !Self.isTerminalWorkItem(sub) {
                ids.append(sub.id)
            }
        }
        if workShowDone {
            for t in proj.completedTasks {
                ids.append(t.id)
            }
        }
        return ids
    }

    /// Ordered stable IDs currently navigable via `J`/`K` in the active Flow/Tasks mode.
    public func navigableFlowIds(in snapshot: FlowSnapshotModel) -> [String] {
        switch flowDisplayMode {
        case .focus:
            let nowIds = navigableNowIds(in: snapshot)
            if !nowIds.isEmpty { return nowIds }
            if flowShowSnoozed {
                return snapshot.snoozed.map(\.id)
            }
            return []
        case .overview:
            if shouldRenderWorkSurface(in: snapshot) {
                return navigableMilestonesWorkIds(in: snapshot)
            }
            let activeProject = resolvedFlowProjectFilter(in: snapshot)
            let visibleStreams = activeProject.map { proj in
                snapshot.streams.filter { $0.projectName == proj }
            } ?? snapshot.streams
            let needsYou = visibleStreams.filter { $0.state == .needsYou }
            let working = visibleStreams.filter { $0.state == .working }
            let ready = visibleStreams.filter { $0.state == .ready }
            let ordered = needsYou + working + ready
            if !ordered.isEmpty {
                return ordered.map(\.sessionId)
            }
            return visibleStreams.map(\.sessionId)
        case .routines:
            return nonDraftRoutines.map(\.id)
        }
    }

    /// Applies a refreshed `FlowSnapshotModel` while preserving stable-ID selection across removals,
    /// and surfacing a calm dissolving `"Resolved by worker"` whisper when the focused item is withdrawn.
    public func applyFlowSnapshot(_ next: FlowSnapshotModel) {
        let prevSnap = flowSnapshot
        let prevFocusedItem: FlowItemModel? = {
            guard let prev = prevSnap else { return nil }
            return resolvedFocusedFlowItem(in: prev)
        }()

        flowSnapshot = next

        // Reconcile optimistic Work overrides cleanly against incoming live SSE snapshots:
        // if an item isn't mid-flight and the server snapshot has advanced past `baseRevision`
        // (or an optimistically archived item is no longer present), prune the override cleanly.
        if !optimisticWorkOverridesById.isEmpty {
            let liveById: [String: FlowWorkItemModel] = {
                var map: [String: FlowWorkItemModel] = [:]
                for item in rawWorkItems(in: next) {
                    map[item.id] = item
                    for sub in item.subItems {
                        map[sub.id] = sub
                    }
                }
                return map
            }()
            var pruned = optimisticWorkOverridesById
            for (wid, ov) in optimisticWorkOverridesById {
                guard !workActionInFlightIds.contains(wid) else { continue }
                if let serverItem = liveById[wid] {
                    if serverItem.revision > ov.baseRevision {
                        pruned.removeValue(forKey: wid)
                    }
                } else if ov.archived {
                    pruned.removeValue(forKey: wid)
                }
            }
            optimisticWorkOverridesById = pruned
        }

        // Auto-reset Overview project filter back to "All" when <= 1 project exists or the selected project disappeared.
        if let selProject = flowSelectedProjectFilter {
            let distinct = next.digest?.distinctProjects ?? []
            if distinct.count <= 1 || !distinct.contains(selProject) {
                flowSelectedProjectFilter = nil
            }
        }

        // Auto-reset Milestones repo filter back to "All repos" when <= 1 active repo exists or the selected repo disappeared.
        if let selRepo = workSelectedRepoFilter {
            let distinct = buildMilestonesProjection(in: next).distinctRepos
            if distinct.count <= 1 || !distinct.contains(where: { $0.key == selRepo }) {
                workSelectedRepoFilter = nil
            }
        }

        // Unwind inline Now triage card if the triaged FlowItem disappeared from decisions.
        if let triageId = activeNowTriageFlowItemId,
           !next.decisions.contains(where: { $0.id == triageId }) {
            activeNowTriageFlowItemId = nil
        }

        // Prune stale explicit Quick Capture repo path if it no longer exists in this host's known repos.
        if let explicit = workQuickCaptureRepoPath.map(Self.normalizedCanonicalPath), !explicit.isEmpty {
            let validPaths = Set(quickCaptureRepoOptions(in: next).map(\.path))
            if !validPaths.contains(explicit) {
                workQuickCaptureRepoPath = nil
            }
        }

        // Preserve stable `workId` selection and active `WorkDetailView` cleanly across refreshes.
        let nextWorkIds = navigableMilestonesWorkIds(in: next)
        let nextWorkIdSet = Set(nextWorkIds)
        if let selW = selectedWorkId, nextWorkIdSet.contains(selW) {
            // Keep exact stable workId pinned across reorders/removals.
        } else {
            selectedWorkId = nextWorkIds.first
        }
        if let detailId = activeWorkDetailId {
            if let freshDetail = findWorkItem(id: detailId, in: next) {
                // Invalidate any cached Land-to-Branch preview if the work item's bound session changed!
                if workDetailFinishPreviewWorkId == detailId,
                   let boundSid = workDetailFinishPreviewSessionId,
                   freshDetail.sessionId != boundSid {
                    workLandPreviewRequestGen &+= 1
                    workDetailFinishPreview = nil
                    workDetailFinishPreviewSessionId = nil
                    workDetailFinishLoading = false
                }
            } else {
                activeWorkDetailId = nil
                workDetailBackStack.removeAll()
                workLandPreviewRequestGen &+= 1
                workDetailFinishConfirmOpen = false
                workDetailFinishPreview = nil
                workDetailFinishPreviewWorkId = nil
                workDetailFinishPreviewSessionId = nil
                workDetailFinishLoading = false
            }
        }

        let nextDecisionIds = Set(next.decisions.map(\.id))
        let nextSnoozedIds = Set(next.snoozed.map(\.id))
        let nextNowIds = Set(navigableNowIds(in: next))
        let nextStreamIds = Set(navigableFlowIds(in: next))

        if flowDisplayMode == .overview {
            if shouldRenderWorkSurface(in: next) {
                selectedFlowItemId = selectedWorkId
            } else if let sel = selectedFlowItemId, nextStreamIds.contains(sel) {
                // Keep exact stable stream ID selected across reorders/removals.
            } else {
                selectedFlowItemId = navigableFlowIds(in: next).first
            }
        } else {
            if let sel = selectedFlowItemId,
               nextNowIds.contains(sel) || nextDecisionIds.contains(sel) || (flowShowSnoozed && nextSnoozedIds.contains(sel)) {
                // Stable-ID survival: keep cursor pinned to the exact same `Now` row (`work:<id>`, `session:<id>`, or decision) across live refreshes!
            } else if let prevSel = selectedFlowItemId,
                      prevSel.hasPrefix("work:") || prevSel.hasPrefix("session:") {
                // Previously selected concrete task or running session turned terminal / left `Now`:
                // clear selection cleanly to `nil` rather than auto-jumping onto an unrelated decision!
                selectedFlowItemId = nil
            } else {
                if let prevItem = prevFocusedItem,
                   prevItem.kind == .decision,
                   !nextDecisionIds.contains(prevItem.id),
                   !nextSnoozedIds.contains(prevItem.id),
                   !recentlyActedFlowItemIds.contains(prevItem.id),
                   let artId = prevItem.artifactId,
                   let art = resolvedSpaceArtifact(id: artId),
                   art.reviewState == "withdrawn" || (DecisionPayloadModel.parse(from: art.content)?.withdrawnAt != nil) {
                    withdrawnBannerItem = (id: prevItem.id, title: prevItem.title, shownAt: elapsedTime)
                    flowBannerSpring.snap(to: 0.05)
                    flowBannerSpring.animate(to: 1.0)
                }
                selectedFlowItemId = navigableNowIds(in: next).first ?? next.focus?.id ?? next.decisions.first?.id
            }
        }

        // Prune acted IDs that have settled out of the active decisions list.
        recentlyActedFlowItemIds = recentlyActedFlowItemIds.filter { nextDecisionIds.contains($0) }

        // Warm serene Decision Zero pulse when Flow transitions cleanly from pending decisions to All clear
        if let prev = prevSnap, !prev.decisions.isEmpty, next.decisions.isEmpty {
            triggerDecisionZeroPulse()
        }
        onFlowSnapshotApplied?()
        markDirty()
    }
}
