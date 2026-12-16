import AppKit
import ApplicationServices
import Foundation
import SuperspaceCore

/// Fast native macOS `AXMenuBar` walker and direct `AXPress` menu executor.
///
/// Mirrors OpenDive's real macOS menu-bar coverage (`fastcu/mac/menus.py`): every native
/// and browser app exposes its full menu hierarchy via `kAXMenuBarAttribute`, letting the
/// fast local motor trigger `"Preferences"`, `"New Window"`, `"Hide Sidebar"`, etc. via
/// direct `AXPress` without touching the user's mouse cursor.
enum DesktopMenuBarInspector {
    /// Walk the active app's top-level menus (depth 2) with a fair per-menu budget so later menus
    /// like `Window` (`Minimize`, `Zoom`, `Show Next Tab`) and `Help` are NEVER starved by `File`/`Edit`/`View`!
    static func captureMenuBar(pid: pid_t, maxItems: Int = 140, maxPerMenu: Int = 22) -> [DesktopMenuItemInfo] {
        guard AXIsProcessTrusted(), pid > 0 else { return [] }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.20)

        guard let bar = copyElement(appEl, kAXMenuBarAttribute),
              let topMenus = copyElementArray(bar, kAXChildrenAttribute) else {
            return []
        }

        var out: [DesktopMenuItemInfo] = []
        out.reserveCapacity(maxItems)

