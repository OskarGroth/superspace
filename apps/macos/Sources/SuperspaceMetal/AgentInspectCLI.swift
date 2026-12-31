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
/// Inert `WorkspaceHostDelegate` injected during `--agent-inspect` so scripted actions can NEVER
/// touch real PTYs, Chromium OSR, clipboard, screen capture, microphone, external URLs, or Sparkle updater.
private final class InertInspectHostDelegate: WorkspaceHostDelegate {
    func focusComposer() {}
    func blurComposer() {}
    func copyToClipboard(_ text: String) {}
    func openExternalURL(_ url: URL) {}
    func toggleVoiceRecording() {}
    func syncOSRLifecycle() {}
    func shutdownOSR() {}
    func selectPreviewURL(_ url: URL) {}
    func notifyWebSlotResized(_ size: CGSize) {}
    func notifyTerminalGridResized(cols: Int, rows: Int) {}
    func resetTerminalSession() {}
    func openPairingSheet() {}
    func openNewSessionSheet() {}
}

@MainActor
enum AgentInspectCLI {
    enum InspectError: LocalizedError {
        case metalUnavailable
        case invalidScene(String)
        case invalidViewport(String)
        case invalidActionsJSON(String)
        case offscreenEncodeFailed
        case screenshotWriteFailed(String)

        var errorDescription: String? {
            switch self {
            case .metalUnavailable: return "No Metal GPU device available."
            case .invalidScene(let s): return "Unknown --scene '\(s)'."
            case .invalidViewport(let s): return "Invalid viewport/scale: \(s)"
            case .invalidActionsJSON(let s): return "Invalid --actions JSON: \(s)"
            case .offscreenEncodeFailed: return "Offscreen Metal Display P3 encode failed."
            case .screenshotWriteFailed(let p): return "Failed to write Display P3 PNG screenshot to '\(p)'."
            }
        }
    }

    private static let minViewportW: Double = 320
    private static let minViewportH: Double = 240
    private static let maxViewportDimPt: Double = 4096
    private static let maxTextureDimPx: Int = 8192
    private static let maxPixelBudget: Int = 33_554_432 // 32M pixels (e.g. 8192x4096)

