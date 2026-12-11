import Foundation

struct MonitorTiming {
    var pollInterval: TimeInterval = 1
    var startupGrace: TimeInterval = 5
    var absenceConfirm: TimeInterval = 2
    var departureTimeout: TimeInterval = 12
    var reconnectGrace: TimeInterval = 4
    var failureSettle: TimeInterval = 3
    var unwatchedPruneAfter: TimeInterval = 60
}

enum LinkPhase: Equatable {
    case starting(until: Date)
    case onMac
    case switching
    case awaitingDeparture(until: Date)
    case settling(until: Date)
    case away(graceUntil: Date?)
}

extension LinkPhase {
    var canStartHandoff: Bool {
        switch self {
        case .starting, .onMac: return true
        default: return false
        }
    }

    var isAway: Bool {
        if case .away = self { return true }
        return false
    }

    /// The handoff is committed and its report may still arrive.
    var isHandoffInProgress: Bool {
        switch self {
        case .switching, .awaitingDeparture: return true
        default: return false
        }
    }

    var shortName: String {
        switch self {
        case .starting: return "starting"
        case .onMac: return "monitoring"
        case .switching: return "switching"
        case .awaitingDeparture: return "awaiting departure"
        case .settling: return "settling"
        case .away: return "away"
        }
    }
}

enum MonitorIcon: Equatable {
    case starting
    case monitoring
    case missing
    case switching
    case awaiting
    case away
    case scanError
}

enum MonitorEffect: Equatable {
    case notifyMissing(String, String)
    case notifyUnconfirmedDeparture(String)
}

struct NotificationSettingsRefresh {
    private var latest = 0
    private var requestPending = false

    mutating func begin(requestIfNeeded: Bool) -> Int {
        latest += 1
        requestPending = requestPending || requestIfNeeded
        return latest
    }

    mutating func accept(_ query: Int) -> Bool? {
        guard query == latest else { return nil }
        defer { requestPending = false }
        return requestPending
    }
}

enum AppText {
    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }
}

/// Pure generic monitoring state, keyed by stable device ID. The app feeds
/// it inventory samples and time ticks on the main thread; it emits
/// notification effects and never touches hardware.
///
/// Alert policy is per device: only devices the user enabled (preference or
/// category default) alert. A profile run suppresses alerts only for its
/// expected departures; every other device keeps alerting while a handoff
/// runs and while away. On return, monitoring rearms after a previously
/// absent expected input device (keyboard or pointer) is stably present.
struct MonitorEngine {
    let timing: MonitorTiming

    private(set) var now: Date
    private(set) var phase: LinkPhase
    private(set) var scanError: String?
    /// Last complete inventory sample, keyed by stable device ID.
    private(set) var devices: [String: DeskDevice] = [:]
    private(set) var presentIDs: Set<String> = []
    private(set) var hasSample = false
    /// Per-device alert switch, resolved at ingest (preference or default).
    private(set) var alertsEnabled: [String: Bool] = [:]

    private var absentSince: [String: Date] = [:]
    private var presentSince: [String: Date] = [:]
    private enum AlertDelivery {
        case submitted(UUID)
        case denied
    }
    private var alertDelivery: [String: AlertDelivery] = [:]
    var notificationsAuthorized = false

    /// Devices the current run expects to leave the Mac. Only these are
    /// suppressed while switching/awaiting/settling/away.
    private(set) var expectedDepartures: Set<String> = []
    /// Expected devices seen absent during the run; only a fresh stable
    /// return from one of these can rearm monitoring by itself.
    private var absentExpected: Set<String> = []
    /// Expected devices already absent when the run began; their later
    /// return is not a handoff return.
    private var absentBeforeRun: Set<String> = []
    /// Expected devices that returned during the run and are still present.
    private var returnedDuringRun: Set<String> = []
    /// Each returning device's own reconnect-grace deadline.
    private var graceDeadlines: [String: Date] = [:]
    /// Pointer devices whose post-command absence confirms departure, and
    /// the instant the pointer command returned.
    private var watchedPointers: Set<String> = []
    private var departureWatchedFrom: Date?

    init(timing: MonitorTiming = MonitorTiming(), start: Date) {
        self.timing = timing
        self.now = start
        self.phase = .starting(until: start.addingTimeInterval(timing.startupGrace))
    }

    func alertEnabled(for id: String) -> Bool { alertsEnabled[id] ?? false }

    mutating func setAlertsEnabled(_ enabled: Bool, for id: String) {
        alertsEnabled[id] = enabled
    }

    func alertAttempt(for id: String) -> UUID? {
        guard case .submitted(let attempt) = alertDelivery[id] else { return nil }
        return attempt
    }

