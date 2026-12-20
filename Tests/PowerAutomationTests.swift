import AppKit

func checkPowerAutomation(_ t: AppTestRunner) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("state.json")
    let first = DisplayIdentity(serial: "A", name: "Left", fallback: "1")
    let second = DisplayIdentity(serial: "B", name: "Right", fallback: "2")
    var displays = [first]
    var writes: [String] = []
    var current: [String: DisplayPowerState] = ["A": .on, "B": .on]
    var failure: DDCServiceError?
    let hardware = DeviceHardware(sources: .init(
        displays: { displays },
        readDisplayPower: { serial in
            if serial == "A", let failure { throw failure }
            return current[serial] ?? .unknown
        },
        setDisplayPower: { serial, target in
            writes.append(serial + target.rawValue)
            if serial == "A", let failure { throw failure }
            current[serial] = target.state
        }))
    func run(_ action: PowerAutomationAction, _ cycle: String? = nil) -> PowerAutomationResponse {
        PowerAutomationCoordinator(hardware: hardware, stateURL: url).perform(.init(action: action, cycle: cycle))
    }
    t.equal(run(.off).httpStatus, 400, "no internal off without cycle")
    t.equal(run(.off, "night").results.first?.state, .off, "off confirmed")
    current["A"] = .on
    t.equal(run(.off, "night").results.first?.outcome, .skipped, "manual wake survives relaunch and retry")
    t.equal(run(.status).results.first?.state, .on, "status observes manual wake")
    failure = .powerOffSent
    t.equal(run(.off, "leave").results.first?.outcome, .sentUnverified, "sent without readback")
    failure = .childFailed("unreachable")
    let unreadable = run(.off, "leave")
    t.ok(!unreadable.ok && unreadable.results.first?.outcome == .sentUnverified,
         "a failed retry read preserves the original unverified write")
    failure = nil
    _ = run(.off, "night")
    t.equal(writes, ["Aoff", "Aoff"], "no repeat for stale events or failed reads")
    displays = [first, second]
    failure = .unverified("timeout")
    let mixed = run(.on, "home")
    t.equal(mixed.results.map(\.outcome), [.unverified, .confirmed], "power-on timeout does not hide the other display")
    t.ok(!mixed.ok, "partial success is not confirmation")
    _ = run(.on, "home")
    t.equal(writes.count, 4, "an arrival retry does not resend after timeout")
    failure = .childFailed("write rejected")
    let failed = run(.off, "partial")
    t.equal(failed.results.map(\.outcome), [.failed, .confirmed], "one display fails while the other succeeds")
    failure = nil
    let retry = run(.off, "partial")
    t.ok(!retry.ok && retry.results.map(\.outcome) == [.failed, .skipped], "a retry does not disguise a failed write")
    t.equal(retry.results.map(\.state), [.on, .off], "a duplicate reads each monitor independently")
    t.equal(writes.count, 6, "partial failure is not blindly retried")
    displays = [second]
    t.ok(!run(.off, "night-two").ok, "a later night preserves an unreachable display")
    t.equal(run(.on).results.map(\.outcome), [.confirmed, .failed], "disappearing panel is not silently ignored")
    displays = [first, first, .init(serial: nil, name: "Unidentified", fallback: "3"),
                .init(serial: "C", name: "Internal", fallback: "4", builtin: true)]
    t.ok(!run(.off, "ambiguous").ok, "ambiguous targets fail")
    displays = []
    t.ok(!run(.on).ok, "no displays is not success")
    displays = [first]
    try Data("broken".utf8).write(to: url)
    t.equal(run(.off, "new").httpStatus, 503, "bad history fails closed")
    t.equal(writes.count, 8, "ambiguous, missing, and unsafe targets write nothing")

    let app = AppController(config: Config(), controls: [], executor: ProfileExecutor(hardware: hardware), presentBlocker: { _ in })
    app.powerCoordinator = PowerAutomationCoordinator(hardware: hardware, stateURL: folder.appendingPathComponent("app.json"))
    var completed = false
    app.runPower(.init(action: .status, cycle: nil)) { completed = $0.ok }
    var blocked = false
    app.runPower(.init(action: .off, cycle: "busy")) { blocked = $0.httpStatus == 409 }
    t.ok(blocked, "reject overlapping commands rather than queueing a late power-off")
    let deadline = Date().addingTimeInterval(2)
    while !completed && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    t.ok(completed && writes.count == 8, "read-only request completes on the app queue")
    let item = NSMenuItem()
    item.representedObject = SwitchStep(deviceID: "display:A", kind: .displayInput, value: 17)
    _ = app.perform(NSSelectorFromString("runStep:"), with: item)
    var rejection: Int?
    app.runPower(.init(action: .off, cycle: "conflict")) { rejection = $0.httpStatus }
    t.equal(rejection, 409, "manual input switch blocks a simultaneous remote power action")
    waitFor { app.lastReport != nil }

    let arrival = PowerAutomationCoordinator(hardware: hardware, stateURL: folder.appendingPathComponent("arrival.json"))
    let home = PowerAutomationRequest(action: .on, cycle: "home")
    displays = [first, second]
    failure = .childFailed("rejected")
    t.equal(arrival.perform(home).results.map(\.outcome), [.failed, .confirmed], "arrival without prior off")
    failure = nil
    displays = [second]
    let partial = arrival.perform(home)
    t.ok(!partial.ok && partial.results.contains { $0.deviceID == "display:A" && $0.outcome == .failed },
         "retry includes an absent display that failed the original arrival")
    displays = []
    t.equal(arrival.perform(home).results.map(\.outcome), [.failed, .unverified],
            "retry retains both displays even when neither is reachable")
    t.equal(writes.count, 10, "retries never repeat arrival writes")

    func waitFor(_ done: () -> Bool) {
        let limit = Date().addingTimeInterval(2)
        while !done() && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }
    let state = folder.appendingPathComponent("save-failure.json")
    let fault = DeviceHardware(sources: .init(displays: { [first] }, setDisplayPower: { _, _ in
        // Replace the reservation with a directory so only the final atomic save fails.
        try FileManager.default.moveItem(at: state, to: folder.appendingPathComponent("reservation.json"))
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
    }))
    let reporting = AppController(config: Config(), controls: [], executor: ProfileExecutor(hardware: fault), presentBlocker: { _ in })
    reporting.powerCoordinator = PowerAutomationCoordinator(hardware: fault, stateURL: state)
    var save: PowerAutomationResponse?
    reporting.runPower(home) { save = $0 }
    waitFor { save != nil }
    t.ok(save?.httpStatus == 500 && save?.ok == false && save?.results.first?.outcome == .confirmed,
         "history save fails after display confirmation")
    t.ok(reporting.lastReport?.steps.contains { $0.status == .failed && $0.detail == save?.message } == true,
         "menu reports the save failure alongside the hardware result")

    let recovered = PowerAutomationCoordinator(hardware: hardware, stateURL: folder.appendingPathComponent("reservation.json"))
    let replay = recovered.perform(home)
    t.ok(!replay.ok && replay.results.map(\.deviceID) == ["display:A"] && replay.results.first?.outcome == .unverified,
         "interrupted event retains its original display even when offline")
    displays = [first]
    t.ok(!recovered.perform(home).ok && writes.count == 10, "recovery does not repeat an uncertain write after reconnection")

    let profile = SwitchProfile(system: "Desk", steps: [], expectedDepartures: ["mouse"])
    let handoff = AppController(config: Config(profiles: [profile]), controls: [], executor: ProfileExecutor(hardware: hardware),
                                presentBlocker: { _ in })
    handoff.powerCoordinator = arrival
    let start = NSMenuItem()
    start.representedObject = profile.id.uuidString
    _ = handoff.perform(NSSelectorFromString("runProfile:"), with: start)
    waitFor { handoff.lastReport != nil }
    let original = handoff.lastReport
    var status: PowerAutomationResponse?
    handoff.runPower(.init(action: .status, cycle: nil)) { status = $0 }
    waitFor { status != nil }
    t.ok(original?.commandSent == true && status?.ok == true && handoff.lastReport == original && handoff.lastReportTitle == "Desk",
         "read-only status leaves the handoff report intact during departure confirmation")
    var blockedPower: PowerAutomationResponse?
    handoff.runPower(.init(action: .off, cycle: "handoff")) { blockedPower = $0 }
    waitFor { blockedPower != nil }
    t.ok(blockedPower?.httpStatus == 409 && handoff.lastReport == original && writes.count == 10,
         "a pending departure warning cannot attach to an intervening power write")
}
