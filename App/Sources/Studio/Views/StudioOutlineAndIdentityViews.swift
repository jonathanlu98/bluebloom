// Left 150 pt outline sidebar, Identity & Match editor, and Capabilities editor for Plugin Studio.
import BlueBloomEngine
import SwiftUI

// MARK: - 150 pt Left Outline Sidebar

struct StudioOutlineSidebar: View {
    @Bindable var document: PluginStudioDocument

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                outlineItem(
                    title: String(localized: "Identity & Match"),
                    symbol: "tag",
                    selected: document.selection == .identity,
                    hasError: hasDiagnostic(scopes: ["root", "match"])
                ) {
                    document.selection = .identity
                }

                // Frames
                VStack(alignment: .leading, spacing: 2) {
                    sectionHeader(title: "Frames", canAdd: document.draft.format >= 3 && document.draft.frames.count < Int(HeadsetPluginMaxFrames)) {
                        document.addFrame()
                    }
                    if document.draft.frames.isEmpty {
                        emptyHint("No frames")
                    } else {
                        ForEach(document.draft.frames) { frame in
                            outlineItem(
                                title: frame.name.isEmpty ? String(localized: "Untitled") : frame.name,
                                symbol: "square.stack.3d.up",
                                selected: document.selection == .frame(frame.id),
                                hasError: hasFrameDiagnostic(frame.name)
                            ) {
                                document.selection = .frame(frame.id)
                            }
                            .contextMenu {
                                Button("Delete", role: .destructive) { document.removeFrame(frame.id) }
                            }
                        }
                    }
                }

                // Controls
                VStack(alignment: .leading, spacing: 2) {
                    sectionHeader(title: "Controls", canAdd: document.draft.format >= 3 && document.draft.controls.count < Int(HeadsetPluginMaxControls)) {
                        document.addControl(kind: .toggle)
                    }
                    if document.draft.controls.isEmpty {
                        emptyHint("No controls")
                    } else {
                        ForEach(Array(document.draft.controls.enumerated()), id: \.element.uid) { idx, control in
                            let label = control.name.primaryText()
                            outlineItem(
                                title: label.isEmpty ? (control.id.isEmpty ? String(localized: "Untitled") : control.id) : label,
                                symbol: symbolForControlKind(control.kind),
                                selected: document.selection == .control(control.uid),
                                hasError: hasControlDiagnostic(id: control.id, index: idx)
                            ) {
                                document.selection = .control(control.uid)
                            }
                            .contextMenu {
                                Button("Delete", role: .destructive) { document.removeControl(control.uid) }
                            }
                        }
                    }
                }

                // Commands
                VStack(alignment: .leading, spacing: 2) {
                    sectionHeader(title: "Commands", canAdd: document.draft.commands.count < Int(HeadsetCommandMaxPerPlugin)) {
                        document.addCommand()
                    }
                    if document.draft.commands.isEmpty {
                        emptyHint("No commands")
                    } else {
                        ForEach(Array(document.draft.commands.enumerated()), id: \.element.id) { idx, command in
                            let label = command.name?.primaryText() ?? ""
                            outlineItem(
                                title: label.isEmpty ? PluginText.trigger(command.trigger) : label,
                                symbol: command.trigger == .button ? "hand.tap" : "bolt",
                                selected: document.selection == .command(command.id),
                                hasError: hasCommandDiagnostic(index: idx)
                            ) {
                                document.selection = .command(command.id)
                            }
                            .contextMenu {
                                Button("Delete", role: .destructive) { document.removeCommand(command.id) }
                            }
                        }
                    }
                }

