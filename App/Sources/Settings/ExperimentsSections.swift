import BlueBloomEngine
import Combine
import SwiftUI

// Settings › Advanced › Experiments: the switches of BBExperiments, for investigating dropouts. Hidden until the version
// in Settings › About is Option-clicked (or `defaults write app.bluebloom BBShowExperiments -bool true`).
// Localized like the rest of Settings, since testers are asked to use it; only the list of changed switches stays in English, as
// its names match the log lines and diagnostics.
// The switches write the defaults only: the engine follows them by itself (BBExperimentsDidChangeNotification, StreamController)
struct ExperimentsSections: View {
    @AppStorage(BBExperimentsVisibleKey) private var visible = false
    @AppStorage(BBExperimentSlowABRKey) private var slowABR = false
    @AppStorage(BBExperimentInheritACLPriorityKey) private var inheritACLPriority = false
    @AppStorage(BBExperimentShortPacketsKey) private var shortPackets = true
    @State private var revision = 0

    // Computed from the live @AppStorage bindings so toggling never sees a stale BBExperiments cache before
    // NSUserDefaultsDidChangeNotification runs; test-harness values are read from BBExperiments.shared as well
    private var changedNames: [String] {
        _ = revision
        var names: [String] = []
        if slowABR { names.append("slow-abr") }
        if inheritACLPriority { names.append("inherit-acl-priority") }
        if !shortPackets { names.append("short-packets off") }
        let experiments = BBExperiments.shared
        if experiments.testSuspendAfterSeconds > 0 {
            names.append(String(format: "test-suspend (after %.0f s, resume after %.0f s)",
                                experiments.testSuspendAfterSeconds, experiments.testResumeAfterSeconds))
        }
        if experiments.autoConnect { names.append("auto-connect") }
        return names
    }

    var body: some View {
        let changed = changedNames
        Section {
            Toggle(isOn: $slowABR) {
                Text("Always use slow adaptive recovery")
                Text("Raises the bitrate more slowly after a dropout. Automatic on 2.4 GHz Wi-Fi and with a Bluetooth LE mouse.")
            }
            Toggle(isOn: $inheritACLPriority) {
                Text("Inherit the link priority from macOS")
                Text("Plays a moment of silence through macOS before taking over the headphones, so their link may keep its high priority. Changing this reconnects the headphones.")
            }
            Toggle(isOn: $shortPackets) {
                Text("Short packets with a Bluetooth LE mouse")
                Text("Sends SBC and aptX in shorter packets while a Bluetooth LE mouse or trackpad is connected. On by default; a change applies right away, without reconnecting.")
            }
            HStack {
                Group {
                    if changed.isEmpty {
                        Text("All switches are at their defaults.")
                    } else {
                        Text("Changed: \(changed.joined(separator: ", "))")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Reset to Defaults") { BBExperiments.resetAll() }
                    .disabled(changed.isEmpty)
                Button("Hide") { visible = false }
            }
        } header: {
            Text("Experiments")
        } footer: {
            Text("For investigating dropouts; none of these is proven to prevent them. Change one switch at a time to compare. Hide keeps the switches as they are; Option-click the version in About to show this again.")
        }
        .onReceive(NotificationCenter.default.publisher(for: .BBExperimentsDidChange).receive(on: DispatchQueue.main)) { _ in
            revision &+= 1
        }
    }
}
