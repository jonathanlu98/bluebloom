import AppKit
import BlueBloomEngine
import SwiftUI
import UniformTypeIdentifiers

// Settings › Devices › Commands › Edit…: the user's own commands for one pair of headphones, bytes written by hand in
// hexadecimal (Engine/HeadsetCommands.h), edited as a copy that Save stores (AppModel.setHeadsetCommands), and exported as a
// plugin file to pass on. Plugins are installed and switched on in Settings › Plugins; this sheet only says how many are on
// and leads there
struct HeadsetCommandsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    let device: BluetoothDevice
    @State private var commands: [HeadsetCommandEntry]
    @State private var reconnectAfter: Bool
    @State private var fileError: String?

    init(device: BluetoothDevice, record: DeviceRecord) {
        self.device = device
        _commands = State(initialValue: record.commands)
        _reconnectAfter = State(initialValue: record.reconnectAfterConnect)
    }

    // A command with text that is not whole bytes cannot be saved: what would be sent must be what is shown
    private var valid: Bool { commands.allSatisfy { $0.payload != nil } }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Text("Bytes that Blue Bloom sends to \(device.name) as written: when it connects them, when playback starts, or from a button in the menu. Some headphones offer their best codec only after such a command, which their phone app normally sends.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    let on = model.devices.record(device.address).plugins.compactMap { model.plugins.plugin($0)?.name }
                    LabeledContent {
                        Button("Manage Plugins…") {
                            model.showPluginSettings()
                            dismiss()
                        }
                    } label: {
                        if on.isEmpty {
                            Text("No plugins on for these headphones")
                        } else {
                            Text(verbatim: on.joined(separator: ", "))
                        }
                    }
                } header: {
                    Text("Plugins")
                }
                ForEach($commands) { $command in
                    Section {
                        TextField(text: $command.name, prompt: Text("Optional")) { Text("Name") }
                        Picker(selection: $command.trigger) {
                            Text("On connecting").tag(HeadsetCommandTrigger.beforeCodecSelection)
                            Text("When playback starts").tag(HeadsetCommandTrigger.streamStart)
                            Text("From a button in the menu").tag(HeadsetCommandTrigger.button)
                        } label: {
                            Text("When")
                        }
                        Picker(selection: $command.channel) {
                            Text("Serial Port service").tag(0)
                            ForEach(1...30, id: \.self) { channel in
                                Text("RFCOMM channel \(channel)").tag(channel)
                            }
                        } label: {
                            Text("Send to")
                        }
                        // The field alone is monospaced, not its label
                        LabeledContent {
                            TextField(text: $command.hex, prompt: Text(verbatim: "5A 00 06 …")) { Text("Data (hex)") }
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .font(.body.monospaced())
                                .autocorrectionDisabled()
                        } label: {
                            Text("Data (hex)")
                        }
                        if !command.hex.isEmpty, command.payload == nil {
                            Text("Enter whole bytes in hexadecimal, such as 5A 00 06.")
                                .font(.callout)
                                .foregroundStyle(.red)
                        }
                        Toggle(isOn: $command.enabled) { Text("Enabled") }
                        Button("Remove Command", role: .destructive) {
                            let id = command.id
                            commands.removeAll { $0.id == id }
                        }
                    } header: {
                        Text("Command \((commands.firstIndex { $0.id == command.id } ?? 0) + 1)")
                    }
                }
                Section {
                    Button("Add Command") { commands.append(HeadsetCommandEntry()) }
                }
                Section {
                    // Only about the user's commands sent on connecting; a plugin says for itself what follows its commands
                    if commands.contains(where: { $0.trigger == .beforeCodecSelection }) {
                        Toggle(isOn: $reconnectAfter) {
                            Text("Reconnect after sending")
                            Text("For headphones that apply a command sent on connecting only to the next connection. Connecting takes a few seconds longer.")
                        }
                    }
                } footer: {
                    Text("Blue Bloom sends these bytes as written and does not check them. Only use commands from a source you trust: a wrong command can change the headphones' settings.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Button("Export…") { exportFile() }
                    .disabled(commands.isEmpty || !valid)
                Button("Open in Plugin Studio…") {
                    var draftRecord = model.devices.record(device.address)
                    draftRecord.commands = commands
                    draftRecord.reconnectAfterConnect = reconnectAfter
                    guard model.prepareLegacyMigrationInStudio(device: device, record: draftRecord) else { return }
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "plugin-studio")
                    dismiss()
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    // The plugins switched on stay as Settings › Plugins has them
                    model.setHeadsetCommands(commands, reconnectAfterConnect: reconnectAfter && commands.contains { $0.trigger == .beforeCodecSelection },
                                             plugins: model.devices.record(device.address).plugins, for: device.address)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
            .padding(12)
        }
        .frame(width: 520, height: 560)
        .alert(Text("The file couldn't be saved"), isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("OK") {}
        } message: {
            Text(verbatim: fileError ?? "")
        }
    }

    // The user's own commands as a plugin file, to pass on: every command shown, on or off. The plugin takes the name it is
    // saved under, never the headphones' (which often carries the owner's name)
    private func exportFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: PluginStore.fileExtension, conformingTo: .json) ?? .json]
        panel.nameFieldStringValue = "Headset commands.\(PluginStore.fileExtension)"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            var record = DeviceRecord()
            record.commands = commands.map { entry in
                var entry = entry
                entry.enabled = true
                return entry
            }
            record.reconnectAfterConnect = reconnectAfter
            let plugin = HeadsetPlugin()
            plugin.identifier = "local.\(UUID().uuidString.lowercased())"
            plugin.version = "1.0.0"
            plugin.name = url.deletingPathExtension().lastPathComponent
            plugin.commands = record.ownCommands
            do {
                try plugin.jsonData().write(to: url, options: .atomic)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                fileError = error.localizedDescription
            }
        }
    }
}
