import Foundation

private struct FakeError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) {
        self.description = description
    }
}

private struct LocalizedFakeError: LocalizedError, CustomStringConvertible {
    var errorDescription: String? { "localized description" }
    var description: String { "custom description" }
}

// MARK: - Fixtures

private func makePeripherals(mouse: PeripheralID? = nil) -> PeripheralsConfig {
    PeripheralsConfig(
        keyboard: PeripheralID(vendorID: 0x1234, productID: 0x0001),
        mouse: mouse ?? PeripheralID(vendorID: 0x046D, productID: 0xB023),
        webcam: PeripheralID(vendorID: 0x5678, productID: 0x0002))
}

private func makeConfig(
    monitor1Windows: Int? = 17,
    monitor2Windows: Int? = 27,
    mouse: PeripheralID? = nil
) -> Config {
    Config(
        displays: [
            DisplayConfig(
                role: .monitor1,
                name: "Monitor 1",
                serial: "M1-SERIAL",
                macInput: 27,
                windowsInput: monitor1Windows),
            DisplayConfig(
                role: .monitor2,
                name: "Monitor 2",
                serial: "M2-SERIAL",
                macInput: 17,
                windowsInput: monitor2Windows),
        ],
        peripherals: makePeripherals(mouse: mouse))
}

private func decodeConfig(_ json: String) throws -> Config {
    try JSONDecoder().decode(Config.self, from: Data(json.utf8))
}

private func makeDisplay(_ serial: String, _ name: String) -> Display {
    Display(serial: serial, name: name)
}

// MARK: - Config tests

