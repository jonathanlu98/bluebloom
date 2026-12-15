// Standalone preview state simulator for Plugin Studio's 348 pt live menu bar stage.
// Zero dependency on AppModel, Bluetooth, or UserDefaults: compiles real TX frames via HeadsetPluginDryRun.
import BlueBloomEngine
import Foundation

@MainActor
@Observable
final class PluginStudioPreviewModel {
    enum StatePreset: String, CaseIterable, Identifiable {
        case confirmed
        case assumed
        case unknown
        case pending
        case failed
        case unavailable

        var id: String { rawValue }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case light
        case dark

        var id: String { rawValue }
    }

    struct TrafficEvent: Identifiable, Equatable {
        let id = UUID()
        let timestamp: Date
        let label: String
        let hex: String
        let byteLength: Int
        let sequenceUsed: UInt8?
        let mtuStatus: HeadsetDryRunMTUStatus
        let detail: String
    }

    var preset: StatePreset = .confirmed {
        didSet { rebuildStates() }
    }
    var assumedBasis: HeadsetControlBasis = .sentNoAck {
        didSet { if preset == .assumed { rebuildStates() } }
    }
    var failureKind: HeadsetFailureKind = .nack {
        didSet { if preset == .failed { rebuildStates() } }
    }
    var unavailableReachable: Bool = false
    var showCriticalBanner: Bool = false {
        didSet { rebuildBanner() }
    }
    var appearance: Appearance = .light

    private(set) var plugin: HeadsetPlugin?
    private(set) var controlStates: [String: HeadsetControlState] = [:]
    private(set) var runningActions: Set<String> = []
    private(set) var actionResults: [String: PluginActionResult] = [:]
    private(set) var runningButtons: Set<String> = []
    private(set) var buttonOutcomes: [String: HeadsetCommandOutcome] = [:]
    private(set) var bannerEvents: [PluginBannerEvent] = []
    private(set) var retryingBannerKeys: Set<String> = []
    private(set) var traffic: [TrafficEvent] = []

    var sequence: UInt8 = 0
    var simulatedMTU: UInt16 = 330

    var available: Bool { preset != .unavailable }
    var reachable: Bool { preset != .unavailable || unavailableReachable }
    var canConnect: Bool { preset == .unavailable && !unavailableReachable }

    var buttonItems: [PluginCommandButtonItem] {
        guard let plugin else { return [] }
        return plugin.commands
            .filter { $0.trigger == .button }
            .map { command in
                PluginCommandButtonItem(
                    command: command,
                    isRunning: runningButtons.contains(command.identifier),
                    outcome: buttonOutcomes[command.identifier]
                )
            }
    }

    func sync(plugin: HeadsetPlugin?) {
        self.plugin = plugin
        runningActions.removeAll()
        actionResults.removeAll()
        runningButtons.removeAll()
        buttonOutcomes.removeAll()
        rebuildStates()
        rebuildBanner()
    }

    func clearTraffic() {
        traffic.removeAll()
    }

    func makeActions() -> PluginControlsActions {
        PluginControlsActions(
            setValue: { [weak self] value, control in self?.handleSetValue(value, for: control) },
            runAction: { [weak self] control in self?.handleRunAction(control) },
            retryControl: { [weak self] control in self?.handleRetryControl(control) },
            clearError: { [weak self] key in self?.clearError(key) },
            clearAllErrors: { [weak self] in self?.clearAllErrors() },
            runButton: { [weak self] command in self?.handleRunButton(command) },
            connect: { [weak self] in self?.preset = .confirmed },
            openSettings: nil,
            retryAllBannerEvents: { [weak self] in self?.handleRetryBanner() },
            dismissAllBannerEvents: { [weak self] in self?.showCriticalBanner = false }
        )
    }

    // MARK: - State Generation

