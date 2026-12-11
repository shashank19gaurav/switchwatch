// MouseTests.swift
// Hardware-free checks for the HID++ transport. No test opens a device or
// sends a switch: every case runs against the scripted fake backend.

import Foundation
import IOKit.hid

private final class FakeSession: HIDDeviceSession {
    let reportID: UInt8
    let featureIndex: UInt8
    var info: HostInfo?
    var setHostResult: SetHostResult = .sent
    var setHostCalls: [UInt8] = []
    var closed = false
    var hostInfoError: Error?

    init(reportID: UInt8 = 0x11, featureIndex: UInt8 = 0x07, info: HostInfo?) {
        self.reportID = reportID
        self.featureIndex = featureIndex
        self.info = info
    }

    func hostInfo() throws -> HostInfo? {
        if let error = hostInfoError { throw error }
        return info
    }

    func setCurrentHost(zeroBased: UInt8) -> SetHostResult {
        setHostCalls.append(zeroBased)
        return setHostResult
    }

    func close() { closed = true }
}

private final class FakeBackend: HIDBackend {
    var candidateList: [HIDCandidate] = []
    var sessions: [Int: FakeSession] = [:]
    var openedIndices: [Int] = []
    var openError: Error?

    func candidates() -> [HIDCandidate] { candidateList }

    func open(_ candidate: HIDCandidate) throws -> HIDDeviceSession? {
        openedIndices.append(candidate.index)
        if let error = openError { throw error }
        return sessions[candidate.index]
    }
}

private func fakeCandidate(
    _ index: Int,
    product: String = "MX Master 3",
    transport: String = "Bluetooth",
    vendorID: Int = logitechVendorID,
    productID: Int = 0xB023,
    usagePage: Int = 0x0001,
    usage: Int = 0x0002,
    serial: String? = "AA-BB-CC-DD-EE-FF",
    deviceAddress: String? = nil,
    locationID: Int? = nil
) -> HIDCandidate {
    HIDCandidate(
        index: index, product: product, transport: transport,
        vendorID: vendorID, productID: productID,
        usagePage: usagePage, usage: usage,
        serial: serial, deviceAddress: deviceAddress, locationID: locationID)
}

private extension TestReporter {
    mutating func expectFailure(_ label: String, contains: String,
                                _ body: () throws -> Void) {
        do {
            try body()
            fail("\(label): expected failure, none thrown")
        } catch let error as MouseHandoffError {
            ok(error.code == 1, "\(label): exit code 1")
            ok(error.message.contains(contains),
               "\(label): message mentions \"\(contains)\"")
        } catch {
            fail("\(label): unexpected error \(error)")
        }
    }
}

func runMouseTests() throws -> Int {
    var t = TestReporter()
    testFraming(&t)
    testReplyClassification(&t)
    testParsing(&t)
    testReplyCapture(&t)
    testDiscoveryErrors(&t)
    testIdentityAndTargeting(&t)
    testAmbiguity(&t)
    testInfoIsReadOnly(&t)
    testSwitchChannel(&t)
    testProbeControls(&t)
    testOpenErrors(&t)

    print(t.failed == 0
        ? "MouseHandoff: all \(t.passed) checks passed."
        : "MouseHandoff: \(t.failed) of \(t.passed + t.failed) checks FAILED.")
    return t.failed
}

private func testFraming(_ t: inout TestReporter) {
    let long = HIDPP.frame(reportID: 0x11, deviceIndex: 0xFF,
                           featureIndex: 0x07, function: 0x01,
                           softwareID: 0x0A, params: [0x01])
    t.ok(long?.count == 20, "long frame is 20 bytes")
    t.ok(long?[0] == 0x11 && long?[1] == 0xFF && long?[2] == 0x07
        && long?[3] == 0x1A && long?[4] == 0x01 && long?[5] == 0x00,
        "long frame header and parameter layout")
    let short = HIDPP.frame(reportID: 0x10, deviceIndex: 0xFF,
                            featureIndex: 0x04, function: 0x00,
                            softwareID: 0x0D, params: [0x18, 0x14])
    t.ok(short?.count == 7 && short?[3] == 0x0D, "short frame is 7 bytes")
    t.ok(HIDPP.frame(reportID: 0x12, deviceIndex: 0xFF, featureIndex: 0,
                     function: 0, softwareID: 0, params: []) == nil,
         "unknown report id rejected")
    t.ok(HIDPP.frame(reportID: 0x10, deviceIndex: 0xFF, featureIndex: 0,
                     function: 0, softwareID: 0,
                     params: [1, 2, 3, 4]) == nil,
         "short frame with too many parameters rejected")
}

