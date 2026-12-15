// Settings › Plugins: native [ Installed | Activity ] split separating plugin management from execution logs.
// Rows support native drag reordering (.onMove), single-line metadata with subtle amber conflict/failure hints, a direct
// toggle for the current headphones, and a chevron to open PluginDetailSheet (low-frequency actions live in contextMenu).
import AppKit
import BlueBloomEngine
import SwiftUI
import UniformTypeIdentifiers

struct PluginsSettingsPane: View {
    enum Tab: Hashable {
        case installed
        case activity
    }

    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var tab: Tab
    @State private var pendingInstall: PendingInstall?
    @State private var pendingMismatch: PendingMismatch?
    @State private var fileError: String?
    @State private var detail: PluginReference?
    @State private var pendingRemoval: String?
    @State private var editingLegacyDevice: BluetoothDevice?
    @State private var dropTargeted = false

    init(initialTab: Tab = .installed) {
        _tab = State(initialValue: initialTab)
    }

    struct PendingInstall {
        var plugin: HeadsetPlugin
        var data: Data
        var details: String
        // The current headphones, when the plugin is made for them and not on yet: it is switched on for them
        var device: BluetoothDevice?
    }

    struct PendingMismatch {
        var plugin: HeadsetPlugin
        var device: BluetoothDevice
    }

    struct PluginReference: Identifiable {
        let id: String
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $tab) {
                Text("Installed").tag(Tab.installed)
                Text("Activity").tag(Tab.activity)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 220)
            .padding(.top, 12)
            .padding(.bottom, 4)

