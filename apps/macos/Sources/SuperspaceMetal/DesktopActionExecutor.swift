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
/// `wait_for_change`, `assert_text`, `wait`) with strict serialization, `(grantId, frameId)` binding,
/// stale-target checks, `.osPlane`-safe self-immunity, centralized `IsSecureEventInputEnabled()` checks,
/// emergency-stop suspension latching, and mandatory `Type-Then-Verify` readback.
final class DesktopActionExecutor: @unchecked Sendable {
    private let inspector: DesktopAXInspector
    private let observer: DesktopObserver
    private let selfImmunityProvider: () -> DesktopSelfImmunitySnapshot
    private let serialLock = DesktopActionSerialLock()
    private let lock = NSLock()

    private var cancelGeneration: UInt64 = 0
    private var emergencySuspended: Bool = false
    private var hostStopFailedLatch: Bool = false
    private var seenGrantIds: Set<String> = []
    private var revokedGrantIds: Set<String> = []
    /// Tracks ONLY synthetic modifier keycodes actually pressed by this executor (never physical user keys).
    private var ownedSyntheticModifierKeyCodes: Set<CGKeyCode> = []

    init(
        inspector: DesktopAXInspector,
        observer: DesktopObserver,
        selfImmunityProvider: @escaping () -> DesktopSelfImmunitySnapshot
    ) {
        self.inspector = inspector
        self.observer = observer
        self.selfImmunityProvider = selfImmunityProvider
    }

    /// Cancels any in-flight actions (e.g. on socket disconnect or host switch) without latching emergency stop.
    func cancelInFlightActions() {
        lock.withLock {
            cancelGeneration &+= 1
        }
        releaseOwnedSyntheticModifiers()
    }

    /// Immediately aborts in-flight actions, marks all known grants locally revoked, suspends execution,
    /// and releases strictly synthetic modifiers owned by this executor.
    func suspendForEmergencyStop() {
        lock.withLock {
            cancelGeneration &+= 1
            emergencySuspended = true
            revokedGrantIds.formUnion(seenGrantIds)
        }
        releaseOwnedSyntheticModifiers()
    }

    /// Records the outcome of `POST /api/desktop/stop`. If the host stop failed, keeps local execution
    /// permanently latched suspended until an explicit resume or fresh successful host stop!
    func recordHostEmergencyStopResult(ok: Bool) {
        lock.withLock {
            if !ok {
                emergencySuspended = true
                hostStopFailedLatch = true
            }
        }
    }

    /// Explicitly clears the local suspension latch (e.g. after a fresh human grant or host reconnect).
    func clearEmergencySuspensionLatch() {
        lock.withLock {
            emergencySuspended = false
            hostStopFailedLatch = false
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
            if hostStopFailedLatch {
                throw DesktopAXError(
                    status: 409,
                    code: "emergency_stopped",
                    message: "Desktop control remains suspended locally because host stop confirmation failed."
                )
            }
            if revokedGrantIds.contains(grantId) {
                throw DesktopAXError(
                    status: 409,
                    code: "emergency_stopped",
                    message: "Grant \(grantId) was revoked by human emergency stop."
                )
            }
            if emergencySuspended {
                // Only resume automatically for a genuinely brand-new grant issued after a confirmed host stop.
                if seenGrantIds.contains(grantId) {
                    throw DesktopAXError(
                        status: 409,
                        code: "emergency_stopped",
                        message: "Desktop control is paused after human emergency stop."
                    )
                }
                emergencySuspended = false
            }
            seenGrantIds.insert(grantId)
            return cancelGeneration
        }
    }

    private func assertNotCancelled(startGen: UInt64, grantId: String) throws {
        if Task.isCancelled {
            throw DesktopAXError(
                status: 409,
                code: "emergency_stopped",
                message: "Desktop action cancelled."
            )
        }
        let blocked: Bool = lock.withLock {
            cancelGeneration != startGen || hostStopFailedLatch || revokedGrantIds.contains(grantId) || emergencySuspended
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
        deviceId: String
    ) async throws -> [String: Any] {
        await serialLock.acquire()
        defer {
            Task { await serialLock.release() }
        }
        return try await executeSerialized(params: params, deviceId: deviceId)
    }

    private func executeSerialized(
        params: [String: Any],
        deviceId: String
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

        _ = try DesktopAXInspector.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)

        guard let actions = params["actions"] as? [[String: Any]], !actions.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_actions", message: "No actions supplied.")
        }

        var executedCount = 0
        var summaries: [String] = []
        var changedResult: Bool? = nil
        var assertionPassedResult: Bool? = nil

        for action in actions {
            try assertNotCancelled(startGen: startGen, grantId: grantId)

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
                    startGen: startGen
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
                    startGen: startGen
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
                    startGen: startGen
                )
                executedCount += 1
                summaries.append(summary)

