import CoreAudio
import Foundation

// Hardware-free coverage for SpeakerResolver and AudioVolumeController.
// The fake uses a serial queue drained with queue.sync; a fake "slow" DDC
// discovery parks a request on the queue so a speaker switch can race it.
func runAudioVolumeTests() throws -> Int {
    var t = TestReporter()
    testRouting(&t)
    testLabels(&t)
    testScaledVolumes(&t)
    testControllerCoreAudio(&t)
    testControllerDDCMute(&t)
    testControllerMidDragRace(&t)
    testControllerCoalescing(&t)
    testControllerMuteRace(&t)
    testControllerDDCRangeRace(&t)
    testControllerWriteGeneration(&t)
    print(t.failed == 0
        ? "AudioVolume: all \(t.passed) checks passed."
        : "AudioVolume: \(t.failed) of \(t.passed + t.failed) checks FAILED.")
    return t.failed
}

// MARK: - Fixtures

private func output(
    _ id: Int, uid: String, name: String, transport: String?,
    channels: Int = 2, native: Bool = false, isDefault: Bool = false
) -> AudioOutputInfo {
    AudioOutputInfo(deviceID: AudioDeviceID(id), uid: uid, name: name, transport: transport,
                    outputChannels: channels, hasNativeVolume: native, isDefault: isDefault)
}

private func display(
    serial: String?, audioUID: String? = nil, vendorID: Int? = nil,
    productID: Int? = nil, builtin: Bool = false
) -> DisplayIdentity {
    DisplayIdentity(serial: serial, name: nil, fallback: "reg-1", builtin: builtin,
                    vendorID: vendorID, productID: productID, audioUID: audioUID)
}

/// Shared fake hardware. `pauseDisplays` parks the next displays() call on
/// the controller queue behind a semaphore until the test releases it, so a
/// queued DDC write is genuinely in flight when the race happens.
private final class FakeAudioHardware {
    let outputs: [AudioOutputInfo] = [
        output(1, uid: "BuiltInOutputDevice", name: "Macintosh HD", transport: "Built-in", native: true),
        output(2, uid: "10AC14B0-AAA", name: "DELL S2725QC", transport: "HDMI", isDefault: true),
        output(3, uid: "10AC14B0-BBB", name: "DELL S2725QC", transport: "DisplayPort"),
        output(4, uid: "VirtualOut", name: "Virtual Out", transport: "Virtual"),
    ]
    let displays = [
        display(serial: "SER-A", audioUID: "10AC14B0-AAA", vendorID: 0x10AC, productID: 0x14B0),
        display(serial: "SER-B", audioUID: "10AC14B0-BBB", vendorID: 0x10AC, productID: 0x14B0),
        display(serial: "SER-BUILTIN", audioUID: "BuiltInOutputDevice", vendorID: 0x10AC, productID: 0x14B0, builtin: true),
    ]
    var defaultUID = "10AC14B0-AAA"
    var selectCalls: [Int] = []
    var coreAudioLevels: [Int: VolumeLevel] = [1: VolumeLevel(percent: 40, isMuted: false)]
    var coreAudioWrites: [(Int, Int)] = []
    var coreAudioMuteWrites: [(Int, Bool)] = []
    var ddcVolumes: [String: DisplayVolume] = ["SER-A": DisplayVolume(current: 50, max: 100),
                                              "SER-B": DisplayVolume(current: 80, max: 100)]
    var ddcWrites: [(String, UInt16)] = []
    var pauseDisplays = false
    let pauseEntered = DispatchSemaphore(value: 0)
    let pauseRelease = DispatchSemaphore(value: 0)
    var onReadCoreAudio: (() -> Void)?
    var onReadDDC: (() -> Void)?
    var failNextDDCRead = false

    func liveOutputs() -> [AudioOutputInfo] {
        outputs.map {
            AudioOutputInfo(deviceID: $0.deviceID, uid: $0.uid, name: $0.name, transport: $0.transport,
                            outputChannels: $0.outputChannels, hasNativeVolume: $0.hasNativeVolume,
                            isDefault: $0.uid == defaultUID)
        }
    }

