// Shared form building blocks for Plugin Studio's Visual editor:
// - LocalizedTextFieldRow (single-line primary text + expandable multi-language dictionary without flattening)
// - TransportEditorSection (enforces service requirement before channel)
// - StepsListEditor (send hex / send frame+body / wait / expect)
// - ConditionEditorView (5-key when/success conditions)
// - AdvancedDisclosureHeader (80/20 progressive disclosure with configured count)
import BlueBloomEngine
import SwiftUI

// MARK: - Progressive Disclosure Header

struct AdvancedDisclosureHeader: View {
    let title: LocalizedStringKey
    let configuredCount: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
            if configuredCount > 0 {
                let count = String(configuredCount)
                Text("\(count) configured")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
        }
    }
}

// MARK: - Lossless Numeric Fields (never truncate IEEE-754 doubles or swallow "." / "-" mid-typing)

struct OptionalDoubleField: View {
    let label: LocalizedStringKey
    let prompt: Text
    @Binding var value: Double?
    var onChange: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(_ label: LocalizedStringKey, prompt: String = "", value: Binding<Double?>, onChange: @escaping () -> Void) {
        self.label = label
        self.prompt = Text(verbatim: prompt)
        self._value = value
        self.onChange = onChange
        self._text = State(initialValue: value.wrappedValue.map { JSONValue.formatNumber($0) } ?? "")
    }

    init(_ label: LocalizedStringKey, localizedPrompt: LocalizedStringKey, value: Binding<Double?>, onChange: @escaping () -> Void) {
        self.label = label
        self.prompt = Text(localizedPrompt)
        self._value = value
        self.onChange = onChange
        self._text = State(initialValue: value.wrappedValue.map { JSONValue.formatNumber($0) } ?? "")
    }

    private var formattedValue: String {
        value.map { JSONValue.formatNumber($0) } ?? ""
    }

    var body: some View {
        TextField(text: $text, prompt: prompt) {
            Text(label)
        }
        .focused($isFocused)
        .onChange(of: value) { _, newValue in
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if isFocused {
                if let newValue, let parsed = Double(trimmed), parsed == newValue {
                    return
                }
                if newValue == nil, trimmed.isEmpty || Self.isIntermediateNumber(trimmed) {
                    return
                }
            }
            let nextText = newValue.map { JSONValue.formatNumber($0) } ?? ""
            if text != nextText {
                text = nextText
            }
        }
        .onChange(of: text) { _, newText in
            let trimmed = newText.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if value != nil {
                    value = nil
                    onChange()
                }
            } else if !Self.isIntermediateNumber(trimmed), let parsed = Double(trimmed), parsed.isFinite {
                if value != parsed {
                    value = parsed
                    onChange()
                }
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                commitText()
            }
        }
        .onSubmit {
            commitText()
        }
    }

    private func commitText() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            if value != nil {
                value = nil
                onChange()
            }
            text = ""
        } else if let parsed = Double(trimmed), parsed.isFinite {
            if value != parsed {
                value = parsed
                onChange()
            }
            text = JSONValue.formatNumber(parsed)
        } else {
            text = formattedValue
        }
    }

    static func isIntermediateNumber(_ s: String) -> Bool {
        if s == "-" || s == "+" || s == "." || s == "-." || s == "+." { return true }
        if s.hasSuffix(".") || s.hasSuffix("e") || s.hasSuffix("E")
            || s.hasSuffix("e-") || s.hasSuffix("E-")
            || s.hasSuffix("e+") || s.hasSuffix("E+") {
            return true
        }
        return false
    }
}

struct DoubleField: View {
    let label: LocalizedStringKey
    let prompt: Text
    @Binding var value: Double
    var clamp: ClosedRange<Double>? = nil
    var onChange: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(_ label: LocalizedStringKey, prompt: String = "", value: Binding<Double>, clamp: ClosedRange<Double>? = nil, onChange: @escaping () -> Void) {
        self.label = label
        self.prompt = Text(verbatim: prompt)
        self._value = value
        self.clamp = clamp
        self.onChange = onChange
        self._text = State(initialValue: JSONValue.formatNumber(value.wrappedValue))
    }

