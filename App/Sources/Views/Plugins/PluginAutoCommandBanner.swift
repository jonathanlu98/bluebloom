// Compact (~28 pt) single-line notice when critical automatic commands did not take effect:
// 6 pt amber dot + concise summary (clicking opens Plugins settings) + inline Retry + ×.
// Lives in the top slot of HeadsetPluginControlsCard when controls exist, or stands alone cleanly when none do.
import BlueBloomEngine
import SwiftUI

struct PluginAutoCommandBannerView: View {
    let events: [PluginBannerEvent]
    let retryingKeys: Set<String>
    var inline: Bool = true
    let onRetryAll: () -> Void
    let onDismissAll: () -> Void
    let onOpenDetails: () -> Void
    @State private var hoveringText = false

    var body: some View {
        if let first = events.first {
            let anyRetrying = events.contains { retryingKeys.contains($0.key) }
            let allRetrying = events.allSatisfy { retryingKeys.contains($0.key) }
            let row = HStack(spacing: 6) {
                Button(action: onOpenDetails) {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(.orange)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(verbatim: summary(events, first: first))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(hoveringText ? .primary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                    }
                    .frame(minHeight: 20)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoveringText = $0 }
                .help(Text(verbatim: tooltip(events, first: first)))
                .accessibilityLabel(Text(verbatim: accessibilitySummary(events, first: first)))

                if anyRetrying {
                    ProgressView().controlSize(.mini)
                } else {
                    Button("Retry", action: onRetryAll)
                        .buttonStyle(.link)
                        .font(.system(size: 11))
                        .disabled(allRetrying)
                        .fixedSize()
                }

                Button(action: onDismissAll) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(Text("Dismiss"))
                .accessibilityLabel(Text("Dismiss"))
            }
            .frame(minHeight: 20)
            .accessibilityElement(children: .contain)

            if inline {
                row
            } else {
                row
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.06)))
            }
        }
    }

    private func summary(_ events: [PluginBannerEvent], first: PluginBannerEvent) -> String {
        if events.count == 1 {
            let name = first.name
            return String(localized: "\(name) failed")
        }
        let count = String(events.count)
        return String(localized: "\(count) auto-commands failed")
    }

    private func tooltip(_ events: [PluginBannerEvent], first: PluginBannerEvent) -> String {
        guard events.count == 1 else { return events.map(\.name).joined(separator: ", ") }
        let reason = PluginText.reason(first.kind)
        guard first.count > 1 else { return reason }
        let times = String(first.count)
        return String(localized: "\(reason) · \(times) times")
    }

    private func accessibilitySummary(_ events: [PluginBannerEvent], first: PluginBannerEvent) -> String {
        "\(summary(events, first: first)). \(tooltip(events, first: first))"
    }
}

// Compact (~28 pt) single-line notice when background automatic control queries failed (or were circuit-broken):
// 6 pt amber dot + concise summary (hover shows the concrete reason) + inline Retry + ×.
struct PluginControlReadFailureNoticeView: View {
    let failure: HeadsetControlError
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        let reason = PluginText.reason(failure.kind)
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(.orange)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("Couldn't read headphone settings")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .frame(minHeight: 20)
            .contentShape(Rectangle())
            .help(Text(verbatim: reason))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: "\(String(localized: "Couldn't read headphone settings")). \(reason)"))

            Button("Retry", action: onRetry)
                .buttonStyle(.link)
                .font(.system(size: 11))
                .fixedSize()

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(Text("Dismiss"))
            .accessibilityLabel(Text("Dismiss"))
        }
        .frame(minHeight: 20)
        .accessibilityElement(children: .contain)
    }
}

// Thin AppModel wrapper kept for callers that render the banner outside HeadsetPluginControlsSection
struct PluginAutoCommandBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    var inline: Bool = false

    var body: some View {
        PluginAutoCommandBannerView(
            events: model.visibleHealthEvents.map(PluginBannerEvent.init),
            retryingKeys: model.retryingHealthKeys,
            inline: inline,
            onRetryAll: { model.retryAllHealthEvents() },
            onDismissAll: { model.dismissAllHealthEvents() },
            onOpenDetails: {
                model.showPluginSettings()
                NSApp.activate(ignoringOtherApps: true)
                openSettings()
            }
        )
    }
}
