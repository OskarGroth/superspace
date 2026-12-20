import AppKit
import Foundation
import Metal
import SuperspaceCore

/// Headless deterministic semantic UI & 2x Display P3 Metal compositor inspector (`--agent-inspect`).
///
/// Mirrors ZeroKit's autonomous verification loop for Superspace:
/// - Renders strictly offscreen at 2x Retina Display P3 (zero visible window, zero network requests).
/// - Dumps deterministic `HitRegion`s (with resolved semantic IDs, clip rects, z-order) + live
///   `WorkspaceAccessibilityBridge` hierarchy + frame/atlas metrics as JSON to stdout.
/// - Executes ordered scripted `--actions` (`step`, `click`, `diagnose_click`, `scroll`, `resize`,
///   `type`, `key`, `theme`) and verifies non-blank framebuffer, AX presence, zero atlas resets,
///   zero ghost-click failures, and zero network requests under `--assert-invariants`.
enum AgentInspectCLI {
    enum InspectError: LocalizedError {
        case metalUnavailable
        case invalidScene(String)
        case invalidActionsJSON(String)
        case offscreenEncodeFailed

        var errorDescription: String? {
            switch self {
            case .metalUnavailable: return "No Metal GPU device available."
            case .invalidScene(let s): return "Unknown --scene '\(s)'."
            case .invalidActionsJSON(let s): return "Invalid --actions JSON: \(s)"
            case .offscreenEncodeFailed: return "Offscreen Metal Display P3 encode failed."
            }
        }
    }

    static let validScenes: [String] = [
        "empty", "split", "approval", "surface", "diffs", "settings",
        "palette", "new-session", "constellation", "flow", "menubar", "ambient"
    ]

    static func runCLI(arguments: [String]) -> Int32 {
        do {
            let passed = try execute(arguments: arguments)
            return passed ? 0 : 1
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            fflush(stderr)
            return 2
        }
    }

    private static func argValue(_ flag: String, in args: [String]) -> String? {
        for i in 0..<args.count {
            let a = args[i]
            if a == flag, i + 1 < args.count {
                return args[i + 1]
            }
            if a.hasPrefix("\(flag)=") {
                return String(a.dropFirst(flag.count + 1))
            }
        }
        return nil
    }