    init(_ label: LocalizedStringKey, localizedPrompt: LocalizedStringKey, value: Binding<Double>, clamp: ClosedRange<Double>? = nil, onChange: @escaping () -> Void) {
        self.label = label
        self.prompt = Text(localizedPrompt)
        self._value = value
        self.clamp = clamp
        self.onChange = onChange
        self._text = State(initialValue: JSONValue.formatNumber(value.wrappedValue))
    }

    private func clamped(_ raw: Double) -> Double {
        guard let clamp else { return raw }
        return min(max(raw, clamp.lowerBound), clamp.upperBound)
    }

    var body: some View {
        TextField(text: $text, prompt: prompt) {
            Text(label)
        }
        .focused($isFocused)
        .onChange(of: value) { _, newValue in
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if isFocused {
                if let parsed = Double(trimmed), clamped(parsed) == newValue {
                    return
                }
                if trimmed.isEmpty || OptionalDoubleField.isIntermediateNumber(trimmed) {
                    return
                }
            }
            let nextText = JSONValue.formatNumber(newValue)
            if text != nextText {
                text = nextText
            }
        }
        .onChange(of: text) { _, newText in
            let trimmed = newText.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !OptionalDoubleField.isIntermediateNumber(trimmed),
                  let parsed = Double(trimmed), parsed.isFinite else { return }
            let target = clamped(parsed)
            if value != target {
                value = target
                onChange()
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                commitText()
            }
        }
        .onSubmit {
            commitText()
        }
    }

    private func commitText() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let parsed = Double(trimmed), parsed.isFinite {
            let target = clamped(parsed)
            if value != target {
                value = target
                onChange()
            }
            text = JSONValue.formatNumber(target)
        } else {
            text = JSONValue.formatNumber(value)
        }
    }
}

struct OptionalIntField: View {
    let label: LocalizedStringKey
    let prompt: Text
    @Binding var value: Int?
    var onChange: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(_ label: LocalizedStringKey, prompt: String = "", value: Binding<Int?>, onChange: @escaping () -> Void) {
        self.label = label
        self.prompt = Text(verbatim: prompt)
        self._value = value
        self.onChange = onChange
        self._text = State(initialValue: value.wrappedValue.map(String.init) ?? "")
    }

    var body: some View {
        TextField(text: $text, prompt: prompt) {
            Text(label)
        }
        .focused($isFocused)
        .onChange(of: value) { _, newValue in
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if isFocused {
                if let newValue, let parsed = Int(trimmed), parsed == newValue {
                    return
                }
                if newValue == nil, trimmed.isEmpty || trimmed == "-" || trimmed == "+" {
                    return
                }
            }
            let nextText = newValue.map(String.init) ?? ""
            if text != nextText {
                text = nextText
            }
        }
        .onChange(of: text) { _, newText in
            let trimmed = newText.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if value != nil {
                    value = nil
                    onChange()
                }
            } else if trimmed != "-", trimmed != "+", let parsed = Int(trimmed) {
                if value != parsed {
                    value = parsed
                    onChange()
                }
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                commitText()
            }
        }
        .onSubmit {
            commitText()
        }
    }

    private func commitText() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            if value != nil {
                value = nil
                onChange()
            }
            text = ""
        } else if let parsed = Int(trimmed) {
            if value != parsed {
                value = parsed
                onChange()
            }
            text = String(parsed)
        } else {
            text = value.map(String.init) ?? ""
        }
    }
}

struct IntField: View {
    let label: LocalizedStringKey
    let prompt: Text
    @Binding var value: Int
    var onChange: () -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(_ label: LocalizedStringKey, prompt: String = "", value: Binding<Int>, onChange: @escaping () -> Void) {
        self.label = label
        self.prompt = Text(verbatim: prompt)
        self._value = value
        self.onChange = onChange
        self._text = State(initialValue: String(value.wrappedValue))
    }

    var body: some View {
        TextField(text: $text, prompt: prompt) {
            Text(label)
        }
        .focused($isFocused)
        .onChange(of: value) { _, newValue in
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if isFocused {
                if let parsed = Int(trimmed), parsed == newValue {
                    return
                }
                if trimmed.isEmpty || trimmed == "-" || trimmed == "+" {
                    return
                }
            }
            let nextText = String(newValue)
            if text != nextText {
                text = nextText
            }
        }
        .onChange(of: text) { _, newText in
            let trimmed = newText.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, trimmed != "-", trimmed != "+", let parsed = Int(trimmed) else { return }
            if value != parsed {
                value = parsed
                onChange()
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                commitText()
            }
        }
        .onSubmit {
            commitText()
        }
    }

