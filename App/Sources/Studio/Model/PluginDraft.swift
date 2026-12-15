// Lossless Format 3 PluginDraft value model for Plugin Studio.
// Every level keeps `extraKeys: [(String, JSONValue)]` so unknown/forward-compatible keys survive Visual <-> JSON edits.
import BlueBloomEngine
import Foundation

// MARK: - Localized Text Draft

struct LocalizedTextEntry: Identifiable, Equatable {
    var id = UUID()
    var language: String
    var text: String

    static func == (lhs: LocalizedTextEntry, rhs: LocalizedTextEntry) -> Bool {
        lhs.language == rhs.language && lhs.text == rhs.text
    }
}

enum LocalizedTextDraft: Equatable {
    case plain(String)
    case localized([LocalizedTextEntry])

    var isEmpty: Bool {
        switch self {
        case .plain(let s): return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .localized(let entries): return entries.allSatisfy { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
    }

    var isLocalizedDictionary: Bool {
        if case .localized = self { return true }
        return false
    }

    var languageCount: Int {
        switch self {
        case .plain: return 0
        case .localized(let entries): return entries.count
        }
    }

    func primaryText(preferredLanguages: [String] = Bundle.main.preferredLocalizations) -> String {
        switch self {
        case .plain(let value):
            return value
        case .localized(let entries):
            if let key = primaryLanguageKey(preferredLanguages: preferredLanguages),
               let found = entries.first(where: { $0.language == key }) {
                return found.text
            }
            return entries.first?.text ?? ""
        }
    }

    func primaryLanguageKey(preferredLanguages: [String] = Bundle.main.preferredLocalizations) -> String? {
        guard case .localized(let entries) = self else { return nil }
        for lang in preferredLanguages {
            if let exact = entries.first(where: { $0.language.caseInsensitiveCompare(lang) == .orderedSame }) {
                return exact.language
            }
            if let prefix = lang.split(separator: "-").first,
               let match = entries.first(where: { $0.language.caseInsensitiveCompare(String(prefix)) == .orderedSame }) {
                return match.language
            }
        }
        if let en = entries.first(where: { $0.language == "en" }) { return en.language }
        return entries.first?.language
    }

    // Updates only the primary language without flattening other translations
    mutating func setPrimaryText(_ newValue: String, preferredLanguages: [String] = Bundle.main.preferredLocalizations) {
        switch self {
        case .plain:
            self = .plain(newValue)
        case .localized(var entries):
            if let key = primaryLanguageKey(preferredLanguages: preferredLanguages),
               let index = entries.firstIndex(where: { $0.language == key }) {
                entries[index].text = newValue
            } else if !entries.isEmpty {
                entries[0].text = newValue
            } else {
                entries = [LocalizedTextEntry(language: "en", text: newValue)]
            }
            self = .localized(entries)
        }
    }

    mutating func upgradeToLocalized(defaultLanguage: String = "en") {
        if case .plain(let text) = self {
            self = .localized([LocalizedTextEntry(language: defaultLanguage, text: text)])
        }
    }

    mutating func flattenToPlain(preferredLanguages: [String] = Bundle.main.preferredLocalizations) {
        self = .plain(primaryText(preferredLanguages: preferredLanguages))
    }
}

// MARK: - Helper for Equatable extraKeys

struct ExtraKeyList: Equatable {
    var items: [(String, JSONValue)] = []

    init(_ items: [(String, JSONValue)] = []) {
        self.items = items
    }

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    static func == (lhs: ExtraKeyList, rhs: ExtraKeyList) -> Bool {
        guard lhs.items.count == rhs.items.count else { return false }
        return zip(lhs.items, rhs.items).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }
}

// MARK: - Match & Transport

struct MatchRuleDraft: Identifiable, Equatable {
    var id = UUID()
    var vendorIdHex: String = ""
    var productIdHex: String = ""
    var namePattern: String = ""
    var vendorIdWasNumber: Bool = false
    var productIdWasNumber: Bool = false
    var extraKeys = ExtraKeyList()

    static func == (lhs: MatchRuleDraft, rhs: MatchRuleDraft) -> Bool {
        lhs.vendorIdHex == rhs.vendorIdHex &&
        lhs.productIdHex == rhs.productIdHex &&
        lhs.namePattern == rhs.namePattern &&
        lhs.vendorIdWasNumber == rhs.vendorIdWasNumber &&
        lhs.productIdWasNumber == rhs.productIdWasNumber &&
        lhs.extraKeys == rhs.extraKeys
    }
}

struct TransportDraft: Equatable {
    var type: String = "rfcomm"
    var service: String = "spp"
    var channel: Int? = nil
    var extraKeys = ExtraKeyList()
}

// MARK: - Frame Template

enum LengthCoversOption: String, CaseIterable, Identifiable {
    case rest
    case body
    case all
    var id: String { rawValue }
}

struct FrameTemplateDraft: Identifiable, Equatable {
    var id = UUID()
    var name: String = "frame"
    var layout: String = "5A {len:u16be} 00 {body} {crc:crc16-xmodem}"
    var layoutWasArray: Bool = false
    var lenCovers: LengthCoversOption? = nil
    var lenAdjust: Int? = nil
    var lenExtraKeys = ExtraKeyList()
    var crcFrom: Int? = nil
    var crcExtraKeys = ExtraKeyList()
    var extraKeys = ExtraKeyList()

    var hasLengthPlaceholder: Bool { layout.contains("{len:") }
    var hasChecksumPlaceholder: Bool { layout.contains("{crc:") }

    var advancedConfiguredCount: Int {
        var count = 0
        if lenCovers != nil { count += 1 }
        if lenAdjust != nil { count += 1 }
        if crcFrom != nil { count += 1 }
        return count
    }

    static func == (lhs: FrameTemplateDraft, rhs: FrameTemplateDraft) -> Bool {
        lhs.name == rhs.name &&
        lhs.layout == rhs.layout &&
        lhs.layoutWasArray == rhs.layoutWasArray &&
        lhs.lenCovers == rhs.lenCovers &&
        lhs.lenAdjust == rhs.lenAdjust &&
        lhs.lenExtraKeys == rhs.lenExtraKeys &&
        lhs.crcFrom == rhs.crcFrom &&
        lhs.crcExtraKeys == rhs.crcExtraKeys &&
        lhs.extraKeys == rhs.extraKeys
    }
}

// MARK: - Controls

enum IntegerTypeOption: String, CaseIterable, Identifiable {
    case u8, i8, u16le, u16be, i16le, i16be, u32le, u32be
    var id: String { rawValue }
}

enum ControlSyncOption: String, CaseIterable, Identifiable {
    case query
    case writeOnly
    var id: String { rawValue }
}

enum ControlReadbackOption: String, CaseIterable, Identifiable {
    case none
    case afterSet
    var id: String { rawValue }
}

enum ControlRememberOption: String, CaseIterable, Identifiable {
    case none
    case device
    var id: String { rawValue }
}

enum ControlOnConnectOption: String, CaseIterable, Identifiable {
    case query
    case restore
    case nothing
    var id: String { rawValue }
}

struct ControlOptionDraft: Identifiable, Equatable {
    var id = UUID()
    var value: String = ""
    var label: LocalizedTextDraft? = nil
    var bytesHex: String = ""
    var extraKeys = ExtraKeyList()

    static func == (lhs: ControlOptionDraft, rhs: ControlOptionDraft) -> Bool {
        lhs.value == rhs.value &&
        lhs.label == rhs.label &&
        lhs.bytesHex == rhs.bytesHex &&
        lhs.extraKeys == rhs.extraKeys
    }
}

struct EncodeMapEntryDraft: Identifiable, Equatable {
    var id = UUID()
    var key: String
    var hex: String

    static func == (lhs: EncodeMapEntryDraft, rhs: EncodeMapEntryDraft) -> Bool {
        lhs.key == rhs.key && lhs.hex == rhs.hex
    }
}

struct ValueEncodingDraft: Equatable {
    var type: IntegerTypeOption = .u8
    var scale: Double? = nil
    var offset: Double? = nil
    var map: [EncodeMapEntryDraft] = []
    var extraKeys = ExtraKeyList()
}

struct AckDraft: Equatable {
    var match: String = ""
    var nack: String = ""
    var timeout: Double? = nil
    var extraKeys = ExtraKeyList()
}

struct ControlWriteDraft: Equatable {
    var frameName: String = ""
    var body: String = ""
    var ack: AckDraft? = nil
    var extraKeys = ExtraKeyList()
}

struct FieldMapEntryDraft: Identifiable, Equatable {
    var id = UUID()
    var rawKey: String
    var valueText: String
    var valueIsNumber: Bool = false

    static func == (lhs: FieldMapEntryDraft, rhs: FieldMapEntryDraft) -> Bool {
        lhs.rawKey == rhs.rawKey && lhs.valueText == rhs.valueText && lhs.valueIsNumber == rhs.valueIsNumber
    }
}

struct ValueFieldDraft: Equatable {
    var offset: Int = 0
    var type: IntegerTypeOption? = nil
    var maskHex: String = ""
    var maskWasNumber: Bool = true
    var shift: Int? = nil
    var scale: Double? = nil
    var valueOffset: Double? = nil
    var map: [FieldMapEntryDraft] = []
    var extraKeys = ExtraKeyList()
}

struct ReplyDraft: Equatable {
    var match: String = ""
    var nack: String = ""
    var timeout: Double? = nil
    var field: ValueFieldDraft = ValueFieldDraft()
    var extraKeys = ExtraKeyList()
}

struct ControlQueryDraft: Equatable {
    var frameName: String = ""
    var body: String = ""
    var reply: ReplyDraft = ReplyDraft()
    var extraKeys = ExtraKeyList()
}

struct ControlDraft: Identifiable, Equatable {
    var uid = UUID()
    var id: String = "control"
    var kind: HeadsetControlKind = .toggle
    var name: LocalizedTextDraft = .plain("New control")
    var icon: String = ""
    var provides: String = ""
    var transport: TransportDraft? = nil

    // Toggle / Choice
    var options: [ControlOptionDraft] = []
    var usesToggleShorthand: Bool = false

    // Slider / Stepper
    var min: Double = 0
    var max: Double = 10
    var step: Double? = nil
    var unit: String = ""
    var encode: ValueEncodingDraft = ValueEncodingDraft()

    // State write / query
    var write: ControlWriteDraft? = nil
    var query: ControlQueryDraft? = nil
    var sync: ControlSyncOption? = nil
    var readback: ControlReadbackOption? = nil
    var remember: ControlRememberOption? = nil
    var onConnect: ControlOnConnectOption? = nil

    // Action
    var confirm: LocalizedTextDraft? = nil
    var actionSteps: [CommandStepDraft] = []

    // Cross-control refresh after successful write or action
    var refreshControls: [String] = []

    var extraKeys = ExtraKeyList()

    var advancedConfiguredCount: Int {
        var count = 0
        if !icon.isEmpty { count += 1 }
        if !provides.isEmpty { count += 1 }
        if transport != nil { count += 1 }
        if !refreshControls.isEmpty { count += 1 }
        if kind != .action {
            if write?.ack != nil { count += 1 }
            if query != nil { count += 1 }
            if sync != nil { count += 1 }
            if readback != nil { count += 1 }
            if remember != nil { count += 1 }
            if onConnect != nil { count += 1 }
        }
        if kind == .slider || kind == .stepper {
            if encode.scale != nil || encode.offset != nil || !encode.map.isEmpty { count += 1 }
        }
        return count
    }

    static func == (lhs: ControlDraft, rhs: ControlDraft) -> Bool {
        guard lhs.id == rhs.id &&
            lhs.kind == rhs.kind &&
            lhs.name == rhs.name &&
            lhs.icon == rhs.icon &&
            lhs.provides == rhs.provides &&
            lhs.transport == rhs.transport &&
            lhs.refreshControls == rhs.refreshControls &&
            lhs.extraKeys == rhs.extraKeys else {
            return false
        }
        switch lhs.kind {
        case .toggle, .choice:
            return lhs.options == rhs.options &&
                lhs.usesToggleShorthand == rhs.usesToggleShorthand &&
                lhs.write == rhs.write &&
                lhs.query == rhs.query &&
                lhs.sync == rhs.sync &&
                lhs.readback == rhs.readback &&
                lhs.remember == rhs.remember &&
                lhs.onConnect == rhs.onConnect
        case .slider, .stepper:
            return lhs.min == rhs.min &&
                lhs.max == rhs.max &&
                lhs.step == rhs.step &&
                lhs.unit == rhs.unit &&
                lhs.encode == rhs.encode &&
                lhs.write == rhs.write &&
                lhs.query == rhs.query &&
                lhs.sync == rhs.sync &&
                lhs.readback == rhs.readback &&
                lhs.remember == rhs.remember &&
                lhs.onConnect == rhs.onConnect
        case .action:
            return lhs.confirm == rhs.confirm &&
                lhs.actionSteps == rhs.actionSteps
        @unknown default:
            return true
        }
    }
}

// MARK: - Commands

enum StepOnFailOption: String, CaseIterable, Identifiable {
    case stop
    case `continue`
    var id: String { rawValue }
}

struct CommandStepDraft: Identifiable, Equatable {
    enum Kind: Equatable {
        case sendHex(String)
        case sendFrame(frameName: String, body: String, extraKeys: ExtraKeyList)
        case wait(Double)
        case expect(pattern: String, timeout: Double?, onFail: StepOnFailOption?, nack: String)
    }

    var id = UUID()
    var kind: Kind
    var extraKeys = ExtraKeyList()

    static func == (lhs: CommandStepDraft, rhs: CommandStepDraft) -> Bool {
        lhs.kind == rhs.kind && lhs.extraKeys == rhs.extraKeys
    }
}

enum ControlValueDraft: Equatable {
    case string(String)
    case number(Double)

    var displayText: String {
        switch self {
        case .string(let s): return s
        case .number(let n): return JSONValue.formatNumber(n)
        }
    }
}

enum CommandBodyDraft: Equatable {
    case steps([CommandStepDraft])
    case setControl(controlId: String, value: ControlValueDraft, waitSeconds: Double?, extraKeys: ExtraKeyList)
}

struct ConditionDraft: Equatable {
    var codecOffered: String = ""
    var codecNotOffered: String = ""
    var codecInUse: String = ""
    var codecNotInUse: String = ""
    var connection: String = "" // "", "blueBloom", "macOS"
    var extraKeys = ExtraKeyList()

    var isEmpty: Bool {
        codecOffered.isEmpty && codecNotOffered.isEmpty && codecInUse.isEmpty && codecNotInUse.isEmpty && connection.isEmpty && extraKeys.isEmpty
    }
}

struct RetryDraft: Equatable {
    var times: Int = 1
    var interval: Double? = 1
    var backoff: Double? = nil
    var extraKeys = ExtraKeyList()
}

struct CommandDraft: Identifiable, Equatable {
    var id = UUID()
    var name: LocalizedTextDraft? = nil
    var trigger: HeadsetCommandTrigger = .beforeCodecSelection
    var icon: String = ""
    var group: String = ""
    var provides: String = ""
    var transport: TransportDraft? = nil
    var body: CommandBodyDraft = .steps([CommandStepDraft(kind: .sendHex("5A 00 06"))])
    var whenCondition: ConditionDraft? = nil
    var successCondition: ConditionDraft? = nil
    var afterwards: HeadsetCommandAfterwards? = nil
    var retry: RetryDraft? = nil
    var importance: HeadsetCommandImportance? = nil
    var order: Int? = nil
    var delay: Double? = nil
    var extraKeys = ExtraKeyList()

    var advancedConfiguredCount: Int {
        var count = 0
        if !icon.isEmpty { count += 1 }
        if !group.isEmpty { count += 1 }
        if !provides.isEmpty { count += 1 }
        if transport != nil { count += 1 }
        if whenCondition != nil { count += 1 }
        if successCondition != nil { count += 1 }
        if afterwards != nil { count += 1 }
        if retry != nil { count += 1 }
        if importance != nil { count += 1 }
        if order != nil { count += 1 }
        if delay != nil { count += 1 }
        return count
    }

    static func == (lhs: CommandDraft, rhs: CommandDraft) -> Bool {
        lhs.name == rhs.name &&
        lhs.trigger == rhs.trigger &&
        lhs.icon == rhs.icon &&
        lhs.group == rhs.group &&
        lhs.provides == rhs.provides &&
        lhs.transport == rhs.transport &&
        lhs.body == rhs.body &&
        lhs.whenCondition == rhs.whenCondition &&
        lhs.successCondition == rhs.successCondition &&
        lhs.afterwards == rhs.afterwards &&
        lhs.retry == rhs.retry &&
        lhs.importance == rhs.importance &&
        lhs.order == rhs.order &&
        lhs.delay == rhs.delay &&
        lhs.extraKeys == rhs.extraKeys
    }
}

// MARK: - Top-level PluginDraft

struct PluginDraft: Equatable {
    var format: Int = Int(HeadsetPluginFormat)
    var requires: [String] = []
    var hadExplicitRequires: Bool = false
    var minAppVersion: String = ""
    var id: String = "local.my-plugin"
    var version: String = "1.0.0"
    var name: LocalizedTextDraft = .plain("My Plugin")
    var description: LocalizedTextDraft? = nil
    var author: String = ""
    var homepage: String = ""
    var matches: [MatchRuleDraft] = []
    var transport: TransportDraft? = nil
    var frames: [FrameTemplateDraft] = []
    var controls: [ControlDraft] = []
    var commands: [CommandDraft] = []
    var extraKeys = ExtraKeyList()

    // Total count of preserved unknown/forward-compatible keys across all levels
    var totalExtraKeyCount: Int {
        var total = extraKeys.count
        total += matches.reduce(0) { $0 + $1.extraKeys.count }
        total += transport?.extraKeys.count ?? 0
        for frame in frames {
            total += frame.extraKeys.count + frame.lenExtraKeys.count + frame.crcExtraKeys.count
        }
        for control in controls {
            total += control.extraKeys.count
            total += control.transport?.extraKeys.count ?? 0
            total += control.options.reduce(0) { $0 + $1.extraKeys.count }
            total += control.encode.extraKeys.count
            total += control.write?.extraKeys.count ?? 0
            total += control.write?.ack?.extraKeys.count ?? 0
            total += control.query?.extraKeys.count ?? 0
            total += control.query?.reply.extraKeys.count ?? 0
            total += control.query?.reply.field.extraKeys.count ?? 0
            for step in control.actionSteps {
                total += step.extraKeys.count
                if case .sendFrame(_, _, let extra) = step.kind { total += extra.count }
            }
        }
        for cmd in commands {
            total += cmd.extraKeys.count
            total += cmd.transport?.extraKeys.count ?? 0
            total += cmd.whenCondition?.extraKeys.count ?? 0
            total += cmd.successCondition?.extraKeys.count ?? 0
            total += cmd.retry?.extraKeys.count ?? 0
            switch cmd.body {
            case .steps(let steps):
                for step in steps {
                    total += step.extraKeys.count
                    if case .sendFrame(_, _, let extra) = step.kind { total += extra.count }
                }
            case .setControl(_, _, _, let extra):
                total += extra.count
            }
        }
        return total
    }

    static let allTriggers: [HeadsetCommandTrigger] = [
        .beforeCodecSelection,
        .codecSelected,
        .linkReady,
        .reconnected,
        .streamStart,
        .streamPause,
        .beforeDisconnect,
        .systemConnected,
        .button,
        .appEnabled,
        .appDisabling,
        .appQuitting,
        .wake,
    ]

    static let allControlKinds: [HeadsetControlKind] = [
        .toggle,
        .choice,
        .slider,
        .stepper,
        .action,
    ]

    // Order-independent check for whether auto-managed "requires" needs to be rewritten.
    static func needsRequiresSync(declared: [String], hadExplicitRequires: Bool, used: [String]) -> Bool {
        Set(declared) != Set(used) || (!used.isEmpty && !hadExplicitRequires)
    }

    // Generates a unique duplicate plugin identifier ("<id>-copy", "<id>-copy-2", ...) within the 100-character limit.
    static func makeDuplicateID(from base: String, existingIDs: Set<String> = []) -> String {
        let raw = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = raw.isEmpty ? "local.plugin" : raw
        let maxLen = 100

        func candidate(suffix: String) -> String {
            let maxBase = max(1, maxLen - suffix.count)
            let prefix = stripped.count > maxBase ? String(stripped.prefix(maxBase)) : stripped
            return "\(prefix)\(suffix)"
        }

        let first = candidate(suffix: "-copy")
        if !existingIDs.contains(first) { return first }
        var n = 2
        while true {
            let next = candidate(suffix: "-copy-\(n)")
            if !existingIDs.contains(next) { return next }
            n += 1
        }
    }
}
