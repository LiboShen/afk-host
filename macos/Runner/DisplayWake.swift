// Wakes capture displays and owns opt-in remote-session idle-sleep/idle-lock deferral.
// Power assertions alone do not defer the screen saver. Periodic public Carbon
// user-activity reports reset its idle clock without injecting input or changing
// preferences. Carbon is deprecated: success means the APIs accepted the request,
// not a guarantee against managed lock policies. This does not unlock the Mac or
// prevent manual locking, explicit sleep, lid-close sleep, or an already active lock.

import Darwin
import FlutterMacOS
import IOKit.pwr_mgt

class DisplayWakePlugin: NSObject, FlutterPlugin {
    // Power.h declares OSErr UpdateSystemActivity(UInt8); OSErr is signed Int16.
    // The deprecated declaration is not imported by current Swift SDKs. Resolve
    // the public CoreServices export instead, avoiding a bridging-header or linker
    // change. Never substitute event injection if the export becomes unavailable.
    private typealias UpdateActivity = @convention(c) (UInt8) -> Int16
    private var activityLibrary: UnsafeMutableRawPointer?
    private var updateActivity: UpdateActivity?
    private var activityTimer: Timer?
    private var preventingAutoLock = false
    private var displayAssertionID: IOPMAssertionID = 0
    private var systemAssertionID: IOPMAssertionID = 0
    private var remoteActivityAssertionID: IOPMAssertionID = 0
    private var wakeAssertionID: IOPMAssertionID = 0

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "app.afkdev.display_wake",
            binaryMessenger: registrar.messenger
        )
        let instance = DisplayWakePlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    deinit {
        _ = stopPreventingAutoLock()
        _ = releaseAssertion(&wakeAssertionID)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        // Serialize channel changes and timer callbacks on the same run loop.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.handle(call, result: result) }
            return
        }
        switch call.method {
        case "wakeDisplay":
            result(wakeDisplayIfNeeded())
        case "refreshVideoCapture":
            result(RefreshScreenCapture())
        case "setVideoCapturePaused":
            guard let arguments = call.arguments as? [String: Any],
                  let paused = arguments["paused"] as? NSNumber,
                  CFGetTypeID(paused) == CFBooleanGetTypeID() else {
                result(FlutterError(
                    code: "invalid_arguments",
                    message: "setVideoCapturePaused requires {'paused': boolean}",
                    details: nil
                ))
                return
            }
            result(SetScreenCaptureVideoPaused(paused.boolValue))
        case "setSystemAudioCaptureEnabled":
            guard let arguments = call.arguments as? [String: Any],
                  let enabled = arguments["enabled"] as? NSNumber,
                  CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
                result(FlutterError(
                    code: "invalid_arguments",
                    message: "setSystemAudioCaptureEnabled requires {'enabled': boolean}",
                    details: nil
                ))
                return
            }
            result(SetScreenCaptureAudioEnabled(enabled.boolValue))
        case "setPreventAutoLock":
            // NSNumber also bridges integers to Bool; only accept a codec boolean.
            guard let enabled = call.arguments as? NSNumber,
                  CFGetTypeID(enabled) == CFBooleanGetTypeID() else {
                result(FlutterError(
                    code: "invalid_arguments",
                    message: "setPreventAutoLock requires a boolean",
                    details: nil
                ))
                return
            }
            result(enabled.boolValue ? startPreventingAutoLock() : stopPreventingAutoLock())
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func startPreventingAutoLock() -> Bool {
        if preventingAutoLock { return true }
        // Do not overwrite handles retained after an unsuccessful release.
        guard stopPreventingAutoLock() else { return false }

        guard let library = dlopen(
            "/System/Library/Frameworks/CoreServices.framework/CoreServices",
            RTLD_LAZY | RTLD_LOCAL
        ) else {
            NSLog("[DisplayWake] CoreServices user-activity API unavailable")
            return false
        }
        activityLibrary = library
        guard let symbol = dlsym(library, "UpdateSystemActivity") else {
            NSLog("[DisplayWake] UpdateSystemActivity unavailable; cannot defer screen-saver idle")
            _ = stopPreventingAutoLock()
            return false
        }
        updateActivity = unsafeBitCast(symbol, to: UpdateActivity.self)

        guard createAssertion(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                              id: &displayAssertionID),
              createAssertion(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                              id: &systemAssertionID),
              reportRemoteActivity() else {
            _ = stopPreventingAutoLock()
            return false
        }

        preventingAutoLock = true
        // Five seconds is below the standard shortest screen-saver idle setting.
        // Extremely short custom timers and system policy can still take priority.
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] timer in
            guard let self = self, self.preventingAutoLock,
                  self.activityTimer === timer else { return }
            if !self.reportRemoteActivity() {
                // Keep the session's assertions and retry on the next tick.
                // A transient failure must not silently disable the setting.
                NSLog("[DisplayWake] Idle activity report failed; will retry")
            }
        }
        timer.tolerance = 0.5
        activityTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        return true
    }

    private func createAssertion(_ type: CFString, id: inout IOPMAssertionID) -> Bool {
        let status = IOPMAssertionCreateWithName(
            type,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "AFK connected remote session: prevent automatic idle lock" as CFString,
            &id
        )
        if status != kIOReturnSuccess {
            NSLog("[DisplayWake] Failed to create \(type), error code: \(status)")
        }
        return status == kIOReturnSuccess
    }

    private func reportRemoteActivity() -> Bool {
        let status = IOPMAssertionDeclareUserActivity(
            "AFK connected remote session" as CFString,
            kIOPMUserActiveRemote,
            &remoteActivityAssertionID
        )
        guard status == kIOReturnSuccess else {
            NSLog("[DisplayWake] Failed to report remote activity, error code: \(status)")
            return false
        }
        // Power.h: UsrActivity = 1 updates the user idle tick count; OverallAct
        // only delays power cycling/sleep and is not suitable for screen savers.
        guard let updateActivity = updateActivity else { return false }
        let activityStatus = updateActivity(1)
        if activityStatus != 0 {
            NSLog("[DisplayWake] Failed to reset user idle clock, error code: \(activityStatus)")
        }
        return activityStatus == 0
    }

    private func stopPreventingAutoLock() -> Bool {
        preventingAutoLock = false
        activityTimer?.invalidate()
        activityTimer = nil
        // Attempt every release even if one fails. A queued old timer cannot
        // report more activity, including after a later enable, due to identity
        // checks above. The last idle-clock reset itself cannot be undone.
        let remoteReleased = releaseAssertion(&remoteActivityAssertionID)
        let displayReleased = releaseAssertion(&displayAssertionID)
        let systemReleased = releaseAssertion(&systemAssertionID)
        updateActivity = nil
        var libraryReleased = true
        if let library = activityLibrary {
            libraryReleased = dlclose(library) == 0
            activityLibrary = nil
        }
        return remoteReleased && displayReleased && systemReleased && libraryReleased
    }

    private func releaseAssertion(_ id: inout IOPMAssertionID) -> Bool {
        guard id != 0 else { return true }
        let status = IOPMAssertionRelease(id)
        // Timed user-activity assertions may already have expired. Retain other
        // failed handles so a later disable/deinit can retry their release.
        if status == kIOReturnSuccess || status == kIOReturnNotFound {
            id = 0
            return true
        }
        NSLog("[DisplayWake] Failed to release assertion, error code: \(status)")
        return false
    }

    private func wakeDisplayIfNeeded() -> Bool {
        // A queued wake from refresh/session setup must not undo video demand.
        // Resume itself never wakes; an explicit later wake may do so.
        if IsScreenCaptureVideoPaused() { return true }
        let assertionResult = IOPMAssertionDeclareUserActivity(
            "Remote desktop video requested" as CFString,
            kIOPMUserActiveLocal,
            &wakeAssertionID
        )

        if assertionResult == kIOReturnSuccess {
            NSLog("[DisplayWake] Display wake triggered")
            return true
        } else {
            NSLog("[DisplayWake] Failed to wake display, error code: \(assertionResult)")
            return false
        }
    }
}
