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

/// Global emergency-stop guard & independent macOS TCC capability monitor for Embodied Desktop.
///
/// - Installs a lightweight listen-only `CGEventTap` monitoring `keyDown` for **Double-Esc** (`<= 450ms`)
///   via the pure-Swift `DesktopDoubleEscDetector`, auto-re-enabling on timeout/user-input disable.
/// - Exposes `triggerEmergencyStop(reason:)` (used by both Double-Esc and the visible Stop/Revoke UI button)
///   which immediately cancels in-flight `DesktopActionExecutor` runs, releases any held modifiers,
///   and notifies the host callback (`POST /api/desktop/stop`).
final class DesktopInterruptGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var detector = DesktopDoubleEscDetector()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isStarted: Bool = false

    weak var actionExecutor: DesktopActionExecutor?
    /// Invoked on the main queue whenever an emergency stop triggers (Double-Esc or Stop/Revoke UI).
    var onEmergencyStop: ((_ reason: String) -> Void)?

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

    // MARK: - Listen-Only Double-Esc CGEventTap Lifecycle

    /// Starts the listen-only Double-Esc `CGEventTap` on the main run loop if permissions allow.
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

        let mask = CGEventMask(1) << CGEventType.keyDown.rawValue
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
            if type == .keyDown {
                let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
                if keyCode == Int64(kVK_Escape) {
                    guardObj.handleEscapeKeyDown()
                }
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

    /// Immediately cancels any in-flight `DesktopActionExecutor` run, releases any held modifiers,
    /// and fires `onEmergencyStop` so the Host revokes all desktop grants (`POST /api/desktop/stop`).
    func triggerEmergencyStop(reason: String = "human_emergency_stop") {
        lock.withLock {
            detector.reset()
        }
        actionExecutor?.cancelInFlightActions()
        Self.releaseHeldModifiers()

        DispatchQueue.main.async { [weak self] in
            self?.onEmergencyStop?(reason)
        }
    }

    // MARK: - Private

    private func reenableTap() {
        let tap: CFMachPort? = lock.withLock { eventTap }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private func handleEscapeKeyDown() {
        let now = ProcessInfo.processInfo.systemUptime
        let triggered: Bool = lock.withLock {
            detector.recordEscape(at: now, windowSec: 0.45)
        }
        if triggered {
            triggerEmergencyStop(reason: "double_esc")
        }
    }

    /// Best-effort release of any held synthetic modifier keys (Shift, Control, Option, Command)
    /// when an emergency stop interrupts desktop automation.
    private static func releaseHeldModifiers() {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let modifierMask: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        guard !flags.intersection(modifierMask).isEmpty else { return }

        let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
            (.maskCommand, CGKeyCode(kVK_Command)),
            (.maskShift, CGKeyCode(kVK_Shift)),
            (.maskAlternate, CGKeyCode(kVK_Option)),
            (.maskControl, CGKeyCode(kVK_Control))
        ]
        for (flag, keyCode) in modifierKeys where flags.contains(flag) {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
                ev.flags = []
                ev.post(tap: .cghidEventTap)
            }
        }
    }
}
