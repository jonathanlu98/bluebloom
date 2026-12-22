// An action control: a full-row lightweight action bar (the only control kind keeping a leading icon).
// When the plugin asks for confirmation (confirm), tapping smoothly expands an inline confirmation strip inside the menu.
import BlueBloomEngine
import SwiftUI

struct PluginActionButton: View {
    let control: HeadsetControl
    let isRunning: Bool
    let result: PluginActionResult?
    let onRun: () -> Void
    @State private var confirming = false
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if control.confirm.isEmpty {
                    onRun()
                } else {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        confirming.toggle()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if PluginText.symbolExists(control.icon) {
                        Image(systemName: control.icon)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: control.name)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 6)
                    if isRunning {
                        ProgressView().controlSize(.mini)
                    } else if let result, result.outcome == .OK || result.outcome == .sent {
                        Image(systemName: PluginText.outcomeSymbol(result.outcome))
                            .font(.system(size: 11))
                            .foregroundStyle(PluginText.outcomeColor(result.outcome))
                            .help(result.outcome == .OK ? Text("The headphones confirmed it") : Text("Sent; the headphones don't confirm this"))
                            .accessibilityLabel(Text(verbatim: PluginText.outcome(result.outcome)))
                    } else {
                        Image(systemName: confirming ? "chevron.down" : "chevron.forward")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(hovering || confirming ? Color.primary.opacity(0.06) : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isRunning)
            .onHover { hovering = $0 }
            .padding(.horizontal, -6)

            if confirming {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: control.confirm)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Spacer()
                        Button("Cancel") {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                                confirming = false
                            }
                        }
                        .controlSize(.small)
                        Button {
                            confirming = false
                            onRun()
                        } label: {
                            Text(verbatim: control.name)
                        }
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.04)))
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}
