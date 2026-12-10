import Darwin
import Foundation

/// Headless entry points. `run` returns an exit code for a headless mode, or
/// nil when the app should start as the menu bar GUI. Nothing here touches
/// AppKit, so diagnostics and tests never initialize the application.
enum Headless {
    /// Hidden child modes of the bounded DDC helper. DDCChild validates the
    /// argument count and input value and prints its own result.
    private static let ddcChildCommands: Set<String> = [
        "--ddc-displays", "--ddc-read", "--ddc-set",
    ]

    static func run(_ arguments: [String]) -> Int32? {
        guard let command = arguments.first else { return nil }
        if ddcChildCommands.contains(command) {
            return DDCChild.run(arguments)
        }
        switch command {
        case "--help", "-h":
            printUsage()
            return 0
        case "--version":
            print("Desk Handoff \(version)")
            return 0
        case "--diag":
            guard arguments.count == 1 else { return usageError("--diag takes no arguments") }
            return runDiagnostics()
        case "--run-tests":
            guard arguments.count == 1 else { return usageError("--run-tests takes no arguments") }
            return runTests()
        case "--mouse-info":
            guard arguments.count == 1 else { return usageError("--mouse-info takes no arguments") }
            return runMouseInfo()
        case "--mouse-switch-windows":
            guard arguments.count == 1 else { return usageError("--mouse-switch-windows takes no arguments") }
            return runMouseSwitch()
        default:
            // Only Finder's single -psn_<pid>_<id> launch argument means the
            // GUI. Anything else is a mistyped headless flag, so report it
            // instead of quietly starting AppKit.
            if arguments.count == 1, isFinderLaunchArgument(command) { return nil }
            return usageError("Unknown argument \(command)")
        }
    }

