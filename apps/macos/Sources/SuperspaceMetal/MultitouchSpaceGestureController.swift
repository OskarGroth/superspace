import Foundation
import Darwin
import AppKit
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
    private static let claimedDockDefaultsKey = "dev.superspace.claimedDockGestures"
    private static let trackpadDidChangeNotification = Notification.Name("com.apple.IOTrackpadPropertyDidChangeNotification")

    private static let stateLock = NSLock()
    private static weak var sharedActiveInstance: MultitouchSpaceGestureController?

    private let lock = NSLock()
    private var dlHandle: UnsafeMutableRawPointer?
    private var appServicesHandle: UnsafeMutableRawPointer?
    private var devices: [MTDeviceRef] = []
    private var isStarted: Bool = false
    private var recognizer = FiveFingerGestureRecognizer()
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
    }

    func setEnabled(_ isEnabled: Bool, manageSystemGestures: Bool = true) {
        lock.lock()
        enabled = isEnabled
        manageSystemDockGestures = manageSystemGestures
        if !isEnabled {
            recognizer.reset()
        }
        lock.unlock()

        if isEnabled {
            start()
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
        lock.unlock()

        Self.stateLock.lock()
        Self.sharedActiveInstance = self
        Self.stateLock.unlock()

        attachDevices(createList: createList, register: register, startDev: startDev)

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
        lock.unlock()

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
        lock.unlock()

        for dev in oldDevices {
            unregister?(dev, Self.mtContactCallback)
            stopDev?(dev)
        }
        if shouldRun, let createList, let register, let startDev {
            attachDevices(createList: createList, register: register, startDev: startDev)
            if shouldManageDock {
                claimConflictingDockGestures()
            }
        }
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
    }

    // MARK: - Live macOS Dock Show Desktop / Spotlight Handoff (CoreDockSetPreferences)

    /// Temporarily yields macOS's built-in 5-finger Show Desktop / Spotlight Dock gestures
    /// via the same live `CoreDockSetPreferences` Mach IPC used by System Settings -> Trackpad
    /// (zero Dock restart, zero Accessibility prompt), remembering which keys were originally ON
    /// in `UserDefaults` so they are restored cleanly when 5-finger Exposé is turned off or
    /// Superspace quits (even across an unexpected crash).
    private func claimConflictingDockGestures() {
        guard let copyPrefs = fnCoreDockCopyPrefs,
              let setPrefs = fnCoreDockSetPrefs else { return }

        var rawOut: Unmanaged<CFDictionary>? = nil
        let rc = copyPrefs(Self.dockGestureKeys as CFArray, &rawOut)
        guard rc == 0, let dict = rawOut?.takeRetainedValue() as? [String: Any] else { return }

        var currentlyEnabled: [String] = []
        for key in Self.dockGestureKeys {
            guard let val = dict[key] else { continue }
            if let b = val as? Bool, b {
                currentlyEnabled.append(key)
            } else if let n = val as? NSNumber, n.boolValue {
                currentlyEnabled.append(key)
            }
        }
        guard !currentlyEnabled.isEmpty else { return }

        var persisted = Set(UserDefaults.standard.stringArray(forKey: Self.claimedDockDefaultsKey) ?? [])
        for key in currentlyEnabled {
            persisted.insert(key)
        }
        UserDefaults.standard.set(Array(persisted).sorted(), forKey: Self.claimedDockDefaultsKey)

        var updates: [String: CFBoolean] = [:]
        for key in currentlyEnabled {
            updates[key] = kCFBooleanFalse
        }
        if setPrefs(updates as CFDictionary) == 0 {
            DistributedNotificationCenter.default().post(
                name: Self.trackpadDidChangeNotification,
                object: nil
            )
        }
    }

    private func restoreClaimedDockGestures() {
        guard let setPrefs = fnCoreDockSetPrefs else { return }
        let claimed = UserDefaults.standard.stringArray(forKey: Self.claimedDockDefaultsKey) ?? []
        guard !claimed.isEmpty else { return }

        var updates: [String: CFBoolean] = [:]
        for key in claimed {
            updates[key] = kCFBooleanTrue
        }
        if setPrefs(updates as CFDictionary) == 0 {
            UserDefaults.standard.removeObject(forKey: Self.claimedDockDefaultsKey)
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
        if numFingers < 4 && !scrubbing {
            if numFingers == 0 {
                _ = recognizer.processFrame(activePoints: [], timestamp: timestamp, currentSummonPosition: currentSummonPosition)
            }
            lock.unlock()
            return
        }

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
