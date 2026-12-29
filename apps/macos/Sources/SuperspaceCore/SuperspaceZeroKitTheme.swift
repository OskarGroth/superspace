import CoreGraphics
import Foundation
import ZeroKitCore
import ZeroKitUI
import simd

/// Canonical Superspace design-system bridge onto ZeroKit (`ZeroKitCore.Theme` + `ZeroKitUI.MacOSControls`
/// + `ZeroKitCore.TextFieldGroup`).
///
/// Preserves Superspace's Dark Obsidian & Light Opal ceramic monochrome identity (`respectsSystemAccent = false`)
/// so `ZeroKitUI` controls inherit 120 Hz spring physics, LiftLayer glass lenses, focus rings, and accessibility
/// without ever being overridden by stock macOS system accents.
public enum SuperspaceZeroKitTheme {

    /// Dark Obsidian & Light Opal calibrated `ZeroKitCore.Theme`.
    public static let obsidianOpal = ZeroKitCore.Theme(
        id: "superspace_obsidian_opal",
        displayName: "Superspace Obsidian / Opal",
        radiusScale: 0.96,
        glassStrength: 0.92,
        darkPalette: ZeroKitPalette(
            isLight: false,
            light: 0,
            canvasBg:        SIMD4<Float>(0.035, 0.037, 0.043, 1.0),
            surface:         SIMD4<Float>(0.075, 0.078, 0.088, 1.0),
            surfaceElevated: SIMD4<Float>(0.114, 0.118, 0.132, 1.0),
            surfaceSubtle:   SIMD4<Float>(0.055, 0.058, 0.066, 1.0),
            border:          SIMD4<Float>(1.0, 1.0, 1.0, 0.10),
            borderStrong:    SIMD4<Float>(1.0, 1.0, 1.0, 0.22),
            textPrimary:     SIMD4<Float>(0.955, 0.960, 0.972, 1.0),
            textSecondary:   SIMD4<Float>(0.680, 0.700, 0.742, 1.0),
            textMuted:       SIMD4<Float>(0.485, 0.505, 0.548, 1.0),
            accent:          SIMD4<Float>(0.925, 0.935, 0.955, 1.0),
            accentSoft:      SIMD4<Float>(0.925, 0.935, 0.955, 0.18),
            good:            SIMD4<Float>(0.240, 0.820, 0.540, 1.0),
            warn:            SIMD4<Float>(0.960, 0.740, 0.240, 1.0),
            danger:          SIMD4<Float>(0.960, 0.360, 0.400, 1.0),
            glassTint:       SIMD4<Float>(0.065, 0.070, 0.082, 0.54),
            glassBorder:     SIMD4<Float>(1.0, 1.0, 1.0, 0.16)
        ),
        lightPalette: ZeroKitPalette(
            isLight: true,
            light: 1,
            canvasBg:        SIMD4<Float>(0.958, 0.956, 0.952, 1.0),
            surface:         SIMD4<Float>(0.992, 0.991, 0.988, 1.0),
            surfaceElevated: SIMD4<Float>(1.000, 1.000, 0.998, 1.0),
            surfaceSubtle:   SIMD4<Float>(0.930, 0.928, 0.924, 1.0),
            border:          SIMD4<Float>(0.08, 0.09, 0.11, 0.10),
            borderStrong:    SIMD4<Float>(0.08, 0.09, 0.11, 0.22),
            textPrimary:     SIMD4<Float>(0.082, 0.086, 0.098, 1.0),
            textSecondary:   SIMD4<Float>(0.320, 0.332, 0.362, 1.0),
            textMuted:       SIMD4<Float>(0.395, 0.408, 0.438, 1.0),
            accent:          SIMD4<Float>(0.095, 0.100, 0.115, 1.0),
            accentSoft:      SIMD4<Float>(0.095, 0.100, 0.115, 0.12),
            good:            SIMD4<Float>(0.110, 0.580, 0.350, 1.0),
            warn:            SIMD4<Float>(0.780, 0.500, 0.060, 1.0),
            danger:          SIMD4<Float>(0.820, 0.210, 0.240, 1.0),
            glassTint:       SIMD4<Float>(0.985, 0.983, 0.978, 0.72),
            glassBorder:     SIMD4<Float>(0.08, 0.09, 0.11, 0.14)
        ),
        darkControlSurfaces: ControlSurfaceTokens(
            controlFill:           SIMD4<Float>(0.135, 0.140, 0.154, 1.0),
            controlFillPressed:    SIMD4<Float>(0.195, 0.202, 0.220, 1.0),
            controlFillDisabled:   SIMD4<Float>(0.085, 0.088, 0.098, 1.0),
            trackOff:              SIMD4<Float>(0.150, 0.155, 0.170, 1.0),
            trackOffPressed:       SIMD4<Float>(0.200, 0.206, 0.224, 1.0),
            switchTrackOn:         SIMD4<Float>(0.910, 0.920, 0.942, 1.0),
            switchTrackOnPressed:  SIMD4<Float>(0.810, 0.822, 0.850, 1.0),
            switchTrackOff:        SIMD4<Float>(0.165, 0.172, 0.190, 1.0),
            switchTrackOffPressed: SIMD4<Float>(0.215, 0.224, 0.244, 1.0),
            thumbFill:             SIMD4<Float>(0.960, 0.965, 0.980, 1.0),
            thumbFillOn:           SIMD4<Float>(0.065, 0.070, 0.082, 1.0),
            fieldBg:               SIMD4<Float>(0.062, 0.065, 0.074, 1.0),
            fieldBorder:           SIMD4<Float>(1.0, 1.0, 1.0, 0.14),
            popUpFill:             SIMD4<Float>(0.125, 0.130, 0.144, 1.0),
            popUpFillOpen:         SIMD4<Float>(0.175, 0.182, 0.198, 1.0),
            popUpBorder:           SIMD4<Float>(1.0, 1.0, 1.0, 0.16),
            labelPrimary:          SIMD4<Float>(0.955, 0.960, 0.972, 1.0),
            labelSecondary:        SIMD4<Float>(0.680, 0.700, 0.742, 1.0),
            labelDisabled:         SIMD4<Float>(0.420, 0.438, 0.475, 1.0),
            accent:                SIMD4<Float>(0.925, 0.935, 0.955, 1.0),
            accentPressed:         SIMD4<Float>(0.820, 0.832, 0.860, 1.0),
            accentDisabled:        SIMD4<Float>(0.360, 0.372, 0.400, 1.0),
            accentForeground:      SIMD4<Float>(0.045, 0.048, 0.058, 1.0),
            focusRing:             SIMD4<Float>(0.925, 0.935, 0.955, 0.85),
            divider:               SIMD4<Float>(1.0, 1.0, 1.0, 0.10)
        ),
        lightControlSurfaces: ControlSurfaceTokens(
            controlFill:           SIMD4<Float>(0.910, 0.908, 0.902, 1.0),
            controlFillPressed:    SIMD4<Float>(0.848, 0.845, 0.838, 1.0),
            controlFillDisabled:   SIMD4<Float>(0.942, 0.940, 0.936, 1.0),
            trackOff:              SIMD4<Float>(0.855, 0.852, 0.845, 1.0),
            trackOffPressed:       SIMD4<Float>(0.795, 0.792, 0.785, 1.0),
            switchTrackOn:         SIMD4<Float>(0.105, 0.110, 0.125, 1.0),
            switchTrackOnPressed:  SIMD4<Float>(0.185, 0.192, 0.212, 1.0),
            switchTrackOff:        SIMD4<Float>(0.840, 0.838, 0.832, 1.0),
            switchTrackOffPressed: SIMD4<Float>(0.780, 0.778, 0.772, 1.0),
            thumbFill:             SIMD4<Float>(1.000, 1.000, 1.000, 1.0),
            thumbFillOn:           SIMD4<Float>(1.000, 1.000, 1.000, 1.0),
            fieldBg:               SIMD4<Float>(0.996, 0.995, 0.992, 1.0),
            fieldBorder:           SIMD4<Float>(0.08, 0.09, 0.11, 0.15),
            popUpFill:             SIMD4<Float>(0.985, 0.984, 0.980, 1.0),
            popUpFillOpen:         SIMD4<Float>(0.925, 0.923, 0.918, 1.0),
            popUpBorder:           SIMD4<Float>(0.08, 0.09, 0.11, 0.16),
            labelPrimary:          SIMD4<Float>(0.082, 0.086, 0.098, 1.0),
            labelSecondary:        SIMD4<Float>(0.340, 0.352, 0.382, 1.0),
            labelDisabled:         SIMD4<Float>(0.580, 0.590, 0.615, 1.0),
            accent:                SIMD4<Float>(0.095, 0.100, 0.115, 1.0),
            accentPressed:         SIMD4<Float>(0.190, 0.198, 0.218, 1.0),
            accentDisabled:        SIMD4<Float>(0.650, 0.658, 0.678, 1.0),
            accentForeground:      SIMD4<Float>(0.990, 0.990, 0.992, 1.0),
            focusRing:             SIMD4<Float>(0.095, 0.100, 0.115, 0.78),
            divider:               SIMD4<Float>(0.08, 0.09, 0.11, 0.10)
        ),
        respectsSystemAccent: false
    )

