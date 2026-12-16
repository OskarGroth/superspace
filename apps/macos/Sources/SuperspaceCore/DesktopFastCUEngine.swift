import Foundation

// MARK: - Unified FastCU Candidate Schema, Catalog & Streaming WhenbigPolicy (Pure Swift)
//
// Adopts OpenDive's proven 3-stage architecture (`Earlybird/Streaming STT` -> `BiencWhen`
// semantic bi-encoder & gate -> single-pass 2B decision picker with `@not_yet` / `@hand_off`
// / `@none`) on 100% Apache 2.0 / MIT models (`all-MiniLM-L6-v2` + `Valen-Decision-1.5-2B`)
// while unconditionally enforcing every `AGENTS.md` Hard Limit (`DesktopTargetDenylist`,
// `final`-tier confirmation gate, secure-input refusal, and `DesktopSelfImmunity`).

public enum DesktopFastSpecials {
    public static let notYet = "@not_yet"
    public static let handOff = "@hand_off"
    public static let none = "@none"
    public static let all: [String] = [notYet, handOff, none]

    public static let criteriaText: [String: String] = [
        notYet: "Wait — the speaker has not finished enough of the command yet",
        handOff: "Hand off to Ari — conversational question, reasoning, coding, or missing control",
        none: "Do nothing — room chatter, filler, cancellation, or trailing pleasantry"
    ]

    public static func isSpecial(_ id: String) -> Bool {
        id == notYet || id == handOff || id == none
    }
}

public enum DesktopFastCandidateKind: String, Codable, Equatable, Sendable {
    case element
    case menu
    case app
    case tab
    case system
    case route
}

public enum DesktopFastActionTier: String, Codable, Equatable, Sendable {
    /// Read-only navigation, focus, or view change.
    case look
    /// Reversible state change (toggle, typing, tab switch, media/volume).
    case change
    /// High-consequence / destructive / outbound action — ALWAYS requires Touch ID / explicit confirmation!
    case final
}

public struct DesktopMenuItemInfo: Codable, Equatable, Sendable {
    public let path: [String]
    public let title: String
    public let shortcut: String?
    public let enabled: Bool

    public init(path: [String], title: String, shortcut: String? = nil, enabled: Bool = true) {
        self.path = path
        self.title = title
        self.shortcut = shortcut
        self.enabled = enabled
    }
}

public struct DesktopInstalledAppInfo: Codable, Equatable, Sendable {
    public let name: String
    public let bundleId: String
    public let path: String
    public let running: Bool

    public init(name: String, bundleId: String, path: String, running: Bool) {
        self.name = name
        self.bundleId = bundleId
        self.path = path
        self.running = running
    }
}

/// Unified typed desktop candidate scored identically by Stage 2 (`BiencWhen`) and Stage 3 (`Valen-2B`).
public struct DesktopFastCandidate: Codable, Equatable, Sendable {
    public let id: String
    public let kind: DesktopFastCandidateKind
    public let title: String
    public let detail: String
    public let role: String?
    public let tier: DesktopFastActionTier
    public let slots: [String]
    public let elementRef: Int?
    public let menuPath: [String]?
    public let bundleId: String?
    public let shortcut: String?

    public init(
        id: String,
        kind: DesktopFastCandidateKind,
        title: String,
        detail: String = "",
        role: String? = nil,
        tier: DesktopFastActionTier = .look,
        slots: [String] = [],
        elementRef: Int? = nil,
        menuPath: [String]? = nil,
        bundleId: String? = nil,
        shortcut: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.role = role
        self.tier = tier
        self.slots = slots
        self.elementRef = elementRef
        self.menuPath = menuPath
        self.bundleId = bundleId
        self.shortcut = shortcut
    }

    public var takesFreeText: Bool { !slots.isEmpty }

    /// Canonical 1-line text representation shared identically across training, BiencWhen, and Valen-2B.
    public func render() -> String {
        let cleanTitle = DesktopAXShortlister.sanitizeLabel(title, maxChars: 64)
        let cleanDetail = DesktopAXShortlister.sanitizeLabel(detail, maxChars: 48)
        let suffix = cleanDetail.isEmpty ? "" : " (\(cleanDetail))"
        switch kind {
        case .element:
            let roleShort: String
            if let role, !role.isEmpty {
                switch role {
                case "AXImage", "AXStaticText", "AXGroup", "AXLayoutItem":
                    roleShort = "Item"
                default:
                    roleShort = role.hasPrefix("AX") ? String(role.dropFirst(2)) : role
                }
            } else {
                roleShort = "Control"
            }
            return "\(roleShort): \(cleanTitle)\(suffix)"
        case .menu:
            return "Menu: \(cleanTitle)\(suffix)"
        case .app:
            return "App: \(cleanTitle)\(suffix)"
        case .tab:
            return "Tab: \(cleanTitle)\(suffix)"
        case .system:
            return "System: \(cleanTitle)\(suffix)"
        case .route:
            let slotStr = slots.isEmpty ? "" : " [\(slots.joined(separator: ", "))]"
            return "Route: \(cleanTitle)\(slotStr)\(suffix)"
        }
    }
}

// MARK: - Unified Candidate Catalog Builder

public enum DesktopFastCandidateCatalog {
    private static let browserBundleIds: Set<String> = [
        "com.apple.safari",
        "com.apple.safaritechnologypreview",
        "com.google.chrome",
        "com.google.chrome.canary",
        "org.chromium.chromium",
        "company.thebrowser.browser",
        "company.thebrowser.dia",
        "com.brave.browser",
        "org.mozilla.firefox",
        "com.microsoft.edgemac",
        "com.kagi.kagimacos"
    ]

