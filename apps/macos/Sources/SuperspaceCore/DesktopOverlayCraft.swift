import Foundation
import CoreGraphics
import simd

// MARK: - Embodied Desktop 120Hz Overlay & Sidecar Craft Math (Pure Swift — Zero AppKit / SwiftUI / Vision)

// MARK: 1. Multi-Screen Coordinate Space & Per-Screen Culling (`DesktopScreenDescriptor`, `DesktopScreenSpace`)

/// Pure-value description of one macOS display (`NSScreen`) for per-screen `NSPanel` geometry,
/// mixed-DPI `backingScaleFactor` tracking, and Quartz ↔ AppKit ↔ local transforms.
public struct DesktopScreenDescriptor: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    /// Full display frame in global AppKit bottom-left screen points (`NSScreen.frame`).
    public let appKitFrame: CGRect
    /// Visible display frame excluding menu bar & Dock (`NSScreen.visibleFrame`).
    public let appKitVisibleFrame: CGRect
    /// Native display backing scale factor (`1.0` non-Retina, `2.0` Retina, etc.).
    public let backingScaleFactor: CGFloat
    /// `true` when this display holds the primary origin `(0, 0)` in AppKit coordinates.
    public let isPrimary: Bool

    public init(
        id: String,
        appKitFrame: CGRect,
        appKitVisibleFrame: CGRect? = nil,
        backingScaleFactor: CGFloat = 2.0,
        isPrimary: Bool? = nil
    ) {
        self.id = id
        self.appKitFrame = Self.sanitizeRect(appKitFrame)
        self.appKitVisibleFrame = Self.sanitizeRect(appKitVisibleFrame ?? appKitFrame)
        if backingScaleFactor.isFinite && backingScaleFactor > 0 {
            self.backingScaleFactor = backingScaleFactor
        } else {
            self.backingScaleFactor = 2.0
        }
        self.isPrimary = isPrimary ?? (abs(self.appKitFrame.origin.x) < 0.5 && abs(self.appKitFrame.origin.y) < 0.5)
    }

    private static func sanitizeRect(_ r: CGRect) -> CGRect {
        guard r.origin.x.isFinite, r.origin.y.isFinite, r.size.width.isFinite, r.size.height.isFinite else {
            return .zero
        }
        return CGRect(x: r.origin.x, y: r.origin.y, width: max(0, r.size.width), height: max(0, r.size.height))
    }
}

/// Pure multi-display geometry engine solving macOS "Displays have separate Spaces" per-screen `NSPanel`
/// placement, negative left/top secondary displays, and mixed Retina (`2.0`) / non-Retina (`1.0`) DPI.
///
/// Coordinate conventions:
/// - **Global Quartz (`CGEvent` / `AX` / `CGWindowList`)**: origin `(0, 0)` at top-left of the primary
///   display, `+Y` downward. Secondary displays above primary have `y < 0`; left of primary have `x < 0`.
/// - **Global AppKit (`NSScreen` / `NSWindow`)**: origin `(0, 0)` at bottom-left of the primary display,
///   `+Y` upward.
/// - **Per-Screen Flipped Local**: origin `(0, 0)` at top-left of that screen's own `NSPanel`, `+Y` downward.
/// - **Per-Screen Non-Flipped Local (AppKit / Metal bottom-up)**: origin `(0, 0)` at bottom-left of that
///   screen's own `NSPanel`, `+Y` upward.
public struct DesktopScreenSpace: Equatable, Sendable {
    public let screens: [DesktopScreenDescriptor]
    public let primaryScreen: DesktopScreenDescriptor?
    public let primaryHeight: CGFloat

    public init(screens: [DesktopScreenDescriptor]) {
        self.screens = screens
        let primary = screens.first(where: { $0.isPrimary })
            ?? screens.first(where: { abs($0.appKitFrame.origin.x) < 0.5 && abs($0.appKitFrame.origin.y) < 0.5 })
            ?? screens.first
        self.primaryScreen = primary
        self.primaryHeight = primary?.appKitFrame.height ?? 0
    }

    // MARK: Global Quartz ↔ Global AppKit

    /// Converts a global Quartz top-left point to global AppKit bottom-left screen coordinates.
    public func quartzPointToAppKit(_ quartzPt: CGPoint) -> CGPoint {
        guard quartzPt.x.isFinite, quartzPt.y.isFinite else { return .zero }
        return CGPoint(x: quartzPt.x, y: primaryHeight - quartzPt.y)
    }

    /// Converts a global AppKit bottom-left point to global Quartz top-left screen coordinates.
    public func appKitPointToQuartz(_ appKitPt: CGPoint) -> CGPoint {
        guard appKitPt.x.isFinite, appKitPt.y.isFinite else { return .zero }
        return CGPoint(x: appKitPt.x, y: primaryHeight - appKitPt.y)
    }

    /// Converts a global Quartz top-left rect to global AppKit bottom-left coordinates.
    public func quartzRectToAppKit(_ quartzRect: CGRect) -> CGRect {
        guard quartzRect.origin.x.isFinite, quartzRect.origin.y.isFinite,
              quartzRect.size.width.isFinite, quartzRect.size.height.isFinite else {
            return .zero
        }
        let w = max(0, quartzRect.size.width)
        let h = max(0, quartzRect.size.height)
        return CGRect(
            x: quartzRect.origin.x,
            y: primaryHeight - quartzRect.origin.y - h,
            width: w,
            height: h
        )
    }

    /// Converts a global AppKit bottom-left rect to global Quartz top-left coordinates.
    public func appKitRectToQuartz(_ appKitRect: CGRect) -> CGRect {
        guard appKitRect.origin.x.isFinite, appKitRect.origin.y.isFinite,
              appKitRect.size.width.isFinite, appKitRect.size.height.isFinite else {
            return .zero
        }
        let w = max(0, appKitRect.size.width)
        let h = max(0, appKitRect.size.height)
        return CGRect(
            x: appKitRect.origin.x,
            y: primaryHeight - (appKitRect.origin.y + h),
            width: w,
            height: h
        )
    }

    /// Returns a display's full frame in global Quartz top-left coordinates.
    public func quartzFrame(for screen: DesktopScreenDescriptor) -> CGRect {
        appKitRectToQuartz(screen.appKitFrame)
    }

    // MARK: Global Quartz ↔ Per-Screen Local

    /// Converts a global Quartz top-left point into a specific screen's flipped local coordinates
    /// (`(0, 0)` at that screen's top-left corner, `+Y` downward).
    public func quartzPointToScreenLocalFlipped(_ quartzPt: CGPoint, on screen: DesktopScreenDescriptor) -> CGPoint {
        let qFrame = quartzFrame(for: screen)
        return CGPoint(x: quartzPt.x - qFrame.minX, y: quartzPt.y - qFrame.minY)
    }

    /// Converts a screen's flipped local point (`(0, 0)` at top-left, `+Y` downward) into global Quartz coordinates.
    public func screenLocalFlippedToQuartz(_ localPt: CGPoint, on screen: DesktopScreenDescriptor) -> CGPoint {
        let qFrame = quartzFrame(for: screen)
        return CGPoint(x: localPt.x + qFrame.minX, y: localPt.y + qFrame.minY)
    }

    /// Converts a global Quartz top-left rect into a specific screen's flipped local coordinates.
    public func quartzRectToScreenLocalFlipped(_ quartzRect: CGRect, on screen: DesktopScreenDescriptor) -> CGRect {
        let qFrame = quartzFrame(for: screen)
        return CGRect(
            x: quartzRect.origin.x - qFrame.minX,
            y: quartzRect.origin.y - qFrame.minY,
            width: quartzRect.width,
            height: quartzRect.height
        )
    }

