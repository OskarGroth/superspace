import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import SuperspaceCore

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
/// `wait_for_change`, `assert_text`, `wait`, `callout`, `request_focus_escalation`, `scripting`)
/// with strict FIFO serialization, `(grantId, frameId)` binding, queued RPC deadline enforcement,
/// connection-generation checks, airtight `DesktopEmergencyStopMachine`, `.osPlane`-safe self-immunity,
/// centralized `IsSecureEventInputEnabled()` propagation, and mandatory `Type-Then-Verify` readback.
final class DesktopActionExecutor: @unchecked Sendable {
    static let defaultActDeadlineSeconds: TimeInterval = 14.0
    static let focusEscalationPollLimitSeconds: TimeInterval = 0.25

    private let inspector: DesktopAXInspector
    private let observer: DesktopObserver
    private let selfImmunityProvider: () -> DesktopSelfImmunitySnapshot
    let calloutOverlay: DesktopCalloutOverlayWindow
    let scriptingBridge: DesktopScriptingBridge
    private let serialLock = DesktopActionSerialLock()
    private let lock = NSLock()

    private var cancelGeneration: UInt64 = 0
    private var stopMachine = DesktopEmergencyStopMachine()
    /// Tracks ONLY synthetic modifier keycodes actually pressed by this executor (never physical user keys).
    private var ownedSyntheticModifierKeyCodes: Set<CGKeyCode> = []
    /// Session-rotated private `CGEventSourceSetUserData` magic tag for synthetic focus-escalation events.
    private var syntheticEventMagicTag: Int64 = DesktopActionExecutor.generateSyntheticEventTag()

    init(
        inspector: DesktopAXInspector,
        observer: DesktopObserver,
        selfImmunityProvider: @escaping () -> DesktopSelfImmunitySnapshot,
        calloutOverlay: DesktopCalloutOverlayWindow = DesktopCalloutOverlayWindow(),
        scriptingBridge: DesktopScriptingBridge = DesktopScriptingBridge()
    ) {
        self.inspector = inspector
        self.observer = observer
        self.selfImmunityProvider = selfImmunityProvider
        self.calloutOverlay = calloutOverlay
        self.scriptingBridge = scriptingBridge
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
        releaseOwnedSyntheticModifiers()
    }

    /// Immediately transitions to `.pendingHostConfirm`, aborts in-flight actions, permanently blocks all
    /// seen grants, dismisses all visual callouts, releases strictly owned synthetic modifiers, and
    /// returns the monotonic `(stopGen, hostOrigin)` token.
    @discardableResult
    func suspendForEmergencyStop(hostOrigin: String) -> DesktopEmergencyStopToken {
        let token = lock.withLock { () -> DesktopEmergencyStopToken in
            cancelGeneration &+= 1
            syntheticEventMagicTag = Self.generateSyntheticEventTag()
            return stopMachine.triggerEmergencyStop(forHostOrigin: hostOrigin)
        }
        calloutOverlay.dismissAll(animated: false)
        releaseOwnedSyntheticModifiers()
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
        lock.withLock {
            cancelGeneration &+= 1
            syntheticEventMagicTag = Self.generateSyntheticEventTag()
            _ = stopMachine.resetIfHostSwitched(from: previousURL, to: newURL)
        }
        calloutOverlay.dismissAll(animated: false)
        releaseOwnedSyntheticModifiers()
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

    /// Releases ONLY synthetic modifier keycodes that this executor itself recorded as pressed.
    /// Never inspects or synthesizes key-up events for physical user modifiers!
    func releaseOwnedSyntheticModifiers() {
        let keysToRelease: [CGKeyCode] = lock.withLock {
            let keys = Array(ownedSyntheticModifierKeyCodes)
            ownedSyntheticModifierKeyCodes.removeAll()
            return keys
        }
        for keyCode in keysToRelease {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
        }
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

        let explicitPid = DesktopIntegerParsing.parsePID(params["pid"])
        let windowId = DesktopIntegerParsing.parseWindowID(params["windowId"])
        if params["pid"] != nil && explicitPid == nil {
            throw DesktopAXError(status: 400, code: "invalid_pid", message: "Action received out-of-range or invalid PID.")
        }
        if params["windowId"] != nil && windowId == nil {
            throw DesktopAXError(status: 400, code: "invalid_window_id", message: "Action received out-of-range or invalid windowId.")
        }

        let pid = try DesktopAXInspector.resolveTargetPID(explicitPid: explicitPid, windowId: windowId)
        let bundleId = params["bundleId"] as? String
        let appName = params["appName"] as? String
        let frameId = params["frameId"] as? String
        let includePostObserve = DesktopIntegerParsing.parseJSONBoolean(params["includePostObserve"]) ?? true

        _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)

        guard let actions = params["actions"] as? [[String: Any]], !actions.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_actions", message: "No actions supplied.")
        }

        var executedCount = 0
        var summaries: [String] = []
        var changedResult: Bool? = nil
        var assertionPassedResult: Bool? = nil
        var scriptingOutputResult: Any? = nil

        for action in actions {
            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )

            guard let type = action["type"] as? String else {
                throw DesktopAXError(status: 400, code: "invalid_action", message: "Action is missing 'type'.")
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

            default:
                throw DesktopAXError(status: 400, code: "unsupported_action", message: "Unsupported desktop action type: \(type)")
            }

            try assertNotCancelledOrExpired(
                startGen: startGen,
                grantId: grantId,
                deadlineUptime: deadlineUptime,
                connectionValid: connectionValid
            )
        }

        var result: [String: Any] = [
            "executedCount": executedCount,
            "summaries": summaries
        ]
        if let changedResult {
            result["changed"] = changedResult
        }
        if let assertionPassedResult {
            result["assertionPassed"] = assertionPassedResult
        }
        if let scriptingOutputResult {
            result["scriptingOutput"] = scriptingOutputResult
        }

        // For intermediate steps in a Host multi-step batch (`includePostObserve == false`), skip
        // post-action screenshot & AX re-observe so the batch's authoritative `(grantId, frameId)` stays alive!
        guard includePostObserve else {
            try DesktopAXInspector.assertNotSecureInput()
            return result
        }

        // Capture fresh post-action overview image + AX frame fence; NEVER swallow secure_input_active!
        var capturedImage: DesktopCapturedImageFile? = nil
        do {
            capturedImage = try await observer.captureImage(
                pid: pid,
                windowId: windowId,
                bundleId: bundleId,
                appName: appName,
                cropRectPt: nil
            )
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

        guard let winBounds = inspector.resolveWindowBounds(pid: pid, windowId: windowId),
              winBounds.width > 1, winBounds.height > 1 else {
            throw DesktopAXError(
                status: 404,
                code: "window_not_found",
                message: "Cannot resolve target window bounds for callout."
            )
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
