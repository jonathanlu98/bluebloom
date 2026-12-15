// Visual editors for Frames (with Live Frame Byte Calculator bar), Controls (with compact inline option table & 80/20
// progressive disclosure), and Commands (all 13 triggers, steps vs set-control, conditions, retry/backoff).
import BlueBloomEngine
import SwiftUI

// MARK: - Frame Template Editor + Live Frame Byte Calculator

struct StudioFrameEditor: View {
    @Bindable var document: PluginStudioDocument
    let frameID: UUID
    @State private var showAdvanced = false
    @State private var testBodyHex = "2B A2 01 01 01"

    private var currentFrame: FrameTemplateDraft? {
        document.draft.frames.first { $0.id == frameID }
    }

    private func mutateFrame(_ body: (inout FrameTemplateDraft) -> Void) {
        guard let idx = document.draft.frames.firstIndex(where: { $0.id == frameID }) else { return }
        body(&document.draft.frames[idx])
        document.draftDidChange()
    }

    var body: some View {
        if let frame = currentFrame {
            VStack(spacing: 0) {
                Form {
                    Section {
                        TextField(text: Binding(
                            get: { currentFrame?.name ?? "" },
                            set: { newVal in mutateFrame { $0.name = newVal } }
                        ), prompt: Text(verbatim: "huawei")) {
                            Text("Frame name")
                        }
                        .font(.body.monospaced())

                        VStack(alignment: .leading, spacing: 6) {
                            TextField(text: Binding(
                                get: { currentFrame?.layout ?? "" },
                                set: { newVal in mutateFrame { $0.layout = newVal } }
                            ), prompt: Text(verbatim: "5A {len:u16be} 00 {body} {crc:crc16-xmodem}")) {
                                Text("Layout")
                            }
                            .font(.system(size: 12, design: .monospaced))

                            FlowLayout(spacing: 4) {
                                placeholderChip("{body}")
                                placeholderChip("{len:u8}")
                                placeholderChip("{len:u16be}")
                                placeholderChip("{len:u16le}")
                                placeholderChip("{seq:u8}")
                                ForEach(HeadsetBytes.checksumNames(), id: \.self) { alg in
                                    placeholderChip("{crc:\(alg)}")
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("Frame Template")
                            Spacer()
                            Button("Delete Frame", role: .destructive) {
                                document.removeFrame(frameID)
                            }
                            .controlSize(.small)
                        }
                    }

                    Section {
                        DisclosureGroup(isExpanded: $showAdvanced) {
                            Picker("Length covers", selection: Binding(
                                get: { currentFrame?.lenCovers ?? .rest },
                                set: { newVal in mutateFrame { $0.lenCovers = newVal } }
                            )) {
                                Text("Rest (after length to CRC)").tag(LengthCoversOption.rest)
                                Text("Body only").tag(LengthCoversOption.body)
                                Text("All (up to CRC)").tag(LengthCoversOption.all)
                            }
                            .disabled(!frame.hasLengthPlaceholder)

                            HStack {
                                Text("Length adjust")
                                Spacer()
                                Stepper(value: Binding(
                                    get: { currentFrame?.lenAdjust ?? 0 },
                                    set: { newVal in mutateFrame { $0.lenAdjust = newVal == 0 ? nil : newVal } }
                                ), in: -255...255) {
                                    Text(verbatim: "\(frame.lenAdjust ?? 0)")
                                        .monospacedDigit()
                                }
                                .disabled(!frame.hasLengthPlaceholder)
                            }

                            HStack {
                                Text("CRC start byte")
                                Spacer()
                                Stepper(value: Binding(
                                    get: { currentFrame?.crcFrom ?? 0 },
                                    set: { newVal in mutateFrame { $0.crcFrom = newVal } }
                                ), in: 0...64) {
                                    Text(verbatim: "\(frame.crcFrom ?? 0)")
                                        .monospacedDigit()
                                }
                                .disabled(!frame.hasChecksumPlaceholder)
                            }
                        } label: {
                            AdvancedDisclosureHeader(title: "Advanced Protocol Options", configuredCount: frame.advancedConfiguredCount)
                        }
                    }
                }
                .formStyle(.grouped)
                .id(frameID)

                Divider()
                LiveFrameCalculatorBar(frame: frame, sequence: document.mockSequence, testBodyHex: $testBodyHex)
            }
        }
    }

    private func placeholderChip(_ token: String) -> some View {
        Button {
            mutateFrame { f in
                let current = f.layout.trimmingCharacters(in: .whitespaces)
                f.layout = current.isEmpty ? token : "\(current) \(token)"
            }
        } label: {
            Text(verbatim: token)
                .font(.system(size: 10.5, design: .monospaced))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }
}

// Single-row live byte calculator pinned to the bottom of the Frames view: highlights Header | Len | Body | Seq | CRC
struct LiveFrameCalculatorBar: View {
    let frame: FrameTemplateDraft
    let sequence: UInt8
    @Binding var testBodyHex: String

    struct ByteSegment: Identifiable {
        enum Role { case header, length, body, sequence, crc }
        let id = UUID()
        let role: Role
        let hex: String
        var color: Color {
            switch role {
            case .header: return .secondary
            case .length: return .blue
            case .body: return .primary
            case .sequence: return .purple
            case .crc: return .orange
            }
        }
        var label: String {
            switch role {
            case .header: return "HDR"
            case .length: return "LEN"
            case .body: return "BODY"
            case .sequence: return "SEQ"
            case .crc: return "CRC"
            }
        }
    }

    var body: some View {
        let evaluation = evaluate()
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Live Frame")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                TextField(text: $testBodyHex, prompt: Text(verbatim: "2B A2 01 01 01")) {
                    Text("Test body")
                }
                .labelsHidden()
                .font(.system(size: 11.5, design: .monospaced))
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 220)

                if let total = evaluation.totalBytes {
                    let n = String(total)
                    Text("\(n) bytes")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let error = evaluation.error {
                Text(verbatim: error)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.red)
                    .lineLimit(2)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(evaluation.segments) { seg in
                            HStack(spacing: 3) {
                                Text(verbatim: seg.label)
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(seg.color.opacity(0.85))
                                Text(verbatim: seg.hex)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(seg.color)
                                    .textSelection(.enabled)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 4).fill(seg.color.opacity(0.10)))
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.03))
    }