    /// Converts a global Quartz top-left point into a specific screen's non-flipped AppKit local coordinates
    /// (`(0, 0)` at bottom-left, `+Y` upward).
    public func quartzPointToScreenLocalAppKit(_ quartzPt: CGPoint, on screen: DesktopScreenDescriptor) -> CGPoint {
        let appKitPt = quartzPointToAppKit(quartzPt)
        return CGPoint(
            x: appKitPt.x - screen.appKitFrame.minX,
            y: appKitPt.y - screen.appKitFrame.minY
        )
    }

    // MARK: Screen Resolution, Culling & Backing Scale

    /// Finds the screen containing `globalQuartzPt` (or the nearest screen if slightly outside all bounds).
    public func screenContaining(globalQuartzPt: CGPoint) -> DesktopScreenDescriptor? {
        guard globalQuartzPt.x.isFinite, globalQuartzPt.y.isFinite, !screens.isEmpty else {
            return primaryScreen
        }
        // 1. Strict half-open containment `[minX, maxX) x [minY, maxY)`
        for s in screens {
            let qf = quartzFrame(for: s)
            if globalQuartzPt.x >= qf.minX && globalQuartzPt.x < qf.maxX &&
               globalQuartzPt.y >= qf.minY && globalQuartzPt.y < qf.maxY {
                return s
            }
        }
        // 2. Inclusive edge containment `[minX, maxX] x [minY, maxY]`
        for s in screens {
            let qf = quartzFrame(for: s)
            if globalQuartzPt.x >= qf.minX && globalQuartzPt.x <= qf.maxX &&
               globalQuartzPt.y >= qf.minY && globalQuartzPt.y <= qf.maxY {
                return s
            }
        }
        // 3. Nearest screen fallback (handles edge overshoot during drag/spring motion)
        var best = screens[0]
        var bestDist = Double.infinity
        for s in screens {
            let qf = quartzFrame(for: s)
            let dx: CGFloat = globalQuartzPt.x < qf.minX ? (qf.minX - globalQuartzPt.x) : (globalQuartzPt.x > qf.maxX ? globalQuartzPt.x - qf.maxX : 0)
            let dy: CGFloat = globalQuartzPt.y < qf.minY ? (qf.minY - globalQuartzPt.y) : (globalQuartzPt.y > qf.maxY ? globalQuartzPt.y - qf.maxY : 0)
            let d = hypot(Double(dx), Double(dy))
            if d < bestDist {
                bestDist = d
                best = s
            }
        }
        return best
    }

    /// Returns all screens whose Quartz frame intersects `globalQuartzRect` expanded by `paddingPt`.
    public func screensIntersecting(globalQuartzRect: CGRect, paddingPt: CGFloat = 0) -> [DesktopScreenDescriptor] {
        guard globalQuartzRect.origin.x.isFinite, globalQuartzRect.origin.y.isFinite,
              globalQuartzRect.size.width.isFinite, globalQuartzRect.size.height.isFinite else {
            return []
        }
        let pad = paddingPt.isFinite ? max(0, paddingPt) : 0
        let expanded = globalQuartzRect.insetBy(dx: -pad, dy: -pad)
        return screens.filter { screen in
            let qf = quartzFrame(for: screen)
            // Treat zero-width/zero-height rects (e.g. single point) via point-in-rect check too
            if expanded.width == 0 && expanded.height == 0 {
                return expanded.minX >= qf.minX && expanded.minX <= qf.maxX &&
                       expanded.minY >= qf.minY && expanded.minY <= qf.maxY
            }
            return qf.intersects(expanded)
        }
    }

    /// Returns the native `backingScaleFactor` for the screen containing `globalQuartzPt`.
    public func backingScale(at globalQuartzPt: CGPoint) -> CGFloat {
        screenContaining(globalQuartzPt: globalQuartzPt)?.backingScaleFactor ?? primaryScreen?.backingScaleFactor ?? 2.0
    }

    /// Computes the AppKit bottom-left window origin that centers a floating panel of `panelSize`
    /// directly over `globalQuartzPt`.
    public func panelOriginAppKit(centeringAt globalQuartzPt: CGPoint, panelSize: CGSize) -> CGPoint {
        let appKitCenter = quartzPointToAppKit(globalQuartzPt)
        return CGPoint(
            x: appKitCenter.x - panelSize.width * 0.5,
            y: appKitCenter.y - panelSize.height * 0.5
        )
    }

    // MARK: Global AppKit ↔ Screen-Local Flipped & Cross-Display Ambient Drag

    /// Result of resolving a global AppKit pointer location during a live cross-display Ambient Orb drag.
    public struct AmbientCrossDisplayDragTarget: Equatable, Sendable {
        /// Selected destination screen for the current global pointer location.
        public let screen: DesktopScreenDescriptor
        /// `true` when `screen.id` differs from the caller's `currentScreenID`.
        public let didCrossDisplay: Bool
        /// Pointer position in `screen`'s flipped top-left local coordinates (`(0, 0)` top-left, `+Y` downward).
        public let localFlippedPoint: CGPoint

        public init(screen: DesktopScreenDescriptor, didCrossDisplay: Bool, localFlippedPoint: CGPoint) {
            self.screen = screen
            self.didCrossDisplay = didCrossDisplay
            self.localFlippedPoint = localFlippedPoint
        }
    }

    /// Converts a global AppKit bottom-left point (`NSEvent.mouseLocation`) directly into a
    /// flipped top-left local coordinate relative to `windowFrameAppKit` (`NSWindow.frame` / `NSScreen.frame`).
    ///
    /// Immune to pre-move `event.locationInWindow` jumps when moving the overlay window across monitors.
    public static func appKitPointToFlippedLocal(_ appKitPt: CGPoint, in windowFrameAppKit: CGRect) -> CGPoint {
        guard appKitPt.x.isFinite, appKitPt.y.isFinite,
              windowFrameAppKit.origin.x.isFinite, windowFrameAppKit.origin.y.isFinite,
              windowFrameAppKit.size.width.isFinite, windowFrameAppKit.size.height.isFinite else {
            return .zero
        }
        return CGPoint(
            x: appKitPt.x - windowFrameAppKit.minX,
            y: windowFrameAppKit.maxY - appKitPt.y
        )
    }

    /// Converts a global AppKit bottom-left point into `screen`'s flipped top-left local coordinates.
    public func appKitPointToScreenLocalFlipped(_ appKitPt: CGPoint, on screen: DesktopScreenDescriptor) -> CGPoint {
        Self.appKitPointToFlippedLocal(appKitPt, in: screen.appKitFrame)
    }

    /// Converts a screen's flipped top-left local point (`(0, 0)` top-left, `+Y` downward)
    /// back into global AppKit bottom-left screen coordinates.
    public func screenLocalFlippedToAppKit(_ localFlippedPt: CGPoint, on screen: DesktopScreenDescriptor) -> CGPoint {
        guard localFlippedPt.x.isFinite, localFlippedPt.y.isFinite else { return .zero }
        return CGPoint(
            x: localFlippedPt.x + screen.appKitFrame.minX,
            y: screen.appKitFrame.maxY - localFlippedPt.y
        )
    }