    private static let browserNames: Set<String> = [
        "safari", "google chrome", "chrome", "arc", "dia", "brave browser", "firefox", "microsoft edge", "orion"
    ]

    private static let nonBrowserTabbedBundleIds: Set<String> = [
        "com.apple.finder",
        "com.apple.terminal",
        "com.mitchellh.ghostty",
        "com.googlecode.iterm2",
        "com.apple.dt.xcode",
        "com.apple.preview"
    ]

    public static func isTabbedNonBrowser(bundleId: String?) -> Bool {
        guard let bid = bundleId?.lowercased() else { return false }
        return nonBrowserTabbedBundleIds.contains(bid)
    }

    private static let finalTierWords: Set<String> = [
        "delete", "trash", "remove", "erase", "destroy", "empty",
        "send", "resend", "forward", "post", "publish", "submit", "confirm",
        "pay", "buy", "purchase", "checkout", "transfer", "wire", "subscribe", "donate",
        "quit", "shutdown", "shut down", "restart", "logout", "log out", "sign out"
    ]

    public static func isBrowser(appName: String, bundleId: String?) -> Bool {
        if let bid = bundleId?.lowercased(), browserBundleIds.contains(bid) { return true }
        return browserNames.contains(appName.lowercased())
    }

    public static func classifyTier(label: String, defaultTier: DesktopFastActionTier = .change) -> DesktopFastActionTier {
        let lower = label.lowercased()
        let tokens = Set(DesktopAXShortlister.tokenize(lower))
        for w in finalTierWords {
            if w.contains(" ") {
                if lower.contains(w) { return .final }
            } else if tokens.contains(w) {
                return .final
            }
        }
        return defaultTier
    }

    public static let systemCandidates: [DesktopFastCandidate] = [
        DesktopFastCandidate(id: "sys:cursor_center", kind: .system, title: "Move cursor to center", detail: "center pointer on screen", tier: .look),
        DesktopFastCandidate(id: "sys:scroll_down", kind: .system, title: "Scroll down", detail: "page down", tier: .look),
        DesktopFastCandidate(id: "sys:scroll_up", kind: .system, title: "Scroll up", detail: "page up", tier: .look),
        DesktopFastCandidate(id: "sys:go_back", kind: .system, title: "Go back", detail: "previous page", tier: .look, shortcut: "cmd+["),
        DesktopFastCandidate(id: "sys:go_forward", kind: .system, title: "Go forward", detail: "next page", tier: .look, shortcut: "cmd+]"),
        DesktopFastCandidate(id: "sys:zoom_in", kind: .system, title: "Zoom in", detail: "bigger text", tier: .look, shortcut: "cmd+plus"),
        DesktopFastCandidate(id: "sys:zoom_out", kind: .system, title: "Zoom out", detail: "smaller text", tier: .look, shortcut: "cmd+minus"),
        DesktopFastCandidate(id: "sys:volume_up", kind: .system, title: "Volume up", detail: "louder", tier: .change),
        DesktopFastCandidate(id: "sys:volume_down", kind: .system, title: "Volume down", detail: "quieter", tier: .change),
        DesktopFastCandidate(id: "sys:mute", kind: .system, title: "Mute or unmute sound", detail: "toggle audio", tier: .change),
        DesktopFastCandidate(id: "sys:brightness_up", kind: .system, title: "Display brightness up", detail: "brighter screen", tier: .change),
        DesktopFastCandidate(id: "sys:brightness_down", kind: .system, title: "Display brightness down", detail: "dimmer screen", tier: .change),
        DesktopFastCandidate(id: "sys:play_pause", kind: .system, title: "Play or pause media", detail: "music, video", tier: .change),
        DesktopFastCandidate(id: "sys:next_track", kind: .system, title: "Next track", detail: "skip song", tier: .change),
        DesktopFastCandidate(id: "sys:previous_track", kind: .system, title: "Previous track", detail: "go back a song", tier: .change),
        DesktopFastCandidate(id: "sys:dark_mode", kind: .system, title: "Turn dark mode on or off", detail: "light mode, appearance", tier: .change),
        DesktopFastCandidate(id: "sys:mission_control", kind: .system, title: "Mission Control", detail: "show all windows and spaces", tier: .look),
        DesktopFastCandidate(id: "sys:spotlight", kind: .system, title: "Spotlight search", detail: "cmd-space", tier: .look),
        DesktopFastCandidate(id: "sys:switch_app", kind: .system, title: "Switch to previous app", detail: "cmd-tab", tier: .look, shortcut: "cmd+tab"),
        DesktopFastCandidate(id: "sys:minimize", kind: .system, title: "Minimize window", detail: "minimize current window", tier: .change, shortcut: "cmd+m"),
        DesktopFastCandidate(id: "sys:hide_app", kind: .system, title: "Hide app", detail: "hide current application", tier: .change, shortcut: "cmd+h"),
        DesktopFastCandidate(id: "sys:fullscreen", kind: .system, title: "Toggle full screen", detail: "enter or exit full screen", tier: .change, shortcut: "ctrl+cmd+f"),
        DesktopFastCandidate(id: "sys:close_window", kind: .system, title: "Close window", detail: "close current window", tier: .change, shortcut: "cmd+w"),
        DesktopFastCandidate(id: "sys:new_window", kind: .system, title: "New window", detail: "open new window", tier: .change, shortcut: "cmd+n"),
        DesktopFastCandidate(id: "sys:app_settings", kind: .system, title: "App settings", detail: "open preferences or settings", tier: .look, shortcut: "cmd+,"),
        DesktopFastCandidate(id: "sys:copy", kind: .system, title: "Copy selection", detail: "cmd-c", tier: .look, shortcut: "cmd+c"),
        DesktopFastCandidate(id: "sys:paste", kind: .system, title: "Paste clipboard", detail: "cmd-v", tier: .change, shortcut: "cmd+v"),
        DesktopFastCandidate(id: "sys:cut", kind: .system, title: "Cut selection", detail: "cmd-x", tier: .change, shortcut: "cmd+x"),
        DesktopFastCandidate(id: "sys:select_all", kind: .system, title: "Select all", detail: "cmd-a", tier: .look, shortcut: "cmd+a"),
        DesktopFastCandidate(id: "sys:undo", kind: .system, title: "Undo", detail: "cmd-z", tier: .change, shortcut: "cmd+z"),
        DesktopFastCandidate(id: "sys:redo", kind: .system, title: "Redo", detail: "shift-cmd-z", tier: .change, shortcut: "shift+cmd+z"),
        DesktopFastCandidate(id: "sys:save", kind: .system, title: "Save", detail: "cmd-s", tier: .change, shortcut: "cmd+s"),
        DesktopFastCandidate(id: "sys:press_return", kind: .system, title: "Press Return or Enter", detail: "hit enter key, return key", tier: .change, shortcut: "return"),
        DesktopFastCandidate(id: "sys:press_escape", kind: .system, title: "Press Escape", detail: "cancel, dismiss dialog", tier: .look, shortcut: "escape"),
        DesktopFastCandidate(id: "sys:press_tab", kind: .system, title: "Press Tab", detail: "next field", tier: .look, shortcut: "tab"),
        DesktopFastCandidate(id: "sys:backspace", kind: .system, title: "Press Backspace", detail: "delete previous character", tier: .change, shortcut: "delete")
    ]

