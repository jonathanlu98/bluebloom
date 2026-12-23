// Paired Bluetooth audio devices: connection state, per-headphone preferences (connection mode, preferred codec), last discovered codec capabilities; nearby device scanning and pairing.
import BlueBloomEngine
import Foundation
import IOBluetooth
import Observation

// Who connects these headphones
enum DeviceMode: String, CaseIterable, Identifiable {
    case automatic = "auto"  // Blue Bloom takes over when the headphones support a better codec than macOS (LDAC, LHDC V5, aptX family), otherwise left to macOS
    case always              // Always taken over by Blue Bloom (allows SBC XQ, a chosen AAC bitrate, etc.)
    case system              // Never taken over; macOS always connects them itself
    var id: String { rawValue }
}

struct BluetoothDevice: Identifiable, Equatable {
    let address: String
    var name: String
    var isConnected: Bool
    var minorClass: UInt32
    // Battery level recorded by the system (bluetoothd); only available while the headphones are connected to macOS's HFP
    var battery: BatteryLevels?
    var id: String { address }

    // Pick an icon by device class and name
    var symbol: String {
        let lowered = name.lowercased()
        if lowered.contains("airpods max") { return "airpodsmax" }
        if lowered.contains("airpods pro") { return "airpodspro" }
        if lowered.contains("airpods") { return "airpods" }
        if lowered.contains("beats") { return "beats.headphones" }
        switch minorClass {
        case UInt32(kBluetoothDeviceClassMinorAudioLoudspeaker), UInt32(kBluetoothDeviceClassMinorAudioHiFi): return "hifispeaker"
        case UInt32(kBluetoothDeviceClassMinorAudioCar): return "car"
        case UInt32(kBluetoothDeviceClassMinorAudioPortable): return "speaker.wave.2"
        default: return "headphones"
        }
    }
}

// One command as the user wrote it by hand (Engine/HeadsetCommands.h): bytes sent to the headphones when Blue Bloom connects
// them, when playback starts, or from a button in the menu. Anything more (answers to wait for, conditions, other moments)
// takes a plugin
struct HeadsetCommandEntry: Identifiable, Equatable {
    var id = UUID()
    var name = ""
    // .beforeCodecSelection, .streamStart or .button
    var trigger: HeadsetCommandTrigger = .beforeCodecSelection
    // RFCOMM channel 1–30; 0 = the headphones' Serial Port service
    var channel = 0
    var hex = ""
    // Seconds given to the headphones to answer (the answer is logged); not shown in the editor
    var wait = HeadsetCommandDefaultWaitSeconds
    var enabled = true

    // What the command is called where it needs a name (its button): its first bytes when it has none
    var title: String { name.isEmpty ? String(hex.prefix(11)) : name }

    // nil while the text is not whole bytes in hexadecimal
    var payload: Data? { HeadsetCommand.data(fromHex: hex) }

    // nil when it is off or its text is not valid
    var command: HeadsetCommand? {
        guard enabled, let payload else { return nil }
        let command = HeadsetCommand(payload: payload, channel: UInt8(clamping: channel), wait: wait)
        command.identifier = id.uuidString
        command.name = title
        command.trigger = trigger
        return command
    }
}

// A control's value as it is stored: an option's value or a number (HeadsetControl normalizedValue)
enum StoredControlValue: Equatable {
    case option(String)
    case number(Double)

    init?(_ value: Any) {
        if let text = value as? String {
            self = .option(text)
        } else if let number = value as? NSNumber {
            self = .number(number.doubleValue)
        } else {
            return nil
        }
    }

    // What the engine takes (HeadsetControlChannel restoreValue)
    var object: Any {
        switch self {
        case .option(let text): return text
        case .number(let number): return NSNumber(value: number)
        }
    }
}