    /// Finds the screen containing `globalAppKitPt` (`NSEvent.mouseLocation`), cleanly crossing
    /// right/left/top/bottom bezels and falling back to the nearest screen when sliding along an
    /// outer edge or into an L-shaped offset gap between differently sized monitors.
    public func screenContaining(
        globalAppKitPt: CGPoint,
        preferredScreenID: String? = nil
    ) -> DesktopScreenDescriptor? {
        let preferred = preferredScreenID.flatMap { id in screens.first(where: { $0.id == id }) }
        guard globalAppKitPt.x.isFinite, globalAppKitPt.y.isFinite, !screens.isEmpty else {
            return preferred ?? primaryScreen
        }

        // 1. Strict half-open containment `[minX, maxX) x [minY, maxY)` — unambiguously assigns shared seams
        //    to the screen whose lower edge owns the boundary.
        for s in screens {
            let f = s.appKitFrame
            if globalAppKitPt.x >= f.minX && globalAppKitPt.x < f.maxX &&
               globalAppKitPt.y >= f.minY && globalAppKitPt.y < f.maxY {
                return s
            }
        }

        // 2. Inclusive edge containment `[minX, maxX] x [minY, maxY]` — handles outermost right/top edges.
        //    If multiple screens share an outer corner, prefer `preferredScreenID` to prevent seam jitter.
        let inclusiveMatches = screens.filter { s in
            let f = s.appKitFrame
            return globalAppKitPt.x >= f.minX && globalAppKitPt.x <= f.maxX &&
                   globalAppKitPt.y >= f.minY && globalAppKitPt.y <= f.maxY
        }
        if !inclusiveMatches.isEmpty {
            if let prefID = preferredScreenID,
               let prefMatch = inclusiveMatches.first(where: { $0.id == prefID }) {
                return prefMatch
            }
            return inclusiveMatches[0]
        }

        // 3. Nearest screen fallback (outer-edge overshoot or L-shaped offset gap between displays).
        var best = screens[0]
        var bestDist = Double.infinity
        for s in screens {
            let f = s.appKitFrame
            let dx: CGFloat = globalAppKitPt.x < f.minX ? (f.minX - globalAppKitPt.x) : (globalAppKitPt.x > f.maxX ? globalAppKitPt.x - f.maxX : 0)
            let dy: CGFloat = globalAppKitPt.y < f.minY ? (f.minY - globalAppKitPt.y) : (globalAppKitPt.y > f.maxY ? globalAppKitPt.y - f.maxY : 0)
            let d = hypot(Double(dx), Double(dy))
            if d + 1e-6 < bestDist {
                bestDist = d
                best = s
            } else if abs(d - bestDist) <= 1e-6, let prefID = preferredScreenID, s.id == prefID {
                best = s
            }
        }
        return best
    }

    /// Resolves the target display and flipped local pointer point for an active Ambient Orb / Sky Capsule drag.
    public func resolveAmbientDragTarget(
        globalAppKitPt: CGPoint,
        currentScreenID: String?
    ) -> AmbientCrossDisplayDragTarget? {
        guard let target = screenContaining(globalAppKitPt: globalAppKitPt, preferredScreenID: currentScreenID) else {
            return nil
        }
        let localPt = appKitPointToScreenLocalFlipped(globalAppKitPt, on: target)
        let crossed = (currentScreenID != nil && !currentScreenID!.isEmpty) ? (target.id != currentScreenID) : false
        return AmbientCrossDisplayDragTarget(
            screen: target,
            didCrossDisplay: crossed,
            localFlippedPoint: localPt
        )
    }

    /// Computes the clamped normalized `[0...1]` ambient anchor center from a flipped-local pointer
    /// position, viewport size, capsule dimensions, grab offset, and safe-area insets.
    public static func clampedAmbientDragAnchor(
        localFlippedPt: CGPoint,
        viewportSize: CGSize,
        capsuleSize: CGSize,
        centerOffset: CGPoint = .zero,
        safeAreaTop: CGFloat = 0,
        safeAreaBottom: CGFloat = 0,
        edgePad: CGFloat = 16
    ) -> AmbientAnchorPoint {
        let W = max(1.0, viewportSize.width.isFinite ? viewportSize.width : 1.0)
        let H = max(1.0, viewportSize.height.isFinite ? viewportSize.height : 1.0)
        let capW = max(0.0, capsuleSize.width.isFinite ? capsuleSize.width : 44.0)
        let capH = max(0.0, capsuleSize.height.isFinite ? capsuleSize.height : 44.0)
        let safeTop = max(0.0, safeAreaTop.isFinite ? safeAreaTop : 0.0)
        let safeBottom = max(0.0, safeAreaBottom.isFinite ? safeAreaBottom : 0.0)
        let pad = max(0.0, edgePad.isFinite ? edgePad : 16.0)
        let ox = centerOffset.x.isFinite ? centerOffset.x : 0.0
        let oy = centerOffset.y.isFinite ? centerOffset.y : 0.0
        let px = localFlippedPt.x.isFinite ? localFlippedPt.x : W * 0.5
        let py = localFlippedPt.y.isFinite ? localFlippedPt.y : H * 0.5

        let minCenterX = pad + capW * 0.5
        let maxCenterX = max(minCenterX, W - pad - capW * 0.5)
        let minCenterY = max(pad, safeTop + 12.0) + capH * 0.5
        let maxCenterY = max(minCenterY, H - max(pad, safeBottom + 12.0) - capH * 0.5)
        let desiredCenterX = max(minCenterX, min(maxCenterX, px - ox))
        let desiredCenterY = max(minCenterY, min(maxCenterY, py - oy))
        return AmbientAnchorPoint(x: Double(desiredCenterX / W), y: Double(desiredCenterY / H))
    }

    /// Selects the preferred display for the OS Plane / Ambient Sky overlay:
    /// 1. The user's explicitly chosen display (`lastAmbientDisplayKey`) if still connected.
    /// 2. The screen containing `pointerAppKitPt` (if provided).
    /// 3. The current screen (`currentScreenID`) or primary screen.
    public func preferredAmbientScreen(
        lastAmbientDisplayKey: String?,
        pointerAppKitPt: CGPoint?,
        currentScreenID: String?
    ) -> DesktopScreenDescriptor? {
        if let rawKey = lastAmbientDisplayKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawKey.isEmpty,
           let chosen = screens.first(where: { $0.id == rawKey }) {
            return chosen
        }
        if let pt = pointerAppKitPt,
           let underPointer = screenContaining(globalAppKitPt: pt, preferredScreenID: currentScreenID) {
            return underPointer
        }
        if let cur = currentScreenID,
           let current = screens.first(where: { $0.id == cur }) {
            return current
        }
        return primaryScreen
    }
}

// MARK: 2. 120Hz Sculpted Ari Cursor Physics (`DesktopAriCursorPhysics`)

/// Lightweight `Equatable`, `Sendable` critically/lightly damped 1D harmonic spring for overlay animations.
public struct DesktopOverlaySpring1D: Equatable, Sendable {
    public var position: Double
    public var velocity: Double
    public var target: Double
    public var stiffness: Double
    public var damping: Double

    public init(position: Double = 0, target: Double = 0, stiffness: Double = 280, damping: Double = 28) {
        self.position = position
        self.velocity = 0
        self.target = target
        self.stiffness = stiffness
        self.damping = damping
    }

    public static func apple(response: Double = 0.22, dampingFraction: Double = 0.90, initial: Double = 0) -> DesktopOverlaySpring1D {
        let omega = (2.0 * .pi) / max(response, 0.05)
        let k = omega * omega
        let c = 2.0 * dampingFraction * omega
        return DesktopOverlaySpring1D(position: initial, target: initial, stiffness: k, damping: c)
    }

