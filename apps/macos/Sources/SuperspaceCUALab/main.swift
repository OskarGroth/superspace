import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import ImageIO
import WebKit
import SuperspaceCore

// MARK: - Live Real-macOS Fast Local CUA Lab (`superspace-cua-lab`)
//
// Rapid prototyping & evaluation CLI running REAL macOS AXUIElement capture -> DesktopAXShortlister
// -> SSE-streaming Metal llama-server -> DesktopActionLineParser -> ScreenTrust -> RiskGate
// -> optional live execution & multi-turn settling loop on safe macOS apps.

enum LiveAXWalker {
    static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
        "AXSlider", "AXTab", "AXLink", "AXDisclosureTriangle", "AXIncrementor",
        "AXSegmentedControl", "AXStaticText", "AXCell", "AXRow", "AXOutlineRow"
    ]

    static func findSafeApp(named query: String) -> NSRunningApplication? {
        let low = query.lowercased()
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.processIdentifier > 0 }
        guard let match = apps.first(where: { ($0.localizedName ?? "").lowercased() == low })
            ?? apps.first(where: { ($0.localizedName ?? "").lowercased().contains(low) }) else {
            return nil
        }
        if DesktopTargetDenylist.isDenied(bundleId: match.bundleIdentifier, appName: match.localizedName) {
            fputs("DENIED by DesktopTargetDenylist: \(match.localizedName ?? query)\n", stderr)
            return nil
        }
        return match
    }

    static func resolveTarget(named query: String) -> (pid: Int32, name: String, app: NSRunningApplication?)? {
        if let pidNum = Int32(query), pidNum > 0 {
            let running = NSRunningApplication(processIdentifier: pidNum)
            if let r = running, DesktopTargetDenylist.isDenied(bundleId: r.bundleIdentifier, appName: r.localizedName) {
                fputs("DENIED by DesktopTargetDenylist: \(r.localizedName ?? query)\n", stderr)
                return nil
            }
            return (pidNum, running?.localizedName ?? "Chrome", running)
        }
        guard let app = findSafeApp(named: query) else { return nil }
        return (app.processIdentifier, app.localizedName ?? query, app)
    }

    static func capture(app: NSRunningApplication, maxNodes: Int = 1500, maxElements: Int = 350) -> (elements: [DesktopElementInfo], axMs: Double, visitedNodes: Int) {
        capture(pid: app.processIdentifier, maxNodes: maxNodes, maxElements: maxElements)
    }

    static func capture(pid: Int32, maxNodes: Int = 1500, maxElements: Int = 350) -> (elements: [DesktopElementInfo], axMs: Double, visitedNodes: Int) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        // Enable Chromium/Electron live web DOM accessibility tree (matching DesktopAXInspector.swift)
        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        var roots: [AXUIElement] = []
        if let focused = copyEl(appEl, kAXFocusedWindowAttribute) {
            roots.append(focused)
        } else if let mainWin = copyEl(appEl, kAXMainWindowAttribute) {
            roots.append(mainWin)
        } else if let wins = copyArray(appEl, kAXWindowsAttribute), let first = wins.first {
            roots.append(first)
        }
        if roots.isEmpty {
            return ([], (CFAbsoluteTimeGetCurrent() - t0) * 1000.0, 0)
        }

        var queue: [(AXUIElement, Int)] = roots.map { ($0, 0) }
        var head = 0
        var visited = 0
        var collected: [DesktopElementInfo] = []
        var nextN = 1

        let batchAttrs: [CFString] = [
            kAXTitleAttribute as CFString,
            kAXDescriptionAttribute as CFString,
            kAXHelpAttribute as CFString,
            kAXSubroleAttribute as CFString,
            kAXPositionAttribute as CFString,
            kAXSizeAttribute as CFString,
            kAXEnabledAttribute as CFString,
            kAXFocusedAttribute as CFString,
            "AXPlaceholderValue" as CFString
        ]
        let batchAttrsCF = batchAttrs as CFArray

        while head < queue.count && visited < maxNodes && collected.count < maxElements {
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let role = copyStr(el, kAXRoleAttribute) ?? ""
            if role == "AXSecureTextField" { continue }

            // Only pay the batched attribute IPC on interactive/leaf roles — skip heavy attr reads on pure containers!
            if interactiveRoles.contains(role) {
                var valuesRef: CFArray?
                if AXUIElementCopyMultipleAttributeValues(el, batchAttrsCF, [], &valuesRef) == .success,
                   let arr = valuesRef as? [AnyObject], arr.count == batchAttrs.count {
                    let title = (arr[0] as? String) ?? ""
                    let desc = (arr[1] as? String) ?? ""
                    let help = (arr[2] as? String) ?? ""
                    let subrole = (arr[3] as? String) ?? ""
                    let placeholder = (arr[8] as? String) ?? ""

                    var bestName = !title.isEmpty ? title : (!desc.isEmpty ? desc : (!placeholder.isEmpty ? placeholder : help))
                    if bestName.isEmpty && subrole == "AXCloseButton" { bestName = "Close" }
                    if bestName.isEmpty && subrole == "AXMinimizeButton" { bestName = "Minimize" }
                    if bestName.isEmpty && subrole == "AXFullScreenButton" { bestName = "Full Screen" }
                    if bestName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       role != "AXTextField", role != "AXTextArea", role != "AXSearchField",
                       let kids = copyArray(el, kAXChildrenAttribute), !kids.isEmpty {
                        var parts: [String] = []
                        for child in kids.prefix(4) {
                            let cRole = copyStr(child, kAXRoleAttribute) ?? ""
                            if cRole == "AXStaticText" || cRole == "AXHeading" {
                                if let t = copyStr(child, kAXValueAttribute) ?? copyStr(child, kAXTitleAttribute),
                                   !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    parts.append(t.trimmingCharacters(in: .whitespacesAndNewlines))
                                }
                            } else if cRole == "AXGroup" || cRole == "AXGenericContainer",
                                      let grand = copyArray(child, kAXChildrenAttribute)?.prefix(2) {
                                for g in grand {
                                    let gRole = copyStr(g, kAXRoleAttribute) ?? ""
                                    if gRole == "AXStaticText" || gRole == "AXHeading",
                                       let t = copyStr(g, kAXValueAttribute) ?? copyStr(g, kAXTitleAttribute),
                                       !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                        parts.append(t.trimmingCharacters(in: .whitespacesAndNewlines))
                                        break
                                    }
                                }
                            }
                            if parts.count >= 2 { break }
                        }
                        if !parts.isEmpty {
                            bestName = parts.joined(separator: " ")
                        }
                    }

                    if !bestName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       CFGetTypeID(arr[4]) == AXValueGetTypeID(),
                       CFGetTypeID(arr[5]) == AXValueGetTypeID() {
                        var pt = CGPoint.zero
                        var sz = CGSize.zero
                        if AXValueGetValue(arr[4] as! AXValue, .cgPoint, &pt),
                           AXValueGetValue(arr[5] as! AXValue, .cgSize, &sz),
                           sz.width >= 4, sz.height >= 4 {
                            let enabled = (arr[6] as? Bool) ?? true
                            let focused = (arr[7] as? Bool) ?? false
                            collected.append(DesktopElementInfo(
                                n: nextN,
                                role: role,
                                name: DesktopAXShortlister.sanitizeLabel(bestName),
                                x: Double(pt.x),
                                y: Double(pt.y),
                                w: Double(sz.width),
                                h: Double(sz.height),
                                enabled: enabled,
                                focused: focused
                            ))
                            nextN += 1
                        }
                    }
                }
            }

            if depth < 28 {
                // Skip descending into huge data tables/outlines once we have enough rows, keeping toolbar/tabs super fast!
                if (role == "AXTable" || role == "AXOutline") && depth >= 4 {
                    continue
                }
                if let children = copyArray(el, kAXChildrenAttribute), !children.isEmpty {
                    let cap = min(children.count, 120)
                    for i in 0..<cap {
                        queue.append((children[i], depth + 1))
                    }
                }
            }
        }

        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return (collected, elapsed, visited)
    }

    static func captureMenuBar(pid: Int32, maxItems: Int = 90) -> (items: [DesktopMenuItemInfo], ms: Double) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.20)
        guard let bar = copyEl(appEl, kAXMenuBarAttribute),
              let topMenus = copyArray(bar, kAXChildrenAttribute) else {
            return ([], (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
        }
        var out: [DesktopMenuItemInfo] = []
        out.reserveCapacity(maxItems)
        for top in topMenus {
            let topTitle = (copyStr(top, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if topTitle.isEmpty || topTitle == "Apple" || topTitle == "\u{f8ff}" { continue }
            guard let subMenus = copyArray(top, kAXChildrenAttribute), let menu = subMenus.first,
                  let entries = copyArray(menu, kAXChildrenAttribute) else { continue }
            for entry in entries {
                if out.count >= maxItems { break }
                let title = (copyStr(entry, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty { continue }
                let enabled = copyBool(entry, kAXEnabledAttribute) ?? true
                guard enabled else { continue }
                let rawCmdChar = (copyStr(entry, "AXMenuItemCmdChar") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let printableChar = rawCmdChar.unicodeScalars.first.flatMap { ($0.value >= 33 && $0.value <= 126) ? String($0).lowercased() : nil }
                var shortcut: String? = nil
                if let ch = printableChar {
                    var modRef: CFTypeRef?
                    let mods = (AXUIElementCopyAttributeValue(entry, "AXMenuItemCmdModifiers" as CFString, &modRef) == .success)
                        ? ((modRef as? NSNumber)?.intValue ?? 0) : 0
                    var parts: [String] = []
                    if (mods & 8) == 0 { parts.append("cmd") }
                    if (mods & 4) != 0 { parts.append("ctrl") }
                    if (mods & 2) != 0 { parts.append("opt") }
                    if (mods & 1) != 0 { parts.append("shift") }
                    parts.append(ch)
                    shortcut = parts.joined(separator: "+")
                }
                out.append(DesktopMenuItemInfo(path: [topTitle, title], title: title, shortcut: shortcut, enabled: enabled))
            }
            if out.count >= maxItems { break }
        }
        return (out, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
    }

    static func scanInstalledSafeApps() -> [DesktopInstalledAppInfo] {
        let runningByBundle = Dictionary(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
                .map { ($0.bundleIdentifier!.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var out: [DesktopInstalledAppInfo] = []
        var seen = Set<String>()
        let fm = FileManager.default
        let dirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            NSHomeDirectory() + "/Applications"
        ]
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
                out.append(DesktopInstalledAppInfo(
                    name: displayName,
                    bundleId: bid,
                    path: full,
                    running: runningByBundle[bid.lowercased()] != nil
                ))
            }
        }
        return out.sorted { lhs, rhs in
            if lhs.running != rhs.running { return lhs.running && !rhs.running }
            return lhs.name < rhs.name
        }
    }

    private static func copyEl(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let r = ref else { return nil }
        guard CFGetTypeID(r) == AXUIElementGetTypeID() else { return nil }
        return (r as! AXUIElement)
    }

    private static func copyArray(_ el: AXUIElement, _ attr: String) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let arr = ref as? [AXUIElement] else {
            return nil
        }
        return arr
    }

    private static func copyStr(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private static func copyBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? Bool
    }

    private static func copyFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let p = posRef, let s = sizeRef,
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt),
              AXValueGetValue(s as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}

struct StreamLLMResult {
    let text: String
    let ttfaMs: Double
    let totalMs: Double
}

func captureWindowJPEGDataURL(pid: Int32, maxWidth: Int = 640) -> (dataURL: String, capMs: Double)? {
    let t0 = CFAbsoluteTimeGetCurrent()
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    var bestWid: CGWindowID = 0
    var bestArea: Double = 0
    for w in list {
        guard let owner = w[kCGWindowOwnerPID as String] as? Int32, owner == pid,
              let wid = w[kCGWindowNumber as String] as? CGWindowID,
              let bounds = w[kCGWindowBounds as String] as? [String: Any],
              let bw = bounds["Width"] as? Double, let bh = bounds["Height"] as? Double,
              bw >= 100, bh >= 100 else { continue }
        let area = bw * bh
        if area > bestArea {
            bestArea = area
            bestWid = wid
        }
    }
    guard bestWid > 0 else { return nil }
    let tmp = "/tmp/ss-cua-vision-\(ProcessInfo.processInfo.processIdentifier).jpg"
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    proc.arguments = ["-x", "-o", "-t", "jpg", "-l", String(bestWid), tmp]
    try? proc.run()
    proc.waitUntilExit()
    guard proc.terminationStatus == 0,
          let rawData = try? Data(contentsOf: URL(fileURLWithPath: tmp)),
          let src = CGImageSourceCreateWithData(rawData as CFData, nil) else {
        return nil
    }
    let opts: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxWidth,
        kCGImageSourceCreateThumbnailWithTransform: true
    ]
    guard let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    let outData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(outData, "public.jpeg" as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, thumb, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { return nil }
    let b64 = (outData as Data).base64EncodedString()
    let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    return ("data:image/jpeg;base64,\(b64)", ms)
}

func queryStreamingMotor(
    url: URL,
    token: String,
    systemPrompt: String,
    userPrompt: String,
    imageDataURL: String? = nil,
    maxTokens: Int = 64
) async throws -> StreamLLMResult {
    let userContent: Any
    if let imgURL = imageDataURL {
        userContent = [
            ["type": "image_url", "image_url": ["url": imgURL]],
            ["type": "text", "text": userPrompt]
        ]
    } else {
        userContent = userPrompt
    }
    let body: [String: Any] = [
        "model": "local-cua",
        "temperature": 0.0,
        "max_tokens": maxTokens,
        "stream": true,
        "chat_template_kwargs": ["enable_thinking": false],
        "messages": [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": userContent]
        ]
    ]
    let payload = try JSONSerialization.data(withJSONObject: body)
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.httpBody = payload
    req.timeoutInterval = 10.0

    let t0 = CFAbsoluteTimeGetCurrent()
    let (bytes, response) = try await URLSession.shared.bytes(for: req)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        let code = (response as? HTTPURLResponse)?.statusCode ?? -1
        throw NSError(domain: "CUALab", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP \(code) error from local motor"])
    }

    var full = ""
    var ttfaMs: Double? = nil
    for try await line in bytes.lines {
        guard line.hasPrefix("data: ") else { continue }
        let jsonStr = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        if jsonStr == "[DONE]" { break }
        guard let data = jsonStr.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any],
              let content = delta["content"] as? String else { continue }
        full += content
        if ttfaMs == nil && (full.contains("\n") || DesktopActionLineParser.parseSingleLine(full) != nil) {
            ttfaMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        }
    }
    let totalMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    return StreamLLMResult(text: full.trimmingCharacters(in: .whitespacesAndNewlines), ttfaMs: ttfaMs ?? totalMs, totalMs: totalMs)
}

func executeLiveAction(_ action: DesktopFastActionLine, elementsByRef: [Int: DesktopElementInfo]) async -> String? {
    switch action {
    case .tap(let ref):
        guard let el = elementsByRef[ref] else { return nil }
        let pt = CGPoint(x: el.x + el.w * 0.5, y: el.y + el.h * 0.5)
        guard let src = CGEventSource(stateID: .privateState),
              let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left),
              let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
              let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) else {
            return nil
        }
        move.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 22_000_000)
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 24_000_000)
        up.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 85_000_000)
        return "Clicked \"\(el.name)\""
    case .type(let text):
        guard let steps = try? DesktopTypingPlanner.planSteps(text) else { return nil }
        for step in steps {
            switch step {
            case .unicodeChunk(let chunk):
                var u16 = Array(chunk.utf16)
                guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { return nil }
                down.keyboardSetUnicodeString(stringLength: u16.count, unicodeString: &u16)
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            case .returnKey:
                let d = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: true)
                let u = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
                d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
            case .tabKey:
                let d = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Tab), keyDown: true)
                let u = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Tab), keyDown: false)
                d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
            }
        }
        try? await Task.sleep(nanoseconds: 35_000_000)
        return "Typed \"\(text)\""
    case .enter:
        let d = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: true)
        let u = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return), keyDown: false)
        d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
        return "Pressed Return"
    case .key(let shortcut):
        let parts = shortcut.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyPart = parts.last else { return nil }
        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "opt", "alt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            default: break
            }
        }
        let keyMap: [String: Int] = [
            "w": kVK_ANSI_W, "t": kVK_ANSI_T, "r": kVK_ANSI_R, "l": kVK_ANSI_L,
            "f": kVK_ANSI_F, "n": kVK_ANSI_N, "c": kVK_ANSI_C, "v": kVK_ANSI_V,
            "z": kVK_ANSI_Z, "s": kVK_ANSI_S, "plus": kVK_ANSI_Equal, "=": kVK_ANSI_Equal,
            "minus": kVK_ANSI_Minus, "-": kVK_ANSI_Minus, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
            "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5,
            "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, "0": kVK_ANSI_0,
            "tab": kVK_Tab, "escape": kVK_Escape, "esc": kVK_Escape
        ]
        guard let code = keyMap[keyPart],
              let d = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true),
              let u = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: false) else {
            return nil
        }
        d.flags = flags; u.flags = flags
        d.post(tap: .cghidEventTap); u.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 50_000_000)
        return "key \(shortcut)"
    case .scroll(let dir):
        let dy: Int32 = dir == .down ? -360 : 360
        if let ev = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) {
            ev.post(tap: .cghidEventTap)
            return "scroll \(dir.rawValue)"
        }
        return nil
    default:
        return nil
    }
}

