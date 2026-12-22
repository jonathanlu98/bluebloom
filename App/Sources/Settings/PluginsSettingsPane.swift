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
        .alert(Text("Install “\(pendingInstall?.plugin.name ?? "")”?"),
               isPresented: Binding(get: { pendingInstall != nil }, set: { if !$0 { pendingInstall = nil } }),
               presenting: pendingInstall) { pending in
            Button("Install") { install(pending) }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text(verbatim: installMessage(for: pending))
        }
        .alert(Text("Use “\(pendingMismatch?.plugin.name ?? "")” with these headphones?"),
               isPresented: Binding(get: { pendingMismatch != nil }, set: { if !$0 { pendingMismatch = nil } }),
               presenting: pendingMismatch) { mismatch in
            Button("Use Anyway") {
                model.setPlugin(mismatch.plugin.identifier, enabled: true, for: mismatch.device.address)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This plugin is made for other headphones. Its commands may mean something else to these.")
        }
        .alert(Text("This plugin can't be installed"),
               isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } }),
               presenting: fileError) { _ in
            Button("OK") {}
        } message: { message in
            Text(verbatim: message)
        }
        .alert(Text("Remove “\(removalName)”?"),
               isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
               presenting: pendingRemoval) { id in
            Button("Remove", role: .destructive) {
                model.removePlugin(id)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It will be removed for all headphones.")
        }
    }

    @ViewBuilder
    private var installedSections: some View {
        let failedPlugins = failedPluginIDs
        let listed = listedPluginIDs
        Section {
            if model.plugins.plugins.isEmpty {
                Text("No plugins installed. Drop a .bbplugin file here, or choose one.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                List {
                    ForEach(model.plugins.plugins, id: \.identifier) { plugin in
                        PluginRow(
                            plugin: plugin,
                            listed: listed,
                            lastFailed: failedPlugins.contains(plugin.identifier),
                            onDetails: { detail = PluginReference(id: plugin.identifier) },
                            onRemove: { pendingRemoval = plugin.identifier },
                            onMismatch: { active in pendingMismatch = PendingMismatch(plugin: plugin, device: active) },
                            openStudioWindow: { openStudioWindow() }
                        )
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

    private var listedPluginIDs: [String] { model.plugins.plugins.map(\.identifier) }

    // Latest entry per plugin without flattening and sorting the whole log for every row
    private var failedPluginIDs: Set<String> {
        var latest: [String: PluginLogEntry] = [:]
        for entries in model.executionLog.values {
            for entry in entries where !entry.pluginIdentifier.isEmpty {
                if let current = latest[entry.pluginIdentifier], current.date > entry.date { continue }
                latest[entry.pluginIdentifier] = entry
            }
        }
        return Set(latest.compactMap { $0.value.outcome == .failed ? $0.key : nil })
    }

    private func installMessage(for pending: PendingInstall) -> String {
        guard let device = pending.device else { return pending.details }
        let name = device.name
        return pending.details + "\n\n" + String(localized: "It will be used with “\(name)”, which it is made for.")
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

    private func install(_ pending: PendingInstall) {
        switch model.installPlugin(pending.data) {
        case .success(let installed):
            if let device = pending.device { model.setPlugin(installed.identifier, enabled: true, for: device.address) }
        case .failure(let error):
            fileError = error.message
        }
        pendingInstall = nil
    }
}

// Minimal plugin row: drag handle, name + single-line metadata (with amber hint for overlap/failure), direct toggle
// for the current headphones, and chevron to open details
private struct PluginRow: View {
    @Environment(AppModel.self) private var model
    let plugin: HeadsetPlugin
    let listed: [String]
    let lastFailed: Bool
    let onDetails: () -> Void
    let onRemove: () -> Void
    let onMismatch: (BluetoothDevice) -> Void
    let openStudioWindow: () -> Void

    var body: some View {
        let active = model.activeDevice
        let overlap = model.plugins.overlap(plugin)

        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            Button(action: onDetails) {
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
                    get: { model.devices.record(active.address).plugins.contains(plugin.identifier) },
                    set: { on in
                        if on, model.pluginFits(plugin, device: active) == false {
                            onMismatch(active)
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

            Button(action: onDetails) {
                Image(systemName: "chevron.forward")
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
            Button("Details…") { onDetails() }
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
            Button("Remove…", role: .destructive) { onRemove() }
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
}
