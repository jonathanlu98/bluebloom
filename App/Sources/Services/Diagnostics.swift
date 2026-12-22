// Diagnostics for bug reports, from the About pane:
//   - "Copy Diagnostics": a text summary that starts with six lines on how the radio is shared (coexistenceSnapshot), then (build, system, settings, audio, connection with the media channel's write blocking
//     statistics, Wi-Fi, Bluetooth HID devices as counts by kind (no names or addresses), remembered headphones with
//     their Device ID record and the codec capability bytes they declared). It has no device or network names or addresses,
//     so it can be pasted into a public issue as is.
//   - "Copy Diagnostic Report" in Settings › Plugins: a Markdown report on plugins for an issue (pluginReport): the plugins
//     and their commands, the controls' states, failures of automatic commands, recent runs with the bytes exchanged.
//   - "Export Diagnostics…": a zip on the Desktop with that summary, Blue Bloom's logs (current and previous), the
//     Bluetooth section of System Information, the last two hours of the macOS Bluetooth daemon's connection log (with its
//     link mode, coexistence, controller priority and LE HID lines, see systemLogPredicate), and of the
//     Bluetooth scans macOS started in that time (radio-activity.log, see radioActivityPredicate). The
//     daemon's log shows what the headphones themselves answered (connection refusals, macOS's own connection attempts),
//     which is often the only way to understand headphones the developer doesn't have.
// In everything exported, Bluetooth addresses keep only their first three bytes (the vendor prefix) and the home folder
// becomes "~". Device names stay in the logs because they tell which headphone model it is.
import AppKit
import BlueBloomEngine
import CoreWLAN
import IOBluetooth

@MainActor
enum Diagnostics {
    // MARK: Summary

