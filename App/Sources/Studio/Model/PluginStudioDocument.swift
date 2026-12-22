// State machine and offline dry-run controller for the Plugin Studio window.
// Coordinates bidirectional Visual <-> JSON editing, debounced HeadsetPluginDryRun validation/compilation/simulation,
// Mock RX reply testing, and safe JSON-to-Visual error blocking.
import BlueBloomEngine
import Foundation

enum StudioEditorMode: Hashable {
    case visual
    case json
}

enum StudioStageTab: Hashable {
    case preview
    case dryRun
}

enum StudioSelection: Hashable {
    case identity
    case frame(UUID)
    case control(UUID)
    case command(UUID)
    case capabilities
}

enum MockRXTarget: Hashable, Identifiable {
    case commandStep(commandID: String, stepIndex: Int, title: String)
    case controlAck(controlID: String, title: String)
    case controlQuery(controlID: String, title: String)
    case controlActionStep(controlID: String, stepIndex: Int, title: String)

    var id: String {
        switch self {
        case .commandStep(let cid, let idx, _): return "cmd|\(cid)|\(idx)"
        case .controlAck(let cid, _): return "ctl-ack|\(cid)"
        case .controlQuery(let cid, _): return "ctl-query|\(cid)"
        case .controlActionStep(let cid, let idx, _): return "ctl-act|\(cid)|\(idx)"
        }
    }

    var title: String {
        switch self {
        case .commandStep(_, _, let t), .controlAck(_, let t), .controlQuery(_, let t), .controlActionStep(_, _, let t):
            return t
        }
    }
}

@MainActor
@Observable
final class PluginStudioDocument {
    // MARK: - Draft & Source

    var draft: PluginDraft
    var sourceText: String
    var mode: StudioEditorMode = .visual
    var selection: StudioSelection = .identity
    var stageTab: StudioStageTab = .preview

    private(set) var lastValidDraft: PluginDraft
    private(set) var hasVisualBaseline: Bool = true
    private(set) var baselineSourceText: String
    private(set) var jsonSyncError: PluginDraftParseError?
    var autoManageRequires: Bool = true

    // Non-nil when editing an installed plugin in place
    var editingInstalledID: String?
    // Non-nil when opened from legacy DeviceRecord.commands migration
    var legacyMigrationAddress: String?
    var legacyMigrationDeviceName: String?
    var clearLegacyAfterInstall: Bool = true

    // Editor line-jump request (id changes on every click so SwiftUI updates NSTextView)
    var scrollToLineRequest: (id: UUID, line: Int)?

    // MARK: - Engine Dry Run Outputs

    private(set) var inspection: HeadsetDryRunInspection?
    private(set) var compilation: HeadsetDryRunCompilation?
    private(set) var simulation: HeadsetDryRunSimulation?

    // MARK: - Dry Run Simulation Inputs

    var mockDeviceName: String = "WH-1000XM5" { didSet { refreshSimulation() } }
    var mockVendorIDHex: String = "" { didSet { refreshSimulation() } }
    var mockProductIDHex: String = "" { didSet { refreshSimulation() } }
    var mockOfferedCodecs: Set<String> = ["AAC", "SBC"] { didSet { refreshSimulation() } }
    var mockCodecInUse: String = "AAC" { didSet { refreshSimulation() } }
    var mockThroughBlueBloom: Bool = true { didSet { refreshSimulation() } }
    var mockSimulatedMTU: UInt16 = 330 {
        didSet {
            preview.simulatedMTU = mockSimulatedMTU
            refreshCompilation()
        }
    }
    var mockSequence: UInt8 = 0 {
        didSet {
            preview.sequence = mockSequence
            refreshCompilation()
        }
    }
    var mockSampleNumericValues: [String: Double] = [:] { didSet { refreshCompilation() } }

    // MARK: - Mock RX Tester