private func testConfig(_ t: AppTestRunner) throws {
    t.equal(AppText.describe(LocalizedFakeError()), "localized description",
            "LocalizedError descriptions are preferred for presentation")

    let validJSON = """
    {
      "displays": [
        {"role": "monitor1", "name": "Left", "serial": "LEFT123", "macInput": 27, "windowsInput": 17},
        {"role": "monitor2", "name": "Right", "serial": "RIGHT456", "macInput": 17, "windowsInput": 27}
      ],
      "peripherals": {
        "keyboard": {"vendorID": 1, "productID": 2},
        "mouse": {"vendorID": 1133, "productID": 45091},
        "webcam": {"vendorID": 3, "productID": 4}
      }
    }
    """

    let config = try decodeConfig(validJSON)
    try ConfigLoader.validate(config)
    t.equal(config.displays.count, 2, "config has two displays")
    t.equal(config.display(.monitor1)?.serial, "LEFT123", "monitor 1 is selected by role, not order")
    t.equal(config.display(.monitor2)?.windowsSource?.title, "USB-C", "monitor 2 Windows input decodes")
    t.ok(config.combinedReady, "combined command is ready with both Windows inputs and the MX mouse")

    do {
        let duplicate = try decodeConfig(validJSON.replacingOccurrences(of: "RIGHT456", with: "LEFT123"))
        try ConfigLoader.validate(duplicate)
        t.ok(false, "duplicate display serial accepted")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("share the serial"), "duplicate display serial rejected")
    } catch {
        t.ok(false, "duplicate serial threw unexpected \(error)")
    }

    do {
        let nulSerial = try decodeConfig(validJSON.replacingOccurrences(of: "LEFT123", with: #"LEFT\u0000123"#))
        try ConfigLoader.validate(nulSerial)
        t.ok(false, "serial with an embedded NUL accepted")
    } catch let issue as ConfigIssue {
        t.equal(issue, .serialContainsNUL(.monitor1), "config rejects a serial with an embedded NUL")
    }

    do {
        let badInput = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"macInput\": 27",
            with: "\"macInput\": 99"))
        try ConfigLoader.validate(badInput)
        t.ok(false, "unknown VCP input accepted")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("not USB-C"), "unknown VCP input rejected")
    } catch {
        t.ok(false, "bad input threw unexpected \(error)")
    }

    do {
        let badMonitor1Port = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"windowsInput\": 17",
            with: "\"windowsInput\": 27"))
        try ConfigLoader.validate(badMonitor1Port)
        t.ok(false, "Monitor 1 accepted the Monitor 2 USB-C port")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("monitor1.windowsInput"),
             "Monitor 1 Windows input is limited to unset, HDMI 1 or HDMI 2")
    } catch {
        t.ok(false, "bad Monitor 1 port threw unexpected \(error)")
    }

    do {
        let badMonitor2Port = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"windowsInput\": 27",
            with: "\"windowsInput\": 17"))
        try ConfigLoader.validate(badMonitor2Port)
        t.ok(false, "Monitor 2 accepted an HDMI port")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("monitor2.windowsInput"),
             "Monitor 2 Windows input is limited to unset or USB-C")
    } catch {
        t.ok(false, "bad Monitor 2 port threw unexpected \(error)")
    }

    do {
        let missingDisplay = try decodeConfig("""
        {"displays": [{"role": "monitor1", "name": "Left", "serial": "LEFT123", "macInput": 27, "windowsInput": 17}],
         "peripherals": {"keyboard": {"vendorID": 1, "productID": 2},
                         "mouse": {"vendorID": 3, "productID": 4},
                         "webcam": {"vendorID": 5, "productID": 6}}}
        """)
        try ConfigLoader.validate(missingDisplay)
        t.ok(false, "one-display config accepted")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("exactly two"), "one-display config rejected")
    } catch {
        t.ok(false, "missing display threw unexpected \(error)")
    }

    do {
        let placeholder = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"vendorID\": 1, \"productID\": 2",
            with: "\"vendorID\": 0, \"productID\": 2"))
        try ConfigLoader.validate(placeholder)
        t.ok(placeholder.peripherals.byRole[.keyboard] == nil,
             "an unusable keyboard ID is filtered out of the role map")
        t.ok(placeholder.peripherals.roleIssues[.keyboard]?.contains("replace the sample placeholders") == true,
             "an unusable keyboard keeps a visible role-level issue")
        t.equal(placeholder.peripherals.roleIssues.count, 1,
                "only the unusable role is reported")
        t.ok(placeholder.combinedReady,
             "displays and the valid mouse stay usable with a bad keyboard role")
    } catch {
        t.ok(false, "placeholder peripheral threw unexpected \(error)")
    }

    do {
        let padded = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"serial\": \"RIGHT456\"",
            with: "\"serial\": \" LEFT123 \""))
        try ConfigLoader.validate(padded)
        t.ok(false, "a padded alias of another display serial was accepted")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("leading or trailing whitespace"),
             "a padded serial is rejected instead of aliasing another display")
    } catch {
        t.ok(false, "padded serial threw unexpected \(error)")
    }

    do {
        let malformedRole = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"keyboard\": {\"vendorID\": 1, \"productID\": 2}",
            with: "\"keyboard\": {\"vendorID\": \"perixx\"}"))
        try ConfigLoader.validate(malformedRole)
        t.ok(malformedRole.peripherals.byRole[.keyboard] == nil,
             "a malformed keyboard decodes to no usable ID")
        t.ok(malformedRole.peripherals.roleIssues[.keyboard]?.contains("missing or malformed") == true,
             "a malformed keyboard is a visible role-level issue")
        t.equal(malformedRole.peripherals.byRole.count, 2,
                "a malformed keyboard leaves the mouse and webcam roles usable")
        t.ok(malformedRole.combinedReady,
             "a malformed keyboard does not disable the combined command")
    } catch {
        t.ok(false, "malformed peripheral role threw unexpected \(error)")
    }

    do {
        let badWebcam = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"vendorID\": 3, \"productID\": 4",
            with: "\"vendorID\": 70000, \"productID\": 4"))
        try ConfigLoader.validate(badWebcam)
        t.ok(badWebcam.peripherals.byRole[.webcam] == nil,
             "an out-of-range webcam ID is filtered")
        t.ok(badWebcam.peripherals.roleIssues[.webcam]?.contains("1 through 65535") == true,
             "an out-of-range webcam is a visible role-level issue")
        t.ok(badWebcam.peripherals.byRole[.keyboard] != nil
            && badWebcam.peripherals.byRole[.mouse] != nil,
            "other peripheral roles remain usable")
    } catch {
        t.ok(false, "out-of-range peripheral threw unexpected \(error)")
    }

    do {
        let noPeripherals = try decodeConfig("""
        {"displays": [
          {"role": "monitor1", "name": "Left", "serial": "LEFT123", "macInput": 27, "windowsInput": 17},
          {"role": "monitor2", "name": "Right", "serial": "RIGHT456", "macInput": 17, "windowsInput": 27}
        ]}
        """)
        try ConfigLoader.validate(noPeripherals)
        t.equal(noPeripherals.peripherals.roleIssues.count, 3,
                "a missing peripherals block reports one issue per role")
        t.ok(noPeripherals.peripherals.byRole.isEmpty,
             "a missing peripherals block configures no roles")
        t.equal(noPeripherals.display(.monitor1)?.serial, "LEFT123",
                "displays stay usable without peripheral settings")
    } catch {
        t.ok(false, "missing peripherals threw unexpected \(error)")
    }

    do {
        let badMouse = try decodeConfig(validJSON.replacingOccurrences(
            of: "\"mouse\": {\"vendorID\": 1133, \"productID\": 45091}",
            with: "\"mouse\": {\"vendorID\": 0, \"productID\": 0}"))
        try ConfigLoader.validate(badMouse)
        t.ok(!badMouse.combinedReady,
             "an unusable mouse role blocks the combined command")
        t.ok(badMouse.combinedBlockers.contains { $0.contains("046D:B023") },
             "the blocked combined command names the fixed mouse target")
    } catch {
        t.ok(false, "bad mouse role threw unexpected \(error)")
    }

    let unknownPort = try decodeConfig(validJSON.replacingOccurrences(
        of: "\"windowsInput\": 17",
        with: "\"windowsInput\": null"))
    try ConfigLoader.validate(unknownPort)
    t.equal(unknownPort.display(.monitor1)?.windowsInput, nil, "Monitor 1 Windows input may be unknown")
    t.equal(unknownPort.combinedBlockers.count, 1, "unknown Monitor 1 port has one blocker")
    t.ok(!unknownPort.combinedReady, "combined command is not ready without the Monitor 1 port")

    let otherMouse = try decodeConfig(validJSON.replacingOccurrences(
        of: "\"vendorID\": 1133, \"productID\": 45091",
        with: "\"vendorID\": 1, \"productID\": 2"))
    try ConfigLoader.validate(otherMouse)
    t.ok(!otherMouse.combinedReady, "a non-MX mouse blocks the combined command")
    t.ok(otherMouse.combinedBlockers.contains { $0.contains("046D:B023") },
         "non-MX mouse blocker names the fixed HID++ target")

    do {
        _ = try ConfigLoader.load(from: URL(fileURLWithPath: "/nonexistent-desk-handoff/config.json"))
        t.ok(false, "missing config loaded")
    } catch {
        t.ok(AppText.describe(error).contains("No config"), "missing config explains the sample")
    }

    let malformedURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("desk-handoff-malformed-\(UUID().uuidString).json")
    try Data("{".utf8).write(to: malformedURL)
    defer { try? FileManager.default.removeItem(at: malformedURL) }
    do {
        _ = try ConfigLoader.load(from: malformedURL)
        t.ok(false, "malformed config loaded")
    } catch {
        t.ok(AppText.describe(error).contains("not valid JSON"), "malformed config is rejected")
    }

    let sample = try decodeConfig(sampleConfigJSON())
    try ConfigLoader.validate(sample)
    t.equal(sample.display(.monitor1)?.windowsInput, nil, "sample leaves the Monitor 1 Windows port unset")
    t.ok((sample.display(.monitor1)?.serial ?? "").contains("PLACEHOLDER"), "sample serials are placeholders")
    t.equal(sample.peripherals.roleIssues.count, 2,
            "sample keyboard and webcam placeholders are role-level issues")
    t.ok(sample.peripherals.byRole[.mouse] != nil, "sample keeps the MX mouse role usable")
    t.ok(!sample.combinedReady, "sample combined command stays blocked without the Monitor 1 port")
    if Bundle.main.bundleURL.pathExtension == "app" {
        t.ok(Bundle.main.url(forResource: "config.sample", withExtension: "json") != nil,
             "the app bundle ships config.sample.json as a resource")
    }
}

