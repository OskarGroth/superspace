import Foundation
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import IOKit.hid
import SuperspaceCore

/// Independent macOS TCC readiness snapshot advertised to the local Host over `desktop-exec.sock`.
struct DesktopTCCCapabilities: Equatable, Sendable {
    let screenRecording: Bool
    let accessibility: Bool
    let inputMonitoring: Bool

    var jsonDictionary: [String: Bool] {
        [
            "screenRecording": screenRecording,
            "accessibility": accessibility,
            "inputMonitoring": inputMonitoring
        ]
    }
}

/// Global emergency-stop & Phase 3 physical-human-yield guard + independent macOS TCC monitor.
///
/// - Installs a lightweight listen-only `CGEventTap` monitoring `keyDown`, mouse move/drag, and
///   mouse clicks:
///   - **Double-Esc** (`<= 450ms`) via pure-Swift `DesktopDoubleEscDetector` triggers immediate
///     emergency stop (`POST /api/desktop/stop` + `releaseAll()`).
///   - **Single-Esc** smoothly dismisses Guide callouts and Desktop Ink overlays.
///   - **Physical Human Yield** via pure-Swift `DesktopPhysicalYieldGuard`: compares every event's
///     `CGEventSource.userData` against `DesktopActionExecutor`'s session-rotated synthetic tag so
///     any physical mouse move (`>= 6pt`), click, or keydown while `Desktop` posture is active
///     yields control immediately with a `2.5s` cooldown and calls `releaseAll()`.
///   - Auto-re-enables on `tapDisabledByTimeout` / `tapDisabledByUserInput`.
final class DesktopInterruptGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var detector = DesktopDoubleEscDetector()
    private var physicalYieldGuard = DesktopPhysicalYieldGuard(syntheticEventTag: 0)
    private var hasAnyActiveGrant: Bool = false
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isStarted: Bool = false

    weak var actionExecutor: DesktopActionExecutor?
    /// Returns the current normalized host origin synchronously so emergency stop tokens bind atomically.
    var hostOriginProvider: (() -> String)?
    /// Invoked immediately (off-main-safe) to cancel in-flight bridge RPC tasks.
    var onCancelActiveBridgeTasks: (() -> Void)?
    /// Invoked on the main queue whenever an emergency stop triggers (Double-Esc, Stop/Revoke UI, or voice reflex).
    var onEmergencyStop: ((_ reason: String, _ token: DesktopEmergencyStopToken?) -> Void)?
    /// Invoked on the main queue whenever physical human input yields active `Desktop` posture control.
    var onPhysicalYield: ((_ reason: String, _ cooldownMs: Int) -> Void)?

    // MARK: - Live Independent TCC Readiness Checks

    var screenRecordingGranted: Bool {
        CGPreflightScreenCaptureAccess()
    }

    var accessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    var inputMonitoringGranted: Bool {
        IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    }

    var currentCapabilities: DesktopTCCCapabilities {
        DesktopTCCCapabilities(
            screenRecording: screenRecordingGranted,
            accessibility: accessibilityGranted,
            inputMonitoring: inputMonitoringGranted
        )
    }

    deinit {
        stop()
    }

    // MARK: - Physical Yield Coordination

    func syncSyntheticEventTag(_ tag: Int64) {
        lock.withLock {
            physicalYieldGuard.rotateSyntheticEventTag(tag)
        }
    }

    func recordSyntheticPointerLocation(_ point: CGPoint) {
        lock.withLock {
            physicalYieldGuard.recordSyntheticPointerLocation(point)
        }
    }

    func physicalYieldStatus() -> (yielded: Bool, cooldownMs: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            let yielded = physicalYieldGuard.isYielded(at: now)
            let rem = physicalYieldGuard.remainingCooldownMs(at: now)
            return (yielded, rem)
        }
    }

    func resetPhysicalYield() {
        lock.withLock {
            physicalYieldGuard.reset()
        }
    }

    /// Synchronizes whether any Embodied Desktop grant (Guide, App, or Desktop) is currently active
    /// on this Mac so Double-Esc interception is strictly scoped and never hijacks Vim/Xcode when idle.
    private var desktopPilotActive: Bool = false

    func setHasAnyActiveGrant(_ active: Bool) {
        lock.withLock {
            hasAnyActiveGrant = active
            if !active && !desktopPilotActive {
                detector.reset()
            }
        }
    }

    /// Synchronizes Dedicated Desktop Pilot Mode into the global Double-Esc emergency-stop scope so
    /// pressing Esc twice ALWAYS stops Pilot immediately even when listening or awaiting inference.
    func setDesktopPilotActive(_ active: Bool) {
        lock.withLock {
            desktopPilotActive = active
            if !active && !hasAnyActiveGrant {
                detector.reset()
            }
        }
    }

    func isDesktopControlOrOverlayActive() -> Bool {
        let (anyGrant, pilotActive) = lock.withLock { (hasAnyActiveGrant, desktopPilotActive) }
        if pilotActive {
            return true
        }
        guard let executor = actionExecutor else {
            return anyGrant
        }
        return DesktopInterruptScopePolicy.isDesktopControlOrOverlayActive(
            hasActiveDesktopGrant: executor.hasActiveDesktopGrant,
            hasAnyActiveGrant: anyGrant,
            isDesktopPostureExecuting: executor.isDesktopPostureExecuting,
            hasHeldSyntheticInputs: executor.hasHeldSyntheticInputs,
            hasActiveCallouts: executor.calloutOverlay.hasActiveCallouts,
            isAriCursorVisible: executor.ariCursor.isVisible,
            isInkDrawingActive: executor.inkOverlay.isDrawingModeActive,
            hasInkContent: executor.inkOverlay.hasInkContent
        )
    }

    // MARK: - Listen-Only Double-Esc & Physical Yield CGEventTap Lifecycle

    /// Starts the listen-only `CGEventTap` on the main run loop if permissions allow.
    /// Safe to call repeatedly (idempotent; fails gracefully without crashing if Input Monitoring is absent).
    @discardableResult
    func start() -> Bool {
        let alreadyActive: Bool = lock.withLock {
            if isStarted && eventTap != nil { return true }
            isStarted = true
            return false
        }
        if alreadyActive { return true }
        return installTapIfPermitted()
    }

    @discardableResult
    func installTapIfPermitted() -> Bool {
        let shouldInstall: Bool = lock.withLock { isStarted && eventTap == nil }
        guard shouldInstall else { return lock.withLock { eventTap != nil } }

        // Only create a global CGEventTap when listen permission or accessibility is present
        // so we never trigger an unsolicited system prompt on app launch.
        guard inputMonitoringGranted || accessibilityGranted else {
            return false
        }

        let mask: CGEventMask =
            (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
            | (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
            | (CGEventMask(1) << CGEventType.mouseMoved.rawValue)
            | (CGEventMask(1) << CGEventType.leftMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.rightMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.otherMouseDown.rawValue)
            | (CGEventMask(1) << CGEventType.leftMouseDragged.rawValue)
            | (CGEventMask(1) << CGEventType.rightMouseDragged.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let guardObj = Unmanaged<DesktopInterruptGuard>.fromOpaque(userInfo).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                guardObj.reenableTap()
                return Unmanaged.passUnretained(event)
            }

            let userData = event.getIntegerValueField(.eventSourceUserData)
            switch type {
            case .keyDown:
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                guardObj.handleKeyDown(keyCode: keyCode, userData: userData)
            case .flagsChanged:
                guardObj.handleFlagsChanged(userData: userData)
            case .scrollWheel:
                guardObj.handleScrollWheel(userData: userData)
            case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
                guardObj.handleMouseMove(to: event.location, userData: userData)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                guardObj.handleMouseClick(userData: userData)
            default:
                break
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        lock.withLock {
            self.eventTap = tap
            self.runLoopSource = source
        }

        let attach: () -> Void = {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        if Thread.isMainThread {
            attach()
        } else {
            DispatchQueue.main.async(execute: attach)
        }
        return true
    }

    func stop() {
        let (tap, source): (CFMachPort?, CFRunLoopSource?) = lock.withLock {
            isStarted = false
            detector.reset()
            physicalYieldGuard.reset()
            let t = eventTap
            let s = runLoopSource
            eventTap = nil
            runLoopSource = nil
            return (t, s)
        }

        let teardown: () -> Void = {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
            }
            if let source {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
        }
        if Thread.isMainThread {
            teardown()
        } else {
            DispatchQueue.main.sync(execute: teardown)
        }
    }

    // MARK: - Emergency Stop

    /// Immediately suspends `DesktopActionExecutor` (calling `releaseAll()` for strictly owned synthetic
    /// keys/modifiers/buttons), captures the monotonic `(stopGen, hostOrigin)` token atomically, cancels
    /// in-flight bridge RPC tasks, and fires `onEmergencyStop` (`POST /api/desktop/stop`).
    func triggerEmergencyStop(reason: String = "human_emergency_stop") {
        lock.withLock {
            hasAnyActiveGrant = false
            detector.reset()
            physicalYieldGuard.reset()
        }
        let origin = hostOriginProvider?() ?? "http://localhost:4317"
        let token = actionExecutor?.suspendForEmergencyStop(hostOrigin: origin)
        onCancelActiveBridgeTasks?()

        DispatchQueue.main.async { [weak self] in
            self?.onEmergencyStop?(reason, token)
        }
    }

    // MARK: - Private Event Handlers

    private func reenableTap() {
        let tap: CFMachPort? = lock.withLock { eventTap }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func handleKeyDown(keyCode: Int64, userData: Int64) {
        let isSynthetic: Bool = lock.withLock {
            physicalYieldGuard.isSyntheticEvent(userData: userData)
        }
        if isSynthetic {
            return
        }

        if keyCode == Int64(kVK_Escape) {
            handleEscapeKeyDown()
            return
        }

        guard let executor = actionExecutor, executor.shouldMonitorPhysicalYield else {
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let (yielded, cooldownMs): (Bool, Int) = lock.withLock {
            let hit = physicalYieldGuard.observeKeyDown(userData: userData, at: now)
            return (hit, physicalYieldGuard.remainingCooldownMs(at: now))
        }
        if yielded {
            notifyPhysicalYield(reason: "physical_key_down", cooldownMs: cooldownMs, executor: executor)
        }
    }

    private func handleFlagsChanged(userData: Int64) {
        guard let executor = actionExecutor, executor.shouldMonitorPhysicalYield else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let (yielded, cooldownMs): (Bool, Int) = lock.withLock {
            let hit = physicalYieldGuard.observeFlagsChanged(userData: userData, at: now)
            return (hit, physicalYieldGuard.remainingCooldownMs(at: now))
        }
        if yielded {
            notifyPhysicalYield(reason: "physical_flags_changed", cooldownMs: cooldownMs, executor: executor)
        }
    }

    private func handleScrollWheel(userData: Int64) {
        guard let executor = actionExecutor, executor.shouldMonitorPhysicalYield else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let (yielded, cooldownMs): (Bool, Int) = lock.withLock {
            let hit = physicalYieldGuard.observeScrollWheel(userData: userData, at: now)
            return (hit, physicalYieldGuard.remainingCooldownMs(at: now))
        }
        if yielded {
            notifyPhysicalYield(reason: "physical_scroll_wheel", cooldownMs: cooldownMs, executor: executor)
        }
    }

    private func handleMouseMove(to point: CGPoint, userData: Int64) {
        guard let executor = actionExecutor, executor.shouldMonitorPhysicalYield else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let (yielded, cooldownMs): (Bool, Int) = lock.withLock {
            let hit = physicalYieldGuard.observeMouseMove(to: point, userData: userData, at: now)
            return (hit, physicalYieldGuard.remainingCooldownMs(at: now))
        }
        if yielded {
            notifyPhysicalYield(reason: "physical_mouse_move", cooldownMs: cooldownMs, executor: executor)
        }
    }

    private func handleMouseClick(userData: Int64) {
        guard let executor = actionExecutor, executor.shouldMonitorPhysicalYield else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let (yielded, cooldownMs): (Bool, Int) = lock.withLock {
            let hit = physicalYieldGuard.observeMouseClick(userData: userData, at: now)
            return (hit, physicalYieldGuard.remainingCooldownMs(at: now))
        }
        if yielded {
            notifyPhysicalYield(reason: "physical_mouse_click", cooldownMs: cooldownMs, executor: executor)
        }
    }

    private func notifyPhysicalYield(reason: String, cooldownMs: Int, executor: DesktopActionExecutor) {
        executor.handlePhysicalYield(reason: reason)
        DispatchQueue.main.async { [weak self] in
            self?.onPhysicalYield?(reason, cooldownMs)
        }
    }

    private func handleEscapeKeyDown() {
        // Strictly scope Double-Esc & Single-Esc interception to active Embodied Desktop control or
        // overlays so pressing Esc twice in Vim/Xcode when idle is NEVER hijacked!
        guard isDesktopControlOrOverlayActive() else {
            lock.withLock {
                detector.reset()
            }
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        let triggered: Bool = lock.withLock {
            detector.recordEscape(at: now, windowSec: 0.45)
        }
        if triggered {
            triggerEmergencyStop(reason: "double_esc")
        } else {
            // Single Esc smoothly dismisses any active Guide visual callouts & Desktop Ink without revoking the grant.
            actionExecutor?.calloutOverlay.dismissAll(animated: true)
            actionExecutor?.inkOverlay.clear(animated: true)
        }
    }
}
