import Foundation

enum DDCServiceError: LocalizedError {
    case childFailed(String)
    case unverified(String)
    case powerOffSent

    var errorDescription: String? {
        switch self {
        case .powerOffSent: return "Power-off sent. No readback."
        case .childFailed(let detail), .unverified(let detail): return detail
        }
    }
}

/// Runs DDC work in a bounded child of the signed executable. `displays` and
/// `displayIdentities` are read-only; `setInput` and `setPower` send at most
/// one change.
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

    /// Every external display proxy, including inventory-only identities.
    func displayIdentities() throws -> [DisplayIdentity] {
        let output = try read(["--hardware-displays"])
        return try decode([DisplayIdentity].self, from: output, context: "display inventory")
    }

    /// Capability and current-input probes for every display. Per-display
    /// failures are carried in each record; only a failed scan throws.
    /// `cached` (serial → confirmed entry) is sent as JSON so the helper can
    /// skip the slow capabilities re-read only for an exact unique match in
    /// the inventory it just read itself.
    func controlProbes(cached: [String: CachedDisplayInputs] = [:]) throws -> [DisplayControlProbe] {
        let output: String
        if cached.isEmpty {
            output = try read(["--hardware-controls"])
        } else {
            guard let data = try? JSONEncoder().encode(cached),
                  let argument = String(data: data, encoding: .utf8) else {
                throw DDCServiceError.childFailed("Could not encode cached display inputs")
            }
            output = try read(["--hardware-controls-cached", argument])
        }
        return try decode([DisplayControlProbe].self, from: output, context: "display controls")
    }

    func setInput(serial: String, input: UInt8) throws {
        try verifiedWrite(["--hardware-ddc-set", serial, String(input)])
    }

    /// Reads VCP 0xD6 power mode.
    func readPower(serial: String) throws -> DisplayPowerState {
        let output = try read(["--hardware-ddc-power-get", serial])
        return try decode(DisplayPowerState.self, from: output, context: "display power")
    }

    /// Sets VCP 0xD6. A power-off the display could not confirm is `.unverified`.
    func setPower(serial: String, power: DisplayPowerTarget) throws {
        try verifiedWrite(["--hardware-ddc-power-set", serial, power.rawValue])
    }

    private func verifiedWrite(_ arguments: [String]) throws {
        let output: ProcessOutput
        do {
            output = try run(arguments)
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
        case 4 where arguments.first == "--hardware-ddc-power-set" && arguments.last == "off":
            throw DDCServiceError.powerOffSent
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

    /// Reads VCP 0x62 volume. Any failure to confirm is `.unverified`.
    func readVolume(serial: String) throws -> DisplayVolume {
        try volume(["--hardware-ddc-volume-get", serial])
    }

    /// Sets VCP 0x62 volume. A sent-but-unconfirmed write is `.unverified`.
    func setVolume(serial: String, value: UInt16) throws -> DisplayVolume {
        try volume(["--hardware-ddc-volume-set", serial, String(value)])
    }

    private func volume(_ arguments: [String]) throws -> DisplayVolume {
        let output: ProcessOutput
        do {
            output = try run(arguments)
        } catch ProcessRunError.timedOut(let seconds) {
            throw DDCServiceError.unverified(
                "DDC helper timed out after \(Int(seconds)) seconds.")
        } catch {
            throw DDCServiceError.childFailed("\(error)")
        }
        let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        switch output.status {
        case 0:
            guard let volume = try? JSONDecoder().decode(
                DisplayVolume.self, from: Data(output.stdout.utf8)) else {
                throw DDCServiceError.unverified(
                    detail.isEmpty ? "Invalid display volume output from DDC helper" : detail)
            }
            return volume
        case 1, 2:
            throw DDCServiceError.childFailed(
                detail.isEmpty ? "DDC helper exited \(output.status)" : detail)
        default:
            throw DDCServiceError.unverified(
                detail.isEmpty ? "No volume verification from DDC helper" : detail)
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