// What is stored for each pair of headphones
struct DeviceRecord {
    var mode: DeviceMode = .automatic
    var preferredCodec: CodecID?
    var codecs: [RemoteCodec] = []
    // Highest bitrate per codec discovered at runtime (kbps, keyed by CodecID): the headphones can't take more (see A2DPEncoder mediaStalled)
    var maxKbps: [String: Double] = [:]
    var lastSeen: Date?
    // The user's own commands
    var commands: [HeadsetCommandEntry] = []
    // After the user's commands sent on connecting, drop the link and connect again before reading the codecs (HeadsetCommandAfterwards)
    var reconnectAfterConnect = false
    // Ids of the plugins switched on for these headphones (PluginStore)
    var plugins: [String] = []
    // Automatic commands of those plugins the user switched off for these headphones, by command identifier ("<plugin>#<n>");
    // the rest of the plugin stays on
    var disabledCommands: [String] = []
    // The last value of controls whose value outlives a connection (remember: device, or onConnect: restore), by control key
    // ("<plugin>/<control>"): given back to the control channel when it starts, as assumed, never as confirmed
    var controlValues: [String: StoredControlValue] = [:]

    // Codecs implemented here that the headphones declare with at least one sample rate we can stream; a codec the
    // headphones declare without such a rate cannot be chosen
    var availableCodecIDs: Set<CodecID> {
        Set(codecs.compactMap { $0.sampleRates.isEmpty ? nil : $0.codec })
    }

    // The codec chosen for these headphones while it is still available; nil (automatic) otherwise
    var availablePreferredCodec: CodecID? {
        preferredCodec.flatMap { availableCodecIDs.contains($0) ? $0 : nil }
    }

    // The user's own commands that are on, as the engine runs them
    var ownCommands: [HeadsetCommand] {
        commands.compactMap(\.command).map { command in
            if command.trigger == .beforeCodecSelection { command.afterwards = reconnectAfterConnect ? .reconnect : .rereadCodecs }
            return command
        }
    }
}

@MainActor
@Observable
final class DeviceStore {
    private(set) var devices: [BluetoothDevice] = []
    private(set) var records: [String: DeviceRecord] = [:]
    private(set) var bluetoothOn = true
    @ObservationIgnored private let watcher = BluetoothWatcher()
    @ObservationIgnored private let defaults = UserDefaults.standard
    private static let recordsKey = "DeviceRecords"

    @ObservationIgnored private var active = false

    init() {
        guard !Snapshot.isActive else { return }
        loadRecords()
    }

    // Only touch IOBluetooth after Bluetooth authorization (see AppModel.waitForBluetooth)
    func activate() {
        guard !active, !Snapshot.isActive else { return }
        active = true
        watcher.onChange = { [weak self] in MainActor.assumeIsolated { self?.refresh() } }
        watcher.start()
        refresh()
    }

    // Snapshot mode: don't touch Bluetooth, use the given data
    func loadPreview(devices: [BluetoothDevice], records: [String: DeviceRecord]) {
        self.devices = devices
        self.records = records
    }

    // Headphones that were not connected to this Mac at the last refresh are now (by Blue Bloom or by macOS)
    @ObservationIgnored var onConnected: ((String) -> Void)?
    // Headphones that were connected at the last refresh are not any more (IOBluetooth's disconnect notification, or gone
    // from the paired devices)
    @ObservationIgnored var onDisconnected: ((String) -> Void)?

    func refresh() {
        guard active, !Snapshot.isActive else { return }
        let connectedBefore = Set(devices.filter(\.isConnected).map(\.address))
        let updatedBluetoothOn = IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        let accessories = BatteryLevels.accessories()
        // macOS can list the same headphones more than once among paired devices (seen on macOS 27.2: two identical rows, both
        // selected, since rows are matched by address). Keep one per address, the connected one when they differ
        var unique: [String: IOBluetoothDevice] = [:]
        for device in paired where Self.isAudioSink(device) {
            let address = device.addressString ?? ""
            if let kept = unique[address], kept.isConnected() || !device.isConnected() { continue }
            unique[address] = device
        }
        let updatedDevices = unique.values.map { device in
            let connected = device.isConnected()
            return BluetoothDevice(address: device.addressString ?? "", name: device.name ?? device.addressString ?? "?",
                                   isConnected: connected, minorClass: device.deviceClassMinor,
                                   battery: connected ? BatteryLevels.system(device, accessories: accessories) : nil)
        }
        // The address breaks ties between headphones of the same name, so their order does not change between refreshes
        .sorted { ($0.isConnected ? 0 : 1, $0.name, $0.address) < ($1.isConnected ? 0 : 1, $1.name, $1.address) }
        if bluetoothOn != updatedBluetoothOn { bluetoothOn = updatedBluetoothOn }
        if updatedDevices != devices { devices = updatedDevices }
        watcher.watchDisconnects(paired.filter { $0.isConnected() })
        let connectedNow = Set(devices.filter(\.isConnected).map(\.address))
        for address in connectedBefore.subtracting(connectedNow).sorted() { onDisconnected?(address) }
        for device in devices where device.isConnected && !connectedBefore.contains(device.address) { onConnected?(device.address) }
    }

