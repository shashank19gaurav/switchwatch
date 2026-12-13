import AppKit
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

private let kbID = "kb-1"
private let mouseID = "mouse-1"
private let webcamID = "webcam-1"
private let monitor1ID = "M1-SERIAL"
private let monitor2ID = "M2-SERIAL"

private func kb() -> DeskDevice { DeskDevice(id: kbID, name: "Keyboard", category: .keyboard) }
private func mouse() -> DeskDevice { DeskDevice(id: mouseID, name: "Mouse", category: .pointer) }
private func webcam() -> DeskDevice { DeskDevice(id: webcamID, name: "Webcam", category: .webcam) }
private func monitorDevice(_ id: String, _ name: String) -> DeskDevice {
    DeskDevice(id: id, name: name, category: .display)
}

private func displayControl(_ id: String, _ name: String, current: Int? = 27) -> DeviceControl {
    DeviceControl(
        device: monitorDevice(id, name),
        kind: .displayInput,
        choices: [
            DeviceChoice(value: 27, name: "USB-C"),
            DeviceChoice(value: 17, name: "HDMI 1"),
            DeviceChoice(value: 18, name: "HDMI 2"),
        ],
        current: current)
}

private func mouseControl(current: Int? = 2, hosts: Int = 3) -> DeviceControl {
    DeviceControl(
        device: mouse(),
        kind: .logitechChannel,
        choices: (1...hosts).map { DeviceChoice(value: $0, name: "Channel \($0)") },
        current: current)
}

private func windowsProfile(monitor1Value: Int? = nil) -> SwitchProfile {
    SwitchProfile(
        system: "Windows",
        steps: [
            SwitchStep(deviceID: monitor2ID, kind: .displayInput, value: 27),
            SwitchStep(deviceID: monitor1ID, kind: .displayInput, value: monitor1Value),
            SwitchStep(deviceID: mouseID, kind: .logitechChannel, value: 1),
        ],
        expectedDepartures: [mouseID])
}

private func decodeConfig(_ json: String) throws -> Config {
    try JSONDecoder().decode(Config.self, from: Data(json.utf8))
}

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

private func alerts(_ devices: [DeskDevice], prefs: [String: Bool] = [:]) -> [String: Bool] {
    Dictionary(uniqueKeysWithValues: devices.map {
        ($0.id, prefs[$0.id] ?? $0.category.defaultNotify)
    })
}

// MARK: - Config tests

private func testConfig(_ t: AppTestRunner) throws {
    t.equal(AppText.describe(LocalizedFakeError()), "localized description",
            "LocalizedError descriptions are preferred for presentation")

    let validJSON = """
    {
      "profiles": [
        {"id": "11111111-1111-1111-1111-111111111111", "system": "Windows",
         "steps": [
           {"deviceID": "M2-SERIAL", "kind": "displayInput", "value": 27},
           {"deviceID": "M1-SERIAL", "kind": "displayInput", "value": null},
           {"deviceID": "mouse-1", "kind": "logitechChannel", "value": 1}
         ],
         "expectedDepartures": ["mouse-1"]},
        {"id": "22222222-2222-2222-2222-222222222222", "system": "Mac",
         "steps": [
           {"deviceID": "M2-SERIAL", "kind": "displayInput", "value": 17},
           {"deviceID": "M1-SERIAL", "kind": "displayInput", "value": 27},
           {"deviceID": "mouse-1", "kind": "logitechChannel", "value": 2}
         ],
         "expectedDepartures": []}
      ],
      "alertPreferences": {"webcam-1": true}
    }
    """

    let config = try decodeConfig(validJSON)
    try ConfigLoader.validate(config)
    t.equal(config.profiles.count, 2, "config has two profiles")
    t.equal(config.profiles[0].system, "Windows", "profile name decodes")
    t.equal(config.profiles[0].steps[1].value, nil,
            "a null step value stays unresolved (staged Monitor 1 HDMI)")
    t.equal(config.profiles[0].expectedDepartures, [mouseID], "expected departures decode")
    t.equal(config.alertPreferences[webcamID], true, "alert preference decodes")

    // A step with no value key is also unresolved.
    let noValue = try decodeConfig("""
    {"profiles": [{"id": "33333333-3333-3333-3333-333333333333", "system": "P",
                   "steps": [{"deviceID": "x", "kind": "displayInput"}]}]}
    """)
    try ConfigLoader.validate(noValue)
    t.equal(noValue.profiles[0].steps[0].value, nil, "a missing value key is unresolved")

    // Category defaults when no preference is stored.
    t.ok(config.alertEnabled(for: kb()), "keyboard alerts default on")
    t.ok(config.alertEnabled(for: mouse()), "pointer alerts default on")
    t.ok(config.alertEnabled(for: webcam()), "stored webcam preference wins over the off default")
    t.ok(!config.alertEnabled(for: monitorDevice("m", "Monitor")), "display alerts default off")

    do {
        let duplicate = try decodeConfig(validJSON.replacingOccurrences(
            of: "22222222-2222-2222-2222-222222222222",
            with: "11111111-1111-1111-1111-111111111111"))
        try ConfigLoader.validate(duplicate)
        t.ok(false, "duplicate profile id accepted")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("share the id"), "duplicate profile id rejected")
    } catch {
        t.ok(false, "duplicate profile id threw unexpected \(error)")
    }

    do {
        let dupStep = try decodeConfig("""
        {"profiles": [{"id": "44444444-4444-4444-4444-444444444444", "system": "P",
                       "steps": [{"deviceID": "x", "kind": "displayInput", "value": 17},
                                 {"deviceID": "x", "kind": "displayInput", "value": 18}]}]}
        """)
        try ConfigLoader.validate(dupStep)
        t.ok(false, "duplicate step target accepted")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("more than once"), "duplicate step target rejected")
    } catch {
        t.ok(false, "duplicate step threw unexpected \(error)")
    }

    do {
        let negative = try decodeConfig("""
        {"profiles": [{"id": "55555555-5555-5555-5555-555555555555", "system": "P",
                       "steps": [{"deviceID": "x", "kind": "displayInput", "value": -1}]}]}
        """)
        try ConfigLoader.validate(negative)
        t.ok(false, "negative step value accepted")
    } catch let issue as ConfigIssue {
        t.ok(issue.description.contains("zero or greater"), "negative step value rejected")
    } catch {
        t.ok(false, "negative step threw unexpected \(error)")
    }

    // An existing desk config retains its peripheral fingerprints.
    let legacyJSON = """
    {
      "displays": [
        {"role": "monitor1", "name": "Monitor 1", "serial": "LEFT123", "macInput": 27, "windowsInput": null},
        {"role": "monitor2", "name": "Monitor 2", "serial": "RIGHT456", "macInput": 17, "windowsInput": 27}
      ],
      "peripherals": {
        "keyboard": {"vendorID": 1, "productID": 2},
        "mouse": {"vendorID": 1133, "productID": 45091},
        "webcam": {"vendorID": 3, "productID": 4}
      }
    }
    """
    let legacy = try decodeConfig(legacyJSON)
    try ConfigLoader.validate(legacy)
    t.ok(legacy.profiles.isEmpty, "legacy file has no generic profiles")
    t.ok(legacy.peripherals.byRole[.mouse] != nil, "legacy mouse role decodes")

    // Saving retains the peripheral fingerprints.
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let saved = String(decoding: try encoder.encode(legacy), as: UTF8.self)
    t.ok(saved.contains("\"peripherals\""), "saved config keeps the legacy peripherals block")
    t.ok(saved.contains("\"profiles\""), "saved config writes the profiles key")
    t.ok(saved.contains("\"alertPreferences\""), "saved config writes the alertPreferences key")

    // Missing and malformed files.
    do {
        _ = try ConfigLoader.load(from: URL(fileURLWithPath: "/nonexistent-switchwatch/config.json"))
        t.ok(false, "missing config loaded")
    } catch {
        t.ok(AppText.describe(error).contains("No config"), "missing config explains the sample")
    }

    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("switchwatch-app-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    // Legacy config migration copies once when destination is absent and never
    // overwrites an existing SwitchWatch config or removes the legacy file.
    let legacyURL = directory.appendingPathComponent("Legacy/config.json")
    let newURL = directory.appendingPathComponent("SwitchWatch/config.json")
    try ConfigLoader.save(config, to: legacyURL)
    let migrated = try ConfigLoader.migrateLegacyIfNeeded(from: legacyURL, to: newURL)
    t.ok(migrated, "legacy config is copied when SwitchWatch config is absent")
    t.ok(FileManager.default.fileExists(atPath: legacyURL.path), "legacy config is kept intact")
    let migratedConfig = try ConfigLoader.load(from: newURL)
    t.equal(migratedConfig.profiles, config.profiles, "migrated config preserves profiles")
    t.equal(migratedConfig.alertPreferences, config.alertPreferences,
            "migrated config preserves alert preferences")

    let custom = Config(profiles: [], alertPreferences: ["usb:custom": false])
    try ConfigLoader.save(custom, to: newURL)
    let secondTry = try ConfigLoader.migrateLegacyIfNeeded(from: legacyURL, to: newURL)
    t.ok(!secondTry, "existing SwitchWatch config is never overwritten by migration")
    let preserved = try ConfigLoader.load(from: newURL)
    t.equal(preserved.alertPreferences, ["usb:custom": false],
            "existing SwitchWatch settings remain intact")

    let malformedURL = directory.appendingPathComponent("malformed.json")
    try Data("{".utf8).write(to: malformedURL)
    do {
        _ = try ConfigLoader.load(from: malformedURL)
        t.ok(false, "malformed config loaded")
    } catch {
        t.ok(AppText.describe(error).contains("not valid JSON"), "malformed config is rejected")
    }

    // Round-trip through a temp file keeps profiles and preferences.
    let roundTripURL = directory.appendingPathComponent("config.json")
    try ConfigLoader.save(config, to: roundTripURL)
    let reloaded = try ConfigLoader.load(from: roundTripURL)
    t.equal(reloaded.profiles, config.profiles, "profiles survive a save/load round-trip")
    t.equal(reloaded.alertPreferences, config.alertPreferences, "alert preferences survive a round-trip")

    // The shipped sample is synthetic and loads (parent-supplied shape).
    let sample = try decodeConfig(sampleConfigJSON())
    try ConfigLoader.validate(sample)
    t.ok(sample.profiles.contains { $0.system == "Example workstation" },
         "sample seeds an example profile")
    let example = sample.profiles.first { $0.system == "Example workstation" }
    t.equal(example?.steps.first { $0.deviceID == "display:DEMO002" }?.value, nil,
            "sample leaves the second display step unresolved")
    t.ok((example?.steps.first { $0.deviceID == "display:DEMO001" }?.value) == 27,
         "sample puts the first display on USB-C")
    t.equal(example?.expectedDepartures, ["display:DEMO001", "display:DEMO002"],
            "sample names both displays as expected departures")
    t.equal(sample.alertPreferences["display:DEMO001"], false,
            "sample stores display alert preferences off")
    if Bundle.main.bundleURL.pathExtension == "app" {
        t.ok(Bundle.main.url(forResource: "config.sample", withExtension: "json") != nil,
             "the app bundle ships config.sample.json as a resource")
    }
}

