// Pure data-driven Controls card (shared by the menu bar, Snapshot mode, and Plugin Studio preview) plus the thin
// AppModel-bound HeadsetPluginControlsSection shell.
//
// Layout: external SectionHeader("Controls") with a lightweight settings icon aligned to HEADPHONES below; inside the
// Card: optional ~28 pt inline failure notice at the top slot, guidance when unreachable, state controls (folding at 5
// with a 240 pt scroll cap), and unified button commands at the bottom.
import BlueBloomEngine
import SwiftUI

struct HeadsetPluginControlsCard: View {
    let controls: [HeadsetControl]
    var buttonCommands: [PluginCommandButtonItem] = []
    var bannerEvents: [PluginBannerEvent] = []
    var retryingBannerKeys: Set<String> = []
    var readFailure: HeadsetControlError? = nil
    let states: [String: HeadsetControlState]
    var runningActions: Set<String> = []
    var actionResults: [String: PluginActionResult] = [:]
    let available: Bool
    let reachable: Bool
    let canConnect: Bool
    var startsExpanded: Bool = false
    var showsHeader: Bool = true
    let actions: PluginControlsActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded: Bool
    @State private var contentHeight: CGFloat = 0

    init(
        controls: [HeadsetControl],
        buttonCommands: [PluginCommandButtonItem] = [],
        bannerEvents: [PluginBannerEvent] = [],
        retryingBannerKeys: Set<String> = [],
        readFailure: HeadsetControlError? = nil,
        states: [String: HeadsetControlState],
        runningActions: Set<String> = [],
        actionResults: [String: PluginActionResult] = [:],
        available: Bool,
        reachable: Bool,
        canConnect: Bool,
        startsExpanded: Bool = false,
        showsHeader: Bool = true,
        actions: PluginControlsActions
    ) {
        self.controls = controls
        self.buttonCommands = buttonCommands
        self.bannerEvents = bannerEvents
        self.retryingBannerKeys = retryingBannerKeys
        self.readFailure = readFailure
        self.states = states
        self.runningActions = runningActions
        self.actionResults = actionResults
        self.available = available
        self.reachable = reachable
        self.canConnect = canConnect
        self.startsExpanded = startsExpanded
        self.showsHeader = showsHeader
        self.actions = actions
        _expanded = State(initialValue: startsExpanded)
    }

    static let foldAt = 5
    static let foldedCount = 3
    static let maxExpandedHeight: CGFloat = 240

    var body: some View {
        let hasBody = !controls.isEmpty || !buttonCommands.isEmpty
        if hasBody {
            VStack(alignment: .leading, spacing: 6) {
                if showsHeader {
                    SectionHeader(title: "Controls") {
                        if let openSettings = actions.openSettings {
                            Button(action: openSettings) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18, height: 14)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .help(Text("Plugin settings"))
                            .accessibilityLabel(Text("Plugin settings"))
                        }
                    }
                }
                Card {
                    if !bannerEvents.isEmpty {
                        PluginAutoCommandBannerView(
                            events: bannerEvents,
                            retryingKeys: retryingBannerKeys,
                            inline: true,
                            onRetryAll: { actions.retryAllBannerEvents?() },
                            onDismissAll: { actions.dismissAllBannerEvents?() },
                            onOpenDetails: { actions.openSettings?() }
                        )
                        Divider()
                    }
                    if !controls.isEmpty {
                        if !available {
                            guidance
                        } else if bannerEvents.isEmpty, let readFailure {
                            PluginControlReadFailureNoticeView(
                                failure: readFailure,
                                onRetry: { actions.retryControlReadFailure?() },
                                onDismiss: { actions.dismissControlReadFailure?() }
                            )
                            Divider()
                        }
                        Group {
                            if controls.count >= Self.foldAt, expanded {
                                ScrollView {
                                    rows(controls)
                                        .background(GeometryReader { geometry in
                                            Color.clear.preference(key: ControlsHeightKey.self, value: geometry.size.height)
                                        })
                                }
                                .frame(height: min(max(contentHeight, 1), Self.maxExpandedHeight))
                                .onPreferenceChange(ControlsHeightKey.self) { contentHeight = $0 }
                            } else {
                                rows(controls.count >= Self.foldAt ? Array(controls.prefix(Self.foldedCount)) : controls)
                            }
                        }
                        .disabled(!available)
                        .opacity(available ? 1 : 0.45)
                        if controls.count >= Self.foldAt {
                            foldButton(hidden: controls.count - Self.foldedCount)
                        }
                    }
                    if !buttonCommands.isEmpty {
                        if !controls.isEmpty {
                            Divider()
                        }
                        PluginCommandButtonsStrip(items: buttonCommands) { command in
                            actions.runButton?(command)
                        }
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: expanded)
                .onDisappear { actions.clearAllErrors() }
            }
        } else if !bannerEvents.isEmpty {
            PluginAutoCommandBannerView(
                events: bannerEvents,
                retryingKeys: retryingBannerKeys,
                inline: false,
                onRetryAll: { actions.retryAllBannerEvents?() },
                onDismissAll: { actions.dismissAllBannerEvents?() },
                onOpenDetails: { actions.openSettings?() }
            )
        }
    }

