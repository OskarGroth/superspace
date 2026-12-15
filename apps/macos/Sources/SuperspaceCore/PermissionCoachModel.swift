import Foundation

// MARK: - Guided TCC Permission Coach Model (Pure Swift — Zero AppKit / SwiftUI)

/// macOS TCC permission categories monitored by Superspace's local Permission Coach.
public enum TCCPermissionKind: String, CaseIterable, Equatable, Sendable, Codable {
    case screenRecording = "screen_recording"
    case accessibility = "accessibility"
    case microphone = "microphone"
    case inputMonitoring = "input_monitoring"
}

/// Plain-English doctor status item for one macOS TCC permission.
public struct PermissionCoachItem: Identifiable, Equatable, Sendable, Codable {
    public var id: String { kind.rawValue }
    public let kind: TCCPermissionKind
    public let granted: Bool
    public let title: String
    public let why: String
    public let settingsURLString: String

    public init(
        kind: TCCPermissionKind,
        granted: Bool,
        title: String,
        why: String,
        settingsURLString: String
    ) {
        self.kind = kind
        self.granted = granted
        self.title = title
        self.why = why
        self.settingsURLString = settingsURLString
    }
}

/// Snapshot of live macOS TCC grant booleans fed into `PermissionCoachModel.diagnose(_:)`.
public struct PermissionCoachStatusSnapshot: Equatable, Sendable, Codable {
    public let screenRecording: Bool
    public let accessibility: Bool
    public let microphone: Bool
    public let inputMonitoring: Bool

    public init(
        screenRecording: Bool,
        accessibility: Bool,
        microphone: Bool,
        inputMonitoring: Bool
    ) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
        self.inputMonitoring = inputMonitoring
    }
}

/// Structured readiness report produced by `PermissionCoachModel.diagnose(_:)`.
public struct PermissionCoachReport: Equatable, Sendable, Codable {
    public let items: [PermissionCoachItem]
    public let allGranted: Bool
    public let grantedCount: Int
    public let totalCount: Int
    public let summary: String

    public init(
        items: [PermissionCoachItem],
        allGranted: Bool,
        grantedCount: Int,
        totalCount: Int,
        summary: String
    ) {
        self.items = items
        self.allGranted = allGranted
        self.grantedCount = grantedCount
        self.totalCount = totalCount
        self.summary = summary
    }
}

/// Pure-Swift doctor model for macOS TCC permissions and post-TCC relaunch arguments.
public enum PermissionCoachModel {
    public static let afterTCCRestartFlag: String = "--after-tcc-restart"

    /// Deep-link URL string opening the exact Privacy & Security pane in macOS System Settings.
    public static func settingsURLString(for kind: TCCPermissionKind) -> String {
        switch kind {
        case .screenRecording:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .accessibility:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        case .microphone:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .inputMonitoring:
            return "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        }
    }

    /// Computes plain-English doctor items and overall readiness summary from live TCC booleans.
    public static func diagnose(_ snapshot: PermissionCoachStatusSnapshot) -> PermissionCoachReport {
        let items: [PermissionCoachItem] = [
            PermissionCoachItem(
                kind: .screenRecording,
                granted: snapshot.screenRecording,
                title: "Screen Recording",
                why: "Lets Superspace stream live app windows and send granted snapshots to your local model.",
                settingsURLString: settingsURLString(for: .screenRecording)
            ),
            PermissionCoachItem(
                kind: .accessibility,
                granted: snapshot.accessibility,
                title: "Accessibility",
                why: "Reads UI controls and performs explicit, verified actions inside apps you grant.",
                settingsURLString: settingsURLString(for: .accessibility)
            ),
            PermissionCoachItem(
                kind: .microphone,
                granted: snapshot.microphone,
                title: "Microphone",
                why: "Enables local-first hold-to-talk dictation and voice mode strictly on your own host.",
                settingsURLString: settingsURLString(for: .microphone)
            ),
            PermissionCoachItem(
                kind: .inputMonitoring,
                granted: snapshot.inputMonitoring,
                title: "Input Monitoring",
                why: "Listens globally for Double-Esc emergency stop so you can halt desktop control instantly.",
                settingsURLString: settingsURLString(for: .inputMonitoring)
            )
        ]

        let grantedCount = items.filter(\.granted).count
        let totalCount = items.count
        let allGranted = (grantedCount == totalCount)
        let missingTitles = items.filter { !$0.granted }.map(\.title)

        let summary: String
        if allGranted {
            summary = "All \(totalCount) macOS permissions granted — Embodied Desktop and voice are ready."
        } else if missingTitles.count == 1 {
            summary = "\(grantedCount) of \(totalCount) permissions granted — \(missingTitles[0]) still needed."
        } else {
            summary = "\(grantedCount) of \(totalCount) permissions granted — \(missingTitles.joined(separator: ", ")) still needed."
        }

        return PermissionCoachReport(
            items: items,
            allGranted: allGranted,
            grantedCount: grantedCount,
            totalCount: totalCount,
            summary: summary
        )
    }

    /// Builds sanitized post-TCC relaunch arguments (excluding `argv[0]`), ensuring `--after-tcc-restart`
    /// is appended exactly once and transient harness flags are never carried over.
    public static func relaunchArguments(from currentArgs: [String]) -> [String] {
        var result: [String] = []
        let droppedBinary = Array(currentArgs.dropFirst())
        var idx = 0
        while idx < droppedBinary.count {
            let arg = droppedBinary[idx]
            if arg == afterTCCRestartFlag {
                idx += 1
                continue
            }
            if arg == "--pair" {
                // Never forward one-time pair secrets across relaunch!
                idx += 2
                continue
            }
            if arg.hasPrefix("--pair=") {
                idx += 1
                continue
            }
            result.append(arg)
            idx += 1
        }
        result.append(afterTCCRestartFlag)
        return result
    }

    public static func isAfterTCCRestart(arguments: [String]) -> Bool {
        arguments.contains(afterTCCRestartFlag)
    }
}
