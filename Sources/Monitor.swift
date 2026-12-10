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
    private(set) var alerted: Set<PeripheralRole> = []

    /// A mouse or keyboard that vanished and came back while the handoff
    /// command was in flight. Consumed when the away state starts so the
    /// missing devices get their reconnect grace instead of staying suppressed.
    private var returnDuringHandoff = false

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
        returnDuringHandoff = false
        phase = .switching
        return []
    }

    mutating func switchSucceeded(at date: Date) -> [MonitorEffect] {
        now = date
        if presence[.mouse] == false {
            enterAway(at: date)
        } else {
            phase = .awaitingDeparture(until: date.addingTimeInterval(timing.departureTimeout))
        }
        return []
    }

    mutating func switchFailed(at date: Date) -> [MonitorEffect] {
        now = date
        returnDuringHandoff = false
        phase = .settling(until: date.addingTimeInterval(timing.failureSettle))
        return []
    }

    mutating func resumeMonitoring(at date: Date) -> [MonitorEffect] {
        now = date
        returnDuringHandoff = false
        phase = .onMac
        return []
    }

    /// Advances phase deadlines only. Alerts are evaluated from successful
    /// scans so a stale absence cannot alert just before a reconnect scan.
    mutating func tick(at date: Date) -> [MonitorEffect] {
        now = date
        return advancePhase()
    }

    mutating func scanSucceeded(_ names: [PeripheralRole: String], at date: Date) -> [MonitorEffect] {
        now = date
        scanError = nil

        let tracksHandoffReturns: Bool
        switch phase {
        case .switching, .awaitingDeparture: tracksHandoffReturns = true
        default: tracksHandoffReturns = false
        }

        var returned = Set<PeripheralRole>()
        for role in roles {
            let previous = presence[role]
            let isPresent = names[role] != nil
            presence[role] = isPresent
            if isPresent {
                if previous == false { returned.insert(role) }
                if previous == false || absentSince[role] != nil {
                    if presentSince[role] == nil { presentSince[role] = date }
                }
                if let name = names[role] { lastNames[role] = name }
                absentSince[role] = nil
                // A reconnect is stable only after the same confirmation
                // window used for absence; a one-sample blip must not rearm
                // the alert.
                if let since = presentSince[role],
                   date.timeIntervalSince(since) >= timing.absenceConfirm {
                    alerted.remove(role)
                    presentSince[role] = nil
                }
            } else {
                presentSince[role] = nil
                if absentSince[role] == nil {
                    absentSince[role] = date
                }
            }
        }

        if tracksHandoffReturns, returned.contains(.mouse) || returned.contains(.keyboard) {
            returnDuringHandoff = true
        }

        if case .away(let graceUntil) = phase, graceUntil == nil,
           returned.contains(.mouse) || returned.contains(.keyboard) {
            phase = .away(graceUntil: date.addingTimeInterval(timing.reconnectGrace))
        }

        let effects = advancePhase()

        if case .awaitingDeparture = phase, presence[.mouse] == false {
            enterAway(at: date)
        }

        if case .onMac = phase {
            return effects + evaluateAlerts()
        }
        return effects
    }

    mutating func scanFailed(_ message: String, at date: Date) -> [MonitorEffect] {
        now = date
        scanError = message
        return advancePhase()
    }

    private mutating func enterAway(at date: Date) {
        let graceUntil = returnDuringHandoff
            ? date.addingTimeInterval(timing.reconnectGrace)
            : nil
        returnDuringHandoff = false
        phase = .away(graceUntil: graceUntil)
    }

    private mutating func advancePhase() -> [MonitorEffect] {
        var effects: [MonitorEffect] = []
        switch phase {
        case .starting(let until) where now >= until:
            phase = .onMac
        case .settling(let until) where now >= until:
            phase = .onMac
        case .away(let graceUntil?) where now >= graceUntil:
            phase = .onMac
        case .awaitingDeparture(let until) where now >= until:
            returnDuringHandoff = false
            if presence[.mouse] == false {
                enterAway(at: now)
            } else {
                phase = .onMac
                effects.append(.notifyUnconfirmedHandoff)
            }
        default:
            break
        }
        return effects
    }

    private mutating func evaluateAlerts() -> [MonitorEffect] {
        guard scanError == nil else { return [] }
        var effects: [MonitorEffect] = []
        for role in roles where !alerted.contains(role) {
            guard let since = absentSince[role],
                  now.timeIntervalSince(since) >= timing.absenceConfirm else { continue }
            alerted.insert(role)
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
