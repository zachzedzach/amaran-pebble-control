import AppKit
import SwiftUI

/// Top-level layout: a fixed header (icon, name, power) above three
/// self-contained tabs. Each tab is scoped to one job — Light, Sunrise,
/// Settings — so nothing on screen needs a caption to explain itself; any
/// "how does this work" detail lives in a `.help()` tooltip instead of
/// permanent on-screen text.
struct ContentView: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    @AppStorage("selectedTab") private var tab: PanelTab = .light

    var body: some View {
        VStack(spacing: 0) {
            Header()
            Picker("", selection: $tab) {
                ForEach(PanelTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.symbol).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 18)
            .padding(.top, 12)

            ScrollView {
                Group {
                    switch tab {
                    case .light: LightTab()
                    case .sunrise: SunriseTab()
                    case .settings: SettingsTab()
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // A ScrollView reports no intrinsic height of its own, so the
            // MenuBarExtra .window popover (which sizes itself to its
            // content's ideal size) would collapse to zero here without an
            // explicit height — this is that height, with the per-day
            // sunrise/sunset schedule as the tallest case it needs to fit.
            .frame(height: 420)
        }
        .onAppear { Task { await bluetooth.refreshMesh() } }
    }
}

private enum PanelTab: String, CaseIterable, Identifiable {
    case light = "Light"
    case sunrise = "Sunrise"
    case settings = "Settings"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .light: return "lightbulb.fill"
        case .sunrise: return "sunrise.fill"
        case .settings: return "slider.horizontal.3"
        }
    }
}

// MARK: - Header

private struct Header: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        HStack(spacing: 10) {
            statusDot
            Text("amaran 200x S")
                .font(.headline)
            Spacer()
            if bluetooth.meshLights.isEmpty {
                Button {
                    Task { await bluetooth.refreshMesh() }
                } label: {
                    Label("Connect", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
            } else {
                Toggle("", isOn: Binding(
                    get: { bluetooth.isPowerOn },
                    set: { bluetooth.meshPower($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 4)
    }

    /// Replaces a status sentence with a single glanceable dot: green
    /// connected, gray searching. Hover for the one-line detail instead of
    /// always showing it.
    private var statusDot: some View {
        Circle()
            .fill(bluetooth.isMeshConnected ? Color.green : Color.gray)
            .frame(width: 8, height: 8)
            .help(bluetooth.meshStatus)
    }
}

// MARK: - Light tab

private struct LightTab: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            BrightnessRow()
            Picker("", selection: Binding(
                get: { bluetooth.lightMode },
                set: { bluetooth.lightMode = $0 }
            )) {
                ForEach(BluetoothController.LightMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch bluetooth.lightMode {
            case .incandescent: IncandescentModeControls()
            case .manual: ManualModeControls()
            }

            Divider()
            PresetRow()
        }
    }
}

private struct PresetRow: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    @State private var newPresetName = ""
    @State private var isSaving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Presets", systemImage: "star")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    isSaving = true
                } label: {
                    Image(systemName: "plus.circle")
                }
                .buttonStyle(.plain)
                .help("Save the current look as a preset")
            }

            if isSaving {
                HStack {
                    TextField("Preset name", text: $newPresetName)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(save)
                    Button("Save", action: save)
                        .disabled(newPresetName.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button("Cancel") { isSaving = false; newPresetName = "" }
                }
                .font(.caption)
            }

            if !bluetooth.presets.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(bluetooth.presets) { preset in
                            PresetChip(preset: preset)
                        }
                    }
                }
            }
        }
    }

    private func save() {
        bluetooth.savePreset(named: newPresetName)
        newPresetName = ""
        isSaving = false
    }
}

private struct PresetChip: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    let preset: BluetoothController.LightPreset

    var body: some View {
        Button {
            bluetooth.applyPreset(preset)
        } label: {
            Text(preset.name)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.secondary.opacity(0.15)))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Delete", role: .destructive) { bluetooth.deletePreset(preset) }
        }
    }
}

private struct BrightnessRow: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Brightness", systemImage: "sun.max")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("\(Int(bluetooth.brightness))%")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                StepButton(systemImage: "minus", label: "Decrease brightness 1%") {
                    bluetooth.nudgeBrightness(by: -1)
                }
                Slider(value: Binding(
                    get: { bluetooth.brightness },
                    set: { bluetooth.liveApplyBrightness($0) }
                ), in: 0...100, step: 1, onEditingChanged: { if !$0 { bluetooth.applyBrightness() } })
                StepButton(systemImage: "plus", label: "Increase brightness 1%") {
                    bluetooth.nudgeBrightness(by: 1)
                }
            }
        }
    }
}