    // Audio-class devices, or devices with an A2DP Sink (0x110B) in SDP
    static func isAudioSink(_ device: IOBluetoothDevice) -> Bool {
        if device.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorAudio) { return true }
        let sink = IOBluetoothSDPUUID(uuid16: BluetoothSDPUUID16(kBluetoothSDPUUID16ServiceClassAudioSink.rawValue))
        let services = (device.services as? [IOBluetoothSDPServiceRecord]) ?? []
        return services.contains { $0.matchesUUIDArray([sink as Any]) }
    }

    func device(_ address: String?) -> BluetoothDevice? {
        devices.first { $0.address == address }
    }

    func record(_ address: String) -> DeviceRecord {
        records[address] ?? DeviceRecord()
    }

    func setMode(_ mode: DeviceMode, for address: String) {
        records[address, default: DeviceRecord()].mode = mode
        saveRecords()
    }

    func setPreferredCodec(_ codec: CodecID?, for address: String) {
        records[address, default: DeviceRecord()].preferredCodec = codec
        saveRecords()
    }

    func setCodecs(_ codecs: [RemoteCodec], for address: String) {
        records[address, default: DeviceRecord()].codecs = codecs
        records[address, default: DeviceRecord()].lastSeen = Date()
        saveRecords()
    }

    func setMaxKbps(_ kbps: Double, codec: CodecID, for address: String) {
        records[address, default: DeviceRecord()].maxKbps[codec.rawValue] = kbps
        saveRecords()
    }

    // An automatic command of a plugin switched on or off for these headphones only
    func setCommand(_ identifier: String, enabled: Bool, for address: String) {
        var disabled = records[address, default: DeviceRecord()].disabledCommands.filter { $0 != identifier }
        if !enabled { disabled.append(identifier) }
        records[address, default: DeviceRecord()].disabledCommands = disabled
        saveRecords()
    }

    // nil forgets the value
    func setControlValue(_ value: StoredControlValue?, key: String, for address: String) {
        guard records[address, default: DeviceRecord()].controlValues[key] != value else { return }
        records[address, default: DeviceRecord()].controlValues[key] = value
        saveRecords()
    }

    func setCommands(_ commands: [HeadsetCommandEntry], reconnectAfterConnect: Bool, plugins: [String], for address: String) {
        records[address, default: DeviceRecord()].commands = commands
        records[address, default: DeviceRecord()].reconnectAfterConnect = reconnectAfterConnect
        records[address, default: DeviceRecord()].plugins = plugins
        saveRecords()
    }

    // Clears legacy hand-written commands after migrating them into a Format 3 plugin
    func clearLegacyCommands(for address: String) {
        guard records[address] != nil else { return }
        records[address]?.commands = []
        records[address]?.reconnectAfterConnect = false
        saveRecords()
    }

    // Also clears the bitrate limits discovered at runtime; they are detected again next time
    func forgetCodecs(for address: String) {
        records[address]?.codecs = []
        records[address]?.maxKbps = [:]
        saveRecords()
    }

    private func loadRecords() {
        guard let stored = defaults.dictionary(forKey: Self.recordsKey) as? [String: [String: Any]] else { return }
        for (address, values) in stored {
            var record = DeviceRecord()
            record.mode = DeviceMode(rawValue: values["mode"] as? String ?? "") ?? .automatic
            record.preferredCodec = (values["preferredCodec"] as? String).map { CodecID(rawValue: $0) }
            if let data = values["codecs"] as? Data {
                // Older versions recorded every endpoint of the same codec (two per codec on the XM4); deduplicate when reading
                var seen = Set<String>()
                record.codecs = ((try? NSKeyedUnarchiver.unarchivedArrayOfObjects(ofClass: RemoteCodec.self, from: data)) ?? [])
                    .filter { seen.insert($0.name).inserted }
            }
            record.maxKbps = values["maxKbps"] as? [String: Double] ?? [:]
            record.lastSeen = values["lastSeen"] as? Date
            record.commands = (values["commands"] as? [[String: Any]] ?? []).map { stored in
                var trigger = HeadsetCommandTrigger.beforeCodecSelection
                HeadsetCommand.getTrigger(&trigger, named: stored["trigger"] as? String ?? "")
                return HeadsetCommandEntry(name: stored["name"] as? String ?? "", trigger: trigger, channel: stored["channel"] as? Int ?? 0,
                                           hex: stored["hex"] as? String ?? "", wait: stored["wait"] as? Double ?? HeadsetCommandDefaultWaitSeconds,
                                           enabled: stored["enabled"] as? Bool ?? true)
            }
            record.reconnectAfterConnect = values["reconnectAfterConnect"] as? Bool ?? false
            record.plugins = values["plugins"] as? [String] ?? []
            record.disabledCommands = values["disabledCommands"] as? [String] ?? []
            for (key, value) in values["controlValues"] as? [String: Any] ?? [:] {
                record.controlValues[key] = StoredControlValue(value)
            }
            records[address] = record
        }
    }

    // Snapshot and demo modes use mock data, which must never be written to the real settings (same app identifier as the release build)
    private func saveRecords() {
        guard !Snapshot.isActive else { return }
        var stored: [String: [String: Any]] = [:]
        for (address, record) in records {
            var values: [String: Any] = ["mode": record.mode.rawValue]
            if let codec = record.preferredCodec { values["preferredCodec"] = codec.rawValue }
            if !record.codecs.isEmpty, let data = try? NSKeyedArchiver.archivedData(withRootObject: record.codecs, requiringSecureCoding: true) {
                values["codecs"] = data
            }
            if !record.maxKbps.isEmpty { values["maxKbps"] = record.maxKbps }
            if let seen = record.lastSeen { values["lastSeen"] = seen }
            if !record.commands.isEmpty {
                values["commands"] = record.commands.map {
                    ["name": $0.name, "trigger": HeadsetCommand.name(of: $0.trigger), "channel": $0.channel, "hex": $0.hex, "wait": $0.wait,
                     "enabled": $0.enabled] as [String: Any]
                }
                values["reconnectAfterConnect"] = record.reconnectAfterConnect
            }
            if !record.plugins.isEmpty { values["plugins"] = record.plugins }
            if !record.disabledCommands.isEmpty { values["disabledCommands"] = record.disabledCommands }
            if !record.controlValues.isEmpty { values["controlValues"] = record.controlValues.mapValues(\.object) }
            stored[address] = values
        }
        defaults.set(stored, forKey: Self.recordsKey)
    }
}