    static func summary(_ model: AppModel) -> String {
        let settings = model.settings
        let census = Snapshot.isActive ? model.hidCensus : A2DPBluetoothHIDCensus()
        var lines = coexistenceSnapshot(model, census: census) + [
            "",
            "Blue Bloom \(AppModel.versionDescription)",
            "Codecs compiled in: \(A2DPCodec.allCodecs().map(\.identifier.rawValue).joined(separator: ", "))",
            "macOS \(AppModel.osVersion) (\(AppModel.osBuild))\(Compatibility.isTested ? "" : ", untested"), \(AppModel.macModel)",
            "Language: \(Locale.preferredLanguages.first ?? "?")",
        ]
        func section(_ title: String) { lines += ["", "[\(title)]"] }

        section("Settings")
        lines.append("enabled: \(settings.enabled), open at login: \(model.loginItemEnabled)")
        lines.append("sample rate: \(settings.sampleRateMode.rawValue), maximum \(settings.maxSampleRate > 0 ? "\(Int(settings.maxSampleRate)) Hz" : "no limit")")
        lines.append("codec priority: \(settings.codecPriority.map(\.rawValue).joined(separator: ", "))")
        lines.append("disabled codecs: \(settings.disabledCodecs.isEmpty ? "none" : settings.disabledCodecs.map(\.rawValue).sorted().joined(separator: ", "))")
        let tiers = settings.codecPresets.map { codec, id -> String in
            guard let preset = A2DPCodec.codec(id: codec)?.preset(withID: id) else { return "\(codec.rawValue)=\(id)" }
            return "\(codec.rawValue)=\(preset.isAdaptive ? "adaptive" : "\(Int(preset.kbps)) kbps")"
        }
        lines.append("bitrate tiers: \(tiers.isEmpty ? "defaults" : tiers.sorted().joined(separator: ", "))")
        lines.append("AAC: \(settings.aacBitrate > 0 ? "\(settings.aacBitrate) bps" : "default bitrate") \(settings.aacVBR ? "VBR" : "CBR"), adaptive \(settings.aacAdaptive); SBC: XQ \(settings.sbcXQ), adaptive \(settings.sbcAdaptive)")
        lines.append("volume sync: \(settings.volumeSync), switch output automatically: \(settings.autoSwitchOutput), menu bar: \(settings.menuBarStyle.rawValue)")
        lines.append("buttonsAsMediaKeys: \(settings.buttonsAsMediaKeys), handOverForCalls: \(settings.handOverForCalls), inheritACLPriority: \(settings.inheritACLPriority)")

        // Switches that are not in the regular settings: experiments (BBExperiments) and bracing turned off for a comparison
        lines.append("experiments: \(BBExperiments.shared.summary)\(UserDefaults.standard.object(forKey: "BraceOnUserReturn") as? Bool == false ? "; bracing on user return off" : "")")

        section("Audio")
        let driver: String
        switch model.driverState {
        case .current: driver = "installed (\(DriverManager.version(at: DriverManager.installedPath) ?? "?"))"
        case .outdated: driver = "outdated (\(DriverManager.version(at: DriverManager.installedPath) ?? "?"), app has \(DriverManager.version(at: DriverManager.bundledPath) ?? "?"))"
        case .missing: driver = "not installed"
        }
        lines.append("audio device: \(driver), ready: \(model.virtualDeviceReady), is the output: \(model.blueBloomIsOutput)")
        if model.deviceRate > 0 {
            lines.append("device format: \(Int(model.deviceRate)) Hz, \(model.deviceBitDepth)-bit\(model.deviceFloat ? " float" : "")")
        }
        if model.sourceRate > 0 {
            lines.append("source: \(Int(model.sourceRate)) Hz\(model.sourceBitDepth > 0 ? ", \(model.sourceBitDepth)-bit" : "")")
        }

        section("Connection")
        lines.append("status: \(AppModel.statusName(model.status)), inCallHandover: \(model.inCallHandover)")
        if let configuration = model.configuration {
            lines.append("stream: \(configuration.codec.rawValue), \(Int(configuration.sampleRate)) Hz, \(configuration.bitsPerSample)-bit, nominal \(Int(configuration.nominalKbps)) kbps, recent \(Int(model.liveKbps)) kbps")
        }
        if model.headsetDelay > 0 { lines.append("headphone delay: \(Int(model.headsetDelay)) ms") }
        if let fallback = model.fallbackCodec { lines.append("fell back from \(fallback.rawValue): reason \(model.fallbackReason.rawValue)") }
        let avrcp = model.remoteVolume >= 0 ? "connected, volume \(model.remoteVolume)/127" : model.remoteControlBlocked ? "refused (software volume)" : "not connected"
        lines.append("AVRCP: \(avrcp)")
        if model.battery >= 0 { lines.append("battery: \(model.battery)%") }
        // How long the media channel refused data (MediaStreamer blockStats), counted since the current stream started
        let blocks = model.writeBlockStats
        if model.isConnected {
            lines.append("write blocks >= 50/100/200 ms: \(blocks.blocksOver50ms)/\(blocks.blocksOver100ms)/\(blocks.blocksOver200ms), longest \(Int(blocks.maxBlockMs)) ms, refused writes \(blocks.blockedWrites), partial writes \(blocks.partialWrites)")
            lines.append("media socket: SO_SNDBUF \(blocks.sendBufferBytes), SO_SNDLOWAT \(blocks.sendLowWaterBytes), effective MTU \(model.effectiveMTU)")
        }

        section("Wi-Fi")
        lines += wirelessState()
        lines.append("2-DH5 packet cap: \(model.wifiOn24GHz ? "active (2.4 GHz)" : "inactive")")
        let awdlHelper: String
        switch model.awdlHelperState {
        case .current: awdlHelper = "installed (v\(AwdlHelperManager.expectedVersion))"
        case .outdated: awdlHelper = "outdated"
        case .missing: awdlHelper = "not installed"
        }
        lines.append("AWDL helper: \(awdlHelper), pause while streaming: \(settings.pauseAWDLWhileStreaming), currently paused: \(model.awdlSuppressed)")

        let plugins = model.plugins.plugins.map { "\($0.identifier) \($0.version) (\($0.commands.count) commands)" }
        lines.append("Plugins installed: \(plugins.isEmpty ? "none" : plugins.joined(separator: ", "))")

        // Bluetooth LE mice and keyboards take the radio ahead of the headphones (GitHub issue #18). Counts by kind only
        section("Bluetooth HID")
        lines.append(A2DPHIDCensusSummary(census))
        lines.append("coexistence mode: \(Snapshot.isActive ? model.bleHIDCoexistence : A2DPBLEHIDCoexActiveCached()), 2-DH3 packet cap: \(model.shortPacketsActive ? "active" : "inactive"), stutter notice: \(model.coexistenceStutter ? (model.coexistenceNoticeDismissed ? "closed" : "shown") : "not shown")")

        section("Headphones")
        let records = model.devices.records.sorted { ($0.value.lastSeen ?? .distantPast) > ($1.value.lastSeen ?? .distantPast) }
        if records.isEmpty { lines.append("none remembered") }
        for (index, (address, record)) in records.enumerated() {
            let device = model.devices.device(address)
            var state = [address == settings.activeDevice ? "selected" : nil, device?.isConnected == true ? "connected" : "not connected"].compactMap { $0 }
            state.append("mode \(record.mode.rawValue)")
            if let preferred = record.preferredCodec { state.append("preferred \(preferred.rawValue)") }
            if let seen = record.lastSeen { state.append("last seen \(seen.formatted(.iso8601.year().month().day()))") }
            lines.append("#\(index + 1): \(state.joined(separator: ", "))")
            if !Snapshot.isActive, let bluetooth = IOBluetoothDevice(addressString: address) {
                lines.append("    \(A2DPDeviceIdentity(bluetooth))")
            }
            for codec in record.codecs {
                let rates = codec.sampleRates.map { "\($0.intValue)" }.joined(separator: "/")
                lines.append("    \(codec.name)\(rates.isEmpty ? "" : " (\(rates) Hz)"): \(hex(codec.element))")
            }
            for command in record.commands {
                let target = command.channel == 0 ? "Serial Port service" : "RFCOMM channel \(command.channel)"
                let bytes = command.payload.map { HeadsetCommand.hex(from: $0) } ?? "not valid hex"
                lines.append("    command (\(HeadsetCommand.name(of: command.trigger))\(command.enabled ? "" : ", off")) to \(target): \(bytes)")
            }
            if !record.commands.isEmpty {
                lines.append("    reconnect after own commands on connect: \(record.reconnectAfterConnect)")
            }
            for id in record.plugins {
                lines.append("    plugin on: \(id)\(model.plugins.plugin(id).map { " \($0.version)" } ?? " (not installed)")")
            }
            if !record.disabledCommands.isEmpty {
                lines.append("    automatic commands switched off: \(record.disabledCommands.joined(separator: ", "))")
            }
            if !record.controlValues.isEmpty {
                lines.append("    control values kept: \(record.controlValues.keys.sorted().joined(separator: ", "))")
            }
            for dropped in model.droppedCommands(for: address) {
                lines.append("    \(dropped.command.identifier) left out: \(dropped.reason)")
            }
            // How the commands last went in this run of the app, own commands by their place in the list
            for command in model.headsetCommands(for: address) {
                guard let outcome = model.commandOutcomes[address]?[command.identifier] else { continue }
                let id = command.identifier.contains("#") ? command.identifier : "own command"
                lines.append("    last outcome of \(id) (\(HeadsetCommand.name(of: command.trigger))): \(HeadsetCommandOutcomeName(outcome))")
            }
            if !record.maxKbps.isEmpty {
                lines.append("    bitrate limits: \(record.maxKbps.map { "\($0.key) \(Int($0.value)) kbps" }.sorted().joined(separator: ", "))")
            }
        }
        return lines.joined(separator: "\n")
    }

