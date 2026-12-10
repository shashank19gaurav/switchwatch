// MouseTests.swift
// Hardware-free checks for the ported HID++ mouse handoff. No test opens a
// device or sends a switch: every case runs against the scripted fake backend.

import Foundation
import IOKit.hid

private final class FakeSession: HIDDeviceSession {
    let reportID: UInt8
    let featureIndex: UInt8
    var info: HostInfo?
    var setHostResult: SetHostResult = .accepted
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

private func fakeCandidate(_ index: Int, product: String = "MX Master 3",
                   transport: String = "Bluetooth",
                   vendorID: Int = logitechVendorID,
                   productID: Int = mxMaster3ProductID,
                   usagePage: Int = 0x0001, usage: Int = 0x0002) -> HIDCandidate {
    HIDCandidate(index: index, product: product, transport: transport,
                 vendorID: vendorID, productID: productID,
                 usagePage: usagePage, usage: usage)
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
    testTargeting(&t)
    testAmbiguity(&t)
    testInfoIsReadOnly(&t)
    testSwitchToWindows(&t)
    testSingleWriteBounds(&t)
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
    t.ok(HIDPP.hostInfo(from: [4, 0]) == nil, "unexpected host count rejected")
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

    var successProbed: [UInt8] = []
    let success = probeFeature { report in
        successProbed.append(report)
        return .feature(0x07)
    }
    t.ok(success == .found(0x07), "first successful probe returns found")
    t.ok(successProbed == [HIDPPReport.long.rawValue],
         "first successful probe stops immediately")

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
    t.ok(summarizeProbes([.writeFailed(kIOReturnUnsupported), .noReply])
            == .failed(kIOReturnUnsupported),
         "unsupported report id plus silence keeps the write error")

    let rejected = FakeBackend()
    rejected.candidateList = [fakeCandidate(0)]
    rejected.openError = HIDFeatureRejected(codes: [0x02])
    t.expectFailure("feature rejection is reported", contains: "HID++ error 0x02") {
        _ = try MouseHandoff.info(backend: rejected)
    }
    t.expectFailure("feature rejection blocks a switch",
                    contains: "No switch was attempted") {
        try MouseHandoff.switchToWindows(backend: rejected)
    }

    let ioError = FakeBackend()
    ioError.candidateList = [fakeCandidate(0)]
    ioError.openError = HIDOpenError(code: kIOReturnIOError, duringRequest: true)
    t.expectFailure("discovery I/O error is reported",
                    contains: "could not send an HID++ request") {
        _ = try MouseHandoff.info(backend: ioError)
    }
}

private func testTargeting(_ t: inout TestReporter) {
    t.ok(isTarget(fakeCandidate(0)), "exact B023 Bluetooth is targeted")
    t.ok(isTarget(fakeCandidate(0, transport: "BluetoothLowEnergy")),
         "BluetoothLowEnergy transport is targeted")
    t.ok(isTarget(fakeCandidate(0, transport: "Bluetooth Low Energy")),
         "observed live transport spelling is targeted")
    t.ok(isTarget(fakeCandidate(0, usagePage: 0x0001, usage: 0x0006)),
         "mouse advertising keyboard usage is still targeted")
    t.ok(!isTarget(fakeCandidate(0, transport: "USB")), "USB transport is rejected")
    t.ok(!isTarget(fakeCandidate(0, productID: 0xB034)),
         "other Logitech product id is rejected")
    t.ok(!isTarget(fakeCandidate(0, vendorID: 0x0000)),
         "other vendor id is rejected")

    let backend = FakeBackend()
    backend.candidateList = [fakeCandidate(0, transport: "USB")]
    t.expectFailure("USB-only B023 is refused",
                    contains: "not over direct Bluetooth") {
        _ = try MouseHandoff.info(backend: backend)
    }
    t.ok(backend.openedIndices.isEmpty, "no device is opened when none matches")

    let wrongPID = FakeBackend()
    wrongPID.candidateList = [fakeCandidate(0, productID: 0xB034)]
    t.expectFailure("wrong model is not targeted",
                    contains: "No connected Bluetooth MX Master 3") {
        _ = try MouseHandoff.info(backend: wrongPID)
    }
}

private func testAmbiguity(_ t: inout TestReporter) {
    let backend = FakeBackend()
    backend.candidateList = [
        fakeCandidate(0),
        fakeCandidate(1, product: "MX Master 3 (second)"),
    ]
    backend.sessions[0] = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    backend.sessions[1] = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    t.expectFailure("two matching devices rejected", contains: "refusing to guess") {
        _ = try MouseHandoff.info(backend: backend)
    }
    t.ok(backend.openedIndices.isEmpty,
         "ambiguity is rejected before opening anything")
}

private func testInfoIsReadOnly(_ t: inout TestReporter) {
    let backend = FakeBackend()
    backend.candidateList = [fakeCandidate(0)]
    let session = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    backend.sessions[0] = session
    do {
        let info = try MouseHandoff.info(backend: backend)
        t.ok(info.hosts == 3 && info.currentOneBased == 2,
             "info returns the host count and one-based channel")
        t.ok(session.setHostCalls.isEmpty, "info sends zero setCurrentHost frames")
        t.ok(backend.openedIndices == [0], "info opens the single exact target")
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

private func testSwitchToWindows(_ t: inout TestReporter) {
    let backend = FakeBackend()
    backend.candidateList = [fakeCandidate(0)]
    let session = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    backend.sessions[0] = session
    do {
        try MouseHandoff.switchToWindows(backend: backend)
        t.ok(session.setHostCalls == [0],
             "switch sends exactly one zero-based Windows channel")
        t.ok(session.closed, "switch closes the session")
    } catch {
        t.ok(false, "valid switch succeeds: \(error)")
    }

    let already = FakeBackend()
    already.candidateList = [fakeCandidate(0)]
    let alreadySession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    already.sessions[0] = alreadySession
    t.expectFailure("already on Windows is reported, not treated as sent",
                    contains: "already reports the Windows") {
        try MouseHandoff.switchToWindows(backend: already)
    }
    t.ok(alreadySession.setHostCalls.isEmpty,
         "an already-on-Windows state writes nothing")
    t.ok(alreadySession.closed, "already-on-Windows closes the session")

    let thirdChannel = FakeBackend()
    thirdChannel.candidateList = [fakeCandidate(0)]
    let thirdChannelSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 2))
    thirdChannel.sessions[0] = thirdChannelSession
    t.expectFailure("a mouse on channel 3 is refused immediately before the write",
                    contains: "must be on channel 2") {
        try MouseHandoff.switchToWindows(backend: thirdChannel)
    }
    t.ok(thirdChannelSession.setHostCalls.isEmpty,
         "channel 3 sends zero setCurrentHost frames")
    t.ok(thirdChannelSession.closed, "channel 3 closes the session")

    let noInfo = FakeBackend()
    noInfo.candidateList = [fakeCandidate(0)]
    let noInfoSession = FakeSession(info: nil)
    noInfo.sessions[0] = noInfoSession
    t.expectFailure("missing host info blocks a switch",
                    contains: "No switch was attempted") {
        try MouseHandoff.switchToWindows(backend: noInfo)
    }
    t.ok(noInfoSession.setHostCalls.isEmpty,
         "no setCurrentHost is sent without host info")
    t.ok(noInfoSession.closed, "switch closes the session after a failed read")

    let rejected = FakeBackend()
    rejected.candidateList = [fakeCandidate(0)]
    let rejectedSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    rejectedSession.setHostResult = .rejected(0x02)
    rejected.sessions[0] = rejectedSession
    t.expectFailure("HID++ rejection is reported", contains: "rejected") {
        try MouseHandoff.switchToWindows(backend: rejected)
    }
    t.ok(rejectedSession.setHostCalls.count == 1,
         "HID++ rejection is not retried")
}

private func testSingleWriteBounds(_ t: inout TestReporter) {
    let accepted = FakeBackend()
    accepted.candidateList = [fakeCandidate(0)]
    let acceptedSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    accepted.sessions[0] = acceptedSession
    do {
        try MouseHandoff.switchToWindows(backend: accepted)
        t.ok(acceptedSession.setHostCalls.count == 1,
             "an accepted write is sent exactly once")
    } catch {
        t.ok(false, "an accepted write completes: \(error)")
    }

    let writeFails = FakeBackend()
    writeFails.candidateList = [fakeCandidate(0)]
    let writeSession = FakeSession(info: HostInfo(hosts: 3, currentZeroBased: 1))
    writeSession.setHostResult = .writeFailed(kIOReturnError)
    writeFails.sessions[0] = writeSession
    t.expectFailure("write failure is reported truthfully",
                    contains: "No channel change was confirmed") {
        try MouseHandoff.switchToWindows(backend: writeFails)
    }
    t.ok(writeSession.setHostCalls.count == 1, "write failure is not retried")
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
        try MouseHandoff.switchToWindows(backend: rejectedSwitch)
    }
    t.ok(rejectedSwitchSession.setHostCalls.isEmpty,
         "switch sends no setCurrentHost after a getHostInfo rejection")
}
