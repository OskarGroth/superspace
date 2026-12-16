import Foundation
import Darwin
import AppKit
import ApplicationServices
import CoreGraphics
import SuperspaceCore

// MARK: - Global 5-Finger Trackpad Exposé Controller (Dynamic MultitouchSupport.framework)

/// Dynamically loads Apple's private `MultitouchSupport.framework` via `dlopen`/`dlsym`
/// (zero SIP disable, zero Accessibility prompt, zero build-time private framework linking)
/// so Superspace can track 5-finger Exposé pinch-in / spread-out gestures globally across
/// macOS — even while collapsed to the Ambient Floating Orb over other apps.
final class MultitouchSpaceGestureController: @unchecked Sendable {
    // Verified 64-bit arm64/x86_64 `MTTouch` struct stride and byte offsets:
    //   +0  int32  frame
    //   +8  double timestamp
    //   +16 int32  identifier
    //   +20 int32  state (3 = MakeTouch, 4 = Touching)
    //   +32 float  normalized.pos.x
    //   +36 float  normalized.pos.y
    //   +48 float  size
    private static let mtTouchStride = 96
    private static let offsetState = 20
    private static let offsetNormX = 32
    private static let offsetNormY = 36
    private static let offsetSize = 48

    private typealias MTDeviceRef = UnsafeMutableRawPointer
    private typealias MTContactCallback = @convention(c) (
        MTDeviceRef?,
        UnsafeRawPointer?,
        Int32,
        Double,
        Int32
    ) -> Int32

    private typealias MTDeviceCreateListFn = @convention(c) () -> Unmanaged<CFArray>?
    private typealias MTRegisterCallbackFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    private typealias MTUnregisterCallbackFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    private typealias MTDeviceStartFn = @convention(c) (MTDeviceRef, Int32) -> Void
    private typealias MTDeviceStopFn = @convention(c) (MTDeviceRef) -> Void

    private typealias CoreDockCopyPreferencesFn = @convention(c) (
        CFArray,
        UnsafeMutablePointer<Unmanaged<CFDictionary>?>
    ) -> Int32
    private typealias CoreDockSetPreferencesFn = @convention(c) (CFDictionary) -> Int32

    private static let dockGestureKeys: [String] = [
        "showDesktopGestureEnabled",
        "showSpotlightGestureEnabled",
        "showLaunchpadGestureEnabled"
    ]
    private static let trackpadPinchDomains: [String] = [
        "com.apple.AppleMultitouchTrackpad",
        "com.apple.driver.AppleBluetoothMultitouch.trackpad"
    ]
    private static let trackpadPinchKeys: [String] = [
        "TrackpadFiveFingerPinchGesture",
        "TrackpadFourFingerPinchGesture"
    ]
    private static let claimedDockDefaultsKey = "dev.superspace.claimedDockGestures"
    private static let claimedTrackpadPinchDefaultsKey = "dev.superspace.claimedTrackpadPinchPrefs"
    private static let claimedMTTMultiFingerPinchKey = "dev.superspace.claimedMTTMultiFingerPinch"
    private static let trackpadDidChangeNotification = Notification.Name("com.apple.IOTrackpadPropertyDidChangeNotification")
    /// CoreGraphics `kCGEventGesture` (`NSEvent.EventType.gesture`) raw type used by macOS fluid trackpad gestures.
    private static let cgEventGestureRawValue: UInt32 = 29

    private static let stateLock = NSLock()
    private static weak var sharedActiveInstance: MultitouchSpaceGestureController?

    private let lock = NSLock()
    private var dlHandle: UnsafeMutableRawPointer?
    private var appServicesHandle: UnsafeMutableRawPointer?
    private var prefPanesSupportHandle: UnsafeMutableRawPointer?
    private var devices: [MTDeviceRef] = []
    private var isStarted: Bool = false
    private var recognizer = FiveFingerGestureRecognizer()
    private var systemGestureSuppression = FiveFingerSystemGestureSuppressionState()
    private var gestureSuppressionTap: CFMachPort?
    private var gestureSuppressionRunLoopSource: CFRunLoopSource?
    private var currentSummonPosition: Float = 1.0
    private var enabled: Bool = true
    private var manageSystemDockGestures: Bool = false
    private var wakeObserver: NSObjectProtocol?

