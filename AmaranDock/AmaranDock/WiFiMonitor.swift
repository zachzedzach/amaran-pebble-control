import Foundation

/// Reads the current Wi-Fi SSID via `networksetup`. Deliberately avoids
/// CoreWLAN/CWWiFiClient, which on modern macOS requires either the
/// com.apple.developer.networking.wifi-info entitlement (paid developer
/// program only) or Location Services authorization just to read the SSID
/// — `networksetup` is a plain system admin utility with no such gate.
enum WiFiMonitor {
    static func currentSSID() -> String? {
        guard let device = wifiDeviceName(),
              let output = run("/usr/sbin/networksetup", ["-getairportnetwork", device]),
              let range = output.range(of: "Current Wi-Fi Network: ")
        else { return nil }
        let ssid = output[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return ssid.isEmpty ? nil : ssid
    }

    private static var cachedDeviceName: String?

    private static func wifiDeviceName() -> String? {
        if let cachedDeviceName { return cachedDeviceName }
        guard let output = run("/usr/sbin/networksetup", ["-listallhardwareports"]) else { return nil }
        let lines = output.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() where line.contains("Hardware Port: Wi-Fi") {
            guard index + 1 < lines.count,
                  let range = lines[index + 1].range(of: "Device: ")
            else { continue }
            let device = lines[index + 1][range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            cachedDeviceName = device
            return device
        }
        return nil
    }

    private static func run(_ path: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return nil }
        process.waitUntilExit()
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }
}