private func testReplyClassification(_ t: inout TestReporter) {
    var report = [UInt8](repeating: 0, count: 20)
    report[0] = 0x11
    report[1] = 0xFF
    report[2] = 0x07
    report[3] = 0x0A
    report[4] = 3
    report[5] = 1
    if case .match(let params) = HIDPP.classify(
        report, deviceIndex: 0xFF, featureIndex: 0x07,
        function: 0x00, softwareID: 0x0A) {
        t.ok(params.count >= 2 && params[0] == 3 && params[1] == 1,
             "matching reply exposes parameters")
    } else {
        t.ok(false, "matching reply recognised")
    }

    var error = report
    error[2] = 0xFF
    error[3] = 0x07
    error[4] = 0x1A
    error[5] = 0x02
    if case .error(let code) = HIDPP.classify(
        error, deviceIndex: 0xFF, featureIndex: 0x07,
        function: 0x01, softwareID: 0x0A) {
        t.ok(code == 0x02, "HID++ error reply exposes error code")
    } else {
        t.ok(false, "HID++ error reply recognised")
    }

    if case .unrelated = HIDPP.classify(
        report, deviceIndex: 0xFF, featureIndex: 0x07,
        function: 0x01, softwareID: 0x0A) {
        t.ok(true, "wrong function is unrelated")
    } else {
        t.ok(false, "wrong function is unrelated")
    }

    var zeroIndex = report
    zeroIndex[1] = 0x00
    if case .match = HIDPP.classify(
        zeroIndex, deviceIndex: 0xFF, featureIndex: 0x07,
        function: 0x00, softwareID: 0x0A) {
        t.ok(true, "direct device echoing index 0 is accepted")
    } else {
        t.ok(false, "direct device echoing index 0 is accepted")
    }

    if case .short = HIDPP.classify(
        [0x11, 0xFF, 0x07, 0x0A], deviceIndex: 0xFF,
        featureIndex: 0x07, function: 0x00, softwareID: 0x0A) {
        t.ok(true, "truncated reply is rejected")
    } else {
        t.ok(false, "truncated reply is rejected")
    }
}

private func testParsing(_ t: inout TestReporter) {
    t.ok(HIDPP.featureIndex(from: [0x07, 0x00, 0x01]) == 0x07,
         "feature index parsed from IRoot reply")
    t.ok(HIDPP.featureIndex(from: [0x00, 0x00, 0x01]) == nil,
         "unsupported feature index 0 rejected")
    t.ok(HIDPP.hostInfo(from: [3, 1]) == HostInfo(hosts: 3, currentZeroBased: 1),
         "host info parsed with zero-based current channel")
    t.ok(HIDPP.hostInfo(from: [3, 1])?.currentOneBased == 2,
         "current channel is exposed one-based")
    t.ok(HIDPP.hostInfo(from: [0, 0]) == nil, "zero host count rejected")
    t.ok(HIDPP.hostInfo(from: [3, 3]) == nil, "current channel out of range rejected")
    t.ok(HIDPP.hostInfo(from: [3]) == nil, "short host info rejected")
    t.ok(HIDPP.hostInfo(from: [4, 0]) == HostInfo(hosts: 4, currentZeroBased: 0),
         "generic host counts are accepted")
    t.ok(HIDPP.hostInfo(from: [255, 254]) == HostInfo(hosts: 255, currentZeroBased: 254),
         "a byte-sized host count is accepted")
    t.ok(HIDPP.hostInfo(from: [4, 4]) == nil,
         "a current channel equal to the host count is rejected")
}

