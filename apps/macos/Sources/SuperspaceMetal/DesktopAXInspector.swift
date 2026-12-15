import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Darwin
import SuperspaceCore

/// Structured error mapped directly to `server/desktopBridge.ts` RPC error envelopes (`status`, `code`, `error`).
struct DesktopAXError: Error, Sendable {
    let status: Int
    let code: String
    let message: String

    init(status: Int, code: String, message: String) {
        self.status = status
        self.code = code
        self.message = message
    }
}

/// Observation result produced by `DesktopAXInspector` and cached for follow-up `#ref` actions.
struct DesktopAXObservedFrame {
    let fence: DesktopFrameFence
    let elements: [DesktopElementInfo]
    let windowFramePt: CGRect?
}

/// External-app macOS Accessibility (`AXUIElement`) tree walker scoped strictly to `(pid, optional windowId)`.
///
/// Security & safety invariants:
/// - Refuses `Superspace` own PID and every target on `DesktopTargetDenylist` (fail-closed).
/// - Refuses observation whenever `IsSecureEventInputEnabled()` is active.
/// - Completely redacts `AXSecureTextField` and password subroles — NEVER reads `kAXValueAttribute` on them.
/// - Excludes live typed text from editable field `name` so typing into a field never invalidates its snapshot.
final class DesktopAXInspector: @unchecked Sendable {
    struct CachedElementEntry {
        let element: AXUIElement
        let snapshot: DesktopElementSnapshot
    }

