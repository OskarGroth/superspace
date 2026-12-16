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
    /// Walk the active app's top-level menus (depth 2) in ~8–20 ms.
    static func captureMenuBar(pid: pid_t, maxItems: Int = 80) -> [DesktopMenuItemInfo] {
        guard AXIsProcessTrusted() else { return [] }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.18)

        guard let bar = copyElement(appEl, kAXMenuBarAttribute),
              let topMenus = copyElementArray(bar, kAXChildrenAttribute) else {
            return []
        }

        var out: [DesktopMenuItemInfo] = []
        out.reserveCapacity(maxItems)

        for top in topMenus {
            let topTitle = (copyString(top, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if topTitle.isEmpty || topTitle == "Apple" || topTitle == "\u{f8ff}" { continue }
            guard let subMenus = copyElementArray(top, kAXChildrenAttribute),
                  let menu = subMenus.first,
                  let entries = copyElementArray(menu, kAXChildrenAttribute) else {
                continue
            }
            for entry in entries {
                if out.count >= maxItems { break }
                let title = (copyString(entry, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty { continue }
                let enabled = copyBool(entry, kAXEnabledAttribute) ?? true
                guard enabled else { continue }
                let shortcut = formatMenuShortcut(entry)
                out.append(DesktopMenuItemInfo(path: [topTitle, title], title: title, shortcut: shortcut, enabled: enabled))
            }
            if out.count >= maxItems { break }
        }
        return out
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
@MainActor
final class DesktopInstalledAppScanner {
    static let shared = DesktopInstalledAppScanner()

    private var cachedInstalled: [(name: String, bundleId: String, path: String)] = []
    private var lastDiskScan: CFAbsoluteTime = 0
    private let diskTTL: CFAbsoluteTime = 45.0

    func snapshot() -> [DesktopInstalledAppInfo] {
        let now = CFAbsoluteTimeGetCurrent()
        if cachedInstalled.isEmpty || (now - lastDiskScan) > diskTTL {
            cachedInstalled = scanDiskApps()
            lastDiskScan = now
        }

        let runningByBundle = Dictionary(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
                .map { ($0.bundleIdentifier!.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var out: [DesktopInstalledAppInfo] = []
        var seen = Set<String>()

        // Always include currently running safe apps first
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

        for entry in cachedInstalled {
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

    private func scanDiskApps() -> [(name: String, bundleId: String, path: String)] {
        let fm = FileManager.default
        let dirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            NSHomeDirectory() + "/Applications"
        ]
        var out: [(String, String, String)] = []
        var seen = Set<String>()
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
