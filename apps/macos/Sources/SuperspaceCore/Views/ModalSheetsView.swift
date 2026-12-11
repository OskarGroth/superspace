import Foundation
import CoreGraphics
import simd

// MARK: - Modal Sheet State Models (AppKit-Free, iOS/iPadOS/visionOS Portable)

/// State for the pure-Metal Floating Liquid Glass "New Session" sheet (`⌘N`).
public struct NewSessionSheetState {
    public var isOpen: Bool
    public var folders: [String]
    public var selectedFolderIndex: Int
    public var backends: [(label: String, id: String)]
    public var selectedBackendIndex: Int
    public var modes: [(label: String, id: String)]
    public var selectedModeIndex: Int
    public var promptText: String
    public var errorMessage: String?
    public var isSubmitting: Bool

    public static let defaultBackends: [(label: String, id: String)] = [
        ("Claude", "claude"),
        ("Codex", "codex"),
        ("Gemini", "antigravity")
    ]

    public static let defaultModes: [(label: String, id: String)] = [
        ("Ask", "default"),
        ("Accept edits", "acceptEdits"),
        ("Auto", "auto"),
        ("Plan", "plan")
    ]

    public init(
        isOpen: Bool = false,
        folders: [String] = [],
        selectedFolderIndex: Int = 0,
        backends: [(label: String, id: String)] = NewSessionSheetState.defaultBackends,
        selectedBackendIndex: Int = 0,
        modes: [(label: String, id: String)] = NewSessionSheetState.defaultModes,
        selectedModeIndex: Int = 0,
        promptText: String = "",
        errorMessage: String? = nil,
        isSubmitting: Bool = false
    ) {
        self.isOpen = isOpen
        self.folders = folders
        self.selectedFolderIndex = selectedFolderIndex
        self.backends = backends
        self.selectedBackendIndex = selectedBackendIndex
        self.modes = modes
        self.selectedModeIndex = selectedModeIndex
        self.promptText = promptText
        self.errorMessage = errorMessage
        self.isSubmitting = isSubmitting
    }

    public var selectedFolder: String {
        guard !folders.isEmpty else { return "" }
        let idx = max(0, min(folders.count - 1, selectedFolderIndex))
        return folders[idx]
    }

    public var selectedBackendId: String {
        guard !backends.isEmpty else { return "claude" }
        let idx = max(0, min(backends.count - 1, selectedBackendIndex))
        return backends[idx].id
    }

    public var selectedModeId: String {
        guard !modes.isEmpty else { return "default" }
        let idx = max(0, min(modes.count - 1, selectedModeIndex))
        return modes[idx].id
    }

    public var canSubmit: Bool {
        !isSubmitting && !promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public mutating func cycleFolder(delta: Int) {
        guard !folders.isEmpty else {
            selectedFolderIndex = 0
            return
        }
        let count = folders.count
        let clamped = max(0, min(count - 1, selectedFolderIndex))
        let next = ((clamped + delta) % count + count) % count
        selectedFolderIndex = next
        errorMessage = nil
    }

    public mutating func selectFolder(at index: Int) {
        guard !folders.isEmpty else {
            selectedFolderIndex = 0
            return
        }
        selectedFolderIndex = max(0, min(folders.count - 1, index))
        errorMessage = nil
    }

    public mutating func selectBackend(at index: Int) {
        guard !backends.isEmpty else {
            selectedBackendIndex = 0
            return
        }
        selectedBackendIndex = max(0, min(backends.count - 1, index))
        errorMessage = nil
    }

    public mutating func selectMode(at index: Int) {
        guard !modes.isEmpty else {
            selectedModeIndex = 0
            return
        }
        selectedModeIndex = max(0, min(modes.count - 1, index))
        errorMessage = nil
    }

    public mutating func appendPromptText(_ text: String) {
        guard !text.isEmpty else { return }
        promptText.append(text)
        errorMessage = nil
    }

    public mutating func backspacePrompt() {
        guard !promptText.isEmpty else { return }
        promptText.removeLast()
        errorMessage = nil
    }

    public mutating func reset(folders rawFolders: [String], activeCwd: String? = nil) {
        var unique: [String] = []
        unique.reserveCapacity(rawFolders.count + 1)

        if let cwd = activeCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            unique.append(cwd)
        }
        for folder in rawFolders {
            let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !unique.contains(trimmed) {
                unique.append(trimmed)
            }
        }
        if unique.isEmpty {
            let cwd = FileManager.default.currentDirectoryPath
            if !cwd.isEmpty { unique.append(cwd) }
            let home = NSHomeDirectory()
            if !home.isEmpty && !unique.contains(home) { unique.append(home) }
        }

        self.folders = unique
        if let cwd = activeCwd?.trimmingCharacters(in: .whitespacesAndNewlines),
           !cwd.isEmpty,
           let idx = unique.firstIndex(of: cwd) {
            self.selectedFolderIndex = idx
        } else {
            self.selectedFolderIndex = 0
        }

        if backends.isEmpty {
            self.backends = Self.defaultBackends
        }
        self.selectedBackendIndex = max(0, min(backends.count - 1, selectedBackendIndex))

        if modes.isEmpty {
            self.modes = Self.defaultModes
        }
        self.selectedModeIndex = max(0, min(modes.count - 1, selectedModeIndex))

        self.promptText = ""
        self.errorMessage = nil
        self.isSubmitting = false
    }
}

/// State for the pure-Metal Floating Liquid Glass "Pair Host" 6-digit code sheet (`⌘P`).
public struct PairHostSheetState: Equatable, Sendable {
    public var isOpen: Bool
    public var codeDigits: String
    public var statusMessage: String?
    public var isError: Bool
    public var isSubmitting: Bool

    public static let maxCodeLength: Int = 6

    public init(
        isOpen: Bool = false,
        codeDigits: String = "",
        statusMessage: String? = nil,
        isError: Bool = false,
        isSubmitting: Bool = false
    ) {
        self.isOpen = isOpen
        self.codeDigits = String(codeDigits.filter { $0.isASCII && $0.isNumber }.prefix(Self.maxCodeLength))
        self.statusMessage = statusMessage
        self.isError = isError
        self.isSubmitting = isSubmitting
    }

