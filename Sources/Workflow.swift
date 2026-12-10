import Foundation

/// Hardware seams. DDC owns display identity matching, the initial Get, the
/// single Set and the bounded readback verification. The workflow only
/// enumerates displays for preflight and asks for a read-only mouse check
/// before any screen write. Tests inject closures instead.
struct HandoffHardware {
    var displays: () throws -> [Display]
    var setInput: (String, UInt8) throws -> Void
    var mouseInfo: () throws -> HostInfo
    var mouseSwitch: () throws -> Void

    static func live(
        executable: URL = MouseService.defaultExecutable,
        runner: ProcessRunning = LiveProcessRunner()
    ) -> HandoffHardware {
        let mouse = MouseService(executable: executable, runner: runner)
        let ddc = DDCService(executable: executable, runner: runner)
        return HandoffHardware(
            displays: { try ddc.displays() },
            setInput: { try ddc.setInput(serial: $0, input: $1) },
            mouseInfo: { try mouse.info() },
            mouseSwitch: { try mouse.switchToWindows() })
    }
}

enum StepStatus: Equatable {
    case ok
    case failed
    case unverified

    var label: String {
        switch self {
        case .ok: return "ok"
        case .failed: return "failed"
        case .unverified: return "unverified"
        }
    }

    var symbol: String {
        switch self {
        case .ok: return "OK"
        case .failed: return "FAIL"
        case .unverified: return "?"
        }
    }
}

struct HandoffReport: Equatable {
    struct Step: Equatable {
        let title: String
        let status: StepStatus
        let detail: String
    }

    var steps: [Step] = []
    var mouseCommandSent = false

    var failed: Bool {
        steps.contains { $0.status == .failed || $0.status == .unverified }
    }

    var summary: String {
        if let step = steps.first(where: { $0.status == .failed || $0.status == .unverified }) {
            return "Stopped at \(step.title): \(step.detail)"
        }
        if mouseCommandSent {
            return "Monitors verified; mouse command sent (reconnection unverified)."
        }
        if let last = steps.last {
            return "\(last.title): \(last.detail)"
        }
        return "No steps."
    }
}

enum HandoffReporting {
    /// The 12 s departure timeout is visible in the menu report even when
    /// notifications are denied. The detail does not depend on scan state.
    static func appendingUnconfirmedDeparture(
        to report: HandoffReport,
        timeout: TimeInterval
    ) -> HandoffReport {
        var updated = report
        let title = "Mouse departure"
        guard !updated.steps.contains(where: { $0.title == title && $0.status == .unverified }) else {
            return updated
        }
        updated.steps.append(.init(
            title: title,
            status: .unverified,
            detail: "Mouse departure was not confirmed within \(Int(timeout)) seconds."))
        return updated
    }
}

struct HandoffWorkflow {
    let config: Config
    let hardware: HandoffHardware
    /// Monitor 2 is written and verified first, then Monitor 1, then the mouse
    /// host change last.
    static let writeOrder: [DisplayRole] = [.monitor2, .monitor1]
    /// MX Master 3 Easy-Switch slots from the desk design: 2 = Mac, 1 = Windows.
    /// The Mac slot is shared with the HID++ child's immediate pre-write check.
    static let macMouseChannel = MouseHandoff.macChannelOneBased
    static let windowsMouseChannel = MouseHandoff.windowsChannelOneBased

