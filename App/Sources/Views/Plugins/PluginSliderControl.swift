// A slider or stepper control. Dragging only moves the figure next to the name (monospaced digits, so it does not jitter);
// the value is sent when the slider is let go. Stepper uses an equal-height (22 pt) borderless capsule [ −  4  + ]
// matching PluginSegments. "—" while unknown.
import BlueBloomEngine
import SwiftUI

struct PluginSliderControl: View {
    let control: HeadsetControl
    let state: HeadsetControlState
    let onSetValue: (Any) -> Void
    // While dragging: the value under the thumb, not sent yet
    @State private var draft: Double?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Group {
            if control.kind == .stepper {
                HStack(spacing: 8) {
                    PluginControlLabel(control: control, state: state)
                    Spacer(minLength: 8)
                    stepper
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    PluginControlLabel(control: control, state: state, trailing: figure)
                    Slider(value: Binding(get: { draft ?? shown ?? control.minimum }, set: { draft = onStep($0) }),
                           in: control.minimum...max(control.maximum, control.minimum + control.step)) { editing in
                        guard !editing, let value = draft else { return }
                        onSetValue(NSNumber(value: value))
                        draft = nil
                    }
                    .controlSize(.small)
                    .tint(state.known == .unknown && draft == nil && state.pending == .none ? .secondary : .accentColor)
                    .labelsHidden()
                    .accessibilityLabel(Text(verbatim: control.name))
                    .accessibilityValue(Text(verbatim: PluginText.stateDescription(state, control: control)))
                }
            }
        }
    }

    // The target while writing, otherwise the value known; nil while unknown
    private var shown: Double? {
        if state.pending == .writing, let target = state.pendingTarget as? NSNumber { return target.doubleValue }
        guard state.known != .unknown else { return nil }
        return (state.value as? NSNumber)?.doubleValue
    }

    private var figure: String {
        guard let value = draft ?? shown else { return "—" }
        return control.describeValue(NSNumber(value: value))
    }

    // Values are put on the plugin's steps from min (the engine does the same before encoding)
    private func onStep(_ value: Double) -> Double {
        guard control.step > 0 else { return value }
        let steps = ((value - control.minimum) / control.step).rounded()
        return min(max(control.minimum + steps * control.step, control.minimum), control.maximum)
    }

    // Unified 22 pt borderless capsule [ −  4  + ]
    private var stepper: some View {
        let atMin = (shown ?? .infinity) <= control.minimum
        let atMax = (shown ?? -.infinity) >= control.maximum
        return HStack(spacing: 0) {
            Button {
                step(by: -1)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 24, height: PluginSegments.height)
                    .foregroundStyle(atMin ? .tertiary : .secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(atMin)
            .accessibilityLabel(Text("Decrease"))

            Text(verbatim: figure)
                .font(.system(size: 11, weight: state.known == .confirmed ? .semibold : .medium))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .frame(minWidth: 34)
                .padding(.horizontal, 4)
                .lineLimit(1)

            Button {
                step(by: 1)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 24, height: PluginSegments.height)
                    .foregroundStyle(atMax ? .tertiary : .secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(atMax)
            .accessibilityLabel(Text("Increase"))
        }
        .frame(height: PluginSegments.height)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(contrast == .increased ? 0.10 : 0.055)))
        .opacity(isEnabled ? 1 : 0.6)
        .help(Text(verbatim: PluginText.stateTooltip(state, control: control) ?? ""))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: control.name))
        .accessibilityValue(Text(verbatim: PluginText.stateDescription(state, control: control)))
    }

    private var valueColor: AnyShapeStyle {
        if state.pending == .writing || state.known == .assumed { return AnyShapeStyle(Color.accentColor) }
        return state.known == .confirmed ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)
    }

    // From the value known or being written; from min when nothing is known
    private func step(by direction: Double) {
        let base = shown ?? control.minimum
        let value = state.known == .unknown && state.pending == .none ? control.minimum : onStep(base + direction * max(control.step, 0))
        onSetValue(NSNumber(value: value))
    }
}