    var mockRXTarget: MockRXTarget? { didSet { evaluateMockRX() } }
    var mockRXHex: String = "" { didSet { evaluateMockRX() } }
    private(set) var mockRXResult: HeadsetDryRunReplyResult?

    // MARK: - Preview Model

    let preview = PluginStudioPreviewModel()

    // Context injected from AppModel so Dry Run checks real installed plugin overlaps and Duplicate avoids ID collisions
    @ObservationIgnored var installedPluginsProvider: () -> [HeadsetPlugin] = { [] }
    @ObservationIgnored var existingPluginIDsProvider: () -> Set<String> = { [] }
    @ObservationIgnored var ownCommandsProvider: () -> [HeadsetCommand] = { [] }
    @ObservationIgnored private var validationWorkItem: DispatchWorkItem?
    @ObservationIgnored private var suppressSync = false

    struct MTUChoice: Hashable {
        let value: UInt16

        var localizedLabel: String {
            if value == 0 {
                return String(localized: "No limit")
            }
            let bytes = String(value)
            return String(localized: "\(bytes) B")
        }
    }

    static let codecChoices = ["LDAC", "LHDC V5", "aptX HD", "aptX", "AAC", "SBC"]
    static let mtuChoices: [MTUChoice] = [
        MTUChoice(value: 0),
        MTUChoice(value: 127),
        MTUChoice(value: 330),
        MTUChoice(value: 672),
    ]

    init() {
        let initial = PluginDraftTemplates.make(.quickCommand)
        let serialized = PluginDraftSerializer.serialize(initial)
        self.draft = initial
        self.lastValidDraft = initial
        self.sourceText = serialized
        self.baselineSourceText = serialized
        runValidationNow()
        self.baselineSourceText = self.sourceText
    }

    // MARK: - Computed Properties

    var isDirty: Bool { sourceText != baselineSourceText }

    func markClean() {
        baselineSourceText = sourceText
    }

    var compiledPlugin: HeadsetPlugin? { inspection?.plugin }

    var isValid: Bool { inspection?.valid == true && compiledPlugin != nil }

    var errorDiagnostics: [HeadsetDryRunDiagnostic] {
        (inspection?.diagnostics ?? []).filter { $0.severity == .error }
    }

    var warningDiagnostics: [HeadsetDryRunDiagnostic] {
        (inspection?.diagnostics ?? []).filter { $0.severity == .warning }
    }

    var missingRequires: [String] { inspection?.missingRequires ?? [] }
    var redundantRequires: [String] { inspection?.redundantRequires ?? [] }

    var activeData: Data { Data(sourceText.utf8) }

    var displayTitle: String {
        if let name = compiledPlugin?.name, !name.isEmpty { return name }
        let draftName = draft.name.primaryText()
        if !draftName.isEmpty { return draftName }
        return editingInstalledID ?? String(localized: "Untitled Plugin")
    }

    var highlightedErrorLine: Int? {
        if let err = jsonSyncError { return err.line }
        if let diag = errorDiagnostics.first(where: { $0.line > 0 }) {
            return Int(diag.line)
        }
        return nil
    }

    var availableRXTargets: [MockRXTarget] {
        guard let plugin = compiledPlugin else { return [] }
        var targets: [MockRXTarget] = []
        for control in plugin.controls {
            if control.query != nil {
                targets.append(.controlQuery(
                    controlID: control.identifier,
                    title: String(localized: "\(control.name) · Query")
                ))
            }
            if control.write?.ackPattern != nil || control.write?.nackPattern != nil {
                targets.append(.controlAck(
                    controlID: control.identifier,
                    title: String(localized: "\(control.name) · Write ACK")
                ))
            }
            if control.kind == .action {
                for (idx, step) in control.actionSteps.enumerated() where step.kind == .expect {
                    let stepNumber = String(idx + 1)
                    targets.append(.controlActionStep(
                        controlID: control.identifier,
                        stepIndex: idx,
                        title: String(localized: "\(control.name) · Step \(stepNumber)")
                    ))
                }
            }
        }
        for cmd in plugin.commands {
            let base = cmd.name.isEmpty ? PluginText.trigger(cmd.trigger) : cmd.name
            for (idx, step) in cmd.steps.enumerated() where step.kind == .expect {
                let stepNumber = String(idx + 1)
                targets.append(.commandStep(
                    commandID: cmd.identifier,
                    stepIndex: idx,
                    title: String(localized: "\(base) · Step \(stepNumber)")
                ))
            }
        }
        return targets
    }