    private struct CachedFrame {
        let frameId: String
        let pid: Int32
        let windowId: UInt32?
        let windowFramePt: CGRect?
        let elements: [DesktopElementInfo]
        let byNumber: [Int: CachedElementEntry]
        let capturedAt: Date
    }

    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    private static let axUIElementGetWindow: AXUIElementGetWindowFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else {
            return nil
        }
        return unsafeBitCast(sym, to: AXUIElementGetWindowFn.self)
    }()

    private static let editableValueExcludedRoles: Set<String> = [
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
        "AXSecureTextField"
    ]

    private static let staticTextRoles: Set<String> = [
        "AXStaticText",
        "AXHeading"
    ]

    private let lock = NSLock()
    private var axRevisionCounter: Int = 0
    private var frameRingOrder: [String] = []
    private var framesById: [String: CachedFrame] = [:]
    private let maxCachedFrames: Int = 12
    private let maxWalkDepth: Int = 14
    private let maxVisitedNodes: Int = 1200
    private let maxCollectedCandidates: Int = 400

    /// Returns `true` when macOS Secure Event Input (e.g. password prompt / terminal secure mode) is active.
    static func isSecureEventInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    /// Returns `true` when Accessibility permission is granted to this process.
    static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Validates that `(pid, bundleId, appName)` is neither Superspace itself nor on the permanent denylist.
    static func validateTargetAllowed(pid: Int32, bundleId: String?, appName: String?) throws -> (bundleId: String?, appName: String?) {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        guard pid > 0, pid != ownPid else {
            throw DesktopAXError(
                status: 403,
                code: "target_denied",
                message: "Refusing to inspect own process or invalid PID."
            )
        }
        let running = NSRunningApplication(processIdentifier: pid)
        let resolvedBundle = running?.bundleIdentifier ?? bundleId
        let resolvedName = running?.localizedName ?? appName

        if let reason = DesktopTargetDenylist.denialReason(bundleId: resolvedBundle, appName: resolvedName) {
            throw DesktopAXError(status: 403, code: "target_denied", message: reason)
        }
        if let reason = DesktopTargetDenylist.denialReason(bundleId: bundleId, appName: appName) {
            throw DesktopAXError(status: 403, code: "target_denied", message: reason)
        }
        return (resolvedBundle, resolvedName)
    }

    /// Walks the visible Accessibility tree for `(pid, optional windowId)`, builds a deterministic
    /// `#1..#150` `DesktopElementTable`, and retains the live `(AXUIElement, DesktopElementSnapshot)` map.
    func observe(
        pid: Int32,
        windowId: UInt32?,
        deviceId: String,
        bundleId: String?,
        appName: String?,
        scaleFactor: Double,
        maxElements: Int = DesktopElementOrdering.defaultLimit
    ) throws -> DesktopAXObservedFrame {
        _ = try Self.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)

        if Self.isSecureEventInputActive() {
            throw DesktopAXError(
                status: 403,
                code: "secure_input_active",
                message: "Refusing desktop observation while macOS Secure Event Input is active."
            )
        }
        guard Self.isAccessibilityTrusted() else {
            throw DesktopAXError(
                status: 403,
                code: "accessibility_denied",
                message: "Accessibility permission is required to inspect macOS app controls."
            )
        }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.5)

        // Enable manual accessibility for Electron / Chromium / WebKit apps when supported.
        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        let (rootEl, resolvedWindowId, windowFramePt) = resolveRootElement(appEl: appEl, pid: pid, requestedWindowId: windowId)

        var collected: [(AXUIElement, DesktopElementSnapshot)] = []
        collected.reserveCapacity(160)
        var visitedCount = 0

        var queue: [(element: AXUIElement, depth: Int)] = [(rootEl, 0)]
        var head = 0

        while head < queue.count && visitedCount < maxVisitedNodes && collected.count < maxCollectedCandidates {
            let current = queue[head]
            head += 1
            visitedCount += 1

            var elPid: pid_t = 0
            if AXUIElementGetPid(current.element, &elPid) == .success, elPid != pid {
                continue
            }

            let role = Self.copyStringAttribute(current.element, kAXRoleAttribute) ?? ""
            let subrole = Self.copyStringAttribute(current.element, kAXSubroleAttribute)

            // Completely redact secure text fields & password subroles — NEVER inspect their value or children!
            if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
                continue
            }

            if Self.copyBoolAttribute(current.element, "AXHidden") == true {
                continue
            }

            if current.depth > 0, !role.isEmpty {
                if let snap = Self.buildSnapshot(
                    element: current.element,
                    pid: pid,
                    role: role,
                    subrole: subrole
                ) {
                    let isActionable = DesktopElementOrdering.isActionableRole(role)
                    let hasLabel = !snap.name.isEmpty
                    if isActionable || (Self.staticTextRoles.contains(role) && hasLabel) || (role == "AXImage" && hasLabel) {
                        collected.append((current.element, snap))
                    }
                }
            }

            guard current.depth < maxWalkDepth else { continue }
            if let children = Self.copyChildren(current.element), !children.isEmpty {
                let remainingBudget = maxVisitedNodes - queue.count
                guard remainingBudget > 0 else { continue }
                for child in children.prefix(min(children.count, remainingBudget)) {
                    queue.append((child, current.depth + 1))
                }
            }
        }

        let snapshots = collected.map { $0.1 }
        let ordered = DesktopElementOrdering.orderWithIndices(snapshots, limit: maxElements)

        var byNumber: [Int: CachedElementEntry] = [:]
        byNumber.reserveCapacity(ordered.elements.count)
        for (idx, info) in ordered.elements.enumerated() {
            let srcIdx = ordered.sourceIndices[idx]
            let pair = collected[srcIdx]
            byNumber[info.n] = CachedElementEntry(element: pair.0, snapshot: pair.1)
        }

        let frameId = "frame-\(UUID().uuidString.lowercased().prefix(12))"
        let revision: Int = lock.withLock {
            axRevisionCounter += 1
            let rev = axRevisionCounter
            let cached = CachedFrame(
                frameId: frameId,
                pid: pid,
                windowId: resolvedWindowId,
                windowFramePt: windowFramePt,
                elements: ordered.elements,
                byNumber: byNumber,
                capturedAt: Date()
            )
            framesById[frameId] = cached
            frameRingOrder.append(frameId)
            while frameRingOrder.count > maxCachedFrames {
                let oldest = frameRingOrder.removeFirst()
                framesById.removeValue(forKey: oldest)
            }
            return rev
        }

        let fence = DesktopFrameFence(
            frameId: frameId,
            displayTimeMs: Date().timeIntervalSince1970 * 1000.0,
            deviceId: deviceId,
            pid: pid,
            windowId: resolvedWindowId,
            axRevision: revision,
            scaleFactor: max(1.0, scaleFactor)
        )

        return DesktopAXObservedFrame(
            fence: fence,
            elements: ordered.elements,
            windowFramePt: windowFramePt
        )
    }

    /// Looks up a previously observed `#ref` entry by exact `frameId` (or latest frame for `(pid, windowId)` when `frameId` is nil).
    func lookupElement(
        frameId: String?,
        ref: Int,
        expectedPid: Int32,
        expectedWindowId: UInt32?
    ) throws -> (entry: CachedElementEntry, windowFramePt: CGRect?) {
        let cached: CachedFrame? = lock.withLock {
            if let fid = frameId?.trimmingCharacters(in: .whitespacesAndNewlines), !fid.isEmpty {
                return framesById[fid]
            }
            for fid in frameRingOrder.reversed() {
                if let frame = framesById[fid], frame.pid == expectedPid {
                    if let expWin = expectedWindowId, let frameWin = frame.windowId, frameWin != expWin {
                        continue
                    }
                    return frame
                }
            }
            return nil
        }

        guard let frame = cached else {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: no cached observation frame matches frameId; call desktop_observe first."
            )
        }
        guard frame.pid == expectedPid else {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: pid_changed"
            )
        }
        guard let entry = frame.byNumber[ref] else {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: element #\(ref) not found in frame \(frame.frameId)"
            )
        }
        return (entry, frame.windowFramePt)
    }

    /// Returns the last observed elements for `(frameId / pid)` to power `wait_for_change` diffs.
    func cachedElements(frameId: String?, pid: Int32, windowId: UInt32?) -> [DesktopElementInfo]? {
        lock.withLock {
            if let fid = frameId?.trimmingCharacters(in: .whitespacesAndNewlines), !fid.isEmpty {
                return framesById[fid]?.elements
            }
            for fid in frameRingOrder.reversed() {
                if let frame = framesById[fid], frame.pid == pid {
                    if let expWin = windowId, let fWin = frame.windowId, fWin != expWin {
                        continue
                    }
                    return frame.elements
                }
            }
            return nil
        }
    }

    /// Returns the live window bounds in global macOS points for `(pid, optional windowId)`.
    func resolveWindowBounds(pid: Int32, windowId: UInt32?) -> CGRect? {
        if let wid = windowId, let rect = Self.cgWindowBounds(windowId: wid, pid: pid) {
            return rect
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        let (_, _, frame) = resolveRootElement(appEl: appEl, pid: pid, requestedWindowId: windowId)
        return frame
    }

    /// Re-reads the live `DesktopElementSnapshot` of an `AXUIElement` immediately before acting.
    /// Returns `nil` if the element is gone or unreadable; throws `secure_field_denied` if secure.
    func readLiveSnapshot(of element: AXUIElement) throws -> DesktopElementSnapshot? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else {
            return nil
        }
        guard let role = Self.copyStringAttribute(element, kAXRoleAttribute), !role.isEmpty else {
            return nil
        }
        let subrole = Self.copyStringAttribute(element, kAXSubroleAttribute)
        if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
            throw DesktopAXError(
                status: 403,
                code: "secure_field_denied",
                message: "Refusing to interact with secure password field."
            )
        }
        return Self.buildSnapshot(element: element, pid: pid, role: role, subrole: subrole)
    }

    /// Reads the live text value (`kAXValueAttribute`) of a non-secure `AXUIElement`.
    /// NEVER reads secure fields (throws `secure_field_denied`).
    func readNonSecureTextValue(of element: AXUIElement) throws -> String? {
        let role = Self.copyStringAttribute(element, kAXRoleAttribute)
        let subrole = Self.copyStringAttribute(element, kAXSubroleAttribute)
        if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
            throw DesktopAXError(
                status: 403,
                code: "secure_field_denied",
                message: "Refusing to read value from secure password field."
            )
        }
        var raw: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &raw)
        guard err == .success, let value = raw else { return nil }
        if let str = value as? String {
            return str
        }
        if let attr = value as? NSAttributedString {
            return attr.string
        }
        return nil
    }

    /// Collects non-secure visible text strings across `(pid, optional windowId)` for `assert_text`.
    func collectVisibleText(pid: Int32, windowId: UInt32?) throws -> [String] {
        if Self.isSecureEventInputActive() {
            throw DesktopAXError(
                status: 403,
                code: "secure_input_active",
                message: "Refusing text inspection while macOS Secure Event Input is active."
            )
        }
        guard Self.isAccessibilityTrusted() else {
            throw DesktopAXError(
                status: 403,
                code: "accessibility_denied",
                message: "Accessibility permission is required."
            )
        }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.5)
        let (rootEl, _, _) = resolveRootElement(appEl: appEl, pid: pid, requestedWindowId: windowId)

        var texts: [String] = []
        var queue: [(AXUIElement, Int)] = [(rootEl, 0)]
        var head = 0
        var visited = 0

        while head < queue.count && visited < 600 {
            let (el, depth) = queue[head]
            head += 1
            visited += 1

            let role = Self.copyStringAttribute(el, kAXRoleAttribute) ?? ""
            let subrole = Self.copyStringAttribute(el, kAXSubroleAttribute)
            if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
                continue
            }
            if Self.copyBoolAttribute(el, "AXHidden") == true {
                continue
            }

            if let title = Self.copyStringAttribute(el, kAXTitleAttribute), !title.isEmpty {
                texts.append(title)
            }
            if let desc = Self.copyStringAttribute(el, kAXDescriptionAttribute), !desc.isEmpty {
                texts.append(desc)
            }
            if let val = try? readNonSecureTextValue(of: el), !val.isEmpty {
                texts.append(val)
            }

            if depth < maxWalkDepth, let children = Self.copyChildren(el) {
                for child in children.prefix(max(0, 600 - queue.count)) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return texts
    }

    // MARK: - Private AX Helpers

    private func resolveRootElement(
        appEl: AXUIElement,
        pid: Int32,
        requestedWindowId: UInt32?
    ) -> (element: AXUIElement, windowId: UInt32?, frame: CGRect?) {
        let windows = Self.copyWindows(appEl)

        if let targetWid = requestedWindowId {
            for win in windows {
                if let wid = Self.windowID(of: win), wid == targetWid {
                    let frame = Self.copyFrame(win) ?? Self.cgWindowBounds(windowId: targetWid, pid: pid)
                    return (win, targetWid, frame)
                }
            }
            // Fallback: match by CGWindow bounds if `_AXUIElementGetWindow` is unavailable.
            if let cgRect = Self.cgWindowBounds(windowId: targetWid, pid: pid) {
                for win in windows {
                    if let f = Self.copyFrame(win),
                       abs(f.origin.x - cgRect.origin.x) <= 4,
                       abs(f.origin.y - cgRect.origin.y) <= 4,
                       abs(f.size.width - cgRect.size.width) <= 4,
                       abs(f.size.height - cgRect.size.height) <= 4 {
                        return (win, targetWid, f)
                    }
                }
            }
        }

        if let focused = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute) {
            let wid = Self.windowID(of: focused) ?? requestedWindowId
            return (focused, wid, Self.copyFrame(focused))
        }
        if let mainWin = Self.copyElementAttribute(appEl, kAXMainWindowAttribute) {
            let wid = Self.windowID(of: mainWin) ?? requestedWindowId
            return (mainWin, wid, Self.copyFrame(mainWin))
        }
        if let first = windows.first {
            let wid = Self.windowID(of: first) ?? requestedWindowId
            return (first, wid, Self.copyFrame(first))
        }
        return (appEl, requestedWindowId, nil)
    }

    private static func buildSnapshot(
        element: AXUIElement,
        pid: Int32,
        role: String,
        subrole: String?
    ) -> DesktopElementSnapshot? {
        if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
            return nil
        }
        guard let frame = copyFrame(element), frame.width > 0.5, frame.height > 0.5 else {
            return nil
        }

        let name = extractStableLabel(element: element, role: role)
        let enabled = copyBoolAttribute(element, kAXEnabledAttribute) ?? true
        let focused = copyBoolAttribute(element, kAXFocusedAttribute) ?? false

        return DesktopElementSnapshot(
            role: role,
            name: name,
            rect: frame,
            enabled: enabled,
            focused: focused,
            pid: pid
        )
    }

    /// Extracts a stable control label while intentionally EXCLUDING `kAXValueAttribute` on editable
    /// text controls so typing into a field never mutates its snapshot `name`.
    private static func extractStableLabel(element: AXUIElement, role: String) -> String {
        if let title = copyStringAttribute(element, kAXTitleAttribute), !title.isEmpty {
            return sanitizeLabel(title)
        }
        if let desc = copyStringAttribute(element, kAXDescriptionAttribute), !desc.isEmpty {
            return sanitizeLabel(desc)
        }
        if let placeholder = copyStringAttribute(element, "AXPlaceholderValue"), !placeholder.isEmpty {
            return sanitizeLabel(placeholder)
        }
        if let help = copyStringAttribute(element, kAXHelpAttribute), !help.isEmpty {
            return sanitizeLabel(help)
        }
        if let titleUI = copyElementAttribute(element, kAXTitleUIElementAttribute) {
            let titleRole = copyStringAttribute(titleUI, kAXRoleAttribute)
            let titleSubrole = copyStringAttribute(titleUI, kAXSubroleAttribute)
            if !DesktopTargetDenylist.isSecureRole(titleRole, subrole: titleSubrole) {
                if let linked = copyStringAttribute(titleUI, kAXValueAttribute) ?? copyStringAttribute(titleUI, kAXTitleAttribute),
                   !linked.isEmpty {
                    return sanitizeLabel(linked)
                }
            }
        }
        // Only read `AXValue` for non-editable static text labels (NEVER for text fields / secure fields!).
        if !editableValueExcludedRoles.contains(role), staticTextRoles.contains(role) {
            if let val = copyStringAttribute(element, kAXValueAttribute), !val.isEmpty {
                return sanitizeLabel(val)
            }
        }
        return ""
    }

    private static func sanitizeLabel(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(singleLine.prefix(200))
    }

    private static func windowID(of windowElement: AXUIElement) -> UInt32? {
        guard let fn = axUIElementGetWindow else { return nil }
        var wid: CGWindowID = 0
        guard fn(windowElement, &wid) == .success, wid != 0 else { return nil }
        return wid
    }

    private static func cgWindowBounds(windowId: UInt32, pid: Int32) -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            if let ownerPid = info[kCGWindowOwnerPID as String] as? Int32, ownerPid != pid {
                continue
            }
            if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
               let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) {
                return rect
            }
        }
        return nil
    }

    private static func copyStringAttribute(_ el: AXUIElement, _ attr: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success, let value = raw else {
            return nil
        }
        if let s = value as? String { return s }
        if let attrStr = value as? NSAttributedString { return attrStr.string }
        return nil
    }

    private static func copyBoolAttribute(_ el: AXUIElement, _ attr: String) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success, let value = raw else {
            return nil
        }
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }

    private static func copyElementAttribute(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &raw) == .success, let value = raw else {
            return nil
        }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func copyWindows(_ appEl: AXUIElement) -> [AXUIElement] {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &raw) == .success,
              let arr = raw as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private static func copyChildren(_ el: AXUIElement) -> [AXUIElement]? {
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXVisibleChildrenAttribute as CFString, &raw) == .success,
           let arr = raw as? [AXUIElement], !arr.isEmpty {
            return arr
        }
        raw = nil
        if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &raw) == .success,
           let arr = raw as? [AXUIElement] {
            return arr
        }
        return nil
    }

    private static func copyFrame(_ el: AXUIElement) -> CGRect? {
        var posRaw: CFTypeRef?
        var sizeRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRaw) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRaw) == .success,
              let posVal = posRaw,
              let sizeVal = sizeRaw,
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }
}
