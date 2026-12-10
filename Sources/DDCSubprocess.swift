import Foundation

enum DDCServiceError: LocalizedError {
    case childFailed(String)
    case unverified(String)

    var errorDescription: String? {
        switch self {
        case .childFailed(let detail), .unverified(let detail): return detail
        }
    }
}

/// Runs DDC work in a bounded child of the signed executable. `displays` and
/// `displayIdentities` are read-only; `setInput` sends at most one change.
struct DDCService {
    let executable: URL
    let runner: ProcessRunning
    private static let timeout: TimeInterval = 15

    init(
        executable: URL = ChildProcess.executable,
        runner: ProcessRunning = LiveProcessRunner()
    ) {
        self.executable = executable
        self.runner = runner
    }

    /// Every external display with an EDID serial, for config matching.
    func displays() throws -> [Display] {
        try displayIdentities().compactMap { identity in
            guard let serial = identity.serial else { return nil }
            return Display(serial: serial, name: identity.name ?? "Unknown Display")
        }
    }

    /// Every external display proxy, including inventory-only identities.
    func displayIdentities() throws -> [DisplayIdentity] {
        let output = try read(["--hardware-displays"])
        return try decode([DisplayIdentity].self, from: output, context: "display inventory")
    }

    /// Capability and current-input probes for every display. Per-display
    /// failures are carried in each record; only a failed scan throws.
    func controlProbes() throws -> [DisplayControlProbe] {
        let output = try read(["--hardware-controls"])
        return try decode([DisplayControlProbe].self, from: output, context: "display controls")
    }

    func readInput(serial: String) throws -> UInt16 {
        let output = try read(["--ddc-read", serial])
        guard let raw = UInt16(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw DDCServiceError.childFailed("Invalid DDC input readback from helper")
        }
        return raw
    }

    func setInput(serial: String, input: UInt8) throws {
        let output: ProcessOutput
        do {
            output = try run(["--ddc-set", serial, String(input)])
        } catch ProcessRunError.timedOut(let seconds) {
            throw DDCServiceError.unverified(
                "DDC helper timed out after \(Int(seconds)) seconds; the write may have been sent.")
        } catch {
            throw DDCServiceError.childFailed("\(error)")
        }
        let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        switch output.status {
        case 0 where output.stdout == "verified\n":
            return
        case 3:
            throw DDCServiceError.unverified(
                detail.isEmpty ? "No verification from DDC helper" : detail)
        case 1, 2:
            throw DDCServiceError.childFailed(
                detail.isEmpty ? "DDC helper exited \(output.status)" : detail)
        default:
            throw DDCServiceError.unverified(
                detail.isEmpty ? "No verification from DDC helper" : detail)
        }
    }

    private func read(_ arguments: [String]) throws -> String {
        let output: ProcessOutput
        do {
            output = try run(arguments)
        } catch ProcessRunError.timedOut(let seconds) {
            throw DDCServiceError.childFailed(
                "DDC helper timed out after \(Int(seconds)) seconds")
        } catch {
            throw DDCServiceError.childFailed("\(error)")
        }
        guard output.status == 0 else {
            let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw DDCServiceError.childFailed(
                detail.isEmpty ? "DDC helper exited \(output.status)" : detail)
        }
        return output.stdout
    }

    private func run(_ arguments: [String]) throws -> ProcessOutput {
        guard !arguments.contains(where: { $0.utf8.contains(0) }) else {
            throw DDCError.invalidSerial
        }
        return try runner.run(executable: executable, arguments: arguments, timeout: Self.timeout)
    }

    private func decode<T: Decodable>(
        _ type: T.Type,
        from output: String,
        context: String
    ) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: Data(output.utf8))
        } catch {
            throw DDCServiceError.childFailed("Invalid \(context) output from DDC helper")
        }
    }
}

enum DDCChild {
    static func run(_ arguments: [String]) -> Int32 {
        do {
            switch arguments.first {
            case "--ddc-displays" where arguments.count == 1:
                let displays = try DDC.displays()
                print(String(decoding: try JSONEncoder().encode(displays), as: UTF8.self))
            case "--ddc-read" where arguments.count == 2 && validSerial(arguments[1]):
                print(try DDC.readInput(serial: arguments[1]))
            case "--ddc-set" where arguments.count == 3 && validSerial(arguments[1]):
                guard let input = UInt8(arguments[2]), HandoffInput(rawValue: Int(input)) != nil else {
                    return invalidUsage()
                }
                try DDC.setInput(serial: arguments[1], input: input)
                print("verified")
            default:
                return invalidUsage()
            }
            return 0
        } catch {
            writeError(AppText.describe(error))
            if let ddcError = error as? DDCError, case .verificationFailed = ddcError { return 3 }
            return 1
        }
    }

    private static func validSerial(_ serial: String) -> Bool {
        !serial.isEmpty && serial == serial.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func invalidUsage() -> Int32 {
        writeError("Invalid DDC helper arguments")
        return 2
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data("DDC error: \(message)\n".utf8))
    }
}