/// The sample ships in Contents/Resources so `--run-tests` works when the
/// bundle runs outside the checkout. Standalone swiftc builds fall back to the
/// checkout or DESK_HANDOFF_ROOT.
private func sampleConfigJSON() throws -> String {
    let root = ProcessInfo.processInfo.environment["DESK_HANDOFF_ROOT"]
        ?? FileManager.default.currentDirectoryPath
    let url = Bundle.main.url(forResource: "config.sample", withExtension: "json")
        ?? URL(fileURLWithPath: root).appendingPathComponent("config.sample.json")
    return String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

// MARK: - Workflow tests

private final class WorkflowFake {
    var displays: [Display]
    var scanError: Error?
    var setFailures = Set<String>()
    var mouseHosts = 3
    var mouseCurrent = 2
    var mouseInfoError: Error?
    var mouseSwitchError: Error?
    var calls: [String] = []
    var setCounts: [String: Int] = [:]
    var mouseInfoCalls = 0
    var mouseSwitches = 0

    init(displays: [Display]) {
        self.displays = displays
    }

    var setCalls: [String] {
        calls.filter { $0.hasPrefix("set ") }
    }

    func hardware() -> HandoffHardware {
        HandoffHardware(
            displays: {
                self.calls.append("scan")
                if let error = self.scanError { throw error }
                return self.displays
            },
            setInput: { serial, input in
                self.calls.append("set \(serial) \(input)")
                self.setCounts[serial, default: 0] += 1
                if self.setFailures.contains(serial) {
                    throw FakeError("set failed")
                }
            },
            mouseInfo: {
                self.calls.append("mouse-info")
                self.mouseInfoCalls += 1
                if let error = self.mouseInfoError { throw error }
                return HostInfo(hosts: self.mouseHosts, currentZeroBased: self.mouseCurrent - 1)
            },
            mouseSwitch: {
                self.calls.append("mouse-switch")
                self.mouseSwitches += 1
                if let error = self.mouseSwitchError { throw error }
            })
    }
}

private func testWorkflow(_ t: AppTestRunner) {
    let displays = [
        makeDisplay("M2-SERIAL", "Monitor 2"),
        makeDisplay("M1-SERIAL", "Monitor 1"),
    ]

    t.equal(HandoffWorkflow.macMouseChannel, 2, "preflight requires Mac Easy-Switch channel 2")
    t.equal(HandoffWorkflow.macMouseChannel, MouseHandoff.macChannelOneBased,
            "preflight and the HID++ child share the Mac channel constant")

    let both = WorkflowFake(displays: displays)
    let bothReport = HandoffWorkflow(config: makeConfig(), hardware: both.hardware()).runCombined()
    t.ok(bothReport.mouseCommandSent, "combined sends the mouse command")
    t.ok(!bothReport.failed, "combined success is not a failure")
    t.equal(both.setCalls, ["set M2-SERIAL 27", "set M1-SERIAL 17"], "writes monitor 2, then monitor 1")
    t.equal(both.setCounts["M1-SERIAL"] ?? 0, 1, "monitor 1 gets one DDC setInput call")
    t.equal(both.setCounts["M2-SERIAL"] ?? 0, 1, "monitor 2 gets one DDC setInput call")
    t.equal(both.mouseInfoCalls, 1, "mouse is checked read-only before the write batch")
    t.equal(both.mouseSwitches, 1, "mouse host change is sent once")
    let firstSet = both.calls.firstIndex { $0.hasPrefix("set ") } ?? -1
    let infoCall = both.calls.firstIndex(of: "mouse-info") ?? -1
    let lastSet = both.calls.lastIndex { $0.hasPrefix("set ") } ?? -1
    let mouseCall = both.calls.firstIndex(of: "mouse-switch") ?? -1
    t.ok(infoCall >= 0 && infoCall < firstSet, "mouse check precedes the first screen write")
    t.ok(mouseCall > lastSet, "mouse host change comes after both displays")

    let verify2 = WorkflowFake(displays: displays)
    verify2.setFailures = ["M2-SERIAL"]
    let verify2Report = HandoffWorkflow(config: makeConfig(), hardware: verify2.hardware()).runCombined()
    t.ok(verify2Report.failed, "a DDC failure on monitor 2 stops the batch")
    t.equal(verify2.setCalls, ["set M2-SERIAL 27"], "monitor 1 is untouched after monitor 2 fails")
    t.equal(verify2.setCounts["M2-SERIAL"] ?? 0, 1, "failed monitor 2 is not retried")
    t.ok(verify2Report.steps.contains { $0.status == .failed }, "failed step is reported")
    t.equal(verify2.mouseSwitches, 0, "no mouse command after a display failure")

    let verify1 = WorkflowFake(displays: displays)
    verify1.setFailures = ["M1-SERIAL"]
    let verify1Report = HandoffWorkflow(config: makeConfig(), hardware: verify1.hardware()).runCombined()
    t.ok(verify1Report.failed, "a DDC failure on monitor 1 stops the batch")
    t.equal(verify1.mouseSwitches, 0, "no mouse command after monitor 1 fails")
    t.equal(verify1.setCounts["M1-SERIAL"] ?? 0, 1, "monitor 1 is attempted once")

    let wrongChannel = WorkflowFake(displays: displays)
    wrongChannel.mouseCurrent = 1
    let wrongChannelReport = HandoffWorkflow(config: makeConfig(), hardware: wrongChannel.hardware()).runCombined()
    t.ok(wrongChannelReport.failed, "a mouse not on the Mac channel fails preflight")
    t.ok(wrongChannelReport.steps.contains { $0.detail.contains("Easy-Switch channel 1") },
         "wrong mouse channel is named")
    t.ok(wrongChannel.setCalls.isEmpty, "no writes when the mouse is on the wrong channel")
    t.equal(wrongChannel.mouseSwitches, 0, "no mouse host change when preflight fails")

    let thirdChannel = WorkflowFake(displays: displays)
    thirdChannel.mouseCurrent = 3
    let thirdChannelReport = HandoffWorkflow(config: makeConfig(), hardware: thirdChannel.hardware()).runCombined()
    t.ok(thirdChannelReport.failed, "a mouse on channel 3 fails preflight")
    t.ok(thirdChannelReport.steps.contains { $0.detail.contains("Easy-Switch channel 3") },
         "channel 3 is named")
    t.ok(thirdChannel.setCalls.isEmpty, "no display writes when the mouse is on channel 3")
    t.equal(thirdChannel.mouseSwitches, 0, "no mouse host change when the mouse is on channel 3")

    let shortHosts = WorkflowFake(displays: displays)
    shortHosts.mouseHosts = 1
    let shortHostsReport = HandoffWorkflow(config: makeConfig(), hardware: shortHosts.hardware()).runCombined()
    t.ok(shortHostsReport.failed, "a mouse without a Mac/Windows channel pair fails preflight")
    t.ok(shortHosts.setCalls.isEmpty, "no writes when the mouse lacks the destination channel")

    let infoFailure = WorkflowFake(displays: displays)
    infoFailure.mouseInfoError = FakeError("HID read denied")
    let infoFailureReport = HandoffWorkflow(config: makeConfig(), hardware: infoFailure.hardware()).runCombined()
    t.ok(infoFailureReport.failed, "a failed read-only mouse check fails preflight")
    t.ok(infoFailure.setCalls.isEmpty, "no writes when the mouse check fails")

    let scanFailure = WorkflowFake(displays: displays)
    scanFailure.scanError = FakeError("display scan failed")
    let scanFailureReport = HandoffWorkflow(config: makeConfig(), hardware: scanFailure.hardware()).runCombined()
    t.ok(scanFailureReport.failed, "unreadable display fails preflight")
    t.ok(scanFailure.setCalls.isEmpty, "no writes when the display scan fails")
    t.equal(scanFailure.mouseInfoCalls, 0, "mouse check is skipped when displays cannot be scanned")

    let ambiguous = WorkflowFake(displays: displays + [makeDisplay("M2-SERIAL", "Duplicate")])
    let ambiguousReport = HandoffWorkflow(config: makeConfig(), hardware: ambiguous.hardware()).runCombined()
    t.ok(ambiguousReport.failed, "ambiguous serial fails preflight")
    t.ok(ambiguous.setCalls.isEmpty, "no writes when a serial is ambiguous")

    let missing = WorkflowFake(displays: [makeDisplay("M2-SERIAL", "Monitor 2")])
    let missingReport = HandoffWorkflow(config: makeConfig(), hardware: missing.hardware()).runCombined()
    t.ok(missingReport.failed, "a missing display fails preflight")
    t.ok(missing.setCalls.isEmpty, "no writes when a display is missing")

    let missingPort = WorkflowFake(displays: displays)
    let missingPortReport = HandoffWorkflow(
        config: makeConfig(monitor1Windows: nil),
        hardware: missingPort.hardware()).runCombined()
    t.ok(missingPortReport.failed, "unknown Monitor 1 Windows port blocks the combined command")
    t.ok(missingPort.calls.isEmpty, "nothing is scanned or written without a port")

    let otherMouse = WorkflowFake(displays: displays)
    let otherMouseReport = HandoffWorkflow(
        config: makeConfig(mouse: PeripheralID(vendorID: 1, productID: 2)),
        hardware: otherMouse.hardware()).runCombined()
    t.ok(otherMouseReport.failed, "a non-MX mouse blocks the combined command")
    t.ok(otherMouse.calls.isEmpty, "nothing is scanned or written for a non-MX mouse")

    let mouseFailure = WorkflowFake(displays: displays)
    mouseFailure.mouseSwitchError = FakeError("usb helper failed")
    let mouseFailureReport = HandoffWorkflow(config: makeConfig(), hardware: mouseFailure.hardware()).runCombined()
    t.equal(mouseFailure.mouseSwitches, 1, "failed mouse command is still attempted once")
    t.ok(!mouseFailureReport.mouseCommandSent, "failed mouse command is not reported as sent")
    t.ok(mouseFailureReport.failed, "failed mouse command fails the report")

    let perDisplay = WorkflowFake(displays: displays)
    let perDisplayReport = HandoffWorkflow(
        config: makeConfig(monitor1Windows: nil),
        hardware: perDisplay.hardware()).setInput(role: .monitor1, source: .hdmi1)
    t.ok(!perDisplayReport.failed, "per-display selection does not need the combined port")
    t.equal(perDisplay.setCalls, ["set M1-SERIAL 17"], "per-display writes the chosen input")
    t.equal(perDisplay.mouseInfoCalls, 0, "per-display never checks the mouse")
    t.equal(perDisplay.mouseSwitches, 0, "per-display never sends the mouse command")

    let perDisplayFailure = WorkflowFake(displays: displays)
    perDisplayFailure.setFailures = ["M2-SERIAL"]
    let perDisplayFailureReport = HandoffWorkflow(
        config: makeConfig(),
        hardware: perDisplayFailure.hardware()).setInput(role: .monitor2, source: .usbC)
    t.ok(perDisplayFailureReport.failed, "per-display DDC failure is reported")
    t.equal(perDisplayFailure.setCounts["M2-SERIAL"] ?? 0, 1, "per-display does not retry")
}

// MARK: - Reporting tests

private func testReporting(_ t: AppTestRunner) {
    var report = HandoffReport()
    report.mouseCommandSent = true
    report.steps = [
        HandoffReport.Step(title: "Mouse host switch", status: .ok, detail: "Command sent once."),
    ]
    let updated = HandoffReporting.appendingUnconfirmedDeparture(to: report, timeout: 12)
    t.equal(updated.steps.count, 2, "an unconfirmed departure is appended to the handoff report")
    t.equal(updated.steps.last?.status, .unverified, "the departure timeout is shown as unverified")
    t.equal(updated.steps.last?.detail, "Mouse departure was not confirmed within 12 seconds.",
            "the departure timeout text is visible without notifications")
    t.equal(HandoffReporting.appendingUnconfirmedDeparture(to: updated, timeout: 12).steps.count, 2,
            "the departure timeout is recorded once")
    t.ok(updated.summary.contains("Mouse departure"),
         "the report summary surfaces the departure timeout")
}

// MARK: - Monitor engine tests

private func makeTiming(
    startup: TimeInterval = 0,
    confirm: TimeInterval = 2,
    departure: TimeInterval = 12,
    reconnect: TimeInterval = 4,
    settle: TimeInterval = 3
) -> MonitorTiming {
    var timing = MonitorTiming()
    timing.startupGrace = startup
    timing.absenceConfirm = confirm
    timing.departureTimeout = departure
    timing.reconnectGrace = reconnect
    timing.failureSettle = settle
    return timing
}

private func testMonitor(_ t: AppTestRunner) {
    let roles: [PeripheralRole] = [.keyboard, .mouse, .webcam]
    let base = Date(timeIntervalSinceReferenceDate: 1_000_000)

    func names(_ present: PeripheralRole...) -> [PeripheralRole: String] {
        var result: [PeripheralRole: String] = [:]
        for role in present {
            result[role] = "\(role.rawValue) name"
        }
        return result
    }

    func isWebcamAlert(_ effect: MonitorEffect) -> Bool {
        if case .notifyMissing(.webcam, _) = effect { return true }
        return false
    }

    func isKeyboardAlert(_ effect: MonitorEffect) -> Bool {
        if case .notifyMissing(.keyboard, _) = effect { return true }
        return false
    }

    var startup = MonitorEngine(roles: roles, timing: makeTiming(startup: 5), start: base)
    t.equal(startup.icon, .starting, "starts in the startup grace state")
    var effects = startup.scanSucceeded([:], at: base.addingTimeInterval(0.5))
    t.ok(effects.isEmpty, "startup grace suppresses missing alerts")
    effects = startup.scanSucceeded([:], at: base.addingTimeInterval(5.5))
    t.equal(effects.count, 3, "startup grace end alerts once per missing device")
    t.equal(startup.icon, .missing, "startup grace end shows the missing icon")
    t.ok(startup.tick(at: base.addingTimeInterval(6)).isEmpty, "missing alerts do not repeat")

    var absence = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = absence.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    effects = absence.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1))
    t.ok(effects.isEmpty, "absence under two seconds does not alert")
    effects = absence.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(2.5))
    t.ok(effects.isEmpty, "confirmed absence needs the full two seconds")
    effects = absence.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(3.1))
    t.equal(effects, [.notifyMissing(.webcam, "webcam name")], "stable absence alerts once")
    t.ok(absence.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(4)).isEmpty,
         "a second scan of the same missing device stays quiet")
    _ = absence.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(5))
    _ = absence.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(7.1))
    _ = absence.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(8))
    effects = absence.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(10.1))
    t.equal(effects, [.notifyMissing(.webcam, "webcam name")], "a stable reconnect rearms the missing alert")

    var blip = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = blip.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = blip.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1))
    effects = blip.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(3.1))
    t.equal(effects.count, 1, "initial stable absence alerts")
    _ = blip.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(4))
    _ = blip.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(5))
    effects = blip.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(7.1))
    t.ok(effects.isEmpty, "a one-sample reconnect does not rearm the alert")
    _ = blip.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(8))
    _ = blip.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(10.1))
    _ = blip.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(11))
    effects = blip.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(13.1))
    t.equal(effects.count, 1, "a stable reconnect rearms the alert again")

    var failedBetween = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = failedBetween.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    t.ok(failedBetween.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1)).isEmpty,
         "first absent sample does not alert")
    t.ok(failedBetween.scanFailed("blip", at: base.addingTimeInterval(2)).isEmpty,
         "a failed scan between absence samples does not alert")
    effects = failedBetween.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(3.1))
    t.equal(effects, [.notifyMissing(.webcam, "webcam name")],
            "a failed scan between absence samples neither clears nor resets the absence")

    var scanError = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = scanError.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    t.ok(scanError.scanFailed("registry read failed", at: base.addingTimeInterval(1)).isEmpty,
         "a failed scan does not alert")
    t.ok(scanError.scanFailed("registry read failed", at: base.addingTimeInterval(10)).isEmpty,
         "a failed scan supplies no presence evidence")
    t.equal(scanError.icon, .scanError, "a failed scan shows the scan-error icon")
    t.ok(scanError.scanSucceeded([:], at: base.addingTimeInterval(11)).isEmpty,
         "empty scan after an error has its own confirmation window")
    effects = scanError.scanSucceeded([:], at: base.addingTimeInterval(13.1))
    t.equal(effects.count, 3, "an empty scan is distinct from a scan error")

    // Required fast KVM leave-and-return: keyboard comes back while the
    // handoff command is still running, its return is remembered into the
    // away state, and the still-missing webcam alerts once at grace end.
    var fast = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = fast.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = fast.beginSwitch(at: base.addingTimeInterval(0.2))
    t.ok(fast.scanSucceeded(names(.mouse), at: base.addingTimeInterval(1)).isEmpty,
         "switching suppresses the disappearing keyboard and webcam")
    t.ok(fast.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1.5)).isEmpty,
         "keyboard return while switching does not alert")
    _ = fast.switchSucceeded(at: base.addingTimeInterval(2))
    t.equal(fast.icon, .awaiting, "successful batch waits for mouse departure")
    t.ok(fast.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(3)).isEmpty,
         "mouse departure enters away without alerts")
    t.equal(fast.icon, .away, "away icon is shown")
    t.ok(fast.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(5)).isEmpty,
         "webcam stays quiet during reconnect grace")
    t.ok(fast.tick(at: base.addingTimeInterval(6.9)).isEmpty, "grace has not expired yet")
    t.ok(fast.tick(at: base.addingTimeInterval(7)).isEmpty,
         "grace expiry alone does not alert from stale presence")
    effects = fast.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(7.1))
    let webcamAlerts = effects.filter(isWebcamAlert)
    t.equal(webcamAlerts.count, 1, "webcam alerts exactly once when grace ends after the fast KVM return")
    t.equal(effects.filter(isKeyboardAlert).count, 0, "the returned keyboard never alerts")
    t.equal(fast.icon, .missing, "grace end returns to monitoring with missing devices")
    t.ok(fast.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(8)).isEmpty,
         "the webcam alert does not repeat")

    var settle = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = settle.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = settle.beginSwitch(at: base.addingTimeInterval(0.5))
    _ = settle.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1))
    _ = settle.switchFailed(at: base.addingTimeInterval(1.5))
    t.ok(settle.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(3)).isEmpty,
         "failure settle suppresses alerts")
    t.ok(settle.tick(at: base.addingTimeInterval(4.5)).isEmpty,
         "settle expiry alone does not alert from stale presence")
    effects = settle.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(4.6))
    t.equal(effects, [.notifyMissing(.webcam, "webcam name")],
            "after settle, the next successful scan alerts the missing webcam")

    var timeout = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = timeout.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = timeout.beginSwitch(at: base.addingTimeInterval(0.5))
    _ = timeout.scanSucceeded(names(.mouse, .webcam), at: base.addingTimeInterval(1))
    _ = timeout.switchSucceeded(at: base.addingTimeInterval(2))
    effects = timeout.tick(at: base.addingTimeInterval(14))
    t.ok(effects.contains(.notifyUnconfirmedHandoff), "a mouse that stays connected reports an unconfirmed handoff")
    t.equal(effects.filter(isKeyboardAlert).count, 0,
            "the timer does not alert from stale presence")
    effects = timeout.scanSucceeded(names(.mouse, .webcam), at: base.addingTimeInterval(14.1))
    t.equal(effects.filter(isKeyboardAlert).count, 1,
            "rearming alerts the device missing since the switch on the next scan")

    var blindTimeout = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = blindTimeout.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = blindTimeout.beginSwitch(at: base.addingTimeInterval(0.5))
    _ = blindTimeout.switchSucceeded(at: base.addingTimeInterval(1))
    t.ok(blindTimeout.scanFailed("blip", at: base.addingTimeInterval(2)).isEmpty,
         "a failed scan while awaiting does not alert")
    effects = blindTimeout.tick(at: base.addingTimeInterval(13))
    t.ok(effects.contains(.notifyUnconfirmedHandoff),
         "unconfirmed handoff is reported even when scans fail")

    var manual = MonitorEngine(roles: roles, timing: makeTiming(), start: base)
    _ = manual.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = manual.beginSwitch(at: base.addingTimeInterval(0.5))
    _ = manual.switchSucceeded(at: base.addingTimeInterval(1))
    _ = manual.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(2))
    _ = manual.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(4))
    t.ok(manual.resumeMonitoring(at: base.addingTimeInterval(5)).isEmpty,
         "manual resume does not alert from the last scan")
    t.equal(manual.phase, .onMac, "manual resume returns to monitoring")
    effects = manual.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(5.1))
    t.equal(effects.filter(isWebcamAlert).count, 1,
            "the next scan after manual resume alerts a still-missing webcam")
}

