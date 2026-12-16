import Foundation
import CoreFoundation
import CoreGraphics
import CryptoKit

// MARK: - Pure-Value Element Snapshot & Wire Info (Zero AppKit / SwiftUI)

/// Pure-value snapshot of a macOS Accessibility (`AXUIElement`) control at observation time.
///
/// Intentionally excludes live typed `AXValue` text from `name` so typing into a text control
/// never invalidates the snapshot or falsely flags it as stale.
public struct DesktopElementSnapshot: Equatable, Sendable, Codable {
    public let role: String
    public let name: String
    /// `[x, y, width, height]` in global macOS screen points.
    public let frame: [Double]
    public let enabled: Bool
    public let focused: Bool
    public let pid: Int32

    public init(
        role: String,
        name: String,
        frame: [Double],
        enabled: Bool,
        focused: Bool,
        pid: Int32
    ) {
        self.role = role
        self.name = name
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.pid = pid
    }

    public init(
        role: String,
        name: String,
        rect: CGRect,
        enabled: Bool,
        focused: Bool,
        pid: Int32
    ) {
        self.role = role
        self.name = name
        self.frame = [Double(rect.origin.x), Double(rect.origin.y), Double(rect.size.width), Double(rect.size.height)]
        self.enabled = enabled
        self.focused = focused
        self.pid = pid
    }

    public var rect: CGRect {
        guard frame.count == 4 else { return .zero }
        return CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
    }
}

/// Wire representation of a numbered accessible element matching `server/desktopBridge.ts` (`DesktopElementRef`).
public struct DesktopElementInfo: Equatable, Sendable, Codable {
    public let n: Int
    public let role: String
    public let name: String
    public let x: Double
    public let y: Double
    public let w: Double
    public let h: Double
    public let enabled: Bool?
    public let focused: Bool?

    public init(
        n: Int,
        role: String,
        name: String,
        x: Double,
        y: Double,
        w: Double,
        h: Double,
        enabled: Bool? = nil,
        focused: Bool? = nil
    ) {
        self.n = n
        self.role = role
        self.name = name
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.enabled = enabled
        self.focused = focused
    }
}

/// Frame provenance fence returned by every `observe` and post-action `act` call.
/// Matches `shared/types.ts` (`DesktopFrameFence`) verbatim.
public struct DesktopFrameFence: Equatable, Sendable, Codable {
    public let frameId: String
    public let displayTimeMs: Double
    public let deviceId: String
    public let pid: Int32
    public let windowId: UInt32?
    public let axRevision: Int
    public let scaleFactor: Double

    public init(
        frameId: String,
        displayTimeMs: Double,
        deviceId: String,
        pid: Int32,
        windowId: UInt32?,
        axRevision: Int,
        scaleFactor: Double
    ) {
        self.frameId = frameId
        self.displayTimeMs = displayTimeMs
        self.deviceId = deviceId
        self.pid = pid
        self.windowId = windowId
        self.axRevision = axRevision
        self.scaleFactor = scaleFactor
    }
}

// MARK: - Deterministic Reading-Order Numbering & Bounded Diffs

public struct DesktopElementDiffChange: Equatable, Sendable, Codable {
    public let n: Int
    public let role: String
    public let previousName: String
    public let currentName: String
    public let previousEnabled: Bool?
    public let currentEnabled: Bool?
    public let previousFocused: Bool?
    public let currentFocused: Bool?

    public init(
        n: Int,
        role: String,
        previousName: String,
        currentName: String,
        previousEnabled: Bool?,
        currentEnabled: Bool?,
        previousFocused: Bool?,
        currentFocused: Bool?
    ) {
        self.n = n
        self.role = role
        self.previousName = previousName
        self.currentName = currentName
        self.previousEnabled = previousEnabled
        self.currentEnabled = currentEnabled
        self.previousFocused = previousFocused
        self.currentFocused = currentFocused
    }
}

public struct DesktopElementDiff: Equatable, Sendable, Codable {
    public let added: [DesktopElementInfo]
    public let removed: [DesktopElementInfo]
    public let changed: [DesktopElementDiffChange]
    public let totalPrevious: Int
    public let totalCurrent: Int
    public let truncated: Bool

    public var isEmpty: Bool {
        added.isEmpty && removed.isEmpty && changed.isEmpty
    }

    public init(
        added: [DesktopElementInfo],
        removed: [DesktopElementInfo],
        changed: [DesktopElementDiffChange],
        totalPrevious: Int,
        totalCurrent: Int,
        truncated: Bool
    ) {
        self.added = added
        self.removed = removed
        self.changed = changed
        self.totalPrevious = totalPrevious
        self.totalCurrent = totalCurrent
        self.truncated = truncated
    }
}

public struct DesktopElementOrderedResult: Equatable, Sendable {
    public let elements: [DesktopElementInfo]
    /// Parallel array mapping `elements[i]` (1-based `n = i + 1`) back to its index in the input array.
    public let sourceIndices: [Int]

    public init(elements: [DesktopElementInfo], sourceIndices: [Int]) {
        self.elements = elements
        self.sourceIndices = sourceIndices
    }
}

public enum DesktopElementOrdering {
    public static let defaultLimit: Int = 150
    public static let defaultDiffLimit: Int = 40

    private static let actionableRoles: Set<String> = [
        "AXButton",
        "AXPopUpButton",
        "AXMenuButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXSlider",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
        "AXLink",
        "AXMenuItem",
        "AXTab",
        "AXDisclosureTriangle",
        "AXIncrementor",
        "AXSwitch",
        "AXSegmentedControl",
        "AXRow",
        "AXCell",
        "AXOutlineRow",
        "AXLayoutItem",
        "AXToolbarButton",
        "AXColorWell",
        "AXDateField",
        "AXStepper"
    ]

