// Words for what plugins do, shared by the menu and Settings: why a command or control operation failed (one plain reason
// per HeadsetFailureKind; the English detail stays in the log and the diagnostic report), when a command runs, what started
// a run and how it went.
import BlueBloomEngine
import SwiftUI

enum PluginText {
    static func reason(_ kind: HeadsetFailureKind) -> String {
        switch kind {
        case .notConnected: return String(localized: "The headphones aren't connected")
        case .serviceMissing: return String(localized: "The headphones don't offer the channel this plugin uses")
        case .channelRefused: return String(localized: "The channel is in use by macOS or a phone app")
        case .channelClosed: return String(localized: "The headphones closed the channel — if Retry keeps failing, restart the headphones or disconnect their phone app")
        case .openTimeout: return String(localized: "Bluetooth didn't open the channel in time")
        case .writeFailed: return String(localized: "Couldn't send to the headphones")
        case .noReply: return String(localized: "No answer from the headphones")
        case .nack: return String(localized: "The headphones refused it")
        case .parseMismatch: return String(localized: "The headphones' answer couldn't be read")
        case .successNotMet: return String(localized: "Sent, but it didn't take effect")
        case .budgetExceeded: return String(localized: "It ran out of time")
        case .pluginInvalid: return String(localized: "The plugin can't do this")
        case .permission: return String(localized: "Bluetooth access is off for Blue Bloom")
        case .busy: return String(localized: "The headphones were busy with other commands")
        default: return String(localized: "It didn't work")
        }
    }

    static func trigger(_ trigger: HeadsetCommandTrigger) -> String {
        switch trigger {
        case .button: return String(localized: "Menu button")
        case .beforeCodecSelection: return String(localized: "On connecting")
        case .codecSelected: return String(localized: "Once the codec is chosen")
        case .streamStart: return String(localized: "When playback starts")
        case .streamPause: return String(localized: "When playback pauses")
        case .beforeDisconnect: return String(localized: "Before disconnecting")
        case .systemConnected: return String(localized: "Connected through macOS")
        case .appEnabled: return String(localized: "Blue Bloom turned on")
        case .appDisabling: return String(localized: "Blue Bloom turning off")
        case .appQuitting: return String(localized: "Blue Bloom quitting")
        case .wake: return String(localized: "Mac woke up")
        case .linkReady: return String(localized: "Headphones ready")
        case .reconnected: return String(localized: "Headphones reconnected")
        @unknown default: return HeadsetCommand.name(of: trigger)
        }
    }

    static func source(_ source: PluginLogEntry.Source) -> String {
        switch source {
        case .automatic(let trigger): return Self.trigger(trigger)
        case .control: return String(localized: "Menu control")
        case .button: return String(localized: "Menu button")
        case .test: return String(localized: "Test")
        case .retry: return String(localized: "Retry")
        }
    }

    static func outcome(_ outcome: HeadsetCommandOutcome) -> String {
        switch outcome {
        case .OK: return String(localized: "Confirmed")
        case .sent: return String(localized: "Sent")
        case .failed: return String(localized: "Failed")
        default: return String(localized: "Not run")
        }
    }

    // A mark for how a run went: only an answer from the headphones earns a checkmark; bytes handed over without one are
    // just sent (a neutral paper plane)
    static func outcomeSymbol(_ outcome: HeadsetCommandOutcome) -> String {
        switch outcome {
        case .OK: return "checkmark.circle.fill"
        case .sent: return "paperplane.fill"
        case .failed: return "exclamationmark.triangle.fill"
        default: return "minus.circle"
        }
    }

    static func outcomeColor(_ outcome: HeadsetCommandOutcome) -> Color {
        switch outcome {
        case .OK: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }

    // A control's value as the plugin describes it ("Sound quality", "6 dB"); "—" while unknown
    static func value(_ value: Any?, of control: HeadsetControl) -> String {
        guard let value else { return "—" }
        if control.kind == .toggle, let text = value as? String, let option = control.option(withValue: text) {
            return PluginToggleControl.label(option)
        }
        return control.describeValue(value)
    }

    // What VoiceOver says about a control's state, besides its value
    static func stateDescription(_ state: HeadsetControlState, control: HeadsetControl) -> String {
        if state.pending == .writing {
            let target = Self.value(state.pendingTarget, of: control)
            return String(localized: "Setting \(target)")
        }
        if state.pending == .querying { return String(localized: "Reading from the headphones") }
        switch state.known {
        case .confirmed:
            let value = Self.value(state.value, of: control)
            return String(localized: "\(value), confirmed by the headphones")
        case .assumed:
            let value = Self.value(state.value, of: control)
            return state.basis == .restored ? String(localized: "\(value), kept from before")
                : String(localized: "\(value), sent without confirmation")
        default:
            return String(localized: "Unknown")
        }
    }

    // Tooltip for a control's state (keeps honesty without inline paperplane clutter)
    static func stateTooltip(_ state: HeadsetControlState, control: HeadsetControl) -> String? {
        if state.pending != .none { return nil }
        if state.known == .assumed {
            return state.basis == .restored
                ? String(localized: "Kept from before: the headphones haven't confirmed it on this connection")
                : String(localized: "Sent, but the headphones don't confirm this setting")
        }
        if state.known == .unknown, control.sync == .writeOnly {
            return String(localized: "Blue Bloom can't read this setting from the headphones, only send it")
        }
        return nil
    }

    // SF Symbol names in plugin files are checked before use: a name this macOS does not have draws nothing
    static func symbolExists(_ name: String) -> Bool {
        !name.isEmpty && NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
    }
}
