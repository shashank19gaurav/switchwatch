import AppKit
import Foundation

struct DisplaySleepCall: Equatable {
    let executable: URL
    let arguments: [String]
    let timeout: TimeInterval
}

final class DisplaySleepFakeRunner: ProcessRunning {
    var calls: [DisplaySleepCall] = []
    var handler: (URL, [String], TimeInterval) throws -> ProcessOutput = { _, _, _ in
        ProcessOutput(status: 0, stdout: "", stderr: "")
    }

    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        calls.append(DisplaySleepCall(executable: executable, arguments: arguments, timeout: timeout))
        return try handler(executable, arguments, timeout)
    }
}

final class DisplaySleepFakeState {
    var current: DisplayPowerState
    var scripted: [DisplayPowerState] = []
    private(set) var readCount = 0

    init(_ current: DisplayPowerState) { self.current = current }

    func read() -> DisplayPowerState {
        readCount += 1
        if !scripted.isEmpty { current = scripted.removeFirst() }
        return current
    }
}

func makeDisplaySleepCoordinator(
    runner: DisplaySleepFakeRunner, state: DisplaySleepFakeState, url: URL
) -> PowerAutomationCoordinator {
    PowerAutomationCoordinator(
        displaySleep: DisplaySleep(runner: runner, readState: state.read, delay: { _ in }),
        stateURL: url)
}