/// The sample ships in Contents/Resources so `--run-tests` works when the
/// bundle runs outside the checkout. Standalone swiftc builds fall back to the
/// checkout or SWITCHWATCH_ROOT.
private func sampleConfigJSON() throws -> String {
    let root = ProcessInfo.processInfo.environment["SWITCHWATCH_ROOT"]
        ?? FileManager.default.currentDirectoryPath
    let url = Bundle.main.url(forResource: "config.sample", withExtension: "json")
        ?? URL(fileURLWithPath: root).appendingPathComponent("config.sample.json")
    return String(decoding: try Data(contentsOf: url), as: UTF8.self)
}

// MARK: - Executor tests

private final class HardwareFake: DeviceHardwareType {
    var controlsList: [DeviceControl]
    var applyFailures = Set<String>()
    var applyErrors: [String: Error] = [:]
    var controlsError: Error?
    var problems: [String: String] = [:]
    var applied: [SwitchStep] = []
    private(set) var controlsCalls = 0

    init(controls: [DeviceControl]) { self.controlsList = controls }


    func controlScan() throws -> ControlScan {
        controlsCalls += 1
        if let controlsError { throw controlsError }
        return ControlScan(controls: controlsList, problems: problems)
    }

    func apply(_ step: SwitchStep) throws {
        applied.append(step)
        if let error = applyErrors[step.deviceID] { throw error }
        if applyFailures.contains(step.deviceID) { throw FakeError("apply failed") }
    }
}

private func testExecutor(_ t: AppTestRunner) {
    let controls = [
        displayControl(monitor2ID, "Monitor 2", current: 17),
        displayControl(monitor1ID, "Monitor 1", current: 27),
        mouseControl(current: 2),
    ]

    // Full profile: monitor 2, monitor 1, then the pointer last.
    let fake = HardwareFake(controls: controls)
    let profile = windowsProfile(monitor1Value: 18)
    let report = ProfileExecutor(hardware: fake).run(profile: profile)
    t.ok(!report.failed, "complete profile succeeds")
    t.ok(report.commandSent, "complete profile sent its command")
    t.equal(fake.applied.map { $0.deviceID }, [monitor2ID, monitor1ID, mouseID],
            "writes monitor 2, monitor 1, then the pointer last")
    t.equal(report.steps.first?.status, .ok, "preflight passes")

    // Pointer-last also holds when the profile lists the pointer first.
    let reordered = SwitchProfile(
        system: "P",
        steps: [
            SwitchStep(deviceID: mouseID, kind: .logitechChannel, value: 1),
            SwitchStep(deviceID: monitor1ID, kind: .displayInput, value: 17),
            SwitchStep(deviceID: monitor2ID, kind: .displayInput, value: 27),
        ],
        expectedDepartures: [mouseID])
    let fake2 = HardwareFake(controls: controls)
    _ = ProfileExecutor(hardware: fake2).run(profile: reordered)
    t.equal(fake2.applied.map { $0.deviceID }, [monitor1ID, monitor2ID, mouseID],
            "pointer runs last even when listed first; other order preserved")

    // A failure stops the run: earlier steps visible, later ones never sent.
    let fake3 = HardwareFake(controls: controls)
    fake3.applyFailures = [monitor1ID]
    let failed = ProfileExecutor(hardware: fake3).run(profile: profile)
    t.ok(failed.failed, "a failed step fails the report")
    t.equal(fake3.applied.map { $0.deviceID }, [monitor2ID, monitor1ID],
            "monitor 2 applied once, monitor 1 attempted once, mouse never sent")
    t.ok(failed.steps.contains { $0.status == .failed }, "failed step is reported")
    t.ok(!failed.commandSent, "failed run is not reported as sent")

    // An unverified failure keeps its status and also stops the run.
    let fake4 = HardwareFake(controls: controls)
    fake4.applyErrors[monitor2ID] = DDCServiceError.unverified("readback 0x1111")
    let unverified = ProfileExecutor(hardware: fake4).run(profile: profile)
    t.equal(unverified.steps.last?.status, .unverified, "an unverified apply stays unverified")
    t.equal(fake4.applied.count, 1, "nothing runs after an unverified step")

    // Preflight blocks: unresolved, missing, ambiguous, unsupported.
    let unresolved = HardwareFake(controls: controls)
    let unresolvedReport = ProfileExecutor(hardware: unresolved).run(profile: windowsProfile())
    t.ok(unresolvedReport.failed, "an unresolved step blocks the profile")
    t.ok(unresolved.applied.isEmpty, "nothing is written for an unresolved step")
    t.ok(unresolvedReport.steps.first?.detail.contains("no value chosen") == true,
         "the unresolved step is named")

    let missing = HardwareFake(controls: [displayControl(monitor2ID, "Monitor 2")])
    let missingReport = ProfileExecutor(hardware: missing).run(profile: profile)
    t.ok(missingReport.failed && missing.applied.isEmpty, "a missing target writes nothing")

    // A detected mouse whose channel probe failed names that probe error,
    // even when access is granted; an absent mouse keeps the plain message.
    let probeFailed = HardwareFake(controls: [displayControl(monitor2ID, "Monitor 2")])
    probeFailed.problems = [mouseID: "kIOReturnNotPermitted: HID access denied"]
    let probeFailedReport = ProfileExecutor(hardware: probeFailed).run(
        profile: SwitchProfile(system: "P", steps: [
            SwitchStep(deviceID: mouseID, kind: .logitechChannel, value: 1),
        ], expectedDepartures: []))
    t.ok(probeFailedReport.failed && probeFailed.applied.isEmpty,
         "a failed probe writes nothing")
    t.ok(probeFailedReport.steps.first?.detail.contains("HID access denied") == true,
         "preflight surfaces the probe error for a detected mouse")
    t.ok(missingReport.steps.first?.detail.contains("Nothing was written") == true,
         "a plain missing target still ends with nothing written")

    let ambiguous = HardwareFake(controls: controls + [displayControl(monitor1ID, "Duplicate")])
    let ambiguousReport = ProfileExecutor(hardware: ambiguous).run(profile: profile)
    t.ok(ambiguousReport.failed && ambiguous.applied.isEmpty, "an ambiguous target writes nothing")
    t.ok(ambiguousReport.steps.first?.detail.contains("ambiguous") == true, "ambiguity is named")

    let unsupported = HardwareFake(controls: [
        displayControl(monitor2ID, "Monitor 2"),
        displayControl(monitor1ID, "Monitor 1"),
        mouseControl(current: 2, hosts: 2),
    ])
    let channelProfile = SwitchProfile(
        system: "P",
        steps: [SwitchStep(deviceID: mouseID, kind: .logitechChannel, value: 3)],
        expectedDepartures: [])
    let unsupportedReport = ProfileExecutor(hardware: unsupported).run(profile: channelProfile)
    t.ok(unsupportedReport.failed && unsupported.applied.isEmpty,
         "an unsupported value writes nothing")

    let duplicate = HardwareFake(controls: controls)
    let dupProfile = SwitchProfile(
        system: "P",
        steps: [
            SwitchStep(deviceID: monitor1ID, kind: .displayInput, value: 17),
            SwitchStep(deviceID: monitor1ID, kind: .displayInput, value: 18),
        ],
        expectedDepartures: [])
    let dupReport = ProfileExecutor(hardware: duplicate).run(profile: dupProfile)
    t.ok(dupReport.failed && duplicate.applied.isEmpty, "a duplicate target writes nothing")

    let wrongKind = HardwareFake(controls: controls)
    let wrongKindProfile = SwitchProfile(
        system: "P",
        steps: [SwitchStep(deviceID: monitor1ID, kind: .logitechChannel, value: 1)],
        expectedDepartures: [])
    let wrongKindReport = ProfileExecutor(hardware: wrongKind).run(profile: wrongKindProfile)
    t.ok(wrongKindReport.failed && wrongKind.applied.isEmpty, "a wrong-kind target writes nothing")

    // Single-step runs share the executor but never check the pointer.
    let single = HardwareFake(controls: controls)
    let singleReport = ProfileExecutor(hardware: single).run(
        step: SwitchStep(deviceID: monitor1ID, kind: .displayInput, value: 18))
    t.ok(!singleReport.failed, "single display step succeeds")
    t.equal(single.applied.map { $0.deviceID }, [monitor1ID], "single step writes once")

    let singlePointer = HardwareFake(controls: controls)
    let singlePointerReport = ProfileExecutor(hardware: singlePointer).run(
        step: SwitchStep(deviceID: mouseID, kind: .logitechChannel, value: 3))
    t.ok(singlePointerReport.commandSent, "a direct channel command succeeds")

    // HID++ is sent, never claimed verified; DDC display inputs verify.
    let hidppDetail = report.steps.last?.detail ?? ""
    t.ok(hidppDetail.contains("Command sent") && hidppDetail.contains("reconnection unverified"),
         "the Logitech step reports sent/unverified, not verified")
    t.ok(!report.failed, "a sent HID++ command still succeeds the run")
    let ddcDetail = report.steps.first { $0.title.hasPrefix("Monitor 2") }?.detail ?? ""
    t.ok(ddcDetail.contains("verified"), "a DDC display step reports verified")
}

// MARK: - Reporting tests

private func testReporting(_ t: AppTestRunner) {
    var report = HandoffReport()
    report.commandSent = true
    report.steps = [
        HandoffReport.Step(title: "Mouse: Channel 1", status: .ok, detail: "Command sent once."),
    ]
    let updated = HandoffReporting.appendingUnconfirmedDeparture(to: report, timeout: 12)
    t.equal(updated.steps.count, 2, "an unconfirmed departure is appended to the report")
    t.equal(updated.steps.last?.status, .unverified, "the departure timeout is shown as unverified")
    t.equal(updated.steps.last?.detail, "Expected departure was not confirmed within 12 seconds.",
            "the departure timeout text is visible without notifications")
    t.equal(HandoffReporting.appendingUnconfirmedDeparture(to: updated, timeout: 12).steps.count, 2,
            "the departure timeout is recorded once")
    t.ok(updated.summary.contains("Departure"), "the report summary surfaces the departure timeout")
}

