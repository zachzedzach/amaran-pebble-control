import Combine
import CoreBluetooth
import Foundation
import SwiftUI

struct DiscoveredLight: Identifiable, Equatable {
    let id: UUID
    var name: String
    var rssi: Int
    var state: ConnectionState = .disconnected
    var services: [String] = []

    enum ConnectionState: String {
        case disconnected = "Available"
        case connecting = "Connecting…"
        case connected = "Connected"
    }
}

@MainActor
final class BluetoothController: NSObject, ObservableObject {
    static let minKelvin: Double = 2700
    // amaran 200x S's full bi-color CCT range.
    static let maxKelvin: Double = 6500

    @Published private(set) var lights: [DiscoveredLight] = []
    @Published private(set) var status = "Bluetooth is starting…"
    @Published private(set) var isScanning = false
    @Published private(set) var isTargetInRange = false
    @Published private(set) var meshStatus = "Local mesh control service is not connected."
    @Published private(set) var meshLights: [MeshLight] = []
    // Seeded from the last value we successfully sent, not a guess — the mesh
    // library has no status-readback, so this is the closest we can get to the
    // fixture's real state without risking a jump on next send.
    @Published var brightness = UserDefaults.standard.object(forKey: "lastBrightness") as? Double ?? 50.0 {
        didSet { UserDefaults.standard.set(brightness, forKey: "lastBrightness") }
    }
    @Published var kelvin = UserDefaults.standard.object(forKey: "lastKelvin") as? Double ?? 5600.0 {
        didSet { UserDefaults.standard.set(kelvin, forKey: "lastKelvin") }
    }
    @Published var isPowerOn = UserDefaults.standard.object(forKey: "lastPowerOn") as? Bool
        ?? ((UserDefaults.standard.object(forKey: "lastBrightness") as? Double ?? 50.0) > 0) {
        didSet { UserDefaults.standard.set(isPowerOn, forKey: "lastPowerOn") }
    }
    @Published var incandescentMode = UserDefaults.standard.object(forKey: "incandescentMode") as? Bool ?? false {
        didSet { UserDefaults.standard.set(incandescentMode, forKey: "incandescentMode") }
    }
    @Published var incandescentPeakKelvin = BluetoothController.maxKelvin
    @Published var incandescentMinimumKelvin = BluetoothController.minKelvin
    @Published var temperatureHotkeysEnabled = UserDefaults.standard.object(forKey: "temperatureHotkeysEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(temperatureHotkeysEnabled, forKey: "temperatureHotkeysEnabled") }
    }

    // MARK: Sunrise / sunset ramps

    @Published var sunriseEnabled = UserDefaults.standard.object(forKey: "sunriseEnabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sunriseEnabled, forKey: "sunriseEnabled") }
    }
    @Published var sunriseScheduleMode = SunriseScheduleMode(rawValue: UserDefaults.standard.string(forKey: "sunriseScheduleMode") ?? "") ?? .automatic {
        // didSet fires on every assignment, even reselecting the mode it's
        // already in (a redundant tap on an already-active segmented
        // control still sends its action) — without the oldValue guard,
        // that silently pushed the one-shot day forward a day each time,
        // with no indication anything changed. This is what actually
        // caused a scheduled sunrise to go quiet: it doesn't run early or
        // late, it just doesn't run at all that day.
        didSet {
            UserDefaults.standard.set(sunriseScheduleMode.rawValue, forKey: "sunriseScheduleMode")
            if sunriseScheduleMode == .once, oldValue != .once { sunriseOneShotDay = Self.nextOneShotDay(for: sunriseTimeTable) }
            lastSunriseBrightness = nil
            updateSunriseIfNeeded()
        }
    }
    @Published var sunriseWeekdays = BluetoothController.loadWeekdays(key: "sunriseWeekdays") {
        didSet {
            UserDefaults.standard.set(sunriseWeekdays.sorted(), forKey: "sunriseWeekdays")
            lastSunriseBrightness = nil
            updateSunriseIfNeeded()
        }
    }
    @Published private(set) var sunriseOneShotDay = BluetoothController.loadOneShotDay(key: "sunriseOneShotDay") {
        didSet { UserDefaults.standard.set(sunriseOneShotDay, forKey: "sunriseOneShotDay") }
    }
    @Published private(set) var sunriseStatus = "Daily sunrise: 8:00–8:10 AM"
    @Published var sunriseTimeTable = BluetoothController.loadTimeTable(key: "sunriseTimeTable", defaultStart: 8 * 60, defaultEnd: 8 * 60 + 10) {
        didSet {
            BluetoothController.saveTimeTable(sunriseTimeTable, key: "sunriseTimeTable")
            lastSunriseBrightness = nil
            updateSunriseIfNeeded()
        }
    }
    @Published var sunriseMaxBrightness = UserDefaults.standard.object(forKey: "sunriseMaxBrightness") as? Double ?? 100 {
        didSet { UserDefaults.standard.set(sunriseMaxBrightness, forKey: "sunriseMaxBrightness") }
    }
    @Published var sunrisePeakKelvin = UserDefaults.standard.object(forKey: "sunrisePeakKelvin") as? Double ?? BluetoothController.maxKelvin {
        didSet { UserDefaults.standard.set(sunrisePeakKelvin, forKey: "sunrisePeakKelvin") }
    }

