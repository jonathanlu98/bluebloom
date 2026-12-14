// Calls (2026-12-10): whether any program uses a microphone, for handing the headphones to macOS during a call.
// A call app (WhatsApp, FaceTime, Teams…) runs an input device for as long as the call lasts; while Blue Bloom holds the
// headphones' hands-free channel that is the Mac's own microphone, and once macOS has the headphones it is theirs.
// kAudioDevicePropertyDeviceIsRunningSomewhere says whether any process runs IO on a device; every device with input
// streams is watched, except Blue Bloom's own virtual device
import AppKit
import BlueBloomEngine
import CoreAudio
import Foundation

@MainActor
final class MicrophoneWatcher {
    // Called on the main thread when the answer changes
    var changeHandler: ((Bool) -> Void)?
    private(set) var inUse = false
    private var watched: Set<AudioObjectID> = []
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    // Names of the input devices running now, for the log
    var runningInputs: [String] {
        watched.filter(Self.isRunning).map { AudioOutput.name(of: $0) ?? "device \($0)" }.sorted()
    }

    // The apps running input now (Core Audio process objects, macOS 14+), for the log: which program made it a call
    var inputApps: [String] {
        Self.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).compactMap { process in
            guard AudioOutput.property(process, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1,
                  let pid = AudioOutput.property(process, kAudioProcessPropertyPID, pid_t(0)) else { return nil }
            return NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        }.sorted()
    }

    private static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &list) == noErr else { return [] }
        return list
    }

    private func refresh() {
        for device in Self.allDevices() where !watched.contains(device) && Self.inputStreamCount(device) > 0 {
            if AudioOutput.uid(of: device) == VirtualDeviceUID { continue }
            watched.insert(device)
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                                     mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(device, &address, DispatchQueue.main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.evaluate() }
            }
        }
        // Devices that went away (the headphones' call device when macOS lets go of HFP) stop counting
        let present = Set(Self.allDevices())
        watched = watched.filter(present.contains)
        evaluate()
    }

    private func evaluate() {
        let now = watched.contains(where: Self.isRunning)
        guard now != inUse else { return }
        inUse = now
        changeHandler?(now)
    }

    private static func isRunning(_ device: AudioObjectID) -> Bool {
        AudioOutput.property(device, kAudioDevicePropertyDeviceIsRunningSomewhere, UInt32(0)) != 0
    }

    private static func inputStreamCount(_ device: AudioObjectID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr else { return 0 }
        return Int(size) / MemoryLayout<AudioObjectID>.size
    }

    private static func allDevices() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }
        return devices
    }
}
