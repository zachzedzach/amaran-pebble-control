import AppIntents

/// Lets Siri and the Shortcuts app control the amaran directly — "Hey Siri,
/// turn on the light" — without any HomeKit bridge. App Intents are
/// discovered by the system once the app has launched (it's a login item,
/// so that's effectively always) and don't need any extra permission or
/// external dependency, unlike a self-hosted HomeKit accessory would.
@available(macOS 13.0, *)
enum AmaranIntentError: Error, CustomLocalizedStringResourceConvertible {
    case notReady

    var localizedStringResource: LocalizedStringResource {
        "Amaran Dock isn't ready yet. Open it from the menu bar and try again."
    }
}

@available(macOS 13.0, *)
@MainActor
private func requireController() throws -> BluetoothController {
    guard let controller = BluetoothController.shared else {
        throw AmaranIntentError.notReady
    }
    return controller
}

@available(macOS 13.0, *)
struct TurnOnLightIntent: AppIntent {
    static var title: LocalizedStringResource = "Turn On Light"

    @MainActor
    func perform() async throws -> some IntentResult {
        try requireController().meshPower(true)
        return .result()
    }
}

@available(macOS 13.0, *)
struct TurnOffLightIntent: AppIntent {
    static var title: LocalizedStringResource = "Turn Off Light"

    @MainActor
    func perform() async throws -> some IntentResult {
        try requireController().meshPower(false)
        return .result()
    }
}

@available(macOS 13.0, *)
struct SetLightBrightnessIntent: AppIntent {
    static var title: LocalizedStringResource = "Set Light Brightness"

    @Parameter(title: "Brightness", description: "0 to 100 percent", default: 50)
    var percentage: Int

    @MainActor
    func perform() async throws -> some IntentResult {
        let bluetooth = try requireController()
        bluetooth.brightness = Double(min(100, max(0, percentage)))
        bluetooth.applyBrightness()
        return .result()
    }
}

@available(macOS 13.0, *)
struct AmaranShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: TurnOnLightIntent(),
            phrases: [
                "Turn on \(.applicationName)",
                "Turn on my light with \(.applicationName)",
            ],
            shortTitle: "Turn On",
            systemImageName: "lightbulb.fill"
        )
        AppShortcut(
            intent: TurnOffLightIntent(),
            phrases: [
                "Turn off \(.applicationName)",
                "Turn off my light with \(.applicationName)",
            ],
            shortTitle: "Turn Off",
            systemImageName: "lightbulb.slash"
        )
        // SetLightBrightnessIntent is deliberately not given a spoken
        // phrase here: this SDK only allows AppEnum/AppEntity parameter
        // types to be embedded in a phrase, not a plain Int. The intent
        // itself still works fine as a Shortcuts action you can build
        // your own automation/phrase around in the Shortcuts app.
    }
}