// MARK: - Gate tests

private func testGating(_ t: AppTestRunner) {
    let config = makeConfig()
    t.ok(HandoffGate.blockers(busy: false, configError: nil, config: config, phase: .onMac).isEmpty,
         "monitoring on the Mac allows a handoff")
    t.ok(!HandoffGate.blockers(busy: true, configError: nil, config: config, phase: .onMac).isEmpty,
         "busy blocks a second handoff")
    t.ok(!HandoffGate.blockers(busy: false, configError: nil, config: makeConfig(monitor1Windows: nil), phase: .onMac).isEmpty,
         "an unknown Monitor 1 port blocks the shared action")
    t.ok(!HandoffGate.blockers(busy: false, configError: nil,
                               config: makeConfig(mouse: PeripheralID(vendorID: 1, productID: 2)),
                               phase: .onMac).isEmpty,
         "a non-MX mouse blocks the shared action")
    t.ok(!HandoffGate.blockers(busy: false, configError: nil, config: config, phase: .away(graceUntil: nil)).isEmpty,
         "away blocks the shared action")
    t.ok(!HandoffGate.blockers(busy: false, configError: nil, config: config, phase: .switching).isEmpty,
         "an in-flight switch blocks the shared action")
    t.ok(!HandoffGate.blockers(busy: false, configError: "bad config", config: nil, phase: nil).isEmpty,
         "a config error blocks the shared action")
    t.ok(HandoffGate.blockers(busy: false, configError: nil, config: config, phase: .starting(until: Date())).isEmpty,
         "the starting grace still allows the action")
}

