// The log of what plugin commands and controls did (AppModel.executionLog), newest first: time, what started it, the
// command, how long it took and how it went. Clicking a row opens the bytes exchanged, TX → and RX ← in hexadecimal, in a
// monospaced block that can be selected and copied. Normal outcomes use quiet monochrome icon + secondary text; only
// Failed keeps a subtle amber highlight.
import AppKit
import BlueBloomEngine
import SwiftUI

struct PluginExecutionLogView: View {
    let entries: [PluginLogEntry]
    // Shown in each row when the log mixes several plugins
    var showsPlugin = false
    // The newest this many
    var limit = 50
    let report: () -> String
    @State private var expanded: Set<UUID> = []
    @State private var copied = false

    var body: some View {
        let shown = Array(entries.suffix(limit).reversed())
        if shown.isEmpty {
            Text("Nothing has run yet.")
                .foregroundStyle(.secondary)
        }
        ForEach(shown) { entry in
            row(entry)
        }
        HStack {
            Spacer()
            if copied {
                Label("Copied", systemImage: "checkmark")
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            Button("Copy Diagnostic Report") { copy() }
        }
    }

    private func copy() {
        let text = report()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            withAnimation { copied = false }
        }
    }

    @ViewBuilder
    private func row(_ entry: PluginLogEntry) -> some View {
        let open = expanded.contains(entry.id)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if open { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: open ? "chevron.down" : "chevron.forward")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 10)
                    Text(entry.date, format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: subtitle(entry))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .layoutPriority(1)
                    Spacer(minLength: 4)
                    if let duration = entry.duration {
                        Text(verbatim: Format.milliseconds(duration * 1000))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    ResultBadge(outcome: entry.outcome)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Shows the bytes exchanged"))
            if open {
                frames(entry)
            }
        }
    }

    // What started it, and the plugin when several are listed
    private func subtitle(_ entry: PluginLogEntry) -> String {
        var parts = [PluginText.source(entry.source)]
        if showsPlugin, !entry.pluginIdentifier.isEmpty { parts.append(entry.pluginIdentifier) }
        if entry.failure != .none { parts.append(PluginText.reason(entry.failure)) }
        return parts.joined(separator: " · ")
    }

    private func frames(_ entry: PluginLogEntry) -> some View {
        var lines: [String] = []
        if let sent = entry.sent { lines.append("TX → \(HeadsetCommand.hex(from: sent))") }
        if let reply = entry.reply { lines.append("RX ← \(HeadsetCommand.hex(from: reply))") }
        if !entry.detail.isEmpty { lines.append(entry.detail) }
        if entry.attempts > 1 { lines.append(String(localized: "Attempts: \(String(entry.attempts))")) }
        return Text(verbatim: lines.isEmpty ? "—" : lines.joined(separator: "\n"))
            .font(.system(size: 11, design: .monospaced))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.primary.opacity(0.05)))
            .padding(.leading, 18)
    }
}

// Quiet outcome indicator: monochrome icon + secondary text for normal runs; faint amber capsule only for failures.
struct ResultBadge: View {
    let outcome: HeadsetCommandOutcome

    var body: some View {
        if outcome == .failed {
            Label {
                Text(verbatim: PluginText.outcome(outcome))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .labelStyle(.compact)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.orange)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.orange.opacity(0.10)))
            .fixedSize()
        } else {
            Label {
                Text(verbatim: PluginText.outcome(outcome))
            } icon: {
                Image(systemName: quietSymbol)
            }
            .labelStyle(.compact)
            .font(.system(size: 10.5))
            .foregroundStyle(.secondary)
            .fixedSize()
        }
    }

    private var quietSymbol: String {
        switch outcome {
        case .OK: return "checkmark.circle"
        case .sent: return "paperplane"
        default: return "minus.circle"
        }
    }
}