    /// Returns `true` if the AX role represents an interactive/actionable control.
    public static func isActionableRole(_ role: String) -> Bool {
        actionableRoles.contains(role)
    }

    /// Sorting priority group:
    /// - `0`: enabled actionable controls
    /// - `1`: disabled actionable controls
    /// - `2`: static text, images, and non-actionable descriptive elements
    public static func priorityGroup(for snapshot: DesktopElementSnapshot) -> Int {
        guard isActionableRole(snapshot.role) else { return 2 }
        return snapshot.enabled ? 0 : 1
    }

    /// Orders element snapshots deterministically in reading order and assigns 1-based `#1..#limit` refs.
    ///
    /// Sort key: `(group, Int(y / 8), x, originalIndex)`.
    /// Any secure role encountered is forcefully redacted to `"[redacted]"` as defense-in-depth.
    public static func orderWithIndices(
        _ snapshots: [DesktopElementSnapshot],
        limit: Int = defaultLimit
    ) -> DesktopElementOrderedResult {
        let cap = max(0, limit)
        guard cap > 0, !snapshots.isEmpty else {
            return DesktopElementOrderedResult(elements: [], sourceIndices: [])
        }

        struct Indexed {
            let originalIndex: Int
            let snapshot: DesktopElementSnapshot
            let group: Int
            let rowBand: Int
            let x: Double
            let y: Double
            let w: Double
            let h: Double
        }

        var indexed: [Indexed] = []
        indexed.reserveCapacity(snapshots.count)
        for (idx, snap) in snapshots.enumerated() {
            let x = snap.frame.count >= 1 && snap.frame[0].isFinite ? snap.frame[0] : 0
            let y = snap.frame.count >= 2 && snap.frame[1].isFinite ? snap.frame[1] : 0
            let w = snap.frame.count >= 3 && snap.frame[2].isFinite ? max(0, snap.frame[2]) : 0
            let h = snap.frame.count >= 4 && snap.frame[3].isFinite ? max(0, snap.frame[3]) : 0
            indexed.append(Indexed(
                originalIndex: idx,
                snapshot: snap,
                group: priorityGroup(for: snap),
                rowBand: Int(y / 8.0),
                x: x,
                y: y,
                w: w,
                h: h
            ))
        }

        indexed.sort { lhs, rhs in
            if lhs.group != rhs.group { return lhs.group < rhs.group }
            if lhs.rowBand != rhs.rowBand { return lhs.rowBand < rhs.rowBand }
            if lhs.x != rhs.x { return lhs.x < rhs.x }
            return lhs.originalIndex < rhs.originalIndex
        }

        let sliced = indexed.prefix(cap)
        var outElements: [DesktopElementInfo] = []
        var outIndices: [Int] = []
        outElements.reserveCapacity(sliced.count)
        outIndices.reserveCapacity(sliced.count)

        for (offset, item) in sliced.enumerated() {
            let isSecure = DesktopTargetDenylist.isSecureRole(item.snapshot.role)
            let safeName = isSecure ? "[redacted]" : String(item.snapshot.name.prefix(200))
            outElements.append(DesktopElementInfo(
                n: offset + 1,
                role: String(item.snapshot.role.prefix(80)),
                name: safeName,
                x: item.x,
                y: item.y,
                w: item.w,
                h: item.h,
                enabled: item.snapshot.enabled,
                focused: item.snapshot.focused
            ))
            outIndices.append(item.originalIndex)
        }

        return DesktopElementOrderedResult(elements: outElements, sourceIndices: outIndices)
    }

    public static func order(
        _ snapshots: [DesktopElementSnapshot],
        limit: Int = defaultLimit
    ) -> [DesktopElementInfo] {
        orderWithIndices(snapshots, limit: limit).elements
    }

    /// Computes a compact bounded diff between two numbered element tables.
    public static func diff(
        previous: [DesktopElementInfo],
        current: [DesktopElementInfo],
        maxChanges: Int = defaultDiffLimit
    ) -> DesktopElementDiff {
        let budget = max(1, maxChanges)

        // Match elements stably by `(role, name)` bucket (or position when unnamed) first, falling back to `#n`.
        struct Key: Hashable {
            let role: String
            let name: String
            let occurrence: Int
        }

        func bucketed(_ list: [DesktopElementInfo]) -> [(Key, DesktopElementInfo)] {
            var counts: [String: Int] = [:]
            return list.map { el in
                let base = "\(el.role)\u{0}\(el.name)"
                let occ = counts[base, default: 0]
                counts[base] = occ + 1
                return (Key(role: el.role, name: el.name, occurrence: occ), el)
            }
        }

        let prevEntries = bucketed(previous)
        let currEntries = bucketed(current)
        let prevMap = Dictionary(uniqueKeysWithValues: prevEntries)
        let currMap = Dictionary(uniqueKeysWithValues: currEntries)

        var added: [DesktopElementInfo] = []
        var removed: [DesktopElementInfo] = []
        var changed: [DesktopElementDiffChange] = []
        var truncated = false
        var totalEmitted = 0

        for (key, curr) in currEntries {
            if let prev = prevMap[key] {
                let stateChanged = prev.enabled != curr.enabled
                    || prev.focused != curr.focused
                    || abs(prev.x - curr.x) > 1.0
                    || abs(prev.y - curr.y) > 1.0
                    || abs(prev.w - curr.w) > 1.0
                    || abs(prev.h - curr.h) > 1.0
                if stateChanged {
                    if totalEmitted < budget {
                        changed.append(DesktopElementDiffChange(
                            n: curr.n,
                            role: curr.role,
                            previousName: prev.name,
                            currentName: curr.name,
                            previousEnabled: prev.enabled,
                            currentEnabled: curr.enabled,
                            previousFocused: prev.focused,
                            currentFocused: curr.focused
                        ))
                        totalEmitted += 1
                    } else {
                        truncated = true
                    }
                }
            } else {
                if totalEmitted < budget {
                    added.append(curr)
                    totalEmitted += 1
                } else {
                    truncated = true
                }
            }
        }

        for (key, prev) in prevEntries {
            if currMap[key] == nil {
                if totalEmitted < budget {
                    removed.append(prev)
                    totalEmitted += 1
                } else {
                    truncated = true
                }
            }
        }

        return DesktopElementDiff(
            added: added,
            removed: removed,
            changed: changed,
            totalPrevious: previous.count,
            totalCurrent: current.count,
            truncated: truncated
        )
    }
}