    public mutating func animate(to newTarget: Double) {
        target = newTarget
    }

    public mutating func snap(to value: Double) {
        position = value
        target = value
        velocity = 0
    }

    public var isSettled: Bool {
        abs(position - target) < 0.0004 && abs(velocity) < 0.0008
    }

    public mutating func step(dt: Double) {
        if isSettled {
            position = target
            velocity = 0
            return
        }
        let clampedDt = min(max(dt, 0.0), 0.05)
        let maxSubstep = 0.002
        let steps = max(1, Int(ceil(clampedDt / maxSubstep)))
        let h = clampedDt / Double(steps)
        for _ in 0..<steps {
            let accel = -stiffness * (position - target) - damping * velocity
            velocity += accel * h
            position += velocity * h
        }
        if isSettled {
            position = target
            velocity = 0
        }
    }
}

/// Active expanding click-arrival ripple rendered at 120Hz on `DesktopAriCursorWindow`.
public struct DesktopCursorRipple: Equatable, Sendable {
    public var ageSec: Double
    public let durationSec: Double

    public init(ageSec: Double = 0.0, durationSec: Double = 0.34) {
        self.ageSec = max(0, ageSec.isFinite ? ageSec : 0)
        self.durationSec = max(0.05, durationSec.isFinite ? durationSec : 0.34)
    }

    /// Linear normalized progress in `[0, 1]`.
    public var progress: Double {
        min(1.0, max(0.0, ageSec / durationSec))
    }

    /// Cubic ease-out expansion curve (`0 -> 1`).
    public var easedExpansion: Double {
        let t = progress
        let inv = 1.0 - t
        return 1.0 - inv * inv * inv
    }

    /// Smooth opacity curve (`0.94 -> 0.0`).
    public var opacity: Double {
        let t = progress
        return max(0.0, 0.94 * (1.0 - t) * (1.0 - t * 0.35))
    }

    /// Expanding radius in points (`10pt -> 34pt`).
    public var radiusPt: CGFloat {
        CGFloat(10.0 + 24.0 * easedExpansion)
    }

    /// Stroke width gently tapering as ripple expands (`2.1pt -> 0.8pt`).
    public var lineWidthPt: CGFloat {
        CGFloat(2.1 - 1.3 * easedExpansion)
    }

    public var isFinished: Bool {
        ageSec >= durationSec
    }
}

/// Pure 120Hz spring-damped physics & velocity-tilt model for Ari's sculpted `Desktop` cursor.
///
/// Guarantees:
/// - Smooth critically-damped tracking (`position`, `velocity`) with zero NaN propagation.
/// - Subtle horizontal velocity-driven tilt (`±0.24 rad` / `±13.8°`), settling strictly to `0` at rest.
/// - Bounded trailing lag offset (`<= 3.5pt`) for physical presence without obscuring the click tip.
/// - Strictly reports `isSettled == true` once position, tilt, entrance, breath, and ripples settle
///   so `CADisplayLink` suspends cleanly to **0Hz**.
public struct DesktopAriCursorPhysics: Equatable, Sendable {
    public static let maxTiltRadians: Double = 0.24
    public static let tiltVelocityScalePtPerSec: Double = 680.0
    public static let maxLagPt: Double = 3.5
    public static let positionSettleEpsilonPt: Double = 0.15
    public static let velocitySettleEpsilonPtPerSec: Double = 1.2
    public static let activeBreathDurationSec: Double = 1.8

    public var posX: DesktopOverlaySpring1D
    public var posY: DesktopOverlaySpring1D
    public var tiltRadians: DesktopOverlaySpring1D
    public var entranceScale: DesktopOverlaySpring1D
    public var ripples: [DesktopCursorRipple] = []

    /// Accumulated breathing phase in radians.
    public private(set) var breathPhase: Double = 0.0
    /// Remaining active breathing window; counts down to `0` when stationary so 0Hz idle is guaranteed.
    public private(set) var breathActivityRemainingSec: Double = 0.0

    public init(initialGlobalQuartzPt: CGPoint = .zero) {
        let sx = initialGlobalQuartzPt.x.isFinite ? Double(initialGlobalQuartzPt.x) : 0.0
        let sy = initialGlobalQuartzPt.y.isFinite ? Double(initialGlobalQuartzPt.y) : 0.0
        // Snappy, zero-overshoot Apple-tuned cursor spring (~0.11s response, ζ = 0.94)
        self.posX = DesktopOverlaySpring1D.apple(response: 0.11, dampingFraction: 0.94, initial: sx)
        self.posY = DesktopOverlaySpring1D.apple(response: 0.11, dampingFraction: 0.94, initial: sy)
        self.tiltRadians = DesktopOverlaySpring1D.apple(response: 0.16, dampingFraction: 0.88, initial: 0.0)
        self.entranceScale = DesktopOverlaySpring1D.apple(response: 0.22, dampingFraction: 0.86, initial: 1.0)
    }

    public var currentGlobalQuartzPt: CGPoint {
        CGPoint(x: posX.position, y: posY.position)
    }

    public var targetGlobalQuartzPt: CGPoint {
        CGPoint(x: posX.target, y: posY.target)
    }

    /// Computes pure bounded velocity-driven pointer tilt in radians (zero at rest, NaN-safe).
    public static func computeVelocityTiltRadians(vx: Double, vy: Double = 0.0) -> Double {
        guard vx.isFinite, vy.isFinite else { return 0.0 }
        let speed = hypot(vx, vy)
        guard speed > 1.0 else { return 0.0 }
        let normalized = tanh(vx / tiltVelocityScalePtPerSec)
        let clamped = max(-maxTiltRadians, min(maxTiltRadians, normalized * maxTiltRadians))
        return clamped.isFinite ? clamped : 0.0
    }

    /// Computes a subtle bounded trailing lag offset opposite the current velocity vector.
    public var trailingLagOffsetPt: CGPoint {
        let vx = posX.velocity
        let vy = posY.velocity
        guard vx.isFinite, vy.isFinite else { return .zero }
        let speed = hypot(vx, vy)
        guard speed > 2.0 else { return .zero }
        let mag = min(Self.maxLagPt, tanh(speed / 900.0) * Self.maxLagPt)
        return CGPoint(x: -(vx / speed) * mag, y: -(vy / speed) * mag)
    }

    /// Gentle halo breathing scale factor in `[0.96, 1.06]`, settling strictly to `1.0` when idle.
    public var haloBreathScale: CGFloat {
        guard breathActivityRemainingSec > 0 else { return 1.0 }
        let envelope = min(1.0, breathActivityRemainingSec / 0.35)
        let wave = sin(breathPhase)
        return CGFloat(1.0 + 0.055 * wave * envelope)
    }

    /// Gentle halo breathing glow opacity multiplier in `[0.78, 1.0]`.
    public var haloGlowMultiplier: CGFloat {
        guard breathActivityRemainingSec > 0 else { return 0.88 }
        let envelope = min(1.0, breathActivityRemainingSec / 0.35)
        let wave = 0.5 + 0.5 * sin(breathPhase)
        return CGFloat(0.88 + (wave - 0.5) * 0.22 * envelope)
    }