    private func commitText() {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if let parsed = Int(trimmed) {
            if value != parsed {
                value = parsed
                onChange()
            }
            text = String(parsed)
        } else {
            text = String(value)
        }
    }
}

// MARK: - Localized Text Editor (single-line primary + expandable multi-language rows)

struct LocalizedDictionaryToggleButton: View {
    @Binding var value: LocalizedTextDraft
    @Binding var expanded: Bool
    var onChange: () -> Void

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                if !value.isLocalizedDictionary {
                    value.upgradeToLocalized()
                    onChange()
                    expanded = true
                } else {
                    expanded.toggle()
                }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "globe")
                if value.isLocalizedDictionary {
                    Text(verbatim: String(value.languageCount))
                        .monospacedDigit()
                }
            }
            .font(.caption)
            .foregroundStyle(value.isLocalizedDictionary ? Color.accentColor : .secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.05)))
        }
        .buttonStyle(.plain)
        .help(Text("Edit translations for multiple languages"))
    }
}

struct LocalizedDictionaryRows: View {
    @Binding var value: LocalizedTextDraft
    @Binding var expanded: Bool
    var onChange: () -> Void

    private static let commonLanguages = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es", "fa"]

    var body: some View {
        if case .localized(let entries) = value {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(entries) { entry in
                    let entryID = entry.id
                    HStack(spacing: 6) {
                        TextField(text: Binding(
                            get: {
                                guard case .localized(let current) = value,
                                      let found = current.first(where: { $0.id == entryID }) else { return "" }
                                return found.language
                            },
                            set: { newLang in
                                guard case .localized(var current) = value,
                                      let i = current.firstIndex(where: { $0.id == entryID }) else { return }
                                current[i].language = newLang
                                value = .localized(current)
                                onChange()
                            }
                        ), prompt: Text(verbatim: "en")) {
                            EmptyView()
                        }
                        .labelsHidden()
                        .frame(width: 68)
                        .font(.caption.monospaced())

                        TextField(text: Binding(
                            get: {
                                guard case .localized(let current) = value,
                                      let found = current.first(where: { $0.id == entryID }) else { return "" }
                                return found.text
                            },
                            set: { newText in
                                guard case .localized(var current) = value,
                                      let i = current.firstIndex(where: { $0.id == entryID }) else { return }
                                current[i].text = newText
                                value = .localized(current)
                                onChange()
                            }
                        )) {
                            EmptyView()
                        }
                        .labelsHidden()
                        .font(.callout)

                        Button {
                            guard case .localized(var current) = value else { return }
                            current.removeAll { $0.id == entryID }
                            if current.isEmpty {
                                value = .plain("")
                                expanded = false
                            } else {
                                value = .localized(current)
                            }
                            onChange()
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(Text("Remove language"))
                    }
                }

                HStack(spacing: 8) {
                    Button {
                        guard case .localized(var current) = value else { return }
                        let used = Set(current.map(\.language))
                        let next = Self.commonLanguages.first { !used.contains($0) } ?? "en"
                        current.append(LocalizedTextEntry(language: next, text: ""))
                        value = .localized(current)
                        onChange()
                    } label: {
                        Label("Add Language", systemImage: "plus")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)

                    Spacer()

                    if entries.count <= 1 {
                        Button("Use Single Text") {
                            value.flattenToPlain()
                            expanded = false
                            onChange()
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.035)))
        }
    }
}

struct LocalizedTextFieldRow: View {
    let label: LocalizedStringKey
    var prompt: LocalizedStringKey = ""
    @Binding var value: LocalizedTextDraft
    var onChange: () -> Void

    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(text: Binding(
                    get: { value.primaryText() },
                    set: {
                        value.setPrimaryText($0)
                        onChange()
                    }
                ), prompt: Text(prompt)) {
                    Text(label)
                }

                LocalizedDictionaryToggleButton(
                    value: $value,
                    expanded: $expanded,
                    onChange: onChange
                )
            }