// MARK: - Monitor engine tests

private func testMonitor(_ t: AppTestRunner) {
    let all = [kb(), mouse(), webcam()]
    let base = Date(timeIntervalSinceReferenceDate: 1_000_000)

    func sample(_ present: DeskDevice...) -> [DeskDevice] { present }

    func isAlert(_ effect: MonitorEffect, _ id: String) -> Bool {
        if case .notifyMissing(let found, _) = effect { return found == id }
        return false
    }

    // Category defaults: keyboard and mouse on, webcam off unless enabled.
    var defaults = MonitorEngine(timing: makeTiming(), start: base)
    _ = defaults.scanSucceeded(all, alerts: alerts(all), at: base)
    _ = defaults.scanSucceeded(sample(kb(), mouse()), alerts: alerts(all), at: base.addingTimeInterval(1))
    var effects = defaults.scanSucceeded(sample(kb(), mouse()), alerts: alerts(all), at: base.addingTimeInterval(3.1))
    t.ok(effects.isEmpty, "webcam alerts default off")

    let webcamOn = alerts(all, prefs: [webcamID: true])
    effects = defaults.scanSucceeded(sample(kb(), mouse()), alerts: webcamOn, at: base.addingTimeInterval(4))
    t.equal(effects.filter { isAlert($0, webcamID) }.count, 1, "a stored webcam preference turns its alert on")

    // Startup grace suppresses, then alerts once.
    var startup = MonitorEngine(timing: makeTiming(startup: 5), start: base)
    let startupAlerts = alerts(all, prefs: [webcamID: true])
    effects = startup.scanSucceeded([], alerts: startupAlerts, at: base.addingTimeInterval(0.5))
    t.ok(effects.isEmpty, "startup grace suppresses missing alerts")
    effects = startup.scanSucceeded([], alerts: startupAlerts, at: base.addingTimeInterval(5.5))
    t.equal(effects.count, 3, "startup grace end alerts once per enabled missing device")
    t.ok(startup.tick(at: base.addingTimeInterval(6)).isEmpty, "missing alerts do not repeat")

    // Stable absence and reconnect rearm.
    var absence = MonitorEngine(timing: makeTiming(), start: base)
    _ = absence.scanSucceeded(all, alerts: startupAlerts, at: base)
    _ = absence.scanSucceeded(sample(kb(), mouse()), alerts: startupAlerts, at: base.addingTimeInterval(1))
    effects = absence.scanSucceeded(sample(kb(), mouse()), alerts: startupAlerts, at: base.addingTimeInterval(2.5))
    t.ok(effects.isEmpty, "confirmed absence needs the full window")
    effects = absence.scanSucceeded(sample(kb(), mouse()), alerts: startupAlerts, at: base.addingTimeInterval(3.1))
    t.equal(effects.filter { isAlert($0, webcamID) }.count, 1, "stable absence alerts once")
    _ = absence.scanSucceeded(all, alerts: startupAlerts, at: base.addingTimeInterval(5))
    _ = absence.scanSucceeded(all, alerts: startupAlerts, at: base.addingTimeInterval(7.1))
    _ = absence.scanSucceeded(sample(kb(), mouse()), alerts: startupAlerts, at: base.addingTimeInterval(8))
    effects = absence.scanSucceeded(sample(kb(), mouse()), alerts: startupAlerts, at: base.addingTimeInterval(10.1))
    t.equal(effects.filter { isAlert($0, webcamID) }.count, 1, "a stable reconnect rearms the alert")

    // A failed scan is evidence of nothing.
    var failed = MonitorEngine(timing: makeTiming(), start: base)
    _ = failed.scanSucceeded(all, alerts: startupAlerts, at: base)
    _ = failed.scanFailed("registry read failed", at: base.addingTimeInterval(10))
    t.equal(failed.icon, .scanError, "a failed scan shows the scan-error icon")
    t.ok(failed.scanSucceeded([], alerts: startupAlerts, at: base.addingTimeInterval(11)).isEmpty,
         "empty scan after an error has its own confirmation window")
    effects = failed.scanSucceeded([], alerts: startupAlerts, at: base.addingTimeInterval(13.1))
    t.equal(effects.count, 3, "an empty scan is distinct from a scan error")

    // Profile away: expected mouse suppressed; unrelated webcam absence
    // still alerts during the run; a stable mouse return rearms; the
    // still-missing webcam alerts again after rearm.
    var away = MonitorEngine(timing: makeTiming(), start: base)
    _ = away.scanSucceeded(all, alerts: startupAlerts, at: base)
    _ = away.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(0.2))
    _ = away.scanSucceeded(sample(mouse()), alerts: startupAlerts, at: base.addingTimeInterval(1))
    _ = away.scanSucceeded(sample(kb(), mouse()), alerts: startupAlerts, at: base.addingTimeInterval(1.5))
    _ = away.switchSucceeded(at: base.addingTimeInterval(2))
    t.equal(away.icon, .awaiting, "successful batch waits for departure")
    effects = away.scanSucceeded(sample(kb()), alerts: startupAlerts, at: base.addingTimeInterval(3))
    t.equal(away.icon, .away, "away icon is shown after confirmed departure")
    t.equal(effects.filter { isAlert($0, webcamID) }.count, 1,
            "an unrelated device alerts while away")
    t.equal(effects.filter { isAlert($0, mouseID) }.count, 0,
            "the expected departure stays suppressed while away")
    _ = away.scanSucceeded(sample(kb(), mouse(), webcam()), alerts: startupAlerts, at: base.addingTimeInterval(6))
    _ = away.scanSucceeded(sample(kb(), mouse(), webcam()), alerts: startupAlerts, at: base.addingTimeInterval(8.1))
    _ = away.scanSucceeded(sample(kb(), mouse(), webcam()), alerts: startupAlerts, at: base.addingTimeInterval(10.1))
    t.equal(away.phase, .onMac, "a stable expected return rearms monitoring")

    // Manual resume: the next scan alerts a still-missing device.
    var manual = MonitorEngine(timing: makeTiming(), start: base)
    _ = manual.scanSucceeded(all, alerts: startupAlerts, at: base)
    _ = manual.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(0.5))
    _ = manual.switchSucceeded(at: base.addingTimeInterval(1))
    _ = manual.scanSucceeded(sample(kb(), webcam()), alerts: startupAlerts, at: base.addingTimeInterval(2))
    _ = manual.resumeMonitoring(at: base.addingTimeInterval(5))
    effects = manual.scanSucceeded(sample(kb(), webcam()), alerts: startupAlerts, at: base.addingTimeInterval(5.1))
    t.equal(effects.filter { isAlert($0, mouseID) }.count, 1,
            "the next scan after manual resume alerts a still-missing expected device")

    // Unconfirmed departure: timeout settles, then monitoring rearms.
    var timeout = MonitorEngine(timing: makeTiming(), start: base)
    _ = timeout.scanSucceeded(all, alerts: startupAlerts, at: base)
    _ = timeout.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(0.5))
    _ = timeout.switchSucceeded(at: base.addingTimeInterval(1))
    effects = timeout.tick(at: base.addingTimeInterval(13))
    t.ok(effects.contains { if case .notifyUnconfirmedDeparture = $0 { return true }; return false },
         "a mouse that stays connected reports an unconfirmed departure")
    _ = timeout.tick(at: base.addingTimeInterval(16.1))
    t.equal(timeout.phase, .onMac, "monitoring rearms after the settle window")

    // Display-only profile expecting the keyboard and webcam to leave:
    // away suppression is driven by expectedDepartures, not by pointers.
    var displayOnly = MonitorEngine(timing: makeTiming(), start: base)
    _ = displayOnly.scanSucceeded(all, alerts: startupAlerts, at: base)
    _ = displayOnly.beginSwitch(expectedDepartures: [kbID, webcamID], at: base.addingTimeInterval(0.5))
    _ = displayOnly.switchSucceeded(at: base.addingTimeInterval(1))
    effects = displayOnly.scanSucceeded(sample(mouse()), alerts: startupAlerts, at: base.addingTimeInterval(2))
    t.equal(displayOnly.phase, .away(graceUntil: nil),
            "a display-only profile enters away when its expected devices leave")
    t.equal(effects.filter { isAlert($0, kbID) }.count, 0,
            "the expected keyboard stays suppressed while away")
    _ = displayOnly.scanSucceeded(sample(), alerts: startupAlerts, at: base.addingTimeInterval(3))
    effects = displayOnly.scanSucceeded(sample(), alerts: startupAlerts, at: base.addingTimeInterval(5.1))
    t.equal(effects.filter { isAlert($0, mouseID) }.count, 1,
            "an unrelated mouse disconnect still alerts while away")

    // Pointer command with no expected departures: nothing to confirm, so
    // monitoring resumes immediately instead of waiting out a timeout.
    var pointerOnly = MonitorEngine(timing: makeTiming(), start: base)
    _ = pointerOnly.scanSucceeded(all, alerts: startupAlerts, at: base)
    _ = pointerOnly.beginSwitch(expectedDepartures: [], at: base.addingTimeInterval(0.5))
    _ = pointerOnly.switchSucceeded(at: base.addingTimeInterval(1))
    t.equal(pointerOnly.phase, .onMac,
            "an empty expected set never waits for a departure that cannot be confirmed")
}

// MARK: - Gate tests

