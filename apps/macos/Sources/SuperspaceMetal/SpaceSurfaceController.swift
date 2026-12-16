import AppKit
import Carbon.HIToolbox
import Darwin
import QuartzCore
import SuperspaceCore

// MARK: - Dynamic SkyLight `SLSSpace` Bridge (SIP-Safe Own-Process Windows + Public AppKit Fallback)

/// Dynamically resolves macOS SkyLight private space symbols via `dlopen`/`dlsym` so `SuperspaceMetal`
/// has zero hard link-time dependency on private frameworks and degrades gracefully to public AppKit
/// `.canJoinAllSpaces` + `.fullScreenAuxiliary` if Apple ever changes a symbol signature.
///
/// Works cleanly with SIP enabled because it operates strictly on spaces & windows owned by this process.
final class SkyLightSpaceBridge {
    private typealias MainConnectionIDFn = @convention(c) () -> Int32
    private typealias SpaceCreateFn = @convention(c) (Int32, Int32, CFDictionary?) -> UInt64
    private typealias SpaceDestroyFn = @convention(c) (Int32, UInt64) -> Int32
    private typealias SpaceSetAbsoluteLevelFn = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias AddWindowsToSpacesFn = @convention(c) (Int32, CFArray, CFArray) -> Int32
    private typealias RemoveWindowsFromSpacesFn = @convention(c) (Int32, CFArray, CFArray) -> Int32
    private typealias ShowSpacesFn = @convention(c) (Int32, CFArray) -> Int32
    private typealias HideSpacesFn = @convention(c) (Int32, CFArray) -> Int32
    private typealias SetWindowBackgroundBlurRadiusFn = @convention(c) (Int32, UInt32, Int32) -> Int32

    private var handle: UnsafeMutableRawPointer?
    private let mainConnectionID: MainConnectionIDFn?
    private let spaceCreate: SpaceCreateFn?
    private let spaceDestroy: SpaceDestroyFn?
    private let spaceSetAbsoluteLevel: SpaceSetAbsoluteLevelFn?
    private let addWindowsToSpaces: AddWindowsToSpacesFn?
    private let removeWindowsFromSpaces: RemoveWindowsFromSpacesFn?
    private let showSpaces: ShowSpacesFn?
    private let hideSpaces: HideSpacesFn?
    private let setWindowBackgroundBlurRadius: SetWindowBackgroundBlurRadiusFn?

    private var activeSpaceID: UInt64 = 0
    private var attachedWindowNumber: Int = 0
    private var auxiliaryWindowNumbers: Set<Int> = []
    private var currentLevel: Int32 = 0
    private var currentBlurRadius: Int32 = -1
    private var blurWindowNumber: Int = 0

    var isAvailable: Bool {
        mainConnectionID != nil &&
        spaceCreate != nil &&
        spaceDestroy != nil &&
        spaceSetAbsoluteLevel != nil &&
        addWindowsToSpaces != nil &&
        removeWindowsFromSpaces != nil &&
        showSpaces != nil &&
        hideSpaces != nil
    }

    var isAttached: Bool {
        activeSpaceID != 0 && attachedWindowNumber != 0
    }

    init() {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        let h = dlopen(path, RTLD_LAZY | RTLD_LOCAL)
        self.handle = h

        func load<T>(_ name: String, as type: T.Type) -> T? {
            guard let h, let sym = dlsym(h, name) else { return nil }
            return unsafeBitCast(sym, to: type)
        }

        self.mainConnectionID = load("SLSMainConnectionID", as: MainConnectionIDFn.self)
        self.spaceCreate = load("SLSSpaceCreate", as: SpaceCreateFn.self)
        self.spaceDestroy = load("SLSSpaceDestroy", as: SpaceDestroyFn.self)
        self.spaceSetAbsoluteLevel = load("SLSSpaceSetAbsoluteLevel", as: SpaceSetAbsoluteLevelFn.self)
        self.addWindowsToSpaces = load("SLSAddWindowsToSpaces", as: AddWindowsToSpacesFn.self)
        self.removeWindowsFromSpaces = load("SLSRemoveWindowsFromSpaces", as: RemoveWindowsFromSpacesFn.self)
        self.showSpaces = load("SLSShowSpaces", as: ShowSpacesFn.self)
        self.hideSpaces = load("SLSHideSpaces", as: HideSpacesFn.self)
        self.setWindowBackgroundBlurRadius =
            load("SLSSetWindowBackgroundBlurRadius", as: SetWindowBackgroundBlurRadiusFn.self)
            ?? load("CGSSetWindowBackgroundBlurRadius", as: SetWindowBackgroundBlurRadiusFn.self)
    }

    deinit {
        detach()
        if let handle {
            dlclose(handle)
        }
    }

    @discardableResult
    func attach(windowNumber: Int, absoluteLevel: Int32) -> Bool {
        guard isAvailable, windowNumber > 0 else { return false }
        guard let cid = mainConnectionID?(), cid != 0 else { return false }

        if activeSpaceID != 0 {
            if attachedWindowNumber == windowNumber {
                setLevel(absoluteLevel)
                return true
            }
            detach()
        }

        // Type `1` = system/overlay space owned by our connection
        guard let sid = spaceCreate?(cid, 1, nil), sid != 0 else { return false }
        _ = spaceSetAbsoluteLevel?(cid, sid, absoluteLevel)

        let winArr = [NSNumber(value: windowNumber)] as CFArray
        let spaceArr = [NSNumber(value: sid)] as CFArray
        _ = addWindowsToSpaces?(cid, winArr, spaceArr)
        if !auxiliaryWindowNumbers.isEmpty {
            let auxArr = auxiliaryWindowNumbers.filter { $0 > 0 && $0 != windowNumber }.map { NSNumber(value: $0) } as CFArray
            if CFArrayGetCount(auxArr) > 0 {
                _ = addWindowsToSpaces?(cid, auxArr, spaceArr)
            }
        }
        _ = showSpaces?(cid, spaceArr)

        activeSpaceID = sid
        attachedWindowNumber = windowNumber
        currentLevel = absoluteLevel
        return true
    }

