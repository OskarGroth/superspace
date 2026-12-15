import Foundation
import CoreGraphics

// MARK: - Guide Posture Visual Callout Layer (Pure Swift — Zero AppKit / SwiftUI)

/// Visual overlay primitives for Embodied Desktop `guide` posture.
/// Matches `DESKTOP_CALLOUT_KINDS` in `shared/types.ts` verbatim.
public enum DesktopCalloutKind: String, Equatable, Sendable, Codable, CaseIterable {
    case ring = "ring"
    case arrow = "arrow"
    case label = "label"
    case ghostCursor = "ghost_cursor"

    public init?(wireValue: String) {
        let trimmed = wireValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = DesktopCalloutKind(rawValue: trimmed) {
            self = exact
            return
        }
        if trimmed == "ghostCursor" {
            self = .ghostCursor
            return
        }
        return nil
    }
}

/// Pure-value visual callout anchored in global Quartz top-left screen points.
public struct DesktopCalloutItem: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let kind: DesktopCalloutKind
    public let globalRectPt: CGRect
    public let label: String?
    public let createdAtSec: Double
    public let ttlSec: Double

    public init(
        id: String,
        kind: DesktopCalloutKind,
        globalRectPt: CGRect,
        label: String? = nil,
        createdAtSec: Double,
        ttlSec: Double = DesktopCalloutState.defaultTTLSec
    ) {
        self.id = id
        self.kind = kind
        self.globalRectPt = globalRectPt
        self.label = Self.sanitizeLabel(label)
        self.createdAtSec = createdAtSec
        self.ttlSec = Self.clampTTL(ttlSec)
    }

    public var expiresAtSec: Double {
        createdAtSec + ttlSec
    }

    public func isExpired(at nowSec: Double) -> Bool {
        guard nowSec.isFinite, createdAtSec.isFinite, ttlSec.isFinite else { return true }
        return nowSec >= createdAtSec + ttlSec
    }

    public static func sanitizeLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return nil }
        return String(singleLine.prefix(DesktopCalloutState.maxLabelChars))
    }

    public static func clampTTL(_ raw: Double) -> Double {
        guard raw.isFinite else { return DesktopCalloutState.defaultTTLSec }
        return max(DesktopCalloutState.minTTLSec, min(DesktopCalloutState.maxTTLSec, raw))
    }
}

/// Pure, bounded state store for active `guide` posture visual callouts.
///
/// Invariants:
/// - Bounded to at most `maxActiveCallouts` (12) active items (oldest evicted FIFO on overflow).
/// - Converts window-local `(x, y, w, h)` coordinates to global Quartz screen rects via `DesktopScrollGeometry`.
/// - Prunes expired callouts deterministically and supports 1-click / `Esc` `dismissAll()`.
public struct DesktopCalloutState: Equatable, Sendable {
    public static let maxActiveCallouts: Int = 12
    public static let defaultTTLSec: Double = 6.0
    public static let minTTLSec: Double = 0.5
    public static let maxTTLSec: Double = 30.0
    public static let maxLabelChars: Int = 120
    public static let defaultSizePt: CGFloat = 44.0

    public private(set) var items: [DesktopCalloutItem] = []

    public init(items: [DesktopCalloutItem] = []) {
        self.items = Array(items.suffix(Self.maxActiveCallouts))
    }

    public var isEmpty: Bool {
        items.isEmpty
    }

    /// Converts window-local `(x, y, optional w, optional h)` points into a global Quartz screen `CGRect`.
    /// Rejects non-finite coordinates, points outside `windowFrame`, or explicit dimensions `<= 0`.
    public static func windowLocalRectToGlobal(
        x: Double,
        y: Double,
        w: Double?,
        h: Double?,
        windowFrame: CGRect,
        defaultSizePt: CGFloat = DesktopCalloutState.defaultSizePt
    ) -> CGRect? {
        guard let globalOrigin = DesktopScrollGeometry.windowLocalToGlobal(
            localX: x,
            localY: y,
            windowFrame: windowFrame
        ) else {
            return nil
        }

        let remainingW = max(0, windowFrame.width - CGFloat(x))
        let remainingH = max(0, windowFrame.height - CGFloat(y))

        let resolvedW: CGFloat
        if let w {
            guard w.isFinite, w >= 1.0 else { return nil }
            resolvedW = min(remainingW, CGFloat(w))
        } else {
            resolvedW = min(remainingW, max(1.0, defaultSizePt))
        }

        let resolvedH: CGFloat
        if let h {
            guard h.isFinite, h >= 1.0 else { return nil }
            resolvedH = min(remainingH, CGFloat(h))
        } else {
            resolvedH = min(remainingH, max(1.0, defaultSizePt))
        }

        return CGRect(
            x: globalOrigin.x,
            y: globalOrigin.y,
            width: resolvedW,
            height: resolvedH
        )
    }