    /// Builds a cross-platform `ZeroKitCore.TextFieldGroup` for Superspace's pairing modal fields
    /// with fail-closed security & inspector redaction (`pairHostURL` visible in UI + `redactInInspector: true`,
    /// `pairHostCode` masked `isSecure: true`).
    public static func makePairHostFieldGroup(
        initialURL: String = "",
        initialCode: String = ""
    ) -> ZeroKitCore.TextFieldGroup {
        ZeroKitCore.TextFieldGroup([
            (
                TextFieldDescriptor(
                    id: SecondaryTextFieldID.pairHostURL.rawValue,
                    label: "Host URL",
                    placeholder: "https://your-mac.ts.net",
                    multiline: false,
                    isSecure: false,
                    redactInInspector: true,
                    fontSizePt: 12.0,
                    fontRole: .mono,
                    keyboardKind: .url,
                    returnKeyKind: .next
                ),
                initialURL
            ),
            (
                TextFieldDescriptor(
                    id: SecondaryTextFieldID.pairHostCode.rawValue,
                    label: "Pairing Code",
                    placeholder: "6-digit code",
                    multiline: false,
                    isSecure: true,
                    redactInInspector: true,
                    fontSizePt: 12.0,
                    fontRole: .mono,
                    keyboardKind: .ascii,
                    returnKeyKind: .go
                ),
                initialCode
            )
        ])
    }