    private static func validateViewport(width: Double, height: Double, scale: Float) throws -> (CGFloat, CGFloat) {
        guard width.isFinite, height.isFinite, scale.isFinite else {
            throw InspectError.invalidViewport("Non-finite viewport or scale.")
        }
        guard width >= minViewportW, width <= maxViewportDimPt,
              height >= minViewportH, height <= maxViewportDimPt else {
            throw InspectError.invalidViewport("Viewport \(width)x\(height)pt outside allowed bounds (\(Int(minViewportW))..4096 x \(Int(minViewportH))..4096).")
        }
        let pxW = Int((width * Double(scale)).rounded())
        let pxH = Int((height * Double(scale)).rounded())
        guard pxW >= 1, pxH >= 1, pxW <= maxTextureDimPx, pxH <= maxTextureDimPx, pxW * pxH <= maxPixelBudget else {
            throw InspectError.invalidViewport("Scaled framebuffer \(pxW)x\(pxH)px exceeds Metal texture/pixel budget.")
        }
        return (CGFloat(width), CGFloat(height))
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

        let scale: Float = try {
            if let raw = argValue("--scale", in: args) {
                guard let v = Float(raw), v.isFinite, v >= 1.0, v <= 3.0 else {
                    throw InspectError.invalidViewport("Scale '\(raw)' must be finite and within 1.0...3.0.")
                }
                return v
            }
            return 2.0
        }()

        var vpW: CGFloat = 1360
        var vpH: CGFloat = 860
        if let sz = argValue("--size", in: args) {
            let parts = sz.lowercased().split(separator: "x")
            guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]) else {
                throw InspectError.invalidViewport("Expected WxH format for --size, got '\(sz)'.")
            }
            (vpW, vpH) = try validateViewport(width: w, height: h, scale: scale)
        } else {
            (vpW, vpH) = try validateViewport(width: Double(vpW), height: Double(vpH), scale: scale)
        }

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
        // Strictly isolate preferences and external host side-effects before attaching or seeding.
        let inertHostDelegate = InertInspectHostDelegate()
        view.controller.preferencesURL = AppPreferences.preferencesFileURL(stateDir: tempStateDir.path)
        view.controller.hostDelegate = inertHostDelegate
        view.controller.onStageClipboardContext = nil
        view.controller.onSnapFrontmostExternalApp = nil
        view.controller.terminalProvider = nil
        view.backingScaleOverride = CGFloat(scale)
        view.metalLayer.contentsScale = CGFloat(scale)
        win.contentView = view
        defer {
            _ = inertHostDelegate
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
            let zeroKitAuditPassed: Bool
            let zeroKitAuditViolations: [String]
            let zeroKitDesignViolationCount: Int
            let zeroKitHitRegionCount: Int
            let zeroKitInteractiveRegionCount: Int
        }

        var snapshotCounter = 0
        var failedZeroKitAudits: [[String: Any]] = []
        var failedSuperspaceGeometrySnapshots: [[String: Any]] = []
        var totalZeroKitViolationCount = 0
        var totalZeroKitDesignViolationCount = 0

        func captureSnapshot(savePath: String? = nil, label: String = "snapshot") throws -> RenderSnapshot {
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
            let zkAudit = view.renderer.auditLastZeroKitScene()
            let zkPassed = zkAudit?.allPassed ?? false
            let zkViolations = zkAudit?.violations ?? ["Missing prepared ZeroKit scene"]
            let zkDesignCount = zkAudit?.designViolations.count ?? 0
            let zkHitCount = zkAudit?.hitRegionCount ?? 0
            let zkInteractiveCount = zkAudit?.interactiveRegionCount ?? 0
            let snapIdx = snapshotCounter
            snapshotCounter += 1
            totalZeroKitViolationCount += zkViolations.count
            totalZeroKitDesignViolationCount += zkDesignCount
            if !zkPassed {
                failedZeroKitAudits.append([
                    "snapshotIndex": snapIdx,
                    "label": label,
                    "violations": zkViolations,
                    "designViolationCount": zkDesignCount
                ])
            }
            let builtIDs = built.deduplicatedHitRegionIDs()
            var invalidSSRegions: [String] = []
            for (idx, r) in built.hitRegions.enumerated() {
                let rectOK = r.rectPt.origin.x.isFinite && r.rectPt.origin.y.isFinite
                    && r.rectPt.size.width.isFinite && r.rectPt.size.height.isFinite
                    && r.rectPt.size.width > 0 && r.rectPt.size.height > 0
                let clipOK: Bool = {
                    guard let c = r.clipRectPt, !c.isNull else { return true }
                    return c.origin.x.isFinite && c.origin.y.isFinite && c.size.width.isFinite && c.size.height.isFinite
                }()
                if !rectOK || !clipOK {
                    invalidSSRegions.append(builtIDs[idx])
                }
            }
            if !invalidSSRegions.isEmpty {
                failedSuperspaceGeometrySnapshots.append([
                    "snapshotIndex": snapIdx,
                    "label": label,
                    "invalidCount": invalidSSRegions.count,
                    "invalidIDs": invalidSSRegions
                ])
            }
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
            return RenderSnapshot(
                scene: built,
                image: out.image,
                prepareMs: prepareMs,
                gpuMs: out.gpuMs,
                zeroKitAuditPassed: zkPassed,
                zeroKitAuditViolations: zkViolations,
                zeroKitDesignViolationCount: zkDesignCount,
                zeroKitHitRegionCount: zkHitCount,
                zeroKitInteractiveRegionCount: zkInteractiveCount
            )
        }

        var snap = try captureSnapshot(label: "initial")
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
                    let rawW = act["width"] as? Double ?? Double(vpW)
                    let rawH = act["height"] as? Double ?? Double(vpH)
                    do {
                        let (nw, nh) = try validateViewport(width: rawW, height: rawH, scale: scale)
                        vpW = nw
                        vpH = nh
                        win.setContentSize(NSSize(width: vpW, height: vpH))
                        view.frame = NSRect(x: 0, y: 0, width: vpW, height: vpH)
                        snap = try captureSnapshot()
                        actionLog.append(["op": "resize", "width": Double(vpW), "height": Double(vpH), "ok": true])
                    } catch {
                        let rec: [String: Any] = [
                            "op": "resize",
                            "ok": false,
                            "reason": "invalidViewport",
                            "refusalCode": AgentRefusalCode.invalidArguments.rawValue,
                            "detail": error.localizedDescription
                        ]
                        actionLog.append(rec)
                        failedActions.append(rec)
                    }

                case "scroll":
                    let rawDy = act["dy"] as? Double ?? 0
                    guard rawDy.isFinite else {
                        let rec: [String: Any] = [
                            "op": "scroll",
                            "ok": false,
                            "reason": "nonFiniteDelta",
                            "refusalCode": AgentRefusalCode.invalidArguments.rawValue
                        ]
                        actionLog.append(rec)
                        failedActions.append(rec)
                        continue
                    }
                    let dy = max(-100_000, min(100_000, rawDy))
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
                        if state.flowDisplayMode == .routines {
                            let next = max(0, min(state.routinesMaxScrollY, state.routinesScrollY + dy))
                            state.routinesScrollY = next
                            state.routinesScrollSpring.snap(to: next)
                        } else {
                            let next = max(0, min(state.flowMaxScrollY, state.flowScrollY + dy))
                            state.flowScrollY = next
                            state.flowScrollSpring.snap(to: next)
                        }
                    default:
                        let next = max(0, min(state.threadMaxScrollY, state.threadScrollY - dy))
                        state.threadScrollY = next
                        state.scrollSpring.snap(to: next)
                    }
                    snap = try captureSnapshot()
                    actionLog.append(["op": "scroll", "target": target, "dy": dy, "ok": true])

                case "type":
                    guard let text = act["text"] as? String, !text.isEmpty else {
                        let rec: [String: Any] = [
                            "op": "type",
                            "ok": false,
                            "reason": "missingText",
                            "refusalCode": AgentRefusalCode.invalidArguments.rawValue
                        ]
                        actionLog.append(rec)
                        failedActions.append(rec)
                        continue
                    }
                    // Route through MetalWorkspaceView's exact NSTextInputClient secondary-field + composer pipeline.
                    let activeFieldID = view.activeFocusedSecondaryFieldID()
                    if activeFieldID == nil {
                        view.controller.setFocus(.composer)
                    }
                    let logged = AgentInspectActionRedactor.redactedText(text, fieldID: activeFieldID, in: snap.scene)
                    view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                    snap = try captureSnapshot()
                    if logged.redacted {
                        actionLog.append(["op": "type", "text": logged.text, "redacted": true, "ok": true])
                    } else {
                        actionLog.append(["op": "type", "text": logged.text, "ok": true])
                    }

                case "key":
                    let keyName = (act["key"] as? String ?? "").lowercased()
                    var mods: KeyModifiers = []
                    if (act["cmd"] as? Bool) == true { mods.insert(.command) }
                    if (act["shift"] as? Bool) == true { mods.insert(.shift) }
                    if (act["option"] as? Bool) == true { mods.insert(.option) }
                    if (act["ctrl"] as? Bool) == true { mods.insert(.control) }
                    let activeFieldID = view.activeFocusedSecondaryFieldID()
                    let loggedKey = AgentInspectActionRedactor.redactedKey(keyName, fieldID: activeFieldID, in: snap.scene)
                    guard let (keyCode, chars) = mapKeyName(keyName) else {
                        var rec: [String: Any] = [
                            "op": "key",
                            "key": loggedKey.key,
                            "ok": false,
                            "reason": "unsupportedKey",
                            "refusalCode": AgentRefusalCode.invalidArguments.rawValue
                        ]
                        if loggedKey.redacted { rec["redacted"] = true }
                        actionLog.append(rec)
                        failedActions.append(rec)
                        continue
                    }
                    let env = KeyRoutingEnvironment(
                        activeFocusedSecondaryField: activeFieldID
                    )
                    let route = KeyEventRouter.route(
                        event: KeyEvent(keyCode: keyCode, characters: chars, charactersIgnoringModifiers: chars, modifiers: mods),
                        controller: view.controller,
                        scene: snap.scene,
                        env: env
                    )
                    let handled: Bool
                    switch route {
                    case .handled:
                        handled = true
                    case .executePaletteSelection(let cmd):
                        view.controller.executePaletteCommand(cmd)
                        handled = true
                    case .interpretTextInput(let target):
                        if case .composer = target, activeFieldID == nil {
                            view.controller.setFocus(.composer)
                        }
                        if keyCode == KeyEventRouter.keyBackspace {
                            view.doCommand(by: #selector(NSResponder.deleteBackward(_:)))
                            handled = true
                        } else if !chars.isEmpty && !KeyEvent(keyCode: keyCode, characters: chars, charactersIgnoringModifiers: chars, modifiers: mods).isNonPrintableNavigationKey {
                            view.insertText(chars, replacementRange: NSRange(location: NSNotFound, length: 0))
                            handled = true
                        } else {
                            handled = false
                        }
                    case .submitComposer:
                        handled = true
                    default:
                        handled = false
                    }
                    snap = try captureSnapshot()
                    if handled {
                        var rec: [String: Any] = ["op": "key", "key": loggedKey.key, "ok": true, "handled": true]
                        if loggedKey.redacted { rec["redacted"] = true }
                        actionLog.append(rec)
                    } else {
                        var rec: [String: Any] = [
                            "op": "key",
                            "key": loggedKey.key,
                            "ok": false,
                            "handled": false,
                            "reason": "keyNotHandled",
                            "refusalCode": AgentRefusalCode.keyNotHandled.rawValue
                        ]
                        if loggedKey.redacted { rec["redacted"] = true }
                        actionLog.append(rec)
                        failedActions.append(rec)
                    }

                case "click", "diagnose_click":
                    let targetID = act["id"] as? String
                    if op == "diagnose_click" && (targetID == nil || targetID?.isEmpty == true) {
                        let rec: [String: Any] = [
                            "op": op,
                            "target": "missing",
                            "ok": false,
                            "reason": "missingTargetID",
                            "refusalCode": AgentRefusalCode.invalidArguments.rawValue
                        ]
                        actionLog.append(rec)
                        failedDiagnoses.append(rec)
                        continue
                    }
                    var clickPt: CGPoint? = nil
                    if let tid = targetID, !tid.isEmpty {
                        switch snap.scene.resolveTarget(forID: tid) {
                        case .notFound:
                            let rec: [String: Any] = [
                                "op": op,
                                "target": tid,
                                "ok": false,
                                "reason": "targetNotInScene",
                                "refusalCode": AgentRefusalCode.elementNotFound.rawValue
                            ]
                            actionLog.append(rec)
                            failedDiagnoses.append(rec)
                            continue
                        case .ambiguous(let matchCount):
                            let rec: [String: Any] = [
                                "op": op,
                                "target": tid,
                                "ok": false,
                                "reason": "ambiguousElement",
                                "matchCount": matchCount,
                                "refusalCode": AgentRefusalCode.ambiguousElement.rawValue
                            ]
                            actionLog.append(rec)
                            failedDiagnoses.append(rec)
                            continue
                        case .resolved(_, let region):
                            let eff = region.effectiveClickableRectPt
                            if eff.width <= 0.5 || eff.height <= 0.5 {
                                let rec: [String: Any] = [
                                    "op": op,
                                    "target": tid,
                                    "ok": false,
                                    "reason": "clippedByAncestor",
                                    "refusalCode": AgentRefusalCode.elementNotHittable.rawValue
                                ]
                                actionLog.append(rec)
                                failedDiagnoses.append(rec)
                                continue
                            }
                            clickPt = CGPoint(x: eff.midX, y: eff.midY)
                        }
                    } else if let x = act["x"] as? Double, let y = act["y"] as? Double {
                        guard x.isFinite, y.isFinite,
                              x >= -10_000, x <= 100_000,
                              y >= -10_000, y <= 100_000 else {
                            let rec: [String: Any] = [
                                "op": op,
                                "target": "invalidPoint",
                                "ok": false,
                                "reason": "invalidCoordinates",
                                "refusalCode": AgentRefusalCode.invalidArguments.rawValue
                            ]
                            actionLog.append(rec)
                            failedActions.append(rec)
                            continue
                        }
                        clickPt = CGPoint(x: x, y: y)
                    }
                    guard let pt = clickPt else {
                        let rec: [String: Any] = [
                            "op": op,
                            "target": targetID ?? "unknown",
                            "ok": false,
                            "reason": "missingTargetOrPoint",
                            "refusalCode": AgentRefusalCode.invalidArguments.rawValue
                        ]
                        actionLog.append(rec)
                        failedActions.append(rec)
                        continue
                    }

                    let paletteOpen = view.renderer.commandPalette.isOpen
                    let docReviewActive = KeyboardFocusNavigator.activeScope(state: state, commandPalette: view.renderer.commandPalette) == .documentReview
                    let ptLabel = String(format: "%.1f,%.1f", Double(pt.x), Double(pt.y))

                    var diagDict: [String: Any] = [:]
                    var reachable = true
                    if let tid = targetID, !tid.isEmpty {
                        let diag = snap.scene.diagnoseClick(
                            at: pt,
                            intendedTargetID: tid,
                            commandPaletteOpen: paletteOpen,
                            documentReviewActive: docReviewActive
                        )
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
                        if let refusalCode = diag.refusalCode {
                            diagDict["refusalCode"] = refusalCode.rawValue
                        }
                        if !diag.reachable {
                            failedDiagnoses.append(diagDict)
                        }
                    }

                    if op == "click" && reachable {
                        switch snap.scene.resolveScopedClick(
                            at: pt,
                            commandPaletteOpen: paletteOpen,
                            documentReviewActive: docReviewActive
                        ) {
                        case .hit(_, let top) where top.isEnabled:
                            if paletteOpen, case .executePaletteItem(let cmd) = top.action {
                                view.controller.executePaletteCommand(cmd)
                            } else {
                                view.controller.handle(action: top.action)
                            }
                            state.snapSpaceSlotTransitions()
                            snap = try captureSnapshot()
                        case .interceptedByOverlay(let overlayID, let dismissesOverlay):
                            if dismissesOverlay {
                                view.controller.dismissActiveOverlay()
                                snap = try captureSnapshot()
                            } else {
                                reachable = false
                                let rec: [String: Any] = [
                                    "op": op,
                                    "target": targetID ?? ptLabel,
                                    "ok": false,
                                    "reason": "interceptedByOverlay",
                                    "refusalCode": AgentRefusalCode.targetCovered.rawValue,
                                    "interceptedBy": overlayID
                                ]
                                actionLog.append(rec)
                                failedActions.append(rec)
                                continue
                            }
                        case .hit(_, let top) where !top.isEnabled:
                            reachable = false
                            let rec: [String: Any] = [
                                "op": op,
                                "target": targetID ?? ptLabel,
                                "ok": false,
                                "reason": "targetDisabled",
                                "refusalCode": AgentRefusalCode.targetDisabled.rawValue
                            ]
                            actionLog.append(rec)
                            failedActions.append(rec)
                            continue
                        default:
                            reachable = false
                            let rec: [String: Any] = [
                                "op": op,
                                "target": targetID ?? ptLabel,
                                "ok": false,
                                "reason": "noHitAtPoint",
                                "refusalCode": AgentRefusalCode.elementNotHittable.rawValue
                            ]
                            actionLog.append(rec)
                            failedActions.append(rec)
                            continue
                        }
                    }

                    var actionEntry: [String: Any] = [
                        "op": op,
                        "target": targetID ?? ptLabel,
                        "ok": reachable,
                        "diagnostic": diagDict
                    ]
                    if !reachable {
                        if let reason = diagDict["reason"] as? String {
                            actionEntry["reason"] = reason
                        }
                        if let refusalCode = diagDict["refusalCode"] as? String {
                            actionEntry["refusalCode"] = refusalCode
                        }
                    }
                    actionLog.append(actionEntry)

                default:
                    let rec: [String: Any] = [
                        "op": op,
                        "ok": false,
                        "reason": "unsupportedOp",
                        "refusalCode": AgentRefusalCode.unsupportedOp.rawValue
                    ]
                    actionLog.append(rec)
                    failedActions.append(rec)
                }
            }
        }

        if let screenshotPath {
            guard MetalRenderer.saveCGImageToPNG(snap.image, path: screenshotPath) else {
                throw InspectError.screenshotWriteFailed(screenshotPath)
            }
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
                let axID = el.accessibilityIdentifier() ?? ""
                var node: [String: Any] = [
                    "id": axID,
                    "role": roleRaw,
                    "label": el.accessibilityLabel() ?? "",
                    "enabled": el.isAccessibilityEnabled(),
                    "childCount": kids.count
                ]
                let redactAXValue = AgentInspectActionRedactor.shouldRedactAXValue(
                    identifier: axID,
                    isSecureSubrole: el.accessibilitySubrole() == .secureTextField,
                    in: snap.scene
                )
                if !redactAXValue,
                   let val = el.accessibilityValue() as? String,
                   !val.isEmpty {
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

        let allSnapshotsZKPassed = failedZeroKitAudits.isEmpty && snap.zeroKitAuditPassed
        var zkAuditCheck: [String: Any] = [
            "name": "zerokit_scene_invariants",
            "passed": allSnapshotsZKPassed,
            "snapshotsAudited": snapshotCounter,
            "failedSnapshotCount": failedZeroKitAudits.count,
            "violationCount": totalZeroKitViolationCount,
            "designViolationCount": totalZeroKitDesignViolationCount,
            "zeroKitHitRegionCount": snap.zeroKitHitRegionCount,
            "zeroKitInteractiveRegionCount": snap.zeroKitInteractiveRegionCount
        ]
        if !failedZeroKitAudits.isEmpty {
            zkAuditCheck["failedSnapshots"] = failedZeroKitAudits
        }
        if !snap.zeroKitAuditViolations.isEmpty {
            zkAuditCheck["violations"] = snap.zeroKitAuditViolations
        }
        var ssGeometryCheck: [String: Any] = [
            "name": "superspace_hit_region_geometry",
            "passed": failedSuperspaceGeometrySnapshots.isEmpty,
            "snapshotsAudited": snapshotCounter,
            "failedSnapshotCount": failedSuperspaceGeometrySnapshots.count
        ]
        if !failedSuperspaceGeometrySnapshots.isEmpty {
            ssGeometryCheck["failedSnapshots"] = failedSuperspaceGeometrySnapshots
        }
        let checks: [[String: Any]] = [
            ["name": "non_empty_framebuffer", "passed": fbCheck.passed, "lumaRange": fbCheck.lumaRange],
            ["name": "display_p3_color_space", "passed": isDisplayP3, "colorSpace": colorSpaceName],
            ["name": "has_hit_regions", "passed": !hitRegionsDTO.isEmpty, "count": hitRegionsDTO.count],
            ["name": "has_ax_tree", "passed": !includeAXTree || axTotalNodeCount > 0, "count": axTotalNodeCount],
            ["name": "zero_atlas_resets", "passed": view.renderer.activeAtlasResetCount == 0, "resets": view.renderer.activeAtlasResetCount],
            ["name": "zero_failed_diagnoses", "passed": failedDiagnoses.isEmpty, "count": failedDiagnoses.count],
            ["name": "zero_failed_actions", "passed": failedActions.isEmpty, "count": failedActions.count],
            ["name": "offline_zero_network_requests", "passed": client.scheduledNetworkRequestCount == 0, "count": client.scheduledNetworkRequestCount],
            ssGeometryCheck,
            zkAuditCheck
        ]
        let allPassed = checks.allSatisfy { ($0["passed"] as? Bool) == true }

        var payload: [String: Any] = [
            "scene": sceneName,
            "compositor": "zerokit",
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
                "cachedGlyphs": view.renderer.activeCachedGlyphCount,
                "atlasResets": view.renderer.activeAtlasResetCount,
                "blurPyramidPasses": view.renderer.lastBlurPyramidPassCount,
                "ringBufferBytes": view.renderer.activeRingBufferBytes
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

    private static func rectDTO(_ r: CGRect) -> [String: Any] {
        func safeCoord(_ v: CGFloat) -> Any {
            let d = Double(v)
            guard d.isFinite else { return String(describing: d) }
            let scaled = d * 10.0
            guard scaled.isFinite else { return String(describing: d) }
            let rounded = scaled.rounded() / 10.0
            return rounded.isFinite ? rounded : String(describing: d)
        }
        return [
            "x": safeCoord(r.origin.x),
            "y": safeCoord(r.origin.y),
            "w": safeCoord(r.size.width),
            "h": safeCoord(r.size.height)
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