    /// Mirrors the sunrise ramp, but fading brightness (and color
    /// temperature) back down instead of up. Shares all the same
    /// weekday/one-shot/granularity machinery below.
    @Published var sunsetEnabled = UserDefaults.standard.object(forKey: "sunsetEnabled") as? Bool ?? false {
        didSet { UserDefaults.standard.set(sunsetEnabled, forKey: "sunsetEnabled") }
    }
    @Published var sunsetScheduleMode = SunriseScheduleMode(rawValue: UserDefaults.standard.string(forKey: "sunsetScheduleMode") ?? "") ?? .automatic {
        didSet {
            UserDefaults.standard.set(sunsetScheduleMode.rawValue, forKey: "sunsetScheduleMode")
            if sunsetScheduleMode == .once, oldValue != .once { sunsetOneShotDay = Self.nextOneShotDay(for: sunsetTimeTable) }
            lastSunsetBrightness = nil
            sunsetStartBrightness = nil
            sunsetStartDay = nil
            updateSunsetIfNeeded()
        }
    }
    @Published var sunsetWeekdays = BluetoothController.loadWeekdays(key: "sunsetWeekdays") {
        didSet {
            UserDefaults.standard.set(sunsetWeekdays.sorted(), forKey: "sunsetWeekdays")
            lastSunsetBrightness = nil
            sunsetStartBrightness = nil
            sunsetStartDay = nil
            updateSunsetIfNeeded()
        }
    }
    @Published private(set) var sunsetOneShotDay = BluetoothController.loadOneShotDay(key: "sunsetOneShotDay") {
        didSet { UserDefaults.standard.set(sunsetOneShotDay, forKey: "sunsetOneShotDay") }
    }
    @Published private(set) var sunsetStatus = "Sunset is off"
    @Published var sunsetTimeTable = BluetoothController.loadTimeTable(key: "sunsetTimeTable", defaultStart: 21 * 60, defaultEnd: 21 * 60 + 10) {
        didSet {
            BluetoothController.saveTimeTable(sunsetTimeTable, key: "sunsetTimeTable")
            lastSunsetBrightness = nil
            sunsetStartBrightness = nil
            sunsetStartDay = nil
            updateSunsetIfNeeded()
        }
    }
    @Published var sunsetMaxBrightness = UserDefaults.standard.object(forKey: "sunsetMaxBrightness") as? Double ?? 100 {
        didSet { UserDefaults.standard.set(sunsetMaxBrightness, forKey: "sunsetMaxBrightness") }
    }
    @Published var sunsetPeakKelvin = UserDefaults.standard.object(forKey: "sunsetPeakKelvin") as? Double ?? BluetoothController.maxKelvin {
        didSet { UserDefaults.standard.set(sunsetPeakKelvin, forKey: "sunsetPeakKelvin") }
    }
    enum SunsetCue: String, CaseIterable, Identifiable {
        case none, dip, peak
        var id: String { rawValue }
        var title: String {
            switch self {
            case .none: return "None"
            case .dip: return "Dip"
            case .peak: return "Peak"
            }
        }
    }
    @Published var sunsetCue = SunsetCue(rawValue: UserDefaults.standard.string(forKey: "sunsetCue") ?? "dip") ?? .dip {
        didSet { UserDefaults.standard.set(sunsetCue.rawValue, forKey: "sunsetCue") }
    }

    // MARK: Presets

    /// Named brightness/color snapshots — save the current look, recall it
    /// with one tap instead of re-dragging every slider.
    @Published private(set) var presets = BluetoothController.loadPresets()

    struct LightPreset: Identifiable, Codable, Equatable {
        var id = UUID()
        var name: String
        var mode: LightMode
        var brightness: Double
        var kelvin: Double
    }

    private static func loadPresets() -> [LightPreset] {
        guard let data = UserDefaults.standard.data(forKey: "lightPresets"),
              let presets = try? JSONDecoder().decode([LightPreset].self, from: data) else { return [] }
        return presets
    }