private func testReplyCapture(_ t: inout TestReporter) {
    let feature = UInt8(0x07)
    let function = UInt8(0x00)
    let software = UInt8(0x0A)
    func matching(_ value: UInt8 = 1) -> [UInt8] {
        var report = [UInt8](repeating: 0, count: 20)
        report[0] = 0x11
        report[1] = 0xFF
        report[2] = feature
        report[3] = software
        report[4] = 3
        report[5] = value
        return report
    }
    func consider(_ capture: inout ReplyCapture, _ report: [UInt8],
                  result: IOReturn = kIOReturnSuccess,
                  type: IOHIDReportType = kIOHIDReportTypeInput,
                  reportID: UInt32 = 0x11) {
        capture.consider(
            result: result, type: type, reportID: reportID, report: report,
            deviceIndex: 0xFF, featureIndex: feature,
            function: function, softwareID: software)
    }

    var unrelated = matching()
    unrelated[2] = 0x01
    var capture = ReplyCapture()
    consider(&capture, unrelated)
    t.ok(capture.reply == nil, "unrelated input report is ignored")
    consider(&capture, matching(1))
    t.ok(capture.reply != nil, "first matching reply is captured")
    consider(&capture, matching(9))
    if case .match(let params) = capture.reply {
        t.ok(params.count >= 2 && params[0] == 3 && params[1] == 1,
             "later reports cannot overwrite the first reply")
    } else {
        t.ok(false, "later reports cannot overwrite the first reply")
    }

    var error = matching()
    error[2] = 0xFF
    error[3] = feature
    error[4] = software
    error[5] = 0x02
    var errorCapture = ReplyCapture()
    consider(&errorCapture, error)
    if case .error(let code) = errorCapture.reply {
        t.ok(code == 0x02, "first HID++ error reply is captured")
    } else {
        t.ok(false, "first HID++ error reply is captured")
    }

    var failedStatus = ReplyCapture()
    consider(&failedStatus, matching(), result: kIOReturnNotPermitted)
    t.ok(failedStatus.reply == nil, "non-success callback status is ignored")

    var outputType = ReplyCapture()
    consider(&outputType, matching(), type: kIOHIDReportTypeOutput)
    t.ok(outputType.reply == nil, "non-input callback type is ignored")

    var missingID = ReplyCapture()
    consider(&missingID, Array(matching().dropFirst()))
    t.ok(missingID.reply != nil, "missing report id is normalized")
}

private func testDiscoveryErrors(_ t: inout TestReporter) {
    t.ok(summarizeProbes([.feature(0x07)]) == .found(0x07),
         "successful probe returns the feature index")
    var probed: [UInt8] = []
    let terminal = probeFeature { report in
        probed.append(report)
        return report == HIDPPReport.long.rawValue
            ? .writeFailed(kIOReturnNotPermitted) : .feature(0x07)
    }
    t.ok(terminal == .failed(kIOReturnNotPermitted),
         "terminal discovery failure is reported")
    t.ok(probed == [HIDPPReport.long.rawValue],
         "terminal discovery failure stops before the second probe")

    var nonTerminalProbed: [UInt8] = []
    let nonTerminal = probeFeature { report in
        nonTerminalProbed.append(report)
        return report == HIDPPReport.long.rawValue
            ? .writeFailed(kIOReturnUnsupported) : .feature(0x07)
    }
    t.ok(nonTerminal == .found(0x07),
         "non-terminal write failure allows the second probe to succeed")
    t.ok(nonTerminalProbed.count == 2,
         "non-terminal write failure tries both report ids")

    t.ok(summarizeProbes([.noReply, .writeFailed(kIOReturnIOError)])
            == .failed(kIOReturnIOError),
         "mixed no-reply and I/O error keeps the write error")
    t.ok(summarizeProbes([.hidppError(0x01), .hidppError(0x02)])
            == .rejected([0x01, 0x02]),
         "two HID++ rejections keep their codes")
    t.ok(summarizeProbes([.noReply, .noReply]) == .noResponse,
         "two silent probes are a no-response result")
    t.ok(summarizeProbes([.feature(0)]) == .unsupported,
         "feature index 0 is unsupported")
    t.ok(summarizeProbes([.writeFailed(kIOReturnNotPermitted), .hidppError(0x01)])
            == .failed(kIOReturnNotPermitted),
         "terminal permission failure has priority")

    let rejected = FakeBackend()
    rejected.candidateList = [fakeCandidate(0)]
    rejected.openError = HIDFeatureRejected(codes: [0x02])
    t.expectFailure("feature rejection is reported", contains: "HID++ error 0x02") {
        _ = try MouseHandoff.info(backend: rejected)
    }
    t.expectFailure("feature rejection blocks a switch",
                    contains: "No switch was attempted") {
        _ = try MouseHandoff.switchChannel(
            deviceID: "bluetooth:aabbccddeeff", channelOneBased: 1, backend: rejected)
    }

    let ioError = FakeBackend()
    ioError.candidateList = [fakeCandidate(0)]
    ioError.openError = HIDOpenError(code: kIOReturnIOError, duringRequest: true)
    t.expectFailure("discovery I/O error is reported",
                    contains: "could not send an HID++ request") {
        _ = try MouseHandoff.info(backend: ioError)
    }

    let none = FakeBackend()
    t.expectFailure("no Logitech Bluetooth device is reported",
                    contains: "No connected Bluetooth Logitech") {
        _ = try MouseHandoff.info(backend: none)
    }
}

