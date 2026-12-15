import BlueBloomEngine
import Foundation

// The plugins installed in Blue Bloom (Engine/HeadsetCommands.h HeadsetPlugin, docs/plugins.md): command sets for some
// headphones that people pass on as files. A plugin is kept whole, as the file that was installed, and switched on per pair
// of headphones (DeviceRecord.plugins); a newer file with the same id replaces it
@MainActor
@Observable
final class PluginStore {
    // In the order the user gave them (new ones last), which is the order their commands run in and decides which of two
    // plugins that set the same thing wins (HeadsetCommand.provides)
    private(set) var plugins: [HeadsetPlugin] = []
    // Stored files this version cannot read (damaged, or made for a later Blue Bloom), with the reason: they stay stored and
    // listed, so a plugin never just disappears, and can be removed by their id
    private(set) var unreadablePlugins: [UnreadablePlugin] = []

    struct UnreadablePlugin: Identifiable, Equatable {
        // The id the file was stored under
        let id: String
        // In English, from HeadsetPlugin read ("format 4 is not known to this version of Blue Bloom …")
        let message: String
        // The file names a later Blue Bloom (a format or capability this one does not know, or its minAppVersion)
        let needsNewerApp: Bool
    }

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var files: [String: Data] = [:]
    @ObservationIgnored private var order: [String] = []
    private static let key = "HeadsetPlugins"
    private static let orderKey = "HeadsetPluginOrder"
    // Larger than any real plugin (64 commands of 32 steps written out stay well under this)
    static let maxFileBytes = 1 << 20
    // Plugin files are JSON under this extension (declared in Info.plist as app.bluebloom.plugin, with an icon of its own), so
    // that opening one in Finder installs it; a plain .json file is taken too
    static let fileExtension = "bbplugin"

    // What a plugin says about itself and what it would do, for the question before installing it: version and author, its
    // description, the version it replaces, then its commands and when they run. The texts are the plugin's own
    func installDetails(_ plugin: HeadsetPlugin) -> String {
        var details = [[plugin.version, plugin.author].filter { !$0.isEmpty }.joined(separator: " · "), plugin.summary].filter { !$0.isEmpty }
        if let installed = self.plugin(plugin.identifier) {
            details.append("\(installed.version) → \(plugin.version)")
        }
        details.append(plugin.commands.map { "\($0.name.isEmpty ? HeadsetCommand.name(of: $0.trigger) : $0.name) (\(HeadsetCommand.name(of: $0.trigger)))" }
            .joined(separator: "\n"))
        return details.joined(separator: "\n\n")
    }

    // "1.3.0" (also of an alpha): what a plugin's minAppVersion is compared with
    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    init() {
        guard !Snapshot.isActive else { return }
        files = defaults.dictionary(forKey: Self.key) as? [String: Data] ?? [:]
        order = defaults.stringArray(forKey: Self.orderKey) ?? []
        reload()
    }

    // The plugin a file holds, or why it is refused (in English, see HeadsetPlugin read)
    static func read(_ data: Data) -> Result<HeadsetPlugin, PluginError> {
        guard data.count <= maxFileBytes else { return .failure(PluginError(message: "the file is larger than 1 MB")) }
        var error: NSString?
        guard let plugin = HeadsetPlugin.read(data, languages: nil, appVersion: appVersion, error: &error) else {
            return .failure(PluginError(message: error as String? ?? "cannot be read"))
        }
        return .success(plugin)
    }

    struct PluginError: Error {
        let message: String
    }

    func plugin(_ id: String) -> HeadsetPlugin? { plugins.first { $0.identifier == id } }

    // Original JSON bytes for any stored plugin (readable or unreadable), for lossless editing or diagnostics
    func rawData(for id: String) -> Data? { files[id] }

    // Identifiers of all stored plugin files (both readable and unreadable), used to avoid ID collisions on Duplicate
    var allStoredIDs: Set<String> { Set(files.keys) }

