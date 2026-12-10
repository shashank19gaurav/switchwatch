import Foundation

enum DisplayRole: String, Codable, CaseIterable {
    case monitor1
    case monitor2
}

/// The three inputs the menu offers, as VCP 0x60 input-source values.
enum HandoffInput: Int, CaseIterable {
    case usbC = 27
    case hdmi1 = 17
    case hdmi2 = 18

    var title: String {
        switch self {
        case .usbC: return "USB-C"
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        }
    }
}

struct DisplayConfig: Codable {
    let role: DisplayRole
    let name: String
    let serial: String
    let macInput: Int
    let windowsInput: Int?

    var macSource: HandoffInput? { HandoffInput(rawValue: macInput) }
    var windowsSource: HandoffInput? {
        guard let windowsInput = windowsInput else { return nil }
        return HandoffInput(rawValue: windowsInput)
    }
}

struct PeripheralsConfig: Codable {
    let keyboard: PeripheralID
    let mouse: PeripheralID
    let webcam: PeripheralID

    var byRole: [PeripheralRole: PeripheralID] {
        [.keyboard: keyboard, .mouse: mouse, .webcam: webcam]
    }
}

struct Config: Codable {
    let displays: [DisplayConfig]
    let peripherals: PeripheralsConfig

    func display(_ role: DisplayRole) -> DisplayConfig? {
        displays.first { $0.role == role }
    }

    static let handoffMouseVendorID = 0x046D
    static let handoffMouseProductID = 0xB023

    /// The combined command is the only path that sends HID++ ChangeHost, so
    /// its mouse must be the exact device MouseHandoff targets.
    var mouseMatchesHandoffTarget: Bool {
        peripherals.mouse.vendorID == Config.handoffMouseVendorID
            && peripherals.mouse.productID == Config.handoffMouseProductID
    }

    /// The combined command needs a known Windows input for both displays and
    /// the fixed MX Master 3 identity.
    var combinedBlockers: [String] {
        var reasons: [String] = []
        if display(.monitor1)?.windowsSource == nil {
            reasons.append("Monitor 1 Windows HDMI port is not configured")
        }
        if display(.monitor2)?.windowsSource == nil {
            reasons.append("Monitor 2 Windows USB-C input is not configured")
        }
        if !mouseMatchesHandoffTarget {
            reasons.append("Configured mouse is not the MX Master 3 (046D:B023)")
        }
        return reasons
    }

    var combinedReady: Bool {
        displays.count == 2 && combinedBlockers.isEmpty
    }
}

enum ConfigIssue: Error, Equatable, CustomStringConvertible {
    case missingFile(String)
    case readFailed(String)
    case malformed(String)
    case wrongDisplayCount(Int)
    case displayRoleMissing(DisplayRole)
    case duplicateDisplayRole(DisplayRole)
    case duplicateSerial(String)
    case emptySerial(DisplayRole)
    case emptyDisplayName(DisplayRole)
    case invalidMacInput(DisplayRole, Int)
    case invalidWindowsInput(DisplayRole, Int)
    case invalidPeripheral(String, vendorID: Int, productID: Int)

    var description: String {
        switch self {
        case .missingFile(let path):
            return "No config at \(path). Copy config.sample.json there and replace the placeholders."
        case .readFailed(let detail):
            return "Could not read the config: \(detail)"
        case .malformed(let detail):
            return "Config is not valid JSON: \(detail)"
        case .wrongDisplayCount(let count):
            return "Config needs exactly two displays (monitor1 and monitor2); found \(count)."
        case .displayRoleMissing(let role):
            return "Config has no \(role.rawValue) display."
        case .duplicateDisplayRole(let role):
            return "Config has more than one \(role.rawValue) display."
        case .duplicateSerial(let serial):
            return "Two displays share the serial \(serial); each display must match a unique EDID serial."
        case .emptySerial(let role):
            return "\(role.rawValue).serial is empty."
        case .emptyDisplayName(let role):
            return "\(role.rawValue).name is empty."
        case .invalidMacInput(let role, let value):
            return "\(role.rawValue).macInput \(value) is not USB-C (27), HDMI 1 (17) or HDMI 2 (18)."
        case .invalidWindowsInput(let role, let value):
            if role == .monitor1 {
                return "monitor1.windowsInput \(value) must be unset, HDMI 1 (17) or HDMI 2 (18)."
            }
            return "monitor2.windowsInput \(value) must be unset or USB-C (27)."
        case .invalidPeripheral(let role, let vendorID, let productID):
            return "peripherals.\(role) needs a USB VID/PID above 0 (vendorID \(vendorID), productID \(productID)); replace the sample placeholders."
        }
    }
}

enum ConfigLoader {
    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("Desk Handoff", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    static func load(from url: URL = defaultURL) throws -> Config {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let failure = error as NSError
            if failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoSuchFileError {
                throw ConfigIssue.missingFile(url.path)
            }
            throw ConfigIssue.readFailed("\(url.path): \(failure.localizedDescription)")
        }

        let config: Config
        do {
            config = try JSONDecoder().decode(Config.self, from: data)
        } catch {
            throw ConfigIssue.malformed("\(error)")
        }
        try validate(config)
        return config
    }

    static func validate(_ config: Config) throws {
        guard config.displays.count == 2 else {
            throw ConfigIssue.wrongDisplayCount(config.displays.count)
        }
        for role in DisplayRole.allCases {
            let count = config.displays.filter { $0.role == role }.count
            if count == 0 { throw ConfigIssue.displayRoleMissing(role) }
            if count > 1 { throw ConfigIssue.duplicateDisplayRole(role) }
        }

        var serials = Set<String>()
        for display in config.displays {
            if display.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ConfigIssue.emptyDisplayName(display.role)
            }
            if display.serial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ConfigIssue.emptySerial(display.role)
            }
            if !serials.insert(display.serial).inserted {
                throw ConfigIssue.duplicateSerial(display.serial)
            }
            if HandoffInput(rawValue: display.macInput) == nil {
                throw ConfigIssue.invalidMacInput(display.role, display.macInput)
            }
            if let windowsInput = display.windowsInput {
                let allowed: [HandoffInput] = display.role == .monitor1
                    ? [.hdmi1, .hdmi2]
                    : [.usbC]
                guard allowed.contains(where: { $0.rawValue == windowsInput }) else {
                    throw ConfigIssue.invalidWindowsInput(display.role, windowsInput)
                }
            }
        }

        let peripherals: [(String, Int, Int)] = [
            ("keyboard", config.peripherals.keyboard.vendorID, config.peripherals.keyboard.productID),
            ("mouse", config.peripherals.mouse.vendorID, config.peripherals.mouse.productID),
            ("webcam", config.peripherals.webcam.vendorID, config.peripherals.webcam.productID),
        ]
        for (role, vendorID, productID) in peripherals {
            guard (1...65535).contains(vendorID), (1...65535).contains(productID) else {
                throw ConfigIssue.invalidPeripheral(role, vendorID: vendorID, productID: productID)
            }
        }
    }
}
