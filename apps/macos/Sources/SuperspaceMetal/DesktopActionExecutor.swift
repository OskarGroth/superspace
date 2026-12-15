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

/// Executes Host-authorized Embodied Desktop actions (`el_press`, `el_type`, `el_focus`, `scroll`,
/// `wait_for_change`, `assert_text`, `wait`, `callout`) with strict stale-target checks,
/// `.osPlane`-safe self-immunity, and mandatory `Type-Then-Verify` readback.
final class DesktopActionExecutor: @unchecked Sendable {
    private let inspector: DesktopAXInspector
    private let observer: DesktopObserver
    private let selfImmunityProvider: () -> DesktopSelfImmunitySnapshot
    private let lock = NSLock()
    private var cancelGeneration: UInt64 = 0

    init(
        inspector: DesktopAXInspector,
        observer: DesktopObserver,
        selfImmunityProvider: @escaping () -> DesktopSelfImmunitySnapshot
    ) {
        self.inspector = inspector
        self.observer = observer
        self.selfImmunityProvider = selfImmunityProvider
    }

    /// Cancels any currently running action loop immediately (invoked by Double-Esc or Stop/Revoke UI).
    func cancelInFlightActions() {
        lock.withLock {
            cancelGeneration &+= 1
        }
    }

    private func currentGeneration() -> UInt64 {
        lock.withLock { cancelGeneration }
    }

    private func assertNotCancelled(startGen: UInt64) throws {
        if currentGeneration() != startGen {
            throw DesktopAXError(
                status: 409,
                code: "emergency_stopped",
                message: "Desktop action aborted by human emergency stop."
            )
        }
    }