// MARK: - Mouse subprocess tests

private final class FakeProcessRunner: ProcessRunning {
    var output = ProcessOutput(status: 0, stdout: "", stderr: "")
    var error: Error?
    private(set) var invocations: [(URL, [String])] = []

    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        invocations.append((executable, arguments))
        if let error = error { throw error }
        return output
    }
}

private func testMouseService(_ t: AppTestRunner) throws {
    let runner = FakeProcessRunner()
    let service = MouseService(
        executable: URL(fileURLWithPath: "/tmp/DeskHandoff"),
        runner: runner)
    t.equal(service.timeout, MouseHandoff.maximumRuntimeSeconds,
            "mouse helper timeout follows MouseHandoff's process bound")

    runner.output = ProcessOutput(status: 0, stdout: "hosts=3\ncurrent=2\n", stderr: "")
    let info = try service.info()
    t.equal(info.hosts, 3, "mouse info reads host count")
    t.equal(info.currentOneBased, 2, "mouse info reads the one-based channel")
    t.equal(runner.invocations.first?.1 ?? [], ["--mouse-info"], "mouse info uses the bounded child flag")

    runner.output = ProcessOutput(status: 0, stdout: "hosts=3\ncurrent=4\n", stderr: "")
    do {
        _ = try service.info()
        t.ok(false, "mouse info accepted a current channel above the host count")
    } catch {
        t.ok(true, "mouse info rejects an out-of-range channel")
    }

    runner.output = ProcessOutput(status: 0, stdout: "nonsense", stderr: "")
    do {
        _ = try service.info()
        t.ok(false, "mouse info accepted malformed output")
    } catch {
        t.ok(true, "mouse info rejects malformed output")
    }

    runner.output = ProcessOutput(status: 0, stdout: "sent\n", stderr: "")
    try service.switchToWindows()
    t.equal(runner.invocations.last?.1 ?? [], ["--mouse-switch-windows"],
            "mouse switch uses the bounded child flag")

    runner.output = ProcessOutput(status: 1, stdout: "", stderr: "error: no device\n")
    do {
        try service.switchToWindows()
        t.ok(false, "failed mouse child reported success")
    } catch {
        t.ok(AppText.describe(error).contains("no device"), "failed mouse child surfaces stderr")
    }

    runner.error = ProcessRunError.timedOut(MouseHandoff.maximumRuntimeSeconds)
    do {
        _ = try service.info()
        t.ok(false, "timed-out mouse child returned")
    } catch {
        t.ok(AppText.describe(error).contains("exceeded"), "mouse child timeout is surfaced")
    }
}

