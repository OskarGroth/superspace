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

/// Observation result produced by `DesktopAXInspector` and cached strictly by `(grantId, frameId)`.
struct DesktopAXObservedFrame {
    let fence: DesktopFrameFence
    let elements: [DesktopElementInfo]
    let windowFramePt: CGRect?
}

/// Collected Accessibility snapshot that has NOT yet been committed to `DesktopAXInspector`'s cache,
/// allowing parallel capture + AX observation to validate cancellation & window consistency before publication.
struct DesktopAXUnpublishedObservation: @unchecked Sendable {
    let grantId: String
    let pid: Int32
    let windowId: UInt32?
    let windowFramePt: CGRect?
    let deviceId: String
    let scaleFactor: Double
    let elements: [DesktopElementInfo]
    let byNumber: [Int: DesktopAXInspector.CachedElementEntry]
}

/// External-app macOS Accessibility (`AXUIElement`) tree walker scoped strictly to `(grantId, pid, optional windowId)`.
///
/// Security & safety invariants:
/// - Refuses `Superspace` own PID and every target on `DesktopTargetDenylist` (fail-closed).
/// - Centralizes and enforces `IsSecureEventInputEnabled()` checks via `assertNotSecureInput()`.
/// - Strictly fail-closed when `windowId != nil`: never falls back to focused/main/first window or app root.
/// - Keys cached element tables strictly by `(grantId, frameId)` with a 60s TTL; never shares refs across grants.
/// - Completely redacts `AXSecureTextField` and password subroles — NEVER reads `kAXValueAttribute` on them.
/// - Excludes live typed text from editable field `name` so typing into a field never invalidates its snapshot.
final class DesktopAXInspector: @unchecked Sendable {
    struct CachedElementEntry {
        let element: AXUIElement
        let snapshot: DesktopElementSnapshot
    }

    private struct CachedFrame {
        let key: DesktopElementCacheKey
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

    private static let containerPassthroughRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXWebArea",
        "AXGroup",
        "AXScrollArea",
        "AXSplitGroup",
        "AXTabGroup",
        "AXSheet",
        "AXDrawer",
        "AXLayoutArea",
        "AXList",
        "AXOutline",
        "AXTable",
        "AXBrowser"
    ]

    private static let offscreenPruneExemptRoles: Set<String> = [
        "AXApplication",
        "AXWindow",
        "AXWebArea",
        "AXScrollArea",
        "AXSplitGroup",
        "AXTabGroup"
    ]