private struct IncandescentModeControls: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            LabeledSlider(
                title: "At full",
                value: Binding(
                    get: { bluetooth.incandescentPeakKelvin },
                    set: { bluetooth.liveApplyIncandescentMode(peakKelvin: $0) }
                ),
                range: min(bluetooth.incandescentMinimumKelvin, BluetoothController.maxKelvin - 100)...BluetoothController.maxKelvin,
                step: 100,
                format: { "\(Int($0))K" },
                onEditingChanged: { if !$0 { bluetooth.applyIncandescentMode() } }
            )
            LabeledSlider(
                title: "At minimum",
                value: Binding(
                    get: { bluetooth.incandescentMinimumKelvin },
                    set: { bluetooth.liveApplyIncandescentMode(minimumKelvin: $0) }
                ),
                range: BluetoothController.minKelvin...max(bluetooth.incandescentPeakKelvin, BluetoothController.minKelvin + 100),
                step: 100,
                format: { "\(Int($0))K" },
                onEditingChanged: { if !$0 { bluetooth.applyIncandescentMode() } }
            )
            KelvinReadout(kelvin: bluetooth.kelvin, brightness: bluetooth.brightness)
        }
        .onAppear { bluetooth.applyIncandescentMode() }
    }
}

private struct ManualModeControls: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    @AppStorage("manualPickerOpen") private var showPicker = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Color temperature", systemImage: "thermometer.medium")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("\(Int(bluetooth.kelvin))K")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                StepButton(systemImage: "minus", label: "Warm 100K") {
                    bluetooth.nudgeTemperature(by: -100)
                }
                Slider(value: Binding(
                    get: { bluetooth.kelvin },
                    set: { bluetooth.liveSetCCT(brightness: bluetooth.brightness, kelvin: $0) }
                ), in: BluetoothController.minKelvin...BluetoothController.maxKelvin, step: 100, onEditingChanged: { if !$0 { bluetooth.setCCT() } })
                StepButton(systemImage: "plus", label: "Cool 100K") {
                    bluetooth.nudgeTemperature(by: 100)
                }
            }
            DisclosureGroup("Brightness/color picker", isExpanded: $showPicker) {
                LightingPicker()
                    .padding(.top, 6)
            }
            .font(.caption)
        }
    }
}

private struct KelvinReadout: View {
    let kelvin: Double
    let brightness: Double

    var body: some View {
        HStack {
            Image(systemName: "thermometer.medium")
            Text("\(Int(kelvin))K")
            Spacer()
            Text("\(Int(brightness))%")
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

// MARK: - Sunrise tab

private struct SunriseTab: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            RampSection(
                title: "Daily sunrise", symbol: "sunrise",
                enabled: \.sunriseEnabled,
                scheduleMode: \.sunriseScheduleMode,
                status: \.sunriseStatus,
                maxBrightness: \.sunriseMaxBrightness,
                peakKelvin: \.sunrisePeakKelvin,
                timeTable: \.sunriseTimeTable,
                isScheduled: { $0.isSunriseScheduled(on: $1) }, toggleWeekday: { $0.toggleSunriseWeekday($1) },
                peakLabel: "Brightness/color temperature reached at the end",
                cue: nil
            )
            Divider()
            RampSection(
                title: "Daily sunset", symbol: "sunset",
                enabled: \.sunsetEnabled,
                scheduleMode: \.sunsetScheduleMode,
                status: \.sunsetStatus,
                maxBrightness: nil,
                peakKelvin: \.sunsetPeakKelvin,
                timeTable: \.sunsetTimeTable,
                isScheduled: { $0.isSunsetScheduled(on: $1) }, toggleWeekday: { $0.toggleSunsetWeekday($1) },
                peakLabel: "Color temperature at sunset start",
                cue: \.sunsetCue
            )
        }
    }
}