// MARK: - Stale-Target Verification (Freefall Pattern)

public enum DesktopElementCheck {
    /// Compares a previously observed element snapshot against a fresh re-read right before acting.
    ///
    /// Returns `nil` if the target is still valid within `tolerancePt` (default `1.0pt`), or a
    /// machine-readable stale reason:
    /// - `"element_gone"`
    /// - `"pid_changed"`
    /// - `"role_changed"`
    /// - `"label_changed"`
    /// - `"frame_changed"`
    public static func changed(
        then: DesktopElementSnapshot,
        now: DesktopElementSnapshot?,
        tolerancePt: Double = 1.0
    ) -> String? {
        guard let now else { return "element_gone" }
        if now.pid != then.pid { return "pid_changed" }
        if now.role != then.role { return "role_changed" }
        if now.name != then.name { return "label_changed" }
        guard then.frame.count == 4, now.frame.count == 4 else { return "frame_changed" }
        let tol = max(0, tolerancePt)
        for i in 0..<4 {
            let a = then.frame[i]
            let b = now.frame[i]
            if !a.isFinite || !b.isFinite || abs(b - a) > tol {
                return "frame_changed"
            }
        }
        return nil
    }
}

// MARK: - Exact `.osPlane`-Safe Self-Immunity Hit-Tester

public enum DesktopSelfImmunity {
    /// Returns `true` when an automated action must be refused to protect Superspace itself.
    ///
    /// Specifically blocks:
    /// - Any action whose `targetPid == ownPid`
    /// - Any screen point falling inside `ambientInteractiveRectsPt` (e.g., floating orb / mini capsule)
    /// - Any screen point falling inside `approvalCardRectsPt` (e.g., `ApprovalCardView` cards)
    /// - Any screen point falling inside `visibleStandardWindowFramePt` (ONLY when Superspace is
    ///   in standard `.window` mode; NEVER the full `.osPlane` `screen.frame`, so apps behind the
    ///   transparent `.osPlane` overlay remain targetable!).
    public static func isPointBlockedBySuperspace(
        pointPt: CGPoint,
        ownPid: Int32,
        targetPid: Int32,
        ambientInteractiveRectsPt: [CGRect],
        approvalCardRectsPt: [CGRect],
        visibleStandardWindowFramePt: CGRect?
    ) -> Bool {
        if targetPid == ownPid || ownPid <= 0 || targetPid <= 0 {
            return true
        }
        for rect in approvalCardRectsPt where !rect.isEmpty && !rect.isNull {
            if rect.contains(pointPt) {
                return true
            }
        }
        for rect in ambientInteractiveRectsPt where !rect.isEmpty && !rect.isNull {
            if rect.contains(pointPt) {
                return true
            }
        }
        if let standardFrame = visibleStandardWindowFramePt,
           !standardFrame.isEmpty && !standardFrame.isNull,
           standardFrame.contains(pointPt) {
            return true
        }
        return false
    }
}

// MARK: - Double-Esc Emergency Interrupt Detector

/// Pure deterministic Double-Esc state machine (450ms default window).
public struct DesktopDoubleEscDetector: Equatable, Sendable {
    public private(set) var lastEscapeTimestampSec: Double?

    public init(lastEscapeTimestampSec: Double? = nil) {
        self.lastEscapeTimestampSec = lastEscapeTimestampSec
    }

    /// Records an Escape keyDown timestamp (monotonic seconds).
    /// Returns `true` when a second Escape arrives within `windowSec` (default `0.45s`), and resets
    /// internal state so a subsequent single press does not re-trigger.
    @discardableResult
    public mutating func recordEscape(at timestampSec: Double, windowSec: Double = 0.45) -> Bool {
        guard timestampSec.isFinite, windowSec > 0 else {
            lastEscapeTimestampSec = nil
            return false
        }
        if let prev = lastEscapeTimestampSec {
            let delta = timestampSec - prev
            if delta >= 0 && delta <= windowSec {
                lastEscapeTimestampSec = nil
                return true
            }
        }
        lastEscapeTimestampSec = timestampSec
        return false
    }

    public mutating func reset() {
        lastEscapeTimestampSec = nil
    }
}

// MARK: - Permanent Non-Interference Target Denylist

