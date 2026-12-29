import Foundation
import CoreGraphics
import simd

// MARK: - Settings Categories

/// Two-tier navigation categories for Superspace's open-canvas Settings surface.
public enum SettingsCategory: String, CaseIterable, Equatable, Sendable {
    case general
    case appearance
    case companion
    case voice
    case host
    case advanced

    public var label: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .companion: return "Companion"
        case .voice: return "Voice"
        case .host: return "Safety & Host"
        case .advanced: return "Advanced"
        }
    }
}

// MARK: - Decoupled Settings Surface Actions (Zero AppKit)

/// Interactive actions emitted by the open-canvas Settings companion surface.
public enum SettingsSurfaceAction: Equatable, Sendable {
    case selectSettingsCategory(SettingsCategory)
    case focusSettingsSearch
    case clearSettingsSearch
    case setLightMode(Bool)
    case setPaletteContrast(PaletteContrast)
    case selectCompanionPreset(LivingOrbPreset)
    case setCompanionEyeColor(LivingOrbEyeColor)
    case setCompanionVesselFinish(LivingOrbVesselFinish)
    case setCompanionExpressivity(LivingOrbExpressivity)
    case setCompanionIdleStyle(LivingOrbIdleStyle)
    case setPresentationMode(WindowPresentationMode)
    case toggleSpaceSummon
    case toggleAmbientAutoTuck
    case setAmbientOrbMode(AmbientOrbMode)
    case toggleFiveFingerSpaceGesture
    case setBackdropStyle(BackdropStyle)
    case setBackdropEnvironment(BackdropEnvironment)
    case customizeBackdropWithAgent
    case resetBackdropDefaults
    case setPermissionMode(String)
    case setVoiceHoldToTalk(Bool)
    case setVoiceWakePhrase(String?)
    case setVoiceAutoSend(Bool)
    case setVoiceReplyMode(VoiceReplyMode)
    case setVoiceReplyPersona(VoiceReplyPersona)
    case auditionVoicePersona(VoiceReplyPersona)
    case openPairing
    case openDesktopPermissions
    case setAllowDesktopMode(Bool)
    case setMLXPointerEnabled(Bool)
    case toggleSlot(CompanionSlotKind)
    case toggleFullscreen
    case toggleVoice
    case toggleHud
    case loadStressTest
    case shutdownOSR
    case closeSettingsSlot
    case checkForUpdates
    case downloadAvailableUpdate
    case installReadyUpdate
    case openUpdateReleaseNotes
    case toggleAutoCheckUpdates
    case toggleParkPreferences
    case selectSettingsNewProfileBackend(String)
    case focusSettingsNewProfileName
    case submitSettingsNewProfile
    case openSettingsProfileLogin(name: String, backend: String)
    case refreshProfilesAndQuota
}

/// Hit-testable interactive region emitted by `SettingsSurfaceView.render(...)`.
public struct SettingsSurfaceHitRegion: Equatable, Sendable {
    public let rectPt: CGRect
    public let action: SettingsSurfaceAction
    public let semantics: ControlSemantics
    public let accessibilityLabel: String?

    public init(
        rectPt: CGRect,
        action: SettingsSurfaceAction,
        semantics: ControlSemantics = .button,
        accessibilityLabel: String? = nil
    ) {
        self.rectPt = rectPt
        self.action = action
        self.semantics = semantics
        self.accessibilityLabel = accessibilityLabel
    }
}

// MARK: - Descriptor-Driven Row Model

public enum SettingsRowID: String, Equatable, Sendable {
    case presentationMode
    case ambientAutoTuck
    case fiveFingerExpose
    case activeSessionMode
    case softwareUpdate
    case autoCheckUpdates
    case theme
    case contrast
    case backdropAtmosphere
    case backdropPalette
    case backdropCustomActions
    case companionEyeColor
    case companionExpressivity
    case companionIdleStyle
    case voiceHoldToTalk
    case voiceWakePhrase
    case voiceAutoSend
    case voiceSpokenReplies
    case voicePersona
    case hostConnection
    case hostProfiles
    case hostQuotaUsage
    case hostDesktopPermissions
    case hostAllowDesktopMode
    case hostMLXPointer
    case hostPrivacy
    case advancedHud
    case advancedOSR
    case advancedStressTest
    case debugParkPreferences
}

public struct SettingsRowDescriptor: Equatable, Sendable {
    public let id: SettingsRowID
    public let category: SettingsCategory
    public let group: String
    public let title: String
    public let subtitle: String
    public let keywords: [String]

    public init(
        id: SettingsRowID,
        category: SettingsCategory,
        group: String,
        title: String,
        subtitle: String,
        keywords: [String]
    ) {
        self.id = id
        self.category = category
        self.group = group
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
    }
}

// MARK: - Open-Canvas 2-Tier Searchable Settings Surface

/// Stateless Apple/Linear-grade open-canvas Settings companion surface.
/// Floats directly on the living backdrop with a `ContentBlurLayer` optical halo hugging
/// only the drawn Settings content — borderless left category rail (`aw >= 520`) with
/// automatic horizontal category chip fallback (`aw < 520`), instant `⌘F` cross-category
/// search, grouped flat tonal cards, toggle switches, and pointer hover feedback.
public enum SettingsSurfaceView {
    private static let primaryPermissionModes: [(label: String, id: String)] = [
        ("Super", "super"),
        ("Auto", "auto"),
        ("Ask", "default"),
        ("Plan", "plan")
    ]

    public static let allDescriptors: [SettingsRowDescriptor] = [
        // General
        SettingsRowDescriptor(
            id: .presentationMode,
            category: .general,
            group: "Space & window",
            title: "Presentation mode",
            subtitle: "Switch between desktop window and summonable OS Space",
            keywords: ["window", "os space", "overlay", "skylight", "presence", "summon"]
        ),
        SettingsRowDescriptor(
            id: .ambientAutoTuck,
            category: .general,
            group: "Space & window",
            title: "Floating desktop orb",
            subtitle: "Pure orb, hover-to-expand mini bar, or always-visible bar",
            keywords: ["orb only", "ambient", "orb", "tuck", "floating", "pill", "bar", "collapse", "position"]
        ),
        SettingsRowDescriptor(
            id: .fiveFingerExpose,
            category: .general,
            group: "Space & window",
            title: "5-finger Exposé",
            subtitle: "Pinch with five fingers to swap OS Space from any app",
            keywords: ["gesture", "trackpad", "pinch", "expose", "five", "space"]
        ),
        SettingsRowDescriptor(
            id: .activeSessionMode,
            category: .general,
            group: "Session",
            title: "Session mode",
            subtitle: "Applies to this session and all new sessions",
            keywords: ["permission", "approval", "super", "auto", "ask", "plan", "mode", "safety", "default"]
        ),
        SettingsRowDescriptor(
            id: .softwareUpdate,
            category: .general,
            group: "Software update",
            title: "Software update",
            subtitle: "Signed macOS releases verified with Ed25519 and Developer ID",
            keywords: ["update", "updates", "upgrade", "version", "release", "restart", "download", "build"]
        ),
        SettingsRowDescriptor(
            id: .autoCheckUpdates,
            category: .general,
            group: "Software update",
            title: "Check for updates automatically",
            subtitle: "Stages verified updates quietly; restarting always requires your click",
            keywords: ["update", "updates", "automatic", "auto", "check", "background", "release"]
        ),

        // Appearance
        SettingsRowDescriptor(
            id: .theme,
            category: .appearance,
            group: "Surface",
            title: "Theme",
            subtitle: "Switches between Dark Obsidian and Light Opal surfaces",
            keywords: ["dark", "light", "obsidian", "opal", "daylight", "appearance"]
        ),
        SettingsRowDescriptor(
            id: .contrast,
            category: .appearance,
            group: "Surface",
            title: "Contrast",
            subtitle: "Scale surface separation, hairlines, and secondary ink across Dark Obsidian and Light Opal.",
            keywords: ["contrast", "crisp", "high", "standard", "oklch", "lch", "legibility", "hairlines", "ink", "surface", "accessibility"]
        ),
        SettingsRowDescriptor(
            id: .backdropAtmosphere,
            category: .appearance,
            group: "Backdrop",
            title: "Backdrop atmosphere",
            subtitle: "Void rests at 0Hz; living shaders breathe softly",
            keywords: ["void", "fold", "obsidian", "caustic", "caustics", "veil", "horizon", "opal", "porcelain", "aurora", "shader", "background", "backdrop", "motion"]
        ),
        SettingsRowDescriptor(
            id: .backdropPalette,
            category: .appearance,
            group: "Backdrop",
            title: "Backdrop palette",
            subtitle: "Curated monochrome and dusk palettes with full light parity",
            keywords: ["obsidian", "twilight", "midnight", "dawn", "color", "palette", "environment"]
        ),
        SettingsRowDescriptor(
            id: .backdropCustomActions,
            category: .appearance,
            group: "Backdrop",
            title: "Custom backdrop",
            subtitle: "Let an agent edit your live Backdrop artifact or restore defaults",
            keywords: ["agent", "customize", "reset", "artifact", "backdrop", "defaults"]
        ),

        // Companion
        SettingsRowDescriptor(
            id: .companionEyeColor,
            category: .companion,
            group: "Companion Orb",
            title: "Eye color",
            subtitle: "Studio cabochon eye tint; never alters semantic amber alerts",
            keywords: ["ari", "eyes", "glacier", "emerald", "violet", "rose", "amber", "cobalt", "frost", "orb"]
        ),
        SettingsRowDescriptor(
            id: .companionExpressivity,
            category: .companion,
            group: "Companion Orb",
            title: "Expressivity",
            subtitle: "Quiet suppresses unsolicited emotes and hover micro-pokes",
            keywords: ["ari", "quiet", "balanced", "playful", "emotes", "reactions", "poke", "personality"]
        ),
        SettingsRowDescriptor(
            id: .companionIdleStyle,
            category: .companion,
            group: "Companion Orb",
            title: "Idle style",
            subtitle: "Resting optical projection shown while agents are calm",
            keywords: ["ari", "eyes", "horizon", "eclipse", "idle", "resting", "calm", "orb"]
        ),

        // Voice
        SettingsRowDescriptor(
            id: .voiceHoldToTalk,
            category: .voice,
            group: "Input",
            title: "Hold to talk",
            subtitle: "Hold Right ⌥ to speak from any app",
            keywords: ["option", "microphone", "dictation", "push", "ptt", "voice", "speak"]
        ),
        SettingsRowDescriptor(
            id: .voiceWakePhrase,
            category: .voice,
            group: "Input",
            title: "Wake phrase",
            subtitle: "On-device standby phrase with zero cloud audio",
            keywords: ["hey space", "superspace", "ari", "wake", "standby", "hands-free"]
        ),
        SettingsRowDescriptor(
            id: .voiceAutoSend,
            category: .voice,
            group: "Input",
            title: "Auto-send after speaking",
            subtitle: "Dispatches your spoken prompt immediately on release",
            keywords: ["send", "draft", "submit", "auto", "voice"]
        ),
        SettingsRowDescriptor(
            id: .voiceSpokenReplies,
            category: .voice,
            group: "Replies",
            title: "Spoken replies",
            subtitle: "Mirrors voice turns or speaks every completed answer aloud",
            keywords: ["tts", "speak", "silent", "always", "voice turns", "replies", "audio"]
        ),
        SettingsRowDescriptor(
            id: .voicePersona,
            category: .voice,
            group: "Replies",
            title: "Voice persona",
            subtitle: "Local Apple Silicon MLX voice with instant preview (Ari default)",
            keywords: ["ari", "jarvis", "alba", "marius", "audition", "persona", "tts", "voice"]
        ),

        // Safety & Host
        SettingsRowDescriptor(
            id: .hostConnection,
            category: .host,
            group: "Host",
            title: "Host connection",
            subtitle: "Connect or re-pair with your local or Tailscale Superspace host",
            keywords: ["host", "pair", "tailscale", "url", "server", "connect", "switch"]
        ),
        SettingsRowDescriptor(
            id: .hostProfiles,
            category: .host,
            group: "Accounts & usage",
            title: "Named profiles",
            subtitle: "Select, create, and sign in to Claude & Codex profiles (Antigravity stays single-account)",
            keywords: ["profile", "profiles", "claude", "codex", "account", "accounts", "login", "add"]
        ),
        SettingsRowDescriptor(
            id: .hostQuotaUsage,
            category: .host,
            group: "Accounts & usage",
            title: "Usage & pace",
            subtitle: "Live quota windows with elapsed-time pace tick and burn-rate forecast",
            keywords: ["quota", "usage", "pace", "limit", "burn", "5h", "7d", "claude", "codex", "gemini"]
        ),
        SettingsRowDescriptor(
            id: .hostDesktopPermissions,
            category: .host,
            group: "Desktop & permissions",
            title: "Desktop permissions",
            subtitle: "Check Screen Recording, Accessibility, Microphone, and Input Monitoring",
            keywords: ["permissions", "tcc", "screen recording", "accessibility", "microphone", "input monitoring", "desktop", "coach", "privacy"]
        ),
        SettingsRowDescriptor(
            id: .hostAllowDesktopMode,
            category: .host,
            group: "Desktop & permissions",
            title: "Allow Desktop Mode",
            subtitle: "Voice & desktop control across safe apps (Touch ID required for destructive actions)",
            keywords: ["desktop", "mode", "cursor", "ari", "control", "opt-in", "full-screen", "safety", "grant"]
        ),
        SettingsRowDescriptor(
            id: .hostMLXPointer,
            category: .host,
            group: "Desktop & permissions",
            title: "Local MLX pointer (loopback)",
            subtitle: "Optional loopback-only local grounding server; falls back to on-device Vision OCR",
            keywords: ["mlx", "pointer", "loopback", "grounding", "ocr", "vision", "dexter", "local", "desktop"]
        ),
        SettingsRowDescriptor(
            id: .hostPrivacy,
            category: .host,
            group: "Privacy",
            title: "Local-first privacy",
            subtitle: "Tailscale only · Zero cloud relays, zero telemetry, zero token scraping",
            keywords: ["privacy", "security", "local", "tailscale", "telemetry", "safety"]
        ),

        // Advanced
        SettingsRowDescriptor(
            id: .advancedHud,
            category: .advanced,
            group: "Engine & diagnostics",
            title: "120Hz HUD",
            subtitle: "Shows live frame interval, GPU cost, and 0Hz idle sleep count",
            keywords: ["fps", "hud", "telemetry", "performance", "120hz", "debug", "diagnostics"]
        ),
        SettingsRowDescriptor(
            id: .advancedOSR,
            category: .advanced,
            group: "Engine & diagnostics",
            title: "Chromium OSR",
            subtitle: "On-demand headless preview engine; sleeps at 0 MB when closed",
            keywords: ["chromium", "osr", "web", "preview", "browser", "sleep", "iosurface"]
        ),
        SettingsRowDescriptor(
            id: .advancedStressTest,
            category: .advanced,
            group: "Engine & diagnostics",
            title: "Load Stress Test (200t)",
            subtitle: "Loads a synthetic 200-turn conversation to verify scroll smoothness",
            keywords: ["stress", "benchmark", "200t", "synthetic", "test", "scroll"]
        ),
        SettingsRowDescriptor(
            id: .debugParkPreferences,
            category: .advanced,
            group: "Debug",
            title: "Preferences",
            subtitle: "Temporarily park preferences.json to test fresh first-run defaults",
            keywords: ["debug", "park", "unpark", "preferences", "reset", "fresh", "defaults", "backup"]
        )
    ]