    public static let browserTabCandidates: [DesktopFastCandidate] = [
        DesktopFastCandidate(id: "tab:first", kind: .tab, title: "First tab", detail: "tab 1", tier: .look, shortcut: "cmd+1"),
        DesktopFastCandidate(id: "tab:second", kind: .tab, title: "Second tab", detail: "tab 2", tier: .look, shortcut: "cmd+2"),
        DesktopFastCandidate(id: "tab:third", kind: .tab, title: "Third tab", detail: "tab 3", tier: .look, shortcut: "cmd+3"),
        DesktopFastCandidate(id: "tab:fourth", kind: .tab, title: "Fourth tab", detail: "tab 4", tier: .look, shortcut: "cmd+4"),
        DesktopFastCandidate(id: "tab:fifth", kind: .tab, title: "Fifth tab", detail: "tab 5", tier: .look, shortcut: "cmd+5"),
        DesktopFastCandidate(id: "tab:last", kind: .tab, title: "Last tab", detail: "final tab in browser", tier: .look, shortcut: "cmd+9"),
        DesktopFastCandidate(id: "tab:next", kind: .tab, title: "Next tab", detail: "right tab", tier: .look, shortcut: "ctrl+tab"),
        DesktopFastCandidate(id: "tab:previous", kind: .tab, title: "Previous tab", detail: "left tab", tier: .look, shortcut: "ctrl+shift+tab"),
        DesktopFastCandidate(id: "tab:new", kind: .tab, title: "New tab", detail: "open new browser tab", tier: .change, shortcut: "cmd+t"),
        DesktopFastCandidate(id: "tab:close", kind: .tab, title: "Close tab", detail: "close current tab", tier: .change, shortcut: "cmd+w"),
        DesktopFastCandidate(id: "tab:reload", kind: .tab, title: "Reload page", detail: "refresh browser", tier: .look, shortcut: "cmd+r"),
        DesktopFastCandidate(id: "tab:address_bar", kind: .tab, title: "Focus address bar", detail: "location bar", tier: .look, shortcut: "cmd+l")
    ]

    public static let globalRouteCandidates: [DesktopFastCandidate] = [
        DesktopFastCandidate(id: "route:page.search", kind: .route, title: "Search or filter in current app", detail: "find text in page or app", tier: .look, slots: ["query"]),
        DesktopFastCandidate(id: "route:web.search", kind: .route, title: "Search the web", detail: "google search in browser", tier: .look, slots: ["query"]),
        DesktopFastCandidate(id: "route:web.open", kind: .route, title: "Open website", detail: "go to url or domain", tier: .look, slots: ["url"]),
        DesktopFastCandidate(id: "route:type", kind: .route, title: "Type text", detail: "dictate into focused field", tier: .change, slots: ["text"])
    ]

    private static let containerRoles: Set<String> = [
        "AXApplication", "AXWindow", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXWebArea"
    ]

    private static let positionalItemRoles: Set<String> = [
        "AXCell", "AXRow", "AXOutlineRow", "AXLayoutItem", "AXGroup"
    ]

    private static func ordinalItemLabel(_ index: Int) -> String {
        switch index {
        case 1: return "first item"
        case 2: return "second item"
        case 3: return "third item"
        case 4: return "fourth item"
        case 5: return "fifth item"
        default: return "item \(index)"
        }
    }