/// Pure Swift mirror of `server/desktopGrants.ts` permanent non-interference denylist.
public enum DesktopTargetDenylist {
    public static let deniedBundlesLower: Set<String> = [
        "sh.superspace.app",
        "com.anthropic.claudefordesktop",
        "com.1password.1password",
        "com.1password.safari",
        "com.1password.browser-helper",
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "com.bitwarden.desktop",
        "com.apple.systempreferences",
        "com.apple.appkit.xpc.openandsavepanelservice"
    ]

    public static let deniedBundlePrefixes: [String] = [
        "sh.superspace.",
        "com.1password.",
        "com.apple.security."
    ]

    private static let deniedAppNames: [String: String] = [
        "superspace": "Superspace itself is permanently excluded from desktop control.",
        "claude": "Claude Desktop is permanently excluded under the non-interference invariant.",
        "claude desktop": "Claude Desktop is permanently excluded under the non-interference invariant.",
        "1password": "1Password is permanently excluded from desktop control.",
        "1password 7": "1Password is permanently excluded from desktop control.",
        "1password 8": "1Password is permanently excluded from desktop control.",
        "1password for safari": "1Password is permanently excluded from desktop control.",
        "passwords": "Apple Passwords is permanently excluded from desktop control.",
        "keychain access": "Keychain Access is permanently excluded from desktop control.",
        "bitwarden": "Bitwarden is permanently excluded from desktop control.",
        "system settings": "System Settings is permanently excluded from desktop control.",
        "system preferences": "System Preferences is permanently excluded from desktop control.",
        "open and save panel service": "macOS Powerbox (Open/Save panel) is permanently excluded from desktop control.",
        "powerbox": "macOS Powerbox (Open/Save panel) is permanently excluded from desktop control.",
        "securityagent": "macOS SecurityAgent is permanently excluded from desktop control."
    ]

    private static func stripControlChars(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
        return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeAppName(_ raw: String) -> String {
        var s = stripControlChars(raw).lowercased()
        if s.hasSuffix(".app") {
            s = String(s.dropLast(4))
        }
        let parts = s.split(whereSeparator: { $0.isWhitespace })
        return parts.joined(separator: " ")
    }

    /// Fail-closed denylist check. Returns a human-readable denial reason when blocked, or `nil` when allowed.
    public static func denialReason(bundleId: String?, appName: String?) -> String? {
        if let rawBundle = bundleId {
            let trimmed = stripControlChars(rawBundle)
            if !trimmed.isEmpty {
                let normBundle = trimmed.lowercased()
                if deniedBundlesLower.contains(normBundle) {
                    return "Desktop target \"\(trimmed)\" is permanently excluded from desktop control."
                }
                for prefix in deniedBundlePrefixes where normBundle.hasPrefix(prefix) {
                    return "Desktop target \"\(trimmed)\" is permanently excluded from desktop control."
                }
            }
        }

        if let rawName = appName {
            let trimmed = stripControlChars(rawName)
            if !trimmed.isEmpty {
                let normName = normalizeAppName(trimmed)
                if let exact = deniedAppNames[normName] {
                    return exact
                }
                if normName.hasPrefix("1password ") || normName.contains("openandsavepanel") {
                    return "Desktop target \"\(trimmed)\" is permanently excluded from desktop control."
                }
            }
        }

        return nil
    }

    public static func isDenied(bundleId: String?, appName: String?) -> Bool {
        denialReason(bundleId: bundleId, appName: appName) != nil
    }

    /// Returns `true` if the AX role or subrole represents a password / secure input control.
    public static func isSecureRole(_ role: String?, subrole: String? = nil) -> Bool {
        let combined = [role ?? "", subrole ?? ""].joined(separator: " ").lowercased()
        if combined.contains("axsecuretextfield") || combined.contains("securetext") {
            return true
        }
        if combined.contains("secure") && (combined.contains("text") || combined.contains("password") || combined.contains("field")) {
            return true
        }
        if combined.contains("password") {
            return true
        }
        return false
    }
}

// MARK: - Local Bridge Socket, Host Binding, Scroll Geometry, Cache Key & Checked Integer Parsing

/// Strict `(grantId, frameId)` key binding cached AX elements to both the originating grant and frame.
public struct DesktopElementCacheKey: Hashable, Sendable {
    public let grantId: String
    public let frameId: String

    public init?(grantId: String?, frameId: String?) {
        guard let g = grantId?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty,
              let f = frameId?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty else {
            return nil
        }
        self.grantId = g
        self.frameId = f
    }
}

/// Pure-Swift checked integer and finite-double parsing for JSON bridge payloads.
///
/// Crucially avoids Swift's `raw is Bool` trap on Foundation-bridged `NSNumber` (where `JSONSerialization`
/// numbers `0` and `1` bridge as `Bool` under `is Bool`), using exact `Bool.self` and `CFBooleanGetTypeID()`.
public enum DesktopIntegerParsing {
    /// Returns `true` ONLY for real Swift `Bool` values or `CFBoolean` (`JSONSerialization` `true`/`false`),
    /// returning `false` for JSON numeric `0` and `1`.
    public static func isJSONBoolean(_ raw: Any) -> Bool {
        if type(of: raw) == Bool.self {
            return true
        }
        if let n = raw as? NSNumber {
            return CFGetTypeID(n) == CFBooleanGetTypeID()
        }
        return false
    }

    /// Parses a strictly positive `Int32` PID from an integer JSON value (rejects booleans, floats, `<= 0`, overflow).
    public static func parsePID(_ raw: Any?) -> Int32? {
        guard let int64 = extractExactInt64(raw), int64 > 0 else { return nil }
        return Int32(exactly: int64)
    }

