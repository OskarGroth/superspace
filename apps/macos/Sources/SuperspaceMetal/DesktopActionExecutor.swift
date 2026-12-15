import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import SuperspaceCore

/// Internal control-flow error thrown when physical human input interrupts an active `Desktop` posture action.
private struct DesktopPhysicalYieldInterrupt: Error, Sendable {
    let cooldownMs: Int
}

/// Snapshot of Superspace's own screen-space interactive geometry in CG top-left global points.
struct DesktopSelfImmunitySnapshot: Sendable {
    let ownPid: Int32
    let ambientInteractiveRectsPt: [CGRect]
    let approvalCardRectsPt: [CGRect]
    let visibleStandardWindowFramePt: CGRect?
}

/// Async FIFO serial mutex guaranteeing desktop actions never interleave across concurrent RPCs.
private actor DesktopActionSerialLock {
    private var isLocked: Bool = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isLocked {
            isLocked = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isLocked = false
        }
    }
}

/// Executes Host-authorized Embodied Desktop actions (`el_press`, `el_type`, `el_focus`, `scroll`,
/// `wait_for_change`, `assert_text`, `wait`, `callout`, `request_focus_escalation`, `scripting`, plus
/// Phase 3 `Desktop` posture `move`, `click`, `double`, `drag`, `type`, `press`, `hold`, `release`, `confirm`)
/// with strict FIFO serialization, fail-closed `allowDesktopMode` gating, `(grantId, frameId)` binding,
/// queued RPC deadline enforcement, connection-generation checks, airtight `DesktopEmergencyStopMachine`,
/// `DesktopPhysicalYieldGuard` coordination, `DesktopClickPacing` + `DesktopAriCursorWindow`,
/// `.osPlane`-safe self-immunity, centralized `IsSecureEventInputEnabled()` propagation, guaranteed
/// `releaseAll()` cleanup, 6-clock telemetry logging, and mandatory `Type-Then-Verify` readback.
final class DesktopActionExecutor: @unchecked Sendable {
    static let defaultActDeadlineSeconds: TimeInterval = 14.0
    static let focusEscalationPollLimitSeconds: TimeInterval = 0.25
    private static let desktopPostureActionTypes: Set<String> = [
        "move", "click", "double", "drag", "type", "press", "hold", "release", "confirm"
    ]

    private let inspector: DesktopAXInspector
    private let observer: DesktopObserver
    private let selfImmunityProvider: () -> DesktopSelfImmunitySnapshot
    let calloutOverlay: DesktopCalloutOverlayWindow
    let ariCursor: DesktopAriCursorWindow
    let inkOverlay: DesktopInkOverlayWindow
    let clockLogger: DesktopClockLogger
    let scriptingBridge: DesktopScriptingBridge
    weak var interruptGuard: DesktopInterruptGuard? {
        didSet {
            interruptGuard?.syncSyntheticEventTag(currentSyntheticEventTag())
        }
    }
    private let serialLock = DesktopActionSerialLock()
    private let lock = NSLock()

    private var allowDesktopMode: Bool = false
    private var desktopPostureExecuting: Bool = false
    private var physicalYieldFlagged: Bool = false
    private var cancelGeneration: UInt64 = 0
    private var stopMachine = DesktopEmergencyStopMachine()
    /// Tracks ONLY synthetic modifier keycodes actually pressed by this executor (never physical user keys).
    private var ownedSyntheticModifierKeyCodes: Set<CGKeyCode> = []
    /// Tracks ONLY synthetic regular keycodes held via `hold` by this executor.
    private var ownedSyntheticHeldKeyCodes: Set<CGKeyCode> = []
    /// Tracks ONLY synthetic mouse buttons held via `drag` or `hold` by this executor.
    private var ownedSyntheticHeldMouseButtons: [CGMouseButton: CGPoint] = [:]
    /// Session-rotated private `CGEventSourceSetUserData` magic tag for all synthetic events.
    private var syntheticEventMagicTag: Int64 = DesktopActionExecutor.generateSyntheticEventTag()

    init(
        inspector: DesktopAXInspector,
        observer: DesktopObserver,
        selfImmunityProvider: @escaping () -> DesktopSelfImmunitySnapshot,
        calloutOverlay: DesktopCalloutOverlayWindow = DesktopCalloutOverlayWindow(),
        ariCursor: DesktopAriCursorWindow = DesktopAriCursorWindow(),
        inkOverlay: DesktopInkOverlayWindow = DesktopInkOverlayWindow(),
        clockLogger: DesktopClockLogger = DesktopClockLogger(),
        scriptingBridge: DesktopScriptingBridge = DesktopScriptingBridge()
    ) {
        self.inspector = inspector
        self.observer = observer
        self.selfImmunityProvider = selfImmunityProvider
        self.calloutOverlay = calloutOverlay
        self.ariCursor = ariCursor
        self.inkOverlay = inkOverlay
        self.clockLogger = clockLogger
        self.scriptingBridge = scriptingBridge
    }

    var isAllowDesktopModeEnabled: Bool {
        lock.withLock { allowDesktopMode }
    }

    func setAllowDesktopMode(_ enabled: Bool) {
        let disabledNow: Bool = lock.withLock {
            let wasEnabled = allowDesktopMode
            allowDesktopMode = enabled
            return wasEnabled && !enabled
        }
        if disabledNow {
            ariCursor.hide(animated: false)
            releaseAll()
        }
    }

    var isDesktopPostureExecuting: Bool {
        lock.withLock { desktopPostureExecuting }
    }

    var hasHeldSyntheticInputs: Bool {
        lock.withLock {
            !ownedSyntheticHeldMouseButtons.isEmpty
                || !ownedSyntheticHeldKeyCodes.isEmpty
                || !ownedSyntheticModifierKeyCodes.isEmpty
        }
    }

    var shouldMonitorPhysicalYield: Bool {
        lock.withLock {
            desktopPostureExecuting
                || !ownedSyntheticHeldMouseButtons.isEmpty
                || !ownedSyntheticHeldKeyCodes.isEmpty
                || !ownedSyntheticModifierKeyCodes.isEmpty
        }
    }

    var activeSyntheticEventTag: Int64 {
        currentSyntheticEventTag()
    }

    func handlePhysicalYield(reason: String) {
        _ = reason
        lock.withLock {
            physicalYieldFlagged = true
        }
        ariCursor.hide(animated: false)
        releaseAll()
    }

    private static func generateSyntheticEventTag() -> Int64 {
        let rand = UInt64.random(in: 1...UInt64(Int64.max))
        let tagged = (rand & 0x0000_FFFF_FFFF_FFFF) | 0x5353_0000_0000_0000
        return Int64(bitPattern: tagged)
    }

    private func currentSyntheticEventTag() -> Int64 {
        lock.withLock { syntheticEventMagicTag }
    }

    /// Cancels any in-flight actions (e.g. on socket disconnect) without altering emergency-stop state.
    func cancelInFlightActions() {
        lock.withLock {
            cancelGeneration &+= 1
        }
        calloutOverlay.dismissAll(animated: false)
        ariCursor.hide(animated: false)
        inkOverlay.clear(animated: false)
        releaseAll()
    }

    /// Immediately transitions to `.pendingHostConfirm`, aborts in-flight actions, permanently blocks all
    /// seen grants, dismisses all visual callouts/cursor/ink, releases strictly owned synthetic keys/buttons,
    /// and returns the monotonic `(stopGen, hostOrigin)` token.
    @discardableResult
    func suspendForEmergencyStop(hostOrigin: String) -> DesktopEmergencyStopToken {
        let (token, newTag): (DesktopEmergencyStopToken, Int64) = lock.withLock {
            cancelGeneration &+= 1
            let freshTag = Self.generateSyntheticEventTag()
            syntheticEventMagicTag = freshTag
            return (stopMachine.triggerEmergencyStop(forHostOrigin: hostOrigin), freshTag)
        }
        interruptGuard?.syncSyntheticEventTag(newTag)
        calloutOverlay.dismissAll(animated: false)
        ariCursor.hide(animated: false)
        inkOverlay.clear(animated: false)
        releaseAll()
        return token
    }

    /// Records the HTTP outcome of `POST /api/desktop/stop` bound strictly to `(stopGen, hostOrigin)`.
    /// Stale/reversed or wrong-host completions are ignored cleanly.
    func recordHostEmergencyStopResult(ok: Bool, stopGen: UInt64, hostOrigin: String) {
        lock.withLock {
            _ = stopMachine.recordHostStopResult(ok: ok, stopGen: stopGen, hostOrigin: hostOrigin)
        }
    }

    /// Resets `.hostStopFailed` ONLY when the normalized host URL actually switched to a different host
    /// (NEVER on same-host reconnect!).
    func handleHostSwitch(from previousURL: URL?, to newURL: URL?) {
        let newTag: Int64 = lock.withLock {
            cancelGeneration &+= 1
            let freshTag = Self.generateSyntheticEventTag()
            syntheticEventMagicTag = freshTag
            _ = stopMachine.resetIfHostSwitched(from: previousURL, to: newURL)
            return freshTag
        }
        interruptGuard?.syncSyntheticEventTag(newTag)
        calloutOverlay.dismissAll(animated: false)
        ariCursor.hide(animated: false)
        inkOverlay.clear(animated: false)
        releaseAll()
    }

    /// Shared fail-closed gate for `observe` RPCs using the exact same `DesktopEmergencyStopMachine` as `act`.
    func assertGrantAllowedForObserve(_ grantId: String) throws {
        let errorMessage: String? = lock.withLock {
            stopMachine.checkAndTrackGrant(grantId)
        }
        if let errorMessage {
            throw DesktopAXError(status: 409, code: "emergency_stopped", message: errorMessage)
        }
    }

    /// Guaranteed cleanup releasing EVERY synthetic mouse button, regular key, and modifier key
    /// owned by this executor. Serialized under `lock` against synthetic Down registration/posting so
    /// concurrent cancellation, emergency stop, or physical yield can NEVER leak a held input.
    /// Never synthesizes releases for physical user input!
    func releaseAll() {
        lock.withLock {
            let mouseButtons = Array(ownedSyntheticHeldMouseButtons)
            ownedSyntheticHeldMouseButtons.removeAll()
            let heldKeys = Array(ownedSyntheticHeldKeyCodes)
            ownedSyntheticHeldKeyCodes.removeAll()
            let modKeys = Array(ownedSyntheticModifierKeyCodes)
            ownedSyntheticModifierKeyCodes.removeAll()
            let tag = syntheticEventMagicTag

            guard !mouseButtons.isEmpty || !heldKeys.isEmpty || !modKeys.isEmpty else {
                return
            }

            let source = CGEventSource(stateID: .privateState)
            source?.userData = tag

            for (button, pt) in mouseButtons {
                let upType: CGEventType = {
                    switch button {
                    case .left: return .leftMouseUp
                    case .right: return .rightMouseUp
                    default: return .otherMouseUp
                    }
                }()
                if let ev = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: pt, mouseButton: button) {
                    ev.setIntegerValueField(.eventSourceUserData, value: tag)
                    ev.post(tap: .cghidEventTap)
                }
            }

            for keyCode in heldKeys {
                if let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    ev.flags = []
                    ev.setIntegerValueField(.eventSourceUserData, value: tag)
                    ev.post(tap: .cghidEventTap)
                }
            }

