import CoreGraphics
import Foundation

/// macOS display sleep state, not a monitor's physical power state.
enum DisplayPowerState: String, Codable, Equatable {
    case on, off, unknown
}

/// One bounded, Mac-wide display-sleep operation. State reads never write DDC.
struct DisplaySleep {
    static let deviceID = "mac-displays"
    static let displayName = "Mac displays"

    private static let commandTimeout: TimeInterval = 5
    private static let verificationInterval: TimeInterval = 0.1
    private static let verificationAttempts = 20

    var runner: ProcessRunning = LiveProcessRunner()
    var readState: () -> DisplayPowerState = DisplaySleep.liveState
    var delay: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)

    func perform(_ action: PowerAutomationAction) -> PowerMonitorResult {
        let target: DisplayPowerState
        let executable: URL
        let arguments: [String]
        switch action {
        case .on:
            target = .on
            executable = URL(fileURLWithPath: "/usr/bin/caffeinate")
            arguments = ["-u", "-t", "1"]
        case .off:
            target = .off
            executable = URL(fileURLWithPath: "/usr/bin/pmset")
            arguments = ["displaysleepnow"]
        case .status:
            return statusResult(readState())
        }

        let output: ProcessOutput
        do {
            output = try runner.run(
                executable: executable, arguments: arguments, timeout: Self.commandTimeout)
        } catch ProcessRunError.timedOut(let seconds) {
            return result(.unverified, readState(),
                          "Command timed out after \(Int(seconds))s; it may have been sent. No retry sent.")
        } catch {
            return result(.failed, readState(),
                          "Could not start display command: \(AppText.describe(error)). No retry sent.")
        }
        guard output.status == 0 else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let suffix = detail.isEmpty ? "" : ": \(detail)"
            return result(.failed, readState(),
                          "Display command exited \(output.status)\(suffix). No retry sent.")
        }

        var state = readState()
        for _ in 0..<Self.verificationAttempts {
            if state == target { break }
            delay(Self.verificationInterval)
            state = readState()
        }
        if state == target { return statusResult(state) }
        return result(.sentUnverified, state,
                      "Command sent, but Mac displays did not confirm \(target.rawValue) state. No retry sent.")
    }

    private func statusResult(_ state: DisplayPowerState) -> PowerMonitorResult {
        switch state {
        case .on:
            return result(.confirmed, state, "Mac displays are awake.")
        case .off:
            return result(.confirmed, state, "Mac displays are asleep.")
        case .unknown:
            return result(.unverified, state, "Mac display state is unavailable or mixed.")
        }
    }

    private func result(
        _ outcome: PowerMonitorResult.Outcome, _ state: DisplayPowerState, _ message: String
    ) -> PowerMonitorResult {
        .init(deviceID: Self.deviceID, name: Self.displayName, outcome: outcome, state: state, message: message)
    }

    static func aggregate(_ asleep: [Bool]) -> DisplayPowerState {
        guard !asleep.isEmpty else { return .unknown }
        let count = asleep.filter { $0 }.count
        if count == asleep.count { return .off }
        if count == 0 { return .on }
        return .unknown
    }

    private static func liveState() -> DisplayPowerState {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return .unknown }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success,
              count > 0, Int(count) <= ids.count else { return .unknown }
        return aggregate(ids.prefix(Int(count)).map { CGDisplayIsAsleep($0) != 0 })
    }
}