    /// Validates canonical global Quartz `(x, y, optional w, optional h)` points against `boundingFrame`
    /// (supporting negative secondary-display Quartz coordinates!) without adding `boundingFrame.origin`.
    public static func globalRect(
        x: Double,
        y: Double,
        w: Double?,
        h: Double?,
        boundingFrame: CGRect,
        edgeTolerancePt: CGFloat = DesktopScrollGeometry.defaultWindowEdgeTolerancePt,
        defaultSizePt: CGFloat = DesktopCalloutState.defaultSizePt
    ) -> CGRect? {
        guard let globalOrigin = DesktopScrollGeometry.resolveGlobalPoint(
            x: x,
            y: y,
            windowFrame: boundingFrame,
            edgeTolerancePt: edgeTolerancePt
        ) else {
            return nil
        }

        let tol = edgeTolerancePt.isFinite ? max(0, edgeTolerancePt) : 0
        let remainingW = max(1.0, (boundingFrame.maxX + tol) - globalOrigin.x)
        let remainingH = max(1.0, (boundingFrame.maxY + tol) - globalOrigin.y)

        let resolvedW: CGFloat
        if let w {
            guard w.isFinite, w >= 1.0 else { return nil }
            resolvedW = min(remainingW, CGFloat(w))
        } else {
            resolvedW = min(remainingW, max(1.0, defaultSizePt))
        }

        let resolvedH: CGFloat
        if let h {
            guard h.isFinite, h >= 1.0 else { return nil }
            resolvedH = min(remainingH, CGFloat(h))
        } else {
            resolvedH = min(remainingH, max(1.0, defaultSizePt))
        }

        return CGRect(
            x: globalOrigin.x,
            y: globalOrigin.y,
            width: resolvedW,
            height: resolvedH
        )
    }

    /// Convenience helper validating canonical global Quartz `(x, y, w, h)` against `boundingFrame` and upserting.
    @discardableResult
    public mutating func addGlobalCallout(
        id: String = "callout-\(UUID().uuidString.lowercased().prefix(8))",
        kind: DesktopCalloutKind,
        x: Double,
        y: Double,
        w: Double? = nil,
        h: Double? = nil,
        boundingFrame: CGRect,
        edgeTolerancePt: CGFloat = DesktopScrollGeometry.defaultWindowEdgeTolerancePt,
        label: String? = nil,
        nowSec: Double,
        ttlSec: Double = DesktopCalloutState.defaultTTLSec
    ) -> DesktopCalloutItem? {
        guard let resolvedRect = Self.globalRect(
            x: x,
            y: y,
            w: w,
            h: h,
            boundingFrame: boundingFrame,
            edgeTolerancePt: edgeTolerancePt
        ) else {
            return nil
        }

        let item = DesktopCalloutItem(
            id: id,
            kind: kind,
            globalRectPt: resolvedRect,
            label: label,
            createdAtSec: nowSec,
            ttlSec: ttlSec
        )
        return upsert(item, nowSec: nowSec)
    }

    /// Adds or updates a callout item, pruning expired items first and enforcing the 12-item cap.
    @discardableResult
    public mutating func upsert(_ item: DesktopCalloutItem, nowSec: Double) -> DesktopCalloutItem {
        _ = pruneExpired(at: nowSec)

        let sanitized = DesktopCalloutItem(
            id: item.id,
            kind: item.kind,
            globalRectPt: item.globalRectPt,
            label: item.label,
            createdAtSec: item.createdAtSec.isFinite ? item.createdAtSec : nowSec,
            ttlSec: item.ttlSec
        )

        if let existingIdx = items.firstIndex(where: { $0.id == sanitized.id }) {
            items.remove(at: existingIdx)
        }
        items.append(sanitized)

        while items.count > Self.maxActiveCallouts {
            items.removeFirst()
        }
        return sanitized
    }

    /// Convenience helper converting window-local `(x, y, w, h)` via `DesktopScrollGeometry` and upserting.
    @discardableResult
    public mutating func addWindowLocalCallout(
        id: String = "callout-\(UUID().uuidString.lowercased().prefix(8))",
        kind: DesktopCalloutKind,
        x: Double,
        y: Double,
        w: Double? = nil,
        h: Double? = nil,
        windowFrame: CGRect,
        label: String? = nil,
        nowSec: Double,
        ttlSec: Double = DesktopCalloutState.defaultTTLSec
    ) -> DesktopCalloutItem? {
        guard let globalRect = Self.windowLocalRectToGlobal(
            x: x,
            y: y,
            w: w,
            h: h,
            windowFrame: windowFrame
        ) else {
            return nil
        }

        let item = DesktopCalloutItem(
            id: id,
            kind: kind,
            globalRectPt: globalRect,
            label: label,
            createdAtSec: nowSec,
            ttlSec: ttlSec
        )
        return upsert(item, nowSec: nowSec)
    }

    /// Removes all callouts expired at `nowSec`. Returns `true` if any callout was pruned.
    @discardableResult
    public mutating func pruneExpired(at nowSec: Double) -> Bool {
        let before = items.count
        items.removeAll { $0.isExpired(at: nowSec) }
        return items.count != before
    }

    /// Immediately clears all active callouts (1-click / `Esc` / Double-Esc emergency stop).
    public mutating func dismissAll() {
        items.removeAll()
    }
}