    private func evaluate() -> (segments: [ByteSegment], totalBytes: Int?, error: String?) {
        guard let bodyData = HeadsetCommand.data(fromHex: testBodyHex) else {
            return ([], nil, "Enter valid hex bytes for test body.")
        }
        var json: [String: Any] = ["layout": frame.layout]
        if frame.lenCovers != nil || frame.lenAdjust != nil {
            var lenObj: [String: Any] = [:]
            if let covers = frame.lenCovers { lenObj["covers"] = covers.rawValue }
            if let adjust = frame.lenAdjust { lenObj["adjust"] = adjust }
            json["len"] = lenObj
        }
        if let from = frame.crcFrom {
            json["crc"] = ["from": from]
        }
        var errText: NSString?
        guard let template = HeadsetFrameTemplate.layoutNamed(frame.name.isEmpty ? "frame" : frame.name, fromJSON: json, error: &errText) else {
            return ([], nil, (errText as String?) ?? "Invalid frame template")
        }
        guard let fullData = template.bytes(withBody: bodyData, value: nil, optionBytes: nil, sequence: sequence, error: &errText) else {
            return ([], nil, (errText as String?) ?? "Cannot compile frame")
        }

        // Partition fullData bytes according to normalized template words so roles match exact compiled output
        let bytes = [UInt8](fullData)
        let words = template.text.split(whereSeparator: \.isWhitespace).map(String.init)
        var cursor = 0
        var segments: [ByteSegment] = []
        var pendingHeader: [UInt8] = []

        func flushHeader() {
            if !pendingHeader.isEmpty {
                segments.append(ByteSegment(role: .header, hex: HeadsetCommand.hex(from: Data(pendingHeader))))
                pendingHeader.removeAll()
            }
        }

        for word in words {
            if word == "{body}" {
                flushHeader()
                let end = min(cursor + bodyData.count, bytes.count)
                if cursor < end {
                    segments.append(ByteSegment(role: .body, hex: HeadsetCommand.hex(from: Data(bytes[cursor..<end]))))
                    cursor = end
                }
            } else if word.hasPrefix("{len:"), word.hasSuffix("}") {
                flushHeader()
                let typeName = String(word.dropFirst(5).dropLast(1))
                var intType = HeadsetIntegerType.U8
                let width = HeadsetBytes.getIntegerType(&intType, named: typeName) ? Int(HeadsetBytes.width(of: intType)) : 1
                let end = min(cursor + width, bytes.count)
                if cursor < end {
                    segments.append(ByteSegment(role: .length, hex: HeadsetCommand.hex(from: Data(bytes[cursor..<end]))))
                    cursor = end
                }
            } else if word.hasPrefix("{crc:"), word.hasSuffix("}") {
                flushHeader()
                let algName = String(word.dropFirst(5).dropLast(1))
                var alg = HeadsetChecksum.sum8
                let width = HeadsetBytes.getChecksum(&alg, named: algName) ? Int(HeadsetBytes.width(of: alg)) : 1
                let end = min(cursor + width, bytes.count)
                if cursor < end {
                    segments.append(ByteSegment(role: .crc, hex: HeadsetCommand.hex(from: Data(bytes[cursor..<end]))))
                    cursor = end
                }
            } else if word == "{seq:u8}" {
                flushHeader()
                if cursor < bytes.count {
                    segments.append(ByteSegment(role: .sequence, hex: String(format: "%02X", bytes[cursor])))
                    cursor += 1
                }
            } else if cursor < bytes.count {
                pendingHeader.append(bytes[cursor])
                cursor += 1
            }
        }
        flushHeader()
        return (segments, bytes.count, nil)
    }
}

// MARK: - Control Editor (80/20 Progressive Disclosure)

struct StudioControlEditor: View {
    @Bindable var document: PluginStudioDocument
    let controlUID: UUID
    @State private var showAdvanced = false
    @State private var expandedOptionLabelIDs: Set<UUID> = []

    private var currentControl: ControlDraft? {
        document.draft.controls.first { $0.uid == controlUID }
    }

    private func mutateControl(notify: Bool = true, _ body: (inout ControlDraft) -> Void) {
        guard let idx = document.draft.controls.firstIndex(where: { $0.uid == controlUID }) else { return }
        body(&document.draft.controls[idx])
        if notify { document.draftDidChange() }
    }

    private func controlBinding<T>(_ keyPath: WritableKeyPath<ControlDraft, T>, default defaultValue: T, notify: Bool = true) -> Binding<T> {
        Binding(
            get: { currentControl?[keyPath: keyPath] ?? defaultValue },
            set: { newValue in mutateControl(notify: notify) { $0[keyPath: keyPath] = newValue } }
        )
    }

    private var frameNames: [String] {
        document.draft.frames.map(\.name).filter { !$0.isEmpty }
    }

