import AppKit
import ApplicationServices

/// Lets Control + the Mac's physical brightness keys (F1/F2, or the media
/// keys on external keyboards) drive the amaran's brightness instead of the
/// display's. Plain brightness keys (no modifier) are left alone, so the
/// screen still dims/brightens normally — only the Control-held combo is
/// intercepted for the light.
///
/// Uses a CGEventTap on the session event tap rather than
/// NSEvent.addGlobalMonitorForEvents: the NSEvent global monitor only
/// reliably starts delivering events once this app's window-server session
/// has been "woken" (e.g. by clicking the menu bar icon), since it's an
/// LSUIElement accessory app with no window of its own. A CGEventTap
/// operates at the session level independent of window/focus state, which
/// is the same approach background hotkey utilities (Hammerspoon,
/// BetterTouchTool, Rocket, etc.) use — so this works immediately at
/// launch, with no need to ever open the popover first.
///
/// Requires Input Monitoring permission (System Settings > Privacy &
/// Security > Input Monitoring); macOS prompts for it the first time a tap
/// is created without it. Until granted, this simply does nothing.
@MainActor
final class GlobalHotkeys {
    // From IOKit's ev_keymap.h (NX_KEYTYPE_BRIGHTNESS_UP / _DOWN).
    private static let brightnessUpKeyCode: Int = 2
    private static let brightnessDownKeyCode: Int = 3
    private static let keyDownState: Int = 0x0A
    private static let systemDefinedEventType: CGEventType = CGEventType(rawValue: 14)! // NX_SYSDEFINED
    // Below 10% brightness, a 5% jump is a large relative change, so use a
    // finer 1% step there; above it, 5% per key press is plenty.
    private static let fineStepThreshold: Double = 10
    private static let fineStep: Double = 1
    private static let coarseStep: Double = 5
    private static let temperatureStep: Double = 100

    private weak var bluetooth: BluetoothController?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retryTask: Task<Void, Never>?

    init(bluetooth: BluetoothController) {
        self.bluetooth = bluetooth
        installTap()
    }

    deinit {
        retryTask?.cancel()
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
    }

    private func installTap() {
        let eventMask: CGEventMask = 1 << Self.systemDefinedEventType.rawValue
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: { _, type, cgEvent, refcon in
                guard let refcon else { return Unmanaged.passUnretained(cgEvent) }
                let hotkeys = Unmanaged<GlobalHotkeys>.fromOpaque(refcon).takeUnretainedValue()
                Task { @MainActor in hotkeys.handle(type: type, cgEvent: cgEvent) }
                return Unmanaged.passUnretained(cgEvent)
            },
            userInfo: refcon
        ) else {
            // Most likely Input Monitoring hasn't been granted yet. Prompt
            // once, then retry periodically in case the user grants it
            // while the app keeps running (no restart required).
            log("CGEventTap creation failed — likely missing Input Monitoring permission. Will retry.")
            scheduleRetry()
            return
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        log("Control+brightness-key hotkey installed.")
    }

    private func log(_ message: String) {
        print("[GlobalHotkeys] \(message)")
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/amarandock-mesh.log")
        let line = "\(Date()) [GlobalHotkeys] \(message)\n"
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    private func scheduleRetry() {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self, self.eventTap == nil else { return }
            self.installTap()
        }
    }

    /// A tap gets disabled by the system after a timeout if its callback
    /// runs too slowly, or if the user disables it manually — re-enable
    /// rather than silently going dead.
    private func handle(type: CGEventType, cgEvent: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return
        }
        guard let event = NSEvent(cgEvent: cgEvent) else { return }
        // systemDefined media-key events carry subtype 8 ("AUX control").
        guard event.subtype.rawValue == 8 else { return }
        guard event.modifierFlags.contains(.control) else { return }

        let keyCode = (event.data1 & 0xFFFF0000) >> 16
        let keyState = (event.data1 & 0x0000FF00) >> 8
        guard keyState == Self.keyDownState else { return }

        guard let bluetooth else { return }
        // Control–Shift is deliberately a separate path from the existing
        // Control-only brightness controls. It changes only CCT, so F1
        // (brightness down) is warmer and F2 (brightness up) is cooler.
        // Return after handling it so brightness never moves as a side effect.
        if event.modifierFlags.contains(.shift), bluetooth.temperatureHotkeysEnabled {
            switch keyCode {
            case Self.brightnessDownKeyCode:
                bluetooth.nudgeTemperature(by: -Self.temperatureStep)
            case Self.brightnessUpKeyCode:
                bluetooth.nudgeTemperature(by: Self.temperatureStep)
            default:
                break
            }
            return
        }

        // Use the fine step when either endpoint of this move is at/below
        // the threshold, so e.g. decreasing from exactly 10% steps to 9%
        // (fine) rather than jumping to 5% (coarse).
        let isFineZone = bluetooth.brightness <= Self.fineStepThreshold
            || (keyCode == Self.brightnessDownKeyCode && bluetooth.brightness - Self.coarseStep < Self.fineStepThreshold)
        let step = isFineZone ? Self.fineStep : Self.coarseStep

        switch keyCode {
        case Self.brightnessUpKeyCode:
            bluetooth.nudgeBrightness(by: step)
        case Self.brightnessDownKeyCode:
            bluetooth.nudgeBrightness(by: -step)
        default:
            break
        }
    }
}