private func testIdentityAndTargeting(_ t: inout TestReporter) {
    t.ok(isHIDPPCandidate(fakeCandidate(0)), "Logitech Bluetooth is a HID++ candidate")
    t.ok(isHIDPPCandidate(fakeCandidate(0, transport: "BluetoothLowEnergy")),
         "BluetoothLowEnergy transport is a candidate")
    t.ok(isHIDPPCandidate(fakeCandidate(0, transport: "Bluetooth Low Energy")),
         "observed live transport spelling is a candidate")
    t.ok(!isHIDPPCandidate(fakeCandidate(0, transport: "USB")),
         "USB transport is not a candidate")
    t.ok(!isHIDPPCandidate(fakeCandidate(0, vendorID: 0x0000)),
         "another vendor is not a candidate")

    let first = hidDeviceID(fakeCandidate(0))
    let second = hidDeviceID(fakeCandidate(0, usagePage: 0x0001, usage: 0x0006))
    t.equal(second, first,
            "two HID collections of one device share the stable ID")
    t.equal(first, "bluetooth:aabbccddeeff", "BT address forms the stable ID")
    t.equal(hidDeviceID(fakeCandidate(0, serial: "aa:bb:cc:dd:ee:ff")), first,
            "BT address punctuation is normalized")
    t.equal(hidDeviceID(fakeCandidate(0, serial: nil, deviceAddress: "AA-BB-CC-DD-EE-FF")),
            first, "DeviceAddress is used when SerialNumber is absent")
    t.equal(hidDeviceID(fakeCandidate(0, serial: nil, deviceAddress: nil)),
            "bluetooth:model-046d-b023",
            "a BT device without an address gets a model-scoped ID")
    t.equal(hidDeviceID(fakeCandidate(0, transport: "USB", serial: "ABC123")),
            "usb:046d-b023-abc123", "USB HID serial forms the shared USB ID")
    t.equal(hidDeviceID(fakeCandidate(0, transport: "USB", serial: nil, locationID: 0x03100000)),
            "usb:046d-b023-port:03100000", "USB HID without a serial pins its port")

    t.equal(hidCategory(fakeCandidate(0, usagePage: 1, usage: 6)), .keyboard,
            "keyboard usage maps to the keyboard category")
    t.equal(hidCategory(fakeCandidate(0, usagePage: 1, usage: 2)), .pointer,
            "pointer usage maps to the pointer category")
    t.equal(hidCategory(fakeCandidate(0, usagePage: 0x0C, usage: 1)), .bluetooth,
            "other HID usage maps to bluetooth")

    let backend = FakeBackend()
    backend.candidateList = [fakeCandidate(0)]
    backend.sessions[0] = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    do {
        let info = try MouseHandoff.info(
            deviceID: "bluetooth:aabbccddeeff", backend: backend)
        t.equal(info.hosts, 3, "exact ID info returns the host count")
        t.equal(backend.openedIndices, [0], "exact ID opens the matching candidate")
    } catch {
        t.ok(false, "exact ID info succeeds: \(error)")
    }

    let wrongID = FakeBackend()
    wrongID.candidateList = [fakeCandidate(0)]
    t.expectFailure("an unknown exact ID opens nothing",
                    contains: "No connected Bluetooth Logitech device reports") {
        _ = try MouseHandoff.info(deviceID: "bluetooth:001122334455", backend: wrongID)
    }
    t.ok(wrongID.openedIndices.isEmpty, "unknown exact ID never opens a device")
}