            Form {
                if tab == .installed {
                    installedSections
                } else {
                    Section {
                        PluginExecutionLogView(entries: model.allLogEntries, showsPlugin: true, limit: 50) {
                            Diagnostics.pluginReport(model)
                        }
                    } header: {
                        Text("Recent Activity")
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(height: 520)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                DispatchQueue.main.async { open(url) }
            }
            return true
        }
        .sheet(item: $detail) { reference in
            PluginDetailSheet(pluginID: reference.id)
        }
        .sheet(item: $editingLegacyDevice) { device in
            HeadsetCommandsSheet(device: device, record: model.devices.record(device.address))
        }
        .alert(Text("Install “\(pendingInstall?.plugin.name ?? "")”?"), isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } })) {
            Button("Install") { install() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: installMessage)
        }
        .alert(Text("Use “\(pendingMismatch?.plugin.name ?? "")” with these headphones?"),
               isPresented: Binding(get: { pendingMismatch != nil }, set: { if !$0 { pendingMismatch = nil } })) {
            Button("Use Anyway") {
                if let mismatch = pendingMismatch {
                    model.setPlugin(mismatch.plugin.identifier, enabled: true, for: mismatch.device.address)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This plugin is made for other headphones. Its commands may mean something else to these.")
        }
        .alert(Text("This plugin can't be installed"), isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("OK") {}
        } message: {
            Text(verbatim: fileError ?? "")
        }
        .alert(Text("Remove “\(removalName)”?"), isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })) {
            Button("Remove", role: .destructive) {
                if let id = pendingRemoval { model.removePlugin(id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will be removed for all headphones.")
        }
    }

    @ViewBuilder
    private var installedSections: some View {
        Section {
            if model.plugins.plugins.isEmpty {
                Text("No plugins installed. Drop a .bbplugin file here, or choose one.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                List {
                    ForEach(model.plugins.plugins, id: \.identifier) { plugin in
                        pluginRow(plugin)
                    }
                    .onMove { from, to in
                        model.movePlugins(fromOffsets: from, toOffset: to)
                    }
                }
                .frame(height: CGFloat(model.plugins.plugins.count) * 46)
                .scrollDisabled(true)
            }
        } header: {
            HStack(spacing: 8) {
                Text("Plugins")
                Spacer()
                Button("Install Plugin…") { chooseFile() }
                Menu("New Plugin…") {
                    Button("Quick Command") { openStudioWithTemplate(.quickCommand) }
                    Button("Blank Plugin") { openStudioWithTemplate(.blank) }
                    Divider()
                    Button("Toggle & Levels") { openStudioWithTemplate(.toggleAndLevels) }
                    Button("Slider & Frame Template") { openStudioWithTemplate(.sliderAndFrame) }
                }
                .fixedSize()
            }
        } footer: {
            Text("Drag to reorder priority. Drop a .bbplugin file here to install. Plugins are data, not code: only install plugins from a source you trust.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }

        if !model.plugins.unreadablePlugins.isEmpty {
            Section {
                ForEach(model.plugins.unreadablePlugins) { item in
                    unreadableRow(item)
                }
            } header: {
                Text("Can't Be Used")
            }
        }

        // One-time migration banner for devices that still have legacy hand-written commands
        if let legacy = legacyCommandsDevice {
            let count = model.devices.record(legacy.address).commands.count
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: legacy.name).fontWeight(.medium)
                            Text("\(String(count)) custom commands")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Button("Edit…") { editingLegacyDevice = legacy }
                            .fixedSize()
                    }
                    Button {
                        if model.prepareLegacyMigrationInStudio(device: legacy) {
                            openStudioWindow()
                        }
                    } label: {
                        Label("Migrate legacy commands to Plugin Studio…", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
            } header: {
                Text("Legacy Commands")
            }
        }
    }

    private var legacyCommandsDevice: BluetoothDevice? {
        if let active = model.activeDevice, !model.devices.record(active.address).commands.isEmpty {
            return active
        }
        return model.devices.devices.first { !model.devices.record($0.address).commands.isEmpty }
    }

    private var removalName: String {
        guard let id = pendingRemoval else { return "" }
        return model.plugins.plugin(id)?.name ?? id
    }

    private var installMessage: String {
        guard let pending = pendingInstall else { return "" }
        guard let device = pending.device else { return pending.details }
        let name = device.name
        return pending.details + "\n\n" + String(localized: "It will be used with “\(name)”, which it is made for.")
    }

    // Minimal plugin row: drag handle, name + single-line metadata (with amber hint for overlap/failure), direct toggle
    // for the current headphones, and chevron to open details
    @ViewBuilder
    private func pluginRow(_ plugin: HeadsetPlugin) -> some View {
        let active = model.activeDevice
        let onForActive = active.map { model.devices.record($0.address).plugins.contains(plugin.identifier) } ?? false
        let fitsActive = active.flatMap { model.pluginFits(plugin, device: $0) }
        let listed = model.plugins.plugins.map(\.identifier)
        let overlap = model.plugins.overlap(plugin)
        let lastFailed = model.logEntries(plugin: plugin.identifier).last?.outcome == .failed

        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            Button {
                detail = PluginReference(id: plugin.identifier)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: plugin.name)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 4) {
                        Text(verbatim: rowMetadata(plugin))
                            .foregroundStyle(.secondary)
                        if let overlap {
                            let other = overlap.winner.name
                            Text(verbatim: "· " + String(localized: "Overlaps “\(other)”"))
                                .foregroundStyle(.orange)
                        } else if lastFailed {
                            Text(verbatim: "· " + String(localized: "Last run failed"))
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let active {
                Toggle(isOn: Binding(
                    get: { onForActive },
                    set: { on in
                        if on, fitsActive == false {
                            pendingMismatch = PendingMismatch(plugin: plugin, device: active)
                        } else {
                            model.setPlugin(plugin.identifier, enabled: on, for: active.address)
                        }
                    }
                )) {
                    Text(verbatim: plugin.name)
                }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(Text("Use with “\(active.name)”"))
            }

            Button {
                detail = PluginReference(id: plugin.identifier)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 14, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("Details…"))
            .accessibilityLabel(Text("Details…"))
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Details…") { detail = PluginReference(id: plugin.identifier) }
            Button("Edit in Studio…") {
                if model.prepareEditPluginInStudio(plugin.identifier) {
                    openStudioWindow()
                }
            }
            Button("Duplicate…") {
                if model.prepareEditPluginInStudio(plugin.identifier, duplicate: true) {
                    openStudioWindow()
                }
            }
            Divider()
            Button("Move Up") { model.movePlugin(plugin.identifier, up: true) }
                .disabled(listed.first == plugin.identifier)
            Button("Move Down") { model.movePlugin(plugin.identifier, up: false) }
                .disabled(listed.last == plugin.identifier)
            Divider()
            Button("Remove…", role: .destructive) { pendingRemoval = plugin.identifier }
        }
    }

    private func rowMetadata(_ plugin: HeadsetPlugin) -> String {
        var parts: [String] = []
        if !plugin.version.isEmpty { parts.append(plugin.version) }
        if !plugin.controls.isEmpty {
            let n = String(plugin.controls.count)
            parts.append(plugin.controls.count == 1 ? String(localized: "\(n) control") : String(localized: "\(n) controls"))
        }
        if !plugin.commands.isEmpty {
            let n = String(plugin.commands.count)
            parts.append(plugin.commands.count == 1 ? String(localized: "\(n) command") : String(localized: "\(n) commands"))
        }
        return parts.joined(separator: " · ")
    }

    // A stored file this version cannot read: why, and that a newer Blue Bloom may read it
    private func unreadableRow(_ item: PluginStore.UnreadablePlugin) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.id).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(verbatim: item.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if item.needsNewerApp {
                    Text("Made for a newer version of Blue Bloom.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                Button("Open in Studio…") {
                    if model.prepareUnreadablePluginInStudio(item.id) {
                        openStudioWindow()
                    }
                }
                .fixedSize()
                Button("Remove") { pendingRemoval = item.id }
                    .fixedSize()
            }
        }
    }

    private func openStudioWithTemplate(_ template: PluginStudioTemplate) {
        if model.prepareNewPluginInStudio(template) {
            openStudioWindow()
        }
    }

    private func openStudioWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "plugin-studio")
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: PluginStore.fileExtension, conformingTo: .json), .json].compactMap { $0 }
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            open(url)
        }
    }

    // A file chosen or dropped: read it and ask, or say why it can't be installed
    private func open(_ url: URL) {
        guard [PluginStore.fileExtension, "json"].contains(url.pathExtension.lowercased()) else {
            fileError = String(localized: "Plugins are .bbplugin or .json files.")
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            BBLogMessage("Plugin file unreadable: \(error.localizedDescription)")
            fileError = String(localized: "The file can't be read or is larger than 1 MB.")
            return
        }
        guard data.count <= PluginStore.maxFileBytes else {
            BBLogMessage("Plugin file refused: \(data.count) bytes is over the limit")
            fileError = String(localized: "The file can't be read or is larger than 1 MB.")
            return
        }
        switch PluginStore.read(data) {
        case .failure(let error):
            BBLogMessage("Plugin file refused: \(error.message)")
            fileError = error.message
        case .success(let plugin):
            var device: BluetoothDevice?
            if let current = model.activeDevice, model.pluginFits(plugin, device: current) == true,
               !model.devices.record(current.address).plugins.contains(plugin.identifier) {
                device = current
            }
            pendingInstall = PendingInstall(plugin: plugin, data: data, details: model.plugins.installDetails(plugin), device: device)
        }
    }

    private func install() {
        guard let pending = pendingInstall else { return }
        switch model.installPlugin(pending.data) {
        case .success(let installed):
            if let device = pending.device { model.setPlugin(installed.identifier, enabled: true, for: device.address) }
        case .failure(let error):
            fileError = error.message
        }
        pendingInstall = nil
    }
}