    func expectedRXPattern(for target: MockRXTarget?) -> String? {
        guard let plugin = compiledPlugin, let target else { return nil }
        switch target {
        case .commandStep(let cmdID, let stepIdx, _):
            guard let cmd = plugin.commands.first(where: { $0.identifier == cmdID }),
                  stepIdx >= 0, stepIdx < cmd.steps.count else { return nil }
            return cmd.steps[stepIdx].pattern
        case .controlAck(let cid, _):
            return plugin.control(withIdentifier: cid)?.write?.ackPattern
        case .controlQuery(let cid, _):
            return plugin.control(withIdentifier: cid)?.query?.replyPattern
        case .controlActionStep(let cid, let stepIdx, _):
            guard let ctl = plugin.control(withIdentifier: cid),
                  stepIdx >= 0, stepIdx < ctl.actionSteps.count else { return nil }
            return ctl.actionSteps[stepIdx].pattern
        }
    }

    // MARK: - Loading Workflows

    func loadTemplate(_ template: PluginStudioTemplate, deviceName: String? = nil) {
        let fresh = PluginDraftTemplates.make(template)
        editingInstalledID = nil
        legacyMigrationAddress = nil
        legacyMigrationDeviceName = nil
        autoManageRequires = true
        applyLoadedDraft(fresh, startInJSON: false)
        if let deviceName, !deviceName.isEmpty {
            mockDeviceName = deviceName
        }
    }

    func loadInstalled(data: Data, pluginID: String, duplicate: Bool, startInJSON: Bool = false) {
        editingInstalledID = duplicate ? nil : pluginID
        legacyMigrationAddress = nil
        legacyMigrationDeviceName = nil
        let rawText = String(data: data, encoding: .utf8) ?? ""

        switch PluginDraftParser.parse(rawText) {
        case .success(var parsed):
            if duplicate {
                parsed.id = makeDuplicateID(parsed.id)
                let orig = parsed.name.primaryText()
                if !orig.isEmpty {
                    parsed.name.setPrimaryText("\(orig) Copy")
                }
            }
            let text = duplicate ? PluginDraftSerializer.serialize(parsed) : rawText
            let inspect = HeadsetPluginDryRun.inspect(Data(text.utf8), languages: nil, appVersion: PluginStore.appVersion)
            let usedSet = Set(inspect.plugin?.usedCapabilities ?? [])
            let declaredSet = Set(parsed.requires)
            autoManageRequires = parsed.format >= 3 && (duplicate || usedSet == declaredSet)
            suppressSync = true
            draft = parsed
            lastValidDraft = parsed
            hasVisualBaseline = true
            sourceText = text
            jsonSyncError = nil
            mode = startInJSON ? .json : .visual
            selection = .identity
            suppressSync = false
            runValidationNow()
            baselineSourceText = sourceText
        case .failure(let err):
            // Damaged or forward-incompatible file: open straight in JSON mode without losing a single byte.
            // Reset draft/lastValidDraft so a previously opened plugin can never leak into this session.
            var emptyDraft = PluginDraft()
            emptyDraft.id = pluginID
            emptyDraft.name = .plain("")
            autoManageRequires = false
            suppressSync = true
            draft = emptyDraft
            lastValidDraft = emptyDraft
            hasVisualBaseline = false
            sourceText = rawText
            jsonSyncError = err
            mode = .json
            selection = .identity
            suppressSync = false
            runValidationNow()
            baselineSourceText = sourceText
            if err.line > 0 {
                scrollToLineRequest = (UUID(), err.line)
            }
        }
    }