    /// Parses a strictly positive `UInt32` CGWindowID from an integer JSON value (rejects booleans, floats, `<= 0`, overflow).
    public static func parseWindowID(_ raw: Any?) -> UInt32? {
        guard let int64 = extractExactInt64(raw), int64 > 0 else { return nil }
        return UInt32(exactly: int64)
    }

    /// Parses a strictly positive element reference number (`>= 1`).
    public static func parseElementRef(_ raw: Any?) -> Int? {
        guard let int64 = extractExactInt64(raw), int64 >= 1 else { return nil }
        return Int(exactly: int64)
    }

    /// Parses a strict JSON boolean (`true` / `false`), rejecting numeric `0` / `1`.
    public static func parseJSONBoolean(_ raw: Any?) -> Bool? {
        guard let raw, isJSONBoolean(raw) else { return nil }
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        return nil
    }

    /// Parses a finite `Double` from a JSON numeric value (accepting `0` and `1`, rejecting JSON booleans/NaN/Inf).
    public static func parseFiniteDouble(_ raw: Any?) -> Double? {
        guard let raw, !isJSONBoolean(raw) else { return nil }
        if let d = raw as? Double {
            return d.isFinite ? d : nil
        }
        if let i = raw as? Int { return Double(i) }
        if let i64 = raw as? Int64 { return Double(i64) }
        if let i32 = raw as? Int32 { return Double(i32) }
        if let u32 = raw as? UInt32 { return Double(u32) }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func extractExactInt64(_ raw: Any?) -> Int64? {
        guard let raw, !isJSONBoolean(raw) else { return nil }
        if let i = raw as? Int { return Int64(i) }
        if let i64 = raw as? Int64 { return i64 }
        if let i32 = raw as? Int32 { return Int64(i32) }
        if let u32 = raw as? UInt32 { return Int64(u32) }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            guard d.isFinite, d.rounded(.towardZero) == d else { return nil }
            guard d >= Double(Int64.min) && d < Double(Int64.max) else { return nil }
            return Int64(exactly: n)
        }
        return nil
    }
}

// MARK: - Airtight Emergency Suspension State Machine

/// Explicit emergency-stop lifecycle covering both `observe` and `act`.
public enum DesktopEmergencyStopState: Equatable, Sendable {
    case active
    case pendingHostConfirm(stoppedGrantIds: Set<String>)
    case confirmedStopped(stoppedGrantIds: Set<String>)
    case hostStopFailed(stoppedGrantIds: Set<String>)
}

/// Monotonic token binding an in-flight `POST /api/desktop/stop` request to its exact stop generation and host origin.
public struct DesktopEmergencyStopToken: Equatable, Sendable {
    public let stopGen: UInt64
    public let hostOrigin: String

    public init(stopGen: UInt64, hostOrigin: String) {
        self.stopGen = stopGen
        self.hostOrigin = hostOrigin
    }
}

/// Pure, deterministic emergency-stop state machine shared across `observe` and `act`.
///
/// Transitions & invariants:
/// 1. `triggerEmergencyStop(forHostOrigin:)` increments `currentStopGen`, records `currentStopHostOrigin`,
///    permanently blocks all currently seen `grantId`s in `permanentlyBlockedGrantIds`, and transitions to
///    `.pendingHostConfirm` (blocking BOTH `observe` and `act`, even for unseen grants).
/// 2. `recordHostStopResult(ok:stopGen:hostOrigin:)` ignores stale completions whose `stopGen` or normalized
///    `hostOrigin` no longer matches; when matching, `ok == true` transitions `.pendingHostConfirm` OR
///    `.hostStopFailed` -> `.confirmedStopped`, while `ok == false` transitions -> `.hostStopFailed`.
/// 3. While `.confirmedStopped`, a brand-new unseen `grantId` transitions cleanly to `.active`, while
///    any `grantId` in `permanentlyBlockedGrantIds` remains permanently rejected even after returning to `.active`.
/// 4. `resetIfHostSwitched(from:to:)` resets state, clears `permanentlyBlockedGrantIds`, and bumps `currentStopGen`
///    ONLY when the normalized host origin actually changed (never on same-host reconnect).
public struct DesktopEmergencyStopMachine: Equatable, Sendable {
    public private(set) var state: DesktopEmergencyStopState = .active
    public private(set) var seenGrantIds: Set<String> = []
    public private(set) var permanentlyBlockedGrantIds: Set<String> = []
    public private(set) var currentStopGen: UInt64 = 0
    public private(set) var currentStopHostOrigin: String? = nil

    public init() {}

    public var isSuspendedForAllGrants: Bool {
        switch state {
        case .pendingHostConfirm, .hostStopFailed:
            return true
        case .active, .confirmedStopped:
            return false
        }
    }

    private static func normalizeOriginString(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.host != nil {
            return DesktopBridgeHostBinding.normalizedOrigin(url)
        }
        return trimmed.lowercased()
    }

    @discardableResult
    public mutating func triggerEmergencyStop(forHostOrigin hostOrigin: String = "http://localhost:4317") -> DesktopEmergencyStopToken {
        let normOrigin = Self.normalizeOriginString(hostOrigin)
        currentStopGen &+= 1
        currentStopHostOrigin = normOrigin
        permanentlyBlockedGrantIds.formUnion(seenGrantIds)
        state = .pendingHostConfirm(stoppedGrantIds: permanentlyBlockedGrantIds)
        return DesktopEmergencyStopToken(stopGen: currentStopGen, hostOrigin: normOrigin)
    }