// IOBluetooth connect/disconnect notifications need Objective-C target-action
final class BluetoothWatcher: NSObject {
    var onChange: (() -> Void)?
    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private var powerTimer: Timer?
    private var lastPower: Bool?

    func start() {
        connectNotification = IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(deviceConnected(_:device:)))
        // There is no public notification for the Bluetooth power switch; poll at a low rate
        powerTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            let on = IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON
            if on != self?.lastPower {
                self?.lastPower = on
                self?.onChange?()
            }
        }
    }

    func watchDisconnects(_ devices: [IOBluetoothDevice]) {
        for device in devices {
            guard let address = device.addressString, disconnectNotifications[address] == nil else { continue }
            disconnectNotifications[address] = device.register(forDisconnectNotification: self, selector: #selector(deviceDisconnected(_:device:)))
        }
    }

    // On macOS 27 connect notifications sometimes arrive from IOBluetooth's internal coordinatorQueue (observed 2026-10-13 20:08:08,
    // crashing on a main-thread assertion there); always hop back to the main thread before handling
    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onMainThread { self.onChange?() }
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        onMainThread {
            notification.unregister()
            if let address = device.addressString { self.disconnectNotifications[address] = nil }
            self.onChange?()
        }
    }
}

// IOBluetooth notifications and delegate callbacks aren't guaranteed to be on the main thread (see BluetoothWatcher)
func onMainThread(_ block: @escaping () -> Void) {
    if Thread.isMainThread { block() } else { DispatchQueue.main.async(execute: block) }
}

