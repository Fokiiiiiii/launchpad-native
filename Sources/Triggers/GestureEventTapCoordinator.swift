import ApplicationServices
import CoreGraphics
import Diagnostics
import Foundation

/// Keeps the system's own Launchpad pinch from acting while this app handles it.
///
/// MultitouchSupport remains the passive source used by the recognizer. This
/// tap only sees the gestures the Dock consumes, and of those it removes the
/// pinches, whole: every phase of every pinch. It used to start removing once
/// the selected number of fingers was down, so the Dock could see a pinch begin
/// and never end, which would leave the native Apps view half open.
///
/// It also used to watch event type 29, sent for every touch on the trackpad,
/// which put this process in the path of ordinary pointer movement.
///
/// It runs on `EventTapThread` rather than the main run loop, where the main
/// thread being busy held Mission Control and Spaces swipes up with it.
public final class GestureEventTapCoordinator {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var current: GestureEventTapCoordinator?
    private static let permissionPromptKey = "gestureEventTapPermissionPrompted.v1"

    /// The gestures meant for the Dock: Spaces, Mission Control, Launchpad, Show
    /// Desktop. Undocumented, as is the field saying which way the fingers move
    /// (`IOHIDGestureMotion`): 1 sideways, 2 up or down, 3 in or out. Real events
    /// carry the field on macOS 27.0.1.
    private static let dockGestureType: UInt32 = 30
    private static let motionField = CGEventField(rawValue: 123)!
    private static let pinchMotion: Int64 = 3

    static func isNativePinch(type: CGEventType, event: CGEvent) -> Bool {
        type.rawValue == dockGestureType && event.getIntegerValueField(motionField) == pinchMotion
    }

    /// Guards what the callback reads on the tap thread.
    private let stateLock = NSLock()
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    public private(set) var isActive = false

    public init() {}

    @discardableResult
    public func start() -> Bool {
        stop()

        let accessibilityTrusted = AXIsProcessTrusted()
        let inputMonitoringTrusted = CGPreflightListenEventAccess()
        guard accessibilityTrusted && inputMonitoringTrusted else {
            // Permission prompts are intentionally one-shot. Re-applying
            // settings must not nag the user; the existing privacy-settings
            // button remains the explicit retry path after a grant/deny.
            if Self.shouldPromptForPermissions() {
                if !accessibilityTrusted {
                    let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                }
                if !inputMonitoringTrusted {
                    _ = CGRequestListenEventAccess()
                }
            }
            DiagnosticsLog.triggers.error("Gesture event tap unavailable: Accessibility/Input Monitoring permission is not granted")
            return false
        }

        Self.lock.lock()
        Self.current = self
        Self.lock.unlock()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << Self.dockGestureType,
            callback: GestureEventTapCoordinator.eventTapCallback,
            userInfo: nil
        ), let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            clearCurrent()
            DiagnosticsLog.triggers.error("Gesture event tap could not be created")
            return false
        }

        stateLock.lock()
        self.tap = tap
        stateLock.unlock()
        self.runLoopSource = source
        EventTapThread.shared.add(source)
        CGEvent.tapEnable(tap: tap, enable: true)
        isActive = true
        DiagnosticsLog.triggers.info("Gesture event tap enabled")
        return true
    }

    public func stop() {
        stateLock.lock()
        // Thread-safe CoreFoundation objects, handed to the tap thread below.
        nonisolated(unsafe) let tap = self.tap
        self.tap = nil
        stateLock.unlock()
        nonisolated(unsafe) let source = runLoopSource
        runLoopSource = nil
        if tap != nil || source != nil {
            // On the tap's own thread, so no callback is still running once
            // this returns.
            EventTapThread.shared.performAndWait {
                if let source {
                    CFRunLoopRemoveSource(CFRunLoopGetCurrent(), source, .commonModes)
                }
                if let tap {
                    CGEvent.tapEnable(tap: tap, enable: false)
                    CFMachPortInvalidate(tap)
                }
            }
        }
        isActive = false
        clearCurrent()
    }

    private func clearCurrent() {
        Self.lock.lock()
        if Self.current === self {
            Self.current = nil
        }
        Self.lock.unlock()
    }

    private func reenableTap() {
        stateLock.lock()
        let tap = self.tap
        stateLock.unlock()
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    private static func shouldPromptForPermissions() -> Bool {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: permissionPromptKey) else { return false }
        defaults.set(true, forKey: permissionPromptKey)
        return true
    }

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, _ in
        GestureEventTapCoordinator.lock.lock()
        let coordinator = GestureEventTapCoordinator.current
        GestureEventTapCoordinator.lock.unlock()
        guard let coordinator else { return Unmanaged.passUnretained(event) }

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            coordinator.reenableTap()
            DiagnosticsLog.triggers.error("Gesture event tap was disabled by the system; re-enabled it")
            return Unmanaged.passUnretained(event)
        default:
            return GestureEventTapCoordinator.isNativePinch(type: type, event: event) ? nil : Unmanaged.passUnretained(event)
        }
    }
}
