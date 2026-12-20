import Darwin
import Foundation

enum Headless {
    static func run(_ arguments: [String]) -> Int32? {
        guard let command = arguments.first else { return nil }
        if let result = DeviceHardware.child(arguments) { return result }
        guard arguments.count == 1 else { return usageError() }
        switch command {
        case "--help", "-h":
            print(usage)
            return 0
        case "--version":
            print("SwitchWatch 1.0.0")
            return 0
        case "--diag": return runDiagnostics()
        case "--run-tests": return runTests()
        default: return isFinderLaunchArgument(command) ? nil : usageError()
        }
    }

    static func isFinderLaunchArgument(_ argument: String) -> Bool {
        guard argument.hasPrefix("-psn_") else { return false }
        let parts = argument.dropFirst(5).split(separator: "_", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part.allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    private static let usage = "usage: SwitchWatch [--diag | --run-tests | --help | --version]"

    private static func usageError() -> Int32 {
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        return 2
    }

    private static func runTests() -> Int32 {
        let suites: [(String, () throws -> Int)] = [
            ("DDC", runDDCTests),
            ("HID++", runMouseTests),
            ("Hardware", runHardwareTests),
            ("App", runAppTests),
            ("AudioVolume", runAudioVolumeTests),
            ("Automation", runAutomationTests),
        ]
        var failed = false
        for (name, suite) in suites {
            do {
                if try suite() != 0 { failed = true }
            } catch {
                failed = true
                print("\(name) tests failed: \(error)")
            }
        }
        if !failed { print("All \(suites.count) test suites passed.") }
        return failed ? 1 : 0
    }

    private static func runDiagnostics() -> Int32 {
        let hardware = DeviceHardware()
        do {
            let devices = try hardware.inventory()
            for device in devices {
                let model = device.vendorID.flatMap { vendor in
                    device.productID.map { String(format: "%04x:%04x", vendor, $0) }
                } ?? "-"
                print("\(device.category.rawValue)\t\(device.name)\t\(device.id)\t\(model)")
            }
            for control in try hardware.controls() {
                let current = control.current.map(String.init) ?? "unknown"
                let choices = control.choices.map { "\($0.name) (\($0.value))" }.joined(separator: ", ")
                print("\(control.kind.rawValue)\t\(control.device.id)\tcurrent=\(current)\t\(choices)")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("Device inventory failed: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}
