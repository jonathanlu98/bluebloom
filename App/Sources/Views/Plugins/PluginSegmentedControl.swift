// A choice control: 2–4 equal-width borderless segments filling the card width while they fit, falling back via
// ViewThatFits to a borderless Menu when labels are too wide (e.g. German/French) or when there are 5+ options.
// Choosing the option already chosen sends it again.
import BlueBloomEngine
import SwiftUI

struct PluginSegmentedControl: View {
    let control: HeadsetControl
    let state: HeadsetControlState
    let onSetValue: (Any) -> Void

    // Five options or more do not fit as segments in the menu's width in any language
    static let menuThreshold = 5

    var body: some View {
        Group {
            if control.options.count >= Self.menuThreshold {
                menu
            } else {
                ViewThatFits(in: .horizontal) {
                    segments
                    menu
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: control.name))
        .accessibilityValue(Text(verbatim: PluginText.stateDescription(state, control: control)))
    }

    private var selected: String? {
        if state.pending == .writing { return state.pendingTarget as? String }
        return state.known == .unknown ? nil : state.value as? String
    }

    private var segments: some View {
        PluginSegments(
            segments: control.options.map { .init(value: $0.value, label: $0.label) },
            selected: selected,
            emphasis: PluginSegments.emphasis(of: state),
            equalWidth: true,
            tooltip: PluginText.stateTooltip(state, control: control)
        ) { value in
            onSetValue(value)
        }
    }

    // Each option is a switch in the menu, so the chosen one has its checkmark and choosing it again sends it again
    private var menu: some View {
        Menu {
            ForEach(control.options, id: \.value) { option in
                Toggle(isOn: Binding(get: { selected == option.value }, set: { _ in onSetValue(option.value) })) {
                    Text(verbatim: option.label)
                }
            }
        } label: {
            Text(verbatim: selected.flatMap { control.option(withValue: $0)?.label } ?? "—")
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .menuStyle(.borderlessButton)
        .help(Text(verbatim: PluginText.stateTooltip(state, control: control) ?? ""))
        // Its height only: a long option label is cut short instead of widening the 348 pt card
        .fixedSize(horizontal: false, vertical: true)
    }
}