    // What decides how the radio is shared (GitHub issue #18), in six lines at the top, to tell one report from the next at a
    // glance. Like the rest of the summary: no names, addresses or serial numbers
    private static func coexistenceSnapshot(_ model: AppModel, census: A2DPHIDCensus) -> [String] {
        let experiments = BBExperiments.shared
        func onOff(_ on: Bool) -> String { on ? "on" : "off" }
        let helper: String
        if !model.settings.pauseAWDLWhileStreaming {
            helper = "disabled"
        } else {
            switch model.awdlHelperState {
            case .missing: helper = "disabled (not installed)"
            case .outdated, .current:
                helper = (model.awdlSuppressed ? "enabled & paused" : "enabled & idle") + (model.awdlHelperState == .outdated ? " (outdated)" : "")
            }
        }
        var stream = "no stream"
        let blocks = model.writeBlockStats
        if let configuration = model.configuration, model.isConnected {
            stream = "\(configuration.codec.rawValue) \(Int(configuration.sampleRate)) Hz, nominal \(Int(configuration.nominalKbps)) kbps, recent \(Int(model.liveKbps)) kbps, "
                + "MTU effective \(model.effectiveMTU) / channel \(model.channelMTU), SO_SNDBUF \(blocks.sendBufferBytes), SO_SNDLOWAT \(blocks.sendLowWaterBytes)"
        }
        return [
            "[Coexistence Snapshot]",
            "Controller & OS: \(model.bluetoothChipset), macOS \(AppModel.osVersion) (\(AppModel.osBuild)), Wi-Fi \(A2DPWiFiSummary()), AWDL/NAN helper \(helper)",
            "Bluetooth HID: \(A2DPHIDCensusSummary(census))",
            "Link: inheritACLPriority=\(onOff(model.settings.inheritACLPriority)); Experiments: slowABR=\(experiments.slowABR ? "on" : "auto")",
            "Takeover: \(SourceTakeoverDescription(model.takeover))",
            "Stream: \(stream)",
            "Stutter: write blocks >=50/100/200 ms \(blocks.blocksOver50ms)/\(blocks.blocksOver100ms)/\(blocks.blocksOver200ms) (longest \(Int(blocks.maxBlockMs)) ms), "
                + "dropped \(String(format: "%.2f", model.droppedSeconds)) s, partial writes \(blocks.partialWrites)",
        ]
    }

