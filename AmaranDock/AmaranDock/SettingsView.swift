import SwiftUI

/// The app's real Settings window (⌘,), separate from the menu-bar popover.
/// It exists because the popover itself is unreachable whenever the menu
/// bar icon is hidden (no known network nearby, light not seen) — this is
/// the one place to fix a stuck connection or manage known networks
/// regardless of whether the icon is showing. Reopening the app while it's
/// already running (double-clicking it again in Finder/Launchpad) brings
/// this window forward — see AmaranDockApp.swift's AppDelegate.
struct SettingsView: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        Form {
            Section("Connection") {
                ConnectionStatusRow()
                Button {
                    Task { await bluetooth.forceConnect() }
                } label: {
                    Label("Connect on this network", systemImage: "antenna.radiowaves.left.and.right")
                }
                .help("Attempts to connect right now, even if this network isn't recognized yet.")
                Button {
                    NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/amarandock-mesh.log"))
                } label: {
                    Label("Open connection log", systemImage: "doc.text")
                }
            }

            Section("Known networks") {
                Text("The light is scanned for right away on these networks. Elsewhere, scanning slows down to save battery.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                KnownNetworksList()
            }
        }
        .frame(width: 420, height: 420)
    }
}

private struct ConnectionStatusRow: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        HStack {
            Circle()
                .fill(bluetooth.isMeshConnected ? Color.green : Color.gray)
                .frame(width: 8, height: 8)
            Text(bluetooth.isMeshConnected ? "Connected" : "Not connected")
            Spacer()
            if let quality = bluetooth.signalQuality {
                Text(quality).foregroundStyle(.secondary)
            }
        }
        if let network = bluetooth.currentSSID {
            HStack {
                Text("Current network")
                Spacer()
                Text(network).foregroundStyle(.secondary)
                if !bluetooth.knownNetworks.contains(network) {
                    Button("Add") { bluetooth.addKnownNetwork(network) }
                        .controlSize(.small)
                }
            }
        }
    }
}

private struct KnownNetworksList: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    @State private var newNetworkName = ""

    var body: some View {
        ForEach(Array(bluetooth.knownNetworks).sorted(), id: \.self) { network in
            HStack {
                Text(network)
                Spacer()
                Button {
                    bluetooth.removeKnownNetwork(network)
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        HStack {
            TextField("Network name", text: $newNetworkName)
            Button("Add") {
                bluetooth.addKnownNetwork(newNetworkName)
                newNetworkName = ""
            }
            .disabled(newNetworkName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}
