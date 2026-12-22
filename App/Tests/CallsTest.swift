// Tests of the call handover pieces that need no headphones (reviews of PR #17): the microphone watcher, and the default devices
// during and after a call.
// On the real Core Audio: after four times start and stop no listener of the watcher is left, and started again it gets each
// change of the device list once, not five times. The changes are made with a private aggregate device without any sub-device,
// which only this process sees and which plays nothing; no default device is touched and no microphone is opened.
// On a fake Core Audio (MicrophoneHAL): every question is asked off the main thread, the answer arrives on it; polling goes on
// until the microphone is unused, even if the device stopped before, and only then ends; nothing is reported after stop();
// listeners follow the devices, a coreaudiod restart, restart() and the watcher's release.
// bazel test //App:calls_test; exit code is 0 when everything passes.
import BlueBloomEngine
import CoreAudio
import Foundation

// MARK: - Helpers

@MainActor var failures = 0

@MainActor func expect(_ condition: Bool, _ message: String) {
    if !condition { failures += 1 }
    print("  [\(condition ? "PASS" : "FAIL")] \(message)")
}

// Runs the main run loop (the watcher reports on the main queue) until the condition holds or the seconds pass
@MainActor @discardableResult func spin(_ seconds: Double, until condition: () -> Bool = { false }) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() >= end { return false }
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
    return true
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func add() { lock.withLock { count += 1 } }
}

// Core Audio as the scanner sees it, set by the test
final class FakeHAL: @unchecked Sendable {
    struct Listener {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let queue: DispatchQueue
        let handler: () -> Void
    }

    private let lock = NSLock()
    private var _devices: Set<AudioObjectID> = [10]
    private var _running: Set<AudioObjectID> = []
    private var _users: [pid_t] = []
    private var listeners: [Int: Listener] = [:]
    private var nextID = 0
    let scans = Counter()
    let mainThreadCalls = Counter()

    var devices: Set<AudioObjectID> { get { lock.withLock { _devices } } set { lock.withLock { _devices = newValue } } }
    var running: Set<AudioObjectID> { get { lock.withLock { _running } } set { lock.withLock { _running = newValue } } }
    var users: [pid_t] { get { lock.withLock { _users } } set { lock.withLock { _users = newValue } } }
    var listenerCount: Int { lock.withLock { listeners.count } }
    func listens(to object: AudioObjectID) -> Bool { lock.withLock { listeners.values.contains { $0.object == object } } }

    func notify(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        let matching = lock.withLock { listeners.values.filter { $0.object == object && $0.selector == selector } }
        for listener in matching { listener.queue.async(execute: listener.handler) }
    }

    private func noteThread() { if Thread.isMainThread { mainThreadCalls.add() } }

    var hal: MicrophoneHAL {
        MicrophoneHAL(
            inputDevices: { self.noteThread(); return self.devices },
            isRunning: { self.noteThread(); return self.running.contains($0) },
            microphoneUsers: { self.noteThread(); self.scans.add(); return self.users },
            name: { self.noteThread(); return "app \($0)" },
            listen: { object, selector, queue, handler in
                self.noteThread()
                let id = self.lock.withLock { () -> Int in
                    self.nextID += 1
                    self.listeners[self.nextID] = Listener(object: object, selector: selector, queue: queue, handler: handler)
                    return self.nextID
                }
                return { self.lock.withLock { self.listeners[id] = nil } }
            }
        )
    }
}

let system = AudioObjectID(kAudioObjectSystemObject)
let runningSomewhere = kAudioDevicePropertyDeviceIsRunningSomewhere
let poll = 0.05

// MARK: - Microphone watcher on the real Core Audio

// Adds a private aggregate device and removes it again: two changes of the device list
@MainActor func changeDeviceList() -> Bool {
    let description: [String: Any] = [
        kAudioAggregateDeviceUIDKey: "bluebloom-calls-test-\(UUID().uuidString)",
        kAudioAggregateDeviceNameKey: "Blue Bloom calls test",
        kAudioAggregateDeviceIsPrivateKey: 1,
    ]
    var device = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr else { return false }
    spin(0.3)
    return AudioHardwareDestroyAggregateDevice(device) == noErr
}