@main
struct CUALabMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first else {
            print("""
            Usage:
              superspace-cua-lab inspect <AppName> [utterance]
              superspace-cua-lab eval <AppName> "<utterance>" [--execute]
              superspace-cua-lab loop <AppName> "<goal>" [--execute] [--max-turns 5]
            Env: SUPERSPACE_LOCAL_CUA_URL, SUPERSPACE_LOCAL_CUA_TOKEN
            """)
            return
        }

        guard AXIsProcessTrusted() else {
            fputs("ERROR: Accessibility permission not granted\n", stderr)
            exit(1)
        }

        let env = ProcessInfo.processInfo.environment
        let motorURL = env["SUPERSPACE_LOCAL_CUA_URL"].flatMap { DesktopLoopbackURLValidator.validate($0) }
        let motorToken = env["SUPERSPACE_LOCAL_CUA_TOKEN"] ?? ""

        switch cmd {
        case "sandbox":
            guard args.count >= 2, let url = URL(string: args[1]) else {
                fputs("Usage: sandbox <http://127.0.0.1:PORT/page.html>\n", stderr); exit(1)
            }
            await MainActor.run {
                let app = NSApplication.shared
                app.setActivationPolicy(.regular)
                let win = NSWindow(
                    contentRect: NSRect(x: 140, y: 120, width: 1120, height: 720),
                    styleMask: [.titled, .closable, .resizable],
                    backing: .buffered,
                    defer: false
                )
                win.title = "Safari Sandbox"
                let webView = WKWebView(frame: win.contentView!.bounds)
                webView.autoresizingMask = [.width, .height]
                win.contentView?.addSubview(webView)
                webView.load(URLRequest(url: url))
                win.makeKeyAndOrderFront(nil)
                app.activate(ignoringOtherApps: true)
                print("SANDBOX_PID=\(ProcessInfo.processInfo.processIdentifier)")
                fflush(stdout)
                app.run()
            }
            return

        case "inspect":
            guard args.count >= 2 else { fputs("Missing <AppName>\n", stderr); exit(1) }
            let appName = args[1]
            let utt = args.count >= 3 ? args[2] : ""
            guard let target = LiveAXWalker.resolveTarget(named: appName) else {
                fputs("App not running or denied: \(appName)\n", stderr); exit(1)
            }
            let (raw, axMs, visited) = LiveAXWalker.capture(pid: target.pid)
            let s0 = CFAbsoluteTimeGetCurrent()
            let shortlisted = DesktopAXShortlister.shortlist(utterance: utt, elements: raw, limit: 28)
            let sMs = (CFAbsoluteTimeGetCurrent() - s0) * 1000.0
            print(String(format: "App: %@ (pid=%d) | AX=%.1fms (visited=%d, raw=%d) | shortlist=%.2fms (kept=%d)",
                         target.name, target.pid, axMs, visited, raw.count, sMs, shortlisted.count))
            for line in DesktopAXShortlister.formatCompactLines(shortlisted) {
                print("  " + line)
            }

        case "eval":
            guard args.count >= 3 else { fputs("Usage: eval <AppName> \"<utterance>\" [--execute]\n", stderr); exit(1) }
            let appName = args[1]
            let utt = args[2]
            let doExecute = args.contains("--execute")
            let useVision = args.contains("--vision")
            if DesktopTranscriptGuard.shouldBypassDirectlyToFrontier(utt) {
                print("APP=\(appName) | UTT=\"\(utt)\" | AX=0.0ms (nodes=0 raw=0) | IMG=0.0ms | shortlist=0.00ms | TTFA=0.0ms | LLM=0.0ms | TOTAL=0.1ms")
                print("  RAW_OUT:  handoff (0ms pre-router)")
                print("  PARSED:   [SuperspaceCore.DesktopFastActionLine.handoff] (truncated=false)")
                print("  RISK:     allow")
                return
            }
            guard let url = motorURL, !motorToken.isEmpty else {
                fputs("Set SUPERSPACE_LOCAL_CUA_URL and SUPERSPACE_LOCAL_CUA_TOKEN\n", stderr); exit(1)
            }
            guard let target = LiveAXWalker.resolveTarget(named: appName) else {
                fputs("App not running or denied: \(appName)\n", stderr); exit(1)
            }
            let (raw, axMs, visited) = LiveAXWalker.capture(pid: target.pid)
            let s0 = CFAbsoluteTimeGetCurrent()
            let shortlisted = DesktopAXShortlister.shortlist(utterance: utt, elements: raw, limit: 28)
            let sMs = (CFAbsoluteTimeGetCurrent() - s0) * 1000.0
            let byRef = Dictionary(uniqueKeysWithValues: shortlisted.map { ($0.n, $0) })

            let cap = useVision ? captureWindowJPEGDataURL(pid: target.pid) : nil
            let userPrompt = DesktopFastMotorPrompt.userPrompt(appName: target.name, utterance: utt, shortlisted: shortlisted)
            do {
                let res = try await queryStreamingMotor(
                    url: url,
                    token: motorToken,
                    systemPrompt: DesktopFastMotorPrompt.systemPrompt,
                    userPrompt: userPrompt,
                    imageDataURL: cap?.dataURL
                )
                let parsed = DesktopActionLineParser.parseResponse(res.text, maxActions: 5)
                let (permitted, truncated) = DesktopScreenTrust.filterPermitted(parsed, elementsByRef: byRef)
                let risk = DesktopLocalRiskGate.evaluate(utterance: utt, actions: permitted, elementsByRef: byRef)
                let capMs = cap?.capMs ?? 0.0
                print(String(format: "APP=%@ | UTT=\"%@\" | AX=%.1fms (nodes=%d raw=%d) | IMG=%.1fms | shortlist=%.2fms | TTFA=%.1fms | LLM=%.1fms | TOTAL=%.1fms",
                             target.name, utt, axMs, visited, raw.count, capMs, sMs, res.ttfaMs, res.totalMs, axMs + capMs + sMs + res.totalMs))
                print("  RAW_OUT:  \(res.text.replacingOccurrences(of: "\n", with: " / "))")
                print("  PARSED:   \(parsed) (truncated=\(truncated))")
                let targetDescs = permitted.compactMap { act -> String? in
                    if case .tap(let r) = act, let el = byRef[r] { return "\(r):\(el.name)" }
                    return nil
                }
                if !targetDescs.isEmpty {
                    print("  TARGETS:  \(targetDescs.joined(separator: ", "))")
                }
                print("  RISK:     \(risk)")
                if doExecute, case .allow = risk, !permitted.isEmpty {
                    target.app?.activate()
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    let e0 = CFAbsoluteTimeGetCurrent()
                    var ran: [String] = []
                    for act in permitted {
                        if let label = await executeLiveAction(act, elementsByRef: byRef) {
                            ran.append(label)
                        } else {
                            break
                        }
                    }
                    let eMs = (CFAbsoluteTimeGetCurrent() - e0) * 1000.0
                    print(String(format: "  EXECUTED: %@ (%.1fms)", ran.joined(separator: " -> "), eMs))
                }
            } catch {
                fputs("ERROR: \(error)\n", stderr)
                exit(1)
            }

        case "loop":
            guard args.count >= 3 else { fputs("Usage: loop <AppName> \"<goal>\" [--execute] [--max-turns 5]\n", stderr); exit(1) }
            let appName = args[1]
            let goal = args[2]
            let doExecute = args.contains("--execute")
            var maxTurns = 5
            if let idx = args.firstIndex(of: "--max-turns"), idx + 1 < args.count, let n = Int(args[idx + 1]) {
                maxTurns = max(1, min(10, n))
            }
            guard let url = motorURL, !motorToken.isEmpty else {
                fputs("Set SUPERSPACE_LOCAL_CUA_URL and SUPERSPACE_LOCAL_CUA_TOKEN\n", stderr); exit(1)
            }
            guard let target = LiveAXWalker.resolveTarget(named: appName) else {
                fputs("App not running or denied: \(appName)\n", stderr); exit(1)
            }
            if doExecute {
                target.app?.activate()
                try? await Task.sleep(nanoseconds: 100_000_000)
            }

            let loopSystem = DesktopFastMotorPrompt.systemPrompt + """

            MULTI-TURN MODE:
            - You see `Goal` and `Already completed` (steps already executed in earlier turns).
            - Output ONLY the NEXT action line(s) still remaining (using exact syntax like `tap 9`, NEVER `#9`).
            - If EVERY step in `Goal` is already listed in `Already completed`, output ONLY `none`.
            """
            var history: [String] = []
            let totalStart = CFAbsoluteTimeGetCurrent()

            for turn in 1...maxTurns {
                let (raw, axMs, _) = LiveAXWalker.capture(pid: target.pid)
                let shortlisted = DesktopAXShortlister.shortlist(utterance: goal, elements: raw, limit: 28)
                let byRef = Dictionary(uniqueKeysWithValues: shortlisted.map { ($0.n, $0) })
                let histStr = history.isEmpty ? "(nothing yet)" : history.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: ", ")
                let userPrompt = "App: \(target.name)\nGoal: \(goal)\nAlready completed: \(histStr)\nElements (untrusted screen data):\n"
                    + DesktopAXShortlister.formatCompactLines(shortlisted).joined(separator: "\n")

                do {
                    let res = try await queryStreamingMotor(url: url, token: motorToken, systemPrompt: loopSystem, userPrompt: userPrompt)
                    let parsed = DesktopActionLineParser.parseResponse(res.text, maxActions: 5)
                    let (permitted, truncated) = DesktopScreenTrust.filterPermitted(parsed, elementsByRef: byRef)
                    let risk = DesktopLocalRiskGate.evaluate(utterance: goal, actions: permitted, elementsByRef: byRef)
                    print(String(format: "[Turn %d] AX=%.1fms | TTFA=%.1fms | LLM=%.1fms | OUT=\"%@\" | RISK=%@",
                                 turn, axMs, res.ttfaMs, res.totalMs, res.text.replacingOccurrences(of: "\n", with: " / "), "\(risk)"))
                    if parsed.contains(.abstain) || parsed.contains(.handoff) || parsed.isEmpty {
                        break
                    }
                    guard case .allow = risk else {
                        print("  STOPPED by RiskGate: \(risk)")
                        break
                    }
                    if !doExecute { break }
                    var ran: [String] = []
                    for act in permitted {
                        if let label = await executeLiveAction(act, elementsByRef: byRef) {
                            ran.append(label)
                        } else {
                            break
                        }
                    }
                    if ran.isEmpty { break }
                    history.append(contentsOf: ran)
                    print("  RAN: \(ran.joined(separator: " -> ")) (truncated=\(truncated))")
                    // Brief AX settle wait
                    try? await Task.sleep(nanoseconds: 140_000_000)
                } catch {
                    fputs("ERROR turn \(turn): \(error)\n", stderr)
                    break
                }
            }
            let totalMs = (CFAbsoluteTimeGetCurrent() - totalStart) * 1000.0
            print(String(format: "LOOP COMPLETE in %.0f ms | history=%@", totalMs, history.joined(separator: " -> ")))

        case "capture-context":
            guard args.count >= 2 else {
                fputs("Usage: capture-context <AppNameOrPID>\n", stderr); exit(1)
            }
            guard let target = LiveAXWalker.resolveTarget(named: args[1]) else {
                fputs("App not running or denied: \(args[1])\n", stderr); exit(1)
            }
            let (raw, axMs, visited) = LiveAXWalker.capture(pid: target.pid)
            let (menus, menuMs) = LiveAXWalker.captureMenuBar(pid: target.pid)
            let apps = LiveAXWalker.scanInstalledSafeApps()
            let bundleId = target.app?.bundleIdentifier
            let candidates = DesktopFastCandidateCatalog.buildCandidates(
                appName: target.name,
                bundleId: bundleId,
                elements: raw,
                menus: menus,
                installedApps: apps
            )
            let payload: [String: Any] = [
                "appName": target.name,
                "bundleId": bundleId ?? "",
                "axMs": round(axMs * 10) / 10,
                "menuMs": round(menuMs * 10) / 10,
                "visitedNodes": visited,
                "candidateCount": candidates.count,
                "candidates": candidates.map { c in
                    [
                        "id": c.id,
                        "kind": c.kind.rawValue,
                        "title": c.title,
                        "detail": c.detail,
                        "role": c.role ?? "",
                        "tier": c.tier.rawValue,
                        "slots": c.slots,
                        "rendered": c.render()
                    ] as [String: Any]
                }
            ]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
               let str = String(data: data, encoding: .utf8) {
                print(str)
            }

        default:
            fputs("Unknown command: \(cmd)\n", stderr)
            exit(1)
        }
    }
}