    func runCombined() -> HandoffReport {
        var report = HandoffReport()

        let blockers = config.combinedBlockers
        guard blockers.isEmpty else {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: blockers.joined(separator: "; ") + ". Nothing was written."))
            return report
        }
        guard let monitor1 = config.display(.monitor1),
              let monitor2 = config.display(.monitor2),
              let monitor1Windows = monitor1.windowsSource,
              let monitor2Windows = monitor2.windowsSource else {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: "Configuration is incomplete. Nothing was written."))
            return report
        }

        // Preflight enumeration only. DDC.setInput owns the fresh, unique
        // serial match for each write.
        let scanned: [Display]
        do {
            scanned = try hardware.displays()
        } catch {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: "Display scan failed: \(AppText.describe(error)). Nothing was written."))
            return report
        }
        for display in [monitor2, monitor1] {
            let matches = scanned.filter { $0.serial == display.serial }
            if matches.isEmpty {
                report.steps.append(.init(
                    title: "Preflight",
                    status: .failed,
                    detail: "\(display.name) with serial \(display.serial) was not found. Nothing was written."))
                return report
            }
            if matches.count > 1 {
                report.steps.append(.init(
                    title: "Preflight",
                    status: .failed,
                    detail: "\(matches.count) displays report serial \(display.serial); the target is ambiguous. Nothing was written."))
                return report
            }
        }

        // Read-only mouse check before the first input change.
        let info: HostInfo
        do {
            info = try hardware.mouseInfo()
        } catch {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: "Mouse read-only check failed: \(AppText.describe(error)). Nothing was written."))
            return report
        }
        guard info.hosts >= Self.macMouseChannel else {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: "Mouse reports \(info.hosts) Easy-Switch channel(s); channels \(Self.macMouseChannel) (Mac) and \(Self.windowsMouseChannel) (Windows) are required. Nothing was written."))
            return report
        }
        guard info.currentOneBased == Self.macMouseChannel else {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: "Mouse is on Easy-Switch channel \(info.currentOneBased); the Mac channel is \(Self.macMouseChannel). Nothing was written."))
            return report
        }
        report.steps.append(.init(
            title: "Preflight",
            status: .ok,
            detail: "Both displays matched by unique serial; mouse on channel 2 of \(info.hosts), Windows channel 1 available."))

        let plan: [(DisplayConfig, HandoffInput)] = [
            (monitor2, monitor2Windows),
            (monitor1, monitor1Windows),
        ]
        for (display, target) in plan {
            do {
                try hardware.setInput(display.serial, UInt8(target.rawValue))
                report.steps.append(.init(
                    title: "\(display.name) input",
                    status: .ok,
                    detail: "\(target.title) applied; DDC verified (idempotent skip when already correct)."))
            } catch {
                let status = Self.status(for: error)
                let outcome = status == .unverified ? "could not be verified" : "failed"
                report.steps.append(.init(
                    title: "\(display.name) input",
                    status: status,
                    detail: "Set \(target.title) \(outcome): \(AppText.describe(error)). No retry and no rollback; stopping."))
                return report
            }
        }

        do {
            try hardware.mouseSwitch()
            report.mouseCommandSent = true
            report.steps.append(.init(
                title: "Mouse host switch",
                status: .ok,
                detail: "Command sent once. Reconnection to Windows cannot be confirmed from this Mac."))
        } catch {
            report.steps.append(.init(
                title: "Mouse host switch",
                status: .failed,
                detail: "\(AppText.describe(error)) Displays were left as written; no rollback was sent."))
        }
        return report
    }

    func setInput(role: DisplayRole, source: HandoffInput) -> HandoffReport {
        var report = HandoffReport()
        guard let display = config.display(role) else {
            report.steps.append(.init(
                title: role.rawValue,
                status: .failed,
                detail: "No \(role.rawValue) display in the configuration."))
            return report
        }
        do {
            try hardware.setInput(display.serial, UInt8(source.rawValue))
            report.steps.append(.init(
                title: "\(display.name) input",
                status: .ok,
                detail: "\(source.title) applied; DDC verified (idempotent skip when already correct)."))
        } catch {
            let status = Self.status(for: error)
            let outcome = status == .unverified ? "could not be verified" : "failed"
            report.steps.append(.init(
                title: "\(display.name) input",
                status: status,
                detail: "Set \(source.title) \(outcome): \(AppText.describe(error)). No retry and no rollback."))
        }
        return report
    }

    private static func status(for error: Error) -> StepStatus {
        if let ddcError = error as? DDCServiceError, case .unverified = ddcError { return .unverified }
        return .failed
    }
}