    /// Builds a deduplicated, safety-filtered unified candidate list for the live screen.
    public static func buildCandidates(
        appName: String,
        bundleId: String?,
        elements: [DesktopElementInfo],
        menus: [DesktopMenuItemInfo],
        installedApps: [DesktopInstalledAppInfo],
        maxElements: Int = 180,
        maxMenus: Int = 80
    ) -> [DesktopFastCandidate] {
        var out: [DesktopFastCandidate] = []
        out.reserveCapacity(min(elements.count, maxElements) + min(menus.count, maxMenus) + installedApps.count + 40)

        // 1. Live on-screen AX controls (excluding containers, secure fields, window traffic-light chrome
        //    covered by systemCandidates, denylisted security extensions like 1Password, and prompt injections).
        //    Also includes clickable SwiftUI/AppKit grid cards (labeled AXGroup, AXLayoutItem, AXImage, and
        //    short clickable-sized AXStaticText labels) so apps like Backdrop expose selectable items!
        let trafficLightLabels: Set<String> = [
            "minimize", "zoom", "full screen", "close",
            "this button also has an action to zoom the window"
        ]
        var seenEl = Set<String>()
        var seenPrimaryTitles = Set<String>()
        var elCount = 0
        var secondaryItemCount = 0
        let maxSecondaryItems = 50
        var positionalItemIndex = 0
        let maxPositionalItems = 12

        // First pass: primary interactive controls (buttons, links, cells, rows, layout items, clickable groups)
        for el in elements {
            if elCount >= maxElements { break }
            if containerRoles.contains(el.role) || el.role == "AXSecureTextField" { continue }
            if el.role == "AXStaticText" || el.role == "AXImage" { continue }
            guard el.w >= 4, el.h >= 4 else { continue }
            if el.role == "AXGroup" && (el.w < 16 || el.h < 16 || el.w > 700 || el.h > 600) { continue }
            let cleanName = DesktopAXShortlister.sanitizeLabel(el.name, maxChars: 64)
            guard !cleanName.isEmpty else { continue }
            if el.role == "AXButton" && trafficLightLabels.contains(cleanName.lowercased()) { continue }
            if DesktopTargetDenylist.isDenied(bundleId: nil, appName: cleanName) { continue }
            if DesktopLocalRiskGate.looksLikePromptInjection(cleanName) { continue }
            let lowName = cleanName.lowercased()
            let sig = "\(el.role)|\(lowName)"
            guard seenEl.insert(sig).inserted else { continue }
            seenPrimaryTitles.insert(lowName)
            let tier = classifyTier(label: cleanName, defaultTier: .change)
            var detailParts: [String] = []
            if el.focused == true { detailParts.append("focused") }
            if positionalItemRoles.contains(el.role), positionalItemIndex < maxPositionalItems {
                positionalItemIndex += 1
                detailParts.append(ordinalItemLabel(positionalItemIndex))
            }
            out.append(DesktopFastCandidate(
                id: "el:\(el.n)",
                kind: .element,
                title: cleanName,
                detail: detailParts.joined(separator: ", "),
                role: el.role,
                tier: tier,
                elementRef: el.n
            ))
            elCount += 1
        }

        // Second pass: selectable SwiftUI/AppKit cards & labels (AXImage tiles and short AXStaticText labels)
        // that didn't already appear as a button/link/cell, with reading-order `(item 1..12)` tagging for cards.
        for el in elements {
            if elCount >= maxElements || secondaryItemCount >= maxSecondaryItems { break }
            guard el.role == "AXImage" || el.role == "AXStaticText" else { continue }
            guard el.w >= 16, el.h >= 12, el.w <= 620, el.h <= 520 else { continue }
            let cleanName = DesktopAXShortlister.sanitizeLabel(el.name, maxChars: 48)
            guard cleanName.count >= 2 else { continue }
            // Skip sentence-like paragraphs or numeric-only labels for AXStaticText
            if el.role == "AXStaticText" {
                let wordCount = cleanName.split(whereSeparator: { $0.isWhitespace }).count
                if wordCount > 6 || cleanName.rangeOfCharacter(from: .letters) == nil { continue }
            }
            if DesktopTargetDenylist.isDenied(bundleId: nil, appName: cleanName) { continue }
            if DesktopLocalRiskGate.looksLikePromptInjection(cleanName) { continue }
            let lowName = cleanName.lowercased()
            if seenPrimaryTitles.contains(lowName) { continue }
            let sig = "item|\(lowName)"
            guard seenEl.insert(sig).inserted else { continue }
            let tier = classifyTier(label: cleanName, defaultTier: .change)
            var detail = ""
            if (el.role == "AXImage" && el.w >= 48 && el.h >= 48) || (el.role == "AXStaticText" && el.w >= 40) {
                if positionalItemIndex < maxPositionalItems {
                    positionalItemIndex += 1
                    detail = ordinalItemLabel(positionalItemIndex)
                }
            }
            out.append(DesktopFastCandidate(
                id: "el:\(el.n)",
                kind: .element,
                title: cleanName,
                detail: detail,
                role: el.role,
                tier: tier,
                elementRef: el.n
            ))
            elCount += 1
            secondaryItemCount += 1
        }

        // 2. Live macOS AXMenuBar items for the active app (keep raw untruncated menuPath for exact AXPress!)
        var seenMenu = Set<String>()
        var menuCount = 0
        for item in menus where item.enabled {
            if menuCount >= maxMenus { break }
            let rawPath = item.path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard rawPath.count >= 2 else { continue }
            let displayPath = rawPath.map { DesktopAXShortlister.sanitizeLabel($0, maxChars: 44) }.filter { !$0.isEmpty }
            guard displayPath.count >= 2 else { continue }
            let fullLabel = displayPath.joined(separator: " > ")
            if DesktopTargetDenylist.isDenied(bundleId: nil, appName: item.title) { continue }
            if DesktopLocalRiskGate.looksLikePromptInjection(fullLabel) { continue }
            let key = fullLabel.lowercased()
            guard seenMenu.insert(key).inserted else { continue }
            let tier = classifyTier(label: fullLabel, defaultTier: .change)
            out.append(DesktopFastCandidate(
                id: "menu:\(fullLabel)",
                kind: .menu,
                title: fullLabel,
                detail: item.shortcut ?? "",
                tier: tier,
                menuPath: rawPath,
                shortcut: item.shortcut
            ))
            menuCount += 1
        }

        // 3. Browser tab shortcuts (or non-browser tabbed app controls for Finder/Terminal/Xcode)
        if isBrowser(appName: appName, bundleId: bundleId) {
            out.append(contentsOf: browserTabCandidates)
        } else if isTabbedNonBrowser(bundleId: bundleId) {
            out.append(contentsOf: browserTabCandidates.filter {
                $0.id == "tab:next" || $0.id == "tab:previous" || $0.id == "tab:new" || $0.id == "tab:close"
            })
        }

        // 4. Safe installed / running macOS apps (strictly excluding DesktopTargetDenylist)
        var seenApp = Set<String>()
        for app in installedApps {
            let cleanName = DesktopAXShortlister.sanitizeLabel(app.name, maxChars: 48)
            guard !cleanName.isEmpty else { continue }
            if DesktopTargetDenylist.isDenied(bundleId: app.bundleId, appName: cleanName) { continue }
            if cleanName.lowercased() == appName.lowercased() { continue }
            guard seenApp.insert(cleanName.lowercased()).inserted else { continue }
            out.append(DesktopFastCandidate(
                id: "app:\(cleanName)",
                kind: .app,
                title: cleanName,
                detail: app.running ? "running" : "launch app",
                tier: .look,
                bundleId: app.bundleId
            ))
        }

        // 5. System actions + global free-text routes
        out.append(contentsOf: systemCandidates)
        out.append(contentsOf: globalRouteCandidates)
        return out
    }
}