private func testGating(_ t: AppTestRunner) {
    t.ok(HandoffGate.blockers(busy: false, configError: nil, phase: .onMac).isEmpty,
         "monitoring on the Mac allows a command")
    t.ok(!HandoffGate.blockers(busy: true, configError: nil, phase: .onMac).isEmpty,
         "busy blocks a second command")
    t.ok(!HandoffGate.blockers(busy: false, configError: nil, phase: .away(graceUntil: nil)).isEmpty,
         "away blocks commands")
    t.ok(!HandoffGate.blockers(busy: false, configError: nil, phase: .switching).isEmpty,
         "an in-flight switch blocks commands")
    t.ok(!HandoffGate.blockers(busy: false, configError: "bad config", phase: nil).isEmpty,
         "a config error blocks commands")
    t.ok(HandoffGate.blockers(busy: false, configError: nil, phase: .starting(until: Date())).isEmpty,
         "the starting grace still allows commands")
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

private func testPendingBindings(_ t: AppTestRunner) throws {
    let mouse = DeskDevice(id: "bluetooth:112233445566", name: "Mouse", category: .pointer,
                           vendorID: 13, productID: 14)
    let otherMouse = DeskDevice(id: "bluetooth:aabbccddeeff", name: "Mouse", category: .pointer,
                                vendorID: 13, productID: 14)
    let webcam = DeskDevice(id: "usb:0011-0012-demo", name: "Webcam", category: .webcam,
                            vendorID: 17, productID: 18)
    let channel = DeviceControl(device: mouse, kind: .logitechChannel,
                                choices: [DeviceChoice(value: 1, name: "Channel 1")], current: 2)
    var config = Config(profiles: [SwitchProfile(system: "Example", steps: [
        SwitchStep(deviceID: "display:DEMO001", kind: .displayInput, value: nil),
        SwitchStep(deviceID: "pending:mouse", kind: .logitechChannel, value: 1),
    ], expectedDepartures: ["pending:mouse", "pending:webcam"])],
        alertPreferences: ["pending:mouse": true, "pending:webcam": true],
        legacyPeripherals: PeripheralsConfig(mouse: PeripheralID(vendorID: 13, productID: 14),
                                             webcam: PeripheralID(vendorID: 17, productID: 18)))
    var collision = config
    collision.profiles[0].steps.append(SwitchStep(deviceID: mouse.id, kind: .logitechChannel, value: 2))
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("switchwatch-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    t.ok(!collision.bindPendingDevices(in: [mouse], controls: [channel]), "binding cannot duplicate a target")
    try ConfigLoader.save(collision, to: url)
    t.equal(try ConfigLoader.load(from: url).profiles, collision.profiles, "the unresolved profile remains loadable")
    let original = try Data(contentsOf: url)
    collision.profiles[0].steps.append(collision.profiles[0].steps[0])
    do {
        try ConfigLoader.save(collision, to: url)
        t.ok(false, "invalid config was saved")
    } catch ConfigIssue.duplicateStepTarget {
        t.equal(try Data(contentsOf: url), original, "invalid save preserves the previous file")
    }
    var wrongKind = config
    wrongKind.profiles[0].steps[1] = SwitchStep(deviceID: "pending:mouse", kind: .displayInput, value: 1)
    t.ok(!wrongKind.bindPendingDevices(in: [mouse], controls: [channel]), "mouse binding refuses the wrong step kind")

    t.ok(!config.bindPendingDevices(in: [], controls: []), "absent devices stay unresolved")
    t.ok(!config.bindPendingDevices(in: [mouse, otherMouse], controls: [channel]),
         "two lookalikes cannot bind a staged target")
    t.ok(!config.bindPendingDevices(in: [mouse], controls: []), "a mouse requires a discovered channel control")
    t.ok(config.bindPendingDevices(in: [mouse, webcam], controls: [channel]), "unique supported devices bind")
    t.equal(config.profiles.first?.steps.last?.deviceID, mouse.id, "writes use the exact mouse ID")
    t.equal(config.profiles.first?.steps.first?.value, nil, "binding cannot guess the HDMI value")
    t.equal(config.alertPreferences[webcam.id], true, "binding moves the webcam preference to the exact device")
    t.ok(!config.bindPendingDevices(in: [mouse, webcam], controls: [channel]), "binding runs only once")
}

private func testFirstProfile(_ t: AppTestRunner) throws {
    var config = Config()
    let step = SwitchStep(deviceID: "display:DEMO001", kind: .displayInput, value: 17)
    t.ok(SettingsWindowController.storeDraft(id: UUID(), name: "First profile", steps: [step],
                                             expectedDepartures: [], in: &config.profiles),
         "the blank editor can store its first named profile")
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("switchwatch-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try ConfigLoader.save(config, to: url)
    let saved = try ConfigLoader.load(from: url)
    t.equal(saved.profiles.count, 1, "the first profile is saved once")
    t.equal(saved.profiles.first?.steps, [step], "the first profile keeps its selected step")
    let id = config.profiles[0].id
    t.ok(SettingsWindowController.storeDraft(id: id, name: "Edited profile", steps: [step],
                                             expectedDepartures: [], in: &config.profiles),
         "New Profile stages the current edit")
    let newID = UUID()
    t.ok(SettingsWindowController.storeDraft(id: newID, name: "", steps: [],
                                             expectedDepartures: [], in: &config.profiles),
         "an untouched new draft allows staged profiles to save")
    try ConfigLoader.save(config, to: url)
    let edited = try ConfigLoader.load(from: url)
    t.equal(edited.profiles.map(\.system), ["Edited profile"], "saving a blank draft preserves staged edits")
    t.ok(!SettingsWindowController.storeDraft(id: newID, name: "", steps: [step],
                                              expectedDepartures: [], in: &config.profiles),
         "a partially filled draft must be named")
    t.ok(!SettingsWindowController.storeDraft(id: id, name: "", steps: [],
                                              expectedDepartures: [], in: &config.profiles),
         "clearing an existing profile name is not a blank new draft")
    t.equal(config.profiles, edited.profiles, "invalid drafts leave saved profiles intact")
}

// MARK: - Menu tests

private func testAudioMenu(_ t: AppTestRunner) {
    func row(_ uid: String, _ label: String, _ backend: SpeakerVolumeBackend, _ def: Bool = false) -> SpeakerRow {
        SpeakerRow(
            output: AudioOutputInfo(deviceID: 1, uid: uid, name: label, transport: "HDMI",
                                    outputChannels: 2, hasNativeVolume: false, isDefault: def),
            label: label, backend: backend)
    }
    let hdmi = row("uid-hdmi", "Monitor 1 (DELL S2725QC) · HDMI", .ddc(serial: "SER-A"), true)
    let usbc = row("uid-usbc", "DELL S2725QC · USB-C", .ddc(serial: "SER-B"))
    let mac = row("uid-mac", "Mac mini Speakers", .coreAudio(deviceID: 9))
    let broken = row("uid-broken", "Fixed Output", .unavailable(reason: "Device has no volume control"))
    let speakers = [hdmi, usbc, mac, broken]

    var state = AudioControlState(speakers: speakers, active: hdmi,
                                  level: VolumeLevel(percent: 50, isMuted: false))
    let item = AppController.activeSpeakerMenuItem(state: state, target: nil)
    t.equal(item.title, "Active Speaker: Monitor 1 (DELL S2725QC) · HDMI",
            "active speaker title names the active row")
    let children = item.submenu?.items ?? []
    t.equal(children.map(\.title),
            ["Monitor 1 (DELL S2725QC) · HDMI", "DELL S2725QC · USB-C", "Mac mini Speakers", "Fixed Output"],
            "submenu lists distinct HDMI / USB-C Dell labels and Mac mini Speakers")
    t.ok(children.first?.state == .on, "active speaker is checkmarked")
    t.ok(children.dropFirst().allSatisfy { $0.state == .off },
         "inactive speakers are unchecked")
    t.ok(children.last?.isEnabled == true,
         "an unavailable speaker stays selectable")
    t.equal(children.first?.representedObject as? String, "uid-hdmi",
            "clicking a speaker binds its UID")
    t.equal(children.first?.action.map(NSStringFromSelector), "selectSpeaker:",
            "clicking a speaker selects it")

    let emptyItem = AppController.activeSpeakerMenuItem(state: AudioControlState(), target: nil)
    t.equal(emptyItem.title, "Active Speaker", "no known speaker uses the bare title")
    t.equal(emptyItem.submenu?.items.first?.title, "No audio outputs detected",
            "empty speaker list shows a placeholder")
    t.ok(emptyItem.submenu?.items.first?.isEnabled == false, "placeholder is disabled")

    // Enabled volume for DDC and CoreAudio backends, bound to the active UID.
    for (label, active, level) in [
        ("DDC", hdmi, VolumeLevel(percent: 42, isMuted: false)),
        ("CoreAudio", mac, VolumeLevel(percent: 10, isMuted: false)),
    ] {
        state = AudioControlState(speakers: speakers, active: active, level: level)
        var volumeCall: (Int, String)?
        let items = AppController.volumeMenuItems(
            state: state,
            onVolume: { volumeCall = ($0, $1); return 1 },
            onMute: { _ in })
        let view = items.first?.view as? VolumeSliderMenuView
        t.ok(view != nil, "\(label) backend hosts a volume view")
        t.ok(view?.slider.isEnabled == true, "\(label) slider is enabled")
        t.equal(view?.speakerUID, active.output.uid, "\(label) slider binds the active UID")
        t.equal(view?.slider.doubleValue, Double(level.percent), "\(label) slider shows the level")
        view?.slider.doubleValue = 73
        view?.slider.sendAction(view?.slider.action, to: view?.slider.target)
        t.equal(volumeCall?.0, 73, "\(label) slider reports the new percent")
        t.equal(volumeCall?.1, active.output.uid, "\(label) slider writes for the bound UID")
    }

    // Unavailable backend: disabled slider plus the reason item.
    state = AudioControlState(speakers: speakers, active: broken, level: nil)
    let disabledItems = AppController.volumeMenuItems(state: state, onVolume: { _, _ in 0 }, onMute: { _ in })
    let disabledView = disabledItems.first?.view as? VolumeSliderMenuView
    t.ok(disabledView?.slider.isEnabled == false, "unavailable slider is disabled")
    t.ok(disabledView?.muteButton.isEnabled == false, "unavailable mute button is disabled")
    t.equal(disabledView?.readout.stringValue, "—", "unavailable readout is a dash")
    t.ok(disabledItems.count > 1 && disabledItems.last?.title == "Device has no volume control",
         "unavailable reason is shown")

    // Mid-gesture race: a refresh for speaker B arriving during a mouseDown
    // drag on A must not move the thumb or rebind the gesture's UID; the
    // deferred state applies only on mouse-up.
    var dragCalls: [(Int, String)] = []
    let dragItems = AppController.volumeMenuItems(
        state: AudioControlState(speakers: speakers, active: hdmi,
                                 level: VolumeLevel(percent: 50, isMuted: false)),
        onVolume: { dragCalls.append(($0, $1)); return UInt64(dragCalls.count) }, onMute: { _ in })
    let dragView = dragItems.first?.view as? VolumeSliderMenuView
    dragView?.beginTracking()
    dragView?.slider.doubleValue = 66
    dragView?.slider.sendAction(dragView?.slider.action, to: dragView?.slider.target)
    dragView?.configure(state: AudioControlState(
        speakers: speakers, active: usbc, level: VolumeLevel(percent: 5, isMuted: false)))
    t.equal(dragView?.slider.doubleValue, 66, "mid-drag refresh does not snap the thumb back")
    t.equal(dragView?.speakerUID, "uid-hdmi", "mid-drag refresh does not rebind the gesture UID")
    dragView?.slider.doubleValue = 70
    dragView?.slider.sendAction(dragView?.slider.action, to: dragView?.slider.target)
    t.ok(dragCalls.isEmpty, "DDC drag defers the I2C write until mouse-up so volume does not jump")
    t.equal(dragView?.readout.stringValue, "70%", "DDC drag still updates the readout live")
    dragView?.endTracking()
    t.equal(dragCalls.count, 1, "DDC drag sends exactly one write on mouse-up")
    t.ok(dragCalls.last?.0 == 70 && dragCalls.last?.1 == "uid-hdmi", "mouse-up commits final value for speaker A")
    t.equal(dragView?.speakerUID, "uid-usbc", "deferred speaker change applies after mouse-up")
    t.equal(dragView?.slider.doubleValue, 5, "deferred level applies after mouse-up")

    // Same-speaker stale refresh during a DDC drag must not snap the thumb back on mouse-up.
    var smoothCalls: [(Int, String)] = []
    let smoothItems = AppController.volumeMenuItems(
        state: AudioControlState(speakers: speakers, active: hdmi,
                                 level: VolumeLevel(percent: 100, isMuted: false)),
        onVolume: { smoothCalls.append(($0, $1)); return UInt64(smoothCalls.count) }, onMute: { _ in })
    let smoothView = smoothItems.first?.view as? VolumeSliderMenuView
    smoothView?.beginTracking()
    smoothView?.slider.doubleValue = 40
    smoothView?.slider.sendAction(smoothView?.slider.action, to: smoothView?.slider.target)
    smoothView?.configure(state: AudioControlState(
        speakers: speakers, active: hdmi, level: VolumeLevel(percent: 100, isMuted: false)))
    smoothView?.endTracking()
    t.equal(smoothView?.slider.doubleValue, 40, "stale same-speaker refresh does not snap thumb back to 100%")
    t.equal(smoothCalls.count, 1, "one smooth DDC write is sent")
    t.ok(smoothCalls.first?.0 == 40 && smoothCalls.first?.1 == "uid-hdmi", "write targets 40% on the bound speaker")

    // Post-mouse-up: a readback older than the committed write must not snap the
    // thumb back; the write's own completion (success or error) applies as-is.
    func gestureView(_ active: SpeakerRow, _ percent: Int) -> (VolumeSliderMenuView?, () -> [(Int, String)]) {
        var calls: [(Int, String)] = []
        let view = AppController.volumeMenuItems(
            state: AudioControlState(speakers: speakers, active: active,
                                     level: VolumeLevel(percent: percent, isMuted: false)),
            onVolume: { calls.append(($0, $1)); return UInt64(calls.count) }, onMute: { _ in })
            .first?.view as? VolumeSliderMenuView
        return (view, { calls })
    }
    func drag(_ view: VolumeSliderMenuView?, to percent: Double) {
        view?.beginTracking()
        view?.slider.doubleValue = percent
        view?.slider.sendAction(view?.slider.action, to: view?.slider.target)
    }
    for (label, completed) in [
        ("success", AudioControlState(speakers: speakers, active: hdmi,
                                      level: VolumeLevel(percent: 61, isMuted: false), writeGeneration: 1)),
        ("error", AudioControlState(speakers: speakers, active: hdmi,
                                    level: VolumeLevel(percent: 30, isMuted: false),
                                    error: "Display DEMO did not confirm the requested value", writeGeneration: 1)),
    ] {
        let (view, _) = gestureView(hdmi, 30)
        drag(view, to: 60)
        view?.endTracking()
        view?.configure(state: AudioControlState(speakers: speakers, active: hdmi,
                                                 level: VolumeLevel(percent: 30, isMuted: false)))
        t.equal(view?.slider.doubleValue, 60, "\(label): stale readback after mouse-up does not snap the thumb back")
        t.equal(view?.readout.stringValue, "60%", "\(label): stale readback leaves the readout at the released value")
        view?.configure(state: completed)
        t.equal(view?.slider.doubleValue, Double(completed.level?.percent ?? -1),
                "\(label): the write's own completion applies to the thumb")
    }

    // A same-speaker switch to an unavailable backend mid-drag survives mouse-up.
    let (lostView, _) = gestureView(hdmi, 30)
    drag(lostView, to: 60)
    let lostHDMI = row("uid-hdmi", "Monitor 1 (DELL S2725QC) · HDMI",
                       .unavailable(reason: "Display could not be matched for DDC volume"), true)
    lostView?.configure(state: AudioControlState(speakers: speakers, active: lostHDMI))
    lostView?.endTracking()
    t.ok(lostView?.slider.isEnabled == false, "same-UID unavailable transition during a drag applies on mouse-up")
    t.equal(lostView?.readout.stringValue, "—", "unavailable readout shows after mouse-up")

    // CoreAudio drag to 0% lands as {0, unmuted}, ignoring an older deferred readback.
    let (zeroView, zeroCalls) = gestureView(mac, 10)
    drag(zeroView, to: 0)
    zeroView?.configure(state: AudioControlState(speakers: speakers, active: mac,
                                                 level: VolumeLevel(percent: 10, isMuted: false)))
    zeroView?.endTracking()
    t.equal(zeroView?.slider.doubleValue, 0, "older CoreAudio readback does not snap a 0% drag back")
    zeroView?.configure(state: AudioControlState(speakers: speakers, active: mac,
                                                 level: VolumeLevel(percent: 0, isMuted: false), writeGeneration: 1))
    t.equal(zeroView?.slider.doubleValue, 0, "CoreAudio 0% write applies after mouse-up")
    t.equal(zeroView?.readout.stringValue, "0%", "CoreAudio 0% shows as 0%, not muted")
    t.equal(zeroCalls().count, 1, "CoreAudio drag writes live")

    // The matching completion delivered mid-drag applies on mouse-up as 0%, not Muted.
    let (zeroDragView, _) = gestureView(mac, 10)
    drag(zeroDragView, to: 0)
    zeroDragView?.configure(state: AudioControlState(speakers: speakers, active: mac,
                                                     level: VolumeLevel(percent: 0, isMuted: false), writeGeneration: 1))
    zeroDragView?.endTracking()
    t.equal(zeroDragView?.slider.doubleValue, 0, "mid-drag CoreAudio 0% completion applies on mouse-up")
    t.equal(zeroDragView?.readout.stringValue, "0%", "mid-drag CoreAudio 0% completion reads 0%, not Muted")

    // Releasing a DDC drag on the level the display already has skips the I2C write.
    let (sameView, sameCalls) = gestureView(hdmi, 30)
    drag(sameView, to: 45)
    sameView?.slider.doubleValue = 30
    sameView?.slider.sendAction(sameView?.slider.action, to: sameView?.slider.target)
    sameView?.endTracking()
    t.equal(sameCalls().count, 0, "releasing on the current level sends no DDC write")

    // Regression: audioStateChanged must rebuild the submenu by populating
    // the live submenu directly, never by reparenting items from a throwaway
    // menu (NSInternalInconsistencyException). Drive placeholder -> speakers
    // -> reordered speakers on the same submenu/note objects.
    let liveController = AppController(
        config: Config(), controls: [],
        executor: ProfileExecutor(hardware: HardwareFake(controls: [])),
        presentBlocker: { _ in })
    liveController.rebuildMenu()
    // The menu ivar is private; reach the items via the weak refs.
    let liveItem = liveController.activeSpeakerItem
    let liveSubmenu = liveItem?.submenu
    t.ok(liveItem != nil && liveSubmenu != nil, "live menu has an active-speaker submenu")
    t.equal(liveSubmenu?.items.first?.title, "No audio outputs detected",
            "live submenu starts as the placeholder")
    let noteItem = liveController.volumeNoteItem
    t.ok(noteItem != nil, "volume note item is always inserted after the slider")
    t.ok(noteItem?.isHidden == true, "note item starts hidden with no error")

    // Placeholder -> two speakers (must not throw). If reparenting regressed,
    // this path raises NSInternalInconsistencyException and aborts the run.
    liveController.audioStateChanged(AudioControlState(
        speakers: [hdmi, mac], active: hdmi,
        level: VolumeLevel(percent: 50, isMuted: false)))
    t.ok(liveItem === liveController.activeSpeakerItem, "same active-speaker item survives live update")
    t.ok(liveSubmenu === liveController.activeSpeakerItem?.submenu, "same submenu object survives live update")
    t.equal(liveController.activeSpeakerItem?.title,
            "Active Speaker: Monitor 1 (DELL S2725QC) · HDMI",
            "live title follows the new active speaker")
    t.equal(liveSubmenu?.items.map(\.title),
            ["Monitor 1 (DELL S2725QC) · HDMI", "Mac mini Speakers"],
            "live submenu rebuilt with the new speaker order")
    t.ok(liveSubmenu?.items.first?.state == .on, "live checkmark on the active speaker")
    t.ok(liveSubmenu?.items.last?.state == .off, "inactive speaker unchecked after live update")
    t.ok(liveController.volumeNoteItem === noteItem, "same note item survives live update")
    t.ok(noteItem?.isHidden == true, "note stays hidden when a level is present")

    // Membership/order churn again + unavailable reason surfaces on the note.
    liveController.audioStateChanged(AudioControlState(
        speakers: [mac, broken], active: broken, level: nil))
    t.equal(liveSubmenu?.items.map(\.title), ["Mac mini Speakers", "Fixed Output"],
            "live submenu reflects changed membership and order")
    t.ok(liveSubmenu?.items.last?.state == .on, "checkmarks move to the new active speaker")
    t.ok(noteItem?.isHidden == false, "note shows when the backend is unavailable")
    t.equal(noteItem?.title, "Device has no volume control", "note shows the unavailable reason")

    // Error surfacing: level nil + state.error shows on the note; recovery hides it.
    liveController.audioStateChanged(AudioControlState(
        speakers: [hdmi], active: hdmi, level: nil, error: "Display reports no usable volume range"))
    t.ok(noteItem?.isHidden == false, "note shows the error when level is nil")
    t.equal(noteItem?.title, "Display reports no usable volume range", "note title is the error")
    // A write/switch error surfaces even when a cached level exists.
    liveController.audioStateChanged(AudioControlState(
        speakers: [hdmi], active: hdmi, level: VolumeLevel(percent: 33, isMuted: false),
        error: "Display DEMO did not confirm the requested value"))
    t.ok(noteItem?.isHidden == false, "note shows a write error even when a cached level exists")
    t.equal(noteItem?.title, "Display DEMO did not confirm the requested value",
            "note title is the write error despite the cached level")
    liveController.audioStateChanged(AudioControlState(
        speakers: [hdmi], active: hdmi, level: VolumeLevel(percent: 33, isMuted: false)))
    t.ok(noteItem?.isHidden == true, "note hides again once a level returns")

    // Accessibility labels.
    let axView = liveController.volumeMenuView
    t.equal(axView?.muteButton.accessibilityLabel(), "Mute", "mute button has an accessibility label")
    t.equal(axView?.slider.accessibilityLabel(), "Volume", "slider has an accessibility label")

    // Nil active speaker is also disabled.
    let nilItems = AppController.volumeMenuItems(
        state: AudioControlState(speakers: speakers), onVolume: { _, _ in 0 }, onMute: { _ in })
    t.ok((nilItems.first?.view as? VolumeSliderMenuView)?.slider.isEnabled == false,
         "no active speaker disables the slider")
}

private func testMenu(_ t: AppTestRunner) {
    // Input Monitoring warning: only a mouse-switching profile, and only
    // when the running app lacks effective access.
    let displayOnlyProfile = SwitchProfile(system: "Displays", steps: [
        SwitchStep(deviceID: monitor1ID, kind: .displayInput, value: 17),
    ], expectedDepartures: [])
    t.ok(AppController.needsInputMonitoringWarning(
        profiles: [windowsProfile(monitor1Value: 18)], access: .denied),
         "denied access warns for a mouse profile")
    t.ok(AppController.needsInputMonitoringWarning(
        profiles: [windowsProfile(monitor1Value: 18)], access: .unknown),
         "unknown access warns for a mouse profile")
    t.ok(!AppController.needsInputMonitoringWarning(
        profiles: [windowsProfile(monitor1Value: 18)], access: .granted),
         "granted access shows no warning")
    t.ok(!AppController.needsInputMonitoringWarning(
        profiles: [displayOnlyProfile], access: .denied),
         "a display-only profile never warns about Input Monitoring")
    t.equal(AppController.inputMonitoringSettingsURL()?.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
            "the warning opens the Input Monitoring pane")
    t.ok(AppController.inputMonitoringHelpText.contains("toggle it off and on")
         && AppController.inputMonitoringHelpText.contains("quit and reopen"),
         "the help names the stale-grant recovery steps")

    // A resolved profile is a real "Switch to <system>" action.
    let ready = windowsProfile(monitor1Value: 18)
    let readyItem = AppController.switchItem(
        for: ready, blockers: [], controls: [], target: nil)
    t.equal(readyItem.title, "Switch to Windows", "the top item reads Switch to <system>")
    t.ok(readyItem.isEnabled, "a profile item is a real action")
    t.equal(readyItem.action.map(NSStringFromSelector), "runProfile:",
            "the item runs a profile")
    t.equal(AppController.unresolvedBlocker(ready, controls: []), nil,
            "a profile with every step resolved has no blocker")

    // An unresolved step stays clickable so the click can present a concise
    // blocker; the busy gate still disables it.
    let unresolved = windowsProfile()
    let controls = [displayControl(monitor1ID, "Monitor 1")]
    let item = AppController.switchItem(
        for: unresolved, blockers: [], controls: controls, target: nil)
    t.ok(item.isEnabled, "an unresolved profile stays clickable to show its blocker")
    var presented: [String] = []
    let blocker = AppController.profileBlocker(unresolved, controls: controls) {
        presented.append($0)
    }
    t.ok(blocker?.contains("Monitor 1") == true && blocker?.contains("Settings") == true,
         "the blocker names the device and where to fix it")
    t.ok(blocker?.contains("an input") == true, "the blocker names the missing input")
    t.ok(blocker?.contains("displayInput") == false, "the blocker avoids raw kinds")
    t.ok(blocker?.contains("Nothing was written") == true,
         "the blocker says nothing was written")
    t.equal(presented, [blocker ?? ""], "the click presents the blocker")
    let sameName = AppController.unresolvedBlocker(
        SwitchProfile(system: "Windows", steps: [
            SwitchStep(deviceID: monitor1ID, kind: .displayInput, value: nil),
        ]),
        controls: [displayControl(monitor1ID, "Monitor"), displayControl(monitor2ID, "Monitor")],
        customNames: [monitor1ID: "Monitor 1", monitor2ID: "Monitor 2"])
    t.ok(sameName?.contains("Monitor 1 (Monitor)") == true && sameName?.contains("display:") == false,
         "a duplicate monitor name is disambiguated by its configured label, never a raw key")
    let fake = HardwareFake(controls: [])
    _ = ProfileExecutor(hardware: fake).run(profile: unresolved)
    t.ok(fake.applied.isEmpty, "an unresolved profile writes nothing")

    // The actual menu action stops at the blocker: one presentation, no
    // control scan and no write, even with hardware wired behind the executor.
    let fakeHardware = HardwareFake(controls: [])
    presented = []
    let controller = AppController(
        config: Config(profiles: [unresolved]),
        controls: controls,
        executor: ProfileExecutor(hardware: fakeHardware),
        presentBlocker: { presented.append($0) })
    let clickItem = AppController.switchItem(
        for: unresolved, blockers: [], controls: controls, target: controller)
    _ = controller.perform(NSSelectorFromString("runProfile:"), with: clickItem)
    t.equal(presented.count, 1, "the menu action presents exactly one blocker")
    t.equal(fakeHardware.controlsCalls, 0, "the unresolved click scans no controls")
    t.ok(fakeHardware.applied.isEmpty, "the unresolved click writes nothing")
    let busyItem = AppController.switchItem(
        for: unresolved, blockers: ["A command is already running"],
        controls: controls, target: nil)
    t.ok(!busyItem.isEnabled, "the busy gate still disables the switch item")

    // Controls sit under one Monitors & Mice menu, monitors first.
    let monitors = [
        displayControl(monitor2ID, "Monitor 2", current: 17),
        displayControl(monitor1ID, "Monitor 1"),
    ]
    let mice = [mouseControl()]
    let controlsItem = AppController.controlsMenu(
        monitors: monitors, logitechs: mice, blockers: [], target: nil)
    t.equal(controlsItem?.title, "Monitors & Mice", "controls sit under Monitors & Mice")
    t.equal(controlsItem?.submenu?.items.map(\.title) ?? [],
            ["Monitor 2", "Monitor 1", "Mouse"],
            "each monitor and pointer keeps its own submenu")
    let usbc = controlsItem?.submenu?.items.first?.submenu?.items.first
    t.equal(usbc?.title, "USB-C", "input choices are the submenu rows")
    t.ok(usbc?.state == .off, "a non-current input is unchecked")
    t.ok(controlsItem?.submenu?.items.first?.submenu?.items[1].state == .on,
         "the current input is checked")
    t.equal(usbc?.representedObject as? SwitchStep,
            SwitchStep(deviceID: monitor2ID, kind: .displayInput, value: 27),
            "a choice runs the exact control step")
    t.equal(usbc?.action.map(NSStringFromSelector), "runStep:",
            "a choice runs one step")
    let blocked = AppController.controlsMenu(
        monitors: monitors, logitechs: mice,
        blockers: ["A command is already running"], target: nil)
    t.ok(blocked?.submenu?.items.allSatisfy {
        $0.submenu?.items.allSatisfy { !$0.isEnabled } == true
    } == true, "the busy gate disables every choice")
    t.equal(AppController.controlsMenu(
        monitors: [], logitechs: [], blockers: [], target: nil), nil,
        "no detected controls yields no menu")

    let alreadyPrefixed = AppController.switchItem(
        for: SwitchProfile(system: "Switch to Linux", steps: []),
        blockers: [], controls: [], target: nil)
    t.equal(alreadyPrefixed.title, "Switch to Linux",
            "a system already prefixed with Switch to is not doubled")

    // Notifications rows are clickable and open the app's Notifications pane.
    let deniedItem = NSMenuItem()
    controller.configureNotificationsItem(deniedItem, status: .denied)
    t.ok(deniedItem.isEnabled, "Notifications Off row is clickable")
    t.equal(deniedItem.action.map(NSStringFromSelector), "openNotificationSettings",
            "Notifications Off opens System Settings")
    let allowedItem = NSMenuItem()
    controller.configureNotificationsItem(allowedItem, status: .authorized)
    t.ok(allowedItem.isEnabled, "Notifications On row is also clickable")
    t.equal(allowedItem.action.map(NSStringFromSelector), "openNotificationSettings",
            "Notifications On opens System Settings")
    let settings = AppController.notificationSettingsURL(bundleID: "example.fixture.app")
    t.equal(settings?.absoluteString,
            "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=example.fixture.app",
            "the Notifications row targets the bundle's settings pane")

    // Style B alert presentation: normal -> B (non-template colored, no title) -> normal.
    var loadedNames: [(String, Bool)] = []
    let fakeLoader: (String, Bool, String) -> NSImage? = { name, isTemplate, desc in
        loadedNames.append((name, isTemplate))
        let img = NSImage(size: NSSize(width: 18, height: 18))
        img.isTemplate = isTemplate
        img.accessibilityDescription = desc
        return img
    }
    let normalPres = AppController.statusBarPresentation(
        state: .monitoring, missingCount: 0, configError: nil, iconLoader: fakeLoader)
    t.ok(normalPres.isTemplate, "normal monitoring icon is a monochrome template")
    t.equal(normalPres.title, "", "normal monitoring has no status bar title text")
    t.equal(loadedNames.last?.0, "menu-normal", "normal monitoring loads the Eye Swap template")

    let alertPres = AppController.statusBarPresentation(
        state: .away, missingCount: 1, configError: nil, iconLoader: fakeLoader)
    t.ok(!alertPres.isTemplate, "Style B alert icon is non-template (colored)")
    t.equal(alertPres.image?.isTemplate, false, "Style B alert NSImage sets isTemplate=false")
    t.equal(alertPres.title, "", "Style B never puts title text in the menu bar")
    t.equal(loadedNames.last?.0, "menu-alert-colored", "Style B loads the colored Eye Swap alert icon")

    let recoveredPres = AppController.statusBarPresentation(
        state: .monitoring, missingCount: 0, configError: nil, iconLoader: fakeLoader)
    t.ok(recoveredPres.isTemplate, "reconnect restores template monitoring icon")
    t.equal(recoveredPres.title, "", "reconnect keeps status bar title empty")

    if Bundle.main.bundleURL.pathExtension == "app" {
        t.ok(Bundle.main.url(forResource: "AppIcon", withExtension: "icns") != nil,
             "the app bundle ships AppIcon.icns")
        t.ok(AppController.bundledIcon(named: "menu-normal", isTemplate: true, description: "test") != nil,
             "the app bundle ships the refined Eye Swap normal glyph")
        t.ok(AppController.bundledIcon(named: "menu-alert-colored", isTemplate: false, description: "test") != nil,
             "the app bundle ships the colored Eye Swap alert glyph")
    }

    // Confirmed unsuppressed disconnects drive both red Style B icon and red
    // dropdown header rows (even while away); suppressed departures do not;
    // reconnect clears both.
    let t0 = Date(timeIntervalSince1970: 1_700_000_000) // 2023-11-14 22:13:20 UTC
    var watchEngine = MonitorEngine(timing: MonitorTiming(startupGrace: 0, absenceConfirm: 2), start: t0)
    let kb = DeskDevice(id: "usb:kb", name: "Fixture Keyboard", category: .keyboard)
    let cam = DeskDevice(id: "usb:cam", name: "Fixture Cam", category: .webcam)
    _ = watchEngine.scanSucceeded([kb, cam], alerts: ["usb:kb": true, "usb:cam": true], at: t0)
    _ = watchEngine.tick(at: t0.addingTimeInterval(1))
    _ = watchEngine.beginSwitch(expectedDepartures: ["usb:kb"], at: t0.addingTimeInterval(1))
    _ = watchEngine.switchSucceeded(at: t0.addingTimeInterval(2))
    // Expected keyboard leaves (suppressed) while unrelated webcam also drops (unsuppressed).
    let dropTime = t0.addingTimeInterval(3)
    _ = watchEngine.scanSucceeded([], alerts: ["usb:kb": true, "usb:cam": true], at: dropTime)
    let alertEffects = watchEngine.scanSucceeded([], alerts: ["usb:kb": true, "usb:cam": true], at: dropTime.addingTimeInterval(2))
    t.ok(alertEffects.contains(.notifyMissing("usb:cam", "Fixture Cam")),
         "unexpected webcam disconnect still notifies during handoff")
    t.equal(watchEngine.confirmedMissingEntries.map(\.id), ["usb:cam"],
            "only the unsuppressed webcam enters confirmedMissingEntries")
    t.equal(watchEngine.confirmedMissingEntries.first?.since, dropTime,
            "confirmedMissingEntries records the original absence timestamp")
    let whileAwayPres = AppController.statusBarPresentation(
        state: watchEngine.icon,
        missingCount: watchEngine.confirmedMissingEntries.count,
        configError: nil,
        iconLoader: fakeLoader)
    t.ok(!whileAwayPres.isTemplate && whileAwayPres.title.isEmpty,
         "an unsuppressed disconnect shows the colored Style B icon even while awaiting/away")

    let headerItems = AppController.disconnectedHeaderItems(
        for: watchEngine.confirmedMissingEntries, timeZone: TimeZone(secondsFromGMT: 0)!)
    t.equal(headerItems.count, 1, "one red header row is generated for the missing webcam")
    t.equal(headerItems.first?.title, "⚠ Disconnected: Fixture Cam (since 22:13)",
            "header row names the device and original disconnect HH:mm")
    let headerColor = headerItems.first?.attributedTitle?.attribute(
        .foregroundColor, at: 0, effectiveRange: nil) as? NSColor
    t.equal(headerColor, NSColor.systemRed, "header row uses red foreground color")
    t.equal(headerItems.first?.isEnabled, false, "header row is informational (disabled)")

    // Reconnect clears confirmedMissingEntries and header items.
    _ = watchEngine.scanSucceeded([cam], alerts: ["usb:kb": true, "usb:cam": true], at: dropTime.addingTimeInterval(4))
    t.ok(watchEngine.confirmedMissingEntries.isEmpty, "reconnecting the webcam clears missing entries")
    t.ok(AppController.disconnectedHeaderItems(for: watchEngine.confirmedMissingEntries).isEmpty,
         "reconnecting clears the dropdown disconnect header")

    // Cold-start missing device (saved alert ID never scanned in this launch)
    // still drives confirmedMissing, Style B icon, and dropdown header fallback.
    var coldEngine = MonitorEngine(timing: MonitorTiming(startupGrace: 0, absenceConfirm: 2), start: t0)
    _ = coldEngine.scanSucceeded([], alerts: ["usb:missing-cam": true], at: t0)
    _ = coldEngine.scanSucceeded([], alerts: ["usb:missing-cam": true], at: t0.addingTimeInterval(2))
    t.equal(coldEngine.confirmedMissingEntries.map(\.id), ["usb:missing-cam"],
            "a cold-start missing device enters confirmedMissingEntries")
    t.equal(coldEngine.confirmedMissingEntries.first?.name, "usb:missing-cam",
            "a never-seen cold-start device falls back to its ID for display")
    t.equal(coldEngine.icon, .missing, "cold-start missing device sets the missing icon")
    let coldHeader = AppController.disconnectedHeaderItems(
        for: coldEngine.confirmedMissingEntries,
        cachedNames: ["usb:missing-cam": "Fixture Cam"],
        timeZone: TimeZone(secondsFromGMT: 0)!)
    t.equal(coldHeader.first?.title, "⚠ Disconnected: Fixture Cam (since 22:13)",
            "cold-start missing device uses cached product name instead of raw key")
    let uncachedColdHeader = AppController.disconnectedHeaderItems(
        for: coldEngine.confirmedMissingEntries, timeZone: TimeZone(secondsFromGMT: 0)!)
    t.equal(uncachedColdHeader.first?.title, "⚠ Disconnected: USB Device (since 22:13)",
            "cold-start missing device with no cache falls back to friendly type, never raw key")
    t.equal(coldEngine.statusText, "Monitoring",
            "statusText omits the duplicate grey Missing: summary row")

    // Custom device names format identical monitors distinctly in controls and headers.
    let names = ["display:M1": "Monitor 1", "display:M2": "Monitor 2"]
    t.equal(Config.displayName(for: "display:M1", productName: "DELL S2725QC", customNames: names),
            "Monitor 1 (DELL S2725QC)", "custom label prefixes the product name")
    t.equal(Config.displayName(for: "display:M3", productName: "DELL S2725QC", customNames: names),
            "DELL S2725QC", "unlabeled device keeps its product name")
    let labeledMenu = AppController.controlsMenu(
        monitors: [
            DeviceControl(
                device: DeskDevice(id: "display:M2", name: "DELL S2725QC", category: .display),
                kind: .displayInput, choices: [DeviceChoice(value: 27, name: "USB-C")], current: 27),
            DeviceControl(
                device: DeskDevice(id: "display:M1", name: "DELL S2725QC", category: .display),
                kind: .displayInput, choices: [DeviceChoice(value: 17, name: "HDMI 1")], current: 17),
        ],
        logitechs: [],
        blockers: [],
        customNames: names,
        target: nil)
    t.equal(labeledMenu?.submenu?.items.map(\.title),
            ["Monitor 1 (DELL S2725QC)", "Monitor 2 (DELL S2725QC)"],
            "Monitors & Mice uses configured labels in deterministic order")

    // Auto-prune unwatched absent devices after >60s; keep watched absent devices.
    var pruneEngine = MonitorEngine(
        timing: MonitorTiming(startupGrace: 0, absenceConfirm: 2, unwatchedPruneAfter: 60),
        start: t0)
    let watched = DeskDevice(id: "usb:watched", name: "Fixture Cam", category: .webcam)
    let unwatched = DeskDevice(id: "display:TEMP", name: "Transient Panel", category: .display)
    _ = pruneEngine.scanSucceeded(
        [watched, unwatched], alerts: ["usb:watched": true, "display:TEMP": false], at: t0)
    _ = pruneEngine.scanSucceeded(
        [], alerts: ["usb:watched": true, "display:TEMP": false], at: t0.addingTimeInterval(1))
    _ = pruneEngine.tick(at: t0.addingTimeInterval(59))
    t.ok(pruneEngine.devices["display:TEMP"] != nil,
         "unwatched device stays within the 60s prune window")
    _ = pruneEngine.tick(at: t0.addingTimeInterval(62))
    t.ok(pruneEngine.devices["display:TEMP"] == nil,
         "unwatched absent device is pruned after >60s")
    t.ok(pruneEngine.devices["usb:watched"] != nil,
         "watched absent device is retained as missing past 60s")

    // HIG Settings window: NavigationSplitView + Form(.grouped) sections,
    // autosave (no Save button), mice auto-sorted last, custom monitor labels,
    // and fixed non-fullscreen window.
    var savedSnapshots: [[SwitchProfile]] = []
    let mouseStep = SwitchStep(deviceID: "bluetooth:fix-mx", kind: .logitechChannel, value: 1)
    let mon2Step = SwitchStep(deviceID: "display:M2", kind: .displayInput, value: 27)
    let mon1Step = SwitchStep(deviceID: "display:M1", kind: .displayInput, value: nil)
    let initialProfile = SwitchProfile(
        system: "Windows",
        steps: [mouseStep, mon2Step, mon1Step],
        expectedDepartures: ["usb:kb"])
    let settingsControls = [
        DeviceControl(
            device: DeskDevice(id: "display:M1", name: "DELL S2725QC", category: .display),
            kind: .displayInput,
            choices: [DeviceChoice(value: 27, name: "USB-C"), DeviceChoice(value: 17, name: "HDMI 1")],
            current: 27),
        DeviceControl(
            device: DeskDevice(id: "display:M2", name: "DELL S2725QC", category: .display),
            kind: .displayInput,
            choices: [DeviceChoice(value: 27, name: "USB-C"), DeviceChoice(value: 17, name: "HDMI 1")],
            current: 17),
        DeviceControl(
            device: DeskDevice(id: "bluetooth:fix-mx", name: "MX Master 3", category: .pointer),
            kind: .logitechChannel,
            choices: [DeviceChoice(value: 1, name: "Channel 1"), DeviceChoice(value: 2, name: "Channel 2")],
            current: 2),
    ]
    let settingsDevices = [
        DeskDevice(id: "usb:kb", name: "Fixture Keyboard", category: .keyboard),
        DeskDevice(id: "display:M1", name: "DELL S2725QC", category: .display),
        DeskDevice(id: "display:M2", name: "DELL S2725QC", category: .display),
        DeskDevice(id: "bluetooth:fix-mx", name: "MX Master 3", category: .pointer),
    ]
    let (settingsWindow, settingsStore) = SettingsWindowController.makeWindow(
        profiles: [initialProfile],
        controls: settingsControls,
        devices: settingsDevices,
        customNames: names,
        onSave: { updated in
            savedSnapshots.append(updated)
            return true
        })
    t.equal(settingsWindow.title, "SwitchWatch Settings", "Settings window keeps its title")
    t.ok(!settingsWindow.styleMask.contains(.resizable), "Settings window uses a fixed size")
    t.ok(settingsWindow.collectionBehavior.contains(.fullScreenNone),
         "Settings window disables full-screen")
    t.equal(settingsStore.selectedProfile?.steps.map(\.kind),
            [.displayInput, .displayInput, .logitechChannel],
            "Settings auto-sorts mouse steps last")
    t.equal(settingsStore.displayName(for: "display:M1"), "Monitor 1 (DELL S2725QC)",
            "Settings labels Monitor 1 with its configured name")
    t.equal(settingsStore.displayName(for: "display:M2"), "Monitor 2 (DELL S2725QC)",
            "Settings labels Monitor 2 with its configured name")
    t.equal(settingsStore.displayName(for: "bluetooth:fix-mx"), "MX Master 3",
            "Settings resolves mouse product name even from inventory")

    // Autosave triggers immediately on target edit and expected-departure toggle.
    settingsStore.updateStepTarget(at: 1, value: 17)
    t.equal(savedSnapshots.last?.first?.steps[1].value, 17,
            "selecting a target autosaves the profile")
    settingsStore.setExpectedDeparture("bluetooth:fix-mx", included: true)
    t.ok(savedSnapshots.last?.first?.expectedDepartures.contains("bluetooth:fix-mx") == true,
         "toggling an expected departure autosaves immediately")
    settingsStore.selectedStepIndex = 1
    t.ok(!settingsStore.canMoveSelectedStep(delta: 1),
         "a display step cannot move below a mouse step")

    // Blocker regressions: blank name stays in draft without blocking other
    // profiles' autosave, switching profiles clears selectedStepIndex, adding a
    // mouse step pre-checks expectedDepartures, and offline channel choices stay bounded.
    settingsStore.addProfile()
    let secondID = settingsStore.selectedProfileID
    t.equal(settingsStore.selectedStepIndex, nil, "adding a profile clears step selection")
    settingsStore.addStep(control: settingsControls[2]) // MX Master 3
    t.ok(settingsStore.isExpectedDeparture("bluetooth:fix-mx"),
         "adding a Logitech pointer step auto-checks it in expectedDepartures")
    settingsStore.selectedStepIndex = 0
    settingsStore.updateSelectedName("")
    t.ok(settingsStore.saveError != nil, "blank name shows an inline save hint")
    settingsStore.selectedProfileID = initialProfile.id
    t.equal(settingsStore.selectedStepIndex, nil,
            "switching profiles clears stale step selection")
    let beforeCount = savedSnapshots.count
    settingsStore.updateStepTarget(at: 0, value: 17)
    t.equal(savedSnapshots.count, beforeCount + 1,
            "a blank draft on another profile never blocks autosave on the selected profile")
    t.ok(savedSnapshots.last?.contains { $0.id == secondID && !$0.system.isEmpty } == true,
         "the other profile retains its last valid saved name")
    let hugeStep = SwitchStep(deviceID: "bluetooth:offline", kind: .logitechChannel, value: 999_999)
    t.equal(settingsStore.choices(for: hugeStep).count, 3,
            "offline channel picker stays bounded on out-of-range saved values")

    // UI must NEVER display a raw stable key ^(bluetooth|usb|display|edid):
    // even when devices are offline. Cached product names take priority over
    // generic friendly fallbacks.
    let offlineStore = SettingsStore(
        profiles: [SwitchProfile(
            system: "Windows",
            steps: [
                SwitchStep(deviceID: "display:OFFLINE1", kind: .displayInput, value: 27),
                SwitchStep(deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: 1),
            ],
            expectedDepartures: [
                "usb:046d-094c-offline",
                "edid:10AC0000",
                "bluetooth:aabbccddeeff",
                "display:OFFLINE1",
            ])],
        controls: [],
        devices: [],
        customNames: ["display:OFFLINE1": "Monitor 1"],
        cachedNames: [
            "bluetooth:aabbccddeeff": "MX Master 3",
            "usb:046d-094c-offline": "Brio 100",
            "display:OFFLINE1": "DELL S2725QC",
        ])
    let rawKeyPattern = try! NSRegularExpression(pattern: "^(bluetooth|usb|display|edid):", options: .caseInsensitive)
    let renderedLabels = offlineStore.allDevices.map { offlineStore.displayName(for: $0) }
        + (offlineStore.selectedProfile?.steps.map { offlineStore.displayName(for: $0.deviceID) } ?? [])
    for label in renderedLabels {
        let range = NSRange(label.startIndex..<label.endIndex, in: label)
        t.ok(rawKeyPattern.firstMatch(in: label, range: range) == nil,
             "rendered label '\(label)' never exposes a raw device key")
    }
    t.equal(offlineStore.displayName(for: "bluetooth:aabbccddeeff"), "MX Master 3",
            "offline Logitech mouse uses cached product name")
    t.equal(offlineStore.displayName(for: "usb:046d-094c-offline"), "Brio 100",
            "offline USB webcam uses cached product name")
    t.equal(offlineStore.displayName(for: "display:OFFLINE1"), "Monitor 1 (DELL S2725QC)",
            "offline monitor combines custom label and cached product name")
    t.equal(offlineStore.displayName(for: "edid:10AC0000"), "Display",
            "uncached offline EDID key falls back to friendly Display label")
    t.equal(Config.friendlyName(for: "usb:1234", productName: "USB Device",
                                cachedNames: ["usb:1234": "Fixture Cam"]),
            "Fixture Cam",
            "a generic live placeholder never overrides a specific cached product name")

    // Blocker messages and offline workflow reports also never expose raw keys.
    let offlineBlocker = AppController.unresolvedBlocker(
        SwitchProfile(system: "Windows", steps: [
            SwitchStep(deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: nil),
        ]),
        controls: [],
        cachedNames: ["bluetooth:aabbccddeeff": "MX Master 3"])
    t.ok(offlineBlocker?.contains("MX Master 3") == true
            && offlineBlocker?.contains("bluetooth:") == false,
         "unresolvedBlocker uses cached friendly name and never exposes raw key")
    let offlineReport = ProfileExecutor(hardware: HardwareFake(controls: [])).run(
        profile: SwitchProfile(system: "Windows", steps: [
            SwitchStep(deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: 1),
        ]),
        cachedNames: ["bluetooth:aabbccddeeff": "MX Master 3"])
    t.ok(offlineReport.steps.first?.detail.contains("MX Master 3") == true
            && offlineReport.steps.first?.detail.contains("bluetooth:") == false,
         "offline preflight report uses cached friendly name and never exposes raw key")

    // Apply-time error embedding a raw device ID is scrubbed to the friendly name.
    struct RawIDApplyError: LocalizedError {
        let id: String
        var errorDescription: String? { "No connected HID++ device reports the stable ID \"\(id)\"." }
    }
    struct ApplyFailHardware: DeviceHardwareType {
        let control: DeviceControl
        func inventory() throws -> [DeskDevice] { [control.device] }
        func controlScan() throws -> ControlScan { ControlScan(controls: [control]) }
        func apply(_ step: SwitchStep) throws { throw RawIDApplyError(id: step.deviceID) }
    }
    let applyFailControl = DeviceControl(
        device: DeskDevice(id: "bluetooth:aabbccddeeff", name: "Bluetooth Device", category: .pointer),
        kind: .logitechChannel,
        choices: [DeviceChoice(value: 1, name: "Channel 1"), DeviceChoice(value: 2, name: "Channel 2")],
        current: 2)
    let applyFailReport = ProfileExecutor(hardware: ApplyFailHardware(control: applyFailControl)).run(
        profile: SwitchProfile(system: "Windows", steps: [
            SwitchStep(deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: 1),
        ]),
        cachedNames: ["bluetooth:aabbccddeeff": "MX Master 3"])
    let failedStep = applyFailReport.steps.last
    t.ok(failedStep?.title.contains("MX Master 3") == true
            && failedStep?.title.contains("bluetooth:") == false,
         "apply-error report title uses cached friendly name over generic live placeholder")
    t.ok(failedStep?.detail.contains("MX Master 3") == true
            && failedStep?.detail.contains("bluetooth:") == false,
         "apply-error report detail scrubs raw device ID to friendly name")

    // Force SwiftUI hosting layout offscreen and walk the NSWindow accessibility
    // tree to assert the macOS HIG sections exist and the legacy Save button is gone.
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    app.finishLaunching()
    settingsWindow.setFrame(NSRect(x: -20000, y: -20000, width: 740, height: 520), display: true)
    settingsWindow.orderBack(nil)
    defer { settingsWindow.orderOut(nil) }
    settingsWindow.layoutIfNeeded()
    settingsWindow.contentView?.layoutSubtreeIfNeeded()
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    var axStrings: [String] = []
    var visited = Set<ObjectIdentifier>()
    func collectAX(_ element: Any) {
        guard let obj = element as? NSObject, visited.insert(ObjectIdentifier(obj)).inserted else { return }
        for sel in [
            #selector(NSAccessibilityProtocol.accessibilityTitle),
            #selector(NSAccessibilityProtocol.accessibilityLabel),
            #selector(NSAccessibilityProtocol.accessibilityValue),
        ] where obj.responds(to: sel) {
            if let str = obj.perform(sel)?.takeUnretainedValue() as? String, !str.isEmpty {
                axStrings.append(str)
            }
        }
        let childSel = #selector(NSAccessibilityProtocol.accessibilityChildren)
        if obj.responds(to: childSel),
           let children = obj.perform(childSel)?.takeUnretainedValue() as? [Any] {
            for child in children { collectAX(child) }
        }
        if let view = obj as? NSView {
            for sub in view.subviews { collectAX(sub) }
        }
    }
    collectAX(settingsWindow)
    t.equal(SettingsWindowController.sectionTitles,
            ["Name", "Steps", "Devices that leave with this profile"],
            "Settings defines the three macOS HIG form sections")
    t.ok(axStrings.contains("Windows"),
         "hosted SwiftUI Settings window materializes the active profile in AX")
    t.ok(!axStrings.contains("Save Profiles"), "Settings AX tree has no legacy Save button")
}

// MARK: - Suite entry point

/// Returns 0 on success, or the number of failed checks. The headless test
/// mode combines this with the sibling DDC, peripheral and mouse suites.
func runAppTests() throws -> Int {
    let t = AppTestRunner("App")
    try testConfig(t)
    try testPendingBindings(t)
    try testFirstProfile(t)
    testExecutor(t)
    testReporting(t)
    testMonitor(t)
    testGating(t)
    testAudioMenu(t)
    testMenu(t)
    testHeadlessArguments(t)
    testAlertRegressions(t)
    return t.finish()
}
