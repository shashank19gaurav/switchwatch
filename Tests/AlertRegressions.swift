import Foundation

/// Monitoring regressions from the independent review: departure needs
/// evidence sampled after the command, returns are tracked per role, and
/// neither a timer nor a failed scan may rearm from stale data.
func testAlertRegressions(_ t: AppTestRunner) {
    let roles: [PeripheralRole] = [.keyboard, .mouse, .webcam]
    let base = Date(timeIntervalSinceReferenceDate: 3_000_000)

    var timing = MonitorTiming()
    timing.startupGrace = 0

    func names(_ present: PeripheralRole...) -> [PeripheralRole: String] {
        var result: [PeripheralRole: String] = [:]
        for role in present {
            result[role] = "\(role.rawValue) name"
        }
        return result
    }

    func isAlert(_ effect: MonitorEffect, _ role: PeripheralRole) -> Bool {
        guard case .notifyMissing(let found, _) = effect else { return false }
        return found == role
    }

    // A mouse absence observed before the command must never confirm
    // departure; the command always awaits, times out and rearms.
    var preCommand = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = preCommand.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = preCommand.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(1))
    _ = preCommand.beginSwitch(at: base.addingTimeInterval(2))
    _ = preCommand.switchSucceeded(at: base.addingTimeInterval(3))
    t.equal(preCommand.phase,
            .awaitingDeparture(until: base.addingTimeInterval(15)),
            "a successful command enters awaiting despite an old mouse absence")
    t.ok(preCommand.tick(at: base.addingTimeInterval(14.9)).isEmpty,
         "awaiting stays quiet before the deadline")
    t.equal(preCommand.tick(at: base.addingTimeInterval(15)),
            [.notifyUnconfirmedHandoff],
            "the deadline reports an unconfirmed handoff")
    t.equal(preCommand.phase, .onMac, "the deadline rearms instead of using old presence")
    let rearmEffects = preCommand.scanSucceeded(
        names(.keyboard, .webcam), at: base.addingTimeInterval(15.1))
    t.equal(rearmEffects.filter { isAlert($0, .mouse) }.count, 1,
            "after rearming, the still-missing mouse alerts")

    // A failed scan supplies no departure evidence.
    var failedScan = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = failedScan.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = failedScan.beginSwitch(at: base.addingTimeInterval(1))
    _ = failedScan.switchSucceeded(at: base.addingTimeInterval(2))
    t.ok(failedScan.scanFailed("registry read failed", at: base.addingTimeInterval(3)).isEmpty,
         "a failed scan while awaiting is quiet")
    t.equal(failedScan.phase,
            .awaitingDeparture(until: base.addingTimeInterval(14)),
            "a failed scan never confirms departure")
    t.equal(failedScan.tick(at: base.addingTimeInterval(14)),
            [.notifyUnconfirmedHandoff],
            "a blind departure window ends unconfirmed")

    // A scan that started before the command returned says nothing about
    // departure, even when its result arrives afterwards.
    var staleSample = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = staleSample.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = staleSample.beginSwitch(at: base.addingTimeInterval(1))
    _ = staleSample.switchSucceeded(at: base.addingTimeInterval(5))
    _ = staleSample.scanSucceeded(
        names(.keyboard, .webcam),
        startedAt: base.addingTimeInterval(4.5),
        at: base.addingTimeInterval(5.5))
    t.equal(staleSample.phase,
            .awaitingDeparture(until: base.addingTimeInterval(17)),
            "a scan sampled before the command returned cannot confirm departure")
    _ = staleSample.scanSucceeded(
        names(.keyboard, .webcam),
        startedAt: base.addingTimeInterval(5.1),
        at: base.addingTimeInterval(5.6))
    t.equal(staleSample.phase, .away(graceUntil: nil),
            "a scan sampled after the command returned confirms departure")

    // Exact-boundary ordering is deliberate: a sample taken exactly at the
    // 12 s deadline still confirms and keeps the fast-return candidate; a
    // sample past it is stale and the deadline ends unconfirmed.
    var boundary = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = boundary.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = boundary.beginSwitch(at: base.addingTimeInterval(0.2))
    _ = boundary.scanSucceeded(names(.mouse), at: base.addingTimeInterval(1))
    _ = boundary.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1.5))
    _ = boundary.switchSucceeded(at: base.addingTimeInterval(2))
    let boundaryEffects = boundary.scanSucceeded(
        names(.keyboard),
        startedAt: base.addingTimeInterval(14),
        at: base.addingTimeInterval(14.5))
    t.equal(boundary.phase, .away(graceUntil: base.addingTimeInterval(18.5)),
            "an in-window sample delivered after the deadline still confirms and keeps the fast-return grace")
    t.ok(boundaryEffects.isEmpty, "the boundary confirmation emits no unconfirmed handoff")

    var staleBoundary = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = staleBoundary.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = staleBoundary.beginSwitch(at: base.addingTimeInterval(1))
    _ = staleBoundary.switchSucceeded(at: base.addingTimeInterval(2))
    let staleEffects = staleBoundary.scanSucceeded(
        names(.keyboard),
        startedAt: base.addingTimeInterval(14.01),
        at: base.addingTimeInterval(14.02))
    t.equal(staleBoundary.phase, .onMac,
            "a sample past the exact deadline is stale and cannot confirm")
    t.ok(staleEffects.contains(.notifyUnconfirmedHandoff),
         "the stale sample still ends unconfirmed")

    // An early keyboard return during switching survives into the away
    // grace; losing it again cancels the grace until a fresh return.
    var fastKVM = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = fastKVM.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = fastKVM.beginSwitch(at: base.addingTimeInterval(0.2))
    _ = fastKVM.scanSucceeded(names(.mouse), at: base.addingTimeInterval(1))
    _ = fastKVM.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1.5))
    _ = fastKVM.switchSucceeded(at: base.addingTimeInterval(2))
    _ = fastKVM.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(3))
    t.equal(fastKVM.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "a keyboard return during switching arms the away grace")
    _ = fastKVM.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(4))
    t.equal(fastKVM.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "a stable candidate keeps the grace")
    _ = fastKVM.scanSucceeded(names(.webcam), at: base.addingTimeInterval(5))
    t.equal(fastKVM.phase, .away(graceUntil: nil),
            "a candidate that leaves again cancels the grace")
    t.ok(fastKVM.tick(at: base.addingTimeInterval(20)).isEmpty,
         "a tick never rearms from a cancelled grace")
    t.equal(fastKVM.phase, .away(graceUntil: nil), "the app stays away without fresh evidence")
    _ = fastKVM.scanFailed("registry read failed", at: base.addingTimeInterval(21))
    t.equal(fastKVM.phase, .away(graceUntil: nil), "a scan error never rearms")
    _ = fastKVM.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(22))
    t.equal(fastKVM.phase, .away(graceUntil: base.addingTimeInterval(26)),
            "a later keyboard return arms a fresh grace")

    // Grace ends only on a successful sample taken after it, with the
    // candidate present; an absent webcam then alerts exactly once.
    var grace = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = grace.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = grace.beginSwitch(at: base.addingTimeInterval(0.2))
    _ = grace.scanSucceeded(names(.mouse), at: base.addingTimeInterval(1))
    _ = grace.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1.5))
    _ = grace.switchSucceeded(at: base.addingTimeInterval(2))
    _ = grace.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(3))
    t.equal(grace.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "the fast KVM return arms the grace")
    t.ok(grace.tick(at: base.addingTimeInterval(7)).isEmpty, "grace expiry alone is quiet")
    t.equal(grace.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "grace expiry alone does not rearm")
    _ = grace.scanSucceeded(
        names(.keyboard), startedAt: base.addingTimeInterval(6.5), at: base.addingTimeInterval(7.2))
    t.equal(grace.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "a sample taken before grace end does not rearm")
    let graceEffects = grace.scanSucceeded(
        names(.keyboard), startedAt: base.addingTimeInterval(7.1), at: base.addingTimeInterval(7.3))
    t.equal(graceEffects.filter { isAlert($0, .webcam) }.count, 1,
            "the confirming sample rearms and alerts the absent webcam once")
    t.equal(grace.phase, .onMac, "monitoring resumes after the confirming sample")
    t.ok(grace.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(8)).isEmpty,
         "the webcam alert does not repeat")

    // A continuously present keyboard does not arm the grace; a mouse that
    // truly left and came back does, and the webcam is not a candidate.
    var mouseReturn = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = mouseReturn.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = mouseReturn.beginSwitch(at: base.addingTimeInterval(1))
    _ = mouseReturn.switchSucceeded(at: base.addingTimeInterval(2))
    _ = mouseReturn.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(3))
    t.equal(mouseReturn.phase, .away(graceUntil: nil),
            "departure without a handoff return starts a plain away")
    _ = mouseReturn.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(3.5))
    t.equal(mouseReturn.phase, .away(graceUntil: nil),
            "a continuously present keyboard does not arm the grace")
    _ = mouseReturn.scanSucceeded(
        names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(4))
    t.equal(mouseReturn.phase, .away(graceUntil: base.addingTimeInterval(8)),
            "a mouse return after the handoff arms the grace")

    // A return from an absence that began before the handoff is not a
    // handoff candidate.
    var preAbsent = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = preAbsent.scanSucceeded(names(.mouse, .webcam), at: base)
    _ = preAbsent.beginSwitch(at: base.addingTimeInterval(1))
    _ = preAbsent.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(2))
    _ = preAbsent.switchSucceeded(at: base.addingTimeInterval(3))
    _ = preAbsent.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(4))
    t.equal(preAbsent.phase, .away(graceUntil: nil),
            "a return from a pre-handoff absence does not arm the grace")

    // A keyboard already absent before the handoff that stays absent into
    // away has no new departure transition, so its later return is not a
    // handoff candidate either.
    var preAbsentStays = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = preAbsentStays.scanSucceeded(names(.mouse, .webcam), at: base)
    _ = preAbsentStays.beginSwitch(at: base.addingTimeInterval(1))
    _ = preAbsentStays.scanSucceeded(names(.mouse, .webcam), at: base.addingTimeInterval(2))
    _ = preAbsentStays.switchSucceeded(at: base.addingTimeInterval(3))
    _ = preAbsentStays.scanSucceeded(names(.webcam), at: base.addingTimeInterval(4))
    t.equal(preAbsentStays.phase, .away(graceUntil: nil),
            "the mouse departure starts a plain away")
    _ = preAbsentStays.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(5))
    t.equal(preAbsentStays.phase, .away(graceUntil: nil),
            "a continuously absent pre-handoff keyboard returning in away arms no grace")

    // Overlapping returns keep their own deadlines: one candidate leaving
    // must not erase another candidate's grace.
    var overlap = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = overlap.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = overlap.beginSwitch(at: base.addingTimeInterval(0.2))
    _ = overlap.scanSucceeded(names(.mouse), at: base.addingTimeInterval(1))
    _ = overlap.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1.5))
    _ = overlap.switchSucceeded(at: base.addingTimeInterval(2))
    _ = overlap.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(3))
    t.equal(overlap.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "the keyboard return arms the away grace")
    _ = overlap.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(4))
    t.equal(overlap.phase, .away(graceUntil: base.addingTimeInterval(7)),
            "the mouse return joins the same overall grace window")
    _ = overlap.scanSucceeded(names(.mouse), at: base.addingTimeInterval(5))
    t.equal(overlap.phase, .away(graceUntil: base.addingTimeInterval(8)),
            "a keyboard leaving keeps the mouse's own deadline")
    t.ok(overlap.tick(at: base.addingTimeInterval(8)).isEmpty, "grace end alone is quiet")
    _ = overlap.scanSucceeded(
        names(.mouse), startedAt: base.addingTimeInterval(8.1), at: base.addingTimeInterval(8.2))
    t.equal(overlap.phase, .onMac,
            "the connected mouse still rearms monitoring")

    // A confirmed departure starts a fresh alert cycle: a webcam already
    // alerted before leaving alerts again once if still missing on return.
    var awayReset = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = awayReset.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = awayReset.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1))
    _ = awayReset.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(3.1))
    t.ok(awayReset.alerted.contains(.webcam), "the webcam alerts before the handoff")
    _ = awayReset.beginSwitch(at: base.addingTimeInterval(4))
    _ = awayReset.switchSucceeded(at: base.addingTimeInterval(5))
    _ = awayReset.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(6))
    t.equal(awayReset.phase, .away(graceUntil: nil), "the mouse departure is confirmed")
    _ = awayReset.resumeMonitoring(at: base.addingTimeInterval(7))
    let resetEffects = awayReset.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(7.1))
    t.equal(resetEffects.filter { isAlert($0, .webcam) }.count, 1,
            "a webcam still missing after a confirmed departure alerts again")
    t.equal(awayReset.scanSucceeded(names(.keyboard), at: base.addingTimeInterval(8))
                .filter { isAlert($0, .webcam) }.count, 0,
            "the repeated webcam alert does not duplicate")

    // Authorization becoming deliverable replays only still-missing on-Mac
    // devices, on the next fresh scan, and never the away or recovered state.
    var permission = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = permission.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = permission.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(1))
    let firstMissing = permission.scanSucceeded(
        names(.keyboard, .mouse), at: base.addingTimeInterval(3.1))
    t.equal(firstMissing.filter { isAlert($0, .webcam) }.count, 1,
            "the webcam alert fires while notifications are unavailable")
    _ = permission.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(4))
    _ = permission.rearmMissingAlerts()
    let replayed = permission.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(5))
    t.equal(replayed.filter { isAlert($0, .webcam) }.count, 1,
            "granting notifications replays the still-missing alert once")
    t.ok(permission.scanSucceeded(names(.keyboard, .mouse), at: base.addingTimeInterval(6)).isEmpty,
         "the replayed alert does not duplicate")
    _ = permission.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(7))
    _ = permission.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(9.1))
    _ = permission.rearmMissingAlerts()
    t.ok(permission.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base.addingTimeInterval(10)).isEmpty,
         "rearming never replays a recovered device")

    var awayRearm = MonitorEngine(roles: roles, timing: timing, start: base)
    _ = awayRearm.scanSucceeded(names(.keyboard, .mouse, .webcam), at: base)
    _ = awayRearm.beginSwitch(at: base.addingTimeInterval(1))
    _ = awayRearm.switchSucceeded(at: base.addingTimeInterval(2))
    _ = awayRearm.scanSucceeded(names(.keyboard, .webcam), at: base.addingTimeInterval(3))
    t.equal(awayRearm.phase, .away(graceUntil: nil), "the departure is confirmed")
    _ = awayRearm.rearmMissingAlerts()
    t.equal(awayRearm.phase, .away(graceUntil: nil),
            "rearming while away never replays missing alerts")
}