    /// Immediately places the cursor at `pt` (used on first reveal after being hidden) and runs a soft entrance.
    public mutating func snapAndReveal(at globalQuartzPt: CGPoint) {
        guard globalQuartzPt.x.isFinite, globalQuartzPt.y.isFinite else { return }
        posX.snap(to: Double(globalQuartzPt.x))
        posY.snap(to: Double(globalQuartzPt.y))
        tiltRadians.snap(to: 0.0)
        entranceScale.snap(to: 0.84)
        entranceScale.animate(to: 1.0)
        breathActivityRemainingSec = Self.activeBreathDurationSec
    }

    /// Smoothly retargets the 120Hz cursor spring to `globalQuartzPt`.
    public mutating func moveTo(_ globalQuartzPt: CGPoint) {
        guard globalQuartzPt.x.isFinite, globalQuartzPt.y.isFinite else { return }
        posX.animate(to: Double(globalQuartzPt.x))
        posY.animate(to: Double(globalQuartzPt.y))
        breathActivityRemainingSec = Self.activeBreathDurationSec
    }

    /// Spawns a new expanding click-arrival ripple (bounded to at most 4 concurrent ripples).
    public mutating func triggerClickRipple() {
        if ripples.count >= 4 {
            ripples.removeFirst()
        }
        ripples.append(DesktopCursorRipple(ageSec: 0.0, durationSec: 0.34))
        breathActivityRemainingSec = Self.activeBreathDurationSec
    }

    /// Clears transient ripples and settles springs (used when hiding).
    public mutating func resetForHide() {
        ripples.removeAll()
        tiltRadians.snap(to: 0.0)
        entranceScale.snap(to: 1.0)
        breathActivityRemainingSec = 0.0
    }

    /// `true` when all springs, tilt, ripples, and breathing have settled so `CADisplayLink` can pause to 0Hz.
    public var isSettled: Bool {
        let posSettled =
            abs(posX.position - posX.target) < Self.positionSettleEpsilonPt &&
            abs(posY.position - posY.target) < Self.positionSettleEpsilonPt &&
            abs(posX.velocity) < Self.velocitySettleEpsilonPtPerSec &&
            abs(posY.velocity) < Self.velocitySettleEpsilonPtPerSec
        let tiltSettled = abs(tiltRadians.position) < 0.002 && abs(tiltRadians.velocity) < 0.01
        return posSettled && tiltSettled && entranceScale.isSettled && ripples.isEmpty && breathActivityRemainingSec <= 0
    }

    /// Advances the 120Hz cursor physics simulation by `dt` seconds.
    public mutating func step(dt: Double) {
        let clampedDt = dt.isFinite ? max(0.0, min(0.05, dt)) : 0.0
        guard clampedDt > 0 else { return }

        posX.step(dt: clampedDt)
        posY.step(dt: clampedDt)

        if abs(posX.position - posX.target) < Self.positionSettleEpsilonPt && abs(posX.velocity) < Self.velocitySettleEpsilonPtPerSec {
            posX.snap(to: posX.target)
        }
        if abs(posY.position - posY.target) < Self.positionSettleEpsilonPt && abs(posY.velocity) < Self.velocitySettleEpsilonPtPerSec {
            posY.snap(to: posY.target)
        }

        let desiredTilt = Self.computeVelocityTiltRadians(vx: posX.velocity, vy: posY.velocity)
        tiltRadians.animate(to: desiredTilt)
        tiltRadians.step(dt: clampedDt)
        if abs(tiltRadians.position) < 0.002 && abs(tiltRadians.velocity) < 0.01 && abs(desiredTilt) < 0.001 {
            tiltRadians.snap(to: 0.0)
        }

        entranceScale.step(dt: clampedDt)

        if !ripples.isEmpty {
            for idx in ripples.indices {
                ripples[idx].ageSec += clampedDt
            }
            ripples.removeAll(where: { $0.isFinished })
        }

        if breathActivityRemainingSec > 0 {
            breathPhase += clampedDt * 3.4
            if breathPhase > .pi * 2.0 {
                breathPhase.formTruncatingRemainder(dividingBy: .pi * 2.0)
            }
            breathActivityRemainingSec = max(0.0, breathActivityRemainingSec - clampedDt)
        }
    }
}

// MARK: 3. 120Hz Callout Entrance & Liquid Glass Pill Placement (`DesktopCalloutCraft`)

public enum DesktopCalloutCraft {
    /// Computes damped spring-like entrance scale (`0.86 -> 1.0`) and opacity (`0 -> 1`) for a callout
    /// given its age in seconds since creation.
    public static func entranceMetrics(ageSec: Double) -> (scale: CGFloat, opacity: CGFloat) {
        guard ageSec.isFinite else { return (1.0, 1.0) }
        let t = max(0.0, ageSec)
        if t >= 0.34 {
            return (1.0, 1.0)
        }
        // Smooth critically-damped analytic overshoot (`1 - e^(-14t)*(cos(12t) + 0.35*sin(12t))`)
        let decay = exp(-14.0 * t)
        let settle = 1.0 - decay * (cos(11.0 * t) + 0.28 * sin(11.0 * t))
        let scale = CGFloat(0.86 + 0.14 * settle)
        let alpha = CGFloat(min(1.0, t / 0.14))
        return (scale, alpha)
    }

    /// Computes subtle breathing ring pulse scale (`~0.985...1.022`) and glow opacity (`0.26...0.42`).
    public static func breathingPulse(elapsedSec: Double) -> (scale: CGFloat, glowOpacity: Float) {
        guard elapsedSec.isFinite else { return (1.0, 0.32) }
        let wave = sin(elapsedSec * 2.6)
        let scale = CGFloat(1.0 + 0.018 * wave)
        let glow = Float(0.32 + 0.08 * (0.5 + 0.5 * wave))
        return (scale, glow)
    }

    /// Computes a clamped screen-local flipped `CGRect` for a Liquid Glass callout pill so it never
    /// overflows screen edges or collides with the macOS menu bar band.
    public static func computeLabelPillFrame(
        pillSize: CGSize,
        anchorCenterX: CGFloat,
        anchorTopY: CGFloat,
        anchorBottomY: CGFloat,
        screenBounds: CGRect,
        marginPt: CGFloat = 12.0,
        topSafeInsetPt: CGFloat = 34.0
    ) -> CGRect {
        let w = max(1, pillSize.width)
        let h = max(1, pillSize.height)
        let maxX = max(screenBounds.minX + marginPt, screenBounds.maxX - w - marginPt)
        let pillX = max(screenBounds.minX + marginPt, min(maxX, anchorCenterX - w * 0.5))

        let minY = screenBounds.minY + topSafeInsetPt
        let maxY = max(minY, screenBounds.maxY - h - marginPt)
        var pillY = anchorTopY - h - 10.0
        if pillY < minY {
            pillY = anchorBottomY + 10.0
        }
        pillY = max(minY, min(maxY, pillY))
        return CGRect(x: pillX, y: pillY, width: w, height: h)
    }
}

// MARK: 4. Liquid Ink Catmull-Rom Ribbon Tessellation & Orb Absorption (`DesktopInkRibbonBuilder`)

/// Vertex layout uploaded directly to Metal (`CAMetalLayer`) for antialiased luminous Liquid Ink ribbons.
public struct DesktopInkRibbonVertex: Equatable, Sendable {
    /// Position in screen-local flipped points (`(0, 0)` at screen top-left).
    public var position: SIMD2<Float>
    /// `u` = normalized stroke length `[0, 1]`, `v` = signed transverse distance `[-1, 1]` across ribbon width.
    public var uv: SIMD2<Float>
    /// Per-vertex opacity multiplier `[0, 1]`.
    public var alpha: Float
    /// Explicit padding to 24-byte alignment matching Metal struct layout.
    public var pad: Float

