// Calls: whether any other program records from a microphone, for handing the headphones to macOS during a call.
// A call app (WhatsApp, FaceTime, Teams…) runs input for as long as the call lasts; while Blue Bloom holds the headphones'
// hands-free channel that is the Mac's own microphone, and once macOS has the headphones it is theirs.
// The answer is decided per process (review of PR #17, 2026-12-14): Core Audio's process objects (macOS 14.2+) say per program
// whether it runs input (kAudioProcessPropertyIsRunningInput), Blue Bloom's own process left out. The device-level
// kAudioDevicePropertyDeviceIsRunningSomewhere is true for output too, so a duplex device (BlackHole, Loopback, a USB interface
// or headset) that only plays sound must not count. Nor does a program whose input is only virtual devices (OBS or a DAW
// reading BlackHole): it records what the Mac plays, not a microphone.
// Core Audio does not notify changes of a process's input state (tested 2026-12-21, macOS 27.2.1: a WhatsApp call showed
// IsRunningInput 1 for 22 s and no listener on it fired), so the device level is only the trigger: every device with input
// streams is listened to, and while any of them runs somewhere, or a microphone still counts as in use, the process states are
// read once a second (nothing is polled otherwise). Runs only while the "Use the headphones for calls" setting is on: no
// listeners and no log of which programs use a microphone otherwise.
// Reading the process states asks coreaudiod several times per program, so all of it happens on a serial queue in the
// background (MicrophoneScanner); the main thread only gets the answer when it changes
import AppKit
import BlueBloomEngine
import CoreAudio
import Foundation

@MainActor
final class MicrophoneWatcher {
    // Called on the main thread when the answer changes
    var changeHandler: ((Bool) -> Void)?
    private(set) var inUse = false
    // The programs that were running input when it became in use, for the log: which one made it a call
    private(set) var inputApps: [String] = []
    private(set) var running = false
    private let scanner: MicrophoneScanner
    // One number per start and stop: an answer from before is still on its way to the main thread when stop() returns
    private var epoch = 0

    init(hal: MicrophoneHAL = .live, pollInterval: TimeInterval = 1) {
        scanner = MicrophoneScanner(hal: hal, pollInterval: pollInterval)
    }

    deinit {
        let scanner = scanner
        scanner.queue.async { scanner.stop() }
    }

    func start() {
        guard !running else { return }
        running = true
        epoch += 1
        let scanner = scanner, epoch = epoch
        let report: MicrophoneScanner.Report = { [weak self] inUse, apps in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.changed(inUse, apps: apps, epoch: epoch) }
            }
        }
        scanner.queue.async { scanner.start(report: report) }
    }

    // Removes every listener and stops polling; inUse goes back to false without calling changeHandler (the caller ends what
    // it started), and nothing is reported anymore
    func stop() {
        guard running else { return }
        running = false
        epoch += 1
        inUse = false
        inputApps = []
        let scanner = scanner
        scanner.queue.async { scanner.stop() }
    }

    // Listens again from scratch, after coreaudiod was restarted: its devices are new objects then. A microphone in use is
    // reported again
    func restart() {
        guard running else { return }
        stop()
        start()
    }

    private func changed(_ inUse: Bool, apps: [String], epoch: Int) {
        guard epoch == self.epoch, inUse != self.inUse else { return }
        self.inUse = inUse
        inputApps = apps
        changeHandler?(inUse)
    }
}

// What the scanner asks Core Audio, always on its queue; the tests put a fake here
struct MicrophoneHAL {
    // Devices with input streams, Blue Bloom's own virtual device aside
    var inputDevices: () -> Set<AudioObjectID>
    // Whether any program runs the device, input or output
    var isRunning: (AudioObjectID) -> Bool
    // The other programs that record from a microphone now
    var microphoneUsers: () -> [pid_t]
    var name: (pid_t) -> String
    // Calls the handler on the queue when the property changes, until the returned closure is called; nil when it cannot
    var listen: (AudioObjectID, AudioObjectPropertySelector, DispatchQueue, @escaping () -> Void) -> (() -> Void)?
}

// Everything here runs on queue, which is what makes it safe to hand to other threads
final class MicrophoneScanner: @unchecked Sendable {
    typealias Report = (_ inUse: Bool, _ apps: [String]) -> Void

    let queue = DispatchQueue(label: "com.bluebloom.microphone-watcher", qos: .utility)
    private let hal: MicrophoneHAL
    private let pollInterval: TimeInterval
    private var report: Report?
    // Closures that remove the listeners
    private var systemListeners: [() -> Void] = []
    private var deviceListeners: [AudioObjectID: () -> Void] = [:]
    private var poll: DispatchSourceTimer?
    private var inUse = false