            if expanded, value.isLocalizedDictionary {
                LocalizedDictionaryRows(
                    value: $value,
                    expanded: $expanded,
                    onChange: onChange
                )
            }
        }
    }
}

struct OptionalLocalizedTextFieldRow: View {
    let label: LocalizedStringKey
    var prompt: LocalizedStringKey = "Optional"
    @Binding var value: LocalizedTextDraft?
    var onChange: () -> Void

    var body: some View {
        LocalizedTextFieldRow(
            label: label,
            prompt: prompt,
            value: Binding(
                get: { value ?? .plain("") },
                set: { updated in
                    value = updated.isEmpty && !updated.isLocalizedDictionary ? nil : updated
                }
            ),
            onChange: onChange
        )
    }
}

// MARK: - Transport Editor (Enforces Service before Channel)

struct TransportEditorView: View {
    var title: LocalizedStringKey = "Custom transport"
    @Binding var transport: TransportDraft?
    var onChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(title, isOn: Binding(
                get: { transport != nil },
                set: { on in
                    transport = on ? TransportDraft(type: "rfcomm", service: "spp", channel: nil) : nil
                    onChange()
                }
            ))

            if let current = transport {
                let serviceTrimmed = current.service.trimmingCharacters(in: .whitespacesAndNewlines)
                VStack(alignment: .leading, spacing: 6) {
                    TextField(text: Binding(
                        get: { transport?.service ?? "" },
                        set: { newService in
                            guard var copy = transport else { return }
                            copy.service = newService
                            if newService.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                copy.channel = nil
                            }
                            transport = copy
                            onChange()
                        }
                    ), prompt: Text(verbatim: "spp, 0x1101, or 128-bit UUID")) {
                        Text("Service UUID")
                    }
                    .font(.body.monospaced())

                    HStack {
                        Toggle("Fixed RFCOMM channel", isOn: Binding(
                            get: { transport?.channel != nil },
                            set: { on in
                                guard var copy = transport else { return }
                                copy.channel = on ? 1 : nil
                                transport = copy
                                onChange()
                            }
                        ))
                        .disabled(serviceTrimmed.isEmpty)

                        if let ch = current.channel, !serviceTrimmed.isEmpty {
                            Stepper(value: Binding(
                                get: { transport?.channel ?? ch },
                                set: { newVal in
                                    guard var copy = transport else { return }
                                    copy.channel = max(1, min(30, newVal))
                                    transport = copy
                                    onChange()
                                }
                            ), in: 1...30) {
                                Text(verbatim: "\(ch)")
                                    .monospacedDigit()
                            }
                        }
                    }

                    if serviceTrimmed.isEmpty {
                        Text("Name a service (\"spp\" or UUID) before fixing a channel.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.035)))
            }
        }
    }
}

// MARK: - Steps List Editor

struct StepsListEditor: View {
    @Binding var steps: [CommandStepDraft]
    let frameNames: [String]
    var onChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { idx, step in
                stepCard(index: idx, step: step)
            }