    // The Bluetooth controller chip as System Information names it ("Apple N1", "BCM_4387"); nil when it is not known. Runs a
    // tool for about 0.1 s: not on the main thread. Only that one field is taken, and only if it looks like a chip name: the
    // same report has the controller's address and the paired devices
    nonisolated static func bluetoothChipset() -> String? {
        guard let text = try? run("/usr/sbin/system_profiler", ["SPBluetoothDataType", "-json", "-detailLevel", "mini"]),
              let report = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let sections = report["SPBluetoothDataType"] as? [[String: Any]],
              let chipset = sections.lazy.compactMap({ ($0["controller_properties"] as? [String: Any])?["controller_chipset"] as? String }).first,
              chipset.range(of: "^[A-Za-z0-9][A-Za-z0-9 _.-]{0,31}$", options: .regularExpression) != nil,
              chipset.range(of: "([0-9A-Fa-f]{2}[-:]){5}", options: .regularExpression) == nil else { return nil }
        return chipset
    }

    // Wi-Fi and Bluetooth share one radio on many Macs (Apple N1 among them), so what Wi-Fi was doing helps explain dropouts
    // (GitHub issue #4). Only states, the band and the channel width: no network name, address or channel number, which could
    // help tell the network apart
    private static func wirelessState() -> [String] {
        var lines: [String] = []
        if let interface = CWWiFiClient.shared().interface() {
            if !interface.powerOn() {
                lines.append("Wi-Fi: off")
            } else if interface.activePHYMode() == .modeNone {
                lines.append("Wi-Fi: on, not connected to a network")
            } else if let channel = interface.wlanChannel() {
                lines.append("Wi-Fi: on, connected, \(bandName(channel.channelBand)), \(widthName(channel.channelWidth)) channel")
            } else {
                lines.append("Wi-Fi: on, connected")
            }
        } else {
            lines.append("Wi-Fi: no interface")
        }
        return lines
    }

    private static func bandName(_ band: CWChannelBand) -> String {
        switch band {
        case .band2GHz: return "2.4 GHz"
        case .band5GHz: return "5 GHz"
        case .band6GHz: return "6 GHz"
        default: return "unknown band"
        }
    }

