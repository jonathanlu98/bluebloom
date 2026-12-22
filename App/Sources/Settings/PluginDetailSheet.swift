// Settings › Plugins › Details: [ Overview | Activity ] split for one plugin.
// Overview shows concise metadata with a compact Data-only badge, per-headphone switches, streamlined automatic commands
// (status merged into subtitle + lightweight Run button), and menu controls summary; Activity shows this plugin's log.
import AppKit
import BlueBloomEngine
import SwiftUI

struct PluginDetailSheet: View {
    enum Tab: Hashable {
        case overview
        case activity
    }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    let pluginID: String
    @State private var tab: Tab
    // The headphones whose automatic commands are shown
    @State private var address: String?
    @State private var pendingMismatch: BluetoothDevice?
    @State private var confirmRemoval = false

    init(pluginID: String, initialTab: Tab = .overview) {
        self.pluginID = pluginID
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let plugin = model.plugins.plugin(pluginID) {
                Picker("", selection: $tab) {
                    Text("Overview").tag(Tab.overview)
                    Text("Activity").tag(Tab.activity)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 220)
                .padding(.top, 12)
                .padding(.bottom, 4)

                Form {
                    if tab == .overview {
                        about(plugin)
                        headphones(plugin)
                        automaticCommands(plugin)
                        controls(plugin)
                    } else {
                        Section {
                            PluginExecutionLogView(entries: model.logEntries(plugin: plugin.identifier), limit: 50) {
                                Diagnostics.pluginReport(model, plugin: plugin.identifier)
                            }
                        } header: {
                            Text("Activity")
                        }
                    }
                }
                .formStyle(.grouped)
            } else {
                // Removed meanwhile (from another window, or replaced by a file with another id)
                Text("This plugin is no longer installed.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            HStack {
                Button("Remove Plugin…", role: .destructive) { confirmRemoval = true }
                    .disabled(model.plugins.plugin(pluginID) == nil)
                Spacer()
                if model.plugins.plugin(pluginID) != nil {
                    Button("Duplicate…") {
                        guard model.prepareEditPluginInStudio(pluginID, duplicate: true) else { return }
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "plugin-studio")
                        dismiss()
                    }
                    Button("Edit in Studio…") {
                        guard model.prepareEditPluginInStudio(pluginID) else { return }
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "plugin-studio")
                        dismiss()
                    }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 560, height: 600)
        .onAppear { address = address ?? defaultAddress }
        .alert(Text("Use “\(model.plugins.plugin(pluginID)?.name ?? "")” with these headphones?"),
               isPresented: Binding(get: { pendingMismatch != nil }, set: { if !$0 { pendingMismatch = nil } }),
               presenting: pendingMismatch) { device in
            Button("Use Anyway") {
                model.setPlugin(pluginID, enabled: true, for: device.address)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This plugin is made for other headphones. Its commands may mean something else to these.")
        }
        .alert(Text("Remove “\(model.plugins.plugin(pluginID)?.name ?? "")”?"), isPresented: $confirmRemoval) {
            Button("Remove", role: .destructive) {
                model.removePlugin(pluginID)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will be removed for all headphones.")
        }
    }

    // The current headphones when the plugin is on for them, otherwise the first that use it, otherwise the current ones
    private var defaultAddress: String? {
        let using = model.devices.devices.filter { model.devices.record($0.address).plugins.contains(pluginID) }.map(\.address)
        if let active = model.settings.activeDevice, using.contains(active) { return active }
        return using.first ?? model.settings.activeDevice ?? model.devices.devices.first?.address
    }

    // MARK: Sections

    private func about(_ plugin: HeadsetPlugin) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: plugin.name).font(.headline)
                    Spacer(minLength: 4)
                    Label("Data-only", systemImage: "lock.shield")
                        .labelStyle(.compact)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                        .fixedSize()
                        .help(Text("Data only: this plugin can send the bytes written in it to your headphones and read their answers. It can't run code, read files or reach the network."))
                }
                Text(verbatim: [plugin.version, plugin.author].filter { !$0.isEmpty }.joined(separator: " · "))
                    .foregroundStyle(.secondary)
                if !plugin.summary.isEmpty {
                    Text(verbatim: plugin.summary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
                if let url = URL(string: plugin.homepage), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                    Link(destination: url) { Text(verbatim: plugin.homepage) }
                        .font(.callout)
                }
            }
            if let overlap = model.plugins.overlap(plugin) {
                let other = overlap.winner.name
                Text("Sets the same as “\(other)”, which comes first and wins")
                    .foregroundStyle(.orange)
            }
        }
    }

    // A switch per pair of headphones; one the plugin is not made for asks first
    private func headphones(_ plugin: HeadsetPlugin) -> some View {
        Section {
            if model.devices.devices.isEmpty {
                Text("No paired Bluetooth headphones yet.").foregroundStyle(.secondary)
            }
            ForEach(model.devices.devices) { device in
                let fits = model.pluginFits(plugin, device: device)
                Toggle(isOn: Binding(get: { model.devices.record(device.address).plugins.contains(plugin.identifier) }, set: { on in
                    if on, fits == false {
                        pendingMismatch = device
                    } else {
                        model.setPlugin(plugin.identifier, enabled: on, for: device.address)
                    }
                })) {
                    Text(verbatim: device.name)
                    if fits == false {
                        Text("Made for other headphones").foregroundStyle(.orange)
                    }
                }
            }
        } header: {
            Text("Use With")
        }
    }

    // Each automatic command for the chosen headphones: switch, trigger + last status merged in subtitle, lightweight Run
    @ViewBuilder
    private func automaticCommands(_ plugin: HeadsetPlugin) -> some View {
        let automatic = plugin.commands.filter { $0.trigger != .button }
        if !automatic.isEmpty {
            Section {
                if model.devices.devices.count > 1 {
                    Picker(selection: Binding(get: { address ?? "" }, set: { address = $0 })) {
                        ForEach(model.devices.devices) { device in
                            Text(verbatim: device.name).tag(device.address)
                        }
                    } label: {
                        Text("Headphones")
                    }
                }
                if let address {
                    let on = model.devices.record(address).plugins.contains(plugin.identifier)
                    if !on {
                        Text("This plugin is off for these headphones.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(automatic, id: \.identifier) { command in
                        commandRow(command, address: address)
                    }
                    .disabled(!on)
                }
            } header: {
                Text("Automatic Commands")
            } footer: {
                Text("Switching a command off keeps the rest of the plugin, including its controls. Run executes a command once on headphones connected to this Mac.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func commandRow(_ command: HeadsetCommand, address: String) -> some View {
        let last = model.executionLog[PluginLogEntry.addressKey(address)]?.last { $0.commandIdentifier == command.identifier }
        let failure = address == model.settings.activeDevice ? model.healthEvents.first { $0.target == command.identifier } : nil
        HStack(alignment: .center, spacing: 8) {
            Toggle(isOn: Binding(get: { model.isAutoCommandEnabled(command.identifier, for: address) },
                                 set: { model.setAutoCommand(command.identifier, enabled: $0, for: address) })) {
                HStack(spacing: 6) {
                    Text(verbatim: command.name.isEmpty ? HeadsetCommand.name(of: command.trigger) : command.name)
                    if command.importance == .critical {
                        Text("Critical")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.12)))
                            .fixedSize()
                    }
                }
                commandSubtitle(command, last: last, failure: failure)
            }
            Button {
                model.testCommand(command, on: address)
            } label: {
                if model.testingCommands.contains(command.identifier) {
                    ProgressView().controlSize(.mini)
                } else {
                    Text("Run")
                }
            }
            .controlSize(.small)
            .disabled(!model.canReach(address) || model.testingCommands.contains(command.identifier))
            .help(model.canReach(address) ? Text("Run this command once now") : Text("The headphones aren't connected"))
        }
    }

    @ViewBuilder
    private func commandSubtitle(_ command: HeadsetCommand, last: PluginLogEntry?, failure: HeadsetHealthEvent?) -> some View {
        let trigger = PluginText.trigger(command.trigger)
        if let failure {
            let reason = PluginText.reason(failure.kind)
            let count = String(failure.count)
            Text(verbatim: "\(trigger) · \(reason) (\(count)×)")
                .foregroundStyle(.orange)
        } else if let last {
            let outcome = PluginText.outcome(last.outcome)
            Text(verbatim: "\(trigger) · \(outcome)")
                .foregroundStyle(last.outcome == .failed ? .orange : .secondary)
        } else {
            Text(verbatim: trigger)
        }
    }

    // The controls as the menu shows them, read only: kind, values, and whether the headphones can be asked for the value
    @ViewBuilder
    private func controls(_ plugin: HeadsetPlugin) -> some View {
        let buttons = plugin.commands.filter { $0.trigger == .button }
        if !plugin.controls.isEmpty || !buttons.isEmpty {
            Section {
                ForEach(plugin.controls, id: \.key) { control in
                    LabeledContent {
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(verbatim: values(control))
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(sync(control)).font(.caption).foregroundStyle(.secondary)
                        }
                    } label: {
                        Text(verbatim: control.name)
                        Text(kind(control))
                    }
                }
                ForEach(buttons, id: \.identifier) { command in
                    LabeledContent {
                        Text("Menu button").foregroundStyle(.secondary)
                    } label: {
                        Text(verbatim: command.name)
                    }
                }
            } header: {
                Text("In the Menu")
            }
        }
    }

    private func kind(_ control: HeadsetControl) -> LocalizedStringKey {
        switch control.kind {
        case .toggle: return "Switch"
        case .choice: return "Choice"
        case .slider: return "Slider"
        case .stepper: return "Stepper"
        default: return "Button"
        }
    }

    private func values(_ control: HeadsetControl) -> String {
        switch control.kind {
        case .toggle:
            return control.options.map(PluginToggleControl.label).joined(separator: " / ")
        case .choice:
            return control.options.map(\.label).joined(separator: " / ")
        case .slider, .stepper:
            return control.describeValue(NSNumber(value: control.minimum)) + " – " + control.describeValue(NSNumber(value: control.maximum))
        default:
            return control.confirm.isEmpty ? "" : control.confirm
        }
    }

    private func sync(_ control: HeadsetControl) -> LocalizedStringKey {
        if control.kind == .action { return "Runs once" }
        if control.canQuery { return "Read from the headphones" }
        if control.write?.ackPattern != nil { return "Confirmed when written" }
        return AppModel.remembersValue(control) ? "Write only · remembered" : "Write only"
    }
}