    /// Applies a `POST /api/desktop/stop` completion ONLY if `(stopGen, hostOrigin)` matches the latest stop.
    /// Returns `true` if applied, or `false` if ignored as stale/out-of-order/wrong-host.
    @discardableResult
    public mutating func recordHostStopResult(ok: Bool, stopGen: UInt64, hostOrigin: String) -> Bool {
        let normOrigin = Self.normalizeOriginString(hostOrigin)
        guard stopGen == currentStopGen,
              let expectedOrigin = currentStopHostOrigin,
              normOrigin == expectedOrigin else {
            return false
        }
        permanentlyBlockedGrantIds.formUnion(seenGrantIds)
        if ok {
            switch state {
            case .pendingHostConfirm, .hostStopFailed, .confirmedStopped:
                state = .confirmedStopped(stoppedGrantIds: permanentlyBlockedGrantIds)
            case .active:
                break
            }
        } else {
            state = .hostStopFailed(stoppedGrantIds: permanentlyBlockedGrantIds)
        }
        return true
    }

    /// Evaluates whether `grantId` may proceed for `observe` or `act`, updating state & seen grants atomically.
    /// Returns `nil` when allowed, or a human-readable rejection message when blocked.
    public mutating func checkAndTrackGrant(_ grantId: String) -> String? {
        if permanentlyBlockedGrantIds.contains(grantId) {
            return "Grant \(grantId) was permanently revoked by human emergency stop."
        }
        switch state {
        case .pendingHostConfirm:
            return "Desktop control is paused while awaiting host emergency stop confirmation."
        case .hostStopFailed:
            return "Desktop control remains suspended locally because host emergency stop confirmation failed."
        case .confirmedStopped(let stopped):
            if stopped.contains(grantId) || seenGrantIds.contains(grantId) {
                permanentlyBlockedGrantIds.insert(grantId)
                return "Grant \(grantId) was revoked by human emergency stop."
            }
            seenGrantIds.insert(grantId)
            state = .active
            return nil
        case .active:
            seenGrantIds.insert(grantId)
            return nil
        }
    }

    /// Non-mutating check used immediately before dispatching AX or CGEvent mutations.
    public func isGrantBlocked(_ grantId: String) -> Bool {
        if permanentlyBlockedGrantIds.contains(grantId) {
            return true
        }
        switch state {
        case .pendingHostConfirm, .hostStopFailed:
            return true
        case .confirmedStopped(let stopped):
            return stopped.contains(grantId) || seenGrantIds.contains(grantId)
        case .active:
            return false
        }
    }

    /// Resets suspension state ONLY when the normalized host origin actually switched to a different host
    /// (never on a same-host reconnect), bumping `currentStopGen` so delayed stop completions from the
    /// previous host are ignored.
    @discardableResult
    public mutating func resetIfHostSwitched(from previousURL: URL?, to newURL: URL?) -> Bool {
        guard let prev = previousURL.map(DesktopBridgeHostBinding.normalizedOrigin),
              let next = newURL.map(DesktopBridgeHostBinding.normalizedOrigin),
              prev != next else {
            return false
        }
        currentStopGen &+= 1
        currentStopHostOrigin = nil
        state = .active
        seenGrantIds.removeAll()
        permanentlyBlockedGrantIds.removeAll()
        return true
    }
}

/// Converts window-local scroll coordinates (as specified by `server/agentTools.ts`) to global Quartz screen points.
public enum DesktopScrollGeometry {
    /// Converts optional window-local `(localX, localY)` points to global Quartz screen coordinates.
    /// - When both `localX` and `localY` are `nil`, returns the center of `windowFrame`.
    /// - When both are provided, requires `0 <= localX <= windowFrame.width` and `0 <= localY <= windowFrame.height`
    ///   and returns `CGPoint(x: windowFrame.origin.x + localX, y: windowFrame.origin.y + localY)`.
    /// - Returns `nil` if `windowFrame` is empty, only one coordinate is provided, or the point lies outside the window.
    public static func windowLocalToGlobal(
        localX: Double?,
        localY: Double?,
        windowFrame: CGRect
    ) -> CGPoint? {
        guard !windowFrame.isNull, !windowFrame.isEmpty, windowFrame.width > 0, windowFrame.height > 0 else {
            return nil
        }
        if localX == nil && localY == nil {
            return CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        }
        guard let lx = localX, let ly = localY, lx.isFinite, ly.isFinite else {
            return nil
        }
        guard lx >= 0, ly >= 0, lx <= Double(windowFrame.width), ly <= Double(windowFrame.height) else {
            return nil
        }
        return CGPoint(
            x: windowFrame.origin.x + CGFloat(lx),
            y: windowFrame.origin.y + CGFloat(ly)
        )
    }
}

/// Strict host-to-local-socket binding policy matching `server/stateDir.ts` and `server/desktopBridge.ts`.
public enum DesktopBridgeHostBinding {
    public static let defaultProductionPort: Int = 4317

    /// Normalizes scheme + lowercase host + effective port (defaulting `http` -> 80, `https` -> 443).
    public static func normalizedOrigin(_ url: URL) -> String {
        let scheme = (url.scheme ?? "http").lowercased()
        let host = (url.host ?? "").lowercased()
        let port = effectivePort(url)
        return "\(scheme)://\(host):\(port)"
    }

    /// Returns the URL's explicit port, or standard scheme default (`443` for https, `80` for http).
    /// Missing port on `http://localhost` resolves to `80`, NEVER `4317`!
    public static func effectivePort(_ url: URL) -> Int {
        if let explicit = url.port {
            return explicit
        }
        return (url.scheme?.lowercased() == "https") ? 443 : 80
    }

