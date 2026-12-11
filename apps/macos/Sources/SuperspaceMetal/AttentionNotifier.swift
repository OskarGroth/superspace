import Foundation
import AppKit
import UserNotifications
import SuperspaceCore

/// Manages macOS Dock Tile badge counts and privacy-safe local UserNotifications when agents
/// need explicit human approval while Superspace is not the active app.
///
/// Safety invariants:
/// - **Zero crash in bare CLI binaries:** `UNUserNotificationCenter.current()` is strictly guarded
///   behind `isBundledApp` (`Bundle.main.bundleURL.pathExtension == "app"` and non-nil bundle ID).
/// - **Zero session content in notifications (AGENTS.md):** Notification payloads never contain
///   session transcripts, titles, prompts, tool commands, or file paths.
public final class AttentionNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// Called on the main thread when the user clicks a delivered Superspace notification.
    /// Receives the associated session ID (resolved strictly from in-memory tracking) if a single session triggered it.
    public var onActivateSession: ((String?) -> Void)?

    /// Suppresses local notification delivery (e.g., during automated benchmark or capture runs)
    /// while still tracking attention counts cleanly.
    public var suppressNotifications: Bool = false

    /// True only when running inside a real macOS `.app` bundle with a valid bundle identifier.
    /// Bare SwiftPM binaries (`.build/release/superspace-metal`) return `false` and never touch `UNUserNotificationCenter`.
    public let isBundledApp: Bool

    /// Current deduplicated count of sessions needing human input.
    public private(set) var currentBadgeCount: Int = 0

    private var lastBadgeLabel: String? = nil
    private var notifiedSessionIds: Set<String> = []
    private var currentNeedingIds: Set<String> = []
    private var hasRequestedAuthorization: Bool = false
    private var authorizationGranted: Bool = false
    private var hasPostedAnyNotification: Bool = false

    /// Maps notification request identifiers -> session IDs strictly in memory so not even
    /// session IDs are written into macOS Notification Center's `userInfo` storage.
    private var sessionIdsByRequestId: [String: String] = [:]

    private static let activeSyntheticKey = "__active_pending__"

    public override init() {
        let bundle = Bundle.main
        self.isBundledApp = (bundle.bundleURL.pathExtension == "app") && (bundle.bundleIdentifier != nil)
        super.init()

        if self.isBundledApp {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    /// Recomputes the exact count of sessions needing human input, updates the Dock Tile badge
    /// if changed, and posts a privacy-safe local notification for newly transitioned sessions
    /// when Superspace is not active.
    public func updateAttention(
        sessions: [SessionItem],
        activePendingCount: Int,
        activeSessionId: String? = nil
    ) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.updateAttention(
                    sessions: sessions,
                    activePendingCount: activePendingCount,
                    activeSessionId: activeSessionId
                )
            }
            return
        }

        // 1. Collect deduplicated sessions needing human input (`status == "needs-you"`, `"waiting"`, or `pendingCount > 0`)
        var needingIds = Set<String>()
        var needingOrdered: [String] = []
        needingIds.reserveCapacity(sessions.count + 1)
        needingOrdered.reserveCapacity(sessions.count + 1)

        for session in sessions {
            if Self.sessionNeedsAttention(session) {
                if needingIds.insert(session.id).inserted {
                    needingOrdered.append(session.id)
                }
            }
        }

        if activePendingCount > 0 {
            if let activeId = activeSessionId, !activeId.isEmpty {
                if needingIds.insert(activeId).inserted {
                    needingOrdered.insert(activeId, at: 0)
                }
            } else if needingIds.isEmpty {
                needingIds.insert(Self.activeSyntheticKey)
                needingOrdered.append(Self.activeSyntheticKey)
            }
        }

        currentNeedingIds = needingIds
        let count = needingIds.count
        currentBadgeCount = count

        // 2. Update Dock Tile badge on main thread (strict no-op if unchanged)
        applyDockBadge(count: count)

        // 3. Prune sessions that have cleared attention so a future transition can notify again
        notifiedSessionIds.formIntersection(needingIds)

        if needingIds.isEmpty {
            if hasPostedAnyNotification, let center = notificationCenterIfBundled() {
                center.removeAllDeliveredNotifications()
                hasPostedAnyNotification = false
            }
            sessionIdsByRequestId.removeAll(keepingCapacity: true)
            return
        }

        // 4. Determine sessions newly transitioning into needing-human-input
        let newlyNeeding = needingIds.subtracting(notifiedSessionIds)
        guard !newlyNeeding.isEmpty else { return }

        // Mark transitioned sessions as handled for this attention episode
        notifiedSessionIds.formUnion(newlyNeeding)

        // 5. Only fire a local notification when user is in another app or away, and inside a real `.app` bundle
        guard !suppressNotifications, isBundledApp else { return }
        let appIsActive = NSApp?.isActive ?? false
        guard !appIsActive else { return }

        let targetSessionId: String? = {
            if newlyNeeding.count == 1, let only = newlyNeeding.first, only != Self.activeSyntheticKey {
                return only
            }
            if let firstReal = needingOrdered.first(where: { $0 != Self.activeSyntheticKey }) {
                return firstReal
            }
            return nil
        }()

        schedulePrivacySafeNotification(totalNeedingCount: count, targetSessionId: targetSessionId)
    }

    /// Clears the Dock Tile badge and resets delivered notification state (e.g. on clean shutdown).
    public func clearBadge() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.clearBadge()
            }
            return
        }
        currentBadgeCount = 0
        currentNeedingIds.removeAll(keepingCapacity: true)
        applyDockBadge(count: 0)
    }

    // MARK: - UNUserNotificationCenterDelegate

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let requestId = response.notification.request.identifier
        DispatchQueue.main.async { [weak self] in
            let sessionId = self?.sessionIdsByRequestId.removeValue(forKey: requestId)
            NSApp?.activate(ignoringOtherApps: true)
            self?.onActivateSession?(sessionId)
            completionHandler()
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        DispatchQueue.main.async {
            let appIsActive = NSApp?.isActive ?? false
            completionHandler(appIsActive ? [] : [.banner, .sound])
        }
    }

    // MARK: - Private Helpers

    private static func sessionNeedsAttention(_ session: SessionItem) -> Bool {
        session.status == "needs-you" || session.status == "waiting" || session.pendingCount > 0
    }

    private func notificationCenterIfBundled() -> UNUserNotificationCenter? {
        guard isBundledApp else { return nil }
        return UNUserNotificationCenter.current()
    }

    private func applyDockBadge(count: Int) {
        let nextLabel: String? = count > 0 ? "\(count)" : nil
        guard nextLabel != lastBadgeLabel else { return }
        lastBadgeLabel = nextLabel
        guard let app = NSApp else { return }
        app.dockTile.badgeLabel = nextLabel
        app.dockTile.display()
    }

    private func schedulePrivacySafeNotification(totalNeedingCount: Int, targetSessionId: String?) {
        guard let center = notificationCenterIfBundled() else { return }

        if authorizationGranted {
            postPrivacySafeNotification(center: center, totalNeedingCount: totalNeedingCount, targetSessionId: targetSessionId)
            return
        }

        if hasRequestedAuthorization {
            return
        }
        hasRequestedAuthorization = true

        center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.authorizationGranted = granted
                guard granted,
                      !self.suppressNotifications,
                      !(NSApp?.isActive ?? false),
                      !self.currentNeedingIds.isEmpty,
                      let activeCenter = self.notificationCenterIfBundled() else {
                    return
                }
                self.postPrivacySafeNotification(
                    center: activeCenter,
                    totalNeedingCount: self.currentNeedingIds.count,
                    targetSessionId: targetSessionId
                )
            }
        }
    }

    private func postPrivacySafeNotification(
        center: UNUserNotificationCenter,
        totalNeedingCount: Int,
        targetSessionId: String?
    ) {
        // HARD PRIVACY INVARIANT: Zero session content, zero tool commands, zero file paths, zero prompts.
        let content = UNMutableNotificationContent()
        content.title = "Superspace"
        content.body = totalNeedingCount <= 1
            ? "An agent needs your approval"
            : "\(totalNeedingCount) agents need your approval"
        content.sound = .default

        let requestId = "superspace.attention.\(UUID().uuidString)"
        if let sid = targetSessionId {
            if sessionIdsByRequestId.count >= 32 {
                sessionIdsByRequestId.removeAll(keepingCapacity: true)
            }
            sessionIdsByRequestId[requestId] = sid
        }

        let request = UNNotificationRequest(identifier: requestId, content: content, trigger: nil)
        hasPostedAnyNotification = true
        center.add(request, withCompletionHandler: nil)
    }
}