    private var fnCreateList: MTDeviceCreateListFn?
    private var fnRegister: MTRegisterCallbackFn?
    private var fnUnregister: MTUnregisterCallbackFn?
    private var fnStart: MTDeviceStartFn?
    private var fnStop: MTDeviceStopFn?
    private var fnCoreDockCopyPrefs: CoreDockCopyPreferencesFn?
    private var fnCoreDockSetPrefs: CoreDockSetPreferencesFn?

    /// Invoked strictly on the main queue whenever a 5-finger Exposé gesture updates or commits.
    var onGestureEvent: ((FiveFingerGestureEvent) -> Void)?

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fnCreateList != nil && fnRegister != nil && fnStart != nil
    }

    init() {
        loadSymbols()
    }

    deinit {
        stop(restoreSystemGestures: manageSystemDockGestures)
        if let h = dlHandle {
            dlclose(h)
            dlHandle = nil
        }
        if let h = appServicesHandle {
            dlclose(h)
            appServicesHandle = nil
        }
        if let h = prefPanesSupportHandle {
            dlclose(h)
            prefPanesSupportHandle = nil
        }
    }

    func setEnabled(_ isEnabled: Bool, manageSystemGestures: Bool = true) {
        lock.lock()
        enabled = isEnabled
        manageSystemDockGestures = manageSystemGestures
        if !isEnabled {
            recognizer.reset()
            systemGestureSuppression.reset()
        }
        lock.unlock()

        if isEnabled {
            start()
            _ = installGestureSuppressionTapIfPermitted()
            if manageSystemGestures {
                claimConflictingDockGestures()
            }
        } else {
            stop(restoreSystemGestures: manageSystemGestures)
        }
    }

    func updateSummonPosition(_ pos: Float) {
        lock.lock()
        currentSummonPosition = max(0.0, min(1.0, pos))
        lock.unlock()
    }

    func start() {
        lock.lock()
        guard enabled, !isStarted,
              let createList = fnCreateList,
              let register = fnRegister,
              let startDev = fnStart else {
            lock.unlock()
            return
        }
        isStarted = true
        recognizer.reset()
        systemGestureSuppression.reset()
        lock.unlock()

        Self.stateLock.lock()
        Self.sharedActiveInstance = self
        Self.stateLock.unlock()

        attachDevices(createList: createList, register: register, startDev: startDev)
        _ = installGestureSuppressionTapIfPermitted()

        // Re-attach cleanly after macOS wakes from sleep (trackpad device list can refresh on wake)
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.reattachAfterWake()
            }
        }
    }

    func stop(restoreSystemGestures: Bool = false) {
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }

        lock.lock()
        let activeDevices = devices
        devices.removeAll()
        let unregister = fnUnregister
        let stopDev = fnStop
        isStarted = false
        recognizer.reset()
        systemGestureSuppression.reset()
        lock.unlock()

        teardownGestureSuppressionTap()

        Self.stateLock.lock()
        if Self.sharedActiveInstance === self {
            Self.sharedActiveInstance = nil
        }
        Self.stateLock.unlock()

        for dev in activeDevices {
            unregister?(dev, Self.mtContactCallback)
            stopDev?(dev)
        }

        if restoreSystemGestures {
            restoreClaimedDockGestures()
        }
    }

    private func reattachAfterWake() {
        teardownGestureSuppressionTap()

        lock.lock()
        let shouldRun = isStarted && enabled
        let shouldManageDock = manageSystemDockGestures
        let oldDevices = devices
        devices.removeAll()
        let createList = fnCreateList
        let register = fnRegister
        let unregister = fnUnregister
        let startDev = fnStart
        let stopDev = fnStop
        recognizer.reset()
        systemGestureSuppression.reset()
        lock.unlock()

        for dev in oldDevices {
            unregister?(dev, Self.mtContactCallback)
            stopDev?(dev)
        }
        if shouldRun, let createList, let register, let startDev {
            attachDevices(createList: createList, register: register, startDev: startDev)
            _ = installGestureSuppressionTapIfPermitted()
            if shouldManageDock {
                claimConflictingDockGestures()
            }
        }
    }

    // MARK: - Targeted kCGEventGesture Suppression Tap (Exposé / Mission Control Guard)

    /// Installs a lightweight active `CGEventTap` for `kCGEventGesture` (event type 29) when
    /// Accessibility permission is granted. Swallows macOS Mission Control / App Exposé fluid
    /// gestures ONLY while 5+ fingers are touching, a 5-finger scrub is active, or during the
    /// `300ms` post-lift grace window — leaving normal 3/4-finger Mission Control swipes untouched.
    /// Gracefully falls back to a no-op without prompting when Accessibility is not granted.
    @discardableResult
    func installGestureSuppressionTapIfPermitted() -> Bool {
        lock.lock()
        if let existingTap = gestureSuppressionTap {
            let shouldEnable = isStarted && enabled
            lock.unlock()
            if shouldEnable {
                CGEvent.tapEnable(tap: existingTap, enable: true)
            }
            return shouldEnable
        }
        guard isStarted, enabled else {
            lock.unlock()
            return false
        }
        lock.unlock()

        // Active `.defaultTap` requires Accessibility (`AXIsProcessTrusted()`). Check quietly first
        // so we never trigger an unsolicited system prompt on launch.
        guard AXIsProcessTrusted() else {
            return false
        }

        let mask: CGEventMask = CGEventMask(1) << Self.cgEventGestureRawValue
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.cgEventTapCallback,
            userInfo: nil
        ) else {
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            return false
        }

        var shouldDiscard = false
        var installed = false
        lock.lock()
        if isStarted && enabled && gestureSuppressionTap == nil {
            gestureSuppressionTap = tap
            gestureSuppressionRunLoopSource = source
            installed = true
        } else {
            shouldDiscard = true
            installed = gestureSuppressionTap != nil
        }
        lock.unlock()

        if shouldDiscard {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            return installed
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return true
    }

    private func teardownGestureSuppressionTap() {
        lock.lock()
        let tap = gestureSuppressionTap
        let source = gestureSuppressionRunLoopSource
        gestureSuppressionTap = nil
        gestureSuppressionRunLoopSource = nil
        lock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private func shouldSuppressSystemGestures(at now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        let suppress = isStarted && enabled && systemGestureSuppression.shouldSuppress(at: now)
        lock.unlock()
        return suppress
    }

    private func reenableGestureSuppressionTap() {
        lock.lock()
        let tap = (isStarted && enabled) ? gestureSuppressionTap : nil
        lock.unlock()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private static let cgEventTapCallback: CGEventTapCallBack = { _, eventType, event, _ in
        MultitouchSpaceGestureController.stateLock.lock()
        let target = MultitouchSpaceGestureController.sharedActiveInstance
        MultitouchSpaceGestureController.stateLock.unlock()

        guard let target else {
            return Unmanaged.passUnretained(event)
        }

        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            target.reenableGestureSuppressionTap()
            return Unmanaged.passUnretained(event)
        }

        if eventType.rawValue == MultitouchSpaceGestureController.cgEventGestureRawValue,
           target.shouldSuppressSystemGestures() {
            return nil
        }

        return Unmanaged.passUnretained(event)
    }

    private func attachDevices(
        createList: MTDeviceCreateListFn,
        register: MTRegisterCallbackFn,
        startDev: MTDeviceStartFn
    ) {
        guard let listUnmanaged = createList() else { return }
        let cfArray = listUnmanaged.takeRetainedValue()
        let count = CFArrayGetCount(cfArray)
        var attached: [MTDeviceRef] = []
        attached.reserveCapacity(max(0, count))

        for i in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(cfArray, i) else { continue }
            let dev = UnsafeMutableRawPointer(mutating: rawPtr)
            register(dev, Self.mtContactCallback)
            startDev(dev, 0)
            attached.append(dev)
        }

        lock.lock()
        if isStarted {
            devices = attached
        } else {
            let unregister = fnUnregister
            let stopDev = fnStop
            lock.unlock()
            for dev in attached {
                unregister?(dev, Self.mtContactCallback)
                stopDev?(dev)
            }
            return
        }
        lock.unlock()
    }

    private func loadSymbols() {
        let path = "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"
        guard let handle = dlopen(path, RTLD_LAZY) else { return }
        dlHandle = handle
        if let sym = dlsym(handle, "MTDeviceCreateList") {
            fnCreateList = unsafeBitCast(sym, to: MTDeviceCreateListFn.self)
        }
        if let sym = dlsym(handle, "MTRegisterContactFrameCallback") {
            fnRegister = unsafeBitCast(sym, to: MTRegisterCallbackFn.self)
        }
        if let sym = dlsym(handle, "MTUnregisterContactFrameCallback") {
            fnUnregister = unsafeBitCast(sym, to: MTUnregisterCallbackFn.self)
        }
        if let sym = dlsym(handle, "MTDeviceStart") {
            fnStart = unsafeBitCast(sym, to: MTDeviceStartFn.self)
        }
        if let sym = dlsym(handle, "MTDeviceStop") {
            fnStop = unsafeBitCast(sym, to: MTDeviceStopFn.self)
        }

        let appServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"
        if let asHandle = dlopen(appServicesPath, RTLD_LAZY) {
            appServicesHandle = asHandle
            if let sym = dlsym(asHandle, "CoreDockCopyPreferences") {
                fnCoreDockCopyPrefs = unsafeBitCast(sym, to: CoreDockCopyPreferencesFn.self)
            }
            if let sym = dlsym(asHandle, "CoreDockSetPreferences") {
                fnCoreDockSetPrefs = unsafeBitCast(sym, to: CoreDockSetPreferencesFn.self)
            }
        }

        let prefPanesSupportPath = "/System/Library/PrivateFrameworks/PreferencePanesSupport.framework/Versions/A/PreferencePanesSupport"
        if let ppsHandle = dlopen(prefPanesSupportPath, RTLD_LAZY) {
            prefPanesSupportHandle = ppsHandle
        }
    }

    /// Reads and/or updates `MTTGestureBackEnd.sharedInstance().multiFingerPinch` via dynamic ObjC
    /// runtime dispatch (zero build-time private framework linking). macOS 26 Tahoe's Trackpad
    /// Settings uses `MTTGestureBackEnd` to push 4/5-finger pinch changes straight into the live
    /// HID driver so Spotlight's fluid pinch stops triggering without a restart or manual Settings trip.
    @discardableResult
    private func updateLiveMTTMultiFingerPinch(newValue: Int?) -> Int? {
        guard let cls: AnyClass = NSClassFromString("MTTGestureBackEnd") else { return nil }
        let sharedSel = NSSelectorFromString("sharedInstance")
        let fallbackSel = NSSelectorFromString("shared")
        let resolvedSharedSel: Selector
        let sharedMethod: Method
        if let m = class_getClassMethod(cls, sharedSel) {
            resolvedSharedSel = sharedSel
            sharedMethod = m
        } else if let m = class_getClassMethod(cls, fallbackSel) {
            resolvedSharedSel = fallbackSel
            sharedMethod = m
        } else {
            return nil
        }
        typealias SharedFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        let sharedFn = unsafeBitCast(method_getImplementation(sharedMethod), to: SharedFn.self)
        guard let backend = sharedFn(cls, resolvedSharedSel) else { return nil }

        let getSel = NSSelectorFromString("multiFingerPinch")
        guard let getMethod = class_getInstanceMethod(cls, getSel) else { return nil }
        typealias GetIntFn = @convention(c) (AnyObject, Selector) -> Int
        let getFn = unsafeBitCast(method_getImplementation(getMethod), to: GetIntFn.self)
        let currentValue = getFn(backend, getSel)

        guard let targetValue = newValue, targetValue != currentValue else {
            return currentValue
        }

        let setSel = NSSelectorFromString("setMultiFingerPinch:")
        guard let setMethod = class_getInstanceMethod(cls, setSel) else { return currentValue }
        typealias SetIntFn = @convention(c) (AnyObject, Selector, Int) -> Void
        let setFn = unsafeBitCast(method_getImplementation(setMethod), to: SetIntFn.self)

        // Avoid pushing our temporary local gesture claim to iCloud preferences if supported.
        let getCloudSel = NSSelectorFromString("shouldSyncChangesToCloud")
        let setCloudSel = NSSelectorFromString("setShouldSyncChangesToCloud:")
        var prevCloudSync: Bool? = nil
        var setCloudFn: (@convention(c) (AnyObject, Selector, Bool) -> Void)? = nil
        if let gm = class_getInstanceMethod(cls, getCloudSel),
           let sm = class_getInstanceMethod(cls, setCloudSel) {
            typealias GetBoolFn = @convention(c) (AnyObject, Selector) -> Bool
            typealias SetBoolFn = @convention(c) (AnyObject, Selector, Bool) -> Void
            let gfn = unsafeBitCast(method_getImplementation(gm), to: GetBoolFn.self)
            let sfn = unsafeBitCast(method_getImplementation(sm), to: SetBoolFn.self)
            prevCloudSync = gfn(backend, getCloudSel)
            setCloudFn = sfn
            if prevCloudSync == true {
                sfn(backend, setCloudSel, false)
            }
        }

        setFn(backend, setSel, targetValue)

        if let prev = prevCloudSync, prev == true {
            setCloudFn?(backend, setCloudSel, true)
        }
        return currentValue
    }

    // MARK: - Live macOS Dock Show Desktop / Spotlight Handoff (CoreDockSetPreferences)

    /// Temporarily yields macOS's built-in 4/5-finger Show Desktop, Launchpad, and Spotlight pinch gestures
    /// via live `CoreDockSetPreferences` Mach IPC + Trackpad HID `CFPreferences` (zero Dock restart,
    /// zero Accessibility prompt). Absent keys in `com.apple.dock` default to ON on macOS, so they are
    /// treated as enabled and explicitly disabled here, while saving original values in `UserDefaults`
    /// so everything restores cleanly when 5-finger Exposé is turned off or Superspace quits.
    private func claimConflictingDockGestures() {
        var didChangeAny = false

        // 1. Live Dock gesture flags (`showDesktop`, `showLaunchpad` / Tahoe Spotlight Apps, `showSpotlight`).
        //    Missing keys default to TRUE in macOS Dock — never skip `nil`!
        if let copyPrefs = fnCoreDockCopyPrefs, let setPrefs = fnCoreDockSetPrefs {
            var rawOut: Unmanaged<CFDictionary>? = nil
            let rc = copyPrefs(Self.dockGestureKeys as CFArray, &rawOut)
            let dict = (rc == 0) ? (rawOut?.takeRetainedValue() as? [String: Any] ?? [:]) : [:]

            var persisted = Set(UserDefaults.standard.stringArray(forKey: Self.claimedDockDefaultsKey) ?? [])
            var updates: [String: CFBoolean] = [:]

            for key in Self.dockGestureKeys {
                let isEnabled: Bool
                if let b = dict[key] as? Bool {
                    isEnabled = b
                } else if let n = dict[key] as? NSNumber {
                    isEnabled = n.boolValue
                } else {
                    // Absent key in `com.apple.dock` means macOS default (enabled).
                    isEnabled = true
                }
                if isEnabled {
                    persisted.insert(key)
                    updates[key] = kCFBooleanFalse
                }
            }

            if !updates.isEmpty {
                UserDefaults.standard.set(Array(persisted).sorted(), forKey: Self.claimedDockDefaultsKey)
                // Apply keys individually so an unrecognized legacy key on newer macOS versions
                // (e.g. `showLaunchpadGestureEnabled` on macOS 26) never blocks valid keys.
                for (key, value) in updates {
                    if setPrefs([key: value] as CFDictionary) == 0 {
                        didChangeAny = true
                    }
                }
            }
        }

        // 1b. Live macOS Trackpad HID gesture engine (`MTTGestureBackEnd.multiFingerPinch = 0`):
        //     Actually pushes the change into the live multitouch driver (what System Settings calls)
        //     so Spotlight's 4/5-finger fluid pinch stops firing immediately without manual toggles.
        if let prevMTT = updateLiveMTTMultiFingerPinch(newValue: 0), prevMTT != 0 {
            if UserDefaults.standard.object(forKey: Self.claimedMTTMultiFingerPinchKey) == nil {
                UserDefaults.standard.set(prevMTT, forKey: Self.claimedMTTMultiFingerPinchKey)
            }
            didChangeAny = true
        }

        // 2. Trackpad HID driver 4/5-finger pinch flags (stops macOS from synthesizing Spotlight / Show Desktop
        //    pinches when 5 fingers land or lift slightly staggered, without touching 4-finger Mission Control swipes).
        var savedTrackpad = (UserDefaults.standard.dictionary(forKey: Self.claimedTrackpadPinchDefaultsKey) as? [String: Int]) ?? [:]
        var trackpadDirty = false
        for domain in Self.trackpadPinchDomains {
            let cfDom = domain as CFString
            var domDirty = false
            for key in Self.trackpadPinchKeys {
                let cfKey = key as CFString
                let rawVal = CFPreferencesCopyAppValue(cfKey, cfDom)
                let currentInt: Int = (rawVal as? NSNumber)?.intValue ?? 2
                if currentInt != 0 {
                    let saveKey = "\(domain)::\(key)"
                    if savedTrackpad[saveKey] == nil {
                        savedTrackpad[saveKey] = currentInt
                    }
                    CFPreferencesSetValue(
                        cfKey,
                        NSNumber(value: 0),
                        cfDom,
                        kCFPreferencesCurrentUser,
                        kCFPreferencesAnyHost
                    )
                    domDirty = true
                    trackpadDirty = true
                }
            }
            if domDirty {
                CFPreferencesSynchronize(cfDom, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
        }
        if trackpadDirty {
            UserDefaults.standard.set(savedTrackpad, forKey: Self.claimedTrackpadPinchDefaultsKey)
            didChangeAny = true
        }

        if didChangeAny {
            DistributedNotificationCenter.default().post(
                name: Self.trackpadDidChangeNotification,
                object: nil
            )
        }
    }

    private func restoreClaimedDockGestures() {
        var didRestoreAny = false

        if let setPrefs = fnCoreDockSetPrefs {
            let claimed = UserDefaults.standard.stringArray(forKey: Self.claimedDockDefaultsKey) ?? []
            if !claimed.isEmpty {
                var anyRestored = false
                for key in claimed {
                    if setPrefs([key: kCFBooleanTrue] as CFDictionary) == 0 {
                        anyRestored = true
                    }
                }
                if anyRestored {
                    UserDefaults.standard.removeObject(forKey: Self.claimedDockDefaultsKey)
                    didRestoreAny = true
                }
            }
        }

        if let origMTT = UserDefaults.standard.object(forKey: Self.claimedMTTMultiFingerPinchKey) as? Int {
            _ = updateLiveMTTMultiFingerPinch(newValue: origMTT)
            UserDefaults.standard.removeObject(forKey: Self.claimedMTTMultiFingerPinchKey)
            didRestoreAny = true
        }

        if let savedTrackpad = UserDefaults.standard.dictionary(forKey: Self.claimedTrackpadPinchDefaultsKey) as? [String: Int],
           !savedTrackpad.isEmpty {
            var syncedDomains = Set<String>()
            for (compoundKey, origVal) in savedTrackpad {
                let parts = compoundKey.components(separatedBy: "::")
                guard parts.count == 2 else { continue }
                let domain = parts[0]
                let key = parts[1]
                CFPreferencesSetValue(
                    key as CFString,
                    NSNumber(value: origVal),
                    domain as CFString,
                    kCFPreferencesCurrentUser,
                    kCFPreferencesAnyHost
                )
                syncedDomains.insert(domain)
            }
            for domain in syncedDomains {
                CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            }
            UserDefaults.standard.removeObject(forKey: Self.claimedTrackpadPinchDefaultsKey)
            didRestoreAny = true
        }

        if didRestoreAny {
            DistributedNotificationCenter.default().post(
                name: Self.trackpadDidChangeNotification,
                object: nil
            )
        }
    }

    private func handleRawContactFrame(data: UnsafeRawPointer?, numFingers: Int32, timestamp: Double) {
        // Fast path: skip 0..3 finger normal trackpad traffic unless we are finishing an active gesture
        lock.lock()
        guard isStarted, enabled else {
            lock.unlock()
            return
        }
        let scrubbing = recognizer.isActivelyScrubbing
        let suppressionGestureActive = systemGestureSuppression.isGestureActive
        if numFingers < 4 && !scrubbing && !suppressionGestureActive {
            if numFingers == 0 {
                _ = recognizer.processFrame(activePoints: [], timestamp: timestamp, currentSummonPosition: currentSummonPosition)
            }
            lock.unlock()
            return
        }

        let now = ProcessInfo.processInfo.systemUptime
        var activePoints: [FiveFingerTouchPoint] = []
        if let base = data, numFingers > 0 {
            let capped = min(Int(numFingers), 16)
            activePoints.reserveCapacity(capped)
            for i in 0..<capped {
                let ptr = base.advanced(by: i * Self.mtTouchStride)
                let state = ptr.loadUnaligned(fromByteOffset: Self.offsetState, as: Int32.self)
                // States 3 (MakeTouch) and 4 (Touching) are active finger contacts; ignore hover/break/palm
                guard state == 3 || state == 4 else { continue }
                let size = ptr.loadUnaligned(fromByteOffset: Self.offsetSize, as: Float.self)
                guard size > 0.04 else { continue }
                let nx = ptr.loadUnaligned(fromByteOffset: Self.offsetNormX, as: Float.self)
                let ny = ptr.loadUnaligned(fromByteOffset: Self.offsetNormY, as: Float.self)
                guard nx.isFinite, ny.isFinite, nx >= -0.05, nx <= 1.05, ny >= -0.05, ny <= 1.05 else { continue }
                activePoints.append(FiveFingerTouchPoint(x: nx, y: ny))
            }
        }

        let event = recognizer.processFrame(
            activePoints: activePoints,
            timestamp: timestamp,
            currentSummonPosition: currentSummonPosition
        )
        systemGestureSuppression.update(
            activeContactCount: activePoints.count,
            isActivelyScrubbing: recognizer.isActivelyScrubbing,
            now: now
        )
        let callback = onGestureEvent
        lock.unlock()

        if event != .none, let callback {
            DispatchQueue.main.async {
                callback(event)
            }
        }
    }

    private static let mtContactCallback: MTContactCallback = { _, data, numFingers, timestamp, _ in
        MultitouchSpaceGestureController.stateLock.lock()
        let target = MultitouchSpaceGestureController.sharedActiveInstance
        MultitouchSpaceGestureController.stateLock.unlock()
        target?.handleRawContactFrame(data: data, numFingers: numFingers, timestamp: timestamp)
        return 0
    }
}