            case "scroll":
                let dx = Self.doubleValue(action["dx"]) ?? 0
                let dy = Self.doubleValue(action["dy"]) ?? 0
                let x = Self.doubleValue(action["x"])
                let y = Self.doubleValue(action["y"])
                try performScroll(
                    grantId: grantId,
                    dx: dx,
                    dy: dy,
                    localX: x,
                    localY: y,
                    pid: pid,
                    windowId: windowId,
                    startGen: startGen
                )
                executedCount += 1
                summaries.append(summary)

            case "wait_for_change":
                let rawTimeout = Self.doubleValue(action["timeoutMs"]) ?? 2_000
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
                    startGen: startGen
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
                    startGen: startGen
                )
                assertionPassedResult = passed
                executedCount += 1
                summaries.append(summary)

            case "wait":
                let rawMs = Self.doubleValue(action["ms"]) ?? 250
                let clampedMs = max(0, min(10_000, rawMs))
                try await sleepInterruptibly(ms: clampedMs, startGen: startGen, grantId: grantId)
                executedCount += 1
                summaries.append(summary)

            case "callout":
                // Phase 1 does not yet render DesktopCalloutLayer; never fake executedCount > 0.
                throw DesktopAXError(
                    status: 501,
                    code: "callout_unsupported",
                    message: "Visual callout overlay is not implemented in Phase 1 (executedCount: 0)."
                )

            default:
                throw DesktopAXError(status: 400, code: "unsupported_action", message: "Unsupported desktop action type: \(type)")
            }

            try assertNotCancelled(startGen: startGen, grantId: grantId)
        }

        // Capture fresh post-action AX frame fence + elements + optional overview image.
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

        let capturedImage = try? await observer.captureImage(
            pid: pid,
            windowId: windowId,
            bundleId: bundleId,
            appName: appName,
            cropRectPt: nil
        )
        do {
            try assertNotCancelled(startGen: startGen, grantId: grantId)
        } catch {
            DesktopObserver.unlinkTempImageIfPresent(capturedImage?.imagePath)
            throw error
        }

        let scale = capturedImage?.scaleFactor ?? 2.0

        if let postAX = try? inspector.observe(
            grantId: grantId,
            pid: pid,
            windowId: capturedImage?.windowId ?? windowId,
            deviceId: deviceId,
            bundleId: bundleId,
            appName: appName,
            scaleFactor: scale
        ) {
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
        startGen: UInt64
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
        // Revalidate cancellation and secure input IMMEDIATELY before dispatching AXPress!
        try assertNotCancelled(startGen: startGen, grantId: grantId)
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
        startGen: UInt64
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

        // Revalidate BOTH cancellation and Secure Event Input right before focus AND right before value write!
        try assertNotCancelled(startGen: startGen, grantId: grantId)
        try DesktopAXInspector.assertNotSecureInput()
        _ = AXUIElementSetAttributeValue(axEl, kAXFocusedAttribute as CFString, kCFBooleanTrue)

        try assertNotCancelled(startGen: startGen, grantId: grantId)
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
            try assertNotCancelled(startGen: startGen, grantId: grantId)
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
        startGen: UInt64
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
        try assertNotCancelled(startGen: startGen, grantId: grantId)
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
        startGen: UInt64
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

        try assertNotCancelled(startGen: startGen, grantId: grantId)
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
        startGen: UInt64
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
            try assertNotCancelled(startGen: startGen, grantId: grantId)
            try await sleepInterruptibly(ms: 120, startGen: startGen, grantId: grantId)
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
        return false
    }

    private func performAssertText(
        grantId: String,
        ref: Int?,
        contains: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        startGen: UInt64
    ) throws -> Bool {
        try assertNotCancelled(startGen: startGen, grantId: grantId)
        try DesktopAXInspector.assertNotSecureInput()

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
                return true
            }
            if let val = try inspector.readNonSecureTextValue(of: entry.element), val.contains(contains) {
                return true
            }
            return false
        } else {
            let texts = try inspector.collectVisibleText(pid: pid, windowId: windowId)
            return texts.contains(where: { $0.contains(contains) })
        }
    }

    private func sleepInterruptibly(ms: Double, startGen: UInt64, grantId: String) async throws {
        var remainingMs = ms
        while remainingMs > 0 {
            try assertNotCancelled(startGen: startGen, grantId: grantId)
            let sliceMs = min(50.0, remainingMs)
            try? await Task.sleep(nanoseconds: UInt64(sliceMs * 1_000_000))
            remainingMs -= sliceMs
        }
        try assertNotCancelled(startGen: startGen, grantId: grantId)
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

    private static func doubleValue(_ raw: Any?) -> Double? {
        if raw is Bool { return nil }
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let d = raw as? Double, d.isFinite { return d }
        if let i = raw as? Int { return Double(i) }
        return nil
    }
}