    // Installs the file, in place of an installed plugin with the same id
    @discardableResult
    func install(_ data: Data) -> Result<HeadsetPlugin, PluginError> {
        switch Self.read(data) {
        case .failure(let error):
            BBLogMessage("Plugin install refused: \(error.message)")
            return .failure(error)
        case .success(let plugin):
            files[plugin.identifier] = data
            if !order.contains(plugin.identifier) { order.append(plugin.identifier) }
            BBLogMessage("Plugin installed: \(plugin.identifier) \(plugin.version), \(plugin.commands.count) command(s)")
            save()
            reload()
            return .success(plugin)
        }
    }

    func remove(_ id: String) {
        files[id] = nil
        order.removeAll { $0 == id }
        BBLogMessage("Plugin removed: \(id)")
        save()
        reload()
    }

    // Snapshot mode: plugin files, and stored files that cannot be read (by the id they were stored under)
    func loadPreview(_ data: [Data], unreadable: [String: Data] = [:]) {
        for item in data {
            if case .success(let plugin) = Self.read(item) {
                files[plugin.identifier] = item
                order.append(plugin.identifier)
            }
        }
        for (id, item) in unreadable.sorted(by: { $0.key < $1.key }) {
            files[id] = item
            order.append(id)
        }
        reload()
    }

    // What a plugin says it sets (HeadsetCommand.provides and HeadsetControl.provides): the keys two plugins may not share
    static func providedKeys(_ plugin: HeadsetPlugin) -> Set<String> {
        Set((plugin.commands.map(\.provides) + plugin.controls.map(\.provides)).filter { !$0.isEmpty })
    }

    // The plugin earlier in the list that sets something this one sets too, among the given ones (nil when none), and what
    // they both set: the earlier one wins, for commands and controls alike (AppModel headsetControls, HeadsetCommandSelection)
    func overlap(_ plugin: HeadsetPlugin, among ids: Set<String>? = nil) -> (winner: HeadsetPlugin, keys: [String])? {
        let keys = Self.providedKeys(plugin)
        guard !keys.isEmpty else { return nil }
        for other in plugins where ids?.contains(other.identifier) ?? true {
            if other.identifier == plugin.identifier { return nil }
            let shared = keys.intersection(Self.providedKeys(other))
            if !shared.isEmpty { return (other, shared.sorted()) }
        }
        return nil
    }

    // One place up or down the list
    func move(_ id: String, up: Bool) {
        let listed = plugins.map(\.identifier)
        guard let index = listed.firstIndex(of: id) else { return }
        let target = up ? index - 1 : index + 1
        guard listed.indices.contains(target) else { return }
        order = listed
        order.swapAt(index, target)
        BBLogMessage("Plugin order: \(order.joined(separator: ", "))")
        save()
        reload()
    }

    // Drag reorder from SwiftUI List.onMove
    func movePlugins(fromOffsets source: IndexSet, toOffset destination: Int) {
        var listed = plugins.map(\.identifier)
        let moving = source.sorted().compactMap { listed.indices.contains($0) ? listed[$0] : nil }
        guard !moving.isEmpty else { return }
        let adjustedDestination = destination - source.filter { $0 < destination }.count
        for index in source.sorted(by: >) where listed.indices.contains(index) {
            listed.remove(at: index)
        }
        listed.insert(contentsOf: moving, at: min(max(adjustedDestination, 0), listed.count))
        guard listed != plugins.map(\.identifier) else { return }
        order = listed
        BBLogMessage("Plugin order: \(order.joined(separator: ", "))")
        save()
        reload()
    }

    // A file that this version can no longer read (a format it does not know, a damaged file) stays stored, is left out of
    // the plugins that run, and is listed in unreadablePlugins with the reason
    private func reload() {
        var readable: [HeadsetPlugin] = []
        var unreadable: [UnreadablePlugin] = []
        for (id, data) in files {
            switch Self.read(data) {
            case .success(let plugin):
                readable.append(plugin)
            case .failure(let error):
                unreadable.append(UnreadablePlugin(id: id, message: error.message, needsNewerApp: Self.needsNewerApp(error.message)))
            }
        }
        // Those without a place in the order (stored before there was one) come last, by name
        plugins = HeadsetCommandSelection.plugins(readable, inOrder: order)
        unreadable.sort { (order.firstIndex(of: $0.id) ?? Int.max, $0.id) < (order.firstIndex(of: $1.id) ?? Int.max, $1.id) }
        if unreadable != unreadablePlugins {
            for item in unreadable { BBLogMessage("Plugin \(item.id) cannot be read: \(item.message)") }
        }
        unreadablePlugins = unreadable
    }

