import Foundation

/// Monitoring regressions from the independent review, restated against the
/// generic engine: departure needs evidence sampled after the command,
/// returns are tracked per expected device, neither a timer nor a failed
/// scan may rearm from stale data, and suppression covers only the run's
/// expected departures — unrelated devices alert throughout.
func testAlertRegressions(_ t: AppTestRunner) {
    let kbID = "kb-1"
    let mouseID = "mouse-1"
    let webcamID = "webcam-1"
    let all = [
        DeskDevice(id: kbID, name: "Keyboard", category: .keyboard),
        DeskDevice(id: mouseID, name: "Mouse", category: .pointer),
        DeskDevice(id: webcamID, name: "Webcam", category: .webcam),
    ]
    let base = Date(timeIntervalSinceReferenceDate: 3_000_000)

    var timing = MonitorTiming()
    timing.startupGrace = 0

    func alerts(_ prefs: [String: Bool] = [:]) -> [String: Bool] {
        Dictionary(uniqueKeysWithValues: all.map {
            ($0.id, prefs[$0.id] ?? $0.category.defaultNotify)
        })
    }
    let webcamOn: [String: Bool] = [webcamID: true]

    func present(_ ids: String...) -> [DeskDevice] {
        all.filter { ids.contains($0.id) }
    }

    func isAlert(_ effect: MonitorEffect, _ id: String) -> Bool {
        guard case .notifyMissing(let found, _) = effect else { return false }
        return found == id
    }

    let display = DeskDevice(id: "display:DEMO001", name: "Test display", category: .display)
    let scopedAlerts = [display.id: true, webcamID: true]
    var scoped = MonitorEngine(timing: timing, start: base)
    _ = scoped.scanSucceeded(all, alerts: scopedAlerts, scope: .peripherals, at: base)
    _ = scoped.scanSucceeded(present(kbID, mouseID), alerts: scopedAlerts,
                             scope: .peripherals, at: base.addingTimeInterval(1))
    let whileDisplayPending = scoped.scanSucceeded(present(kbID, mouseID), alerts: scopedAlerts,
                                                    scope: .peripherals, at: base.addingTimeInterval(4))
    t.equal(whileDisplayPending, [.notifyMissing(webcamID, "Webcam")],
            "peripheral alerts run while the first display scan is pending")
    _ = scoped.scanSucceeded([display], alerts: scopedAlerts, scope: .displays, at: base.addingTimeInterval(5))
    _ = scoped.scanSucceeded(present(kbID, mouseID), alerts: scopedAlerts,
                             scope: .peripherals, at: base.addingTimeInterval(8))
    t.ok(scoped.presentIDs.contains(display.id), "peripheral scans preserve a known display")
    t.ok(!scoped.confirmedMissing.contains(display.id), "no display sample means no display absence")
    _ = scoped.scanFailed("peripheral scan failed", at: base.addingTimeInterval(9))
    _ = scoped.scanSucceeded([display], alerts: scopedAlerts, scope: .displays, at: base.addingTimeInterval(10))
    t.equal(scoped.scanError, "peripheral scan failed", "display success cannot clear a peripheral failure")
    _ = scoped.scanSucceeded(all, alerts: scopedAlerts, scope: .peripherals, at: base.addingTimeInterval(11))
    t.equal(scoped.scanError, nil, "peripheral success clears its own failure")

    // A mouse absence observed before the command must never confirm
    // departure; the command always awaits, times out and rearms.
    var preCommand = MonitorEngine(timing: timing, start: base)
    _ = preCommand.scanSucceeded(all, alerts: alerts(), at: base)
    _ = preCommand.scanSucceeded(present(kbID, webcamID), alerts: alerts(), at: base.addingTimeInterval(1))
    _ = preCommand.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(2))
    _ = preCommand.switchSucceeded(at: base.addingTimeInterval(3))
    t.equal(preCommand.phase,
            .awaitingDeparture(until: base.addingTimeInterval(15)),
            "a successful command enters awaiting despite an old mouse absence")
    t.ok(preCommand.tick(at: base.addingTimeInterval(14.9)).isEmpty,
         "awaiting stays quiet before the deadline")
    let timeoutEffects = preCommand.tick(at: base.addingTimeInterval(15))
    t.ok(timeoutEffects.contains { if case .notifyUnconfirmedDeparture = $0 { return true }; return false },
         "the deadline reports an unconfirmed departure")
    t.equal(preCommand.phase, .settling(until: base.addingTimeInterval(18)),
            "the deadline settles instead of using old presence")
    _ = preCommand.tick(at: base.addingTimeInterval(18.1))
    t.equal(preCommand.phase, .onMac, "monitoring rearms after the settle window")
    let late = preCommand.scanSucceeded(
        present(kbID, webcamID), alerts: alerts(), startedAt: base.addingTimeInterval(2.5), at: base.addingTimeInterval(18.2))
    t.equal(late.filter { isAlert($0, mouseID) }.count, 1, "rearm alerts for the still-missing mouse")

    // A failed scan supplies no departure evidence.
    var failedScan = MonitorEngine(timing: timing, start: base)
    _ = failedScan.scanSucceeded(all, alerts: alerts(), at: base)
    _ = failedScan.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(1))
    _ = failedScan.switchSucceeded(at: base.addingTimeInterval(2))
    t.ok(failedScan.scanFailed("registry read failed", at: base.addingTimeInterval(3)).isEmpty,
         "a failed scan while awaiting is quiet")
    t.equal(failedScan.phase,
            .awaitingDeparture(until: base.addingTimeInterval(14)),
            "a failed scan never confirms departure")
    let blindEffects = failedScan.tick(at: base.addingTimeInterval(14))
    t.ok(blindEffects.contains { if case .notifyUnconfirmedDeparture = $0 { return true }; return false },
         "a blind departure window ends unconfirmed")

    // A scan that started before the command returned says nothing about
    // departure, even when its result arrives afterwards.
    var staleSample = MonitorEngine(timing: timing, start: base)
    _ = staleSample.scanSucceeded(all, alerts: alerts(), at: base)
    _ = staleSample.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(1))
    _ = staleSample.switchSucceeded(at: base.addingTimeInterval(5))
    _ = staleSample.scanSucceeded(
        present(kbID, webcamID), alerts: alerts(), startedAt: base.addingTimeInterval(4.5), at: base.addingTimeInterval(5.5))
    t.equal(staleSample.phase,
            .awaitingDeparture(until: base.addingTimeInterval(17)),
            "a scan sampled before the command returned cannot confirm departure")
    _ = staleSample.scanSucceeded(
        present(kbID, webcamID), alerts: alerts(), startedAt: base.addingTimeInterval(5.1), at: base.addingTimeInterval(5.6))
    t.equal(staleSample.phase, .away(graceUntil: nil),
            "a scan sampled after the command returned confirms departure")

    // Exact-boundary ordering is deliberate: a sample taken exactly at the
    // 12 s deadline still confirms and keeps the fast-return candidate; a
    // sample past it is stale and the deadline ends unconfirmed.
    var boundary = MonitorEngine(timing: timing, start: base)
    _ = boundary.scanSucceeded(all, alerts: alerts(webcamOn), at: base)
    _ = boundary.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(0.2))
    _ = boundary.scanSucceeded(present(mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(1))
    _ = boundary.scanSucceeded(present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(1.5))
    _ = boundary.switchSucceeded(at: base.addingTimeInterval(2))
    let boundaryEffects = boundary.scanSucceeded(
        present(kbID), alerts: alerts(webcamOn), startedAt: base.addingTimeInterval(14), at: base.addingTimeInterval(14.5))
    t.equal(boundary.phase, .away(graceUntil: nil),
            "an in-window sample delivered after the deadline still confirms departure")
    t.ok(boundaryEffects.filter { if case .notifyUnconfirmedDeparture = $0 { return true }; return false }.isEmpty,
         "the boundary confirmation emits no unconfirmed departure")

    var staleBoundary = MonitorEngine(timing: timing, start: base)
    _ = staleBoundary.scanSucceeded(all, alerts: alerts(), at: base)
    _ = staleBoundary.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(1))
    _ = staleBoundary.switchSucceeded(at: base.addingTimeInterval(2))
    let staleEffects = staleBoundary.scanSucceeded(
        present(kbID), alerts: alerts(), startedAt: base.addingTimeInterval(14.01), at: base.addingTimeInterval(14.02))
    t.ok(staleEffects.contains { if case .notifyUnconfirmedDeparture = $0 { return true }; return false },
         "the stale sample still ends unconfirmed")

    // An unrelated keyboard disconnecting while away (it is not an expected
    // departure of this run) alerts; the expected mouse stays suppressed.
    var unrelated = MonitorEngine(timing: timing, start: base)
    _ = unrelated.scanSucceeded(all, alerts: alerts(), at: base)
    _ = unrelated.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(1))
    _ = unrelated.switchSucceeded(at: base.addingTimeInterval(2))
    _ = unrelated.scanSucceeded(present(kbID, webcamID), alerts: alerts(), at: base.addingTimeInterval(3))
    t.equal(unrelated.phase, .away(graceUntil: nil), "the mouse departure is confirmed")
    _ = unrelated.scanSucceeded(present(webcamID), alerts: alerts(), at: base.addingTimeInterval(4))
    let unrelatedEffects = unrelated.scanSucceeded(
        present(webcamID), alerts: alerts(), at: base.addingTimeInterval(6.1))
    t.equal(unrelatedEffects.filter { isAlert($0, kbID) }.count, 1,
            "an unrelated keyboard disconnect alerts while away")
    t.equal(unrelatedEffects.filter { isAlert($0, mouseID) }.count, 0,
            "the expected mouse stays suppressed while away")

    // An early expected-device return during switching survives into the
    // away grace; losing it again cancels the grace until a fresh return.
    var fastReturn = MonitorEngine(timing: timing, start: base)
    _ = fastReturn.scanSucceeded(all, alerts: alerts(), at: base)
    _ = fastReturn.beginSwitch(expectedDepartures: [kbID, mouseID], at: base.addingTimeInterval(0.2))
    _ = fastReturn.scanSucceeded(present(mouseID), alerts: alerts(), at: base.addingTimeInterval(1))
    _ = fastReturn.scanSucceeded(present(kbID, mouseID), alerts: alerts(), at: base.addingTimeInterval(1.5))
    _ = fastReturn.switchSucceeded(at: base.addingTimeInterval(2))
    _ = fastReturn.scanSucceeded(present(kbID), alerts: alerts(), at: base.addingTimeInterval(3))
    t.equal(fastReturn.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "a keyboard return during switching arms the away grace")
    _ = fastReturn.scanSucceeded(present(kbID, webcamID), alerts: alerts(), at: base.addingTimeInterval(4))
    t.equal(fastReturn.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "a stable candidate keeps the grace")
    _ = fastReturn.scanSucceeded(present(webcamID), alerts: alerts(), at: base.addingTimeInterval(5))
    t.equal(fastReturn.phase, .away(graceUntil: nil),
            "a candidate that leaves again cancels the grace")
    t.ok(fastReturn.tick(at: base.addingTimeInterval(20)).isEmpty,
         "a tick never rearms from a cancelled grace")
    t.equal(fastReturn.phase, .away(graceUntil: nil), "the app stays away without fresh evidence")
    _ = fastReturn.scanFailed("registry read failed", at: base.addingTimeInterval(21))
    t.equal(fastReturn.phase, .away(graceUntil: nil), "a scan error never rearms")
    _ = fastReturn.scanSucceeded(present(kbID, webcamID), alerts: alerts(), at: base.addingTimeInterval(22))
    t.equal(fastReturn.phase, .away(graceUntil: base.addingTimeInterval(26)),
            "a later return arms a fresh grace")

    // Grace ends only on a successful sample taken after it, with the
    // candidate present; expected devices alert again once rearmed.
    var grace = MonitorEngine(timing: timing, start: base)
    _ = grace.scanSucceeded(all, alerts: alerts(), at: base)
    _ = grace.beginSwitch(expectedDepartures: [kbID, mouseID], at: base.addingTimeInterval(0.2))
    _ = grace.scanSucceeded(present(mouseID), alerts: alerts(), at: base.addingTimeInterval(1))
    _ = grace.scanSucceeded(present(kbID, mouseID), alerts: alerts(), at: base.addingTimeInterval(1.5))
    _ = grace.switchSucceeded(at: base.addingTimeInterval(2))
    _ = grace.scanSucceeded(present(kbID), alerts: alerts(), at: base.addingTimeInterval(3))
    t.equal(grace.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "the fast return arms the grace")
    t.ok(grace.tick(at: base.addingTimeInterval(7)).isEmpty, "grace expiry alone is quiet")
    t.equal(grace.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "grace expiry alone does not rearm")
    _ = grace.scanSucceeded(
        present(kbID), alerts: alerts(), startedAt: base.addingTimeInterval(6.5), at: base.addingTimeInterval(7.2))
    t.equal(grace.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "a sample taken before grace end does not rearm")
    let graceEffects = grace.scanSucceeded(
        present(kbID), alerts: alerts(), startedAt: base.addingTimeInterval(7.1), at: base.addingTimeInterval(7.3))
    t.equal(grace.phase, .onMac, "monitoring resumes after the confirming sample")
    t.equal(graceEffects.filter { isAlert($0, mouseID) }.count, 1,
            "the still-absent expected mouse alerts once monitoring resumes")

    // Overlapping returns keep their own deadlines: one candidate leaving
    // must not erase another candidate's grace.
    var overlap = MonitorEngine(timing: timing, start: base)
    _ = overlap.scanSucceeded(all, alerts: alerts(), at: base)
    _ = overlap.beginSwitch(expectedDepartures: [kbID, mouseID], at: base.addingTimeInterval(0.2))
    _ = overlap.scanSucceeded(present(mouseID), alerts: alerts(), at: base.addingTimeInterval(1))
    _ = overlap.scanSucceeded(present(kbID, mouseID), alerts: alerts(), at: base.addingTimeInterval(1.5))
    _ = overlap.switchSucceeded(at: base.addingTimeInterval(2))
    _ = overlap.scanSucceeded(present(kbID), alerts: alerts(), at: base.addingTimeInterval(3))
    t.equal(overlap.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "the keyboard return arms the away grace")
    _ = overlap.scanSucceeded(present(kbID, mouseID), alerts: alerts(), at: base.addingTimeInterval(4))
    t.equal(overlap.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "the mouse return joins the same overall grace window")
    _ = overlap.scanSucceeded(present(mouseID), alerts: alerts(), at: base.addingTimeInterval(5))
    t.equal(overlap.phase, .away(graceUntil: base.addingTimeInterval(8)),
            "a keyboard leaving keeps the mouse's own deadline")
    t.ok(overlap.tick(at: base.addingTimeInterval(8)).isEmpty, "grace end alone is quiet")
    _ = overlap.scanSucceeded(
        present(mouseID), alerts: alerts(), startedAt: base.addingTimeInterval(8.1), at: base.addingTimeInterval(8.2))
    t.equal(overlap.phase, .onMac, "the connected mouse still rearms monitoring")

    // Authorization becoming deliverable replays only still-missing devices,
    // on the next fresh scan, and never while away. A stale denial from an
    // older attempt cannot replay a retried alert.
    var permission = MonitorEngine(timing: timing, start: base)
    _ = permission.scanSucceeded(all, alerts: alerts(webcamOn), at: base)
    _ = permission.scanSucceeded(present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(1))
    let firstMissing = permission.scanSucceeded(
        present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(3.1))
    t.equal(firstMissing.filter { isAlert($0, webcamID) }.count, 1,
            "the webcam alert fires while notifications are unavailable")
    guard let attempt = permission.alertAttempt(for: webcamID) else {
        t.ok(false, "an alert attempt is recorded for the missing webcam")
        return
    }
    permission.notificationsAuthorized = true
    t.ok(permission.scanSucceeded(present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(4)).isEmpty,
         "refreshing authorization never resubmits an accepted or in-flight alert")
    permission.notificationDenied(for: webcamID, attempt: attempt)
    t.ok(permission.scanSucceeded(present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(4.1)).isEmpty,
         "a denied attempt waits for refreshed authorization")

    // The webcam is expected in this run, so its denied retry waits for
    // the run to settle; unrelated devices are not held back.
    _ = permission.beginSwitch(expectedDepartures: [mouseID, webcamID], at: base.addingTimeInterval(4.2))
    var refresh = NotificationSettingsRefresh()
    let oldDenial = refresh.begin(requestIfNeeded: true)
    let grant = refresh.begin(requestIfNeeded: false)
    t.equal(refresh.accept(grant), true, "the latest refresh preserves a pending permission request")
    permission.notificationsAuthorized = true
    if refresh.accept(oldDenial) != nil { permission.notificationsAuthorized = false }
    _ = permission.switchFailed(at: base.addingTimeInterval(5))
    t.ok(permission.scanSucceeded(present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(6)).isEmpty,
         "an expected device's denied retry waits out the settle window")
    let replayed = permission.scanSucceeded(present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(8))
    t.equal(replayed.filter { isAlert($0, webcamID) }.count, 1,
            "a grant during a failed handoff retries a denied alert once monitoring resumes")

    // An unrelated keyboard disconnect alerts during settling: only the
    // run's expected departures are suppressed.
    var settling = MonitorEngine(timing: timing, start: base)
    _ = settling.scanSucceeded(all, alerts: alerts(webcamOn), at: base)
    _ = settling.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(0.5))
    _ = settling.switchFailed(at: base.addingTimeInterval(1))
    _ = settling.scanSucceeded(present(mouseID, webcamID), alerts: alerts(webcamOn), at: base.addingTimeInterval(1.5))
    let settlingEffects = settling.scanSucceeded(
        present(mouseID, webcamID), alerts: alerts(webcamOn), at: base.addingTimeInterval(3.6))
    t.equal(settlingEffects.filter { isAlert($0, kbID) }.count, 1,
            "an unrelated keyboard alerts during settling")
    permission.notificationDenied(for: webcamID, attempt: attempt)
    t.ok(permission.scanSucceeded(present(kbID, mouseID), alerts: alerts(webcamOn), at: base.addingTimeInterval(9)).isEmpty,
         "a stale denial from an earlier attempt cannot replay the retried alert")
    _ = permission.scanSucceeded(all, alerts: alerts(webcamOn), at: base.addingTimeInterval(10))
    _ = permission.scanSucceeded(all, alerts: alerts(webcamOn), at: base.addingTimeInterval(12.1))
    t.ok(permission.scanSucceeded(all, alerts: alerts(webcamOn), at: base.addingTimeInterval(13)).isEmpty,
         "authorization does not replay a recovered device")

    let oldGrant = refresh.begin(requestIfNeeded: false)
    let denial = refresh.begin(requestIfNeeded: false)
    t.equal(refresh.accept(denial), false, "a settings refresh does not request permission again")
    t.equal(refresh.accept(oldGrant), nil, "an older authorization grant cannot override a newer denial")

    var awayRearm = MonitorEngine(timing: timing, start: base)
    _ = awayRearm.scanSucceeded(all, alerts: alerts(), at: base)
    _ = awayRearm.beginSwitch(expectedDepartures: [mouseID], at: base.addingTimeInterval(1))
    _ = awayRearm.switchSucceeded(at: base.addingTimeInterval(2))
    _ = awayRearm.scanSucceeded(present(kbID, webcamID), alerts: alerts(), at: base.addingTimeInterval(3))
    t.equal(awayRearm.phase, .away(graceUntil: nil), "the departure is confirmed")
    awayRearm.notificationsAuthorized = true
    t.ok(awayRearm.scanSucceeded(present(kbID, webcamID), alerts: alerts(), at: base.addingTimeInterval(4)).isEmpty,
         "a grant while away never replays the suppressed expected device")
    t.equal(awayRearm.phase, .away(graceUntil: nil), "a grant does not end away suppression")
}
