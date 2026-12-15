// One control of a plugin in the menu's Controls card: its clean label (no leading icon, no trailing paperplane;
// honesty stays in fill intensity, tooltip and VoiceOver), the control itself, and a quiet inline error line on failure.
//
// What a control shows follows its state (HeadsetControls.h), never more than is known:
//   confirmed   solid accent fill (or native switch for queryable toggles)
//   unknown     unselected muted track ("—" for a number)
//   assumed     soft accent tint (accent.opacity(0.16)) + accent text; clicking again resends
//   pending     target immediately with a small spinner
//   failed      back to what was known, with the reason below (gone after 12 s, or when the menu closes)
//   unavailable dimmed and disabled, with one line of guidance above (HeadsetPluginControlsCard)
import BlueBloomEngine
import SwiftUI

struct PluginControlRow: View {
    let control: HeadsetControl
    let state: HeadsetControlState
    let isActionRunning: Bool
    let actionResult: PluginActionResult?
    let actions: PluginControlsActions

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch control.kind {
            case .toggle:
                HStack(spacing: 8) {
                    PluginControlLabel(control: control, state: state)
                    Spacer(minLength: 8)
                    PluginToggleControl(control: control, state: state) { value in
                        actions.setValue(value, control)
                    }
                }
            case .choice:
                PluginControlLabel(control: control, state: state)
                PluginSegmentedControl(control: control, state: state) { value in
                    actions.setValue(value, control)
                }
            case .slider, .stepper:
                PluginSliderControl(control: control, state: state) { value in
                    actions.setValue(value, control)
                }
            case .action:
                PluginActionButton(control: control, isRunning: isActionRunning, result: actionResult) {
                    actions.runAction(control)
                }
            @unknown default:
                PluginControlLabel(control: control, state: state)
            }
            if let failure {
                PluginInlineErrorHint(
                    reason: PluginText.reason(failure.kind),
                    id: failure.id,
                    retry: { retry() },
                    dismiss: { actions.clearError(control.key) }
                )
            }
        }
        .accessibilityElement(children: .contain)
    }

    // The failure shown under the control: a control's last error, or how an action's last run failed
    private var failure: (kind: HeadsetFailureKind, id: String)? {
        if let error = state.error {
            return (error.kind, "\(control.key)@\(error.at)")
        }
        // Not run (the headphones away, no link for it) is as much a failure to the user who pressed it
        if let result = actionResult, result.outcome == .failed || result.outcome == .notRun {
            return (result.failure, "\(control.key)@\(result.date.timeIntervalSinceReferenceDate)")
        }
        return nil
    }

    private func retry() {
        if control.kind == .action {
            actions.clearError(control.key)
            actions.runAction(control)
        } else {
            actions.retryControl(control)
        }
    }
}

// Clean control title with optional trailing figure and a mini spinner while writing or reading.
// Leading icons and trailing paperplanes are omitted; honesty stays in tooltips and VoiceOver.
struct PluginControlLabel: View {
    let control: HeadsetControl
    let state: HeadsetControlState
    var trailing: String?

    var body: some View {
        HStack(spacing: 5) {
            Text(verbatim: control.name)
                .font(.system(size: 12))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if state.pending != .none {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            }
            if let trailing {
                Spacer(minLength: 6)
                Text(verbatim: trailing)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(state.known == .confirmed || state.pending == .writing ? .primary : .secondary)
                    .lineLimit(1)
            }
        }
        .help(Text(verbatim: PluginText.stateTooltip(state, control: control) ?? ""))
    }
}

// The quiet line under a control after a failure: reason, Retry, ×. It goes after 12 s without a touch; the card clears
// the rest when the menu closes
struct PluginInlineErrorHint: View {
    let reason: String
    // Changes with each failure, so a new one gets its own 12 s
    let id: String
    let retry: () -> Void
    let dismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(verbatim: reason)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Retry", action: retry)
                .buttonStyle(.link)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help(Text("Dismiss"))
            .accessibilityLabel(Text("Dismiss"))
        }
        .font(.system(size: 11))
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
        .task(id: id) {
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            dismiss()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: reason))
    }
}