    func addAuxiliaryWindow(_ windowNumber: Int) {
        guard windowNumber > 0 else { return }
        auxiliaryWindowNumbers.insert(windowNumber)
        guard activeSpaceID != 0, windowNumber != attachedWindowNumber else { return }
        guard let cid = mainConnectionID?(), cid != 0 else { return }
        let winArr = [NSNumber(value: windowNumber)] as CFArray
        let spaceArr = [NSNumber(value: activeSpaceID)] as CFArray
        _ = addWindowsToSpaces?(cid, winArr, spaceArr)
    }

    func removeAuxiliaryWindow(_ windowNumber: Int) {
        guard windowNumber > 0 else { return }
        auxiliaryWindowNumbers.remove(windowNumber)
        guard activeSpaceID != 0, windowNumber != attachedWindowNumber else { return }
        guard let cid = mainConnectionID?(), cid != 0 else { return }
        let winArr = [NSNumber(value: windowNumber)] as CFArray
        let spaceArr = [NSNumber(value: activeSpaceID)] as CFArray
        _ = removeWindowsFromSpaces?(cid, winArr, spaceArr)
    }

    func setLevel(_ absoluteLevel: Int32) {
        guard activeSpaceID != 0, currentLevel != absoluteLevel else { return }
        guard let cid = mainConnectionID?(), cid != 0 else { return }
        _ = spaceSetAbsoluteLevel?(cid, activeSpaceID, absoluteLevel)
        currentLevel = absoluteLevel
    }

    /// Drives real macOS WindowServer live Gaussian blur behind `windowNumber` (0 = crisp unblurred desktop).
    func setWindowBlurRadius(_ radius: Int32, windowNumber: Int) {
        guard windowNumber > 0, let setBlur = setWindowBackgroundBlurRadius else { return }
        let clamped = max(0, min(80, radius))
        if currentBlurRadius == clamped && blurWindowNumber == windowNumber { return }
        guard let cid = mainConnectionID?(), cid != 0 else { return }
        _ = setBlur(cid, UInt32(windowNumber), clamped)
        currentBlurRadius = clamped
        blurWindowNumber = windowNumber
    }

    func detach() {
        if blurWindowNumber > 0 && currentBlurRadius != 0 {
            setWindowBlurRadius(0, windowNumber: blurWindowNumber)
        }
        guard activeSpaceID != 0 else { return }
        if let cid = mainConnectionID?(), cid != 0 {
            let spaceArr = [NSNumber(value: activeSpaceID)] as CFArray
            var windowsToRemove: [NSNumber] = []
            if attachedWindowNumber > 0 {
                windowsToRemove.append(NSNumber(value: attachedWindowNumber))
            }
            for aux in auxiliaryWindowNumbers where aux > 0 && aux != attachedWindowNumber {
                windowsToRemove.append(NSNumber(value: aux))
            }
            if !windowsToRemove.isEmpty {
                _ = removeWindowsFromSpaces?(cid, windowsToRemove as CFArray, spaceArr)
            }
            _ = hideSpaces?(cid, spaceArr)
            _ = spaceDestroy?(cid, activeSpaceID)
        }
        activeSpaceID = 0
        attachedWindowNumber = 0
        currentLevel = 0
    }
}

// MARK: - Global Carbon Hotkey (`⌥Space` — Zero Accessibility Permission Required)

/// Registers a global macOS hotkey via Carbon `RegisterEventHotKey` so `⌥Space` summons or
/// collapses Superspace from *any* app or fullscreen Space without requiring Accessibility consent.
final class GlobalSummonHotkey {
    private var hotKeyRef: EventHotKeyRef?
    private var inkHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var callback: (() -> Void)?
    private var inkCallback: (() -> Void)?
    private(set) var isInkHotKeyRegistered: Bool = false

    private static weak var activeInstance: GlobalSummonHotkey?

    func registerOptionSpace(
        onTrigger: @escaping () -> Void,
        onInkTrigger: (() -> Void)? = nil
    ) {
        unregister()
        callback = onTrigger
        inkCallback = onInkTrigger
        Self.activeInstance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let handler: EventHandlerUPP = { _, eventRef, _ in
            guard let eventRef else { return noErr }
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                eventRef,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if err == noErr && hkID.signature == 0x5353_5043 /* 'SSPC' */ {
                if hkID.id == 1 {
                    DispatchQueue.main.async {
                        GlobalSummonHotkey.activeInstance?.callback?()
                    }
                } else if hkID.id == 2 {
                    DispatchQueue.main.async {
                        GlobalSummonHotkey.activeInstance?.inkCallback?()
                    }
                }
            }
            return noErr
        }

        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            handler,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
        guard installStatus == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: 0x5353_5043 /* 'SSPC' */, id: 1)
        _ = RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )

        if onInkTrigger != nil {
            let inkHotKeyID = EventHotKeyID(signature: 0x5353_5043 /* 'SSPC' */, id: 2)
            let inkStatus = RegisterEventHotKey(
                UInt32(kVK_ANSI_I),
                UInt32(optionKey | shiftKey),
                inkHotKeyID,
                GetApplicationEventTarget(),
                0,
                &inkHotKeyRef
            )
            isInkHotKeyRegistered = (inkStatus == noErr && inkHotKeyRef != nil)
        }
    }

    func unregister() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let inkHK = inkHotKeyRef {
            UnregisterEventHotKey(inkHK)
            inkHotKeyRef = nil
        }
        isInkHotKeyRegistered = false
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
        callback = nil
        inkCallback = nil
        if Self.activeInstance === self {
            Self.activeInstance = nil
        }
    }

    deinit {
        unregister()
    }
}