                // Capabilities
                outlineItem(
                    title: String(localized: "Capabilities"),
                    symbol: "checkmark.seal",
                    selected: document.selection == .capabilities,
                    hasError: hasDiagnostic(scopes: ["requires"]),
                    hasWarning: !document.missingRequires.isEmpty
                ) {
                    document.selection = .capabilities
                }
            }
            .padding(10)
        }
        .frame(width: 150)
        .background(Color.primary.opacity(0.025))
    }

    private func sectionHeader(title: LocalizedStringKey, canAdd: Bool, onAdd: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer()
            if canAdd {
                Button(action: onAdd) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 2)
    }

    private func emptyHint(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
    }

    private func outlineItem(
        title: String,
        symbol: String,
        selected: Bool,
        hasError: Bool,
        hasWarning: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .frame(width: 14)
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                Text(verbatim: title)
                    .font(.system(size: 12, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                if hasError {
                    Circle().fill(.red).frame(width: 6, height: 6)
                } else if hasWarning {
                    Circle().fill(.orange).frame(width: 6, height: 6)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.13) : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func symbolForControlKind(_ kind: HeadsetControlKind) -> String {
        switch kind {
        case .toggle: return "switch.2"
        case .choice: return "rectangle.split.3x1"
        case .slider: return "slider.horizontal.3"
        case .stepper: return "plusminus"
        case .action: return "play.circle"
        @unknown default: return "circle"
        }
    }

    private func hasDiagnostic(scopes: [String]) -> Bool {
        document.errorDiagnostics.contains { scopes.contains($0.scope) }
    }

    private func hasFrameDiagnostic(_ name: String) -> Bool {
        document.errorDiagnostics.contains { $0.scope == "frame" && ($0.itemIdentifier == name || $0.itemIdentifier == nil) }
    }

    private func hasControlDiagnostic(id: String, index: Int) -> Bool {
        document.errorDiagnostics.contains {
            $0.scope == "control" && ($0.itemIdentifier == id || Int($0.itemIndex) == index)
        }
    }

    private func hasCommandDiagnostic(index: Int) -> Bool {
        document.errorDiagnostics.contains { $0.scope == "command" && Int($0.itemIndex) == index }
    }
}

// MARK: - Identity & Match Editor

struct StudioIdentityEditor: View {
    @Bindable var document: PluginStudioDocument
    @State private var showAdvanced = false

    private var advancedCount: Int {
        var count = 0
        if document.draft.format != 3 { count += 1 }
        if !document.draft.minAppVersion.isEmpty { count += 1 }
        if !document.draft.author.isEmpty { count += 1 }
        if !document.draft.homepage.isEmpty { count += 1 }
        if document.draft.transport != nil { count += 1 }
        return count
    }

    var body: some View {
        Form {
            Section {
                LocalizedTextFieldRow(label: "Name", prompt: "Headphones plugin name", value: $document.draft.name) {
                    document.draftDidChange()
                }
                TextField(text: Binding(
                    get: { document.draft.id },
                    set: { document.draft.id = $0; document.draftDidChange() }
                ), prompt: Text(verbatim: "com.example.my-headphones")) {
                    Text("Identifier")
                }
                .font(.body.monospaced())

                TextField(text: Binding(
                    get: { document.draft.version },
                    set: { document.draft.version = $0; document.draftDidChange() }
                ), prompt: Text(verbatim: "1.0.0")) {
                    Text("Version")
                }
                .font(.body.monospaced())

                OptionalLocalizedTextFieldRow(label: "Description", prompt: "What this plugin does", value: $document.draft.description) {
                    document.draftDidChange()
                }
            } header: {
                Text("Identity")
            }

            Section {
                if document.draft.matches.isEmpty {
                    Text("No match rules. Blue Bloom will ask before enabling on any headphones.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(document.draft.matches) { rule in
                    let ruleID = rule.id
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            TextField(text: matchBinding(ruleID, \.namePattern), prompt: Text(verbatim: "*WH-1000X*")) {
                                Text("Name pattern")
                            }
                            Button(role: .destructive) {
                                document.draft.matches.removeAll { $0.id == ruleID }
                                document.draftDidChange()
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                        }
                        HStack(spacing: 8) {
                            TextField(text: matchBinding(ruleID, \.vendorIdHex), prompt: Text(verbatim: "0x054C")) {
                                Text("Vendor ID")
                            }
                            .font(.caption.monospaced())

                            TextField(text: matchBinding(ruleID, \.productIdHex), prompt: Text(verbatim: "0x0D58")) {
                                Text("Product ID")
                            }
                            .font(.caption.monospaced())
                        }
                    }
                    .padding(.vertical, 2)
                }
                Button {
                    document.draft.matches.append(MatchRuleDraft(namePattern: "*"))
                    document.draftDidChange()
                } label: {
                    Label("Add Match Rule", systemImage: "plus")
                }
            } header: {
                Text("Headphone Match")
            } footer: {
                Text("Rules are OR'd; fields inside one rule are AND'd. Use * or ? wildcards in the name.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                DisclosureGroup(isExpanded: $showAdvanced) {
                    Picker("Format", selection: Binding(
                        get: { document.draft.format },
                        set: { document.draft.format = $0; document.draftDidChange() }
                    )) {
                        Text(verbatim: "Format 3").tag(3)
                        Text(verbatim: "Format 2").tag(2)
                    }
                    TextField(text: Binding(
                        get: { document.draft.minAppVersion },
                        set: { document.draft.minAppVersion = $0; document.draftDidChange() }
                    ), prompt: Text(verbatim: "1.2.0")) {
                        Text("Minimum app version")
                    }
                    .font(.body.monospaced())

                    TextField(text: Binding(
                        get: { document.draft.author },
                        set: { document.draft.author = $0; document.draftDidChange() }
                    ), prompt: Text("Optional")) {
                        Text("Author")
                    }
                    TextField(text: Binding(
                        get: { document.draft.homepage },
                        set: { document.draft.homepage = $0; document.draftDidChange() }
                    ), prompt: Text(verbatim: "https://example.com")) {
                        Text("Homepage")
                    }
                    TransportEditorView(
                        title: "Default transport",
                        transport: Binding(
                            get: { document.draft.transport },
                            set: { document.draft.transport = $0 }
                        ),
                        onChange: { document.draftDidChange() }
                    )
                } label: {
                    AdvancedDisclosureHeader(title: "Advanced Protocol Options", configuredCount: advancedCount)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func matchBinding(_ id: UUID, _ keyPath: WritableKeyPath<MatchRuleDraft, String>) -> Binding<String> {
        Binding(
            get: { document.draft.matches.first(where: { $0.id == id })?[keyPath: keyPath] ?? "" },
            set: { newVal in
                guard let idx = document.draft.matches.firstIndex(where: { $0.id == id }) else { return }
                document.draft.matches[idx][keyPath: keyPath] = newVal
                document.draftDidChange()
            }
        )
    }
}

// MARK: - Capabilities Editor

struct StudioCapabilitiesEditor: View {
    @Bindable var document: PluginStudioDocument

    private var usedCapabilities: [String] {
        document.compiledPlugin?.usedCapabilities ?? []
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { document.autoManageRequires },
                    set: { on in
                        document.autoManageRequires = on
                        if on { document.syncRequiresToUsedCapabilities() }
                    }
                )) {
                    Text("Automatically manage required capabilities")
                    Text("Keeps \"requires\" in sync with the Format 3 features used by this plugin.")
                }
                .disabled(document.draft.format < 3)

                if !document.missingRequires.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Missing capabilities")
                                .fontWeight(.medium)
                            Text(verbatim: document.missingRequires.joined(separator: ", "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Add Missing") {
                            document.applyMissingRequires()
                        }
                    }
                }

                if !document.redundantRequires.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Unused capabilities declared")
                                .fontWeight(.medium)
                            Text(verbatim: document.redundantRequires.joined(separator: ", "))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Sync Now") {
                            document.syncRequiresToUsedCapabilities()
                        }
                    }
                }
            } header: {
                Text("Capabilities")
            }

            Section {
                let known = HeadsetPlugin.knownCapabilities()
                let usedSet = Set(usedCapabilities)
                ForEach(known, id: \.self) { cap in
                    HStack {
                        Toggle(isOn: Binding(
                            get: { document.draft.requires.contains(cap) },
                            set: { on in
                                document.autoManageRequires = false
                                if on {
                                    if !document.draft.requires.contains(cap) { document.draft.requires.append(cap) }
                                } else {
                                    document.draft.requires.removeAll { $0 == cap }
                                }
                                document.draft.hadExplicitRequires = !document.draft.requires.isEmpty
                                document.draftDidChange()
                            }
                        )) {
                            Text(verbatim: cap)
                                .font(.system(size: 12, design: .monospaced))
                        }
                        .disabled(document.draft.format < 3)
                        Spacer()
                        if usedSet.contains(cap) {
                            Text("Used")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.green.opacity(0.12)))
                        }
                    }
                }
            } header: {
                Text("Known Capabilities")
            }
        }
        .formStyle(.grouped)
    }
}