/// One ramp (sunrise or sunset) is identical in shape, just pointed at a
/// different set of properties on `BluetoothController` via key paths —
/// avoids duplicating this layout twice.
private struct RampSection: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    let title: String
    let symbol: String
    let enabled: ReferenceWritableKeyPath<BluetoothController, Bool>
    let scheduleMode: ReferenceWritableKeyPath<BluetoothController, BluetoothController.SunriseScheduleMode>
    let status: KeyPath<BluetoothController, String>
    let maxBrightness: ReferenceWritableKeyPath<BluetoothController, Double>?
    let peakKelvin: ReferenceWritableKeyPath<BluetoothController, Double>
    let timeTable: ReferenceWritableKeyPath<BluetoothController, RampTimeTable>
    let isScheduled: (BluetoothController, Int) -> Bool
    let toggleWeekday: (BluetoothController, Int) -> Void
    let peakLabel: String
    let cue: ReferenceWritableKeyPath<BluetoothController, BluetoothController.SunsetCue>?

    var body: some View {
        let tableBinding = Binding(
            get: { bluetooth[keyPath: timeTable] },
            set: { bluetooth[keyPath: timeTable] = $0 }
        )

        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: Binding(
                get: { bluetooth[keyPath: enabled] },
                set: { bluetooth[keyPath: enabled] = $0 }
            )) {
                Label(title, systemImage: symbol)
                    .font(.subheadline.weight(.medium))
            }

            if bluetooth[keyPath: enabled] {
                Picker("", selection: Binding(
                    get: { bluetooth[keyPath: scheduleMode] },
                    set: { bluetooth[keyPath: scheduleMode] = $0 }
                )) {
                    ForEach(BluetoothController.SunriseScheduleMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("Automatic repeats every week on the days you pick below. Once runs a single time — today if the window hasn't started yet, otherwise tomorrow — then turns itself off.")

                if bluetooth[keyPath: scheduleMode] == .automatic {
                    HStack(spacing: 4) {
                        ForEach(1...7, id: \.self) { weekday in
                            WeekdayButton(weekday: weekday, isScheduled: isScheduled, toggleWeekday: toggleWeekday)
                        }
                    }

                    Picker("", selection: tableBinding.granularity) {
                        ForEach(TimeGranularity.allCases) { g in
                            Text(g.rawValue).tag(g)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                // Once is always a single one-off day, so it always edits
                // the "every day" window regardless of whatever granularity
                // Automatic mode has stored.
                TimeEditor(table: tableBinding, displayGranularity: bluetooth[keyPath: scheduleMode] == .automatic ? tableBinding.wrappedValue.granularity : .everyDay)

                if let cue {
                    Picker("Departure signal", selection: Binding(
                        get: { bluetooth[keyPath: cue] },
                        set: { bluetooth[keyPath: cue] = $0 }
                    )) {
                        ForEach(BluetoothController.SunsetCue.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .help("A brief light cue when sunset begins, then the light fades from its current level.")
                }

                if let maxBrightness {
                    LabeledSlider(
                        title: "Max brightness",
                        value: Binding(
                            get: { bluetooth[keyPath: maxBrightness] },
                            set: { bluetooth[keyPath: maxBrightness] = $0 }
                        ),
                        range: 1...100, step: 1,
                        format: { "\(Int($0))%" },
                        onEditingChanged: { _ in }
                    )
                }
                LabeledSlider(
                    title: "Max color temp",
                    value: Binding(
                        get: { bluetooth[keyPath: peakKelvin] },
                        set: { bluetooth[keyPath: peakKelvin] = $0 }
                    ),
                    range: BluetoothController.minKelvin...BluetoothController.maxKelvin, step: 100,
                    format: { "\(Int($0))K" },
                    onEditingChanged: { _ in }
                )
                .help(peakLabel)

                HStack {
                    Image(systemName: "circle.fill")
                        .font(.system(size: 6))
                        .foregroundStyle(.secondary)
                    Text(bluetooth[keyPath: status])
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }
}

/// Renders one, two, or seven From/To rows depending on granularity, each
/// bound directly to its own field on `RampTimeTable` (`everyDay`,
/// `weekday`/`weekend`, or one `perDay[weekday]` slot) — never routed
/// through `.window(for:)`, so there's no way for edits meant for one
/// granularity to land in another's shared field.
private struct TimeEditor: View {
    @Binding var table: RampTimeTable
    let displayGranularity: TimeGranularity

    var body: some View {
        switch displayGranularity {
        case .everyDay:
            DayTimeRow(label: nil, window: $table.everyDay)
        case .weekdayWeekend:
            DayTimeRow(label: "Weekdays", window: $table.weekday)
            DayTimeRow(label: "Weekend", window: $table.weekend)
        case .perDay:
            ForEach(1...7, id: \.self) { weekday in
                DayTimeRow(label: Calendar.current.shortWeekdaySymbols[weekday - 1], window: perDayBinding(weekday))
            }
        }
    }

    private func perDayBinding(_ weekday: Int) -> Binding<DayWindow> {
        Binding(
            get: { table.perDay[weekday] ?? table.everyDay },
            set: { table.perDay[weekday] = $0 }
        )
    }
}

private struct DayTimeRow: View {
    let label: String?
    @Binding var window: DayWindow

    var body: some View {
        HStack(spacing: 6) {
            if let label {
                Text(label)
                    .font(.callout)
                    .frame(width: 44, alignment: .leading)
            }
            DatePicker("", selection: Binding(
                get: { BluetoothController.time(forMinutes: window.startMinutes) },
                set: { window.startMinutes = BluetoothController.minutesSinceMidnight($0) }
            ), displayedComponents: .hourAndMinute)
            .labelsHidden()
            Text("–")
                .foregroundStyle(.secondary)
            DatePicker("", selection: Binding(
                get: { BluetoothController.time(forMinutes: window.endMinutes) },
                set: { window.endMinutes = BluetoothController.minutesSinceMidnight($0) }
            ), displayedComponents: .hourAndMinute)
            .labelsHidden()
        }
        .font(.callout)
    }
}

private struct WeekdayButton: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    let weekday: Int
    let isScheduled: (BluetoothController, Int) -> Bool
    let toggleWeekday: (BluetoothController, Int) -> Void

    var body: some View {
        Button(shortName) {
            toggleWeekday(bluetooth, weekday)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .tint(isScheduled(bluetooth, weekday) ? .accentColor : .gray)
        .accessibilityLabel(longName)
    }

    private var shortName: String {
        String(Calendar.current.shortWeekdaySymbols[weekday - 1].prefix(1))
    }

    private var longName: String {
        Calendar.current.weekdaySymbols[weekday - 1]
    }
}

// MARK: - Settings tab

private struct SettingsTab: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            settingsSection("Connection") {
                ConnectionHealthView()
                Button {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                } label: {
                    Label("Manage networks & troubleshoot…", systemImage: "gearshape")
                }
                .controlSize(.small)
            }

            settingsSection("Keyboard shortcuts") {
                Toggle(isOn: $bluetooth.temperatureHotkeysEnabled) {
                    Label("Control–Shift–F1/F2 for color temperature", systemImage: "keyboard")
                }
                .help("Control+F1/F2 always control brightness. Turning this on lets Control-Shift-F1/F2 warm/cool the light instead, without changing brightness.")
                ShortcutReferenceRow(keys: "⌃ F1 / F2", action: "Brightness down / up")
                if bluetooth.temperatureHotkeysEnabled {
                    ShortcutReferenceRow(keys: "⌃⇧ F1 / F2", action: "Warm / cool color temperature")
                }
            }

            Spacer()
        }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            content()
        }
    }
}

private struct ShortcutReferenceRow: View {
    let keys: String
    let action: String

    var body: some View {
        HStack {
            Text(keys)
                .font(.caption.monospaced())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.15)))
            Text(action)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

private struct ConnectionHealthView: View {
    @EnvironmentObject private var bluetooth: BluetoothController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle()
                    .fill(bluetooth.isMeshConnected ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(bluetooth.isMeshConnected ? "Connected" : "Not connected")
                Spacer()
                if let quality = bluetooth.signalQuality {
                    Text(quality)
                        .foregroundStyle(.secondary)
                }
            }
            if let connectedAt = bluetooth.meshConnectedAt {
                Text("Since \(connectedAt.formatted(date: .omitted, time: .shortened))")
                    .foregroundStyle(.secondary)
            } else {
                Text(bluetooth.meshStatus)
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}

// MARK: - Shared controls

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let format: (Double) -> String
    let onEditingChanged: (Bool) -> Void

    var body: some View {
        HStack {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
            Slider(value: $value, in: range, step: step, onEditingChanged: onEditingChanged)
            Text(format(value))
                .font(.caption.monospacedDigit())
                .frame(width: 44, alignment: .trailing)
        }
    }
}

/// A round +/- control: fires once on a quick click, like a normal Button,
/// but switches into continuous repeat-fire (like a hardware button, or a
/// pressed-and-held arrow key) when held down past a short delay.
private struct StepButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    @State private var repeatTask: Task<Void, Never>?
    @State private var didRepeat = false
    @State private var isPressed = false

    private let initialDelay: UInt64 = 350_000_000
    private let repeatInterval: UInt64 = 80_000_000

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 11, weight: .semibold))
            .frame(width: 22, height: 22)
            .background(Circle().fill(isPressed ? Color.secondary.opacity(0.3) : Color.secondary.opacity(0.15)))
            .contentShape(Circle())
            .help(label)
            .accessibilityLabel(label)
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !isPressed else { return }
                        isPressed = true
                        didRepeat = false
                        repeatTask = Task {
                            try? await Task.sleep(nanoseconds: initialDelay)
                            guard !Task.isCancelled else { return }
                            while !Task.isCancelled {
                                didRepeat = true
                                action()
                                try? await Task.sleep(nanoseconds: repeatInterval)
                            }
                        }
                    }
                    .onEnded { _ in
                        repeatTask?.cancel()
                        repeatTask = nil
                        isPressed = false
                        if !didRepeat { action() }
                    }
            )
    }
}