            for keyCode in modKeys {
                if let ev = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    ev.flags = []
                    ev.setIntegerValueField(.eventSourceUserData, value: tag)
                    ev.post(tap: .cghidEventTap)
                }
            }
        }
    }

    /// Backwards-compatible alias releasing strictly owned synthetic modifiers (and any held keys/buttons).
    func releaseOwnedSyntheticModifiers() {
        releaseAll()
    }

    private func beginExecutionCheck(grantId: String) throws -> UInt64 {
        try lock.withLock {
            if let errMsg = stopMachine.checkAndTrackGrant(grantId) {
                throw DesktopAXError(status: 409, code: "emergency_stopped", message: errMsg)
            }
            return cancelGeneration
        }
    }

    private func assertNotCancelledOrExpired(
        startGen: UInt64,
        grantId: String,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws {
        if Task.isCancelled || !connectionValid() {
            throw DesktopAXError(
                status: 409,
                code: "emergency_stopped",
                message: "Desktop action cancelled because client disconnected or stopped."
            )
        }
        if ProcessInfo.processInfo.systemUptime > deadlineUptime {
            throw DesktopAXError(
                status: 408,
                code: "rpc_deadline_expired",
                message: "Desktop action exceeded queued execution deadline before dispatch."
            )
        }
        let blocked: Bool = lock.withLock {
            cancelGeneration != startGen || stopMachine.isGrantBlocked(grantId)
        }
        if blocked {
            throw DesktopAXError(
                status: 409,
                code: "emergency_stopped",
                message: "Desktop action aborted by human emergency stop."
            )
        }
    }

    /// Serialized entry point executing an `act` RPC payload and returning the exact wire dictionary
    /// expected by `server/desktopBridge.ts`.
    func execute(
        params: [String: Any],
        deviceId: String,
        deadlineUptime: TimeInterval = ProcessInfo.processInfo.systemUptime + defaultActDeadlineSeconds,
        connectionValid: @escaping @Sendable () -> Bool = { true }
    ) async throws -> [String: Any] {
        // Fast-fail before waiting on the mutex if already expired or disconnected.
        if Task.isCancelled || !connectionValid() {
            throw DesktopAXError(status: 409, code: "emergency_stopped", message: "Desktop action cancelled.")
        }
        if ProcessInfo.processInfo.systemUptime > deadlineUptime {
            throw DesktopAXError(
                status: 408,
                code: "rpc_deadline_expired",
                message: "Desktop action deadline expired before execution (executedCount: 0)."
            )
        }

        await serialLock.acquire()
        defer {
            Task { await serialLock.release() }
        }

        // Immediately re-check queued deadline & connection generation upon acquiring the serial lock!
        if Task.isCancelled || !connectionValid() {
            throw DesktopAXError(status: 409, code: "emergency_stopped", message: "Desktop action cancelled while queued.")
        }
        if ProcessInfo.processInfo.systemUptime > deadlineUptime {
            throw DesktopAXError(
                status: 408,
                code: "rpc_deadline_expired",
                message: "Desktop action timed out while queued before execution (executedCount: 0)."
            )
        }

        return try await executeSerialized(
            params: params,
            deviceId: deviceId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
    }

    private func executeSerialized(
        params: [String: Any],
        deviceId: String,
        deadlineUptime: TimeInterval,
        connectionValid: @escaping @Sendable () -> Bool
    ) async throws -> [String: Any] {
        guard let rawGrantId = params["grantId"] as? String else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "Action requires a valid grantId.")
        }
        let grantId = rawGrantId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !grantId.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "Action requires a non-empty grantId.")
        }

        let startGen = try beginExecutionCheck(grantId: grantId)
        let actionStartMs = Date().timeIntervalSince1970 * 1000.0
        let observeStartMs = DesktopIntegerParsing.parseFiniteDouble(params["observeStartMs"]) ?? actionStartMs
        let frameCapturedMs = DesktopIntegerParsing.parseFiniteDouble(params["frameCapturedMs"]) ?? actionStartMs
        let axSnapshotMs = DesktopIntegerParsing.parseFiniteDouble(params["axSnapshotMs"]) ?? actionStartMs
        let rpcSentMs = DesktopIntegerParsing.parseFiniteDouble(params["rpcSentMs"]) ?? actionStartMs

        let posture = ((params["posture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            .flatMap { $0.isEmpty ? nil : $0 } ?? "app"

        guard let actions = params["actions"] as? [[String: Any]], !actions.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_actions", message: "No actions supplied.")
        }

        let requiresDesktopMode = (posture == "desktop")
            || actions.contains { act in
                guard let t = act["type"] as? String else { return false }
                return Self.desktopPostureActionTypes.contains(t)
            }

        // FAIL-CLOSED LOCAL GATE: never execute Desktop posture or raw mouse/key injection unless user
        // explicitly opted into "Allow Desktop Mode" in Settings!
        if requiresDesktopMode && !isAllowDesktopModeEnabled {
            throw DesktopAXError(
                status: 403,
                code: "desktop_mode_disabled",
                message: "Desktop Mode is disabled locally. Enable \"Allow Desktop Mode\" in Superspace Settings first."
            )
        }

        let explicitPid = DesktopIntegerParsing.parsePID(params["pid"])
        let windowId = DesktopIntegerParsing.parseWindowID(params["windowId"])
        if params["pid"] != nil && explicitPid == nil {
            throw DesktopAXError(status: 400, code: "invalid_pid", message: "Action received out-of-range or invalid PID.")
        }
        if params["windowId"] != nil && windowId == nil {
            throw DesktopAXError(status: 400, code: "invalid_window_id", message: "Action received out-of-range or invalid windowId.")
        }

        let bundleId = params["bundleId"] as? String
        let appName = params["appName"] as? String
        let frameId = params["frameId"] as? String
        let includePostObserve = DesktopIntegerParsing.parseJSONBoolean(params["includePostObserve"]) ?? true

        let isDisplayWideGuide = (posture == "guide" && explicitPid == nil && windowId == nil)
        let pid: Int32
        if requiresDesktopMode && explicitPid == nil && windowId == nil {
            pid = resolveFrontmostSafePIDOrZero()
        } else if isDisplayWideGuide {
            // Plan-capped Desktop grant (`posture == "guide"`, no pid/windowId): allow read-only `wait`
            // and display-wide `callout` without failing with `invalid_target`.
            pid = 0
        } else {
            pid = try DesktopAXInspector.resolveTargetPID(explicitPid: explicitPid, windowId: windowId)
            _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)
        }

        let primaryActionType = (actions.first?["type"] as? String) ?? "unknown"
        var executedCount = 0
        var summaries: [String] = []
        var changedResult: Bool? = nil
        var assertionPassedResult: Bool? = nil
        var scriptingOutputResult: Any? = nil
        var confirmationReceipt: [String: Any]? = nil
        var physicalYielded = false
        var yieldCooldownMs = 0
        var telemetryOk = false

        if requiresDesktopMode {
            interruptGuard?.syncSyntheticEventTag(currentSyntheticEventTag())
            lock.withLock {
                desktopPostureExecuting = true
                physicalYieldFlagged = false
            }
        }

        defer {
            if requiresDesktopMode {
                lock.withLock {
                    desktopPostureExecuting = false
                }
            }
            // Guarantee `releaseAll()` on ANY thrown error path across the entire lifecycle
            // (including Secure Input or post-observe errors after a `hold`!).
            if !telemetryOk {
                ariCursor.hide(animated: false)
                releaseAll()
            }
            let actionEndMs = Date().timeIntervalSince1970 * 1000.0
            clockLogger.record(DesktopClockTelemetry(
                observeStartMs: observeStartMs,
                frameCapturedMs: frameCapturedMs,
                axSnapshotMs: axSnapshotMs,
                rpcSentMs: rpcSentMs,
                actionStartMs: actionStartMs,
                actionEndMs: actionEndMs,
                posture: posture,
                actionType: primaryActionType,
                ok: telemetryOk,
                physicalYielded: physicalYielded
            ))
        }

        // Check if physical human yield cooldown is ALREADY active before starting Desktop actions.
        if requiresDesktopMode {
            let status = interruptGuard?.physicalYieldStatus() ?? (yielded: false, cooldownMs: 0)
            if status.yielded {
                physicalYielded = true
                yieldCooldownMs = status.cooldownMs
                ariCursor.hide(animated: false)
                releaseAll()
                var yieldResult: [String: Any] = [
                    "executedCount": 0,
                    "summaries": [],
                    "physicalYielded": true,
                    "yieldCooldownMs": yieldCooldownMs
                ]
                if let deictic = inkOverlay.deicticContextMatching(
                    posture: posture,
                    pid: pid,
                    windowId: windowId,
                    bundleId: bundleId
                ) {
                    yieldResult["deicticContext"] = deictic
                }
                telemetryOk = true
                return yieldResult
            }
        }

        do {
        for action in actions {
            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            if requiresDesktopMode {
                try assertNotPhysicallyYielded()
            }

            guard let type = action["type"] as? String else {
                throw DesktopAXError(status: 400, code: "invalid_action", message: "Action is missing 'type'.")
            }
            if isDisplayWideGuide && type != "callout" && type != "wait" {
                throw DesktopAXError(
                    status: 403,
                    code: "posture_denied",
                    message: "Display-wide guide posture permits only callout and wait actions."
                )
            }
            let summary = (action["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? type

            switch type {
            case "el_press":
                guard let ref = DesktopIntegerParsing.parseElementRef(action["ref"]) else {
                    throw DesktopAXError(status: 400, code: "invalid_ref", message: "el_press requires integer ref >= 1.")
                }
                try performPress(
                    grantId: grantId,
                    ref: ref,
                    frameId: frameId,
                    pid: pid,
                    windowId: windowId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "el_type":
                guard let ref = DesktopIntegerParsing.parseElementRef(action["ref"]) else {
                    throw DesktopAXError(status: 400, code: "invalid_ref", message: "el_type requires integer ref >= 1.")
                }
                guard let text = action["text"] as? String else {
                    throw DesktopAXError(status: 400, code: "invalid_text", message: "el_type requires string text.")
                }
                try performTypeWithVerify(
                    grantId: grantId,
                    ref: ref,
                    text: text,
                    frameId: frameId,
                    pid: pid,
                    windowId: windowId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "el_focus":
                guard let ref = DesktopIntegerParsing.parseElementRef(action["ref"]) else {
                    throw DesktopAXError(status: 400, code: "invalid_ref", message: "el_focus requires integer ref >= 1.")
                }
                try performFocus(
                    grantId: grantId,
                    ref: ref,
                    frameId: frameId,
                    pid: pid,
                    windowId: windowId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "scroll":
                let dx = DesktopIntegerParsing.parseFiniteDouble(action["dx"]) ?? 0
                let dy = DesktopIntegerParsing.parseFiniteDouble(action["dy"]) ?? 0
                let x = DesktopIntegerParsing.parseFiniteDouble(action["x"])
                let y = DesktopIntegerParsing.parseFiniteDouble(action["y"])
                if action["x"] != nil && x == nil {
                    throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "scroll x must be a finite number.")
                }
                if action["y"] != nil && y == nil {
                    throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "scroll y must be a finite number.")
                }
                try performScroll(
                    grantId: grantId,
                    dx: dx,
                    dy: dy,
                    localX: x,
                    localY: y,
                    pid: pid,
                    windowId: windowId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "wait_for_change":
                let rawTimeout = DesktopIntegerParsing.parseFiniteDouble(action["timeoutMs"]) ?? 2_000
                let timeoutMs = max(100, min(10_000, rawTimeout))
                let didChange = try await performWaitForChange(
                    grantId: grantId,
                    timeoutMs: timeoutMs,
                    frameId: frameId,
                    pid: pid,
                    windowId: windowId,
                    deviceId: deviceId,
                    bundleId: bundleId,
                    appName: appName,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                changedResult = didChange
                executedCount += 1
                summaries.append(summary)

            case "assert_text":
                guard let contains = action["contains"] as? String, !contains.isEmpty else {
                    throw DesktopAXError(status: 400, code: "invalid_assert", message: "assert_text requires non-empty 'contains'.")
                }
                let ref: Int?
                if action["ref"] != nil {
                    guard let parsed = DesktopIntegerParsing.parseElementRef(action["ref"]) else {
                        throw DesktopAXError(status: 400, code: "invalid_ref", message: "assert_text ref must be integer >= 1.")
                    }
                    ref = parsed
                } else {
                    ref = nil
                }
                let passed = try performAssertText(
                    grantId: grantId,
                    ref: ref,
                    contains: contains,
                    frameId: frameId,
                    pid: pid,
                    windowId: windowId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                assertionPassedResult = passed
                executedCount += 1
                summaries.append(summary)

            case "wait":
                let rawMs = DesktopIntegerParsing.parseFiniteDouble(action["ms"]) ?? 250
                let clampedMs = max(0, min(10_000, rawMs))
                try await sleepInterruptibly(
                    ms: clampedMs,
                    startGen: startGen,
                    grantId: grantId,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "callout":
                try performCallout(
                    action: action,
                    grantId: grantId,
                    pid: pid,
                    windowId: windowId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "request_focus_escalation":
                try await performFocusEscalation(
                    action: action,
                    grantId: grantId,
                    frameId: frameId,
                    pid: pid,
                    windowId: windowId,
                    bundleId: bundleId,
                    appName: appName,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "scripting":
                let op = action["op"] as? String
                try assertNotCancelledOrExpired(
                    startGen: startGen,
                    grantId: grantId,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                let scriptRes = try await scriptingBridge.execute(
                    op: op,
                    grantedBundleId: bundleId,
                    pid: pid,
                    checkStillAllowed: { [self] in
                        try self.assertNotCancelledOrExpired(
                            startGen: startGen,
                            grantId: grantId,
                            deadlineUptime: deadlineUptime,
                            connectionValid: connectionValid
                        )
                    }
                )
                try assertNotCancelledOrExpired(
                    startGen: startGen,
                    grantId: grantId,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                scriptingOutputResult = scriptRes.output.wireValue
                executedCount += 1
                summaries.append(summary)

            // MARK: Phase 3 Desktop Posture Actions

            case "move":
                try await performDesktopMove(
                    action: action,
                    grantId: grantId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "click":
                try await performDesktopClick(
                    action: action,
                    doubleClick: false,
                    grantId: grantId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "double":
                try await performDesktopClick(
                    action: action,
                    doubleClick: true,
                    grantId: grantId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "drag":
                try await performDesktopDrag(
                    action: action,
                    grantId: grantId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "type":
                try await performDesktopType(
                    action: action,
                    grantId: grantId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "press":
                try await performDesktopPress(
                    action: action,
                    grantId: grantId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "hold":
                try await performDesktopHold(
                    action: action,
                    grantId: grantId,
                    startGen: startGen,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                executedCount += 1
                summaries.append(summary)

            case "release":
                try performDesktopRelease(action: action)
                executedCount += 1
                summaries.append(summary)

            case "confirm":
                let receipt = try performDesktopConfirm(action: action)
                confirmationReceipt = receipt
                executedCount += 1
                summaries.append(summary)

            default:
                throw DesktopAXError(status: 400, code: "unsupported_action", message: "Unsupported desktop action type: \(type)")
            }

            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            if requiresDesktopMode {
                try assertNotPhysicallyYielded()
            }
        }
        } catch let yieldErr as DesktopPhysicalYieldInterrupt {
            physicalYielded = true
            yieldCooldownMs = yieldErr.cooldownMs
            ariCursor.hide(animated: false)
            releaseAll()
        } catch {
            if requiresDesktopMode {
                ariCursor.hide(animated: false)
                releaseAll()
            }
            throw error
        }

        var result: [String: Any] = [
            "executedCount": executedCount,
            "summaries": summaries,
            "physicalYielded": physicalYielded,
            "yieldCooldownMs": yieldCooldownMs
        ]
        if let deictic = inkOverlay.deicticContextMatching(
            posture: posture,
            pid: pid,
            windowId: windowId,
            bundleId: bundleId
        ) {
            result["deicticContext"] = deictic
        }
        if let changedResult {
            result["changed"] = changedResult
        }
        if let assertionPassedResult {
            result["assertionPassed"] = assertionPassedResult
        }
        if let scriptingOutputResult {
            result["scriptingOutput"] = scriptingOutputResult
        }
        if let confirmationReceipt {
            result["confirmation"] = confirmationReceipt
        }

        // For intermediate steps in a Host multi-step batch (`includePostObserve == false`), or when
        // physical human yield aborted the batch cleanly, skip post-action re-observe!
        guard includePostObserve && !physicalYielded else {
            try DesktopAXInspector.assertNotSecureInput()
            telemetryOk = true
            return result
        }

        // Capture fresh post-action overview image + AX frame fence; NEVER swallow secure_input_active!
        var capturedImage: DesktopCapturedImageFile? = nil
        do {
            if (requiresDesktopMode || isDisplayWideGuide) && explicitPid == nil && windowId == nil {
                capturedImage = try await observer.captureDesktopDisplayImage(cropRectPt: nil)
            } else if pid > 0 {
                capturedImage = try await observer.captureImage(
                    pid: pid,
                    windowId: windowId,
                    bundleId: bundleId,
                    appName: appName,
                    cropRectPt: nil
                )
            }
        } catch let err as DesktopAXError {
            if err.code == "secure_input_active" || err.code == "target_denied" {
                throw err
            }
        } catch {
            // Non-security screenshot failure does not erase the completed action summary.
        }

        do {
            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            try DesktopAXInspector.assertNotSecureInput()
        } catch {
            DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
            throw error
        }

        let scale = capturedImage?.scaleFactor ?? 2.0

        var postAX: DesktopAXObservedFrame? = nil
        if pid > 0 {
            do {
                postAX = try inspector.observe(
                    grantId: grantId,
                    pid: pid,
                    windowId: windowId ?? capturedImage?.windowId,
                    deviceId: deviceId,
                    bundleId: bundleId,
                    appName: appName,
                    scaleFactor: scale
                )
            } catch let err as DesktopAXError {
                if err.code == "secure_input_active" || err.code == "target_denied" {
                    DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
                    throw err
                }
            } catch {
                // Non-security AX observation failure leaves completed action summary intact.
            }
        }

        do {
            try DesktopAXInspector.assertNotSecureInput()
        } catch {
            DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
            throw error
        }

        if let postAX {
            result["fence"] = Self.encodeFence(postAX.fence)
            result["elements"] = postAX.elements.map(Self.encodeElement)
        } else if let img = capturedImage {
            let fallbackFence = DesktopFrameFence(
                frameId: "frame-\(UUID().uuidString.lowercased().prefix(12))",
                displayTimeMs: Date().timeIntervalSince1970 * 1000.0,
                deviceId: deviceId,
                pid: pid,
                windowId: img.windowId ?? windowId,
                axRevision: 0,
                scaleFactor: img.scaleFactor
            )
            result["fence"] = Self.encodeFence(fallbackFence)
        }

        if let img = capturedImage {
            result["imagePath"] = img.imagePath
            result["imageMimeType"] = img.mimeType
            result["imageWidth"] = img.width
            result["imageHeight"] = img.height
        }

        telemetryOk = true
        return result
    }

    // MARK: - Action Implementations

    private func assertPointNotBlockedBySelfImmunity(pointPt: CGPoint, targetPid: Int32) throws {
        let imm = selfImmunityProvider()
        if DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: pointPt,
            ownPid: imm.ownPid,
            targetPid: targetPid,
            ambientInteractiveRectsPt: imm.ambientInteractiveRectsPt,
            approvalCardRectsPt: imm.approvalCardRectsPt,
            visibleStandardWindowFramePt: imm.visibleStandardWindowFramePt
        ) {
            throw DesktopAXError(
                status: 409,
                code: "self_immunity_blocked",
                message: "Refused action overlapping Superspace UI or own process."
            )
        }
    }

    private func resolveAndVerifyElement(
        grantId: String,
        ref: Int,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?
    ) throws -> (element: AXUIElement, snapshot: DesktopElementSnapshot) {
        let (entry, _) = try inspector.lookupElement(
            grantId: grantId,
            frameId: frameId,
            ref: ref,
            expectedPid: pid,
            expectedWindowId: windowId
        )

        let nowSnap = try inspector.readLiveSnapshot(of: entry.element)
        if let reason = DesktopElementCheck.changed(then: entry.snapshot, now: nowSnap, tolerancePt: 1.0) {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: \(reason)"
            )
        }
        guard let verified = nowSnap else {
            throw DesktopAXError(status: 409, code: "stale_target", message: "stale_target: element_gone")
        }

        let center = CGPoint(x: verified.rect.midX, y: verified.rect.midY)
        try assertPointNotBlockedBySelfImmunity(pointPt: center, targetPid: pid)
        return (entry.element, verified)
    }

    private func performPress(
        grantId: String,
        ref: Int,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws {
        try DesktopAXInspector.assertNotSecureInput()
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            throw DesktopAXError(status: 403, code: "accessibility_denied", message: "Accessibility permission required.")
        }
        let (axEl, _) = try resolveAndVerifyElement(
            grantId: grantId,
            ref: ref,
            frameId: frameId,
            pid: pid,
            windowId: windowId
        )
        // Revalidate cancellation, deadline, connection, and secure input IMMEDIATELY before AXPress!
        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()

        let err = AXUIElementPerformAction(axEl, kAXPressAction as CFString)
        guard err == .success else {
            throw DesktopAXError(
                status: 502,
                code: "ax_press_failed",
                message: "AXPress failed for element #\(ref) (AXError \(err.rawValue))."
            )
        }
    }

    private func performTypeWithVerify(
        grantId: String,
        ref: Int,
        text: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws {
        try DesktopAXInspector.assertNotSecureInput()
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            throw DesktopAXError(status: 403, code: "accessibility_denied", message: "Accessibility permission required.")
        }

        let (axEl, snap) = try resolveAndVerifyElement(
            grantId: grantId,
            ref: ref,
            frameId: frameId,
            pid: pid,
            windowId: windowId
        )
        if DesktopTargetDenylist.isSecureRole(snap.role) {
            throw DesktopAXError(
                status: 403,
                code: "secure_field_denied",
                message: "Refusing to type into secure password field."
            )
        }

        // Revalidate cancellation, deadline, connection, and Secure Event Input right before focus AND right before value write!
        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()
        _ = AXUIElementSetAttributeValue(axEl, kAXFocusedAttribute as CFString, kCFBooleanTrue)

        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()
        let writeErr = AXUIElementSetAttributeValue(axEl, kAXValueAttribute as CFString, text as CFTypeRef)
        guard writeErr == .success else {
            throw DesktopAXError(
                status: 409,
                code: "needs_focus_escalation",
                message: "needs_focus_escalation: AX value write did not stick in target control"
            )
        }

        // MANDATORY Type-Then-Verify readback: never report success unless the written text committed.
        var readback = try inspector.readNonSecureTextValue(of: axEl)
        if readback != text {
            Thread.sleep(forTimeInterval: 0.015)
            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            readback = try inspector.readNonSecureTextValue(of: axEl)
        }
        guard readback == text else {
            throw DesktopAXError(
                status: 409,
                code: "needs_focus_escalation",
                message: "needs_focus_escalation: AX value write did not stick in target control"
            )
        }
    }

    private func performFocus(
        grantId: String,
        ref: Int,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws {
        try DesktopAXInspector.assertNotSecureInput()
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            throw DesktopAXError(status: 403, code: "accessibility_denied", message: "Accessibility permission required.")
        }
        let (axEl, _) = try resolveAndVerifyElement(
            grantId: grantId,
            ref: ref,
            frameId: frameId,
            pid: pid,
            windowId: windowId
        )
        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()

        let err = AXUIElementSetAttributeValue(axEl, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard err == .success else {
            throw DesktopAXError(
                status: 502,
                code: "ax_focus_failed",
                message: "AXFocused write failed for element #\(ref) (AXError \(err.rawValue))."
            )
        }
    }

    private func performScroll(
        grantId: String,
        dx: Double,
        dy: Double,
        localX: Double?,
        localY: Double?,
        pid: Int32,
        windowId: UInt32?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws {
        try DesktopAXInspector.assertNotSecureInput()

        guard let winBounds = inspector.resolveWindowBounds(pid: pid, windowId: windowId),
              winBounds.width > 1, winBounds.height > 1 else {
            throw DesktopAXError(
                status: 404,
                code: "window_not_found",
                message: "Cannot resolve target window bounds for scroll."
            )
        }

        // Convert window-local coordinates (from `server/agentTools.ts`) to global Quartz screen points
        // BEFORE checking window bounds and `DesktopSelfImmunity`!
        guard let globalPt = DesktopScrollGeometry.windowLocalToGlobal(
            localX: localX,
            localY: localY,
            windowFrame: winBounds
        ) else {
            throw DesktopAXError(
                status: 400,
                code: "out_of_window_bounds",
                message: "Window-local scroll coordinates lie outside the granted target window bounds."
            )
        }

        try assertPointNotBlockedBySelfImmunity(pointPt: globalPt, targetPid: pid)

        let clampedDX = Int32(clamping: Int(max(-5000, min(5000, dx)).rounded()))
        let clampedDY = Int32(clamping: Int(max(-5000, min(5000, dy)).rounded()))

        guard let ev = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 2,
            wheel1: clampedDY,
            wheel2: clampedDX,
            wheel3: 0
        ) else {
            throw DesktopAXError(status: 502, code: "scroll_event_failed", message: "Failed to create CGEvent scroll event.")
        }
        ev.location = globalPt

        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()
        ev.postToPid(pid)
    }

    private func performWaitForChange(
        grantId: String,
        timeoutMs: Double,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        deviceId: String,
        bundleId: String?,
        appName: String?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws -> Bool {
        try DesktopAXInspector.assertNotSecureInput()

        let baseline: [DesktopElementInfo]
        if let cached = inspector.cachedElements(grantId: grantId, frameId: frameId, pid: pid, windowId: windowId) {
            baseline = cached
        } else {
            baseline = (try inspector.observe(
                grantId: grantId,
                pid: pid,
                windowId: windowId,
                deviceId: deviceId,
                bundleId: bundleId,
                appName: appName,
                scaleFactor: 2.0
            )).elements
        }

        let deadline = Date().addingTimeInterval(timeoutMs / 1000.0)
        while Date() < deadline {
            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            try await sleepInterruptibly(
                ms: 120,
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            try DesktopAXInspector.assertNotSecureInput()
            let current = try inspector.observe(
                grantId: grantId,
                pid: pid,
                windowId: windowId,
                deviceId: deviceId,
                bundleId: bundleId,
                appName: appName,
                scaleFactor: 2.0
            ).elements
            let diff = DesktopElementOrdering.diff(previous: baseline, current: current)
            if !diff.isEmpty {
                return true
            }
        }
        try DesktopAXInspector.assertNotSecureInput()
        return false
    }

    private func performAssertText(
        grantId: String,
        ref: Int?,
        contains: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws -> Bool {
        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()

        let matched: Bool
        if let ref {
            let (entry, _) = try inspector.lookupElement(
                grantId: grantId,
                frameId: frameId,
                ref: ref,
                expectedPid: pid,
                expectedWindowId: windowId
            )
            let liveSnap = try inspector.readLiveSnapshot(of: entry.element)
            if let name = liveSnap?.name, name.contains(contains) {
                matched = true
            } else if let val = try inspector.readNonSecureTextValue(of: entry.element), val.contains(contains) {
                matched = true
            } else {
                matched = false
            }
        } else {
            let texts = try inspector.collectVisibleText(pid: pid, windowId: windowId)
            matched = texts.contains(where: { $0.contains(contains) })
        }

        // Revalidate Secure Event Input immediately before returning assertion result.
        try DesktopAXInspector.assertNotSecureInput()
        return matched
    }

    private func performCallout(
        action: [String: Any],
        grantId: String,
        pid: Int32,
        windowId: UInt32?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws {
        try DesktopAXInspector.assertNotSecureInput()

        guard let rawKind = action["kind"] as? String,
              let kind = DesktopCalloutKind(wireValue: rawKind) else {
            throw DesktopAXError(
                status: 400,
                code: "invalid_callout",
                message: "callout requires kind in (ring, arrow, label, ghost_cursor)."
            )
        }

        guard let x = DesktopIntegerParsing.parseFiniteDouble(action["x"]),
              let y = DesktopIntegerParsing.parseFiniteDouble(action["y"]) else {
            throw DesktopAXError(
                status: 400,
                code: "invalid_coordinates",
                message: "callout requires finite numeric x and y coordinates."
            )
        }

        let w: Double?
        if action["w"] != nil {
            guard let parsedW = DesktopIntegerParsing.parseFiniteDouble(action["w"]), parsedW >= 1.0 else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_coordinates",
                    message: "callout w must be a finite number >= 1."
                )
            }
            w = parsedW
        } else {
            w = nil
        }

        let h: Double?
        if action["h"] != nil {
            guard let parsedH = DesktopIntegerParsing.parseFiniteDouble(action["h"]), parsedH >= 1.0 else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_coordinates",
                    message: "callout h must be a finite number >= 1."
                )
            }
            h = parsedH
        } else {
            h = nil
        }

        let label: String?
        if let rawLabel = action["label"] {
            guard let str = rawLabel as? String else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_callout",
                    message: "callout label must be a string."
                )
            }
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > DesktopCalloutState.maxLabelChars {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_callout",
                    message: "callout label exceeds \(DesktopCalloutState.maxLabelChars) characters."
                )
            }
            label = trimmed.isEmpty ? nil : trimmed
        } else {
            label = nil
        }

        let ttlSec: Double
        if action["ttlSec"] != nil {
            guard let parsedTTL = DesktopIntegerParsing.parseFiniteDouble(action["ttlSec"]), parsedTTL > 0 else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_callout",
                    message: "callout ttlSec must be a positive finite number."
                )
            }
            ttlSec = parsedTTL
        } else {
            ttlSec = DesktopCalloutState.defaultTTLSec
        }

        let winBounds: CGRect
        if pid == 0 && windowId == nil {
            // Display-wide Plan-capped `guide` callout using global Quartz display bounds.
            let displayBounds = CGDisplayBounds(CGMainDisplayID())
            guard !displayBounds.isEmpty, displayBounds.width > 1, displayBounds.height > 1 else {
                throw DesktopAXError(
                    status: 404,
                    code: "display_not_found",
                    message: "Cannot resolve main display bounds for display-wide callout."
                )
            }
            winBounds = displayBounds
        } else {
            guard let resolved = inspector.resolveWindowBounds(pid: pid, windowId: windowId),
                  resolved.width > 1, resolved.height > 1 else {
                throw DesktopAXError(
                    status: 404,
                    code: "window_not_found",
                    message: "Cannot resolve target window bounds for callout."
                )
            }
            winBounds = resolved
        }

        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()

        let calloutId = (action["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedId = (calloutId?.isEmpty == false)
            ? calloutId!
            : "callout-\(UUID().uuidString.lowercased().prefix(8))"

        guard calloutOverlay.showWindowLocalCallout(
            id: resolvedId,
            kind: kind,
            x: x,
            y: y,
            w: w,
            h: h,
            windowFrame: winBounds,
            label: label,
            ttlSec: ttlSec
        ) != nil else {
            throw DesktopAXError(
                status: 400,
                code: "out_of_window_bounds",
                message: "Window-local callout coordinates lie outside the granted target window bounds."
            )
        }
    }

    private func performFocusEscalation(
        action: [String: Any],
        grantId: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        bundleId: String?,
        appName: String?,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try DesktopAXInspector.assertNotSecureInput()
        _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            throw DesktopAXError(
                status: 403,
                code: "accessibility_denied",
                message: "Accessibility permission required for focus escalation."
            )
        }

        guard let escalationAction = (action["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              escalationAction == "click" || escalationAction == "type" else {
            throw DesktopAXError(
                status: 400,
                code: "invalid_action",
                message: "request_focus_escalation requires action \"click\" or \"type\"."
            )
        }

        let ref: Int?
        if action["ref"] != nil {
            guard let parsedRef = DesktopIntegerParsing.parseElementRef(action["ref"]) else {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_ref",
                    message: "request_focus_escalation ref must be integer >= 1."
                )
            }
            ref = parsedRef
        } else {
            ref = nil
        }

        let localX = DesktopIntegerParsing.parseFiniteDouble(action["x"])
        let localY = DesktopIntegerParsing.parseFiniteDouble(action["y"])
        if action["x"] != nil && localX == nil {
            throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "request_focus_escalation x must be a finite number.")
        }
        if action["y"] != nil && localY == nil {
            throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "request_focus_escalation y must be a finite number.")
        }

        let typingChunks: [String]
        if escalationAction == "type" {
            guard let text = action["text"] as? String else {
                throw DesktopAXError(status: 400, code: "invalid_text", message: "request_focus_escalation type requires string text.")
            }
            do {
                typingChunks = try DesktopPeriodSubstitutionGuard.validatedChunksForUnicodeTyping(text)
            } catch DesktopTypingValidationError.empty {
                throw DesktopAXError(status: 400, code: "invalid_text", message: "request_focus_escalation text must not be empty.")
            } catch DesktopTypingValidationError.containsNullByte {
                throw DesktopAXError(status: 400, code: "invalid_text", message: "request_focus_escalation text must not contain NUL bytes.")
            } catch DesktopTypingValidationError.exceedsMaxLength(let actual, let limit) {
                throw DesktopAXError(
                    status: 400,
                    code: "invalid_text",
                    message: "request_focus_escalation text length \(actual) exceeds limit of \(limit) characters."
                )
            }
        } else {
            typingChunks = []
        }

        // Resolve target element or window-local coordinates BEFORE focusing.
        var resolvedAXElement: AXUIElement? = nil
        var targetGlobalPt: CGPoint? = nil
        if let ref {
            let (axEl, snap) = try resolveAndVerifyElement(
                grantId: grantId,
                ref: ref,
                frameId: frameId,
                pid: pid,
                windowId: windowId
            )
            if escalationAction == "type" && DesktopTargetDenylist.isSecureRole(snap.role) {
                throw DesktopAXError(
                    status: 403,
                    code: "secure_field_denied",
                    message: "Refusing focus-escalated typing into secure password field."
                )
            }
            resolvedAXElement = axEl
            targetGlobalPt = CGPoint(x: snap.rect.midX, y: snap.rect.midY)
        } else if localX != nil || localY != nil {
            guard let winBounds = inspector.resolveWindowBounds(pid: pid, windowId: windowId),
                  winBounds.width > 1, winBounds.height > 1 else {
                throw DesktopAXError(
                    status: 404,
                    code: "window_not_found",
                    message: "Cannot resolve target window bounds for focus escalation."
                )
            }
            guard let globalPt = DesktopScrollGeometry.windowLocalToGlobal(
                localX: localX,
                localY: localY,
                windowFrame: winBounds
            ) else {
                throw DesktopAXError(
                    status: 400,
                    code: "out_of_window_bounds",
                    message: "Window-local focus-escalation coordinates lie outside the granted target window bounds."
                )
            }
            try assertPointNotBlockedBySelfImmunity(pointPt: globalPt, targetPid: pid)
            targetGlobalPt = globalPt
        } else if escalationAction == "click" {
            throw DesktopAXError(
                status: 400,
                code: "invalid_coordinates",
                message: "request_focus_escalation click requires either ref or window-local (x, y)."
            )
        }

        guard let targetApp = NSRunningApplication(processIdentifier: pid), !targetApp.isTerminated else {
            throw DesktopAXError(
                status: 404,
                code: "target_not_running",
                message: "Target process \(pid) is no longer running."
            )
        }
        if let reason = DesktopTargetDenylist.denialReason(bundleId: targetApp.bundleIdentifier, appName: targetApp.localizedName) {
            throw DesktopAXError(status: 403, code: "target_denied", message: reason)
        }

        // Snapshot previous frontmost application on the main actor so we ALWAYS restore it cleanly
        // — ONLY if the granted target app is still frontmost (never yank focus from a human switch!).
        let previousFrontPid: Int32? = await MainActor.run {
            let front = NSWorkspace.shared.frontmostApplication
            return (front != nil && front?.processIdentifier != pid) ? front?.processIdentifier : nil
        }

        let restorePreviousFrontApp: () async -> Void = {
            guard let prevPid = previousFrontPid else { return }
            await MainActor.run {
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                if let prevApp = NSRunningApplication(processIdentifier: prevPid), !prevApp.isTerminated {
                    _ = prevApp.activate()
                }
            }
        }

        // Helper resolving live coordinates against the currently raised granted window right before dispatch.
        func resolveLiveTargetBeforeDispatch() throws -> (axEl: AXUIElement?, pointPt: CGPoint?) {
            if let ref {
                let (verifiedEl, verifiedSnap) = try resolveAndVerifyElement(
                    grantId: grantId,
                    ref: ref,
                    frameId: frameId,
                    pid: pid,
                    windowId: windowId
                )
                if escalationAction == "type" && DesktopTargetDenylist.isSecureRole(verifiedSnap.role) {
                    throw DesktopAXError(
                        status: 403,
                        code: "secure_field_denied",
                        message: "Refusing focus-escalated typing into secure password field."
                    )
                }
                let pt = CGPoint(x: verifiedSnap.rect.midX, y: verifiedSnap.rect.midY)
                try assertPointNotBlockedBySelfImmunity(pointPt: pt, targetPid: pid)
                return (verifiedEl, pt)
            }
            if localX != nil || localY != nil {
                guard let winBounds = inspector.resolveWindowBounds(pid: pid, windowId: windowId),
                      winBounds.width > 1, winBounds.height > 1 else {
                    throw DesktopAXError(
                        status: 404,
                        code: "window_not_found",
                        message: "Cannot resolve raised target window bounds for focus escalation."
                    )
                }
                guard let globalPt = DesktopScrollGeometry.windowLocalToGlobal(
                    localX: localX,
                    localY: localY,
                    windowFrame: winBounds
                ) else {
                    throw DesktopAXError(
                        status: 400,
                        code: "out_of_window_bounds",
                        message: "Window-local focus-escalation coordinates lie outside the raised granted window bounds."
                    )
                }
                try assertPointNotBlockedBySelfImmunity(pointPt: globalPt, targetPid: pid)
                return (nil, globalPt)
            }
            return (nil, nil)
        }

        do {
            // Briefly activate the granted target PID.
            let activated: Bool = await MainActor.run {
                targetApp.activate()
            }
            guard activated else {
                throw DesktopAXError(
                    status: 409,
                    code: "focus_escalation_failed",
                    message: "Failed to activate granted target application PID \(pid)."
                )
            }

            // FocusStealPreventer: poll <= 250ms until target PID is verifiably frontmost; fail closed otherwise!
            let pollStart = ProcessInfo.processInfo.systemUptime
            var targetIsFrontmost = false
            while ProcessInfo.processInfo.systemUptime - pollStart <= Self.focusEscalationPollLimitSeconds {
                try assertNotCancelledOrExpired(
                    startGen: startGen,
                    grantId: grantId,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                try DesktopAXInspector.assertNotSecureInput()
                let currentFrontPid: Int32? = await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier
                }
                if currentFrontPid == pid {
                    targetIsFrontmost = true
                    break
                }
                try? await Task.sleep(nanoseconds: 15_000_000)
            }

            guard targetIsFrontmost else {
                throw DesktopAXError(
                    status: 409,
                    code: "focus_escalation_stolen",
                    message: "Target application PID \(pid) did not become frontmost within 250ms (focus stolen or blocked)."
                )
            }

            // Raise the granted window (`kAXRaiseAction`) and verify focused window identity when window-scoped!
            try inspector.raiseGrantedWindow(pid: pid, windowId: windowId)
            if windowId != nil {
                let raisePollStart = ProcessInfo.processInfo.systemUptime
                var windowMatched = false
                while ProcessInfo.processInfo.systemUptime - raisePollStart <= 0.15 {
                    try assertNotCancelledOrExpired(
                        startGen: startGen,
                        grantId: grantId,
                        deadlineUptime: deadlineUptime,
                        connectionValid: connectionValid
                    )
                    try DesktopAXInspector.assertNotSecureInput()
                    let frontPid: Int32? = await MainActor.run {
                        NSWorkspace.shared.frontmostApplication?.processIdentifier
                    }
                    guard frontPid == pid else {
                        throw DesktopAXError(
                            status: 409,
                            code: "focus_escalation_stolen",
                            message: "Focus moved away from target PID \(pid) while raising granted window."
                        )
                    }
                    if (try? inspector.assertFocusedWindowMatches(pid: pid, expectedWindowId: windowId)) != nil {
                        windowMatched = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 15_000_000)
                }
                if !windowMatched {
                    // Fail closed with exact window_focus_mismatch / window_identity_unverified error!
                    try inspector.assertFocusedWindowMatches(pid: pid, expectedWindowId: windowId)
                }
            }

            // Revalidate ALL invariants AFTER focusing & raising the granted window!
            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            try DesktopAXInspector.assertNotSecureInput()
            _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)

            guard let eventSource = CGEventSource(stateID: .privateState) else {
                throw DesktopAXError(
                    status: 502,
                    code: "event_source_failed",
                    message: "Failed to allocate private CGEventSource for focus escalation."
                )
            }
            let magicTag = currentSyntheticEventTag()
            eventSource.userData = magicTag

            func assertStillFrontmostAndSafe() async throws {
                try self.assertNotCancelledOrExpired(
                    startGen: startGen,
                    grantId: grantId,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                try DesktopAXInspector.assertNotSecureInput()
                let frontPid: Int32? = await MainActor.run {
                    NSWorkspace.shared.frontmostApplication?.processIdentifier
                }
                guard frontPid == pid else {
                    throw DesktopAXError(
                        status: 409,
                        code: "focus_escalation_stolen",
                        message: "Focus moved away from target PID \(pid) before synthetic input completed."
                    )
                }
                try self.inspector.assertFocusedWindowMatches(pid: pid, expectedWindowId: windowId)
            }

            if escalationAction == "click" {
                try await assertStillFrontmostAndSafe()
                let (_, liveClickPt) = try resolveLiveTargetBeforeDispatch()
                guard let clickPt = liveClickPt else {
                    throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "Missing click target coordinate.")
                }
                try postTaggedLeftClick(at: clickPt, source: eventSource, magicTag: magicTag)
            } else {
                // Re-resolve live element/window coordinates right before focus click.
                try await assertStillFrontmostAndSafe()
                let (liveAxEl, liveClickPt) = try resolveLiveTargetBeforeDispatch()
                resolvedAXElement = liveAxEl
                targetGlobalPt = liveClickPt

                if let axEl = resolvedAXElement {
                    _ = AXUIElementSetAttributeValue(axEl, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
                if let clickPt = targetGlobalPt {
                    try await assertStillFrontmostAndSafe()
                    try postTaggedLeftClick(at: clickPt, source: eventSource, magicTag: magicTag)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }

                // After focus click + suspension, re-verify frontmost PID, granted window, Secure Event Input,
                // AND live focused AXUIElement role/subrole before posting ANY unicode keystrokes!
                try await assertStillFrontmostAndSafe()
                try inspector.assertFocusedElementNotSecure(pid: pid)
                if ref != nil {
                    _ = try resolveLiveTargetBeforeDispatch()
                }

                var prevEndedWithSpace = false
                for chunk in typingChunks {
                    try await assertStillFrontmostAndSafe()
                    try inspector.assertFocusedElementNotSecure(pid: pid)
                    if prevEndedWithSpace && chunk.hasPrefix(" ") {
                        // Brief pause between isolated consecutive spaces prevents macOS auto-period substitution.
                        try? await Task.sleep(nanoseconds: 15_000_000)
                        try await assertStillFrontmostAndSafe()
                        try inspector.assertFocusedElementNotSecure(pid: pid)
                    }
                    try postTaggedUnicodeChunk(chunk, source: eventSource, magicTag: magicTag)
                    prevEndedWithSpace = chunk.hasSuffix(" ")
                }
            }

            // Tiny settle window so the target app ingests the synthetic event before focus restores.
            try? await Task.sleep(nanoseconds: 25_000_000)
            await restorePreviousFrontApp()
        } catch {
            await restorePreviousFrontApp()
            throw error
        }
    }

    private func postTaggedLeftClick(at point: CGPoint, source: CGEventSource, magicTag: Int64) throws {
        guard let mouseDown = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseDown,
            mouseCursorPosition: point,
            mouseButton: .left
        ), let mouseUp = CGEvent(
            mouseEventSource: source,
            mouseType: .leftMouseUp,
            mouseCursorPosition: point,
            mouseButton: .left
        ) else {
            throw DesktopAXError(status: 502, code: "click_event_failed", message: "Failed to construct synthetic mouse events.")
        }
        mouseDown.setIntegerValueField(.eventSourceUserData, value: magicTag)
        mouseUp.setIntegerValueField(.eventSourceUserData, value: magicTag)
        mouseDown.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.012)
        mouseUp.post(tap: .cghidEventTap)
    }

    private func postTaggedUnicodeChunk(_ chunk: String, source: CGEventSource, magicTag: Int64) throws {
        var utf16 = Array(chunk.utf16)
        guard !utf16.isEmpty else { return }
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            throw DesktopAXError(status: 502, code: "type_event_failed", message: "Failed to construct synthetic keyboard events.")
        }
        keyDown.flags = []
        keyUp.flags = []
        keyDown.setIntegerValueField(.eventSourceUserData, value: magicTag)
        keyUp.setIntegerValueField(.eventSourceUserData, value: magicTag)
        keyDown.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
        keyUp.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    // MARK: - Phase 3 Desktop Posture Action Implementations

    private func assertNotPhysicallyYielded() throws {
        let flagged = lock.withLock { physicalYieldFlagged }
        let status = interruptGuard?.physicalYieldStatus() ?? (yielded: false, cooldownMs: 0)
        if flagged || status.yielded {
            let cooldown = status.cooldownMs > 0 ? status.cooldownMs : Int(DesktopPhysicalYieldGuard.defaultCooldownSec * 1000.0)
            throw DesktopPhysicalYieldInterrupt(cooldownMs: cooldown)
        }
    }

    private func assertDesktopModeAndGuards(
        startGen: UInt64,
        grantId: String,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) throws {
        guard isAllowDesktopModeEnabled else {
            throw DesktopAXError(
                status: 403,
                code: "desktop_mode_disabled",
                message: "Desktop Mode was disabled during execution."
            )
        }
        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try assertNotPhysicallyYielded()
        try DesktopAXInspector.assertNotSecureInput()
    }

    /// Resolves the owner PID of the topmost on-screen window containing `point` (including nonzero-layer
    /// floating protected windows such as 1Password, Keychain, SecurityAgent, and Powerbox), validating
    /// that the point hits neither Superspace's interactive rects nor any permanently denied app!
    private func assertDesktopPointSafe(point: CGPoint) throws {
        try DesktopAXInspector.assertNotSecureInput()
        let imm = selfImmunityProvider()

        // 1. Unconditionally check Superspace's own `.osPlane`-safe interactive rects & visible standard window first.
        let probeExternalPid: Int32 = (imm.ownPid == 1) ? 2 : 1
        if DesktopSelfImmunity.isPointBlockedBySuperspace(
            pointPt: point,
            ownPid: imm.ownPid,
            targetPid: probeExternalPid,
            ambientInteractiveRectsPt: imm.ambientInteractiveRectsPt,
            approvalCardRectsPt: imm.approvalCardRectsPt,
            visibleStandardWindowFramePt: imm.visibleStandardWindowFramePt
        ) {
            throw DesktopAXError(
                status: 409,
                code: "self_immunity_blocked",
                message: "Refused desktop action overlapping Superspace UI or own process."
            )
        }

        // 2. Inspect actual window ownership beneath `point` (including floating protected layers!).
        let hitOwner = Self.windowOwnerAtGlobalPoint(point, ownPid: imm.ownPid, selfImmunity: imm)
        if let owner = hitOwner {
            if owner.pid == imm.ownPid {
                throw DesktopAXError(
                    status: 409,
                    code: "self_immunity_blocked",
                    message: "Refused desktop action targeting Superspace's own window."
                )
            }
            if let reason = DesktopTargetDenylist.denialReason(bundleId: owner.bundleId, appName: owner.appName) {
                throw DesktopAXError(status: 403, code: "target_denied", message: reason)
            }
            if DesktopSelfImmunity.isPointBlockedBySuperspace(
                pointPt: point,
                ownPid: imm.ownPid,
                targetPid: owner.pid,
                ambientInteractiveRectsPt: imm.ambientInteractiveRectsPt,
                approvalCardRectsPt: imm.approvalCardRectsPt,
                visibleStandardWindowFramePt: imm.visibleStandardWindowFramePt
            ) {
                throw DesktopAXError(
                    status: 409,
                    code: "self_immunity_blocked",
                    message: "Refused desktop action overlapping Superspace UI or own process."
                )
            }
            return
        }

        // 3. No visible window owned the point (e.g. empty desktop space): fail closed if frontmost app is denied.
        if let front = NSWorkspace.shared.frontmostApplication,
           let reason = DesktopTargetDenylist.denialReason(bundleId: front.bundleIdentifier, appName: front.localizedName) {
            throw DesktopAXError(status: 403, code: "target_denied", message: reason)
        }
    }

    /// Validates that the currently frontmost application is neither Superspace nor on `DesktopTargetDenylist`,
    /// and that the focused accessibility control is NOT a secure password field.
    private func assertFrontmostAppSafeForKeyboard() async throws -> Int32 {
        try DesktopAXInspector.assertNotSecureInput()
        let frontInfo: (pid: Int32, bundleId: String?, appName: String?)? = await MainActor.run {
            guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
            return (front.processIdentifier, front.bundleIdentifier, front.localizedName)
        }
        guard let info = frontInfo, info.pid > 0 else {
            throw DesktopAXError(status: 409, code: "no_frontmost_app", message: "No active target application for keyboard input.")
        }
        let ownPid = ProcessInfo.processInfo.processIdentifier
        if info.pid == ownPid {
            throw DesktopAXError(status: 409, code: "self_immunity_blocked", message: "Refused desktop keyboard input into Superspace itself.")
        }
        if let reason = DesktopTargetDenylist.denialReason(bundleId: info.bundleId, appName: info.appName) {
            throw DesktopAXError(status: 403, code: "target_denied", message: reason)
        }
        try inspector.assertFocusedElementNotSecure(pid: info.pid)
        return info.pid
    }

    private func resolveFrontmostSafePIDOrZero() -> Int32 {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        guard let front = NSWorkspace.shared.frontmostApplication else { return 0 }
        let fPid = front.processIdentifier
        guard fPid > 0, fPid != ownPid else { return 0 }
        if DesktopTargetDenylist.isDenied(bundleId: front.bundleIdentifier, appName: front.localizedName) {
            return 0
        }
        return fPid
    }

    static func windowOwnerAtGlobalPoint(
        _ point: CGPoint,
        ownPid: Int32,
        selfImmunity: DesktopSelfImmunitySnapshot? = nil
    ) -> (pid: Int32, bundleId: String?, appName: String?)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else {
            return nil
        }
        for info in list {
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.01 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 4, bounds.height >= 4,
                  bounds.contains(point) else {
                continue
            }
            guard let pidNum = info[kCGWindowOwnerPID as String] as? NSNumber else { continue }
            let pid = pidNum.int32Value
            guard pid > 0 else { continue }
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0

            if pid == ownPid {
                // Distinguish interactive Superspace windows/rects from transparent click-through `.osPlane`
                // and floating Ari cursor / Guide callout overlays:
                if layer == 0 {
                    return (pid: ownPid, bundleId: Bundle.main.bundleIdentifier, appName: "Superspace")
                }
                if let imm = selfImmunity {
                    let probeExternalPid: Int32 = (ownPid == 1) ? 2 : 1
                    if DesktopSelfImmunity.isPointBlockedBySuperspace(
                        pointPt: point,
                        ownPid: ownPid,
                        targetPid: probeExternalPid,
                        ambientInteractiveRectsPt: imm.ambientInteractiveRectsPt,
                        approvalCardRectsPt: imm.approvalCardRectsPt,
                        visibleStandardWindowFramePt: imm.visibleStandardWindowFramePt
                    ) {
                        return (pid: ownPid, bundleId: Bundle.main.bundleIdentifier, appName: "Superspace")
                    }
                }
                // Click-through pass-through Superspace overlay layer outside interactive rects: inspect behind it.
                continue
            }

            let running = NSRunningApplication(processIdentifier: pid)
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? running?.localizedName
            let bundleId = running?.bundleIdentifier

            // ALWAYS flag permanently denied apps (1Password, Keychain, SecurityAgent, Powerbox, Claude, System Settings)
            // at ANY window layer (including nonzero floating overlays/sheets/popovers!).
            if DesktopTargetDenylist.isDenied(bundleId: bundleId, appName: ownerName) {
                return (pid: pid, bundleId: bundleId, appName: ownerName)
            }

            // Standard interactive app windows, sheets, dialogs, and popovers (excluding system menu-bar/cursor chrome).
            if layer >= 0 && layer <= 101 {
                return (pid: pid, bundleId: bundleId, appName: ownerName)
            }
        }
        return nil
    }

    private func makeTaggedEventSource() throws -> (source: CGEventSource, tag: Int64) {
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DesktopAXError(status: 502, code: "event_source_failed", message: "Failed to allocate private CGEventSource.")
        }
        let tag = currentSyntheticEventTag()
        source.userData = tag
        interruptGuard?.syncSyntheticEventTag(tag)
        return (source, tag)
    }

    private func movePointerPaced(
        to targetPt: CGPoint,
        paced: Bool,
        durationMs: Double? = nil,
        asDrag: Bool = false,
        source: CGEventSource,
        magicTag: Int64,
        grantId: String,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        try assertDesktopModeAndGuards(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try assertDesktopPointSafe(point: targetPt)

        let currentPt = CGEvent(source: nil)?.location ?? targetPt
        let eventType: CGEventType = asDrag ? .leftMouseDragged : .mouseMoved
        let button: CGMouseButton = .left

        guard paced else {
            ariCursor.moveTo(globalQuartzPt: targetPt, autoHideAfterIdle: !asDrag)
            interruptGuard?.recordSyntheticPointerLocation(targetPt)
            if let ev = CGEvent(mouseEventSource: source, mouseType: eventType, mouseCursorPosition: targetPt, mouseButton: button) {
                ev.setIntegerValueField(.eventSourceUserData, value: magicTag)
                ev.post(tap: .cghidEventTap)
            }
            return
        }

        let waypoints = asDrag
            ? DesktopClickPacing.planDragTrajectory(from: currentPt, to: targetPt, durationMs: durationMs)
            : DesktopClickPacing.planTrajectory(from: currentPt, to: targetPt, durationMs: durationMs)
        var prevOffsetMs: Double = 0.0
        for wp in waypoints {
            let deltaMs = max(0.0, wp.offsetMs - prevOffsetMs)
            prevOffsetMs = wp.offsetMs
            if deltaMs >= 1.0 {
                try? await Task.sleep(nanoseconds: UInt64(deltaMs * 1_000_000.0))
            }
            try assertDesktopModeAndGuards(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            // Validate EVERY posted waypoint against self-immunity, floating denied windows, and Secure Input!
            try assertDesktopPointSafe(point: wp.point)
            ariCursor.moveTo(globalQuartzPt: wp.point, autoHideAfterIdle: !asDrag)
            interruptGuard?.recordSyntheticPointerLocation(wp.point)
            if let ev = CGEvent(mouseEventSource: source, mouseType: eventType, mouseCursorPosition: wp.point, mouseButton: button) {
                ev.setIntegerValueField(.eventSourceUserData, value: magicTag)
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    private func performDesktopMove(
        action: [String: Any],
        grantId: String,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        guard let x = DesktopIntegerParsing.parseFiniteDouble(action["x"]),
              let y = DesktopIntegerParsing.parseFiniteDouble(action["y"]) else {
            throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "move requires finite numeric x and y.")
        }
        let paced = DesktopIntegerParsing.parseJSONBoolean(action["paced"]) ?? true
        let (source, tag) = try makeTaggedEventSource()
        try await movePointerPaced(
            to: CGPoint(x: x, y: y),
            paced: paced,
            source: source,
            magicTag: tag,
            grantId: grantId,
            startGen: startGen,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
    }

    private func performDesktopClick(
        action: [String: Any],
        doubleClick: Bool,
        grantId: String,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        guard let x = DesktopIntegerParsing.parseFiniteDouble(action["x"]),
              let y = DesktopIntegerParsing.parseFiniteDouble(action["y"]) else {
            throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "\(doubleClick ? "double" : "click") requires finite numeric x and y.")
        }
        let paced = DesktopIntegerParsing.parseJSONBoolean(action["paced"]) ?? true
        let rawButton = (action["button"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "left"
        let (button, downType, upType) = try Self.parseMouseButton(rawButton)
        let modifierSpecs = try Self.parseModifiers(action["modifiers"])
        let targetPt = CGPoint(x: x, y: y)
        let (source, tag) = try makeTaggedEventSource()

        try await movePointerPaced(
            to: targetPt,
            paced: paced,
            source: source,
            magicTag: tag,
            grantId: grantId,
            startGen: startGen,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )

        try assertDesktopModeAndGuards(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try assertDesktopPointSafe(point: targetPt)

        let combinedFlags = modifierSpecs.reduce(CGEventFlags()) { $0.union($1.flag) }
        try pressOwnedModifiers(
            modifierSpecs,
            source: source,
            magicTag: tag,
            startGen: startGen,
            grantId: grantId
        )
        defer { releaseOwnedModifiers(modifierSpecs, source: source, magicTag: tag) }

        ariCursor.triggerClickRipple(at: targetPt)
        let clicks = doubleClick ? 2 : 1
        for clickIndex in 1...clicks {
            try assertDesktopModeAndGuards(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            // Re-validate self-immunity & target denylist right before EVERY click (including click #2 of `double`!).
            try assertDesktopPointSafe(point: targetPt)
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: targetPt, mouseButton: button),
                  let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: targetPt, mouseButton: button) else {
                throw DesktopAXError(status: 502, code: "click_event_failed", message: "Failed to build desktop mouse click events.")
            }
            down.flags = combinedFlags
            up.flags = combinedFlags
            down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
            down.setIntegerValueField(.eventSourceUserData, value: tag)
            up.setIntegerValueField(.eventSourceUserData, value: tag)
            down.post(tap: .cghidEventTap)
            try? await Task.sleep(nanoseconds: 14_000_000)
            up.post(tap: .cghidEventTap)
            if clickIndex < clicks {
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
    }

    private func performDesktopDrag(
        action: [String: Any],
        grantId: String,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        guard let fromX = DesktopIntegerParsing.parseFiniteDouble(action["fromX"]),
              let fromY = DesktopIntegerParsing.parseFiniteDouble(action["fromY"]),
              let toX = DesktopIntegerParsing.parseFiniteDouble(action["toX"]),
              let toY = DesktopIntegerParsing.parseFiniteDouble(action["toY"]) else {
            throw DesktopAXError(status: 400, code: "invalid_coordinates", message: "drag requires finite fromX, fromY, toX, toY.")
        }
        let durationMs = DesktopIntegerParsing.parseFiniteDouble(action["durationMs"])
        let fromPt = CGPoint(x: fromX, y: fromY)
        let toPt = CGPoint(x: toX, y: toY)
        try assertDesktopPointSafe(point: fromPt)
        try assertDesktopPointSafe(point: toPt)

        let (source, tag) = try makeTaggedEventSource()
        try await movePointerPaced(
            to: fromPt,
            paced: true,
            source: source,
            magicTag: tag,
            grantId: grantId,
            startGen: startGen,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )

        try assertDesktopModeAndGuards(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        try assertDesktopPointSafe(point: fromPt)
        try postHeldMouseDownLocked(
            button: .left,
            downType: .leftMouseDown,
            at: fromPt,
            source: source,
            magicTag: tag,
            startGen: startGen,
            grantId: grantId
        )
        try? await Task.sleep(nanoseconds: 20_000_000)

        do {
            try await movePointerPaced(
                to: toPt,
                paced: true,
                durationMs: durationMs,
                asDrag: true,
                source: source,
                magicTag: tag,
                grantId: grantId,
                startGen: startGen,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            lock.withLock {
                if ownedSyntheticHeldMouseButtons.removeValue(forKey: .left) != nil,
                   let mouseUp = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: toPt, mouseButton: .left) {
                    mouseUp.setIntegerValueField(.eventSourceUserData, value: tag)
                    mouseUp.post(tap: .cghidEventTap)
                }
            }
        } catch {
            releaseAll()
            throw error
        }
    }

    private func performDesktopType(
        action: [String: Any],
        grantId: String,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        guard let text = action["text"] as? String else {
            throw DesktopAXError(status: 400, code: "invalid_text", message: "type requires string text.")
        }
        let paced = DesktopIntegerParsing.parseJSONBoolean(action["paced"]) ?? false
        let chunks: [String]
        do {
            chunks = try DesktopPeriodSubstitutionGuard.validatedChunksForUnicodeTyping(text)
        } catch DesktopTypingValidationError.empty {
            throw DesktopAXError(status: 400, code: "invalid_text", message: "type text must not be empty.")
        } catch DesktopTypingValidationError.containsNullByte {
            throw DesktopAXError(status: 400, code: "invalid_text", message: "type text must not contain NUL bytes.")
        } catch DesktopTypingValidationError.exceedsMaxLength(let actual, let limit) {
            throw DesktopAXError(status: 400, code: "invalid_text", message: "type text length \(actual) exceeds limit of \(limit).")
        }

        let (source, tag) = try makeTaggedEventSource()
        var prevEndedWithSpace = false
        for chunk in chunks {
            try assertDesktopModeAndGuards(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            _ = try await assertFrontmostAppSafeForKeyboard()

            if prevEndedWithSpace && chunk.hasPrefix(" ") {
                try? await Task.sleep(nanoseconds: 16_000_000)
                try assertDesktopModeAndGuards(
                    startGen: startGen,
                    grantId: grantId,
                    deadlineUptime: deadlineUptime,
                    connectionValid: connectionValid
                )
                _ = try await assertFrontmostAppSafeForKeyboard()
            }
            try postTaggedUnicodeChunk(chunk, source: source, magicTag: tag)
            prevEndedWithSpace = chunk.hasSuffix(" ")
            if paced {
                try? await Task.sleep(nanoseconds: 12_000_000)
            }
        }
    }

    private func performDesktopPress(
        action: [String: Any],
        grantId: String,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        guard let rawKey = action["key"] as? String,
              let keyCode = Self.resolveVirtualKeyCode(rawKey) else {
            throw DesktopAXError(status: 400, code: "invalid_key", message: "press requires a recognized key name.")
        }
        let modifierSpecs = try Self.parseModifiers(action["modifiers"])
        try assertDesktopModeAndGuards(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        _ = try await assertFrontmostAppSafeForKeyboard()

        let (source, tag) = try makeTaggedEventSource()
        let combinedFlags = modifierSpecs.reduce(CGEventFlags()) { $0.union($1.flag) }
        try pressOwnedModifiers(
            modifierSpecs,
            source: source,
            magicTag: tag,
            startGen: startGen,
            grantId: grantId
        )
        defer { releaseOwnedModifiers(modifierSpecs, source: source, magicTag: tag) }

        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw DesktopAXError(status: 502, code: "key_event_failed", message: "Failed to construct key press events.")
        }
        down.flags = combinedFlags
        up.flags = combinedFlags
        down.setIntegerValueField(.eventSourceUserData, value: tag)
        up.setIntegerValueField(.eventSourceUserData, value: tag)
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(nanoseconds: 12_000_000)
        up.post(tap: .cghidEventTap)
    }

    private func performDesktopHold(
        action: [String: Any],
        grantId: String,
        startGen: UInt64,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        let rawKey = action["key"] as? String
        let rawButton = action["button"] as? String
        guard rawKey != nil || rawButton != nil else {
            throw DesktopAXError(status: 400, code: "invalid_hold", message: "hold requires at least 'key' or 'button'.")
        }

        try assertDesktopModeAndGuards(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
        let (source, tag) = try makeTaggedEventSource()

        if let rawKey {
            _ = try await assertFrontmostAppSafeForKeyboard()
            guard let keyCode = Self.resolveVirtualKeyCode(rawKey) else {
                throw DesktopAXError(status: 400, code: "invalid_key", message: "hold received unrecognized key \"\(rawKey)\".")
            }
            try postHeldKeyDownLocked(
                keyCode: keyCode,
                flags: [],
                source: source,
                magicTag: tag,
                startGen: startGen,
                grantId: grantId
            )
        }

        if let rawButton {
            let (button, downType, _) = try Self.parseMouseButton(rawButton.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            let targetPt: CGPoint
            if let x = DesktopIntegerParsing.parseFiniteDouble(action["x"]),
               let y = DesktopIntegerParsing.parseFiniteDouble(action["y"]) {
                targetPt = CGPoint(x: x, y: y)
            } else {
                targetPt = CGEvent(source: nil)?.location ?? .zero
            }
            try assertDesktopPointSafe(point: targetPt)
            ariCursor.moveTo(globalQuartzPt: targetPt, autoHideAfterIdle: false)
            try postHeldMouseDownLocked(
                button: button,
                downType: downType,
                at: targetPt,
                source: source,
                magicTag: tag,
                startGen: startGen,
                grantId: grantId
            )
        }
    }

    private func performDesktopRelease(action: [String: Any]) throws {
        let releaseAllFlag = DesktopIntegerParsing.parseJSONBoolean(action["releaseAll"]) ?? false
        let rawKey = action["key"] as? String
        let rawButton = action["button"] as? String

        if releaseAllFlag || (rawKey == nil && rawButton == nil) {
            releaseAll()
            return
        }

        let (source, tag) = try makeTaggedEventSource()
        if let rawKey {
            guard let keyCode = Self.resolveVirtualKeyCode(rawKey) else {
                throw DesktopAXError(status: 400, code: "invalid_key", message: "release received unrecognized key \"\(rawKey)\".")
            }
            lock.withLock {
                let removedHeld = ownedSyntheticHeldKeyCodes.remove(keyCode) != nil
                let removedMod = ownedSyntheticModifierKeyCodes.remove(keyCode) != nil
                if (removedHeld || removedMod),
                   let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) {
                    up.flags = []
                    up.setIntegerValueField(.eventSourceUserData, value: tag)
                    up.post(tap: .cghidEventTap)
                }
            }
        }

        if let rawButton {
            let (button, _, upType) = try Self.parseMouseButton(rawButton.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            lock.withLock {
                if let pt = ownedSyntheticHeldMouseButtons.removeValue(forKey: button),
                   let up = CGEvent(mouseEventSource: source, mouseType: upType, mouseCursorPosition: pt, mouseButton: button) {
                    up.setIntegerValueField(.eventSourceUserData, value: tag)
                    up.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private func performDesktopConfirm(action: [String: Any]) throws -> [String: Any] {
        guard let rawPrompt = action["prompt"] as? String else {
            throw DesktopAXError(status: 400, code: "invalid_confirm", message: "confirm requires a non-empty prompt string.")
        }
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_confirm", message: "confirm requires a non-empty prompt string.")
        }
        // Strict fail-closed: require explicit JSON boolean `approved == true` (missing, null, malformed, or false -> reject!).
        guard DesktopIntegerParsing.parseJSONBoolean(action["approved"]) == true else {
            throw DesktopAXError(
                status: 403,
                code: "approval_required",
                message: "Desktop confirmation requires explicit human approval (approved: true)."
            )
        }
        return [
            "confirmed": true,
            "prompt": String(prompt.prefix(200)),
            "confirmedAtMs": Date().timeIntervalSince1970 * 1000.0
        ]
    }

    // MARK: - Keycode & Modifier Parsing Helpers

    private struct ModifierSpec {
        let keyCode: CGKeyCode
        let flag: CGEventFlags
    }

    private func postHeldKeyDownLocked(
        keyCode: CGKeyCode,
        flags: CGEventFlags,
        source: CGEventSource,
        magicTag: Int64,
        startGen: UInt64,
        grantId: String
    ) throws {
        try lock.withLock {
            if cancelGeneration != startGen || stopMachine.isGrantBlocked(grantId) {
                throw DesktopAXError(status: 409, code: "emergency_stopped", message: "Desktop action aborted before key hold.")
            }
            if physicalYieldFlagged {
                throw DesktopPhysicalYieldInterrupt(cooldownMs: Int(DesktopPhysicalYieldGuard.defaultCooldownSec * 1000.0))
            }
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true) else {
                throw DesktopAXError(status: 502, code: "key_event_failed", message: "Failed to construct key hold event.")
            }
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: magicTag)
            if Self.isModifierKeyCode(keyCode) {
                _ = ownedSyntheticModifierKeyCodes.insert(keyCode)
            } else {
                _ = ownedSyntheticHeldKeyCodes.insert(keyCode)
            }
            down.post(tap: .cghidEventTap)
        }
    }

    private func postHeldMouseDownLocked(
        button: CGMouseButton,
        downType: CGEventType,
        at point: CGPoint,
        source: CGEventSource,
        magicTag: Int64,
        startGen: UInt64,
        grantId: String
    ) throws {
        try lock.withLock {
            if cancelGeneration != startGen || stopMachine.isGrantBlocked(grantId) {
                throw DesktopAXError(status: 409, code: "emergency_stopped", message: "Desktop action aborted before mouse hold.")
            }
            if physicalYieldFlagged {
                throw DesktopPhysicalYieldInterrupt(cooldownMs: Int(DesktopPhysicalYieldGuard.defaultCooldownSec * 1000.0))
            }
            guard let down = CGEvent(mouseEventSource: source, mouseType: downType, mouseCursorPosition: point, mouseButton: button) else {
                throw DesktopAXError(status: 502, code: "mouse_event_failed", message: "Failed to construct mouse hold event.")
            }
            down.setIntegerValueField(.eventSourceUserData, value: magicTag)
            ownedSyntheticHeldMouseButtons[button] = point
            down.post(tap: .cghidEventTap)
        }
    }

    private func pressOwnedModifiers(
        _ specs: [ModifierSpec],
        source: CGEventSource,
        magicTag: Int64,
        startGen: UInt64,
        grantId: String
    ) throws {
        guard !specs.isEmpty else { return }
        for spec in specs {
            try postHeldKeyDownLocked(
                keyCode: spec.keyCode,
                flags: spec.flag,
                source: source,
                magicTag: magicTag,
                startGen: startGen,
                grantId: grantId
            )
        }
    }

    private func releaseOwnedModifiers(_ specs: [ModifierSpec], source: CGEventSource, magicTag: Int64) {
        guard !specs.isEmpty else { return }
        lock.withLock {
            for spec in specs.reversed() {
                if ownedSyntheticModifierKeyCodes.remove(spec.keyCode) != nil,
                   let ev = CGEvent(keyboardEventSource: source, virtualKey: spec.keyCode, keyDown: false) {
                    ev.flags = []
                    ev.setIntegerValueField(.eventSourceUserData, value: magicTag)
                    ev.post(tap: .cghidEventTap)
                }
            }
        }
    }

    private static func parseMouseButton(_ raw: String) throws -> (CGMouseButton, CGEventType, CGEventType) {
        switch raw {
        case "left":
            return (.left, .leftMouseDown, .leftMouseUp)
        case "right":
            return (.right, .rightMouseDown, .rightMouseUp)
        case "middle", "center":
            return (.center, .otherMouseDown, .otherMouseUp)
        default:
            throw DesktopAXError(status: 400, code: "invalid_button", message: "Unsupported mouse button \"\(raw)\" (expected left, right, or middle).")
        }
    }

    private static func parseModifiers(_ raw: Any?) throws -> [ModifierSpec] {
        guard let raw else { return [] }
        guard let list = raw as? [String] else {
            throw DesktopAXError(status: 400, code: "invalid_modifiers", message: "modifiers must be an array of strings.")
        }
        var out: [ModifierSpec] = []
        var seen: Set<CGKeyCode> = []
        for item in list {
            let norm = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let spec: ModifierSpec
            switch norm {
            case "cmd", "command", "meta", "super":
                spec = ModifierSpec(keyCode: CGKeyCode(kVK_Command), flag: .maskCommand)
            case "shift":
                spec = ModifierSpec(keyCode: CGKeyCode(kVK_Shift), flag: .maskShift)
            case "opt", "option", "alt":
                spec = ModifierSpec(keyCode: CGKeyCode(kVK_Option), flag: .maskAlternate)
            case "ctrl", "control":
                spec = ModifierSpec(keyCode: CGKeyCode(kVK_Control), flag: .maskControl)
            default:
                throw DesktopAXError(status: 400, code: "invalid_modifiers", message: "Unsupported modifier \"\(item)\".")
            }
            if seen.insert(spec.keyCode).inserted {
                out.append(spec)
            }
        }
        return out
    }

    private static func isModifierKeyCode(_ keyCode: CGKeyCode) -> Bool {
        keyCode == CGKeyCode(kVK_Command)
            || keyCode == CGKeyCode(kVK_RightCommand)
            || keyCode == CGKeyCode(kVK_Shift)
            || keyCode == CGKeyCode(kVK_RightShift)
            || keyCode == CGKeyCode(kVK_Option)
            || keyCode == CGKeyCode(kVK_RightOption)
            || keyCode == CGKeyCode(kVK_Control)
            || keyCode == CGKeyCode(kVK_RightControl)
    }

    private static func resolveVirtualKeyCode(_ raw: String) -> CGKeyCode? {
        let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "return", "enter": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "space", " ": return CGKeyCode(kVK_Space)
        case "escape", "esc": return CGKeyCode(kVK_Escape)
        case "backspace", "delete": return CGKeyCode(kVK_Delete)
        case "forwarddelete", "del": return CGKeyCode(kVK_ForwardDelete)
        case "up", "arrowup": return CGKeyCode(kVK_UpArrow)
        case "down", "arrowdown": return CGKeyCode(kVK_DownArrow)
        case "left", "arrowleft": return CGKeyCode(kVK_LeftArrow)
        case "right", "arrowright": return CGKeyCode(kVK_RightArrow)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup": return CGKeyCode(kVK_PageUp)
        case "pagedown": return CGKeyCode(kVK_PageDown)
        case "cmd", "command", "meta": return CGKeyCode(kVK_Command)
        case "shift": return CGKeyCode(kVK_Shift)
        case "opt", "option", "alt": return CGKeyCode(kVK_Option)
        case "ctrl", "control": return CGKeyCode(kVK_Control)
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        case "f6": return CGKeyCode(kVK_F6)
        case "f7": return CGKeyCode(kVK_F7)
        case "f8": return CGKeyCode(kVK_F8)
        case "f9": return CGKeyCode(kVK_F9)
        case "f10": return CGKeyCode(kVK_F10)
        case "f11": return CGKeyCode(kVK_F11)
        case "f12": return CGKeyCode(kVK_F12)
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        case "-": return CGKeyCode(kVK_ANSI_Minus)
        case "=": return CGKeyCode(kVK_ANSI_Equal)
        case "[": return CGKeyCode(kVK_ANSI_LeftBracket)
        case "]": return CGKeyCode(kVK_ANSI_RightBracket)
        case "\\": return CGKeyCode(kVK_ANSI_Backslash)
        case ";": return CGKeyCode(kVK_ANSI_Semicolon)
        case "'": return CGKeyCode(kVK_ANSI_Quote)
        case ",": return CGKeyCode(kVK_ANSI_Comma)
        case ".": return CGKeyCode(kVK_ANSI_Period)
        case "/": return CGKeyCode(kVK_ANSI_Slash)
        case "`": return CGKeyCode(kVK_ANSI_Grave)
        default: return nil
        }
    }

    private func sleepInterruptibly(
        ms: Double,
        startGen: UInt64,
        grantId: String,
        deadlineUptime: TimeInterval,
        connectionValid: () -> Bool
    ) async throws {
        var remainingMs = ms
        while remainingMs > 0 {
            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
            let sliceMs = min(50.0, remainingMs)
            try? await Task.sleep(nanoseconds: UInt64(sliceMs * 1_000_000))
            remainingMs -= sliceMs
        }
        try assertNotCancelledOrExpired(
            startGen: startGen,
            grantId: grantId,
            deadlineUptime: deadlineUptime,
            connectionValid: connectionValid
        )
    }

    // MARK: - Wire Serialization Helpers

    static func encodeFence(_ fence: DesktopFrameFence) -> [String: Any] {
        var dict: [String: Any] = [
            "frameId": fence.frameId,
            "displayTimeMs": fence.displayTimeMs,
            "deviceId": fence.deviceId,
            "pid": Int(fence.pid),
            "axRevision": fence.axRevision,
            "scaleFactor": fence.scaleFactor
        ]
        if let wid = fence.windowId {
            dict["windowId"] = Int(wid)
        }
        return dict
    }

    static func encodeElement(_ el: DesktopElementInfo) -> [String: Any] {
        var dict: [String: Any] = [
            "n": el.n,
            "role": el.role,
            "name": el.name,
            "x": el.x,
            "y": el.y,
            "w": el.w,
            "h": el.h
        ]
        if let enabled = el.enabled {
            dict["enabled"] = enabled
        }
        if let focused = el.focused {
            dict["focused"] = focused
        }
        return dict
    }
}