    func selectOutput(_ id: AudioDeviceID) -> Bool {
        selectCalls.append(Int(id))
        guard let target = outputs.first(where: { $0.deviceID == id }) else { return false }
        defaultUID = target.uid
        return true
    }

    func readCoreAudio(_ id: AudioDeviceID) -> VolumeLevel? {
        onReadCoreAudio?()
        onReadCoreAudio = nil
        return coreAudioLevels[Int(id)]
    }

    func setCoreAudio(_ id: AudioDeviceID, _ percent: Int) -> VolumeLevel? {
        coreAudioWrites.append((Int(id), percent))
        let level = VolumeLevel(percent: percent, isMuted: percent == 0)
        coreAudioLevels[Int(id)] = level
        return level
    }

    func setCoreAudioMute(_ id: AudioDeviceID, _ muted: Bool) -> VolumeLevel? {
        coreAudioMuteWrites.append((Int(id), muted))
        guard var level = coreAudioLevels[Int(id)] else { return nil }
        level = VolumeLevel(percent: muted ? level.percent : max(level.percent, 1),
                            isMuted: muted)
        coreAudioLevels[Int(id)] = level
        return level
    }

    func readDDC(_ serial: String) throws -> DisplayVolume {
        if failNextDDCRead {
            failNextDDCRead = false
            throw DDCError.communication(-1, "injected read failure")
        }
        onReadDDC?()
        onReadDDC = nil
        guard let volume = ddcVolumes[serial] else {
            throw DDCError.displayNotFound(serial)
        }
        return volume
    }

    func setDDC(_ serial: String, _ value: UInt16) throws -> DisplayVolume {
        ddcWrites.append((serial, value))
        guard var volume = ddcVolumes[serial] else {
            throw DDCError.displayNotFound(serial)
        }
        volume = DisplayVolume(current: value, max: volume.max)
        ddcVolumes[serial] = volume
        return volume
    }

    func liveDisplays() throws -> [DisplayIdentity] {
        if pauseDisplays {
            pauseDisplays = false
            pauseEntered.signal()
            pauseRelease.wait()
        }
        return displays
    }

    func makeController(
        queue: DispatchQueue,
        onStateChange: @escaping (AudioControlState) -> Void
    ) -> AudioVolumeController {
        AudioVolumeController(
            listOutputs: { [self] in liveOutputs() },
            selectOutput: { [self] in selectOutput($0) },
            displays: { [self] in try liveDisplays() },
            readCoreAudioVolume: { [self] in readCoreAudio($0) },
            setCoreAudioVolume: { [self] in setCoreAudio($0, $1) },
            setCoreAudioMute: { [self] in setCoreAudioMute($0, $1) },
            readDDCVolume: { [self] in try readDDC($0) },
            setDDCVolume: { [self] in try setDDC($0, $1) },
            queue: queue,
            onStateChange: onStateChange)
    }
}

private func drain(_ queue: DispatchQueue) {
    // A controller action may enqueue follow-up work (a scheduled DDC write)
    // behind the first barrier, so sync until the queue stays empty.
    for _ in 0..<4 { queue.sync { } }
}

// MARK: - Resolver