// Nearby device scanning (Classic Bluetooth inquiry) and pairing
@MainActor
@Observable
final class PairingModel {
    struct Found: Identifiable, Equatable {
        let address: String
        var name: String
        var isAudio: Bool
        var isPaired: Bool
        var id: String { address }
    }

    enum PairState: Equatable {
        case idle
        case pairing(String)
        case confirmingCode(String, String)
        case enteringPIN(String)
        case paired(String)
        case failed(String)
    }

    private(set) var found: [Found] = []
    private(set) var scanning = false
    private(set) var state: PairState = .idle
    @ObservationIgnored private let bridge = InquiryBridge()

    var isPairingInProgress: Bool {
        switch state {
        case .pairing, .confirmingCode, .enteringPIN: return true
        case .idle, .paired, .failed: return false
        }
    }

    func isPairingAddress(_ address: String) -> Bool {
        switch state {
        case .pairing(let target), .confirmingCode(let target, _), .enteringPIN(let target):
            return target == address
        case .idle, .paired, .failed:
            return false
        }
    }

    init() {
        bridge.onFound = { [weak self] device in MainActor.assumeIsolated { self?.add(device) } }
        bridge.onComplete = { [weak self] in MainActor.assumeIsolated { self?.scanning = false } }
        bridge.onUserConfirmation = { [weak self] address, code in
            MainActor.assumeIsolated { self?.state = .confirmingCode(address, code) }
        }
        bridge.onPINRequest = { [weak self] address in
            MainActor.assumeIsolated { self?.state = .enteringPIN(address) }
        }
        bridge.onPairFinished = { [weak self] address, ok in
            MainActor.assumeIsolated {
                self?.state = ok ? .paired(address) : .failed(address)
                if let index = self?.found.firstIndex(where: { $0.address == address }), ok { self?.found[index].isPaired = true }
            }
        }
    }

    // Snapshot mode: given scan results and pairing state
    func loadPreview(found: [Found], state: PairState) {
        self.found = found
        self.state = state
    }

    func startScan() {
        guard !Snapshot.isActive else { return }
        found = []
        state = .idle
        scanning = bridge.startInquiry()
    }

    func stopScan() {
        bridge.stopInquiry()
        scanning = false
    }

    func pair(_ address: String) {
        guard let device = IOBluetoothDevice(addressString: address) else { return }
        stopScan()
        state = .pairing(address)
        if !bridge.pair(device) { state = .failed(address) }
    }

    func confirmNumericCode(_ accept: Bool) {
        guard case .confirmingCode(let address, _) = state else { return }
        state = accept ? .pairing(address) : .failed(address)
        bridge.replyUserConfirmation(accept)
    }

    func submitPIN(_ pin: String) {
        guard case .enteringPIN(let address) = state else { return }
        if bridge.replyPIN(pin) {
            state = .pairing(address)
        } else {
            state = .failed(address)
        }
    }

    func cancelPendingPairing() {
        guard isPairingInProgress else { return }
        bridge.cancelPairing()
        state = .idle
    }

    private func add(_ device: IOBluetoothDevice) {
        guard let address = device.addressString else { return }
        let entry = Found(address: address, name: device.name ?? address,
                          isAudio: device.deviceClassMajor == UInt32(kBluetoothDeviceClassMajorAudio), isPaired: device.isPaired())
        if let index = found.firstIndex(where: { $0.address == address }) {
            found[index] = entry
        } else {
            found.append(entry)
        }
        found.sort { ($0.isAudio ? 0 : 1, $0.name) < ($1.isAudio ? 0 : 1, $1.name) }
    }
}