    // The reasons HeadsetPlugin read gives for a file written for a later version (see HeadsetCommands.m)
    private static func needsNewerApp(_ message: String) -> Bool {
        message.contains("is not known to this version") || message.hasPrefix("needs Blue Bloom") || message.contains("needs a capability")
    }

    // Snapshot and demo modes use mock data, which must never be written to the real settings
    private func save() {
        guard !Snapshot.isActive else { return }
        defaults.set(files, forKey: Self.key)
        defaults.set(order, forKey: Self.orderKey)
    }
}

// One run of a command or control operation for a pair of headphones, as the Plugins settings and the diagnostic report
// list it: when, what started it, how long it took (when Blue Bloom timed it), how it went, and the bytes exchanged
struct PluginLogEntry: Identifiable {
    enum Source: Equatable {
        case automatic(HeadsetCommandTrigger)   // A moment of the connection or of the app
        case control                            // A control in the menu
        case button                             // A command button in the menu
        case test                               // Test Now in the plugin's details
        case retry                              // Retry after a failure was shown

        // In English, for the diagnostic report
        var name: String {
            switch self {
            case .automatic(let trigger): return HeadsetCommand.name(of: trigger)
            case .control: return "control"
            case .button: return "button"
            case .test: return "test"
            case .retry: return "retry"
            }
        }
    }

    let id = UUID()
    let date: Date
    // As HeadsetDiagnosticsLog keys it: lower case with colons
    let address: String
    // Empty for the user's own commands
    let pluginIdentifier: String
    let commandIdentifier: String
    let name: String
    let source: Source
    let duration: Double?
    let outcome: HeadsetCommandOutcome
    let failure: HeadsetFailureKind
    let detail: String
    let sent: Data?
    let reply: Data?
    let attempts: Int

    init(date: Date = Date(), address: String, command: HeadsetCommand, source: Source, duration: Double?, report: HeadsetCommandReport) {
        self.date = date
        self.address = PluginLogEntry.addressKey(address)
        self.commandIdentifier = command.identifier
        self.pluginIdentifier = PluginLogEntry.pluginIdentifier(of: command.identifier)
        self.name = command.name.isEmpty ? command.identifier : command.name
        self.source = source
        self.duration = duration
        self.outcome = report.outcome
        self.failure = report.failure
        self.detail = report.detail
        self.sent = report.sent
        self.reply = report.reply
        self.attempts = Int(report.attempts)
    }

    // "aa:bb:cc:dd:ee:01", whichever way the address was written
    static func addressKey(_ address: String) -> String {
        address.replacingOccurrences(of: "-", with: ":").lowercased()
    }

    // "<plugin>#<n>", "<plugin>/<control>#set": the plugin's id; empty for the user's own commands (a UUID)
    static func pluginIdentifier(of identifier: String) -> String {
        let end = identifier.firstIndex { $0 == "/" || $0 == "#" }
        return end.map { String(identifier[..<$0]) } ?? ""
    }

    // One line per entry, English: for the diagnostic report
    var reportLine: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        var parts = ["\(formatter.string(from: date))", source.name, "\"\(name)\"", HeadsetCommandOutcomeName(outcome)]
        if failure != .none { parts.append(HeadsetFailureKindName(failure)) }
        if let duration { parts.append(String(format: "%.0f ms", duration * 1000)) }
        if attempts > 1 { parts.append("\(attempts) attempts") }
        if !detail.isEmpty { parts.append(detail) }
        return parts.joined(separator: " · ")
    }
}