private func testAmbiguity(_ t: inout TestReporter) {
    // Two collections with the same persistent identity cannot be told apart
    // from two devices reporting the same serial. A write refuses before open.
    let sameSerial = FakeBackend()
    sameSerial.candidateList = [fakeCandidate(0), fakeCandidate(1)]
    sameSerial.sessions[0] = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    sameSerial.sessions[1] = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    t.expectFailure("repeated stable identity is ambiguous for a write",
                    contains: "same stable ID") {
        _ = try MouseHandoff.switchChannel(
            deviceID: "bluetooth:aabbccddeeff", channelOneBased: 1, backend: sameSerial)
    }
    t.ok(sameSerial.openedIndices.isEmpty,
         "ambiguity is rejected before opening anything")

    let twoDevices = FakeBackend()
    twoDevices.candidateList = [
        fakeCandidate(0),
        fakeCandidate(1, serial: "11-22-33-44-55-66"),
    ]
    t.expectFailure("two identities without a requested ID are refused",
                    contains: "provide an exact device ID") {
        _ = try MouseHandoff.info(backend: twoDevices)
    }
    t.ok(twoDevices.openedIndices.isEmpty,
         "two identities are rejected before opening anything")
}

private func testInfoIsReadOnly(_ t: inout TestReporter) {
    let backend = FakeBackend()
    backend.candidateList = [fakeCandidate(0)]
    let session = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    backend.sessions[0] = session
    do {
        let info = try MouseHandoff.info(
            deviceID: "bluetooth:aabbccddeeff", backend: backend)
        t.ok(info.hosts == 3 && info.currentOneBased == 2,
             "info returns the host count and one-based channel")
        t.ok(session.setHostCalls.isEmpty, "info sends zero setCurrentHost frames")
        t.ok(backend.openedIndices == [0], "info opens the exact target")
        t.ok(session.closed, "info closes the session")
    } catch {
        t.ok(false, "info succeeds with a fake target: \(error)")
    }

    let unsupported = FakeBackend()
    unsupported.candidateList = [fakeCandidate(0)]
    t.expectFailure("missing ChangeHost is reported",
                    contains: "no usable HID++ ChangeHost") {
        _ = try MouseHandoff.info(backend: unsupported)
    }
}