        for top in topMenus {
            if out.count >= maxItems { break }
            let topTitle = (copyString(top, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if topTitle.isEmpty || topTitle == "Apple" || topTitle == "\u{f8ff}" { continue }
            guard let subMenus = copyElementArray(top, kAXChildrenAttribute),
                  let menu = subMenus.first,
                  let entries = copyElementArray(menu, kAXChildrenAttribute) else {
                continue
            }
            var menuAdded = 0
            for entry in entries {
                if out.count >= maxItems || menuAdded >= maxPerMenu { break }
                let title = (copyString(entry, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty { continue }
                let enabled = copyBool(entry, kAXEnabledAttribute) ?? true
                guard enabled else { continue }
                let shortcut = formatMenuShortcut(entry)
                out.append(DesktopMenuItemInfo(path: [topTitle, title], title: title, shortcut: shortcut, enabled: enabled))
                menuAdded += 1
            }
        }
        return out
    }

    /// Directly minimizes the target app's focused/main window via `kAXMinimizedAttribute = true`
    /// (deterministic, instant, and immune to web pages or custom apps overriding `⌘M`).
    @discardableResult
    static func minimizeFrontWindow(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted(), pid > 0 else { return false }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.20)
        guard let win = copyElement(appEl, kAXFocusedWindowAttribute)
            ?? copyElement(appEl, kAXMainWindowAttribute)
            ?? copyElementArray(appEl, kAXWindowsAttribute)?.first else {
            return false
        }
        return AXUIElementSetAttributeValue(win, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Execute a menu item directly via `AXPress` using its captured `[TopMenu, ItemTitle]` path.
    @discardableResult
    static func pressMenuItem(pid: pid_t, path: [String]) -> Bool {
        guard AXIsProcessTrusted(), path.count >= 2 else { return false }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)

        guard let bar = copyElement(appEl, kAXMenuBarAttribute),
              let topMenus = copyElementArray(bar, kAXChildrenAttribute) else {
            return false
        }

        let wantTop = path[0].lowercased()
        let wantLeaf = path[1].lowercased()
        for top in topMenus {
            let topTitle = (copyString(top, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard topTitle.lowercased() == wantTop else { continue }
            guard let subMenus = copyElementArray(top, kAXChildrenAttribute),
                  let menu = subMenus.first,
                  let entries = copyElementArray(menu, kAXChildrenAttribute) else {
                return false
            }
            for entry in entries {
                let title = (copyString(entry, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard title.lowercased() == wantLeaf else { continue }
                let enabled = copyBool(entry, kAXEnabledAttribute) ?? true
                guard enabled else { return false }
                return AXUIElementPerformAction(entry, kAXPressAction as CFString) == .success
            }
        }
        return false
    }

    /// Try direct `AXPress` on a live on-screen control matching the element's title + role
    /// before falling back to a coordinate click. Never moves the user's mouse cursor!
    @discardableResult
    static func pressElementDirectly(pid: pid_t, title: String, role: String?, maxNodes: Int = 220) -> Bool {
        guard AXIsProcessTrusted(), !title.isEmpty else { return false }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.15)
        let root: AXUIElement = copyElement(appEl, kAXFocusedWindowAttribute)
            ?? copyElement(appEl, kAXMainWindowAttribute)
            ?? appEl

        let wantTitle = title.lowercased()
        let wantRole = role?.lowercased()
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < maxNodes {
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let r = copyString(el, kAXRoleAttribute) ?? ""
            if r == "AXSecureTextField" { continue }

            let name = (copyString(el, kAXTitleAttribute)
                ?? copyString(el, kAXDescriptionAttribute)
                ?? copyString(el, kAXValueAttribute)
                ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            if !name.isEmpty && name.lowercased() == wantTitle {
                if wantRole == nil || wantRole!.isEmpty || r.lowercased() == wantRole {
                    if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
                        return true
                    }
                }
            }

            if depth < 24, let children = copyElementArray(el, kAXChildrenAttribute), !children.isEmpty {
                let cap = min(children.count, 90)
                for i in 0..<cap {
                    queue.append((children[i], depth + 1))
                }
            }
        }
        return false
    }

    /// Selects a browser tab directly via macOS Accessibility (`AXRadioButton` with `AXTabButton`
    /// subrole on macOS 27 Safari/Chrome, falling back to `AXTabGroup` children), avoiding Safari's
    /// default `⌘1..⌘9` Favorites-bookmark conflict and never touching the mouse cursor!
    /// Returns `true` if a matching tab was found and pressed; returns `false` so callers can fall back to shortcuts.
    @discardableResult
    static func selectBrowserTab(pid: pid_t, tabId: String) -> Bool {
        guard AXIsProcessTrusted(), pid > 0 else { return false }
        let supported: Set<String> = ["tab:first", "tab:second", "tab:third", "tab:fourth", "tab:fifth", "tab:last", "tab:next", "tab:previous"]
        guard supported.contains(tabId) else { return false }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.20)
        let root: AXUIElement = copyElement(appEl, kAXFocusedWindowAttribute)
            ?? copyElement(appEl, kAXMainWindowAttribute)
            ?? appEl

        // Breadth-first search: collect `AXTabButton` radio buttons (Safari macOS 27 places them
        // as siblings of AXTabGroup!) as well as any AXTabGroup's AXRadioButton children.
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        var visited = 0
        var subroleTabs: [AXUIElement] = []
        var groupTabs: [AXUIElement] = []

        while head < queue.count && visited < 220 {
            let (el, depth) = queue[head]
            head += 1
            visited += 1
            let role = copyString(el, kAXRoleAttribute) ?? ""
            // Never burn our BFS budget descending into webpage DOM or scroll areas when searching for the tab bar!
            if role == "AXWebArea" || role == "AXScrollArea" {
                continue
            }
            let subrole = copyString(el, kAXSubroleAttribute) ?? ""
            if role == "AXRadioButton" && subrole == "AXTabButton" {
                subroleTabs.append(el)
                continue
            }
            if role == "AXTabGroup" && groupTabs.isEmpty {
                let children = copyElementArray(el, kAXChildrenAttribute) ?? []
                let radios = children.filter { (copyString($0, kAXRoleAttribute) ?? "") == "AXRadioButton" }
                if !radios.isEmpty {
                    groupTabs = radios
                }
            }
            if depth < 7, let children = copyElementArray(el, kAXChildrenAttribute), !children.isEmpty {
                for i in 0..<min(children.count, 50) {
                    queue.append((children[i], depth + 1))
                }
            }
        }

        var tabButtons = !subroleTabs.isEmpty ? subroleTabs : groupTabs
        guard !tabButtons.isEmpty else { return false }

        // Sort tabs in visual order (horizontal left-to-right OR vertical top-to-bottom for sidebar tab bars like Arc/Safari sidebar)
        let pts = tabButtons.map { copyPosition($0) ?? .zero }
        let xSpan = (pts.map(\.x).max() ?? 0) - (pts.map(\.x).min() ?? 0)
        let ySpan = (pts.map(\.y).max() ?? 0) - (pts.map(\.y).min() ?? 0)
        let isVertical = ySpan > xSpan
        tabButtons.sort { a, b in
            let pa = copyPosition(a) ?? .zero
            let pb = copyPosition(b) ?? .zero
            return isVertical ? (pa.y < pb.y) : (pa.x < pb.x)
        }

        // Determine currently selected tab index across both Safari (kAXValueAttribute) and Chrome/Firefox (kAXSelectedAttribute)
        var activeIdx = 0
        for (idx, tab) in tabButtons.enumerated() {
            var valRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(tab, kAXValueAttribute as CFString, &valRef) == .success,
               let num = valRef as? NSNumber, num.intValue != 0 {
                activeIdx = idx
                break
            }
            if copyBool(tab, kAXSelectedAttribute) == true {
                activeIdx = idx
                break
            }
        }

        let targetIdx: Int
        switch tabId {
        case "tab:first": targetIdx = 0
        case "tab:second":
            guard tabButtons.count >= 2 else { return false }
            targetIdx = 1
        case "tab:third":
            guard tabButtons.count >= 3 else { return false }
            targetIdx = 2
        case "tab:fourth":
            guard tabButtons.count >= 4 else { return false }
            targetIdx = 3
        case "tab:fifth":
            guard tabButtons.count >= 5 else { return false }
            targetIdx = 4
        case "tab:last": targetIdx = tabButtons.count - 1
        case "tab:next": targetIdx = (activeIdx + 1) % tabButtons.count
        case "tab:previous": targetIdx = (activeIdx - 1 + tabButtons.count) % tabButtons.count
        default: return false
        }

        let target = tabButtons[targetIdx]
        if AXUIElementPerformAction(target, kAXPressAction as CFString) == .success {
            return true
        }
        return false
    }

    private static func copyPosition(_ el: AXUIElement) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &ref) == .success,
              let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        guard AXValueGetValue(val as! AXValue, .cgPoint, &pt) else { return nil }
        return pt
    }

    private static func formatMenuShortcut(_ entry: AXUIElement) -> String? {
        let rawChar = (copyString(entry, "AXMenuItemCmdChar") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scalar = rawChar.unicodeScalars.first, scalar.value >= 33 && scalar.value <= 126 else {
            return nil
        }
        var modRef: CFTypeRef?
        let mods = (AXUIElementCopyAttributeValue(entry, "AXMenuItemCmdModifiers" as CFString, &modRef) == .success)
            ? ((modRef as? NSNumber)?.intValue ?? 0) : 0
        var parts: [String] = []
        if (mods & 8) == 0 { parts.append("cmd") }
        if (mods & 4) != 0 { parts.append("ctrl") }
        if (mods & 2) != 0 { parts.append("opt") }
        if (mods & 1) != 0 { parts.append("shift") }
        parts.append(String(scalar).lowercased())
        return parts.joined(separator: "+")
    }

    private static func copyElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let ref else { return nil }
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return (ref as! AXUIElement)
    }

    private static func copyElementArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let arr = ref as? [AXUIElement] else { return nil }
        return arr
    }

    private static func copyString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func copyBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return (ref as? NSNumber)?.boolValue
    }
}

/// Cached scanner for safe installed + running macOS applications (strictly respecting `DesktopTargetDenylist`).
/// Disk scanning runs off the main thread so Pilot Mode never stalls the 120Hz UI render loop.
final class DesktopInstalledAppScanner: @unchecked Sendable {
    static let shared = DesktopInstalledAppScanner()