            HStack(spacing: 8) {
                Menu {
                    Button("Send Raw Hex") {
                        steps.append(CommandStepDraft(kind: .sendHex("5A 00 06")))
                        onChange()
                    }
                    Button("Send Frame Template") {
                        steps.append(CommandStepDraft(kind: .sendFrame(frameName: frameNames.first ?? "", body: "01 00", extraKeys: ExtraKeyList())))
                        onChange()
                    }
                    .disabled(frameNames.isEmpty)
                    Divider()
                    Button("Expect Reply") {
                        steps.append(CommandStepDraft(kind: .expect(pattern: "5A ?? *", timeout: 1, onFail: nil, nack: "")))
                        onChange()
                    }
                    Button("Wait") {
                        steps.append(CommandStepDraft(kind: .wait(0.5)))
                        onChange()
                    }
                } label: {
                    Label("Add Step", systemImage: "plus")
                }
                .disabled(steps.count >= Int(HeadsetCommandMaxSteps))
                .fixedSize()
                Spacer()
            }
        }
    }

    private func stepIndex(for id: UUID) -> Int? {
        steps.firstIndex { $0.id == id }
    }

    private func currentStep(for id: UUID) -> CommandStepDraft? {
        steps.first { $0.id == id }
    }

    private func mutateStep(_ id: UUID, notify: Bool = true, _ body: (inout CommandStepDraft) -> Void) {
        guard let i = stepIndex(for: id) else { return }
        body(&steps[i])
        if notify { onChange() }
    }

    @ViewBuilder
    private func stepCard(index: Int, step: CommandStepDraft) -> some View {
        let stepID = step.id
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: "#\(index + 1)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(stepTitle(step.kind))
                    .font(.caption.weight(.medium))
                Spacer()
                Button {
                    guard let i = stepIndex(for: stepID), i > 0 else { return }
                    steps.swapAt(i, i - 1)
                    onChange()
                } label: {
                    Image(systemName: "chevron.up").font(.caption2)
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)

                Button {
                    guard let i = stepIndex(for: stepID), i + 1 < steps.count else { return }
                    steps.swapAt(i, i + 1)
                    onChange()
                } label: {
                    Image(systemName: "chevron.down").font(.caption2)
                }
                .buttonStyle(.borderless)
                .disabled(index + 1 >= steps.count)

                Button(role: .destructive) {
                    guard steps.count > 1 else { return }
                    steps.removeAll { $0.id == stepID }
                    onChange()
                } label: {
                    Image(systemName: "trash").font(.caption2)
                }
                .buttonStyle(.borderless)
                .disabled(steps.count <= 1)
            }

            switch step.kind {
            case .sendHex:
                TextField(text: Binding(
                    get: {
                        if case .sendHex(let hex) = currentStep(for: stepID)?.kind { return hex }
                        return ""
                    },
                    set: { newVal in
                        mutateStep(stepID) { $0.kind = .sendHex(newVal) }
                    }
                ), prompt: Text(verbatim: "5A 00 06 00 ...")) {
                    Text("Hex")
                }
                .font(.system(size: 12, design: .monospaced))

            case .sendFrame:
                HStack(spacing: 8) {
                    Picker("Frame", selection: Binding(
                        get: {
                            if case .sendFrame(let frameName, _, _) = currentStep(for: stepID)?.kind { return frameName }
                            return ""
                        },
                        set: { newVal in
                            mutateStep(stepID) { s in
                                if case .sendFrame(_, let body, let extras) = s.kind {
                                    s.kind = .sendFrame(frameName: newVal, body: body, extraKeys: extras)
                                }
                            }
                        }
                    )) {
                        Text("None").tag("")
                        ForEach(frameNames, id: \.self) { name in
                            Text(verbatim: name).tag(name)
                        }
                    }
                    .frame(maxWidth: 160)

                    TextField(text: Binding(
                        get: {
                            if case .sendFrame(_, let body, _) = currentStep(for: stepID)?.kind { return body }
                            return ""
                        },
                        set: { newVal in
                            mutateStep(stepID) { s in
                                if case .sendFrame(let frameName, _, let extras) = s.kind {
                                    s.kind = .sendFrame(frameName: frameName, body: newVal, extraKeys: extras)
                                }
                            }
                        }
                    ), prompt: Text(verbatim: "2B A2 01 01 01")) {
                        Text("Body")
                    }
                    .font(.system(size: 12, design: .monospaced))
                }

            case .wait:
                HStack {
                    Text("Seconds")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    DoubleField(
                        "Seconds",
                        prompt: "0.5",
                        value: Binding(
                            get: {
                                if case .wait(let seconds) = currentStep(for: stepID)?.kind { return seconds }
                                return 0
                            },
                            set: { newVal in
                                mutateStep(stepID, notify: false) { $0.kind = .wait(max(0, min(10, newVal))) }
                            }
                        ),
                        clamp: 0...10,
                        onChange: onChange
                    )
                    .labelsHidden()
                    .frame(width: 72)
                    .monospacedDigit()
                    Text(verbatim: "s")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

            case .expect:
                VStack(alignment: .leading, spacing: 6) {
                    TextField(text: Binding(
                        get: {
                            if case .expect(let pattern, _, _, _) = currentStep(for: stepID)?.kind { return pattern }
                            return ""
                        },
                        set: { newVal in
                            mutateStep(stepID) { s in
                                if case .expect(_, let timeout, let onFail, let nack) = s.kind {
                                    s.kind = .expect(pattern: newVal, timeout: timeout, onFail: onFail, nack: nack)
                                }
                            }
                        }
                    ), prompt: Text(verbatim: "5A ?? ?? 00 2B A2 *")) {
                        Text("Match")
                    }
                    .font(.system(size: 12, design: .monospaced))

                    HStack(spacing: 10) {
                        TextField(text: Binding(
                            get: {
                                if case .expect(_, _, _, let nack) = currentStep(for: stepID)?.kind { return nack }
                                return ""
                            },
                            set: { newVal in
                                mutateStep(stepID) { s in
                                    if case .expect(let pattern, let timeout, let onFail, _) = s.kind {
                                        s.kind = .expect(pattern: pattern, timeout: timeout, onFail: onFail, nack: newVal)
                                    }
                                }
                            }
                        ), prompt: Text("Optional NACK pattern")) {
                            Text("NACK")
                        }
                        .font(.system(size: 11.5, design: .monospaced))

                        OptionalDoubleField(
                            "Timeout",
                            prompt: "1",
                            value: Binding(
                                get: {
                                    if case .expect(_, let timeout, _, _) = currentStep(for: stepID)?.kind { return timeout }
                                    return nil
                                },
                                set: { parsed in
                                    mutateStep(stepID, notify: false) { s in
                                        if case .expect(let pattern, _, let onFail, let nack) = s.kind {
                                            s.kind = .expect(pattern: pattern, timeout: parsed, onFail: onFail, nack: nack)
                                        }
                                    }
                                }
                            ),
                            onChange: onChange
                        )
                        .frame(width: 96)

                        Picker("On fail", selection: Binding(
                            get: {
                                if case .expect(_, _, let onFail, _) = currentStep(for: stepID)?.kind { return onFail ?? .stop }
                                return .stop
                            },
                            set: { newVal in
                                mutateStep(stepID) { s in
                                    if case .expect(let pattern, let timeout, _, let nack) = s.kind {
                                        s.kind = .expect(pattern: pattern, timeout: timeout, onFail: newVal == .stop ? nil : newVal, nack: nack)
                                    }
                                }
                            }
                        )) {
                            Text("Stop").tag(StepOnFailOption.stop)
                            Text("Continue").tag(StepOnFailOption.continue)
                        }
                        .frame(width: 140)
                    }
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.035)))
    }

    private func stepTitle(_ kind: CommandStepDraft.Kind) -> LocalizedStringKey {
        switch kind {
        case .sendHex: return "Send Hex"
        case .sendFrame: return "Send Frame"
        case .wait: return "Wait"
        case .expect: return "Expect Reply"
        }
    }
}