func checkPowerAutomation(_ t: AppTestRunner) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("state.json")
    let runner = DisplaySleepFakeRunner()
    let state = DisplaySleepFakeState(.on)
    let coordinator = makeDisplaySleepCoordinator(runner: runner, state: state, url: url)
    func run(_ action: PowerAutomationAction, _ cycle: String? = nil) -> PowerAutomationResponse {
        coordinator.perform(.init(action: action, cycle: cycle))
    }

    t.equal(run(.off).httpStatus, 400, "off still requires a cycle")
    t.equal(runner.calls.count, 0, "validation sends no command")
    t.equal(DisplaySleep.aggregate([]), .unknown, "no online displays is unknown")
    t.equal(DisplaySleep.aggregate([false, false]), .on, "all awake displays aggregate to on")
    t.equal(DisplaySleep.aggregate([true, true]), .off, "all asleep displays aggregate to off")
    t.equal(DisplaySleep.aggregate([false, true]), .unknown, "mixed displays aggregate to unknown")
    let initial = run(.status)
    t.equal(initial.results.count, 1, "status returns one aggregate result")
    t.equal(initial.results.first?.deviceID, "mac-displays", "aggregate device ID is stable")
    t.equal(initial.results.first?.name, "Mac displays", "aggregate name is stable")
    t.equal(initial.results.first?.state, .on, "status reads macOS state")
    t.equal(runner.calls.count, 0, "status never sends a command")
    t.ok(!FileManager.default.fileExists(atPath: url.path), "status does not create history")

    runner.handler = { _, _, _ in
        state.current = .off
        return ProcessOutput(status: 0, stdout: "", stderr: "")
    }
    let off = run(.off, "night")
    t.equal(off.results.first?.outcome, .confirmed, "sleep is confirmed by a state recheck")
    t.equal(off.results.first?.state, .off, "sleep result reports asleep displays")
    t.equal(runner.calls.count, 1, "one sleep command is sent")
    t.equal(runner.calls[0].executable.path, "/usr/bin/pmset", "sleep uses fixed pmset path")
    t.equal(runner.calls[0].arguments, ["displaysleepnow"], "sleep uses displaysleepnow only")
    t.ok(runner.calls[0].timeout > 0 && runner.calls[0].timeout <= 5, "command timeout is bounded")
    let historyBeforeReads = try Data(contentsOf: url)

    state.current = .unknown
    let unknownReplay = run(.off, "night")
    t.equal(unknownReplay.results.first?.outcome, .unverified, "confirmed replay with unknown state is unverified")
    t.equal(runner.calls.count, 1, "unknown duplicate sends nothing")

    state.current = .on
    let relaunched = makeDisplaySleepCoordinator(runner: runner, state: state, url: url)
    let manualWake = relaunched.perform(.init(action: .off, cycle: "night"))
    t.equal(manualWake.results.first?.outcome, .skipped, "manual wake is not undone by a retry")
    t.equal(manualWake.results.first?.state, .on, "duplicate reports the current awake state")
    t.equal(runner.calls.count, 1, "duplicate after manual wake sends nothing")

    state.current = .unknown
    let missing = run(.status)
    t.equal(missing.results.first?.outcome, .unverified, "missing or mixed state is not confirmed")
    t.equal(missing.results.first?.state, .unknown, "unknown state remains explicit")
    t.equal(runner.calls.count, 1, "unknown status sends nothing")
    t.equal(try Data(contentsOf: url), historyBeforeReads, "status and duplicates leave history unchanged")

    state.current = .on
    state.scripted = [.unknown, .off]
    runner.handler = { _, _, _ in ProcessOutput(status: 0, stdout: "", stderr: "") }
    let transient = run(.off, "transient")
    t.equal(transient.results.first?.outcome, .confirmed, "transient unknown reading can resolve on recheck")
    t.equal(state.current, .off, "transient recheck retains the confirmed state")

    state.current = .on
    state.scripted = []
    let readsBefore = state.readCount
    let unconfirmed = run(.off, "unconfirmed")
    t.equal(unconfirmed.results.first?.outcome, .sentUnverified, "successful send without confirmation is explicit")
    t.equal(state.readCount - readsBefore, 21, "verification has a fixed bound")
    let unconfirmedRetry = run(.off, "unconfirmed")
    t.equal(unconfirmedRetry.results.first?.outcome, .sentUnverified, "unconfirmed retry preserves its outcome")
    t.equal(runner.calls.count, 3, "unconfirmed command is never retried")

    runner.handler = { _, _, _ in throw ProcessRunError.launchFailed("test") }
    let failed = run(.off, "failed")
    t.equal(failed.results.first?.outcome, .failed, "launch failure is a failure")
    _ = run(.off, "failed")
    t.equal(runner.calls.count, 4, "failed command is never retried")

    runner.handler = { _, _, _ in throw ProcessRunError.timedOut(5) }
    state.current = .off
    let timedOut = run(.on, "timeout")
    t.equal(timedOut.results.first?.outcome, .unverified, "timeout remains unverified because send is uncertain")
    _ = run(.on, "timeout")
    t.equal(runner.calls.count, 5, "timed-out command is never retried")

    runner.handler = { _, _, _ in ProcessOutput(status: 1, stdout: "", stderr: "denied") }
    let rejected = run(.off, "rejected")
    t.equal(rejected.results.first?.outcome, .failed, "nonzero command exit is a failure")
    _ = run(.off, "rejected")
    t.equal(runner.calls.count, 6, "rejected command is never retried")

    state.current = .off
    runner.handler = { _, _, _ in
        state.current = .on
        return ProcessOutput(status: 0, stdout: "", stderr: "")
    }
    let wake = run(.on, "wake")
    t.equal(wake.results.first?.outcome, .confirmed, "wake is confirmed by a state recheck")
    t.equal(runner.calls.count, 7, "one wake command is sent")
    t.equal(runner.calls.last?.executable.path, "/usr/bin/caffeinate", "wake uses fixed caffeinate path")
    t.equal(runner.calls.last?.arguments ?? [], ["-u", "-t", "1"], "wake uses a one-second user assertion")

    let beforeCorrupt = runner.calls.count
    try Data("broken".utf8).write(to: url)
    t.equal(run(.status).results.first?.state, .on, "read-only status does not require intact event history")
    t.equal(run(.off, "new").httpStatus, 503, "corrupt history fails closed")
    t.equal(runner.calls.count, beforeCorrupt, "corrupt history sends no command")

    let readOnlyFolder = folder.appendingPathComponent("read-only")
    try FileManager.default.createDirectory(at: readOnlyFolder, withIntermediateDirectories: true)
    // Read and traverse remain available, so only the reservation write fails.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnlyFolder.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnlyFolder.path) }
    let reservationRunner = DisplaySleepFakeRunner()
    let reservationState = DisplaySleepFakeState(.on)
    let reservationCoordinator = makeDisplaySleepCoordinator(
        runner: reservationRunner, state: reservationState,
        url: readOnlyFolder.appendingPathComponent("state.json"))
    t.equal(reservationCoordinator.perform(.init(action: .off, cycle: "blocked")).httpStatus, 503,
            "failed initial reservation is reported")
    t.equal(reservationRunner.calls.count, 0, "failed initial reservation sends no command")

    // Legacy events remain reserved, but their per-monitor confirmations cannot
    // become a successful Mac-wide result. The new event also exercises the cap.
    let capURL = folder.appendingPathComponent("legacy.json")
    let legacyEvents = (0..<256).map { index -> [String: Any] in
        ["key": "off:old\(index)", "outcomes": ["display:A": "confirmed"]]
    }
    let legacyHistory: [String: Any] = [
        "events": legacyEvents,
        "lastOff": [["id": "display:A", "name": "Left", "category": "display"]],
    ]
    try JSONSerialization.data(withJSONObject: legacyHistory).write(to: capURL)
    let capRunner = DisplaySleepFakeRunner()
    let capState = DisplaySleepFakeState(.on)
    capRunner.handler = { _, _, _ in
        capState.current = .off
        return ProcessOutput(status: 0, stdout: "", stderr: "")
    }
    let capCoordinator = makeDisplaySleepCoordinator(runner: capRunner, state: capState, url: capURL)
    let capped = capCoordinator.perform(.init(action: .off, cycle: "new"))
    t.equal(capped.results.first?.outcome, .confirmed, "new aggregate event succeeds independently of legacy rows")
    let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: capURL)) as? [String: Any]
    let events = saved?["events"] as? [[String: Any]]
    t.equal(events?.count, 256, "history remains capped at 256 events")
    t.equal(events?.first?["key"] as? String, "off:old1", "oldest event is evicted before reservation")
    t.equal(events?.last?["key"] as? String, "off:new", "new event retains the existing key format")
    let newOutcomes = events?.last?["outcomes"] as? [String: Any]
    t.equal(newOutcomes?.keys.sorted() ?? [], ["mac-displays"], "new reservation stores only the aggregate ID")
    let legacyReplay = capCoordinator.perform(.init(action: .off, cycle: "old1"))
    t.ok(!legacyReplay.ok, "legacy per-monitor success is not aggregate success")
    t.equal(legacyReplay.results.first?.deviceID, "mac-displays", "legacy replay still returns the aggregate")
    t.equal(legacyReplay.results.first?.outcome, .unverified, "legacy replay remains unverified")
    t.equal(capRunner.calls.count, 1, "legacy replay never sends a new command")

    func waitFor(_ done: () -> Bool) {
        let limit = Date().addingTimeInterval(2)
        while !done() && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
    }

    // App queue, busy rejection, and report persistence use the same fake seams.
    let hardware = DeviceHardware(sources: .init())
    let appRunner = DisplaySleepFakeRunner()
    let appState = DisplaySleepFakeState(.on)
    let app = AppController(
        config: Config(), controls: [], executor: ProfileExecutor(hardware: hardware), presentBlocker: { _ in })
    app.powerCoordinator = makeDisplaySleepCoordinator(
        runner: appRunner, state: appState, url: folder.appendingPathComponent("app.json"))
    var completed = false
    app.runPower(.init(action: .status, cycle: nil)) { completed = $0.ok }
    var blocked = false
    app.runPower(.init(action: .off, cycle: "busy")) { blocked = $0.httpStatus == 409 }
    t.ok(blocked, "reject overlapping commands rather than queueing a late power-off")
    waitFor { completed }
    t.ok(completed && appRunner.calls.isEmpty, "read-only request completes on the app queue without writes")
    let item = NSMenuItem()
    item.representedObject = SwitchStep(deviceID: "display:A", kind: .displayInput, value: 17)
    _ = app.perform(NSSelectorFromString("runStep:"), with: item)
    var rejection: Int?
    app.runPower(.init(action: .off, cycle: "conflict")) { rejection = $0.httpStatus }
    t.equal(rejection, 409, "manual input switch blocks a simultaneous remote power action")
    waitFor { app.lastReport != nil }

    let menu = AppController.displaySleepMenu(isEnabled: true, target: app)
    appRunner.handler = { _, arguments, _ in
        appState.current = arguments == ["displaysleepnow"] ? .off : .on
        return ProcessOutput(status: 0, stdout: "", stderr: "")
    }
    for title in ["Sleep Displays", "Wake Displays", "Sleep Displays"] {
        guard let row = menu.submenu?.item(withTitle: title), let action = row.action, row.target === app else {
            t.ok(false, "missing display sleep action for \(title)")
            return
        }
        _ = app.perform(action, with: row)
        waitFor { app.lastReportTitle == title }
        t.ok(app.lastReportTitle == title && app.lastReport?.failed == false, "menu reports \(title)")
    }
    t.equal(appRunner.calls.map(\.arguments), [["displaysleepnow"], ["-u", "-t", "1"], ["displaysleepnow"]],
            "each manual menu command starts a fresh event")

    let saveURL = folder.appendingPathComponent("save-failure.json")
    let reservationURL = folder.appendingPathComponent("reservation.json")
    let saveRunner = DisplaySleepFakeRunner()
    let saveState = DisplaySleepFakeState(.off)
    saveRunner.handler = { _, _, _ in
        // Replace the reservation with a directory so only the final save fails.
        try FileManager.default.moveItem(at: saveURL, to: reservationURL)
        try FileManager.default.createDirectory(at: saveURL, withIntermediateDirectories: false)
        saveState.current = .on
        return ProcessOutput(status: 0, stdout: "", stderr: "")
    }
    let reporting = AppController(
        config: Config(), controls: [], executor: ProfileExecutor(hardware: hardware), presentBlocker: { _ in })
    reporting.powerCoordinator = makeDisplaySleepCoordinator(runner: saveRunner, state: saveState, url: saveURL)
    let home = PowerAutomationRequest(action: .on, cycle: "home")
    var save: PowerAutomationResponse?
    reporting.runPower(home) { save = $0 }
    waitFor { save != nil }
    t.ok(save?.httpStatus == 500 && save?.ok == false && save?.results.first?.outcome == .confirmed,
         "history save fails after display confirmation")
    t.ok(reporting.lastReport?.steps.contains { $0.status == .failed && $0.detail == save?.message } == true,
         "menu reports the save failure alongside the hardware result")

    let recoveryRunner = DisplaySleepFakeRunner()
    let recoveryState = DisplaySleepFakeState(.on)
    let recovered = makeDisplaySleepCoordinator(runner: recoveryRunner, state: recoveryState, url: reservationURL)
    let replay = recovered.perform(home)
    t.ok(!replay.ok && replay.results.first?.outcome == .unverified,
         "interrupted save retains an unverified aggregate reservation")
    t.equal(replay.results.first?.deviceID, "mac-displays", "interrupted save replays the aggregate ID")
    _ = recovered.perform(home)
    t.equal(recoveryRunner.calls.count, 0, "interrupted save never repeats the command")

    let profile = SwitchProfile(system: "Desk", steps: [], expectedDepartures: ["mouse"])
    let handoffRunner = DisplaySleepFakeRunner()
    let handoffState = DisplaySleepFakeState(.on)
    let handoff = AppController(
        config: Config(profiles: [profile]), controls: [], executor: ProfileExecutor(hardware: hardware),
        presentBlocker: { _ in })
    handoff.powerCoordinator = makeDisplaySleepCoordinator(
        runner: handoffRunner, state: handoffState, url: folder.appendingPathComponent("handoff.json"))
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
    t.ok(blockedPower?.httpStatus == 409 && handoff.lastReport == original && handoffRunner.calls.isEmpty,
         "a pending departure warning cannot attach to an intervening power write")
}
