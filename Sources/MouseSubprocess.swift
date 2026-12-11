import Darwin
import Foundation

struct ProcessOutput: Equatable {
    let status: Int32
    let stdout: String
    let stderr: String
}

enum ProcessRunError: Error, CustomStringConvertible {
    case launchFailed(String)
    case timedOut(TimeInterval)

    var description: String {
        switch self {
        case .launchFailed(let message):
            return "Could not start the helper process: \(message)"
        case .timedOut(let seconds):
            return "The helper process exceeded \(Int(seconds))s and was stopped."
        }
    }
}

protocol ProcessRunning {
    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput
}

struct LiveProcessRunner: ProcessRunning {
    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw ProcessRunError.launchFailed("\(error)")
        }

        let deadline = DispatchTime.now() + .milliseconds(Int(timeout * 1000))
        if finished.wait(timeout: deadline) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 2) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 2)
            }
            throw ProcessRunError.timedOut(timeout)
        }

        // Shortcut: pipes are read after exit. The helper prints a small JSON
        // or status line, far below the pipe buffer; revisit if it can grow.
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        return ProcessOutput(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self))
    }
}

/// The signed app binary that runs hardware children. Headless dispatches on
/// the hidden `--hardware-*` modes before AppKit initializes.
enum ChildProcess {
    static var executable: URL {
        if let url = Bundle.main.executableURL { return url }
        let path = CommandLine.arguments.first ?? ""
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(path)
    }
}

enum HIDPPServiceError: LocalizedError, Equatable {
    case failed(String)
    case unverified(String)
    case badOutput(String)

    var errorDescription: String? {
        switch self {
        case .failed(let detail), .unverified(let detail), .badOutput(let detail):
            return detail
        }
    }
}

/// Runs HID++ discovery and host changes in a bounded child. Discovery is
/// read-only. A timed-out host change is unverified: the write may have been
/// sent, and nothing is retried.
struct HIDPPService {
    let executable: URL
    let runner: ProcessRunning
    let timeout: TimeInterval

    init(
        executable: URL = ChildProcess.executable,
        runner: ProcessRunning = LiveProcessRunner(),
        timeout: TimeInterval = MouseHandoff.maximumRuntimeSeconds
    ) {
        self.executable = executable
        self.runner = runner
        self.timeout = timeout
    }

    func controls() throws -> [HIDPPProbe] {
        let output: ProcessOutput
        do {
            output = try runner.run(
                executable: executable,
                arguments: ["--hardware-hidpp-controls"],
                timeout: timeout)
        } catch ProcessRunError.timedOut(let seconds) {
            throw HIDPPServiceError.failed(
                "HID++ helper timed out after \(Int(seconds)) seconds")
        } catch {
            throw HIDPPServiceError.failed("\(error)")
        }
        guard output.status == 0 else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HIDPPServiceError.failed(
                detail.isEmpty ? "HID++ helper exited \(output.status)" : detail)
        }
        do {
            return try JSONDecoder().decode([HIDPPProbe].self, from: Data(output.stdout.utf8))
        } catch {
            throw HIDPPServiceError.badOutput("Invalid HID++ control output from helper")
        }
    }

    /// Sends at most one host change. The child matches the exact device ID,
    /// bounds the channel to the device's host count, and reports `no-op` when
    /// the channel is already selected.
    func setChannel(deviceID: String, channel: Int) throws {
        guard !deviceID.isEmpty, !deviceID.utf8.contains(0),
              deviceID == deviceID.trimmingCharacters(in: .whitespacesAndNewlines),
              DeviceIdentifier.isWritableHIDID(deviceID) else {
            throw HIDPPServiceError.failed(
                "HID++ device ID is not persistent; nothing was sent.")
        }
        guard (1...255).contains(channel) else {
            throw HIDPPServiceError.failed("Channel \(channel) is outside 1 through 255; nothing was sent.")
        }
        let output: ProcessOutput
        do {
            output = try runner.run(
                executable: executable,
                arguments: ["--hardware-hidpp-set", deviceID, String(channel)],
                timeout: timeout)
        } catch ProcessRunError.timedOut(let seconds) {
            throw HIDPPServiceError.unverified(
                "HID++ helper timed out after \(Int(seconds)) seconds; the write may have been sent.")
        } catch {
            throw HIDPPServiceError.failed("\(error)")
        }
        let stdout = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        switch output.status {
        case 0 where stdout == HIDPPSwitchOutcome.sent.rawValue
            || stdout == HIDPPSwitchOutcome.noOp.rawValue:
            return
        case 3:
            throw HIDPPServiceError.unverified(
                detail.isEmpty ? "No confirmation from HID++ helper" : detail)
        default:
            throw HIDPPServiceError.failed(
                detail.isEmpty ? "HID++ helper exited \(output.status)" : detail)
        }
    }
}