    // Why the controls cannot be used now, and Connect when Blue Bloom can connect the headphones
    private var guidance: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
            Text(reachable ? "Waiting for the headphones to answer…" : "Connect the headphones to use their controls.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if canConnect, let connect = actions.connect {
                Button("Connect", action: connect)
                    .controlSize(.small)
            }
        }
        .font(.system(size: 11))
    }

    private func rows(_ controls: [HeadsetControl]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(controls, id: \.key) { control in
                PluginControlRow(
                    control: control,
                    state: states[control.key] ?? .unknown(),
                    isActionRunning: runningActions.contains(control.key),
                    actionResult: actionResults[control.key],
                    actions: actions
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func foldButton(hidden: Int) -> some View {
        Button {
            expanded.toggle()
        } label: {
            HStack(spacing: 4) {
                if expanded {
                    Text("Show less")
                } else {
                    Text("\(String(hidden)) more")
                }
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// Button-triggered commands (legacy format 2 / manual commands) rendered cleanly at the bottom of the Controls card.
// Grouped commands share a line of their own.
struct PluginCommandButtonsStrip: View {
    let items: [PluginCommandButtonItem]
    let onRun: (HeadsetCommand) -> Void

    private var lines: [[PluginCommandButtonItem]] {
        var order: [String] = []
        for item in items where !order.contains(item.groupKey) { order.append(item.groupKey) }
        return order.sorted { $0.isEmpty && !$1.isEmpty }.map { key in items.filter { $0.groupKey == key } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(lines, id: \.first?.id) { line in
                FlowLayout(spacing: 6) {
                    ForEach(line) { item in
                        button(item)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func button(_ item: PluginCommandButtonItem) -> some View {
        Button {
            onRun(item.command)
        } label: {
            HStack(spacing: 4) {
                if item.isRunning {
                    ProgressView().controlSize(.mini)
                } else if let outcome = item.outcome {
                    Image(systemName: outcome == .failed ? "exclamationmark.triangle"
                        : outcome == .notRun ? "xmark"
                        : outcome == .sent ? "paperplane.fill" : "checkmark")
                } else if PluginText.symbolExists(item.command.icon) {
                    Image(systemName: item.command.icon)
                }
                Text(verbatim: item.command.name).lineLimit(1).truncationMode(.middle)
            }
        }
        .controlSize(.small)
        .disabled(item.isRunning)
    }
}

// Thin AppModel shell for the live menu bar panel and Snapshot scenes
struct HeadsetPluginControlsSection: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    var startsExpanded: Bool = false

    var body: some View {
        let address = model.settings.activeDevice
        let reachable = model.isConnected || model.status == .system
        let buttonItems: [PluginCommandButtonItem] = {
            guard let address, reachable else { return [] }
            return model.commandButtons(for: address).map { command in
                let key = AppModel.buttonKey(address, command.identifier)
                return PluginCommandButtonItem(
                    command: command,
                    isRunning: model.runningCommands.contains(key),
                    outcome: model.buttonOutcomes[key]
                )
            }
        }()
        HeadsetPluginControlsCard(
            controls: model.activeControls,
            buttonCommands: buttonItems,
            bannerEvents: model.visibleHealthEvents.map(PluginBannerEvent.init),
            retryingBannerKeys: model.retryingHealthKeys,
            readFailure: model.controlReadFailure,
            states: model.controlStates,
            runningActions: model.runningActions,
            actionResults: model.actionResults,
            available: model.controlsAvailable,
            reachable: reachable,
            canConnect: model.canConnect,
            startsExpanded: startsExpanded,
            actions: PluginControlsActions(
                setValue: { value, control in model.setControlValue(value, for: control) },
                runAction: { control in model.runAction(control) },
                retryControl: { control in model.retryControl(control) },
                clearError: { key in model.clearControlError(key) },
                clearAllErrors: { model.clearControlErrors() },
                runButton: { command in
                    if let address { model.runButton(command, on: address) }
                },
                connect: { model.connectNow() },
                openSettings: {
                    model.showPluginSettings()
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                },
                retryAllBannerEvents: { model.retryAllHealthEvents() },
                dismissAllBannerEvents: { model.dismissAllHealthEvents() },
                retryControlReadFailure: { model.retryControlReadFailure() },
                dismissControlReadFailure: { model.dismissControlReadFailure() }
            )
        )
    }
}

private struct ControlsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
