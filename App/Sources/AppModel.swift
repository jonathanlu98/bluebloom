// UI model: ties the engine (StreamController), devices, settings, driver and audio output together for the views to read and act on.
import AppKit
import BlueBloomEngine
import BlueBloomSupport
import CoreBluetooth
import IOBluetooth
import Foundation
import Observation

@MainActor
@Observable
final class AppModel {
    let settings = AppSettings()
    let devices = DeviceStore()
    let plugins = PluginStore()
    let studioDocument = PluginStudioDocument()

    private(set) var status: LinkStatus = .stopped
    private(set) var sampleRate: Double = 0
    private(set) var battery: Int = -1
    private(set) var configuration: CodecConfiguration?
    private(set) var fallbackCodec: CodecID?
    private(set) var fallbackReason: CodecFallbackReason = .none
    private(set) var liveKbps: Double = 0
    private(set) var bitrateHistory: [Double] = []
    private(set) var headsetDelay: Double = 0
    // Time of the next automatic reconnect (while waiting to reconnect, or while the headphones are busy)
    private(set) var remoteVolume: Int = -1
    // The AVRCP channel is held by macOS, so volume can't be handed to the headphone amp (software volume stacks on the headphone amp and may be too quiet)
    private(set) var remoteControlBlocked = false
    // Wi-Fi is currently associated on a 2.4 GHz channel, sharing the radio band with Bluetooth
    private(set) var wifiOn24GHz = false
    // Connected Bluetooth HID devices by kind (Coexistence.h; counts only, nothing that identifies a device), every 5 s
    private(set) var hidCensus = A2DPHIDCensus()
    // A Bluetooth LE mouse or trackpad shares the radio (or did within the last minute): the engine raises the bitrate more
    // slowly and sends shorter packets where the codec allows (GitHub issue #18)
    private(set) var bleHIDCoexistence = false
    // The stream recently stuttered while a Bluetooth LE pointer was on the radio (see coexistenceStutter)
    private(set) var coexistenceStutter = false
    // The coexistence notice was closed: it stays hidden until Blue Bloom is relaunched
    private(set) var coexistenceNoticeDismissed = false
    // Write blocking statistics of the current stream (MediaStreamer blockStats), refreshed every second
    private(set) var writeBlockStats = MediaStreamerBlockStats(blocksOver50ms: 0, blocksOver100ms: 0, blocksOver200ms: 0, maxBlockMs: 0,
                                                               blockedWrites: 0, partialWrites: 0, sendBufferBytes: -1, sendLowWaterBytes: -1)
    private(set) var shortPacketsActive = false
    private(set) var effectiveMTU: UInt16 = 0
    // Outgoing MTU of the media channel itself, before any cap
    private(set) var channelMTU: UInt16 = 0
    // How the current (or last) session got the headphones' link, and the ACL priority warmup (settings.inheritACLPriority)
    private(set) var takeover = SourceTakeover()
    // Bluetooth controller chip, such as "Apple N1" or "BCM_4387", for diagnostics; read once in the background
    private(set) var bluetoothChipset = "unknown"
    // When captured audio was last thrown away because the Bluetooth link could not carry it: a dropout (see fixedRateDropouts)
    private(set) var lastDropout: Date?
    private(set) var sourceRate: Double = 0
    // Current sample rate and sample format of the virtual device: apps hand their audio to Blue Bloom in this format; when following the source and Apple Music isn't playing, the stream follows this sample rate
    private(set) var deviceRate: Double = 0
    private(set) var deviceBitDepth = 0
    private(set) var deviceFloat = false
    private(set) var sourceBitDepth: Int = 0
    private(set) var driverState: DriverState = .missing
    private(set) var awdlHelperState: DriverState = .missing
    private(set) var awdlSuppressed = false
    private(set) var virtualDeviceReady = false
    private(set) var blueBloomIsOutput = false
    private(set) var outputName: String?
    private(set) var installingDriver = false
    private(set) var installingAwdlHelper = false
    // Why the uninstall didn't finish (usually the administrator password prompt was cancelled); Settings shows an alert from it
    var uninstallError: String?
    // Uninstall in progress: Settings disables the uninstall button meanwhile
    private(set) var uninstalling = false
    // Why the driver install didn't finish; shown separately from uninstall
    var driverError: String?
    // Why the AWDL helper install or removal didn't finish
    var awdlHelperError: String?
    private(set) var updateState: UpdateState = .idle
    @ObservationIgnored private let awdlClient = AwdlSuppressionClient()
    // Opens the first-run notice window (provided by AppDelegate)
    @ObservationIgnored var openWelcome: () -> Void = {}

