import CoreBluetooth
import Foundation

struct MeshLightConfig: Codable {
    let key: String
    let name: String
    let mac: String
    let address: Int
}

struct MeshConfigFile: Codable {
    let netKey: String
    let appKey: String
    let relayHub: String
    let lights: [MeshLightConfig]
}

/// Native replacement for the Node `amaran-BLE-control` daemon. Ported
/// byte-for-byte from `tmp/amaran-ble-control/src/mesh-controller.ts`.
/// Running natively means AmaranDock.app's own Bluetooth permission grant
/// applies directly — no separate process, no Terminal.app dependency.
/// See docs/apps/amaran_dock.md for why that mattered.
@MainActor
final class MeshController: NSObject, ObservableObject {
    @Published private(set) var isConnected = false
    @Published private(set) var statusText = "Mesh service not configured."
    @Published private(set) var lights: [MeshLightConfig] = []
    @Published private(set) var lastRSSI: Int?
    @Published private(set) var connectedAt: Date?
    @Published private(set) var fixtureStatusText: String?

    // Keep the configured SIG Mesh provisioner source address. The persistent
    // sequence reservation begins above every value used by the old random
    // range, so changing to an unprovisioned source address is unnecessary.
    private let localAddress: UInt16 = 0x0001
    private let provisionerAddress: UInt16 = 0x0001
    private let defaultTTL: UInt8 = 10
    private let groupAll: UInt16 = 0xc000

    private let proxyService = CBUUID(string: "1828")
    private let dataInUUID = CBUUID(string: "2add")
    private let dataOutUUID = CBUUID(string: "2ade")

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    // Avoid reconnecting to a nearby proxy that advertises a different mesh.
    // Keep scanning so another nearby relay can be tried.
    private var rejectedRelayIDs = Set<UUID>()
    private var dataIn: CBCharacteristic?

    private var netKey: [UInt8] = []
    private var appKey: [UInt8] = []
    private var nid: UInt8 = 0
    private var encKey: [UInt8] = []
    private var privKey: [UInt8] = []
    private var aid: UInt8 = 0

    private var ivIndex: UInt32 = 0
    private var beaconReceived = false

    // Bluetooth Mesh replay protection requires sequence numbers to increase
    // across app launches for this source address. Reserve a durable block
    // before using it so a crash cannot cause a later launch to reuse values.
    private let sequenceDefaultsKey = "AmaranDockMeshSequenceReservedThrough"
    private let sequenceFloor: UInt32 = 16_000_000
    private let sequenceBlockSize: UInt32 = 512
    private let sequenceMaximum: UInt32 = 0x00ff_ffff
    private var seq: UInt32 = 0
    private var sequenceReservationEnd: UInt32 = 0

    private var connectContinuation: CheckedContinuation<Bool, Never>?
    private var beaconContinuation: CheckedContinuation<Void, Never>?
    private var filterStatusContinuation: CheckedContinuation<Void, Never>?
    private var scanDeadlineTask: Task<Void, Never>?

    private var configPath: String {
        let current = NSHomeDirectory() + "/Library/Application Support/AmaranDock/lights.json"
        return current
    }
    private let logPath = NSHomeDirectory() + "/Library/Logs/amarandock-mesh.log"

