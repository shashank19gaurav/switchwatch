import Foundation

/// Hardware seam for the generic executor. The live `DeviceHardware` (owned
/// by Headless) discovers inventory and controls and applies one bounded
/// step; tests inject fakes instead.
protocol DeviceHardwareType {
    func inventory() throws -> [DeskDevice]
    func controls() -> [DeviceControl]
    func apply(_ step: SwitchStep) throws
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
    /// True when every step was sent, so the run may enter the away state.
    var commandSent = false
    /// Pointer steps exist and were sent; their departure is awaited.
    var pointerCommandSent = false

    var failed: Bool {
        steps.contains { $0.status == .failed || $0.status == .unverified }
    }

    var summary: String {
        if let step = steps.first(where: { $0.status == .failed || $0.status == .unverified }) {
            return "Stopped at \(step.title): \(step.detail)"
        }
        if commandSent {
            return "Command sent."
        }
        if let last = steps.last {
            return "\(last.title): \(last.detail)"
        }
        return "No steps."
    }
}

enum HandoffReporting {
    /// The departure timeout is visible in the menu report even when
    /// notifications are denied. The detail does not depend on scan state.
    static func appendingUnconfirmedDeparture(
        to report: HandoffReport,
        timeout: TimeInterval
    ) -> HandoffReport {
        var updated = report
        let title = "Departure"
        guard !updated.steps.contains(where: { $0.title == title && $0.status == .unverified }) else {
            return updated
        }
        updated.steps.append(.init(
            title: title,
            status: .unverified,
            detail: "Expected departure was not confirmed within \(Int(timeout)) seconds."))
        return updated
    }
}

/// One executor for profile runs and single-step menu actions. Every run
/// preflights all steps against one fresh `controls()` snapshot before the
/// first write: unknown, missing, ambiguous, duplicate, unresolved or
/// unsupported targets stop with zero writes. Execution preserves the
/// configured order within the non-pointer and pointer groups and runs
/// every pointer (`pointer` category) after the other devices. The first
/// failed or unverified step stops the run; nothing is retried or rolled
/// back, and completed steps stay visible in the report.
struct ProfileExecutor {
    let hardware: any DeviceHardwareType

    func run(profile: SwitchProfile) -> HandoffReport {
        execute(steps: profile.steps)
    }

    func run(step: SwitchStep) -> HandoffReport {
        execute(steps: [step])
    }

    private func execute(steps: [SwitchStep]) -> HandoffReport {
        var report = HandoffReport()

        // Unresolved steps (nil value) block the whole run before any scan.
        for step in steps where step.value == nil {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: "Step for \(step.deviceID) has no value chosen. Nothing was written."))
            return report
        }

        let controls: [DeviceControl]
        do {
            controls = try freshControls()
        } catch {
            report.steps.append(.init(
                title: "Preflight",
                status: .failed,
                detail: "Control scan failed: \(AppText.describe(error)). Nothing was written."))
            return report
        }

        // Resolve every step against the same fresh snapshot.
        struct Resolved {
            let step: SwitchStep
            let control: DeviceControl
            let choiceName: String
        }
        var resolved: [Resolved] = []
        var seenTargets = Set<String>()
        for step in steps {
            let key = "\(step.deviceID)|\(step.kind.rawValue)"
            guard seenTargets.insert(key).inserted else {
                report.steps.append(.init(
                    title: "Preflight",
                    status: .failed,
                    detail: "\(step.deviceID) is targeted more than once. Nothing was written."))
                return report
            }
            guard let value = step.value else { continue }
            let matches = controls.filter {
                $0.device.id == step.deviceID && $0.kind == step.kind
            }
            if matches.isEmpty {
                report.steps.append(.init(
                    title: "Preflight",
                    status: .failed,
                    detail: "\(step.deviceID) (\(step.kind.rawValue)) was not found among detected controls. Nothing was written."))
                return report
            }
            if matches.count > 1 {
                report.steps.append(.init(
                    title: "Preflight",
                    status: .failed,
                    detail: "\(matches.count) controls match \(step.deviceID); the target is ambiguous. Nothing was written."))
                return report
            }
            let control = matches[0]
            guard let choice = control.choices.first(where: { $0.value == value }) else {
                let offered = control.choices.map { "\($0.name) (\($0.value))" }.joined(separator: ", ")
                report.steps.append(.init(
                    title: "Preflight",
                    status: .failed,
                    detail: "\(control.device.name) does not support value \(value); supported: \(offered). Nothing was written."))
                return report
            }
            resolved.append(Resolved(step: step, control: control, choiceName: choice.name))
        }

        report.steps.append(.init(
            title: "Preflight",
            status: .ok,
            detail: "All \(resolved.count) target(s) matched detected controls."))

        // Non-pointers first in configured order, then pointers in
        // configured order, so a pointer is always last.
        let ordered = resolved.filter { $0.control.device.category != .pointer }
            + resolved.filter { $0.control.device.category == .pointer }

        var pointerSent = false
        for item in ordered {
            let title = "\(item.control.device.name): \(item.choiceName)"
            do {
                try hardware.apply(item.step)
                if item.control.device.category == .pointer { pointerSent = true }
                let already = item.control.current == item.step.value
                // DDC display inputs are read back, so they verify. A
                // HID++ host change cannot confirm the remote side; the
                // write was accepted, so the step is sent, not verified.
                let detail: String
                if already {
                    detail = "Already \(item.choiceName); no change needed."
                } else if item.step.kind == .logitechChannel {
                    detail = "Command sent (\(item.choiceName)); reconnection unverified."
                } else {
                    detail = "Set to \(item.choiceName); verified."
                }
                report.steps.append(.init(title: title, status: .ok, detail: detail))
            } catch {
                let status = Self.status(for: error)
                let outcome = status == .unverified ? "could not be verified" : "failed"
                report.steps.append(.init(
                    title: title,
                    status: status,
                    detail: "\(item.choiceName) \(outcome): \(AppText.describe(error)). No retry and no rollback; stopping."))
                report.pointerCommandSent = pointerSent
                return report
            }
        }

        report.commandSent = true
        report.pointerCommandSent = pointerSent
        return report
    }

    /// Prefer the throwing fresh scan when the hardware offers one.
    private func freshControls() throws -> [DeviceControl] {
        if let throwing = hardware as? DeviceHardwareThrowing {
            return try throwing.controlsThrowing()
        }
        return hardware.controls()
    }

    private static func status(for error: Error) -> StepStatus {
        if let ddcError = error as? DDCServiceError, case .unverified = ddcError { return .unverified }
        return .failed
    }
}

/// Optional contract for a hardware layer whose control scan can fail; the
/// executor prefers it so a failed scan never reads as "zero controls".
protocol DeviceHardwareThrowing {
    func controlsThrowing() throws -> [DeviceControl]
}