    public var isComplete: Bool {
        codeDigits.count == Self.maxCodeLength
    }

    public var canSubmit: Bool {
        isComplete && !isSubmitting
    }

    /// Appends numeric digits from `input` (supports single keystrokes and pasted codes like `"123-456"`),
    /// clamping strictly to 6 digits.
    public mutating func appendCharacter(_ input: String) {
        guard !isSubmitting else { return }
        let digits = input.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return }
        let remaining = Self.maxCodeLength - codeDigits.count
        guard remaining > 0 else { return }
        codeDigits.append(contentsOf: digits.prefix(remaining))
        if isError {
            statusMessage = nil
            isError = false
        }
    }

    public mutating func backspace() {
        guard !isSubmitting, !codeDigits.isEmpty else { return }
        codeDigits.removeLast()
        if isError {
            statusMessage = nil
            isError = false
        }
    }

    public mutating func reset() {
        codeDigits = ""
        statusMessage = nil
        isError = false
        isSubmitting = false
    }
}

// MARK: - Modal Sheet Hit Actions & Regions

public enum ModalSheetHitAction: Equatable, Sendable {
    case dismissSheet
    case selectNewSessionFolder(Int)
    case cycleNewSessionFolder(Int)
    case selectNewSessionBackend(Int)
    case selectNewSessionMode(Int)
    case focusNewSessionPrompt
    case submitNewSession
    case focusPairCode
    case submitPairCode
}

public struct ModalSheetHitRegion: Equatable, Sendable {
    public let rectPt: CGRect
    public let action: ModalSheetHitAction

    public init(rectPt: CGRect, action: ModalSheetHitAction) {
        self.rectPt = rectPt
        self.action = action
    }
}

// MARK: - Stateless Floating Liquid Glass Modal Sheet Views (`.skyTop`)

/// Pure-Metal Floating Liquid Glass modal sheets (`New Session` and `Pair Host`) rendered in `.skyTop`.
/// Quiet obsidian sci-fi aesthetic with full Dark Obsidian / Nordic Daylight parity and zero AppKit dependency.
public enum ModalSheetsView {
    /// Renders the centered Floating Liquid Glass "New Session" sheet and returns its hit regions
    /// (in back-to-front painter order matching `topHitRegion` reverse lookup) plus the prompt well rect in points.
    public static func renderNewSessionSheet(
        ctx: RenderContext,
        sheet: NewSessionSheetState,
        hostLabel: String,
        elapsedTime: Double,
        windowW: Float,
        windowH: Float
    ) -> (hitRegions: [ModalSheetHitRegion], promptFieldRectPt: CGRect?) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        ctx.activeLayer = .skyTop

        var hits: [ModalSheetHitRegion] = []
        hits.reserveCapacity(24)

        // 1. Full-window serene dimming scrim (outside click dismisses sheet)
        let scrimCol = mixColor(
            SIMD4<Float>(0.008, 0.012, 0.026, 0.44),
            SIMD4<Float>(0.05, 0.09, 0.16, 0.20),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)
        hits.append(ModalSheetHitRegion(
            rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
            action: .dismissSheet
        ))

        // 2. Sheet geometry
        let sheetW: Float = min(544, max(364, windowW - 72))
        let hasQuickFolderChips = sheet.folders.count > 1
        let hasError = !(sheet.errorMessage ?? "").isEmpty

        let headerH: Float = 54
        let folderBlockH: Float = hasQuickFolderChips ? 88 : 60
        let backendBlockH: Float = 56
        let modeBlockH: Float = 56
        let promptWellH: Float = 72
        let promptBlockH: Float = 22 + promptWellH + 8
        let errorBlockH: Float = hasError ? 24 : 0
        let footerH: Float = 54
        let bodyPadTop: Float = 14
        let sectionGap: Float = 12

        let sheetH: Float = headerH
            + bodyPadTop
            + folderBlockH + sectionGap
            + backendBlockH + sectionGap
            + modeBlockH + sectionGap
            + promptBlockH
            + errorBlockH
            + footerH