    private var reconnectTask: Task<Void, Never>?
    private var livenessTask: Task<Void, Never>?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        loadConfig()
        startLivenessMonitor()
    }

    /// Retries a dropped connection with backoff, instead of leaving the app
    /// silently disconnected until the user notices and relaunches it.
    private func scheduleReconnect(after seconds: Double = 3) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.isConnected else { return }
            self.log("Attempting automatic reconnect...")
            _ = await self.connect()
        }
    }

    /// Belt-and-suspenders: if CoreBluetooth ever fails to deliver a
    /// disconnect callback at all (observed after long idle periods), this
    /// notices we've been "connected" with no working peripheral and forces
    /// a fresh scan rather than staying silently stuck.
    private func startLivenessMonitor() {
        livenessTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                guard let self else { return }
                if self.isConnected, let peripheral = self.peripheral, peripheral.state != .connected {
                    self.log("Liveness check found a stale connection state; forcing reconnect.")
                    self.isConnected = false
                    self.dataIn = nil
                    self.peripheral = nil
                    self.beaconReceived = false
                    self.scheduleReconnect(after: 0)
                } else if !self.isConnected && self.peripheral == nil && !self.netKey.isEmpty {
                    _ = await self.connect()
                }
            }
        }
    }

    /// Keep a diagnostic trail for this headless menu-bar app.
    private func log(_ message: String) {
        let line = "\(Date()) \(message)\n"
        print(line, terminator: "")
        if let data = line.data(using: .utf8) {
            if FileManager.default.fileExists(atPath: logPath), let handle = FileHandle(forWritingAtPath: logPath) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            } else {
                try? data.write(to: URL(fileURLWithPath: logPath))
            }
        }
    }

    private func loadConfig() {
        guard let data = FileManager.default.contents(atPath: configPath),
              let config = try? JSONDecoder().decode(MeshConfigFile.self, from: data) else {
            statusText = "Mesh keys not found. Run scripts/amaran_dock_setup.sh once."
            return
        }
        netKey = bytes(fromHex: config.netKey)
        appKey = bytes(fromHex: config.appKey)
        lights = config.lights
        log("Loaded mesh configuration from \(configPath).")
        let derived = MeshCrypto.k2(netKey: netKey)
        nid = derived.nid
        encKey = derived.encKey
        privKey = derived.privKey
        aid = MeshCrypto.k4(appKey: appKey)
        statusText = "Mesh keys loaded — \(lights.count) light(s) configured."
    }

    private var connectTask: Task<Bool, Never>?

    /// Scans for the relay hub and connects. Returns once connected & the
    /// proxy filter is configured, or after ~15s if nothing was found.
    /// Concurrent callers (the reconnect loop, the liveness monitor, every
    /// slider/sunrise command that finds us disconnected) all share the one
    /// in-flight attempt. Without this, each started its own scan and
    /// overwrote the shared continuation/deadline state — leaking the
    /// earlier callers forever and leaving overlapping scans running.
    func connect() async -> Bool {
        guard !netKey.isEmpty else { return false }
        if isConnected { return true }
        if let connectTask { return await connectTask.value }

        let task = Task { await self.performConnect() }
        connectTask = task
        let result = await task.value
        connectTask = nil
        return result
    }

    private func performConnect() async -> Bool {
        if central.state != .poweredOn {
            log("Waiting for Bluetooth to power on (current state: \(central.state.rawValue))...")
            await waitForPoweredOn()
        }
        guard central.state == .poweredOn else {
            statusText = "Bluetooth is not powered on."
            log("Bluetooth never reached poweredOn (state: \(central.state.rawValue)).")
            return false
        }

        statusText = "Scanning for the amaran mesh relay…"
        log("Scanning for the amaran mesh relay...")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

        let connected = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            self.connectContinuation = continuation
            self.scanDeadlineTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self, self.connectContinuation != nil else { return }
                self.central.stopScan()
                self.statusText = self.rejectedRelayIDs.isEmpty
                    ? "No amaran lights found nearby."
                    : "No nearby proxy matches the configured light network."
                self.log(self.rejectedRelayIDs.isEmpty
                    ? "Scan timed out - no amaran lights found."
                    : "Scan timed out - only proxies on a different mesh were found.")
                self.finishConnect(false)
            }
        }
        return connected
    }

    private var poweredOnContinuation: CheckedContinuation<Void, Never>?

    private func waitForPoweredOn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.poweredOnContinuation = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if let c = self?.poweredOnContinuation {
                    self?.poweredOnContinuation = nil
                    c.resume()
                }
            }
        }
    }

    private func finishConnect(_ result: Bool) {
        scanDeadlineTask?.cancel()
        scanDeadlineTask = nil
        connectContinuation?.resume(returning: result)
        connectContinuation = nil
    }

    /// A CoreBluetooth connection can fail at any point between discovery and
    /// proxy setup. Every failure must release the awaiting `connect()` task
    /// and discard the candidate peripheral; otherwise `connectTask` remains
    /// permanently in flight and all future reconnects wait on it forever.
    private func resetFailedConnection(for failedPeripheral: CBPeripheral? = nil) {
        guard failedPeripheral == nil || failedPeripheral?.identifier == peripheral?.identifier else { return }
        central.stopScan()
        isConnected = false
        dataIn = nil
        peripheral = nil
        beaconReceived = false
        connectedAt = nil
        finishConnect(false)
    }

    private func nextSeq() -> UInt32? {
        if seq >= sequenceReservationEnd {
            let defaults = UserDefaults.standard
            let storedEnd = defaults.object(forKey: sequenceDefaultsKey) == nil
                ? sequenceFloor - 1
                : UInt32(clamping: defaults.integer(forKey: sequenceDefaultsKey))
            let start = max(sequenceFloor, storedEnd + 1)
            let end = start + sequenceBlockSize - 1
            guard end <= sequenceMaximum else {
                log("Bluetooth Mesh sequence space exhausted; refusing to reuse packet numbers.")
                statusText = "Mesh sequence space exhausted. Reprovisioning is required."
                return nil
            }
            defaults.set(Int(end), forKey: sequenceDefaultsKey)
            defaults.synchronize()
            seq = start - 1
            sequenceReservationEnd = end
            log("Reserved mesh sequence numbers \(start)-\(end).")
        }
        seq += 1
        return seq
    }

    // MARK: Public commands

    @discardableResult
    func setOnOff(_ on: Bool, dst: UInt16? = nil) async -> Bool {
        await send(dst: dst ?? 0xffff, params: Telink.onoff(on))
    }

    /// `retries` defaults to 3 for a deliberate, infrequent command, where
    /// it's worth resending a couple of times in case one packet gets
    /// dropped over the mesh. Callers streaming continuous updates (a
    /// slider or the 2D picker mid-drag) should pass 1: the next tick
    /// arrives in ~60ms anyway, so a dropped intermediate frame just gets
    /// superseded — retrying it 3x with 80ms gaps between only piles up
    /// overlapping in-flight writes and makes the drag feel like it's
    /// catching up rather than tracking live.
    func setBrightness(_ percent: Double, dst: UInt16? = nil, retries: Int = 3) async {
        _ = await send(dst: dst ?? 0xffff, params: Telink.brightness(percent * 10), retries: retries)
    }

    @discardableResult
    func setCCT(brightnessPercent: Double, kelvin: Double, gm: Int = 0, dst: UInt16? = nil, retries: Int = 3) async -> Bool {
        await send(dst: dst ?? 0xffff, params: Telink.cct(kelvin: kelvin, intensity0to1000: brightnessPercent * 10, gmOffset: gm), retries: retries)
    }

    func statusRequest(dst: UInt16? = nil) async {
        _ = await send(dst: dst ?? 0xffff, params: Telink.statusRequest(), retries: 1)
    }

    func setHSI(hueDeg: Double, saturationPercent: Double, brightnessPercent: Double, dst: UInt16? = nil) async {
        _ = await send(dst: dst ?? 0xffff, params: Telink.hsi(hueDeg: hueDeg, saturation0to100: saturationPercent, intensity0to1000: brightnessPercent * 10))
    }

    /// CoreBluetooth exposes readiness for writes without a response. Wait for
    /// that window instead of silently overrunning its transmit buffer.
    private func writeWithoutResponse(_ data: Data, peripheral: CBPeripheral, characteristic: CBCharacteristic) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !peripheral.canSendWriteWithoutResponse {
            guard peripheral.state == .connected, Date() < deadline else {
                log("Bluetooth write stayed unavailable for 5 seconds; command not submitted.")
                statusText = "Bluetooth write channel is not ready."
                return false
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard peripheral.state == .connected else {
            log("Bluetooth disconnected before the command could be submitted.")
            statusText = "Mesh relay disconnected before sending."
            return false
        }
        peripheral.writeValue(data, for: characteristic, type: .withoutResponse)
        return true
    }

    private func send(dst: UInt16, params: [UInt8], retries: Int = 3) async -> Bool {
        guard let dataIn, let peripheral, isConnected else {
            statusText = "Not connected to the mesh relay yet."
            log("Command not submitted: mesh relay is not connected.")
            return false
        }
        guard retries > 0 else { return false }
        for i in 0..<retries {
            guard let s = nextSeq() else { return false }
            let pdu = buildProxyPDU(seq: s, dst: dst, opcode: 0x26, params: params)
            guard await writeWithoutResponse(Data(pdu), peripheral: peripheral, characteristic: dataIn) else { return false }
            log("Submitted Telink command to 0x\(String(dst, radix: 16)); sequence \(s), attempt \(i + 1)/\(retries).")
            if i < retries - 1 {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        return true
    }

    // MARK: PDU construction (Bluetooth Mesh §3.4 / §3.8)

    private func opcodeBytes(_ op: UInt32) -> [UInt8] {
        let first = UInt8(op & 0xff)
        if first < 0x80 { return [first] }
        if first < 0xc0 { return [first, UInt8((op >> 8) & 0xff)] }
        return [first, UInt8((op >> 8) & 0xff), UInt8((op >> 16) & 0xff)]
    }

    private func appNonce(seq: UInt32, src: UInt16, dst: UInt16, ivIndex: UInt32) -> [UInt8] {
        [
            0x01, 0x00,
            UInt8((seq >> 16) & 0xff), UInt8((seq >> 8) & 0xff), UInt8(seq & 0xff),
            UInt8((src >> 8) & 0xff), UInt8(src & 0xff),
            UInt8((dst >> 8) & 0xff), UInt8(dst & 0xff),
            UInt8((ivIndex >> 24) & 0xff), UInt8((ivIndex >> 16) & 0xff),
            UInt8((ivIndex >> 8) & 0xff), UInt8(ivIndex & 0xff),
        ]
    }

    private func netNonce(ctl: UInt8, ttl: UInt8, seq: UInt32, src: UInt16, ivIndex: UInt32) -> [UInt8] {
        [
            0x00, (ctl << 7) | (ttl & 0x7f),
            UInt8((seq >> 16) & 0xff), UInt8((seq >> 8) & 0xff), UInt8(seq & 0xff),
            UInt8((src >> 8) & 0xff), UInt8(src & 0xff),
            0x00, 0x00,
            UInt8((ivIndex >> 24) & 0xff), UInt8((ivIndex >> 16) & 0xff),
            UInt8((ivIndex >> 8) & 0xff), UInt8(ivIndex & 0xff),
        ]
    }

    private func proxyNonce(seq: UInt32, src: UInt16, ivIndex: UInt32) -> [UInt8] {
        [
            0x03, 0x00,
            UInt8((seq >> 16) & 0xff), UInt8((seq >> 8) & 0xff), UInt8(seq & 0xff),
            UInt8((src >> 8) & 0xff), UInt8(src & 0xff),
            0x00, 0x00,
            UInt8((ivIndex >> 24) & 0xff), UInt8((ivIndex >> 16) & 0xff),
            UInt8((ivIndex >> 8) & 0xff), UInt8(ivIndex & 0xff),
        ]
    }

    private func computePECB(ivIndex: UInt32, privacyRandom7: [UInt8]) -> [UInt8] {
        var input = [UInt8](repeating: 0, count: 16)
        input[5] = UInt8((ivIndex >> 24) & 0xff)
        input[6] = UInt8((ivIndex >> 16) & 0xff)
        input[7] = UInt8((ivIndex >> 8) & 0xff)
        input[8] = UInt8(ivIndex & 0xff)
        for i in 0..<7 { input[9 + i] = privacyRandom7[i] }
        return MeshCrypto.aesEcbEncrypt(key: privKey, block: input)
    }

    private func buildProxyPDU(seq: UInt32, dst: UInt16, opcode: UInt32, params: [UInt8]) -> [UInt8] {
        let accessPDU = opcodeBytes(opcode) + params
        let upperEncrypted = MeshCrypto.aesCcmEncrypt(
            key: appKey, nonce: appNonce(seq: seq, src: localAddress, dst: dst, ivIndex: ivIndex),
            plaintext: accessPDU, micLen: 4
        )
        let lowerTransport: [UInt8] = [0x40 | (aid & 0x3f)] + upperEncrypted

        let netPayload: [UInt8] = [UInt8((dst >> 8) & 0xff), UInt8(dst & 0xff)] + lowerTransport
        let ctl: UInt8 = 0
        let encryptedPayload = MeshCrypto.aesCcmEncrypt(
            key: encKey, nonce: netNonce(ctl: ctl, ttl: defaultTTL, seq: seq, src: localAddress, ivIndex: ivIndex),
            plaintext: netPayload, micLen: 4
        )

        let ivi = UInt8(ivIndex & 1)
        let pecb = computePECB(ivIndex: ivIndex, privacyRandom7: Array(encryptedPayload[0..<7]))
        let hdr: [UInt8] = [
            (ctl << 7) | (defaultTTL & 0x7f),
            UInt8((seq >> 16) & 0xff), UInt8((seq >> 8) & 0xff), UInt8(seq & 0xff),
            UInt8((localAddress >> 8) & 0xff), UInt8(localAddress & 0xff),
        ]
        var obfuscated = [UInt8](repeating: 0, count: 6)
        for i in 0..<6 { obfuscated[i] = hdr[i] ^ pecb[i] }

        let networkPDU: [UInt8] = [(ivi << 7) | (nid & 0x7f)] + obfuscated + encryptedPayload
        return [0x00] + networkPDU // proxy PDU type 0 = network
    }

    private func buildProxyConfigPDU(seq: UInt32, opcode: UInt8, params: [UInt8]) -> [UInt8] {
        let ctl: UInt8 = 1
        let ttl: UInt8 = 0
        let dst: UInt16 = 0x0000

        let transportPDU: [UInt8] = [opcode & 0x7f] + params
        let netPayload: [UInt8] = [UInt8((dst >> 8) & 0xff), UInt8(dst & 0xff)] + transportPDU
        let encrypted = MeshCrypto.aesCcmEncrypt(
            key: encKey, nonce: proxyNonce(seq: seq, src: localAddress, ivIndex: ivIndex),
            plaintext: netPayload, micLen: 4
        )

        let ivi = UInt8(ivIndex & 1)
        let pecb = computePECB(ivIndex: ivIndex, privacyRandom7: Array(encrypted[0..<7]))
        let hdr: [UInt8] = [
            (ctl << 7) | (ttl & 0x7f),
            UInt8((seq >> 16) & 0xff), UInt8((seq >> 8) & 0xff), UInt8(seq & 0xff),
            UInt8((localAddress >> 8) & 0xff), UInt8(localAddress & 0xff),
        ]
        var obfuscated = [UInt8](repeating: 0, count: 6)
        for i in 0..<6 { obfuscated[i] = hdr[i] ^ pecb[i] }

        let networkPDU: [UInt8] = [(ivi << 7) | (nid & 0x7f)] + obfuscated + encrypted
        return [0x02] + networkPDU // proxy PDU type 2 = proxy config
    }

    // MARK: Proxy filter setup (mirrors Telink SDK normalConnectPeripheral)

    private func setupProxyFilter() async {
        guard let dataIn, let peripheral else { return }
        try? await Task.sleep(nanoseconds: 500_000_000)

        guard let filterSequence = nextSeq() else {
            resetFailedConnection(for: peripheral)
            central.cancelPeripheralConnection(peripheral)
            return
        }
        let setFilterPDU = buildProxyConfigPDU(seq: filterSequence, opcode: 0x00, params: [0x00]) // whitelist
        guard await writeWithoutResponse(Data(setFilterPDU), peripheral: peripheral, characteristic: dataIn) else {
            resetFailedConnection(for: peripheral)
            central.cancelPeripheralConnection(peripheral)
            return
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.filterStatusContinuation = continuation
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if let c = self.filterStatusContinuation {
                    self.filterStatusContinuation = nil
                    c.resume()
                }
            }
        }

        var addresses: [UInt16] = [localAddress, 0xffff, groupAll]
        addresses.append(contentsOf: lights.map { UInt16($0.address) })
        var addrBuf = [UInt8]()
        for a in addresses { addrBuf.append(UInt8((a >> 8) & 0xff)); addrBuf.append(UInt8(a & 0xff)) }
        guard let addressSequence = nextSeq() else {
            resetFailedConnection(for: peripheral)
            central.cancelPeripheralConnection(peripheral)
            return
        }
        let addAddrPDU = buildProxyConfigPDU(seq: addressSequence, opcode: 0x01, params: addrBuf)
        guard await writeWithoutResponse(Data(addAddrPDU), peripheral: peripheral, characteristic: dataIn) else {
            resetFailedConnection(for: peripheral)
            central.cancelPeripheralConnection(peripheral)
            return
        }

        try? await Task.sleep(nanoseconds: 300_000_000)
        statusText = "Connected — proxy filter configured."
        log("Connected - proxy filter configured. Source address 0x0001; ready for commands.")
        isConnected = true
        connectedAt = Date()
        finishConnect(true)
    }

    private func waitForBeacon() async -> Bool {
        if beaconReceived { return true }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.beaconContinuation = continuation
            Task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if let c = self.beaconContinuation {
                    self.beaconContinuation = nil
                    c.resume()
                }
            }
        }
        return beaconReceived
    }
}