    func loadLegacyMigration(device: BluetoothDevice, record: DeviceRecord) {
        let rawEntries = record.commands.map {
            (name: $0.name, trigger: $0.trigger, channel: $0.channel, hex: $0.hex, wait: $0.wait, enabled: $0.enabled)
        }
        let fresh = PluginDraftTemplates.fromLegacyCommands(
            deviceName: device.name,
            commands: rawEntries,
            reconnectAfterConnect: record.reconnectAfterConnect
        )
        editingInstalledID = nil
        legacyMigrationAddress = device.address
        legacyMigrationDeviceName = device.name
        clearLegacyAfterInstall = true
        autoManageRequires = true
        mockDeviceName = device.name
        applyLoadedDraft(fresh, startInJSON: false)
    }

    private func applyLoadedDraft(_ loaded: PluginDraft, startInJSON: Bool) {
        suppressSync = true
        draft = loaded
        lastValidDraft = loaded
        hasVisualBaseline = true
        sourceText = PluginDraftSerializer.serialize(loaded)
        jsonSyncError = nil
        mode = startInJSON ? .json : .visual
        selection = .identity
        suppressSync = false
        runValidationNow()
        baselineSourceText = sourceText
    }

    private func makeDuplicateID(_ base: String) -> String {
        var existing = existingPluginIDsProvider()
        if existing.isEmpty {
            existing = Set(installedPluginsProvider().map(\.identifier))
        }
        return PluginDraft.makeDuplicateID(from: base, existingIDs: existing)
    }

    // MARK: - Bidirectional Visual <-> JSON Sync

    func draftDidChange() {
        guard !suppressSync else { return }
        sourceText = PluginDraftSerializer.serialize(draft)
        lastValidDraft = draft
        jsonSyncError = nil
        scheduleValidation()
    }

    func sourceTextDidChange(_ newText: String) {
        guard !suppressSync else { return }
        guard newText != sourceText else { return }
        sourceText = newText
        if jsonSyncError != nil {
            if case .success = PluginDraftParser.parse(newText) {
                jsonSyncError = nil
            }
        }
        scheduleValidation()
    }

    func switchMode(to target: StudioEditorMode) {
        guard target != mode else { return }
        switch target {
        case .json:
            mode = .json
            jsonSyncError = nil
        case .visual:
            switch PluginDraftParser.parse(sourceText) {
            case .success(let parsed):
                suppressSync = true
                draft = parsed
                lastValidDraft = parsed
                hasVisualBaseline = true
                jsonSyncError = nil
                mode = .visual
                normalizeSelection()
                suppressSync = false
                runValidationNow()
            case .failure(let err):
                // Block switch back to Visual so user never loses hand-edited JSON
                jsonSyncError = err
                scrollToLineRequest = (UUID(), err.line)
            }
        }
    }

    func discardJSONChangesAndReturnToVisual() {
        guard hasVisualBaseline else { return }
        suppressSync = true
        draft = lastValidDraft
        sourceText = PluginDraftSerializer.serialize(lastValidDraft)
        jsonSyncError = nil
        mode = .visual
        normalizeSelection()
        suppressSync = false
        runValidationNow()
    }

    func jumpToLine(_ line: Int) {
        guard line > 0 else { return }
        if mode != .json { mode = .json }
        scrollToLineRequest = (UUID(), line)
    }