    /// Executes an `act` RPC payload and returns the exact wire dictionary expected by `server/desktopBridge.ts`.
    func execute(
        params: [String: Any],
        deviceId: String
    ) async throws -> [String: Any] {
        let startGen = currentGeneration()

        guard let rawPid = params["pid"] as? Int, rawPid > 0 else {
            throw DesktopAXError(status: 400, code: "invalid_pid", message: "Action requires a valid target PID.")
        }
        let pid = Int32(rawPid)
        let windowId: UInt32? = (params["windowId"] as? Int).flatMap { $0 > 0 ? UInt32($0) : nil }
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
        var activeFrameId = frameId

        for action in actions {
            try assertNotCancelled(startGen: startGen)

            guard let type = action["type"] as? String else {
                throw DesktopAXError(status: 400, code: "invalid_action", message: "Action is missing 'type'.")
            }
            let summary = (action["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? type

            switch type {
            case "el_press":
                guard let ref = action["ref"] as? Int, ref >= 1 else {
                    throw DesktopAXError(status: 400, code: "invalid_ref", message: "el_press requires integer ref >= 1.")
                }
                try performPress(ref: ref, frameId: activeFrameId, pid: pid, windowId: windowId)
                executedCount += 1
                summaries.append(summary)

            case "el_type":
                guard let ref = action["ref"] as? Int, ref >= 1 else {
                    throw DesktopAXError(status: 400, code: "invalid_ref", message: "el_type requires integer ref >= 1.")
                }
                guard let text = action["text"] as? String else {
                    throw DesktopAXError(status: 400, code: "invalid_text", message: "el_type requires string text.")
                }
                try performTypeWithVerify(ref: ref, text: text, frameId: activeFrameId, pid: pid, windowId: windowId)
                executedCount += 1
                summaries.append(summary)

            case "el_focus":
                guard let ref = action["ref"] as? Int, ref >= 1 else {
                    throw DesktopAXError(status: 400, code: "invalid_ref", message: "el_focus requires integer ref >= 1.")
                }
                try performFocus(ref: ref, frameId: activeFrameId, pid: pid, windowId: windowId)
                executedCount += 1
                summaries.append(summary)

            case "scroll":
                let dx = Self.doubleValue(action["dx"]) ?? 0
                let dy = Self.doubleValue(action["dy"]) ?? 0
                let x = Self.doubleValue(action["x"])
                let y = Self.doubleValue(action["y"])
                try performScroll(dx: dx, dy: dy, x: x, y: y, pid: pid, windowId: windowId)
                executedCount += 1
                summaries.append(summary)

            case "wait_for_change":
                let rawTimeout = Self.doubleValue(action["timeoutMs"]) ?? 2_000
                let timeoutMs = max(100, min(10_000, rawTimeout))
                let didChange = try await performWaitForChange(
                    timeoutMs: timeoutMs,
                    frameId: activeFrameId,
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
                let ref = action["ref"] as? Int
                let passed = try performAssertText(
                    ref: ref,
                    contains: contains,
                    frameId: activeFrameId,
                    pid: pid,
                    windowId: windowId
                )
                assertionPassedResult = passed
                executedCount += 1
                summaries.append(summary)

            case "wait":
                let rawMs = Self.doubleValue(action["ms"]) ?? 250
                let clampedMs = max(0, min(10_000, rawMs))
                try await sleepInterruptibly(ms: clampedMs, startGen: startGen)
                executedCount += 1
                summaries.append(summary)

            case "callout":
                // Guide-posture non-mutating visual callout.
                executedCount += 1
                summaries.append(summary)

            default:
                throw DesktopAXError(status: 400, code: "unsupported_action", message: "Unsupported desktop action type: \(type)")
            }

            try assertNotCancelled(startGen: startGen)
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
        let scale = capturedImage?.scaleFactor ?? 2.0

        if let postAX = try? inspector.observe(
            pid: pid,
            windowId: capturedImage?.windowId ?? windowId,
            deviceId: deviceId,
            bundleId: bundleId,
            appName: appName,
            scaleFactor: scale
        ) {
            activeFrameId = postAX.fence.frameId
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
        _ = activeFrameId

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
        ref: Int,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?
    ) throws -> (element: AXUIElement, snapshot: DesktopElementSnapshot) {
        let (entry, _) = try inspector.lookupElement(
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

    private func performPress(ref: Int, frameId: String?, pid: Int32, windowId: UInt32?) throws {
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            throw DesktopAXError(status: 403, code: "accessibility_denied", message: "Accessibility permission required.")
        }
        let (axEl, _) = try resolveAndVerifyElement(ref: ref, frameId: frameId, pid: pid, windowId: windowId)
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
        ref: Int,
        text: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?
    ) throws {
        if DesktopAXInspector.isSecureEventInputActive() {
            throw DesktopAXError(
                status: 403,
                code: "secure_input_active",
                message: "Refusing to type while macOS Secure Event Input is active."
            )
        }
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            throw DesktopAXError(status: 403, code: "accessibility_denied", message: "Accessibility permission required.")
        }

        let (axEl, snap) = try resolveAndVerifyElement(ref: ref, frameId: frameId, pid: pid, windowId: windowId)
        if DesktopTargetDenylist.isSecureRole(snap.role) {
            throw DesktopAXError(
                status: 403,
                code: "secure_field_denied",
                message: "Refusing to type into secure password field."
            )
        }

        _ = AXUIElementSetAttributeValue(axEl, kAXFocusedAttribute as CFString, kCFBooleanTrue)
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

    private func performFocus(ref: Int, frameId: String?, pid: Int32, windowId: UInt32?) throws {
        guard DesktopAXInspector.isAccessibilityTrusted() else {
            throw DesktopAXError(status: 403, code: "accessibility_denied", message: "Accessibility permission required.")
        }
        let (axEl, _) = try resolveAndVerifyElement(ref: ref, frameId: frameId, pid: pid, windowId: windowId)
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
        dx: Double,
        dy: Double,
        x: Double?,
        y: Double?,
        pid: Int32,
        windowId: UInt32?
    ) throws {
        guard let winBounds = inspector.resolveWindowBounds(pid: pid, windowId: windowId),
              winBounds.width > 1, winBounds.height > 1 else {
            throw DesktopAXError(
                status: 404,
                code: "window_not_found",
                message: "Cannot resolve target window bounds for scroll."
            )
        }

        let targetPt: CGPoint
        if let x, let y {
            targetPt = CGPoint(x: x, y: y)
        } else {
            targetPt = CGPoint(x: winBounds.midX, y: winBounds.midY)
        }

        guard winBounds.contains(targetPt) else {
            throw DesktopAXError(
                status: 400,
                code: "out_of_window_bounds",
                message: "Scroll coordinates lie outside the granted target window bounds."
            )
        }
        try assertPointNotBlockedBySelfImmunity(pointPt: targetPt, targetPid: pid)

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
        ev.location = targetPt
        ev.postToPid(pid)
    }

    private func performWaitForChange(
        timeoutMs: Double,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?,
        deviceId: String,
        bundleId: String?,
        appName: String?,
        startGen: UInt64
    ) async throws -> Bool {
        let baseline: [DesktopElementInfo]
        if let cached = inspector.cachedElements(frameId: frameId, pid: pid, windowId: windowId) {
            baseline = cached
        } else {
            baseline = (try inspector.observe(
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
            try assertNotCancelled(startGen: startGen)
            try await sleepInterruptibly(ms: 120, startGen: startGen)
            let current = try inspector.observe(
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
        ref: Int?,
        contains: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?
    ) throws -> Bool {
        if let ref {
            let (entry, _) = try inspector.lookupElement(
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

    private func sleepInterruptibly(ms: Double, startGen: UInt64) async throws {
        var remainingMs = ms
        while remainingMs > 0 {
            try assertNotCancelled(startGen: startGen)
            let sliceMs = min(50.0, remainingMs)
            try? await Task.sleep(nanoseconds: UInt64(sliceMs * 1_000_000))
            remainingMs -= sliceMs
        }
        try assertNotCancelled(startGen: startGen)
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
        if let d = raw as? Double { return d }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber { return n.doubleValue }
        return nil
    }
}