    private static func execute(arguments args: [String]) throws -> Bool {
        let sceneName = (argValue("--scene", in: args) ?? "split").lowercased()
        let isLightInitial = args.contains("--light")
        let assertInvariants = args.contains("--assert-invariants")
        let screenshotPath = argValue("--screenshot", in: args)
        let actionsJSON = argValue("--actions", in: args)
        let includeAXTree = !args.contains("--no-ax")

        var vpW: CGFloat = 1360
        var vpH: CGFloat = 860
        if let sz = argValue("--size", in: args) {
            let parts = sz.lowercased().split(separator: "x")
            if parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]), w >= 320, h >= 240 {
                vpW = CGFloat(w)
                vpH = CGFloat(h)
            }
        }
        let scale: Float = {
            if let raw = argValue("--scale", in: args), let v = Float(raw), v >= 1.0, v <= 3.0 {
                return v
            }
            return 2.0
        }()

        guard validScenes.contains(sceneName) else {
            throw InspectError.invalidScene(sceneName)
        }
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw InspectError.metalUnavailable
        }

        // Headless AppKit setup: no dock icon, no window ordered front, no focus steal.
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)

        let tempStateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("superspace-agent-inspect-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempStateDir) }

        let hostURL = URL(string: "http://127.0.0.1:4317")!
        let state = WorkspaceState(hostURL: hostURL, demoMode: true)
        state.showHud = false
        let client = try SuperspaceClient(
            baseURL: hostURL,
            stateDir: tempStateDir.path,
            state: state,
            offlineOnly: true
        )
        let win = FramelessSuperspaceWindow(
            contentRect: NSRect(x: 0, y: 0, width: vpW, height: vpH),
            startInOSPlane: false
        )
        let view = try MetalWorkspaceView(frame: win.contentLayoutRect, device: device, state: state, client: client)
        view.inHarnessMode = true
        view.suppressOverlayComposer = true
        view.backingScaleOverride = CGFloat(scale)
        view.metalLayer.contentsScale = CGFloat(scale)
        win.contentView = view
        defer {
            view.shutdown()
            client.stop()
        }

        // Seed deterministic offline synthetic workspace data.
        seedScene(sceneName, isLight: isLightInitial, view: view, state: state)

        struct RenderSnapshot {
            let scene: RenderScene
            let image: CGImage
            let prepareMs: Double
            let gpuMs: Double
        }

        func captureSnapshot(savePath: String? = nil) throws -> RenderSnapshot {
            let t0 = CACurrentMediaTime()
            let built = view.renderer.prepareScene(
                state: state,
                windowW: Float(vpW),
                windowH: Float(vpH),
                scale: scale,
                useNativeOverlayComposer: false,
                appWindowProvider: view.appWindowBridge,
                publishScene: true
            )
            let prepareMs = (CACurrentMediaTime() - t0) * 1000.0
            state.applyScrollMetrics(from: built)
            guard let out = view.renderer.encodeOffscreenDisplayP3(
                scene: built,
                state: state,
                captureToPNGPath: savePath,
                appWindowProvider: view.appWindowBridge,
                forceContoursRefresh: true
            ) else {
                throw InspectError.offscreenEncodeFailed
            }
            return RenderSnapshot(scene: built, image: out.image, prepareMs: prepareMs, gpuMs: out.gpuMs)
        }

        var snap = try captureSnapshot()
        var actionLog: [[String: Any]] = []
        var failedDiagnoses: [[String: Any]] = []
        var failedActions: [[String: Any]] = []

        if let actionsJSON {
            guard let data = actionsJSON.data(using: .utf8),
                  let parsed = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                throw InspectError.invalidActionsJSON("Expected a JSON array of action objects.")
            }
            for act in parsed {
                let op = (act["op"] as? String ?? "").lowercased()
                switch op {
                case "step":
                    let frames = max(1, min(600, act["frames"] as? Int ?? 1))
                    let dt = max(1.0 / 240.0, min(1.0 / 20.0, act["dt"] as? Double ?? (1.0 / 120.0)))
                    for _ in 0..<frames {
                        state.stepSprings(dt: dt)
                    }
                    snap = try captureSnapshot()
                    actionLog.append(["op": "step", "frames": frames, "dt": dt, "ok": true])

                case "theme":
                    let light = (act["light"] as? Bool) ?? !state.lightModeTarget
                    state.setLightMode(light, immediate: true)
                    snap = try captureSnapshot()
                    actionLog.append(["op": "theme", "light": light, "ok": true])

                case "resize":
                    let nw = CGFloat(max(320.0, act["width"] as? Double ?? Double(vpW)))
                    let nh = CGFloat(max(240.0, act["height"] as? Double ?? Double(vpH)))
                    vpW = nw
                    vpH = nh
                    win.setContentSize(NSSize(width: vpW, height: vpH))
                    view.frame = NSRect(x: 0, y: 0, width: vpW, height: vpH)
                    snap = try captureSnapshot()
                    actionLog.append(["op": "resize", "width": Double(vpW), "height": Double(vpH), "ok": true])

                case "scroll":
                    let dy = act["dy"] as? Double ?? 0
                    let target = (act["target"] as? String ?? "chat").lowercased()
                    switch target {
                    case "diffs":
                        let next = max(0, min(state.diffMaxScrollY, state.diffScrollY + dy))
                        state.diffScrollY = next
                        state.diffScrollSpring.snap(to: next)
                    case "settings":
                        let next = max(0, min(state.settingsMaxScrollY, state.settingsScrollY + dy))
                        state.settingsScrollY = next
                        state.settingsScrollSpring.snap(to: next)
                    case "sidebar":
                        let next = max(0, min(state.sidebarMaxScrollY, state.sidebarScrollY + dy))
                        state.sidebarScrollY = next
                        state.sidebarScrollSpring.snap(to: next)
                    case "surface":
                        let next = max(0, min(state.artifactMaxScrollY, state.artifactScrollY + dy))
                        state.artifactScrollY = next
                        state.artifactScrollSpring.snap(to: next)
                    case "flow":
                        let next = max(0, min(state.flowMaxScrollY, state.flowScrollY + dy))
                        state.flowScrollY = next
                        state.flowScrollSpring.snap(to: next)
                    default:
                        let next = max(0, min(state.threadMaxScrollY, state.threadScrollY - dy))
                        state.threadScrollY = next
                        state.scrollSpring.snap(to: next)
                    }
                    snap = try captureSnapshot()
                    actionLog.append(["op": "scroll", "target": target, "dy": dy, "ok": true])

                case "type":
                    guard let text = act["text"] as? String, !text.isEmpty else {
                        let rec: [String: Any] = ["op": "type", "ok": false, "reason": "missingText"]
                        actionLog.append(rec)
                        failedActions.append(rec)
                        continue
                    }
                    if view.renderer.commandPalette.isOpen {
                        view.renderer.commandPalette.queryEditor.insertSingleLineText(text, maxLength: 160)
                        view.renderer.commandPalette.updateQuery(view.renderer.commandPalette.queryEditor.text, state: state)
                    } else if state.newSessionSheet.isOpen {
                        if state.newSessionSheet.folderBrowserOpen {
                            state.newSessionSheet.folderSearchEditor.insertSingleLineText(text, maxLength: 160)
                            state.newSessionSheet.folderSearchQuery = state.newSessionSheet.folderSearchEditor.text
                        } else {
                            state.newSessionSheet.promptEditor.insertText(text)
                        }
                    } else {
                        view.controller.setFocus(.composer)
                        state.composerEditor.insertText(text)
                    }
                    snap = try captureSnapshot()
                    actionLog.append(["op": "type", "text": text, "ok": true])

                case "key":
                    let keyName = (act["key"] as? String ?? "").lowercased()
                    var mods: KeyModifiers = []
                    if (act["cmd"] as? Bool) == true { mods.insert(.command) }
                    if (act["shift"] as? Bool) == true { mods.insert(.shift) }
                    if (act["option"] as? Bool) == true { mods.insert(.option) }
                    if (act["ctrl"] as? Bool) == true { mods.insert(.control) }
                    guard let (keyCode, chars) = mapKeyName(keyName) else {
                        let rec: [String: Any] = ["op": "key", "key": keyName, "ok": false, "reason": "unsupportedKey"]
                        actionLog.append(rec)
                        failedActions.append(rec)
                        continue
                    }
                    let route = KeyEventRouter.route(
                        event: KeyEvent(keyCode: keyCode, characters: chars, charactersIgnoringModifiers: chars, modifiers: mods),
                        controller: view.controller,
                        scene: snap.scene
                    )
                    let handled: Bool
                    switch route {
                    case .handled:
                        handled = true
                    case .interpretTextInput:
                        if !chars.isEmpty {
                            state.composerEditor.insertText(chars)
                            handled = true
                        } else {
                            handled = false
                        }
                    default:
                        handled = false
                    }
                    snap = try captureSnapshot()
                    if handled {
                        actionLog.append(["op": "key", "key": keyName, "ok": true, "handled": true])
                    } else {
                        let rec: [String: Any] = ["op": "key", "key": keyName, "ok": false, "handled": false, "reason": "keyNotHandled"]
                        actionLog.append(rec)
                        failedActions.append(rec)
                    }

                case "click", "diagnose_click":
                    let targetID = act["id"] as? String
                    var clickPt: CGPoint? = nil
                    if let tid = targetID {
                        guard let match = snap.scene.hitRegion(forID: tid) else {
                            let rec: [String: Any] = ["op": op, "target": tid, "ok": false, "reason": "targetNotInScene"]
                            actionLog.append(rec)
                            failedDiagnoses.append(rec)
                            continue
                        }
                        let eff = match.region.effectiveClickableRectPt
                        if eff.width <= 0.5 || eff.height <= 0.5 {
                            let rec: [String: Any] = ["op": op, "target": tid, "ok": false, "reason": "clippedByAncestor"]
                            actionLog.append(rec)
                            failedDiagnoses.append(rec)
                            continue
                        }
                        clickPt = CGPoint(x: eff.midX, y: eff.midY)
                    } else if let x = act["x"] as? Double, let y = act["y"] as? Double {
                        clickPt = CGPoint(x: x, y: y)
                    }
                    guard let pt = clickPt else {
                        let rec: [String: Any] = ["op": op, "target": targetID ?? "unknown", "ok": false, "reason": "missingTargetOrPoint"]
                        actionLog.append(rec)
                        failedActions.append(rec)
                        continue
                    }

                    var diagDict: [String: Any] = [:]
                    var reachable = true
                    if let tid = targetID {
                        let diag = snap.scene.diagnoseClick(at: pt, intendedTargetID: tid)
                        reachable = diag.reachable
                        diagDict = [
                            "target": diag.target,
                            "pointPt": diag.pointPt,
                            "visible": diag.visible,
                            "enabled": diag.enabled,
                            "reachable": diag.reachable,
                            "actualWinner": diag.actualWinner as Any,
                            "interceptedBy": diag.interceptedBy as Any,
                            "reason": diag.reason,
                            "candidateCount": diag.candidateCount
                        ]
                        if !diag.reachable {
                            failedDiagnoses.append(diagDict)
                        }
                    }

                    if op == "click" && reachable {
                        if let top = snap.scene.topHitRegion(at: pt), top.isEnabled {
                            view.controller.handle(action: top.action)
                            state.snapSpaceSlotTransitions()
                            snap = try captureSnapshot()
                        } else {
                            reachable = false
                            let rec: [String: Any] = ["op": op, "target": targetID ?? "\(Int(pt.x)),\(Int(pt.y))", "ok": false, "reason": "noHitAtPoint"]
                            actionLog.append(rec)
                            failedActions.append(rec)
                            continue
                        }
                    }

                    actionLog.append([
                        "op": op,
                        "target": targetID ?? "\(Int(pt.x)),\(Int(pt.y))",
                        "ok": reachable,
                        "diagnostic": diagDict
                    ])

                default:
                    let rec: [String: Any] = ["op": op, "ok": false, "reason": "unsupportedOp"]
                    actionLog.append(rec)
                    failedActions.append(rec)
                }
            }
        }

        if let screenshotPath {
            _ = MetalRenderer.saveCGImageToPNG(snap.image, path: screenshotPath)
        }

        // Query live NSAccessibility hierarchy from WorkspaceAccessibilityBridge
        var axRoleSet = Set<String>()
        var axTotalNodeCount = 0
        var axTreeDTO: [[String: Any]] = []
        if includeAXTree {
            func serializeAX(_ item: Any) -> [String: Any]? {
                guard let el = item as? NSAccessibilityElement else { return nil }
                axTotalNodeCount += 1
                let roleRaw = el.accessibilityRole()?.rawValue ?? "AXUnknown"
                axRoleSet.insert(roleRaw)
                let kids = el.accessibilityChildren() ?? []
                var node: [String: Any] = [
                    "id": el.accessibilityIdentifier() ?? "",
                    "role": roleRaw,
                    "label": el.accessibilityLabel() ?? "",
                    "enabled": el.isAccessibilityEnabled(),
                    "childCount": kids.count
                ]
                if let val = el.accessibilityValue() as? String, !val.isEmpty {
                    node["value"] = String(val.prefix(120))
                }
                let childNodes = kids.compactMap { serializeAX($0) }
                if !childNodes.isEmpty {
                    node["children"] = childNodes
                }
                return node
            }
            let roots = view.accessibilityBridge.children()
            axTreeDTO = roots.compactMap { serializeAX($0) }
        }

        let resolvedIDs = snap.scene.deduplicatedHitRegionIDs()
        let hitRegionsDTO: [[String: Any]] = snap.scene.hitRegions.enumerated().map { idx, r in
            var entry: [String: Any] = [
                "id": resolvedIDs[idx],
                "label": r.accessibilityLabel ?? "",
                "region": r.region.rawValue,
                "semantics": r.semantics.kindName,
                "rect": rectDTO(r.rectPt),
                "zOrder": r.zOrder ?? idx,
                "isEnabled": r.isEnabled
            ]
            if let clip = r.clipRectPt {
                entry["clipRect"] = rectDTO(clip)
            }
            return entry
        }

        let fbCheck = MetalRenderer.verifyNonBlankFramebuffer(snap.image)
        let colorSpaceName = (snap.image.colorSpace?.name as String?) ?? "unknown"
        let isDisplayP3 = colorSpaceName == (CGColorSpace.displayP3 as String)

        let checks: [[String: Any]] = [
            ["name": "non_empty_framebuffer", "passed": fbCheck.passed, "lumaRange": fbCheck.lumaRange],
            ["name": "display_p3_color_space", "passed": isDisplayP3, "colorSpace": colorSpaceName],
            ["name": "has_hit_regions", "passed": !hitRegionsDTO.isEmpty, "count": hitRegionsDTO.count],
            ["name": "has_ax_tree", "passed": !includeAXTree || axTotalNodeCount > 0, "count": axTotalNodeCount],
            ["name": "zero_atlas_resets", "passed": view.renderer.atlas.resetCount == 0, "resets": view.renderer.atlas.resetCount],
            ["name": "zero_failed_diagnoses", "passed": failedDiagnoses.isEmpty, "count": failedDiagnoses.count],
            ["name": "zero_failed_actions", "passed": failedActions.isEmpty, "count": failedActions.count],
            ["name": "offline_zero_network_requests", "passed": client.scheduledNetworkRequestCount == 0, "count": client.scheduledNetworkRequestCount]
        ]
        let allPassed = checks.allSatisfy { ($0["passed"] as? Bool) == true }

        var payload: [String: Any] = [
            "scene": sceneName,
            "theme": state.lightModeTarget ? "light_opal" : "dark_obsidian",
            "viewportPt": ["w": Double(vpW), "h": Double(vpH)],
            "scale": Double(scale),
            "imagePx": ["w": snap.image.width, "h": snap.image.height],
            "colorSpace": colorSpaceName,
            "metrics": [
                "prepareMs": round2(snap.prepareMs),
                "gpuMs": round2(snap.gpuMs),
                "hitRegionCount": hitRegionsDTO.count,
                "secondaryTextFieldCount": snap.scene.secondaryTextFields.count,
                "axNodeCount": axTotalNodeCount,
                "axRoles": Array(axRoleSet).sorted(),
                "cachedGlyphs": view.renderer.atlas.cachedGlyphCount,
                "atlasResets": view.renderer.atlas.resetCount,
                "ringBufferBytes": view.renderer.totalRingBufferBytes
            ],
            "hitRegions": hitRegionsDTO,
            "actions": actionLog,
            "checks": checks,
            "passed": allPassed
        ]
        if includeAXTree {
            payload["axTree"] = axTreeDTO
        }
        if let screenshotPath {
            payload["screenshot"] = screenshotPath
        }

        let jsonData = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        if let str = String(data: jsonData, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }

        return assertInvariants ? allPassed : true
    }

    private static func rectDTO(_ r: CGRect) -> [String: Double] {
        [
            "x": (Double(r.origin.x) * 10).rounded() / 10,
            "y": (Double(r.origin.y) * 10).rounded() / 10,
            "w": (Double(r.size.width) * 10).rounded() / 10,
            "h": (Double(r.size.height) * 10).rounded() / 10
        ]
    }

    private static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }

    private static func mapKeyName(_ name: String) -> (UInt16, String)? {
        switch name {
        case "return", "enter": return (KeyEventRouter.keyReturn, "\r")
        case "escape", "esc": return (KeyEventRouter.keyEscape, "\u{1B}")
        case "tab": return (KeyEventRouter.keyTab, "\t")
        case "backspace", "delete": return (51, "\u{7F}")
        case "space": return (KeyEventRouter.keySpace, " ")
        case "up": return (KeyEventRouter.keyUp, "")
        case "down": return (KeyEventRouter.keyDown, "")
        case "left": return (KeyEventRouter.keyLeft, "")
        case "right": return (KeyEventRouter.keyRight, "")
        case "k": return (40, "k")
        case "f": return (3, "f")
        case "n": return (45, "n")
        case "comma", ",": return (43, ",")
        default: return nil
        }
    }

    private static func seedScene(_ name: String, isLight: Bool, view: MetalWorkspaceView, state: WorkspaceState) {
        state.populateOfflineFallbackIfEmpty()
        state.sessionChanges = WorkspaceState.offlineSyntheticChanges
        state.selectedDiffFilePath = WorkspaceState.offlineSyntheticChanges.files.first?.path
        state.setPresentationMode(.window, summoned: true, immediate: true)
        state.setLightMode(isLight, immediate: true)
        state.setFullscreen(false, immediate: true)
        state.pendingRequests = []
        state.livePendingCount = 0
        state.newSessionSheet.isOpen = false
        view.renderer.commandPalette.close()
        state.elapsedTime = 4.2

        let sampleANSI =
            "\u{1B}[38;2;130;178;236msuper@macbook\u{1B}[0m \u{1B}[38;2;132;214;170m~/superspace\u{1B}[0m \u{1B}[90m(main)\u{1B}[0m\r\n" +
            "\u{1B}[1;36m❯\u{1B}[0m swift test -Xswiftc -warnings-as-errors\r\n" +
            "\u{1B}[32m✓ Executed 323 tests, 0 failures · 120Hz Metal ready\u{1B}[0m\r\n" +
            "\u{1B}[1;36m❯\u{1B}[0m "
        view.terminalPTY.feedRemoteOutput(Data(sampleANSI.utf8))

        switch name {
        case "empty":
            state.companionSlots = []
            state.snapSpaceSlotTransitions()

        case "split":
            state.companionSlots = [.diffs, .terminal]
            state.snapSpaceSlotTransitions()
            state.activeFullscreenSlotIndex = 0

        case "diffs":
            state.companionSlots = [.diffs]
            state.snapSpaceSlotTransitions()
            state.activeFullscreenSlotIndex = 0

        case "surface":
            state.companionSlots = [.surface]
            state.snapSpaceSlotTransitions()
            state.activeFullscreenSlotIndex = 0
            state.sceneMode = .nativeSurface
            state.selectedArtifactId = WorkspaceState.defaultNativeSurface.id
            if !state.spaceArtifacts.contains(where: { $0.id == WorkspaceState.defaultNativeSurface.id }) {
                state.spaceArtifacts.insert(WorkspaceState.defaultNativeSurface, at: 0)
            }

        case "approval":
            state.companionSlots = [.diffs]
            state.snapSpaceSlotTransitions()
            state.pendingRequests = [
                PendingRequestModel(
                    requestId: "inspect-req-archive",
                    kind: "permission",
                    toolName: "Bash",
                    title: "Archive orders older than 2024",
                    description: "Runs the database archival script with explicit review.",
                    blockedPath: nil,
                    decisionReason: "Shell execution requires explicit approval",
                    defaultToNo: true,
                    suppressAlwaysAllowRule: true,
                    canCancelTurn: true,
                    ended: false,
                    revision: "inspect-rev-1",
                    plan: nil,
                    sessionRule: nil,
                    alwaysRule: nil,
                    inputSummary: "node scripts/archive-orders.mjs --before 2024-01-01 --apply",
                    questions: []
                )
            ]
            state.livePendingCount = 1

        case "settings":
            state.companionSlots = [.settings]
            state.snapSpaceSlotTransitions()
            state.settingsScrollSpring.snap(to: 0)

        case "palette":
            state.companionSlots = [.diffs, .terminal]
            state.snapSpaceSlotTransitions()
            view.renderer.commandPalette.open(state: state)
            view.renderer.commandPalette.moveSelection(delta: 1)

        case "new-session":
            state.companionSlots = [.diffs]
            state.snapSpaceSlotTransitions()
            state.newSessionSheet.isOpen = true
            state.newSessionSheet.folders = [
                "/Users/demo/Backdrop",
                "/Users/demo/superspace",
                "/Users/demo/acme-app"
            ]
            state.newSessionSheet.selectedFolderIndex = 1
            state.newSessionSheet.folderBrowserOpen = true
            state.newSessionSheet.folderHighlightIndex = 1

        case "constellation":
            state.orchestrationSnapshot = WorkspaceState.demoOrchestrationSnapshot
            state.selectedOrchestrationNodeId = "demo-aud"
            state.companionSlots = [.orchestration]
            state.snapSpaceSlotTransitions()

        case "flow":
            state.companionSlots = [.flow]
            state.snapSpaceSlotTransitions()

        case "menubar":
            state.companionSlots = [.diffs]
            state.snapSpaceSlotTransitions()
            state.menuBarPinnedOpen = true
            state.syncMenuBarSpring(immediate: true)

        case "ambient":
            state.ambientAutoTuck = false
            state.setPresentationMode(.osPlane, summoned: false, immediate: true)

        default:
            state.companionSlots = [.diffs, .terminal]
            state.snapSpaceSlotTransitions()
        }
    }
}
