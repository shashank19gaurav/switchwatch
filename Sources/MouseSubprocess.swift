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

        // Shortcut: pipes are read after exit. The helper prints a few lines,
        // far below the pipe buffer; revisit if its output can grow.
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        return ProcessOutput(
            status: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self))
    }
}

enum MouseServiceError: Error, CustomStringConvertible {
    case failed(status: Int32, message: String)
    case badOutput(String)

    var description: String {
        switch self {
        case .failed(let status, let message):
            return message.isEmpty ? "Mouse helper exited \(status)." : "Mouse helper exited \(status): \(message)"
        case .badOutput(let output):
            return "Unexpected mouse helper output: \(output)"
        }
    }
}

/// Runs the same signed app executable as a bounded child. The child's
/// `--mouse-info` / `--mouse-switch-windows` modes call MouseHandoff directly,
/// so HID access stays under this app's code identity while the menu app keeps
/// a hard timeout around a possibly hung IOKit call.
struct MouseService {
    let executable: URL
    let runner: ProcessRunning
    let timeout: TimeInterval

    init(
        executable: URL = MouseService.defaultExecutable,
        runner: ProcessRunning = LiveProcessRunner(),
        timeout: TimeInterval = MouseHandoff.maximumRuntimeSeconds
    ) {
        self.executable = executable
        self.runner = runner
        self.timeout = timeout
    }

    static var defaultExecutable: URL {
        if let url = Bundle.main.executableURL { return url }
        let path = CommandLine.arguments.first ?? ""
        if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(path)
    }

    func info() throws -> HostInfo {
        let output = try invoke(["--mouse-info"])
        var hosts: Int?
        var current: Int?
        for line in output.stdout.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let parts = String(line).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = String(parts[0]).trimmingCharacters(in: .whitespaces)
            let value = Int(String(parts[1]).trimmingCharacters(in: .whitespaces))
            if key == "hosts" { hosts = value }
            if key == "current" { current = value }
        }
        guard let hosts = hosts,
              let current = current,
              hosts >= 1,
              (1...hosts).contains(current) else {
            throw MouseServiceError.badOutput(
                output.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return HostInfo(hosts: hosts, currentZeroBased: current - 1)
    }

    func switchToWindows() throws {
        let output = try invoke(["--mouse-switch-windows"])
        let sent = output.stdout
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .contains { String($0).trimmingCharacters(in: .whitespaces) == "sent" }
        guard sent else {
            throw MouseServiceError.badOutput(
                output.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private func invoke(_ arguments: [String]) throws -> ProcessOutput {
        let output = try runner.run(executable: executable, arguments: arguments, timeout: timeout)
        guard output.status == 0 else {
            let stderr = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let stdout = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            throw MouseServiceError.failed(
                status: output.status,
                message: stderr.isEmpty ? stdout : stderr)
        }
        return output
    }
}