final class InquiryBridge: NSObject, IOBluetoothDeviceInquiryDelegate, IOBluetoothDevicePairDelegate {
    var onFound: ((IOBluetoothDevice) -> Void)?
    var onComplete: (() -> Void)?
    var onUserConfirmation: ((String, String) -> Void)?
    var onPINRequest: ((String) -> Void)?
    var onPairFinished: ((String, Bool) -> Void)?
    private var inquiry: IOBluetoothDeviceInquiry?
    private var pairing: IOBluetoothDevicePair?

    func startInquiry() -> Bool {
        inquiry?.stop()
        let inquiry = IOBluetoothDeviceInquiry(delegate: self)
        inquiry?.updateNewDeviceNames = true
        inquiry?.inquiryLength = 12
        self.inquiry = inquiry
        let result = inquiry?.start() ?? kIOReturnError
        BBLogMessage("Started scanning for nearby Bluetooth devices: IOReturn \(result)")
        return result == kIOReturnSuccess
    }

    func stopInquiry() {
        inquiry?.stop()
    }

    func pair(_ device: IOBluetoothDevice) -> Bool {
        let pairing = IOBluetoothDevicePair(device: device)
        pairing?.delegate = self
        self.pairing = pairing
        let result = pairing?.start() ?? kIOReturnError
        BBLogMessage("Started pairing \(device.name ?? "?"): IOReturn \(result)")
        return result == kIOReturnSuccess
    }

    func replyUserConfirmation(_ accept: Bool) {
        pairing?.replyUserConfirmation(accept)
        if !accept {
            pairing?.stop()
            pairing = nil
        }
    }

    func replyPIN(_ text: String) -> Bool {
        let bytes = Array(text.utf8)
        guard (1...16).contains(bytes.count), bytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }), let pairing else {
            cancelPairing()
            return false
        }
        var pin = BluetoothPINCode()
        withUnsafeMutableBytes(of: &pin.data) { raw in
            bytes.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        pairing.replyPINCode(bytes.count, pinCode: &pin)
        return true
    }

    func cancelPairing() {
        pairing?.stop()
        pairing = nil
    }

    func deviceInquiryDeviceFound(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!) {
        if let device { onMainThread { self.onFound?(device) } }
    }

    func deviceInquiryDeviceNameUpdated(_ sender: IOBluetoothDeviceInquiry!, device: IOBluetoothDevice!, devicesRemaining: UInt32) {
        if let device { onMainThread { self.onFound?(device) } }
    }

    func deviceInquiryComplete(_ sender: IOBluetoothDeviceInquiry!, error: IOReturn, aborted: Bool) {
        onMainThread { self.onComplete?() }
    }

    // Require explicit user confirmation of the 6-digit passkey to protect Bluetooth SSP against MITM
    func devicePairingUserConfirmationRequest(_ sender: Any!, numericValue: BluetoothNumericValue) {
        let address = (sender as? IOBluetoothDevicePair)?.device()?.addressString ?? ""
        let code = String(format: "%06u", numericValue)
        BBLogMessage("Pairing confirmation code requested for \(address): \(code)")
        onMainThread { self.onUserConfirmation?(address, code) }
    }

    func devicePairingPINCodeRequest(_ sender: Any!) {
        let address = (sender as? IOBluetoothDevicePair)?.device()?.addressString ?? ""
        BBLogMessage("Pairing PIN requested for \(address)")
        onMainThread { self.onPINRequest?(address) }
    }

    func devicePairingFinished(_ sender: Any!, error: IOReturn) {
        let address = (sender as? IOBluetoothDevicePair)?.device()?.addressString ?? ""
        BBLogMessage("Pairing finished: \(address), IOReturn \(error)")
        onMainThread {
            self.onPairFinished?(address, error == kIOReturnSuccess)
            self.pairing = nil
        }
    }
}