private func testRouting(_ t: inout TestReporter) {
    let displays = [
        display(serial: "SER-A", audioUID: "10AC14B0-AAA", vendorID: 0x10AC, productID: 0x14B0),
        display(serial: "SER-B", audioUID: "10AC14B0-BBB", vendorID: 0x10AC, productID: 0x14B0),
    ]
    // Native volume wins even on HDMI/DP.
    t.equal(SpeakerResolver.resolveBackend(
        for: output(9, uid: "10AC14B0-AAA", name: "DELL", transport: "HDMI", native: true, isDefault: true),
        displays: displays), .coreAudio(deviceID: 9), "native HDMI output uses CoreAudio")

    // Fixed-volume HDMI/DP matches exact audioUID first.
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "10ac14b0-aaa", name: "DELL", transport: "HDMI"), displays: displays),
        .ddc(serial: "SER-A"), "fixed HDMI matches exact audioUID (case-insensitive)")
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "10AC14B0-BBB", name: "DELL", transport: "DisplayPort"), displays: displays),
        .ddc(serial: "SER-B"), "fixed DP matches exact audioUID")

    // Exact audioUID conflict is terminal: never fall back to vendor/product.
    let conflict = displays + [display(serial: "SER-C", audioUID: "10AC14B0-AAA", vendorID: 0x10AC, productID: 0x14B0)]
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "10AC14B0-AAA", name: "DELL", transport: "HDMI"), displays: conflict),
        .unavailable(reason: "Multiple displays match this audio output"),
        "exact audioUID conflict is unavailable, no vendor/product fallback")

    // Unmatched UID is unavailable.
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "short", name: "DELL", transport: "HDMI"),
        displays: [display(serial: "SER-A", vendorID: 0x10AC, productID: 0x14B0)]),
        .unavailable(reason: "Display could not be matched for DDC volume"),
        "short UID is unmatched and unavailable")

    // Non-HDMI/DP fixed volume is unavailable; builtin/unserialled unusable.
    t.equal(SpeakerResolver.resolveBackend(
        for: output(5, uid: "USBOut", name: "Keys", transport: "USB"), displays: displays),
        .unavailable(reason: "Device has no volume control"), "fixed USB output has no volume control")
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "10AC14B0-AAA", name: "DELL", transport: "hdmi"), displays: [display(serial: "S", audioUID: "10AC14B0-AAA", builtin: true)]),
        .unavailable(reason: "Display has no EDID serial for DDC volume"), "built-in exact match is terminal, no fallback")
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "10AC14B0-AAA", name: "DELL", transport: "HDMI"), displays: [display(serial: "  ", audioUID: "10AC14B0-AAA")]),
        .unavailable(reason: "Display has no EDID serial for DDC volume"), "serial-less exact match is terminal, no fallback")

    // Wrong-monitor guard: identical-model twin has a serial and would match
    // the vendor/product fallback (UID 10ACB014 -> vendor 0x10AC, product
    // 0x14B0). The exact-UID display has no serial, so the answer must be
    // unavailable(EDID serial) — never the twin's serial.
    let twins = [
        display(serial: nil, audioUID: "10ACB014-AAA", vendorID: 0x10AC, productID: 0x14B0),
        display(serial: "SER-TWIN", audioUID: "10ACB014-BBB", vendorID: 0x10AC, productID: 0x14B0),
    ]
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "10ACB014-AAA", name: "DELL", transport: "HDMI"), displays: twins),
        .unavailable(reason: "Display has no EDID serial for DDC volume"),
        "exact-UID display without serial never falls through to the twin monitor")
    t.equal(SpeakerResolver.resolveBackend(
        for: output(2, uid: "10ACB014-CCC", name: "DELL", transport: "HDMI"),
        displays: [display(serial: "SER-TWIN", audioUID: "10ACB014-BBB", vendorID: 0x10AC, productID: 0x14B0)]),
        .unavailable(reason: "Display could not be matched for DDC volume"),
        "contradictory nonempty audioUID fails closed instead of falling back to vendor/product")

}

private func testLabels(_ t: inout TestReporter) {
    let displays = [
        display(serial: "SER-A", audioUID: "10AC14B0-AAA", vendorID: 0x10AC, productID: 0x14B0),
        display(serial: "SER-B", audioUID: "10AC14B0-BBB", vendorID: 0x10AC, productID: 0x14B0),
    ]
    let rows = SpeakerResolver.buildSpeakers(
        outputs: [
            output(2, uid: "10AC14B0-AAA", name: "DELL S2725QC", transport: "HDMI", isDefault: true),
            output(3, uid: "10AC14B0-BBB", name: "DELL S2725QC", transport: "DisplayPort"),
            output(4, uid: "VirtualOut", name: "Virtual Out", transport: "Virtual"),
            output(5, uid: "NoChannels", name: "Silent", transport: "USB", channels: 0),
        ],
        displays: displays)
    t.equal(rows.map(\.label), ["DELL S2725QC · HDMI", "DELL S2725QC · USB-C", "Virtual Out"],
            "identical monitors are disambiguated by transport and selectable virtual outputs are listed")
    t.equal(rows.first?.backend, .ddc(serial: "SER-A"), "default row carries the DDC serial, not the label")
}