    mutating func notificationDenied(for id: String, attempt: UUID) {
        guard alertAttempt(for: id) == attempt else { return }
        alertDelivery[id] = .denied
        notificationsAuthorized = false
    }

    /// Stable (confirmed) absences of alert-enabled devices that are not
    /// suppressed by the current run, for the status line, icon, and header.
    /// Keeps never-seen saved IDs with an ID fallback so cold-start missing
    /// devices still trigger the Style B icon and dropdown header.
    var confirmedMissingEntries: [(id: String, name: String, since: Date)] {
        var entries: [(id: String, name: String, since: Date)] = []
        for (id, since) in absentSince
        where now.timeIntervalSince(since) >= timing.absenceConfirm
            && alertsEnabled[id] == true && !isSuppressed(id) {
            entries.append((id: id, name: devices[id]?.name ?? id, since: since))
        }
        return entries.sorted { left, right in
            let leftName = left.name.lowercased()
            let rightName = right.name.lowercased()
            if leftName != rightName { return leftName < rightName }
            return left.id < right.id
        }
    }

    var confirmedMissing: Set<String> {
        Set(confirmedMissingEntries.map(\.id))
    }

    var icon: MonitorIcon {
        switch phase {
        case .starting: return .starting
        case .switching: return .switching
        case .awaitingDeparture: return .awaiting
        case .away: return .away
        case .settling: return .monitoring
        case .onMac:
            if scanError != nil { return .scanError }
            return confirmedMissing.isEmpty ? .monitoring : .missing
        }
    }

    var statusText: String {
        switch phase {
        case .starting:
            return "Starting…"
        case .switching:
            return "Switching…"
        case .awaitingDeparture:
            return "Awaiting departure…"
        case .settling:
            return "Resuming monitoring…"
        case .away(let graceUntil):
            if let graceUntil = graceUntil, now < graceUntil {
                return "Away — reconnect grace"
            }
            return "Away"
        case .onMac:
            if let scanError = scanError {
                return "Device scan failed: \(scanError)"
            }
            return "Monitoring"
        }
    }

    // MARK: - Run lifecycle

    /// A profile run starts. Only its expected departures are suppressed,
    /// from before the first write.
    mutating func beginSwitch(expectedDepartures: Set<String>, at date: Date) -> [MonitorEffect] {
        now = date
        clearHandoffTracking()
        self.expectedDepartures = expectedDepartures
        absentBeforeRun = expectedDepartures.filter { hasSample && !presentIDs.contains($0) }
        phase = .switching
        return []
    }

    /// A single-step command starts. Suppresses nothing.
    mutating func beginSingleStep(at date: Date) -> [MonitorEffect] {
        now = date
        clearHandoffTracking()
        phase = .switching
        return []
    }

    /// Every step was sent and at least one pointer moved. A successful
    /// scan sampled after this instant (and within the departure window)
    /// with a watched pointer absent confirms departure; until then the
    /// expected devices stay suppressed.
    mutating func switchSucceeded(at date: Date) -> [MonitorEffect] {
        now = date
        // Nothing expected to leave: there is no departure to confirm, so
        // monitoring resumes immediately instead of waiting out a timeout.
        guard !expectedDepartures.isEmpty else {
            phase = .onMac
            return []
        }
        departureWatchedFrom = date
        watchedPointers = Set(expectedDepartures.filter {
            devices[$0]?.category == .pointer
        })
        // A profile may expect only non-pointer departures (e.g. a
        // display-only switch taking a keyboard/webcam away). Any watched
        // device's fresh absence confirms; pointers are the usual case.
        if watchedPointers.isEmpty { watchedPointers = expectedDepartures }
        phase = .awaitingDeparture(until: date.addingTimeInterval(timing.departureTimeout))
        return []
    }

    /// Departure confirmed by a fresh sample. Starts a fresh alert cycle
    /// for expected devices only; unrelated devices keep delivery state.
    private mutating func enterAway(at date: Date) {
        // Only watched devices actually observed absent now count as
        // departed; a still-present expected device is not retroactively
        // marked absent, so its later return cannot rearm by itself.
        absentExpected.formUnion(watchedPointers.filter { !presentIDs.contains($0) })
        let candidates = returnedDuringRun
        returnedDuringRun = []
        absentBeforeRun = []
        departureWatchedFrom = nil
        watchedPointers = []
        for id in expectedDepartures { alertDelivery[id] = nil }
        guard !candidates.isEmpty else {
            graceDeadlines = [:]
            phase = .away(graceUntil: nil)
            return
        }
        let deadline = date.addingTimeInterval(timing.reconnectGrace)
        graceDeadlines = Dictionary(uniqueKeysWithValues: candidates.map { ($0, deadline) })
        phase = .away(graceUntil: deadline)
    }