    private static func widthName(_ width: CWChannelWidth) -> String {
        switch width {
        case .width20MHz: return "20 MHz"
        case .width40MHz: return "40 MHz"
        case .width80MHz: return "80 MHz"
        case .width160MHz: return "160 MHz"
        default: return "unknown width"
        }
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    // MARK: Export

    // How far back the Bluetooth daemon's log goes in the bundle
    nonisolated private static let systemLogWindow = "2h"
    // The daemon's connection-related categories, without the per-request noise of Blue Bloom's own connection attempts
    // (dozens of refused requests per second while it grabs a channel). Plus, in any category, the lines that show how the
    // controller shares the radio (GitHub issue #18): link mode changes (sniff/active, "ModeChange"), Wi-Fi/Bluetooth
    // coexistence updates ("coexChanged"), a link's priority being raised or lowered ("setPriority" and the vendor command it ends
    // in: "BD_VSC_WRITE_HI_PRIO_CONN" on Broadcom controllers such as BCM_4387, "BD_VSC_SET_UNIFIED_PRIORITY" on the Apple N1 and
    // later) and the LE HID high priority handling ("LEHID")
    nonisolated private static let systemLogPredicate = """
        (process == "bluetoothd" AND (eventMessage CONTAINS "ModeChange" OR eventMessage CONTAINS "coexChanged" \
        OR eventMessage CONTAINS "WRITE_HI_PRIO_CONN" OR eventMessage CONTAINS "BD_VSC_SET_UNIFIED_PRIORITY" \
        OR eventMessage CONTAINS "setPriority" OR eventMessage CONTAINS "LEHID")) OR \
        (process == "bluetoothd" AND category IN {"Server.XPC", "Server.L2CAPChannel", "Stack.L2CAP", "Stack.AVDTP", "Server.Core", \
        "Server.Remote", "Server.A2DP", "CBStackDeviceMonitor", "Server.App", "Server.RFCOMMChannel", "Stack.RFCOMM", "Stack.DEVMGR", \
        "Server.FastConnect", "Server.Handsfree", "Stack.HCI"} AND NOT (eventMessage CONTAINS "could not connect to device" \
        OR eventMessage CONTAINS "trying to connect to device" OR eventMessage CONTAINS "handleOpenL2CAPChannel" \
        OR eventMessage CONTAINS "handleOpenRFCOMMChannel" OR eventMessage CONTAINS "CBClassicMsgIdOpenL2CAPChannel" \
        OR eventMessage CONTAINS "CBMsgIdPeerOpenRFCOMM" OR eventMessage CONTAINS "result: 0x70b" OR eventMessage CONTAINS "result: 0x70c" \
        OR eventMessage CONTAINS "result: 0x76d" OR eventMessage CONTAINS "CBMsgIdRetrieve" OR eventMessage CONTAINS "PairingAgentRetrieve" \
        OR eventMessage CONTAINS "sending sdp data" OR eventMessage CONTAINS "GetPeerState" OR eventMessage CONTAINS "Spatial Mode" \
        OR eventMessage CONTAINS "BundleID does not exist"))
        """

    // What macOS does on the Bluetooth radio that takes airtime from the stream (measured 2026-11-04): sharingd scans for nearby
    // devices at a high rate for about 15 s when the user comes back to the Mac (activity level Screen → User, "ScanRate High"),
    // and opening the Sound menu or Control Center makes bluetoothd start a Bluetooth LE scan for nearby accessories. Lining
    // these up with the dropouts in Blue Bloom's log shows whether they caused them. These lines carry scan flags only, no device
    // names, addresses or scan filters (bluetoothd's per-process scan requests do, so they are left out)
    nonisolated private static let radioActivityPredicate = """
        (process == "sharingd" AND (eventMessage CONTAINS "Activity level changed" OR eventMessage CONTAINS "[Prox] Starting scan")) \
        OR (process == "ControlCenter" AND eventMessage CONTAINS "setDiscoveryMode") \
        OR (process == "bluetoothd" AND eventMessage BEGINSWITH "Scan start:") \
        OR (process == "airportd" AND ((eventMessage BEGINSWITH "SC: <airport" AND eventMessage CONTAINS "AWDLRealTimeMode") \
        OR eventMessage CONTAINS "Perform live scan"))
        """

    // Writes BlueBloom-Diagnostics-<date>.zip to the Desktop; the work runs off the main thread (System Information and
    // the system log take a few seconds). Completion on the main thread with the zip's location or an error message.
    static func export(_ model: AppModel, completion: @escaping @MainActor (Result<URL, ExportError>) -> Void) {
        let summary = summary(model)
        // The frames exchanged with each pair of headphones (HeadsetDiagnosticsLog), read here on the main queue
        let traffic = HeadsetDiagnosticsLog.shared.addresses.map { address in
            "[\(address)]\n" + HeadsetDiagnosticsLog.shared.report(forAddress: address)
        }.joined(separator: "\n\n")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "BlueBloom-Diagnostics-\(formatter.string(from: Date()))"
        BBLogMessage("Exporting diagnostics: \(name).zip")
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try write(name: name, summary: summary, traffic: traffic) }.mapError { ExportError(message: "\($0)") }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if case .failure(let error) = result { BBLogMessage("Exporting diagnostics failed: \(error.message)") }
                    completion(result)
                }
            }
        }
    }

    struct ExportError: Error {
        let message: String
    }

    nonisolated private static func write(name: String, summary: String, traffic: String) throws -> URL {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(name)
        try? manager.removeItem(at: folder)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        var masker = Masker()
        func save(_ text: String, _ file: String) throws {
            try masker.mask(text).write(to: folder.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        try save(summary + "\n", "diagnostics.txt")
        if !traffic.isEmpty { try save(traffic + "\n", "headset-traffic.log") }
        for (url, file) in [(LogFile.url, "BlueBloom.log"), (LogFile.previousURL, "BlueBloom.1.log")] {
            if let data = manager.contents(atPath: url.path) { try save(String(decoding: data, as: UTF8.self), file) }
        }
        try save(run("/usr/sbin/system_profiler", ["SPBluetoothDataType"]), "bluetooth-system-information.txt")
        try save(run("/usr/bin/log", ["show", "--last", systemLogWindow, "--style", "compact", "--predicate", systemLogPredicate]),
                 "bluetoothd.log")
        try save(run("/usr/bin/log", ["show", "--last", systemLogWindow, "--style", "compact", "--predicate", radioActivityPredicate]),
                 "radio-activity.log")
        let desktop = manager.urls(for: .desktopDirectory, in: .userDomainMask).first ?? manager.homeDirectoryForCurrentUser
        let zip = desktop.appendingPathComponent(name + ".zip")
        try? manager.removeItem(at: zip)
        _ = try run("/usr/bin/ditto", ["-c", "-k", "--keepParent", folder.path, zip.path])
        return zip
    }

    // Runs a tool and returns its output; the output goes through a temporary file, so large output can't fill a pipe
    nonisolated private static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        FileManager.default.createFile(atPath: output.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = process.standardOutput
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: (try? Data(contentsOf: output)) ?? Data(), as: UTF8.self)
        if process.terminationStatus != 0 {
            throw ExportError(message: "\(tool) exited with status \(process.terminationStatus): \(text.suffix(300))")
        }
        return text
    }

    // MARK: Plugin report

    // Markdown for an issue about a plugin: build and system, the plugins installed, and for each pair of headphones (or the
    // given one) the plugins on, their automatic commands, the controls' states, failures of automatic commands on this
    // connection, the recent runs (of the given plugin, or all) with the bytes exchanged, and the raw frame log. Bluetooth
    // addresses keep only their vendor prefix, as in the exported diagnostics; headphone names are left out
    static func pluginReport(_ model: AppModel, address only: String? = nil, plugin pluginID: String? = nil) -> String {
        var lines = [
            "## Blue Bloom plugin report",
            "",
            "- Blue Bloom \(AppModel.versionDescription)",
            "- macOS \(AppModel.osVersion) (\(AppModel.osBuild)), \(AppModel.macModel)",
            "- Status: \(AppModel.statusName(model.status)), controls link \(model.controlLinkUp ? "up" : "down")",
        ]
        let installed = model.plugins.plugins.filter { pluginID == nil || $0.identifier == pluginID }
        lines += ["", "### Plugins", ""]
        if installed.isEmpty { lines.append("- none") }
        for plugin in installed {
            let keys = PluginStore.providedKeys(plugin).sorted()
            lines.append("- `\(plugin.identifier)` \(plugin.version), format \(plugin.format), \(plugin.commands.count) command(s), \(plugin.controls.count) control(s)"
                         + (keys.isEmpty ? "" : ", sets \(keys.joined(separator: ", "))"))
            if let overlap = model.plugins.overlap(plugin) {
                lines.append("  - overlaps with `\(overlap.winner.identifier)` (comes first) on \(overlap.keys.joined(separator: ", "))")
            }
        }
        for unreadable in model.plugins.unreadablePlugins where pluginID == nil || unreadable.id == pluginID {
            lines.append("- `\(unreadable.id)` cannot be read: \(unreadable.message)")
        }
        let addresses = only.map { [$0] } ?? model.devices.records.keys.sorted()
        for address in addresses {
            let record = model.devices.record(address)
            let key = PluginLogEntry.addressKey(address)
            let entries = model.executionLog[key, default: []].filter { pluginID == nil || $0.pluginIdentifier == pluginID }
            let on = record.plugins.filter { pluginID == nil || $0 == pluginID }
            guard !on.isEmpty || !entries.isEmpty else { continue }
            lines += ["", "### Headphones \(address)\(address == model.settings.activeDevice ? " (selected)" : "")", ""]
            if !Snapshot.isActive, let bluetooth = IOBluetoothDevice(addressString: address) {
                lines.append("- \(A2DPDeviceIdentity(bluetooth))")
            }
            lines.append("- plugins on: \(on.isEmpty ? "none" : on.joined(separator: ", "))")
            let commands = model.headsetCommands(for: address).filter { pluginID == nil || PluginLogEntry.pluginIdentifier(of: $0.identifier) == pluginID }
            for command in commands where command.trigger != .button {
                lines.append("- `\(command.identifier)` \(HeadsetCommand.name(of: command.trigger))\(command.importance == .critical ? ", critical" : "")")
            }
            for dropped in model.droppedCommands(for: address) where pluginID == nil || PluginLogEntry.pluginIdentifier(of: dropped.command.identifier) == pluginID {
                lines.append("- `\(dropped.command.identifier)` left out: \(dropped.reason)")
            }
            if address == model.settings.activeDevice {
                for control in model.activeControls where pluginID == nil || control.pluginIdentifier == pluginID {
                    lines.append("- control `\(control.key)` (\(HeadsetControl.name(of: control.kind))): \(model.controlState(control.key).summary)")
                }
                for event in model.healthEvents where pluginID == nil || event.pluginIdentifier == pluginID {
                    lines.append("- failure of `\(event.target)`: \(HeadsetFailureKindName(event.kind)) × \(event.count)"
                                 + "\(event.importance == .critical ? ", critical" : "")\(event.dismissed ? ", dismissed" : ""): \(event.lastDetail)")
                }
            }
            if !entries.isEmpty {
                lines += ["", "Recent runs (oldest first):", "", "```"]
                for entry in entries.suffix(50) {
                    lines.append(entry.reportLine)
                    if let sent = entry.sent { lines.append("  TX → \(HeadsetCommand.hex(from: sent))") }
                    if let reply = entry.reply { lines.append("  RX ← \(HeadsetCommand.hex(from: reply))") }
                }
                lines.append("```")
            }
            let traffic = HeadsetDiagnosticsLog.shared.report(forAddress: address)
            if !traffic.isEmpty {
                lines += ["", "Frames (oldest first):", "", "```", traffic.trimmingCharacters(in: .newlines), "```"]
            }
        }
        return masked(lines.joined(separator: "\n") + "\n")
    }

    // Addresses keep their vendor prefix only, the home folder becomes "~"
    nonisolated static func masked(_ text: String) -> String {
        var masker = Masker()
        return masker.mask(text)
    }

    // Masks Bluetooth addresses (keeping the vendor prefix and numbering the rest, so the same device keeps the same
    // number in every file) and the home folder path
    private struct Masker {
        private var numbers: [String: Int] = [:]
        private static let address = try! NSRegularExpression(
            pattern: "\\b([0-9A-Fa-f]{2})([:-])([0-9A-Fa-f]{2})\\2([0-9A-Fa-f]{2})\\2[0-9A-Fa-f]{2}\\2[0-9A-Fa-f]{2}\\2[0-9A-Fa-f]{2}\\b")
        private static let home = FileManager.default.homeDirectoryForCurrentUser.path

        mutating func mask(_ text: String) -> String {
            let source = text.replacingOccurrences(of: Self.home, with: "~")
            let ns = source as NSString
            var result = ""
            var last = 0
            for match in Self.address.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
                let full = ns.substring(with: match.range)
                let key = full.lowercased().replacingOccurrences(of: "-", with: ":")
                let number = numbers[key] ?? (numbers.count + 1)
                numbers[key] = number
                let separator = ns.substring(with: match.range(at: 2))
                let prefix = [1, 3, 4].map { ns.substring(with: match.range(at: $0)) }.joined(separator: separator)
                result += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                result += "\(prefix)\(separator)xx\(separator)xx\(separator)#\(number)"
                last = match.range.location + match.range.length
            }
            result += ns.substring(from: last)
            return result
        }
    }
}
