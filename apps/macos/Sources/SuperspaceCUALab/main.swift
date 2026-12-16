import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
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
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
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

    static func capture(app: NSRunningApplication, maxNodes: Int = 600, maxElements: Int = 250) -> (elements: [DesktopElementInfo], axMs: Double, visitedNodes: Int) {
        let t0 = CFAbsoluteTimeGetCurrent()
        let pid = app.processIdentifier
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
            kAXFocusedAttribute as CFString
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

                    var bestName = !title.isEmpty ? title : (!desc.isEmpty ? desc : help)
                    if bestName.isEmpty && subrole == "AXCloseButton" { bestName = "Close" }
                    if bestName.isEmpty && subrole == "AXMinimizeButton" { bestName = "Minimize" }
                    if bestName.isEmpty && subrole == "AXFullScreenButton" { bestName = "Full Screen" }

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
                    let cap = min(children.count, 48)
                    for i in 0..<cap {
                        queue.append((children[i], depth + 1))
                    }
                }
            }
        }

        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        return (collected, elapsed, visited)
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

func queryStreamingMotor(
    url: URL,
    token: String,
    systemPrompt: String,
    userPrompt: String,
    maxTokens: Int = 64
) async throws -> StreamLLMResult {
    let body: [String: Any] = [
        "model": "local-cua",
        "temperature": 0.0,
        "max_tokens": maxTokens,
        "stream": true,
        "chat_template_kwargs": ["enable_thinking": false],
        "messages": [
            ["role": "system", "content": systemPrompt],
            ["role": "user", "content": userPrompt]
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
        throw NSError(domain: "CUALab", code: 1, userInfo: [NSLocalizedDescriptionKey: "HTTP error from local motor"])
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
        guard let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left),
              let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
              let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) else {
            return nil
        }
        move.post(tap: .cghidEventTap)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 55_000_000)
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
        case "inspect":
            guard args.count >= 2 else { fputs("Missing <AppName>\n", stderr); exit(1) }
            let appName = args[1]
            let utt = args.count >= 3 ? args[2] : ""
            guard let app = LiveAXWalker.findSafeApp(named: appName) else {
                fputs("App not running or denied: \(appName)\n", stderr); exit(1)
            }
            let (raw, axMs, visited) = LiveAXWalker.capture(app: app)
            let s0 = CFAbsoluteTimeGetCurrent()
            let shortlisted = DesktopAXShortlister.shortlist(utterance: utt, elements: raw, limit: 24)
            let sMs = (CFAbsoluteTimeGetCurrent() - s0) * 1000.0
            print(String(format: "App: %@ (pid=%d) | AX=%.1fms (visited=%d, raw=%d) | shortlist=%.2fms (kept=%d)",
                         app.localizedName ?? appName, app.processIdentifier, axMs, visited, raw.count, sMs, shortlisted.count))
            for line in DesktopAXShortlister.formatCompactLines(shortlisted) {
                print("  " + line)
            }

        case "eval":
            guard args.count >= 3 else { fputs("Usage: eval <AppName> \"<utterance>\" [--execute]\n", stderr); exit(1) }
            let appName = args[1]
            let utt = args[2]
            let doExecute = args.contains("--execute")
            guard let url = motorURL, !motorToken.isEmpty else {
                fputs("Set SUPERSPACE_LOCAL_CUA_URL and SUPERSPACE_LOCAL_CUA_TOKEN\n", stderr); exit(1)
            }
            guard let app = LiveAXWalker.findSafeApp(named: appName) else {
                fputs("App not running or denied: \(appName)\n", stderr); exit(1)
            }
            let (raw, axMs, visited) = LiveAXWalker.capture(app: app)
            let s0 = CFAbsoluteTimeGetCurrent()
            let shortlisted = DesktopAXShortlister.shortlist(utterance: utt, elements: raw, limit: 24)
            let sMs = (CFAbsoluteTimeGetCurrent() - s0) * 1000.0
            let byRef = Dictionary(uniqueKeysWithValues: shortlisted.map { ($0.n, $0) })

            let userPrompt = DesktopFastMotorPrompt.userPrompt(appName: app.localizedName ?? appName, utterance: utt, shortlisted: shortlisted)
            do {
                let res = try await queryStreamingMotor(url: url, token: motorToken, systemPrompt: DesktopFastMotorPrompt.systemPrompt, userPrompt: userPrompt)
                let parsed = DesktopActionLineParser.parseResponse(res.text, maxActions: 5)
                let (permitted, truncated) = DesktopScreenTrust.filterPermitted(parsed, elementsByRef: byRef)
                let risk = DesktopLocalRiskGate.evaluate(utterance: utt, actions: permitted, elementsByRef: byRef)
                print(String(format: "APP=%@ | UTT=\"%@\" | AX=%.1fms (nodes=%d raw=%d) | shortlist=%.2fms | TTFA=%.1fms | LLM=%.1fms | TOTAL=%.1fms",
                             app.localizedName ?? appName, utt, axMs, visited, raw.count, sMs, res.ttfaMs, res.totalMs, axMs + sMs + res.totalMs))
                print("  RAW_OUT:  \(res.text.replacingOccurrences(of: "\n", with: " / "))")
                print("  PARSED:   \(parsed) (truncated=\(truncated))")
                print("  RISK:     \(risk)")
                if doExecute, case .allow = risk, !permitted.isEmpty {
                    app.activate()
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
            guard let app = LiveAXWalker.findSafeApp(named: appName) else {
                fputs("App not running or denied: \(appName)\n", stderr); exit(1)
            }
            if doExecute {
                app.activate()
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
                let (raw, axMs, _) = LiveAXWalker.capture(app: app)
                let shortlisted = DesktopAXShortlister.shortlist(utterance: goal, elements: raw, limit: 28)
                let byRef = Dictionary(uniqueKeysWithValues: shortlisted.map { ($0.n, $0) })
                let histStr = history.isEmpty ? "(nothing yet)" : history.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: ", ")
                let userPrompt = "App: \(app.localizedName ?? appName)\nGoal: \(goal)\nAlready completed: \(histStr)\nElements (untrusted screen data):\n"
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

        default:
            fputs("Unknown command: \(cmd)\n", stderr)
            exit(1)
        }
    }
}
