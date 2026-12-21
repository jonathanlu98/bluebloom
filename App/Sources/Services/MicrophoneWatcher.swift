// Calls: whether any other program records from a microphone, for handing the headphones to macOS during a call.
// A call app (WhatsApp, FaceTime, Teams…) runs input for as long as the call lasts; while Blue Bloom holds the headphones'
// hands-free channel that is the Mac's own microphone, and once macOS has the headphones it is theirs.
// The answer is decided per process (review of PR #17, 2026-12-14): Core Audio's process objects (macOS 14.2+) say per program
// whether it runs input (kAudioProcessPropertyIsRunningInput), Blue Bloom's own process left out. The device-level
// kAudioDevicePropertyDeviceIsRunningSomewhere is true for output too, so a duplex device (BlackHole, Loopback, a USB interface
// or headset) that only plays sound must not count.
// Core Audio does not notify changes of a process's input state (tested 2026-12-21, macOS 27.2.1: a WhatsApp call showed
// IsRunningInput 1 for 22 s and no listener on it fired), so the device level is only the trigger: every device with input
// streams is listened to, and while any of them runs somewhere the process states are read once a second (nothing is polled
// while no input-capable device runs). Runs only while the "Use the headphones for calls" setting is on: no listeners and no
// log of which programs use a microphone otherwise
import AppKit
import BlueBloomEngine
import CoreAudio
import Foundation

@MainActor
final class MicrophoneWatcher {
    // Called on the main thread when the answer changes
    var changeHandler: ((Bool) -> Void)?
    private(set) var inUse = false
    private(set) var running = false
    // Each listener block is kept with the object it listens on, so stop() can remove exactly that block
    private var deviceListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var listListener: AudioObjectPropertyListenerBlock?
    private var poll: Timer?
    private static let ownPID = ProcessInfo.processInfo.processIdentifier
    private static var devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                                                   mScope: kAudioObjectPropertyScopeGlobal,
                                                                   mElement: kAudioObjectPropertyElementMain)
    private static var runningAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                                   mScope: kAudioObjectPropertyScopeGlobal,
                                                                   mElement: kAudioObjectPropertyElementMain)
    private static var processesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                                     mElement: kAudioObjectPropertyElementMain)

    func start() {
        guard !running else { return }
        running = true
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refreshDevices() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.devicesAddress, DispatchQueue.main, block) == noErr {
            listListener = block
        }
        refreshDevices()
    }

    // Removes every listener and stops polling; inUse goes back to false without calling changeHandler (the caller ends what
    // it started)
    func stop() {
        guard running else { return }
        running = false
        if let listListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.devicesAddress, DispatchQueue.main, listListener)
        }
        listListener = nil
        for (device, block) in deviceListeners {
            AudioObjectRemovePropertyListenerBlock(device, &Self.runningAddress, DispatchQueue.main, block)
        }
        deviceListeners = [:]
        poll?.invalidate()
        poll = nil
        inUse = false
    }

    // The programs running input now, for the log: which one made it a call
    var inputApps: [String] {
        Self.processObjects().filter(Self.runsInput).map { process in
            let pid = AudioOutput.property(process, kAudioProcessPropertyPID, pid_t(0)) ?? 0
            return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        }.sorted()
    }

    // Listen to every device with input streams (Blue Bloom's own virtual device aside); devices that went away (the
    // headphones' call device when macOS lets go of HFP) are dropped with their listeners
    private func refreshDevices() {
        guard running else { return }
        let current = Set(Self.objects(AudioObjectID(kAudioObjectSystemObject), &Self.devicesAddress).filter { device in
            Self.inputStreamCount(device) > 0 && AudioOutput.uid(of: device) != VirtualDeviceUID
        })
        for (device, block) in deviceListeners where !current.contains(device) {
            AudioObjectRemovePropertyListenerBlock(device, &Self.runningAddress, DispatchQueue.main, block)
            deviceListeners[device] = nil
        }
        for device in current where deviceListeners[device] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.devicesChanged() }
            }
            if AudioObjectAddPropertyListenerBlock(device, &Self.runningAddress, DispatchQueue.main, block) == noErr {
                deviceListeners[device] = block
            }
        }
        devicesChanged()
    }

    // An input-capable device started or stopped running: read the process states once a second while any of them runs
    private func devicesChanged() {
        guard running else { return }
        let active = deviceListeners.keys.contains { (AudioOutput.property($0, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) ?? 0) != 0 }
        if active, poll == nil {
            poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.evaluate() }
            }
        } else if !active {
            poll?.invalidate()
            poll = nil
        }
        evaluate()
    }

    private func evaluate() {
        guard running else { return }
        let now = Self.processObjects().contains(where: Self.runsInput)
        guard now != inUse else { return }
        inUse = now
        changeHandler?(now)
    }

    // A failed read (the process just went away) counts as no input, so a stale object never keeps a call going
    private static func runsInput(_ process: AudioObjectID) -> Bool {
        (AudioOutput.property(process, kAudioProcessPropertyIsRunningInput, UInt32(0)) ?? 0) != 0
    }

    // Core Audio's process objects, without Blue Bloom's own
    private static func processObjects() -> [AudioObjectID] {
        objects(AudioObjectID(kAudioObjectSystemObject), &processesAddress).filter {
            AudioOutput.property($0, kAudioProcessPropertyPID, pid_t(0)).map { $0 != ownPID } ?? false
        }
    }

    private static func objects(_ object: AudioObjectID, _ address: inout AudioObjectPropertyAddress) -> [AudioObjectID] {
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &list) == noErr else { return [] }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    private static func inputStreamCount(_ device: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioObjectID>.size
    }
}