    // "1.2.0", or "1.2.0-alpha.1" for a pre-release: CFBundleShortVersionString only takes numbers, so the label is in
    // BBVersionSuffix. The update check compares this string
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let suffix = info?["BBVersionSuffix"] as? String ?? ""
        return suffix.isEmpty ? version : "\(version)-\(suffix)"
    }
    static var appBuild: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }
    // Commit the build came from (BBSourceCommit, stamped by Bazel; "-dirty" for uncommitted changes)
    static var sourceCommit: String { Bundle.main.infoDictionary?["BBSourceCommit"] as? String ?? "unknown" }
    // Built by tools/release.sh (BBBuildKind "release"); everything else, such as tools/install-app.sh, is a local build,
    // which may include private codec plugins
    static var isReleaseBuild: Bool { Bundle.main.infoDictionary?["BBBuildKind"] as? String == "release" }
    // "0.1.0 (5, fa87be74aa)" or "0.1.0 (5, fa87be74aa-dirty, local build)": version, build number and source commit, as written
    // to the log and diagnostics
    static var versionDescription: String { "\(appVersion) (\(appBuild), \(sourceCommit)\(isReleaseBuild ? "" : ", local build"))" }

    // "Copy Diagnostics" on the About pane, see Diagnostics.summary
    var diagnostics: String { Diagnostics.summary(self) }

    // Diagnostics use a fixed English format (operatingSystemVersionString is localized)
    static var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)" + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
    }

    static var osBuild: String {
        var size = 0
        guard sysctlbyname("kern.osversion", nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else { return "?" }
        return String(cString: buffer)
    }

    // Hardware model identifier such as "Mac16,8"
    static var macModel: String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "?" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else { return "?" }
        return String(cString: buffer)
    }

    static func statusName(_ status: LinkStatus) -> String {
        switch status {
        case .connecting: return "connecting"
        case .waitingHeadset: return "waiting for headphones"
        case .streaming: return "streaming"
        case .idle: return "idle"
        case .failed: return "attempt failed"
        case .standby: return "standby"
        case .stopped: return "stopped"
        case .system: return "handed to macOS"
        case .busy: return "headphones busy"
        @unknown default: return "unknown (\(status.rawValue))"
        }
    }

    // The latest first-run notice hasn't been accepted yet: don't take over the headphones yet
    var noticePending: Bool { settings.acceptedNotice < WelcomeView.noticeVersion }
    // The macOS version is untested and the user hasn't agreed to try it: don't take over the headphones yet (leave them to macOS)
    var systemUntested: Bool { !Compatibility.isTested && settings.untestedSystemAllowed != Compatibility.majorVersion }
    private(set) var loginItemEnabled = LoginItem.enabled
    // Bluetooth authorization: on first run the system shows a prompt, and IOBluetooth calls block until the user clicks "Allow"
    private(set) var bluetoothReady = false
    var bluetoothDenied: Bool { !Snapshot.isActive && [.denied, .restricted].contains(CBManager.authorization) }

    @ObservationIgnored private var controller: StreamController?
    @ObservationIgnored private let volumeSync = VolumeSync()
    @ObservationIgnored private var rateMonitor: SourceRateMonitor?
    @ObservationIgnored private var musicWatcher: MusicPlaybackWatcher?
    @ObservationIgnored private var musicScript: MusicSampleRateReader?
    // Sample rate of the current Apple Music track: the value read through the scripting interface wins (scriptRate); without permission, the one PlaybackEvents reports in the log (musicRate);
    // the scripting interface has no bit depth, so it is matched by sample rate and time from the lossless decoder's log (decoderFormats). sourceRate only takes these values while it plays
    @ObservationIgnored private var scriptRate: Double = 0
    @ObservationIgnored private var musicRate: Double = 0
    @ObservationIgnored private var musicBitDepth = 0
    @ObservationIgnored private var trackStartedAt = Date.distantPast
    @ObservationIgnored private var decoderFormats: [(date: Date, rate: Double, bits: Int)] = []
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private let batteryPublisher = BatteryPublisher()
    @ObservationIgnored private var linkDownSince: Date?
    @ObservationIgnored private var switchedOutput = false
    // Captured audio thrown away in this session (diagnostics)
    @ObservationIgnored private(set) var droppedSeconds: Double = 0
    @ObservationIgnored private var returnTimer: Timer?
    @ObservationIgnored private var lastInputIdle: Double = 0
    @ObservationIgnored private var lastWiFiCheck = Date.distantPast
    @ObservationIgnored private var lastWiFiSummary = ""
    @ObservationIgnored private var lastHIDSummary = ""
    @ObservationIgnored private var chipsetQueries = 0
    @ObservationIgnored private var chipsetQueryRunning = false
    // When the media channel refused data for 100 ms or more, over the last coexistenceWindow seconds (one entry per block)
    @ObservationIgnored private var recentLongBlocks: [Date] = []
    @ObservationIgnored private var lastDropoutLog = Date.distantPast
    @ObservationIgnored private var stopping = false
    // prepareForQuit was called: nothing starts, connects or is handed over anymore
    @ObservationIgnored private var quitting = false
    // Nothing may connect the headphones or hand them over now: Blue Bloom is quitting, or its driver is being installed or
    // removed (a session started then would undo the stop they wait for)
    private var closingDown: Bool { quitting || installingDriver || uninstalling }
    @ObservationIgnored private var startAfterStop = false
    // Calls (2026-12-10, reworked after the reviews of PR #17, 2026-12-14 and 2026-12-21): the headphones were handed to macOS
    // because another program records from a microphone. Observed: the menu shows it
    private var callHandover: CallHandover?
    @ObservationIgnored private let microphoneWatcher = MicrophoneWatcher()
    // After a call: play again once the stream is back, only if the player was paused for the call, and only until then
    @ObservationIgnored private var resumeAfterCallUntil: Date?
    // The user took the headphones back while the call still runs: no new handover until the microphone is unused
    @ObservationIgnored private var keepDuringThisCall = false
    // When the headphones last paused sound that was playing (their button, or on their own as a call rings)
    @ObservationIgnored private var lastHeadphonesPause = Date.distantPast
    @ObservationIgnored private var callCheck: DispatchWorkItem?
    @ObservationIgnored private var connectAfterStop = false
    @ObservationIgnored private var streamSecondsAccumulator = 0
    @ObservationIgnored private var currentSessionStreamSeconds = 0
    @ObservationIgnored private var currentSessionCounted = false
    static let historyLength = 60

    // Test harness (BBExperiments): connect on launch instead of waiting for the headphones, for unattended test runs
    private var autoConnect: Bool { BBExperiments.shared.autoConnect }

    init() {
        studioDocument.installedPluginsProvider = { [weak self] in self?.plugins.plugins ?? [] }
        studioDocument.existingPluginIDsProvider = { [weak self] in self?.plugins.allStoredIDs ?? [] }
        studioDocument.ownCommandsProvider = { [weak self] in
            guard let self, let addr = self.settings.activeDevice else { return [] }
            return self.devices.record(addr).ownCommands
        }
        if Snapshot.isActive { return }
        LogFile.start()
        BBLogMessage("Blue Bloom \(Self.versionDescription) started on macOS \(Self.osVersion) (\(Self.osBuild)), \(Self.macModel)")
        MediaKeys.noteLaunch()
        // Batches for headphones on macOS (controls read on connecting, a slider dragged) share one RFCOMM channel for a moment
        // instead of opening and closing it each time (each close moves the Bathys' Serial Port record to another channel)
        HeadsetCommandSender.linkIdleSeconds = HeadsetCommandSenderIdleSeconds
        microphoneWatcher.changeHandler = { [weak self] inUse in self?.microphoneChanged(inUse) }
        if settings.handOverForCalls { microphoneWatcher.start() }
        // The driver publishes the virtual device only while Blue Bloom runs (GitHub issue #3); it appears shortly after the first
        // beat, and refreshSystemState starts the controller then
        VirtualDeviceKeepAlive.start()
        // Headphones that are left to macOS and connect later: nothing else says so, the status stays "system" throughout
        devices.onConnected = { [weak self] address in
            guard let self, self.status == .system, address == self.settings.activeDevice else { return }
            self.runSystemConnected(address)
        }
        // And when they disconnect from macOS, their controls are not usable until they connect again
        devices.onDisconnected = { [weak self] address in
            guard let self, self.status == .system, address == self.settings.activeDevice else { return }
            BBLogMessage("Headphones left to macOS disconnected: controls unavailable until they connect again")
            self.controller?.systemLinkLost()
            self.refreshControlLink()
        }
        // Close any open RFCOMM command channel before macOS sleeps and drops the ACL, so headsets whose firmware leaks an
        // open SPP slot on forced ACL teardown (e.g. Focal Bathys GAIA) release it cleanly first
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.controller?.closeCommandLink()
                // Also the channels kept for headphones on macOS, of any pair
                HeadsetCommandSender.closeAllConnections(completion: nil)
            }
        }
        // The commands for waking run a little after it, once Bluetooth links are back
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                MainActor.assumeIsolated { self?.runTrigger(.wake) }
            }
        }
        refreshSystemState()
        applySampleRateMode()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        returnTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkUserReturn() }
        }
        LegacyCleanup.run()
        waitForBluetooth()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            self?.maybeAutoCheckForUpdates()
        }
    }

    // The first IOBluetooth call waits for the user to answer the authorization prompt: wait on a background thread so the UI comes up normally; start the device list and connection after authorization
    private func waitForBluetooth() {
        if CBManager.authorization == .allowedAlways {
            bluetoothDidBecomeReady()
            return
        }
        BBLogMessage("Waiting for Bluetooth authorization (\(CBManager.authorization.rawValue))")
        DispatchQueue.global(qos: .userInitiated).async {
            _ = IOBluetoothHostController.default()?.powerState
            _ = IOBluetoothDevice.pairedDevices()
            DispatchQueue.main.async { [weak self] in self?.bluetoothDidBecomeReady() }
        }
    }

    private func bluetoothDidBecomeReady() {
        guard !bluetoothReady else { return }
        bluetoothReady = true
        BBLogMessage("Bluetooth available (authorization status \(CBManager.authorization.rawValue))")
        devices.activate()
        guard virtualDeviceReady, settings.enabled else { return }
        if autoConnect { BBLogMessage("Auto-connect (test harness): connecting without waiting for the headphones") }
        startController(connect: autoConnect)
    }

    // MARK: Current device and status

    var activeDevice: BluetoothDevice? { devices.device(settings.activeDevice) }

    var activeRecord: DeviceRecord? { settings.activeDevice.map(devices.record) }

    // Both say what Blue Bloom does with the headphones. Handed over for a call it does nothing with them anymore, although the
    // session still reports its last status while it closes (up to 12 s)
    var isStreaming: Bool { status == .streaming && callHandover == nil }

    var isConnected: Bool { (status == .streaming || status == .idle) && callHandover == nil }

    // Battery: for the current headphones the value received by Blue Bloom's HFP gateway wins, otherwise the one recorded by the system (bluetoothd), matching Control Center
    func battery(for device: BluetoothDevice) -> BatteryLevels? {
        if device.address == settings.activeDevice, let levels = BatteryLevels.single(battery) { return levels }
        return device.battery
    }

    var activeBattery: BatteryLevels? { activeDevice.flatMap(battery(for:)) }

    var activeCodec: A2DPCodec? { configuration.flatMap { A2DPCodec.codec(id: $0.codec) } }

    // The stream dropped out within the last minute at a fixed bitrate, and the codec has an adaptive mode that would have stepped
    // down instead. macOS scanning for nearby devices on the same radio (for about 15 s when the user comes back to the Mac, and
    // when the Sound menu or Control Center opens) leaves a fixed bitrate without room, most of all the highest one (measured
    // 2026-11-04); the menu says so and offers Adaptive
    var fixedRateDropouts: Bool {
        guard isStreaming, let lastDropout, Date().timeIntervalSince(lastDropout) < 60, let codec = activeCodec else { return false }
        return isFixedWithAdaptiveAvailable(codec)
    }

    // A fixed bitrate while the codec has an adaptive mode: the Adaptive tier among the presets, or the AAC and SBC switches
    func isFixedWithAdaptiveAvailable(_ codec: A2DPCodec) -> Bool {
        if !codec.presets.isEmpty {
            return codec.presets.contains(where: \.isAdaptive) && settings.preset(for: codec)?.isAdaptive == false
        }
        switch codec.identifier {
        case .aac: return !settings.aacAdaptive
        case .sbc: return !settings.sbcAdaptive
        default: return false
        }
    }

    // Coming back to the Mac after leaving it alone makes macOS scan for nearby devices at a high rate for about 15 s on the same
    // radio as the stream: sharingd's activity level goes from User to Screen after about 25 s without keyboard or mouse input,
    // and back to User, starting the scan, on the next input (measured 2026-11-05). An adaptive bitrate that waits for the
    // backlog reacts after the first gap; brace it at that moment instead (seen the same day with an adaptive bitrate: 0.65 s of
    // sending lost on a return without bracing, none on five returns with it). Under 25 s idle, sharingd had not reached
    // Screen and did not scan. BraceOnUserReturn (defaults, on unless set to NO) turns it off for comparisons; the log notes
    // the return either way
    private static let userReturnIdleSeconds = 25.0
    private static let braceSeconds = 16.0

    private func checkUserReturn() {
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
        defer { lastInputIdle = idle }
        guard isStreaming, lastInputIdle >= Self.userReturnIdleSeconds, idle < 1 else { return }
        if !(activeCodec.map(usesAdaptiveBitrate) ?? false) {
            BBLogMessage(String(format: "Back at the Mac after %.0f s without input (fixed bitrate, nothing to hold lower)", lastInputIdle))
        } else if UserDefaults.standard.object(forKey: "BraceOnUserReturn") as? Bool ?? true {
            BBLogMessage(String(format: "Back at the Mac after %.0f s without input: holding the bitrate one tier lower for %.0f s while macOS scans for nearby devices",
                                lastInputIdle, Self.braceSeconds))
            controller?.brace(for: Self.braceSeconds)
        } else {
            BBLogMessage(String(format: "Back at the Mac after %.0f s without input (bracing off)", lastInputIdle))
        }
    }

    // The codec is streaming with an adaptive bitrate: it has an adaptive mode and the settings don't fix the bitrate
    func usesAdaptiveBitrate(_ codec: A2DPCodec) -> Bool {
        let hasAdaptive = codec.presets.contains(where: \.isAdaptive) || codec.identifier == .aac || codec.identifier == .sbc
        return hasAdaptive && !isFixedWithAdaptiveAvailable(codec)
    }

    // "Use Adaptive" in the dropout notice: switch the current codec to its adaptive mode
    func useAdaptiveBitrate() {
        guard let codec = activeCodec else { return }
        if let adaptive = codec.presets.first(where: \.isAdaptive) {
            settings.codecPresets[codec.identifier] = adaptive.identifier
        } else if codec.identifier == .aac {
            settings.aacAdaptive = true
        } else if codec.identifier == .sbc {
            settings.sbcAdaptive = true
        } else {
            return
        }
        lastDropout = nil
        BBLogMessage("Switched \(codec.displayName) to adaptive bitrate from the dropout notice")
        codecSettingsChanged()
    }

    // Codecs available on the current device (implemented here and supported by the headphones at a sample rate we can
    // stream), in priority order
    var availableCodecs: [CodecID] {
        guard let record = activeRecord else { return [] }
        return availableCodecs(for: record)
    }

    func availableCodecs(for record: DeviceRecord) -> [CodecID] {
        settings.codecPriority.filter(record.availableCodecIDs.contains)
    }

    // MARK: Controller

    // connect: the user asked to connect (chose the headphones, Connect, Retry): page them and take them over, from macOS too.
    // Otherwise only wait for the headphones to connect to this Mac by themselves (StreamController never connects on its own)
    func startController(connect: Bool = false) {
        // Demo/snapshot mode never touches real Bluetooth
        guard !Snapshot.isActive else { return }
        guard !closingDown else {
            BBLogMessage("Not enabling now: \(quitting ? "quitting" : "the audio device is being installed or removed")")
            return
        }
        // Calls: while a call has the headphones, nothing takes them back (endCallHandover does, after the call or for the user)
        if callHandover != nil {
            BBLogMessage("Call in progress: leaving the headphones to macOS for now")
            return
        }
        if stopping {
            startAfterStop = true
            connectAfterStop = connectAfterStop || connect
            return
        }
        // Don't take over the headphones until the first-run notice is accepted, or on an untested macOS until the user agrees; the setup checklist shows matching items
        guard !noticePending, !systemUntested else { return }
        guard bluetoothReady, controller == nil, settings.enabled, let address = settings.activeDevice,
              let device = IOBluetoothDevice(addressString: address) else { return }
        guard devices.record(address).mode != .system else {
            // Never taken over: no controller reports this, so the commands for headphones that stay on macOS start here
            let previous = status
            status = .system
            if previous != .system { runSystemConnected(address) }
            return
        }
        guard virtualDeviceReady else {
            BBLogMessage("Virtual device missing, not enabling yet")
            return
        }
        let controller = StreamController(device: device, virtualDevice: true)
        controller.optionsProvider = { [weak self] in
            MainActor.assumeIsolated { self?.codecOptions(for: address) ?? CodecOptions() }
        }
        controller.commandPlanProvider = { [weak self] in
            MainActor.assumeIsolated { self?.commandPlan(for: address) }
        }
        controller.commandOutcomeHandler = { [weak self] identifier, outcome in
            MainActor.assumeIsolated { self?.commandOutcomes[address, default: [:]][identifier] = outcome }
        }
        controller.controlChannel.controls = headsetControls(for: address)
        attachControls(of: controller, address: address)
        controller.desiredSampleRate = desiredSampleRate
        // Set before start, so it reconnects nothing
        controller.inheritACLPriority = settings.inheritACLPriority
        controller.capabilitiesHandler = { [weak self] codecs in
            MainActor.assumeIsolated { self?.capabilitiesFound(codecs, address: address) ?? true }
        }
        controller.remoteControlBlockedHandler = { [weak self] blocked in
            MainActor.assumeIsolated { self?.remoteControlBlocked = blocked }
        }
        controller.codecLimitHandler = { [weak self] codec, kbps in
            MainActor.assumeIsolated { self?.devices.setMaxKbps(kbps, codec: codec, for: address) }
        }
        controller.statusHandler = { [weak self] status, rate, battery in
            MainActor.assumeIsolated { self?.statusChanged(status, rate: rate, battery: Int(battery)) }
        }
        controller.remoteVolumeHandler = { [weak self] volume in
            MainActor.assumeIsolated {
                self?.remoteVolume = Int(volume)
                if self?.settings.volumeSync == true || volume < 0 { self?.volumeSync.remoteVolumeChanged(volume) }
            }
        }
        controller.remoteOperationHandler = { [weak self] operation, soundPlaying in
            MainActor.assumeIsolated {
                // Calls: a press that arrives while the headphones are handed over goes nowhere. The XM5 sends PLAY as the
                // closing session's stream closes (observed 2026-12-21), which would start the music again into the call
                if self?.callHandover != nil {
                    BBLogMessage(String(format: "Headphone button 0x%02X ignored: the headphones are being handed to macOS for a call", operation))
                    return
                }
                MediaKeys.handle(operation, soundPlaying: soundPlaying, asKeys: { self?.settings.buttonsAsMediaKeys == true }, volume: self?.volumeSync)
                // Calls: the XM5 sends PAUSE on its own when a call rings, before the call app starts the microphone (observed
                // 2026-12-21); a pause of playing sound just before the handover counts as one for the call (handOverForCall)
                let pause = Int(operation) == Int(AvrcpOperation.pause.rawValue) || Int(operation) == Int(AvrcpOperation.stop.rawValue)
                if pause, soundPlaying { self?.lastHeadphonesPause = Date() }
            }
        }
        volumeSync.sendVolumeHandler = { [weak self, weak controller] volume in
            MainActor.assumeIsolated {
                guard self?.settings.volumeSync == true else { return false }
                return controller?.setRemoteVolume(volume) ?? false
            }
        }
        self.controller = controller
        BBLogMessage("Enabling: \(device.name ?? address) [\(address)]\(connect ? ", connecting" : "")")
        if connect { controller.connectNow() } else { controller.start() }
    }

    // Stopping is asynchronous (closes the stream and releases the headphones; 5–10 s when handing back to macOS): a start requested while stopping waits until the stop finishes;
    // the callback only clears the controller it stopped, so a controller created during the stop isn't dropped
    func stopController(after commands: [HeadsetCommand] = [], then next: (() -> Void)? = nil) {
        guard let controller else {
            next?()
            return
        }
        BBLogMessage("Disabling")
        stopping = true
        resetCoexistenceStutter(blockStats: true)
        controller.stop(after: commands) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.controller === controller {
                    self.controller = nil
                    self.detachControls()
                    self.remoteControlBlocked = false
                    self.volumeSync.remoteVolumeChanged(-1)
                    self.statusChanged(.stopped, rate: 0, battery: -1)
                }
                self.stopping = false
                next?()
                if self.startAfterStop {
                    let connect = self.connectAfterStop
                    self.startAfterStop = false
                    self.connectAfterStop = false
                    self.startController(connect: connect)
                }
            }
        }
    }

    func restartController(connect: Bool = false) {
        stopController { [weak self] in self?.startController(connect: connect) }
    }

    private func codecOptions(for address: String) -> CodecOptions {
        let record = devices.record(address)
        let options = settings.codecOptions(preferred: record.preferredCodec)
        options.maxKbps = Dictionary(uniqueKeysWithValues: record.maxKbps.map { (CodecID(rawValue: $0.key), NSNumber(value: $0.value)) })
        return options
    }

    // Automatic mode: Blue Bloom streams only if the headphones support a better codec than macOS, or the user chose a codec for them
    private func capabilitiesFound(_ codecs: [RemoteCodec], address: String) -> Bool {
        devices.setCodecs(codecs, for: address)
        let record = devices.record(address)
        switch record.mode {
        case .always: return true
        case .system: return false
        case .automatic:
            let supported = record.availableCodecIDs.subtracting(settings.disabledCodecs)
            if let preferred = record.preferredCodec, supported.contains(preferred) { return true }
            // Each codec declares whether it is clearly better than macOS's built-in AAC (A2DPCodec isPremium)
            if supported.contains(where: { A2DPCodec.codec(id: $0)?.isPremium == true }) { return true }
            // For SBC-only headphones, SBC XQ is still better than the system's SBC
            if settings.sbcXQ && supported == [.sbc] { return true }
            BBLogMessage("Automatic mode: headphones only support \(codecs.map(\.name).joined(separator: ", ")), handing to macOS")
            return false
        }
    }

    private func statusChanged(_ status: LinkStatus, rate: Double, battery: Int) {
        let previous = self.status
        self.status = status
        // Leaving streaming (idle suspend, reconnecting, stopped): a new stream starts without the old stutter
        if previous == .streaming, status != .streaming { resetCoexistenceStutter() }
        let connected = status == .streaming || status == .idle
        // Calls: back from a call with the stream open (output switched to Blue Bloom just below): play again, if the player was
        // paused for the call and taking the headphones back did not take too long (they were off, out of range)
        if let until = resumeAfterCallUntil, callHandover == nil, connected {
            resumeAfterCallUntil = nil
            if Date() < until {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    MainActor.assumeIsolated { self?.resumeAfterCall() }
                }
            } else {
                BBLogMessage("Call: the headphones came back too late to resume playback")
            }
        }
        // Calls: the session that handed the headphones over has ended, the old link is gone and macOS was asked to connect them
        if status == .system { sessionHandedOver() }
        // Calls: the stream came up while another program already records (a call that started while connecting)
        if connected, previous != .streaming, previous != .idle, callHandover == nil, microphoneWatcher.inUse {
            microphoneChanged(true)
        }
        // The headphones turned out to be on macOS and stay there: their commands for that
        if status == .system, previous != .system, let address = settings.activeDevice { runSystemConnected(address) }
        // No longer left to macOS (a new session, stopped): the controls are not on macOS's connection any more
        if previous == .system, status != .system { controller?.systemLinkLost() }
        sampleRate = rate
        refreshControlLink()
        // -1 when the engine has no battery level (HFP not held by Blue Bloom, session reconnecting); the UI then uses the one recorded by the system
        self.battery = battery
        refreshSessionInfo()
        updateOutputRouting(previous: previous)
        updateAwdlSuppression()
        publishBattery()
    }

    // While Blue Bloom holds HFP the system gets no battery level: publish what the gateway received to the system; while macOS holds HFP the gateway has no value and the system publishes it itself
    private func publishBattery() {
        let owned = status == .streaming || status == .idle || status == .connecting
        batteryPublisher.update(name: activeDevice?.name, identifier: controller?.deviceIdentifier, percent: owned ? battery : -1)
    }

    private func refreshSessionInfo() {
        configuration = controller?.configuration
        fallbackCodec = controller?.fallbackCodec
        fallbackReason = controller?.fallbackReason ?? .none
        headsetDelay = controller?.headsetDelayMs ?? 0
        // Kept after a disconnect, for diagnostics copied right after one
        if let controller { takeover = controller.takeover }
    }

    // Off the main thread, until it is known (bluetoothd may not be ready right after login); gives up after a few times
    private func refreshBluetoothChipset() {
        guard bluetoothChipset == "unknown", !chipsetQueryRunning, chipsetQueries < 5 else { return }
        chipsetQueries += 1
        chipsetQueryRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let chipset = Diagnostics.bluetoothChipset()
            DispatchQueue.main.async {
                self?.chipsetQueryRunning = false
                if let chipset { self?.bluetoothChipset = chipset }
            }
        }
    }

    // Connect / Retry: the user asks to connect the current headphones now
    func connectNow() {
        endCallHandover(reason: "Connect chosen")
        // While stopping, startController notes it and connects once the stop finished
        if let controller, !stopping, !closingDown { controller.connectNow() } else { startController(connect: true) }
    }

    // Nothing is connecting: offer to connect (after a failed attempt, to retry; during a call handover, to take them back)
    var canConnect: Bool { [.standby, .waitingHeadset, .busy, .failed].contains(status) || callHandover != nil }

    // The headphones are macOS's for a call (shown in the menu)
    var inCallHandover: Bool { callHandover != nil }

    // Every second: bitrate graph, session info, system state
    private func tick() {
        liveKbps = isStreaming ? controller?.recentKbps ?? 0 : 0
        // Audio thrown away since the last tick is a dropout (the count starts again with a new session)
        let dropped = controller?.droppedSeconds ?? 0
        if isStreaming, dropped > droppedSeconds + 0.02 {
            let delta = dropped - droppedSeconds
            let now = Date()
            let codecName = activeCodec?.displayName ?? configuration?.codec.rawValue ?? "?"
            let wifi = lastWiFiSummary.isEmpty ? A2DPWiFiSummary() : lastWiFiSummary
            if !fixedRateDropouts, let codec = activeCodec, isFixedWithAdaptiveAvailable(codec) {
                BBLogMessage(String(format: "Dropout at a fixed %@ bitrate (%.2f s thrown away, %.0f kbps, Wi-Fi: %@, total %.2f s): the menu suggests Adaptive",
                                    codec.displayName, delta, liveKbps, wifi, dropped))
                lastDropoutLog = now
            } else if now.timeIntervalSince(lastDropoutLog) >= 3 {
                BBLogMessage(String(format: "Dropout: %.2f s of audio thrown away (%@, %.0f kbps, Wi-Fi: %@, total %.2f s)",
                                    delta, codecName, liveKbps, wifi, dropped))
                lastDropoutLog = now
            }
            lastDropout = now
        }
        droppedSeconds = dropped
        updateCoexistenceStutter()
        bitrateHistory.append(liveKbps)
        if bitrateHistory.count > Self.historyLength { bitrateHistory.removeFirst(bitrateHistory.count - Self.historyLength) }
        refreshSessionInfo()
        refreshControlLink()
        trackStreamingUsage()
        refreshSystemState()
        updateOutputRouting()
        publishBattery()
    }

    // MARK: Bluetooth LE mouse and keyboard coexistence (GitHub issue #18)

    // How far back a stutter counts, and how many 100 ms write blocks in that time make one (a single dropout does too)
    private static let coexistenceWindow: TimeInterval = 60
    private static let coexistenceBlocks = 3

    // Every 5 s, with the Wi-Fi check: count the Bluetooth HID devices (read only, no permission) and log when that changes
    private func refreshBluetoothHID() {
        hidCensus = A2DPBluetoothHIDCensus()
        bleHIDCoexistence = A2DPBLEHIDCoexActiveCached()
        let summary = A2DPHIDCensusSummary(hidCensus)
        if summary != lastHIDSummary {
            BBLogMessage("Bluetooth HID devices: \(summary)\(bleHIDCoexistence ? " (coexistence mode)" : "")")
            lastHIDSummary = summary
        }
    }

    // Every second: the stream stuttered recently while a Bluetooth LE pointer shared the radio, either captured audio thrown
    // away (a dropout) or the media channel refusing data for 100 ms or more several times. A smooth stream with the same mouse
    // and keyboard shows no notice: they only matter when the link actually suffers
    private func updateCoexistenceStutter() {
        let stats = controller?.writeBlockStats ?? MediaStreamerBlockStats(blocksOver50ms: 0, blocksOver100ms: 0, blocksOver200ms: 0, maxBlockMs: 0,
                                                                            blockedWrites: 0, partialWrites: 0, sendBufferBytes: -1, sendLowWaterBytes: -1)
        // A new stream (a new MediaStreamer) counts from 0 again: told by its blocked writes, which only grow over a streamer's
        // life and include no estimate of a block still going on, falling below the last reading. The 100 ms blocks are only
        // ever added, never taken as a new stream
        let previous = stats.blockedWrites < writeBlockStats.blockedWrites ? 0 : writeBlockStats.blocksOver100ms
        let added = stats.blocksOver100ms > previous ? stats.blocksOver100ms - previous : 0
        let now = Date()
        if isStreaming, added > 0 {
            recentLongBlocks += Array(repeating: now, count: Int(min(added, UInt64(Self.coexistenceBlocks))))
        }
        recentLongBlocks.removeAll { now.timeIntervalSince($0) > Self.coexistenceWindow }
        writeBlockStats = stats
        shortPacketsActive = controller?.shortPacketsActive ?? false
        effectiveMTU = controller?.effectiveMTU ?? 0
        channelMTU = controller?.channelMTU ?? 0
        let droppedRecently = lastDropout.map { now.timeIntervalSince($0) < Self.coexistenceWindow } ?? false
        let stutter = isStreaming && bleHIDCoexistence && (droppedRecently || recentLongBlocks.count >= Self.coexistenceBlocks)
        if stutter, !coexistenceStutter {
            BBLogMessage("Stream stuttering with a Bluetooth LE pointer on the radio (\(A2DPHIDCensusSummary(hidCensus)); \(recentLongBlocks.count) write blocks >= 100 ms in \(Int(Self.coexistenceWindow)) s, dropout \(droppedRecently)): the menu shows the coexistence notice")
        }
        coexistenceStutter = stutter
    }

    // Forget the stutter seen so far (the codec changed, the stream stopped or left streaming, other headphones): the notice
    // only comes back when the new stream stutters itself, not for up to 60 s from the old one. blockStats: also the last
    // write block statistics read (the controller is going away; a new one counts from 0)
    private func resetCoexistenceStutter(blockStats: Bool = false) {
        recentLongBlocks.removeAll()
        coexistenceStutter = false
        lastDropout = nil
        if blockStats {
            writeBlockStats = MediaStreamerBlockStats(blocksOver50ms: 0, blocksOver100ms: 0, blocksOver200ms: 0, maxBlockMs: 0,
                                                      blockedWrites: 0, partialWrites: 0, sendBufferBytes: -1, sendLowWaterBytes: -1)
            shortPacketsActive = false
            effectiveMTU = 0
            channelMTU = 0
        }
    }

    // The menu's coexistence notice: streaming, a Bluetooth LE pointer on the radio, the stream stuttered, not closed
    var showsCoexistenceNotice: Bool { isStreaming && coexistenceStutter && !coexistenceNoticeDismissed }

    func dismissCoexistenceNotice() {
        coexistenceNoticeDismissed = true
        BBLogMessage("Coexistence notice closed")
    }

    // The codec to offer in the coexistence notice: SBC, the codec the engine caps at 2-DH3 packets (363 B) while a Bluetooth
    // LE pointer is connected, when these headphones support it and it is not disabled. Not AAC: one access unit per packet is
    // about 850-930 B at 320 kbps, longer than LDAC's packets, and capping it at 363 B would hold it near 120 kbps. nil while
    // the stream already sends short packets (SBC, or aptX, also capped at 363 B)
    var shortPacketCodec: CodecID? {
        guard let current = configuration?.codec, current != .sbc, current != .aptX, !shortPacketsActive else { return nil }
        guard availableCodecs.contains(.sbc), !settings.disabledCodecs.contains(.sbc) else { return nil }
        return .sbc
    }

    // "Use SBC (shorter packets)" in the coexistence notice: prefer SBC for these headphones (switches without disconnecting)
    func useShortPacketCodec() {
        guard let codec = shortPacketCodec, let address = settings.activeDevice else { return }
        BBLogMessage("Switching to \(codec.rawValue) from the coexistence notice")
        resetCoexistenceStutter()
        setPreferredCodec(codec, for: address)
    }

    // Tracks cumulative listening time and completed sessions once to gate the one-time GitHub Star prompt
    private func trackStreamingUsage() {
        guard !settings.starPromptDismissed else { return }
        if isStreaming {
            streamSecondsAccumulator += 1
            currentSessionStreamSeconds += 1
            if streamSecondsAccumulator >= 60 {
                streamSecondsAccumulator = 0
                settings.completedStreamingMinutes += 1
            }
            if !currentSessionCounted && currentSessionStreamSeconds >= 180 {
                currentSessionCounted = true
                settings.streamingSessionsCount += 1
            }
        } else if !isConnected {
            currentSessionStreamSeconds = 0
            currentSessionCounted = false
        }
    }

    func refreshSystemState() {
        guard !Snapshot.isActive else { return }
        driverState = DriverManager.state
        let wasReady = virtualDeviceReady
        virtualDeviceReady = AudioOutput.virtualDevice != nil
        let virtual = AudioOutput.virtualDevice
        deviceRate = virtual.flatMap(AudioOutput.nominalSampleRate(of:)) ?? 0
        let sampleFormat = virtual.flatMap(AudioOutput.outputSampleFormat(of:))
        deviceBitDepth = sampleFormat?.bits ?? 0
        deviceFloat = sampleFormat?.isFloat ?? false
        blueBloomIsOutput = AudioOutput.isBlueBloomDefault
        outputName = AudioOutput.defaultOutputName
        let now = Date()
        if now.timeIntervalSince(lastWiFiCheck) >= 5 {
            lastWiFiCheck = now
            refreshAwdlHelperState()
            maybeAutoCheckForUpdates()
            wifiOn24GHz = A2DPWiFiOn24GHz()
            refreshBluetoothHID()
            refreshBluetoothChipset()
            let summary = A2DPWiFiSummary()
            if summary != lastWiFiSummary {
                if lastWiFiSummary.isEmpty {
                    BBLogMessage("Wi-Fi: \(summary)")
                } else {
                    BBLogMessage("Wi-Fi changed: \(lastWiFiSummary) → \(summary)")
                }
                lastWiFiSummary = summary
            }
        }
        devices.refresh()
        // The device appeared (just launched, or coreaudiod restarted): start what was waiting for it
        if !wasReady, virtualDeviceReady, !installingDriver, !uninstalling, controller == nil {
            BBLogMessage("Virtual device is available")
            if autoConnect { BBLogMessage("Auto-connect (test harness): connecting without waiting for the headphones") }
            startController(connect: autoConnect)
        }
    }

    // MARK: Sound output follows the connection state

    // On connecting (streaming starts or idle suspend) switch the output to Blue Bloom, only this once; if the user changes it manually afterwards, don't take it back;
    // when disconnected for more than 3 s (headphones off, out of range) or handed to macOS, restore the previous output so there is still sound
    private func updateOutputRouting(previous: LinkStatus? = nil) {
        guard settings.autoSwitchOutput else { return }
        // Calls: the headphones are macOS's for the call and their devices become the defaults; restoring the output 3 s after
        // the session ended would send sound to the speakers in the middle of the handover (review of PR #17). The defaults
        // from before the call are put back when it ends (endCallHandover)
        if callHandover != nil {
            linkDownSince = nil
            return
        }
        let connected = status == .streaming || status == .idle
        if connected {
            linkDownSince = nil
            let wasConnected = previous == .streaming || previous == .idle
            if let previous, !wasConnected, previous != status, !AudioOutput.isBlueBloomDefault {
                AudioOutput.switchToBlueBloom()
                switchedOutput = true
            }
            return
        }
        guard switchedOutput else { return }
        if status == .system || status == .stopped {
            restoreOutput()
            return
        }
        let since = linkDownSince ?? Date()
        linkDownSince = since
        if Date().timeIntervalSince(since) > 3 { restoreOutput() }
    }

    // Only restore an output Blue Bloom switched itself; leave one the user picked manually alone, except when Blue Bloom quits or is
    // turned off: then nothing reads the device, so hand the output back either way (GitHub issue #3). What was playing is paused
    // first, or it would suddenly come out of the speakers
    private func restoreOutput(evenIfChosenByUser: Bool = false, then next: (() -> Void)? = nil) {
        guard switchedOutput || (evenIfChosenByUser && AudioOutput.isBlueBloomDefault) else {
            next?()
            return
        }
        switchedOutput = false
        linkDownSince = nil
        pausePlayback { [weak self] in
            // Streaming came back while pausing and switched the output to Blue Bloom again: keep it
            if self?.switchedOutput != true { AudioOutput.restorePrevious() }
            next?()
        }
    }

    // While Blue Bloom is the output, pause the Now Playing app if sound plays into the device (VirtualDeviceKeepAlive.pausePlayback),
    // as macOS does when Bluetooth headphones disconnect
    private func pausePlayback(then next: @escaping () -> Void) {
        guard AudioOutput.isBlueBloomDefault else {
            next()
            return
        }
        VirtualDeviceKeepAlive.pausePlayback(then: next)
    }

    func useBlueBloomOutput() {
        AudioOutput.switchToBlueBloom()
        switchedOutput = true
        refreshSystemState()
    }

    // MARK: User actions

    // MARK: Calls (2026-12-10; reworked after the review of PR #17, 2026-12-14)

    // "Use the headphones for calls" turned on or off. The microphone is watched only while it is on; turned off during a
    // handover, the headphones are taken back now
    func setHandOverForCalls(_ enabled: Bool) {
        settings.handOverForCalls = enabled
        if enabled {
            microphoneWatcher.start()
            return
        }
        microphoneWatcher.stop()
        callCheck?.cancel()
        callCheck = nil
        endCallHandover(reason: "the setting was turned off", connect: true)
        keepDuringThisCall = false
    }

    // Another program started or stopped recording. Started (still after 0.5 s) while Blue Bloom holds the headphones: hand them
    // to macOS, so the call gets their microphone and the call channel (HFP). Stopped for 5 s after that: take them back. The
    // delays keep a short use (a sound check, one dictated word) or a gap in the call from switching
    func microphoneChanged(_ inUse: Bool) {
        if inUse {
            let apps = microphoneWatcher.inputApps
            BBLogMessage("Microphone in use\(apps.isEmpty ? "" : " by \(apps.joined(separator: ", "))")")
        } else {
            BBLogMessage("Microphone no longer in use")
            keepDuringThisCall = false
        }
        callCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            guard let self, self.microphoneWatcher.inUse == inUse else { return }
            if inUse {
                self.handOverForCall()
            } else {
                self.endCallHandover(reason: "microphone unused for 5 s", connect: true, resume: true)
            }
        }
        callCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + (inUse ? 0.5 : 5), execute: check)
    }

    private func handOverForCall() {
        guard settings.handOverForCalls, settings.enabled, callHandover == nil, !keepDuringThisCall, !stopping, !closingDown,
              let controller, status == .streaming || status == .idle, let address = settings.activeDevice else { return }
        guard controller.offersHandsfree || Self.offersHandsfree(address) else {
            BBLogMessage("Call: the headphones do not offer the hands-free profile (HFP), so macOS could not use their microphone either; keeping them")
            return
        }
        // The default devices from before the call, put back after it: macOS or the call app may move them to the headphones
        let handover = CallHandover(address: address,
                                    previousInputUID: AudioOutput.defaultInput.flatMap(AudioOutput.uid(of:)),
                                    previousOutputUID: AudioOutput.defaultOutput.flatMap(AudioOutput.uid(of:)))
        callHandover = handover
        BBLogMessage("Call: handing the headphones to macOS while the microphone is in use")
        // Pause first, as when Blue Bloom is turned off: otherwise the music goes on and mixes into the call once the headphones
        // are macOS's. Resumed after the call (approved 2026-12-21): a pause Blue Bloom sent here, or one the headphones sent
        // while sound played in the 5 s before (the XM5 pauses on its own when the call rings), either only if the sound did
        // stop: a ringing call app keeps playing, and then nothing of the user's is known to be paused
        let pausedByHeadphones = Date().timeIntervalSince(lastHeadphonesPause) < 5
        lastHeadphonesPause = .distantPast
        pausePlaybackReporting { [weak self] paused, silent in
            // Over already (Connect chosen, turned off, quitting): a pause just sent stays one
            guard let self, self.callHandover?.id == handover.id else { return }
            // The session drops the link and asks bluetoothd for an ordinary connection, which brings up A2DP, HFP and AVRCP
            // for macOS (A2DPSource's hand-back path); the controller then waits in LinkStatusSystem until taken back
            guard self.controller === controller, !self.stopping,
                  controller.handToSystem(withReason: "a call needs the headphones' microphone") else {
                BBLogMessage("Call: no session holds the headphones right now, keeping them")
                self.callHandover = nil
                if paused, !self.stopping { MediaKeys.resumeAfterCall() }
                return
            }
            self.callHandover?.sessionEnding = true
            self.callHandover?.resumeMusic = paused || (pausedByHeadphones && silent)
            if pausedByHeadphones, !paused, silent { BBLogMessage("Call: the headphones paused the music just before the call, resumed after it") }
        }
    }

    // Play again what was paused for a call, if the headphones are Blue Bloom's and no (other) call runs
    private func resumeAfterCall() {
        guard isConnected, !microphoneWatcher.inUse, settings.enabled, !stopping, !closingDown else {
            BBLogMessage("Call: not resuming playback, the headphones are not connected or a microphone is in use again")
            return
        }
        MediaKeys.resumeAfterCall()
    }

    // Whether the headphones offer the hands-free profile (0x111E) in the service records macOS keeps for them; the controller
    // knows better while it has a session (this cache can be empty right after launch)
    private static func offersHandsfree(_ address: String) -> Bool {
        guard let device = IOBluetoothDevice(addressString: address) else { return false }
        return device.getServiceRecord(for: IOBluetoothSDPUUID(uuid16: BluetoothSDPUUID16(0x111E))) != nil
    }

    // The controller reports LinkStatusSystem: if that is the handover's session, start waiting for macOS's audio devices. Not
    // earlier: while the session closes, devices of the old link could still be there, and closing takes much of the time
    private func sessionHandedOver() {
        guard let handover = callHandover, handover.sessionEnding else { return }
        callHandover?.sessionEnding = false
        waitForHeadphonesAudio(handover, wait: HeadphonesAudioWait())
    }

    // Every 0.25 s for up to 20 s: once macOS publishes the headphones' devices, make them the default output and input, so a
    // call app that follows the system setting moves to the headphones
    private func waitForHeadphonesAudio(_ handover: CallHandover, wait: HeadphonesAudioWait) {
        guard callHandover?.id == handover.id else { return }
        var wait = wait
        let step = wait.step(device: { AudioOutput.headphonesDevice(address: handover.address, input: $0) },
                             setDefault: { $1 ? AudioOutput.setDefaultInput($0) : AudioOutput.setDefaultOutput($0) })
        switch step {
        case .again:
            DispatchQueue.main.asyncAfter(deadline: .now() + HeadphonesAudioWait.interval) { [weak self, wait] in
                MainActor.assumeIsolated { self?.waitForHeadphonesAudio(handover, wait: wait) }
            }
        case .done:
            BBLogMessage("Call: the headphones are the default output and input, \(wait.seconds) s after macOS got them")
        case .timedOut:
            BBLogMessage("Call: macOS did not publish all of the headphones' audio within \(wait.seconds) s (output \(wait.outputSet ? "set" : "missing"), input \(wait.inputSet ? "set" : "missing"))")
            // Blue Bloom's device is still the default and nobody reads it: the call would be silent to its end
            callHandover?.fallbackOutputUID = AudioOutput.leaveBlueBloom(preferring: handover.previousOutputUID)
        }
    }

    // A call handover ends: after the call, or because the user acted (connect, headphones chosen, mode changed, the setting
    // turned off, Blue Bloom turned off or on). Nothing when there is none.
    // restoreDefaults: put back the default input and output from before the call, while they still exist; otherwise the next
    // session's hands-free guard would only find the headphones' devices and fall back to the built-in ones.
    // connect: take the headphones back now (callers that connect or restart on their own leave it false).
    // resume: after the call, play again if Blue Bloom paused the player for it, for 30 s at most; a take-back that only
    // succeeds later (headphones off, out of range) does not start the music out of the blue
    private func endCallHandover(reason: String, restoreDefaults: Bool = true, connect: Bool = false, resume: Bool = false) {
        guard let handover = callHandover else { return }
        callHandover = nil
        callCheck?.cancel()
        callCheck = nil
        // Taken back by hand while the call still runs: don't hand them over again for this call
        keepDuringThisCall = microphoneWatcher.inUse
        BBLogMessage("Call handover over (\(reason))\(connect ? ", taking the headphones back" : "")")
        if restoreDefaults {
            restoreDefault(uid: handover.previousInputUID, input: true, after: handover)
            restoreDefault(uid: handover.previousOutputUID, input: false, after: handover)
        }
        resumeAfterCallUntil = resume && handover.resumeMusic ? Date().addingTimeInterval(30) : nil
        guard connect, settings.enabled, !stopping, !closingDown else { return }
        if let controller { controller.connectNow() } else { startController(connect: true) }
    }

    // Only while the default is still where the call left it: one the user chose during the call stays
    private func restoreDefault(uid: String?, input: Bool, after handover: CallHandover) {
        guard let uid, let device = AudioOutput.device(uid: uid) else { return }
        let current = input ? AudioOutput.defaultInput : AudioOutput.defaultOutput
        guard current != device else { return }
        guard AudioOutput.isLeftFromCall(defaultUID: current.flatMap(AudioOutput.uid(of:)), address: handover.address, input: input,
                                         fallbackUID: handover.fallbackOutputUID) else {
            BBLogMessage("Call: default \(input ? "input" : "output") changed during the call, leaving it")
            return
        }
        let ok = input ? AudioOutput.setDefaultInput(device) : AudioOutput.setDefaultOutput(device)
        BBLogMessage("Call: default \(input ? "input" : "output") back to \(AudioOutput.name(of: device) ?? uid)\(ok ? "" : " failed")")
    }

    // Blue Bloom is quitting, or its driver is being installed or removed: a call handover, or one about to start, ends here.
    // The headphones and the default devices stay with macOS and the call. Before stopController, which waits for the session
    private func abandonCallHandover(reason: String) {
        callCheck?.cancel()
        callCheck = nil
        endCallHandover(reason: reason, restoreDefaults: false)
        resumeAfterCallUntil = nil
    }

    // pausePlayback, saying whether that paused what played and whether the Blue Bloom device is silent now (false when Blue
    // Bloom is not the output: not known, nothing of its is to be played again)
    private func pausePlaybackReporting(then next: @escaping (_ paused: Bool, _ silent: Bool) -> Void) {
        guard AudioOutput.isBlueBloomDefault else {
            next(false, false)
            return
        }
        VirtualDeviceKeepAlive.pausePlaybackReporting(then: next)
    }

    func setEnabled(_ enabled: Bool) {
        // Turned off or on by hand: a call handover in progress no longer applies; turned off, the headphones stay with macOS
        // and the call keeps its devices
        endCallHandover(reason: enabled ? "Blue Bloom turned on" : "Blue Bloom turned off", restoreDefaults: false)
        resumeAfterCallUntil = nil
        settings.enabled = enabled
        if enabled {
            startController()
            runTrigger(.appEnabled)
            return
        }
        // Pause before closing the stream, so the song stops where it was heard in the headphones
        pausePlayback { [weak self] in
            guard let self, !self.settings.enabled else { return }
            self.leave(.appDisabling) { [weak self] in self?.restoreOutput(evenIfChosenByUser: true) }
        }
    }

    func activate(_ device: BluetoothDevice) {
        // During a call handover, choosing headphones takes over again: the current ones are connected below, others restart
        let inCall = callHandover != nil
        endCallHandover(reason: "headphones chosen")
        // Choosing the current headphones again connects them, if nothing is connecting yet
        if device.address == settings.activeDevice, controller != nil {
            if canConnect || inCall { connectNow() }
            return
        }
        // The controller of the headphones before stops in the background (seconds when handing them back to macOS): their
        // controls go at once, so nothing shown or touched meanwhile is theirs (control keys do not name the headphones)
        if device.address != settings.activeDevice {
            if status == .system { controller?.systemLinkLost() }
            detachControls()
        }
        settings.activeDevice = device.address
        if devices.record(device.address).mode == .system { devices.setMode(.automatic, for: device.address) }
        if !settings.enabled { settings.enabled = true }
        restartController(connect: true)
    }

    func setMode(_ mode: DeviceMode, for address: String) {
        devices.setMode(mode, for: address)
        guard address == settings.activeDevice else { return }
        endCallHandover(reason: "mode changed")
        restartController()
    }

    // Preferred codec: while streaming, don't disconnect the headphones; close the stream and reconfigure with the new codec
    func setPreferredCodec(_ codec: CodecID?, for address: String) {
        devices.setPreferredCodec(codec, for: address)
        guard address == settings.activeDevice else { return }
        // During a call handover the next session reads the options when it takes the headphones back
        if status == .system { if callHandover == nil { restartController() } } else { controller?.updateOptions(codecOptions(for: address)) }
    }

    // MARK: Headset commands and plugins

    // Every command that runs for these headphones, in the order they run: the user's own, then those of the plugins
    // switched on for them, plugin by plugin in the order of the plugin list
    func headsetCommands(for address: String) -> [HeadsetCommand] {
        resolvedCommands(for: address).run
    }

    // The commands of plugins switched on for these headphones that are left out, and why (for diagnostics)
    func droppedCommands(for address: String) -> [(command: HeadsetCommand, reason: String)] {
        resolvedCommands(for: address).dropped
    }

    // Which of them run and which are left out is decided by the engine (HeadsetCommandSelection)
    private func resolvedCommands(for address: String) -> (run: [HeadsetCommand], dropped: [(command: HeadsetCommand, reason: String)]) {
        let record = devices.record(address)
        let selection = HeadsetCommandSelection(ownCommands: record.ownCommands,
                                                plugins: plugins.plugins.filter { record.plugins.contains($0.identifier) })
        // An automatic command the user switched off for these headphones is left out like one another plugin wins over;
        // buttons stay (each is something the user chooses to press)
        let off = Set(record.disabledCommands)
        let run = selection.commands.filter { $0.trigger == .button || !off.contains($0.identifier) }
        let switchedOff = selection.commands.filter { $0.trigger != .button && off.contains($0.identifier) }
            .map { ($0, "switched off for these headphones") }
        return (run, selection.dropped.map { ($0, selection.reasons[$0.identifier] ?? "") } + switchedOff)
    }

    // The controls (format 3 plugins) of the plugins switched on for these headphones, plugin by plugin in the order of the
    // plugin list; a control whose key (provides) an earlier plugin already sets is left out, as commands are
    func headsetControls(for address: String) -> [HeadsetControl] {
        let record = devices.record(address)
        var owners: [String: String] = [:]
        var controls: [HeadsetControl] = []
        for plugin in plugins.plugins where record.plugins.contains(plugin.identifier) {
            for control in plugin.controls where control.provides.isEmpty || owners[control.provides] == nil {
                controls.append(control)
            }
            for key in plugin.commands.map(\.provides) + plugin.controls.map(\.provides) where !key.isEmpty && owners[key] == nil {
                owners[key] = plugin.identifier
            }
        }
        return controls
    }

    // The controller's controls follow the plugins switched on for its headphones
    private func refreshControls() {
        guard let controller = activeController, let address = settings.activeDevice else { return }
        let channel = controller.controlChannel
        channel.controls = headsetControls(for: address)
        // A control that left (its plugin switched off) is given its stored value again when it comes back
        restoredControlKeys.formIntersection(Set(channel.controls.map(\.key)))
        restoreControlValues(on: channel, address: address)
        controlStates = channel.states
        controlReadFailure = channel.readFailure
    }

    // The running session's commands follow the plugins and switches too, for its later moments (StreamController)
    private func refreshCommandPlan() {
        activeController?.refreshCommandPlan()
    }

    // The controller of the current headphones; nil while there is none, or the one there is still stops for the headphones
    // before (activate)
    private var activeController: StreamController? {
        guard let controller, let address = settings.activeDevice,
              PluginLogEntry.addressKey(controller.device.addressString ?? "") == PluginLogEntry.addressKey(address) else { return nil }
        return controller
    }

    // What runs while connecting, for telling whether a change needs headphones left to macOS decided on again
    private func connectingCommands(for address: String) -> [String] {
        headsetCommands(for: address).filter { $0.trigger == .beforeCodecSelection }
            .map { "\($0.identifier) \($0.target) \($0.afterwards.rawValue) \($0.steps.map { "\($0.kind.rawValue) \($0.payload?.base64EncodedString() ?? $0.pattern ?? "\($0.seconds)")" })" }
    }

    // A change of what runs while connecting, for the current headphones left to macOS: decided on again right away (during a
    // call handover, when the headphones are taken back)
    private func reconsiderIfConnectingChanged(_ before: [String], for address: String) {
        if connectingCommands(for: address) != before, address == settings.activeDevice, status == .system, callHandover == nil { restartController() }
    }

    private func commandPlan(for address: String) -> HeadsetCommandPlan? {
        let commands = headsetCommands(for: address)
        guard !commands.isEmpty else { return nil }
        let plan = HeadsetCommandPlan()
        plan.commands = commands
        return plan
    }

    // The commands that get a button in the menu
    func commandButtons(for address: String) -> [HeadsetCommand] {
        headsetCommands(for: address).filter { $0.trigger == .button }
    }

    // Whether a plugin says it is for these headphones (by their Device ID record or their name); nil when it does not say
    // for which it is
    func pluginFits(_ plugin: HeadsetPlugin, device: BluetoothDevice) -> Bool? {
        guard !plugin.matches.isEmpty else { return nil }
        var vendor: UInt16 = 0, product: UInt16 = 0
        var ids: (NSNumber, NSNumber)?
        if !Snapshot.isActive, let bluetooth = IOBluetoothDevice(addressString: device.address), A2DPDeviceIDs(bluetooth, &vendor, &product) {
            ids = (NSNumber(value: vendor), NSNumber(value: product))
        }
        return plugin.matchesVendorID(ids?.0, productID: ids?.1, name: device.name)
    }

    // The user's commands and plugin switches for one pair of headphones. What runs while connecting takes effect at the next
    // connection; headphones left to macOS are decided on again right away when that part changed, like after a codec setting:
    // it may be what makes them offer a codec worth taking over for
    func setHeadsetCommands(_ commands: [HeadsetCommandEntry], reconnectAfterConnect: Bool, plugins enabled: [String], for address: String) {
        let before = connectingCommands(for: address)
        devices.setCommands(commands, reconnectAfterConnect: reconnectAfterConnect, plugins: enabled, for: address)
        let all = headsetCommands(for: address)
        BBLogMessage("Headset commands for \(address): \(all.count) on (\(commands.count) own, \(enabled.count) plugin(s): \(enabled.joined(separator: ", ")))")
        refreshControls()
        refreshCommandPlan()
        reconsiderIfConnectingChanged(before, for: address)
    }

    // Installs a plugin file; a newer file of an installed plugin replaces it and stays switched on where it was
    @discardableResult
    func installPlugin(_ data: Data) -> Result<HeadsetPlugin, PluginStore.PluginError> {
        let before = settings.activeDevice.map(connectingCommands(for:))
        let result = plugins.install(data)
        guard case .success = result else { return result }
        refreshControls()
        refreshCommandPlan()
        if let before, let address = settings.activeDevice { reconsiderIfConnectingChanged(before, for: address) }
        return result
    }

    // MARK: Plugin Studio Routing

    // Protects unsaved edits in the single Plugin Studio window before loading another plugin or template.
    private func confirmReplaceStudioDocumentIfDirty() -> Bool {
        guard !Snapshot.isActive, studioDocument.isDirty else { return true }
        studioDocument.runValidationNow()
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Replace unsaved changes in Plugin Studio?")
        let title = studioDocument.displayTitle
        alert.informativeText = String(localized: "“\(title)” has changes that haven't been installed yet.")
        let canInstall = studioDocument.isValid && studioDocument.activeData.count <= PluginStore.maxFileBytes
        if canInstall {
            alert.addButton(withTitle: String(localized: "Install & Continue"))
            alert.addButton(withTitle: String(localized: "Discard Changes"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                guard let plugin = studioDocument.compiledPlugin else { return false }
                let result = installPluginFromStudio(
                    studioDocument.activeData,
                    pluginID: plugin.identifier,
                    enableForAddress: studioDocument.legacyMigrationAddress,
                    clearLegacyAddress: studioDocument.clearLegacyAfterInstall ? studioDocument.legacyMigrationAddress : nil
                )
                switch result {
                case .success:
                    studioDocument.markClean()
                    return true
                case .failure(let error):
                    let errAlert = NSAlert()
                    errAlert.alertStyle = .warning
                    errAlert.messageText = String(localized: "This plugin can't be installed")
                    errAlert.informativeText = error.message
                    errAlert.runModal()
                    return false
                }
            case .alertSecondButtonReturn:
                return true
            default:
                return false
            }
        } else {
            alert.addButton(withTitle: String(localized: "Discard Changes"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            return alert.runModal() == .alertFirstButtonReturn
        }
    }

    @discardableResult
    func prepareNewPluginInStudio(_ template: PluginStudioTemplate) -> Bool {
        guard confirmReplaceStudioDocumentIfDirty() else { return false }
        studioDocument.loadTemplate(template, deviceName: activeDevice?.name)
        return true
    }

    @discardableResult
    func prepareEditPluginInStudio(_ id: String, duplicate: Bool = false) -> Bool {
        guard let data = plugins.rawData(for: id) else { return false }
        guard confirmReplaceStudioDocumentIfDirty() else { return false }
        studioDocument.loadInstalled(data: data, pluginID: id, duplicate: duplicate, startInJSON: false)
        return true
    }

    @discardableResult
    func prepareUnreadablePluginInStudio(_ id: String) -> Bool {
        guard let data = plugins.rawData(for: id) else { return false }
        guard confirmReplaceStudioDocumentIfDirty() else { return false }
        studioDocument.loadInstalled(data: data, pluginID: id, duplicate: false, startInJSON: true)
        return true
    }

    @discardableResult
    func prepareLegacyMigrationInStudio(device: BluetoothDevice, record: DeviceRecord? = nil) -> Bool {
        guard confirmReplaceStudioDocumentIfDirty() else { return false }
        studioDocument.loadLegacyMigration(device: device, record: record ?? devices.record(device.address))
        return true
    }

    @discardableResult
    func installPluginFromStudio(_ data: Data, pluginID: String, enableForAddress: String?, clearLegacyAddress: String?) -> Result<HeadsetPlugin, PluginStore.PluginError> {
        let result = installPlugin(data)
        guard case .success(let installed) = result else {
            return result
        }
        let installedID = installed.identifier
        if let clearLegacyAddress {
            devices.clearLegacyCommands(for: clearLegacyAddress)
            refreshControls()
            refreshCommandPlan()
        }
        if let address = enableForAddress {
            setPlugin(installedID, enabled: true, for: address)
        } else if let current = activeDevice,
                  pluginFits(installed, device: current) == true,
                  !devices.record(current.address).plugins.contains(installedID) {
            setPlugin(installedID, enabled: true, for: current.address)
        }
        return result
    }

    // One place up or down the plugin list: which plugin wins a key it shares with another may change, and with it the
    // commands that run and the controls shown
    func movePlugin(_ id: String, up: Bool) {
        let before = settings.activeDevice.map(connectingCommands(for:))
        plugins.move(id, up: up)
        refreshControls()
        refreshCommandPlan()
        if let before, let address = settings.activeDevice { reconsiderIfConnectingChanged(before, for: address) }
    }

    func movePlugins(fromOffsets source: IndexSet, toOffset destination: Int) {
        let before = settings.activeDevice.map(connectingCommands(for:))
        plugins.movePlugins(fromOffsets: source, toOffset: destination)
        refreshControls()
        refreshCommandPlan()
        if let before, let address = settings.activeDevice { reconsiderIfConnectingChanged(before, for: address) }
    }

    // Plugin files opened from outside the app (double-clicked in Finder, dropped on the app, "Open With"): the same
    // question as in Settings, and with it the offer to switch the plugin on for the current headphones when it is made for
    // them and not on yet. For other headphones it is switched on in Settings, where a mismatch asks first
    func openPluginFiles(_ urls: [URL]) {
        for url in urls {
            BBLogMessage("Plugin file opened: \(url.lastPathComponent)")
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            guard let data = try? Data(contentsOf: url), data.count <= PluginStore.maxFileBytes else {
                alert.messageText = String(localized: "This plugin can't be installed")
                alert.informativeText = String(localized: "The file can't be read or is larger than 1 MB.")
                alert.runModal()
                continue
            }
            switch PluginStore.read(data) {
            case .failure(let error):
                BBLogMessage("Plugin file refused: \(error.message)")
                alert.messageText = String(localized: "This plugin can't be installed")
                alert.informativeText = error.message
                alert.runModal()
            case .success(let plugin):
                alert.messageText = String(localized: "Install “\(plugin.name)”?")
                alert.informativeText = plugins.installDetails(plugin)
                alert.addButton(withTitle: String(localized: "Install"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                let current = settings.activeDevice.flatMap { address in devices.devices.first { $0.address == address } }
                var offered: BluetoothDevice?
                if let current, pluginFits(plugin, device: current) == true, !devices.record(current.address).plugins.contains(plugin.identifier) {
                    offered = current
                    alert.showsSuppressionButton = true
                    alert.suppressionButton?.title = String(localized: "Use with “\(current.name)”")
                    alert.suppressionButton?.state = .on
                }
                guard alert.runModal() == .alertFirstButtonReturn else { continue }
                if case .success(let installed) = installPlugin(data), let offered, alert.suppressionButton?.state == .on {
                    let record = devices.record(offered.address)
                    setHeadsetCommands(record.commands, reconnectAfterConnect: record.reconnectAfterConnect,
                                       plugins: record.plugins + [installed.identifier], for: offered.address)
                }
            }
        }
    }

    // Removes a plugin and switches it off everywhere
    func removePlugin(_ id: String) {
        let before = settings.activeDevice.map(connectingCommands(for:))
        plugins.remove(id)
        for (address, record) in devices.records where record.plugins.contains(id) {
            devices.setCommands(record.commands, reconnectAfterConnect: record.reconnectAfterConnect, plugins: record.plugins.filter { $0 != id }, for: address)
        }
        refreshControls()
        refreshCommandPlan()
        if let before, let address = settings.activeDevice { reconsiderIfConnectingChanged(before, for: address) }
    }

    // How each command last went, by headphones and command identifier (shown next to plugins, written to diagnostics)
    private(set) var commandOutcomes: [String: [String: HeadsetCommandOutcome]] = [:]
    // Command buttons in the menu, by buttonKey: those being run (each locks only its own button, other headphones and other
    // buttons stay usable), and how the last run of each went (shown on its button for a moment)
    private(set) var runningCommands: Set<String> = []
    private(set) var buttonOutcomes: [String: HeadsetCommandOutcome] = [:]

    static func buttonKey(_ address: String, _ identifier: String) -> String {
        "\(PluginLogEntry.addressKey(address))|\(identifier)"
    }

    // The controls of the current headphones as the engine knows them (HeadsetControlChannel), by control key; empty while no
    // controller runs. Whether the link to the headphones is up for them (the controls are usable)
    private(set) var controlStates: [String: HeadsetControlState] = [:]
    private(set) var controlLinkUp = false
    // Most recent background automatic query failure (shown once at the top slot of the controls card)
    private(set) var controlReadFailure: HeadsetControlError?
    // Failures of automatic commands of the current headphones on this connection (HeadsetHealthMonitor), and the keys of
    // those the monitor surfaced (it holds back what it showed less than 30 minutes ago)
    private(set) var healthEvents: [HeadsetHealthEvent] = []
    private(set) var surfacedHealthKeys: Set<String> = []
    private(set) var retryingHealthKeys: Set<String> = []
    // What commands and control operations did, per pair of headphones (PluginLogEntry.addressKey), oldest first, at most
    // executionLogCapacity each
    private(set) var executionLog: [String: [PluginLogEntry]] = [:]
    static let executionLogCapacity = 200
    // Action controls: those running, and how the last run went (by control key)
    private(set) var runningActions: Set<String> = []
    private(set) var actionResults: [String: ActionResult] = [:]
    // Commands being run by Test Now, by identifier
    private(set) var testingCommands: Set<String> = []
    // The Settings window's pane (Plugins can be opened from the menu)
    var settingsTab: SettingsTab = .general
    // The value the user last asked of each control, for Retry after a failed write
    @ObservationIgnored private var requestedValues: [String: Any] = [:]
    // Controls of the current controller already given their stored value
    @ObservationIgnored private var restoredControlKeys: Set<String> = []

    typealias ActionResult = PluginActionResult

    // What is known about headphones that macOS has, for the commands' conditions: the codecs they declared last time
    private func systemState(for address: String) -> HeadsetState {
        let state = HeadsetState()
        state.offeredCodecs = devices.record(address).codecs.map(\.name)
        state.throughBlueBloom = false
        return state
    }

    // Through the controller when the headphones are its own (one RFCOMM request at a time on its link); otherwise directly,
    // which reaches headphones connected through macOS. Headphones that are not connected answer "not run"
    // Failures of automatic commands of the controller's headphones go to its health monitor
    // source: what started them, for the log (nil: the command's own trigger, or a button). countsForHealth: NO for Test Now,
    // which the user watches as it goes
    private func run(_ commands: [HeadsetCommand], on address: String, source: PluginLogEntry.Source? = nil, countsForHealth: Bool = true,
                     then done: (([String: HeadsetCommandOutcome]) -> Void)? = nil) {
        let started = Date()
        let finished: ([String: HeadsetCommandReport]) -> Void = { [weak self] reports in
            MainActor.assumeIsolated {
                let outcomes = reports.mapValues(\.outcome)
                // These reports come only here (the session reports what it ran of its own accord, not these): a command that
                // sets a control moves the control, and the failure of an automatic one counts, once
                if let self, let controller = self.activeController, address == self.settings.activeDevice {
                    for command in commands {
                        guard let report = reports[command.identifier] else { continue }
                        controller.controlChannel.apply(report, of: command)
                        if countsForHealth { controller.healthMonitor.record(report, of: command, address: address) }
                    }
                }
                // One command alone is timed; for several the time is that of the whole round
                let duration = commands.count == 1 ? Date().timeIntervalSince(started) : nil
                for command in commands {
                    guard let report = reports[command.identifier] else { continue }
                    let origin = source ?? (command.trigger == .button ? .button : .automatic(command.trigger))
                    self?.log(report, of: command, address: address, source: origin, duration: duration, date: started)
                }
                self?.commandOutcomes[address, default: [:]].merge(outcomes) { $1 }
                done?(outcomes)
            }
        }
        if let controller = activeController, address == settings.activeDevice {
            controller.send(commands, systemState: systemState(for: address), reportCompletion: finished)
        } else {
            HeadsetCommandSender.send(commands, toAddress: address, state: systemState(for: address), reportCompletion: finished)
        }
    }

    func runButton(_ command: HeadsetCommand, on address: String) {
        let key = Self.buttonKey(address, command.identifier)
        guard !runningCommands.contains(key), !Snapshot.isActive else { return }
        let id = command.identifier
        runningCommands.insert(key)
        buttonOutcomes[key] = nil
        BBLogMessage("Command button: \(command.name)")
        run([command], on: address, source: .button) { [weak self] outcomes in
            guard let self else { return }
            self.runningCommands.remove(key)
            let outcome = outcomes[id] ?? .notRun
            self.buttonOutcomes[key] = outcome
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated {
                    if self?.buttonOutcomes[key] == outcome, self?.runningCommands.contains(key) == false { self?.buttonOutcomes[key] = nil }
                }
            }
        }
    }

    // The commands for headphones that are on macOS and stay there. Right after Blue Bloom hands them back macOS is still
    // connecting them, and "not run" then means "not connected yet": tried again a few times
    private func runSystemConnected(_ address: String, attempt: Int = 0) {
        // Controls are ready on the macOS connection too (linkReady); their commands run with those for systemConnected
        // During a call macOS has the headphones only for the call: the controls stay usable by hand, but their onConnect reads
        // (and the linkReady commands) are not sent mid-call; they run once Blue Bloom takes the headphones back
        let inCall = callHandover != nil
        if attempt == 0, status == .system, settings.activeDevice == address, !Snapshot.isActive {
            activeController?.systemLinkReady(runningOnConnect: !inCall)
            refreshControlLink()
        }
        var commands = headsetCommands(for: address).filter { $0.trigger == .systemConnected || $0.trigger == .linkReady }
        if inCall {
            let skipped = commands.filter { $0.trigger == .linkReady }.count
            if skipped > 0 { BBLogMessage("systemConnected during a call: not running \(skipped) linkReady headset command(s)") }
            commands = commands.filter { $0.trigger != .linkReady }
        }
        guard !commands.isEmpty, status == .system, settings.activeDevice == address, !Snapshot.isActive else { return }
        BBLogMessage("systemConnected: running \(commands.count) headset command(s) for \(address)")
        run(commands, on: address) { [weak self] outcomes in
            guard attempt < 3, outcomes.values.allSatisfy({ $0 == .notRun }) else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                MainActor.assumeIsolated { self?.runSystemConnected(address, attempt: attempt + 1) }
            }
        }
    }

    // Blue Bloom is being switched off or is quitting: the commands for that moment, then the controller stopped. For the
    // controller's headphones they go with the controller's own commands for giving the headphones up, as one round with one
    // time limit (StreamController stopAfterCommands); the others get the same limit on their own connections
    private func leave(_ trigger: HeadsetCommandTrigger, then done: @escaping () -> Void) {
        let own = controller != nil ? settings.activeDevice : nil
        var parts = 2
        let part = {
            parts -= 1
            if parts == 0 { done() }
        }
        runTrigger(trigger, excluding: own, budget: HeadsetCommandLeaveBudgetSeconds, then: part)
        stopController(after: own.map { headsetCommands(for: $0).filter { $0.trigger == trigger } } ?? [], then: part)
    }

    // A moment only the app knows (Blue Bloom switched on or off, quitting, the Mac woke): its commands for the given
    // headphones, or for every pair that has some. done is called once all have finished, or after
    // budget seconds when leaving must not wait
    func runTrigger(_ trigger: HeadsetCommandTrigger, on only: String? = nil, excluding: String? = nil, budget: Double? = nil,
                    then done: (() -> Void)? = nil) {
        var finished = false
        let finish = {
            guard !finished else { return }
            finished = true
            done?()
        }
        guard !Snapshot.isActive else { return finish() }
        var pending = 0
        for address in only.map({ [$0] }) ?? Array(devices.records.keys) where address != excluding {
            var commands = headsetCommands(for: address).filter { $0.trigger == trigger }
            if let controller = activeController, address == settings.activeDevice {
                commands = controller.healthMonitor.commandsToRunAutomatically(commands, address: address)
            }
            guard !commands.isEmpty else { continue }
            pending += 1
            BBLogMessage("\(HeadsetCommand.name(of: trigger)): running \(commands.count) headset command(s) for \(address)")
            run(commands, on: address) { _ in
                pending -= 1
                if pending == 0 { finish() }
            }
        }
        guard pending > 0 else { return finish() }
        if let budget { DispatchQueue.main.asyncAfter(deadline: .now() + budget) { finish() } }
    }

    // Codec settings changed: the streaming session reselects with the new options
    func codecSettingsChanged() {
        guard let address = settings.activeDevice else { return }
        // No session after handing back to macOS: decide again with the new settings whether to take over (during a call
        // handover, when the headphones are taken back)
        if status == .system { if callHandover == nil { restartController() } } else { controller?.updateOptions(codecOptions(for: address)) }
    }

    func acceptNotice() {
        settings.acceptedNotice = WelcomeView.noticeVersion
        BBLogMessage("First-run notice accepted (version \(WelcomeView.noticeVersion))")
        startController()
    }

    func allowUntestedSystem() {
        guard !Snapshot.isActive else { return }
        settings.untestedSystemAllowed = Compatibility.majorVersion
        BBLogMessage("User agreed to try untested macOS \(Compatibility.versionText)")
        startController()
    }

    // Uninstall: close the stream and release the headphones first, then delete the driver (needs the administrator password; cancelling aborts it all and resumes streaming), then remove the login item,
    // settings and log, move the app to the Trash and quit
    func uninstall() {
        guard !Snapshot.isActive, !uninstalling else { return }
        uninstalling = true
        BBLogMessage("Starting uninstall")
        abandonCallHandover(reason: "uninstalling")
        awdlClient.releaseSync()
        awdlSuppressed = false
        stopController { [weak self] in
            guard let self else { return }
            if let error = DriverManager.uninstall() {
                self.uninstalling = false
                self.uninstallError = self.userFacingError(error)
                self.startController()
                return
            }
            LoginItem.set(false)
            try? FileManager.default.removeItem(at: LogFile.url)
            try? FileManager.default.removeItem(at: LogFile.previousURL)
            // The callback isn't guaranteed to run on the main thread
            NSWorkspace.shared.recycle([Bundle.main.bundleURL]) { _, error in
                DispatchQueue.main.async {
                    if let error {
                        // Moving to the Trash failed: the driver is already deleted; stay here and report the error, the user removes the app manually
                        self.uninstalling = false
                        self.uninstallError = self.userFacingError(error.localizedDescription)
                        return
                    }
                    self.settings.resetAll()
                    NSApp.terminate(nil)
                }
            }
        }
    }

    func installDriver() {
        guard !Snapshot.isActive else { return }
        installingDriver = true
        driverError = nil
        abandonCallHandover(reason: "installing the audio device")
        stopController { [weak self] in
            guard let self else { return }
            if let error = DriverManager.install() {
                self.driverError = self.userFacingError(error)
                self.installingDriver = false
                self.startController()
                return
            }
            self.waitForVirtualDevice(attempts: 20)
        }
    }

    // Turns the "Headphone buttons as media keys" setting on or off; turning it on asks for the Accessibility permission if missing
    func setButtonsAsMediaKeys(_ enabled: Bool) {
        settings.buttonsAsMediaKeys = enabled
        if enabled { MediaKeys.requestAccess(stillWanted: { [weak self] in self?.settings.buttonsAsMediaKeys == true }) }
    }

    // Turns "Inherit the link priority from macOS" on or off; a change reconnects the headphones if Blue Bloom has them, so it is
    // tried on a new link (StreamController.inheritACLPriority)
    func setInheritACLPriority(_ enabled: Bool) {
        guard settings.inheritACLPriority != enabled else { return }
        settings.inheritACLPriority = enabled
        BBLogMessage("Inherit ACL priority turned \(enabled ? "on" : "off")")
        controller?.inheritACLPriority = enabled
    }

    // Enables or disables automatic AWDL suppression while streaming; installs the privileged helper on demand when first enabled
    func setPauseAWDLWhileStreaming(_ enabled: Bool) {
        guard !Snapshot.isActive else { return }
        if !enabled {
            settings.pauseAWDLWhileStreaming = false
            updateAwdlSuppression()
            return
        }
        awdlHelperState = AwdlHelperManager.state
        if awdlHelperState == .current {
            settings.pauseAWDLWhileStreaming = true
            updateAwdlSuppression()
            return
        }
        installAwdlHelper(enableAfterInstall: true)
    }

    func installAwdlHelper(enableAfterInstall: Bool = false) {
        guard !Snapshot.isActive, !installingAwdlHelper else { return }
        installingAwdlHelper = true
        awdlHelperError = nil
        // Drop any connection to the old daemon first: install() replaces and restarts it, which would leave a dead fd
        // behind while awdlClient still reports active, so the post-install updateAwdlSuppression() would never reconnect
        awdlClient.releaseSync()
        awdlSuppressed = false
        if let error = AwdlHelperManager.install() {
            awdlHelperError = userFacingHelperError(error)
            installingAwdlHelper = false
            // Install failed or was cancelled: the previous helper (if any) is untouched, so resume suppression with it
            updateAwdlSuppression()
            return
        }
        waitForAwdlHelper(attempts: 10, enableAfterInstall: enableAfterInstall)
    }

    func uninstallAwdlHelper() {
        guard !Snapshot.isActive, !installingAwdlHelper else { return }
        installingAwdlHelper = true
        awdlHelperError = nil
        settings.pauseAWDLWhileStreaming = false
        awdlClient.releaseSync()
        awdlSuppressed = false
        if let error = AwdlHelperManager.uninstall() {
            awdlHelperError = userFacingHelperError(error)
        }
        awdlHelperState = AwdlHelperManager.state
        installingAwdlHelper = false
    }

    private func waitForAwdlHelper(attempts: Int, enableAfterInstall: Bool) {
        awdlHelperState = AwdlHelperManager.state
        if awdlHelperState == .current || attempts <= 0 {
            installingAwdlHelper = false
            if awdlHelperState == .current {
                if enableAfterInstall { settings.pauseAWDLWhileStreaming = true }
            } else {
                awdlHelperError = String(localized: "The AWDL helper was installed, but didn't start responding. The log has the details.")
            }
            // Suppression was released before install; reconnect to whatever helper is now usable
            updateAwdlSuppression()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.waitForAwdlHelper(attempts: attempts - 1, enableAfterInstall: enableAfterInstall)
        }
    }

    // Checks AWDL helper health without opening a competing probe socket while suppression is active
    // (a slow kernel SIOCSIFFLAGS on awdl0 could otherwise delay a short probe and falsely restore AWDL).
    private func refreshAwdlHelperState() {
        guard !installingAwdlHelper else { return }
        if !AwdlHelperManager.isInstalledOnDisk {
            awdlHelperState = .missing
            updateAwdlSuppression()
            return
        }
        // .outdated counts as usable, as in updateAwdlSuppression()
        if awdlSuppressed && awdlHelperState != .missing {
            awdlClient.checkActiveConnection { [weak self] alive in
                guard let self else { return }
                if !alive {
                    self.awdlSuppressed = false
                    self.probeAwdlHelperStateOffMain()
                }
            }
            return
        }
        probeAwdlHelperStateOffMain()
    }

    private func probeAwdlHelperStateOffMain() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let state = AwdlHelperManager.state
            DispatchQueue.main.async {
                guard let self, !self.installingAwdlHelper else { return }
                self.awdlHelperState = state
                self.updateAwdlSuppression()
            }
        }
    }

    // An outdated helper (installed by an earlier release) speaks the same '1'/'0' socket protocol, so it keeps suppressing
    // AWDL until the user updates it from the menu bar panel's setup card or from Settings (both offer the update for
    // .outdated). installAwdlHelper() releases the old connection first, so this reconnects to the new daemon afterwards.
    // If its daemon is not running, setSuppressed reports false and awdlSuppressed stays false
    private func updateAwdlSuppression() {
        let want = !Snapshot.isActive && settings.pauseAWDLWhileStreaming && status == .streaming && awdlHelperState != .missing
        awdlClient.setSuppressed(want) { [weak self] active in
            self?.awdlSuppressed = active
        }
    }

    private func userFacingHelperError(_ raw: String) -> String {
        if raw.contains("signature") || raw.contains("code object") || raw.contains("subcomponent") {
            return String(localized: "The AWDL helper failed its signature check. The app may be damaged or modified — download Blue Bloom again from a trusted source.")
        }
        return userFacingError(raw)
    }

    // Map the raw English errors returned by AppleScript / shell to UI text (the raw error is already in the log)
    private func userFacingError(_ raw: String) -> String {
        if raw.contains("signature") || raw.contains("code object") || raw.contains("subcomponent") {
            return String(localized: "The audio device failed its signature check. The app may be damaged or modified — download Blue Bloom again from a trusted source.")
        }
        if raw.contains("-128") || raw.localizedCaseInsensitiveContains("cancel") {
            return String(localized: "The administrator password prompt was cancelled.")
        }
        return String(localized: "The operation couldn't be completed. The log has the details.")
    }

    private func waitForVirtualDevice(attempts: Int) {
        refreshSystemState()
        if virtualDeviceReady || attempts <= 0 {
            installingDriver = false
            // The install restarted coreaudiod, and with it went the watcher's listeners. It starts from "unused" and reports a
            // microphone in use again; a call that ended meanwhile must not keep the next one from being handed over
            keepDuringThisCall = false
            microphoneWatcher.restart()
            startController()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitForVirtualDevice(attempts: attempts - 1) }
    }

    func setLoginItem(_ enabled: Bool) {
        LoginItem.set(enabled)
        loginItemEnabled = LoginItem.enabled
    }

    func openLog() {
        NSWorkspace.shared.open(LogFile.url)
    }

    // MARK: Updates and GitHub Star

    var visibleUpdate: ReleaseInfo? {
        guard case .available(let release) = updateState else { return nil }
        return release.version == settings.skippedUpdateVersion ? nil : release
    }

    // Show a gentle one-time Star card after 3+ real listening sessions and 60+ minutes of streaming,
    // only when setup is healthy and no update banner is showing
    var shouldShowStarPrompt: Bool {
        guard !Snapshot.isActive,
              !settings.starPromptDismissed,
              visibleUpdate == nil,
              settings.enabled,
              driverState == .current,
              !bluetoothDenied,
              devices.bluetoothOn,
              isConnected
        else { return false }
        return settings.completedStreamingMinutes >= 60 && settings.streamingSessionsCount >= 3
    }

    func checkForUpdates(manual: Bool) {
        guard !Snapshot.isActive, updateState != .checking else { return }
        if !manual && !settings.checkForUpdatesAutomatically { return }
        let previous = updateState
        if manual { updateState = .checking }
        settings.lastUpdateCheck = Date().timeIntervalSince1970
        UpdateChecker.check(currentVersion: Self.appVersion, manual: manual) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success(let release):
                    if let release {
                        if manual { self.settings.skippedUpdateVersion = "" }
                        self.updateState = .available(release)
                        BBLogMessage("Update available: Blue Bloom \(release.version)")
                    } else {
                        self.updateState = manual ? .upToDate : .idle
                        if manual { BBLogMessage("Update check: Blue Bloom \(Self.appVersion) is up to date") }
                    }
                case .failure(let error):
                    self.updateState = manual ? .failed : previous
                    BBLogMessage("Update check failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func maybeAutoCheckForUpdates() {
        guard !Snapshot.isActive, settings.checkForUpdatesAutomatically else { return }
        if Date().timeIntervalSince1970 - settings.lastUpdateCheck >= UpdateChecker.autoCheckInterval {
            checkForUpdates(manual: false)
        }
    }

    func openUpdateDownload() {
        guard case .available(let release) = updateState else { return }
        NSWorkspace.shared.open(release.releaseURL)
    }

    func skipAvailableUpdate() {
        guard case .available(let release) = updateState else { return }
        settings.skippedUpdateVersion = release.version
    }

    func openGitHubToStar() {
        settings.starPromptDismissed = true
        NSWorkspace.shared.open(UpdateChecker.projectURL)
    }

    func dismissStarPrompt() {
        settings.starPromptDismissed = true
    }

    func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") { NSWorkspace.shared.open(url) }
    }

    func openBluetoothPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") { NSWorkspace.shared.open(url) }
    }

    func openSoundSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") { NSWorkspace.shared.open(url) }
    }

    // Before quitting, close the stream and hand back the headphones and sound output
    func prepareForQuit(_ done: @escaping () -> Void) {
        quitting = true
        microphoneWatcher.stop()
        abandonCallHandover(reason: "quitting")
        awdlClient.releaseSync()
        awdlSuppressed = false
        batteryPublisher.remove()
        // The `log stream` child would otherwise outlive the app (seen: one left running for hours after a quit)
        rateMonitor?.stop()
        // Pause before closing the stream, so the song stops where it was heard in the headphones
        pausePlayback {
            self.leave(.appQuitting) {
                // No RFCOMM channel left open on any headphones when the process goes
                HeadsetCommandSender.closeAllConnections {
                    MainActor.assumeIsolated {
                        self.restoreOutput(evenIfChosenByUser: true) {
                            // The driver withdraws the device at once (unless the command-line tool is running too)
                            VirtualDeviceKeepAlive.stop()
                            done()
                        }
                    }
                }
            }
        }
    }

    // UI state in snapshot mode
    // How commands went, for the marks on plugin rows and menu buttons
    func loadPreview(commandOutcomes: [String: [String: HeadsetCommandOutcome]], buttonOutcomes: [String: HeadsetCommandOutcome]) {
        self.commandOutcomes = commandOutcomes
        self.buttonOutcomes = buttonOutcomes
    }

    // Controls, failures of automatic commands and the log of the current headphones
    func loadPreview(controlStates: [String: HeadsetControlState], linkUp: Bool, healthEvents: [HeadsetHealthEvent] = [],
                     controlReadFailure: HeadsetControlError? = nil, log: [PluginLogEntry] = []) {
        self.controlStates = controlStates
        controlLinkUp = linkUp
        self.controlReadFailure = controlReadFailure
        self.healthEvents = healthEvents
        surfacedHealthKeys = Set(healthEvents.map(\.key))
        executionLog = Dictionary(grouping: log, by: \.address)
    }

    func loadPreview(status: LinkStatus, configuration: CodecConfiguration?, battery: Int, history: [Double], driver: DriverState,
                     fallback: (CodecID, CodecFallbackReason)? = nil, output: String = "Blue Bloom",
                     remoteControlBlocked: Bool = false, wifiOn24GHz: Bool = false, coexistence: Bool = false) {
        self.remoteControlBlocked = remoteControlBlocked
        self.wifiOn24GHz = wifiOn24GHz
        bleHIDCoexistence = coexistence
        coexistenceStutter = coexistence
        hidCensus = coexistence ? A2DPHIDCensus(bleMice: 1, bleKeyboards: 1, bleOther: 0, classicHID: 0) : A2DPHIDCensus()
        deviceRate = configuration?.sampleRate ?? 0
        deviceBitDepth = 32
        deviceFloat = true
        bluetoothReady = true
        self.status = status
        self.configuration = configuration
        sampleRate = configuration?.sampleRate ?? 0
        self.battery = battery
        bitrateHistory = history
        liveKbps = history.last ?? 0
        driverState = driver
        virtualDeviceReady = driver == .current
        blueBloomIsOutput = output == "Blue Bloom"
        outputName = output
        headsetDelay = status == .streaming ? 200 : 0
        fallbackCodec = fallback?.0
        fallbackReason = fallback?.1 ?? .none
        sourceRate = 96_000
        sourceBitDepth = 24
    }


    // MARK: Plugin controls, failures of automatic commands, log

    // The controller's channel and health monitor report here. The channel's own report handler (the health monitor's) stays:
    // this one is called after it
    private func attachControls(of controller: StreamController, address: String) {
        restoredControlKeys = []
        let channel = controller.controlChannel
        channel.stateHandler = { [weak self] key, state in
            MainActor.assumeIsolated { self?.controlStateChanged(key, state: state, address: address) }
        }
        channel.readFailureHandler = { [weak self] failure in
            MainActor.assumeIsolated {
                guard let self, address == self.settings.activeDevice else { return }
                self.controlReadFailure = failure
            }
        }
        let engineHandler = channel.reportHandler
        channel.reportHandler = { [weak self] command, report in
            engineHandler?(command, report)
            MainActor.assumeIsolated {
                self?.log(report, of: command, address: address, source: command.trigger == .button ? .control : .automatic(command.trigger),
                          duration: nil, date: Date())
            }
        }
        controller.healthMonitor.surfaceHandler = { [weak self] event in
            MainActor.assumeIsolated {
                self?.surfacedHealthKeys.insert(event.key)
                self?.refreshHealth()
            }
        }
        controller.healthMonitor.changeHandler = { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshHealth() }
        }
        controller.commandReportHandler = { [weak self] identifier, report in
            MainActor.assumeIsolated { self?.sessionCommandReported(identifier, report: report, address: address) }
        }
        restoreControlValues(on: channel, address: address)
        controlStates = channel.states
        controlReadFailure = channel.readFailure
        refreshHealth()
    }

    private func detachControls() {
        controlStates = [:]
        controlLinkUp = false
        controlReadFailure = nil
        healthEvents = []
        surfacedHealthKeys = []
        retryingHealthKeys = []
        runningActions = []
        actionResults.removeAll()
        requestedValues.removeAll()
        restoredControlKeys = []
    }

    private func refreshControlLink() {
        let up = activeController?.controlChannel.linkUp ?? false
        if up != controlLinkUp { controlLinkUp = up }
        if !up, controlReadFailure != nil { controlReadFailure = nil }
    }

    // Values kept from an earlier connection, for controls whose plugin says they outlive it: assumed, never confirmed
    private func restoreControlValues(on channel: HeadsetControlChannel, address: String) {
        let stored = devices.record(address).controlValues
        for control in channel.controls where control.hasState && !restoredControlKeys.contains(control.key) {
            restoredControlKeys.insert(control.key)
            guard Self.remembersValue(control), let value = stored[control.key] else { continue }
            channel.restoreValue(value.object, forControl: control.key)
        }
    }

    // remember: device (the headphones keep it) or onConnect: restore (Blue Bloom sends it again)
    static func remembersValue(_ control: HeadsetControl) -> Bool {
        control.remember == .device || control.onConnect == .restore
    }

    private func controlStateChanged(_ key: String, state: HeadsetControlState, address: String) {
        guard address == settings.activeDevice else { return }
        controlStates[key] = state
        refreshControlLink()
        guard let control = controller?.controlChannel.control(forKey: key), Self.remembersValue(control),
              state.known != .unknown, state.pending == .none, let value = state.value else { return }
        devices.setControlValue(StoredControlValue(value), key: key, for: address)
    }

    private func sessionCommandReported(_ identifier: String, report: HeadsetCommandReport, address: String) {
        guard let command = headsetCommands(for: address).first(where: { $0.identifier == identifier }) else { return }
        log(report, of: command, address: address, source: .automatic(command.trigger), duration: nil, date: Date())
    }

    private func log(_ report: HeadsetCommandReport, of command: HeadsetCommand, address: String, source: PluginLogEntry.Source,
                     duration: Double?, date: Date) {
        let entry = PluginLogEntry(date: date, address: address, command: command, source: source, duration: duration, report: report)
        var entries = executionLog[entry.address, default: []]
        entries.append(entry)
        if entries.count > Self.executionLogCapacity { entries.removeFirst(entries.count - Self.executionLogCapacity) }
        executionLog[entry.address] = entries
    }

    // Every pair of headphones together, oldest first
    var allLogEntries: [PluginLogEntry] {
        executionLog.values.flatMap { $0 }.sorted { $0.date < $1.date }
    }

    func logEntries(plugin: String) -> [PluginLogEntry] {
        allLogEntries.filter { $0.pluginIdentifier == plugin }
    }

    // MARK: Controls in the menu

    // The controls of the current headphones, in the order of the plugin list
    var activeControls: [HeadsetControl] {
        guard let address = settings.activeDevice else { return [] }
        return headsetControls(for: address)
    }

    func controlState(_ key: String) -> HeadsetControlState {
        controlStates[key] ?? HeadsetControlState.unknown()
    }

    // The controls can be used: the link to the headphones is up, through Blue Bloom's session or macOS's connection
    var controlsAvailable: Bool { controlLinkUp }

    func setControlValue(_ value: Any, for control: HeadsetControl) {
        requestedValues[control.key] = value
        if Snapshot.isActive {
            guard let normalized = control.normalizedValue(value) else { return }
            let known: HeadsetControlKnown = control.sync == .writeOnly ? .assumed : .confirmed
            controlStates[control.key] = HeadsetControlState.unknown()
                .withKnown(known, value: normalized, basis: known == .assumed ? .sentNoAck : .ack, at: 0)
            return
        }
        // Only the current headphones' controller: one still stopping for the headphones before must not get it
        guard let controller = activeController else { return }
        if !controller.controlChannel.setValue(value, forControl: control.key) {
            BBLogMessage("Headset control \(control.key): \(value) is not a value it takes")
        }
    }

    // Retry next to a failed control: the value last asked for again, or a read when there was none
    func retryControl(_ control: HeadsetControl) {
        clearControlError(control.key)
        if let value = requestedValues[control.key], control.write != nil {
            setControlValue(value, for: control)
        } else if control.canQuery, !Snapshot.isActive {
            activeController?.controlChannel.queryControl(control.key)
        }
    }

    func clearControlError(_ key: String) {
        if actionResults[key]?.outcome == .failed || actionResults[key]?.outcome == .notRun { actionResults[key] = nil }
        if Snapshot.isActive {
            if let state = controlStates[key], state.error != nil { controlStates[key] = state.withError(nil) }
            return
        }
        activeController?.controlChannel.clearError(forControl: key)
    }

    // The menu closed: the errors shown next to controls were seen
    func clearControlErrors() {
        for (key, state) in controlStates where state.error != nil { clearControlError(key) }
        for (key, result) in actionResults where result.outcome == .failed || result.outcome == .notRun { actionResults[key] = nil }
    }

    func retryControlReadFailure() {
        if Snapshot.isActive {
            controlReadFailure = nil
            return
        }
        activeController?.controlChannel.refreshAllQueryableControls()
    }

    func dismissControlReadFailure() {
        controlReadFailure = nil
        if Snapshot.isActive { return }
        activeController?.controlChannel.clearReadFailure()
    }

    func runAction(_ control: HeadsetControl) {
        let key = control.key
        guard !runningActions.contains(key) else { return }
        if Snapshot.isActive {
            actionResults[key] = ActionResult(outcome: .sent, failure: .none, date: Date())
            return
        }
        // Only the current headphones' controller (see setControlValue)
        guard let controller = activeController else {
            actionFinished(key, report: HeadsetCommandReport(outcome: .notRun, failure: .notConnected, detail: "no controller for these headphones",
                                                             sent: nil, reply: nil, attempts: 0))
            return
        }
        runningActions.insert(key)
        actionResults[key] = nil
        let started = controller.controlChannel.runAction(key) { [weak self, weak controller] report in
            MainActor.assumeIsolated {
                // The headphones before, stopping after a switch (their link lost: notRun), say nothing of the current ones
                guard let self, let controller, self.activeController === controller else { return }
                self.actionFinished(key, report: report)
            }
        }
        if !started {
            actionFinished(key, report: HeadsetCommandReport(outcome: .notRun, failure: .pluginInvalid, detail: "the control is not an action",
                                                             sent: nil, reply: nil, attempts: 0))
        }
    }

    private func actionFinished(_ key: String, report: HeadsetCommandReport) {
        runningActions.remove(key)
        let result = ActionResult(outcome: report.outcome, failure: report.failure, date: Date())
        actionResults[key] = result
        // A mark that it went (sent or confirmed) shows for a moment; a failure stays until it is seen
        guard report.outcome == .OK || report.outcome == .sent else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            MainActor.assumeIsolated {
                if self?.actionResults[key] == result { self?.actionResults[key] = nil }
            }
        }
    }

    // MARK: Failures of automatic commands

    private func refreshHealth() {
        guard let controller = activeController, let address = settings.activeDevice else {
            if !healthEvents.isEmpty { healthEvents = [] }
            return
        }
        healthEvents = controller.healthMonitor.events(forAddress: address)
        surfacedHealthKeys.formIntersection(healthEvents.map(\.key))
    }

    // Critical failures the monitor surfaced and the user has not dismissed: the banner in the menu and the dot on its icon
    var visibleHealthEvents: [HeadsetHealthEvent] {
        healthEvents.filter { $0.importance == .critical && !$0.dismissed && surfacedHealthKeys.contains($0.key) }
    }

    var hasCriticalAlert: Bool { !visibleHealthEvents.isEmpty }

    // Retry by hand: the command may run automatically again, and runs now; a success clears its event
    func retryHealthEvent(_ event: HeadsetHealthEvent) {
        guard !Snapshot.isActive else {
            healthEvents.removeAll { $0.key == event.key }
            return
        }
        guard let controller = activeController, let address = settings.activeDevice else { return }
        controller.healthMonitor.allowAgain(event.key)
        if let command = headsetCommands(for: address).first(where: { $0.identifier == event.target }) {
            let key = event.key
            retryingHealthKeys.insert(key)
            BBLogMessage("Retrying \(command.name) after its failure was shown")
            run([command], on: address, source: .retry) { [weak self] _ in self?.retryingHealthKeys.remove(key) }
        } else if let control = headsetControls(for: address).first(where: { $0.key == event.target }) {
            retryControl(control)
        } else {
            controller.healthMonitor.dismissEvent(event.key)
        }
    }

    func retryAllHealthEvents() {
        for event in visibleHealthEvents { retryHealthEvent(event) }
    }

    func dismissHealthEvent(_ event: HeadsetHealthEvent) {
        guard !Snapshot.isActive else {
            healthEvents.removeAll { $0.key == event.key }
            return
        }
        activeController?.healthMonitor.dismissEvent(event.key)
    }

    func dismissAllHealthEvents() {
        for event in visibleHealthEvents { dismissHealthEvent(event) }
    }

    // MARK: Plugins per pair of headphones

    func setPlugin(_ id: String, enabled: Bool, for address: String) {
        let record = devices.record(address)
        var ids = Set(record.plugins)
        if enabled { ids.insert(id) } else { ids.remove(id) }
        // In the order the plugins are listed, which is the order their commands run in
        let ordered = plugins.plugins.map(\.identifier).filter(ids.contains) + record.plugins.filter { ids.contains($0) && plugins.plugin($0) == nil }
        setHeadsetCommands(record.commands, reconnectAfterConnect: record.reconnectAfterConnect, plugins: ordered, for: address)
    }

    func isAutoCommandEnabled(_ identifier: String, for address: String) -> Bool {
        !devices.record(address).disabledCommands.contains(identifier)
    }

    // One automatic command of a plugin on or off for these headphones; takes effect at its next moment
    func setAutoCommand(_ identifier: String, enabled: Bool, for address: String) {
        let before = connectingCommands(for: address)
        devices.setCommand(identifier, enabled: enabled, for: address)
        BBLogMessage("Headset command \(identifier) \(enabled ? "on" : "off") for \(address)")
        if address == settings.activeDevice { refreshCommandPlan() }
        reconsiderIfConnectingChanged(before, for: address)
    }

    // Test Now in a plugin's details: the command runs once, whatever its moment, on headphones connected to this Mac
    func testCommand(_ command: HeadsetCommand, on address: String) {
        guard !testingCommands.contains(command.identifier), !Snapshot.isActive else { return }
        testingCommands.insert(command.identifier)
        BBLogMessage("Testing headset command \(command.name) on \(address)")
        run([command], on: address, source: .test, countsForHealth: false) { [weak self] _ in
            self?.testingCommands.remove(command.identifier)
        }
    }

    // Whether these headphones are connected to this Mac, through Blue Bloom or macOS (commands can reach them)
    func canReach(_ address: String) -> Bool {
        if address == settings.activeDevice, isConnected || status == .system { return true }
        return devices.device(address)?.isConnected == true
    }

    // The Plugins pane of Settings, from the menu
    func showPluginSettings() {
        settingsTab = .plugins
    }

    // MARK: Sample rate

    // When following the source but the streamed sample rate differs from the source: the stream rate and the reason (for the UI). The codec is chosen first, then the sample rate within the codec,
    // so they differ when the headphones' codec doesn't support the source rate (e.g. a 48 kHz-only codec) or "Maximum sample rate" caps it; nil when not following the source or when equal
    var resampleNote: (rate: Double, source: Double, reason: String)? {
        guard settings.sampleRateMode == .followSource, sourceRate > 0, isConnected, let configuration,
              configuration.sampleRate > 0, configuration.sampleRate != sourceRate else { return nil }
        let reason: String
        if settings.maxSampleRate > 0, sourceRate > settings.maxSampleRate {
            reason = String(localized: "Limited by Maximum sample rate; macOS resamples the source to this rate.")
        } else {
            let codec = Format.codecName(configuration.codec)
            let source = Format.kHz(sourceRate)
            reason = codecPrefersStreamRate
                ? String(localized: "\(codec) has its best quality at this rate; macOS resamples the source to it.")
                : String(localized: "\(codec) doesn't support \(source); macOS resamples the source to this rate.")
        }
        return (configuration.sampleRate, sourceRate, reason)
    }

    // The codec streams at this rate because its best mode is there (A2DPCodec preferredSampleRate), not because the headphones don't take the source's rate
    var codecPrefersStreamRate: Bool {
        guard let configuration, let codec = A2DPCodec.codec(id: configuration.codec),
              let remote = activeRecord?.codecs.first(where: { $0.codec == configuration.codec }) else { return false }
        let rates = remote.sampleRates.filter { settings.maxSampleRate <= 0 || $0.doubleValue <= settings.maxSampleRate }
        return codec.preferredSampleRate(among: rates, capability: remote.element) == configuration.sampleRate
    }

    // Follow source: the current Apple Music track's sample rate while it plays, otherwise 0; highest: the highest the codec supports; fixed: the user's choice.
    // 0 means unspecified, use the virtual device's current value (when a player that changes the output sample rate itself changes it, the engine reconfigures to follow)
    var desiredSampleRate: Double {
        switch settings.sampleRateMode {
        case .followSource: return sourceRate
        case .highest: return 192_000
        case .fixed44100: return 44_100
        case .fixed48000: return 48_000
        case .fixed88200: return 88_200
        case .fixed96000: return 96_000
        }
    }

    func applySampleRateMode() {
        if settings.sampleRateMode == .followSource {
            if rateMonitor == nil {
                let monitor = SourceRateMonitor()
                monitor.formatHandler = { [weak self] rate, bits in
                    MainActor.assumeIsolated { self?.musicFormatChanged(rate, bits: Int(bits)) }
                }
                monitor.decoderHandler = { [weak self] rate, bits, date in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.decoderFormats.append((date, rate, Int(bits)))
                        if self.decoderFormats.count > 40 { self.decoderFormats.removeFirst(self.decoderFormats.count - 40) }
                        self.updateSourceRate()
                    }
                }
                monitor.start()
                rateMonitor = monitor
            }
            if musicWatcher == nil {
                musicScript = MusicSampleRateReader()
                let watcher = MusicPlaybackWatcher()
                watcher.onChange = { [weak self] playing in
                    BBLogMessage(playing ? "Apple Music started playing" : "Apple Music stopped or quit: following the device's current sample rate")
                    self?.updateSourceRate()
                }
                watcher.onPlaying = { [weak self] in
                    self?.trackStartedAt = Date()
                    self?.readTrackSampleRate()
                }
                watcher.start()
                musicWatcher = watcher
                if watcher.isPlaying {
                    trackStartedAt = Date()
                    readTrackSampleRate()
                }
            }
        } else {
            rateMonitor?.stop()
            rateMonitor = nil
            musicWatcher?.stop()
            musicWatcher = nil
            musicScript = nil
        }
        updateSourceRate()
        controller?.desiredSampleRate = desiredSampleRate
        // Whether the rate is fixed is part of the codec options (a codec with a sample rate of its own follows a fixed one)
        if let address = settings.activeDevice { controller?.updateOptions(codecOptions(for: address)) }
    }

    private func musicFormatChanged(_ rate: Double, bits: Int) {
        guard rate != musicRate || bits != musicBitDepth else { return }
        musicRate = rate
        musicBitDepth = bits
        updateSourceRate()
    }

    // Ask the scripting interface once on track change or playback start; right after a track change it may not be readable yet, so retry after 1 s, up to 3 times
    private func readTrackSampleRate(attempt: Int = 0) {
        musicScript?.read { [weak self] rate in
            guard let self else { return }
            if let rate {
                if rate != self.scriptRate { BBLogMessage("Music scripting interface: current track \(rate / 1000) kHz") }
                self.scriptRate = rate
                self.updateSourceRate()
            } else if attempt < 2, !(self.musicScript?.denied ?? true) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.readTrackSampleRate(attempt: attempt + 1) }
            } else {
                self.updateSourceRate()
            }
        }
    }

    // Bit depth: the last lossless-decoder log entry with the same sample rate logged before this track started playing (the preloaded next track creates its decoder only after playback starts;
    // observed: playback started 04:20:58, the next track's 44.1k/16 decoder was created at 04:21:00.9); if none matches use what PlaybackEvents reports, failing that show no bit depth
    private func trackBitDepth(for rate: Double) -> Int {
        let cutoff = trackStartedAt.addingTimeInterval(1.5)
        if let entry = decoderFormats.last(where: { $0.rate == rate && $0.date <= cutoff }) { return entry.bits }
        return musicRate == rate ? musicBitDepth : 0
    }

    // Use Apple Music's track format only while it plays; 0 once it stops or quits, falling back to the device's current sample rate
    private func updateSourceRate() {
        let playing = musicWatcher?.isPlaying ?? false
        let useScript = scriptRate > 0 && !(musicScript?.denied ?? true)
        let rate = playing ? (useScript ? scriptRate : musicRate) : 0
        let bits = rate > 0 ? trackBitDepth(for: rate) : 0
        guard rate != sourceRate || bits != sourceBitDepth else { return }
        sourceRate = rate
        sourceBitDepth = bits
        if rate > 0 {
            BBLogMessage("Apple Music current track: \(rate / 1000) kHz\(bits > 0 ? "/\(bits)-bit" : "") (\(useScript ? "scripting interface" : "log"))")
        }
        if settings.sampleRateMode == .followSource { controller?.desiredSampleRate = rate }
    }
}

// A call handover in progress (AppModel, calls): what to put back afterwards
struct CallHandover {
    // Tells this handover from a later one with the same headphones, for what comes back asynchronously
    let id = UUID()
    let address: String
    // Default devices before the call (UIDs)
    let previousInputUID: String?
    let previousOutputUID: String?
    // The session was told to hand the headphones over and has not ended yet
    var sessionEnding = false
    // The default output Blue Bloom chose itself because macOS did not publish the headphones' one
    var fallbackOutputUID: String?
    // The player was paused for the call (by Blue Bloom, or by the headphones just before it): play again after it
    var resumeMusic = false
}