private struct LightingPicker: View {
    @EnvironmentObject private var bluetooth: BluetoothController
    // Tracks the finger/cursor every event for an instantly responsive
    // crosshair — pure local view state, so it costs nothing. The
    // BluetoothController model (and the BLE send) only gets touched at
    // the throttled cadence via liveSetCCT, which is what actually needs
    // rate-limiting: writing bluetooth.brightness/kelvin directly on every
    // drag event was the real source of the lag, since each write fires a
    // full re-render plus a synchronous UserDefaults save.
    @State private var dragPosition: CGPoint?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let selector = dragPosition ?? selectorPosition(in: geometry.size)
                ZStack {
                    LinearGradient(
                        colors: [.orange, Color(red: 1, green: 0.96, blue: 0.82), .white, Color(red: 0.45, green: 0.78, blue: 1)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.secondary.opacity(0.5), lineWidth: 1)
                    Crosshair()
                        .position(selector)
                }
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let point = clamp(value.location, in: geometry.size)
                            dragPosition = point
                            let (b, k) = values(at: point, in: geometry.size)
                            bluetooth.liveSetCCT(brightness: b, kelvin: k)
                        }
                        .onEnded { value in
                            let point = clamp(value.location, in: geometry.size)
                            let (b, k) = values(at: point, in: geometry.size)
                            bluetooth.setCCT(brightness: b, kelvin: k)
                            dragPosition = nil
                        }
                )
                .accessibilityLabel("Brightness and color temperature picker")
                .accessibilityValue("\(Int(bluetooth.brightness)) percent, \(Int(bluetooth.kelvin)) Kelvin")
            }
            .frame(height: 200)
            HStack {
                Text("\(Int(BluetoothController.minKelvin))K")
                Spacer()
                Text("\(Int(BluetoothController.maxKelvin))K")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func selectorPosition(in size: CGSize) -> CGPoint {
        let x = ((bluetooth.kelvin - BluetoothController.minKelvin) / (BluetoothController.maxKelvin - BluetoothController.minKelvin)) * size.width
        let y = (1 - bluetooth.brightness / 100) * size.height
        return CGPoint(x: min(size.width, max(0, x)), y: min(size.height, max(0, y)))
    }

    private func clamp(_ location: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: min(size.width, max(0, location.x)), y: min(size.height, max(0, location.y)))
    }

    private func values(at point: CGPoint, in size: CGSize) -> (brightness: Double, kelvin: Double) {
        guard size.width > 0, size.height > 0 else { return (bluetooth.brightness, bluetooth.kelvin) }
        let x = point.x / size.width
        let y = point.y / size.height
        let kelvin = (BluetoothController.minKelvin + x * (BluetoothController.maxKelvin - BluetoothController.minKelvin)).rounded() / 100 * 100
        let brightness = (100 * (1 - y)).rounded()
        return (brightness, kelvin)
    }
}

private struct Crosshair: View {
    var body: some View {
        ZStack {
            Circle().fill(.white).frame(width: 10, height: 10)
            Circle().stroke(.black.opacity(0.55), lineWidth: 2).frame(width: 24, height: 24)
            Rectangle().fill(.white).frame(width: 28, height: 2)
            Rectangle().fill(.white).frame(width: 2, height: 28)
        }
        .shadow(color: .black.opacity(0.45), radius: 2)
    }
}