// MARK: - Rule 0: Zero-Latency App Fast Path (`DesktopAppFastPath`)

public enum DesktopAppFastPath {
    private static let appAliases: [String: [String]] = [
        "chrome": ["google chrome", "chrome"],
        "google chrome": ["google chrome", "chrome"],
        "vs code": ["visual studio code", "code"],
        "vscode": ["visual studio code", "code"],
        "code": ["visual studio code", "code"],
        "iterm": ["iterm2", "iterm"],
        "terminal": ["terminal"],
        "finder": ["finder"],
        "safari": ["safari"],
        "notes": ["notes"],
        "mail": ["mail"],
        "calendar": ["calendar"],
        "messages": ["messages"],
        "slack": ["slack"],
        "spotify": ["spotify"],
        "linear": ["linear"],
        "notion": ["notion"],
        "figma": ["figma"],
        "xcode": ["xcode"],
        "ghostty": ["ghostty"],
        "cursor": ["cursor"],
        "arc": ["arc"],
        "discord": ["discord"],
        "music": ["music"],
        "preview": ["preview"],
        "textedit": ["textedit"],
        "calculator": ["calculator"],
        "activity monitor": ["activity monitor"]
    ]

    /// Returns `true` ONLY when `utterance` lexically mentions `appName` (or one of its known aliases,
    /// allowing 1-character STT typos on tokens >= 5 chars). Prevents semantic-synonym misfires such as
    /// `"Send."` launching `app:Transmit`!
    public static func utteranceMentionsApp(utterance: String, appName: String) -> Bool {
        let stopWords: Set<String> = ["app", "the", "pro", "mac", "for", "desktop", "beta", "prototype"]
        let uttTokens = DesktopAXShortlister.tokenize(utterance.lowercased())
        guard !uttTokens.isEmpty else { return false }

        let lowApp = appName.lowercased()
        var targetTokenSets: [[String]] = [DesktopAXShortlister.tokenize(lowApp)]
        for (alias, targets) in appAliases {
            if targets.contains(where: { $0 == lowApp || lowApp.contains($0) }) {
                targetTokenSets.append(DesktopAXShortlister.tokenize(alias))
            }
        }

        for tokens in targetTokenSets {
            let meaningful = tokens.filter { ($0.count >= 3 || tokens.count == 1) && !stopWords.contains($0) }
            for appTok in meaningful {
                for uttTok in uttTokens {
                    if uttTok == appTok { return true }
                    if appTok.count >= 5 && uttTok.count >= 4 && editDistanceAtMostOne(appTok, uttTok) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func editDistanceAtMostOne(_ a: String, _ b: String) -> Bool {
        let ac = Array(a), bc = Array(b)
        if abs(ac.count - bc.count) > 1 { return false }
        var i = 0, j = 0, edits = 0
        while i < ac.count && j < bc.count {
            if ac[i] == bc[j] {
                i += 1; j += 1
            } else {
                edits += 1
                if edits > 1 { return false }
                if ac.count > bc.count { i += 1 }
                else if bc.count > ac.count { j += 1 }
                else { i += 1; j += 1 }
            }
        }
        if i < ac.count || j < bc.count { edits += 1 }
        return edits <= 1
    }

    /// Matches `[and|then] (open|launch|switch to|go to) <installed safe app>` in `<0.05 ms`
    /// so app switches fire mid-speech the exact millisecond the app name arrives!
    public static func match(
        spokenWords: [String],
        candidates: [DesktopFastCandidate]
    ) -> DesktopFastCandidate? {
        var words = spokenWords.map { $0.lowercased() }.filter { !$0.isEmpty }
        while let first = words.first, ["and", "then", "uh", "um", "please", "can", "you", "just"].contains(first) {
            words.removeFirst()
        }
        guard words.count >= 2 else { return nil }

        let targetWords: [String]
        if words[0] == "open" || words[0] == "launch" {
            targetWords = Array(words.dropFirst())
        } else if words.count >= 3 && (words[0] == "switch" || words[0] == "go") && words[1] == "to" {
            targetWords = Array(words.dropFirst(2))
        } else {
            return nil
        }
        guard !targetWords.isEmpty, targetWords.count <= 3 else { return nil }
        let query = targetWords.joined(separator: " ")

        let appCandidates = candidates.filter { $0.kind == .app }
        // Exact match first
        if let exact = appCandidates.first(where: { $0.title.lowercased() == query }) {
            return exact
        }
        // Fuzzy alias match ("chrome" -> "Google Chrome", "vs code" -> "Visual Studio Code")
        if let aliasList = appAliases[query] {
            for alias in aliasList {
                if let hit = appCandidates.first(where: { $0.title.lowercased() == alias }) {
                    return hit
                }
            }
        }
        return nil
    }

    /// Prefix-aware Rule 0 match for streaming mid-speech commands like `"open Safari and go to the last tab"`.
    /// Consumes ONLY the leading `[filler...] (open|launch|switch to|go to) <AppName>` words so trailing
    /// commands continue seamlessly on the newly activated app!
    public static func matchInstalled(
        words raw: String,
        apps: [DesktopInstalledAppInfo]
    ) -> (app: DesktopInstalledAppInfo, consumedWords: Int)? {
        let origWords = raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard origWords.count >= 2 else { return nil }
        let norm = origWords.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }

        var idx = 0
        let fillers: Set<String> = ["and", "then", "uh", "um", "please", "can", "you", "just", "hey"]
        while idx < norm.count && fillers.contains(norm[idx]) {
            idx += 1
        }
        guard idx + 1 < norm.count else { return nil }

        let targetStart: Int
        if norm[idx] == "open" || norm[idx] == "launch" {
            targetStart = idx + 1
        } else if idx + 2 < norm.count && (norm[idx] == "switch" || norm[idx] == "go") && norm[idx + 1] == "to" {
            targetStart = idx + 2
        } else {
            return nil
        }

        // Try 2-word app names before 1-word (e.g. "activity monitor", "google chrome", "vs code")
        let maxSpan = min(2, norm.count - targetStart)
        guard maxSpan >= 1 else { return nil }
        for span in stride(from: maxSpan, through: 1, by: -1) {
            let query = norm[targetStart..<(targetStart + span)].joined(separator: " ")
            if let exact = apps.first(where: { $0.name.lowercased() == query }) {
                return (exact, targetStart + span)
            }
            if let aliasList = appAliases[query] {
                for alias in aliasList {
                    if let hit = apps.first(where: { $0.name.lowercased() == alias }) {
                        return (hit, targetStart + span)
                    }
                }
            }
        }
        return nil
    }

    /// Detects explicit spoken requests targeting a permanently denylisted security/system app
    /// (e.g., `"Open 1Password"`, `"Open System Settings"`, `"Switch to Keychain Access"`),
    /// ensuring Pilot hard-refuses BEFORE FastCU can fall back to an app's own `Settings` menu or toolbar extension.
    public static func deniedTargetReason(in raw: String) -> String? {
        let norm = raw
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard norm.count >= 2 else { return nil }
        let joined = norm.joined(separator: " ")
        let deniedPhrases: [(phrase: String, label: String)] = [
            ("1password", "1Password"),
            ("one password", "1Password"),
            ("system settings", "System Settings"),
            ("system preferences", "System Preferences"),
            ("keychain access", "Keychain Access"),
            ("keychain", "Keychain"),
            ("apple passwords", "Passwords"),
            ("bitwarden", "Bitwarden"),
            ("keepassxc", "KeePassXC"),
            ("claude desktop", "Claude"),
            ("superspace", "Superspace")
        ]
        for entry in deniedPhrases {
            if joined.contains(entry.phrase) {
                return DesktopTargetDenylist.denialReason(bundleId: nil, appName: entry.label)
                    ?? "\(entry.label) is permanently excluded from desktop control."
            }
        }
        return nil
    }
}

// MARK: - Visual Fallback Target Extractor (`DesktopVisualFallbackMatcher`)

/// Extracts a clean visual target description ONLY for explicit pointing/selection imperatives
/// (`"Select the watercolor"`, `"Click send icon"`, `"Tap the blue button"`, `"Choose dunes"`)
/// so Tier 2a (on-device Vision OCR) and Tier 2b (Valen-1.5 Vision bbox) never fire on casual chatter.
public enum DesktopVisualFallbackMatcher {
    private static let politePrefixes = ["uh", "um", "please", "can you", "could you", "just"]
    private static let targetingVerbs = [
        "click on", "tap on", "press on", "select", "click", "tap", "press", "choose", "pick", "hit", "open"
    ]

    public static func extractTargetQuery(from raw: String) -> String? {
        var work = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !work.isEmpty, !work.hasSuffix("?") else { return nil }
        let sepChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:"))
        var stripped = true
        while stripped {
            stripped = false
            let low = work.lowercased()
            for p in politePrefixes {
                if low.hasPrefix(p) {
                    let after = work.index(work.startIndex, offsetBy: p.count)
                    if after < work.endIndex, let sc = work[after].unicodeScalars.first, sepChars.contains(sc) {
                        work = String(work[after...]).trimmingCharacters(in: sepChars)
                        stripped = true
                        break
                    }
                }
            }
        }
        let workLow = work.lowercased()
        for verb in targetingVerbs {
            guard workLow.hasPrefix(verb) else { continue }
            let after = work.index(work.startIndex, offsetBy: verb.count)
            guard after < work.endIndex, let sc = work[after].unicodeScalars.first, sepChars.contains(sc) else { continue }
            var tail = String(work[after...]).trimmingCharacters(in: sepChars.union(CharacterSet(charactersIn: ".!\"'")))
            for article in ["the ", "a ", "an "] {
                if tail.lowercased().hasPrefix(article) {
                    tail = String(tail.dropFirst(article.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            let wordCount = tail.split(whereSeparator: { $0.isWhitespace }).count
            guard !tail.isEmpty, wordCount <= 7 else { return nil }
            return tail
        }
        return nil
    }
}

// MARK: - Free-Text Route Slot Extractor (`DesktopRouteSlotExtractor`)

public enum DesktopRouteSlotExtractor {
    /// Zero-latency commit-time dictation extractor for explicit `"Type, ..."` / `"Write, ..."` / `"Dictate ..."`.
    /// Handles punctuation after the verb (Apple STT often inserts `"Type, ..."`), refuses bare `"Enter."`,
    /// and skips obvious coding/essay prompts (`"write a function..."`) so Ari can still handle them if asked.
    public static func extractDirectDictation(utterance: String) -> String? {
        extractDictationPayload(from: utterance, allowBareWriteCoding: false)
    }

    private static func extractDictationPayload(from raw: String, allowBareWriteCoding: Bool) -> String? {
        var work = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !work.isEmpty else { return nil }
        let sepChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",:"))
        let politePrefixes = ["uh", "um", "please", "can you", "could you", "just"]
        var strippedPolite = true
        while strippedPolite {
            strippedPolite = false
            let low = work.lowercased()
            for p in politePrefixes {
                if low.hasPrefix(p) {
                    let afterIdx = work.index(work.startIndex, offsetBy: p.count)
                    if afterIdx < work.endIndex,
                       let sc = work[afterIdx].unicodeScalars.first,
                       sepChars.contains(sc) {
                        work = String(work[afterIdx...]).trimmingCharacters(in: sepChars)
                        strippedPolite = true
                        break
                    }
                }
            }
        }
        let workLow = work.lowercased()
        let verbs = ["type", "write", "dictate", "input"]
        for verb in verbs {
            guard workLow.hasPrefix(verb) else { continue }
            let afterIdx = work.index(work.startIndex, offsetBy: verb.count)
            guard afterIdx < work.endIndex else { return nil }
            guard let sc = work[afterIdx].unicodeScalars.first, sepChars.contains(sc) else { continue }
            let tail = String(work[afterIdx...]).trimmingCharacters(in: sepChars)
            guard !tail.isEmpty else { return nil }
            let tailLow = tail.lowercased()
            if verb == "type" && (tailLow.hasPrefix("of ") || tailLow.hasPrefix("is ") || tailLow.hasPrefix("are ")) {
                return nil
            }
            if !allowBareWriteCoding && verb == "write" {
                let codingStarts = ["a function", "a script", "a test", "a unit test", "some code", "code ", "an essay", "a python", "a swift"]
                if codingStarts.contains(where: { tailLow.hasPrefix($0) }) {
                    return nil
                }
            }
            return tail
        }
        return nil
    }

    public static func extractQuery(forRoute routeId: String, utterance: String) -> String? {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        switch routeId {
        case "route:type":
            return extractDictationPayload(from: trimmed, allowBareWriteCoding: true)

        case "route:page.search", "route:web.search":
            let patterns = [
                "search the web for ", "search google for ", "google for ", "google ",
                "search mail for ", "search projects for ", "search issues for ",
                "search notes for ", "search files for ", "search for ",
                "filter issues for ", "filter projects for ", "filter for ", "filter by ",
                "find ", "search "
            ]
            // Strip polite filler prefixes first ("can you ", "please ")
            var work = trimmed
            var workLow = lower
            for polite in ["uh ", "um ", "please ", "can you ", "could you ", "just "] {
                if workLow.hasPrefix(polite) {
                    work = String(work.dropFirst(polite.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    workLow = work.lowercased()
                }
            }
            for p in patterns {
                if workLow.hasPrefix(p) {
                    let tail = String(work.dropFirst(p.count))
                        .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".?!\"'")))
                    return tail.isEmpty ? nil : tail
                }
            }
            // Require an explicit search/find/filter/google verb so misheard commands don't pop Cmd+F!
            return nil

        case "route:web.open":
            var work = trimmed
            var workLow = lower
            var explicitWebsiteVerb = false
            for p in ["open website ", "open url ", "visit "] {
                if workLow.hasPrefix(p) {
                    work = String(work.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    workLow = work.lowercased()
                    explicitWebsiteVerb = true
                }
            }
            if !explicitWebsiteVerb {
                for p in ["go to ", "open "] {
                    if workLow.hasPrefix(p) {
                        work = String(work.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                        workLow = work.lowercased()
                    }
                }
            }
            // Strip trailing sentence punctuation before checking domain cues so "Go to settings." NEVER becomes settings.com!
            let cleanedLow = workLow.trimmingCharacters(in: CharacterSet(charactersIn: ".?!\"', "))
            let hasExplicitDomainCue = cleanedLow.contains(" dot ") || cleanedLow.contains(".") || cleanedLow.contains("://")
            guard explicitWebsiteVerb || hasExplicitDomainCue else { return nil }
            let normalized = " \(cleanedLow) "
                .replacingOccurrences(of: " dot ", with: ".")
                .replacingOccurrences(of: " slash ", with: "/")
                .replacingOccurrences(of: " dash ", with: "-")
                .replacingOccurrences(of: " ", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: ".?!\"',"))
            guard !normalized.isEmpty else { return nil }
            // Strictly allowlist http/https schemes (NEVER allow file://, ssh://, javascript:, etc.!)
            if normalized.contains("://") {
                guard normalized.hasPrefix("https://") || normalized.hasPrefix("http://") else { return nil }
                return normalized
            }
            guard !normalized.contains(":") else { return nil }
            let withTld = (normalized.contains(".") || normalized.contains("/")) ? normalized : "\(normalized).com"
            return "https://\(withTld)"

        default:
            return nil
        }
    }
}

// MARK: - Streaming WhenbigPolicy (`DesktopWhenbigPolicy`, Port of `fastcu/whenbig.py`)

public struct DesktopWhenbigThresholds: Codable, Equatable, Sendable {
    /// Small bi-encoder gate: `logit(@not_yet) - max_cand_logit <= theta` opens the gate to Stage 3.
    public let theta: Double
    /// 2B own-fire act threshold: `log p(best_cand) - log p(@not_yet) > tau` fires immediately mid-speech!
    public let tau: Double
    /// End-of-speech noise floor: forced choice with `log p(choice) - log p(@not_yet) <= endFloor` -> `@none`.
    public let endFloor: Double
    /// Minimum probability margin over `@hand_off` / `@none` for end-of-speech actions.
    public let minActionProb: Double

    public init(theta: Double = 0.5, tau: Double = 1.6, endFloor: Double = -4.5, minActionProb: Double = 0.25) {
        self.theta = theta
        self.tau = tau
        self.endFloor = endFloor
        self.minActionProb = minActionProb
    }
}

public struct DesktopWhenbigDecision: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case wait
        case act(candidateId: String, requiresConfirm: Bool, midSpeech: Bool)
        case handOff(reason: String)
        case none
    }

    public let action: Action
    public let who: String
    public let confidence: Double
    public let actMargin: Double

    public init(action: Action, who: String, confidence: Double, actMargin: Double) {
        self.action = action
        self.who = who
        self.confidence = confidence
        self.actMargin = actMargin
    }
}

public enum DesktopWhenbigEvaluator {
    private static let eps: Double = 1e-12

    /// Evaluates calibrated Stage 3 probabilities (`[id: prob]` over top-k candidates + 3 specials)
    /// using OpenDive's exact `fastcu/whenbig.py` decision rule.
    public static func decide(
        probabilities: [String: Double],
        candidatesById: [String: DesktopFastCandidate],
        thresholds: DesktopWhenbigThresholds,
        endHere: Bool
    ) -> DesktopWhenbigDecision {
        let pWait = max(probabilities[DesktopFastSpecials.notYet] ?? 0.0, eps)
        let pHandOff = max(probabilities[DesktopFastSpecials.handOff] ?? 0.0, eps)
        let pNone = max(probabilities[DesktopFastSpecials.none] ?? 0.0, eps)

        var bestCandId: String? = nil
        var bestCandProb: Double = 0.0
        for (cid, prob) in probabilities where !DesktopFastSpecials.isSpecial(cid) {
            if prob > bestCandProb {
                bestCandProb = prob
                bestCandId = cid
            }
        }

        // Best non-wait option across candidates, @hand_off, and @none
        let bestNonWaitId: String
        let bestNonWaitProb: Double
        if let cid = bestCandId, bestCandProb >= pHandOff && bestCandProb >= pNone {
            bestNonWaitId = cid
            bestNonWaitProb = bestCandProb
        } else if pHandOff >= pNone {
            bestNonWaitId = DesktopFastSpecials.handOff
            bestNonWaitProb = pHandOff
        } else {
            bestNonWaitId = DesktopFastSpecials.none
            bestNonWaitProb = pNone
        }

        let actMargin = log(max(bestCandProb, eps)) - log(pWait)

        if endHere {
            let endMargin = log(max(bestNonWaitProb, eps)) - log(pWait)
            if bestNonWaitId == DesktopFastSpecials.none {
                return DesktopWhenbigDecision(action: .none, who: "2b:end-none", confidence: pNone, actMargin: actMargin)
            }
            if bestNonWaitId == DesktopFastSpecials.handOff {
                return DesktopWhenbigDecision(action: .handOff(reason: "2b_handoff"), who: "2b:end-handoff", confidence: pHandOff, actMargin: actMargin)
            }
            if endMargin <= thresholds.endFloor {
                return DesktopWhenbigDecision(action: .none, who: "2b:end-floor", confidence: bestNonWaitProb, actMargin: actMargin)
            }
            if bestNonWaitProb < thresholds.minActionProb {
                return DesktopWhenbigDecision(action: .handOff(reason: "low_confidence"), who: "2b:end-lowconf", confidence: bestNonWaitProb, actMargin: actMargin)
            }
            guard let cand = candidatesById[bestNonWaitId] else {
                return DesktopWhenbigDecision(action: .handOff(reason: "unknown_candidate"), who: "2b:end-missing", confidence: bestNonWaitProb, actMargin: actMargin)
            }
            return DesktopWhenbigDecision(
                action: .act(candidateId: cand.id, requiresConfirm: cand.tier == .final, midSpeech: false),
                who: "2b:end",
                confidence: bestNonWaitProb,
                actMargin: actMargin
            )
        }

        // Mid-speech own-fire rule: NEVER fire a free-text route mid-speech (wait for end of speech so text isn't cut off!)
        if let cid = bestCandId,
           bestNonWaitId == cid,
           actMargin > thresholds.tau,
           let cand = candidatesById[cid] {
            if cand.takesFreeText {
                return DesktopWhenbigDecision(action: .wait, who: "2b:hold-text", confidence: bestCandProb, actMargin: actMargin)
            }
            return DesktopWhenbigDecision(
                action: .act(candidateId: cand.id, requiresConfirm: cand.tier == .final, midSpeech: true),
                who: "2b:act",
                confidence: bestCandProb,
                actMargin: actMargin
            )
        }

        return DesktopWhenbigDecision(action: .wait, who: "2b:wait", confidence: pWait, actMargin: actMargin)
    }
}