    /// The run failed or could not be verified. After a short settle,
    /// normal monitoring (and alerts) resume.
    mutating func switchFailed(at date: Date) -> [MonitorEffect] {
        now = date
        clearHandoffTracking()
        // Expected departures stay suppressed through the settle window;
        // advancePhase clears them when it expires.
        phase = .settling(until: date.addingTimeInterval(timing.failureSettle))
        return []
    }

    mutating func resumeMonitoring(at date: Date) -> [MonitorEffect] {
        now = date
        clearHandoffTracking()
        expectedDepartures = []
        phase = .onMac
        return []
    }

    // MARK: - Samples

    mutating func tick(at date: Date) -> [MonitorEffect] {
        now = date
        pruneUnwatchedAbsent()
        return advancePhase()
    }

    enum SampleScope {
        case all, peripherals, displays

        func includes(_ id: String, category: DeviceCategory?) -> Bool {
            if self == .all { return true }
            let isDisplay = category == .display || id.hasPrefix(DeviceIdentifier.displayPrefix)
                || id.hasPrefix(DeviceIdentifier.displayFallbackPrefix)
            return self == .displays ? isDisplay : !isDisplay
        }
    }

    mutating func scanSucceeded(
        _ sample: [DeskDevice],
        alerts: [String: Bool],
        scope: SampleScope = .all,
        startedAt: Date? = nil,
        at date: Date
    ) -> [MonitorEffect] {
        let sampledAt = startedAt ?? date
        now = date
        if scope != .displays { scanError = nil }
        hasSample = true

        var fresh: [String: DeskDevice] = [:]
        for device in sample {
            // A composite device occupies one row; keep the first record.
            if fresh[device.id] == nil { fresh[device.id] = device }
        }
        let previousPresent = presentIDs
        let savedIDs = alerts.keys.filter { !$0.hasPrefix("pending:") }
        let knownIDs = Set(devices.keys).union(savedIDs).union(presentIDs)
        let observedIDs = Set(knownIDs.filter { scope.includes($0, category: devices[$0]?.category) })
            .union(fresh.keys)
        let currentIDs = Set(fresh.keys)

        for (id, device) in fresh {
            devices[id] = device
            alertsEnabled[id] = alerts[id] ?? device.category.defaultNotify
            if previousPresent.contains(id) || absentSince[id] != nil {
                if presentSince[id] == nil { presentSince[id] = date }
            }
            absentSince[id] = nil
            // Stable reconnect: present through the confirmation window.
            if let since = presentSince[id],
               date.timeIntervalSince(since) >= timing.absenceConfirm {
                alertDelivery[id] = nil
                presentSince[id] = nil
            }
        }
        for id in observedIDs.subtracting(currentIDs) {
            if let enabled = alerts[id] { alertsEnabled[id] = enabled }
            presentSince[id] = nil
            if absentSince[id] == nil { absentSince[id] = date }
        }
        presentIDs = presentIDs.subtracting(observedIDs).union(currentIDs)

        trackExpectedReturns(previousPresent: previousPresent, observedIDs: observedIDs, at: date)

        // Departure is confirmed only by a successful scan sampled after
        // the command returned and within the bounded waiting window; a
        // pre-command or failed-scan absence never counts.
        if case .awaitingDeparture(let until) = phase,
           let watchedFrom = departureWatchedFrom,
           sampledAt > watchedFrom,
           sampledAt <= until,
           watchedPointers.contains(where: { observedIDs.contains($0) && !presentIDs.contains($0) }) {
            enterAway(at: date)
        }

        var effects = advancePhase()

        // Grace ends only on a sample taken after a returning candidate's
        // deadline with that candidate present in the sample itself.
        if case .away = phase,
           graceDeadlines.contains(where: { sampledAt >= $0.value && currentIDs.contains($0.key) }) {
            graceDeadlines = [:]
            expectedDepartures = []
            phase = .onMac
        }

        // Alerts evaluate in every phase; each device is gated by its own
        // suppression (a run suppresses only its expected departures, so
        // unrelated devices alert and retry even during settling/away).
        // The startup grace is the only quiet window.
        if case .starting = phase {
            // Grace: no alerts yet.
        } else {
            effects.append(contentsOf: evaluateAlerts(observedIDs: observedIDs))
        }
        pruneUnwatchedAbsent()
        return effects
    }