    var body: some View {
        if let control = currentControl {
            Form {
                Section {
                    LocalizedTextFieldRow(label: "Name", prompt: "Noise control", value: controlBinding(\.name, default: .plain(""), notify: false)) {
                        document.draftDidChange()
                    }
                    TextField(text: controlBinding(\.id, default: ""), prompt: Text(verbatim: "anc")) {
                        Text("Control ID")
                    }
                    .font(.body.monospaced())

                    Picker("Type", selection: Binding(
                        get: { currentControl?.kind ?? .toggle },
                        set: { newKind in
                            switchControlKind(to: newKind)
                        }
                    )) {
                        Text("Switch").tag(HeadsetControlKind.toggle)
                        Text("Choice").tag(HeadsetControlKind.choice)
                        Text("Slider").tag(HeadsetControlKind.slider)
                        Text("Stepper").tag(HeadsetControlKind.stepper)
                        Text("Action Button").tag(HeadsetControlKind.action)
                    }
                } header: {
                    HStack {
                        Text("Control")
                        Spacer()
                        Button("Delete Control", role: .destructive) {
                            document.removeControl(controlUID)
                        }
                        .controlSize(.small)
                    }
                }

                // Type-specific core configuration
                switch control.kind {
                case .toggle:
                    toggleCoreSection(control)
                case .choice:
                    choiceCoreSection(control)
                case .slider, .stepper:
                    numericCoreSection(control)
                case .action:
                    actionCoreSection()
                @unknown default:
                    EmptyView()
                }

                // Write ("set") core section for state controls
                if control.kind != .action {
                    writeCoreSection(control)
                }

                // 80/20 Progressive Disclosure: Advanced Protocol Options
                Section {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        advancedProtocolSection(control)
                    } label: {
                        AdvancedDisclosureHeader(title: "Advanced Protocol Options", configuredCount: control.advancedConfiguredCount)
                    }
                }
            }
            .formStyle(.grouped)
            .id(controlUID)
        }
    }

    private func switchControlKind(to newKind: HeadsetControlKind) {
        mutateControl { ctl in
            guard ctl.kind != newKind else { return }
            ctl.kind = newKind
            let defaultFrame = frameNames.first ?? ""
            switch newKind {
            case .toggle:
                if ctl.options.count != 2 || !ctl.options.contains(where: { $0.value == "on" }) {
                    ctl.options = [
                        ControlOptionDraft(value: "off", label: nil, bytesHex: "00"),
                        ControlOptionDraft(value: "on", label: nil, bytesHex: "01"),
                    ]
                    ctl.usesToggleShorthand = true
                }
                if ctl.write == nil { ctl.write = ControlWriteDraft(frameName: defaultFrame, body: "01 {bytes}", ack: nil) }
            case .choice:
                ctl.usesToggleShorthand = false
                if ctl.options.count < 2 {
                    ctl.options = [
                        ControlOptionDraft(value: "a", label: .plain("Option A"), bytesHex: "01"),
                        ControlOptionDraft(value: "b", label: .plain("Option B"), bytesHex: "02"),
                    ]
                }
                if ctl.write == nil { ctl.write = ControlWriteDraft(frameName: defaultFrame, body: "01 {bytes}", ack: nil) }
            case .slider, .stepper:
                if ctl.min >= ctl.max { ctl.min = 0; ctl.max = 10; ctl.step = 1 }
                if ctl.write == nil { ctl.write = ControlWriteDraft(frameName: defaultFrame, body: "01 {value}", ack: nil) }
                else if !ctl.write!.body.contains("{value}") {
                    ctl.write!.body = ctl.write!.body.replacingOccurrences(of: "{bytes}", with: "{value}")
                }
            case .action:
                ctl.write = nil
                ctl.query = nil
                ctl.sync = nil
                ctl.readback = nil
                ctl.remember = nil
                ctl.onConnect = nil
                if ctl.actionSteps.isEmpty {
                    ctl.actionSteps = [CommandStepDraft(kind: .sendHex("01 00"))]
                }
            @unknown default:
                break
            }
        }
    }

    @ViewBuilder
    private func toggleCoreSection(_ control: ControlDraft) -> some View {
        Section {
            let offOpt = control.options.first { $0.value == "off" }
            let onOpt = control.options.first { $0.value == "on" }
            if let offID = offOpt?.id, let onID = onOpt?.id {
                TextField(text: Binding(
                    get: { currentControl?.options.first(where: { $0.id == onID })?.bytesHex ?? "" },
                    set: { newVal in
                        mutateControl { ctl in
                            guard let i = ctl.options.firstIndex(where: { $0.id == onID }) else { return }
                            ctl.options[i].bytesHex = newVal
                        }
                    }
                ), prompt: Text(verbatim: "01")) {
                    Text("On bytes (hex)")
                }
                .font(.body.monospaced())

                TextField(text: Binding(
                    get: { currentControl?.options.first(where: { $0.id == offID })?.bytesHex ?? "" },
                    set: { newVal in
                        mutateControl { ctl in
                            guard let i = ctl.options.firstIndex(where: { $0.id == offID }) else { return }
                            ctl.options[i].bytesHex = newVal
                        }
                    }
                ), prompt: Text(verbatim: "00")) {
                    Text("Off bytes (hex)")
                }
                .font(.body.monospaced())

                Toggle("Custom On / Off labels", isOn: Binding(
                    get: { !(currentControl?.usesToggleShorthand ?? true) },
                    set: { custom in
                        mutateControl { ctl in
                            ctl.usesToggleShorthand = !custom
                            if let oi = ctl.options.firstIndex(where: { $0.id == offID }) {
                                if !custom {
                                    ctl.options[oi].label = nil
                                } else if ctl.options[oi].label == nil {
                                    ctl.options[oi].label = .plain("Off")
                                }
                            }
                            if let ni = ctl.options.firstIndex(where: { $0.id == onID }) {
                                if !custom {
                                    ctl.options[ni].label = nil
                                } else if ctl.options[ni].label == nil {
                                    ctl.options[ni].label = .plain("On")
                                }
                            }
                        }
                    }
                ))

                if !control.usesToggleShorthand {
                    OptionalLocalizedTextFieldRow(label: "On label", prompt: "On", value: Binding(
                        get: { currentControl?.options.first(where: { $0.id == onID })?.label },
                        set: { newVal in
                            mutateControl(notify: false) { ctl in
                                guard let i = ctl.options.firstIndex(where: { $0.id == onID }) else { return }
                                ctl.options[i].label = newVal
                            }
                        }
                    )) {
                        document.draftDidChange()
                    }
                    OptionalLocalizedTextFieldRow(label: "Off label", prompt: "Off", value: Binding(
                        get: { currentControl?.options.first(where: { $0.id == offID })?.label },
                        set: { newVal in
                            mutateControl(notify: false) { ctl in
                                guard let i = ctl.options.firstIndex(where: { $0.id == offID }) else { return }
                                ctl.options[i].label = newVal
                            }
                        }
                    )) {
                        document.draftDidChange()
                    }
                }
            }
        } header: {
            Text("Switch Values")
        }
    }

    // Compact single-row inline table: Label | Value | Hex
    @ViewBuilder
    private func choiceCoreSection(_ control: ControlDraft) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("Label").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Value").frame(width: 90, alignment: .leading)
                    Text("Hex").frame(width: 82, alignment: .leading)
                    Spacer().frame(width: 22)
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

                ForEach(control.options) { opt in
                    let optID = opt.id
                    let labelBinding = Binding<LocalizedTextDraft>(
                        get: { currentControl?.options.first(where: { $0.id == optID })?.label ?? .plain("") },
                        set: { updated in
                            mutateControl(notify: false) { ctl in
                                guard let i = ctl.options.firstIndex(where: { $0.id == optID }) else { return }
                                ctl.options[i].label = updated.isEmpty && !updated.isLocalizedDictionary ? nil : updated
                            }
                        }
                    )
                    let isExpanded = Binding<Bool>(
                        get: { expandedOptionLabelIDs.contains(optID) },
                        set: { open in
                            if open {
                                expandedOptionLabelIDs.insert(optID)
                            } else {
                                expandedOptionLabelIDs.remove(optID)
                            }
                        }
                    )

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            HStack(spacing: 4) {
                                TextField(text: Binding(
                                    get: { labelBinding.wrappedValue.primaryText() },
                                    set: { newText in
                                        var updated = labelBinding.wrappedValue
                                        updated.setPrimaryText(newText)
                                        labelBinding.wrappedValue = updated
                                        document.draftDidChange()
                                    }
                                ), prompt: Text("Display label")) {
                                    EmptyView()
                                }
                                .labelsHidden()

                                LocalizedDictionaryToggleButton(
                                    value: labelBinding,
                                    expanded: isExpanded,
                                    onChange: { document.draftDidChange() }
                                )
                            }

                            TextField(text: Binding(
                                get: { currentControl?.options.first(where: { $0.id == optID })?.value ?? "" },
                                set: { newVal in
                                    mutateControl { ctl in
                                        guard let i = ctl.options.firstIndex(where: { $0.id == optID }) else { return }
                                        ctl.options[i].value = newVal
                                    }
                                }
                            ), prompt: Text(verbatim: "anc")) {
                                EmptyView()
                            }
                            .labelsHidden()
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 90)

                            TextField(text: Binding(
                                get: { currentControl?.options.first(where: { $0.id == optID })?.bytesHex ?? "" },
                                set: { newVal in
                                    mutateControl { ctl in
                                        guard let i = ctl.options.firstIndex(where: { $0.id == optID }) else { return }
                                        ctl.options[i].bytesHex = newVal
                                    }
                                }
                            ), prompt: Text(verbatim: "01")) {
                                EmptyView()
                            }
                            .labelsHidden()
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(width: 82)

                            Button(role: .destructive) {
                                expandedOptionLabelIDs.remove(optID)
                                mutateControl { ctl in
                                    guard ctl.options.count > 2 else { return }
                                    ctl.options.removeAll { $0.id == optID }
                                }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .disabled(control.options.count <= 2)
                            .frame(width: 22)
                        }

                        if isExpanded.wrappedValue, labelBinding.wrappedValue.isLocalizedDictionary {
                            LocalizedDictionaryRows(
                                value: labelBinding,
                                expanded: isExpanded,
                                onChange: { document.draftDidChange() }
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }

                Button {
                    mutateControl { ctl in
                        let n = ctl.options.count + 1
                        ctl.options.append(
                            ControlOptionDraft(value: "opt-\(n)", label: .plain("Option \(n)"), bytesHex: String(format: "%02X", n))
                        )
                    }
                } label: {
                    Label("Add Option", systemImage: "plus")
                }
                .disabled(control.options.count >= Int(HeadsetControlMaxOptions))
            }
        } header: {
            Text("Options")
        }
    }

    @ViewBuilder
    private func numericCoreSection(_ control: ControlDraft) -> some View {
        Section {
            HStack(spacing: 10) {
                DoubleField("Min", prompt: "0", value: controlBinding(\.min, default: 0, notify: false)) {
                    document.draftDidChange()
                }
                DoubleField("Max", prompt: "10", value: controlBinding(\.max, default: 10, notify: false)) {
                    document.draftDidChange()
                }
                OptionalDoubleField("Step", prompt: "1", value: controlBinding(\.step, default: nil, notify: false)) {
                    document.draftDidChange()
                }
            }
            .monospacedDigit()

            HStack(spacing: 10) {
                TextField(text: controlBinding(\.unit, default: ""), prompt: Text(verbatim: "dB")) {
                    Text("Unit")
                }

                Picker("Encode type", selection: Binding(
                    get: { currentControl?.encode.type ?? .u8 },
                    set: { newVal in mutateControl { $0.encode.type = newVal } }
                )) {
                    ForEach(IntegerTypeOption.allCases) { opt in
                        Text(verbatim: opt.rawValue).tag(opt)
                    }
                }
            }
        } header: {
            Text("Range & Encoding")
        }
    }

    @ViewBuilder
    private func actionCoreSection() -> some View {
        Section {
            OptionalLocalizedTextFieldRow(label: "Confirm prompt", prompt: "Optional confirmation text", value: controlBinding(\.confirm, default: nil, notify: false)) {
                document.draftDidChange()
            }
            StepsListEditor(
                steps: controlBinding(\.actionSteps, default: [], notify: false),
                frameNames: frameNames,
                onChange: { document.draftDidChange() }
            )
        } header: {
            Text("Action Steps")
        }
    }

    @ViewBuilder
    private func writeCoreSection(_ control: ControlDraft) -> some View {
        let placeholder = (control.kind == .slider || control.kind == .stepper) ? "{value}" : "{bytes}"
        Section {
            Toggle("Supports writing (set)", isOn: Binding(
                get: { currentControl?.write != nil },
                set: { on in
                    mutateControl { ctl in
                        ctl.write = on
                            ? ControlWriteDraft(frameName: frameNames.first ?? "", body: "01 \(placeholder)", ack: nil)
                            : nil
                    }
                }
            ))

            if control.write != nil {
                if !frameNames.isEmpty {
                    Picker("Frame", selection: Binding(
                        get: { currentControl?.write?.frameName ?? "" },
                        set: { newVal in mutateControl { $0.write?.frameName = newVal } }
                    )) {
                        Text("None (raw body)").tag("")
                        ForEach(frameNames, id: \.self) { name in
                            Text(verbatim: name).tag(name)
                        }
                    }
                }
                TextField(text: Binding(
                    get: { currentControl?.write?.body ?? "" },
                    set: { newVal in mutateControl { $0.write?.body = newVal } }
                ), prompt: Text(verbatim: "2B 04 01 01 \(placeholder)")) {
                    Text("Body")
                }
                .font(.system(size: 12, design: .monospaced))
            }
        } header: {
            Text("Write Frame")
        }
    }

    @ViewBuilder
    private func advancedProtocolSection(_ ctl: ControlDraft) -> some View {
        TextField(text: controlBinding(\.provides, default: ""), prompt: Text(verbatim: "vendor.anc")) {
            Text("Provides key")
        }
        .font(.body.monospaced())

        TextField(text: controlBinding(\.icon, default: ""), prompt: Text(verbatim: "speaker.wave.2")) {
            Text("SF Symbol icon")
        }
        .font(.body.monospaced())

        TransportEditorView(
            title: "Override transport",
            transport: controlBinding(\.transport, default: nil, notify: false),
            onChange: { document.draftDidChange() }
        )

        if ctl.kind == .slider || ctl.kind == .stepper {
            Divider()
            HStack(spacing: 10) {
                OptionalDoubleField(
                    "Encode scale",
                    prompt: "1",
                    value: Binding(
                        get: { currentControl?.encode.scale },
                        set: { newVal in mutateControl(notify: false) { $0.encode.scale = newVal } }
                    ),
                    onChange: { document.draftDidChange() }
                )

                OptionalDoubleField(
                    "Encode offset",
                    prompt: "0",
                    value: Binding(
                        get: { currentControl?.encode.offset },
                        set: { newVal in mutateControl(notify: false) { $0.encode.offset = newVal } }
                    ),
                    onChange: { document.draftDidChange() }
                )
            }
            .monospacedDigit()
        }

        if ctl.kind != .action {
            // Write ACK / NACK
            if ctl.write != nil {
                Divider()
                Toggle("Expect write acknowledgement (ack)", isOn: Binding(
                    get: { currentControl?.write?.ack != nil },
                    set: { on in
                        mutateControl { $0.write?.ack = on ? AckDraft(match: "5A ?? *", nack: "", timeout: 1) : nil }
                    }
                ))
                if ctl.write?.ack != nil {
                    TextField(text: Binding(
                        get: { currentControl?.write?.ack?.match ?? "" },
                        set: { newVal in mutateControl { $0.write?.ack?.match = newVal } }
                    ), prompt: Text(verbatim: "5A ?? ?? 00 2B 04 *")) { Text("ACK match") }
                    .font(.system(size: 11.5, design: .monospaced))

                    TextField(text: Binding(
                        get: { currentControl?.write?.ack?.nack ?? "" },
                        set: { newVal in mutateControl { $0.write?.ack?.nack = newVal } }
                    ), prompt: Text("Optional NACK pattern")) { Text("NACK") }
                    .font(.system(size: 11.5, design: .monospaced))

                    OptionalDoubleField(
                        "ACK timeout (s)",
                        prompt: "1",
                        value: Binding(
                            get: { currentControl?.write?.ack?.timeout },
                            set: { newVal in mutateControl(notify: false) { $0.write?.ack?.timeout = newVal } }
                        ),
                        onChange: { document.draftDidChange() }
                    )
                    .monospacedDigit()
                }
            }

            // Query & Reply Field
            Divider()
            Toggle("Supports reading state (query)", isOn: Binding(
                get: { currentControl?.query != nil },
                set: { on in
                    mutateControl { c in
                        c.query = on
                            ? ControlQueryDraft(
                                frameName: frameNames.first ?? "",
                                body: "01 00",
                                reply: ReplyDraft(match: "5A ?? *", nack: "", timeout: 1, field: ValueFieldDraft(offset: 0, type: .u8))
                            )
                            : nil
                        if !on {
                            if c.sync == .query { c.sync = .writeOnly }
                            if c.readback == .afterSet { c.readback = nil }
                            if c.onConnect == .query { c.onConnect = nil }
                        }
                    }
                }
            ))

            if ctl.query != nil {
                if !frameNames.isEmpty {
                    Picker("Query frame", selection: Binding(
                        get: { currentControl?.query?.frameName ?? "" },
                        set: { newVal in mutateControl { $0.query?.frameName = newVal } }
                    )) {
                        Text("None (raw body)").tag("")
                        ForEach(frameNames, id: \.self) { name in
                            Text(verbatim: name).tag(name)
                        }
                    }
                }
                TextField(text: Binding(
                    get: { currentControl?.query?.body ?? "" },
                    set: { newVal in mutateControl { $0.query?.body = newVal } }
                ), prompt: Text(verbatim: "2B 2A 01 00")) { Text("Query body") }
                .font(.system(size: 11.5, design: .monospaced))

                TextField(text: Binding(
                    get: { currentControl?.query?.reply.match ?? "" },
                    set: { newVal in mutateControl { $0.query?.reply.match = newVal } }
                ), prompt: Text(verbatim: "5A ?? ?? 00 2B 2A *")) { Text("Reply match") }
                .font(.system(size: 11.5, design: .monospaced))

                TextField(text: Binding(
                    get: { currentControl?.query?.reply.nack ?? "" },
                    set: { newVal in mutateControl { $0.query?.reply.nack = newVal } }
                ), prompt: Text("Optional NACK pattern")) { Text("Reply NACK") }
                .font(.system(size: 11.5, design: .monospaced))

                HStack(spacing: 10) {
                    IntField(
                        "Field offset",
                        prompt: "0",
                        value: Binding(
                            get: { currentControl?.query?.reply.field.offset ?? 0 },
                            set: { newVal in mutateControl(notify: false) { $0.query?.reply.field.offset = newVal } }
                        ),
                        onChange: { document.draftDidChange() }
                    )
                    .monospacedDigit()

                    Picker("Field type", selection: Binding(
                        get: { currentControl?.query?.reply.field.type ?? .u8 },
                        set: { newVal in mutateControl { $0.query?.reply.field.type = newVal } }
                    )) {
                        ForEach(IntegerTypeOption.allCases) { opt in
                            Text(verbatim: opt.rawValue).tag(opt)
                        }
                    }
                }

                HStack(spacing: 10) {
                    TextField(text: Binding(
                        get: { currentControl?.query?.reply.field.maskHex ?? "" },
                        set: { newVal in mutateControl { $0.query?.reply.field.maskHex = newVal } }
                    ), prompt: Text(verbatim: "0xFF")) { Text("Bit mask") }
                    .font(.caption.monospaced())

                    OptionalIntField(
                        "Right shift",
                        prompt: "0",
                        value: Binding(
                            get: { currentControl?.query?.reply.field.shift },
                            set: { newVal in mutateControl(notify: false) { $0.query?.reply.field.shift = newVal } }
                        ),
                        onChange: { document.draftDidChange() }
                    )
                    .monospacedDigit()
                }

                if ctl.kind == .slider || ctl.kind == .stepper {
                    HStack(spacing: 10) {
                        OptionalDoubleField(
                            "Decode scale",
                            prompt: "1",
                            value: Binding(
                                get: { currentControl?.query?.reply.field.scale },
                                set: { newVal in mutateControl(notify: false) { $0.query?.reply.field.scale = newVal } }
                            ),
                            onChange: { document.draftDidChange() }
                        )

                        OptionalDoubleField(
                            "Value offset",
                            prompt: "0",
                            value: Binding(
                                get: { currentControl?.query?.reply.field.valueOffset },
                                set: { newVal in mutateControl(notify: false) { $0.query?.reply.field.valueOffset = newVal } }
                            ),
                            onChange: { document.draftDidChange() }
                        )
                    }
                    .monospacedDigit()
                }
            }

            // Sync / Readback / Remember / OnConnect
            Divider()
            Picker("Sync mode", selection: controlBinding(\.sync, default: nil)) {
                Text("Default").tag(ControlSyncOption?.none)
                Text("Query").tag(ControlSyncOption?.some(.query))
                Text("Write only").tag(ControlSyncOption?.some(.writeOnly))
            }

            Picker("Readback", selection: controlBinding(\.readback, default: nil)) {
                Text("Default").tag(ControlReadbackOption?.none)
                Text("After set").tag(ControlReadbackOption?.some(.afterSet))
                Text("None").tag(ControlReadbackOption?.some(.none))
            }

            Picker("Remember", selection: controlBinding(\.remember, default: nil)) {
                Text("Default (none)").tag(ControlRememberOption?.none)
                Text("None").tag(ControlRememberOption?.some(.none))
                Text("Device keeps setting").tag(ControlRememberOption?.some(.device))
            }

            Picker("On connect", selection: controlBinding(\.onConnect, default: nil)) {
                Text("Default").tag(ControlOnConnectOption?.none)
                Text("Query").tag(ControlOnConnectOption?.some(.query))
                Text("Restore last value").tag(ControlOnConnectOption?.some(.restore))
                Text("Nothing").tag(ControlOnConnectOption?.some(.nothing))
            }
        }

        Divider()
        refreshControlsSection(ctl)
    }

    @ViewBuilder
    private func refreshControlsSection(_ ctl: ControlDraft) -> some View {
        let queryablePeers = document.draft.controls.filter { other in
            other.uid != ctl.uid && !other.id.isEmpty && other.id != ctl.id && other.kind != .action && other.query != nil
        }
        let peerIDs = Set(queryablePeers.map(\.id))
        var seenExtra = Set<String>()
        let extraSelected = ctl.refreshControls.filter { !peerIDs.contains($0) && seenExtra.insert($0).inserted }

        VStack(alignment: .leading, spacing: 6) {
            Text("Refresh after change")
                .font(.subheadline.weight(.medium))
            Text("Re-query selected controls after this control changes.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if queryablePeers.isEmpty && extraSelected.isEmpty {
                Text("No other queryable controls in this plugin.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(queryablePeers, id: \.uid) { peer in
                    let targetID = peer.id
                    let selected = ctl.refreshControls.contains(targetID)
                    Toggle(isOn: Binding(
                        get: { currentControl?.refreshControls.contains(targetID) ?? false },
                        set: { checked in
                            mutateControl { c in
                                if checked {
                                    if !c.refreshControls.contains(targetID),
                                       c.refreshControls.count < Int(HeadsetControlMaxRefreshTargets) {
                                        c.refreshControls.append(targetID)
                                    }
                                } else {
                                    c.refreshControls.removeAll { $0 == targetID }
                                }
                            }
                        }
                    )) {
                        Text(verbatim: "\(peer.name.primaryText()) (\(targetID))")
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!selected && ctl.refreshControls.count >= Int(HeadsetControlMaxRefreshTargets))
                }

                ForEach(extraSelected, id: \.self) { staleID in
                    Toggle(isOn: Binding(
                        get: { currentControl?.refreshControls.contains(staleID) ?? false },
                        set: { checked in
                            if !checked {
                                mutateControl { $0.refreshControls.removeAll { $0 == staleID } }
                            }
                        }
                    )) {
                        Text(verbatim: staleID)
                            .font(.body.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
    }
}

// MARK: - Command Editor (13 Triggers + Steps / Set Control + 80/20 Progressive Disclosure)

struct StudioCommandEditor: View {
    @Bindable var document: PluginStudioDocument
    let commandID: UUID
    @State private var showAdvanced = false

    private var currentCommand: CommandDraft? {
        document.draft.commands.first { $0.id == commandID }
    }

    private func mutateCommand(notify: Bool = true, _ body: (inout CommandDraft) -> Void) {
        guard let idx = document.draft.commands.firstIndex(where: { $0.id == commandID }) else { return }
        body(&document.draft.commands[idx])
        if notify { document.draftDidChange() }
    }

    private func commandBinding<T>(_ keyPath: WritableKeyPath<CommandDraft, T>, default defaultValue: T, notify: Bool = true) -> Binding<T> {
        Binding(
            get: { currentCommand?[keyPath: keyPath] ?? defaultValue },
            set: { newValue in mutateCommand(notify: notify) { $0[keyPath: keyPath] = newValue } }
        )
    }

    private var frameNames: [String] {
        document.draft.frames.map(\.name).filter { !$0.isEmpty }
    }

    private var writableControls: [ControlDraft] {
        document.draft.controls.filter { $0.kind != .action && $0.write != nil }
    }

    var body: some View {
        if let cmd = currentCommand {
            Form {
                Section {
                    OptionalLocalizedTextFieldRow(label: "Name", prompt: "Command label", value: commandBinding(\.name, default: nil, notify: false)) {
                        document.draftDidChange()
                    }

                    Picker("Trigger", selection: Binding(
                        get: { currentCommand?.trigger ?? .beforeCodecSelection },
                        set: { newTrigger in
                            mutateCommand { c in
                                c.trigger = newTrigger
                                if newTrigger != .beforeCodecSelection {
                                    c.afterwards = nil
                                }
                                if newTrigger == .button && c.importance == .critical {
                                    c.importance = nil
                                }
                            }
                        }
                    )) {
                        ForEach(PluginDraft.allTriggers, id: \.self) { trigger in
                            Text(verbatim: PluginText.trigger(trigger)).tag(trigger)
                        }
                    }

                    if cmd.trigger == .beforeCodecSelection {
                        Picker("After running", selection: Binding(
                            get: { currentCommand?.afterwards ?? .rereadCodecs },
                            set: { newVal in mutateCommand { $0.afterwards = newVal } }
                        )) {
                            Text("Re-read codecs").tag(HeadsetCommandAfterwards.rereadCodecs)
                            Text("Reconnect headphones").tag(HeadsetCommandAfterwards.reconnect)
                            Text("Nothing").tag(HeadsetCommandAfterwards.nothing)
                        }
                    }
                } header: {
                    HStack {
                        Text("Command")
                        Spacer()
                        Button("Delete Command", role: .destructive) {
                            document.removeCommand(commandID)
                        }
                        .controlSize(.small)
                    }
                }

                // Payload mode: Steps vs Set Control
                Section {
                    if document.draft.format >= 3 {
                        Picker("Payload", selection: Binding(
                            get: {
                                if case .setControl = currentCommand?.body { return 1 }
                                return 0
                            },
                            set: { mode in
                                mutateCommand { c in
                                    if mode == 1 {
                                        let firstCtl = writableControls.first
                                        let defaultVal: ControlValueDraft = {
                                            guard let firstCtl else { return .string("on") }
                                            if firstCtl.kind == .slider || firstCtl.kind == .stepper {
                                                return .number(firstCtl.min)
                                            }
                                            return .string(firstCtl.options.first?.value ?? "on")
                                        }()
                                        c.body = .setControl(
                                            controlId: firstCtl?.id ?? "",
                                            value: defaultVal,
                                            waitSeconds: 0.5,
                                            extraKeys: ExtraKeyList()
                                        )
                                        c.transport = nil
                                    } else {
                                        c.body = .steps([CommandStepDraft(kind: .sendHex("5A 00 06"))])
                                    }
                                }
                            }
                        )) {
                            Text("Steps").tag(0)
                            Text("Set Control").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .disabled(writableControls.isEmpty && {
                            if case .setControl = cmd.body { return false }
                            return true
                        }())
                    }

                    switch cmd.body {
                    case .steps:
                        StepsListEditor(
                            steps: Binding(
                                get: {
                                    if case .steps(let s) = currentCommand?.body { return s }
                                    return []
                                },
                                set: { newSteps in
                                    mutateCommand(notify: false) { $0.body = .steps(newSteps) }
                                }
                            ),
                            frameNames: frameNames,
                            onChange: { document.draftDidChange() }
                        )

                    case .setControl(let controlId, let value, _, _):
                        setControlEditor(controlId: controlId, value: value)
                    }
                } header: {
                    Text("Action")
                }

                // 80/20 Progressive Disclosure: Advanced Protocol Options
                Section {
                    DisclosureGroup(isExpanded: $showAdvanced) {
                        if cmd.trigger != .button && document.draft.format >= 3 {
                            Picker("Importance", selection: commandBinding(\.importance, default: nil)) {
                                Text("Default (optional)").tag(HeadsetCommandImportance?.none)
                                Text("Optional").tag(HeadsetCommandImportance?.some(.optional))
                                Text("Critical").tag(HeadsetCommandImportance?.some(.critical))
                            }
                        }

                        if document.draft.format >= 3 {
                            HStack(spacing: 10) {
                                OptionalIntField("Order", prompt: "0", value: commandBinding(\.order, default: nil, notify: false)) {
                                    document.draftDidChange()
                                }
                                .monospacedDigit()

                                OptionalDoubleField("Delay (s)", prompt: "0", value: commandBinding(\.delay, default: nil, notify: false)) {
                                    document.draftDidChange()
                                }
                                .monospacedDigit()
                            }
                        }

                        TextField(text: commandBinding(\.provides, default: ""), prompt: Text(verbatim: "vendor.sound-mode")) {
                            Text("Provides key")
                        }
                        .font(.body.monospaced())

                        if cmd.trigger == .button {
                            TextField(text: commandBinding(\.icon, default: ""), prompt: Text(verbatim: "ear")) { Text("SF Symbol icon") }
                            .font(.body.monospaced())

                            TextField(text: commandBinding(\.group, default: ""), prompt: Text(verbatim: "anc")) { Text("Button group") }
                            .font(.body.monospaced())
                        }

                        Divider()
                        ConditionEditorView(
                            title: "Run condition (when)",
                            condition: commandBinding(\.whenCondition, default: nil, notify: false),
                            onChange: { document.draftDidChange() }
                        )

                        ConditionEditorView(
                            title: "Success condition",
                            condition: commandBinding(\.successCondition, default: nil, notify: false),
                            onChange: { document.draftDidChange() }
                        )

                        Divider()
                        Toggle("Retry on failure", isOn: Binding(
                            get: { currentCommand?.retry != nil },
                            set: { on in
                                mutateCommand { $0.retry = on ? RetryDraft(times: 1, interval: 1, backoff: nil) : nil }
                            }
                        ))

                        if let retry = cmd.retry {
                            Stepper(value: Binding(
                                get: { currentCommand?.retry?.times ?? retry.times },
                                set: { newVal in mutateCommand { $0.retry?.times = newVal } }
                            ), in: 1...Int(HeadsetCommandMaxRetries)) {
                                let t = String(retry.times)
                                Text("Retries: \(t)")
                            }

                            HStack(spacing: 10) {
                                OptionalDoubleField(
                                    "Interval (s)",
                                    prompt: "1",
                                    value: Binding(
                                        get: { currentCommand?.retry?.interval },
                                        set: { newVal in mutateCommand(notify: false) { $0.retry?.interval = newVal } }
                                    ),
                                    onChange: { document.draftDidChange() }
                                )
                                .monospacedDigit()

                                if document.draft.format >= 3 {
                                    OptionalDoubleField(
                                        "Backoff (1–4)",
                                        prompt: "2",
                                        value: Binding(
                                            get: { currentCommand?.retry?.backoff },
                                            set: { newVal in mutateCommand(notify: false) { $0.retry?.backoff = newVal } }
                                        ),
                                        onChange: { document.draftDidChange() }
                                    )
                                    .monospacedDigit()
                                }
                            }
                        }

                        if case .steps = cmd.body {
                            Divider()
                            TransportEditorView(
                                title: "Override transport",
                                transport: commandBinding(\.transport, default: nil, notify: false),
                                onChange: { document.draftDidChange() }
                            )
                        }
                    } label: {
                        AdvancedDisclosureHeader(title: "Advanced Protocol Options", configuredCount: cmd.advancedConfiguredCount)
                    }
                }
            }
            .formStyle(.grouped)
            .id(commandID)
        }
    }

    @ViewBuilder
    private func setControlEditor(
        controlId: String,
        value: ControlValueDraft
    ) -> some View {
        let targetControl = writableControls.first { $0.id == controlId }
        Picker("Control", selection: Binding(
            get: {
                if case .setControl(let cid, _, _, _) = currentCommand?.body { return cid }
                return controlId
            },
            set: { newID in
                mutateCommand { c in
                    guard case .setControl(_, let curVal, let curWait, let curExtras) = c.body else { return }
                    let newCtl = writableControls.first { $0.id == newID }
                    let nextVal: ControlValueDraft = {
                        guard let newCtl else { return curVal }
                        if newCtl.kind == .slider || newCtl.kind == .stepper { return .number(newCtl.min) }
                        return .string(newCtl.options.first?.value ?? "on")
                    }()
                    c.body = .setControl(controlId: newID, value: nextVal, waitSeconds: curWait, extraKeys: curExtras)
                }
            }
        )) {
            ForEach(writableControls, id: \.id) { ctl in
                Text(verbatim: "\(ctl.name.primaryText()) (\(ctl.id))").tag(ctl.id)
            }
        }

        if let targetControl, (targetControl.kind == .toggle || targetControl.kind == .choice) {
            Picker("Value", selection: Binding(
                get: {
                    if case .setControl(_, let v, _, _) = currentCommand?.body { return v.displayText }
                    return value.displayText
                },
                set: { newVal in
                    mutateCommand { c in
                        guard case .setControl(let cid, _, let curWait, let curExtras) = c.body else { return }
                        c.body = .setControl(controlId: cid, value: .string(newVal), waitSeconds: curWait, extraKeys: curExtras)
                    }
                }
            )) {
                ForEach(targetControl.options, id: \.value) { opt in
                    Text(verbatim: opt.label?.primaryText() ?? opt.value).tag(opt.value)
                }
            }
        } else if targetControl?.kind == .slider || targetControl?.kind == .stepper {
            DoubleField(
                "Value",
                localizedPrompt: "Value",
                value: Binding(
                    get: {
                        if case .setControl(_, .number(let n), _, _) = currentCommand?.body { return n }
                        if case .setControl(_, .string(let s), _, _) = currentCommand?.body, let n = Double(s) { return n }
                        return targetControl?.min ?? 0
                    },
                    set: { newNum in
                        mutateCommand(notify: false) { c in
                            guard case .setControl(let cid, _, let curWait, let curExtras) = c.body else { return }
                            c.body = .setControl(controlId: cid, value: .number(newNum), waitSeconds: curWait, extraKeys: curExtras)
                        }
                    }
                ),
                onChange: { document.draftDidChange() }
            )
            .monospacedDigit()
        } else {
            TextField(text: Binding(
                get: {
                    if case .setControl(_, let v, _, _) = currentCommand?.body { return v.displayText }
                    return value.displayText
                },
                set: { text in
                    mutateCommand { c in
                        guard case .setControl(let cid, _, let curWait, let curExtras) = c.body else { return }
                        c.body = .setControl(controlId: cid, value: .string(text.trimmingCharacters(in: .whitespaces)), waitSeconds: curWait, extraKeys: curExtras)
                    }
                }
            ), prompt: Text("Value")) {
                Text("Value")
            }
        }

        OptionalDoubleField(
            "Settle wait (s)",
            localizedPrompt: "Optional seconds",
            value: Binding(
                get: {
                    if case .setControl(_, _, let w, _) = currentCommand?.body { return w }
                    return nil
                },
                set: { parsed in
                    mutateCommand(notify: false) { c in
                        guard case .setControl(let cid, let curVal, _, let curExtras) = c.body else { return }
                        c.body = .setControl(controlId: cid, value: curVal, waitSeconds: parsed, extraKeys: curExtras)
                    }
                }
            ),
            onChange: { document.draftDidChange() }
        )
        .monospacedDigit()
    }
}