    private func savePresets() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: "lightPresets")
        }
    }

    func savePreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = LightPreset(name: trimmed, mode: lightMode, brightness: brightness, kelvin: kelvin)
        presets.removeAll { $0.name == trimmed }
        presets.append(preset)
        savePresets()
    }

    func deletePreset(_ preset: LightPreset) {
        presets.removeAll { $0.id == preset.id }
        savePresets()
    }

    func applyPreset(_ preset: LightPreset) {
        brightness = preset.brightness
        kelvin = preset.kelvin
        lightMode = preset.mode
    }

    // MARK: Persistence helpers

    private static func loadWeekdays(key: String) -> Set<Int> {
        let stored = UserDefaults.standard.array(forKey: key)?.compactMap { ($0 as? NSNumber)?.intValue } ?? Array(1...7)
        return Set(stored.filter { (1...7).contains($0) })
    }

    private static func loadOneShotDay(key: String) -> Date? {
        guard UserDefaults.standard.object(forKey: key) != nil else { return nil }
        return UserDefaults.standard.object(forKey: key) as? Date
    }

    /// "Once" targets the next occurrence of the ramp's window, not
    /// literally the next calendar date: if today's window hasn't started
    /// yet (e.g. it's 3 AM and the window starts at 7:50 AM), it targets
    /// today — setting it before the window opens should apply that same
    /// day, not skip a full 24+ hours ahead. Only once today's window has
    /// already started (or passed) does it roll over to tomorrow.
    private static func nextOneShotDay(for table: RampTimeTable, calendar: Calendar = .current, now: Date = Date()) -> Date? {
        let today = calendar.startOfDay(for: now)
        let window = table.window(for: calendar.component(.weekday, from: now))
        guard let startTime = calendar.date(bySettingHour: window.startMinutes / 60, minute: window.startMinutes % 60, second: 0, of: now) else {
            return calendar.date(byAdding: .day, value: 1, to: today)
        }
        if now < startTime { return today }
        return calendar.date(byAdding: .day, value: 1, to: today)
    }

    private static func loadTimeTable(key: String, defaultStart: Int, defaultEnd: Int) -> RampTimeTable {
        guard let data = UserDefaults.standard.data(forKey: key),
              let table = try? JSONDecoder().decode(RampTimeTable.self, from: data) else {
            return RampTimeTable(startMinutes: defaultStart, endMinutes: defaultEnd)
        }
        return table
    }

    private static func saveTimeTable(_ table: RampTimeTable, key: String) {
        if let data = try? JSONEncoder().encode(table) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    enum LightMode: String, CaseIterable, Identifiable, Codable {
        case incandescent = "Incandescent"
        case manual = "Manual"
        var id: String { rawValue }
    }

    enum SunriseScheduleMode: String, CaseIterable, Identifiable {
        case automatic = "Automatic"
        // Renamed from "Tomorrow": it can land on today if the window
        // hasn't started yet when you set it — see nextOneShotDay(for:).
        case once = "Once"
        var id: String { rawValue }
    }

    /// Presents incandescentMode as one exclusive choice against Manual for the UI.
    var lightMode: LightMode {
        get { incandescentMode ? .incandescent : .manual }
        set {
            incandescentMode = newValue == .incandescent
            switch newValue {
            case .incandescent: applyIncandescentMode()
            case .manual: setCCT()
            }
        }
    }

    private var liveUpdateTask: Task<Void, Never>?
    private var lastLiveFire: Date = .distantPast
    private let liveUpdateInterval: TimeInterval = 0.06

    /// Coalesces rapid slider-drag updates so we don't flood the BLE mesh
    /// with a command per pixel, while staying responsive: fires
    /// immediately on the leading edge (so the very first movement is
    /// instant), then throttles anything faster than `liveUpdateInterval`
    /// by scheduling a single trailing call with the latest value.
    private func liveUpdate(_ action: @escaping () -> Void) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastLiveFire)
        liveUpdateTask?.cancel()
        if elapsed >= liveUpdateInterval {
            lastLiveFire = now
            action()
        } else {
            let remaining = liveUpdateInterval - elapsed
            liveUpdateTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.lastLiveFire = Date()
                action()
            }
        }
    }

    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var lastTargetSeen: Date?
    private var presenceMonitoringSince: Date?
    private var presenceTimer: Timer?
    private var presenceScanTask: Task<Void, Never>?
    private let targetAdvertisementName = "SLCK Light"
    private let presenceTimeout: TimeInterval = 12
    let mesh = MeshController()
    // Mirrors mesh.isConnected into a @Published property on this object so
    // the menu-bar icon's visibility binding actually observes it. Once the
    // mesh connection is established the fixture stops advertising (normal
    // BLE behavior for a connected peripheral), so isTargetInRange alone
    // would otherwise time out and hide the icon while everything still
    // works — the icon should stay visible whenever either is true.
    @Published private(set) var isMeshConnected = false
    @Published private(set) var meshRSSI: Int?
    @Published private(set) var meshConnectedAt: Date?
    /// True while a connection attempt (scan/connect) is actively in
    /// flight, whether from the auto-reconnect loop or a manual "Connect"
    /// press — drives the blinking menu-bar icon.
    @Published private(set) var isMeshConnecting = false
    // Control+brightness-key global monitor. Routes through nudgeBrightness()
    // -> applyBrightness(), the same path the UI slider/buttons use, so it
    // respects whichever of Incandescent/Manual mode is active.
    private var hotkeys: GlobalHotkeys?
    // Networks where the light actually lives. Off of these, presence/
    // reconnect scanning goes straight to a slow, battery-friendly interval
    // instead of the responsive schedule used at home. Mutable and
    // persisted, seeded with the networks known at the time this was
    // written, and grown automatically the first time a connection
    // succeeds on a network not already in the list.
    @Published private(set) var knownNetworks = BluetoothController.loadKnownNetworks()
    private static let awayNetworkScanInterval: TimeInterval = 300
    @Published private(set) var isOnHomeNetwork = true
    @Published private(set) var currentSSID: String?
    private var networkCheckTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var reconnectTask: Task<Void, Never>?
    private let reconnectInterval: TimeInterval = 15
    private var sunriseTimer: Timer?
    private var lastSunriseBrightness: Double?
    private var lastSunsetBrightness: Double?
    private var sunsetStartBrightness: Double?
    private var sunsetStartDay: Date?
    private var sunriseSkippedDay = UserDefaults.standard.string(forKey: "sunriseSkippedDay")

    private static func loadKnownNetworks() -> Set<String> {
        guard let stored = UserDefaults.standard.array(forKey: "knownNetworks") as? [String] else {
            return ["Brittany Apartments - Main", "Brittany House", "Hmmm"]
        }
        return Set(stored)
    }

    private func saveKnownNetworks() {
        UserDefaults.standard.set(Array(knownNetworks).sorted(), forKey: "knownNetworks")
    }

    func addKnownNetwork(_ ssid: String) {
        let trimmed = ssid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !knownNetworks.contains(trimmed) else { return }
        knownNetworks.insert(trimmed)
        saveKnownNetworks()
        if trimmed == currentSSID { isOnHomeNetwork = true }
    }

    func removeKnownNetwork(_ ssid: String) {
        knownNetworks.remove(ssid)
        saveKnownNetworks()
        if ssid == currentSSID { isOnHomeNetwork = false }
    }

    /// True only while a connection attempt is actually in flight (not just
    /// because the background presence scan flag is set — that stays on
    /// essentially forever, which made the icon blink around the clock).
    /// The menu-bar label view owns the blink animation itself so the tick
    /// doesn't republish this whole object and re-render the popover.
    var isLooking: Bool {
        !isMeshConnected && isMeshConnecting
    }

    /// Hidden entirely when off every known network and the fixture hasn't
    /// been seen or connected — nothing useful to show or do. Visible
    /// whenever on a known network (even if not yet connected), the
    /// fixture is nearby, it's connected, or a manual connect attempt is
    /// underway (so pressing "Connect" in Settings gives visible feedback
    /// even from an unrecognized network).
    var shouldShowIcon: Bool {
        isMeshConnected || isTargetInRange || isOnHomeNetwork || isMeshConnecting
    }

    /// Signal quality bucket for the last RSSI seen from the relay, in
    /// plain words instead of a raw dBm number.
    var signalQuality: String? {
        guard let rssi = meshRSSI else { return nil }
        switch rssi {
        case -55...0: return "Excellent"
        case -70..<(-55): return "Good"
        case -85..<(-70): return "Weak"
        default: return "Very weak"
        }
    }

    func sunriseWindow(for weekday: Int) -> DayWindow {
        sunriseTimeTable.window(for: weekday)
    }

    func setSunriseWindow(_ window: DayWindow, for weekday: Int) {
        sunriseTimeTable.setWindow(window, for: weekday)
    }

    var sunriseScheduleDescription: String {
        rampScheduleDescription(label: "sunrise", scheduleMode: sunriseScheduleMode, table: sunriseTimeTable, oneShotDay: sunriseOneShotDay)
    }

    func toggleSunriseWeekday(_ weekday: Int) {
        toggle(weekday, in: &sunriseWeekdays)
    }

    func isSunriseScheduled(on weekday: Int) -> Bool {
        sunriseWeekdays.contains(weekday)
    }

    func sunsetWindow(for weekday: Int) -> DayWindow {
        sunsetTimeTable.window(for: weekday)
    }

    func setSunsetWindow(_ window: DayWindow, for weekday: Int) {
        sunsetTimeTable.setWindow(window, for: weekday)
    }

    var sunsetScheduleDescription: String {
        rampScheduleDescription(label: "sunset", scheduleMode: sunsetScheduleMode, table: sunsetTimeTable, oneShotDay: sunsetOneShotDay)
    }

    func scheduleConfiguration(name: String) -> [String: Any]? {
        let sunrise = name == "sunrise"
        guard sunrise || name == "sunset" else { return nil }
        let table = sunrise ? sunriseTimeTable : sunsetTimeTable
        guard let data = try? JSONEncoder().encode(table),
              let tableObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var result = tableObject
        result["enabled"] = sunrise ? sunriseEnabled : sunsetEnabled
        result["mode"] = sunrise ? sunriseScheduleMode.rawValue : sunsetScheduleMode.rawValue
        result["weekdays"] = (sunrise ? sunriseWeekdays : sunsetWeekdays).sorted()
        result["maxBrightness"] = sunrise ? sunriseMaxBrightness : sunsetMaxBrightness
        result["peakKelvin"] = sunrise ? sunrisePeakKelvin : sunsetPeakKelvin
        if !sunrise { result["cue"] = sunsetCue.rawValue }
        return result
    }

    @discardableResult
    func updateScheduleConfiguration(name: String, object: [String: Any]) -> Bool {
        let sunrise = name == "sunrise"
        guard sunrise || name == "sunset",
              let enabled = object["enabled"] as? Bool,
              let modeRaw = object["mode"] as? String,
              let mode = SunriseScheduleMode(rawValue: modeRaw),
              let granularityRaw = object["granularity"] as? String,
              let granularity = TimeGranularity(rawValue: granularityRaw),
              let weekdaysRaw = object["weekdays"] as? [NSNumber],
              weekdaysRaw.allSatisfy({ (1...7).contains($0.intValue) }),
              let maxBrightness = object["maxBrightness"] as? Double,
              (1...100).contains(maxBrightness),
              let peakKelvin = object["peakKelvin"] as? Double,
              (Self.minKelvin...Self.maxKelvin).contains(peakKelvin) else { return false }
        if !sunrise, let cue = object["cue"] as? String, SunsetCue(rawValue: cue) == nil { return false }
        let tableKeys = ["granularity", "everyDay", "weekday", "weekend", "perDay"]
        var tableObject: [String: Any] = [:]
        for key in tableKeys {
            guard let value = object[key] else { return false }
            tableObject[key] = value
        }
        guard let tableData = try? JSONSerialization.data(withJSONObject: tableObject),
              let table = try? JSONDecoder().decode(RampTimeTable.self, from: tableData),
              table.granularity == granularity else { return false }
        let windows: [DayWindow]
        switch granularity {
        case .everyDay: windows = [table.everyDay]
        case .weekdayWeekend: windows = [table.weekday, table.weekend]
        case .perDay: windows = Array(table.perDay.values)
        }
        guard !windows.isEmpty, windows.allSatisfy({
            (0..<1440).contains($0.startMinutes) && (0..<1440).contains($0.endMinutes) && $0.endMinutes > $0.startMinutes
        }) else { return false }

        if sunrise {
            sunriseTimeTable = table
            sunriseWeekdays = Set(weekdaysRaw.map(\.intValue))
            sunriseMaxBrightness = maxBrightness
            sunrisePeakKelvin = peakKelvin
            sunriseScheduleMode = mode
            sunriseEnabled = enabled
        } else {
            sunsetTimeTable = table
            sunsetWeekdays = Set(weekdaysRaw.map(\.intValue))
            sunsetMaxBrightness = maxBrightness
            sunsetPeakKelvin = peakKelvin
            sunsetScheduleMode = mode
            sunsetEnabled = enabled
            if let cue = object["cue"] as? String, let selected = SunsetCue(rawValue: cue) { sunsetCue = selected }
        }
        return true
    }

    func toggleSunsetWeekday(_ weekday: Int) {
        toggle(weekday, in: &sunsetWeekdays)
    }

    func isSunsetScheduled(on weekday: Int) -> Bool {
        sunsetWeekdays.contains(weekday)
    }

    private func toggle(_ weekday: Int, in set: inout Set<Int>) {
        guard (1...7).contains(weekday) else { return }
        if set.contains(weekday) { set.remove(weekday) } else { set.insert(weekday) }
    }

    private func rampScheduleDescription(label: String, scheduleMode: SunriseScheduleMode, table: RampTimeTable, oneShotDay: Date?) -> String {
        let today = Calendar.current.component(.weekday, from: Date())
        let window = table.window(for: today)
        let times = "\(Self.time(forMinutes: window.startMinutes).formatted(date: .omitted, time: .shortened))–\(Self.time(forMinutes: window.endMinutes).formatted(date: .omitted, time: .shortened))"
        switch scheduleMode {
        case .automatic:
            return "Automatic \(label): \(times)"
        case .once:
            guard let day = oneShotDay else { return "One-time \(label): \(times)" }
            return "One-time \(label): \(day.formatted(.dateTime.weekday(.wide).month().day())) \(times)"
        }
    }

    /// Lets AmaranIntents.swift's App Intents (Siri/Shortcuts) reach the
    /// one running instance, since intents are instantiated by the system
    /// rather than by this app's own view hierarchy.
    static weak var shared: BluetoothController?

    override init() {
        super.init()
        Self.shared = self
        central = CBCentralManager(delegate: self, queue: .main)
        hotkeys = GlobalHotkeys(bluetooth: self)
        // Keep isMeshConnected (and therefore the menu bar icon/color) in
        // sync with the actual connection, including an unsolicited
        // disconnect the reconnect loop below then reacts to — not just at
        // the moments refreshMesh()/sendMesh() happen to run.
        mesh.$isConnected
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                self?.isMeshConnected = connected
                if connected { self?.learnCurrentNetworkIfNeeded() }
            }
            .store(in: &cancellables)
        mesh.$lastRSSI
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rssi in self?.meshRSSI = rssi }
            .store(in: &cancellables)
        mesh.$connectedAt
            .receive(on: DispatchQueue.main)
            .sink { [weak self] date in self?.meshConnectedAt = date }
            .store(in: &cancellables)
        startAutoReconnect()
        startNetworkMonitoring()
        startSunriseSchedule()
        Task { await self.refreshMesh() }
    }

    deinit {
        presenceTimer?.invalidate()
        presenceScanTask?.cancel()
        reconnectTask?.cancel()
        networkCheckTask?.cancel()
        sunriseTimer?.invalidate()
    }

    /// The first time a connection succeeds on a network that isn't already
    /// in the known list, add it — so the next visit there scans on the
    /// fast, responsive schedule instead of the slow away-from-home one.
    private func learnCurrentNetworkIfNeeded() {
        guard let ssid = currentSSID, !knownNetworks.contains(ssid) else { return }
        addKnownNetwork(ssid)
    }

    /// Checks often enough to produce one roughly 1% brightness step every
    /// six seconds. The calculation is based on wall-clock time rather than
    /// a running counter, so a brief sleep/wake catches up to the correct
    /// point in the ramp rather than restarting it. Drives both sunrise and
    /// sunset off the same timer.
    private func startSunriseSchedule() {
        updateSunriseIfNeeded()
        updateSunsetIfNeeded()
        sunriseTimer?.invalidate()
        sunriseTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: true) { [weak self] _ in
            self?.updateSunriseIfNeeded()
            self?.updateSunsetIfNeeded()
        }
    }

    /// Shared sunrise/sunset math: `rising` true fades brightness/CCT up
    /// toward their peak, false fades down from it. Sends CCT directly
    /// (brightness + kelvin together) rather than routing through whatever
    /// mode is active, so "max brightness"/"max color temperature" mean
    /// exactly what they say regardless of the current Incandescent/Manual
    /// choice.
    private func updateRampIfNeeded(
        now: Date, calendar: Calendar, rising: Bool,
        enabled: Bool, table: RampTimeTable, maxBrightness: Double, peakKelvin: Double,
        scheduleMode: SunriseScheduleMode, weekdays: Set<Int>, oneShotDay: Date?,
        label: String,
        disable: () -> Void, setOneShotFinished: () -> Void,
        setStatus: (String) -> Void, description: () -> String, lastApplied: inout Double?
    ) {
        guard enabled else {
            setStatus("\(label) is off")
            lastApplied = nil
            if !rising { sunsetStartBrightness = nil; sunsetStartDay = nil }
            return
        }
        let weekday = calendar.component(.weekday, from: now)
        let window = table.window(for: weekday)
        let start = max(0, min(23 * 60 + 59, window.startMinutes))
        let end = max(0, min(23 * 60 + 59, window.endMinutes))
        guard end > start else {
            setStatus("Choose an end time after the start time")
            lastApplied = nil
            return
        }
        if scheduleMode == .once,
           let oneShotDay,
           calendar.startOfDay(for: now) > calendar.startOfDay(for: oneShotDay) {
            disable()
            setOneShotFinished()
            lastApplied = nil
            return
        }
        guard let dateWindow = rampWindow(now: now, calendar: calendar, startMinutes: start, endMinutes: end, scheduleMode: scheduleMode, weekdays: weekdays, oneShotDay: oneShotDay) else {
            setStatus(description())
            lastApplied = nil
            if !rising { sunsetStartBrightness = nil; sunsetStartDay = nil }
            return
        }
        if rising, sunriseSkippedDay == Self.localDayKey(for: dateWindow.start, calendar: calendar) {
            setStatus("Sunrise canceled for today")
            lastApplied = nil
            return
        }
        guard now >= dateWindow.start && now <= dateWindow.end else {
            if !rising {
                sunsetStartBrightness = nil
                sunsetStartDay = nil
            }
            if scheduleMode == .once, now > dateWindow.end {
                disable()
                setOneShotFinished()
            } else {
                setStatus(description())
            }
            lastApplied = nil
            return
        }

        let progress = min(1, max(0, now.timeIntervalSince(dateWindow.start) / dateWindow.end.timeIntervalSince(dateWindow.start)))
        var justStartedSunset = false
        if !rising, sunsetStartDay != dateWindow.start {
            sunsetStartDay = dateWindow.start
            sunsetStartBrightness = isPowerOn ? min(100, max(0, brightness)) : 0
            justStartedSunset = true
        }
        let startBrightness = rising ? 0 : (sunsetStartBrightness ?? min(100, max(0, brightness)))
        let rampFraction = rising ? progress : 1 - progress
        let targetBrightness = rising
            ? (rampFraction * max(0, min(100, maxBrightness))).rounded()
            : (startBrightness * rampFraction).rounded()
        let targetKelvin = Self.minKelvin + rampFraction * (max(Self.minKelvin, min(Self.maxKelvin, peakKelvin)) - Self.minKelvin)
        setStatus("\(label) in progress: \(Int(targetBrightness))%")
        guard lastApplied != targetBrightness else { return }
        lastApplied = targetBrightness
        if !rising, justStartedSunset, now.timeIntervalSince(dateWindow.start) <= 15, sunsetCue != .none {
            playSunsetCueIfNeeded(startingBrightness: startBrightness, kelvin: kelvin)
            return
        }
        setCCT(brightness: targetBrightness, kelvin: targetKelvin)
    }

    private static func localDayKey(for date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    private func cancelSunriseForManualChange(now: Date = Date(), calendar: Calendar = .current) {
        guard sunriseEnabled else { return }
        let weekday = calendar.component(.weekday, from: now)
        let window = sunriseTimeTable.window(for: weekday)
        guard let dateWindow = rampWindow(now: now, calendar: calendar,
                                          startMinutes: window.startMinutes, endMinutes: window.endMinutes,
                                          scheduleMode: sunriseScheduleMode, weekdays: sunriseWeekdays,
                                          oneShotDay: sunriseOneShotDay),
              now >= dateWindow.start, now <= dateWindow.end else { return }
        sunriseSkippedDay = Self.localDayKey(for: dateWindow.start, calendar: calendar)
        UserDefaults.standard.set(sunriseSkippedDay, forKey: "sunriseSkippedDay")
        lastSunriseBrightness = nil
        updateSunriseIfNeeded(now: now, calendar: calendar)
    }

    private func playSunsetCueIfNeeded(startingBrightness: Double, kelvin: Double) {
        guard sunsetCue != .none, startingBrightness > 0 else { return }
        let cueBrightness = sunsetCue == .dip ? 0.0 : 100.0
        Task { [weak self] in
            guard let self else { return }
            if !self.mesh.isConnected, !(await self.attemptMeshConnect()) { return }
            await self.mesh.setCCT(brightnessPercent: cueBrightness, kelvin: kelvin, retries: 1)
            try? await Task.sleep(nanoseconds: 50_000_000)
            await self.mesh.setCCT(brightnessPercent: startingBrightness, kelvin: kelvin, retries: 1)
        }
    }

    private func updateSunriseIfNeeded(now: Date = Date(), calendar: Calendar = .current) {
        updateRampIfNeeded(
            now: now, calendar: calendar, rising: true,
            enabled: sunriseEnabled, table: sunriseTimeTable, maxBrightness: sunriseMaxBrightness, peakKelvin: sunrisePeakKelvin,
            scheduleMode: sunriseScheduleMode, weekdays: sunriseWeekdays, oneShotDay: sunriseOneShotDay,
            label: "Sunrise",
            disable: { sunriseEnabled = false },
            setOneShotFinished: { sunriseStatus = "One-time sunrise finished" },
            setStatus: { sunriseStatus = $0 },
            description: { sunriseScheduleDescription },
            lastApplied: &lastSunriseBrightness
        )
    }

    private func updateSunsetIfNeeded(now: Date = Date(), calendar: Calendar = .current) {
        updateRampIfNeeded(
            now: now, calendar: calendar, rising: false,
            enabled: sunsetEnabled, table: sunsetTimeTable, maxBrightness: sunsetMaxBrightness, peakKelvin: sunsetPeakKelvin,
            scheduleMode: sunsetScheduleMode, weekdays: sunsetWeekdays, oneShotDay: sunsetOneShotDay,
            label: "Sunset",
            disable: { sunsetEnabled = false },
            setOneShotFinished: { sunsetStatus = "One-time sunset finished" },
            setStatus: { sunsetStatus = $0 },
            description: { sunsetScheduleDescription },
            lastApplied: &lastSunsetBrightness
        )
    }

    private func rampWindow(now: Date, calendar: Calendar, startMinutes: Int, endMinutes: Int, scheduleMode: SunriseScheduleMode, weekdays: Set<Int>, oneShotDay: Date?) -> (start: Date, end: Date)? {
        let scheduledDay: Date
        switch scheduleMode {
        case .automatic:
            guard weekdays.contains(calendar.component(.weekday, from: now)) else { return nil }
            scheduledDay = now
        case .once:
            guard let oneShotDay, calendar.isDate(now, inSameDayAs: oneShotDay) else { return nil }
            scheduledDay = oneShotDay
        }
        guard let start = calendar.date(bySettingHour: startMinutes / 60, minute: startMinutes % 60, second: 0, of: scheduledDay),
              let end = calendar.date(bySettingHour: endMinutes / 60, minute: endMinutes % 60, second: 0, of: scheduledDay) else { return nil }
        return (start, end)
    }

    static func time(forMinutes minutes: Int, calendar: Calendar = .current) -> Date {
        let clamped = max(0, min(23 * 60 + 59, minutes))
        return calendar.date(bySettingHour: clamped / 60, minute: clamped % 60, second: 0, of: Date()) ?? Date()
    }

    static func minutesSinceMidnight(_ date: Date, calendar: Calendar = .current) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return (components.hour ?? 0) * 60 + (components.minute ?? 0)
    }

    /// Polls the current Wi-Fi SSID and flags whether it's one of the
    /// networks the light actually lives on, so scanning can stay slow
    /// everywhere else instead of guessing purely from "have I seen the
    /// fixture lately" (which away from home is always going to be "no",
    /// but doesn't tell you whether it's worth checking again soon).
    private func startNetworkMonitoring() {
        networkCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let ssid = await Task.detached(priority: .utility) { WiFiMonitor.currentSSID() }.value
                self.currentSSID = ssid
                self.isOnHomeNetwork = ssid.map { self.knownNetworks.contains($0) } ?? false
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
    }

    /// Retries the mesh connection periodically whenever it's down, backing
    /// off exponentially (15s -> 30s -> ... capped at 5min) the longer it
    /// keeps failing, so leaving the light out of range for hours (e.g. at
    /// school) doesn't leave two Bluetooth radios scanning nonstop the
    /// whole time for nothing. Resets to the fast interval as soon as a
    /// connection succeeds, so it's responsive again once back in range.
    private func startAutoReconnect() {
        reconnectTask = Task { [weak self] in
            var backoff = self?.reconnectInterval ?? 15
            let maxBackoff: TimeInterval = 300
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.isOnHomeNetwork ? backoff : Self.awayNetworkScanInterval
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if !self.mesh.isConnected {
                    let connected = await self.attemptMeshConnect()
                    backoff = connected ? self.reconnectInterval : min(maxBackoff, backoff * 2)
                } else {
                    backoff = self.reconnectInterval
                }
            }
        }
    }

    /// Manual "Connect on this network" action for the Settings window:
    /// forces an immediate attempt regardless of the home-network gating
    /// or backoff timing the automatic loop uses. On success the current
    /// network is learned automatically via the isConnected sink.
    @discardableResult
    func forceConnect() async -> Bool {
        await attemptMeshConnect()
    }

    private func attemptMeshConnect() async -> Bool {
        isMeshConnecting = true
        let connected = await mesh.connect()
        isMeshConnecting = false
        if !connected { meshStatus = mesh.statusText }
        return connected
    }

    private func startPresenceMonitoring() {
        guard central.state == .poweredOn else { return }
        isScanning = true
        presenceMonitoringSince = Date()
        presenceTimer?.invalidate()
        presenceTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            self?.updatePresence()
        }
        status = "Watching for your amaran 200x S."
        presenceScanTask?.cancel()
        presenceScanTask = Task { [weak self] in
            await self?.runPresenceScanLoop()
        }
    }

    /// Duty-cycles the presence scan instead of leaving it on continuously
    /// forever: while the fixture has been seen recently, scans
    /// continuously so the menu bar icon stays responsive; once it's been
    /// missing for a while, switches to short scan bursts with a growing
    /// gap between them (up to a 5-minute gap), so hours away from the
    /// light (e.g. at school) don't burn battery on nonstop scanning that
    /// was never going to find anything. Resumes continuous scanning
    /// immediately once the fixture is seen again.
    private func runPresenceScanLoop() async {
        var scanIsOn = false
        while !Task.isCancelled {
            guard central.state == .poweredOn else {
                if scanIsOn { central.stopScan(); scanIsOn = false }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }

            let gap: TimeInterval
            if !isOnHomeNetwork {
                gap = Self.awayNetworkScanInterval
            } else {
                let missingFor = lastTargetSeen.map { Date().timeIntervalSince($0) } ?? presenceMonitoringSince.map { Date().timeIntervalSince($0) } ?? 0
                switch missingFor {
                case ..<60: gap = 0
                case 60..<300: gap = 30
                case 300..<900: gap = 120
                default: gap = 300
                }
            }

            if !scanIsOn {
                // allowDuplicates: false — this only needs "seen within
                // the last 12s," not every single advertisement packet.
                // With it true, CoreBluetooth skips its normal
                // de-duplication and delivers a didDiscover for every
                // advertisement from every nearby BLE device (phones,
                // AirPods, etc.), often several times a second — that's
                // the classic cause of a BLE-scanning app showing up under
                // "Using Significant Energy." false relies on the OS's own
                // periodic redelivery, which is still well under the
                // timeout window here.
                central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
                scanIsOn = true
            }

            if gap == 0 {
                // Still fresh (or never missing long) — stay on, just
                // re-check the backoff decision periodically.
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }

            try? await Task.sleep(nanoseconds: 8_000_000_000)
            central.stopScan()
            scanIsOn = false
            try? await Task.sleep(nanoseconds: UInt64(gap * 1_000_000_000))
        }
    }

    private func updatePresence() {
        let isRecent = lastTargetSeen.map { Date().timeIntervalSince($0) < presenceTimeout } ?? false
        if isTargetInRange != isRecent {
            isTargetInRange = isRecent
            status = isRecent ? "Your amaran 200x S is nearby." : "Your amaran 200x S is out of range."
        }
    }

    func scan() {
        guard central.state == .poweredOn else {
            status = "Bluetooth is not ready: \(central.state.description)."
            return
        }
        lights = []
        peripherals = [:]
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        isScanning = true
        status = "Scanning nearby Bluetooth devices…"
    }

    func stopScanning() {
        central.stopScan()
        isScanning = false
        status = lights.isEmpty ? "No Bluetooth devices found yet." : "Scan complete — select the 200x S to connect."
    }

    func connect(_ light: DiscoveredLight) {
        guard let peripheral = peripherals[light.id] else { return }
        update(light.id) { $0.state = .connecting }
        status = "Connecting to \(light.name)…"
        central.connect(peripheral)
    }

    func disconnect(_ light: DiscoveredLight) {
        guard let peripheral = peripherals[light.id] else { return }
        central.cancelPeripheralConnection(peripheral)
    }

    func refreshMesh() async {
        meshLights = mesh.lights.map { MeshLight(key: $0.key, name: $0.name) }
        let connected = await attemptMeshConnect()
        meshStatus = connected
            ? "Connected to \(meshLights.count) light(s) over Bluetooth."
            : mesh.statusText
    }

    func meshPower(_ on: Bool) {
        cancelSunriseForManualChange()
        isPowerOn = on
        sendMesh { await self.mesh.setOnOff(on) }
    }

    func sendRemotePower(_ on: Bool) async -> Bool {
        guard mesh.isConnected else { return false }
        cancelSunriseForManualChange()
        let sent = await mesh.setOnOff(on)
        guard sent else { return false }
        isPowerOn = on
        meshStatus = "Bluetooth submitted the power command; fixture feedback is checked separately."
        await mesh.statusRequest()
        return true
    }

    func applyBrightness(retries: Int = 3) {
        cancelSunriseForManualChange()
        if brightness > 0 { isPowerOn = true }
        if incandescentMode {
            setIncandescentCCT(retries: retries)
        } else {
            let b = brightness
            sendMesh { await self.mesh.setBrightness(b, retries: retries) }
        }
    }

    func setCCT(retries: Int = 3) {
        cancelSunriseForManualChange()
        isPowerOn = brightness > 0
        let b = brightness, k = kelvin
        sendMesh { await self.mesh.setCCT(brightnessPercent: b, kelvin: k, retries: retries) }
    }

    func setCCT(brightness: Double, kelvin: Double) {
        self.brightness = brightness
        self.kelvin = kelvin
        isPowerOn = brightness > 0
        sendMesh { await self.mesh.setCCT(brightnessPercent: brightness, kelvin: kelvin) }
    }

    /// Used by the remote HTTP endpoint so it can wait for CoreBluetooth to
    /// submit every retry before returning success to the browser.
    var fixtureReportedState: String? { mesh.fixtureStatusText }

    func sendRemoteCCT(brightness: Double, kelvin: Double) async -> Bool {
        guard mesh.isConnected else { return false }
        cancelSunriseForManualChange()
        let sent = await mesh.setCCT(brightnessPercent: brightness, kelvin: kelvin)
        guard sent else { return false }
        self.brightness = brightness
        self.kelvin = kelvin
        isPowerOn = brightness > 0
        meshStatus = "Bluetooth submitted the command; fixture feedback is checked separately."
        await mesh.statusRequest()
        return true
    }

    /// Continuous-drag variants of applyBrightness()/setCCT(), throttled via
    /// liveUpdate so the slider and 2D picker can update the fixture live
    /// instead of only on release. Critically, the throttling covers the
    /// *property assignment* too, not just the BLE send: writing
    /// `brightness`/`kelvin` directly fires `objectWillChange` (re-rendering
    /// every view that reads this object) and a synchronous UserDefaults
    /// write on every call, so doing that once per raw drag/mouse-move
    /// event — easily hundreds of times a second, especially from the 2D
    /// picker's plain DragGesture — is what actually caused the lag, not
    /// the BLE traffic. Only the throttled tick touches the published
    /// properties; callers wanting instant visual feedback while dragging
    /// (e.g. the 2D picker's crosshair) should track that separately in
    /// local view state and only call these at the throttled cadence.
    func liveApplyBrightness(_ value: Double) {
        cancelSunriseForManualChange()
        liveUpdate { [weak self] in
            guard let self else { return }
            self.brightness = value
            // retries: 1 — the next throttled tick is ~60ms away regardless,
            // so a dropped intermediate frame just gets superseded. Resending
            // 3x per tick (the default for a deliberate one-off command) was
            // what backed up the BLE write queue and made dragging feel like
            // it was catching up instead of tracking live.
            self.applyBrightness(retries: 1)
        }
    }

    func liveSetCCT(brightness: Double, kelvin: Double) {
        cancelSunriseForManualChange()
        liveUpdate { [weak self] in
            guard let self else { return }
            self.brightness = brightness
            self.kelvin = kelvin
            self.isPowerOn = brightness > 0
            self.sendMesh { await self.mesh.setCCT(brightnessPercent: brightness, kelvin: kelvin, retries: 1) }
        }
    }

    /// Keeps at least this much daylight between the two sliders. Their
    /// SwiftUI ranges each use the *other* one's live value as a bound
    /// (peak's range starts at the current minimum, minimum's range ends
    /// at the current peak), so if they were ever allowed to cross —
    /// briefly possible once these updates became async/throttled — the
    /// next render hands `Slider` a range with lowerBound > upperBound,
    /// which is a fatal precondition, not just a visual glitch. Enforcing
    /// the gap here, at the point of assignment, is what actually
    /// guarantees they can't cross; the matching clamps in ContentView's
    /// range expressions are just defensive backup.
    private let incandescentKelvinGap: Double = 100

    func liveApplyIncandescentMode(peakKelvin: Double? = nil, minimumKelvin: Double? = nil) {
        liveUpdate { [weak self] in
            guard let self else { return }
            if let peakKelvin {
                self.incandescentPeakKelvin = max(peakKelvin, self.incandescentMinimumKelvin + self.incandescentKelvinGap)
            }
            if let minimumKelvin {
                self.incandescentMinimumKelvin = min(minimumKelvin, self.incandescentPeakKelvin - self.incandescentKelvinGap)
            }
            self.applyIncandescentMode(retries: 1)
        }
    }

    func nudgeBrightness(by amount: Double) {
        cancelSunriseForManualChange()
        brightness = min(100, max(0, brightness + amount))
        // Key-repeat events arrive faster than a three-packet mesh command
        // can finish. Keep the displayed value immediate, but coalesce the
        // radio work and send the most recent value once per live-update tick.
        liveUpdate { [weak self] in
            self?.applyBrightness(retries: 1)
        }
    }

    func nudgeTemperature(by amount: Double) {
        cancelSunriseForManualChange()
        kelvin = min(Self.maxKelvin, max(Self.minKelvin, kelvin + amount))
        liveUpdate { [weak self] in
            self?.setCCT(retries: 1)
        }
    }

    func applyIncandescentMode(retries: Int = 3) {
        cancelSunriseForManualChange()
        guard isPowerOn else { return }
        setIncandescentCCT(retries: retries)
    }

    // Capped so the top of the brightness range holds at a warm-neutral
    // 4050K instead of climbing all the way to the peak — the curve still
    // ramps normally underneath, it just stops rising once it reaches this
    // ceiling instead of continuing past it.
    private let incandescentCeilingKelvin: Double = 4050

    var incandescentKelvin: Double {
        let level = max(0, min(1, brightness / 100))
        let warmFloor = min(incandescentMinimumKelvin, incandescentPeakKelvin)
        // A steeper curve than a linear fade makes the warmth feel like a dimmed filament.
        let raw = warmFloor + (incandescentPeakKelvin - warmFloor) * pow(level, 1.8)
        return min(raw, incandescentCeilingKelvin)
    }

    private func setIncandescentCCT(retries: Int = 3) {
        let targetKelvin = Int(incandescentKelvin.rounded())
        kelvin = Double(targetKelvin)
        let b = brightness
        sendMesh { await self.mesh.setCCT(brightnessPercent: b, kelvin: Double(targetKelvin), retries: retries) }
    }

    /// Runs a mesh command, connecting first if needed, and reports the result.
    private func sendMesh(_ command: @escaping () async -> Void) {
        Task {
            if !mesh.isConnected {
                guard await attemptMeshConnect() else { return }
            }
            await command()
            meshStatus = "Command sent to \(meshLights.isEmpty ? "the configured light" : "\(meshLights.count) configured light(s)")."
        }
    }

    private func update(_ id: UUID, _ change: (inout DiscoveredLight) -> Void) {
        guard let index = lights.firstIndex(where: { $0.id == id }) else { return }
        change(&lights[index])
    }
}