@MainActor func testRealListeners() {
    print("real-listeners")
    // Counts the changes themselves, with a plain C function
    let changes = Counter()
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    let count: AudioObjectPropertyListenerProc = { _, _, _, context in
        if let context { Unmanaged<Counter>.fromOpaque(context).takeUnretainedValue().add() }
        return noErr
    }
    let context = Unmanaged.passUnretained(changes).toOpaque()
    expect(AudioObjectAddPropertyListener(system, &address, count, context) == noErr, "control listener added")

    // Asked for the devices once at start and once per notification it gets
    let refreshes = Counter(), scans = Counter(), mainThreadCalls = Counter()
    var hal = MicrophoneHAL.live
    let live = hal
    hal.inputDevices = { if Thread.isMainThread { mainThreadCalls.add() }; refreshes.add(); return live.inputDevices() }
    hal.microphoneUsers = { if Thread.isMainThread { mainThreadCalls.add() }; scans.add(); return live.microphoneUsers() }
    let watcher = MicrophoneWatcher(hal: hal)
    for round in 1...4 {
        watcher.start()
        spin(2) { refreshes.value >= round && scans.value >= round }
        watcher.stop()
    }
    spin(0.3)
    let started = refreshes.value, before = changes.value
    expect(started == 4, "one look at the devices per start (\(started) for 4)")
    expect(changeDeviceList(), "device list changed")
    spin(2) { changes.value >= before + 2 }
    spin(0.3)
    expect(changes.value >= before + 2, "Core Audio notified the control listener (\(changes.value - before))")
    expect(refreshes.value == started, "after 4 starts and stops the watcher gets nothing (\(refreshes.value - started))")

    watcher.start()
    spin(2) { refreshes.value == started + 1 }
    spin(0.2)
    let running = refreshes.value, beforeRunning = changes.value
    expect(changeDeviceList(), "device list changed")
    spin(2) { changes.value >= beforeRunning + 2 }
    spin(0.3)
    let notified = changes.value - beforeRunning
    expect(notified >= 2 && refreshes.value - running == notified,
           "started again it gets each change once (\(refreshes.value - running) for \(notified))")
    expect(scans.value > 0 && mainThreadCalls.value == 0, "devices and processes are read off the main thread (\(scans.value) scans)")
    watcher.stop()
    AudioObjectRemovePropertyListener(system, &address, count, context)
    // A notification already on its way still has the counter
    spin(0.2)
    withExtendedLifetime(changes) {}
}

// MARK: - Microphone watcher on a fake Core Audio

@MainActor final class Changes {
    var list: [Bool] = []
    var offMain = 0
    func record(_ watcher: MicrophoneWatcher) {
        watcher.changeHandler = { [weak self] inUse in
            self?.list.append(inUse)
            if !Thread.isMainThread { self?.offMain += 1 }
        }
    }
}

@MainActor func testPolling() {
    print("polling")
    let fake = FakeHAL(), changes = Changes()
    let watcher = MicrophoneWatcher(hal: fake.hal, pollInterval: poll)
    changes.record(watcher)
    watcher.start()
    spin(1) { fake.scans.value == 1 }
    spin(0.5)
    expect(fake.scans.value == 1 && changes.list.isEmpty, "nothing is polled while no input device runs (\(fake.scans.value) scan)")

    // The device starts first, the program's input state follows without any notification
    fake.running = [10]
    fake.notify(10, runningSomewhere)
    spin(0.3)
    fake.users = [42, 7]
    expect(spin(2) { watcher.inUse }, "in use as soon as a poll finds a program recording")
    expect(changes.list == [true] && watcher.inputApps == ["app 42", "app 7"], "reported once, with the programs (\(watcher.inputApps))")

    // The device stops first: the program still counts as recording for a moment
    fake.running = []
    fake.notify(10, runningSomewhere)
    spin(0.1)
    let stopped = fake.scans.value
    spin(0.6)
    expect(watcher.inUse && fake.scans.value >= stopped + 2, "device stopped, microphone still in use: polling goes on (\(fake.scans.value - stopped) scans)")
    fake.users = []
    expect(spin(2) { !watcher.inUse }, "unused is noticed without any notification")
    expect(changes.list == [true, false], "and reported once")
    spin(0.3)
    let ended = fake.scans.value
    spin(0.6)
    expect(fake.scans.value == ended, "then polling stops (\(fake.scans.value - ended) scans)")
    expect(fake.mainThreadCalls.value == 0 && changes.offMain == 0, "Core Audio is asked off the main thread, the answer comes on it")
}

@MainActor func testNothingAfterStop() {
    print("nothing-after-stop")
    let fake = FakeHAL(), changes = Changes()
    fake.running = [10]
    fake.users = [42]
    let watcher = MicrophoneWatcher(hal: fake.hal, pollInterval: poll)
    changes.record(watcher)
    watcher.start()
    // Without running the main run loop: the answer waits on the main queue while stop() is called
    let deadline = Date().addingTimeInterval(2)
    while fake.scans.value < 2, Date() < deadline { usleep(5000) }
    watcher.stop()
    spin(0.5)
    expect(fake.scans.value >= 2 && changes.list.isEmpty && !watcher.inUse, "an answer from before stop() is dropped (\(changes.list))")
    expect(fake.listenerCount == 0, "no listener left (\(fake.listenerCount))")
    let scans = fake.scans.value
    spin(0.4)
    expect(fake.scans.value == scans, "nothing polled anymore")
}