    private func rebuildStates() {
        guard let plugin else {
            controlStates = [:]
            return
        }
        var states: [String: HeadsetControlState] = [:]
        let unknown = HeadsetControlState.unknown()
        for control in plugin.controls where control.hasState {
            let sample = sampleValue(for: control)
            switch preset {
            case .confirmed:
                let basis: HeadsetControlBasis = control.canQuery ? .query : .ack
                states[control.key] = unknown.withKnown(.confirmed, value: sample, basis: basis, at: 0)
            case .assumed:
                states[control.key] = unknown.withKnown(.assumed, value: sample, basis: assumedBasis, at: 0)
            case .unknown:
                states[control.key] = unknown
            case .pending:
                if control.canQuery {
                    states[control.key] = unknown.withPending(.querying, target: nil, since: 0)
                } else {
                    states[control.key] = unknown.withPending(.writing, target: sample, since: 0)
                }
            case .failed:
                let base = control.canQuery
                    ? unknown.withKnown(.confirmed, value: sample, basis: .query, at: 0)
                    : unknown
                let err = HeadsetControlError(kind: failureKind, at: 1, detail: PluginText.reason(failureKind))
                states[control.key] = base.withError(err)
            case .unavailable:
                states[control.key] = unknown.withKnown(.confirmed, value: sample, basis: .query, at: 0)
            }
        }
        controlStates = states
    }

    private func rebuildBanner() {
        guard showCriticalBanner else {
            bannerEvents = []
            return
        }
        let critical = (plugin?.commands ?? []).filter { $0.trigger != .button && $0.importance == .critical }
        if !critical.isEmpty {
            bannerEvents = critical.enumerated().map { idx, cmd in
                PluginBannerEvent(
                    key: "preview|\(cmd.identifier)",
                    name: cmd.name.isEmpty ? HeadsetCommand.name(of: cmd.trigger) : cmd.name,
                    kind: idx == 0 ? .successNotMet : .channelRefused,
                    count: idx == 0 ? 2 : 1
                )
            }
        } else {
            bannerEvents = [
                PluginBannerEvent(
                    key: "preview|sample-critical",
                    name: String(localized: "Sound quality mode"),
                    kind: .noReply,
                    count: 2
                )
            ]
        }
    }

    private func sampleValue(for control: HeadsetControl) -> Any {
        switch control.kind {
        case .toggle:
            return control.option(withValue: "on")?.value ?? control.options.last?.value ?? "on"
        case .choice:
            return control.options.first?.value ?? ""
        case .slider, .stepper:
            let mid = (control.minimum + control.maximum) / 2.0
            return control.normalizedValue(NSNumber(value: mid)) ?? NSNumber(value: control.minimum)
        default:
            return ""
        }
    }

    // MARK: - Interactive Preview Operations

