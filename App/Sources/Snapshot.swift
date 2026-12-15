// Snapshot mode (for development): `BlueBloom --snapshot <directory>` renders the menu panel and each Settings pane to PNG from mock data, then quits, without touching Bluetooth or audio devices.
// Switch languages with arguments like -AppleLanguages "(zh-Hans)"; one image per appearance (light, dark).
// With `--stress`: headphone and output device names are replaced with very long ones and file names get -stress, for checking truncation (tools/ui/check-truncation.sh).
// Demo mode (for development): `BlueBloom --demo` also uses mock data and doesn't touch Bluetooth, but stays in the menu bar and switches state every 4 seconds,
// to see the layout of the real menu bar popover as its content changes (snapshot mode can't render the popover's own behavior).
// With `--demo-window`: stays in the streaming state and also puts the panel in a regular window (titled Blue Bloom Demo), so the accessibility API can click menus and read checkmarks to verify interaction.
// `--demo-appearance light|dark` fixes the demo window's appearance regardless of the system setting (used for the README screenshot).
// Both modes write settings to a separate domain and never persist device records, so the release app is unaffected.
import AppKit
import BlueBloomEngine
import SwiftUI

enum Snapshot {
    static let directory: URL? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count else { return nil }
        return URL(fileURLWithPath: arguments[index + 1])
    }()

    static let demo = CommandLine.arguments.contains("--demo")

    static var isActive: Bool { directory != nil || demo }
    @MainActor private static var demoWindow: NSWindow?

    @MainActor
    static func run(model: AppModel) {
        if demo {
            runDemo(model: model)
            return
        }
        guard let directory else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // The snapshot settings domain is cleared every run: treat the first-run notice as accepted except in the "first use" scene, so every menu image doesn't carry that item
        model.settings.acceptedNotice = WelcomeView.noticeVersion
        let stress = CommandLine.arguments.contains("--stress")
        let language = (Bundle.main.preferredLocalizations.first ?? "en") + (stress ? "-stress" : "")
        // Stress data: long names seen in practice (with a "- Find My" suffix, numbered only at the end) and longer ones
        let names = stress ? ["Alexander的Focal Bathys 无线降噪耳机 - 客厅", "Sony WH-1000XM5 Wireless Noise Canceling Headphones",
                              "Alexander的AirPods Pro #2 - Find My"]
                           : ["Focal Bathys", "WH-1000XM5", "AirPods Pro"]
        let output = stress ? "MacBook Pro 扬声器（外接显示器 LG UltraFine 5K）" : "MacBook Pro Speakers"
        let devices = [
            BluetoothDevice(address: "aa-bb-cc-dd-ee-01", name: names[0], isConnected: true, minorClass: 6,
                            battery: BatteryLevels(main: 100)),
            BluetoothDevice(address: "a0-12-34-56-78-9a", name: names[1], isConnected: false, minorClass: 6),
            BluetoothDevice(address: "b0-12-34-56-78-9b", name: names[2], isConnected: true, minorClass: 1,
                            battery: BatteryLevels(left: 80, right: 75, caseLevel: 40)),
        ]
        func remote(_ ids: [CodecID]) -> [RemoteCodec] {
            ids.map { RemoteCodec(codec: $0, name: CodecInfo.of($0).name, sampleRates: [44100, 48000], element: Data()) }
        }
        var records: [String: DeviceRecord] = [:]
        // Include a codec not implemented here (shown as its codec ID)
        let unsupported = RemoteCodec(codec: nil, name: "D7/AD", sampleRates: [], element: Data())
        records[devices[0].address] = DeviceRecord(mode: .automatic, preferredCodec: nil, codecs: remote([.aptXHD, .aptX, .aac, .sbc]) + [unsupported])
        records[devices[1].address] = DeviceRecord(mode: .automatic, preferredCodec: .ldac, codecs: remote([.ldac, .aac, .sbc]))
        records[devices[2].address] = DeviceRecord(mode: .system, preferredCodec: nil, codecs: remote([.aac, .sbc]))
        // Commands, first with nothing installed and nothing written
        render(HeadsetCommandsSheet(device: devices[1], record: records[devices[1].address]!), model: model,
               name: "\(language)-connect-commands-empty", directory: directory)
        // Then two plugins, both switched on: one made for these headphones and one made for others that sets the same thing (it
        // comes second and loses) and has a group of buttons with the same group name (each plugin's group gets its own line);
        // and the user's own: one sent on connecting, a button, and one whose text is not valid yet (shows the hint)
        let pluginFor: (String, String, String, String) -> Data = { id, name, match, buttons in
            Data("""
            {"format": 2, "id": "\(id)", "version": "1.2.0", "name": "\(name)",
             "author": "\(stress ? "Example Headphones Community Contributors and Friends" : "Example")",
             "description": "\(stress ? "Noise control from the menu, and the sound quality mode these earbuds need before they offer LDAC to a computer that has no companion app of its own." : "Noise control from the menu, and the sound quality mode these earbuds need for LDAC.")",
             "match": [{"name": "\(match)"}],
             "commands": [
              {"name": "Sound quality", "provides": "sound-mode", "trigger": "beforeCodecSelection", "steps": [{"send": "5A 00 06 00 2B A2 01 01 01 B5 EF"}], "success": {"codecOffered": "LDAC"}},
              \(buttons)
             ]}
            """.utf8)
        }
        model.plugins.loadPreview([
            pluginFor("com.example.wh1000", stress ? "Sony WH-1000XM5 and WH-1000XM4: noise control, sound quality mode" : "WH-1000X noise control", "*WH-1000X*", """
              {"name": "Noise cancelling", "icon": "ear", "group": "anc", "trigger": "button", "steps": [{"send": "5A 00 07 00 2B 04 01 02 01 FF 3C 91"}]},
              {"name": "Awareness", "icon": "figure.walk", "group": "anc", "trigger": "button", "steps": [{"send": "5A 00 07 00 2B 04 01 02 02 FF 6D C2"}]},
              {"name": "Off", "group": "anc", "trigger": "button", "steps": [{"send": "5A 00 07 00 2B 04 01 02 00 FF 0F A0"}]}
            """),
            pluginFor("com.example.other", "Earbuds sound quality mode", "FreeBuds*", """
              {"name": "\(stress ? "Low latency for games and video" : "Low latency")", "icon": "gamecontroller", "group": "anc", "trigger": "button", "steps": [{"send": "5A 00 07 00 2B 6C 01 01 01 3C 91"}]},
              {"name": "Normal", "group": "anc", "trigger": "button", "steps": [{"send": "5A 00 07 00 2B 6C 01 01 00 6D C2"}]}
            """),
        ])
        // How they went: the first plugin worked, a button of the second failed, and a button just clicked shows its mark
        model.loadPreview(commandOutcomes: [devices[1].address: ["com.example.wh1000#0": .OK, "com.example.other#1": .failed]],
                          buttonOutcomes: [AppModel.buttonKey(devices[1].address, "com.example.wh1000#1"): .OK])
        let commandsRecord = DeviceRecord(mode: .automatic, preferredCodec: .ldac, codecs: remote([.ldac, .aac, .sbc]), commands: [
            HeadsetCommandEntry(name: stress ? "Prioritise sound quality over connection stability" : "Sound quality mode", channel: 0,
                                hex: "5A 00 06 00 2B A2 01 01 01 B5 EF"),
            HeadsetCommandEntry(name: stress ? "Equaliser: bass boost, for planes and trains" : "Bass boost", trigger: .button, channel: 0,
                                hex: "5A 00 07 00 2B 49 01 01 02 FF 3C 91"),
            HeadsetCommandEntry(name: "", trigger: .streamStart, channel: 16, hex: "5A 0", enabled: false),
        ], reconnectAfterConnect: true, plugins: ["com.example.wh1000", "com.example.other"])
        records[devices[1].address] = commandsRecord
        model.devices.loadPreview(devices: devices, records: records)
        let history: [Double] = (0..<60).map { (i: Int) -> Double in
            let wave: Double = 60 * sin(Double(i) / 4)
            let jitter: Double = Double(i % 7) * 6
            return 900 + wave + jitter
        }

        // Scene 1: streaming LDAC at 96k
        model.settings.activeDevice = devices[1].address
        let ldac = CodecConfiguration(codec: .ldac, element: Data(), sampleRate: 96_000, bitsPerSample: 24, nominalKbps: 990,
                                      summary: "", parameters: nil)
        model.loadPreview(status: .streaming, configuration: ldac, battery: 80, history: history, driver: .current)
        render(MenuContentView(), model: model, name: "\(language)-menu-ldac", directory: directory)

        // Scene 2: aptX, the higher codec unused because of the sample rate
        model.settings.activeDevice = devices[0].address
        let aptx = CodecConfiguration(codec: .aptX, element: Data(), sampleRate: 44_100, bitsPerSample: 16, nominalKbps: 352.8,
                                      summary: "", parameters: nil)
        model.loadPreview(status: .streaming, configuration: aptx, battery: 35, history: history.map { $0 * 0.39 }, driver: .current,
                          fallback: (.aptXHD, .unsupportedRate), remoteControlBlocked: true, wifiOn24GHz: true)
        render(MenuContentView(), model: model, name: "\(language)-menu-aptx", directory: directory)

        // Scene 3: first use; first-run notice not accepted, driver not installed, no headphones chosen
        model.settings.activeDevice = nil
        model.settings.acceptedNotice = 0
        model.loadPreview(status: .stopped, configuration: nil, battery: -1, history: [], driver: .missing, output: output)
        render(MenuContentView(), model: model, name: "\(language)-menu-setup", directory: directory)
        render(WelcomeView(), model: model, name: "\(language)-welcome", directory: directory, width: 500, height: 520)
        model.settings.acceptedNotice = WelcomeView.noticeVersion

        // Scene 4: AirPods left to macOS, battery from the system (left earbud, right earbud, charging case)
        model.settings.activeDevice = devices[2].address
        model.loadPreview(status: .system, configuration: nil, battery: -1, history: [], driver: .current)
        render(MenuContentView(), model: model, name: "\(language)-menu-system", directory: directory)

        // Scene 5: headphones not answering (powered off or connected to another device)
        model.settings.activeDevice = devices[1].address
        model.loadPreview(status: .waitingHeadset, configuration: nil, battery: -1, history: [], driver: .current)
        render(MenuContentView(), model: model, name: "\(language)-menu-waiting", directory: directory)

        // Scene 6: headphones busy with a phone, the user retries
        model.loadPreview(status: .busy, configuration: nil, battery: -1, history: [], driver: .current)
        render(MenuContentView(), model: model, name: "\(language)-menu-busy", directory: directory)

        // Scene 7: waiting for the headphones to connect by themselves, Connect offered
        model.loadPreview(status: .standby, configuration: nil, battery: -1, history: [], driver: .current)
        render(MenuContentView(), model: model, name: "\(language)-menu-standby", directory: directory)

        // Scene 8: the last attempt failed, the user retries
        model.loadPreview(status: .failed, configuration: nil, battery: -1, history: [], driver: .current)
        render(MenuContentView(), model: model, name: "\(language)-menu-failed", directory: directory)


        // Plugin scenes: a format 3 plugin with six controls (a choice and a toggle the headphones can be asked for, a write-only
        // toggle, a slider, a remembered stepper, an action) and two critical automatic commands, switched on for the WH-1000XM5
        let controlsPlugin = Data("""
            {"format": 3, "requires": ["controls", "frames", "toggle", "choice", "slider", "stepper", "action", "query", "importance", "linkReady", "checksum.crc16-xmodem"],
             "id": "com.example.anc", "version": "1.0.0", "name": "WH-1000X controls", "author": "Example",
             "description": "Noise control, low latency, bass and ambient level in the menu.",
             "match": [{"name": "*WH-1000X*"}],
             "frames": {"hw": {"layout": "5A {len:u16be} 00 {body} {crc:crc16-xmodem}"}},
             "controls": [
              {"id": "anc", "type": "choice", "name": "\(stress ? "Noise control and ambient sound mode" : "Noise control")", "icon": "ear", "provides": "example.anc",
               "options": [{"value": "anc", "label": "\(stress ? "Noise cancelling (adaptive)" : "Noise cancelling")", "bytes": "01"}, {"value": "aware", "label": "Ambient", "bytes": "02"}, {"value": "off", "label": "Off", "bytes": "00"}],
               "set": {"frame": "hw", "body": "2B 04 01 01 {bytes}", "ack": {"match": "5A ?? ?? 00 2B 04 *", "timeout": 1}},
               "query": {"frame": "hw", "body": "2B 2A 01 00", "reply": {"match": "5A ?? ?? 00 2B 2A *", "timeout": 1, "field": {"offset": 8, "type": "u8"}}}},
              {"id": "low-latency", "type": "toggle", "name": "\(stress ? "Low latency mode for games and video calls" : "Low latency mode")", "icon": "gamecontroller", "on": "01", "off": "00",
               "set": {"frame": "hw", "body": "2B 6C 01 01 {bytes}"}, "sync": "writeOnly"},
              {"id": "bass", "type": "slider", "name": "Bass", "min": -6, "max": 6, "step": 1, "unit": "dB", "encode": {"type": "i8"},
               "set": {"frame": "hw", "body": "2B 49 01 01 {value}", "ack": {"match": "5A ?? ?? 00 2B 49 *", "timeout": 1}}},
              {"id": "level", "type": "stepper", "name": "Ambient level", "min": 0, "max": 10, "step": 1, "unit": "", "encode": {"type": "u8"},
               "set": {"frame": "hw", "body": "2B 06 01 01 {value}"}, "sync": "writeOnly", "remember": "device"},
              {"id": "wear", "type": "toggle", "name": "Pause when taken off", "on": "01", "off": "00",
               "set": {"frame": "hw", "body": "2B 08 01 01 {bytes}", "ack": {"match": "5A ?? ?? 00 2B 08 *", "timeout": 1}},
               "query": {"frame": "hw", "body": "2B 09 01 00", "reply": {"match": "5A ?? ?? 00 2B 09 *", "timeout": 1, "field": {"offset": 8, "type": "u8"}}}},
              {"id": "find", "type": "action", "name": "Play a sound", "icon": "speaker.wave.2", "confirm": "The earbuds play a loud tone.",
               "steps": [{"send": {"frame": "hw", "body": "01 0D 01 00"}}]}
             ],
             "commands": [
              {"name": "Sound quality mode", "trigger": "beforeCodecSelection", "provides": "example.sound-mode", "importance": "critical",
               "steps": [{"send": "5A 00 06 00 2B A2 01 01 01 B5 EF"}], "success": {"codecOffered": "LDAC"}},
              {"name": "Low latency off", "trigger": "linkReady", "importance": "critical", "set": {"control": "low-latency", "value": "off"}}
             ]}
            """.utf8)
        model.plugins.loadPreview([controlsPlugin], unreadable: ["com.example.future": Data("""
            {"format": 4, "id": "com.example.future", "version": "2.0.0", "name": "Spatial audio", "controls": []}
            """.utf8)])
        var pluginRecord = commandsRecord
        pluginRecord.plugins = ["com.example.anc"]
        var pluginRecords = records
        pluginRecords[devices[1].address] = pluginRecord
        model.devices.loadPreview(devices: devices, records: pluginRecords)
        model.settings.activeDevice = devices[1].address
        model.loadPreview(status: .streaming, configuration: ldac, battery: 80, history: history, driver: .current)
        let unknown = HeadsetControlState.unknown()
        func known(_ value: Any, _ known: HeadsetControlKnown, _ basis: HeadsetControlBasis) -> HeadsetControlState {
            unknown.withKnown(known, value: value, basis: basis, at: 0)
        }
        let normal: [String: HeadsetControlState] = [
            "com.example.anc/anc": known("anc", .confirmed, .query),
            "com.example.anc/low-latency": known("on", .assumed, .sentNoAck),
            "com.example.anc/bass": known(NSNumber(value: 2), .confirmed, .ack),
            "com.example.anc/level": known(NSNumber(value: 4), .assumed, .restored),
            "com.example.anc/wear": known("on", .confirmed, .query),
        ]
        // What ran, for the log in Settings and the diagnostic report
        let ancPlugin = model.plugins.plugin("com.example.anc")
        func entry(_ command: HeadsetCommand?, _ source: PluginLogEntry.Source, _ outcome: HeadsetCommandOutcome, _ failure: HeadsetFailureKind,
                   sent: String, reply: String?, seconds: Double?, ago: Double) -> PluginLogEntry? {
            guard let command else { return nil }
            let report = HeadsetCommandReport(outcome: outcome, failure: failure, detail: failure == .none ? "" : "no answer within 1 s",
                                              sent: HeadsetCommand.data(fromHex: sent), reply: reply.flatMap { HeadsetCommand.data(fromHex: $0) },
                                              attempts: failure == .none ? 1 : 2)
            return PluginLogEntry(date: Date().addingTimeInterval(-ago), address: devices[1].address, command: command, source: source,
                                  duration: seconds, report: report)
        }
        let ancWrite = ancPlugin?.control(withIdentifier: "anc")?.writeCommand(forValue: "anc", error: nil)
        let log = [
            entry(ancPlugin?.commands.first, .automatic(.beforeCodecSelection), .failed, .noReply, sent: "5A 00 06 00 2B A2 01 01 01 B5 EF",
                  reply: nil, seconds: nil, ago: 300),
            entry(ancPlugin?.commands.last, .automatic(.linkReady), .sent, .none, sent: "5A 00 06 00 2B 6C 01 01 00 B4 30", reply: nil,
                  seconds: nil, ago: 290),
            entry(ancWrite, .control, .OK, .none, sent: "5A 00 06 00 2B 04 01 01 01 78 00", reply: "5A 00 05 00 2B 04 01 00 3F 1A",
                  seconds: 0.084, ago: 60),
            entry(ancPlugin?.commands.first, .test, .OK, .none, sent: "5A 00 06 00 2B A2 01 01 01 B5 EF", reply: nil, seconds: 1.21, ago: 20),
        ].compactMap { $0 }

        // Scene 9: plugin controls, five or more of them: the first three and "Show 3 more controls"
        model.loadPreview(controlStates: normal, linkUp: true, log: log)
        render(MenuContentView(), model: model, name: "\(language)-menu-plugin-controls", directory: directory)
        render(HeadsetPluginControlsSection(startsExpanded: true).padding(12), model: model, name: "\(language)-menu-plugin-controls-expanded",
               directory: directory, width: 348)

        // Scene 10: both critical automatic commands failed on this connection: one notice for both, and the dot on the icon
        let monitor = HeadsetHealthMonitor(clock: HeadsetMainQueueClock.shared())
        for command in ancPlugin?.commands ?? [] {
            let failure: HeadsetFailureKind = command.trigger == .beforeCodecSelection ? .successNotMet : .channelRefused
            monitor.record(HeadsetCommandReport(outcome: .failed, failure: failure, detail: "", sent: nil, reply: nil, attempts: 2),
                           of: command, address: devices[1].address)
        }
        model.loadPreview(controlStates: normal, linkUp: true, healthEvents: monitor.events(forAddress: devices[1].address), log: log)
        render(MenuContentView(), model: model, name: "\(language)-menu-plugin-banner", directory: directory)

        // Scene 11: a write-only toggle not known yet, a slider not known, and a write of the choice the headphones refused (back
        // to what they had confirmed, with the reason under it)
        var failed = normal
        failed["com.example.anc/anc"] = known("anc", .confirmed, .query)
            .withError(HeadsetControlError(kind: .nack, at: 1, detail: "the headphones refused the value"))
        failed["com.example.anc/low-latency"] = unknown
        failed["com.example.anc/bass"] = unknown
        model.loadPreview(controlStates: failed, linkUp: true, log: log)
        render(MenuContentView(), model: model, name: "\(language)-menu-plugin-writeonly", directory: directory)

        // Scene 12: the headphones can't be reached: the controls dimmed, with what to do
        model.loadPreview(status: .standby, configuration: nil, battery: -1, history: [], driver: .current)
        model.loadPreview(controlStates: normal, linkUp: false, log: log)
        render(MenuContentView(), model: model, name: "\(language)-menu-plugin-unavailable", directory: directory)

        // Plugins pane (Installed & Activity tabs), one plugin's details (Overview & Activity), and a sample diagnostic report
        model.loadPreview(status: .streaming, configuration: ldac, battery: 80, history: history, driver: .current)
        model.loadPreview(controlStates: normal, linkUp: true, healthEvents: monitor.events(forAddress: devices[1].address), log: log)
        render(PluginsSettingsPane(initialTab: .installed), model: model, name: "\(language)-settings-plugins", directory: directory, width: 560, height: 560, pages: true)
        render(PluginsSettingsPane(initialTab: .activity), model: model, name: "\(language)-settings-plugins-activity", directory: directory, width: 560, height: 560, pages: true)
        render(PluginDetailSheet(pluginID: "com.example.anc", initialTab: .overview), model: model, name: "\(language)-plugin-details", directory: directory, pages: true)
        render(PluginDetailSheet(pluginID: "com.example.anc", initialTab: .activity), model: model, name: "\(language)-plugin-details-activity", directory: directory, pages: true)
        model.prepareEditPluginInStudio("com.example.anc")
        render(PluginStudioWindow(), model: model, name: "\(language)-plugin-studio", directory: directory, width: 1080, height: 700)
        try? Diagnostics.pluginReport(model).write(to: directory.appendingPathComponent("\(language)-plugin-report.md"), atomically: true, encoding: .utf8)
        model.loadPreview(controlStates: [:], linkUp: false)
        model.devices.loadPreview(devices: devices, records: records)

        // Settings panes
        model.settings.activeDevice = devices[0].address
        model.loadPreview(status: .streaming, configuration: aptx, battery: 35, history: history, driver: .current)
        // Settings panes are scrolling Forms: only rows in the visible area are built, and window height is limited to the screen, so no height captures it all (the AAC and SBC sections were once missed),
        // so capture screen by screen while scrolling; from the second screen on, file names get -p2, -p3…
        render(GeneralPane(), model: model, name: "\(language)-settings-general", directory: directory, width: 560, height: 700, pages: true)
        render(CodecsPane(), model: model, name: "\(language)-settings-codecs", directory: directory, width: 560, height: 700, pages: true)
        render(AudioPane(), model: model, name: "\(language)-settings-audio", directory: directory, width: 560, height: 700, pages: true)
        render(DevicesPane(), model: model, name: "\(language)-settings-devices", directory: directory, width: 560, height: 700, pages: true)
        render(AdvancedPane(), model: model, name: "\(language)-settings-advanced", directory: directory, width: 560, height: 700, pages: true)
        // No height for the About pane: the Settings window sizes itself to its ideal height, so capture at the ideal height here too to get the same wrapping and truncation as the real window
        render(AboutPane(), model: model, name: "\(language)-settings-about", directory: directory, width: 560)
        render(NoticesSheet(), model: model, name: "\(language)-notices", directory: directory, width: 680, height: 520)
        render(HeadsetCommandsSheet(device: devices[1], record: commandsRecord), model: model, name: "\(language)-connect-commands",
               directory: directory, pages: true)
        // Sample contents of "Copy Diagnostics" on the About pane
        try? model.diagnostics.write(to: directory.appendingPathComponent("\(language)-diagnostics.txt"), atomically: true, encoding: .utf8)
        // Pairing window: found devices and the pairing status line
        let pairing = PairingModel()
        pairing.loadPreview(found: [
            .init(address: "00-1b-66-aa-bb-cc", name: names[1], isAudio: true, isPaired: false),
            .init(address: "f4-0e-01-12-34-56", name: names[2], isAudio: true, isPaired: true),
            .init(address: "7c-2a-31-98-76-54", name: stress ? "Living Room Smart Speaker with Alexa (Ultra Long Name Edition)" : "Living Room Speaker",
                  isAudio: false, isPaired: false),
        ], state: .pairing("00-1b-66-aa-bb-cc"))
        render(PairingView(pairing: pairing), model: model, name: "\(language)-pairing", directory: directory)
        exit(0)
    }

    @MainActor
    private static func runDemo(model: AppModel) {
        // As in snapshot mode, treat the first-run notice as accepted (demo mode doesn't hook up the first-run notice window)
        model.settings.acceptedNotice = WelcomeView.noticeVersion
        let devices = [
            BluetoothDevice(address: "aa-bb-cc-dd-ee-01", name: "Focal Bathys", isConnected: true, minorClass: 6,
                            battery: BatteryLevels(main: 100)),
            BluetoothDevice(address: "aa-bb-cc-dd-ee-02", name: "WH-1000XM4", isConnected: false, minorClass: 6),
            BluetoothDevice(address: "b0-12-34-56-78-9b", name: "Alexander’s AirPods Pro", isConnected: false, minorClass: 1),
        ]
        func remote(_ ids: [CodecID]) -> [RemoteCodec] {
            ids.map { RemoteCodec(codec: $0, name: CodecInfo.of($0).name, sampleRates: [44100, 48000], element: Data()) }
        }
        model.devices.loadPreview(devices: devices, records: [
            devices[0].address: DeviceRecord(mode: .automatic, preferredCodec: nil, codecs: remote([.aptXHD, .aptX, .aac, .sbc])),
            devices[1].address: DeviceRecord(mode: .automatic, preferredCodec: .ldac, codecs: remote([.ldac, .aac, .sbc])),
        ])
        model.settings.activeDevice = devices[1].address
        let ldac = CodecConfiguration(codec: .ldac, element: Data(), sampleRate: 96_000, bitsPerSample: 24, nominalKbps: 990,
                                      summary: "", parameters: nil)
        let history = (0..<60).map { 900 + 60 * sin(Double($0) / 4) }
        let steps: [(String, () -> Void)] = [
            ("connecting", { model.loadPreview(status: .connecting, configuration: nil, battery: -1, history: [], driver: .current) }),
            ("waiting", { model.loadPreview(status: .waitingHeadset, configuration: nil, battery: -1, history: [], driver: .current) }),
            ("streaming", { model.loadPreview(status: .streaming, configuration: ldac, battery: 60, history: history, driver: .current) }),
            ("busy", { model.loadPreview(status: .busy, configuration: nil, battery: -1, history: [], driver: .current) }),
        ]
        var index = 0
        func apply() {
            steps[index].1()
            print("demo \(Date().timeIntervalSince1970) \(steps[index].0)")
            fflush(stdout)
        }
        if CommandLine.arguments.contains("--demo-window") {
            // --demo-codec <codec ID> (e.g. aac, sbc): stream with this codec instead (to verify each codec's bitrate menu); LDAC by default
            let arguments = CommandLine.arguments
            if let i = arguments.firstIndex(of: "--demo-codec"), i + 1 < arguments.count {
                let codec = CodecID(rawValue: arguments[i + 1])
                let configuration = CodecConfiguration(codec: codec, element: Data(), sampleRate: 48_000, bitsPerSample: codec == .aac ? 0 : 16,
                                                       nominalKbps: 320, summary: "", parameters: nil)
                model.devices.loadPreview(devices: devices, records: [
                    devices[1].address: DeviceRecord(mode: .automatic, preferredCodec: nil, codecs: remote([codec, .aac, .sbc])),
                ])
                model.loadPreview(status: .streaming, configuration: configuration, battery: 60, history: history, driver: .current)
            } else {
                index = 2
                apply()
            }
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 348, height: 600), styleMask: [.titled, .closable],
                                  backing: .buffered, defer: false)
            window.title = "Blue Bloom Demo"
            window.center()
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MenuContentView().environment(model))
            if let i = CommandLine.arguments.firstIndex(of: "--demo-appearance"), i + 1 < CommandLine.arguments.count {
                window.appearance = NSAppearance(named: CommandLine.arguments[i + 1] == "dark" ? .darkAqua : .aqua)
            }
            window.makeKeyAndOrderFront(nil)
            // Like the real menu bar panel, start with nothing focused (otherwise the first device row shows a focus ring)
            window.makeFirstResponder(nil)
            NSApp.activate(ignoringOtherApps: true)
            demoWindow = window
            return
        }
        apply()
        Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { _ in
            MainActor.assumeIsolated {
                index = (index + 1) % steps.count
                apply()
            }
        }
    }

    @MainActor
    private static func render<V: View>(_ view: V, model: AppModel, name: String, directory: URL, width: CGFloat? = nil,
                                        height: CGFloat? = nil, pages: Bool = false) {
        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            let root = view
                .environment(model)
                .frame(width: width, height: height)
                .background(Color(nsColor: .windowBackgroundColor))
            let hosting = NSHostingView(rootView: root)
            hosting.appearance = NSAppearance(named: appearance)
            let size = hosting.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = hosting
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            func capture(_ fileName: String) {
                guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return }
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(fileName))
            }
            capture("\(name)-\(suffix).png")
            guard pages, let scroll = firstScrollView(in: hosting), let document = scroll.documentView else { continue }
            let visible = scroll.contentView.bounds.height
            var page = 2
            var offset = visible * 0.8
            while offset < document.frame.height - visible * 0.2, page <= 6 {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: min(offset, document.frame.height - visible)))
                scroll.reflectScrolledClipView(scroll.contentView)
                hosting.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                capture("\(name)-p\(page)-\(suffix).png")
                offset += visible * 0.8
                page += 1
            }
        }
    }

    private static func firstScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for subview in view.subviews {
            if let found = firstScrollView(in: subview) { return found }
        }
        return nil
    }
}