private func testSwitchChannel(_ t: inout TestReporter) {
    let id = "bluetooth:aabbccddeeff"

    let backend = FakeBackend()
    backend.candidateList = [fakeCandidate(0)]
    let session = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    backend.sessions[0] = session
    do {
        let outcome = try MouseHandoff.switchChannel(
            deviceID: id, channelOneBased: 1, backend: backend)
        t.equal(outcome, .sent, "a different channel is sent once")
        t.equal(session.setHostCalls, [0], "the target channel is zero-based on the wire")
        t.ok(session.closed, "switch closes the session")
    } catch {
        t.ok(false, "valid switch succeeds: \(error)")
    }

    let already = FakeBackend()
    already.candidateList = [fakeCandidate(0)]
    let alreadySession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    already.sessions[0] = alreadySession
    do {
        let outcome = try MouseHandoff.switchChannel(
            deviceID: id, channelOneBased: 1, backend: already)
        t.equal(outcome, .noOp, "the selected channel is a no-op")
        t.ok(alreadySession.setHostCalls.isEmpty, "a no-op writes nothing")
        t.ok(alreadySession.closed, "a no-op closes the session")
    } catch {
        t.ok(false, "no-op succeeds: \(error)")
    }

    let tooFewHosts = FakeBackend()
    tooFewHosts.candidateList = [fakeCandidate(0)]
    let tooFewSession = FakeSession(info: HostInfo(hosts: 2, currentZeroBased: 0))
    tooFewHosts.sessions[0] = tooFewSession
    t.expectFailure("a channel above the host count is refused",
                    contains: "channel 3 is unavailable") {
        _ = try MouseHandoff.switchChannel(
            deviceID: id, channelOneBased: 3, backend: tooFewHosts)
    }
    t.ok(tooFewSession.setHostCalls.isEmpty,
         "an out-of-range channel writes nothing")

    for channel in [0, 256] {
        let outOfRange = FakeBackend()
        outOfRange.candidateList = [fakeCandidate(0)]
        outOfRange.sessions[0] = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
        t.expectFailure("channel \(channel) is refused", contains: "outside 1 through 255") {
            _ = try MouseHandoff.switchChannel(
                deviceID: id, channelOneBased: channel, backend: outOfRange)
        }
        t.ok(outOfRange.openedIndices.isEmpty,
             "channel \(channel) is rejected before opening")
    }

    let fourHosts = FakeBackend()
    fourHosts.candidateList = [fakeCandidate(0)]
    let fourHostsSession = FakeSession(info: HostInfo(hosts: 4, currentZeroBased: 0))
    fourHosts.sessions[0] = fourHostsSession
    do {
        let outcome = try MouseHandoff.switchChannel(
            deviceID: id, channelOneBased: 4, backend: fourHosts)
        t.equal(outcome, .sent, "a generic fourth channel is accepted")
        t.equal(fourHostsSession.setHostCalls, [3],
                "the generic channel is written zero-based")
    } catch {
        t.ok(false, "a generic fourth channel switch succeeds: \(error)")
    }

    let rejected = FakeBackend()
    rejected.candidateList = [fakeCandidate(0)]
    let rejectedSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    rejectedSession.setHostResult = .rejected(0x02)
    rejected.sessions[0] = rejectedSession
    t.expectFailure("HID++ rejection is reported", contains: "rejected") {
        _ = try MouseHandoff.switchChannel(
            deviceID: id, channelOneBased: 1, backend: rejected)
    }
    t.equal(rejectedSession.setHostCalls.count, 1, "HID++ rejection is not retried")

    let writeFails = FakeBackend()
    writeFails.candidateList = [fakeCandidate(0)]
    let writeSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    writeSession.setHostResult = .writeFailed(kIOReturnError)
    writeFails.sessions[0] = writeSession
    t.expectFailure("write failure is reported truthfully",
                    contains: "No channel change was confirmed") {
        _ = try MouseHandoff.switchChannel(
            deviceID: id, channelOneBased: 1, backend: writeFails)
    }
    t.equal(writeSession.setHostCalls.count, 1, "write failure is not retried")
}

private func testProbeControls(_ t: inout TestReporter) {
    let backend = FakeBackend()
    backend.candidateList = [
        fakeCandidate(0, usagePage: 1, usage: 6),
        fakeCandidate(1),
        fakeCandidate(2, serial: "11-22-33-44-55-66"),
    ]
    let first = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    let third = FakeSession(info: HostInfo(hosts: 2, currentZeroBased: 0))
    backend.sessions[0] = first
    backend.sessions[2] = third
    let probes = MouseHandoff.controls(backend: backend)
    t.equal(probes.count, 2, "one probe per stable identity, not per collection")
    let byID = Dictionary(uniqueKeysWithValues: probes.map { ($0.deviceID, $0) })
    t.equal(byID["bluetooth:aabbccddeeff"]?.hosts, 3,
            "first device host count is read")
    t.equal(byID["bluetooth:aabbccddeeff"]?.currentOneBased, 2,
            "first device current channel is read")
    t.equal(byID["bluetooth:aabbccddeeff"]?.category, .pointer,
            "a device with a pointer collection is a pointer")
    t.equal(byID["bluetooth:112233445566"]?.hosts, 2,
            "second device is probed independently")
    t.ok(first.setHostCalls.isEmpty && third.setHostCalls.isEmpty,
         "control discovery never sends setCurrentHost")

    let failing = FakeBackend()
    failing.candidateList = [fakeCandidate(0), fakeCandidate(1, serial: "11-22-33-44-55-66")]
    failing.sessions[1] = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    let failedProbes = MouseHandoff.controls(backend: failing)
    t.equal(failedProbes.count, 2, "a failed device still yields one probe entry")
    t.equal(failedProbes.first { $0.deviceID == "bluetooth:aabbccddeeff" }?.hosts, nil,
            "the failed device has no host info")
    t.ok(failedProbes.first { $0.deviceID == "bluetooth:aabbccddeeff" }?.error != nil,
         "the failed device carries an error")
    t.equal(failedProbes.first { $0.deviceID == "bluetooth:112233445566" }?.hosts, 3,
            "a device failure does not stop the next probe")
}