// Borderless soft-track segments (height 22 pt) distinguishing three states by fill intensity:
//   confirmed  solid accent fill + white semibold text
//   assumed    accent.opacity(0.16) fill + accent text (clickable again to resend)
//   pending    accent.opacity(0.20) fill + accent text
//   unknown    no active pill, muted secondary text
// When equalWidth is true (choice controls), segments share equal widths filling the full available width, and report
// their natural equal-slot width if they exceed the proposal so ViewThatFits can cleanly fall back to a Menu.
struct PluginSegments: View {
    struct Segment: Identifiable {
        let value: String
        let label: String
        var id: String { value }
    }

    enum Emphasis {
        case confirmed, pending, assumed
    }

    let segments: [Segment]
    let selected: String?
    let emphasis: Emphasis
    var equalWidth: Bool = false
    var tooltip: String? = nil
    let onSelect: (String) -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    static let height: CGFloat = 22
    private static let trackPadding: CGFloat = 2
    private static let itemHeight: CGFloat = height - trackPadding * 2

    var body: some View {
        Group {
            if equalWidth {
                EqualWidthHStack(spacing: 2) {
                    segmentButtons
                }
            } else {
                HStack(spacing: 2) {
                    segmentButtons
                }
            }
        }
        .padding(Self.trackPadding)
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(contrast == .increased ? 0.10 : 0.055)))
        .opacity(isEnabled ? 1 : 0.6)
        .help(Text(verbatim: tooltip ?? ""))
    }

    @ViewBuilder
    private var segmentButtons: some View {
        ForEach(segments) { segment in
            let chosen = segment.value == selected
            Button {
                onSelect(segment.value)
            } label: {
                Text(verbatim: segment.label)
                    .font(.system(size: 11, weight: chosen ? (emphasis == .confirmed ? .semibold : .medium) : .regular))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 9)
                    .frame(minWidth: equalWidth ? nil : 36, maxWidth: equalWidth ? .infinity : nil, minHeight: Self.itemHeight, maxHeight: Self.itemHeight)
                    .foregroundStyle(foreground(chosen: chosen))
                    .background { if chosen { chosenBackground } }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(chosen ? .isSelected : [])
        }
    }

    private func foreground(chosen: Bool) -> AnyShapeStyle {
        guard chosen else { return AnyShapeStyle(.secondary) }
        switch emphasis {
        case .confirmed: return AnyShapeStyle(.white)
        case .pending, .assumed: return AnyShapeStyle(Color.accentColor)
        }
    }

    static func emphasis(of state: HeadsetControlState) -> Emphasis {
        if state.pending == .writing { return .pending }
        return state.known == .confirmed ? .confirmed : .assumed
    }

    @ViewBuilder
    private var chosenBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        switch emphasis {
        case .confirmed:
            shape.fill(Color.accentColor)
        case .pending:
            shape.fill(Color.accentColor.opacity(contrast == .increased ? 0.30 : 0.20))
        case .assumed:
            shape.fill(Color.accentColor.opacity(contrast == .increased ? 0.26 : 0.16))
        }
    }
}

// Equal-width horizontal layout that fills the proposed width when every item fits in an equal slot, and reports its
// required width when any item would overflow so ViewThatFits falls back to a Menu cleanly.
private struct EqualWidthHStack: Layout {
    var spacing: CGFloat = 2

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let maxItemWidth = sizes.map(\.width).max() ?? 0
        let maxHeight = sizes.map(\.height).max() ?? 0
        let totalSpacing = spacing * CGFloat(max(subviews.count - 1, 0))
        let requiredWidth = maxItemWidth * CGFloat(subviews.count) + totalSpacing
        if let proposedWidth = proposal.width, proposedWidth.isFinite, requiredWidth <= proposedWidth {
            return CGSize(width: proposedWidth, height: maxHeight)
        }
        return CGSize(width: requiredWidth, height: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let totalSpacing = spacing * CGFloat(max(subviews.count - 1, 0))
        let slotWidth = max((bounds.width - totalSpacing) / CGFloat(subviews.count), 0)
        var x = bounds.minX
        for subview in subviews {
            subview.place(
                at: CGPoint(x: x, y: bounds.midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: slotWidth, height: bounds.height)
            )
            x += slotWidth + spacing
        }
    }
}