private func testDDCTimeoutStopsHandoff(_ t: AppTestRunner) {
    let runner = FakeProcessRunner()
    runner.error = ProcessRunError.timedOut(15)
    let service = DDCService(executable: URL(fileURLWithPath: "/tmp/DeskHandoff"), runner: runner)
    let fake = WorkflowFake(displays: [
        makeDisplay("M1-SERIAL", "Monitor 1"),
        makeDisplay("M2-SERIAL", "Monitor 2"),
    ])
    var hardware = fake.hardware()
    hardware.setInput = { try service.setInput(serial: $0, input: $1) }

    let report = HandoffWorkflow(config: makeConfig(), hardware: hardware).runCombined()
    t.equal(runner.invocations.map { $0.1 }, [["--ddc-set", "M2-SERIAL", "27"]],
            "a timed-out DDC child runs once and skips Monitor 1")
    t.equal(report.steps.last?.status, .unverified, "a timed-out Set is reported as unverified")
    t.equal(fake.mouseSwitches, 0, "a timed-out Set never starts the mouse switch")

    runner.error = nil
    runner.output = ProcessOutput(status: 3, stdout: "", stderr: "DDC error: last readback 0x1111\n")
    let unconfirmed = HandoffWorkflow(config: makeConfig(), hardware: hardware).runCombined()
    t.equal(unconfirmed.steps.last?.status, .unverified, "a child readback failure stays unverified")
    t.ok(unconfirmed.summary.contains("0x1111"), "the child preserves the last readback")

    runner.output = ProcessOutput(status: 0, stdout: "", stderr: "")
    let emptyReply = HandoffWorkflow(config: makeConfig(), hardware: hardware).runCombined()
    t.equal(emptyReply.steps.last?.status, .unverified, "a zero exit alone cannot verify a Set")
    t.equal(fake.mouseSwitches, 0, "an unverified reply never starts the mouse switch")
    t.equal(DDCChild.run(["--ddc-set", "M2-SERIAL", "0"]), 2, "the child rejects an unsupported input")
    t.equal(DDCChild.run(["--ddc-set", " M2-SERIAL", "27"]), 2, "the child rejects a padded serial")
    let invocationCount = runner.invocations.count
    do {
        try service.setInput(serial: "M2\0SERIAL", input: 27)
        t.ok(false, "an embedded NUL passed the subprocess boundary")
    } catch DDCError.invalidSerial {
        t.equal(runner.invocations.count, invocationCount, "an embedded NUL never starts a subprocess")
    } catch {
        t.ok(false, "embedded NUL threw unexpected \(error)")
    }
}