    func navigateToDiagnostic(_ diagnostic: HeadsetDryRunDiagnostic) {
        if mode == .json || diagnostic.scope == "json" {
            if diagnostic.line > 0 {
                jumpToLine(Int(diagnostic.line))
            }
            return
        }
        switch diagnostic.scope {
        case "frame":
            if let name = diagnostic.itemIdentifier,
               let frame = draft.frames.first(where: { $0.name == name }) {
                selection = .frame(frame.id)
            } else if let first = draft.frames.first {
                selection = .frame(first.id)
            }
        case "control":
            if let cid = diagnostic.itemIdentifier,
               let ctl = draft.controls.first(where: { $0.id == cid }) {
                selection = .control(ctl.uid)
            } else if diagnostic.itemIndex >= 0 && diagnostic.itemIndex < draft.controls.count {
                selection = .control(draft.controls[Int(diagnostic.itemIndex)].uid)
            }
        case "command":
            if diagnostic.itemIndex >= 0 && diagnostic.itemIndex < draft.commands.count {
                selection = .command(draft.commands[Int(diagnostic.itemIndex)].id)
            }
        case "requires":
            selection = .capabilities
        default:
            selection = .identity
        }
    }

    // MARK: - Requires Management

    func applyMissingRequires() {
        guard let plugin = compiledPlugin, draft.format >= 3 else { return }
        if mode == .json {
            switch PluginDraftParser.parse(sourceText) {
            case .success(var parsed):
                for cap in missingRequires where !parsed.requires.contains(cap) {
                    parsed.requires.append(cap)
                }
                parsed.hadExplicitRequires = true
                suppressSync = true
                draft = parsed
                lastValidDraft = parsed
                hasVisualBaseline = true
                sourceText = PluginDraftSerializer.serialize(parsed)
                suppressSync = false
                runValidationNow()
            case .failure(let err):
                jsonSyncError = err
                scrollToLineRequest = (UUID(), err.line)
            }
            return
        }
        for cap in plugin.usedCapabilities where !draft.requires.contains(cap) {
            draft.requires.append(cap)
        }
        draft.hadExplicitRequires = true
        draftDidChange()
        runValidationNow()
    }

    func syncRequiresToUsedCapabilities() {
        guard let plugin = compiledPlugin else { return }
        let target = draft.format >= 3 ? plugin.usedCapabilities : []
        if PluginDraft.needsRequiresSync(declared: draft.requires, hadExplicitRequires: draft.hadExplicitRequires, used: target) {
            suppressSync = true
            draft.requires = target
            draft.hadExplicitRequires = !target.isEmpty
            sourceText = PluginDraftSerializer.serialize(draft)
            lastValidDraft = draft
            suppressSync = false
            runValidationNow()
        }
    }

    // MARK: - Outline Mutations

    @discardableResult
    func addFrame() -> UUID? {
        guard draft.frames.count < Int(HeadsetPluginMaxFrames) else { return nil }
        let base = "frame"
        var name = base
        var n = 2
        while draft.frames.contains(where: { $0.name == name }) {
            name = "\(base)\(n)"
            n += 1
        }
        let item = FrameTemplateDraft(name: name, layout: "5A {len:u16be} 00 {body} {crc:crc16-xmodem}", lenCovers: .rest, crcFrom: 0)
        draft.frames.append(item)
        selection = .frame(item.id)
        draftDidChange()
        return item.id
    }

    func removeFrame(_ id: UUID) {
        draft.frames.removeAll { $0.id == id }
        normalizeSelection()
        draftDidChange()
    }

