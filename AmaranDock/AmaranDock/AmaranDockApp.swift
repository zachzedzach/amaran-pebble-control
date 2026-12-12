import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private weak var bluetooth: BluetoothController?
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var observation: AnyCancellable?
    private var blinkTimer: Timer?
    private var blinkOn = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftUI initializes the StateObject after the delegate is created;
        // defer one main-loop turn so the shared controller is ready.
        DispatchQueue.main.async { [weak self] in
            self?.installLegacyMenuBarIfNeeded()
        }
    }

    private func installLegacyMenuBarIfNeeded() {
#if compiler(>=5.9)
        guard #unavailable(macOS 13.0), let bluetooth = BluetoothController.shared else { return }
#else
        // The Command Line Tools SwiftUI SceneBuilder cannot represent the
        // availability-gated MenuBarExtra scene below.  Its AppKit status
        // item is the compatible implementation on every macOS release.
        guard let bluetooth = BluetoothController.shared else { return }
#endif
        self.bluetooth = bluetooth
        AmaranRemoteHTTPServer.shared.start(controller: bluetooth)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover(_:))
        item.button?.toolTip = "Amaran Dock"
        statusItem = item

        let panel = NSPopover()
        panel.behavior = .transient
        panel.contentSize = NSSize(width: 340, height: 500)
        panel.contentViewController = NSHostingController(
            rootView: ContentView().environmentObject(bluetooth).frame(width: 340, height: 500)
        )
        popover = panel

        observation = bluetooth.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
        blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.bluetooth?.isLooking == true else { return }
                self.blinkOn.toggle()
                self.updateStatusItem()
            }
        }
        updateStatusItem()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        return true
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton?) {
        guard let button = statusItem?.button, let popover else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func updateStatusItem() {
        guard let bluetooth, let item = statusItem, let button = item.button else { return }
        item.isVisible = bluetooth.shouldShowIcon
        let looking = bluetooth.isLooking
        let filled = looking ? blinkOn : (bluetooth.isMeshConnected && bluetooth.isPowerOn)
        let tint: NSColor? = looking ? (blinkOn ? nil : .systemGray) :
            (!bluetooth.isMeshConnected ? .systemGray : (!bluetooth.isPowerOn ? .white : nil))
        let image = NSImage(systemSymbolName: filled ? "lightbulb.fill" : "lightbulb", accessibilityDescription: "Amaran Dock")
        image?.isTemplate = (tint == nil)
        button.image = image
        button.contentTintColor = tint
    }
}

@main
struct AmaranDockApp: App {
    @StateObject private var bluetooth = BluetoothController()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView().environmentObject(bluetooth)
        }

#if compiler(>=5.9)
        if #available(macOS 13.0, *) {
            MenuBarExtra(
                isInserted: Binding(get: { bluetooth.shouldShowIcon }, set: { _ in })
            ) {
                ContentView()
                    .environmentObject(bluetooth)
                    .frame(width: 340, height: 500)
            } label: {
                MenuBarLabel(bluetooth: bluetooth)
            }
            .menuBarExtraStyle(.window)
        }
#endif
    }
}

private struct MenuBarLabel: View {
    @ObservedObject var bluetooth: BluetoothController
    @State private var blinkOn = false
    private let ticker = Timer.publish(every: 0.6, on: .main, in: .common).autoconnect()

    private var filled: Bool {
        bluetooth.isLooking ? blinkOn : (bluetooth.isMeshConnected && bluetooth.isPowerOn)
    }

    private var tint: Color? {
        if bluetooth.isLooking { return blinkOn ? nil : .gray }
        if !bluetooth.isMeshConnected { return .gray }
        if !bluetooth.isPowerOn { return .white }
        return nil
    }

    var body: some View {
        Group {
            if let tint {
                Image(systemName: filled ? "lightbulb.fill" : "lightbulb")
                    .renderingMode(.original)
                    .foregroundStyle(tint)
            } else {
                Image(systemName: filled ? "lightbulb.fill" : "lightbulb")
            }
        }
        .onReceive(ticker) { _ in
            if bluetooth.isLooking { blinkOn.toggle() }
            else if blinkOn { blinkOn = false }
        }
    }
}
