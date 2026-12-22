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

    private static let codecGridColumns = Array(
        repeating: GridItem(.flexible(), spacing: 6),
        count: 3
    )

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                mockHeadsetSection
                simulationAndCompilationSection
                mockRXSection
            }
            .padding(14)
        }
    }

    // MARK: - Shared Card & Field Chrome

    private func dryRunCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func dryRunSubCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
        )
    }

    private func dryRunSectionHeader<Trailing: View>(
        _ title: LocalizedStringKey,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            Spacer(minLength: 4)
            trailing()
        }
    }

    private func dryRunSectionHeader(_ title: LocalizedStringKey) -> some View {
        dryRunSectionHeader(title) { EmptyView() }
    }

    private func labeledField<Content: View>(
        _ label: LocalizedStringKey,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 1. Mock Headset Profile

    private var mockHeadsetSection: some View {
        dryRunCard {
            dryRunSectionHeader("Mock Headset") {
                deviceMatchBadge
            }

            VStack(alignment: .leading, spacing: 8) {
                labeledField("Device name") {
                    TextField("", text: $document.mockDeviceName, prompt: Text(verbatim: "WH-1000XM5"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .accessibilityLabel(Text("Device name"))
                }

                HStack(alignment: .top, spacing: 10) {
                    labeledField("VID") {
                        TextField("", text: $document.mockVendorIDHex, prompt: Text(verbatim: "0x054C"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospaced())
                            .accessibilityLabel(Text("VID"))
                    }

                    labeledField("PID") {
                        TextField("", text: $document.mockProductIDHex, prompt: Text(verbatim: "0x0D58"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospaced())
                            .accessibilityLabel(Text("PID"))
                    }
                }
            }

            labeledField("Offered codecs") {
                LazyVGrid(columns: Self.codecGridColumns, spacing: 6) {
                    ForEach(PluginStudioDocument.codecChoices, id: \.self) { codec in
                        codecChip(codec)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    labeledField("In use") {
                        Picker("", selection: $document.mockCodecInUse) {
                            Text("None").tag("")
                            ForEach(PluginStudioDocument.codecChoices, id: \.self) { codec in
                                Text(verbatim: codec).tag(codec)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(Text("In use"))
                    }

                    labeledField("Link") {
                        Picker("", selection: $document.mockThroughBlueBloom) {
                            Text(verbatim: "Blue Bloom").tag(true)
                            Text(verbatim: "macOS").tag(false)
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(Text("Link"))
                    }
                }

                HStack(alignment: .top, spacing: 10) {
                    labeledField("MTU") {
                        Picker("", selection: $document.mockSimulatedMTU) {
                            ForEach(PluginStudioDocument.mtuChoices, id: \.value) { choice in
                                Text(verbatim: choice.localizedLabel).tag(choice.value)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(Text("MTU"))
                    }

                    labeledField("Sequence (seq)") {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(document.mockSequence)")
                                .font(.caption.monospacedDigit())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(Color.primary.opacity(0.05))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                                )

                            Stepper("", value: Binding(
                                get: { Int(document.mockSequence) },
                                set: { document.mockSequence = UInt8(clamping: $0) }
                            ), in: 0...255)
                            .labelsHidden()
                            .controlSize(.small)
                            .accessibilityLabel(Text("Sequence (seq)"))
                        }
                    }
                }
            }
        }
    }

    private func codecChip(_ codec: String) -> some View {
        let selected = document.mockOfferedCodecs.contains(codec)
        return Button {
            if selected {
                document.mockOfferedCodecs.remove(codec)
            } else {
                document.mockOfferedCodecs.insert(codec)
            }
        } label: {
            HStack(spacing: 4) {
                if selected {
                    Image(systemName: "checkmark")
                        .font(.caption2.weight(.bold))
                }
                Text(verbatim: codec)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .lineLimit(1)
            }
            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        selected ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.10),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: codec))
        .accessibilityAddTraits(selected ? .isSelected : [])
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

    // MARK: - 2. Execution Plan & Compiled Frames

    private var simulationAndCompilationSection: some View {
        dryRunCard {
            dryRunSectionHeader("Execution & Compiled TX")

            if let sim = document.simulation, let comp = document.compilation {
                if sim.commands.isEmpty && comp.controls.isEmpty {
                    emptyStatePlaceholder(
                        symbol: "play.circle",
                        title: "No commands or controls to simulate.",
                        subtitle: nil
                    )
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(sim.commands.enumerated()), id: \.offset) { idx, cmdSim in
                            let compiled = idx < comp.commands.count ? comp.commands[idx] : nil
                            commandDryRunCard(sim: cmdSim, compiled: compiled)
                        }

                        ForEach(Array(comp.controls.enumerated()), id: \.offset) { idx, ctlComp in
                            let ctlSim = idx < sim.controls.count ? sim.controls[idx] : nil
                            controlDryRunCard(compiled: ctlComp, sim: ctlSim)
                        }
                    }
                }
            } else {
                emptyStatePlaceholder(
                    symbol: "exclamationmark.triangle",
                    symbolColor: .orange,
                    title: "Fix validation errors to run offline simulation.",
                    subtitle: nil
                )
            }
        }
    }

    private func commandDryRunCard(
        sim: HeadsetDryRunCommandSimulation,
        compiled: HeadsetDryRunCompiledCommand?
    ) -> some View {
        dryRunSubCard {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: commandDisplayTitle(sim: sim, compiled: compiled))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    dispositionBadge(sim.disposition)
                }

                Text(verbatim: commandSubtitle(sim))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if sim.hasSuccessCondition {
                HStack(spacing: 5) {
                    Image(systemName: sim.successCurrentlyMet ? "checkmark.circle.fill" : "clock")
                        .font(.caption2)
                    Text(sim.successCurrentlyMet ? "Success condition currently met" : "Success condition not yet met")
                        .font(.caption)
                }
                .foregroundStyle(sim.successCurrentlyMet ? .green : .secondary)
            }

            if let compiled, !compiled.steps.isEmpty {
                compiledStepsTray(compiled.steps)
            }
        }
    }

    private func controlDryRunCard(
        compiled: HeadsetDryRunCompiledControl,
        sim: HeadsetDryRunControlSimulation?
    ) -> some View {
        let isNumeric = compiled.kind == .slider || compiled.kind == .stepper
        return dryRunSubCard {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: compiled.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if sim?.disposition == .overriddenByProvides {
                        badge("Overridden", color: .orange)
                    } else if compiled.hasMTUWarning {
                        badge("MTU!", color: .orange)
                    } else {
                        badge(verbatim: localizedControlKind(compiled.kind), color: .secondary)
                    }
                }

                if let sim, sim.disposition == .overriddenByProvides,
                   let reason = overriddenControlSubtitle(sim) {
                    Text(verbatim: reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ForEach(Array(compiled.samples.enumerated()), id: \.offset) { _, sample in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: localizedSampleTitle(sample, isNumeric: isNumeric))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if !sample.steps.isEmpty {
                        compiledStepsTray(sample.steps)
                    }
                    if let err = sample.errorMessage, !err.isEmpty {
                        Text(verbatim: err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
            }

            if !compiled.querySteps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Query")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    compiledStepsTray(compiled.querySteps)
                }
            }

            if !compiled.actionSteps.isEmpty {
                compiledStepsTray(compiled.actionSteps)
            }
        }
    }

    private func compiledStepsTray(_ steps: [HeadsetDryRunCompiledStep]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                compiledStepRow(step)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    @ViewBuilder
    private func compiledStepRow(_ step: HeadsetDryRunCompiledStep) -> some View {
        switch step.kind {
        case .send:
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    stepKindTag("TX", color: .blue)
                    Text(verbatim: step.hex ?? "")
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    if step.mtuStatus != .OK {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .help(step.mtuStatus == .exceedsHardLimit1024
                                ? Text("Exceeds 1024 B hard limit")
                                : Text("Exceeds simulated MTU"))
                    }
                }
                if let err = step.errorMessage, !err.isEmpty {
                    Text(verbatim: err)
                        .font(.caption2)
                        .foregroundStyle(.red)
                }
            }
        case .wait:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                stepKindTag("WAIT", color: .secondary)
                Text(verbatim: "\(HeadsetValueEncoding.key(forValue: step.seconds)) s")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        case .expect:
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                stepKindTag("EXPECT", color: .purple)
                Text(verbatim: step.pattern ?? "")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        @unknown default:
            EmptyView()
        }
    }

    private func stepKindTag(_ label: String, color: Color) -> some View {
        Text(verbatim: label)
            .font(.caption2.weight(.semibold).monospaced())
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(color.opacity(0.14))
            )
            .fixedSize()
    }

    private func commandDisplayTitle(
        sim: HeadsetDryRunCommandSimulation,
        compiled: HeadsetDryRunCompiledCommand?
    ) -> String {
        if let compiledName = compiled?.name, !compiledName.isEmpty {
            return compiledName
        }
        let rawTrigger = HeadsetCommand.name(of: sim.trigger)
        if !sim.commandName.isEmpty, sim.commandName != rawTrigger {
            return sim.commandName
        }
        return PluginText.trigger(sim.trigger)
    }

    private func commandSubtitle(_ sim: HeadsetDryRunCommandSimulation) -> String {
        let triggerText = PluginText.trigger(sim.trigger)
        switch sim.disposition {
        case .willRun:
            return triggerText
        case .skippedByCondition:
            if let condition = sim.conditionSummary, !condition.isEmpty {
                return String(localized: "\(triggerText) · Condition not met: \(condition)")
            }
            return String(localized: "\(triggerText) · Condition not met")
        case .overriddenByProvides:
            let winner = (sim.winningPluginName?.isEmpty == false ? sim.winningPluginName : sim.winningPluginIdentifier) ?? ""
            if !winner.isEmpty, let key = sim.providesKey, !key.isEmpty {
                return String(localized: "\(triggerText) · Overridden by \(winner) (“\(key)”)")
            }
            if !winner.isEmpty {
                return String(localized: "\(triggerText) · Overridden by \(winner)")
            }
            return String(localized: "\(triggerText) · Overridden by another plugin")
        case .droppedDuplicateBytes:
            if let dup = sim.duplicateTargetIdentifier, !dup.isEmpty {
                return String(localized: "\(triggerText) · Duplicate of \(dup)")
            }
            return String(localized: "\(triggerText) · Duplicate bytes")
        @unknown default:
            return triggerText
        }
    }

    private func overriddenControlSubtitle(_ sim: HeadsetDryRunControlSimulation) -> String? {
        let winner = (sim.winningPluginName?.isEmpty == false ? sim.winningPluginName : sim.winningPluginIdentifier) ?? ""
        if !winner.isEmpty, let key = sim.providesKey, !key.isEmpty {
            return String(localized: "Overridden by \(winner) (“\(key)”)")
        }
        if !winner.isEmpty {
            return String(localized: "Overridden by \(winner)")
        }
        return nil
    }

    private func localizedControlKind(_ kind: HeadsetControlKind) -> String {
        switch kind {
        case .toggle: return String(localized: "Switch")
        case .choice: return String(localized: "Choice")
        case .slider: return String(localized: "Slider")
        case .stepper: return String(localized: "Stepper")
        case .action: return String(localized: "Action Button")
        @unknown default: return HeadsetControl.name(of: kind)
        }
    }

    private func localizedSampleTitle(_ sample: HeadsetDryRunCompiledControlSample, isNumeric: Bool) -> String {
        let label: String
        if isNumeric {
            switch sample.label {
            case "Min": label = String(localized: "Min")
            case "Mid": label = String(localized: "Mid")
            case "Max": label = String(localized: "Max")
            case "Sample": label = String(localized: "Sample")
            default: label = sample.label
            }
        } else {
            label = sample.label
        }
        if sample.formattedValue.isEmpty || label == sample.formattedValue {
            return label
        }
        return "\(label) (\(sample.formattedValue))"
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

    // MARK: - 3. Mock RX Reply Tester

    private var mockRXSection: some View {
        dryRunCard {
            dryRunSectionHeader("Mock RX Reply Tester")

            if document.availableRXTargets.isEmpty {
                emptyStatePlaceholder(
                    symbol: "arrow.down.left.circle",
                    title: "No RX test targets yet",
                    subtitle: "Add an expect step, write ack, or control query to test mock RX replies."
                )
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    labeledField("Target") {
                        Picker("", selection: $document.mockRXTarget) {
                            ForEach(document.availableRXTargets) { target in
                                Text(verbatim: target.title).tag(Optional(target))
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel(Text("Target"))
                    }

                    labeledField("RX Hex") {
                        TextField("", text: $document.mockRXHex, prompt: Text(verbatim: "5A 00 06 00 2B 2A 01 01 01 B5 EF"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .controlSize(.small)
                            .font(.caption.monospaced())
                            .accessibilityLabel(Text("RX Hex"))
                    }

                    if let result = document.mockRXResult {
                        mockRXResultCard(result)
                    }
                }
            }
        }
    }

    private func mockRXResultCard(_ result: HeadsetDryRunReplyResult) -> some View {
        dryRunSubCard {
            HStack(alignment: .center, spacing: 6) {
                rxOutcomeBadge(result.outcome)
                Spacer(minLength: 4)
                if result.hasRawInteger {
                    let dec = String(result.rawInteger)
                    let hex = String(format: "0x%X", result.rawInteger)
                    Text("Raw: \(dec) (\(hex))")
                        .font(.caption2.monospaced())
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

            if let detailText = localizedRXDetail(result), !detailText.isEmpty {
                Text(verbatim: detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Byte highlight strip showing matchedRange (green/red) and fieldRange (blue)
            if let data = result.parsedBytes, !data.isEmpty {
                let bytes = [UInt8](data)
                FlowLayout(spacing: 4) {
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
                            .font(.caption2.weight(inField ? .bold : .regular).monospaced())
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(bg))
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(inField ? Color.blue : .clear, lineWidth: 1)
                            )
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
    }

    private func localizedRXDetail(_ result: HeadsetDryRunReplyResult) -> String? {
        switch result.outcome {
        case .invalidHex:
            return String(localized: "Input is not valid hexadecimal bytes.")
        case .nack:
            if let pattern = result.matchedPattern, !pattern.isEmpty {
                return String(localized: "Matched refusal pattern “\(pattern)”.")
            }
            return String(localized: "Reply matched the refusal pattern.")
        case .noMatch:
            if let expected = document.expectedRXPattern(for: document.mockRXTarget), !expected.isEmpty {
                return String(localized: "Did not match “\(expected)”.")
            }
            return String(localized: "Reply did not match the expected pattern.")
        case .matched:
            if let pattern = result.matchedPattern, !pattern.isEmpty {
                return String(localized: "Matched “\(pattern)”.")
            }
            return nil
        case .parseMismatch:
            let raw = result.detail
            if raw.contains("is not in the map") {
                if result.hasRawInteger {
                    let rawText = String(result.rawInteger)
                    return String(localized: "Raw value \(rawText) is not in the value map.")
                }
                return String(localized: "Value read from the reply is not in the value map.")
            }
            if raw.contains("is outside ") {
                if let rangePart = raw.components(separatedBy: "is outside ").last, !rangePart.isEmpty {
                    return String(localized: "Decoded value is outside the allowed range (\(rangePart)).")
                }
                return String(localized: "Decoded value is outside the allowed range.")
            }
            if raw.contains("is none of the options") {
                if result.hasRawInteger {
                    let rawText = String(result.rawInteger)
                    return String(localized: "Raw value \(rawText) does not match any option.")
                }
                return String(localized: "Value read from the reply does not match any option.")
            }
            if raw.hasPrefix("the answer has no ") || result.fieldRange.location == NSNotFound {
                return String(localized: "Reply is too short for the configured value field.")
            }
            return String(localized: "Value could not be decoded from the reply.")
        case .notApplicable:
            switch result.detail {
            case "control has no set ack pattern":
                return String(localized: "This control has no write ACK pattern.")
            case "control has no query":
                return String(localized: "This control has no status query.")
            case "step is not an expect step":
                return String(localized: "Selected step is not an expect step.")
            default:
                return String(localized: "Selected target cannot be tested with a mock reply.")
            }
        @unknown default:
            return nil
        }
    }

    private func emptyStatePlaceholder(
        symbol: String,
        symbolColor: Color? = nil,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey?
    ) -> some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(symbolColor.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.tertiary))
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if let subtitle {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .padding(.horizontal, 8)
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
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }

    private func badge(verbatim text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }
}
