// Calls: whether any other program records from a microphone, for handing the headphones to macOS during a call.
// A call app (WhatsApp, FaceTime, Teams…) runs input for as long as the call lasts; while Blue Bloom holds the headphones'
// hands-free channel that is the Mac's own microphone, and once macOS has the headphones it is theirs.
// Decided per process, not per device (review of PR #17, 2026-12-14): kAudioDevicePropertyDeviceIsRunningSomewhere is true for
// output too, so a duplex device (BlackHole, Loopback, a USB interface or headset) that only plays sound looked like a call.
// Core Audio's process objects (macOS 14.2+) say per program whether it runs input (kAudioProcessPropertyIsRunningInput);
// Blue Bloom's own process is left out. Runs only while the "Use the headphones for calls" setting is on: no listeners and no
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
    private var processListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var listListener: AudioObjectPropertyListenerBlock?
    private static let ownPID = ProcessInfo.processInfo.processIdentifier
    private static var listAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                                mScope: kAudioObjectPropertyScopeGlobal,
                                                                mElement: kAudioObjectPropertyElementMain)
    private static var inputAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                                 mElement: kAudioObjectPropertyElementMain)

    func start() {
        guard !running else { return }
        running = true
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.listAddress, DispatchQueue.main, block) == noErr {
            listListener = block
        }
        refresh()
    }

    // Removes every listener; inUse goes back to false without calling changeHandler (the caller ends what it started)
    func stop() {
        guard running else { return }
        running = false
        if let listListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &Self.listAddress, DispatchQueue.main, listListener)
        }
        listListener = nil
        for (process, block) in processListeners {
            AudioObjectRemovePropertyListenerBlock(process, &Self.inputAddress, DispatchQueue.main, block)
        }
        processListeners = [:]
        inUse = false
    }

    // The programs running input now, for the log: which one made it a call
    var inputApps: [String] {
        Self.processObjects().filter(Self.runsInput).map { process in
            let pid = AudioOutput.property(process, kAudioProcessPropertyPID, pid_t(0)) ?? 0
            return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        }.sorted()
    }

    // Listen to every other program's input state; programs that went away are dropped with their listeners
    private func refresh() {
        guard running else { return }
        let current = Set(Self.processObjects())
        for (process, block) in processListeners where !current.contains(process) {
            AudioObjectRemovePropertyListenerBlock(process, &Self.inputAddress, DispatchQueue.main, block)
            processListeners[process] = nil
        }
        for process in current where processListeners[process] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.evaluate() }
            }
            if AudioObjectAddPropertyListenerBlock(process, &Self.inputAddress, DispatchQueue.main, block) == noErr {
                processListeners[process] = block
            }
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
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &listAddress, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &listAddress, 0, nil, &size, &list) == noErr else { return [] }
        return list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).filter {
            AudioOutput.property($0, kAudioProcessPropertyPID, pid_t(0)).map { $0 != ownPID } ?? false
        }
    }
}