    @discardableResult
    func addControl(kind: HeadsetControlKind = .toggle) -> UUID? {
        guard draft.controls.count < Int(HeadsetPluginMaxControls) else { return nil }
        let base = HeadsetControl.name(of: kind)
        var cid = base
        var n = 2
        while draft.controls.contains(where: { $0.id == cid }) {
            cid = "\(base)-\(n)"
            n += 1
        }
        let defaultFrame = draft.frames.first?.name ?? ""
        var control = ControlDraft(id: cid, kind: kind, name: .plain(defaultControlTitle(kind)))
        switch kind {
        case .toggle:
            control.options = [
                ControlOptionDraft(value: "off", label: nil, bytesHex: "00"),
                ControlOptionDraft(value: "on", label: nil, bytesHex: "01"),
            ]
            control.usesToggleShorthand = true
            control.write = ControlWriteDraft(frameName: defaultFrame, body: "01 {bytes}", ack: nil)
            control.sync = .writeOnly
        case .choice:
            control.options = [
                ControlOptionDraft(value: "mode-a", label: .plain("Mode A"), bytesHex: "01"),
                ControlOptionDraft(value: "mode-b", label: .plain("Mode B"), bytesHex: "02"),
            ]
            control.usesToggleShorthand = false
            control.write = ControlWriteDraft(frameName: defaultFrame, body: "01 {bytes}", ack: nil)
            control.sync = .writeOnly
        case .slider, .stepper:
            control.min = 0
            control.max = 10
            control.step = 1
            control.encode = ValueEncodingDraft(type: .u8)
            control.write = ControlWriteDraft(frameName: defaultFrame, body: "01 {value}", ack: nil)
            control.sync = .writeOnly
        case .action:
            control.write = nil
            control.query = nil
            control.sync = nil
            if !defaultFrame.isEmpty {
                control.actionSteps = [CommandStepDraft(kind: .sendFrame(frameName: defaultFrame, body: "01 00", extraKeys: ExtraKeyList()))]
            } else {
                control.actionSteps = [CommandStepDraft(kind: .sendHex("01 00"))]
            }
        @unknown default:
            break
        }
        draft.controls.append(control)
        selection = .control(control.uid)
        draftDidChange()
        return control.uid
    }

    func removeControl(_ uid: UUID) {
        draft.controls.removeAll { $0.uid == uid }
        normalizeSelection()
        draftDidChange()
    }

    @discardableResult
    func addCommand() -> UUID? {
        guard draft.commands.count < Int(HeadsetCommandMaxPerPlugin) else { return nil }
        let cmd = CommandDraft(
            name: .plain("New Command"),
            trigger: .beforeCodecSelection,
            body: .steps([CommandStepDraft(kind: .sendHex("5A 00 06"))])
        )
        draft.commands.append(cmd)
        selection = .command(cmd.id)
        draftDidChange()
        return cmd.id
    }

    func removeCommand(_ id: UUID) {
        draft.commands.removeAll { $0.id == id }
        normalizeSelection()
        draftDidChange()
    }

    private func defaultControlTitle(_ kind: HeadsetControlKind) -> String {
        switch kind {
        case .toggle: return "New Switch"
        case .choice: return "New Choice"
        case .slider: return "New Slider"
        case .stepper: return "New Stepper"
        case .action: return "New Action"
        @unknown default: return "New Control"
        }
    }

    private func normalizeSelection() {
        switch selection {
        case .identity, .capabilities: break
        case .frame(let id):
            if !draft.frames.contains(where: { $0.id == id }) { selection = .identity }
        case .control(let uid):
            if !draft.controls.contains(where: { $0.uid == uid }) { selection = .identity }
        case .command(let id):
            if !draft.commands.contains(where: { $0.id == id }) { selection = .identity }
        }
    }

    // MARK: - Debounced Validation & Dry Run