    private mutating func pruneUnwatchedAbsent() {
        let stale = absentSince.compactMap { id, since -> String? in
            guard !presentIDs.contains(id),
                  alertsEnabled[id] != true,
                  now.timeIntervalSince(since) > timing.unwatchedPruneAfter else { return nil }
            return id
        }
        for id in stale {
            devices.removeValue(forKey: id)
            absentSince.removeValue(forKey: id)
            presentSince.removeValue(forKey: id)
            alertDelivery.removeValue(forKey: id)
        }
    }

    mutating func scanFailed(_ message: String, at date: Date) -> [MonitorEffect] {
        now = date
        scanError = message
        return advancePhase()
    }

    // MARK: - Internals

    private func isSuppressed(_ id: String) -> Bool {
        guard expectedDepartures.contains(id) else { return false }
        switch phase {
        case .switching, .awaitingDeparture, .settling, .away: return true
        default: return false
        }
    }

    private func isInputDevice(_ id: String) -> Bool {
        guard let category = devices[id]?.category else { return false }
        return category == .keyboard || category == .pointer
    }

    private mutating func trackExpectedReturns(previousPresent: Set<String>, observedIDs: Set<String>, at date: Date) {
        for id in expectedDepartures.intersection(observedIDs) where isInputDevice(id) {
            let isPresent = presentIDs.contains(id)
            let wasPresent = previousPresent.contains(id)
            switch phase {
            case .switching, .awaitingDeparture:
                if isPresent {
                    if absentBeforeRun.remove(id) != nil { continue }
                    if !wasPresent, absentExpected.contains(id) {
                        returnedDuringRun.insert(id)
                    }
                } else {
                    if !absentBeforeRun.contains(id) {
                        absentExpected.insert(id)
                    }
                    returnedDuringRun.remove(id)
                }
            case .away:
                if isPresent {
                    // Any fresh present-to-present sample of an absent
                    // expected device starts its grace; the deadline, not
                    // this sample, gates the rearm.
                    guard !wasPresent, absentExpected.contains(id) else { continue }
                    if graceDeadlines[id] == nil {
                        graceDeadlines[id] = date.addingTimeInterval(timing.reconnectGrace)
                    }
                    phase = .away(graceUntil: graceDeadlines.values.min())
                } else {
                    if wasPresent { absentExpected.insert(id) }
                    if graceDeadlines.removeValue(forKey: id) != nil {
                        phase = .away(graceUntil: graceDeadlines.values.min())
                    }
                    returnedDuringRun.remove(id)
                }
            default:
                break
            }
        }
    }

    private mutating func clearHandoffTracking() {
        absentExpected = []
        absentBeforeRun = []
        returnedDuringRun = []
        graceDeadlines = [:]
        watchedPointers = []
        departureWatchedFrom = nil
    }

    private mutating func advancePhase() -> [MonitorEffect] {
        switch phase {
        case .starting(let until) where now >= until:
            phase = .onMac
        case .settling(let until) where now >= until:
            expectedDepartures = []
            phase = .onMac
        case .awaitingDeparture(let until) where now >= until:
            // No fresh confirming scan arrived in time: say so once, then
            // settle and rearm. Old presence never confirms departure.
            departureWatchedFrom = nil
            watchedPointers = []
            phase = .settling(until: now.addingTimeInterval(timing.failureSettle))
            return [.notifyUnconfirmedDeparture("Departure was not confirmed within \(Int(timing.departureTimeout)) seconds.")]
        default:
            break
        }
        return []
    }

    private mutating func evaluateAlerts(observedIDs: Set<String>) -> [MonitorEffect] {
        var effects: [MonitorEffect] = []
        for id in observedIDs.sorted() {
            guard let since = absentSince[id],
                  now.timeIntervalSince(since) >= timing.absenceConfirm,
                  alertsEnabled[id] == true,
                  !isSuppressed(id) else { continue }
            switch alertDelivery[id] {
            case .submitted: continue
            case .denied:
                // A denied attempt retries on a fresh scan once
                // authorization is deliverable again; suppression above
                // still protects expected devices during a run.
                guard notificationsAuthorized else { continue }
            default: break
            }
            alertDelivery[id] = .submitted(UUID())
            effects.append(.notifyMissing(id, devices[id]?.name ?? id))
        }
        return effects
    }
}

/// Shared gate for menu commands.
enum HandoffGate {
    static func blockers(busy: Bool, configError: String?, phase: LinkPhase?) -> [String] {
        var reasons: [String] = []
        if busy { reasons.append("A command is already running") }
        if let configError = configError { reasons.append("Config error: \(configError)") }
        guard let phase = phase else {
            reasons.append("Monitoring is not initialized")
            return reasons
        }
        if !phase.canStartHandoff {
            reasons.append("Commands are unavailable while \(phase.shortName)")
        }
        return reasons
    }
}
