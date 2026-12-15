// Pure data & callback types shared by the menu bar Controls card, Snapshot mode, and Plugin Studio preview.
// Zero dependency on AppModel so all three surfaces render the exact same control views.
import BlueBloomEngine
import Foundation

struct PluginActionResult: Equatable {
    let outcome: HeadsetCommandOutcome
    let failure: HeadsetFailureKind
    let date: Date
}

struct PluginBannerEvent: Identifiable, Equatable {
    let key: String
    let name: String
    let kind: HeadsetFailureKind
    let count: Int

    var id: String { key }

    init(key: String, name: String, kind: HeadsetFailureKind, count: Int = 1) {
        self.key = key
        self.name = name
        self.kind = kind
        self.count = count
    }

    init(_ event: HeadsetHealthEvent) {
        self.key = event.key
        self.name = event.name
        self.kind = event.kind
        self.count = Int(event.count)
    }
}

struct PluginCommandButtonItem: Identifiable, Equatable {
    let command: HeadsetCommand
    let groupKey: String
    let isRunning: Bool
    let outcome: HeadsetCommandOutcome?

    var id: String { command.identifier }

    init(command: HeadsetCommand, isRunning: Bool = false, outcome: HeadsetCommandOutcome? = nil) {
        self.command = command
        self.groupKey = command.group.isEmpty ? "" : "\(command.identifier.split(separator: "#").first ?? "")/\(command.group)"
        self.isRunning = isRunning
        self.outcome = outcome
    }

    static func == (lhs: PluginCommandButtonItem, rhs: PluginCommandButtonItem) -> Bool {
        lhs.command.identifier == rhs.command.identifier &&
        lhs.command.name == rhs.command.name &&
        lhs.groupKey == rhs.groupKey &&
        lhs.isRunning == rhs.isRunning &&
        lhs.outcome == rhs.outcome
    }
}

struct PluginControlsActions {
    var setValue: (Any, HeadsetControl) -> Void
    var runAction: (HeadsetControl) -> Void
    var retryControl: (HeadsetControl) -> Void
    var clearError: (String) -> Void
    var clearAllErrors: () -> Void
    var runButton: ((HeadsetCommand) -> Void)?
    var connect: (() -> Void)?
    var openSettings: (() -> Void)?
    var retryAllBannerEvents: (() -> Void)?
    var dismissAllBannerEvents: (() -> Void)?
    var retryControlReadFailure: (() -> Void)?
    var dismissControlReadFailure: (() -> Void)?

    init(
        setValue: @escaping (Any, HeadsetControl) -> Void = { _, _ in },
        runAction: @escaping (HeadsetControl) -> Void = { _ in },
        retryControl: @escaping (HeadsetControl) -> Void = { _ in },
        clearError: @escaping (String) -> Void = { _ in },
        clearAllErrors: @escaping () -> Void = {},
        runButton: ((HeadsetCommand) -> Void)? = nil,
        connect: (() -> Void)? = nil,
        openSettings: (() -> Void)? = nil,
        retryAllBannerEvents: (() -> Void)? = nil,
        dismissAllBannerEvents: (() -> Void)? = nil,
        retryControlReadFailure: (() -> Void)? = nil,
        dismissControlReadFailure: (() -> Void)? = nil
    ) {
        self.setValue = setValue
        self.runAction = runAction
        self.retryControl = retryControl
        self.clearError = clearError
        self.clearAllErrors = clearAllErrors
        self.runButton = runButton
        self.connect = connect
        self.openSettings = openSettings
        self.retryAllBannerEvents = retryAllBannerEvents
        self.dismissAllBannerEvents = dismissAllBannerEvents
        self.retryControlReadFailure = retryControlReadFailure
        self.dismissControlReadFailure = dismissControlReadFailure
    }
}