// MARK: - CBCentralManagerDelegate / CBPeripheralDelegate

extension MeshController: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if central.state == .poweredOn, let c = self.poweredOnContinuation {
                self.poweredOnContinuation = nil
                c.resume()
            } else if central.state != .poweredOn, self.peripheral != nil || self.connectContinuation != nil {
                self.statusText = "Bluetooth is not powered on."
                self.log("Bluetooth state changed during mesh connection; clearing the pending attempt.")
                self.resetFailedConnection()
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (peripheral.name ?? "").lowercased()
        let advServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]) ?? []
        let hasMeshProxy = advServices.contains { $0.uuidString.lowercased().contains("1828") }
        let isByName = name.contains("slck") || name.contains("amaran") || name.contains("aputure")
        guard hasMeshProxy || isByName else { return }

        Task { @MainActor in
            self.lastRSSI = RSSI.intValue
            guard self.peripheral == nil else { return } // already connecting/connected
            guard !self.rejectedRelayIDs.contains(peripheral.identifier) else { return }
            self.central.stopScan()
            self.statusText = "Connecting to \(peripheral.name ?? "the relay")…"
            self.log("Discovered relay candidate: \(peripheral.name ?? "unnamed") [\(peripheral.identifier.uuidString)], connecting...")
            self.peripheral = peripheral
            peripheral.delegate = self
            self.central.connect(peripheral)
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            peripheral.discoverServices([self.proxyService])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            self.statusText = "Couldn't connect: \(error?.localizedDescription ?? "unknown error")"
            self.log("Failed to connect to mesh relay (\(error?.localizedDescription ?? "no error")). Reconnecting...")
            self.resetFailedConnection(for: peripheral)
            self.scheduleReconnect()
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            self.statusText = "Disconnected from the mesh relay."
            self.log("Disconnected from the mesh relay (\(error?.localizedDescription ?? "no error")). Reconnecting...")
            self.resetFailedConnection(for: peripheral)
            self.scheduleReconnect()
        }
    }
}