// MARK: - Condition Editor (when / success)

struct ConditionEditorView: View {
    let title: LocalizedStringKey
    @Binding var condition: ConditionDraft?
    var onChange: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(title, isOn: Binding(
                get: { condition != nil },
                set: { on in
                    condition = on ? ConditionDraft() : nil
                    onChange()
                }
            ))

            if condition != nil {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(text: binding(\.codecOffered), prompt: Text(verbatim: "LDAC")) {
                        Text("Codec offered")
                    }
                    TextField(text: binding(\.codecNotOffered), prompt: Text(verbatim: "LDAC")) {
                        Text("Codec not offered")
                    }
                    TextField(text: binding(\.codecInUse), prompt: Text(verbatim: "AAC")) {
                        Text("Codec in use")
                    }
                    TextField(text: binding(\.codecNotInUse), prompt: Text(verbatim: "LDAC")) {
                        Text("Codec not in use")
                    }
                    Picker("Connection", selection: binding(\.connection)) {
                        Text("Any").tag("")
                        Text(verbatim: "Blue Bloom").tag("blueBloom")
                        Text(verbatim: "macOS").tag("macOS")
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.035)))
            }
        }
    }

    private func binding(_ keyPath: WritableKeyPath<ConditionDraft, String>) -> Binding<String> {
        Binding(
            get: { condition?[keyPath: keyPath] ?? "" },
            set: { newVal in
                guard var copy = condition else { return }
                copy[keyPath: keyPath] = newVal
                condition = copy
                onChange()
            }
        )
    }
}