    /// Filters descriptors by `query` across ALL categories when non-empty,
    /// or returns the ordered rows for `category` when `query` is blank.
    public static func filteredRows(category: SettingsCategory, query: String) -> [SettingsRowDescriptor] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            return allDescriptors.filter { $0.category == category }
        }
        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return allDescriptors.filter { desc in
            let haystack = (
                desc.title + " " +
                desc.subtitle + " " +
                desc.group + " " +
                desc.category.label + " " +
                desc.keywords.joined(separator: " ")
            ).lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }
    }

    /// Returns per-category match counts for an active search query.
    public static func searchMatchCounts(query: String) -> [SettingsCategory: Int] {
        let matches = filteredRows(category: .general, query: query)
        var counts: [SettingsCategory: Int] = [:]
        for row in matches {
            counts[row.category, default: 0] += 1
        }
        return counts
    }

    @discardableResult
    public static func render(
        ctx: RenderContext,
        state: WorkspaceState,
        backdrop: BackdropConfig,
        slotRect: CGRect,
        scrollY: Float,
        alpha: Float,
        osrRunning: Bool,
        osrStatusNote: String,
        hoverPointPt: CGPoint? = nil
    ) -> (hitRegions: [SettingsSurfaceHitRegion], maxScrollY: Double) {
        guard alpha > 0.005, slotRect.width >= 20, slotRect.height >= 20 else {
            return ([], 0)
        }

        let pal = ctx.pal
        let atlas = ctx.atlas
        let scale = ctx.scale

        let ax = Float(slotRect.minX)
        let ay = Float(slotRect.minY)
        let aw = Float(slotRect.width)
        let ah = Float(slotRect.height)

        let slotClip = SIMD4<Float>(ax * scale, ay * scale, aw * scale, ah * scale)
        let isWide = (aw >= 520)
        let padX: Float = isWide ? 22 : 14
        let topOffset: Float = 16

        let railW: Float = 156
        let railGap: Float = 28
        let usableW: Float = isWide ? min(max(320, aw - padX * 2), railW + railGap + 680) : max(180, aw - padX * 2)
        let originX: Float = isWide ? (ax + (aw - usableW) * 0.5) : (ax + padX)
        let contentX: Float = isWide ? (originX + railW + railGap) : originX
        let contentW: Float = isWide ? min(680, max(200, usableW - railW - railGap)) : usableW

        let effectiveHover: CGPoint? = {
            guard let pt = hoverPointPt, slotRect.contains(pt) else { return nil }
            return pt
        }()

        func isHovered(_ rect: CGRect) -> Bool {
            guard let pt = effectiveHover else { return false }
            return rect.contains(pt)
        }

        var hits: [SettingsSurfaceHitRegion] = []
        hits.reserveCapacity(40)

        func appendHit(
            _ rect: CGRect,
            action: SettingsSurfaceAction,
            clipTo bounds: CGRect,
            semantics: ControlSemantics = .button,
            label: String? = nil
        ) {
            guard alpha > 0.25 else { return }
            let clipped = rect.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return }
            hits.append(SettingsSurfaceHitRegion(rectPt: clipped, action: action, semantics: semantics, accessibilityLabel: label))
        }

        // MARK: 1. Pinned Header ("Settings" + quiet borderless "Done")
        let headerY = ay + topOffset
        do {
            let doneW: Float = 62
            let doneH: Float = 28
            let doneX = originX + usableW - doneW
            let doneY = headerY + 1
            let titleMaxW = CGFloat(max(60, doneX - originX - 12))

            ctx.drawLine(
                atlas.truncateSingleLine(text: "Settings", role: .semibold, sizePt: 17, maxWidthPt: titleMaxW),
                x: originX,
                y: headerY + 3,
                role: .semibold,
                sizePt: 17,
                color: pal.textPrimary,
                opacity: alpha,
                clipPx: slotClip
            )
            ctx.addAXStaticText(
                id: "settings-title",
                region: .slot,
                text: "Settings",
                rectPt: CGRect(x: CGFloat(originX), y: CGFloat(headerY + 2), width: titleMaxW, height: 24),
                isHeading: true
            )

            let doneCandidate = CGRect(x: CGFloat(doneX), y: CGFloat(doneY), width: CGFloat(doneW), height: CGFloat(doneH))
            let doneRect = drawHoverableQuietButton(
                ctx: ctx,
                label: "Done",
                x: doneX,
                y: doneY,
                w: doneW,
                h: doneH,
                tone: .neutral,
                hovered: isHovered(doneCandidate),
                opacity: alpha,
                clipPx: slotClip
            )
            appendHit(doneRect, action: .closeSettingsSlot, clipTo: slotRect)
        }

        // MARK: 2. Pinned Instant Search Input (`⌘F` filters across ALL categories)
        let searchY = headerY + 38
        let searchH: Float = 30
        let searchQuery = state.settingsSearchQuery
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !trimmedQuery.isEmpty

        do {
            let searchRect = CGRect(x: CGFloat(originX), y: CGFloat(searchY), width: CGFloat(usableW), height: CGFloat(searchH))
            UIPrimitives.drawTextWell(
                ctx: ctx,
                x: originX,
                y: searchY,
                w: usableW,
                h: searchH,
                focused: state.settingsSearchFocused,
                radius: 9,
                clipPx: slotClip
            )
            if isHovered(searchRect) && !state.settingsSearchFocused {
                let hoverTint = mixColor(
                    SIMD4<Float>(1, 1, 1, 0.025),
                    SIMD4<Float>(0.07, 0.07, 0.08, 0.025),
                    pal.light
                )
                ctx.addSolidRect(
                    x: originX, y: searchY, w: usableW, h: searchH,
                    radius: 9, fill: hoverTint,
                    border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: slotClip
                )
            }

            let iconX = originX + 10
            let textY = searchY + (searchH - 14.4) * 0.5
            ctx.drawLine(
                "⌕",
                x: iconX,
                y: textY - 0.5,
                role: .regular,
                sizePt: 13.0,
                color: pal.textMuted,
                opacity: alpha * 0.78,
                clipPx: slotClip
            )

            let clearSize: Float = 18
            let hasClear = !searchQuery.isEmpty
            let rightReserve: Float = hasClear ? (clearSize + 14) : 10
            let textX = iconX + 18
            let maxQueryW = max(40, usableW - (textX - originX) - rightReserve)
            let searchTextRect = CGRect(
                x: CGFloat(textX),
                y: CGFloat(searchY + 5),
                width: CGFloat(maxQueryW),
                height: CGFloat(max(16, searchH - 10))
            )
            let sr = TextEditorRenderer.renderSingleLine(
                ctx: ctx,
                editor: state.settingsSearchEditor,
                textRectPt: searchTextRect,
                placeholder: "Search settings…",
                placeholderColor: pal.textMuted,
                placeholderOpacity: alpha * 0.74,
                textColor: pal.textPrimary,
                textOpacity: alpha * 0.96,
                focused: state.settingsSearchFocused,
                caretBlinkVisible: state.caretBlinkVisible,
                role: .regular,
                fontSizePt: 12.2,
                outerClipPx: slotClip
            )
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: .settingsSearch,
                kind: .search,
                title: "Search Settings",
                placeholder: "Search settings…",
                frameRectPt: searchRect,
                textRectPt: searchTextRect,
                caretRectPt: sr.caretRectPt,
                role: .regular,
                fontSizePt: 12.2,
                lineHeightPt: 16.0,
                isMultiline: false,
                scrollX: sr.clampedScrollX,
                scrollY: 0
            ))

            // Focus hit region covers search well (except clear button, registered after so it wins in reverse painter order)
            appendHit(searchRect, action: .focusSettingsSearch, clipTo: slotRect)

            if hasClear {
                let clearX = originX + usableW - clearSize - 7
                let clearY = searchY + (searchH - clearSize) * 0.5
                let clearRect = CGRect(x: CGFloat(clearX), y: CGFloat(clearY), width: CGFloat(clearSize), height: CGFloat(clearSize))
                let clearFill = mixColor(
                    SIMD4<Float>(1, 1, 1, isHovered(clearRect) ? 0.16 : 0.09),
                    SIMD4<Float>(0.07, 0.07, 0.08, isHovered(clearRect) ? 0.14 : 0.08),
                    pal.light
                )
                ctx.addSolidRect(
                    x: clearX, y: clearY, w: clearSize, h: clearSize,
                    radius: clearSize * 0.5, fill: clearFill,
                    border: .zero, borderWidth: 0,
                    opacity: alpha, clipPx: slotClip
                )
                let xGlyphW = Float(atlas.measureWidth(text: "×", role: .medium, sizePt: 12))
                ctx.drawLine(
                    "×",
                    x: clearX + (clearSize - xGlyphW) * 0.5,
                    y: clearY + (clearSize - 14.4) * 0.5,
                    role: .medium,
                    sizePt: 12,
                    color: pal.textMuted,
                    opacity: alpha * 0.92,
                    clipPx: slotClip
                )
                appendHit(clearRect, action: .clearSettingsSearch, clipTo: slotRect)
            }
        }

        // MARK: 3. Body Area (Left Category Rail on Wide | Scrollable Content Column)
        let bodyTopY = searchY + searchH + 14
        let bodyH = max(40, (ay + ah) - bodyTopY)
        let bodyClipRect = CGRect(x: CGFloat(ax), y: CGFloat(bodyTopY), width: CGFloat(aw), height: CGFloat(bodyH))
        let bodyClipPx = SIMD4<Float>(ax * scale, bodyTopY * scale, aw * scale, bodyH * scale)

        let matchCounts = isSearching ? searchMatchCounts(query: trimmedQuery) : [:]
        var railBottomY: Float = bodyTopY

        if isWide {
            var ry = bodyTopY
            let itemH: Float = 29
            for cat in SettingsCategory.allCases {
                let candidate = CGRect(x: CGFloat(originX), y: CGFloat(ry), width: CGFloat(railW), height: CGFloat(itemH))
                let badge: String? = {
                    guard isSearching else { return nil }
                    let n = matchCounts[cat] ?? 0
                    return n > 0 ? "\(n)" : nil
                }()
                let isCatSelected = !isSearching && (state.selectedSettingsCategory == cat)
                let itemRect = UIPrimitives.drawCategoryRailItem(
                    ctx: ctx,
                    label: cat.label,
                    x: originX,
                    y: ry,
                    w: railW,
                    h: itemH,
                    selected: isCatSelected,
                    badgeText: badge,
                    amberBadge: false,
                    hovered: isHovered(candidate),
                    opacity: alpha * (isSearching && badge == nil ? 0.55 : 1.0),
                    clipPx: bodyClipPx
                )
                appendHit(
                    itemRect,
                    action: .selectSettingsCategory(cat),
                    clipTo: bodyClipRect,
                    semantics: .tab(selected: isCatSelected, groupId: "settings-category"),
                    label: cat.label
                )
                ry += itemH + 3
            }
            railBottomY = ry
        }

        // Scroll viewport for the right content column (and narrow category chips + rows)
        var scrollVP = FlexLayout.ScrollViewport(
            contentHeight: 0,
            viewportHeight: bodyH,
            scrollOffset: max(0, scrollY)
        )

        func drawY(_ cy: Float) -> Float {
            bodyTopY + cy - scrollVP.scrollOffset
        }

        var cursorY: Float = 0

        // Narrow layout (`aw < 520`): compact horizontal category chips above single-column rows
        if !isWide {
            let chipGapX: Float = 6
            let chipGapY: Float = 6
            let chipH: Float = 24
            let chipPadX: Float = 14

            struct PlacedCatChip {
                let category: SettingsCategory
                let label: String
                let selected: Bool
                let relX: Float
                let relY: Float
                let w: Float
            }

            var placed: [PlacedCatChip] = []
            placed.reserveCapacity(SettingsCategory.allCases.count)
            var cx: Float = 0
            var cy: Float = 0
            for cat in SettingsCategory.allCases {
                let selected = !isSearching && (state.selectedSettingsCategory == cat)
                let countSuffix: String = {
                    guard isSearching, let n = matchCounts[cat], n > 0 else { return "" }
                    return " (\(n))"
                }()
                let lbl = cat.label + countSuffix
                let role: FontRole = selected ? .semibold : .medium
                let textW = Float(atlas.measureWidth(text: lbl, role: role, sizePt: 11.5))
                let chipW = min(contentW, max(40, textW + chipPadX * 2))
                if cx > 0 && cx + chipW > contentW {
                    cx = 0
                    cy += chipH + chipGapY
                }
                placed.append(PlacedCatChip(
                    category: cat,
                    label: lbl,
                    selected: selected,
                    relX: cx,
                    relY: cy,
                    w: chipW
                ))
                cx += chipW + chipGapX
            }
            let chipsBlockH = cy + chipH
            if scrollVP.isVisible(y: cursorY, height: chipsBlockH) {
                let baseY = drawY(cursorY)
                for chip in placed {
                    let chipX = contentX + chip.relX
                    let chipY = baseY + chip.relY
                    let candidate = CGRect(x: CGFloat(chipX), y: CGFloat(chipY), width: CGFloat(chip.w), height: CGFloat(chipH))
                    let chipRect = UIPrimitives.drawQuietChip(
                        ctx: ctx,
                        label: chip.label,
                        x: chipX,
                        y: chipY,
                        maxW: chip.w,
                        selected: chip.selected,
                        amberAccent: false,
                        clipPx: bodyClipPx
                    )
                    if !chip.selected && isHovered(candidate) {
                        let hoverOverlay = mixColor(
                            SIMD4<Float>(1, 1, 1, 0.055),
                            SIMD4<Float>(0.07, 0.07, 0.08, 0.048),
                            pal.light
                        )
                        ctx.addSolidRect(
                            x: Float(chipRect.minX),
                            y: Float(chipRect.minY),
                            w: Float(chipRect.width),
                            h: Float(chipRect.height),
                            radius: 12,
                            fill: hoverOverlay,
                            border: .zero,
                            borderWidth: 0,
                            opacity: alpha,
                            clipPx: bodyClipPx
                        )
                    }
                    appendHit(
                        chipRect,
                        action: .selectSettingsCategory(chip.category),
                        clipTo: bodyClipRect,
                        semantics: .tab(selected: chip.selected, groupId: "settings-category"),
                        label: chip.category.label
                    )
                }
            }
            cursorY += chipsBlockH + 14
        }

        // MARK: 4. Live Companion Orb Studio Preview (Companion category only — instant feedback on every click)
        if !isSearching && state.selectedSettingsCategory == .companion {
            let previewH: Float = 104
            if scrollVP.isVisible(y: cursorY, height: previewH) {
                let py = drawY(cursorY)
                UIPrimitives.drawSettingsGroup(
                    ctx: ctx,
                    x: contentX,
                    y: py,
                    w: contentW,
                    h: previewH,
                    radius: 14,
                    opacity: alpha,
                    clipPx: bodyClipPx
                )
                let orbSz: Float = 72
                let orbX = contentX + 18
                let orbY = py + (previewH - orbSz) * 0.5
                ctx.addShadowRect(
                    x: orbX + 6, y: orbY + 10,
                    w: orbSz - 12, h: orbSz - 12,
                    radius: (orbSz - 12) * 0.5, spread: 16,
                    opacity: mixFloat(0.26, 0.10, pal.light) * alpha
                )
                let previewParams = state.skyOrbAnimator.params(audioLevel: 0.0)
                ctx.addLivingOrb(
                    x: orbX,
                    y: orbY,
                    size: orbSz,
                    time: Float(state.elapsedTime),
                    params: previewParams,
                    opacity: alpha
                )
                let infoX = orbX + orbSz + 20
                let infoMaxW = CGFloat(max(80, contentX + contentW - infoX - 18))
                let headline = "Ari · \(state.companionIdleStyle.label)"
                let detail = "\(state.companionEyeColor.label) eyes · \(state.companionExpressivity.label) expressivity · Adapts to backdrop"
                ctx.drawLine(
                    atlas.truncateSingleLine(text: headline, role: .semibold, sizePt: 14.2, maxWidthPt: infoMaxW),
                    x: infoX, y: py + 32,
                    role: .semibold, sizePt: 14.2,
                    color: pal.textPrimary, opacity: alpha * 0.96,
                    clipPx: bodyClipPx
                )
                ctx.drawLine(
                    atlas.truncateSingleLine(text: detail, role: .regular, sizePt: 12.0, maxWidthPt: infoMaxW),
                    x: infoX, y: py + 53,
                    role: .regular, sizePt: 12.0,
                    color: pal.textMuted, opacity: alpha * 0.88,
                    clipPx: bodyClipPx
                )
            }
            cursorY += previewH + 14
        }

        // MARK: 5. Filtered Rows Grouped into Flat Tonal Cards
        let rows = filteredRows(category: state.selectedSettingsCategory, query: trimmedQuery)

        if rows.isEmpty {
            let emptyH: Float = 84
            if scrollVP.isVisible(y: cursorY, height: emptyH) {
                let y = drawY(cursorY)
                UIPrimitives.drawSettingsGroup(
                    ctx: ctx,
                    x: contentX,
                    y: y,
                    w: contentW,
                    h: emptyH,
                    radius: 12,
                    opacity: alpha,
                    clipPx: bodyClipPx
                )
                let msg = "No settings match “\(trimmedQuery)”"
                let fitted = atlas.truncateSingleLine(text: msg, role: .medium, sizePt: 12.5, maxWidthPt: CGFloat(max(60, contentW - 28)))
                let msgW = Float(atlas.measureWidth(text: fitted, role: .medium, sizePt: 12.5))
                ctx.drawLine(
                    fitted,
                    x: contentX + (contentW - msgW) * 0.5,
                    y: y + 18,
                    role: .medium,
                    sizePt: 12.5,
                    color: pal.textMuted,
                    opacity: alpha * 0.88,
                    clipPx: bodyClipPx
                )
                ctx.addAXStaticText(
                    id: "settings-empty",
                    region: .slot,
                    text: msg,
                    rectPt: CGRect(x: CGFloat(contentX), y: CGFloat(y + 14), width: CGFloat(contentW), height: 22)
                )
                let clearBtnW: Float = 96
                let clearBtnX = contentX + (contentW - clearBtnW) * 0.5
                let clearBtnY = y + 44
                let clearCandidate = CGRect(x: CGFloat(clearBtnX), y: CGFloat(clearBtnY), width: CGFloat(clearBtnW), height: 26)
                let clearRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Clear search",
                    x: clearBtnX,
                    y: clearBtnY,
                    w: clearBtnW,
                    h: 26,
                    tone: .neutral,
                    hovered: isHovered(clearCandidate),
                    opacity: alpha,
                    clipPx: bodyClipPx
                )
                appendHit(clearRect, action: .clearSettingsSearch, clipTo: bodyClipRect)
            }
            cursorY += emptyH + 16
        } else {
            // Partition rows into ordered contiguous groups
            struct RowGroup {
                let title: String
                let rows: [SettingsRowDescriptor]
            }
            var groups: [RowGroup] = []
            for row in rows {
                let groupTitle = isSearching ? "\(row.category.label) · \(row.group)" : row.group
                if let last = groups.last, last.title == groupTitle {
                    var updated = last.rows
                    updated.append(row)
                    groups[groups.count - 1] = RowGroup(title: groupTitle, rows: updated)
                } else {
                    groups.append(RowGroup(title: groupTitle, rows: [row]))
                }
            }

            for (groupIdx, group) in groups.enumerated() {
                if groupIdx > 0 {
                    cursorY += 16
                }

                // Group header label (sentence case, 11.5pt .medium)
                let labelH: Float = 18
                if scrollVP.isVisible(y: cursorY, height: labelH) {
                    let groupY = drawY(cursorY)
                    UIPrimitives.drawFieldLabel(
                        ctx: ctx,
                        text: group.title,
                        x: contentX + 4,
                        y: groupY,
                        opacity: alpha,
                        clipPx: bodyClipPx
                    )
                    let clippedHeading = CGRect(x: CGFloat(contentX + 4), y: CGFloat(groupY), width: CGFloat(contentW - 8), height: CGFloat(labelH)).intersection(bodyClipRect)
                    if !clippedHeading.isNull && clippedHeading.height >= 4 {
                        ctx.addAXStaticText(
                            id: "settings-group-\(group.title)",
                            region: .slot,
                            text: group.title,
                            rectPt: clippedHeading,
                            isHeading: true
                        )
                    }
                }
                cursorY += 20

                // Pre-measure every row in this group for exact tonal card height
                let rowSpecs: [(desc: SettingsRowDescriptor, trailingW: Float, trailingH: Float, rowH: Float)] = group.rows.map { desc in
                    let dims = trailingDimensions(for: desc.id, contentW: contentW, state: state)
                    let measured = UIPrimitives.measureSettingRow(
                        hasSubtitle: true,
                        w: contentW,
                        trailingWidth: dims.w,
                        trailingHeight: dims.h
                    )
                    return (desc, dims.w, dims.h, measured.height)
                }
                let cardH = rowSpecs.reduce(Float(0)) { $0 + $1.rowH }

                if scrollVP.isVisible(y: cursorY, height: cardH) {
                    let cardTopY = drawY(cursorY)
                    UIPrimitives.drawSettingsGroup(
                        ctx: ctx,
                        x: contentX,
                        y: cardTopY,
                        w: contentW,
                        h: cardH,
                        radius: 12,
                        opacity: alpha,
                        clipPx: bodyClipPx
                    )

                    var rowOffsetY: Float = 0
                    for (rowIdx, spec) in rowSpecs.enumerated() {
                        let ry = cardTopY + rowOffsetY
                        if rowIdx > 0 {
                            UIPrimitives.drawSettingsRowDivider(
                                ctx: ctx,
                                x: contentX,
                                y: ry,
                                w: contentW,
                                insetX: 14,
                                opacity: alpha,
                                clipPx: bodyClipPx
                            )
                        }

                        let rowCandidate = CGRect(
                            x: CGFloat(contentX),
                            y: CGFloat(ry),
                            width: CGFloat(contentW),
                            height: CGFloat(spec.rowH)
                        )
                        let rowHovered = isHovered(rowCandidate)
                        let dynamicSubtitle = resolvedSubtitle(
                            for: spec.desc,
                            state: state,
                            backdrop: backdrop,
                            osrRunning: osrRunning,
                            osrStatusNote: osrStatusNote
                        )

                        let layout = UIPrimitives.drawSettingRow(
                            ctx: ctx,
                            title: spec.desc.title,
                            subtitle: dynamicSubtitle,
                            x: contentX,
                            y: ry,
                            w: contentW,
                            trailingWidth: spec.trailingW,
                            trailingHeight: spec.trailingH,
                            hovered: rowHovered,
                            opacity: alpha,
                            clipPx: bodyClipPx
                        )
                        let clippedRow = layout.rowRect.intersection(bodyClipRect)
                        if !clippedRow.isNull && clippedRow.height >= 8 {
                            ctx.addAXStaticText(
                                id: "settings-row-\(spec.desc.id.rawValue)",
                                region: .slot,
                                text: "\(spec.desc.title) — \(dynamicSubtitle)",
                                rectPt: CGRect(
                                    x: clippedRow.minX,
                                    y: clippedRow.minY,
                                    width: max(20, clippedRow.width - CGFloat(spec.trailingW) - 16),
                                    height: clippedRow.height
                                )
                            )
                        }

                        renderRowControl(
                            id: spec.desc.id,
                            ctx: ctx,
                            state: state,
                            backdrop: backdrop,
                            osrRunning: osrRunning,
                            controlRect: layout.controlRect,
                            rowRect: layout.rowRect,
                            alpha: alpha,
                            clipPx: bodyClipPx,
                            clipBounds: bodyClipRect,
                            isHovered: isHovered,
                            appendHit: { r, act, clip, sem, lbl in
                                appendHit(r, action: act, clipTo: clip, semantics: sem, label: lbl)
                            }
                        )

                        rowOffsetY += spec.rowH
                    }
                }

                cursorY += cardH
            }
        }

        // Unified content-column mist regions: uniform column widths (never staggered by label length or hover pills)
        if alpha > 0.01 {
            let headerTop = ay + topOffset - 6
            let headerCloudH = max(44, (bodyTopY - headerTop))
            ctx.addCloudRegion(x: originX - 8, y: headerTop, w: usableW + 16, h: headerCloudH, radius: 26, opacity: alpha)
            let visibleBodyH = max(60, min(bodyH - 8, cursorY + 12 - scrollVP.scrollOffset))
            if isWide {
                let railCloudH = max(60, min(bodyH - 8, railBottomY - bodyTopY + 8))
                ctx.addCloudRegion(x: originX - 8, y: bodyTopY - 4, w: railW + 16, h: railCloudH, radius: 26, opacity: alpha)
                ctx.addCloudRegion(x: contentX - 10, y: bodyTopY - 4, w: contentW + 20, h: visibleBodyH, radius: 28, opacity: alpha)
            } else {
                ctx.addCloudRegion(x: originX - 8, y: bodyTopY - 4, w: usableW + 16, h: visibleBodyH, radius: 28, opacity: alpha)
            }
        }

        scrollVP.contentHeight = cursorY + 24
        if scrollVP.maxOffset > 2 {
            let sbAlpha = state.scrollbarAlpha(lastActivityTime: state.settingsScrollActivityTime) * alpha
            UIPrimitives.drawOverlayScrollbar(
                ctx: ctx,
                viewportX: contentX,
                viewportY: bodyTopY,
                viewportW: contentW,
                viewportH: max(60, bodyH),
                maxScroll: scrollVP.maxOffset,
                scrollFraction: scrollVP.scrollOffset / max(1, scrollVP.maxOffset),
                activityAlpha: sbAlpha,
                clipPx: bodyClipPx
            )
        }

        return (hitRegions: hits, maxScrollY: Double(scrollVP.maxOffset))
    }

    // MARK: - Trailing Control Sizing & Rendering

    private static func trailingDimensions(for id: SettingsRowID, contentW: Float, state: WorkspaceState) -> (w: Float, h: Float) {
        let innerW = max(140, contentW - 28)
        let isNarrowCard = (contentW < 340)
        switch id {
        case .fiveFingerExpose, .autoCheckUpdates, .voiceHoldToTalk, .voiceAutoSend, .hostAllowDesktopMode, .hostMLXPointer, .advancedHud:
            return (54, 24)
        case .ambientAutoTuck:
            return (min(238, innerW), 28)
        case .softwareUpdate:
            let hasNotes = (state.updateStatus.manifest != nil)
            if hasNotes {
                let w = min(252, innerW)
                let twoRows = isNarrowCard || (w < 236)
                return (w, twoRows ? 60 : 28)
            }
            return (min(136, innerW), 28)
        case .presentationMode, .theme:
            return (min(176, innerW), 28)
        case .contrast:
            return (min(220, innerW), 28)
        case .backdropAtmosphere:
            let w = min(348, innerW)
            if w < 228 {
                return (w, 86) // 3 compact rows (2+2+1) so "Caustics" never clips at ultra-narrow widths
            }
            let twoRows = isNarrowCard || (w < 328)
            return (w, twoRows ? 56 : 28)
        case .activeSessionMode:
            return (min(232, innerW), 28)
        case .companionExpressivity, .companionIdleStyle:
            return (min(228, innerW), 28)
        case .voiceSpokenReplies:
            return (min(244, innerW), 28)
        case .voiceWakePhrase:
            return (min(264, innerW), 28)
        case .backdropPalette:
            let w = min(356, innerW)
            let twoRows = isNarrowCard || (w < 344)
            return (w, twoRows ? 56 : 26)
        case .backdropCustomActions:
            let w = min(296, innerW)
            let twoRows = (w < 276)
            return (w, twoRows ? 60 : 28)
        case .companionEyeColor:
            return (min(206, innerW), 26)
        case .voicePersona:
            let w = min(304, innerW)
            let twoRows = isNarrowCard || (w < 284)
            return (w, twoRows ? 60 : 28)
        case .hostConnection:
            return (min(144, innerW), 28)
        case .hostProfiles:
            let claudeCount = state.startOptions.profiles.filter { $0.normalizedBackend == "claude" }.count
            let codexCount = state.startOptions.profiles.filter { $0.normalizedBackend == "codex" }.count
            let hasList = (claudeCount + codexCount) > 0
            let listH: Float = hasList ? 30 : 0
            return (innerW, listH + 34 + (innerW < 340 ? 32 : 0))
        case .hostQuotaUsage:
            if state.providerQuotas.isEmpty {
                return (min(110, innerW), 28)
            }
            var totalH: Float = 0
            for (pIdx, q) in state.providerQuotas.enumerated() {
                if pIdx > 0 { totalH += 6 }
                totalH += 17
                let wins: [QuotaWindowModel] = q.windows.isEmpty
                    ? [QuotaWindowModel(label: "Usage", remainingPercent: q.remainingPercent, resetsAt: q.resetsAt, status: q.status)]
                    : Array(q.windows.prefix(3))
                for win in wins {
                    totalH += 24.5
                    if let pl = win.pace?.paceLabel, !pl.isEmpty {
                        totalH += 14.0
                    }
                    totalH += 4.0
                }
            }
            return (innerW, max(56, totalH + 6))
        case .hostDesktopPermissions:
            return (min(156, innerW), 28)
        case .hostPrivacy:
            return (64, 22)
        case .advancedOSR:
            return (min(116, innerW), 28)
        case .advancedStressTest:
            return (min(104, innerW), 28)
        case .debugParkPreferences:
            return (min(148, innerW), 28)
        }
    }

    private static func resolvedSubtitle(
        for desc: SettingsRowDescriptor,
        state: WorkspaceState,
        backdrop: BackdropConfig,
        osrRunning: Bool,
        osrStatusNote: String
    ) -> String {
        switch desc.id {
        case .presentationMode:
            if state.presentationMode == .osPlane {
                let backend = state.isSkyLightSpaceActive ? "SkyLight" : "Overlay"
                return "\(backend) OS Space · ⌥Space summons from any app"
            }
            return desc.subtitle
        case .activeSessionMode:
            return "Applies to the current session only"
        case .softwareUpdate:
            let versionLabel = state.appBuildNumber > 0
                ? "Superspace v\(state.appVersionString) · build \(state.appBuildNumber)"
                : "Superspace v\(state.appVersionString)"
            switch state.updateStatus {
            case .idle:
                return versionLabel
            case .checking:
                return "\(versionLabel) · Checking…"
            case .upToDate:
                return "\(versionLabel) · Up to date"
            case .available(let manifest):
                return "\(versionLabel) · v\(manifest.version) available"
            case .downloading(let manifest, let progress):
                let pct = Int((max(0.0, min(1.0, progress)) * 100.0).rounded())
                return "\(versionLabel) · Downloading v\(manifest.version) \(pct)%"
            case .verifying(let manifest):
                return "\(versionLabel) · Verifying v\(manifest.version)…"
            case .readyToInstall(let manifest, _):
                return "v\(manifest.version) ready — your running agents stay active while Superspace restarts"
            case .installing(let manifest):
                return "Installing v\(manifest.version)…"
            case .error(let message):
                return "\(versionLabel) · \(message)"
            }
        case .backdropPalette:
            return "Active palette: \(backdrop.environment.label)"
        case .backdropCustomActions:
            return backdrop.sourceArtifactId != nil
                ? "Live-synced via your Backdrop Space artifact"
                : desc.subtitle
        case .companionEyeColor:
            return "Selected: \(state.companionEyeColor.label) · Never alters amber alerts"
        case .voicePersona:
            return "Local MLX voice · \(state.voiceReplyPersona.displayName)"
        case .hostConnection:
            let status: String
            if state.connected {
                status = state.paired ? "Connected · Paired" : "Connected"
            } else {
                let note = state.statusLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                status = note.isEmpty ? "Offline" : note
            }
            return "\(status) · \(state.hostURL.absoluteString)"
        case .hostProfiles:
            let cCount = state.startOptions.profiles.filter { $0.normalizedBackend == "claude" }.count
            let xCount = state.startOptions.profiles.filter { $0.normalizedBackend == "codex" }.count
            if cCount + xCount > 0 {
                return "\(cCount) Claude · \(xCount) Codex profiles (Antigravity stays single-account)"
            }
            return desc.subtitle
        case .hostQuotaUsage:
            return state.providerQuotas.isEmpty ? "No active quota windows observed yet" : desc.subtitle
        case .hostMLXPointer:
            if state.mlxPointerEnabled, let validURL = DesktopLoopbackURLValidator.normalizedURLString(state.mlxPointerURL) {
                return "\(validURL) · falls back to on-device Vision OCR"
            }
            return desc.subtitle
        case .advancedOSR:
            let note = osrStatusNote.trimmingCharacters(in: .whitespacesAndNewlines)
            if osrRunning {
                return note.isEmpty ? "Active · IOSurface bridge ready" : "Active · \(note)"
            }
            return note.isEmpty ? "Asleep · 0 MB on-demand" : "Asleep · \(note)"
        case .debugParkPreferences:
            return state.preferencesParked
                ? "Preferences parked — restore your saved preferences anytime"
                : desc.subtitle
        default:
            return desc.subtitle
        }
    }

    private static func renderRowControl(
        id: SettingsRowID,
        ctx: RenderContext,
        state: WorkspaceState,
        backdrop: BackdropConfig,
        osrRunning: Bool,
        controlRect: CGRect,
        rowRect: CGRect,
        alpha: Float,
        clipPx: SIMD4<Float>,
        clipBounds: CGRect,
        isHovered: (CGRect) -> Bool,
        appendHit: (CGRect, SettingsSurfaceAction, CGRect, ControlSemantics, String?) -> Void
    ) {
        let pal = ctx.pal
        let atlas = ctx.atlas
        let cx = Float(controlRect.minX)
        let cy = Float(controlRect.minY)
        let cw = Float(controlRect.width)
        let ch = Float(controlRect.height)

        switch id {
        // MARK: General
        case .presentationMode:
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Window", "OS Space"],
                selectedIndex: state.presentationMode == .osPlane ? 1 : 0,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            if rects.count == 2 {
                appendHit(rects[0], .setPresentationMode(.window), clipBounds, .radioOption(selected: state.presentationMode == .window, groupId: "settings-presentation"), "Presentation Mode: Window")
                appendHit(rects[1], .setPresentationMode(.osPlane), clipBounds, .radioOption(selected: state.presentationMode == .osPlane, groupId: "settings-presentation"), "Presentation Mode: OS Space")
            }

        case .ambientAutoTuck:
            let modes: [AmbientOrbMode] = [.orbOnly, .autoTuck, .alwaysBar]
            let selectedIdx = modes.firstIndex(of: state.ambientOrbMode) ?? 1
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Orb only", "Auto-tuck", "Bar"],
                selectedIndex: selectedIdx,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            for (idx, r) in rects.enumerated() where idx < modes.count {
                let mode = modes[idx]
                appendHit(
                    r,
                    .setAmbientOrbMode(mode),
                    clipBounds,
                    .radioOption(selected: mode == state.ambientOrbMode, groupId: "settings-ambient-orb-mode"),
                    "Floating Desktop Orb: \(mode.label)"
                )
            }

        case .softwareUpdate:
            let twoRows = (ch >= 52)
            switch state.updateStatus {
            case .idle, .upToDate, .error:
                let candidate = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch))
                let btnRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Check for Updates",
                    x: cx, y: cy, w: cw, h: ch,
                    tone: .neutral,
                    hovered: isHovered(candidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(btnRect, .checkForUpdates, clipBounds, .button, "Check for Updates")

            case .checking:
                let lbl = "Checking…"
                let lw = Float(atlas.measureWidth(text: lbl, role: .medium, sizePt: 11.5))
                let spinSz: Float = 13
                let gap: Float = 6
                let totalW = spinSz + gap + lw
                let startX = cx + max(0, cw - totalW)
                UIPrimitives.drawActivitySpinner(
                    ctx: ctx,
                    x: startX,
                    y: cy + (ch - spinSz) * 0.5,
                    size: spinSz,
                    phaseSeconds: Float(state.elapsedTime),
                    color: pal.textMuted,
                    opacity: alpha * 0.88,
                    clipPx: clipPx
                )
                ctx.drawLine(
                    lbl,
                    x: startX + spinSz + gap,
                    y: cy + (ch - 14.0) * 0.5,
                    role: .medium,
                    sizePt: 11.5,
                    color: pal.textMuted,
                    opacity: alpha * 0.82,
                    clipPx: clipPx
                )

            case .available(let manifest):
                let notesW: Float = twoRows ? cw : 98
                let gap: Float = 6
                let primaryW: Float = twoRows ? cw : max(112, cw - notesW - gap)
                let primaryRect = UIPrimitives.drawPrimaryButton(
                    ctx: ctx,
                    label: "Download Update",
                    x: cx,
                    y: cy,
                    w: primaryW,
                    h: twoRows ? 28 : ch,
                    clipPx: clipPx
                )
                appendHit(primaryRect, .downloadAvailableUpdate, clipBounds, .button, "Download Update v\(manifest.version)")
                let notesX = twoRows ? cx : (cx + primaryW + gap)
                let notesY = twoRows ? (cy + 34) : cy
                let notesH: Float = twoRows ? 26 : ch
                let notesCandidate = CGRect(x: CGFloat(notesX), y: CGFloat(notesY), width: CGFloat(notesW), height: CGFloat(notesH))
                let notesRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Release Notes",
                    x: notesX, y: notesY, w: notesW, h: notesH,
                    tone: .neutral,
                    hovered: isHovered(notesCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(notesRect, .openUpdateReleaseNotes, clipBounds, .button, "Release Notes for v\(manifest.version)")

            case .downloading(let manifest, let progress):
                let clampedProgress = Float(max(0.0, min(1.0, progress)))
                let pct = Int((clampedProgress * 100.0).rounded())
                let statusLbl = "Downloading \(pct)%"
                let notesW: Float = twoRows ? cw : 98
                let gap: Float = 6
                let statusMaxW = twoRows ? cw : max(80, cw - notesW - gap)
                let fitted = atlas.truncateSingleLine(text: statusLbl, role: .medium, sizePt: 11.0, maxWidthPt: CGFloat(statusMaxW))
                let sw = Float(atlas.measureWidth(text: fitted, role: .medium, sizePt: 11.0))
                let statusX = twoRows ? cx : (cx + max(0, statusMaxW - sw))
                ctx.drawLine(
                    fitted,
                    x: statusX,
                    y: cy + 1.0,
                    role: .medium,
                    sizePt: 11.0,
                    color: pal.textMuted,
                    opacity: alpha * 0.88,
                    clipPx: clipPx
                )
                let barW = min(statusMaxW, max(64, sw))
                let barX = twoRows ? cx : (cx + max(0, statusMaxW - barW))
                UIPrimitives.drawProgressBar(
                    ctx: ctx,
                    x: barX,
                    y: cy + 17.0,
                    w: barW,
                    h: 6.0,
                    progress: clampedProgress,
                    opacity: alpha,
                    clipPx: clipPx
                )
                let notesX = twoRows ? cx : (cx + statusMaxW + gap)
                let notesY = twoRows ? (cy + 34) : cy
                let notesH: Float = twoRows ? 26 : ch
                let notesCandidate = CGRect(x: CGFloat(notesX), y: CGFloat(notesY), width: CGFloat(notesW), height: CGFloat(notesH))
                let notesRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Release Notes",
                    x: notesX, y: notesY, w: notesW, h: notesH,
                    tone: .neutral,
                    hovered: isHovered(notesCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(notesRect, .openUpdateReleaseNotes, clipBounds, .button, "Release Notes for v\(manifest.version)")

            case .verifying(let manifest), .installing(let manifest):
                let statusLbl: String = {
                    if case .installing = state.updateStatus { return "Restarting…" }
                    return "Verifying…"
                }()
                let notesW: Float = twoRows ? cw : 98
                let gap: Float = 6
                let statusMaxW = twoRows ? cw : max(80, cw - notesW - gap)
                let sw = Float(atlas.measureWidth(text: statusLbl, role: .medium, sizePt: 11.5))
                let spinSz: Float = 13
                let spinGap: Float = 6
                let rowH: Float = twoRows ? 26 : ch
                let totalStatusW = spinSz + spinGap + sw
                let statusStartX = twoRows ? cx : (cx + max(0, statusMaxW - totalStatusW))
                UIPrimitives.drawActivitySpinner(
                    ctx: ctx,
                    x: statusStartX,
                    y: cy + (rowH - spinSz) * 0.5,
                    size: spinSz,
                    phaseSeconds: Float(state.elapsedTime),
                    color: pal.textMuted,
                    opacity: alpha * 0.90,
                    clipPx: clipPx
                )
                ctx.drawLine(
                    statusLbl,
                    x: statusStartX + spinSz + spinGap,
                    y: cy + (rowH - 14.0) * 0.5,
                    role: .medium,
                    sizePt: 11.5,
                    color: pal.textMuted,
                    opacity: alpha * 0.88,
                    clipPx: clipPx
                )
                let notesX = twoRows ? cx : (cx + statusMaxW + gap)
                let notesY = twoRows ? (cy + 34) : cy
                let notesH: Float = twoRows ? 26 : ch
                let notesCandidate = CGRect(x: CGFloat(notesX), y: CGFloat(notesY), width: CGFloat(notesW), height: CGFloat(notesH))
                let notesRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Release Notes",
                    x: notesX, y: notesY, w: notesW, h: notesH,
                    tone: .neutral,
                    hovered: isHovered(notesCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(notesRect, .openUpdateReleaseNotes, clipBounds, .button, "Release Notes for v\(manifest.version)")

            case .readyToInstall(let manifest, _):
                let notesW: Float = twoRows ? cw : 98
                let gap: Float = 6
                let primaryW: Float = twoRows ? cw : max(124, cw - notesW - gap)
                let primaryRect = UIPrimitives.drawPrimaryButton(
                    ctx: ctx,
                    label: "Restart to Update",
                    x: cx,
                    y: cy,
                    w: primaryW,
                    h: twoRows ? 28 : ch,
                    clipPx: clipPx
                )
                appendHit(primaryRect, .installReadyUpdate, clipBounds, .button, "Restart to Update to v\(manifest.version)")
                let notesX = twoRows ? cx : (cx + primaryW + gap)
                let notesY = twoRows ? (cy + 34) : cy
                let notesH: Float = twoRows ? 26 : ch
                let notesCandidate = CGRect(x: CGFloat(notesX), y: CGFloat(notesY), width: CGFloat(notesW), height: CGFloat(notesH))
                let notesRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Release Notes",
                    x: notesX, y: notesY, w: notesW, h: notesH,
                    tone: .neutral,
                    hovered: isHovered(notesCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(notesRect, .openUpdateReleaseNotes, clipBounds, .button, "Release Notes for v\(manifest.version)")
            }

        case .autoCheckUpdates:
            let swHit = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch)).insetBy(dx: -4, dy: -4)
            let rect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.autoCheckUpdates,
                x: cx, y: cy, w: cw, h: ch,
                hovered: isHovered(rowRect),
                opacity: alpha,
                clipPx: clipPx,
                id: "settings-switch-autoCheckUpdates",
                springs: state.controlSprings,
                isPressed: state.pressedPointPt.map { swHit.contains($0) } ?? false,
                reduceMotion: state.reduceMotionEnabled
            )
            appendHit(rect.insetBy(dx: -4, dy: -4), .toggleAutoCheckUpdates, clipBounds, .switchToggle(isOn: state.autoCheckUpdates), "Check for Updates Automatically")

        case .fiveFingerExpose:
            let swHit = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch)).insetBy(dx: -4, dy: -4)
            let rect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.fiveFingerSpaceGesture,
                x: cx, y: cy, w: cw, h: ch,
                hovered: isHovered(rowRect),
                opacity: alpha,
                clipPx: clipPx,
                id: "settings-switch-fiveFingerExpose",
                springs: state.controlSprings,
                isPressed: state.pressedPointPt.map { swHit.contains($0) } ?? false,
                reduceMotion: state.reduceMotionEnabled
            )
            appendHit(rect.insetBy(dx: -4, dy: -4), .toggleFiveFingerSpaceGesture, clipBounds, .switchToggle(isOn: state.fiveFingerSpaceGesture), "5-finger Exposé")

        case .activeSessionMode:
            let selectedIdx = permissionModeIndex(for: state.activePermissionMode)
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: primaryPermissionModes.map(\.label),
                selectedIndex: selectedIdx,
                amberIndex: 0, // Semantic warm amber strictly for Super mode
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            for (idx, r) in rects.enumerated() where idx < primaryPermissionModes.count {
                appendHit(r, .setPermissionMode(primaryPermissionModes[idx].id), clipBounds, .radioOption(selected: idx == selectedIdx, groupId: "settings-perm-mode"), "Active Session Mode: \(primaryPermissionModes[idx].label)")
            }

        // MARK: Appearance
        case .theme:
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Dark", "Light"],
                selectedIndex: state.lightModeTarget ? 1 : 0,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            if rects.count == 2 {
                appendHit(rects[0], .setLightMode(false), clipBounds, .radioOption(selected: !state.lightModeTarget, groupId: "settings-theme"), "Dark Theme")
                appendHit(rects[1], .setLightMode(true), clipBounds, .radioOption(selected: state.lightModeTarget, groupId: "settings-theme"), "Light Theme")
            }

        case .contrast:
            let levels = PaletteContrast.allCases
            let selectedIdx = levels.firstIndex(of: state.paletteContrast) ?? 0
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: levels.map(\.label),
                selectedIndex: selectedIdx,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            for (idx, r) in rects.enumerated() where idx < levels.count {
                let level = levels[idx]
                appendHit(
                    r,
                    .setPaletteContrast(level),
                    clipBounds,
                    .radioOption(selected: level == state.paletteContrast, groupId: "settings-contrast"),
                    "Contrast: \(level.label)"
                )
            }

        case .backdropAtmosphere:
            let styles: [BackdropStyle] = [.void, .fold, .caustics, .horizon, .aurora]
            if ch >= 76 {
                let rows: [[BackdropStyle]] = [[.void, .fold], [.caustics, .horizon], [.aurora]]
                for (rowIdx, rowStyles) in rows.enumerated() {
                    let ry = cy + Float(rowIdx) * 30
                    let selectedIdx = rowStyles.firstIndex(of: backdrop.style) ?? -1
                    let rects = UIPrimitives.drawSegmentedControl(
                        ctx: ctx,
                        labels: rowStyles.map(\.label),
                        selectedIndex: selectedIdx,
                        amberIndex: nil,
                        x: cx, y: ry, w: cw, h: 26,
                        clipPx: clipPx
                    )
                    for (idx, r) in rects.enumerated() where idx < rowStyles.count {
                        appendHit(r, .setBackdropStyle(rowStyles[idx]), clipBounds, .radioOption(selected: backdrop.style == rowStyles[idx], groupId: "settings-bg-style"), "Backdrop Atmosphere: \(rowStyles[idx].label)")
                    }
                }
            } else if ch >= 48 {
                let topStyles: [BackdropStyle] = [.void, .fold, .caustics]
                let bottomStyles: [BackdropStyle] = [.horizon, .aurora]
                let topIdx = topStyles.firstIndex(of: backdrop.style) ?? -1
                let bottomIdx = bottomStyles.firstIndex(of: backdrop.style) ?? -1
                let topRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: topStyles.map(\.label),
                    selectedIndex: topIdx,
                    amberIndex: nil,
                    x: cx, y: cy, w: cw, h: 26,
                    clipPx: clipPx
                )
                for (idx, r) in topRects.enumerated() where idx < topStyles.count {
                    appendHit(r, .setBackdropStyle(topStyles[idx]), clipBounds, .radioOption(selected: backdrop.style == topStyles[idx], groupId: "settings-bg-style"), "Backdrop Atmosphere: \(topStyles[idx].label)")
                }
                let bottomRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: bottomStyles.map(\.label),
                    selectedIndex: bottomIdx,
                    amberIndex: nil,
                    x: cx, y: cy + 30, w: cw, h: 26,
                    clipPx: clipPx
                )
                for (idx, r) in bottomRects.enumerated() where idx < bottomStyles.count {
                    appendHit(r, .setBackdropStyle(bottomStyles[idx]), clipBounds, .radioOption(selected: backdrop.style == bottomStyles[idx], groupId: "settings-bg-style"), "Backdrop Atmosphere: \(bottomStyles[idx].label)")
                }
            } else {
                // Never falsely highlight Void when a legacy saved Contours backdrop is active (-1 = none selected).
                let selectedIdx = styles.firstIndex(of: backdrop.style) ?? -1
                let rects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: styles.map(\.label),
                    selectedIndex: selectedIdx,
                    amberIndex: nil,
                    x: cx, y: cy, w: cw, h: ch,
                    clipPx: clipPx
                )
                for (idx, r) in rects.enumerated() where idx < styles.count {
                    appendHit(r, .setBackdropStyle(styles[idx]), clipBounds, .radioOption(selected: backdrop.style == styles[idx], groupId: "settings-bg-style"), "Backdrop Atmosphere: \(styles[idx].label)")
                }
            }

        case .backdropPalette:
            let envs = BackdropEnvironment.allCases
            let twoRows = (ch >= 48)
            let cols = twoRows ? 2 : envs.count
            let gapX: Float = 5
            let gapY: Float = 5
            let pillW = max(44, (cw - gapX * Float(cols - 1)) / Float(cols))
            let pillH: Float = twoRows ? 25 : ch

            for (idx, env) in envs.enumerated() {
                let col = idx % cols
                let row = idx / cols
                let px = cx + Float(col) * (pillW + gapX)
                let py = cy + Float(row) * (pillH + gapY)
                let pRect = CGRect(x: CGFloat(px), y: CGFloat(py), width: CGFloat(pillW), height: CGFloat(pillH))
                let selected = (backdrop.environment == env)
                let hovered = isHovered(pRect)

                let envPal = env.palette(lightMode: pal.light)
                let swatchRGB = mix3(envPal.primary, envPal.accent, 0.55)
                let swatchColor = SIMD4<Float>(swatchRGB.x, swatchRGB.y, swatchRGB.z, 1.0)

                drawVisualSwatchPill(
                    ctx: ctx,
                    label: env.label,
                    swatchColor: swatchColor,
                    secondaryDot: SIMD4<Float>(envPal.bg.x, envPal.bg.y, envPal.bg.z, 1.0),
                    x: px, y: py, w: pillW, h: pillH,
                    selected: selected,
                    hovered: hovered,
                    alpha: alpha,
                    clipPx: clipPx
                )
                appendHit(pRect, .setBackdropEnvironment(env), clipBounds, .radioOption(selected: selected, groupId: "settings-bg-env"), "Backdrop Palette: \(env.label)")
            }

        case .backdropCustomActions:
            let twoRows = (ch >= 52)
            let resetLabel = "Reset defaults"
            let custLabel = "Customize with Agent"
            if twoRows {
                let custCandidate = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: 26)
                let custRect = drawHoverableQuietButton(
                    ctx: ctx, label: custLabel,
                    x: cx, y: cy, w: cw, h: 26,
                    tone: .neutral, hovered: isHovered(custCandidate),
                    opacity: alpha, clipPx: clipPx
                )
                appendHit(custRect, .customizeBackdropWithAgent, clipBounds, .button, custLabel)

                let resetY = cy + 32
                let resetCandidate = CGRect(x: CGFloat(cx), y: CGFloat(resetY), width: CGFloat(cw), height: 26)
                let resetRect = drawHoverableQuietButton(
                    ctx: ctx, label: resetLabel,
                    x: cx, y: resetY, w: cw, h: 26,
                    tone: backdrop.isCustomized ? .neutral : .subtle,
                    hovered: isHovered(resetCandidate),
                    opacity: alpha * (backdrop.isCustomized ? 1.0 : 0.72),
                    clipPx: clipPx
                )
                appendHit(resetRect, .resetBackdropDefaults, clipBounds, .button, resetLabel)
            } else {
                let resetW: Float = min(122, max(92, Float(atlas.measureWidth(text: resetLabel, role: .medium, sizePt: 11.5)) + 26))
                let gap: Float = 6
                let custW = max(96, cw - resetW - gap)
                let custCandidate = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(custW), height: CGFloat(ch))
                let custRect = drawHoverableQuietButton(
                    ctx: ctx, label: custLabel,
                    x: cx, y: cy, w: custW, h: ch,
                    tone: .neutral, hovered: isHovered(custCandidate),
                    opacity: alpha, clipPx: clipPx
                )
                appendHit(custRect, .customizeBackdropWithAgent, clipBounds, .button, custLabel)

                let resetX = cx + custW + gap
                let resetCandidate = CGRect(x: CGFloat(resetX), y: CGFloat(cy), width: CGFloat(resetW), height: CGFloat(ch))
                let resetRect = drawHoverableQuietButton(
                    ctx: ctx, label: resetLabel,
                    x: resetX, y: cy, w: resetW, h: ch,
                    tone: backdrop.isCustomized ? .neutral : .subtle,
                    hovered: isHovered(resetCandidate),
                    opacity: alpha * (backdrop.isCustomized ? 1.0 : 0.72),
                    clipPx: clipPx
                )
                appendHit(resetRect, .resetBackdropDefaults, clipBounds, .button, resetLabel)
            }

        // MARK: Companion
        case .companionEyeColor:
            let colors = LivingOrbEyeColor.allCases
            let count = Float(colors.count)
            let hitPad: Float = 3.0
            let usable = max(120, cw - hitPad * 2)
            let dotSize: Float = min(20.0, floor((usable - max(0, count - 1) * 5.0) / max(1, count)))
            let dotGap: Float = min(9.0, max(4.0, floor((usable - count * dotSize) / max(1, count - 1))))
            let totalW = count * dotSize + max(0, count - 1) * dotGap
            let startX = cx + max(hitPad, (cw - totalW) * 0.5)
            let dotY = cy + (ch - dotSize) * 0.5

            for (idx, preset) in colors.enumerated() {
                let dx = startX + Float(idx) * (dotSize + dotGap)
                let hitRect = CGRect(
                    x: CGFloat(dx - hitPad),
                    y: CGFloat(dotY - hitPad),
                    width: CGFloat(dotSize + hitPad * 2),
                    height: CGFloat(dotSize + hitPad * 2)
                )
                let selected = (preset == state.companionEyeColor)
                let hovered = isHovered(hitRect)

                if selected || hovered {
                    let ringSize = dotSize + 5.0
                    ctx.addSolidRect(
                        x: dx - 2.5, y: dotY - 2.5,
                        w: ringSize, h: ringSize,
                        radius: ringSize * 0.5,
                        fill: pal.textPrimary,
                        opacity: alpha * (selected ? 0.90 : 0.34),
                        clipPx: clipPx
                    )
                    ctx.addSolidRect(
                        x: dx - 1.0, y: dotY - 1.0,
                        w: dotSize + 2.0, h: dotSize + 2.0,
                        radius: (dotSize + 2.0) * 0.5,
                        fill: mixColor(
                            SIMD4<Float>(0.06, 0.07, 0.10, 0.96),
                            SIMD4<Float>(0.95, 0.96, 0.97, 0.96),
                            pal.light
                        ),
                        opacity: alpha,
                        clipPx: clipPx
                    )
                }
                ctx.addSolidRect(
                    x: dx, y: dotY, w: dotSize, h: dotSize,
                    radius: dotSize * 0.5,
                    fill: preset.swatchColor,
                    opacity: alpha * (selected ? 1.0 : (hovered ? 0.95 : 0.84)),
                    clipPx: clipPx
                )
                // Studio cabochon top-left catchlight
                let catchS = max(3.5, dotSize * 0.21)
                ctx.addSolidRect(
                    x: dx + dotSize * 0.23,
                    y: dotY + dotSize * 0.20,
                    w: catchS, h: catchS,
                    radius: catchS * 0.5,
                    fill: SIMD4<Float>(1, 1, 1, 0.72),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(hitRect, .setCompanionEyeColor(preset), clipBounds, .radioOption(selected: selected, groupId: "settings-eye"), "Companion Eyes: \(preset.label)")
            }

        case .companionExpressivity:
            let levels = LivingOrbExpressivity.allCases
            let selectedIdx = levels.firstIndex(of: state.companionExpressivity) ?? 1
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: levels.map(\.label),
                selectedIndex: selectedIdx,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            for (idx, r) in rects.enumerated() where idx < levels.count {
                appendHit(r, .setCompanionExpressivity(levels[idx]), clipBounds, .radioOption(selected: idx == selectedIdx, groupId: "settings-expr"), "Companion Expressivity: \(levels[idx].label)")
            }

        case .companionIdleStyle:
            let styles = LivingOrbIdleStyle.allCases
            let selectedIdx = styles.firstIndex(of: state.companionIdleStyle) ?? 0
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: styles.map(\.label),
                selectedIndex: selectedIdx,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            for (idx, r) in rects.enumerated() where idx < styles.count {
                appendHit(r, .setCompanionIdleStyle(styles[idx]), clipBounds, .radioOption(selected: idx == selectedIdx, groupId: "settings-idle"), "Companion Idle Style: \(styles[idx].label)")
            }

        // MARK: Voice
        case .voiceHoldToTalk:
            let swHit = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch)).insetBy(dx: -4, dy: -4)
            let rect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.voiceHoldToTalkEnabled,
                x: cx, y: cy, w: cw, h: ch,
                hovered: isHovered(rowRect),
                opacity: alpha,
                clipPx: clipPx,
                id: "settings-switch-voiceHoldToTalk",
                springs: state.controlSprings,
                isPressed: state.pressedPointPt.map { swHit.contains($0) } ?? false,
                reduceMotion: state.reduceMotionEnabled
            )
            appendHit(rect.insetBy(dx: -4, dy: -4), .setVoiceHoldToTalk(!state.voiceHoldToTalkEnabled), clipBounds, .switchToggle(isOn: state.voiceHoldToTalkEnabled), "Hold to Talk")

        case .voiceWakePhrase:
            let wakeSelectedIdx: Int = {
                guard state.wakeWordEnabled else { return 0 }
                let norm = state.wakePhrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if norm == "ari" || norm == "hey ari" { return 3 }
                if norm == "superspace" || norm == "super space" { return 2 }
                return 1
            }()
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Off", "Hey Space", "Superspace", "Ari"],
                selectedIndex: wakeSelectedIdx,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            if rects.count == 4 {
                appendHit(rects[0], .setVoiceWakePhrase(nil), clipBounds, .radioOption(selected: wakeSelectedIdx == 0, groupId: "settings-wake"), "Wake Phrase: Off")
                appendHit(rects[1], .setVoiceWakePhrase("Hey Space"), clipBounds, .radioOption(selected: wakeSelectedIdx == 1, groupId: "settings-wake"), "Wake Phrase: Hey Space")
                appendHit(rects[2], .setVoiceWakePhrase("Superspace"), clipBounds, .radioOption(selected: wakeSelectedIdx == 2, groupId: "settings-wake"), "Wake Phrase: Superspace")
                appendHit(rects[3], .setVoiceWakePhrase("Ari"), clipBounds, .radioOption(selected: wakeSelectedIdx == 3, groupId: "settings-wake"), "Wake Phrase: Ari")
            }

        case .voiceAutoSend:
            let swHit = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch)).insetBy(dx: -4, dy: -4)
            let rect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.voiceAutoSend,
                x: cx, y: cy, w: cw, h: ch,
                hovered: isHovered(rowRect),
                opacity: alpha,
                clipPx: clipPx,
                id: "settings-switch-voiceAutoSend",
                springs: state.controlSprings,
                isPressed: state.pressedPointPt.map { swHit.contains($0) } ?? false,
                reduceMotion: state.reduceMotionEnabled
            )
            appendHit(rect.insetBy(dx: -4, dy: -4), .setVoiceAutoSend(!state.voiceAutoSend), clipBounds, .switchToggle(isOn: state.voiceAutoSend), "Auto-send After Speaking")

        case .voiceSpokenReplies:
            let replyIdx: Int = {
                switch state.voiceReplyMode {
                case .voiceTurns: return 0
                case .always: return 1
                case .off: return 2
                }
            }()
            let rects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Voice turns", "Always", "Silent"],
                selectedIndex: replyIdx,
                amberIndex: nil,
                x: cx, y: cy, w: cw, h: ch,
                clipPx: clipPx
            )
            if rects.count == 3 {
                appendHit(rects[0], .setVoiceReplyMode(.voiceTurns), clipBounds, .radioOption(selected: replyIdx == 0, groupId: "settings-reply-mode"), "Spoken Replies: Voice turns")
                appendHit(rects[1], .setVoiceReplyMode(.always), clipBounds, .radioOption(selected: replyIdx == 1, groupId: "settings-reply-mode"), "Spoken Replies: Always")
                appendHit(rects[2], .setVoiceReplyMode(.off), clipBounds, .radioOption(selected: replyIdx == 2, groupId: "settings-reply-mode"), "Spoken Replies: Silent")
            }

        case .voicePersona:
            let personas: [VoiceReplyPersona] = [.ari, .jarvis, .alba, .marius]
            let selectedIdx = personas.firstIndex(of: state.voiceReplyPersona) ?? 0
            let twoRows = (ch >= 52)
            if twoRows {
                let segRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: personas.map(\.displayName),
                    selectedIndex: selectedIdx,
                    amberIndex: nil,
                    x: cx, y: cy, w: cw, h: 28,
                    clipPx: clipPx
                )
                for (idx, r) in segRects.enumerated() where idx < personas.count {
                    appendHit(r, .setVoiceReplyPersona(personas[idx]), clipBounds, .radioOption(selected: idx == selectedIdx, groupId: "settings-voice-persona"), "Voice Persona: \(personas[idx].displayName)")
                }
                let audW: Float = min(cw, 92)
                let audY = cy + 34
                let audCandidate = CGRect(x: CGFloat(cx), y: CGFloat(audY), width: CGFloat(audW), height: 26)
                let audRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Audition",
                    x: cx, y: audY, w: audW, h: 26,
                    tone: .neutral,
                    hovered: isHovered(audCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(audRect, .auditionVoicePersona(state.voiceReplyPersona), clipBounds, .button, "Audition Voice: \(state.voiceReplyPersona.displayName)")
            } else {
                let audW: Float = 72
                let gap: Float = 6
                let segW = max(140, cw - audW - gap)
                let segRects = UIPrimitives.drawSegmentedControl(
                    ctx: ctx,
                    labels: personas.map(\.displayName),
                    selectedIndex: selectedIdx,
                    amberIndex: nil,
                    x: cx, y: cy, w: segW, h: ch,
                    clipPx: clipPx
                )
                for (idx, r) in segRects.enumerated() where idx < personas.count {
                    appendHit(r, .setVoiceReplyPersona(personas[idx]), clipBounds, .radioOption(selected: idx == selectedIdx, groupId: "settings-voice-persona"), "Voice Persona: \(personas[idx].displayName)")
                }
                let audX = cx + segW + gap
                let audCandidate = CGRect(x: CGFloat(audX), y: CGFloat(cy), width: CGFloat(audW), height: CGFloat(ch))
                let audRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Audition",
                    x: audX, y: cy, w: audW, h: ch,
                    tone: .neutral,
                    hovered: isHovered(audCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                appendHit(audRect, .auditionVoicePersona(state.voiceReplyPersona), clipBounds, .button, "Audition Voice: \(state.voiceReplyPersona.displayName)")
            }

        // MARK: Safety & Host
        case .hostConnection:
            let dotSize: Float = 6
            let dotGap: Float = 8
            let btnW = max(96, cw - dotSize - dotGap)
            ctx.addSolidRect(
                x: cx,
                y: cy + (ch - dotSize) * 0.5,
                w: dotSize,
                h: dotSize,
                radius: dotSize * 0.5,
                fill: state.connected ? pal.goodGreen : pal.warnAmber,
                opacity: alpha * 0.96,
                clipPx: clipPx
            )
            let btnX = cx + dotSize + dotGap
            let btnCandidate = CGRect(x: CGFloat(btnX), y: CGFloat(cy), width: CGFloat(btnW), height: CGFloat(ch))
            let pairRect = drawHoverableQuietButton(
                ctx: ctx,
                label: "Pair / Switch Host",
                x: btnX, y: cy, w: btnW, h: ch,
                tone: .neutral,
                hovered: isHovered(btnCandidate),
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(pairRect, .openPairing, clipBounds, .button, "Pair / Switch Host")

        case .hostProfiles:
            var py = cy
            // Row 1: Configured Claude & Codex profile chips (clicking unready triggers Terminal login)
            let namedProfiles = state.startOptions.profiles.filter {
                ProfileOptionModel.backendSupportsNamedProfiles($0.normalizedBackend)
            }
            if !namedProfiles.isEmpty {
                var px = cx
                for p in namedProfiles.prefix(8) {
                    let prefix = p.normalizedBackend == "codex" ? "Codex" : "Claude"
                    let chipLabel = p.ready ? "\(prefix): \(p.displayLabel)" : "\(prefix): \(p.displayLabel) · Login"
                    let availW = (cx + cw) - px
                    if availW < 52 { break }
                    let chipRect: CGRect
                    if p.ready {
                        chipRect = UIPrimitives.drawQuietChip(
                            ctx: ctx,
                            label: chipLabel,
                            x: px, y: py,
                            maxW: min(168, availW),
                            selected: false,
                            amberAccent: false,
                            clipPx: clipPx
                        )
                    } else {
                        let btnW = min(min(184, availW), Float(atlas.measureWidth(text: chipLabel, role: .medium, sizePt: 11.2)) + 18)
                        chipRect = UIPrimitives.drawQuietButton(
                            ctx: ctx,
                            label: chipLabel,
                            x: px, y: py, w: btnW, h: 24,
                            tone: .amber,
                            opacity: alpha,
                            fontSizePt: 11.2,
                            clipPx: clipPx
                        )
                        appendHit(
                            chipRect,
                            .openSettingsProfileLogin(name: p.name, backend: p.normalizedBackend),
                            clipBounds,
                            .button,
                            "Open login for \(prefix) profile \(p.displayLabel)"
                        )
                    }
                    px += Float(chipRect.width) + 6
                }
                py += 30
            }

            // Row 2: Inline Claude | Codex backend selector + borderless profile name well + Add CTA
            let segW: Float = min(132, cw * 0.42)
            let selectedBackendIdx = (state.settingsNewProfileBackend.lowercased() == "codex") ? 1 : 0
            let segRects = UIPrimitives.drawSegmentedControl(
                ctx: ctx,
                labels: ["Claude", "Codex"],
                selectedIndex: selectedBackendIdx,
                amberIndex: nil,
                x: cx, y: py, w: segW, h: 28,
                clipPx: clipPx
            )
            if segRects.count == 2 {
                appendHit(segRects[0], .selectSettingsNewProfileBackend("claude"), clipBounds, .radioOption(selected: selectedBackendIdx == 0, groupId: "settings-prof-backend"), "Claude profile backend")
                appendHit(segRects[1], .selectSettingsNewProfileBackend("codex"), clipBounds, .radioOption(selected: selectedBackendIdx == 1, groupId: "settings-prof-backend"), "Codex profile backend")
            }

            let stacked = (cw < 340)
            let inputX: Float = stacked ? cx : (cx + segW + 8)
            let inputY: Float = stacked ? (py + 32) : py
            let addW: Float = 54
            let inputW: Float = max(60, (cx + cw) - inputX - addW - 6)
            let inputRect = CGRect(x: CGFloat(inputX), y: CGFloat(inputY), width: CGFloat(inputW), height: 28)
            UIPrimitives.drawTextWell(
                ctx: ctx,
                x: inputX, y: inputY, w: inputW, h: 28,
                focused: state.settingsNewProfileFocused,
                radius: 8,
                clipPx: clipPx
            )
            let draftName = state.settingsNewProfileEditor.text
            let textPadX: Float = 9
            let textRectPt = CGRect(x: CGFloat(inputX + textPadX), y: CGFloat(inputY + 6), width: CGFloat(max(24, inputW - textPadX * 2)), height: 16)
            let placeholder = selectedBackendIdx == 1 ? "codex-profile" : "claude-profile"
            let pr = TextEditorRenderer.renderSingleLine(
                ctx: ctx,
                editor: state.settingsNewProfileEditor,
                textRectPt: textRectPt,
                placeholder: placeholder,
                placeholderColor: pal.textMuted,
                placeholderOpacity: alpha * 0.62,
                textColor: pal.textPrimary,
                textOpacity: alpha * 0.96,
                focused: state.settingsNewProfileFocused,
                caretBlinkVisible: state.caretBlinkVisible,
                role: .mono,
                fontSizePt: 11.2,
                outerClipPx: clipPx
            )
            ctx.secondaryTextFields.append(RenderedSecondaryTextField(
                id: .settingsNewProfileName,
                kind: .standard,
                title: "New profile name",
                placeholder: placeholder,
                frameRectPt: inputRect,
                textRectPt: textRectPt,
                caretRectPt: pr.caretRectPt,
                role: .mono,
                fontSizePt: 11.2,
                lineHeightPt: 16.0,
                isMultiline: false,
                scrollX: pr.clampedScrollX,
                scrollY: 0
            ))
            appendHit(inputRect, .focusSettingsNewProfileName, clipBounds, .button, "New profile name")

            let canAdd = !state.settingsNewProfileSubmitting && !draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let addX = inputX + inputW + 6
            let addRect = UIPrimitives.drawPrimaryButton(
                ctx: ctx,
                label: state.settingsNewProfileSubmitting ? "…" : "Add",
                x: addX, y: inputY, w: addW, h: 28,
                enabled: canAdd,
                opacity: alpha,
                clipPx: clipPx
            )
            if canAdd {
                appendHit(addRect, .submitSettingsNewProfile, clipBounds, .button, "Create \(selectedBackendIdx == 1 ? "Codex" : "Claude") profile")
            }

        case .hostQuotaUsage:
            let isCompactTouch = (cw < 420 || state.isCompactPhoneLayout || !state.supportsLocalDesktopPreviews)
            if state.providerQuotas.isEmpty {
                let btnCandidate = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch))
                let refRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Refresh",
                    x: cx, y: cy, w: cw, h: ch,
                    tone: .neutral,
                    hovered: isHovered(btnCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                let refHitRect = isCompactTouch ? refRect.insetBy(dx: 0, dy: -8) : refRect
                appendHit(refHitRect, .refreshProfilesAndQuota, clipBounds, .button, "Refresh quota usage")
            } else {
                var qy = cy
                // Subtle always-available Refresh button in top-right of Usage & pace (>= 44pt touch hit on compact/iPhone)
                let refW: Float = 66
                let refH: Float = 22
                let refX = cx + cw - refW
                let refCandidate = CGRect(x: CGFloat(refX), y: CGFloat(qy - 2), width: CGFloat(refW), height: CGFloat(refH))
                let refRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: "Refresh",
                    x: refX, y: qy - 2, w: refW, h: refH,
                    tone: .subtle,
                    hovered: isHovered(refCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
                let refHitRect = isCompactTouch ? refRect.insetBy(dx: -4, dy: -11) : refRect
                appendHit(refHitRect, .refreshProfilesAndQuota, clipBounds, .button, "Refresh quota usage")

                for (pIdx, q) in state.providerQuotas.enumerated() {
                    if pIdx > 0 { qy += 6 }
                    let labelMaxW = (pIdx == 0) ? max(60, cw - refW - 8) : cw
                    ctx.drawLine(
                        atlas.truncateSingleLine(text: q.displayLabel, role: .semibold, sizePt: 11.4, maxWidthPt: CGFloat(labelMaxW)),
                        x: cx, y: qy,
                        role: .semibold, sizePt: 11.4,
                        color: pal.textPrimary, opacity: alpha * 0.94,
                        clipPx: clipPx
                    )
                    qy += 17
                    let wins: [QuotaWindowModel] = q.windows.isEmpty
                        ? [QuotaWindowModel(label: "Usage", remainingPercent: q.remainingPercent, resetsAt: q.resetsAt, status: q.status)]
                        : Array(q.windows.prefix(3))
                    for win in wins {
                        let usedH = UIPrimitives.drawQuotaWindowBar(
                            ctx: ctx,
                            window: win,
                            x: cx, y: qy, width: cw,
                            opacity: alpha, clipPx: clipPx
                        )
                        qy += usedH + 4
                    }
                }
            }

        case .hostDesktopPermissions:
            let btnCandidate = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch))
            let permRect = drawHoverableQuietButton(
                ctx: ctx,
                label: "Desktop Permissions…",
                x: cx, y: cy, w: cw, h: ch,
                tone: .neutral,
                hovered: isHovered(btnCandidate),
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(permRect, .openDesktopPermissions, clipBounds, .button, "Desktop Permissions…")

        case .hostAllowDesktopMode:
            let swHit = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch)).insetBy(dx: -4, dy: -4)
            let rect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.allowDesktopMode,
                x: cx, y: cy, w: cw, h: ch,
                hovered: isHovered(rowRect),
                opacity: alpha,
                clipPx: clipPx,
                id: "settings-switch-hostAllowDesktopMode",
                springs: state.controlSprings,
                isPressed: state.pressedPointPt.map { swHit.contains($0) } ?? false,
                reduceMotion: state.reduceMotionEnabled
            )
            appendHit(
                rect.insetBy(dx: -4, dy: -4),
                .setAllowDesktopMode(!state.allowDesktopMode),
                clipBounds,
                .switchToggle(isOn: state.allowDesktopMode),
                "Allow Desktop Mode"
            )

        case .hostMLXPointer:
            let swHit = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch)).insetBy(dx: -4, dy: -4)
            let rect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.mlxPointerEnabled,
                x: cx, y: cy, w: cw, h: ch,
                hovered: isHovered(rowRect),
                opacity: alpha,
                clipPx: clipPx,
                id: "settings-switch-hostMLXPointer",
                springs: state.controlSprings,
                isPressed: state.pressedPointPt.map { swHit.contains($0) } ?? false,
                reduceMotion: state.reduceMotionEnabled
            )
            appendHit(
                rect.insetBy(dx: -4, dy: -4),
                .setMLXPointerEnabled(!state.mlxPointerEnabled),
                clipBounds,
                .switchToggle(isOn: state.mlxPointerEnabled),
                "Local MLX pointer (loopback)"
            )

        case .hostPrivacy:
            let dotSize: Float = 5.5
            let label = "Private"
            let lblW = Float(atlas.measureWidth(text: label, role: .medium, sizePt: 11.2))
            let totalW = dotSize + 6 + lblW
            let startX = cx + max(0, cw - totalW)
            ctx.addSolidRect(
                x: startX,
                y: cy + (ch - dotSize) * 0.5,
                w: dotSize,
                h: dotSize,
                radius: dotSize * 0.5,
                fill: pal.goodGreen,
                opacity: alpha * 0.88,
                clipPx: clipPx
            )
            ctx.drawLine(
                label,
                x: startX + dotSize + 6,
                y: cy + (ch - 13.4) * 0.5,
                role: .medium,
                sizePt: 11.2,
                color: pal.textMuted,
                opacity: alpha * 0.88,
                clipPx: clipPx
            )

        // MARK: Advanced
        case .advancedHud:
            let swHit = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch)).insetBy(dx: -4, dy: -4)
            let rect = UIPrimitives.drawToggleSwitch(
                ctx: ctx,
                isOn: state.showHud,
                x: cx, y: cy, w: cw, h: ch,
                hovered: isHovered(rowRect),
                opacity: alpha,
                clipPx: clipPx,
                id: "settings-switch-advancedHud",
                springs: state.controlSprings,
                isPressed: state.pressedPointPt.map { swHit.contains($0) } ?? false,
                reduceMotion: state.reduceMotionEnabled
            )
            appendHit(rect.insetBy(dx: -4, dy: -4), .toggleHud, clipBounds, .switchToggle(isOn: state.showHud), "120Hz HUD")

        case .advancedOSR:
            let dotSize: Float = 6
            let dotGap: Float = 8
            let btnW = max(78, cw - dotSize - dotGap)
            ctx.addSolidRect(
                x: cx,
                y: cy + (ch - dotSize) * 0.5,
                w: dotSize,
                h: dotSize,
                radius: dotSize * 0.5,
                fill: osrRunning ? pal.goodGreen : pal.textMuted,
                opacity: alpha * (osrRunning ? 0.95 : 0.48),
                clipPx: clipPx
            )
            let btnX = cx + dotSize + dotGap
            let btnLabel = osrRunning ? "Sleep OSR" : "Open Preview"
            let btnCandidate = CGRect(x: CGFloat(btnX), y: CGFloat(cy), width: CGFloat(btnW), height: CGFloat(ch))
            let osrRect = drawHoverableQuietButton(
                ctx: ctx,
                label: btnLabel,
                x: btnX, y: cy, w: btnW, h: ch,
                tone: osrRunning ? .danger : .neutral,
                hovered: isHovered(btnCandidate),
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(osrRect, osrRunning ? .shutdownOSR : .toggleSlot(.web), clipBounds, .button, btnLabel)

        case .advancedStressTest:
            let isStressActive = (state.activeSessionId == StressTestFixtures.sessionId)
            let btnLabel = isStressActive ? "Reload 200t" : "Load 200t"
            let btnCandidate = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch))
            let stressRect = drawHoverableQuietButton(
                ctx: ctx,
                label: btnLabel,
                x: cx, y: cy, w: cw, h: ch,
                tone: .neutral,
                hovered: isHovered(btnCandidate),
                opacity: alpha,
                clipPx: clipPx
            )
            appendHit(stressRect, .loadStressTest, clipBounds, .button, btnLabel)

        case .debugParkPreferences:
            let isParked = state.preferencesParked
            let btnLabel = isParked ? "Unpark preferences" : "Park preferences"
            let btnCandidate = CGRect(x: CGFloat(cx), y: CGFloat(cy), width: CGFloat(cw), height: CGFloat(ch))
            let parkRect: CGRect
            if isParked {
                parkRect = UIPrimitives.drawPrimaryButton(
                    ctx: ctx,
                    label: btnLabel,
                    x: cx, y: cy, w: cw, h: ch,
                    enabled: true,
                    opacity: isHovered(btnCandidate) ? min(1.0, alpha * 1.0) : alpha * 0.94,
                    clipPx: clipPx
                )
            } else {
                parkRect = drawHoverableQuietButton(
                    ctx: ctx,
                    label: btnLabel,
                    x: cx, y: cy, w: cw, h: ch,
                    tone: .neutral,
                    hovered: isHovered(btnCandidate),
                    opacity: alpha,
                    clipPx: clipPx
                )
            }
            appendHit(parkRect, .toggleParkPreferences, clipBounds, .button, btnLabel)
        }
    }

    // MARK: - Quiet Visual Helpers

    private static func drawVisualSwatchPill(
        ctx: RenderContext,
        label: String,
        swatchColor: SIMD4<Float>,
        secondaryDot: SIMD4<Float>?,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        selected: Bool,
        hovered: Bool,
        alpha: Float,
        clipPx: SIMD4<Float>
    ) {
        let pal = ctx.pal
        let fill: SIMD4<Float>
        if selected {
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.14),
                SIMD4<Float>(1, 1, 1, 0.94),
                pal.light
            )
        } else if hovered {
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.085),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.078),
                pal.light
            )
        } else {
            fill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.048),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.045),
                pal.light
            )
        }

        ctx.addSolidRect(
            x: x, y: y, w: w, h: h,
            radius: 8,
            fill: fill,
            border: .zero,
            borderWidth: 0,
            opacity: alpha,
            clipPx: clipPx
        )

        let dotSize: Float = 10
        let dotX = x + 7
        let dotY = y + (h - dotSize) * 0.5
        if let sec = secondaryDot {
            ctx.addSolidRect(
                x: dotX - 1, y: dotY - 1, w: dotSize + 2, h: dotSize + 2,
                radius: (dotSize + 2) * 0.5,
                fill: sec,
                border: .zero,
                borderWidth: 0,
                opacity: alpha * 0.92,
                clipPx: clipPx
            )
        }
        let swatchLuma = swatchColor.x * 0.299 + swatchColor.y * 0.587 + swatchColor.z * 0.114
        let needsRim = (secondaryDot == nil && swatchLuma < 0.28)
        ctx.addSolidRect(
            x: dotX, y: dotY, w: dotSize, h: dotSize,
            radius: dotSize * 0.5,
            fill: swatchColor,
            border: needsRim ? SIMD4<Float>(1, 1, 1, 0.36) : .zero,
            borderWidth: needsRim ? 0.9 : 0,
            opacity: alpha * 0.98,
            clipPx: clipPx
        )
        // Subtle specular glint on swatch bead
        ctx.addSolidRect(
            x: dotX + 2.2, y: dotY + 2.0, w: 2.8, h: 2.8,
            radius: 1.4,
            fill: SIMD4<Float>(1, 1, 1, 0.65),
            opacity: alpha,
            clipPx: clipPx
        )

        let role: FontRole = selected ? .semibold : .medium
        let textX = dotX + dotSize + 5
        let maxTextW = CGFloat(max(12, w - (textX - x) - 6))
        let fitted = ctx.atlas.truncateSingleLine(text: label, role: role, sizePt: 11.0, maxWidthPt: maxTextW)
        ctx.drawLine(
            fitted,
            x: textX,
            y: y + (h - 13.2) * 0.5,
            role: role,
            sizePt: 11.0,
            color: selected ? pal.skyTextPrimary : pal.skyTextMuted,
            opacity: alpha * (selected ? 0.98 : 0.88),
            clipPx: clipPx
        )
    }

    @discardableResult
    private static func drawHoverableQuietButton(
        ctx: RenderContext,
        label: String,
        x: Float,
        y: Float,
        w: Float,
        h: Float,
        tone: ButtonTone,
        hovered: Bool,
        opacity: Float,
        clipPx: SIMD4<Float>
    ) -> CGRect {
        if hovered {
            let hoverFill = mixColor(
                SIMD4<Float>(1, 1, 1, 0.055),
                SIMD4<Float>(0.07, 0.07, 0.08, 0.048),
                ctx.pal.light
            )
            ctx.addSolidRect(
                x: x, y: y, w: w, h: h,
                radius: 8, fill: hoverFill,
                border: .zero, borderWidth: 0,
                opacity: opacity, clipPx: clipPx
            )
        }
        return UIPrimitives.drawQuietButton(
            ctx: ctx,
            label: label,
            x: x, y: y, w: w, h: h,
            tone: tone,
            clipPx: clipPx
        )
    }

    @inline(__always)
    private static func mix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
        a + (b - a) * t
    }

    private static func permissionModeIndex(for mode: String) -> Int {
        switch mode {
        case "super", "bypassPermissions": return 0
        case "auto": return 1
        case "default": return 2
        case "plan": return 3
        default: return -1 // e.g. "acceptEdits" — never understate privileges by highlighting "Ask"
        }
    }
}