    init(hal: MicrophoneHAL, pollInterval: TimeInterval) {
        self.hal = hal
        self.pollInterval = pollInterval
    }

    func start(report: @escaping Report) {
        guard self.report == nil else { return }
        self.report = report
        listen()
    }

    func stop() {
        report = nil
        removeListeners()
        stopPolling()
        inUse = false
    }

    private func listen() {
        guard report != nil else { return }
        let system = AudioObjectID(kAudioObjectSystemObject)
        systemListeners = [
            hal.listen(system, kAudioHardwarePropertyDevices, queue) { [weak self] in self?.refreshDevices() },
            // coreaudiod was restarted (the driver installed or removed, or it crashed): every listener has to be added again
            hal.listen(system, kAudioHardwarePropertyServiceRestarted, queue) { [weak self] in
                self?.removeListeners()
                self?.listen()
            },
        ].compactMap { $0 }
        refreshDevices()
    }

    private func removeListeners() {
        systemListeners.forEach { $0() }
        systemListeners = []
        deviceListeners.values.forEach { $0() }
        deviceListeners = [:]
    }

    // Listen to every device with input streams; devices that went away (the headphones' call device when macOS lets go of
    // HFP) are dropped with their listeners
    private func refreshDevices() {
        guard report != nil else { return }
        let current = hal.inputDevices()
        for (device, remove) in deviceListeners where !current.contains(device) {
            remove()
            deviceListeners[device] = nil
        }
        for device in current where deviceListeners[device] == nil {
            deviceListeners[device] = hal.listen(device, kAudioDevicePropertyDeviceIsRunningSomewhere, queue) { [weak self] in self?.update() }
        }
        update()
    }

    // An input-capable device started or stopped running, or the next poll. Polling goes on while a device runs, and also
    // until nobody uses a microphone anymore: coreaudiod can say the device stopped a few milliseconds before it clears the
    // program's input state, and nothing would notify the latter
    private func update() {
        guard let report else { return }
        let active = deviceListeners.keys.contains(where: hal.isRunning)
        let users = hal.microphoneUsers()
        let changed = users.isEmpty == inUse
        inUse = !users.isEmpty
        if active || inUse { startPolling() } else { stopPolling() }
        if changed { report(inUse, users.map(hal.name).sorted()) }
    }

    private func startPolling() {
        guard poll == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + pollInterval, repeating: pollInterval, leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in self?.update() }
        timer.resume()
        poll = timer
    }

    private func stopPolling() {
        poll?.cancel()
        poll = nil
    }
}

extension MicrophoneHAL {
    static let live = MicrophoneHAL(
        inputDevices: {
            Set(objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).filter { device in
                !objects(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty
                    && AudioOutput.uid(of: device) != VirtualDeviceUID
            })
        },
        isRunning: { (AudioOutput.property($0, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) ?? 0) != 0 },
        // A failed read (the process just went away) counts as no input, so a stale object never keeps a call going
        microphoneUsers: {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            // Only asked for a program that reports no input device
            lazy var microphoneRunning = objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).contains { device in
                !objects(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).isEmpty
                    && AudioOutput.property(device, kAudioDevicePropertyTransportType, UInt32(0)) != kAudioDeviceTransportTypeVirtual
                    && (AudioOutput.property(device, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) ?? 0) != 0
            }
            return objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).compactMap { process in
                guard let pid = AudioOutput.property(process, kAudioProcessPropertyPID, pid_t(0)), pid != ownPID,
                      (AudioOutput.property(process, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0 else { return nil }
                let transports = objects(process, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput).map {
                    AudioOutput.property($0, kAudioDevicePropertyTransportType, UInt32(0))
                }
                return isMicrophone(inputTransports: transports, microphoneRunning: microphoneRunning) ? pid : nil
            }
        },
        name: { NSRunningApplication(processIdentifier: $0)?.localizedName ?? "pid \($0)" },
        listen: { object, selector, queue, handler in
            AudioPropertyListener(object: object, selector: selector, queue: queue, handler: handler).map { listener in { listener.invalidate() } }
        }
    )

    // The transport types of the devices a program runs input on (nil: could not be read): a microphone unless all of them are
    // virtual. Without any reported it counts too, rather than missing a call, but only while some microphone runs: a program
    // can keep its input state with no device at all (seen 2026-12-22, macOS 27.3: MediaRemoteUIService), and that would be a
    // call that never ends
    static func isMicrophone(inputTransports: [UInt32?], microphoneRunning: @autoclosure () -> Bool) -> Bool {
        inputTransports.isEmpty ? microphoneRunning() : inputTransports.contains { $0 != kAudioDeviceTransportTypeVirtual }
    }

    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &list) == noErr else { return [] }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
}