    private let lock = NSLock()
    private let scanQueue = DispatchQueue(label: "dev.superspace.pilot.app-scanner", qos: .utility)
    private var cachedInstalled: [(name: String, bundleId: String, path: String)] = []
    private var lastDiskScan: CFAbsoluteTime = 0
    private var scanInFlight: Bool = false
    private let diskTTL: CFAbsoluteTime = 60.0

    func prewarmInBackground() {
        let shouldScan: Bool = lock.withLock {
            let now = CFAbsoluteTimeGetCurrent()
            if scanInFlight || (!cachedInstalled.isEmpty && (now - lastDiskScan) <= diskTTL) {
                return false
            }
            scanInFlight = true
            return true
        }
        guard shouldScan else { return }
        scanQueue.async { [weak self] in
            let scanned = Self.scanDiskApps()
            self?.lock.withLock {
                self?.cachedInstalled = scanned
                self?.lastDiskScan = CFAbsoluteTimeGetCurrent()
                self?.scanInFlight = false
            }
        }
    }

    func snapshot() -> [DesktopInstalledAppInfo] {
        let now = CFAbsoluteTimeGetCurrent()
        var installed: [(name: String, bundleId: String, path: String)] = lock.withLock { cachedInstalled }
        if installed.isEmpty {
            // First-ever synchronous call (e.g. cold startup off MainActor) populates immediately
            installed = Self.scanDiskApps()
            lock.withLock {
                cachedInstalled = installed
                lastDiskScan = now
                scanInFlight = false
            }
        } else if lock.withLock({ (now - lastDiskScan) > diskTTL }) {
            prewarmInBackground()
        }

        let runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
        let runningByBundle = Dictionary(
            runningApps.map { ($0.bundleIdentifier!.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var out: [DesktopInstalledAppInfo] = []
        var seen = Set<String>()

        for (bidLow, app) in runningByBundle {
            let name = app.localizedName ?? ""
            guard !name.isEmpty,
                  !DesktopTargetDenylist.isDenied(bundleId: app.bundleIdentifier, appName: name),
                  seen.insert(bidLow).inserted else { continue }
            out.append(DesktopInstalledAppInfo(
                name: name,
                bundleId: app.bundleIdentifier ?? bidLow,
                path: app.bundleURL?.path ?? "",
                running: true
            ))
        }

        for entry in installed {
            let bidLow = entry.bundleId.lowercased()
            guard seen.insert(bidLow).inserted else { continue }
            out.append(DesktopInstalledAppInfo(
                name: entry.name,
                bundleId: entry.bundleId,
                path: entry.path,
                running: runningByBundle[bidLow] != nil
            ))
        }

        return out.sorted {
            if $0.running != $1.running { return $0.running && !$1.running }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private static func scanDiskApps() -> [(name: String, bundleId: String, path: String)] {
        let fm = FileManager.default
        let dirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Cryptexes/App/System/Applications",
            NSHomeDirectory() + "/Applications"
        ]
        var out: [(String, String, String)] = []
        var seen = Set<String>()
        // Always include Finder (lives in CoreServices, not /Applications)
        let finderPath = "/System/Library/CoreServices/Finder.app"
        if fm.fileExists(atPath: finderPath) {
            seen.insert("com.apple.finder")
            out.append(("Finder", "com.apple.finder", finderPath))
        }
        for dir in dirs {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for fname in names where fname.hasSuffix(".app") {
                let full = (dir as NSString).appendingPathComponent(fname)
                guard let bundle = Bundle(path: full),
                      let bid = bundle.bundleIdentifier, !bid.isEmpty else { continue }
                let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? String(fname.dropLast(4))
                if DesktopTargetDenylist.isDenied(bundleId: bid, appName: displayName) { continue }
                guard seen.insert(bid.lowercased()).inserted else { continue }
                out.append((displayName, bid, full))
            }
        }
        return out
    }
}
