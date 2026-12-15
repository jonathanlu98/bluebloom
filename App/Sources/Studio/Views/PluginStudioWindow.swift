// Independent resizable 3-column Plugin Studio window (default 1080 x 700 pt, min 960 x 640 pt).
// Top bar: title + validation badge + [ Visual | JSON ] toggle + Export... + Install / Update.
// Left 150 pt outline | Flexible middle editor (Visual or JSONSourceEditor) | Fixed 348 pt [ Preview | Dry Run ] stage.
import AppKit
import BlueBloomEngine
import SwiftUI
import UniformTypeIdentifiers

struct PluginStudioWindow: View {
    @Environment(AppModel.self) private var model
    @State private var exportError: String?
    @State private var installError: String?
    @State private var installNotice: String?

    private var document: PluginStudioDocument { model.studioDocument }

    var body: some View {
        @Bindable var doc = model.studioDocument
        VStack(spacing: 0) {
            topBar(doc)
            Divider()

            if let deviceName = doc.legacyMigrationDeviceName {
                legacyMigrationBanner(doc, deviceName: deviceName)
                Divider()
            }

            HStack(spacing: 0) {
                if doc.mode == .visual {
                    StudioOutlineSidebar(document: doc)
                    Divider()
                }

                // Middle editing area + diagnostics strip
                VStack(spacing: 0) {
                    if let syncErr = doc.jsonSyncError {
                        jsonSyncErrorBanner(doc, error: syncErr)
                        Divider()
                    } else if doc.mode == .visual, doc.draft.totalExtraKeyCount > 0 {
                        extraKeysNoticeBanner(count: doc.draft.totalExtraKeyCount)
                        Divider()
                    }

                    if doc.mode == .visual {
                        visualEditorBody(doc)
                    } else {
                        JSONSourceEditor(
                            text: Binding(
                                get: { doc.sourceText },
                                set: { doc.sourceTextDidChange($0) }
                            ),
                            highlightedErrorLine: doc.highlightedErrorLine,
                            scrollToLineRequest: doc.scrollToLineRequest,
                            onTextChange: { doc.sourceTextDidChange($0) }
                        )
                    }

                    if !doc.errorDiagnostics.isEmpty || !doc.warningDiagnostics.isEmpty {
                        Divider()
                        diagnosticsDrawer(doc)
                    }
                }
                .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)

                Divider()

                // Fixed 348 pt live stage: [ Preview | Dry Run ]
                VStack(spacing: 0) {
                    Picker("", selection: $doc.stageTab) {
                        Text("Preview").tag(StudioStageTab.preview)
                        Text("Dry Run").tag(StudioStageTab.dryRun)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)

                    Divider()

                    if doc.stageTab == .preview {
                        PluginStudioPreviewView(document: doc)
                    } else {
                        PluginStudioDryRunView(document: doc)
                    }
                }
                .frame(width: 372)
                .background(Color.primary.opacity(0.015))
            }
        }
        .frame(minWidth: 960, minHeight: 640)
        .alert(Text("The file couldn't be saved"), isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK") {}
        } message: {
            Text(verbatim: exportError ?? "")
        }
        .alert(Text("This plugin can't be installed"), isPresented: Binding(get: { installError != nil }, set: { if !$0 { installError = nil } })) {
            Button("OK") {}
        } message: {
            Text(verbatim: installError ?? "")
        }
    }

    // MARK: - Top Bar

    private func topBar(_ doc: PluginStudioDocument) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: doc.displayTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                statusBadge(doc)
            }
            .frame(maxWidth: 320, alignment: .leading)

            Spacer(minLength: 8)

            Picker("", selection: Binding(
                get: { doc.mode },
                set: { doc.switchMode(to: $0) }
            )) {
                Text("Visual").tag(StudioEditorMode.visual)
                Text("JSON").tag(StudioEditorMode.json)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 150)

            Spacer(minLength: 8)

            if let notice = installNotice {
                Text(verbatim: notice)
                    .font(.caption)
                    .foregroundStyle(.green)
                    .transition(.opacity)
            }

            Button("Export…") {
                exportPlugin(doc)
            }
            .disabled(doc.sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            let isUpdating = doc.compiledPlugin.map { model.plugins.plugin($0.identifier) != nil } ?? (doc.editingInstalledID != nil)
            Button(isUpdating ? "Update" : "Install") {
                installPlugin(doc)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!doc.isValid)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.bar)
    }

    @ViewBuilder
    private func statusBadge(_ doc: PluginStudioDocument) -> some View {
        let errors = doc.errorDiagnostics
        if !errors.isEmpty {
            let count = String(errors.count)
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
                Text(errors.count == 1 ? "1 error" : "\(count) errors")
                    .foregroundStyle(.red)
            }
            .font(.caption)
        } else if !doc.missingRequires.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                let count = String(doc.missingRequires.count)
                Text("Missing \(count) capabilities")
                    .foregroundStyle(.orange)
                Button("Add Missing") {
                    doc.applyMissingRequires()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            .font(.caption)
        } else if let plugin = doc.compiledPlugin {
            let fmt = String(plugin.format)
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("Valid · Format \(fmt)")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
        }
    }

    // MARK: - Banners

    private func legacyMigrationBanner(_ doc: PluginStudioDocument, deviceName: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                .foregroundStyle(Color.accentColor)
            Text("Migrating legacy commands from “\(deviceName)” into a Format 3 plugin.")
                .font(.caption)
            Spacer()
            Toggle("Clear legacy commands after install", isOn: Binding(
                get: { doc.clearLegacyAfterInstall },
                set: { doc.clearLegacyAfterInstall = $0 }
            ))
            .toggleStyle(.checkbox)
            .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color.accentColor.opacity(0.08))
    }

    private func jsonSyncErrorBanner(_ doc: PluginStudioDocument, error: PluginDraftParseError) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
            let lineStr = String(error.line)
            let colStr = String(error.column)
            Text("Can't switch to Visual (line \(lineStr), column \(colStr)): \(error.message)")
                .font(.caption)
                .lineLimit(2)
            Spacer()
            Button("Locate Error") {
                doc.jumpToLine(error.line)
            }
            .controlSize(.small)
            if doc.hasVisualBaseline {
                Button("Discard JSON Changes") {
                    doc.discardJSONChangesAndReturnToVisual()
                }
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.red.opacity(0.09))
    }

    private func extraKeysNoticeBanner(count: Int) -> some View {
        let countStr = String(count)
        return HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
            Text("Preserving \(countStr) custom or forward-compatible JSON keys.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(Color.primary.opacity(0.03))
    }

    // MARK: - Visual Body

    @ViewBuilder
    private func visualEditorBody(_ doc: PluginStudioDocument) -> some View {
        switch doc.selection {
        case .identity:
            StudioIdentityEditor(document: doc)
        case .frame(let id):
            StudioFrameEditor(document: doc, frameID: id)
        case .control(let uid):
            StudioControlEditor(document: doc, controlUID: uid)
        case .command(let id):
            StudioCommandEditor(document: doc, commandID: id)
        case .capabilities:
            StudioCapabilitiesEditor(document: doc)
        }
    }

    // MARK: - Clickable Diagnostics Drawer

    private func diagnosticsDrawer(_ doc: PluginStudioDocument) -> some View {
        let items = doc.errorDiagnostics + doc.warningDiagnostics
        return ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, diag in
                    Button {
                        doc.navigateToDiagnostic(diag)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Image(systemName: diag.severity == .error ? "xmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(diag.severity == .error ? .red : .orange)
                            if diag.line > 0 {
                                Text(verbatim: "L\(diag.line):\(diag.column)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(verbatim: diag.message)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: 110)
        .background(Color.primary.opacity(0.025))
    }

    // MARK: - Export & Install

    private func exportPlugin(_ doc: PluginStudioDocument) {
        doc.runValidationNow()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: PluginStore.fileExtension, conformingTo: .json) ?? .json]
        let suggested = (doc.compiledPlugin?.identifier ?? doc.draft.id)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(suggested.isEmpty ? "plugin" : suggested).\(PluginStore.fileExtension)"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                try doc.activeData.write(to: url, options: .atomic)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                exportError = error.localizedDescription
            }
        }
    }

    private func installPlugin(_ doc: PluginStudioDocument) {
        // Flush any pending 150ms debounced validation before reading activeData / compiledPlugin
        doc.runValidationNow()
        guard doc.isValid, let plugin = doc.compiledPlugin else {
            installError = doc.errorDiagnostics.first?.message
                ?? String(localized: "Fix the validation errors before installing this plugin.")
            return
        }
        let data = doc.activeData
        guard data.count <= PluginStore.maxFileBytes else {
            installError = String(localized: "The plugin file is larger than 1 MB.")
            return
        }
        let wasInstalled = model.plugins.plugin(plugin.identifier) != nil
        let result = model.installPluginFromStudio(
            data,
            pluginID: plugin.identifier,
            enableForAddress: doc.legacyMigrationAddress,
            clearLegacyAddress: doc.clearLegacyAfterInstall ? doc.legacyMigrationAddress : nil
        )
        switch result {
        case .failure(let error):
            installError = error.message
        case .success(let installed):
            doc.editingInstalledID = installed.identifier
            doc.legacyMigrationAddress = nil
            doc.legacyMigrationDeviceName = nil
            doc.markClean()
            doc.runValidationNow()

            installNotice = wasInstalled ? String(localized: "Updated") : String(localized: "Installed")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                installNotice = nil
            }
        }
    }
}