    public init(position: SIMD2<Float>, uv: SIMD2<Float>, alpha: Float) {
        self.position = position
        self.uv = uv
        self.alpha = alpha
        self.pad = 0
    }
}

/// Pure-Swift Catmull-Rom spline smoother, velocity-tapered ribbon tessellator, and curved orb-absorption
/// math powering `DesktopInkOverlayWindow`'s 120Hz Metal renderer (and CoreGraphics fallback).
public enum DesktopInkRibbonBuilder {
    public static let defaultBaseHalfWidthPt: CGFloat = 2.6
    public static let defaultMinHalfWidthPt: CGFloat = 1.5
    public static let defaultMaxHalfWidthPt: CGFloat = 4.2
    /// Width multiplier for soft outer luminous mist glow encoded in `uv.y ∈ [-1, 1]`.
    public static let glowExpansionFactor: CGFloat = 2.6

    /// Resamples a polyline with centripetal Catmull-Rom splines (`alpha = 0.5`, cusp-free)
    /// producing smooth dense points for 120Hz GPU ribbon rendering.
    public static func catmullRomPoints(
        from points: [DesktopInkPoint],
        subdivisionsPerSegment: Int = 4
    ) -> [DesktopInkPoint] {
        guard points.count >= 3 else { return points }
        let subs = max(1, min(8, subdivisionsPerSegment))

        var output: [DesktopInkPoint] = []
        output.reserveCapacity(points.count * subs + 1)

        for i in 0..<(points.count - 1) {
            let p0 = points[max(0, i - 1)]
            let p1 = points[i]
            let p2 = points[i + 1]
            let p3 = points[min(points.count - 1, i + 2)]

            if i == 0 {
                output.append(p1)
            }

            let d01 = max(1e-3, hypot(p1.x - p0.x, p1.y - p0.y))
            let d12 = max(1e-3, hypot(p2.x - p1.x, p2.y - p1.y))
            let d23 = max(1e-3, hypot(p3.x - p2.x, p3.y - p2.y))

            // Centripetal parameterization (t_i+1 = t_i + dist^0.5)
            let t0: Double = 0.0
            let t1 = t0 + sqrt(d01)
            let t2 = t1 + sqrt(d12)
            let t3 = t2 + sqrt(d23)

            for step in 1...subs {
                if step == subs {
                    output.append(p2)
                    continue
                }
                let u = Double(step) / Double(subs)
                let t = t1 + (t2 - t1) * u
                let pt = evaluateCatmullRom(
                    p0: p0, p1: p1, p2: p2, p3: p3,
                    t0: t0, t1: t1, t2: t2, t3: t3,
                    t: t
                )
                let ts = p1.timestampMs + (p2.timestampMs - p1.timestampMs) * u
                output.append(DesktopInkPoint(x: pt.x, y: pt.y, timestampMs: ts))
            }
        }

        return output
    }

    private static func evaluateCatmullRom(
        p0: DesktopInkPoint,
        p1: DesktopInkPoint,
        p2: DesktopInkPoint,
        p3: DesktopInkPoint,
        t0: Double,
        t1: Double,
        t2: Double,
        t3: Double,
        t: Double
    ) -> CGPoint {
        func lerp(_ a: CGPoint, _ b: CGPoint, ta: Double, tb: Double, t: Double) -> CGPoint {
            let denom = tb - ta
            guard abs(denom) > 1e-6 else { return a }
            let w = (t - ta) / denom
            return CGPoint(x: a.x + (b.x - a.x) * w, y: a.y + (b.y - a.y) * w)
        }
        let c0 = p0.cgPoint
        let c1 = p1.cgPoint
        let c2 = p2.cgPoint
        let c3 = p3.cgPoint

        let a1 = lerp(c0, c1, ta: t0, tb: t1, t: t)
        let a2 = lerp(c1, c2, ta: t1, tb: t2, t: t)
        let a3 = lerp(c2, c3, ta: t2, tb: t3, t: t)
        let b1 = lerp(a1, a2, ta: t0, tb: t2, t: t)
        let b2 = lerp(a2, a3, ta: t1, tb: t3, t: t)
        return lerp(b1, b2, ta: t1, tb: t2, t: t)
    }

    /// Pulls a stroke vertex smoothly along a graceful curved path into `targetOrbCenter` during
    /// orb absorption (`progress ∈ [0, 1]`).
    ///
    /// Guarantees:
    /// - At `progress <= 0`: returns exact `point`.
    /// - At `progress >= 1`: returns exact `targetOrbCenter` for every vertex index.
    public static func absorbPoint(
        _ point: CGPoint,
        toward targetOrbCenter: CGPoint,
        progress: Double,
        pointIndex: Int,
        totalPoints: Int
    ) -> CGPoint {
        guard point.x.isFinite, point.y.isFinite,
              targetOrbCenter.x.isFinite, targetOrbCenter.y.isFinite else {
            return targetOrbCenter
        }
        let p = progress.isFinite ? max(0.0, min(1.0, progress)) : 0.0
        if p <= 0.0 { return point }
        if p >= 1.0 { return targetOrbCenter }

        // Subtle wave-front stagger across stroke indices while keeping exact [0, 1] endpoint convergence
        let frac = totalPoints > 1 ? Double(max(0, min(totalPoints - 1, pointIndex))) / Double(totalPoints - 1) : 0.0
        let stagger = 0.22
        let localLinear = max(0.0, min(1.0, (p - frac * stagger) / (1.0 - stagger)))
        // Smooth cubic ease-in-out on local progress, blended with global progress near completion
        let eased = DesktopClickPacing.cubicEaseInOut(localLinear)
        let blended = max(eased, pow(p, 2.2))

        let dx = Double(targetOrbCenter.x - point.x)
        let dy = Double(targetOrbCenter.y - point.y)
        let dist = hypot(dx, dy)

        var x = Double(point.x) + dx * blended
        var y = Double(point.y) + dy * blended

        // Smooth C∞ perpendicular S-curve swirl peaking at mid-flight and strictly zero at both ends
        if dist > 2.0 {
            let nx = -dy / dist
            let ny = dx / dist
            let smoothWave = cos(frac * .pi)
            let swirlArc = sin(blended * .pi) * min(34.0, dist * 0.14) * smoothWave
            x += nx * swirlArc
            y += ny * swirlArc
        }

        return CGPoint(x: x, y: y)
    }

    /// Computes velocity-tapered half-width in points for a segment of a Liquid Ink stroke.
    public static func halfWidthForSegment(
        distancePt: Double,
        deltaMs: Double,
        normalizedIndex: Double,
        absorptionProgress: Double
    ) -> CGFloat {
        let clampedProgress = absorptionProgress.isFinite ? max(0.0, min(1.0, absorptionProgress)) : 0.0
        let speedPtPerSec: Double
        if deltaMs > 0.5 && deltaMs.isFinite && distancePt.isFinite {
            speedPtPerSec = (distancePt / deltaMs) * 1000.0
        } else {
            speedPtPerSec = 420.0
        }
        // Slower drawing -> fuller calligraphic stroke; fast flick -> sleek fine ribbon
        let speedFactor = 1.0 - min(1.0, max(0.0, (speedPtPerSec - 120.0) / 1400.0))
        let base = Double(defaultMinHalfWidthPt) + Double(defaultMaxHalfWidthPt - defaultMinHalfWidthPt) * (0.28 + 0.72 * speedFactor)

        // Subtle tapered entry/exit tips
        let tipTaper = min(1.0, min(normalizedIndex * 9.0, (1.0 - normalizedIndex) * 9.0))
        let tipMultiplier = 0.58 + 0.42 * max(0.0, tipTaper)
        let absorbMultiplier = 1.0 - 0.62 * DesktopClickPacing.cubicEaseInOut(clampedProgress)

        return CGFloat(max(0.8, base * tipMultiplier * absorbMultiplier))
    }