    func scheduleValidation() {
        validationWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.runValidationNow()
            }
        }
        validationWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    func runValidationNow() {
        validationWorkItem?.cancel()
        validationWorkItem = nil

        var inspect = HeadsetPluginDryRun.inspect(activeData, languages: nil, appVersion: PluginStore.appVersion)

        // Auto-sync "requires" in Visual mode when autoManageRequires is enabled
        if autoManageRequires, mode == .visual, let plugin = inspect.plugin, draft.format >= 3 {
            let used = plugin.usedCapabilities
            if PluginDraft.needsRequiresSync(declared: draft.requires, hadExplicitRequires: draft.hadExplicitRequires, used: used) {
                suppressSync = true
                draft.requires = used
                draft.hadExplicitRequires = !used.isEmpty
                sourceText = PluginDraftSerializer.serialize(draft)
                lastValidDraft = draft
                suppressSync = false
                inspect = HeadsetPluginDryRun.inspect(activeData, languages: nil, appVersion: PluginStore.appVersion)
            }
        }

        inspection = inspect
        preview.sync(plugin: inspect.plugin)
        refreshCompilation()
        refreshSimulation()
        syncDefaultMockRXTarget()
        evaluateMockRX()
    }

    func refreshCompilation() {
        guard let plugin = compiledPlugin else {
            compilation = nil
            return
        }
        let samples = mockSampleNumericValues.mapValues { NSNumber(value: $0) }
        compilation = HeadsetPluginDryRun.compile(
            plugin,
            sequence: mockSequence,
            simulatedMTU: mockSimulatedMTU,
            sampleNumericValues: samples.isEmpty ? nil : samples
        )
    }

    func refreshSimulation() {
        guard let plugin = compiledPlugin else {
            simulation = nil
            return
        }
        let state = HeadsetState()
        state.offeredCodecs = Self.codecChoices.filter { mockOfferedCodecs.contains($0) }
        state.codecInUse = mockCodecInUse.isEmpty ? nil : mockCodecInUse
        state.throughBlueBloom = mockThroughBlueBloom

        simulation = HeadsetPluginDryRun.simulate(
            plugin,
            in: state,
            vendorID: parseHex16(mockVendorIDHex),
            productID: parseHex16(mockProductIDHex),
            deviceName: mockDeviceName,
            ownCommands: ownCommandsProvider(),
            otherPlugins: installedPluginsProvider(),
            insertAt: -1
        )
    }

    private func syncDefaultMockRXTarget() {
        let targets = availableRXTargets
        if let current = mockRXTarget, let kept = targets.first(where: { $0.id == current.id }) {
            mockRXTarget = kept
            return
        }
        mockRXTarget = targets.first
    }

    func evaluateMockRX() {
        guard let plugin = compiledPlugin, let target = mockRXTarget,
              !mockRXHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            mockRXResult = nil
            return
        }
        switch target {
        case .commandStep(let cmdID, let stepIdx, _):
            guard let cmd = plugin.commands.first(where: { $0.identifier == cmdID }) else {
                mockRXResult = nil
                return
            }
            mockRXResult = HeadsetPluginDryRun.testReply(mockRXHex, for: cmd, stepIndex: UInt(stepIdx))
        case .controlAck(let cid, _):
            guard let ctl = plugin.control(withIdentifier: cid) else {
                mockRXResult = nil
                return
            }
            mockRXResult = HeadsetPluginDryRun.testReply(mockRXHex, for: ctl, mode: .ack)
        case .controlQuery(let cid, _):
            guard let ctl = plugin.control(withIdentifier: cid) else {
                mockRXResult = nil
                return
            }
            mockRXResult = HeadsetPluginDryRun.testReply(mockRXHex, for: ctl, mode: .query)
        case .controlActionStep(let cid, let stepIdx, _):
            guard let ctl = plugin.control(withIdentifier: cid) else {
                mockRXResult = nil
                return
            }
            mockRXResult = HeadsetPluginDryRun.testReply(mockRXHex, for: ctl, actionStepIndex: UInt(stepIdx))
        }
    }

    private func parseHex16(_ text: String) -> NSNumber? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parsed: UInt16?
        if trimmed.lowercased().hasPrefix("0x") {
            parsed = UInt16(trimmed.dropFirst(2), radix: 16)
        } else {
            parsed = UInt16(trimmed, radix: 10) ?? UInt16(trimmed, radix: 16)
        }
        return parsed.map { NSNumber(value: $0) }
    }
}