private func testOpenErrors(_ t: inout TestReporter) {
    let text = describeIOKit(kIOReturnNotPermitted)
    t.ok(text.contains("kIOReturnNotPermitted"), "permission error keeps its name")
    t.ok(text.contains("Input Monitoring"), "permission error names a possible cause")
    t.ok(text.contains("does not request"), "permission error makes no escalation claim")
    let privileged = describeIOKit(kIOReturnNotPrivileged)
    t.ok(privileged.contains("does not escalate"), "privilege error is explicit")
    t.ok(isTerminalFailure(kIOReturnNotPermitted), "permission denial is terminal")
    t.ok(isTerminalFailure(kIOReturnNotPrivileged), "privilege denial is terminal")
    t.ok(isTerminalFailure(kIOReturnNoDevice), "missing device is terminal")
    t.ok(!isTerminalFailure(kIOReturnUnsupported),
         "an unsupported report id is not terminal")

    let deniedOpen = FakeBackend()
    deniedOpen.candidateList = [fakeCandidate(0)]
    deniedOpen.openError = HIDOpenError(code: kIOReturnNotPermitted,
                                        duringRequest: false)
    t.expectFailure("open permission failure is preserved",
                    contains: "kIOReturnNotPermitted") {
        _ = try MouseHandoff.info(backend: deniedOpen)
    }

    let deniedRead = FakeBackend()
    deniedRead.candidateList = [fakeCandidate(0)]
    let deniedSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    deniedSession.hostInfoError = HIDOpenError(code: kIOReturnNotPrivileged,
                                               duringRequest: true)
    deniedRead.sessions[0] = deniedSession
    t.expectFailure("getHostInfo permission failure is preserved",
                    contains: "kIOReturnNotPrivileged") {
        _ = try MouseHandoff.info(backend: deniedRead)
    }

    let rejectedRead = FakeBackend()
    rejectedRead.candidateList = [fakeCandidate(0)]
    let rejectedSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    rejectedSession.hostInfoError = HIDRequestRejected(code: 0x02)
    rejectedRead.sessions[0] = rejectedSession
    t.expectFailure("getHostInfo rejection code is reported",
                    contains: "HID++ error 0x02") {
        _ = try MouseHandoff.info(backend: rejectedRead)
    }
    t.ok(rejectedSession.setHostCalls.isEmpty,
         "info sends no setCurrentHost after a getHostInfo rejection")

    let rejectedSwitch = FakeBackend()
    rejectedSwitch.candidateList = [fakeCandidate(0)]
    let rejectedSwitchSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    rejectedSwitchSession.hostInfoError = HIDRequestRejected(code: 0x02)
    rejectedSwitch.sessions[0] = rejectedSwitchSession
    t.expectFailure("getHostInfo rejection blocks a switch",
                    contains: "No switch was attempted") {
        _ = try MouseHandoff.switchChannel(
            deviceID: "bluetooth:aabbccddeeff", channelOneBased: 1, backend: rejectedSwitch)
    }
    t.ok(rejectedSwitchSession.setHostCalls.isEmpty,
         "switch sends no setCurrentHost after a getHostInfo rejection")

    let noInfo = FakeBackend()
    noInfo.candidateList = [fakeCandidate(0)]
    let noInfoSession = FakeSession(info: nil)
    noInfo.sessions[0] = noInfoSession
    t.expectFailure("missing host info blocks a switch",
                    contains: "No switch was attempted") {
        _ = try MouseHandoff.switchChannel(
            deviceID: "bluetooth:aabbccddeeff", channelOneBased: 1, backend: noInfo)
    }
    t.ok(noInfoSession.setHostCalls.isEmpty,
         "no setCurrentHost is sent without host info")
}