        let sheetX: Float = (windowW - sheetW) * 0.5
        let sheetY: Float = max(44, min(windowH - sheetH - 28, (windowH - sheetH) * 0.44))
        let sheetClip = SIMD4<Float>(sheetX * scale, sheetY * scale, sheetW * scale, sheetH * scale)
        let sheetBounds = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))

        // Absorb interior clicks so clicking non-control card space keeps focus instead of dismissing
        hits.append(ModalSheetHitRegion(rectPt: sheetBounds, action: .focusNewSessionPrompt))

        // 3. Soft elevation shadow + 4-pass Dual-Kawase Liquid Glass card + top specular highlight
        ctx.addShadowRect(x: sheetX, y: sheetY + 14, w: sheetW, h: sheetH, radius: 20, spread: 36, opacity: 0.46)
        ctx.addSkyGlassRect(
            x: sheetX, y: sheetY, w: sheetW, h: sheetH, radius: 20,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )
        let specularSheen = mixColor(SIMD4<Float>(1, 1, 1, 0.14), SIMD4<Float>(1, 1, 1, 0.55), pal.light)
        ctx.addSolidRect(
            x: sheetX + 20, y: sheetY + 1, w: sheetW - 40, h: 0.75, radius: 0,
            fill: specularSheen, opacity: 1.0, clipPx: sheetClip
        )

        let padX: Float = 22
        let innerX = sheetX + padX
        let innerW = sheetW - padX * 2

        let quietPillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.08, 0.12, 0.22, 0.075), pal.light)
        let wellFill = mixColor(SIMD4<Float>(0.015, 0.022, 0.042, 0.48), SIMD4<Float>(1, 1, 1, 0.62), pal.light)
        let wellBorder = mixColor(SIMD4<Float>(1, 1, 1, 0.14), SIMD4<Float>(0.08, 0.12, 0.22, 0.14), pal.light)
        let selectedPillFill = mixColor(
            SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.22),
            SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.15),
            pal.light
        )
        let selectedPillBorder = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.62)

        // 4. Header: ⌘N badge + Title + Host pill + Close button
        ctx.addSolidRect(
            x: innerX, y: sheetY + 17, w: 32, h: 20, radius: 6,
            fill: quietPillFill, border: pal.glassBorder, borderWidth: 0.6,
            opacity: 1.0, clipPx: sheetClip
        )
        ctx.drawLine(
            "⌘N",
            x: innerX + 6, y: sheetY + 20.5,
            role: .monoMedium, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.94, clipPx: sheetClip
        )
        ctx.drawLine(
            "New Session",
            x: innerX + 41, y: sheetY + 17,
            role: .semibold, sizePt: 15,
            color: pal.skyTextPrimary, opacity: 1.0, clipPx: sheetClip
        )

        let closeSize: Float = 24
        let closeRect = CGRect(
            x: CGFloat(sheetX + sheetW - padX - closeSize),
            y: CGFloat(sheetY + 15),
            width: CGFloat(closeSize),
            height: CGFloat(closeSize)
        )
        ctx.addSolidRect(
            x: Float(closeRect.minX), y: Float(closeRect.minY),
            w: closeSize, h: closeSize, radius: 12,
            fill: quietPillFill, border: pal.glassBorder, borderWidth: 0.65,
            opacity: 1.0, clipPx: sheetClip
        )
        let xGlyphW = Float(atlas.measureWidth(text: "✕", role: .medium, sizePt: 10.5))
        ctx.drawLine(
            "✕",
            x: Float(closeRect.minX) + (closeSize - xGlyphW) * 0.5,
            y: Float(closeRect.minY) + 5.5,
            role: .medium, sizePt: 10.5,
            color: pal.skyTextMuted, opacity: 0.92, clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: closeRect, action: .dismissSheet))

        if !hostLabel.isEmpty {
            let maxHostW = CGFloat(max(60, Float(closeRect.minX) - (innerX + 154) - 12))
            let truncatedHost = atlas.truncateSingleLine(text: hostLabel, role: .mono, sizePt: 10.2, maxWidthPt: maxHostW)
            let hostPillW = Float(atlas.measureWidth(text: truncatedHost, role: .mono, sizePt: 10.2)) + 14
            let hostPillX = Float(closeRect.minX) - hostPillW - 8
            ctx.addSolidRect(
                x: hostPillX, y: sheetY + 17, w: hostPillW, h: 20, radius: 10,
                fill: quietPillFill, border: pal.hairlineColor, borderWidth: 0.55,
                opacity: 0.95, clipPx: sheetClip
            )
            ctx.drawLine(
                truncatedHost,
                x: hostPillX + 7, y: sheetY + 20.5,
                role: .mono, sizePt: 10.2,
                color: pal.skyTextMuted, opacity: 0.85, clipPx: sheetClip
            )
        }

        ctx.addSolidRect(
            x: sheetX + 14, y: sheetY + headerH, w: sheetW - 28, h: 0.75, radius: 0,
            fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip
        )

        var cy = sheetY + headerH + bodyPadTop

        // 5. Folder selector section
        ctx.drawLine(
            "WORKSPACE FOLDER",
            x: innerX, y: cy,
            role: .semibold, sizePt: 9.6,
            color: pal.skyTextMuted, opacity: 0.76, clipPx: sheetClip
        )
        if sheet.folders.count > 1 {
            let idx = max(0, min(sheet.folders.count - 1, sheet.selectedFolderIndex))
            let counterStr = "\(idx + 1) / \(sheet.folders.count)"
            let counterW = Float(atlas.measureWidth(text: counterStr, role: .mono, sizePt: 9.8))
            ctx.drawLine(
                counterStr,
                x: innerX + innerW - counterW, y: cy,
                role: .mono, sizePt: 9.8,
                color: pal.skyTextMuted, opacity: 0.68, clipPx: sheetClip
            )
        }
        cy += 18

        let stepperBtnW: Float = 28
        let folderBarH: Float = 36
        let folderBarW = sheet.folders.count > 1 ? (innerW - stepperBtnW * 2 - 10) : innerW

        ctx.addSolidRect(
            x: innerX, y: cy, w: folderBarW, h: folderBarH, radius: 10,
            fill: wellFill, border: wellBorder, borderWidth: 0.75,
            opacity: 1.0, clipPx: sheetClip
        )

        let displayPath = formatDisplayPath(sheet.selectedFolder.isEmpty ? "Default workspace" : sheet.selectedFolder)
        let truncPath = atlas.truncateSingleLine(
            text: displayPath,
            role: .mono,
            sizePt: 11.8,
            maxWidthPt: CGFloat(max(60, folderBarW - 24))
        )
        ctx.drawLine(
            truncPath,
            x: innerX + 12, y: cy + 10.5,
            role: .mono, sizePt: 11.8,
            color: pal.skyTextPrimary, opacity: 0.94, clipPx: sheetClip
        )

        if sheet.folders.count > 1 {
            // Clicking the folder well advances to the next folder
            hits.append(ModalSheetHitRegion(
                rectPt: CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(folderBarW), height: CGFloat(folderBarH)),
                action: .cycleNewSessionFolder(1)
            ))

            let prevX = innerX + folderBarW + 6
            let nextX = prevX + stepperBtnW + 4
            let prevRect = CGRect(x: CGFloat(prevX), y: CGFloat(cy), width: CGFloat(stepperBtnW), height: CGFloat(folderBarH))
            let nextRect = CGRect(x: CGFloat(nextX), y: CGFloat(cy), width: CGFloat(stepperBtnW), height: CGFloat(folderBarH))

            for (rect, glyph, delta) in [(prevRect, "‹", -1), (nextRect, "›", 1)] {
                ctx.addSolidRect(
                    x: Float(rect.minX), y: Float(rect.minY),
                    w: Float(rect.width), h: Float(rect.height), radius: 10,
                    fill: quietPillFill, border: pal.glassBorder, borderWidth: 0.65,
                    opacity: 1.0, clipPx: sheetClip
                )
                let gw = Float(atlas.measureWidth(text: glyph, role: .semibold, sizePt: 14))
                ctx.drawLine(
                    glyph,
                    x: Float(rect.minX) + (Float(rect.width) - gw) * 0.5,
                    y: Float(rect.minY) + 8.5,
                    role: .semibold, sizePt: 14,
                    color: pal.skyTextPrimary, opacity: 0.90, clipPx: sheetClip
                )
                hits.append(ModalSheetHitRegion(rectPt: rect, action: .cycleNewSessionFolder(delta)))
            }

            // Quick-pick folder chips row
            let chipY = cy + folderBarH + 8
            let chipH: Float = 22
            var chipX = innerX
            let chipIndices = visibleFolderChipIndices(count: sheet.folders.count, selected: sheet.selectedFolderIndex, maxChips: 4)
            for idx in chipIndices {
                let raw = sheet.folders[idx]
                let chipTitle = atlas.truncateSingleLine(
                    text: folderShortName(raw),
                    role: .medium,
                    sizePt: 10.4,
                    maxWidthPt: 112
                )
                let cw = Float(atlas.measureWidth(text: chipTitle, role: .medium, sizePt: 10.4)) + 16
                if chipX + cw > innerX + innerW + 1 { break }
                let isSelected = (idx == sheet.selectedFolderIndex)
                let chipRect = CGRect(x: CGFloat(chipX), y: CGFloat(chipY), width: CGFloat(cw), height: CGFloat(chipH))
                ctx.addSolidRect(
                    x: chipX, y: chipY, w: cw, h: chipH, radius: 11,
                    fill: isSelected ? selectedPillFill : quietPillFill,
                    border: isSelected ? selectedPillBorder : pal.hairlineColor,
                    borderWidth: isSelected ? 0.85 : 0.55,
                    opacity: 1.0, clipPx: sheetClip
                )
                ctx.drawLine(
                    chipTitle,
                    x: chipX + 8, y: chipY + 4.5,
                    role: isSelected ? .semibold : .medium, sizePt: 10.4,
                    color: isSelected ? pal.skyTextPrimary : pal.skyTextMuted,
                    opacity: isSelected ? 0.98 : 0.86, clipPx: sheetClip
                )
                hits.append(ModalSheetHitRegion(rectPt: chipRect, action: .selectNewSessionFolder(idx)))
                chipX += cw + 6
            }
        }

        cy = sheetY + headerH + bodyPadTop + folderBlockH + sectionGap

        // 6. Backend segmented pills
        ctx.drawLine(
            "BACKEND",
            x: innerX, y: cy,
            role: .semibold, sizePt: 9.6,
            color: pal.skyTextMuted, opacity: 0.76, clipPx: sheetClip
        )
        cy += 18

        let backendCount = max(1, sheet.backends.count)
        let segGap: Float = 8
        let backendPillW = (innerW - segGap * Float(backendCount - 1)) / Float(backendCount)
        let pillH: Float = 32

        for (idx, backend) in sheet.backends.enumerated() {
            let px = innerX + Float(idx) * (backendPillW + segGap)
            let isSelected = (idx == sheet.selectedBackendIndex)
            let rect = CGRect(x: CGFloat(px), y: CGFloat(cy), width: CGFloat(backendPillW), height: CGFloat(pillH))

            ctx.addSolidRect(
                x: px, y: cy, w: backendPillW, h: pillH, radius: 10,
                fill: isSelected ? selectedPillFill : quietPillFill,
                border: isSelected ? selectedPillBorder : pal.glassBorder,
                borderWidth: isSelected ? 1.0 : 0.65,
                opacity: 1.0, clipPx: sheetClip
            )
            let role: FontRole = isSelected ? .semibold : .medium
            let label = atlas.truncateSingleLine(text: backend.label, role: role, sizePt: 12.2, maxWidthPt: CGFloat(max(24, backendPillW - 14)))
            let lw = Float(atlas.measureWidth(text: label, role: role, sizePt: 12.2))
            ctx.drawLine(
                label,
                x: px + (backendPillW - lw) * 0.5, y: cy + 8.5,
                role: role, sizePt: 12.2,
                color: isSelected ? pal.skyTextPrimary : pal.skyTextMuted,
                opacity: isSelected ? 1.0 : 0.90, clipPx: sheetClip
            )
            hits.append(ModalSheetHitRegion(rectPt: rect, action: .selectNewSessionBackend(idx)))
        }

        cy += pillH + 6 + sectionGap

        // 7. Approval mode segmented pills
        ctx.drawLine(
            "APPROVAL MODE",
            x: innerX, y: cy,
            role: .semibold, sizePt: 9.6,
            color: pal.skyTextMuted, opacity: 0.76, clipPx: sheetClip
        )
        cy += 18

        let modeCount = max(1, sheet.modes.count)
        let modePillW = (innerW - segGap * Float(modeCount - 1)) / Float(modeCount)

        for (idx, mode) in sheet.modes.enumerated() {
            let px = innerX + Float(idx) * (modePillW + segGap)
            let isSelected = (idx == sheet.selectedModeIndex)
            let rect = CGRect(x: CGFloat(px), y: CGFloat(cy), width: CGFloat(modePillW), height: CGFloat(pillH))

            ctx.addSolidRect(
                x: px, y: cy, w: modePillW, h: pillH, radius: 10,
                fill: isSelected ? selectedPillFill : quietPillFill,
                border: isSelected ? selectedPillBorder : pal.glassBorder,
                borderWidth: isSelected ? 1.0 : 0.65,
                opacity: 1.0, clipPx: sheetClip
            )
            let role: FontRole = isSelected ? .semibold : .medium
            let label = atlas.truncateSingleLine(text: mode.label, role: role, sizePt: 11.6, maxWidthPt: CGFloat(max(20, modePillW - 10)))
            let lw = Float(atlas.measureWidth(text: label, role: role, sizePt: 11.6))
            ctx.drawLine(
                label,
                x: px + (modePillW - lw) * 0.5, y: cy + 9,
                role: role, sizePt: 11.6,
                color: isSelected ? pal.skyTextPrimary : pal.skyTextMuted,
                opacity: isSelected ? 1.0 : 0.88, clipPx: sheetClip
            )
            hits.append(ModalSheetHitRegion(rectPt: rect, action: .selectNewSessionMode(idx)))
        }

        cy += pillH + 6 + sectionGap

        // 8. Initial Prompt text well
        ctx.drawLine(
            "INITIAL PROMPT",
            x: innerX, y: cy,
            role: .semibold, sizePt: 9.6,
            color: pal.skyTextMuted, opacity: 0.76, clipPx: sheetClip
        )
        cy += 18

        let promptRect = CGRect(x: CGFloat(innerX), y: CGFloat(cy), width: CGFloat(innerW), height: CGFloat(promptWellH))
        let promptClip = SIMD4<Float>(innerX * scale, cy * scale, innerW * scale, promptWellH * scale)
        let focusBorder = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.52)

        ctx.addSolidRect(
            x: innerX, y: cy, w: innerW, h: promptWellH, radius: 12,
            fill: wellFill, border: focusBorder, borderWidth: 1.0,
            opacity: 1.0, clipPx: sheetClip
        )

        let caretAlpha: Float = sin(elapsedTime * 5.4) > -0.22 ? 0.94 : 0.18
        let textX = innerX + 13
        let textY = cy + 12
        let textMaxW = CGFloat(max(60, innerW - 28))

        if sheet.promptText.isEmpty {
            ctx.drawLine(
                "What should the agent work on?",
                x: textX + 3, y: textY,
                role: .regular, sizePt: 13.5,
                color: pal.skyTextMuted, opacity: 0.62, clipPx: promptClip
            )
            if !sheet.isSubmitting {
                ctx.addSolidRect(
                    x: textX, y: textY + 0.5, w: 1.5, h: 16, radius: 0.75,
                    fill: pal.accentBlue, opacity: caretAlpha, clipPx: promptClip
                )
            }
        } else {
            let allLines = atlas.wrapLines(
                text: sheet.promptText,
                role: .regular,
                sizePt: 13.5,
                maxWidthPt: textMaxW,
                maxLines: 12
            )
            let visibleLines = Array(allLines.suffix(3))
            let lineH: Float = 18
            for (li, line) in visibleLines.enumerated() {
                ctx.drawLine(
                    line,
                    x: textX, y: textY + Float(li) * lineH,
                    role: .regular, sizePt: 13.5,
                    color: pal.skyTextPrimary, opacity: 0.98, clipPx: promptClip
                )
            }
            if !sheet.isSubmitting {
                let lastLine = visibleLines.last ?? ""
                let lastLineW = Float(atlas.measureWidth(text: lastLine, role: .regular, sizePt: 13.5))
                let caretX = min(innerX + innerW - 12, textX + lastLineW + 1.5)
                let caretY = textY + Float(max(0, visibleLines.count - 1)) * lineH + 0.5
                ctx.addSolidRect(
                    x: caretX, y: caretY, w: 1.5, h: 16, radius: 0.75,
                    fill: pal.accentBlue, opacity: caretAlpha, clipPx: promptClip
                )
            }
        }
        hits.append(ModalSheetHitRegion(rectPt: promptRect, action: .focusNewSessionPrompt))

        cy += promptWellH + 8

        // 9. Optional inline validation / submission error
        if let err = sheet.errorMessage, !err.isEmpty {
            let truncErr = atlas.truncateSingleLine(text: err, role: .medium, sizePt: 11.2, maxWidthPt: CGFloat(innerW))
            ctx.drawLine(
                truncErr,
                x: innerX + 2, y: cy + 2,
                role: .medium, sizePt: 11.2,
                color: pal.badRose, opacity: 0.96, clipPx: sheetClip
            )
            cy += errorBlockH
        }

        // 10. Footer divider + keyboard hints + Cancel / Start Session CTAs
        let footerY = sheetY + sheetH - footerH
        ctx.addSolidRect(
            x: sheetX + 14, y: footerY, w: sheetW - 28, h: 0.75, radius: 0,
            fill: pal.hairlineColor, opacity: 0.92, clipPx: sheetClip
        )

        let ctaLabel = sheet.isSubmitting ? "Starting…" : "Start Session"
        let ctaW = max(108, Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12)) + 28)
        let cancelW: Float = 72
        let btnH: Float = 30
        let btnY = footerY + (footerH - btnH) * 0.5

        let ctaX = sheetX + sheetW - padX - ctaW
        let cancelX = ctaX - cancelW - 8

        let hintMaxW = CGFloat(max(40, cancelX - innerX - 10))
        let hintText = atlas.truncateSingleLine(text: "Tab Cycle   ↵ Start   ⎋ Cancel", role: .medium, sizePt: 10.2, maxWidthPt: hintMaxW)
        ctx.drawLine(
            hintText,
            x: innerX, y: footerY + 20.5,
            role: .medium, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.72, clipPx: sheetClip
        )

        // Cancel pill
        let cancelRect = CGRect(x: CGFloat(cancelX), y: CGFloat(btnY), width: CGFloat(cancelW), height: CGFloat(btnH))
        ctx.addSolidRect(
            x: cancelX, y: btnY, w: cancelW, h: btnH, radius: 15,
            fill: quietPillFill, border: pal.glassBorder, borderWidth: 0.75,
            opacity: 1.0, clipPx: sheetClip
        )
        let cancelLW = Float(atlas.measureWidth(text: "Cancel", role: .medium, sizePt: 11.8))
        ctx.drawLine(
            "Cancel",
            x: cancelX + (cancelW - cancelLW) * 0.5, y: btnY + 7.5,
            role: .medium, sizePt: 11.8,
            color: pal.skyTextPrimary, opacity: 0.90, clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: cancelRect, action: .dismissSheet))

        // Primary Accent CTA pill
        let ctaRect = CGRect(x: CGFloat(ctaX), y: CGFloat(btnY), width: CGFloat(ctaW), height: CGFloat(btnH))
        let ctaReady = sheet.canSubmit
        let ctaFill = SIMD4<Float>(0.22, 0.54, 0.96, ctaReady ? 0.92 : 0.42)
        let ctaBorder = SIMD4<Float>(0.62, 0.84, 1.0, ctaReady ? 0.65 : 0.28)
        let ctaTextCol = SIMD4<Float>(1, 1, 1, ctaReady ? 0.98 : 0.72)

        ctx.addSolidRect(
            x: ctaX, y: btnY, w: ctaW, h: btnH, radius: 15,
            fill: ctaFill, border: ctaBorder, borderWidth: 0.9,
            opacity: 1.0, clipPx: sheetClip
        )
        let ctaLW = Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12))
        ctx.drawLine(
            ctaLabel,
            x: ctaX + (ctaW - ctaLW) * 0.5, y: btnY + 7.5,
            role: .semibold, sizePt: 12,
            color: ctaTextCol, opacity: 1.0, clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: ctaRect, action: .submitNewSession))

        return (hitRegions: hits, promptFieldRectPt: promptRect)
    }

    /// Renders the centered Floating Liquid Glass "Pair Host" 6-digit code sheet and returns its hit regions
    /// plus the bounding rect of the 6 separated Liquid Glass digit cells in points.
    public static func renderPairHostSheet(
        ctx: RenderContext,
        sheet: PairHostSheetState,
        hostURLString: String,
        elapsedTime: Double,
        windowW: Float,
        windowH: Float
    ) -> (hitRegions: [ModalSheetHitRegion], promptFieldRectPt: CGRect?) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        ctx.activeLayer = .skyTop

        var hits: [ModalSheetHitRegion] = []
        hits.reserveCapacity(12)

        // 1. Full-window serene dimming scrim
        let scrimCol = mixColor(
            SIMD4<Float>(0.008, 0.012, 0.026, 0.44),
            SIMD4<Float>(0.05, 0.09, 0.16, 0.20),
            pal.light
        )
        ctx.addSolidRect(x: 0, y: 0, w: windowW, h: windowH, radius: 0, fill: scrimCol, opacity: 1.0)
        hits.append(ModalSheetHitRegion(
            rectPt: CGRect(x: 0, y: 0, width: CGFloat(windowW), height: CGFloat(windowH)),
            action: .dismissSheet
        ))

        // 2. Sheet geometry
        let hasStatus = !(sheet.statusMessage ?? "").isEmpty
        let sheetW: Float = min(444, max(340, windowW - 72))
        let headerH: Float = 54
        let footerH: Float = 54
        let bodyH: Float = hasStatus ? 186 : 162
        let sheetH: Float = headerH + bodyH + footerH
        let sheetX: Float = (windowW - sheetW) * 0.5
        let sheetY: Float = max(48, min(windowH - sheetH - 28, (windowH - sheetH) * 0.44))
        let sheetClip = SIMD4<Float>(sheetX * scale, sheetY * scale, sheetW * scale, sheetH * scale)
        let sheetBounds = CGRect(x: CGFloat(sheetX), y: CGFloat(sheetY), width: CGFloat(sheetW), height: CGFloat(sheetH))

        hits.append(ModalSheetHitRegion(rectPt: sheetBounds, action: .focusPairCode))

        // 3. Soft elevation shadow + 4-pass Dual-Kawase Liquid Glass card + top specular highlight
        ctx.addShadowRect(x: sheetX, y: sheetY + 14, w: sheetW, h: sheetH, radius: 20, spread: 36, opacity: 0.46)
        ctx.addSkyGlassRect(
            x: sheetX, y: sheetY, w: sheetW, h: sheetH, radius: 20,
            fill: pal.glassFill, border: pal.glassBorder, borderWidth: 1.0,
            opacity: 1.0, glassStrength: 1.0
        )
        let specularSheen = mixColor(SIMD4<Float>(1, 1, 1, 0.14), SIMD4<Float>(1, 1, 1, 0.55), pal.light)
        ctx.addSolidRect(
            x: sheetX + 20, y: sheetY + 1, w: sheetW - 40, h: 0.75, radius: 0,
            fill: specularSheen, opacity: 1.0, clipPx: sheetClip
        )

        let padX: Float = 22
        let innerX = sheetX + padX
        let innerW = sheetW - padX * 2
        let quietPillFill = mixColor(SIMD4<Float>(1, 1, 1, 0.075), SIMD4<Float>(0.08, 0.12, 0.22, 0.075), pal.light)

        // 4. Header: ⌘P badge + Title + Close button
        ctx.addSolidRect(
            x: innerX, y: sheetY + 17, w: 32, h: 20, radius: 6,
            fill: quietPillFill, border: pal.glassBorder, borderWidth: 0.6,
            opacity: 1.0, clipPx: sheetClip
        )
        ctx.drawLine(
            "⌘P",
            x: innerX + 6.5, y: sheetY + 20.5,
            role: .monoMedium, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.94, clipPx: sheetClip
        )
        ctx.drawLine(
            "Pair with Host",
            x: innerX + 41, y: sheetY + 17,
            role: .semibold, sizePt: 15,
            color: pal.skyTextPrimary, opacity: 1.0, clipPx: sheetClip
        )

        let closeSize: Float = 24
        let closeRect = CGRect(
            x: CGFloat(sheetX + sheetW - padX - closeSize),
            y: CGFloat(sheetY + 15),
            width: CGFloat(closeSize),
            height: CGFloat(closeSize)
        )
        ctx.addSolidRect(
            x: Float(closeRect.minX), y: Float(closeRect.minY),
            w: closeSize, h: closeSize, radius: 12,
            fill: quietPillFill, border: pal.glassBorder, borderWidth: 0.65,
            opacity: 1.0, clipPx: sheetClip
        )
        let xGlyphW = Float(atlas.measureWidth(text: "✕", role: .medium, sizePt: 10.5))
        ctx.drawLine(
            "✕",
            x: Float(closeRect.minX) + (closeSize - xGlyphW) * 0.5,
            y: Float(closeRect.minY) + 5.5,
            role: .medium, sizePt: 10.5,
            color: pal.skyTextMuted, opacity: 0.92, clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: closeRect, action: .dismissSheet))

        ctx.addSolidRect(
            x: sheetX + 14, y: sheetY + headerH, w: sheetW - 28, h: 0.75, radius: 0,
            fill: pal.hairlineColor, opacity: 1.0, clipPx: sheetClip
        )

        // 5. Calm instruction + host URL pill
        let bodyTop = sheetY + headerH + 18
        let subtitle = "Enter the 6-digit pairing code shown on your host"
        let subTrunc = atlas.truncateSingleLine(text: subtitle, role: .regular, sizePt: 12.4, maxWidthPt: CGFloat(innerW))
        let subW = Float(atlas.measureWidth(text: subTrunc, role: .regular, sizePt: 12.4))
        ctx.drawLine(
            subTrunc,
            x: sheetX + (sheetW - subW) * 0.5, y: bodyTop,
            role: .regular, sizePt: 12.4,
            color: pal.skyTextMuted, opacity: 0.88, clipPx: sheetClip
        )

        let hostDisplay = hostURLString.isEmpty ? "http://127.0.0.1:4317" : hostURLString
        let truncHost = atlas.truncateSingleLine(text: hostDisplay, role: .mono, sizePt: 10.8, maxWidthPt: CGFloat(innerW - 24))
        let hostW = Float(atlas.measureWidth(text: truncHost, role: .mono, sizePt: 10.8)) + 18
        let hostX = sheetX + (sheetW - hostW) * 0.5
        let hostY = bodyTop + 22
        ctx.addSolidRect(
            x: hostX, y: hostY, w: hostW, h: 21, radius: 10.5,
            fill: quietPillFill, border: pal.hairlineColor, borderWidth: 0.55,
            opacity: 1.0, clipPx: sheetClip
        )
        ctx.drawLine(
            truncHost,
            x: hostX + 9, y: hostY + 3.5,
            role: .mono, sizePt: 10.8,
            color: pal.skyTextPrimary, opacity: 0.86, clipPx: sheetClip
        )

        // 6. Six separated Liquid Glass digit cells (`0 0 0  ·  0 0 0`)
        let cellCount = PairHostSheetState.maxCodeLength
        let cellGap: Float = 8
        let midGroupGap: Float = 12
        let maxTotalW = innerW - 12
        let cellW = min(48, floor((maxTotalW - cellGap * 4 - midGroupGap) / Float(cellCount)))
        let cellH: Float = 58
        let totalCellsW = cellW * Float(cellCount) + cellGap * 4 + midGroupGap
        let cellsStartX = sheetX + (sheetW - totalCellsW) * 0.5
        let cellsY = hostY + 38

        let digits = Array(sheet.codeDigits.prefix(cellCount))
        let activeCellIndex = min(digits.count, cellCount - 1)
        let caretAlpha: Float = sin(elapsedTime * 5.4) > -0.22 ? 0.92 : 0.20

        let emptyCellFill = mixColor(SIMD4<Float>(0.015, 0.022, 0.042, 0.44), SIMD4<Float>(1, 1, 1, 0.54), pal.light)
        let filledCellFill = mixColor(SIMD4<Float>(1, 1, 1, 0.11), SIMD4<Float>(1, 1, 1, 0.86), pal.light)
        let activeCellFill = mixColor(
            SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.14),
            SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.09),
            pal.light
        )
        let emptyCellBorder = mixColor(SIMD4<Float>(1, 1, 1, 0.16), SIMD4<Float>(0.08, 0.12, 0.22, 0.16), pal.light)
        let filledCellBorder = mixColor(SIMD4<Float>(1, 1, 1, 0.30), SIMD4<Float>(0.08, 0.12, 0.22, 0.26), pal.light)
        let activeCellBorder = SIMD4<Float>(pal.accentBlue.x, pal.accentBlue.y, pal.accentBlue.z, 0.78)
        let errorCellBorder = SIMD4<Float>(pal.badRose.x, pal.badRose.y, pal.badRose.z, 0.70)

        var curX = cellsStartX
        for i in 0..<cellCount {
            if i == 3 {
                // Quiet separator dot between the first 3 and last 3 digits
                let dotX = curX + (midGroupGap - cellGap) * 0.5 - 2
                ctx.addSolidRect(
                    x: dotX, y: cellsY + cellH * 0.5 - 2, w: 4, h: 4, radius: 2,
                    fill: pal.skyTextMuted, opacity: 0.34, clipPx: sheetClip
                )
                curX += midGroupGap - cellGap
            }

            let isFilled = i < digits.count
            let isActive = (!sheet.isSubmitting && i == digits.count && digits.count < cellCount)
                || (!sheet.isSubmitting && digits.count == cellCount && i == activeCellIndex && sheet.isError)

            let cellFill: SIMD4<Float> = isFilled ? filledCellFill : (isActive ? activeCellFill : emptyCellFill)
            let cellBorder: SIMD4<Float> = sheet.isError
                ? errorCellBorder
                : (isActive ? activeCellBorder : (isFilled ? filledCellBorder : emptyCellBorder))
            let borderW: Float = (isActive || sheet.isError) ? 1.2 : 0.75

            ctx.addSolidRect(
                x: curX, y: cellsY, w: cellW, h: cellH, radius: 13,
                fill: cellFill, border: cellBorder, borderWidth: borderW,
                opacity: 1.0, clipPx: sheetClip
            )
            // Subtle top glass specular glint inside each digit cell
            ctx.addSolidRect(
                x: curX + 8, y: cellsY + 1, w: max(8, cellW - 16), h: 0.65, radius: 0,
                fill: specularSheen, opacity: isFilled ? 0.90 : 0.45, clipPx: sheetClip
            )

            if isFilled {
                let ch = String(digits[i])
                let dw = Float(atlas.measureWidth(text: ch, role: .monoMedium, sizePt: 23))
                ctx.drawLine(
                    ch,
                    x: curX + (cellW - dw) * 0.5,
                    y: cellsY + 15.5,
                    role: .monoMedium, sizePt: 23,
                    color: pal.skyTextPrimary, opacity: 1.0, clipPx: sheetClip
                )
            } else if isActive {
                ctx.addSolidRect(
                    x: curX + (cellW - 1.8) * 0.5,
                    y: cellsY + 18,
                    w: 1.8, h: 22, radius: 0.9,
                    fill: pal.accentBlue, opacity: caretAlpha, clipPx: sheetClip
                )
            } else {
                // Ultra-quiet empty slot indicator
                ctx.addSolidRect(
                    x: curX + (cellW - 10) * 0.5,
                    y: cellsY + cellH - 14,
                    w: 10, h: 1.5, radius: 0.75,
                    fill: pal.skyTextMuted, opacity: 0.24, clipPx: sheetClip
                )
            }

            curX += cellW + cellGap
        }

        let codeCellsRect = CGRect(
            x: CGFloat(cellsStartX),
            y: CGFloat(cellsY),
            width: CGFloat(totalCellsW),
            height: CGFloat(cellH)
        )
        hits.append(ModalSheetHitRegion(rectPt: codeCellsRect, action: .focusPairCode))

        // 7. Optional status / error line
        if let msg = sheet.statusMessage, !msg.isEmpty {
            let truncMsg = atlas.truncateSingleLine(text: msg, role: .medium, sizePt: 11.4, maxWidthPt: CGFloat(innerW))
            let msgW = Float(atlas.measureWidth(text: truncMsg, role: .medium, sizePt: 11.4))
            let msgColor: SIMD4<Float> = sheet.isError ? pal.badRose : pal.goodGreen
            ctx.drawLine(
                truncMsg,
                x: sheetX + (sheetW - msgW) * 0.5,
                y: cellsY + cellH + 14,
                role: .medium, sizePt: 11.4,
                color: msgColor, opacity: 0.96, clipPx: sheetClip
            )
        }

        // 8. Footer divider + hints + Cancel / Pair CTAs
        let footerY = sheetY + sheetH - footerH
        ctx.addSolidRect(
            x: sheetX + 14, y: footerY, w: sheetW - 28, h: 0.75, radius: 0,
            fill: pal.hairlineColor, opacity: 0.92, clipPx: sheetClip
        )

        let ctaLabel = sheet.isSubmitting ? "Pairing…" : "Pair"
        let ctaW = max(78, Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12)) + 30)
        let cancelW: Float = 72
        let btnH: Float = 30
        let btnY = footerY + (footerH - btnH) * 0.5

        let ctaX = sheetX + sheetW - padX - ctaW
        let cancelX = ctaX - cancelW - 8

        let hintMaxW = CGFloat(max(40, cancelX - innerX - 10))
        let hintStr = atlas.truncateSingleLine(text: "0–9 Enter   ⌫ Delete   ⎋ Cancel", role: .medium, sizePt: 10.2, maxWidthPt: hintMaxW)
        ctx.drawLine(
            hintStr,
            x: innerX, y: footerY + 20.5,
            role: .medium, sizePt: 10.2,
            color: pal.skyTextMuted, opacity: 0.72, clipPx: sheetClip
        )

        let cancelRect = CGRect(x: CGFloat(cancelX), y: CGFloat(btnY), width: CGFloat(cancelW), height: CGFloat(btnH))
        ctx.addSolidRect(
            x: cancelX, y: btnY, w: cancelW, h: btnH, radius: 15,
            fill: quietPillFill, border: pal.glassBorder, borderWidth: 0.75,
            opacity: 1.0, clipPx: sheetClip
        )
        let cancelLW = Float(atlas.measureWidth(text: "Cancel", role: .medium, sizePt: 11.8))
        ctx.drawLine(
            "Cancel",
            x: cancelX + (cancelW - cancelLW) * 0.5, y: btnY + 7.5,
            role: .medium, sizePt: 11.8,
            color: pal.skyTextPrimary, opacity: 0.90, clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: cancelRect, action: .dismissSheet))

        let ctaRect = CGRect(x: CGFloat(ctaX), y: CGFloat(btnY), width: CGFloat(ctaW), height: CGFloat(btnH))
        let ctaReady = sheet.canSubmit
        let ctaFill = SIMD4<Float>(0.22, 0.54, 0.96, ctaReady ? 0.92 : 0.42)
        let ctaBorder = SIMD4<Float>(0.62, 0.84, 1.0, ctaReady ? 0.65 : 0.28)
        let ctaTextCol = SIMD4<Float>(1, 1, 1, ctaReady ? 0.98 : 0.72)

        ctx.addSolidRect(
            x: ctaX, y: btnY, w: ctaW, h: btnH, radius: 15,
            fill: ctaFill, border: ctaBorder, borderWidth: 0.9,
            opacity: 1.0, clipPx: sheetClip
        )
        let ctaLW = Float(atlas.measureWidth(text: ctaLabel, role: .semibold, sizePt: 12))
        ctx.drawLine(
            ctaLabel,
            x: ctaX + (ctaW - ctaLW) * 0.5, y: btnY + 7.5,
            role: .semibold, sizePt: 12,
            color: ctaTextCol, opacity: 1.0, clipPx: sheetClip
        )
        hits.append(ModalSheetHitRegion(rectPt: ctaRect, action: .submitPairCode))

        return (hitRegions: hits, promptFieldRectPt: codeCellsRect)
    }

    // MARK: - Path Formatting Helpers

    private static func formatDisplayPath(_ rawPath: String) -> String {
        let home = NSHomeDirectory()
        if !home.isEmpty && rawPath == home {
            return "~"
        }
        if !home.isEmpty && rawPath.hasPrefix(home + "/") {
            return "~" + rawPath.dropFirst(home.count)
        }
        return rawPath
    }

    private static func folderShortName(_ rawPath: String) -> String {
        let home = NSHomeDirectory()
        if !home.isEmpty && rawPath == home {
            return "~"
        }
        let url = URL(fileURLWithPath: rawPath)
        let last = url.lastPathComponent
        return last.isEmpty ? rawPath : last
    }

    private static func visibleFolderChipIndices(count: Int, selected: Int, maxChips: Int) -> [Int] {
        guard count > 0, maxChips > 0 else { return [] }
        if count <= maxChips {
            return Array(0..<count)
        }
        let clamped = max(0, min(count - 1, selected))
        let start = max(0, min(count - maxChips, clamped - 1))
        return Array(start..<(start + maxChips))
    }
}