    private static let batchedNodeAttributes: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        "AXHidden",
        kAXPositionAttribute,
        kAXSizeAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        "AXPlaceholderValue",
        kAXHelpAttribute,
        kAXEnabledAttribute,
        kAXFocusedAttribute,
        kAXVisibleChildrenAttribute,
        kAXChildrenAttribute
    ] as CFArray

    private static let axWalkQueue = DispatchQueue(
        label: "dev.superspace.desktop-ax.walk",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let lock = NSLock()
    private var axRevisionCounter: Int = 0
    private var frameRingOrder: [DesktopElementCacheKey] = []
    private var framesByKey: [DesktopElementCacheKey: CachedFrame] = [:]
    private let maxCachedFrames: Int = 16
    private let cacheTTLSeconds: TimeInterval = 60.0
    private let maxWalkDepth: Int = 30
    private let maxVisitedNodes: Int = 2000
    private let maxCollectedCandidates: Int = 400

    /// Returns `true` when macOS Secure Event Input (e.g. password prompt / terminal secure mode) is active.
    static func isSecureEventInputActive() -> Bool {
        IsSecureEventInputEnabled()
    }

    /// Centralized fail-closed guard invoked before every AX inspection, mutation, scroll, and screenshot capture.
    static func assertNotSecureInput() throws {
        if isSecureEventInputActive() {
            throw DesktopAXError(
                status: 403,
                code: "secure_input_active",
                message: "Refusing desktop control while macOS Secure Event Input is active."
            )
        }
    }

    /// Returns `true` when Accessibility permission is granted to this process.
    static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Resolves the target PID from an optional explicit `pid` and/or `windowId` (supporting window-only grants).
    /// Fails closed if neither is provided, if `windowId` cannot be resolved via `CGWindowListCopyWindowInfo`,
    /// or if the window's owner PID disagrees with an explicit `pid`.
    static func resolveTargetPID(explicitPid: Int32?, windowId: UInt32?) throws -> Int32 {
        if let wid = windowId {
            let ownerPid = cgWindowOwnerPID(windowId: wid)
            if let expPid = explicitPid {
                if let ownerPid, ownerPid != expPid {
                    throw DesktopAXError(
                        status: 409,
                        code: "pid_mismatch",
                        message: "Window \(wid) is owned by PID \(ownerPid), not granted PID \(expPid)."
                    )
                }
                return expPid
            }
            guard let ownerPid, ownerPid > 0 else {
                throw DesktopAXError(
                    status: 404,
                    code: "window_not_found",
                    message: "Granted window \(wid) could not be resolved to a running process."
                )
            }
            return ownerPid
        }
        guard let expPid = explicitPid, expPid > 0 else {
            throw DesktopAXError(
                status: 400,
                code: "invalid_target",
                message: "Desktop request requires a valid positive pid or windowId."
            )
        }
        return expPid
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

    /// Directly presses a previously observed cached `AXUIElement` in `O(1)` without re-walking the tree
    /// or moving the user's mouse cursor. Fails closed if the cached entry is missing, disabled, or secure.
    func pressCachedElement(grantId: String, frameId: String, ref: Int) -> Bool {
        guard Self.isAccessibilityTrusted(), !Self.isSecureEventInputActive() else { return false }
        guard let key = DesktopElementCacheKey(grantId: grantId, frameId: frameId) else { return false }
        guard let entry: CachedElementEntry = lock.withLock({ framesByKey[key]?.byNumber[ref] }) else {
            return false
        }
        let el = entry.element
        let role = Self.copyStringAttribute(el, kAXRoleAttribute) ?? ""
        let subrole = Self.copyStringAttribute(el, kAXSubroleAttribute)
        if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) { return false }
        if let enabled = Self.copyBoolAttribute(el, kAXEnabledAttribute), !enabled { return false }
        return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
    }

    /// Reads the live current Quartz bounding rect of a cached `AXUIElement` right before coordinate fallback.
    func liveRectForCachedElement(grantId: String, frameId: String, ref: Int) -> CGRect? {
        guard Self.isAccessibilityTrusted() else { return nil }
        guard let key = DesktopElementCacheKey(grantId: grantId, frameId: frameId) else { return nil }
        guard let entry: CachedElementEntry = lock.withLock({ framesByKey[key]?.byNumber[ref] }) else {
            return nil
        }
        return Self.copyFrame(entry.element)
    }

    /// Clears all cached AX element frames (e.g., on bridge disconnect or host switch).
    func invalidateAllCachedFrames() {
        lock.withLock {
            frameRingOrder.removeAll()
            framesByKey.removeAll()
        }
    }

    /// Resolves the true frontmost application's PID, bundle ID, and localized name.
    /// On macOS 27+, Cryptex apps like Safari can report `processIdentifier == -1` on
    /// `NSWorkspace.shared.frontmostApplication` even while actively frontmost; when that
    /// happens, we resolve the real live PID from `CGWindowListCopyWindowInfo`.
    @MainActor
    static func resolveFrontmostApplication() -> (pid: Int32, bundleId: String?, appName: String)? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        let name = front.localizedName ?? "Desktop"
        let bid = front.bundleIdentifier
        if front.processIdentifier > 0 {
            return (pid: front.processIdentifier, bundleId: bid, appName: name)
        }
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let bidLow = bid?.lowercased()
        let nameLow = name.lowercased()
        for w in list {
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? Double) ?? 1.0
            let bounds = w[kCGWindowBounds as String] as? [String: Any]
            let bw = (bounds?["Width"] as? Double) ?? 0
            let bh = (bounds?["Height"] as? Double) ?? 0
            guard layer == 0,
                  alpha > 0.01,
                  bw >= 100, bh >= 80,
                  let ownerPid = w[kCGWindowOwnerPID as String] as? Int32,
                  ownerPid > 0 else { continue }
            if let bidLow,
               let running = NSRunningApplication(processIdentifier: ownerPid),
               running.bundleIdentifier?.lowercased() == bidLow {
                return (pid: ownerPid, bundleId: running.bundleIdentifier ?? bid, appName: running.localizedName ?? name)
            }
            let ownerName = (w[kCGWindowOwnerName as String] as? String) ?? ""
            if !ownerName.isEmpty && ownerName.lowercased() == nameLow {
                return (pid: ownerPid, bundleId: bid, appName: ownerName)
            }
        }
        return nil
    }

    /// Fast, lightweight lookup resolving a single authoritative window ID for a PID-only grant
    /// BEFORE launching parallel screenshot capture and Accessibility tree traversal so both branches
    /// are guaranteed to target the exact same window.
    static func resolveAuthoritativeWindowID(pid: Int32) -> UInt32? {
        guard pid > 0, isAccessibilityTrusted(), axUIElementGetWindow != nil else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.4)
        if let focused = copyElementAttribute(appEl, kAXFocusedWindowAttribute),
           let wid = windowID(of: focused) {
            return wid
        }
        if let mainWin = copyElementAttribute(appEl, kAXMainWindowAttribute),
           let wid = windowID(of: mainWin) {
            return wid
        }
        for win in copyWindows(appEl) {
            if let wid = windowID(of: win) {
                return wid
            }
        }
        return nil
    }

    /// Collects Accessibility elements off Swift's cooperative thread pool WITHOUT publishing them
    /// into the authoritative element cache yet. Call `publishObservation(_:)` only after paired
    /// screenshot capture & cancellation/security checks succeed so cancelled or out-of-order walks
    /// can never clobber or evict a live frame.
    func observeUnpublishedAsync(
        grantId: String,
        pid: Int32,
        windowId: UInt32?,
        deviceId: String,
        bundleId: String?,
        appName: String?,
        scaleFactor: Double,
        maxElements: Int = DesktopElementOrdering.defaultLimit
    ) async throws -> DesktopAXUnpublishedObservation {
        try await withCheckedThrowingContinuation { cont in
            Self.axWalkQueue.async { [self] in
                do {
                    let collected = try self.collectUnpublishedObservation(
                        grantId: grantId,
                        pid: pid,
                        windowId: windowId,
                        deviceId: deviceId,
                        bundleId: bundleId,
                        appName: appName,
                        scaleFactor: scaleFactor,
                        maxElements: maxElements
                    )
                    cont.resume(returning: collected)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Commits a previously collected AX observation into the bounded `(grantId, frameId)` cache
    /// (retaining up to 4 recent frames per grant so overlapping observations never invalidate each other).
    func publishObservation(
        _ unpublished: DesktopAXUnpublishedObservation,
        overrideScaleFactor: Double? = nil,
        overrideWindowId: UInt32? = nil
    ) throws -> DesktopAXObservedFrame {
        let frameId = "frame-\(UUID().uuidString.lowercased().prefix(12))"
        guard let cacheKey = DesktopElementCacheKey(grantId: unpublished.grantId, frameId: frameId) else {
            throw DesktopAXError(status: 500, code: "cache_key_failed", message: "Failed to build element cache key.")
        }
        let finalWindowId = unpublished.windowId ?? overrideWindowId
        let finalScale = max(1.0, overrideScaleFactor ?? unpublished.scaleFactor)
        let maxFramesPerGrant = 4

        let revision: Int = lock.withLock {
            axRevisionCounter += 1
            let rev = axRevisionCounter

            let existingGrantKeys = frameRingOrder.filter { $0.grantId == unpublished.grantId }
            if existingGrantKeys.count >= maxFramesPerGrant {
                let overflow = existingGrantKeys.count - maxFramesPerGrant + 1
                for staleKey in existingGrantKeys.prefix(overflow) {
                    framesByKey.removeValue(forKey: staleKey)
                    frameRingOrder.removeAll(where: { $0 == staleKey })
                }
            }

            let cached = CachedFrame(
                key: cacheKey,
                pid: unpublished.pid,
                windowId: finalWindowId,
                windowFramePt: unpublished.windowFramePt,
                elements: unpublished.elements,
                byNumber: unpublished.byNumber,
                capturedAt: Date()
            )
            framesByKey[cacheKey] = cached
            frameRingOrder.append(cacheKey)
            while frameRingOrder.count > maxCachedFrames {
                let oldest = frameRingOrder.removeFirst()
                framesByKey.removeValue(forKey: oldest)
            }
            return rev
        }

        let fence = DesktopFrameFence(
            frameId: frameId,
            displayTimeMs: Date().timeIntervalSince1970 * 1000.0,
            deviceId: unpublished.deviceId,
            pid: unpublished.pid,
            windowId: finalWindowId,
            axRevision: revision,
            scaleFactor: finalScale
        )

        return DesktopAXObservedFrame(
            fence: fence,
            elements: unpublished.elements,
            windowFramePt: unpublished.windowFramePt
        )
    }

    /// Runs `observe(...)` off Swift's cooperative thread pool on a dedicated `.userInitiated` GCD queue
    /// so synchronous macOS Accessibility IPCs can execute in parallel with ScreenCaptureKit capture.
    func observeAsync(
        grantId: String,
        pid: Int32,
        windowId: UInt32?,
        deviceId: String,
        bundleId: String?,
        appName: String?,
        scaleFactor: Double,
        maxElements: Int = DesktopElementOrdering.defaultLimit
    ) async throws -> DesktopAXObservedFrame {
        let unpublished = try await observeUnpublishedAsync(
            grantId: grantId,
            pid: pid,
            windowId: windowId,
            deviceId: deviceId,
            bundleId: bundleId,
            appName: appName,
            scaleFactor: scaleFactor,
            maxElements: maxElements
        )
        return try publishObservation(unpublished)
    }

    /// Walks the visible Accessibility tree for `(grantId, pid, optional windowId)`, builds a deterministic
    /// `#1..#150` `DesktopElementTable`, and retains the live `(AXUIElement, DesktopElementSnapshot)` map
    /// strictly keyed by `(grantId, frameId)`.
    func observe(
        grantId: String,
        pid: Int32,
        windowId: UInt32?,
        deviceId: String,
        bundleId: String?,
        appName: String?,
        scaleFactor: Double,
        maxElements: Int = DesktopElementOrdering.defaultLimit
    ) throws -> DesktopAXObservedFrame {
        let unpublished = try collectUnpublishedObservation(
            grantId: grantId,
            pid: pid,
            windowId: windowId,
            deviceId: deviceId,
            bundleId: bundleId,
            appName: appName,
            scaleFactor: scaleFactor,
            maxElements: maxElements
        )
        return try publishObservation(unpublished)
    }

    private func collectUnpublishedObservation(
        grantId: String,
        pid: Int32,
        windowId: UInt32?,
        deviceId: String,
        bundleId: String?,
        appName: String?,
        scaleFactor: Double,
        maxElements: Int
    ) throws -> DesktopAXUnpublishedObservation {
        let cleanGrantId = grantId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanGrantId.isEmpty else {
            throw DesktopAXError(status: 400, code: "invalid_grant", message: "observe requires a valid grantId.")
        }

        _ = try Self.validateTargetAllowed(pid: pid, bundleId: bundleId, appName: appName)
        try Self.assertNotSecureInput()

        guard Self.isAccessibilityTrusted() else {
            throw DesktopAXError(
                status: 403,
                code: "accessibility_denied",
                message: "Accessibility permission is required to inspect macOS app controls."
            )
        }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.5)

        // Enable both manual & enhanced accessibility so Chromium, Electron, Arc, Slack, VS Code,
        // Linear, and Discord expose their complete interactive DOM accessibility tree.
        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        // Fail closed when a specific windowId was granted and cannot be resolved!
        let (rootEl, resolvedWindowId, windowFramePt) = try resolveRootElement(
            appEl: appEl,
            pid: pid,
            requestedWindowId: windowId
        )

        let pruneClipRect: CGRect? = windowFramePt.flatMap { wf in
            (wf.width > 1 && wf.height > 1) ? wf.insetBy(dx: -8, dy: -8) : nil
        }

        var collected: [(AXUIElement, DesktopElementSnapshot)] = []
        collected.reserveCapacity(160)
        var actionableCollected = 0
        var nonActionableCollected = 0
        let maxNonActionableCandidates = 80
        var visitedCount = 0

        var queue: [(element: AXUIElement, depth: Int)] = [(rootEl, 0)]
        var head = 0

        while head < queue.count && visitedCount < maxVisitedNodes && actionableCollected < maxCollectedCandidates {
            let current = queue[head]
            head += 1
            visitedCount += 1

            var elPid: pid_t = 0
            if AXUIElementGetPid(current.element, &elPid) == .success, elPid != pid {
                continue
            }

            let attrs = Self.copyBatchedNodeAttributes(current.element)
            let role = attrs.role ?? ""
            let subrole = attrs.subrole

            // Completely redact secure text fields & password subroles — NEVER inspect their value or children!
            if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
                continue
            }

            if attrs.hidden == true {
                continue
            }

            let nodeFrame = attrs.frame
            if current.depth > 0, let frame = nodeFrame {
                // Prune zero-size leaf controls and subtrees completely outside the granted window bounds.
                if frame.width <= 0.5 && frame.height <= 0.5 && !Self.containerPassthroughRoles.contains(role) {
                    continue
                }
                if let clipRect = pruneClipRect,
                   frame.width > 0.5 && frame.height > 0.5,
                   !clipRect.intersects(frame),
                   !Self.offscreenPruneExemptRoles.contains(role) {
                    continue
                }
            }

            if current.depth > 0, !role.isEmpty {
                if let snap = Self.buildSnapshot(
                    element: current.element,
                    pid: pid,
                    role: role,
                    subrole: subrole,
                    batched: attrs
                ) {
                    let isActionable = DesktopElementOrdering.isActionableRole(role)
                    let hasLabel = !snap.name.isEmpty
                    let isClickableGroup: Bool = {
                        guard role == "AXGroup", hasLabel, snap.rect.width >= 20, snap.rect.height >= 20 else { return false }
                        if let wf = windowFramePt, wf.width > 100, wf.height > 100,
                           snap.rect.width >= wf.width * 0.85 && snap.rect.height >= wf.height * 0.85 {
                            return false
                        }
                        return Self.supportsPressAction(current.element)
                    }()
                    if isActionable || isClickableGroup {
                        collected.append((current.element, snap))
                        actionableCollected += 1
                    } else if nonActionableCollected < maxNonActionableCandidates && ((Self.staticTextRoles.contains(role) && hasLabel) || (role == "AXImage" && hasLabel)) {
                        collected.append((current.element, snap))
                        nonActionableCollected += 1
                    }
                }
            }

            guard current.depth < maxWalkDepth else { continue }
            let children = attrs.visibleChildren ?? attrs.children
            if let children, !children.isEmpty {
                let remainingBudget = maxVisitedNodes - queue.count
                guard remainingBudget > 0 else { continue }
                for child in children.prefix(min(children.count, remainingBudget)) {
                    queue.append((child, current.depth + 1))
                }
            }
        }

        try Self.assertNotSecureInput()

        let snapshots = collected.map { $0.1 }
        let ordered = DesktopElementOrdering.orderWithIndices(snapshots, limit: maxElements)

        var byNumber: [Int: CachedElementEntry] = [:]
        byNumber.reserveCapacity(ordered.elements.count)
        for (idx, info) in ordered.elements.enumerated() {
            let srcIdx = ordered.sourceIndices[idx]
            let pair = collected[srcIdx]
            byNumber[info.n] = CachedElementEntry(element: pair.0, snapshot: pair.1)
        }

        return DesktopAXUnpublishedObservation(
            grantId: cleanGrantId,
            pid: pid,
            windowId: resolvedWindowId,
            windowFramePt: windowFramePt,
            deviceId: deviceId,
            scaleFactor: max(1.0, scaleFactor),
            elements: ordered.elements,
            byNumber: byNumber
        )
    }

    /// Strict fail-closed element lookup keyed by `(grantId, frameId)`, validating TTL, `pid`, AND `expectedWindowId`.
    /// Rejects missing/unresolved/expired `frameId` or mismatched `grantId`/`pid`/`windowId` — never falls back!
    func lookupElement(
        grantId: String,
        frameId: String?,
        ref: Int,
        expectedPid: Int32,
        expectedWindowId: UInt32?
    ) throws -> (entry: CachedElementEntry, windowFramePt: CGRect?) {
        guard let cacheKey = DesktopElementCacheKey(grantId: grantId, frameId: frameId) else {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: explicit frameId bound to the active grant is required; call desktop_observe first."
            )
        }

        let now = Date()
        let cached: CachedFrame? = lock.withLock {
            guard let frame = framesByKey[cacheKey] else { return nil }
            if now.timeIntervalSince(frame.capturedAt) > cacheTTLSeconds {
                framesByKey.removeValue(forKey: cacheKey)
                frameRingOrder.removeAll(where: { $0 == cacheKey })
                return nil
            }
            return frame
        }

        guard let frame = cached else {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: frame \(cacheKey.frameId) is unknown, expired, or belongs to another grant."
            )
        }
        guard frame.pid == expectedPid else {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: pid_changed"
            )
        }
        if let expWin = expectedWindowId {
            guard frame.windowId == expWin else {
                throw DesktopAXError(
                    status: 409,
                    code: "stale_target",
                    message: "stale_target: window_changed"
                )
            }
        }
        guard let entry = frame.byNumber[ref] else {
            throw DesktopAXError(
                status: 409,
                code: "stale_target",
                message: "stale_target: element #\(ref) not found in frame \(cacheKey.frameId)"
            )
        }

        // Verify live window membership via `kAXWindowAttribute` + `_AXUIElementGetWindow` when window-scoped.
        if let expWin = expectedWindowId {
            guard Self.axUIElementGetWindow != nil else {
                throw DesktopAXError(
                    status: 404,
                    code: "window_identity_unverified",
                    message: "Cannot verify live Accessibility window identity for window \(expWin)."
                )
            }
            let liveWindowEl: AXUIElement? = Self.copyElementAttribute(entry.element, kAXWindowAttribute)
                ?? ((Self.copyStringAttribute(entry.element, kAXRoleAttribute) == kAXWindowRole) ? entry.element : nil)
            guard let liveWin = liveWindowEl,
                  let liveWid = Self.windowID(of: liveWin),
                  liveWid == expWin else {
                throw DesktopAXError(
                    status: 409,
                    code: "stale_target",
                    message: "stale_target: window_changed"
                )
            }
        }

        return (entry, frame.windowFramePt)
    }

    /// Looks up cached elements strictly for `(grantId, frameId)` matching `(pid, windowId)` (used by `wait_for_change`).
    func cachedElements(
        grantId: String,
        frameId: String?,
        pid: Int32,
        windowId: UInt32?
    ) -> [DesktopElementInfo]? {
        guard let cacheKey = DesktopElementCacheKey(grantId: grantId, frameId: frameId) else {
            return nil
        }
        let now = Date()
        return lock.withLock {
            guard let frame = framesByKey[cacheKey] else { return nil }
            if now.timeIntervalSince(frame.capturedAt) > cacheTTLSeconds {
                framesByKey.removeValue(forKey: cacheKey)
                frameRingOrder.removeAll(where: { $0 == cacheKey })
                return nil
            }
            guard frame.pid == pid else { return nil }
            if let expWin = windowId, frame.windowId != expWin { return nil }
            return frame.elements
        }
    }

    /// Returns the live window bounds in global macOS Quartz points for `(pid, optional windowId)`.
    /// When `windowId != nil`, fails closed (`nil`) if that exact window cannot be resolved.
    func resolveWindowBounds(pid: Int32, windowId: UInt32?) -> CGRect? {
        if let wid = windowId {
            if let rect = Self.cgWindowBounds(windowId: wid, pid: pid) {
                return rect
            }
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            return (try? resolveRootElement(appEl: appEl, pid: pid, requestedWindowId: wid))?.frame
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        return (try? resolveRootElement(appEl: appEl, pid: pid, requestedWindowId: nil))?.frame
    }

    /// Raises the granted window (`kAXRaiseAction`) scoped strictly to `(pid, optional windowId)`.
    /// When `windowId != nil`, fails closed if that exact window cannot be verified in the AX tree.
    func raiseGrantedWindow(pid: Int32, windowId: UInt32?) throws {
        try Self.assertNotSecureInput()
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        let (rootEl, _, _) = try resolveRootElement(appEl: appEl, pid: pid, requestedWindowId: windowId)
        _ = AXUIElementSetAttributeValue(rootEl, kAXMainAttribute as CFString, kCFBooleanTrue)
        let err = AXUIElementPerformAction(rootEl, kAXRaiseAction as CFString)
        if windowId != nil && err != .success && err != .actionUnsupported {
            throw DesktopAXError(
                status: 409,
                code: "window_raise_failed",
                message: "Failed to raise granted window \(windowId!) (AXError \(err.rawValue))."
            )
        }
    }

    /// Verifies that the target app's currently focused window (`kAXFocusedWindowAttribute`) matches
    /// the granted `expectedWindowId` when `expectedWindowId != nil`. Fails closed otherwise.
    func assertFocusedWindowMatches(pid: Int32, expectedWindowId: UInt32?) throws {
        guard let expWin = expectedWindowId else { return }
        guard Self.axUIElementGetWindow != nil else {
            throw DesktopAXError(
                status: 404,
                code: "window_identity_unverified",
                message: "Cannot verify focused window identity for granted window \(expWin)."
            )
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        guard let focusedWin = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute),
              let focusedWid = Self.windowID(of: focusedWin),
              focusedWid == expWin else {
            throw DesktopAXError(
                status: 409,
                code: "window_focus_mismatch",
                message: "Target app's focused window does not match granted window \(expWin)."
            )
        }
    }

    /// Inspects the live focused Accessibility element (`kAXFocusedUIElementAttribute`) for `pid`
    /// (and system-wide focus as defense-in-depth) and fails closed if it is an `AXSecureTextField`
    /// or password subrole.
    func assertFocusedElementNotSecure(pid: Int32) throws {
        try Self.assertNotSecureInput()
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.8)
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.8)

        let focusedCandidates = [
            Self.copyElementAttribute(appEl, kAXFocusedUIElementAttribute),
            Self.copyElementAttribute(systemWide, kAXFocusedUIElementAttribute)
        ].compactMap { $0 }

        for focusedEl in focusedCandidates {
            let role = Self.copyStringAttribute(focusedEl, kAXRoleAttribute)
            let subrole = Self.copyStringAttribute(focusedEl, kAXSubroleAttribute)
            if role == "AXSecureTextField"
                || subrole == "AXSecureTextField"
                || DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
                throw DesktopAXError(
                    status: 403,
                    code: "secure_field_denied",
                    message: "Refusing focus-escalated typing into focused secure password field."
                )
            }
        }
    }

    /// Re-reads the live `DesktopElementSnapshot` of an `AXUIElement` immediately before acting.
    /// Returns `nil` if the element is gone or unreadable; throws `secure_field_denied` if secure.
    func readLiveSnapshot(of element: AXUIElement) throws -> DesktopElementSnapshot? {
        try Self.assertNotSecureInput()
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
        try Self.assertNotSecureInput()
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
        try Self.assertNotSecureInput()
        guard Self.isAccessibilityTrusted() else {
            throw DesktopAXError(
                status: 403,
                code: "accessibility_denied",
                message: "Accessibility permission is required."
            )
        }

        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.5)
        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let (rootEl, _, _) = try resolveRootElement(appEl: appEl, pid: pid, requestedWindowId: windowId)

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
            do {
                if let val = try readNonSecureTextValue(of: el), !val.isEmpty {
                    texts.append(val)
                }
            } catch let err as DesktopAXError {
                if err.code == "secure_input_active" {
                    throw err
                }
                // Individual secure fields inside a normal window are skipped cleanly.
            }

            if depth < maxWalkDepth, let children = Self.copyChildren(el) {
                for child in children.prefix(max(0, 600 - queue.count)) {
                    queue.append((child, depth + 1))
                }
            }
        }
        try Self.assertNotSecureInput()
        return texts
    }

    // MARK: - Private AX Helpers

    /// Resolves the AX root element strictly scoped to `requestedWindowId` when non-nil.
    /// NEVER falls back to focused/main/first window or the entire application when a specific `windowId` was granted!
    private func resolveRootElement(
        appEl: AXUIElement,
        pid: Int32,
        requestedWindowId: UInt32?
    ) throws -> (element: AXUIElement, windowId: UInt32?, frame: CGRect?) {
        let windows = Self.copyWindows(appEl)

        if let targetWid = requestedWindowId {
            guard Self.axUIElementGetWindow != nil else {
                throw DesktopAXError(
                    status: 404,
                    code: "window_identity_unverified",
                    message: "Cannot verify granted window \(targetWid) identity because _AXUIElementGetWindow is unavailable."
                )
            }
            for win in windows {
                if let wid = Self.windowID(of: win), wid == targetWid {
                    let frame = Self.copyFrame(win) ?? Self.cgWindowBounds(windowId: targetWid, pid: pid)
                    return (win, targetWid, frame)
                }
            }
            // Fail closed: never guess an overlapping window by geometry or fall back to focused/main window!
            throw DesktopAXError(
                status: 404,
                code: "window_identity_unverified",
                message: "Granted window \(targetWid) for PID \(pid) could not be verified in Accessibility tree."
            )
        }

        if let focused = Self.copyElementAttribute(appEl, kAXFocusedWindowAttribute) {
            let wid = Self.windowID(of: focused)
            return (focused, wid, Self.copyFrame(focused))
        }
        if let mainWin = Self.copyElementAttribute(appEl, kAXMainWindowAttribute) {
            let wid = Self.windowID(of: mainWin)
            return (mainWin, wid, Self.copyFrame(mainWin))
        }
        if let first = windows.first {
            let wid = Self.windowID(of: first)
            return (first, wid, Self.copyFrame(first))
        }
        return (appEl, nil, nil)
    }

    private struct BatchedNodeAttributes {
        let role: String?
        let subrole: String?
        let hidden: Bool?
        let frame: CGRect?
        let title: String?
        let description: String?
        let placeholder: String?
        let help: String?
        let enabled: Bool?
        let focused: Bool?
        let visibleChildren: [AXUIElement]?
        let children: [AXUIElement]?
    }

    /// Reads 13 non-secret AX attributes in a SINGLE synchronous IPC via `AXUIElementCopyMultipleAttributeValues`
    /// (intentionally excluding `kAXValueAttribute` so password fields are NEVER touched).
    private static func copyBatchedNodeAttributes(_ element: AXUIElement) -> BatchedNodeAttributes {
        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            batchedNodeAttributes,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &rawValues
        )
        guard err == .success, let cfArr = rawValues else {
            let role = copyStringAttribute(element, kAXRoleAttribute)
            let subrole = copyStringAttribute(element, kAXSubroleAttribute)
            let hidden = copyBoolAttribute(element, "AXHidden")
            let frame = copyFrame(element)
            let title = copyStringAttribute(element, kAXTitleAttribute)
            let desc = copyStringAttribute(element, kAXDescriptionAttribute)
            let placeholder = copyStringAttribute(element, "AXPlaceholderValue")
            let help = copyStringAttribute(element, kAXHelpAttribute)
            let enabled = copyBoolAttribute(element, kAXEnabledAttribute)
            let focused = copyBoolAttribute(element, kAXFocusedAttribute)
            let kids = copyChildren(element)
            return BatchedNodeAttributes(
                role: role,
                subrole: subrole,
                hidden: hidden,
                frame: frame,
                title: title,
                description: desc,
                placeholder: placeholder,
                help: help,
                enabled: enabled,
                focused: focused,
                visibleChildren: kids,
                children: kids
            )
        }

        let arr = cfArr as [AnyObject]
        func slot(_ idx: Int) -> AnyObject? {
            guard idx < arr.count else { return nil }
            let obj = arr[idx]
            if CFGetTypeID(obj) == AXValueGetTypeID() {
                let axVal = obj as! AXValue
                if AXValueGetType(axVal) == .axError {
                    return nil
                }
            }
            return obj
        }
        func strSlot(_ idx: Int) -> String? {
            guard let obj = slot(idx) else { return nil }
            if let s = obj as? String { return s }
            if let a = obj as? NSAttributedString { return a.string }
            return nil
        }
        func boolSlot(_ idx: Int) -> Bool? {
            guard let obj = slot(idx) else { return nil }
            if let b = obj as? Bool { return b }
            if let n = obj as? NSNumber { return n.boolValue }
            return nil
        }
        func elementsSlot(_ idx: Int) -> [AXUIElement]? {
            guard let obj = slot(idx), let list = obj as? [AXUIElement], !list.isEmpty else { return nil }
            return list
        }

        var frame: CGRect? = nil
        if let posObj = slot(3), let sizeObj = slot(4),
           CFGetTypeID(posObj) == AXValueGetTypeID(),
           CFGetTypeID(sizeObj) == AXValueGetTypeID() {
            var pt = CGPoint.zero
            var sz = CGSize.zero
            if AXValueGetValue(posObj as! AXValue, .cgPoint, &pt),
               AXValueGetValue(sizeObj as! AXValue, .cgSize, &sz) {
                frame = CGRect(origin: pt, size: sz)
            }
        }

        return BatchedNodeAttributes(
            role: strSlot(0),
            subrole: strSlot(1),
            hidden: boolSlot(2),
            frame: frame,
            title: strSlot(5),
            description: strSlot(6),
            placeholder: strSlot(7),
            help: strSlot(8),
            enabled: boolSlot(9),
            focused: boolSlot(10),
            visibleChildren: elementsSlot(11),
            children: elementsSlot(12)
        )
    }

    private static func buildSnapshot(
        element: AXUIElement,
        pid: Int32,
        role: String,
        subrole: String?,
        batched: BatchedNodeAttributes? = nil
    ) -> DesktopElementSnapshot? {
        if DesktopTargetDenylist.isSecureRole(role, subrole: subrole) {
            return nil
        }
        guard let frame = batched?.frame ?? copyFrame(element), frame.width > 0.5, frame.height > 0.5 else {
            return nil
        }

        let name = extractStableLabel(element: element, role: role, batched: batched)
        let enabled = batched?.enabled ?? copyBoolAttribute(element, kAXEnabledAttribute) ?? true
        let focused = batched?.focused ?? copyBoolAttribute(element, kAXFocusedAttribute) ?? false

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
    private static func extractStableLabel(
        element: AXUIElement,
        role: String,
        batched: BatchedNodeAttributes? = nil
    ) -> String {
        if let title = (batched != nil ? batched?.title : copyStringAttribute(element, kAXTitleAttribute)), !title.isEmpty {
            return sanitizeLabel(title)
        }
        if let desc = (batched != nil ? batched?.description : copyStringAttribute(element, kAXDescriptionAttribute)), !desc.isEmpty {
            return sanitizeLabel(desc)
        }
        if let placeholder = (batched != nil ? batched?.placeholder : copyStringAttribute(element, "AXPlaceholderValue")), !placeholder.isEmpty {
            return sanitizeLabel(placeholder)
        }
        if let help = (batched != nil ? batched?.help : copyStringAttribute(element, kAXHelpAttribute)), !help.isEmpty {
            return sanitizeLabel(help)
        }
        // Standard macOS window chrome buttons often leave title/desc empty and expose only AXSubrole.
        if let sub = (batched != nil ? batched?.subrole : copyStringAttribute(element, kAXSubroleAttribute)), !sub.isEmpty {
            switch sub {
            case "AXCloseButton": return "Close"
            case "AXMinimizeButton": return "Minimize"
            case "AXFullScreenButton": return "Full Screen"
            case "AXZoomButton": return "Zoom"
            default: break
            }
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
        // Web DOM fallback: `<a href><span>Billing</span></a>` or `<button><div>Export</div></button>`
        // frequently expose empty `AXTitle`/`AXDescription` on the link/button while placing the
        // human-readable label on a direct non-secure `AXStaticText` child.
        if DesktopElementOrdering.isActionableRole(role),
           !editableValueExcludedRoles.contains(role),
           let kids = (batched?.visibleChildren ?? batched?.children ?? copyChildren(element)),
           !kids.isEmpty {
            var parts: [String] = []
            for child in kids.prefix(4) {
                let cRole = copyStringAttribute(child, kAXRoleAttribute) ?? ""
                let cSub = copyStringAttribute(child, kAXSubroleAttribute)
                if DesktopTargetDenylist.isSecureRole(cRole, subrole: cSub) { continue }
                if staticTextRoles.contains(cRole) {
                    if let t = copyStringAttribute(child, kAXValueAttribute) ?? copyStringAttribute(child, kAXTitleAttribute),
                       !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        parts.append(t.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                } else if cRole == "AXGroup" || cRole == "AXGenericContainer",
                          let grand = copyChildren(child)?.prefix(2) {
                    for g in grand {
                        let gRole = copyStringAttribute(g, kAXRoleAttribute) ?? ""
                        if staticTextRoles.contains(gRole),
                           let t = copyStringAttribute(g, kAXValueAttribute) ?? copyStringAttribute(g, kAXTitleAttribute),
                           !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            parts.append(t.trimmingCharacters(in: .whitespacesAndNewlines))
                            break
                        }
                    }
                }
                if parts.count >= 2 { break }
            }
            if !parts.isEmpty {
                return sanitizeLabel(parts.joined(separator: " "))
            }
        }
        return ""
    }

    private static func supportsPressAction(_ element: AXUIElement) -> Bool {
        var namesRef: CFArray?
        guard AXUIElementCopyActionNames(element, &namesRef) == .success,
              let names = namesRef as? [String] else {
            return false
        }
        return names.contains(kAXPressAction) || names.contains("AXConfirm")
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

    static func cgWindowOwnerPID(windowId: UInt32) -> Int32? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            if let pid = DesktopIntegerParsing.parsePID(info[kCGWindowOwnerPID as String]) {
                return pid
            }
        }
        return nil
    }

    private static func cgWindowBounds(windowId: UInt32, pid: Int32) -> CGRect? {
        guard let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]] else {
            return nil
        }
        for info in infoList {
            guard let ownerPid = DesktopIntegerParsing.parsePID(info[kCGWindowOwnerPID as String]),
                  ownerPid == pid else {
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