struct MeshLight: Identifiable {
    let key: String
    let name: String
    var id: String { key }
}

extension BluetoothController: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn {
                startPresenceMonitoring()
            } else {
                isScanning = false
                isTargetInRange = false
                presenceTimer?.invalidate()
                presenceScanTask?.cancel()
                status = "Bluetooth is not ready: \(central.state.description)."
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = peripheral.name ?? advertisedName ?? "Unnamed Bluetooth device"
        Task { @MainActor in
            guard name.caseInsensitiveCompare(targetAdvertisementName) == .orderedSame else { return }
            lastTargetSeen = Date()
            updatePresence()
            peripherals[peripheral.identifier] = peripheral
            if let index = lights.firstIndex(where: { $0.id == peripheral.identifier }) {
                lights[index].rssi = RSSI.intValue
                lights[index].name = name
            } else {
                lights.append(DiscoveredLight(id: peripheral.identifier, name: name, rssi: RSSI.intValue))
                lights.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        peripheral.discoverServices(nil)
        Task { @MainActor in
            update(peripheral.identifier) { $0.state = .connected }
            status = "Connected to \(peripheral.name ?? "the light"). Reading its Bluetooth services…"
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            update(peripheral.identifier) { $0.state = .disconnected }
            status = "Couldn’t connect to \(peripheral.name ?? "that device"): \(error?.localizedDescription ?? "unknown error")."
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            update(peripheral.identifier) { $0.state = .disconnected; $0.services = [] }
            status = error == nil ? "Disconnected from \(peripheral.name ?? "the light")." : "The light disconnected: \(error!.localizedDescription)"
        }
    }
}

extension BluetoothController: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let serviceIDs = peripheral.services?.map { $0.uuid.uuidString } ?? []
        Task { @MainActor in
            update(peripheral.identifier) { $0.services = serviceIDs }
            status = error == nil ? "Connected. \(serviceIDs.count) Bluetooth service(s) discovered." : "Connected, but service discovery failed: \(error!.localizedDescription)"
        }
    }
}

private extension CBManagerState {
    var description: String {
        switch self {
        case .unknown: return "Starting"
        case .resetting: return "Resetting"
        case .unsupported: return "Unsupported on this Mac"
        case .unauthorized: return "Permission denied"
        case .poweredOff: return "Turned off"
        case .poweredOn: return "Ready"
        @unknown default: return "Unknown"
        }
    }
}
