import Foundation

struct MonitorTiming {
    var pollInterval: TimeInterval = 1
    var startupGrace: TimeInterval = 5
    var absenceConfirm: TimeInterval = 2
    var departureTimeout: TimeInterval = 12
    var reconnectGrace: TimeInterval = 4
    var failureSettle: TimeInterval = 3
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

    /// The handoff is committed and its departure report may still arrive.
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
        case .away: return "away on Windows"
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
    case notifyMissing(PeripheralRole, String)
    case notifyUnconfirmedHandoff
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
    static func roleTitle(_ role: PeripheralRole) -> String {
        switch role {
        case .keyboard: return "Keyboard"
        case .mouse: return "Mouse"
        case .webcam: return "Webcam"
        }
    }

    static func describe(_ error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return String(describing: error)
    }
}

/// Pure monitoring state. The app feeds it successful scans and time ticks on
/// the main thread; it emits notification effects and never touches hardware.
struct MonitorEngine {
    let roles: [PeripheralRole]
    let timing: MonitorTiming

    private(set) var now: Date
    private(set) var phase: LinkPhase
    private(set) var scanError: String?
    private(set) var presence: [PeripheralRole: Bool] = [:]
    private(set) var lastNames: [PeripheralRole: String] = [:]
    private(set) var absentSince: [PeripheralRole: Date] = [:]
    private(set) var presentSince: [PeripheralRole: Date] = [:]
    private enum AlertDelivery {
        case submitted(UUID)
        case denied
    }

    private var alertDelivery: [PeripheralRole: AlertDelivery] = [:]
    var notificationsAuthorized = false

    func alertAttempt(for role: PeripheralRole) -> UUID? {
        guard case .submitted(let id) = alertDelivery[role] else { return nil }
        return id
    }

    mutating func notificationDenied(for role: PeripheralRole, attempt: UUID) {
        guard alertAttempt(for: role) == attempt else { return }
        alertDelivery[role] = .denied
        notificationsAuthorized = false
    }

    /// Time the mouse command returned. Only a successful scan sampled after
    /// this instant can confirm departure; older presence is not evidence.
    private var departureWatchedFrom: Date?
    /// Keyboard/mouse roles seen absent during the handoff, and roles already
    /// absent when it began (that older absence is not a handoff departure).
    private var absentDuringHandoff: Set<PeripheralRole> = []
    private var absentBeforeHandoff: Set<PeripheralRole> = []
    /// Handoff-phase returns still connected when the away state starts.
    private var returnedDuringHandoff: Set<PeripheralRole> = []
    /// Each returning role's own reconnect-grace deadline.
    private var graceDeadlines: [PeripheralRole: Date] = [:]

    init(roles: [PeripheralRole], timing: MonitorTiming = MonitorTiming(), start: Date) {
        self.roles = roles
        self.timing = timing
        self.now = start
        self.phase = .starting(until: start.addingTimeInterval(timing.startupGrace))
    }

    var canStartHandoff: Bool { phase.canStartHandoff }

