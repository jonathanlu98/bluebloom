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
    // How the current (or last) session got the headphones' link, and the ACL priority warmup (BBExperiments inheritACLPriority)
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
        if Snapshot.isActive { return }
        LogFile.start()
        BBLogMessage("Blue Bloom \(Self.versionDescription) started on macOS \(Self.osVersion) (\(Self.osBuild)), \(Self.macModel)")
        MediaKeys.noteLaunch()
        microphoneWatcher.changeHandler = { [weak self] inUse in self?.microphoneChanged(inUse) }
        if settings.handOverForCalls { microphoneWatcher.start() }
        // The driver publishes the virtual device only while Blue Bloom runs (GitHub issue #3); it appears shortly after the first
        // beat, and refreshSystemState starts the controller then
        VirtualDeviceKeepAlive.start()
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

    // Codecs available on the current device (implemented here and supported by the headphones), in priority order
    var availableCodecs: [CodecID] {
        guard let record = activeRecord else { return [] }
        let supported = Set(record.codecs.compactMap(\.codec))
        return settings.codecPriority.filter(supported.contains)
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
            status = .system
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
        controller.desiredSampleRate = desiredSampleRate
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
    func stopController(then next: (() -> Void)? = nil) {
        guard let controller else {
            next?()
            return
        }
        BBLogMessage("Disabling")
        stopping = true
        resetCoexistenceStutter(blockStats: true)
        controller.stop { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.controller === controller {
                    self.controller = nil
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
            let supported = Set(codecs.filter { !$0.sampleRates.isEmpty }.compactMap(\.codec)).subtracting(settings.disabledCodecs)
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
        sampleRate = rate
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
    // the stream already sends short packets (SBC, or aptX, also capped at 363 B), or the short-packets experiment is off
    var shortPacketCodec: CodecID? {
        guard BBExperiments.shared.shortPackets else { return nil }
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
            return
        }
        // Pause before closing the stream, so the song stops where it was heard in the headphones
        pausePlayback { [weak self] in
            guard let self, !self.settings.enabled else { return }
            self.stopController { [weak self] in self?.restoreOutput(evenIfChosenByUser: true) }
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
            self.stopController {
                self.restoreOutput(evenIfChosenByUser: true) {
                    // The driver withdraws the device at once (unless the command-line tool is running too)
                    VirtualDeviceKeepAlive.stop()
                    done()
                }
            }
        }
    }

    // UI state in snapshot mode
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
            reason = String(localized: "\(codec) doesn't support \(source); macOS resamples the source to this rate.")
        }
        return (configuration.sampleRate, sourceRate, reason)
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
