//
//  GestureEngine.swift
//  BallGesture
//
//  Owns the CGEventTap and turns mouse movement, while a trigger key is held,
//  into scroll events (Scroll Mode), pinch/zoom events (Zoom Mode), system
//  gestures (Gesture Mode), or the drags, scrolls and pinches a 3D view uses
//  to pan, zoom and rotate (3D Mode). While the pointer moves, chosen keys
//  also click like mouse buttons (the auto mouse layer). Shift + trackpad
//  scrolling can also be flipped per app.
//

import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import os

/// Reflects whether the CGEventTap is actually alive, for the menu panel and the settings window.
/// Accessibility permission can be granted *after* launch (or after the app
/// bundle was reinstalled, which invalidates the previous grant), so this is
/// not the same thing as `AccessibilityPermission.isTrusted` — it's whether
/// our own tap creation has actually succeeded.
enum TapStatus: Equatable {
    case notStarted
    /// Tap creation failed (almost always: Accessibility permission not
    /// granted yet, or granted to a now-replaced app bundle after
    /// a reinstall). Retrying on a timer.
    case retrying
    case running
}

@MainActor
final class GestureEngine: ObservableObject {
    static let shared = GestureEngine()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.noki.BallGesture",
        category: "GestureEngine"
    )

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retryTimer: Timer?

    private var gestureAccumulatedX = 0.0
    private var gestureAccumulatedY = 0.0
    private var hasTriggeredGesture = false
    /// Keycode whose keyUp must be swallowed after a key-capture keyDown,
    /// so the captured key doesn't leak a stray keyUp to other apps.
    private var pendingCaptureSwallowKeyCode: Int64?
    /// Keys whose current press was swallowed. A keyUp is only swallowed
    /// when its keyDown was: if the system saw the keyDown (the tap was
    /// briefly disabled, or Secure Input hid it from the tap), it must also
    /// see the keyUp, or it keeps the key held. F14 and F15 adjust display
    /// brightness, so a stuck F15 pins brightness at maximum with its HUD up.
    private var swallowedKeyDowns: Set<Int64> = []

    /// Cursor position captured the instant a mode starts. `CGAssociateMouseAndMouseCursorPosition(0)`
    /// is supposed to stop the OS from moving the cursor while it's disassociated, but on real
    /// hardware (trackball + driver utility) the cursor still visibly drifts even though
    /// `CGEvent(source: nil)?.location` keeps reporting the *locked* position — i.e. the "logical"
    /// location we read back is not reliable evidence that the on-screen cursor hasn't moved. So the
    /// warp fallback below does not condition on comparing current vs. locked position: it
    /// unconditionally re-warps on every mouseMoved, plus on a ~60Hz timer as a second safety net
    /// (in case something outside our tap, e.g. a trackball driver, injects its own cursor moves).
    /// `CGWarpMouseCursorPosition` posts no events of its own, so this cannot create a feedback loop
    /// through the tap.
    private var lockedCursorPosition: CGPoint?
    private var cursorPinTimer: Timer?

    /// Last cursor position observed while computing a mouseMoved delta.
    /// Mac Mouse Fix (a third-party mouse utility) intercepts
    /// raw HID mouse input with its own event tap and re-synthesizes the
    /// mouseMoved events our tap receives. Two consequences: (1) it may keep
    /// moving the on-screen cursor via its own synthetic events regardless of
    /// `CGAssociateMouseAndMouseCursorPosition`/our warp, and (2) its
    /// synthetic events are not guaranteed to carry non-zero
    /// mouseEventDeltaX/Y the way raw HID movement does. When the delta
    /// fields are both zero, this is used to derive a delta from the
    /// position change instead, so scrolling/zooming keeps working even if
    /// Mac Mouse Fix's events don't carry deltas.
    private var lastDeltaTrackingPosition: CGPoint?

    /// Trigger keys the HID system reported as held when their mode started.
    /// For these, a later "not held" reading is trustworthy, so a mode whose
    /// keyUp never reached the tap (the tap is disabled by timeout while the
    /// system is under heavy load, and events in that window bypass it) can
    /// be ended instead of turning ordinary pointer movement into scrolling.
    private var verifiableTriggerKeyCodes: Set<Int64> = []
    /// The key that started each active mode; nil while the mode is off. A
    /// mode ends on the release of this key even if the assignment changed
    /// while it was held.
    private var scrollKeyCode: Int64?
    private var zoomKeyCode: Int64?
    private var gestureKeyCode: Int64?
    private var scrollActive: Bool { scrollKeyCode != nil }
    private var zoomActive: Bool { zoomKeyCode != nil }
    private var gestureActive: Bool { gestureKeyCode != nil }
    private var isAnyModeActive: Bool {
        scrollActive || zoomActive || gestureActive || threeDSession != nil
    }
    private var keyUpWatchdogTimer: Timer?

    /// One hold of a 3D trigger key. The binding is resolved from the
    /// frontmost app once, at keyDown, so the output never changes mid-drag.
    private struct ThreeDSession {
        let action: ThreeDAction
        let keyCode: Int64
        let binding: ThreeDBinding
        /// Where the pointer was at keyDown; it returns here at keyUp.
        let origin: CGPoint
        /// Where the synthesized drag currently is. For drag outputs the
        /// pointer itself moves (at its usual speed and acceleration) and
        /// this follows it; for the others the pointer stays pinned.
        var position: CGPoint
        var isDrag: Bool { GestureEngine.dragButton(for: binding.output) != nil }
        /// The sign Reverse gives the movement.
        var direction: Double { binding.reversed ? -1 : 1 }
        var isFirstScrollEvent = true
        /// Fractional wheel notches not yet posted.
        var wheelRemainder = 0.0
    }
    private var threeDSession: ThreeDSession?
    /// Apps whose Shift + trackpad scrolling is flipped, kept apart from the
    /// settings so the tap can skip every scroll event while this is empty.
    private var shiftScrollReversedBundleIDs: Set<String> = []
    /// Tags every scroll this app posts. Posted scrolls come back through the
    /// tap looking like a trackpad's, including momentum that outlives the
    /// key press, so neither their fields nor the active mode can identify them.
    private static let ownScrollMarker: Int64 = 0x42475343
    /// Pointer movement (px, after sensitivity) per wheel notch in 3D Mode.
    private static let threeDWheelStep = 8.0

    // MARK: Momentum scrolling
    //
    // Momentum is triggered by detecting a FLICK, not by releasing the
    // trigger key: while Scroll Mode is held, we track mouseMoved velocity;
    // if it was fast and then mouseMoved events stop arriving for a short
    // idle window, that's treated as "the ball was flicked and is now
    // spinning down on its own" and momentum begins immediately — even
    // though the trigger key may still be held. This deliberately does NOT
    // trigger on key release by itself, so that releasing the key after a
    // flick (a very natural motion) doesn't cut momentum off, and so that
    // holding the key without flicking never starts momentum.

    /// Exponential moving average of scroll speed (px/s, in the same
    /// already-sensitivity/direction-adjusted units posted to scroll
    /// events), updated on every Scroll Mode mouseMoved. This is the "real"
    /// speed the trigger's own physical scrolling (e.g. a trackball's own
    /// momentum) is producing; only once mouseMoved events stop arriving
    /// do we splice in our own synthetic decay (`momentumVelocityX/Y`) to
    /// continue the motion.
    private var scrollVelocityX = 0.0
    private var scrollVelocityY = 0.0
    private var lastVelocitySampleTime: CFAbsoluteTime?
    /// Smoothing factor for the velocity EMA (0...1, higher = more reactive to the latest sample).
    private static let velocityEMAAlpha = 0.35

    private var momentumActive = false
    private var momentumVelocityX = 0.0
    private var momentumVelocityY = 0.0
    private var momentumStartTime: CFAbsoluteTime?
    private var momentumTimer: Timer?
    private var isFirstMomentumTick = true
    private var isFirstScrollEventOfDrag = true

    /// Fires once mouseMoved events stop arriving for this long during
    /// Scroll Mode; if the tracked speed at that point is still above
    /// `momentumStartThreshold`, that's treated as a flick and momentum
    /// begins. Reset (cancelled + rescheduled) on every mouseMoved, so as
    /// long as real movement keeps arriving (e.g. a trackball ball still
    /// physically spinning down on its own), we just keep scrolling at its
    /// real reported speed and never touch this. 50-100ms is the
    /// recommended tunable range.
    private var flickDetectionTimer: Timer?
    private static let flickIdleDetectionInterval = 0.07

    /// A flick only starts momentum if speed at the idle-detection moment is at least this fast (px/s).
    private static let momentumStartThreshold = 120.0
    /// Momentum stops once decayed speed drops below this (px/s).
    private static let momentumStopThreshold = 8.0
    private static let momentumTickInterval = 1.0 / 60.0

    /// Maps `AppSettings.momentumStrength` (0...1, "looseness") to a decay
    /// half-life in seconds, then to a per-tick multiplicative decay factor.
    /// The 0.15s...1.5s half-life range below is the constant to tune.
    private static func momentumDecayFactorPerTick(strength: Double) -> Double {
        let clamped = min(max(strength, 0), 1)
        let halfLifeSeconds = 0.15 + clamped * 1.35
        return pow(0.5, momentumTickInterval / halfLifeSeconds)
    }

    // MARK: Auto mouse layer
    //
    // Movement of the chosen pointing device (or of any pointer) turns the
    // layer on; until the pointer has rested for `autoMouseTimeout`, the
    // layer's keys press and release mouse buttons instead of typing. Any
    // other key turns the layer off at once, so typing right after moving
    // the pointer is not delayed.

    private let pointingMonitor = PointingDeviceMonitor()
    private var pointingMonitorRetryTimer: Timer?
    private var autoMouseActive = false
    private var autoMouseExitTimer: Timer?
    /// Movement (device counts) since the pointer last rested, while the layer is off.
    private var autoMouseEntryMovement = 0
    private var lastAutoMouseMovementTime: CFAbsoluteTime = 0
    /// Movement needed to turn the layer on, so a slight bump while typing does not.
    private static let autoMouseEntryThreshold = 8
    /// Movement older than this does not count toward the threshold.
    private static let autoMouseEntryWindow = 0.3

    private struct LayerPress {
        let button: CGMouseButton
        let clickCount: Int64
        /// Whether the HID key state showed the key held at the press, so
        /// its release there can end the press if the keyUp is lost. Hold
        /// keys never are: their system state is released on purpose.
        let isVerifiable: Bool
        /// Set when a modifier key holds the button. The system still sees
        /// the modifier as down, so its flags are kept off the mouse events.
        var modifierFlags: CGEventFlags = []
        let pressedAt: CFAbsoluteTime
        let position: CGPoint
        /// Drag events posted while held, for the release log.
        var dragCount = 0
        /// Device movement since the press, until it passes `layerDragThreshold`.
        var pendingMovement = CGPoint.zero
        var isDragging = false
    }
    /// Movement a held layer button needs before it drags. The ball often
    /// still rolls a little as a key is pressed, and without this the
    /// press turns into a short drag that moves a tab or a window.
    private static let layerDragThreshold: CGFloat = 10
    /// Modifier swallowed by key capture whose release must be swallowed too.
    private var pendingCaptureSwallowModifier: Int64?
    /// An ordinary hold key pressed while the layer is on, swallowed until
    /// it is clear whether the key is held for the button or tapped to type.
    private struct PendingHoldKey {
        let button: CGMouseButton
        /// The swallowed press, posted again if the key turns out to be typed.
        let keyDown: CGEvent
        let timer: Timer
        /// Device movement since the press.
        var movement = CGPoint.zero
    }
    private var pendingHoldKeys: [Int64: PendingHoldKey] = [:]
    /// How long an ordinary hold key has to stay down to press its button.
    /// A shorter tap types the key, as home row mods tell a tap from a hold.
    private static let holdKeyTapTerm: TimeInterval = 0.2
    /// Tags key events this app posts again, so the tap lets them through.
    private static let repostedKeyMarker: Int64 = 0x42474B59
    /// Layer keys currently held, by keycode. A held key stays a mouse
    /// button until its keyUp, even if the layer times out meanwhile.
    private var layerPresses: [Int64: LayerPress] = [:]
    private var lastLayerClick: (button: CGMouseButton, time: CFAbsoluteTime, position: CGPoint, count: Int64)?
    /// Shortest time between a layer button's down and up. Keyboards that
    /// send a tapped key's down and up together make a click of 0 ms, and
    /// web views can miss its release, leaving the press to drag whatever
    /// is under the pointer as it moves.
    private static let layerMinimumClickDuration: TimeInterval = 0.05
    /// Releases waiting out `layerMinimumClickDuration`, by an ID that only grows.
    private var pendingLayerReleases: [Int: () -> Void] = [:]
    private var nextPendingLayerReleaseID = 0
    /// When and why the layer last turned off, for the log of layer keys that typed.
    private var lastAutoMouseExit: (time: CFAbsoluteTime, reason: String) = (0, "never on")
    /// When the pointer last moved, for the layer press log.
    private var lastPointerMoveTime: CFAbsoluteTime = 0

    @Published private(set) var pointingMonitorNeedsAccess = false

    private let settings = AppSettings.shared
    private var cancellables: Set<AnyCancellable> = []

    @Published private(set) var tapStatus: TapStatus = .notStarted

    private init() {
        pointingMonitor.onMove = { [weak self] dx, dy in
            self?.noteAutoMouseMovement(dx: dx, dy: dy)
        }
        settings.$autoMouseEnabled
            .combineLatest(settings.$autoMouseDevice)
            .sink { [weak self] enabled, device in
                self?.updatePointingMonitor(enabled: enabled, device: device)
            }
            .store(in: &cancellables)
        // Receiving on the next main-queue turn lets @Published finish
        // updating (it emits before the new value is stored), so the modes
        // end against the final state.
        settings.$isEnabled
            .removeDuplicates()
            .filter { !$0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    // With the engine off, a held trigger's keyUp passes
                    // through untouched, so the modes must end here or the
                    // cursor would stay pinned.
                    self?.endActiveModesIfNeeded()
                    self?.swallowedKeyDowns.removeAll()
                }
            }
            .store(in: &cancellables)
        settings.$threeDAppProfiles
            .sink { [weak self] profiles in
                self?.shiftScrollReversedBundleIDs = Set(
                    profiles.filter(\.reversesShiftTrackpadScroll).map(\.bundleID)
                )
            }
            .store(in: &cancellables)
    }

    /// Attempts to create the event tap. If it fails (almost always because
    /// the Accessibility permission has not been granted yet, or was granted
    /// to a previous build of the app bundle before a reinstall replaced it),
    /// this schedules a retry every 2 seconds so the app starts working as
    /// soon as permission is granted, with no relaunch required.
    func start() {
        guard eventTap == nil else { return }

        // NOTE: intentionally NOT subscribing to .otherMouseDown (middle/side
        // buttons) here. Mac Mouse Fix synthesizes its own auxiliary mouse
        // button events as part of its click-and-drag scroll emulation, and
        // those were incorrectly detected as "the user clicked" — stopping
        // momentum scrolling that hadn't actually been interrupted by a real
        // click. Left/right clicks are unambiguous real user actions.
        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let trusted = AccessibilityPermission.isTrusted
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: eventTapCallback,
            userInfo: selfPtr
        ) else {
            Self.logger.error(
                "Event tap creation FAILED (AXIsProcessTrusted=\(trusted, privacy: .public)). Will retry in 2s."
            )
            tapStatus = .retrying
            scheduleRetry()
            return
        }

        Self.logger.notice("Event tap created successfully (AXIsProcessTrusted=\(trusted, privacy: .public)).")

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        tapStatus = .running
        retryTimer?.invalidate()
        retryTimer = nil
        releaseTriggerKeys()
    }

    /// Posts a keyUp for every trigger key, so a press the system saw before
    /// the tap existed (or while it was off) does not stay held.
    private func releaseTriggerKeys() {
        for keyCode in settings.triggerKeyCodes {
            CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false)?.post(tap: .cghidEventTap)
        }
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    /// Ends every active mode (scroll, zoom, gesture, 3D, momentum, layer) so
    /// the cursor is never left detached from the mouse and an in-progress
    /// pinch gesture is always closed out. Called at app termination and when
    /// the app is turned off.
    func endActiveModesIfNeeded() {
        cancelFlickDetection()
        if scrollActive {
            endScrollMode(reason: "modes ended")
        }
        if zoomActive {
            endZoomMode(reason: "modes ended")
        }
        if gestureActive {
            endGestureMode(reason: "modes ended")
        }
        if threeDSession != nil {
            endThreeDMode(reason: "modes ended")
        }
        if momentumActive {
            stopMomentum(reason: "modes ended")
        }
        releaseLayerPresses()
        exitAutoMouseLayer(reason: "modes ended")
        lockedCursorPosition = nil
        lastDeltaTrackingPosition = nil
    }

    /// Current global cursor position, used to pin the cursor while a mode is active.
    private func currentCursorPosition() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func disassociateCursor() {
        let result = CGAssociateMouseAndMouseCursorPosition(0)
        let position = currentCursorPosition()
        lockedCursorPosition = position
        lastDeltaTrackingPosition = position
        Self.logger.notice(
            "Cursor disassociated (result=\(result.rawValue, privacy: .public)), locked at \(String(describing: self.lockedCursorPosition), privacy: .public)."
        )
        startCursorPinTimer()
    }

    private func reassociateCursor() {
        stopCursorPinTimer()
        let result = CGAssociateMouseAndMouseCursorPosition(1)
        Self.logger.notice("Cursor reassociated (result=\(result.rawValue, privacy: .public)).")
        lockedCursorPosition = nil
        lastDeltaTrackingPosition = nil
    }

    /// Second safety net alongside the per-mouseMoved warp in `pinCursorIfNeeded`:
    /// re-warps on a timer too, in case the cursor is being moved by something
    /// that doesn't go through our tap's mouseMoved handling at all (e.g. a
    /// trackball driver utility injecting its own cursor position updates).
    private func startCursorPinTimer() {
        stopCursorPinTimer()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pinCursorIfNeeded(source: "timer") }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorPinTimer = timer
    }

    private func stopCursorPinTimer() {
        cursorPinTimer?.invalidate()
        cursorPinTimer = nil
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            Self.logger.notice(
                "Event tap was disabled (timeout or user input); re-enabling. layerPresses=\(self.layerPresses.count, privacy: .public)"
            )
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            // Key events in the disabled window bypassed the tap, so a keyUp may be gone.
            endModesWhoseKeyUpWasLost(eventsWereMissed: true)
            return Unmanaged.passRetained(event)
        }

        switch type {
        case .keyDown, .keyUp:
            return handleKeyEvent(type: type, event: event)
        case .flagsChanged:
            return handleFlagsChanged(event: event)
        case .mouseMoved:
            return handleMouseMoved(event: event)
        case .leftMouseUp, .rightMouseUp:
            logMouseButton(type: type, event: event)
            return Unmanaged.passRetained(event)
        case .leftMouseDown, .rightMouseDown:
            logMouseButton(type: type, event: event)
            // A click during momentum scrolling should stop it, so an
            // in-flight inertial scroll doesn't keep scrolling the page out
            // from under an unrelated click. Always pass the click through
            // unmodified either way — we only ever observe it here.
            if momentumActive {
                let typeName = type == .leftMouseDown ? "left" : "right"
                stopMomentum(reason: "\(typeName) mouse click")
            }
            return Unmanaged.passRetained(event)
        case .scrollWheel:
            reverseShiftScrollIfNeeded(event: event)
            return Unmanaged.passRetained(event)
        default:
            return Unmanaged.passRetained(event)
        }
    }

    /// Flips a trackpad scroll made with Shift held when the frontmost app
    /// has asked for it. Every scroll on the system passes through here, so
    /// the frontmost app is looked up last. Mouse wheels are not continuous
    /// and stay as they are.
    private func reverseShiftScrollIfNeeded(event: CGEvent) {
        guard !shiftScrollReversedBundleIDs.isEmpty,
              settings.isEnabled,
              event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
              event.flags.contains(.maskShift),
              event.getIntegerValueField(.eventSourceUserData) != Self.ownScrollMarker,
              let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
              shiftScrollReversedBundleIDs.contains(bundleID)
        else { return }
        event.negateScrollAxes()
    }

    /// Logs every left and right press and release, whether from the
    /// device or posted by this app, to trace clicks that turn into drags.
    /// Debug level keeps clicks and their positions out of the stored log.
    private func logMouseButton(type: CGEventType, event: CGEvent) {
        let name: String
        switch type {
        case .leftMouseDown: name = "leftDown"
        case .leftMouseUp: name = "leftUp"
        case .rightMouseDown: name = "rightDown"
        default: name = "rightUp"
        }
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        let posted = pid == Int64(ProcessInfo.processInfo.processIdentifier)
        Self.logger.debug(
            "Mouse \(name, privacy: .public) posted=\(posted, privacy: .public) pid=\(pid, privacy: .public) count=\(event.getIntegerValueField(.mouseEventClickState), privacy: .public) at=(\(Int(event.location.x), privacy: .public),\(Int(event.location.y), privacy: .public))"
        )
    }

    private func handleKeyEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if event.getIntegerValueField(.eventSourceUserData) == Self.repostedKeyMarker {
            return Unmanaged.passRetained(event)
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let result = routeKeyEvent(type: type, event: event)
        if type == .keyDown {
            if result == nil {
                swallowedKeyDowns.insert(keyCode)
            } else {
                swallowedKeyDowns.remove(keyCode)
            }
            return result
        }
        if result == nil, swallowedKeyDowns.remove(keyCode) == nil {
            return Unmanaged.passRetained(event)
        }
        return result
    }

    private func routeKeyEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        // Diagnostic: shows whether a given physical key press (e.g. a
        // keyboard combo sending F15) reaches the tap at all, and whether it
        // arrives as a real hold or as an instant tap. Debug level: every
        // keystroke on the system passes through here, and the callback must
        // stay light so the tap is not disabled by timeout under load.
        Self.logger.debug(
            "\(type == .keyDown ? "keyDown" : "keyUp", privacy: .public) keyCode=\(keyCode, privacy: .public) repeat=\(isRepeat, privacy: .public)"
        )

        // The key recorder in the settings window takes priority over normal handling.
        if settings.captureTarget != nil {
            return routeKeyEventWhileCapturing(type: type, keyCode: keyCode, event: event)
        }

        if layerPresses[keyCode] != nil {
            if type == .keyUp {
                releaseLayerPress(keyCode: keyCode)
            }
            return nil
        }
        if pendingHoldKeys[keyCode] != nil {
            if type == .keyUp {
                typePendingHoldKey(keyCode, keyUp: event)
            }
            return nil
        }
        if type == .keyDown, !pendingHoldKeys.isEmpty {
            // Another key while a hold key waits means typing. The hold key
            // goes first and this key follows it, so their order is kept.
            typePendingHoldKeys()
            event.copy()?.post(tap: .cghidEventTap)
            return nil
        }

        guard settings.isEnabled else {
            return Unmanaged.passRetained(event)
        }

        if autoMouseActive, type == .keyDown, let button = settings.autoMouseButton(forKeyCode: keyCode) {
            if !isRepeat {
                pressLayerButton(Self.mouseButton(for: button), keyCode: keyCode)
            }
            return nil
        }
        if autoMouseActive, type == .keyDown, !isRepeat,
           let button = settings.autoMouseButton(forHoldKeyCode: keyCode),
           holdPendingKey(keyCode, button: Self.mouseButton(for: button), keyDown: event) {
            return nil
        }

        if type == .keyUp, endModesHeldBy(keyCode) {
            return nil
        }
        // The release of a key whose press was swallowed, e.g. after the
        // watchdog already ended its mode, must not reach other apps alone.
        if type == .keyUp, swallowedKeyDowns.contains(keyCode) {
            return nil
        }
        // Auto-repeat of the key that started a mode.
        if type == .keyDown, isHoldingModeKey(keyCode) {
            return nil
        }

        if type == .keyDown,
           let action = settings.triggerAction(forKeyCode: keyCode, modifiers: Self.heldModifiers(of: event)) {
            beginMode(action, keyCode: keyCode)
            return nil
        }

        if type == .keyDown, autoMouseActive {
            exitAutoMouseLayer(reason: "other key pressed (keyCode=\(keyCode))")
        } else if type == .keyDown, !isRepeat, settings.autoMouseEnabled,
                  settings.autoMouseButton(forKeyCode: keyCode) != nil {
            let now = CFAbsoluteTimeGetCurrent()
            Self.logger.notice(
                "Layer key typed keyCode=\(keyCode, privacy: .public): layer off for \(Int((now - self.lastAutoMouseExit.time) * 1000), privacy: .public) ms (\(self.lastAutoMouseExit.reason, privacy: .public)) msSinceMove=\(Int((now - self.lastPointerMoveTime) * 1000), privacy: .public) entryMovement=\(self.autoMouseEntryMovement, privacy: .public)"
            )
        }
        return Unmanaged.passRetained(event)
    }

    private func routeKeyEventWhileCapturing(type: CGEventType, keyCode: Int64, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .keyDown, keyCode == Int64(kVK_Escape) {
            // Esc cancels recording rather than becoming the key.
            settings.cancelCapture()
            pendingCaptureSwallowKeyCode = keyCode
            return nil
        }
        if type == .keyDown {
            if settings.handleCapturedKeyCode(keyCode, modifiers: Self.heldModifiers(of: event)) {
                Self.logger.notice("Captured keyCode=\(keyCode, privacy: .public) for trigger key assignment.")
                pendingCaptureSwallowKeyCode = keyCode
                return nil
            }
        } else if type == .keyUp, pendingCaptureSwallowKeyCode == keyCode {
            pendingCaptureSwallowKeyCode = nil
            return nil
        }
        return Unmanaged.passRetained(event)
    }

    /// Starts the mode a trigger key asks for, unless it is already on.
    private func beginMode(_ action: TriggerAction, keyCode: Int64) {
        switch action {
        case .scroll where !scrollActive:
            if momentumActive {
                stopMomentum(reason: "new Scroll Mode started")
            }
            cancelFlickDetection()
            scrollKeyCode = keyCode
            isFirstScrollEventOfDrag = true
            resetScrollVelocityTracking()
            disassociateCursor()
            recordTriggerVerifiability(keyCode)
            Self.logger.notice("Scroll Mode STARTED (keyCode=\(keyCode, privacy: .public)).")
        case .zoom where !zoomActive:
            zoomKeyCode = keyCode
            disassociateCursor()
            recordTriggerVerifiability(keyCode)
            postZoomEvent(phase: .began, magnification: 0)
            Self.logger.notice("Zoom Mode STARTED (keyCode=\(keyCode, privacy: .public)).")
        case .gesture where !gestureActive:
            gestureKeyCode = keyCode
            gestureAccumulatedX = 0.0
            gestureAccumulatedY = 0.0
            hasTriggeredGesture = false
            disassociateCursor()
            recordTriggerVerifiability(keyCode)
            Self.logger.notice("Gesture Mode STARTED (keyCode=\(keyCode, privacy: .public)).")
        case .threeD(let threeDAction) where threeDSession?.action != threeDAction:
            beginThreeDMode(threeDAction, keyCode: keyCode)
        default:
            break
        }
    }

    /// Whether `keyCode` started a mode that is still active.
    private func isHoldingModeKey(_ keyCode: Int64) -> Bool {
        scrollKeyCode == keyCode || zoomKeyCode == keyCode || gestureKeyCode == keyCode
            || threeDSession?.keyCode == keyCode
    }

    /// Ends every active mode started by `keyCode`; true if there was one.
    private func endModesHeldBy(_ keyCode: Int64) -> Bool {
        var ended = false
        if scrollKeyCode == keyCode {
            endScrollMode(reason: "keyUp")
            ended = true
        }
        if zoomKeyCode == keyCode {
            endZoomMode(reason: "keyUp")
            ended = true
        }
        if gestureKeyCode == keyCode {
            endGestureMode(reason: "keyUp")
            ended = true
        }
        if threeDSession?.keyCode == keyCode {
            endThreeDMode(reason: "keyUp")
            ended = true
        }
        return ended
    }

    private static func heldModifiers(of event: CGEvent) -> KeyBinding.Modifiers {
        var modifiers: KeyBinding.Modifiers = []
        if event.flags.contains(.maskControl) { modifiers.insert(.control) }
        if event.flags.contains(.maskAlternate) { modifiers.insert(.option) }
        if event.flags.contains(.maskShift) { modifiers.insert(.shift) }
        if event.flags.contains(.maskCommand) { modifiers.insert(.command) }
        return modifiers
    }

    private func endScrollMode(reason: String) {
        if let scrollKeyCode { verifiableTriggerKeyCodes.remove(scrollKeyCode) }
        scrollKeyCode = nil
        reassociateCursorUnlessPinned()
        if !momentumActive {
            // No flick was detected while the key was held, so this
            // release is the natural end of the drag gesture.
            postScrollPhaseMarker(scrollPhase: .ended, momentumPhase: nil)
        }
        // Deliberately NOT starting or stopping momentum here — see
        // the "Momentum scrolling" MARK above. If a flick was
        // already detected mid-hold, momentum keeps running
        // independently of this key release (so flick-then-release
        // works naturally); if not, nothing further happens.
        Self.logger.notice("Scroll Mode ENDED (\(reason, privacy: .public)).")
    }

    private func endZoomMode(reason: String) {
        postZoomEvent(phase: .ended, magnification: 0)
        if let zoomKeyCode { verifiableTriggerKeyCodes.remove(zoomKeyCode) }
        zoomKeyCode = nil
        reassociateCursorUnlessPinned()
        Self.logger.notice("Zoom Mode ENDED (\(reason, privacy: .public)).")
    }

    private func endGestureMode(reason: String) {
        if let gestureKeyCode { verifiableTriggerKeyCodes.remove(gestureKeyCode) }
        gestureKeyCode = nil
        reassociateCursorUnlessPinned()
        Self.logger.notice("Gesture Mode ENDED (\(reason, privacy: .public)).")
    }

    private static func isKeyPhysicallyHeld(_ keyCode: Int64) -> Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(truncatingIfNeeded: keyCode))
    }

    /// Only trusts the HID key state for a trigger if it reads as held right
    /// when its keyDown arrives; a key delivered some other way (e.g. posted
    /// by software) may never show up there, and must not end its mode early.
    private func recordTriggerVerifiability(_ keyCode: Int64) {
        let held = Self.isKeyPhysicallyHeld(keyCode)
        if held {
            verifiableTriggerKeyCodes.insert(keyCode)
        } else {
            verifiableTriggerKeyCodes.remove(keyCode)
        }
        Self.logger.notice(
            "Trigger keyCode=\(keyCode, privacy: .public) heldInHIDState=\(held, privacy: .public) secureInput=\(IsSecureEventInputEnabled(), privacy: .public)"
        )
        startKeyUpWatchdog()
    }

    /// Why the keyUp of a held key is taken as lost, or nil while it may
    /// still come. Secure Input hides every key event from the tap, so
    /// while it is on, only the HID key state can show that a key is
    /// still held; a key that state cannot vouch for is let go.
    private func lostKeyUpReason(_ keyCode: Int64, verifiable: Bool, eventsWereMissed: Bool) -> String? {
        if verifiable {
            return Self.isKeyPhysicallyHeld(keyCode) ? nil : "trigger no longer held, keyUp missed"
        }
        if IsSecureEventInputEnabled() {
            return "Secure Input hides the keyUp"
        }
        return eventsWereMissed ? "event tap was disabled" : nil
    }

    /// Ends any active mode, and releases any layer button, whose key's
    /// keyUp never reached the tap.
    private func endModesWhoseKeyUpWasLost(eventsWereMissed: Bool = false) {
        func lost(_ keyCode: Int64) -> String? {
            lostKeyUpReason(keyCode, verifiable: verifiableTriggerKeyCodes.contains(keyCode), eventsWereMissed: eventsWereMissed)
        }
        if let code = scrollKeyCode, let reason = lost(code) {
            cancelFlickDetection()
            resetScrollVelocityTracking()
            endScrollMode(reason: reason)
        }
        if let code = zoomKeyCode, let reason = lost(code) {
            endZoomMode(reason: reason)
        }
        if let code = gestureKeyCode, let reason = lost(code) {
            endGestureMode(reason: reason)
        }
        if let session = threeDSession, let reason = lost(session.keyCode) {
            endThreeDMode(reason: reason)
        }
        for (keyCode, press) in layerPresses {
            if let reason = lostKeyUpReason(keyCode, verifiable: press.isVerifiable, eventsWereMissed: eventsWereMissed) {
                releaseLayerPress(keyCode: keyCode, reason: reason)
            }
        }
        if lockedCursorPosition != nil, !pinsCursor {
            reassociateCursor()
            Self.logger.notice("Cursor was still pinned with no mode holding it; released.")
        }
    }

    /// Releases the cursor when a mode ends, unless another active mode
    /// still needs it pinned.
    private func reassociateCursorUnlessPinned() {
        if !pinsCursor {
            reassociateCursor()
        }
    }

    /// Whether an active mode keeps the cursor in place.
    private var pinsCursor: Bool {
        scrollActive || zoomActive || gestureActive || (threeDSession.map { !$0.isDrag } ?? false)
    }

    /// Checks for lost keyUps while a key is held, so a mode never outlives
    /// its key even when the pointer is not moving.
    private func startKeyUpWatchdog() {
        guard keyUpWatchdogTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.endModesWhoseKeyUpWasLost()
                if !(self.isAnyModeActive || !self.layerPresses.isEmpty || self.lockedCursorPosition != nil) {
                    timer.invalidate()
                    self.keyUpWatchdogTimer = nil
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        keyUpWatchdogTimer = timer
    }

    private func handleMouseMoved(event: CGEvent) -> Unmanaged<CGEvent>? {
        lastPointerMoveTime = CFAbsoluteTimeGetCurrent()
        if settings.autoMouseDevice == nil {
            noteAutoMouseMovement(
                dx: Int(event.getIntegerValueField(.mouseEventDeltaX)),
                dy: Int(event.getIntegerValueField(.mouseEventDeltaY))
            )
        }
        if isAnyModeActive || !layerPresses.isEmpty {
            endModesWhoseKeyUpWasLost()
        }
        if let session = threeDSession {
            if session.isDrag {
                return dragThreeD(event: event)
            }
            let delta = effectiveDelta(from: event)
            moveThreeD(dx: delta.dx, dy: delta.dy)
            return nil
        }
        if scrollActive {
            if momentumActive {
                // The ball was flicked (momentum already started) but has
                // been grabbed/moved again — cancel the synthetic decay and
                // resume real-time scrolling seamlessly, as one continuous
                // gesture from the user's perspective.
                stopMomentum(reason: "ball moved again")
                isFirstScrollEventOfDrag = true
            }
            let delta = effectiveDelta(from: event)
            postScroll(deltaX: delta.dx, deltaY: delta.dy)
            pinCursorIfNeeded(source: "mouseMoved")
            scheduleFlickDetection()
            return nil
        }
        if zoomActive {
            let delta = effectiveDelta(from: event)
            postZoomDelta(deltaY: delta.dy)
            pinCursorIfNeeded(source: "mouseMoved")
            return nil
        }
        if gestureActive {
            if hasTriggeredGesture {
                pinCursorIfNeeded(source: "mouseMoved")
            } else {
                let delta = effectiveDelta(from: event)
                accumulateGestureMovement(dx: delta.dx, dy: delta.dy)
            }
            return nil
        }
        if !pendingHoldKeys.isEmpty {
            pressMovedHoldKeys(event: event)
        }
        if !layerPresses.isEmpty {
            return dragLayerButton(event: event)
        }
        return Unmanaged.passRetained(event)
    }

    /// Adds to the movement of the current Gesture Mode hold and fires its
    /// gesture once one axis is clearly dominant (2x the other), not merely
    /// first past the threshold: a leftward trackball swipe naturally
    /// carries some diagonal drift, so deciding the direction at the instant
    /// either axis crosses the threshold resolves ~45° input to the wrong
    /// gesture (Back turning into Mission Control). Ambiguous diagonal
    /// input waits for more movement instead.
    private func accumulateGestureMovement(dx: Double, dy: Double) {
        gestureAccumulatedX += dx
        gestureAccumulatedY += dy

        let threshold = settings.gestureDistance
        let ax = abs(gestureAccumulatedX)
        let ay = abs(gestureAccumulatedY)
        let horizontalWins = ax > threshold && ax > 2 * ay
        let verticalWins = ay > threshold && ay > 2 * ax
        if horizontalWins || verticalWins {
            hasTriggeredGesture = true
            triggerGesture(dx: gestureAccumulatedX, dy: gestureAccumulatedY)
            pinCursorIfNeeded(source: "gestureTriggered")
        }
    }

    /// Resets the flick-idle timer: as long as mouseMoved events keep
    /// arriving within `flickIdleDetectionInterval` of each other, this
    /// never fires and we just keep scrolling at whatever real speed is
    /// being reported. Once movement actually stops (or slows enough that
    /// events stop arriving that quickly), `checkForFlick()` fires and
    /// decides whether that was a flick worth continuing as momentum.
    private func scheduleFlickDetection() {
        flickDetectionTimer?.invalidate()
        let timer = Timer(timeInterval: Self.flickIdleDetectionInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkForFlick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        flickDetectionTimer = timer
    }

    private func cancelFlickDetection() {
        flickDetectionTimer?.invalidate()
        flickDetectionTimer = nil
    }

    /// Called when no mouseMoved arrived for `flickIdleDetectionInterval`.
    /// If the tracked speed at that moment is still fast, this was a flick:
    /// close out the drag phase (as if fingers were lifted) and start
    /// momentum from here, regardless of whether the trigger key is still
    /// physically held.
    private func checkForFlick() {
        flickDetectionTimer = nil
        guard !momentumActive else { return }

        let speed = hypot(scrollVelocityX, scrollVelocityY)
        guard settings.momentumScrollingEnabled, speed >= Self.momentumStartThreshold else {
            resetScrollVelocityTracking()
            return
        }

        postScrollPhaseMarker(scrollPhase: .ended, momentumPhase: nil)
        beginMomentum(velocityX: scrollVelocityX, velocityY: scrollVelocityY)
        resetScrollVelocityTracking()
    }

    /// Reads mouseEventDeltaX/Y off the event; if a third-party mouse
    /// utility (Mac Mouse Fix) is intercepting input and re-synthesizing the
    /// mouseMoved events we see, those synthetic events are not guaranteed
    /// to carry non-zero delta fields the way raw HID movement does. When
    /// both deltas are zero, this falls back to the position change since
    /// the last event as the delta instead, so Scroll/Zoom Mode keeps
    /// working either way. Logged at debug level on every event so a real
    /// device can confirm whether raw deltas are actually arriving as zero.
    private func effectiveDelta(from event: CGEvent) -> (dx: Double, dy: Double) {
        let rawDX = event.getIntegerValueField(.mouseEventDeltaX)
        let rawDY = event.getIntegerValueField(.mouseEventDeltaY)
        let current = currentCursorPosition()

        var dx = Double(rawDX)
        var dy = Double(rawDY)
        var usedFallback = false
        if rawDX == 0, rawDY == 0, let last = lastDeltaTrackingPosition {
            dx = Double(current.x - last.x)
            dy = Double(current.y - last.y)
            usedFallback = true
        }

        // Interpolated by the logger itself, so nothing is formatted unless
        // debug logging is on: this runs on every pointer move in a mode.
        let last = lastDeltaTrackingPosition
        Self.logger.debug(
            "delta: raw=(\(rawDX, privacy: .public),\(rawDY, privacy: .public)) current=\(String(describing: current), privacy: .public) last=\(String(describing: last), privacy: .public) fallback=\(usedFallback, privacy: .public) effective=(\(dx, privacy: .public),\(dy, privacy: .public))"
        )

        lastDeltaTrackingPosition = current
        return (dx, dy)
    }

    /// Warps the cursor back to `lockedCursorPosition` while a mode is active.
    /// Called on every mouseMoved the tap handles and from the ~60Hz timer
    /// started by `startCursorPinTimer`; see `lockedCursorPosition` for why the
    /// warp is unconditional.
    private func pinCursorIfNeeded(source: String) {
        guard let locked = lockedCursorPosition else { return }
        let before = currentCursorPosition()
        let warpResult = CGWarpMouseCursorPosition(locked)
        let after = currentCursorPosition()
        // Logging both before AND after the warp is the point here: if
        // `after` still doesn't match `locked`, something (e.g. Mac Mouse
        // Fix's own event tap re-synthesizing cursor moves right behind our
        // warp) is fighting us for the cursor position and this needs a
        // different approach (e.g. warping repeatedly within the same
        // event, or coordinating with Mac Mouse Fix instead of overriding it).
        // Debug level: this runs at ~60Hz while the cursor is pinned, too
        // often to keep in the persisted log.
        Self.logger.debug(
            "pinCursor[\(source, privacy: .public)]: before=\(String(describing: before), privacy: .public) locked=\(String(describing: locked), privacy: .public) warpResult=\(warpResult.rawValue, privacy: .public) after=\(String(describing: after), privacy: .public)"
        )
    }

    private func postScroll(deltaX: Double, deltaY: Double) {
        guard deltaX != 0 || deltaY != 0 else { return }

        // Natural direction: moving the pointer down scrolls down (content
        // follows the movement), matching macOS's "natural scrolling" feel.
        let sign: Double = settings.naturalScrollDirection ? 1 : -1
        let sensitivity = settings.scrollSensitivity

        let rawScrollY = deltaY * sensitivity * sign
        let rawScrollX = deltaX * sensitivity * sign
        updateScrollVelocity(scrollX: rawScrollX, scrollY: rawScrollY)

        let scrollY = Int32(rawScrollY.rounded())
        let scrollX = Int32(rawScrollX.rounded())
        guard scrollY != 0 || scrollX != 0 else { return }

        guard let scrollEvent = Self.pixelScrollEvent(x: scrollX, y: scrollY) else { return }

        // First event of a drag carries .began, the rest .changed — this is
        // a real trackpad-style scroll phase sequence (see
        // ScrollPhaseExtensions.swift), not just discrete wheel ticks.
        let phase: ScrollPhase = isFirstScrollEventOfDrag ? .began : .changed
        isFirstScrollEventOfDrag = false
        scrollEvent.setScrollPhases(scrollPhase: phase, momentumPhase: nil)

        scrollEvent.post(tap: .cghidEventTap)
    }

    /// Posts a zero-delta scroll event carrying only a phase transition
    /// (e.g. drag .ended, or momentum .end). Real trackpad scrolling always
    /// sends one of these to mark a transition, separate from any event
    /// that actually carries movement. `tap` defaults to `.cghidEventTap`
    /// (matching regular drag events); momentum-related markers pass
    /// `.cgSessionEventTap` instead — see the comment in `momentumTick()`.
    private func postScrollPhaseMarker(
        scrollPhase: ScrollPhase?,
        momentumPhase: MomentumScrollPhase?,
        tap: CGEventTapLocation = .cghidEventTap
    ) {
        guard let event = Self.pixelScrollEvent(x: 0, y: 0) else { return }

        event.setScrollPhases(scrollPhase: scrollPhase, momentumPhase: momentumPhase)
        event.post(tap: tap)
    }

    /// A two-axis scroll event measured in pixels, the kind a trackpad sends.
    private static func pixelScrollEvent(x: Int32, y: Int32) -> CGEvent? {
        ownScrollEvent(units: .pixel, wheelCount: 2, wheel1: y, wheel2: x)
    }

    /// Every scroll this app posts is made here, so all of them carry the marker.
    private static func ownScrollEvent(
        units: CGScrollEventUnit,
        wheelCount: UInt32,
        wheel1: Int32,
        wheel2: Int32 = 0
    ) -> CGEvent? {
        let event = CGEvent(
            scrollWheelEvent2Source: nil,
            units: units,
            wheelCount: wheelCount,
            wheel1: wheel1,
            wheel2: wheel2,
            wheel3: 0
        )
        event?.setIntegerValueField(.eventSourceUserData, value: ownScrollMarker)
        return event
    }

    /// Updates the exponential moving average of scroll speed (px/s) used
    /// as momentum's starting velocity when a flick is detected.
    /// `scrollX`/`scrollY` are in the same already-sensitivity/
    /// direction-adjusted units posted to real scroll events.
    private func updateScrollVelocity(scrollX: Double, scrollY: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        defer { lastVelocitySampleTime = now }

        guard let last = lastVelocitySampleTime else { return }
        let dt = now - last
        guard dt > 0.001 else { return }

        let instantVelocityX = scrollX / dt
        let instantVelocityY = scrollY / dt
        let alpha = Self.velocityEMAAlpha
        scrollVelocityX = alpha * instantVelocityX + (1 - alpha) * scrollVelocityX
        scrollVelocityY = alpha * instantVelocityY + (1 - alpha) * scrollVelocityY
    }

    private func resetScrollVelocityTracking() {
        scrollVelocityX = 0
        scrollVelocityY = 0
        lastVelocitySampleTime = nil
    }

    /// Starts a decaying momentum phase from the given velocity. Called
    /// from `checkForFlick()` when a flick is detected — never from key
    /// release directly (see the "Momentum scrolling" MARK above).
    private func beginMomentum(velocityX: Double, velocityY: Double) {
        momentumVelocityX = velocityX
        momentumVelocityY = velocityY
        momentumActive = true
        isFirstMomentumTick = true
        momentumStartTime = CFAbsoluteTimeGetCurrent()

        let speed = hypot(velocityX, velocityY)
        let strength = settings.momentumStrength
        Self.logger.notice(
            "Momentum scrolling STARTED initialVelocity=(\(velocityX, privacy: .public),\(velocityY, privacy: .public))px/s speed=\(speed, privacy: .public)px/s strength=\(strength, privacy: .public)"
        )

        let timer = Timer(timeInterval: Self.momentumTickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.momentumTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        momentumTimer = timer
    }

    private func momentumTick() {
        guard momentumActive else { return }

        let decay = Self.momentumDecayFactorPerTick(strength: settings.momentumStrength)
        momentumVelocityX *= decay
        momentumVelocityY *= decay

        let speed = hypot(momentumVelocityX, momentumVelocityY)
        guard speed >= Self.momentumStopThreshold else {
            stopMomentum(reason: "decayed below threshold")
            return
        }

        let scrollX = Int32((momentumVelocityX * Self.momentumTickInterval).rounded())
        let scrollY = Int32((momentumVelocityY * Self.momentumTickInterval).rounded())
        guard let event = Self.pixelScrollEvent(x: scrollX, y: scrollY) else { return }

        let phase: MomentumScrollPhase = isFirstMomentumTick ? .begin : .continue
        isFirstMomentumTick = false
        event.setScrollPhases(scrollPhase: nil, momentumPhase: phase)

        // Momentum-phase events specifically are posted at .cgSessionEventTap
        // (not .cghidEventTap like regular drag events) so they bypass any
        // HID-level event tap entirely — including Mac Mouse Fix's own
        // scroll-wheel tap, which sits at kCGHIDEventTap. Per Mac Mouse
        // Fix's own (open) source (Helper/Core/Scroll/Scroll.m), it already
        // passes through continuous/phased events unmodified, but injecting
        // downstream of any such HID-level tap is a strictly safer
        // guarantee than relying on that.
        event.post(tap: .cgSessionEventTap)
    }

    private func stopMomentum(reason: String) {
        guard momentumActive else { return }
        let duration = momentumStartTime.map { CFAbsoluteTimeGetCurrent() - $0 } ?? 0
        Self.logger.notice("Momentum scrolling ENDED reason=\(reason, privacy: .public) duration=\(duration, privacy: .public)s")

        // Always send the momentum .end marker exactly once here, regardless
        // of why momentum is stopping (natural decay, a new Scroll Mode
        // starting, a mouse click, or app termination), so the receiving
        // app's momentum state machine is always closed out cleanly.
        postScrollPhaseMarker(scrollPhase: nil, momentumPhase: .end, tap: .cgSessionEventTap)

        momentumTimer?.invalidate()
        momentumTimer = nil
        momentumActive = false
        momentumVelocityX = 0
        momentumVelocityY = 0
        momentumStartTime = nil
    }

    private func postZoomDelta(deltaY: Double) {
        guard deltaY != 0 else { return }

        // Moving the pointer up magnifies (zoom in); down shrinks (zoom out).
        let magnification = -deltaY * settings.zoomSensitivity * 0.01

        switch settings.zoomMethod {
        case .pinch:
            postZoomEvent(phase: .changed, magnification: magnification)
        case .ctrlScroll, .cmdScroll:
            postModifierScrollZoom(deltaY: deltaY)
        }
    }

    private func postZoomEvent(phase: CGSGesturePhase, magnification: Double) {
        PinchGestureEvent.post(phase: phase, magnification: magnification, tap: .cgSessionEventTap)
    }

    private func postModifierScrollZoom(deltaY: Double) {
        let scrollAmount = Int32((-deltaY * settings.zoomSensitivity).rounded())
        guard scrollAmount != 0 else { return }

        guard let scrollEvent = Self.ownScrollEvent(units: .pixel, wheelCount: 1, wheel1: scrollAmount)
        else { return }

        scrollEvent.flags = settings.zoomMethod == .cmdScroll ? .maskCommand : .maskControl
        scrollEvent.post(tap: .cghidEventTap)
    }

    // MARK: 3D Mode

    private func beginThreeDMode(_ action: ThreeDAction, keyCode: Int64) {
        if threeDSession != nil {
            endThreeDMode(reason: "switched to \(action.rawValue)")
        }
        if momentumActive {
            stopMomentum(reason: "3D Mode started")
        }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let binding = settings.threeDProfile(forBundleID: bundleID)[action]
        let button = Self.dragButton(for: binding.output)
        // A drag keeps the pointer live so it moves as it normally does;
        // the other outputs pin it like Scroll Mode.
        if button == nil {
            disassociateCursor()
        }
        let origin = currentCursorPosition()
        threeDSession = ThreeDSession(action: action, keyCode: keyCode, binding: binding, origin: origin, position: origin)
        recordTriggerVerifiability(keyCode)

        if Self.holdsShift(binding.output) {
            postShiftKey(down: true)
        }
        if let button {
            postDragEvent(.down, button: button, at: origin, shift: Self.holdsShift(binding.output))
        } else if binding.output == .pinch {
            postZoomEvent(phase: .began, magnification: 0)
        }
        Self.logger.notice(
            "3D Mode STARTED (action=\(action.rawValue, privacy: .public), output=\(binding.output.rawValue, privacy: .public), reversed=\(binding.reversed, privacy: .public), frontmost=\(bundleID ?? "nil", privacy: .public))."
        )
    }

    private func endThreeDMode(reason: String) {
        guard let session = threeDSession else { return }
        threeDSession = nil
        verifiableTriggerKeyCodes.remove(session.keyCode)
        let output = session.binding.output

        if let button = Self.dragButton(for: output) {
            postDragEvent(.up, button: button, at: session.position, shift: Self.holdsShift(output))
        } else if output == .pinch {
            postZoomEvent(phase: .ended, magnification: 0)
        } else if output == .scroll || output == .shiftScroll, !session.isFirstScrollEvent {
            postThreeDScroll(x: 0, y: 0, phase: .ended, shift: output == .shiftScroll)
        }
        if Self.holdsShift(output) {
            postShiftKey(down: false)
        }
        if !session.isDrag {
            reassociateCursorUnlessPinned()
        }
        CGWarpMouseCursorPosition(session.origin)
        Self.logger.notice("3D Mode ENDED (\(reason, privacy: .public)).")
    }

    private func moveThreeD(dx rawDX: Double, dy rawDY: Double) {
        guard var session = threeDSession else { return }
        let output = session.binding.output
        let scale = settings.threeDSensitivity * session.direction
        // Zoom is one-dimensional: only vertical movement counts.
        let dx = session.action == .zoom ? 0 : rawDX * scale
        let dy = rawDY * scale

        switch output {
        case .scroll, .shiftScroll:
            // Content follows the pointer, as with natural scrolling.
            let x = Int32(dx.rounded())
            let y = Int32(dy.rounded())
            if x != 0 || y != 0 {
                postThreeDScroll(
                    x: x, y: y,
                    phase: session.isFirstScrollEvent ? .began : .changed,
                    shift: output == .shiftScroll
                )
                session.isFirstScrollEvent = false
            }
        case .pinch:
            // Moving up magnifies, as in Zoom Mode.
            if dy != 0 {
                postZoomEvent(phase: .changed, magnification: -dy * 0.01)
            }
        case .wheel:
            // Moving up sends wheel-up notches.
            session.wheelRemainder += -dy / Self.threeDWheelStep
            let notches = Int32(session.wheelRemainder.rounded(.towardZero))
            if notches != 0 {
                session.wheelRemainder -= Double(notches)
                Self.ownScrollEvent(units: .line, wheelCount: 1, wheel1: notches)?
                    .post(tap: .cgSessionEventTap)
            }
        default:
            break
        }
        pinCursorIfNeeded(source: "mouseMoved")
        threeDSession = session
    }

    /// Turns a pointer move into a drag of the session's button. The event
    /// already carries the pointer's new position, so the drag moves at the
    /// usual pointer speed; sensitivity and Reverse are applied by warping
    /// the pointer to the adjusted spot. A drag that runs into the edge of
    /// the screen lets go and grabs again from the origin, so the view can
    /// keep moving in the same direction.
    private func dragThreeD(event: CGEvent) -> Unmanaged<CGEvent>? {
        guard var session = threeDSession, let button = Self.dragButton(for: session.binding.output) else {
            return Unmanaged.passRetained(event)
        }
        let shift = Self.holdsShift(session.binding.output)
        let pointer = event.location
        let moved = CGPoint(x: pointer.x - session.position.x, y: pointer.y - session.position.y)
        let scale = settings.threeDSensitivity * session.direction
        var delta = CGPoint(x: moved.x * scale, y: moved.y * scale)
        if session.action == .zoom {
            delta.x = 0
        }
        var next = CGPoint(x: session.position.x + delta.x, y: session.position.y + delta.y)

        if Self.isAtEdge(pointer, movingBy: moved) || !Self.isOnScreen(next) {
            postDragEvent(.up, button: button, at: session.position, shift: shift)
            postDragEvent(.down, button: button, at: session.origin, shift: shift)
            session.position = session.origin
            next = CGPoint(x: session.origin.x + delta.x, y: session.origin.y + delta.y)
        }
        if abs(next.x - pointer.x) >= 0.5 || abs(next.y - pointer.y) >= 0.5 {
            CGWarpMouseCursorPosition(next)
        }
        session.position = next
        threeDSession = session

        event.type = Self.draggedEventType(for: button)
        event.location = next
        event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button.rawValue))
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x.rounded()))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y.rounded()))
        event.flags = Self.currentFlags(addingShift: shift)
        return Unmanaged.passRetained(event)
    }

    private enum DragStage { case down, up }

    private func postDragEvent(
        _ stage: DragStage,
        button: CGMouseButton,
        at point: CGPoint,
        shift: Bool = false,
        clickCount: Int64 = 1,
        tap: CGEventTapLocation = .cgSessionEventTap
    ) {
        let type: CGEventType
        switch (button, stage) {
        case (.left, .down): type = .leftMouseDown
        case (.left, .up): type = .leftMouseUp
        case (.right, .down): type = .rightMouseDown
        case (.right, .up): type = .rightMouseUp
        case (_, .down): type = .otherMouseDown
        case (_, .up): type = .otherMouseUp
        }
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        else { return }
        event.flags = Self.currentFlags(addingShift: shift).subtracting(layerModifierFlags)
        event.setIntegerValueField(.mouseEventClickState, value: clickCount)
        event.post(tap: tap)
    }

    private static func draggedEventType(for button: CGMouseButton) -> CGEventType {
        switch button {
        case .left: return .leftMouseDragged
        case .right: return .rightMouseDragged
        default: return .otherMouseDragged
        }
    }

    /// Left and right layer presses go in at HID level so the system's button
    /// state shows them held: the window server ends a title bar drag at once
    /// when that state says the button is up. Middle presses stay at session
    /// level, past HID-level taps of mouse utilities that would otherwise
    /// claim synthesized middle-button presses for themselves.
    private static func layerTap(for button: CGMouseButton) -> CGEventTapLocation {
        button == .center ? .cgSessionEventTap : .cghidEventTap
    }

    private func postThreeDScroll(x: Int32, y: Int32, phase: ScrollPhase, shift: Bool) {
        guard let event = Self.pixelScrollEvent(x: x, y: y) else { return }
        event.flags = Self.currentFlags(addingShift: shift)
        event.setScrollPhases(scrollPhase: phase, momentumPhase: nil)
        event.post(tap: .cghidEventTap)
    }

    /// Presses or releases Shift for real, so apps that read the keyboard
    /// state rather than event flags see it held for the whole drag.
    private func postShiftKey(down: Bool) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Shift), keyDown: down)
        else { return }
        event.type = .flagsChanged
        event.flags = down ? .maskShift : []
        event.post(tap: .cghidEventTap)
    }

    private static func currentFlags(addingShift shift: Bool) -> CGEventFlags {
        var flags = CGEventSource.flagsState(.combinedSessionState)
        if shift { flags.insert(.maskShift) }
        return flags
    }

    private static func dragButton(for output: ThreeDOutput) -> CGMouseButton? {
        switch output {
        case .leftDrag: return .left
        case .rightDrag: return .right
        case .middleDrag, .shiftMiddleDrag: return .center
        case .scroll, .shiftScroll, .pinch, .wheel: return nil
        }
    }

    private static func holdsShift(_ output: ThreeDOutput) -> Bool {
        output == .shiftMiddleDrag || output == .shiftScroll
    }

    /// Whether `point` sits on a screen edge the pointer is pushing against.
    /// Crossing into an adjacent display is not an edge.
    private static func isAtEdge(_ point: CGPoint, movingBy delta: CGPoint) -> Bool {
        (delta.x < 0 && !isOnScreen(CGPoint(x: point.x - 1, y: point.y))) ||
        (delta.x > 0 && !isOnScreen(CGPoint(x: point.x + 1, y: point.y))) ||
        (delta.y < 0 && !isOnScreen(CGPoint(x: point.x, y: point.y - 1))) ||
        (delta.y > 0 && !isOnScreen(CGPoint(x: point.x, y: point.y + 1)))
    }

    private static func isOnScreen(_ point: CGPoint) -> Bool {
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(point, 0, nil, &count)
        return count > 0
    }

    // MARK: Auto mouse layer

    /// Modifier presses and releases. Keyboards with home row mods send a
    /// modifier, not the key, while a layer key is held, so a hold key
    /// lets that hold press the button.
    private func handleFlagsChanged(event: CGEvent) -> Unmanaged<CGEvent>? {
        if event.getIntegerValueField(.eventSourceUserData) == Self.releasedModifierMarker {
            return Unmanaged.passRetained(event)
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        guard let modifier = Self.modifierFlags(forKeyCode: keyCode) else {
            return Unmanaged.passRetained(event)
        }
        let isDown = event.flags.contains(modifier.device)

        if case .autoMouseHoldKey = settings.captureTarget {
            if isDown, settings.handleCapturedKeyCode(keyCode) {
                pendingCaptureSwallowModifier = keyCode
                return nil
            }
        }
        if !isDown, pendingCaptureSwallowModifier == keyCode {
            pendingCaptureSwallowModifier = nil
            return nil
        }

        if !isDown, layerPresses[keyCode] != nil {
            releaseLayerPress(keyCode: keyCode)
            return nil
        }
        if isDown, autoMouseActive, settings.isEnabled, layerPresses[keyCode] == nil,
           let button = settings.autoMouseButton(forHoldKeyCode: keyCode) {
            pressLayerButton(Self.mouseButton(for: button), keyCode: keyCode, modifierFlags: modifier.all)
            releaseHeldModifier(keyCode: keyCode, flags: modifier.all)
            return nil
        }
        return Unmanaged.passRetained(event)
    }

    /// Tags the modifier releases posted by `releaseHeldModifier` so the tap lets them through.
    private static let releasedModifierMarker: Int64 = 0x42474D52

    /// The swallowed modifier press still counts as held in the system's
    /// keyboard state, which makes the window server treat a title bar press
    /// as a Control-click or Command-click instead of a window drag. Posting
    /// the release clears that state while the physical key stays down.
    private func releaseHeldModifier(keyCode: Int64, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(keyCode), keyDown: false)
        else { return }
        event.type = .flagsChanged
        event.flags = CGEventSource.flagsState(.combinedSessionState).subtracting(flags)
        event.setIntegerValueField(.eventSourceUserData, value: Self.releasedModifierMarker)
        event.post(tap: .cghidEventTap)
    }

    /// The generic flag and the device-specific bit (left or right side) of a modifier key.
    private static func modifierFlags(forKeyCode keyCode: Int64) -> (all: CGEventFlags, device: CGEventFlags)? {
        let pairs: [Int: (CGEventFlags, UInt64)] = [
            kVK_Control: (.maskControl, 0x0001), kVK_RightControl: (.maskControl, 0x2000),
            kVK_Shift: (.maskShift, 0x0002), kVK_RightShift: (.maskShift, 0x0004),
            kVK_Command: (.maskCommand, 0x0008), kVK_RightCommand: (.maskCommand, 0x0010),
            kVK_Option: (.maskAlternate, 0x0020), kVK_RightOption: (.maskAlternate, 0x0040)
        ]
        guard let (generic, deviceBit) = pairs[Int(keyCode)] else { return nil }
        let device = CGEventFlags(rawValue: deviceBit)
        return (generic.union(device), device)
    }

    /// Flags of modifiers currently holding a layer button.
    private var layerModifierFlags: CGEventFlags {
        layerPresses.values.reduce(into: CGEventFlags()) { $0.formUnion($1.modifierFlags) }
    }

    private func updatePointingMonitor(enabled: Bool, device: PointingDeviceID?) {
        pointingMonitorRetryTimer?.invalidate()
        pointingMonitorRetryTimer = nil
        pointingMonitor.stop()
        pointingMonitorNeedsAccess = false
        if !enabled {
            releaseLayerPresses()
            exitAutoMouseLayer(reason: "turned off")
        }
        guard enabled, let device else { return }

        if !PointingDeviceMonitor.hasInputMonitoringAccess {
            PointingDeviceMonitor.requestInputMonitoringAccess()
        }
        startPointingMonitor(device)
    }

    /// Retries every 2 seconds while the device cannot be opened, so the
    /// layer starts working as soon as Input Monitoring is granted.
    private func startPointingMonitor(_ device: PointingDeviceID) {
        guard !tryStartPointingMonitor(device), pointingMonitorRetryTimer == nil else { return }
        pointingMonitorRetryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.tryStartPointingMonitor(device) else { return }
                timer.invalidate()
                self.pointingMonitorRetryTimer = nil
            }
        }
    }

    /// One attempt to open the device; false if it could not be opened.
    private func tryStartPointingMonitor(_ device: PointingDeviceID) -> Bool {
        guard pointingMonitor.start(device: device) else {
            pointingMonitorNeedsAccess = !PointingDeviceMonitor.hasInputMonitoringAccess
            return false
        }
        pointingMonitorNeedsAccess = false
        Self.logger.notice("Watching \(device.product, privacy: .public) for the auto mouse layer.")
        return true
    }

    private func noteAutoMouseMovement(dx: Int, dy: Int) {
        guard settings.isEnabled, settings.autoMouseEnabled, dx != 0 || dy != 0 else { return }
        // Layer keys cannot reach the tap under Secure Input and would type,
        // so the layer stays off rather than look on.
        if isSecureInputOn() {
            exitAutoMouseLayer(reason: "Secure Input on")
            return
        }
        if !autoMouseActive {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastAutoMouseMovementTime > Self.autoMouseEntryWindow {
                autoMouseEntryMovement = 0
            }
            lastAutoMouseMovementTime = now
            autoMouseEntryMovement += abs(dx) + abs(dy)
            guard autoMouseEntryMovement >= Self.autoMouseEntryThreshold else { return }
            autoMouseActive = true
            Self.logger.notice("Auto mouse layer ON.")
        }
        scheduleAutoMouseExit()
    }

    /// `IsSecureEventInputEnabled`, read at most every 0.2 s: pointer
    /// movement reports arrive far more often than that.
    private func isSecureInputOn() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        if now - secureInputCheckedAt > 0.2 {
            secureInputCheckedAt = now
            secureInputCached = IsSecureEventInputEnabled()
        }
        return secureInputCached
    }
    private var secureInputCheckedAt: CFAbsoluteTime = 0
    private var secureInputCached = false

    private func scheduleAutoMouseExit() {
        autoMouseExitTimer?.invalidate()
        let timer = Timer(timeInterval: settings.autoMouseTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.autoMouseExitTimer = nil
                // A held button keeps the layer on; its keyUp restarts the countdown.
                if self.layerPresses.isEmpty, self.pendingHoldKeys.isEmpty {
                    self.exitAutoMouseLayer(reason: "pointer rested")
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        autoMouseExitTimer = timer
    }

    private func exitAutoMouseLayer(reason: String) {
        autoMouseExitTimer?.invalidate()
        autoMouseExitTimer = nil
        autoMouseEntryMovement = 0
        guard autoMouseActive else { return }
        autoMouseActive = false
        lastAutoMouseExit = (CFAbsoluteTimeGetCurrent(), reason)
        Self.logger.notice("Auto mouse layer OFF (\(reason, privacy: .public), secureInput=\(IsSecureEventInputEnabled(), privacy: .public)).")
    }

    /// Presses `button` at the pointer. A press soon after a click of the
    /// same button at the same spot continues it as a double or triple click.
    private func pressLayerButton(_ button: CGMouseButton, keyCode: Int64, modifierFlags: CGEventFlags = []) {
        flushPendingLayerReleases()
        let now = CFAbsoluteTimeGetCurrent()
        let position = currentCursorPosition()
        var count: Int64 = 1
        if let last = lastLayerClick, last.button == button,
           now - last.time <= NSEvent.doubleClickInterval,
           abs(position.x - last.position.x) <= 4, abs(position.y - last.position.y) <= 4 {
            count = last.count + 1
        }
        lastLayerClick = (button, now, position, count)
        layerPresses[keyCode] = LayerPress(
            button: button, clickCount: count,
            isVerifiable: modifierFlags.isEmpty && Self.isKeyPhysicallyHeld(keyCode),
            modifierFlags: modifierFlags, pressedAt: now, position: position
        )
        startKeyUpWatchdog()
        postDragEvent(.down, button: button, at: position, clickCount: count, tap: Self.layerTap(for: button))
        Self.logger.debug(
            "Layer press DOWN key=\(keyCode, privacy: .public) button=\(button.rawValue, privacy: .public) count=\(count, privacy: .public) hold=\(!modifierFlags.isEmpty, privacy: .public) at=(\(Int(position.x), privacy: .public),\(Int(position.y), privacy: .public)) msSinceMove=\(Int((now - self.lastPointerMoveTime) * 1000), privacy: .public)"
        )
    }

    private func releaseLayerPress(keyCode: Int64, reason: String = "key released") {
        guard let press = layerPresses.removeValue(forKey: keyCode) else { return }
        // A press that never dragged releases where it went down, so it stays a click.
        let position = press.isDragging ? currentCursorPosition() : press.position
        let remaining = Self.layerMinimumClickDuration - (CFAbsoluteTimeGetCurrent() - press.pressedAt)
        let postUp: () -> Void = { [weak self] in
            self?.postDragEvent(.up, button: press.button, at: position, clickCount: press.clickCount, tap: Self.layerTap(for: press.button))
        }
        if remaining > 0 {
            let id = nextPendingLayerReleaseID
            nextPendingLayerReleaseID += 1
            pendingLayerReleases[id] = postUp
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                MainActor.assumeIsolated {
                    self?.pendingLayerReleases.removeValue(forKey: id)?()
                }
            }
        } else {
            postUp()
        }
        if autoMouseActive {
            scheduleAutoMouseExit()
        }
        Self.logger.debug(
            "Layer press UP key=\(keyCode, privacy: .public) (\(reason, privacy: .public)) heldMs=\(Int((CFAbsoluteTimeGetCurrent() - press.pressedAt) * 1000), privacy: .public) drags=\(press.dragCount, privacy: .public) moved=(\(Int(position.x - press.position.x), privacy: .public),\(Int(position.y - press.position.y), privacy: .public))"
        )
    }

    /// Posts waiting releases now, so a new press never comes before the last release.
    private func flushPendingLayerReleases() {
        let posts = pendingLayerReleases.sorted { $0.key < $1.key }.map(\.value)
        pendingLayerReleases = [:]
        posts.forEach { $0() }
    }

    /// Swallows an ordinary hold key's press until it is held for
    /// `holdKeyTapTerm` or the ball moves, which press its button; released
    /// sooner, or followed by another key, it types instead. False if the
    /// press could not be kept to type later, so it types now.
    private func holdPendingKey(_ keyCode: Int64, button: CGMouseButton, keyDown: CGEvent) -> Bool {
        guard let copy = keyDown.copy() else { return false }
        copy.setIntegerValueField(.eventSourceUserData, value: Self.repostedKeyMarker)
        let timer = Timer(timeInterval: Self.holdKeyTapTerm, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pressPendingHoldKey(keyCode)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pendingHoldKeys[keyCode] = PendingHoldKey(button: button, keyDown: copy, timer: timer)
        return true
    }

    private func pressPendingHoldKey(_ keyCode: Int64) {
        guard let pending = pendingHoldKeys.removeValue(forKey: keyCode) else { return }
        pending.timer.invalidate()
        pressLayerButton(pending.button, keyCode: keyCode)
    }

    /// Presses the button of every waiting hold key the ball has moved past
    /// `layerDragThreshold` since its press; that movement already counts as the drag.
    private func pressMovedHoldKeys(event: CGEvent) {
        let dx = CGFloat(event.getIntegerValueField(.mouseEventDeltaX))
        let dy = CGFloat(event.getIntegerValueField(.mouseEventDeltaY))
        for keyCode in Array(pendingHoldKeys.keys) {
            pendingHoldKeys[keyCode]?.movement.x += dx
            pendingHoldKeys[keyCode]?.movement.y += dy
            guard let movement = pendingHoldKeys[keyCode]?.movement,
                  hypot(movement.x, movement.y) >= Self.layerDragThreshold else { continue }
            pressPendingHoldKey(keyCode)
            layerPresses[keyCode]?.isDragging = true
        }
    }

    /// Types a hold key released before its button was pressed.
    private func typePendingHoldKey(_ keyCode: Int64, keyUp: CGEvent) {
        guard let pending = pendingHoldKeys.removeValue(forKey: keyCode) else { return }
        pending.timer.invalidate()
        pending.keyDown.post(tap: .cghidEventTap)
        if let up = keyUp.copy() {
            up.setIntegerValueField(.eventSourceUserData, value: Self.repostedKeyMarker)
            up.post(tap: .cghidEventTap)
        }
    }

    /// Types every waiting hold key now. Their releases are let through
    /// when they come.
    private func typePendingHoldKeys() {
        for (keyCode, pending) in pendingHoldKeys {
            pending.timer.invalidate()
            pending.keyDown.post(tap: .cghidEventTap)
            swallowedKeyDowns.remove(keyCode)
        }
        pendingHoldKeys = [:]
    }

    private func releaseLayerPresses() {
        for keyCode in Array(layerPresses.keys) {
            releaseLayerPress(keyCode: keyCode, reason: "all released")
        }
        flushPendingLayerReleases()
    }

    /// While a layer key is held, pointer movement is a drag of its button.
    /// The device's move is replaced by a new drag event rather than
    /// retyped: a retyped move still reads as a plain move to the window
    /// server, which then never moves a window grabbed by its title bar.
    /// Movement within `layerDragThreshold` of the press is dropped.
    private func dragLayerButton(event: CGEvent) -> Unmanaged<CGEvent>? {
        let presses = Array(layerPresses)
        let (keyCode, press) = presses.first { $0.value.button == .left }
            ?? presses.first { $0.value.button == .right } ?? presses[0]
        if !press.isDragging {
            var movement = press.pendingMovement
            movement.x += CGFloat(event.getIntegerValueField(.mouseEventDeltaX))
            movement.y += CGFloat(event.getIntegerValueField(.mouseEventDeltaY))
            layerPresses[keyCode]?.pendingMovement = movement
            guard hypot(movement.x, movement.y) >= Self.layerDragThreshold else { return nil }
            layerPresses[keyCode]?.isDragging = true
        }
        layerPresses[keyCode]?.dragCount += 1
        guard let drag = CGEvent(
            mouseEventSource: nil, mouseType: Self.draggedEventType(for: press.button),
            mouseCursorPosition: event.location, mouseButton: press.button
        ) else {
            return Unmanaged.passRetained(event)
        }
        drag.setIntegerValueField(.mouseEventClickState, value: press.clickCount)
        drag.setIntegerValueField(.mouseEventDeltaX, value: event.getIntegerValueField(.mouseEventDeltaX))
        drag.setIntegerValueField(.mouseEventDeltaY, value: event.getIntegerValueField(.mouseEventDeltaY))
        drag.flags = event.flags.subtracting(layerModifierFlags)
        drag.post(tap: Self.layerTap(for: press.button))
        return nil
    }

    private static func mouseButton(for button: AutoMouseButton) -> CGMouseButton {
        switch button {
        case .left: return .left
        case .right: return .right
        case .middle: return .center
        }
    }

    private func triggerGesture(dx: Double, dy: Double) {
        if abs(dx) > abs(dy) {
            // Horizontal
            if dx < 0 {
                // Left: Browser Back (Cmd + [ )
                Self.logger.notice("Gesture Triggered: Browser Back (Left)")
                postKeyboardShortcut(keyCode: CGKeyCode(kVK_ANSI_LeftBracket), flags: .maskCommand)
            } else {
                // Right: Browser Forward (Cmd + ] )
                Self.logger.notice("Gesture Triggered: Browser Forward (Right)")
                postKeyboardShortcut(keyCode: CGKeyCode(kVK_ANSI_RightBracket), flags: .maskCommand)
            }
        } else {
            // Vertical
            if dy < 0 {
                // Up: Mission Control
                Self.logger.notice("Gesture Triggered: Mission Control (Up)")
                if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.exposelauncher") {
                    let config = NSWorkspace.OpenConfiguration()
                    NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
                }
            } else {
                // Down: Show Desktop (Cmd + Option + Control + D)
                Self.logger.notice("Gesture Triggered: Show Desktop (Down)")
                // F11 is often taken by macOS or a key remapper, so a
                // combination the user assigns to Show Desktop is sent instead.
                postKeyboardShortcut(
                    keyCode: CGKeyCode(kVK_ANSI_D), flags: [.maskCommand, .maskAlternate, .maskControl]
                )
            }
        }
    }

    private func postKeyboardShortcut(keyCode: CGKeyCode, flags: CGEventFlags) {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return }

        keyDown.flags = flags
        keyUp.flags = flags

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }
}

/// Free, non-capturing C callback required by CGEvent.tapCreate. It hops back
/// onto the main actor with `MainActor.assumeIsolated`, which is safe here
/// because the tap's run loop source is only ever added to the main run loop,
/// so this callback always executes on the main thread.
nonisolated private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return Unmanaged.passRetained(event) }
    let engine = Unmanaged<GestureEngine>.fromOpaque(refcon).takeUnretainedValue()
    return MainActor.assumeIsolated {
        engine.handle(type: type, event: event)
    }
}
