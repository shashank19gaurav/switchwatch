import Foundation

enum TailscaleServeError: LocalizedError, Equatable {
    case notInstalled
    case commandFailed(String)
    case timedOut
    case unexpectedOutput(String)

    var errorDescription: String? {
        switch self {
        case .notInstalled: return "Tailscale CLI not found. Install Tailscale first."
        case .commandFailed(let detail): return "tailscale serve failed: \(detail)"
        case .timedOut: return "tailscale serve did not answer in time."
        case .unexpectedOutput(let detail): return "Unexpected tailscale serve output: \(detail)"
        }
    }
}

enum TailscaleServeState: Equatable {
    case stopped
    case running(endpoint: String)
    /// Our HTTPS port is serving something else; never touched by start/stop.
    case conflict(String)
}

struct TailscaleServeController {
    static let httpsPort = 8443
    static let candidates = [
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ]
    private static let timeout: TimeInterval = 15

    let executable: URL?
    let runner: ProcessRunning

    init(
        executable: URL? = TailscaleServeController.locate(),
        runner: ProcessRunning = LiveProcessRunner()
    ) {
        self.executable = executable
        self.runner = runner
    }

    static func locate(isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> URL? {
        candidates.first(where: isExecutable).map(URL.init(fileURLWithPath:))
    }

    static let statusArguments = ["serve", "status", "--json"]

    static func target(_ port: UInt16) -> String { "http://127.0.0.1:\(port)" }

    func status(port: UInt16? = nil) throws -> TailscaleServeState {
        try Self.parseStatus(run(Self.statusArguments), target: port.map(Self.target))
    }

    // Foreground Serve ties the mapping to this process, not to a persistent tailnet config.
    func start(port: UInt16, onExit: @escaping (Process) -> Void) throws -> Process {
        guard let executable else { throw TailscaleServeError.notInstalled }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["serve", "--https=\(Self.httpsPort)", Self.target(port)]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { process in DispatchQueue.main.async { onExit(process) } }
        try process.run()
        return process
    }

    private func run(_ arguments: [String]) throws -> String {
        guard let executable else { throw TailscaleServeError.notInstalled }
        let output: ProcessOutput
        do {
            output = try runner.run(executable: executable, arguments: arguments, timeout: Self.timeout)
        } catch ProcessRunError.timedOut {
            throw TailscaleServeError.timedOut
        } catch {
            throw TailscaleServeError.commandFailed("\(error)")
        }
        guard output.status == 0 else {
            let detail = (output.stderr + output.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
            throw TailscaleServeError.commandFailed(detail.isEmpty ? "exit \(output.status)" : detail)
        }
        return output.stdout
    }

    private struct StatusJSON: Decodable {
        struct Handler: Decodable { let Proxy: String? }
        struct Web: Decodable { let Handlers: [String: Handler]? }
        struct Port: Decodable { let HTTPS: Bool?; let TCPForward: String? }
        let TCP: [String: Port]?
        let AllowFunnel: [String: Bool]?
        let Foreground: [String: StatusJSON]?
        let Web: [String: Web]?
    }

    static func parseStatus(_ output: String, target: String?) throws -> TailscaleServeState {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "null" { return .stopped }
        guard let json = try? JSONDecoder().decode(StatusJSON.self, from: Data(trimmed.utf8)) else {
            throw TailscaleServeError.unexpectedOutput(String(trimmed.prefix(120)))
        }
        let suffix = ":\(httpsPort)"
        let conflict = TailscaleServeState.conflict("Tailscale port \(httpsPort) already serves something else.")
        let configs = [json] + Array((json.Foreground ?? [:]).values)
        if configs.contains(where: { config in
            config.AllowFunnel?.contains(where: { $0.key.hasSuffix(suffix) && $0.value }) == true
        }) { return .conflict("Public Funnel is enabled on port \(httpsPort).") }
        let matches = configs.filter { config in
            config.TCP?[String(httpsPort)] != nil || config.Web?.keys.contains { $0.hasSuffix(suffix) } == true
        }
        guard let config = matches.first else { return .stopped }
        let mappings = config.Web?.filter { $0.key.hasSuffix(suffix) } ?? [:]
        let port = config.TCP?[String(httpsPort)]
        guard let target, matches.count == 1, port?.HTTPS == true, port?.TCPForward == nil,
              mappings.count == 1, let (hostPort, web) = mappings.first,
              let handlers = web.Handlers, handlers.count == 1, handlers["/"]?.Proxy == target else {
            return conflict
        }
        return .running(endpoint: "https://\(hostPort)")
    }
}