    /// Tessellates screen-local flipped points into triangle-list `DesktopInkRibbonVertex` geometry
    /// suitable for direct Metal rendering (`MTLPrimitiveType.triangle`).
    ///
    /// Returns vertices in groups of 3 (triangles) with `uv.y ∈ [-1, 1]` spanning the core ribbon
    /// plus outer glow aura (`halfWidth * glowExpansionFactor`).
    public static func tessellateRibbonTriangles(
        screenLocalPoints: [DesktopInkPoint],
        absorptionProgress: Double = 0.0,
        alphaMultiplier: Float = 1.0
    ) -> [DesktopInkRibbonVertex] {
        guard !screenLocalPoints.isEmpty else { return [] }
        let clampedAlpha = max(0.0, min(1.0, alphaMultiplier))

        // Single-point dot -> small glowing circular quad (2 triangles)
        if screenLocalPoints.count == 1 {
            let p = screenLocalPoints[0].cgPoint
            let r = Float(defaultBaseHalfWidthPt * glowExpansionFactor)
            return makeDiscQuad(center: SIMD2<Float>(Float(p.x), Float(p.y)), radius: r, alpha: clampedAlpha)
        }

        let count = screenLocalPoints.count
        var leftPts: [SIMD2<Float>] = []
        var rightPts: [SIMD2<Float>] = []
        var us: [Float] = []
        leftPts.reserveCapacity(count)
        rightPts.reserveCapacity(count)
        us.reserveCapacity(count)

        var lastNormal = SIMD2<Float>(0, 1)

        for i in 0..<count {
            let curr = screenLocalPoints[i]
            let prev = screenLocalPoints[max(0, i - 1)]
            let next = screenLocalPoints[min(count - 1, i + 1)]

            let tx = Float(next.x - prev.x)
            let ty = Float(next.y - prev.y)
            let len = hypot(tx, ty)
            let normal: SIMD2<Float>
            if len > 1e-4 {
                normal = SIMD2<Float>(-ty / len, tx / len)
                lastNormal = normal
            } else {
                normal = lastNormal
            }

            let segDist = hypot(curr.x - prev.x, curr.y - prev.y)
            let segDtMs = abs(curr.timestampMs - prev.timestampMs)
            let u = count > 1 ? Double(i) / Double(count - 1) : 0.0
            let halfW = Float(halfWidthForSegment(
                distancePt: segDist,
                deltaMs: segDtMs,
                normalizedIndex: u,
                absorptionProgress: absorptionProgress
            ) * glowExpansionFactor)

            let center = SIMD2<Float>(Float(curr.x), Float(curr.y))
            leftPts.append(center - normal * halfW)
            rightPts.append(center + normal * halfW)
            us.append(Float(u))
        }

        var tris: [DesktopInkRibbonVertex] = []
        tris.reserveCapacity((count - 1) * 6 + 12)

        // Soft rounded start cap
        let startCenter = SIMD2<Float>(Float(screenLocalPoints[0].x), Float(screenLocalPoints[0].y))
        let startRadius = simd_distance(leftPts[0], rightPts[0]) * 0.5
        tris.append(contentsOf: makeDiscQuad(center: startCenter, radius: startRadius, alpha: clampedAlpha))

        for i in 0..<(count - 1) {
            let vL0 = DesktopInkRibbonVertex(position: leftPts[i], uv: SIMD2<Float>(us[i], -1.0), alpha: clampedAlpha)
            let vR0 = DesktopInkRibbonVertex(position: rightPts[i], uv: SIMD2<Float>(us[i], 1.0), alpha: clampedAlpha)
            let vL1 = DesktopInkRibbonVertex(position: leftPts[i + 1], uv: SIMD2<Float>(us[i + 1], -1.0), alpha: clampedAlpha)
            let vR1 = DesktopInkRibbonVertex(position: rightPts[i + 1], uv: SIMD2<Float>(us[i + 1], 1.0), alpha: clampedAlpha)

            tris.append(vL0)
            tris.append(vR0)
            tris.append(vL1)

            tris.append(vR0)
            tris.append(vR1)
            tris.append(vL1)
        }

        // Soft rounded end cap
        let endCenter = SIMD2<Float>(Float(screenLocalPoints[count - 1].x), Float(screenLocalPoints[count - 1].y))
        let endRadius = simd_distance(leftPts[count - 1], rightPts[count - 1]) * 0.5
        tris.append(contentsOf: makeDiscQuad(center: endCenter, radius: endRadius, alpha: clampedAlpha))

        return tris
    }

    /// Generates a centered quad (2 triangles) whose `uv` spans `[-1, 1] x [-1, 1]` for radial disc/cap rendering.
    private static func makeDiscQuad(center: SIMD2<Float>, radius: Float, alpha: Float) -> [DesktopInkRibbonVertex] {
        let r = max(0.5, radius)
        let tl = DesktopInkRibbonVertex(position: center + SIMD2<Float>(-r, -r), uv: SIMD2<Float>(-1, -1), alpha: alpha)
        let tr = DesktopInkRibbonVertex(position: center + SIMD2<Float>(r, -r), uv: SIMD2<Float>(1, -1), alpha: alpha)
        let bl = DesktopInkRibbonVertex(position: center + SIMD2<Float>(-r, r), uv: SIMD2<Float>(-1, 1), alpha: alpha)
        let br = DesktopInkRibbonVertex(position: center + SIMD2<Float>(r, r), uv: SIMD2<Float>(1, 1), alpha: alpha)
        // Encode radial disc mode with negative uv.x marker or dedicated quad; here we reuse uv as radial coords
        // by keeping standard ribbon shader radial fallback when `abs(uv.x) == 1.0`? Better: clamp radial distance in shader
        // OR keep `uv.x = -2.0` sentinel for radial cap! Let's use radial `uv = (rx, ry)` only if we have a dedicated cap,
        // or encode radial cap via `pad = 1.0`! That's super clean and exact.
        var q = [tl, tr, bl, tr, br, bl]
        for idx in q.indices {
            q[idx].pad = 1.0 // 1.0 = radial disc/cap; 0.0 = longitudinal ribbon strip
        }
        return q
    }
}

// MARK: 5. System Settings Sidecar Docking & Safe `.app` Bundle Resolver (`DesktopSettingsSidecarLayout`, `DesktopAppBundleResolver`)

public enum DesktopSidecarDockEdge: String, Equatable, Sendable, Codable {
    case right
    case left
    case centered
}

public struct DesktopSidecarPlacement: Equatable, Sendable {
    public let appKitFrame: CGRect
    public let edge: DesktopSidecarDockEdge
    public let screenId: String?

    public init(appKitFrame: CGRect, edge: DesktopSidecarDockEdge, screenId: String?) {
        self.appKitFrame = appKitFrame
        self.edge = edge
        self.screenId = screenId
    }
}