// MARK: - SpaceSurfaceController (Window <-> Summonable OS Plane <-> Ambient Floating Sky)

/// Coordinates macOS window geometry, SkyLight `SLSSpace` attachment, click-through hit-testing
/// in Ambient Floating Sky mode, previous-app focus handoff, and the global `⌥Space` hotkey.
final class SpaceSurfaceController: NSObject, NSWindowDelegate {
    private weak var window: NSWindow?
    private weak var contentView: NSView?
    private let skyLight = SkyLightSpaceBridge()
    private let globalHotkey = GlobalSummonHotkey()

    private var activeMode: WindowPresentationMode = .window
    private var savedWindowFrame: NSRect?
    private var previousFrontApp: NSRunningApplication?
    private var lastObservedExternalApp: NSRunningApplication?
    private var workspaceAppObservers: [NSObjectProtocol] = []
    private var globalMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private var ambientTuckTimer: Timer?
    private var ambientHoverIntentTimer: Timer?
    private var suppressAmbientHoverUntilExit: Bool = false
    private var isAmbientContextMenuOpen: Bool = false
    private var windowLifecycleObservers: [NSObjectProtocol] = []
    private var isInNativeFullScreenTransition: Bool = false
    private var isDeminiaturizing: Bool = false
    private var pendingTransition: (mode: WindowPresentationMode, summoned: Bool)?
    private var onPendingTransitionCompleted: (() -> Void)?
    private var onFullScreenExitFailed: (() -> Void)?
    private weak var latestState: WorkspaceState?
    private var ambientInteractiveRectsViewPt: [CGRect] = []
    private var isAmbientClickThroughActive: Bool = false