    private func handleSetValue(_ value: Any, for control: HeadsetControl) {
        let key = control.key
        let current = controlStates[key] ?? .unknown()
        var errText: NSString?
        guard let cmd = control.writeCommand(forValue: value, error: &errText) else {
            let err = HeadsetControlError(kind: .pluginInvalid, at: 1, detail: (errText as String?) ?? "Cannot encode value")
            controlStates[key] = current.withError(err)
            return
        }

        let compiled = HeadsetPluginDryRun.compileCommand(cmd, sequence: sequence, simulatedMTU: simulatedMTU)
        recordCompiledSteps(compiled.steps, label: "\(control.name) → \(PluginText.value(value, of: control))")

        controlStates[key] = current.withPending(.writing, target: value, since: Date().timeIntervalSinceReferenceDate).withError(nil)
        let confirms = control.write?.ackPattern != nil || (control.readbackAfterSet && control.canQuery)
        let basis: HeadsetControlBasis = control.write?.ackPattern != nil ? .ack : (control.readbackAfterSet && control.canQuery ? .query : .sentNoAck)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            let now = Date().timeIntervalSinceReferenceDate
            let latest = self.controlStates[key] ?? .unknown()
            self.controlStates[key] = latest
                .withKnown(confirms ? .confirmed : .assumed, value: value, basis: basis, at: now)
                .withPending(.none, target: nil, since: 0)
                .withError(nil)
        }
    }

    private func handleRunAction(_ control: HeadsetControl) {
        let key = control.key
        guard let cmd = control.actionCommand() else { return }
        let compiled = HeadsetPluginDryRun.compileCommand(cmd, sequence: sequence, simulatedMTU: simulatedMTU)
        recordCompiledSteps(compiled.steps, label: control.name)

        runningActions.insert(key)
        let hasExpect = compiled.steps.contains { $0.kind == .expect }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self else { return }
            self.runningActions.remove(key)
            self.actionResults[key] = PluginActionResult(outcome: hasExpect ? .OK : .sent, failure: .none, date: Date())
        }
    }

    private func handleRetryControl(_ control: HeadsetControl) {
        let key = control.key
        clearError(key)
        if control.canQuery, let queryCmd = control.queryCommand() {
            let compiled = HeadsetPluginDryRun.compileCommand(queryCmd, sequence: sequence, simulatedMTU: simulatedMTU)
            recordCompiledSteps(compiled.steps, label: "\(control.name) (query)")
            let sample = controlStates[key]?.value ?? sampleValue(for: control)
            controlStates[key] = (controlStates[key] ?? .unknown()).withPending(.querying, target: nil, since: Date().timeIntervalSinceReferenceDate)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                self.controlStates[key] = HeadsetControlState.unknown()
                    .withKnown(.confirmed, value: sample, basis: .query, at: Date().timeIntervalSinceReferenceDate)
            }
        } else if let value = controlStates[key]?.value ?? Optional(sampleValue(for: control)) {
            handleSetValue(value, for: control)
        }
    }

    private func handleRunButton(_ command: HeadsetCommand) {
        let id = command.identifier
        let compiled = HeadsetPluginDryRun.compileCommand(command, sequence: sequence, simulatedMTU: simulatedMTU)
        let name = command.name.isEmpty ? HeadsetCommand.name(of: command.trigger) : command.name
        recordCompiledSteps(compiled.steps, label: name)

        runningButtons.insert(id)
        let hasExpect = compiled.steps.contains { $0.kind == .expect }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self else { return }
            self.runningButtons.remove(id)
            self.buttonOutcomes[id] = hasExpect ? .OK : .sent
        }
    }

    private func handleRetryBanner() {
        let keys = Set(bannerEvents.map(\.key))
        retryingBannerKeys = keys
        let critical = (plugin?.commands ?? []).filter { $0.trigger != .button && $0.importance == .critical }
        for cmd in critical {
            let compiled = HeadsetPluginDryRun.compileCommand(cmd, sequence: sequence, simulatedMTU: simulatedMTU)
            let name = cmd.name.isEmpty ? HeadsetCommand.name(of: cmd.trigger) : cmd.name
            recordCompiledSteps(compiled.steps, label: "\(name) (retry)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.retryingBannerKeys.removeAll()
            self.showCriticalBanner = false
        }
    }

    private func clearError(_ key: String) {
        if let state = controlStates[key] {
            controlStates[key] = state.withError(nil)
        }
    }

    private func clearAllErrors() {
        for (key, state) in controlStates where state.error != nil {
            controlStates[key] = state.withError(nil)
        }
    }

    private func recordCompiledSteps(_ steps: [HeadsetDryRunCompiledStep], label: String) {
        for step in steps where step.kind == .send {
            if step.usesSequence {
                sequence &+= 1
            }
            let event = TrafficEvent(
                timestamp: Date(),
                label: label,
                hex: step.hex ?? "",
                byteLength: Int(step.byteLength),
                sequenceUsed: step.usesSequence ? step.sequenceUsed : nil,
                mtuStatus: step.mtuStatus,
                detail: step.errorMessage ?? ""
            )
            traffic.insert(event, at: 0)
        }
        if traffic.count > 30 {
            traffic.removeLast(traffic.count - 30)
        }
    }
}