    /// Builds a canonical `ZeroKitCore.TextFieldDescriptor` corresponding to any `SecondaryTextFieldID`.
    public static func descriptor(for fieldID: SecondaryTextFieldID) -> TextFieldDescriptor {
        switch fieldID {
        case .commandPaletteQuery:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Command Palette", placeholder: "Type a command…", isSearchField: true, keyboardKind: .webSearch, returnKeyKind: .search)
        case .commandPaletteSubAction:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Action Filter", placeholder: "Filter actions…", isSearchField: true, keyboardKind: .webSearch, returnKeyKind: .done)
        case .settingsSearch:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Search Settings", placeholder: "Search settings…", isSearchField: true, keyboardKind: .webSearch, returnKeyKind: .search)
        case .settingsNewProfileName:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Profile Name", placeholder: "work", returnKeyKind: .done)
        case .findInThread:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Find in Thread", placeholder: "Find…", isSearchField: true, keyboardKind: .webSearch, returnKeyKind: .search)
        case .appWindowFilter:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Filter Windows", placeholder: "Filter windows…", isSearchField: true, keyboardKind: .webSearch, returnKeyKind: .search)
        case .documentReviewNote:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Review Feedback", placeholder: "Add feedback…", multiline: true, returnKeyKind: .default)
        case .newSessionFolderSearch:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Folder Search", placeholder: "Filter folders…", isSearchField: true, keyboardKind: .webSearch, returnKeyKind: .next)
        case .newSessionPrompt:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Initial Prompt", placeholder: "Describe what to build…", multiline: true, returnKeyKind: .send)
        case .pairHostURL:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Host URL", placeholder: "https://your-mac.ts.net", redactInInspector: true, fontRole: .mono, keyboardKind: .url, returnKeyKind: .next)
        case .pairHostCode:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Pairing Code", placeholder: "6-digit code", isSecure: true, redactInInspector: true, fontRole: .mono, keyboardKind: .ascii, returnKeyKind: .go)
        case .goalObjective:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Goal Objective", placeholder: "What does done look like?", multiline: true, returnKeyKind: .default)
        case .goalCheckCommand:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Verification Command", placeholder: "npm test", fontRole: .mono, keyboardKind: .ascii, returnKeyKind: .go)
        case .workQuickCapture:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Quick Capture", placeholder: "Capture a task…", returnKeyKind: .done)
        case .routinePrompt:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Routine Prompt", placeholder: "What should run?", returnKeyKind: .next)
        case .routineSchedule:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Routine Schedule", placeholder: "0 9 * * 1-5", fontRole: .mono, keyboardKind: .ascii, returnKeyKind: .next)
        case .routineCheckCommand:
            return TextFieldDescriptor(id: fieldID.rawValue, label: "Routine Check", placeholder: "Optional command", fontRole: .mono, keyboardKind: .ascii, returnKeyKind: .done)
        }
    }
}