@MainActor func testListeners() {
    print("listeners")
    let fake = FakeHAL(), changes = Changes()
    var watcher: MicrophoneWatcher? = MicrophoneWatcher(hal: fake.hal, pollInterval: poll)
    changes.record(watcher!)
    watcher?.start()
    // The device list, the service restart, one device
    expect(spin(1) { fake.listenerCount == 3 }, "listens to the system and the device (\(fake.listenerCount))")
    fake.devices = [11, 12]
    fake.notify(system, kAudioHardwarePropertyDevices)
    expect(spin(1) { fake.listenerCount == 4 } && !fake.listens(to: 10) && fake.listens(to: 11) && fake.listens(to: 12),
           "follows the devices that come and go (\(fake.listenerCount))")

    fake.running = [11]
    fake.users = [42]
    fake.notify(11, runningSomewhere)
    spin(1) { watcher?.inUse == true }
    // coreaudiod restarted: other devices, the microphone unused
    fake.devices = [21]
    fake.running = []
    fake.users = []
    fake.notify(system, kAudioHardwarePropertyServiceRestarted)
    expect(spin(1) { fake.listenerCount == 3 && fake.listens(to: 21) }, "a coreaudiod restart adds every listener again, once (\(fake.listenerCount))")
    expect(spin(1) { changes.list == [true, false] }, "and the answer is read again (\(changes.list))")

    fake.users = [42]
    watcher?.restart()
    expect(spin(1) { changes.list == [true, false, true] } && watcher?.inUse == true, "restart() reports a microphone in use again")
    expect(fake.listenerCount == 3, "restart() leaves no listener behind (\(fake.listenerCount))")
    watcher = nil
    expect(spin(1) { fake.listenerCount == 0 }, "released, it removes its listeners (\(fake.listenerCount))")
}

@MainActor func testVirtualInputs() {
    print("virtual-inputs")
    let virtual: UInt32? = kAudioDeviceTransportTypeVirtual, usb: UInt32? = kAudioDeviceTransportTypeUSB
    expect(!MicrophoneHAL.isMicrophone(inputTransports: [virtual, virtual], microphoneRunning: true), "only virtual inputs (BlackHole, Loopback) are no microphone")
    expect(MicrophoneHAL.isMicrophone(inputTransports: [virtual, usb], microphoneRunning: false), "a real one among them is")
    expect(MicrophoneHAL.isMicrophone(inputTransports: [virtual, nil], microphoneRunning: false), "one that cannot be read counts as a microphone")
    expect(MicrophoneHAL.isMicrophone(inputTransports: [], microphoneRunning: true), "none reported counts while a microphone runs")
    expect(!MicrophoneHAL.isMicrophone(inputTransports: [], microphoneRunning: false), "but not while none does (MediaRemoteUIService)")
}

// MARK: - Default devices around a call

@MainActor func testHeadphonesAudioWait() {
    print("headphones-audio-wait")
    var published: [Bool: AudioObjectID] = [:]
    var set: [String] = []
    var accepts = true
    func step(_ wait: inout HeadphonesAudioWait) -> HeadphonesAudioWait.Step {
        wait.step(device: { published[$0] }, setDefault: { device, input in
            set.append("\(input ? "input" : "output") \(device)")
            return accepts
        })
    }
    var wait = HeadphonesAudioWait()
    expect(step(&wait) == .again && set.isEmpty, "nothing published yet")
    published[false] = 5
    expect(step(&wait) == .again && set == ["output 5"] && wait.outputSet && !wait.inputSet, "the output is set without waiting for the input")
    expect(step(&wait) == .again && set == ["output 5"], "and only once")
    published[true] = 6
    accepts = false
    expect(step(&wait) == .again && !wait.inputSet, "an input that could not be set is tried again")
    accepts = true
    expect(step(&wait) == .done && set == ["output 5", "input 6", "input 6"], "done with both")

    published = [true: 6]
    wait = HeadphonesAudioWait()
    var steps = 0
    var last = HeadphonesAudioWait.Step.again
    while last == .again, steps < 1000 {
        last = step(&wait)
        steps += 1
    }
    expect(last == .timedOut && wait.seconds == 20 && wait.inputSet && !wait.outputSet, "gives up after 20 s (\(wait.seconds)) with what there was")
}

@MainActor func testDefaultsAfterCall() {
    print("defaults-after-call")
    let address = "aa:bb:cc:dd:ee:01"
    func left(_ uid: String?, input: Bool, fallback: String? = nil) -> Bool {
        AudioOutput.isLeftFromCall(defaultUID: uid, address: address, input: input, fallbackUID: fallback)
    }
    expect(left("AA-BB-CC-DD-EE-01:output", input: false) && left("AA-BB-CC-DD-EE-01:input", input: true), "the headphones' devices are put back")
    expect(left(VirtualDeviceUID, input: false), "so is the Blue Bloom output")
    expect(left("BuiltInSpeakerDevice", input: false, fallback: "BuiltInSpeakerDevice"), "and the output Blue Bloom fell back to")
    expect(!left("BuiltInSpeakerDevice", input: false) && !left("BuiltInMicrophoneDevice", input: true) && !left("AA-BB-CC-DD-EE-02:output", input: false),
           "devices chosen during the call stay")
}

@main
struct CallsTest {
    @MainActor static func main() {
        setvbuf(stdout, nil, _IOLBF, 0)
        testVirtualInputs()
        testHeadphonesAudioWait()
        testDefaultsAfterCall()
        testPolling()
        testNothingAfterStop()
        testListeners()
        testRealListeners()
        print(failures == 0 ? "ALL PASSED: 0 failures" : "FAILED: \(failures) failure\(failures == 1 ? "" : "s")")
        exit(failures == 0 ? 0 : 1)
    }
}
