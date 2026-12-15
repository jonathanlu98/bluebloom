// Right 348 pt live stage for Plugin Studio:
// - Preview tab: 1:1 reuse of HeadsetPluginControlsCard + PluginAutoCommandBannerView, Light/Dark, 6 state presets,
//   Critical Banner switch, interactive controls + real-time Simulated Traffic TX HEX feed.
// - Dry Run tab: Pure offline Mock Headset Profile, Command Execution & Frame Compilation table, and Mock RX Reply Tester.
import BlueBloomEngine
import SwiftUI

// MARK: - 348 pt Live Preview Tab

struct PluginStudioPreviewView: View {
    @Bindable var document: PluginStudioDocument

    private var preview: PluginStudioPreviewModel { document.preview }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Appearance & state controls
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Picker("", selection: Binding(
                            get: { preview.appearance },
                            set: { preview.appearance = $0 }
                        )) {
                            Text("Light").tag(PluginStudioPreviewModel.Appearance.light)
                            Text("Dark").tag(PluginStudioPreviewModel.Appearance.dark)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 112)

                        Spacer()

                        Toggle("Critical Banner", isOn: Binding(
                            get: { preview.showCriticalBanner },
                            set: { preview.showCriticalBanner = $0 }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    }

                    // 6 state presets
                    Picker("State", selection: Binding(
                        get: { preview.preset },
                        set: { preview.preset = $0 }
                    )) {
                        Text("Confirmed").tag(PluginStudioPreviewModel.StatePreset.confirmed)
                        Text("Assumed").tag(PluginStudioPreviewModel.StatePreset.assumed)
                        Text("Unknown").tag(PluginStudioPreviewModel.StatePreset.unknown)
                        Text("Pending").tag(PluginStudioPreviewModel.StatePreset.pending)
                        Text("Failed").tag(PluginStudioPreviewModel.StatePreset.failed)
                        Text("Unavailable").tag(PluginStudioPreviewModel.StatePreset.unavailable)
                    }
                    .controlSize(.small)

                    if preview.preset == .assumed {
                        Picker("Basis", selection: Binding(
                            get: { preview.assumedBasis },
                            set: { preview.assumedBasis = $0 }
                        )) {
                            Text("Sent without ack").tag(HeadsetControlBasis.sentNoAck)
                            Text("Restored from device").tag(HeadsetControlBasis.restored)
                        }
                        .pickerStyle(.segmented)
                        .controlSize(.small)
                    } else if preview.preset == .failed {
                        Picker("Error", selection: Binding(
                            get: { preview.failureKind },
                            set: { preview.failureKind = $0 }
                        )) {
                            Text("Refused (NACK)").tag(HeadsetFailureKind.nack)
                            Text("No reply").tag(HeadsetFailureKind.noReply)
                            Text("Parse mismatch").tag(HeadsetFailureKind.parseMismatch)
                            Text("Channel refused").tag(HeadsetFailureKind.channelRefused)
                        }
                        .controlSize(.small)
                    } else if preview.preset == .unavailable {
                        Toggle("Headphones connected (waiting for reply)", isOn: Binding(
                            get: { preview.unavailableReachable },
                            set: { preview.unavailableReachable = $0 }
                        ))
                        .toggleStyle(.checkbox)
                        .font(.caption)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)

                // Authentic 348 pt Menu Bar surface
                let colorScheme: ColorScheme = preview.appearance == .dark ? .dark : .light
                VStack(alignment: .leading, spacing: 0) {
                    if let plugin = document.compiledPlugin {
                        let hasVisible = !plugin.controls.isEmpty || !preview.buttonItems.isEmpty || !preview.bannerEvents.isEmpty
                        if hasVisible {
                            HeadsetPluginControlsCard(
                                controls: plugin.controls,
                                buttonCommands: preview.buttonItems,
                                bannerEvents: preview.bannerEvents,
                                retryingBannerKeys: preview.retryingBannerKeys,
                                states: preview.controlStates,
                                runningActions: preview.runningActions,
                                actionResults: preview.actionResults,
                                available: preview.available,
                                reachable: preview.reachable,
                                canConnect: preview.canConnect,
                                startsExpanded: true,
                                showsHeader: true,
                                actions: preview.makeActions()
                            )
                            .padding(12)
                        } else {
                            VStack(spacing: 6) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.title3)
                                    .foregroundStyle(.tertiary)
                                Text("No menu controls or buttons yet")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("Add a control or button-triggered command to preview it here.")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .padding(.horizontal, 16)
                        }
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.title3)
                                .foregroundStyle(.orange)
                            Text("Fix validation errors to preview")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                    }
                }
                .frame(width: 348, alignment: .leading)
                .background(colorScheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, colorScheme)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 6, y: 2)

                // Simulated Traffic log
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Simulated Traffic")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        Spacer()
                        if !preview.traffic.isEmpty {
                            Button("Clear") { preview.clearTraffic() }
                                .buttonStyle(.borderless)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if preview.traffic.isEmpty {
                        Text("Interact with controls above to see compiled TX frames here.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(preview.traffic) { event in
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Text(verbatim: event.label)
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                        Spacer()
                                        if let seq = event.sequenceUsed {
                                            Text(verbatim: "seq \(seq)")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.purple)
                                        }
                                        let len = String(event.byteLength)
                                        Text("\(len) B")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(verbatim: event.hex)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if event.mtuStatus != .OK {
                                        Text(event.mtuStatus == .exceedsHardLimit1024 ? "Exceeds 1024 B hard limit" : "Exceeds simulated MTU")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                }
                                .padding(7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
    }
}

// MARK: - 348 pt Offline Dry Run & Mock RX Tab

struct PluginStudioDryRunView: View {
    @Bindable var document: PluginStudioDocument

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                mockHeadsetSection
                Divider()
                simulationAndCompilationSection
                Divider()
                mockRXSection
            }
            .padding(12)
        }
    }

    // 1. Mock Headset Profile
    private var mockHeadsetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Mock Headset")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                Spacer()
                deviceMatchBadge
            }

            TextField(text: $document.mockDeviceName, prompt: Text(verbatim: "WH-1000XM5")) {
                Text("Device name")
            }
            .textFieldStyle(.roundedBorder)
            .controlSize(.small)

            HStack(spacing: 6) {
                TextField(text: $document.mockVendorIDHex, prompt: Text(verbatim: "VID 0x054C")) {
                    EmptyView()
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(.caption.monospaced())

                TextField(text: $document.mockProductIDHex, prompt: Text(verbatim: "PID 0x0D58")) {
                    EmptyView()
                }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .font(.caption.monospaced())
            }

            // Offered codecs checkboxes
            VStack(alignment: .leading, spacing: 4) {
                Text("Offered codecs")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                FlowLayout(spacing: 6) {
                    ForEach(PluginStudioDocument.codecChoices, id: \.self) { codec in
                        Toggle(isOn: Binding(
                            get: { document.mockOfferedCodecs.contains(codec) },
                            set: { on in
                                if on { document.mockOfferedCodecs.insert(codec) } else { document.mockOfferedCodecs.remove(codec) }
                            }
                        )) {
                            Text(verbatim: codec).font(.caption2)
                        }
                        .toggleStyle(.checkbox)
                        .controlSize(.mini)
                    }
                }
            }

            HStack(spacing: 8) {
                Picker("In use", selection: $document.mockCodecInUse) {
                    Text("None").tag("")
                    ForEach(PluginStudioDocument.codecChoices, id: \.self) { codec in
                        Text(verbatim: codec).tag(codec)
                    }
                }
                .controlSize(.small)

                Picker("Link", selection: $document.mockThroughBlueBloom) {
                    Text(verbatim: "Blue Bloom").tag(true)
                    Text(verbatim: "macOS").tag(false)
                }
                .controlSize(.small)
                .labelsHidden()
                .frame(width: 96)
            }

            HStack(spacing: 8) {
                Picker("MTU", selection: $document.mockSimulatedMTU) {
                    ForEach(PluginStudioDocument.mtuChoices, id: \.value) { choice in
                        Text(verbatim: choice.label).tag(choice.value)
                    }
                }
                .controlSize(.small)

                Spacer()

                HStack(spacing: 4) {
                    Text(verbatim: "seq")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Stepper(value: Binding(
                        get: { Int(document.mockSequence) },
                        set: { document.mockSequence = UInt8(clamping: $0) }
                    ), in: 0...255) {
                        Text(verbatim: "\(document.mockSequence)")
                            .font(.caption.monospacedDigit())
                            .frame(width: 24, alignment: .trailing)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private var deviceMatchBadge: some View {
        if let sim = document.simulation {
            switch sim.deviceMatchStatus {
            case .matched:
                badge("Matches", color: .green)
            case .notMatched:
                badge("No match", color: .orange)
            case .noRules:
                badge("No rules", color: .secondary)
            @unknown default:
                EmptyView()
            }
        }
    }

    // 2. Execution Plan & Compiled Frames
    @ViewBuilder
    private var simulationAndCompilationSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Execution & Compiled TX")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            if let sim = document.simulation, let comp = document.compilation {
                // Commands
                if !sim.commands.isEmpty {
                    ForEach(Array(sim.commands.enumerated()), id: \.offset) { idx, cmdSim in
                        let compiled = idx < comp.commands.count ? comp.commands[idx] : nil
                        commandDryRunCard(sim: cmdSim, compiled: compiled)
                    }
                }

                // Controls
                if !comp.controls.isEmpty {
                    ForEach(Array(comp.controls.enumerated()), id: \.offset) { idx, ctlComp in
                        let ctlSim = idx < sim.controls.count ? sim.controls[idx] : nil
                        controlDryRunCard(compiled: ctlComp, sim: ctlSim)
                    }
                }

                if sim.commands.isEmpty && comp.controls.isEmpty {
                    Text("No commands or controls to simulate.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            } else {
                Text("Fix validation errors to run offline simulation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func commandDryRunCard(sim: HeadsetDryRunCommandSimulation, compiled: HeadsetDryRunCompiledCommand?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: sim.commandName.isEmpty ? PluginText.trigger(sim.trigger) : sim.commandName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                dispositionBadge(sim.disposition)
            }
            Text(verbatim: PluginText.trigger(sim.trigger) + (sim.reason.isEmpty ? "" : " · \(sim.reason)"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if sim.hasSuccessCondition {
                HStack(spacing: 4) {
                    Image(systemName: sim.successCurrentlyMet ? "checkmark.circle" : "clock")
                        .font(.caption2)
                    Text(sim.successCurrentlyMet ? "Success condition currently met" : "Success condition not yet met")
                        .font(.caption2)
                }
                .foregroundStyle(sim.successCurrentlyMet ? .green : .secondary)
            }

            if let compiled {
                ForEach(Array(compiled.steps.enumerated()), id: \.offset) { _, step in
                    compiledStepRow(step)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }

    private func controlDryRunCard(compiled: HeadsetDryRunCompiledControl, sim: HeadsetDryRunControlSimulation?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(verbatim: compiled.name)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                if sim?.disposition == .overriddenByProvides {
                    badge("Overridden", color: .orange)
                } else if compiled.hasMTUWarning {
                    badge("MTU!", color: .orange)
                } else {
                    Text(verbatim: HeadsetControl.name(of: compiled.kind))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(Array(compiled.samples.enumerated()), id: \.offset) { _, sample in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(sample.label) (\(sample.formattedValue))")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(Array(sample.steps.enumerated()), id: \.offset) { _, step in
                        compiledStepRow(step)
                    }
                    if let err = sample.errorMessage, !err.isEmpty {
                        Text(verbatim: err).font(.caption2).foregroundStyle(.red)
                    }
                }
            }

            if !compiled.querySteps.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Query")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    ForEach(Array(compiled.querySteps.enumerated()), id: \.offset) { _, step in
                        compiledStepRow(step)
                    }
                }
            }

            if !compiled.actionSteps.isEmpty {
                ForEach(Array(compiled.actionSteps.enumerated()), id: \.offset) { _, step in
                    compiledStepRow(step)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder
    private func compiledStepRow(_ step: HeadsetDryRunCompiledStep) -> some View {
        switch step.kind {
        case .send:
            HStack(alignment: .top, spacing: 4) {
                Text(verbatim: "TX")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.blue)
                Text(verbatim: step.hex ?? "")
                    .font(.system(size: 10.5, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                if step.mtuStatus != .OK {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .help(step.mtuStatus == .exceedsHardLimit1024 ? Text("Exceeds 1024 B hard limit") : Text("Exceeds simulated MTU"))
                }
            }
        case .wait:
            Text(verbatim: "WAIT \(HeadsetValueEncoding.key(forValue: step.seconds)) s")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
        case .expect:
            Text(verbatim: "EXPECT \(step.pattern ?? "")")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        @unknown default:
            EmptyView()
        }
    }

    @ViewBuilder
    private func dispositionBadge(_ disposition: HeadsetDryRunCommandDisposition) -> some View {
        switch disposition {
        case .willRun: badge("Will run", color: .green)
        case .skippedByCondition: badge("Skipped", color: .secondary)
        case .overriddenByProvides: badge("Overridden", color: .orange)
        case .droppedDuplicateBytes: badge("Duplicate", color: .orange)
        @unknown default: badge(verbatim: "—", color: .secondary)
        }
    }

    // 3. Mock RX Reply Tester
    private var mockRXSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Mock RX Reply Tester")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            if document.availableRXTargets.isEmpty {
                Text("Add an expect step, write ack, or control query to test mock RX replies.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Target", selection: $document.mockRXTarget) {
                    ForEach(document.availableRXTargets) { target in
                        Text(verbatim: target.title).tag(Optional(target))
                    }
                }
                .controlSize(.small)

                TextField(text: $document.mockRXHex, prompt: Text(verbatim: "5A 00 06 00 2B 2A 01 01 01 B5 EF")) {
                    Text("RX Hex")
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))

                if let result = document.mockRXResult {
                    mockRXResultCard(result)
                }
            }
        }
    }

    private func mockRXResultCard(_ result: HeadsetDryRunReplyResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                rxOutcomeBadge(result.outcome)
                Spacer()
                if result.hasRawInteger {
                    Text(verbatim: "raw = \(result.rawInteger) (0x\(String(format: "%X", result.rawInteger)))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if let formatted = result.formattedValue, !formatted.isEmpty {
                HStack(spacing: 4) {
                    Text("Decoded:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(verbatim: formatted)
                        .font(.caption.weight(.semibold))
                }
            }

            if !result.detail.isEmpty {
                Text(verbatim: result.detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Byte highlight strip showing matchedRange (green/orange) and fieldRange (blue)
            if let data = result.parsedBytes, !data.isEmpty {
                let bytes = [UInt8](data)
                FlowLayout(spacing: 3) {
                    ForEach(Array(bytes.enumerated()), id: \.offset) { idx, byte in
                        let inMatch = result.matchedRange.location != NSNotFound
                            && idx >= result.matchedRange.location
                            && idx < NSMaxRange(result.matchedRange)
                        let inField = result.fieldRange.location != NSNotFound
                            && idx >= result.fieldRange.location
                            && idx < NSMaxRange(result.fieldRange)
                        let bg: Color = inField
                            ? Color.blue.opacity(0.24)
                            : inMatch
                                ? (result.outcome == .nack ? Color.red.opacity(0.20) : Color.green.opacity(0.20))
                                : Color.primary.opacity(0.05)
                        Text(verbatim: String(format: "%02X", byte))
                            .font(.system(size: 10.5, weight: inField ? .bold : .regular, design: .monospaced))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 3).fill(bg))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .strokeBorder(inField ? Color.blue : .clear, lineWidth: 1)
                            )
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder
    private func rxOutcomeBadge(_ outcome: HeadsetDryRunReplyOutcome) -> some View {
        switch outcome {
        case .matched: badge("Matched", color: .green)
        case .nack: badge("NACK", color: .red)
        case .noMatch: badge("No Match", color: .secondary)
        case .parseMismatch: badge("Parse Mismatch", color: .orange)
        case .invalidHex: badge("Invalid Hex", color: .red)
        case .notApplicable: badge("N/A", color: .secondary)
        @unknown default: badge(verbatim: "—", color: .secondary)
        }
    }

    private func badge(_ text: LocalizedStringKey, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }

    private func badge(verbatim text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }
}