    /// Returns `true` iff `app` is a live macOS application other than Superspace itself.
    private static func isExternalApplication(_ app: NSRunningApplication) -> Bool {
        guard !app.isTerminated else { return false }
        if app.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return false
        }
        if let ownBundle = Bundle.main.bundleIdentifier,
           !ownBundle.isEmpty,
           app.bundleIdentifier == ownBundle {
            return false
        }
        return true
    }

    /// PID of the most recent non-Superspace frontmost macOS application (used by 1-click `Snap app`).
    var lastExternalFrontmostPID: pid_t? {
        if let front = NSWorkspace.shared.frontmostApplication,
           Self.isExternalApplication(front) {
            return front.processIdentifier
        }
        if let observed = lastObservedExternalApp, Self.isExternalApplication(observed) {
            return observed.processIdentifier
        }
        if let prev = previousFrontApp, Self.isExternalApplication(prev) {
            return prev.processIdentifier
        }
        return nil
    }

    /// Derives a stable per-display key from `NSScreenNumber` via `CGDisplayCreateUUIDFromDisplayID`,
    /// falling back to `"screen-\(displayID)"` if CoreGraphics returns no UUID.
    static func displayKey(for screen: NSScreen?) -> String? {
        guard let screen,
              let screenNum = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let displayID = CGDirectDisplayID(screenNum.uint32Value)
        if let uuidRef = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() {
            let uuidStr = CFUUIDCreateString(nil, uuidRef) as String
            if !uuidStr.isEmpty {
                return uuidStr
            }
        }
        return "screen-\(displayID)"
    }

    /// Maps live `NSScreen` instances to pure-Swift `DesktopScreenDescriptor` records keyed by stable display UUID.
    static func resolveScreenDescriptors(
        from screens: [NSScreen]
    ) -> [(screen: NSScreen, descriptor: DesktopScreenDescriptor)] {
        screens.enumerated().map { idx, screen in
            let key = displayKey(for: screen) ?? "screen-index-\(idx)"
            let desc = DesktopScreenDescriptor(
                id: key,
                appKitFrame: screen.frame,
                appKitVisibleFrame: screen.visibleFrame,
                backingScaleFactor: screen.backingScaleFactor,
                isPrimary: abs(screen.frame.origin.x) < 0.5 && abs(screen.frame.origin.y) < 0.5
            )
            return (screen, desc)
        }
    }

    /// Computes hardware notch / safe-area overlap for a window positioned at `windowFrame` on `screen`.
    static func computeSafeArea(for screen: NSScreen, windowFrame: NSRect) -> SafeAreaInsets {
        let insets = screen.safeAreaInsets
        return SafeAreaInsets.computeOverlap(
            windowFrameScreen: windowFrame,
            screenFrame: screen.frame,
            screenSafeTop: insets.top,
            screenSafeLeft: insets.left,
            screenSafeBottom: insets.bottom,
            screenSafeRight: insets.right,
            auxiliaryTopLeftScreen: screen.auxiliaryTopLeftArea,
            auxiliaryTopRightScreen: screen.auxiliaryTopRightArea
        )
    }

    /// Resolves which screen the OS Plane / Ambient Sky overlay should occupy, honoring the user's
    /// explicitly chosen ambient display (`state.lastAmbientDisplayKey`) whenever that display is connected.
    func preferredOverlayScreen(for state: WorkspaceState?, fallbackWindow win: NSWindow) -> NSScreen? {
        let resolved = Self.resolveScreenDescriptors(from: NSScreen.screens)
        guard !resolved.isEmpty else {
            return screenUnderPointer() ?? win.screen ?? NSScreen.main
        }
        let space = DesktopScreenSpace(screens: resolved.map(\.descriptor))
        let currentKey = Self.displayKey(for: win.screen)
        if let chosen = space.preferredAmbientScreen(
            lastAmbientDisplayKey: state?.lastAmbientDisplayKey,
            pointerAppKitPt: NSEvent.mouseLocation,
            currentScreenID: currentKey
        ),
           let match = resolved.first(where: { $0.descriptor.id == chosen.id }) {
            return match.screen
        }
        return screenUnderPointer() ?? win.screen ?? NSScreen.main
    }

    /// Seamlessly moves the transparent OS Plane / Ambient Sky overlay window onto `targetScreen`
    /// during a live cross-display drag without interrupting `mouseDragged` event delivery,
    /// without flickering `SLSSpace` membership, and without snapping back to an old stored anchor.
    ///
    /// Returns `true` when the overlay window frame or active display changed.
    @discardableResult
    func moveOverlayToScreen(_ targetScreen: NSScreen, window win: NSWindow, state: WorkspaceState) -> Bool {
        guard !isWindowMutationBlocked(win) else { return false }
        let targetKey = Self.displayKey(for: targetScreen)
        let currentKey = Self.displayKey(for: win.screen)
        let needsFrameMove = !win.frame.equalTo(targetScreen.frame)
        let needsKeyChange = (targetKey != nil && targetKey != currentKey)
            || (targetKey != nil && targetKey != state.activeDisplayKey)
        guard needsFrameMove || needsKeyChange else { return false }

        // Keep mouse events active across the cross-display frame move so AppKit never cancels the drag.
        if win.ignoresMouseEvents {
            win.ignoresMouseEvents = false
        }

        // Update active display key (WITHOUT restoring old saved anchor) and notch safe-area BEFORE
        // moving the NSWindow frame so any synchronous layout/backing-scale callback renders cleanly
        // at the live drag coordinates on the destination display.
        if let targetKey {
            state.setActiveDisplayKey(targetKey, restoreSavedAnchor: false)
        }
        let computedSafeArea = Self.computeSafeArea(for: targetScreen, windowFrame: targetScreen.frame)
        if state.safeArea != computedSafeArea {
            state.safeArea = computedSafeArea
            state.markDirty()
        }

        if needsFrameMove {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            win.setFrame(targetScreen.frame, display: false)
            CATransaction.commit()
        }

        // Preserve OS Plane SLSSpace membership & floating level without stealing foreground app focus.
        let summonPos = state.spaceSummonSpring.position
        let summonTarget = state.spaceSummonSpring.target
        let desiredLevel: Int32 = (summonTarget >= 0.5 || summonPos > 0.02) ? summonedLevel : ambientLevel
        if !skyLight.isAttached && skyLight.isAvailable && win.windowNumber > 0 {
            _ = skyLight.attach(windowNumber: win.windowNumber, absoluteLevel: desiredLevel)
        }
        if skyLight.isAttached {
            skyLight.setLevel(desiredLevel)
        } else {
            let nsLevel = NSWindow.Level(rawValue: Int(desiredLevel))
            if win.level != nsLevel {
                win.level = nsLevel
            }
        }

        return true
    }

    private let summonedLevel: Int32 = Int32(CGWindowLevelForKey(.mainMenuWindow)) + 1
    private let ambientLevel: Int32 = Int32(CGWindowLevelForKey(.floatingWindow))

    var isUsingSkyLightSpace: Bool { skyLight.isAttached }
    var isInkHotKeyRegistered: Bool { globalHotkey.isInkHotKeyRegistered }

    func registerAuxiliaryOverlayWindow(_ windowNumber: Int) {
        skyLight.addAuxiliaryWindow(windowNumber)
    }

    func unregisterAuxiliaryOverlayWindow(_ windowNumber: Int) {
        skyLight.removeAuxiliaryWindow(windowNumber)
    }

    func attach(
        window: NSWindow,
        contentView: NSView,
        onGlobalHotkey: @escaping () -> Void,
        onInkHotkey: (() -> Void)? = nil,
        onPendingTransitionCompleted: (() -> Void)? = nil,
        onFullScreenExitFailed: (() -> Void)? = nil
    ) {
        detachWindow()
        self.window = window
        self.contentView = contentView
        self.onPendingTransitionCompleted = onPendingTransitionCompleted
        self.onFullScreenExitFailed = onFullScreenExitFailed
        if window.delegate == nil {
            window.delegate = self
        }
        installWindowLifecycleObservers(for: window)
        globalHotkey.registerOptionSpace(onTrigger: onGlobalHotkey, onInkTrigger: onInkHotkey)
    }

    /// Detaches observers, delegate, and window-specific transition state when the view leaves its window.
    func detachWindow() {
        removeWindowLifecycleObservers()
        if let win = window, win.delegate === self {
            win.delegate = nil
        }
        pendingTransition = nil
        isInNativeFullScreenTransition = false
        isDeminiaturizing = false
        window = nil
        contentView = nil
    }

    func shutdown() {
        detachWindow()
        onPendingTransitionCompleted = nil
        onFullScreenExitFailed = nil
        stopAmbientMouseMonitors()
        globalHotkey.unregister()
        skyLight.detach()
    }

    private func isWindowMutationBlocked(_ win: NSWindow) -> Bool {
        win.styleMask.contains(.fullScreen)
            || isInNativeFullScreenTransition
            || win.isMiniaturized
            || isDeminiaturizing
    }

    private func installWindowLifecycleObservers(for win: NSWindow) {
        removeWindowLifecycleObservers()
        let nc = NotificationCenter.default
        let willEnter = nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: win, queue: .main) { [weak self] _ in
            self?.isInNativeFullScreenTransition = true
        }
        let didEnter = nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: win, queue: .main) { [weak self] _ in
            guard let self, let w = self.window else { return }
            self.isInNativeFullScreenTransition = false
            // If a transition to OS Space arrived while macOS was mid-entering Full Screen, cleanly exit now.
            if let pending = self.pendingTransition, pending.mode == .osPlane, w.styleMask.contains(.fullScreen) {
                self.isInNativeFullScreenTransition = true
                w.toggleFullScreen(nil)
            }
        }
        let willExit = nc.addObserver(forName: NSWindow.willExitFullScreenNotification, object: win, queue: .main) { [weak self] _ in
            self?.isInNativeFullScreenTransition = true
        }
        let didExit = nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: win, queue: .main) { [weak self] _ in
            guard let self, let w = self.window else { return }
            self.isInNativeFullScreenTransition = false
            self.resumePendingTransitionIfReady(window: w)
        }
        let didDeminiaturize = nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: win, queue: .main) { [weak self] _ in
            guard let self, let w = self.window else { return }
            self.isDeminiaturizing = false
            self.resumePendingTransitionIfReady(window: w)
        }
        windowLifecycleObservers = [willEnter, didEnter, willExit, didExit, didDeminiaturize]

        if let front = NSWorkspace.shared.frontmostApplication, Self.isExternalApplication(front) {
            lastObservedExternalApp = front
        }
        let wsNC = NSWorkspace.shared.notificationCenter
        let didActivateApp = wsNC.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            if Self.isExternalApplication(app) {
                self.lastObservedExternalApp = app
                // Always keep `previousFrontApp` synced to the most recent external app in `.osPlane`
                // so switching App A -> overlay -> App B -> overlay never yields back to stale App A.
                self.previousFrontApp = (self.activeMode == .osPlane) ? app : nil
            } else if self.activeMode == .osPlane,
                      self.latestState?.isSummonedTarget == false {
                // User activated Superspace's floating Ambient Orb / Sky Capsule from an external app.
                self.capturePreviousAppForFloatingOverlay()
            } else if self.activeMode == .window {
                // User explicitly activated Superspace's main workspace window: never steal focus back.
                self.previousFrontApp = nil
            }
        }
        let didDeactivateApp = wsNC.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  Self.isExternalApplication(app) else { return }
            self.lastObservedExternalApp = app
        }
        workspaceAppObservers = [didActivateApp, didDeactivateApp]
    }

    private func removeWindowLifecycleObservers() {
        let nc = NotificationCenter.default
        for obs in windowLifecycleObservers {
            nc.removeObserver(obs)
        }
        windowLifecycleObservers.removeAll()
        let wsNC = NSWorkspace.shared.notificationCenter
        for obs in workspaceAppObservers {
            wsNC.removeObserver(obs)
        }
        workspaceAppObservers.removeAll()
    }

    private func resumePendingTransitionIfReady(window w: NSWindow) {
        guard !isWindowMutationBlocked(w) else {
            // If we just deminiaturized into a native Full Screen window while .osPlane is pending, exit Full Screen now.
            if let pending = pendingTransition,
               pending.mode == .osPlane,
               w.styleMask.contains(.fullScreen),
               !isInNativeFullScreenTransition,
               !w.isMiniaturized {
                isInNativeFullScreenTransition = true
                w.toggleFullScreen(nil)
            }
            return
        }
        guard let pending = pendingTransition else { return }
        pendingTransition = nil
        let desiredMode = latestState?.presentationMode ?? pending.mode
        let desiredSummoned = latestState?.isSummonedTarget ?? pending.summoned
        if desiredMode != activeMode {
            transition(window: w, to: desiredMode, summoned: desiredSummoned)
        }
        if let cb = onPendingTransitionCompleted {
            cb()
        } else if let st = latestState {
            sync(state: st, scene: nil, inHarnessMode: false)
        }
    }

    // MARK: - NSWindowDelegate (Explicit Native Full Screen Failure Handling & Focus Ownership)

    func windowDidBecomeKey(_ notification: Notification) {
        guard let win = notification.object as? NSWindow, win === self.window else { return }
        if activeMode == .window {
            // User explicitly focused Superspace's main workspace window: never yield focus away.
            previousFrontApp = nil
        } else if activeMode == .osPlane && latestState?.isSummonedTarget == false {
            capturePreviousAppForFloatingOverlay()
        }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        guard window === self.window else { return }
        isInNativeFullScreenTransition = false
        resumePendingTransitionIfReady(window: window)
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        guard window === self.window else { return }
        isInNativeFullScreenTransition = false
        let failedMode = pendingTransition?.mode
        pendingTransition = nil
        if failedMode == .osPlane, window.styleMask.contains(.fullScreen) {
            // macOS refused to exit native Full Screen; canonically roll back & persist .window mode.
            onFullScreenExitFailed?()
        }
    }

    deinit {
        shutdown()
    }

    /// Synchronizes hardware safe-area insets synchronously BEFORE `prepareScene` so window moves or
    /// resizes across a MacBook Pro notch never lag by a frame.
    func syncSafeAreaIfNeeded(state: WorkspaceState, inHarnessMode: Bool) {
        guard !inHarnessMode, let win = window else { return }
        syncSafeArea(for: win, state: state)
    }

    /// Synchronizes macOS window chrome, `SLSSpace` level, screen frame, and click-through monitors
    /// with the latest `WorkspaceState` + `RenderScene`. Safe to call every frame (no-ops when unchanged).
    func sync(state: WorkspaceState, scene: RenderScene?, inHarnessMode: Bool) {
        self.latestState = state
        guard !inHarnessMode, let win = window else { return }

        if activeMode != state.presentationMode {
            transition(window: win, to: state.presentationMode, summoned: state.isSummonedTarget)
        } else if pendingTransition != nil {
            pendingTransition = nil
        }

        // Always sync hardware safe-area insets (handles OS Space, macOS Full Screen, and multi-monitor moves!)
        syncSafeArea(for: win, state: state)

        // While gracefully exiting macOS native Full Screen before entering OS Plane, wait for didExitFullScreen
        // so we never attach SkyLight SLSSpace or modify styleMask/mouse-passthrough on a native fullscreen window.
        guard state.presentationMode == .osPlane && activeMode == .osPlane else {
            state.isSkyLightSpaceActive = false
            skyLight.setWindowBlurRadius(0, windowNumber: win.windowNumber)
            ambientHoverIntentTimer?.invalidate()
            ambientHoverIntentTimer = nil
            suppressAmbientHoverUntilExit = false
            if state.ambientPointerHovering {
                state.ambientPointerHovering = false
                state.syncAmbientPillSpring()
            }
            return
        }

        state.isSkyLightSpaceActive = skyLight.isAttached
        ambientInteractiveRectsViewPt = scene?.ambientInteractiveRectsPt ?? []

        let summonPos = state.spaceSummonSpring.position
        let summonTarget = state.spaceSummonSpring.target
        let inAmbientCollapsed = (summonTarget < 0.5 && summonPos < 0.08)

        // Drive live OS-level WindowServer background blur strictly during the summon/dismiss transition
        // (0pt when tucked in Ambient Sky, up to 56pt mid-transition, and 0pt again once 100% opaque at rest).
        let desiredBlur: Int32 = (summonPos <= 0.015 || summonPos >= 0.99)
            ? 0
            : Int32((smoothstep(0.015, 0.85, Float(summonPos)) * 56.0).rounded())
        skyLight.setWindowBlurRadius(desiredBlur, windowNumber: win.windowNumber)

        // Dynamically step SLSSpace / window level between Full-Bleed OS Plane (above menu bar) and Ambient Floating Sky
        let desiredLevel: Int32 = (summonTarget >= 0.5 || summonPos > 0.02) ? summonedLevel : ambientLevel
        if !skyLight.isAttached && skyLight.isAvailable && win.windowNumber > 0 {
            _ = skyLight.attach(windowNumber: win.windowNumber, absoluteLevel: desiredLevel)
        }
        if skyLight.isAttached {
            skyLight.setLevel(desiredLevel)
        } else {
            let nsLevel = NSWindow.Level(rawValue: Int(desiredLevel))
            if win.level != nsLevel {
                win.level = nsLevel
            }
        }

        if inAmbientCollapsed {
            ensureAmbientMouseMonitors()
            updateClickThroughForCurrentPointer()
        } else {
            stopAmbientMouseMonitors()
            if win.ignoresMouseEvents {
                win.ignoresMouseEvents = false
            }
            isAmbientClickThroughActive = false
        }
    }

    /// Captures the external macOS application that was frontmost before activating Superspace's
    /// floating Ambient Orb / Sky Capsule / Quick Capture overlay.
    /// Strictly no-ops in `.window` mode so we never steal focus from the main workspace window.
    func capturePreviousAppForFloatingOverlay() {
        guard activeMode == .osPlane else {
            previousFrontApp = nil
            return
        }
        if let front = NSWorkspace.shared.frontmostApplication,
           Self.isExternalApplication(front) {
            lastObservedExternalApp = front
            previousFrontApp = front
        } else if let observed = lastObservedExternalApp,
                  Self.isExternalApplication(observed) {
            // Always refresh to the latest observed external app (never leave a stale prior app pinned).
            previousFrontApp = observed
        }
    }

    /// Cooperatively yields activation back to the previously active external macOS application
    /// (`NSApp.yieldActivation(to:)` on macOS 14+ + `activate(options: [])`), then clears the saved reference.
    /// Guarded so we never steal focus when the user is in Superspace's main workspace window.
    func yieldFocusToPreviousAppIfNeeded() {
        guard activeMode == .osPlane else {
            previousFrontApp = nil
            return
        }
        guard let prev = previousFrontApp else { return }
        previousFrontApp = nil
        guard Self.isExternalApplication(prev) else { return }
        if #available(macOS 14.0, *) {
            NSApp.yieldActivation(to: prev)
        }
        prev.activate(options: [])
    }

    /// Called right before summoning (`0 -> 1`) so we remember the user's previous app and focus Superspace cleanly.
    func willSummonOSPlane() {
        guard let win = window else { return }
        if latestState?.isDraggingAmbientCapsule == true {
            return
        }
        // Never mutate frame on a window currently in/transitioning native Full Screen or miniaturized.
        if win.isMiniaturized && !isDeminiaturizing {
            isDeminiaturizing = true
            pendingTransition = (mode: .osPlane, summoned: true)
            win.deminiaturize(nil)
            return
        }
        guard !isWindowMutationBlocked(win) else { return }
        capturePreviousAppForFloatingOverlay()
        // Honor the user's chosen ambient display (if still connected) instead of snapping back to another screen.
        if let activeScreen = preferredOverlayScreen(for: latestState, fallbackWindow: win) {
            if !win.frame.equalTo(activeScreen.frame) {
                win.setFrame(activeScreen.frame, display: true)
            }
            if let st = latestState {
                syncSafeArea(for: win, screenOverride: activeScreen, state: st)
            }
        }
        win.ignoresMouseEvents = false
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    /// Called right after collapsing (`1 -> 0`) into Ambient Floating Sky to cooperatively yield focus back to the previous Mac app.
    func didCollapseToAmbientSky() {
        yieldFocusToPreviousAppIfNeeded()
    }

    // MARK: - Window <-> OS Plane Transition

    private func transition(window win: NSWindow, to mode: WindowPresentationMode, summoned: Bool) {
        // AppKit throws NSInternalInconsistencyException inside `-[NSWindow setStyleMask:]` if
        // `.fullScreen` is removed directly or styleMask is mutated during a native Full Screen transition
        // or while miniaturized. Defer mutations until AppKit posts `didExitFullScreen` / `didDeminiaturize`.
        if isWindowMutationBlocked(win) {
            pendingTransition = (mode: mode, summoned: summoned)
            if win.isMiniaturized && !isDeminiaturizing {
                isDeminiaturizing = true
                win.deminiaturize(nil)
            } else if mode == .osPlane && win.styleMask.contains(.fullScreen) && !isInNativeFullScreenTransition {
                isInNativeFullScreenTransition = true
                win.toggleFullScreen(nil)
            }
            return
        }

        pendingTransition = nil
        activeMode = mode

        switch mode {
        case .osPlane:
            if savedWindowFrame == nil {
                savedWindowFrame = win.frame
            }
            capturePreviousAppForFloatingOverlay()
            let targetScreen = preferredOverlayScreen(for: latestState, fallbackWindow: win)
            if !win.styleMask.contains(.fullScreen) && win.styleMask != [.borderless] {
                win.styleMask = [.borderless]
            }
            win.isOpaque = false
            win.backgroundColor = .clear
            win.hasShadow = false
            win.isMovable = false
            win.isMovableByWindowBackground = false
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            if let screenFrame = targetScreen?.frame, !win.frame.equalTo(screenFrame) {
                win.setFrame(screenFrame, display: true)
            }
            if let st = latestState {
                syncSafeArea(for: win, screenOverride: targetScreen, state: st)
            }

            if summoned {
                win.ignoresMouseEvents = false
                NSApp.activate(ignoringOtherApps: true)
                win.makeKeyAndOrderFront(nil)
            } else {
                win.orderFrontRegardless()
            }

            let level = summoned ? summonedLevel : ambientLevel
            let attached = skyLight.attach(windowNumber: win.windowNumber, absoluteLevel: level)
            if !attached {
                win.level = NSWindow.Level(rawValue: Int(level))
            }

        case .window:
            previousFrontApp = nil
            stopAmbientMouseMonitors()
            skyLight.setWindowBlurRadius(0, windowNumber: win.windowNumber)
            skyLight.detach()
            win.ignoresMouseEvents = false
            win.level = .normal
            win.collectionBehavior = [.fullScreenPrimary]
            if !win.styleMask.contains(.fullScreen) {
                win.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            }
            win.titleVisibility = .hidden
            win.titlebarAppearsTransparent = true
            win.isOpaque = true
            win.backgroundColor = NSColor(calibratedRed: 0.024, green: 0.031, blue: 0.052, alpha: 1.0)
            win.hasShadow = true
            win.isMovable = true
            win.isMovableByWindowBackground = false
            if let saved = savedWindowFrame {
                win.setFrame(saved, display: true)
                savedWindowFrame = nil
            } else {
                win.setFrame(NSRect(x: 120, y: 120, width: 1360, height: 860), display: true)
                win.center()
            }
            NSApp.activate(ignoringOtherApps: true)
            win.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - Ambient Click-Through Hit-Testing

    func cancelPendingAmbientHoverIntent(suppressUntilExit: Bool = false) {
        ambientHoverIntentTimer?.invalidate()
        ambientHoverIntentTimer = nil
        if suppressUntilExit {
            suppressAmbientHoverUntilExit = true
        }
    }

    func setAmbientContextMenuOpen(_ open: Bool) {
        isAmbientContextMenuOpen = open
        if open {
            ambientTuckTimer?.invalidate()
            ambientTuckTimer = nil
            ambientHoverIntentTimer?.invalidate()
            ambientHoverIntentTimer = nil
            if let win = window, win.ignoresMouseEvents {
                win.ignoresMouseEvents = false
            }
        } else {
            updateClickThroughForCurrentPointer()
        }
    }

    private func ensureAmbientMouseMonitors() {
        guard globalMouseMonitor == nil else { return }
        isAmbientClickThroughActive = true
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
            self?.updateClickThroughForCurrentPointer()
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            self?.updateClickThroughForCurrentPointer()
            return event
        }
    }

    private func stopAmbientMouseMonitors() {
        ambientTuckTimer?.invalidate()
        ambientTuckTimer = nil
        ambientHoverIntentTimer?.invalidate()
        ambientHoverIntentTimer = nil
        suppressAmbientHoverUntilExit = false
        if let g = globalMouseMonitor {
            NSEvent.removeMonitor(g)
            globalMouseMonitor = nil
        }
        if let l = localMouseMonitor {
            NSEvent.removeMonitor(l)
            localMouseMonitor = nil
        }
        isAmbientClickThroughActive = false
    }

    private func updateClickThroughForCurrentPointer() {
        guard isAmbientClickThroughActive, let win = window, let view = contentView else { return }
        if isAmbientContextMenuOpen || (latestState?.isDraggingAmbientCapsule == true) {
            ambientTuckTimer?.invalidate()
            ambientTuckTimer = nil
            ambientHoverIntentTimer?.invalidate()
            ambientHoverIntentTimer = nil
            if win.ignoresMouseEvents {
                win.ignoresMouseEvents = false
            }
            return
        }
        let screenPt = NSEvent.mouseLocation
        let winPt = win.convertPoint(fromScreen: screenPt)
        let viewPt = view.convert(winPt, from: nil)
        let hitInteractive = ambientInteractiveRectsViewPt.contains(where: { $0.contains(viewPt) })
        let shouldIgnore = !hitInteractive
        if win.ignoresMouseEvents != shouldIgnore {
            win.ignoresMouseEvents = shouldIgnore
        }

        // Intentional hover-dwell (0.32s) for Auto-Tuck Pearl Orb, silent in Orb-Only mode,
        // and gentle 0.45s grace before tucking once the cursor exits.
        guard let st = latestState else { return }
        if hitInteractive {
            ambientTuckTimer?.invalidate()
            ambientTuckTimer = nil
            switch st.ambientOrbMode {
            case .autoTuck:
                if !st.ambientPointerHovering && !suppressAmbientHoverUntilExit && ambientHoverIntentTimer == nil {
                    ambientHoverIntentTimer = Timer.scheduledTimer(withTimeInterval: 0.32, repeats: false) { [weak self] _ in
                        guard let self else { return }
                        self.ambientHoverIntentTimer = nil
                        guard self.isAmbientClickThroughActive,
                              !self.isAmbientContextMenuOpen,
                              let win = self.window,
                              let view = self.contentView,
                              let s = self.latestState,
                              s.ambientOrbMode == .autoTuck,
                              !s.isDraggingAmbientCapsule,
                              !s.isRepositioningAmbientOrb,
                              !self.suppressAmbientHoverUntilExit else {
                            return
                        }
                        let curScreenPt = NSEvent.mouseLocation
                        let curWinPt = win.convertPoint(fromScreen: curScreenPt)
                        let curViewPt = view.convert(curWinPt, from: nil)
                        let stillInside = self.ambientInteractiveRectsViewPt.contains(where: { $0.contains(curViewPt) })
                        if stillInside && !s.ambientPointerHovering {
                            s.ambientPointerHovering = true
                            s.syncAmbientPillSpring()
                        }
                    }
                }
            case .orbOnly:
                ambientHoverIntentTimer?.invalidate()
                ambientHoverIntentTimer = nil
                if st.ambientPointerHovering {
                    st.ambientPointerHovering = false
                    st.syncAmbientPillSpring()
                }
            case .alwaysBar:
                ambientHoverIntentTimer?.invalidate()
                ambientHoverIntentTimer = nil
            }
        } else {
            suppressAmbientHoverUntilExit = false
            ambientHoverIntentTimer?.invalidate()
            ambientHoverIntentTimer = nil
            if st.ambientPointerHovering && ambientTuckTimer == nil {
                ambientTuckTimer = Timer.scheduledTimer(withTimeInterval: 0.45, repeats: false) { [weak self] _ in
                    guard let self else { return }
                    self.ambientTuckTimer = nil
                    if let s = self.latestState, s.ambientPointerHovering {
                        s.ambientPointerHovering = false
                        s.syncAmbientPillSpring()
                        // If Superspace is still active in collapsed Ambient Sky with no active overlay/composer,
                        // cooperatively yield activation back to the user's previous external app on tuck.
                        if self.activeMode == .osPlane,
                           !s.isSummonedTarget,
                           !s.composerFocused,
                           !s.ambientDialogueOpen,
                           !s.voiceModeActive,
                           !s.newSessionSheet.isOpen,
                           !s.pairHostSheet.isOpen,
                           !s.goalLauncherSheet.isOpen,
                           NSApp.isActive {
                            self.yieldFocusToPreviousAppIfNeeded()
                        }
                    }
                }
            }
        }
    }

    private func syncSafeArea(for win: NSWindow, screenOverride: NSScreen? = nil, state: WorkspaceState) {
        guard let screen = screenOverride ?? win.screen ?? NSScreen.main else { return }
        if let key = Self.displayKey(for: screen) {
            state.setActiveDisplayKey(key, restoreSavedAnchor: !state.isDraggingAmbientCapsule)
        }
        let computed = Self.computeSafeArea(for: screen, windowFrame: win.frame)
        if state.safeArea != computed {
            state.safeArea = computed
            state.markDirty()
        }
    }

    private func screenUnderPointer() -> NSScreen? {
        let loc = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(loc) })
    }
}