extension MeshController: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == proxyService }) else {
            Task { @MainActor in
                guard self.peripheral?.identifier == peripheral.identifier else { return }
                self.statusText = "Mesh proxy service not found."
                self.log("Mesh proxy service discovery failed (\(error?.localizedDescription ?? "service unavailable")). Reconnecting...")
                self.resetFailedConnection(for: peripheral)
                self.scheduleReconnect()
            }
            return
        }
        peripheral.discoverCharacteristics([dataInUUID, dataOutUUID], for: service)
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristics = service.characteristics else {
            Task { @MainActor in
                guard self.peripheral?.identifier == peripheral.identifier else { return }
                self.statusText = "Mesh proxy characteristics not found."
                self.log("Mesh proxy characteristic discovery failed (\(error?.localizedDescription ?? "characteristics unavailable")). Reconnecting...")
                self.resetFailedConnection(for: peripheral)
                self.scheduleReconnect()
            }
            return
        }
        Task { @MainActor in
            guard self.peripheral?.identifier == peripheral.identifier else { return }
            for c in characteristics {
                if c.uuid == self.dataInUUID { self.dataIn = c }
                if c.uuid == self.dataOutUUID { peripheral.setNotifyValue(true, for: c) }
            }
            if self.dataIn == nil {
                self.statusText = "Mesh proxy characteristics not found."
                self.log("Mesh proxy characteristic discovery returned no writable characteristic. Reconnecting...")
                self.resetFailedConnection(for: peripheral)
                self.scheduleReconnect()
                return
            }
            guard await self.waitForBeacon() else {
                self.statusText = "Nearby proxy is not on the configured mesh network."
                self.rejectedRelayIDs.insert(peripheral.identifier)
                self.log("Rejected nearby proxy [\(peripheral.identifier.uuidString)]: Secure Network Beacon does not match configured keys; continuing scan for another proxy.")
                self.resetFailedConnection(for: peripheral)
                self.central.cancelPeripheralConnection(peripheral)
                self.scheduleReconnect(after: 5)
                return
            }
            await self.setupProxyFilter()
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value else { return }
        let bytes = [UInt8](data)
        Task { @MainActor in
            self.handleNotify(bytes)
        }
    }

    private func decodeFixtureStatus(_ proxyPDU: [UInt8]) -> (brightnessPercent: Int, kelvin: Int, isOn: Bool)? {
        guard proxyPDU.count >= 20, (proxyPDU[0] & 0x3f) == 0 else { return nil }
        let networkHeader = proxyPDU[1]
        guard (networkHeader & 0x7f) == (nid & 0x7f) else { return nil }
        let networkCiphertext = Array(proxyPDU[8...])
        guard networkCiphertext.count >= 7 else { return nil }
        let ivi = (networkHeader >> 7) & 1
        var ivCandidates = [ivIndex]
        if ivIndex > 0 { ivCandidates.append(ivIndex - 1) }

        for candidateIV in ivCandidates where UInt8(candidateIV & 1) == ivi {
            let pecb = computePECB(ivIndex: candidateIV, privacyRandom7: Array(networkCiphertext.prefix(7)))
            let clearHeader = zip(Array(proxyPDU[2..<8]), pecb.prefix(6)).map { $0.0 ^ $0.1 }
            let controlTTL = clearHeader[0]
            let ctl = (controlTTL >> 7) & 1
            guard ctl == 0 else { continue }
            let seq = (UInt32(clearHeader[1]) << 16) | (UInt32(clearHeader[2]) << 8) | UInt32(clearHeader[3])
            let source = (UInt16(clearHeader[4]) << 8) | UInt16(clearHeader[5])
            let ttl = controlTTL & 0x7f
            let nonce = netNonce(ctl: ctl, ttl: ttl, seq: seq, src: source, ivIndex: candidateIV)
            guard let networkPayload = MeshCrypto.aesCcmDecrypt(key: encKey, nonce: nonce, ciphertextAndMIC: networkCiphertext, micLen: 4), networkPayload.count >= 3 else { continue }
            let destination = (UInt16(networkPayload[0]) << 8) | UInt16(networkPayload[1])
            guard destination == localAddress || destination == provisionerAddress else { continue }
            let lowerTransport = Array(networkPayload.dropFirst(2))
            guard (lowerTransport[0] & 0x40) != 0, (lowerTransport[0] & 0x3f) == (aid & 0x3f) else { continue }
            let appNonceValue = appNonce(seq: seq, src: source, dst: destination, ivIndex: candidateIV)
            guard let accessPDU = MeshCrypto.aesCcmDecrypt(key: appKey, nonce: appNonceValue, ciphertextAndMIC: Array(lowerTransport.dropFirst()), micLen: 4), accessPDU.count >= 11, accessPDU[0] == 0x26 else { continue }
            if let status = Telink.decodeCCTStatus(Array(accessPDU[1..<11])) { return status }
        }
        return nil
    }

    @MainActor
    private func handleNotify(_ data: [UInt8]) {
        guard !data.isEmpty else { return }
        let type = data[0] & 0x3f
        log("Mesh relay notification type=0x\(String(type, radix: 16)) bytes=\(data.count).")

        if type == 0, let state = decodeFixtureStatus(data) {
            fixtureStatusText = "\(state.isOn ? "On" : "Off"), \(state.brightnessPercent)% at \(state.kelvin) K"
            log("Fixture-reported state: \(fixtureStatusText ?? "unknown").")
            return
        }

        if type == 0x02 { // proxy config ack
            if let c = filterStatusContinuation {
                filterStatusContinuation = nil
                c.resume()
            }
            return
        }

        if type == 0x01, data.count >= 15 { // secure network beacon
            guard data.count >= 23 else { return }
            let advertisedNetworkID = Array(data[3..<11])
            let expectedNetworkID = MeshCrypto.k3(netKey: netKey)
            guard advertisedNetworkID == expectedNetworkID else {
                log("Rejected Secure Network Beacon: its Network ID does not match the configured mesh keys.")
                statusText = "Nearby proxy is not on the configured mesh network."
                return
            }
            let iv = (UInt32(data[11]) << 24) | (UInt32(data[12]) << 16) | (UInt32(data[13]) << 8) | UInt32(data[14])
            log("Secure Network Beacon matches configured keys; IV Index \(iv).")
            ivIndex = iv
            beaconReceived = true
            if let c = beaconContinuation {
                beaconContinuation = nil
                c.resume()
            }
        }
    }
}

private func bytes(fromHex hex: String) -> [UInt8] {
    let chars = [Character](hex)
    var result = [UInt8]()
    result.reserveCapacity(chars.count / 2)
    var i = 0
    while i + 2 <= chars.count {
        if let byte = UInt8(String(chars[i..<(i + 2)]), radix: 16) { result.append(byte) }
        i += 2
    }
    return result
}