// MARK: - Headless argument tests

private func testHeadlessArguments(_ t: AppTestRunner) {
    t.ok(Headless.run([]) == nil, "no arguments launches the GUI")
    t.ok(Headless.run(["-psn_0_123"]) == nil,
         "Finder launch metadata still launches the GUI")
    t.ok(Headless.run(["-psn_bogus"]) == 2,
         "Finder-looking metadata without numeric parts does not launch the GUI")
    t.ok(Headless.run(["-psn_-1_2"]) == 2,
         "signed numbers in Finder metadata do not launch the GUI")
    t.ok(Headless.run(["-psn_0_123", "--diag"]) == 2,
         "Finder metadata plus a headless flag exits with usage")
    t.ok(Headless.run(["--bogus"]) == 2, "an unknown headless flag exits with usage")
    t.ok(Headless.run(["bogus"]) == 2, "a positional argument does not launch the GUI")
    t.ok(Headless.run(["--diag", "extra"]) == 2, "--diag rejects extra arguments")
}

// MARK: - Diagnostic tests

private func testDiagnostics(_ t: AppTestRunner) throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("desk-handoff-diag-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    func writeConfig(_ name: String, _ json: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(json.utf8).write(to: url)
        return url
    }

    let validConfigJSON = """
    {"displays": [
      {"role": "monitor1", "name": "Left", "serial": "LEFT123", "macInput": 27, "windowsInput": 17},
      {"role": "monitor2", "name": "Right", "serial": "RIGHT456", "macInput": 17, "windowsInput": 27}
    ],
     "peripherals": {
       "keyboard": {"vendorID": 1, "productID": 2},
       "mouse": {"vendorID": 1133, "productID": 45091},
       "webcam": {"vendorID": 3, "productID": 4}
     }}
    """

    var inventoryRuns = 0
    let sources = Headless.DiagnosticSources(
        displays: {
            inventoryRuns += 1
            return [makeDisplay("LEFT123", "Left"), makeDisplay("RIGHT456", "Right")]
        },
        readInput: { _ in 0x1B },
        peripherals: { expected in
            Dictionary(uniqueKeysWithValues: expected.keys.map { ($0, "fake") })
        },
        mouseInfo: { HostInfo(hosts: 3, currentZeroBased: 1) })

    let missing = Headless.runDiagnostics(
        configURL: directory.appendingPathComponent("missing.json"), sources: sources)
    t.equal(missing, 1, "diagnostics exits nonzero for a missing config")
    t.equal(inventoryRuns, 1, "diagnostics still inventories displays without a config")

    inventoryRuns = 0
    let malformedURL = try writeConfig("malformed.json", "{")
    let malformed = Headless.runDiagnostics(configURL: malformedURL, sources: sources)
    t.equal(malformed, 1, "diagnostics exits nonzero for malformed JSON")
    t.equal(inventoryRuns, 1, "diagnostics still inventories displays with malformed JSON")

    inventoryRuns = 0
    let invalidRoleURL = try writeConfig(
        "invalid-role.json",
        validConfigJSON.replacingOccurrences(
            of: "\"vendorID\": 3, \"productID\": 4",
            with: "\"vendorID\": 0, \"productID\": 4"))
    let invalidRole = Headless.runDiagnostics(configURL: invalidRoleURL, sources: sources)
    t.equal(invalidRole, 1, "diagnostics exits nonzero for an unusable peripheral role")
    t.equal(inventoryRuns, 1, "diagnostics still inventories displays with an invalid role")

    inventoryRuns = 0
    let validURL = try writeConfig("valid.json", validConfigJSON)
    let valid = Headless.runDiagnostics(configURL: validURL, sources: sources)
    t.equal(valid, 0, "diagnostics exits zero for a valid config and successful inventory")
}

// MARK: - Suite entry point

/// Returns 0 on success, or the number of failed checks. The headless test
/// mode combines this with the sibling DDC, peripheral and mouse suites.
func runAppTests() throws -> Int {
    let t = AppTestRunner("App")
    try testConfig(t)
    testWorkflow(t)
    testReporting(t)
    testMonitor(t)
    testGating(t)
    try testMouseService(t)
    testDDCTimeoutStopsHandoff(t)
    testHeadlessArguments(t)
    try testDiagnostics(t)
    testAlertRegressions(t)
    return t.finish()
}