    /// Finder's Process Serial Number metadata, for example -psn_0_123456.
    static func isFinderLaunchArgument(_ argument: String) -> Bool {
        guard argument.hasPrefix("-psn_") else { return false }
        let parts = argument.dropFirst(5).split(separator: "_", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    static let version = "1.0.0"

    private static func printUsage() {
        print("""
        usage: DeskHandoff                  launch the menu bar app
               DeskHandoff --diag          read-only hardware diagnostic
               DeskHandoff --run-tests     synthetic test suites (no hardware writes)
               DeskHandoff --help          this text
               DeskHandoff --version       version
        """)
    }

    private static func usageError(_ message: String) -> Int32 {
        writeError("error: \(message)")
        writeError("")
        writeUsageError()
        return 2
    }

    private static func writeUsageError() {
        writeError("""
        usage: DeskHandoff [--diag | --run-tests | --help | --version]
        """)
    }

    private static func writeError(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    private static func runTests() -> Int32 {
        let suites: [(String, () throws -> Int)] = [
            ("DDC", runDDCTests),
            ("Peripheral", runPeripheralTests),
            ("Mouse", runMouseTests),
            ("App", runAppTests),
        ]
        var failedSuites = 0
        for (name, suite) in suites {
            do {
                let failures = try suite()
                if failures == 0 {
                    print("ok - \(name) tests passed")
                } else {
                    failedSuites += 1
                    print("FAIL - \(name) tests reported \(failures) failure(s)")
                }
            } catch {
                failedSuites += 1
                print("FAIL - \(name) tests threw: \(error)")
            }
        }
        if failedSuites == 0 {
            print("All \(suites.count) test suites passed.")
            return 0
        }
        print("\(failedSuites) of \(suites.count) test suites failed.")
        return 1
    }

    private static func runMouseInfo() -> Int32 {
        do {
            let info = try MouseHandoff.info()
            print("hosts=\(info.hosts)")
            print("current=\(info.currentOneBased)")
            return 0
        } catch {
            writeError("error: \(AppText.describe(error))")
            return 1
        }
    }

    private static func runMouseSwitch() -> Int32 {
        do {
            try MouseHandoff.switchToWindows()
            print("sent")
            return 0
        } catch {
            writeError("error: \(AppText.describe(error))")
            return 1
        }
    }

    /// Live hardware seams for `--diag`; tests inject inert closures.
    struct DiagnosticSources {
        var displays: () throws -> [Display]
        var readInput: (String) throws -> UInt16
        var peripherals: ([PeripheralRole: PeripheralID]) throws -> [PeripheralRole: String]
        var mouseInfo: () throws -> HostInfo

        static func live() -> DiagnosticSources {
            let ddc = DDCService(
                executable: MouseService.defaultExecutable,
                runner: LiveProcessRunner())
            return DiagnosticSources(
                displays: { try ddc.displays() },
                readInput: { try ddc.readInput(serial: $0) },
                peripherals: { try Peripherals.snapshot(expected: $0) },
                mouseInfo: { try MouseService().info() })
        }
    }

    /// Read-only: display inventory and current VCP 0x60 values, the peripheral
    /// snapshot, and the mouse host channel. No DDC writes, no HID host change,
    /// no capture session. A missing or malformed config, or any unusable
    /// peripheral role, makes the exit nonzero; inventory still runs.
    static func runDiagnostics(
        configURL: URL = ConfigLoader.defaultURL,
        sources: DiagnosticSources = .live()
    ) -> Int32 {
        print("Desk Handoff diagnostic (read-only; no writes are sent)")
        print("config: \(configURL.path)")

        var failed = false
        let config: Config?
        do {
            let loaded = try ConfigLoader.load(from: configURL)
            config = loaded
            print("config: loaded")
        } catch {
            config = nil
            failed = true
            print("config: \(AppText.describe(error))")
        }

        var displays: [Display] = []
        do {
            displays = try sources.displays()
            print("displays: \(displays.count) found")
            for (index, display) in displays.enumerated() {
                print("  [\(index)] name=\(display.name) serial=\(display.serial)")
            }
        } catch {
            failed = true
            print("displays: scan failed — \(AppText.describe(error))")
        }

        if let config = config {
            for role in PeripheralRole.allCases {
                guard let issue = config.peripherals.roleIssues[role] else { continue }
                failed = true
                print("peripheral \(role.rawValue): \(issue)")
            }

            for role in DisplayRole.allCases {
                guard let display = config.display(role) else { continue }
                let matches = displays.filter { $0.serial == display.serial }
                if matches.isEmpty {
                    failed = true
                    print("\(role.rawValue): serial \(display.serial) not found")
                    continue
                }
                if matches.count > 1 {
                    failed = true
                    print("\(role.rawValue): \(matches.count) displays share serial \(display.serial) (ambiguous)")
                    continue
                }
                do {
                    let raw = try sources.readInput(display.serial)
                    let current = DDC.currentInput(raw)
                    let label = HandoffInput(rawValue: Int(current))?.title ?? "unknown"
                    print("\(role.rawValue): \(matches[0].name) [\(display.serial)] raw=\(raw) current=\(current) (\(label))")
                } catch {
                    failed = true
                    print("\(role.rawValue): read input failed — \(AppText.describe(error))")
                }
            }
        }

        if let config = config {
            let expected = config.peripherals.byRole
            if expected.isEmpty {
                print("peripherals: no usable roles configured")
            } else {
                do {
                    let names = try sources.peripherals(expected)
                    print("peripherals:")
                    for role in PeripheralRole.allCases where expected[role] != nil {
                        if let name = names[role] {
                            print("  \(role.rawValue): present (\(name))")
                        } else {
                            print("  \(role.rawValue): absent")
                        }
                    }
                } catch {
                    failed = true
                    print("peripherals: scan failed — \(AppText.describe(error))")
                }
            }
        }

        do {
            let info = try sources.mouseInfo()
            print("mouse: hosts=\(info.hosts) current=\(info.currentOneBased) (one-based)")
        } catch {
            failed = true
            print("mouse: read-only info failed — \(AppText.describe(error))")
        }

        print(failed ? "diagnostic finished with errors (nothing was written)" : "diagnostic finished (nothing was written)")
        return failed ? 1 : 0
    }
}