    /// Returns `true` ONLY when `url` targets a loopback address (`localhost`, `127.0.0.1`, `::1`).
    public static func isLoopbackHost(_ url: URL) -> Bool {
        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines), !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.lowercased()
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// Resolves allowed local Host `stateDir` candidates for `hostURL`.
    ///
    /// Security invariants:
    /// - ALWAYS refuses non-loopback / remote Tailscale hosts (even when `explicitStateDir` is set).
    /// - Only explicit `:4317` is treated as the production port (`http://localhost` without port is port `80`).
    /// - NEVER falls back from a non-4317 port to the production `Superspace` directory!
    public static func candidateStateDirs(
        hostURL: URL,
        explicitStateDir: String?,
        appSupportDir: String
    ) -> [String] {
        guard isLoopbackHost(hostURL) else {
            return []
        }
        if let explicit = explicitStateDir?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return [explicit]
        }

        let appSupportURL = URL(fileURLWithPath: appSupportDir, isDirectory: true)
        let port = effectivePort(hostURL)
        let devDir = appSupportURL
            .appendingPathComponent("Superspace Dev", isDirectory: true)
            .appendingPathComponent("port-\(port)", isDirectory: true)
            .path

        if port != defaultProductionPort {
            // Strict isolation: dev / non-4317 port MUST NEVER fall back to production LaunchAgent stateDir.
            return [devDir]
        }

        let prodDir = appSupportURL
            .appendingPathComponent("Superspace", isDirectory: true)
            .path
        return [prodDir, devDir]
    }
}

public enum DesktopBridgePaths {
    public static let maxSocketPathBytes: Int = 96

    public static func tokenPath(stateDir: String) -> String {
        URL(fileURLWithPath: stateDir, isDirectory: true)
            .appendingPathComponent("desktop-exec.token")
            .path
    }