private func testScaledVolumes(_ t: inout TestReporter) {
    let scaled = SpeakerResolver.scaledChannelVolumes(current: (0.5, 1.0), target: 0.6)
    t.ok(abs(scaled.0 - 0.3) < 0.0001 && abs(scaled.1 - 0.6) < 0.0001,
         "scaledChannelVolumes preserves L/R balance (0.5,1.0)->0.6 gives (0.3,0.6)")
    let zero = SpeakerResolver.scaledChannelVolumes(current: (0, 0), target: 0.4)
    t.ok(zero.0 == 0.4 && zero.1 == 0.4, "scaledChannelVolumes from silence writes both channels")
    let clamped = SpeakerResolver.scaledChannelVolumes(current: (0, 0), target: 2)
    t.ok(clamped.0 == 1 && clamped.1 == 1, "scaledChannelVolumes clamps target to 1")
}

// MARK: - Controller

private func testControllerCoreAudio(_ t: inout TestReporter) {
    let fake = FakeAudioHardware()
    let queue = DispatchQueue(label: "au.test.core")
    var states: [AudioControlState] = []
    let lock = NSLock()
    let controller = fake.makeController(queue: queue) { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    controller.refresh()
    drain(queue)
    lock.lock(); let initial = states.last; lock.unlock()
    t.equal(initial?.active?.output.uid, "10AC14B0-AAA", "controller starts on the default speaker")
    t.equal(initial?.level?.percent, 50, "controller reads the DDC level for a monitor speaker")

    controller.selectSpeaker(uid: "BuiltInOutputDevice")
    drain(queue)
    t.equal(fake.selectCalls, [1], "selectSpeaker calls selectOutput for the chosen device")
    t.equal(fake.ddcWrites.count, 0, "selecting a CoreAudio speaker writes no DDC")
    lock.lock(); let core = states.last; lock.unlock()
    t.equal(core?.active?.output.uid, "BuiltInOutputDevice", "active speaker switches to the built-in output")
    t.equal(core?.level?.percent, 40, "active level refreshes from CoreAudio")

    controller.requestVolume(percent: 70, forSpeakerUID: "BuiltInOutputDevice")
    drain(queue)
    t.equal(fake.coreAudioWrites.map { "\($0.0):\($0.1)" }, ["1:70"], "CoreAudio speaker uses CoreAudio volume")
    t.equal(fake.ddcWrites.count, 0, "CoreAudio speaker never calls DDC")

    controller.toggleMute(forSpeakerUID: "BuiltInOutputDevice")
    drain(queue)
    t.ok(fake.coreAudioMuteWrites.last?.1 == true, "CoreAudio mute toggles native mute on")
    controller.toggleMute(forSpeakerUID: "BuiltInOutputDevice")
    drain(queue)
    t.ok(fake.coreAudioMuteWrites.last?.1 == false, "CoreAudio mute toggles native mute off")

    // Gesture-bound: a volume request naming another speaker is ignored.
    controller.requestVolume(percent: 10, forSpeakerUID: "10AC14B0-AAA")
    drain(queue)
    t.equal(fake.coreAudioWrites.count, 1, "volume for a non-active speaker is ignored")
}

private func testControllerDDCMute(_ t: inout TestReporter) {
    let fake = FakeAudioHardware()
    let queue = DispatchQueue(label: "au.test.ddc")
    var states: [AudioControlState] = []
    let lock = NSLock()
    let controller = fake.makeController(queue: queue) { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    controller.refresh()
    drain(queue)
    controller.toggleMute(forSpeakerUID: "10AC14B0-AAA")
    drain(queue)
    t.equal(fake.ddcWrites.map { "\($0.0):\($0.1)" }, ["SER-A:0"], "DDC mute writes 0%")
    lock.lock(); let muted = states.last; lock.unlock()
    t.equal(muted?.mutedRestorePercent, 50, "DDC mute saves the restore percent")

    controller.toggleMute(forSpeakerUID: "10AC14B0-AAA")
    drain(queue)
    t.equal(fake.ddcWrites.map { "\($0.0):\($0.1)" }, ["SER-A:0", "SER-A:50"], "DDC unmute restores the saved percent")
    t.equal(fake.coreAudioWrites.count, 0, "monitor speaker never uses CoreAudio volume")
}

private func testControllerMidDragRace(_ t: inout TestReporter) {
    let fake = FakeAudioHardware()
    let queue = DispatchQueue(label: "au.test.race")
    var states: [AudioControlState] = []
    let lock = NSLock()
    let controller = fake.makeController(queue: queue) { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    controller.refresh()
    drain(queue)

    fake.pauseDisplays = true
    controller.requestVolume(percent: 25, forSpeakerUID: "10AC14B0-AAA")
    // Wait until the pending DDC write is parked in display discovery.
    t.ok(fake.pauseEntered.wait(timeout: .now() + 5) == .success, "DDC write is in flight")

    // Switch the default speaker underneath the drag, without refreshing.
    fake.defaultUID = "10AC14B0-BBB"
    fake.pauseRelease.signal()
    drain(queue)

    t.equal(fake.ddcWrites.count, 0, "mid-drag speaker change discards the pending DDC write")
    lock.lock(); let refreshed = states.last; lock.unlock()
    t.equal(refreshed?.active?.output.uid, "10AC14B0-BBB", "refreshed state shows the new speaker")
    t.equal(refreshed?.level?.percent, 80, "refreshed level is the new speaker's level")
}

private func testControllerCoalescing(_ t: inout TestReporter) {
    let fake = FakeAudioHardware()
    let queue = DispatchQueue(label: "au.test.coalesce")
    var states: [AudioControlState] = []
    let lock = NSLock()
    let controller = fake.makeController(queue: queue) { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    controller.refresh()
    drain(queue)

    // Park a refresh on the controller queue so the drags queue up behind it:
    // both land (latest wins in pendingDDC) before the scheduled write runs.
    fake.pauseDisplays = true
    controller.refresh()
    t.ok(fake.pauseEntered.wait(timeout: .now() + 5) == .success, "refresh is parked ahead of the drags")
    controller.requestVolume(percent: 10, forSpeakerUID: "10AC14B0-AAA")
    controller.requestVolume(percent: 90, forSpeakerUID: "10AC14B0-AAA")
    fake.pauseRelease.signal()
    drain(queue)

    t.equal(fake.ddcWrites.map { "\($0.0):\($0.1)" }, ["SER-A:90"],
            "rapid drags coalesce to the latest target only")
}


private func testControllerMuteRace(_ t: inout TestReporter) {
    let fake = FakeAudioHardware()
    let queue = DispatchQueue(label: "au.test.muterace")
    var states: [AudioControlState] = []
    let lock = NSLock()
    let controller = fake.makeController(queue: queue) { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    controller.refresh()
    drain(queue)
    controller.selectSpeaker(uid: "BuiltInOutputDevice")
    drain(queue)
    // The default switches away during the live mute-state read: the write
    // must never happen (zero mute + zero volume writes).
    fake.onReadCoreAudio = { fake.defaultUID = "10AC14B0-AAA" }
    controller.toggleMute(forSpeakerUID: "BuiltInOutputDevice")
    drain(queue)
    t.equal(fake.coreAudioMuteWrites.count, 0, "mute write is discarded when the default switches during the read")
    t.equal(fake.coreAudioWrites.count, 0, "fallback volume write is also discarded after a switch during the read")
}

private func testControllerDDCRangeRace(_ t: inout TestReporter) {
    let fake = FakeAudioHardware()
    let queue = DispatchQueue(label: "au.test.ddcrange")
    var states: [AudioControlState] = []
    let lock = NSLock()
    let controller = fake.makeController(queue: queue) { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    controller.refresh()
    drain(queue)
    // Force an uncached range read: a failed refresh read leaves level (and
    // its cached ddcMax) nil, so the pending write must read the range first.
    fake.failNextDDCRead = true
    controller.refresh()
    drain(queue)
    // The default switches during that range read.
    fake.onReadDDC = { fake.defaultUID = "10AC14B0-BBB" }
    controller.requestVolume(percent: 25, forSpeakerUID: "10AC14B0-AAA")
    drain(queue)
    t.equal(fake.ddcWrites.count, 0, "DDC write is discarded when the default switches during the range read")
    lock.lock(); let refreshed = states.last; lock.unlock()
    t.equal(refreshed?.active?.output.uid, "10AC14B0-BBB", "state refreshes to the new speaker after the discarded write")
}

private func testControllerWriteGeneration(_ t: inout TestReporter) {
    let fake = FakeAudioHardware()
    let queue = DispatchQueue(label: "au.test.generation")
    var states: [AudioControlState] = []
    let lock = NSLock()
    let controller = fake.makeController(queue: queue) { state in
        lock.lock(); states.append(state); lock.unlock()
    }
    func last() -> AudioControlState? { lock.lock(); defer { lock.unlock() }; return states.last }
    controller.refresh()
    drain(queue)

    // A refresh parked ahead of the write emits an older generation first.
    fake.pauseDisplays = true
    controller.refresh()
    t.ok(fake.pauseEntered.wait(timeout: .now() + 5) == .success, "refresh is parked ahead of the write")
    let written = controller.requestVolume(percent: 30, forSpeakerUID: "10AC14B0-AAA")
    lock.lock(); let before = states.count; lock.unlock()
    fake.pauseRelease.signal()
    drain(queue)
    lock.lock(); let emitted = Array(states[before...]); lock.unlock()
    t.ok(emitted.count == 2 && emitted[0].writeGeneration < written,
         "a readback emitted before the write lands carries an older generation")
    t.ok(last()?.writeGeneration == written && last()?.level?.percent == 30,
         "successful DDC write stamps its generation with the written level")

    fake.ddcVolumes["SER-A"] = nil
    let failed = controller.requestVolume(percent: 60, forSpeakerUID: "10AC14B0-AAA")
    drain(queue)
    t.ok(last()?.writeGeneration == failed && last()?.error != nil, "failed DDC write still stamps its generation")
    t.ok(failed > written, "generations are monotonic")

    // A pending DDC write discarded by a speaker switch still completes its generation.
    fake.ddcVolumes["SER-A"] = DisplayVolume(current: 30, max: 100)
    let writesBefore = fake.ddcWrites.count
    fake.pauseDisplays = true
    controller.refresh()
    t.ok(fake.pauseEntered.wait(timeout: .now() + 5) == .success, "refresh is parked ahead of the discard")
    let discarded = controller.requestVolume(percent: 90, forSpeakerUID: "10AC14B0-AAA")
    controller.selectSpeaker(uid: "BuiltInOutputDevice")
    fake.pauseRelease.signal()
    drain(queue)
    t.equal(fake.ddcWrites.count, writesBefore, "discarded write never reaches the display")
    t.ok((last()?.writeGeneration ?? 0) >= discarded, "discarded write stamps its generation")

    let core = controller.requestVolume(percent: 0, forSpeakerUID: "BuiltInOutputDevice")
    drain(queue)
    t.ok(last()?.writeGeneration == core && last()?.level?.percent == 0, "CoreAudio write stamps its generation")
}