    var confirmedMissing: Set<PeripheralRole> {
        var missing = Set<PeripheralRole>()
        for role in roles {
            if let since = absentSince[role],
               now.timeIntervalSince(since) >= timing.absenceConfirm {
                missing.insert(role)
            }
        }
        return missing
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
            return "Switching to Windows…"
        case .awaitingDeparture:
            return "Awaiting mouse departure…"
        case .settling:
            return "Resuming monitoring…"
        case .away(let graceUntil):
            if let graceUntil = graceUntil, now < graceUntil {
                return "Away on Windows — reconnect grace"
            }
            return "Away on Windows"
        case .onMac:
            if let scanError = scanError {
                return "Peripheral scan failed: \(scanError)"
            }
            let missing = confirmedMissing
            if !missing.isEmpty {
                let names = missing.map { AppText.roleTitle($0) }.sorted()
                return "Missing: \(names.joined(separator: ", "))"
            }
            return "Monitoring"
        }
    }

    mutating func beginSwitch(at date: Date) -> [MonitorEffect] {
        now = date
        clearHandoffTracking()
        absentBeforeHandoff = Set(roles.filter { isHandoffReturn($0) && presence[$0] == false })
        phase = .switching
        return []
    }

    /// A successful mouse command always enters awaiting: a scan that finished
    /// before the command, or a failed scan, says nothing about departure.
    mutating func switchSucceeded(at date: Date) -> [MonitorEffect] {
        now = date
        departureWatchedFrom = date
        phase = .awaitingDeparture(until: date.addingTimeInterval(timing.departureTimeout))
        return []
    }

    mutating func switchFailed(at date: Date) -> [MonitorEffect] {
        now = date
        clearHandoffTracking()
        phase = .settling(until: date.addingTimeInterval(timing.failureSettle))
        return []
    }

    mutating func resumeMonitoring(at date: Date) -> [MonitorEffect] {
        now = date
        clearHandoffTracking()
        phase = .onMac
        return []
    }

    /// Advances phase deadlines only. Alerts are evaluated from successful
    /// scans so a stale absence cannot alert just before a reconnect scan.
    mutating func tick(at date: Date) -> [MonitorEffect] {
        now = date
        return advancePhase()
    }

    /// `startedAt` is when the registry was actually sampled, tagged across
    /// queues. It defaults to the delivery time for callers that sample at once.
    mutating func scanSucceeded(
        _ names: [PeripheralRole: String],
        startedAt: Date? = nil,
        at date: Date
    ) -> [MonitorEffect] {
        let sampledAt = startedAt ?? date
        now = date
        scanError = nil

        for role in roles {
            let wasPresent = presence[role]
            let isPresent = names[role] != nil
            presence[role] = isPresent
            if isPresent {
                if wasPresent == false || absentSince[role] != nil {
                    if presentSince[role] == nil { presentSince[role] = date }
                }
                if let name = names[role] { lastNames[role] = name }
                absentSince[role] = nil
                // A reconnect is stable only after the same confirmation
                // window used for absence; a one-sample blip must not rearm
                // the alert.
                if let since = presentSince[role],
                   date.timeIntervalSince(since) >= timing.absenceConfirm {
                    alertDelivery[role] = nil
                    presentSince[role] = nil
                }
            } else {
                presentSince[role] = nil
                if absentSince[role] == nil {
                    absentSince[role] = date
                }
            }
            if isHandoffReturn(role) {
                trackHandoffReturn(role, wasPresent: wasPresent == true, isPresent: isPresent, at: date)
            }
        }

        // Departure is confirmed only by a successful scan sampled after the
        // command returned and within the bounded waiting window; a
        // pre-command or failed-scan absence never counts.
        if case .awaitingDeparture(let until) = phase,
           let watchedFrom = departureWatchedFrom,
           sampledAt > watchedFrom,
           sampledAt <= until,
           presence[.mouse] == false {
            enterAway(at: date)
        }

        var effects = advancePhase()

        // The earliest active deadline is the overall grace end; a candidate
        // that left was already dropped, so survivors are present now.
        if case .away(let graceUntil?) = phase, sampledAt >= graceUntil {
            graceDeadlines = [:]
            phase = .onMac
        }

        if case .onMac = phase {
            effects.append(contentsOf: evaluateAlerts())
        }
        return effects
    }

    mutating func scanFailed(_ message: String, at date: Date) -> [MonitorEffect] {
        now = date
        scanError = message
        return advancePhase()
    }

    private func isHandoffReturn(_ role: PeripheralRole) -> Bool {
        role == .keyboard || role == .mouse
    }

    /// Only a role that truly went absent during or after the handoff can
    /// establish a returning candidate, and a candidate that leaves again
    /// stops qualifying.
    private mutating func trackHandoffReturn(
        _ role: PeripheralRole,
        wasPresent: Bool,
        isPresent: Bool,
        at date: Date
    ) {
        switch phase {
        case .switching, .awaitingDeparture:
            if isPresent {
                if absentBeforeHandoff.remove(role) != nil { return }
                if !wasPresent, absentDuringHandoff.contains(role) {
                    returnedDuringHandoff.insert(role)
                }
            } else {
                if !absentBeforeHandoff.contains(role) {
                    absentDuringHandoff.insert(role)
                }
                returnedDuringHandoff.remove(role)
            }
        case .away:
            if isPresent {
                guard !wasPresent, absentDuringHandoff.contains(role) else { return }
                graceDeadlines[role] = date.addingTimeInterval(timing.reconnectGrace)
                phase = .away(graceUntil: graceDeadlines.values.min())
            } else {
                // Only an observed present-to-absent transition can start a
                // departure; an absence already running before the handoff
                // must not qualify as a new one.
                if wasPresent { absentDuringHandoff.insert(role) }
                if graceDeadlines.removeValue(forKey: role) != nil {
                    phase = .away(graceUntil: graceDeadlines.values.min())
                }
            }
        default:
            break
        }
    }

    private mutating func clearHandoffTracking() {
        departureWatchedFrom = nil
        absentDuringHandoff = []
        absentBeforeHandoff = []
        returnedDuringHandoff = []
        graceDeadlines = [:]
    }

    private mutating func enterAway(at date: Date) {
        absentDuringHandoff.insert(.mouse)
        let candidates = returnedDuringHandoff
        returnedDuringHandoff = []
        absentBeforeHandoff = []
        departureWatchedFrom = nil
        // A confirmed departure starts a fresh alert cycle: a device already
        // alerted before leaving (for example the webcam) alerts again if it
        // is still missing when monitoring resumes.
        alertDelivery.removeAll()
        guard !candidates.isEmpty else {
            graceDeadlines = [:]
            phase = .away(graceUntil: nil)
            return
        }
        let deadline = date.addingTimeInterval(timing.reconnectGrace)
        graceDeadlines = Dictionary(uniqueKeysWithValues: candidates.map { ($0, deadline) })
        phase = .away(graceUntil: deadline)
    }

    private mutating func advancePhase() -> [MonitorEffect] {
        var effects: [MonitorEffect] = []
        switch phase {
        case .starting(let until) where now >= until:
            phase = .onMac
        case .settling(let until) where now >= until:
            phase = .onMac
        case .awaitingDeparture(let until) where now >= until:
            // No fresh confirming scan arrived in time: say so once, then
            // rearm. Old presence never confirms departure.
            departureWatchedFrom = nil
            phase = .onMac
            effects.append(.notifyUnconfirmedHandoff)
        default:
            break
        }
        return effects
    }

    private mutating func evaluateAlerts() -> [MonitorEffect] {
        guard scanError == nil else { return [] }
        var effects: [MonitorEffect] = []
        for role in roles {
            guard let since = absentSince[role],
                  now.timeIntervalSince(since) >= timing.absenceConfirm else { continue }
            switch alertDelivery[role] {
            case .submitted: continue
            case .denied where !notificationsAuthorized: continue
            default: break
            }
            alertDelivery[role] = .submitted(UUID())
            effects.append(.notifyMissing(role, lastNames[role] ?? AppText.roleTitle(role)))
        }
        return effects
    }
}

/// Shared gate for the combined menu action.
enum HandoffGate {
    static func blockers(busy: Bool, configError: String?, config: Config?, phase: LinkPhase?) -> [String] {
        var reasons: [String] = []
        if busy { reasons.append("A command is already running") }
        if let configError = configError { reasons.append("Config error: \(configError)") }
        guard let config = config else {
            if configError == nil { reasons.append("No configuration loaded") }
            return reasons
        }
        guard let phase = phase else {
            reasons.append("Monitoring is not initialized")
            return reasons
        }
        if !phase.canStartHandoff {
            reasons.append("Handoff is unavailable while \(phase.shortName)")
        }
        reasons.append(contentsOf: config.combinedBlockers)
        return reasons
    }
}