    /// Mirrors `server/desktopBridge.ts:desktopExecSocketPath` verbatim:
    /// - Joins `stateDir` with `desktop-exec.sock` when `<= 96` UTF-8 bytes.
    /// - Otherwise hashes the supplied `stateDir` string **verbatim** (preserving any trailing slash,
    ///   matching Node's `createHash('sha1').update(stateDir)`).
    public static func socketPath(stateDir: String, tmpdirOverride: String? = nil) -> String {
        let direct = URL(fileURLWithPath: stateDir, isDirectory: true)
            .appendingPathComponent("desktop-exec.sock")
            .path
        if direct.utf8.count <= maxSocketPathBytes {
            return direct
        }
        let digest = Insecure.SHA1.hash(data: Data(stateDir.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let hash12 = String(hex.prefix(12))
        let rawTmp = tmpdirOverride ?? ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        let cleanTmp = rawTmp.hasSuffix("/") && rawTmp.count > 1 ? String(rawTmp.dropLast()) : rawTmp
        let inTmpdir = URL(fileURLWithPath: cleanTmp, isDirectory: true)
            .appendingPathComponent("ss-d-\(hash12)", isDirectory: true)
            .appendingPathComponent("exec.sock")
            .path
        if inTmpdir.utf8.count <= maxSocketPathBytes {
            return inTmpdir
        }
        return "/tmp/ss-d-\(hash12)/exec.sock"
    }

    /// Validates a 64-lowercase-hex bridge auth token.
    public static func isValidHexToken(_ raw: String) -> Bool {
        guard raw.utf8.count == 64 else { return false }
        for b in raw.utf8 {
            let isDigit = (b >= 0x30 && b <= 0x39)
            let isHexLower = (b >= 0x61 && b <= 0x66)
            if !isDigit && !isHexLower { return false }
        }
        return true
    }
}

// MARK: - Synthetic Typing Guard (Double-Space Period Substitution & Length/NUL Safety)

public enum DesktopTypingValidationError: Error, Equatable, Sendable {
    case empty
    case containsNullByte
    case exceedsMaxLength(Int, limit: Int)
}

/// Pure-Swift typing sanitizer preventing macOS's double-space auto-period substitution,
/// rejecting NUL bytes, enforcing the 500-character limit, and keeping every chunk safely
/// within Quartz's 20 UTF-16 code-unit `CGEventKeyboardSetUnicodeString` bound.
public enum DesktopPeriodSubstitutionGuard {
    public static let maxCharacters: Int = 500
    public static let maxChunkUTF16Units: Int = 16

    /// Validates `text` and splits it into lossless unicode chunks where NO chunk contains
    /// consecutive ASCII spaces (`"  "`) and every chunk fits within `maxChunkUTF16Units`.
    public static func validatedChunksForUnicodeTyping(_ text: String) throws -> [String] {
        guard !text.isEmpty else {
            throw DesktopTypingValidationError.empty
        }
        if text.unicodeScalars.contains(where: { $0.value == 0 }) {
            throw DesktopTypingValidationError.containsNullByte
        }
        let charCount = text.count
        if charCount > maxCharacters {
            throw DesktopTypingValidationError.exceedsMaxLength(charCount, limit: maxCharacters)
        }

        var chunks: [String] = []
        var current = ""
        var currentUTF16 = 0
        var previousWasSpace = false

        for ch in text {
            let chUTF16 = ch.utf16.count
            let isSpace = (ch == " ")

            // Split consecutive spaces across separate chunks so `"  "` never appears in a single
            // synthetic keyboard event and callers can insert a period-substitution-safe gap.
            if isSpace && previousWasSpace {
                if !current.isEmpty {
                    chunks.append(current)
                    current = ""
                    currentUTF16 = 0
                }
                chunks.append(" ")
                previousWasSpace = true
                continue
            }

            if currentUTF16 > 0 && currentUTF16 + chUTF16 > maxChunkUTF16Units {
                chunks.append(current)
                current = ""
                currentUTF16 = 0
            }

            if chUTF16 > maxChunkUTF16Units {
                // Single oversized extended grapheme cluster (e.g. long combining-mark sequence):
                // split along atomic Unicode.Scalar boundaries so every chunk stays <= 16 UTF-16
                // units and NEVER splits a UTF-16 surrogate pair!
                for scalar in ch.unicodeScalars {
                    let scalarUTF16 = scalar.utf16.count
                    if currentUTF16 > 0 && currentUTF16 + scalarUTF16 > maxChunkUTF16Units {
                        chunks.append(current)
                        current = ""
                        currentUTF16 = 0
                    }
                    current.unicodeScalars.append(scalar)
                    currentUTF16 += scalarUTF16
                }
                previousWasSpace = false
                continue
            }

            current.append(ch)
            currentUTF16 += chUTF16
            previousWasSpace = isSpace
        }

        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    /// Convenience non-throwing wrapper returning `[]` when input is empty, contains NUL bytes,
    /// or exceeds `maxCharacters` (500).
    public static func chunkTextForUnicodeTyping(_ text: String) -> [String] {
        (try? validatedChunksForUnicodeTyping(text)) ?? []
    }
}

// MARK: - Strict Tier-0 Read-Only Scripting Allowlist

/// Strictly enumerated Tier-0 read-only AppleEvents operations.
/// Arbitrary AppleScript or dynamic string interpolation is NEVER permitted.
public enum DesktopScriptingOp: String, CaseIterable, Equatable, Sendable, Codable {
    case finderSelection = "finder_selection"
    case safariCurrentTab = "safari_current_tab"
    case notesList = "notes_list"
    case calendarToday = "calendar_today"

    public var requiredBundleId: String {
        switch self {
        case .finderSelection: return "com.apple.finder"
        case .safariCurrentTab: return "com.apple.Safari"
        case .notesList: return "com.apple.Notes"
        case .calendarToday: return "com.apple.iCal"
        }
    }
}

public enum DesktopScriptingValidationResult: Equatable, Sendable {
    case allowed(DesktopScriptingOp)
    case rejected(code: String, message: String)
}

/// Structured output matching `server/desktopBridge.ts` (`scriptingOutput`):
/// - `string[]` for `finder_selection`, `notes_list`, `calendar_today`
/// - `{ title: string, url: string }` for `safari_current_tab`
public enum DesktopScriptingOutput: Equatable, Sendable {
    case list([String])
    case safariTab(title: String, url: String)

    public var wireValue: Any {
        switch self {
        case .list(let items):
            return items
        case .safariTab(let title, let url):
            return ["title": title, "url": url]
        }
    }
}

/// Fail-closed allowlist validating both the exact Tier-0 scripting op and the granted app's bundle ID.
public enum DesktopScriptingAllowlist {
    public static let maxOutputChars: Int = 8_192
    public static let maxItems: Int = 50

    public static func validate(op: String?, grantedBundleId: String?) -> DesktopScriptingValidationResult {
        guard let rawOp = op?.trimmingCharacters(in: .whitespacesAndNewlines), !rawOp.isEmpty,
              let allowedOp = DesktopScriptingOp(rawValue: rawOp) else {
            return .rejected(
                code: "scripting_op_denied",
                message: "Scripting operation is not on the strict Tier-0 read-only allowlist."
            )
        }

        guard let rawBundle = grantedBundleId?.trimmingCharacters(in: .whitespacesAndNewlines), !rawBundle.isEmpty else {
            return .rejected(
                code: "scripting_bundle_missing",
                message: "Scripting operation \"\(allowedOp.rawValue)\" requires an explicit granted bundleId."
            )
        }

        if let denial = DesktopTargetDenylist.denialReason(bundleId: rawBundle, appName: nil) {
            return .rejected(code: "target_denied", message: denial)
        }

        guard rawBundle.lowercased() == allowedOp.requiredBundleId.lowercased() else {
            return .rejected(
                code: "scripting_bundle_mismatch",
                message: "Scripting operation \"\(allowedOp.rawValue)\" is only permitted for \(allowedOp.requiredBundleId), not \(rawBundle)."
            )
        }

        return .allowed(allowedOp)
    }

    /// Formats bounded stdout from an allowlisted Tier-0 AppleEvents template into the exact
    /// JSON-friendly `scriptingOutput` wire shape expected by `server/desktopBridge.ts`.
    public static func formatBoundedOutput(
        op: DesktopScriptingOp,
        rawStdout: String,
        maxChars: Int = maxOutputChars,
        maxItems: Int = maxItems
    ) -> DesktopScriptingOutput {
        let bounded = rawStdout.count > maxChars ? String(rawStdout.prefix(maxChars)) : rawStdout
        switch op {
        case .safariCurrentTab:
            let firstLine = bounded
                .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                .first
                .map(String.init) ?? ""
            if let tabIdx = firstLine.firstIndex(of: "\t") {
                let title = String(firstLine[..<tabIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let url = String(firstLine[firstLine.index(after: tabIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return .safariTab(title: title, url: url)
            }
            let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
            return .safariTab(title: trimmed, url: "")

        case .finderSelection, .notesList, .calendarToday:
            let lines = bounded
                .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return .list(Array(lines.prefix(max(0, maxItems))))
        }
    }
}
