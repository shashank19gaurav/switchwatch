// Synthetic checks for the DDC/CI transport. No hardware is touched; the set
// sequence is exercised through a fake exchange.
//
// Returns the number of failed checks (0 means all passed).

import Foundation

func runDDCTests() throws -> Int {
    var passed = 0
    var failed = 0

    func check(_ condition: Bool, _ label: String) {
        if condition {
            passed += 1
        } else {
            failed += 1
            print("FAIL: \(label)")
        }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        check(actual == expected, "\(label): got \(actual), expected \(expected)")
    }

    func reply(
        _ value: UInt16, result: UInt8 = 0x00, code: UInt8 = 0x60,
        lengthByte: UInt8 = 0x88, max: UInt16 = 100
    ) -> [UInt8] {
        var bytes: [UInt8] = [
            0x6E, lengthByte, 0x02, result, code, 0x00,
            UInt8(max >> 8), UInt8(truncatingIfNeeded: max),
            UInt8(value >> 8), UInt8(truncatingIfNeeded: value), 0x00, 0x00,
        ]
        var checksum: UInt8 = 0x50 ^ 0x6E ^ 0x88
        for index in 2...9 {
            checksum ^= bytes[index]
        }
        bytes[10] = checksum
        return bytes
    }

    // MARK: Input decoding

    equal(DDC.currentInput(0x1B1B), 0x1B, "0x1B1B low byte is USB-C 27")
    equal(DDC.currentInput(0x1111), 0x11, "0x1111 low byte is HDMI 1 17")
    equal(DDC.currentInput(0x111B), 0x1B, "0x111B uses the low byte")
    equal(DDC.currentInput(0x1B11), 0x11, "0x1B11 uses the low byte")
    equal(DDC.currentInput(0x001B), 0x1B, "single-byte readback uses the low byte")

    // MARK: Requests

    let getRequest = DDC.getVCPRequest(code: 0x60)
    equal(getRequest, [0x82, 0x01, 0x60, 0xDC], "Get VCP 0x60 request")
    equal(getRequest[3], 0x6E ^ 0x51 ^ getRequest[0] ^ getRequest[1] ^ getRequest[2], "Get VCP checksum")

    let setUSB_C = DDC.setVCPRequest(code: 0x60, value: 27)
    equal(setUSB_C, [0x84, 0x03, 0x60, 0x00, 0x1B, 0xC3], "Set VCP 0x60 to 27")
    let setHDMI = DDC.setVCPRequest(code: 0x60, value: 17)
    equal(setHDMI, [0x84, 0x03, 0x60, 0x00, 0x11, 0xC9], "Set VCP 0x60 to 17")
    for request in [setUSB_C, setHDMI] {
        let checksum = request[0] ^ request[1] ^ request[2] ^ request[3] ^ request[4] ^ 0x6E ^ 0x51
        equal(request[5], checksum, "Set VCP checksum")
        equal(request.count, 6, "Set VCP frame keeps its full length")
    }
    let zeroChecksum = DDC.setVCPRequest(code: 0x60, value: 0xD8)
    equal(zeroChecksum[5], 0x00, "Set VCP checksum can be zero")
    equal(zeroChecksum.count, 6, "Zero checksum still sends the full frame")

    // MARK: Replies

    equal(DDC.parseVCPReply(reply(0x1B1B), code: 0x60), .value(0x1B1B), "Parse 0x1B1B reply")
    equal(DDC.parseVCPReply(reply(0x1111), code: 0x60), .value(0x1111), "Parse 0x1111 reply")
    equal(DDC.parseVCPReply(reply(0x1B1B, lengthByte: 0x51), code: 0x60), .value(0x1B1B), "Accept sub-address length byte")
    equal(DDC.parseVCPReply(reply(0x1B1B, result: 0x01), code: 0x60), .unsupported, "Parse unsupported VCP result")

    var badChecksum = reply(0x1B1B)
    badChecksum[10] ^= 0xFF
    equal(DDC.parseVCPReply(badChecksum, code: 0x60), .invalid, "Reject bad checksum")
    equal(DDC.parseVCPReply([0x82, 0x01, 0x60, 0xDC], code: 0x60), .invalid, "Reject echoed request")
    equal(DDC.parseVCPReply(reply(0x1B1B), code: 0x10), .invalid, "Reject reply for another VCP code")
    equal(DDC.parseVCPReply(Array(reply(0x1B1B).dropFirst()), code: 0x60), .invalid, "Reject shifted reply")
    equal(DDC.parseVCPReply(reply(0x1B1B, lengthByte: 0x50), code: 0x60), .invalid, "Reject unknown length byte")
    equal(DDC.parseVCPReply(reply(0x1B1B, result: 0x02), code: 0x60), .invalid, "Reject unknown result code")
    equal(DDC.parseVCPReply([], code: 0x60), .invalid, "Reject empty reply")

    // MARK: Feature replies (volume)

    equal(DDC.parseVCPFeatureReply(reply(0x1B1B), code: 0x60),
          .value(current: 0x1B1B, max: 0x0064), "Feature reply carries current and max")
    equal(DDC.parseVCPFeatureReply(reply(50, code: 0x62), code: 0x62),
          .value(current: 50, max: 100), "Volume reply carries current and max")
    equal(DDC.parseVCPFeatureReply(reply(50, code: 0x62, max: 0x1234), code: 0x62),
          .value(current: 50, max: 0x1234), "Feature reply keeps a 16-bit max")
    equal(DDC.parseVCPFeatureReply(reply(50, result: 0x01, code: 0x62), code: 0x62),
          .unsupported, "Feature reply reports unsupported VCP")
    equal(DDC.parseVCPFeatureReply(reply(50, code: 0x62), code: 0x60),
          .invalid, "Feature reply rejects another VCP code")
    equal(DDC.parseVCPFeatureReply(badChecksum, code: 0x60),
          .invalid, "Feature reply rejects a bad checksum")

    // MARK: EDID

    let edid = syntheticEDID(productName: "DELL S2725QC", serial: "DEMO001")
    check(DDC.isEDIDValid(edid), "Synthetic EDID is valid")
    equal(DDC.edidDescriptor(edid, tag: 0xFF), "DEMO001", "AN serial from EDID descriptor 0xFF")
    equal(DDC.edidDescriptor(edid, tag: 0xFC), "DELL S2725QC", "Product name from EDID descriptor 0xFC")

    let padded = syntheticEDID(productName: nil, serial: "DEMO002   ")
    equal(DDC.edidDescriptor(padded, tag: 0xFF), "DEMO002", "Trim trailing spaces from AN serial")

    var corrupted = edid
    corrupted[127] ^= 0xFF
    check(!DDC.isEDIDValid(corrupted), "Reject EDID with bad checksum")

    let noSerial = syntheticEDID(productName: "DELL S2725QC", serial: nil)
    equal(DDC.edidDescriptor(noSerial, tag: 0xFF), nil, "Missing AN serial descriptor is nil")

    var tooShort = [UInt8](repeating: 0, count: 64)
    tooShort[0] = 0x00
    check(!DDC.isEDIDValid(tooShort), "Reject short EDID")

    // MARK: Audio UID

    var audioEDID = [UInt8](repeating: 0, count: 128)
    audioEDID.replaceSubrange(8..<12, with: [0x10, 0xAC, 0x73, 0xA2])
    audioEDID.replaceSubrange(16..<18, with: [0x1E, 0x24])
    audioEDID.replaceSubrange(18..<24, with: [0x01, 0x03, 0x80, 0x3C, 0x22, 0x78])
    equal(DDC.edidAudioUID(audioEDID), "10AC73A2-0000-0000-1E24-0103803C2278",
          "Audio UID formats EDID bytes as uppercase UUID")
    equal(DDC.edidAudioUID(Array(audioEDID.prefix(23))), nil,
          "Audio UID requires 24 EDID bytes")
    equal(DDC.edidAudioUID([]), nil, "Audio UID requires a non-empty EDID")

    // MARK: Serial matching

    let serials = ["DEMO001", "DEMO002"]
    equal(try DDC.uniqueIndex(for: "DEMO002", in: serials), 1, "Unique serial resolves")
    do {
        _ = try DDC.uniqueIndex(for: "OTHER", in: serials)
        check(false, "Unknown serial is rejected")
    } catch DDCError.displayNotFound(let serial) {
        equal(serial, "OTHER", "Unknown serial reports displayNotFound")
    } catch {
        check(false, "Unknown serial raised \(error)")
    }
    do {
        _ = try DDC.uniqueIndex(for: "DEMO001", in: ["DEMO001", "DEMO001"])
        check(false, "Duplicate serial is rejected")
    } catch DDCError.displayAmbiguous(let serial, let count) {
        check(serial == "DEMO001" && count == 2, "Duplicate serial reports displayAmbiguous")
    } catch {
        check(false, "Duplicate serial raised \(error)")
    }
    do {
        _ = try DDC.uniqueIndex(for: "", in: serials)
        check(false, "Empty serial is rejected")
    } catch DDCError.invalidSerial {
        check(true, "Empty serial reports invalidSerial")
    } catch {
        check(false, "Empty serial raised \(error)")
    }

    // MARK: Set sequence

    var writes: [UInt8] = []
    let alreadyCorrect = fakeExchange(read: { 0x1B1B }, write: { writes.append($0) })
    try DDC.runSetSequence(serial: "DEMO001", input: 27, exchange: alreadyCorrect, attempts: 2, interval: 0, sleep: { _ in })
    equal(writes.count, 0, "Already-correct input sends no Set VCP")

    writes.removeAll()
    var reads: [UInt16] = [0x1111, 0x1111, 0x1B1B]
    let confirms = fakeExchange(read: { reads.removeFirst() }, write: { writes.append($0) })
    try DDC.runSetSequence(serial: "DEMO001", input: 27, exchange: confirms, attempts: 3, interval: 0, sleep: { _ in })
    equal(writes, [27], "Switching sends exactly one Set VCP")
    check(reads.isEmpty, "Readback stops as soon as the low byte confirms")

    writes.removeAll()
    var readCalls = 0
    let flaky = fakeExchange(
        read: {
            readCalls += 1
            if readCalls == 1 {
                return 0x1111
            }
            if readCalls == 2 {
                throw DDCError.invalidReply("transient")
            }
            return 0x111B
        },
        write: { writes.append($0) }
    )
    try DDC.runSetSequence(serial: "DEMO001", input: 27, exchange: flaky, attempts: 3, interval: 0, sleep: { _ in })
    equal(writes, [27], "Transient readback failure still sends exactly one Set VCP")
    equal(readCalls, 3, "Readback retries after a failed read")

    writes.removeAll()
    let neverConfirms = fakeExchange(read: { 0x1111 }, write: { writes.append($0) })
    do {
        try DDC.runSetSequence(serial: "DEMO002", input: 27, exchange: neverConfirms, attempts: 2, interval: 0, sleep: { _ in })
        check(false, "Readback timeout throws")
    } catch DDCError.verificationFailed(let serial, let expected, let last) {
        check(serial == "DEMO002" && expected == 27, "Readback timeout reports the target")
        equal(last, 0x1111, "Readback timeout reports the last word")
    } catch {
        check(false, "Readback timeout raised \(error)")
    }
    equal(writes, [27], "Readback timeout still sends exactly one Set VCP")

    // MARK: Volume set sequence

    var volumeWrites: [UInt16] = []
    let alreadyAtTarget = fakeVolumeExchange(
        read: { DisplayVolume(current: 50, max: 100) },
        write: { volumeWrites.append($0) })
    let unchanged = try DDC.runSetVolumeSequence(
        serial: "DEMO001", value: 50, exchange: alreadyAtTarget,
        attempts: 2, interval: 0, sleep: { _ in })
    equal(unchanged, DisplayVolume(current: 50, max: 100), "Already-at-target volume returns the initial read")
    equal(volumeWrites.count, 0, "Already-at-target volume sends no Set VCP")

    var volumeReads = [DisplayVolume(current: 40, max: 100), DisplayVolume(current: 70, max: 100)]
    let volumeConfirms = fakeVolumeExchange(
        read: { volumeReads.removeFirst() },
        write: { volumeWrites.append($0) })
    let confirmed = try DDC.runSetVolumeSequence(
        serial: "DEMO001", value: 70, exchange: volumeConfirms,
        attempts: 3, interval: 0, sleep: { _ in })
    equal(confirmed, DisplayVolume(current: 70, max: 100), "Confirmed volume returns the readback")
    equal(volumeWrites, [70], "Setting volume sends exactly one Set VCP")

    volumeWrites.removeAll()
    let zeroMax = fakeVolumeExchange(
        read: { DisplayVolume(current: 0, max: 0) },
        write: { volumeWrites.append($0) })
    do {
        _ = try DDC.runSetVolumeSequence(
            serial: "DEMO001", value: 10, exchange: zeroMax,
            attempts: 1, interval: 0, sleep: { _ in })
        check(false, "Zero-max volume read is rejected")
    } catch DDCError.invalidReply {
        check(true, "Zero-max volume read is rejected")
    } catch {
        check(false, "Zero-max volume read raised \(error)")
    }
    equal(volumeWrites.count, 0, "Zero-max volume read writes nothing")

    let exceedsMax = fakeVolumeExchange(
        read: { DisplayVolume(current: 40, max: 100) },
        write: { volumeWrites.append($0) })
    do {
        _ = try DDC.runSetVolumeSequence(
            serial: "DEMO001", value: 101, exchange: exceedsMax,
            attempts: 1, interval: 0, sleep: { _ in })
        check(false, "Volume above the maximum is rejected")
    } catch DDCError.invalidReply {
        check(true, "Volume above the maximum is rejected")
    } catch {
        check(false, "Volume above the maximum raised \(error)")
    }
    equal(volumeWrites.count, 0, "Volume above the maximum writes nothing")

    let neverConfirmsVolume = fakeVolumeExchange(
        read: { DisplayVolume(current: 40, max: 100) },
        write: { volumeWrites.append($0) })
    do {
        _ = try DDC.runSetVolumeSequence(
            serial: "DEMO002", value: 70, exchange: neverConfirmsVolume,
            attempts: 2, interval: 0, sleep: { _ in })
        check(false, "Volume readback timeout throws")
    } catch DDCError.verificationFailed(let serial, let expected, let last) {
        check(serial == "DEMO002" && expected == 70, "Volume timeout reports the target")
        equal(last, 40, "Volume timeout reports the last readback")
    } catch {
        check(false, "Volume readback timeout raised \(error)")
    }
    equal(volumeWrites, [70], "Volume timeout still sends exactly one Set VCP")

    let clampedVolume = fakeVolumeExchange(
        read: { DisplayVolume(current: 10, max: 500) },
        write: { _ in })
    do {
        _ = try DDC.runSetVolumeSequence(
            serial: "DEMO001", value: 300, exchange: clampedVolume,
            attempts: 1, interval: 0, sleep: { _ in })
        check(false, "Volume timeout throws")
    } catch DDCError.verificationFailed(_, let expected, _) {
        equal(expected, 300, "Volume timeout reports the full 16-bit expected value")
    } catch {
        check(false, "Volume timeout raised \(error)")
    }

    var volumeReadCalls = 0
    volumeWrites.removeAll()
    let flakyVolume = fakeVolumeExchange(
        read: {
            volumeReadCalls += 1
            if volumeReadCalls == 2 {
                throw DDCError.invalidReply("transient")
            }
            return DisplayVolume(current: volumeReadCalls == 1 ? 40 : 70, max: 100)
        },
        write: { volumeWrites.append($0) })
    let flakyResult = try DDC.runSetVolumeSequence(
        serial: "DEMO001", value: 70, exchange: flakyVolume,
        attempts: 3, interval: 0, sleep: { _ in })
    equal(flakyResult, DisplayVolume(current: 70, max: 100), "Volume readback retries after a failed read")
    equal(volumeWrites, [70], "Volume retry sends no extra Set VCP")

    // MARK: Volume child usage

    equal(DeviceHardware.child(["--hardware-ddc-volume-get", " M1"]), 2,
          "A padded volume-get serial is usage")
    equal(DeviceHardware.child(["--hardware-ddc-volume-set", "M1", "70000"]), 2,
          "A volume-set value above 65535 is usage")

    // MARK: Volume subprocess

    let runner = VolumeFakeRunner()
    let service = DDCService(
        executable: URL(fileURLWithPath: "/tmp/SwitchWatch"), runner: runner)
    runner.output = ProcessOutput(status: 0, stdout: #"{"current":50,"max":100}"#, stderr: "")
    let readVolume = try service.readVolume(serial: "DEMO001")
    equal(readVolume, DisplayVolume(current: 50, max: 100), "DDCService readVolume decodes child JSON")
    equal(runner.invocations.last, ["--hardware-ddc-volume-get", "DEMO001"],
          "DDCService readVolume uses the volume-get child flag")

    runner.output = ProcessOutput(status: 0, stdout: #"{"current":70,"max":100}"#, stderr: "")
    let setVolume = try service.setVolume(serial: "DEMO001", value: 70)
    equal(setVolume, DisplayVolume(current: 70, max: 100), "DDCService setVolume decodes child JSON")
    equal(runner.invocations.last, ["--hardware-ddc-volume-set", "DEMO001", "70"],
          "DDCService setVolume uses the volume-set child flag")

    runner.output = ProcessOutput(status: 3, stdout: "", stderr: "last volume 0x0028\n")
    do {
        _ = try service.setVolume(serial: "DEMO001", value: 70)
        check(false, "A status-3 volume set throws")
    } catch DDCServiceError.unverified(let detail) {
        check(detail.contains("0x0028"), "A status-3 volume set stays unverified")
    } catch {
        check(false, "A status-3 volume set threw \(error)")
    }

    runner.output = ProcessOutput(status: 1, stdout: "", stderr: "denied\n")
    do {
        _ = try service.readVolume(serial: "DEMO001")
        check(false, "A failed volume read throws")
    } catch DDCServiceError.childFailed(let detail) {
        check(detail.contains("denied"), "A failed volume read is a child failure")
    } catch {
        check(false, "A failed volume read threw \(error)")
    }

    runner.output = ProcessOutput(status: 0, stdout: "not json", stderr: "")
    do {
        _ = try service.readVolume(serial: "DEMO001")
        check(false, "Unparseable volume output throws")
    } catch DDCServiceError.unverified {
        check(true, "Unparseable volume output is unverified")
    } catch {
        check(false, "Unparseable volume output threw \(error)")
    }

    runner.error = ProcessRunError.timedOut(15)
    do {
        _ = try service.setVolume(serial: "DEMO001", value: 70)
        check(false, "A timed-out volume set throws")
    } catch DDCServiceError.unverified(let detail) {
        check(detail.contains("timed out"), "A timed-out volume set is unverified")
    } catch {
        check(false, "A timed-out volume set threw \(error)")
    }
    runner.error = nil

    // MARK: Power (VCP 0xD6)

    equal(DDC.getVCPRequest(code: 0xD6), [0x82, 0x01, 0xD6, 0x6A], "Get VCP 0xD6 request")
    equal(DDC.setVCPRequest(code: 0xD6, value: DisplayPowerTarget.off.vcpValue),
          [0x84, 0x03, 0xD6, 0x00, 0x04, 0x6A], "Set VCP 0xD6 power-off frame")
    equal(DDC.setVCPRequest(code: 0xD6, value: DisplayPowerTarget.on.vcpValue),
          [0x84, 0x03, 0xD6, 0x00, 0x01, 0x6F], "Set VCP 0xD6 power-on frame")
    equal(DDC.parseVCPReply(reply(0x0004, code: 0xD6, max: 5), code: 0xD6), .value(4),
          "Parse VCP 0xD6 reply")
    equal(DDC.parseVCPReply(reply(0x0004, code: 0xD6), code: 0x60), .invalid,
          "A 0xD6 reply is not an input reply")
    equal([1, 2, 3, 4, 5, 0, 6, 0x0101].map { DisplayPowerState(vcp: UInt16($0)) },
          [.on, .standby, .standby, .off, .off, .unknown, .unknown, .on],
          "MCCS power modes map to on/standby/off/unknown by low byte")

    func runPower(
        _ target: DisplayPowerTarget,
        reads: [Result<UInt16, DDCError>],
        writeError: DDCError? = nil
    ) -> (writes: [UInt16], error: Error?) {
        var queue = reads
        var written: [UInt16] = []
        let exchange = DDCPowerExchange(
            readPower: {
                // An exhausted queue models a display that stopped answering.
                guard !queue.isEmpty else { throw DDCError.invalidReply("no reply") }
                return try queue.removeFirst().get()
            },
            writePower: {
                if let writeError { throw writeError }
                written.append($0)
            })
        do {
            try DDC.runSetPowerSequence(
                serial: "DEMO001", power: target, exchange: exchange,
                attempts: 3, interval: 0, sleep: { _ in })
            return (written, nil)
        } catch {
            return (written, error)
        }
    }
    let gone = DDCError.communication(-536870208, "read reply")

    var power = runPower(.on, reads: [.success(1)])
    check(power.error == nil && power.writes.isEmpty, "Power-on of an on display writes nothing")
    power = runPower(.off, reads: [.success(5)])
    check(power.error == nil && power.writes.isEmpty, "Power-off of an off display writes nothing")

    power = runPower(.on, reads: [.success(4), .success(4), .success(1)])
    check(power.error == nil, "Power-on confirms on a valid on readback")
    equal(power.writes, [0x01], "Power-on sends exactly one Set VCP 0x01")

    power = runPower(.on, reads: [.failure(gone), .success(1)])
    check(power.error == nil, "Power-on writes when the first read gets no answer")
    equal(power.writes, [0x01], "Unanswered first read still sends one power-on")

    power = runPower(.on, reads: [.success(4)])
    if case DDCError.verificationFailed(_, let expected, let last)? = power.error {
        check(expected == 1 && last == nil, "Power-on with no readback reports no readback")
    } else {
        check(false, "Power-on with no readback must not succeed: \(String(describing: power.error))")
    }
    power = runPower(.on, reads: [.success(4), .success(2), .success(2), .success(2)])
    if case DDCError.verificationFailed(_, _, let last)? = power.error {
        equal(last, 2, "Power-on left in standby reports the last readback")
    } else {
        check(false, "Power-on left in standby must not succeed: \(String(describing: power.error))")
    }

    power = runPower(.off, reads: [.success(1), .success(4)])
    check(power.error == nil, "Power-off confirms on a valid off readback")
    equal(power.writes, [0x04], "Power-off sends exactly one Set VCP 0x04")

    power = runPower(.off, reads: [.success(1)])
    if case DDCError.powerOffUnverified(let serial)? = power.error {
        equal(serial, "DEMO001", "Power-off to an unreachable display is sent but unverified")
    } else {
        check(false, "Unreachable power-off raised \(String(describing: power.error))")
    }
    equal(power.writes, [0x04], "Unreachable power-off still sent exactly one write")
    check(power.error.map(AppText.describe)?.contains("sent") == true,
          "Unverified power-off says the command was sent")

    power = runPower(.off, reads: [.success(1), .success(1), .success(1), .success(1)])
    if case DDCError.verificationFailed(_, let expected, let last)? = power.error {
        check(expected == 4 && last == 1, "Power-off still reading on is a verification failure")
    } else {
        check(false, "Power-off still reading on raised \(String(describing: power.error))")
    }

    power = runPower(.off, reads: [.failure(.unsupportedVCP(0xD6))])
    check(power.writes.isEmpty, "Unsupported VCP 0xD6 writes nothing")
    if case DDCError.unsupportedVCP? = power.error {} else {
        check(false, "Unsupported VCP 0xD6 raised \(String(describing: power.error))")
    }
    power = runPower(.off, reads: [.failure(.displayNotFound("DEMO001"))])
    check(power.writes.isEmpty, "A missing display gets no power write")
    power = runPower(.on, reads: [.failure(gone)], writeError: gone)
    if case DDCError.communication? = power.error {} else {
        check(false, "A failed power write raised \(String(describing: power.error))")
    }

    equal(DeviceHardware.child(["--hardware-ddc-power-set", "M1", "standby"]), 2,
          "Power-set accepts only on or off")
    equal(DeviceHardware.child(["--hardware-ddc-power-set", " M1", "off"]), 2,
          "A padded power-set serial is usage")
    equal(DeviceHardware.child(["--hardware-ddc-power-get", ""]), 2,
          "An empty power-get serial is usage")

    runner.output = ProcessOutput(status: 0, stdout: "\"standby\"\n", stderr: "")
    equal(try service.readPower(serial: "DEMO001"), .standby, "DDCService readPower decodes child JSON")
    equal(runner.invocations.last, ["--hardware-ddc-power-get", "DEMO001"],
          "DDCService readPower uses the power-get child flag")

    runner.output = ProcessOutput(status: 0, stdout: "verified\n", stderr: "")
    try service.setPower(serial: "DEMO001", power: .off)
    equal(runner.invocations.last, ["--hardware-ddc-power-set", "DEMO001", "off"],
          "DDCService setPower uses the power-set child flag")

    runner.output = ProcessOutput(status: 4, stdout: "", stderr: "Power-off sent to display DEMO001\n")
    do {
        try service.setPower(serial: "DEMO001", power: .off)
        check(false, "An unanswered power-off is not verified")
    } catch DDCServiceError.powerOffSent {
        check(true, "Sent with no readback is distinct from a helper timeout")
    }
    runner.output = ProcessOutput(status: 3, stdout: "", stderr: "Power-off sent to display DEMO001\n")
    do {
        try service.setPower(serial: "DEMO001", power: .off)
        check(false, "A status-3 power set throws")
    } catch DDCServiceError.unverified(let detail) {
        check(detail.contains("sent"), "A status-3 power set is unverified, not failed")
    } catch {
        check(false, "A status-3 power set threw \(error)")
    }

    runner.output = ProcessOutput(status: 0, stdout: "", stderr: "")
    do {
        try service.setPower(serial: "DEMO001", power: .on)
        check(false, "Power-on without a verified line throws")
    } catch DDCServiceError.unverified {
        check(true, "Power-on without a verified line is unverified")
    } catch {
        check(false, "Power-on without a verified line threw \(error)")
    }

    // MARK: Capabilities

    let request0 = DDC.capabilitiesRequest(offset: 0)
    equal(request0, [0x83, 0xF3, 0x00, 0x00, 0x4F], "Get Capabilities request at offset 0")
    let request32 = DDC.capabilitiesRequest(offset: 32)
    equal(Array(request32[2...3]), [0x00, 0x20], "Get Capabilities carries a big-endian offset")
    var requestChecksum: UInt8 = 0x6E ^ 0x51
    for byte in request32 {
        requestChecksum ^= byte
    }
    equal(requestChecksum, 0, "Get Capabilities checksum closes the frame")

    func capabilityReply(_ text: String, offset: Int, opcode: UInt8 = 0xE3) -> [UInt8] {
        let payload = [opcode, UInt8(offset >> 8), UInt8(offset & 0xFF)] + Array(text.utf8)
        var reply: [UInt8] = [0x6E, 0x80 | UInt8(payload.count)]
        reply.append(contentsOf: payload)
        var checksum: UInt8 = 0x50 ^ reply[0] ^ reply[1]
        for byte in payload {
            checksum ^= byte
        }
        reply.append(checksum)
        return reply
    }

    equal(DDC.parseCapabilitiesReply(capabilityReply("vcp(60(11 12))", offset: 0), offset: 0),
          .fragment("vcp(60(11 12))"), "Capabilities fragment parses")
    equal(DDC.parseCapabilitiesReply(capabilityReply("", offset: 12), offset: 12),
          .fragment(""), "Empty fragment is the end marker")
    equal(DDC.parseCapabilitiesReply(capabilityReply("abc", offset: 4), offset: 0),
          .invalid, "Wrong echoed offset is rejected")
    equal(DDC.parseCapabilitiesReply(capabilityReply("abc", offset: 0, opcode: 0xE2), offset: 0),
          .invalid, "Wrong capabilities opcode is rejected")
    var badCapabilityChecksum = capabilityReply("abc", offset: 0)
    badCapabilityChecksum[badCapabilityChecksum.count - 1] ^= 0xFF
    equal(DDC.parseCapabilitiesReply(badCapabilityChecksum, offset: 0),
          .invalid, "Bad capabilities checksum is rejected")
    equal(DDC.parseCapabilitiesReply(Array(capabilityReply("abc", offset: 0).dropLast()), offset: 0),
          .invalid, "Truncated capabilities reply is rejected")
    equal(DDC.parseCapabilitiesReply([], offset: 0), .invalid,
          "Empty capabilities reply is rejected")

    var requestedOffsets: [Int] = []
    var fragments = ["(prot(monitor)", "vcp(60(0F 11", " 12 1B)))"]
    let assembled = try DDC.assembleCapabilities { offset in
        requestedOffsets.append(offset)
        return fragments.isEmpty ? "" : fragments.removeFirst()
    }
    equal(assembled, "(prot(monitor)vcp(60(0F 11 12 1B)))",
          "Capabilities fragments reassemble across packets")
    let fragmentLengths = ["(prot(monitor)", "vcp(60(0F 11", " 12 1B)))"].map { $0.utf8.count }
    equal(requestedOffsets,
          [0, fragmentLengths[0], fragmentLengths[0] + fragmentLengths[1],
           fragmentLengths.reduce(0, +)],
          "Offsets advance by fragment length and end with an empty request")
    do {
        _ = try DDC.assembleCapabilities(maxBytes: 5) { _ in "abcdef" }
        check(false, "Capabilities over the byte bound throws")
    } catch {
        check(true, "Capabilities over the byte bound throws")
    }
    do {
        _ = try DDC.assembleCapabilities(maxPackets: 2) { _ in "a" }
        check(false, "Capabilities over the packet bound throws")
    } catch {
        check(true, "Capabilities over the packet bound throws")
    }

    return runCapabilityValueTests(passed: passed, failed: failed)
}

private func runCapabilityValueTests(passed: Int, failed: Int) -> Int {
    var passed = passed
    var failed = failed

    func check(_ condition: Bool, _ label: String) {
        if condition {
            passed += 1
        } else {
            failed += 1
            print("FAIL: \(label)")
        }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        check(actual == expected, "\(label): got \(actual), expected \(expected)")
    }

    equal(DDC.inputValues(fromCapabilities: "(prot(monitor)type(lcd)vcp(02 04 60(0F 11 12 1B) 62))"),
          [0x0F, 0x11, 0x12, 0x1B], "VCP 0x60 values parse from capabilities")
    equal(DDC.inputValues(fromCapabilities: "vcp(60(11..13))"),
          [0x11, 0x12, 0x13], "Inclusive capability ranges expand")
    equal(DDC.inputValues(fromCapabilities: "vcp(60(0f 1b 0f))"),
          [0x0F, 0x1B], "Capability values are case-insensitive and deduplicated")
    equal(DDC.inputValues(fromCapabilities: "vcp(60 62)"), nil,
          "VCP 0x60 without a value list has no supported list")
    equal(DDC.inputValues(fromCapabilities: "vcp(62(11 12))"), nil,
          "No VCP 0x60 entry falls back")
    equal(DDC.inputValues(fromCapabilities: "model(vcp(60(11)))"), nil,
          "Nested vcp text is not a top-level capability group")
    equal(DDC.inputValues(fromCapabilities: "vcp("), nil,
          "Unclosed capability group is ignored")
    equal(DDC.inputValues(fromCapabilities: "vcp(60())"), nil,
          "An empty 0x60 value list falls back")
    equal(DDC.inputValues(fromCapabilities: "vcp(60(11..10))"), nil,
          "A descending range is ignored")
    equal(DDC.inputValues(fromCapabilities: "vcp(60(1 2 1B))"),
          [0x01, 0x02, 0x1B], "Single-digit capability values parse")

    print("DDC tests: \(passed) passed, \(failed) failed")
    return failed
}

private func fakeExchange(
    read: @escaping () throws -> UInt16,
    write: @escaping (UInt8) throws -> Void
) -> DDCExchange {
    DDCExchange(readInput: read, writeInput: write)
}

private func fakeVolumeExchange(
    read: @escaping () throws -> DisplayVolume,
    write: @escaping (UInt16) throws -> Void
) -> DDCVolumeExchange {
    DDCVolumeExchange(readVolume: read, writeVolume: write)
}

private final class VolumeFakeRunner: ProcessRunning {
    var output = ProcessOutput(status: 0, stdout: "", stderr: "")
    var error: Error?
    private(set) var invocations: [[String]] = []

    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        invocations.append(arguments)
        if let error { throw error }
        return output
    }
}

private func syntheticEDID(productName: String?, serial: String?) -> [UInt8] {
    var edid = [UInt8](repeating: 0, count: 128)
    edid.replaceSubrange(0..<8, with: [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])

    var start = 54
    func put(_ text: String, tag: UInt8) {
        let bytes = Array(text.utf8.prefix(12))
        edid[start + 3] = tag
        edid.replaceSubrange((start + 5)..<(start + 5 + bytes.count), with: bytes)
        edid[start + 5 + bytes.count] = 0x0A
        start += 18
    }
    if let productName {
        put(productName, tag: 0xFC)
    }
    if let serial {
        put(serial, tag: 0xFF)
    }

    var sum: UInt8 = 0
    for index in 0..<127 {
        sum = sum &+ edid[index]
    }
    edid[127] = 0 &- sum
    return edid
}