/// Pure-Swift System Settings sidecar docking layout engine for `PermissionCoachWindow`.
///
/// Docks cleanly beside `com.apple.systempreferences`:
/// - Prefers the **right side** of System Settings (top-aligned with System Settings's top edge).
/// - Flips to the **left side** when the right side would overflow the screen's `visibleFrame`.
/// - Clamps strictly inside the target display's `visibleFrame` (respecting menu bar, Dock, and secondary displays).
/// - Falls back to centering on the primary display when System Settings is closed.
public enum DesktopSettingsSidecarLayout {
    public static let defaultGapPt: CGFloat = 14.0
    public static let defaultScreenMarginPt: CGFloat = 12.0

    public static func computeSettingsSidecarFrame(
        coachSize: CGSize,
        settingsWindowQuartzFrame: CGRect?,
        screens: [DesktopScreenDescriptor],
        preferredGapPt: CGFloat = defaultGapPt,
        screenMarginPt: CGFloat = defaultScreenMarginPt
    ) -> DesktopSidecarPlacement {
        let space = DesktopScreenSpace(screens: screens)
        let w = max(1, coachSize.width.isFinite ? coachSize.width : 520)
        let h = max(1, coachSize.height.isFinite ? coachSize.height : 580)
        let gap = max(0, preferredGapPt.isFinite ? preferredGapPt : defaultGapPt)
        let margin = max(0, screenMarginPt.isFinite ? screenMarginPt : defaultScreenMarginPt)

        guard let settingsQ = settingsWindowQuartzFrame,
              settingsQ.width > 1, settingsQ.height > 1,
              !screens.isEmpty else {
            let fallbackScreen = space.primaryScreen
            let vis = fallbackScreen?.appKitVisibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let centered = CGRect(
                x: (vis.minX + (vis.width - w) * 0.5).rounded(),
                y: (vis.minY + (vis.height - h) * 0.5).rounded(),
                width: w,
                height: h
            )
            return DesktopSidecarPlacement(
                appKitFrame: clamp(centered, inside: vis, margin: margin),
                edge: .centered,
                screenId: fallbackScreen?.id
            )
        }

        let settingsCenterQ = CGPoint(x: settingsQ.midX, y: settingsQ.midY)
        let targetScreen = space.screenContaining(globalQuartzPt: settingsCenterQ) ?? space.primaryScreen!
        let vis = targetScreen.appKitVisibleFrame
        let settingsAppKit = space.quartzRectToAppKit(settingsQ)

        // Top-align coach with System Settings top edge in AppKit coordinates
        let rawY = settingsAppKit.maxY - h

        let rightX = settingsAppKit.maxX + gap
        let leftX = settingsAppKit.minX - gap - w

        let fitsRight = (rightX + w) <= (vis.maxX - margin + 0.5)
        let fitsLeft = leftX >= (vis.minX + margin - 0.5)

        let chosenX: CGFloat
        let chosenEdge: DesktopSidecarDockEdge
        if fitsRight {
            chosenX = rightX
            chosenEdge = .right
        } else if fitsLeft {
            chosenX = leftX
            chosenEdge = .left
        } else {
            // Neither side fits completely without clamping: choose side with more available space
            let roomRight = (vis.maxX - margin) - settingsAppKit.maxX
            let roomLeft = settingsAppKit.minX - (vis.minX + margin)
            if roomRight >= roomLeft {
                chosenX = rightX
                chosenEdge = .right
            } else {
                chosenX = leftX
                chosenEdge = .left
            }
        }

        let clamped = clamp(
            CGRect(x: chosenX.rounded(), y: rawY.rounded(), width: w, height: h),
            inside: vis,
            margin: margin
        )
        return DesktopSidecarPlacement(appKitFrame: clamped, edge: chosenEdge, screenId: targetScreen.id)
    }

    private static func clamp(_ rect: CGRect, inside visible: CGRect, margin: CGFloat) -> CGRect {
        let minX = visible.minX + margin
        let maxX = max(minX, visible.maxX - rect.width - margin)
        let minY = visible.minY + margin
        let maxY = max(minY, visible.maxY - rect.height - margin)
        return CGRect(
            x: max(minX, min(maxX, rect.origin.x)),
            y: max(minY, min(maxY, rect.origin.y)),
            width: rect.width,
            height: rect.height
        )
    }
}

/// Safe `.app` bundle resolution for `PermissionCoachWindow`'s draggable icon tile.
/// Never exposes `.build/debug` or bare CLI executables as a System Settings drag payload.
public enum DesktopAppBundleResolution: Equatable, Sendable {
    case appBundle(URL)
    case unavailable(hint: String)

    public var bundleURL: URL? {
        if case .appBundle(let url) = self { return url }
        return nil
    }

    public var isDraggable: Bool {
        bundleURL != nil
    }
}

public enum DesktopAppBundleResolver {
    public static let systemApplicationsBundlePath = "/Applications/Superspace.app"
    public static let unavailableHint = "Install Superspace.app to drag into System Settings"
    public static let trustedBundleIdPrefixes: [String] = ["sh.superspace.", "dev.superspace."]
    public static let trustedBundleIds: Set<String> = [
        "sh.superspace.app",
        "dev.superspace.app",
        "dev.superspace.metal"
    ]

    public static func isTrustedSuperspaceBundleId(_ bundleId: String?) -> Bool {
        guard let raw = bundleId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return false
        }
        if trustedBundleIds.contains(raw) {
            return true
        }
        return trustedBundleIdPrefixes.contains(where: { raw.hasPrefix($0) })
    }

    public static func resolveDragTarget(
        mainBundleURL: URL,
        userHomeDirectoryPath: String? = nil,
        fileExists: (String) -> Bool,
        bundleIdentifierForPath: ((String) -> String?)? = nil
    ) -> DesktopAppBundleResolution {
        func isVerifiedCandidate(_ path: String) -> Bool {
            guard fileExists(path) else { return false }
            guard let resolveId = bundleIdentifierForPath else { return true }
            return isTrustedSuperspaceBundleId(resolveId(path))
        }

        if mainBundleURL.pathExtension.lowercased() == "app" && fileExists(mainBundleURL.path) {
            return .appBundle(mainBundleURL)
        }
        if isVerifiedCandidate(systemApplicationsBundlePath) {
            return .appBundle(URL(fileURLWithPath: systemApplicationsBundlePath))
        }
        if let home = userHomeDirectoryPath, !home.isEmpty {
            let userAppPath = (home as NSString).appendingPathComponent("Applications/Superspace.app")
            if isVerifiedCandidate(userAppPath) {
                return .appBundle(URL(fileURLWithPath: userAppPath))
            }
        }
        return .unavailable(hint: unavailableHint)
    }
}

/// Pure status model for macOS `Automation` (AppleEvents) permission row in `PermissionCoachWindow`.
public enum DesktopAutomationPermissionStatus: String, Equatable, Sendable, Codable {
    case granted
    case promptOnUse
    case denied

    public static let title: String = "Automation"
    public static let why: String = "Lets Superspace inspect supported apps via Apple Events when Accessibility trees are sparse."
    public static let settingsURLString: String = "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"

    /// Maps `AEDeterminePermissionToAutomateTarget` `OSStatus` codes to user-friendly status states.
    public static func fromAEStatus(_ status: Int32) -> DesktopAutomationPermissionStatus {
        switch status {
        case 0: // noErr
            return .granted
        case -1743: // errAEEventNotPermitted
            return .denied
        default: // -1744 errAEEventWouldRequireUserConsent, -600 procNotFound, etc.
            return .promptOnUse
        }
    }

    public var displayLabel: String {
        switch self {
        case .granted: return "Granted"
        case .promptOnUse: return "Prompt on use"
        case .denied: return "Not granted"
        }
    }

    public var isGranted: Bool {
        self == .granted
    }
}
