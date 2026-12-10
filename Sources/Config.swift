import Foundation

enum DisplayRole: String, Codable, CaseIterable {
    case monitor1
    case monitor2
}

/// The inputs the legacy desk config named, as VCP 0x60 input-source values.
/// Kept because the bounded DDC child still validates against this set.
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
    let keyboard: PeripheralID?
    let mouse: PeripheralID?
    let webcam: PeripheralID?

    init(keyboard: PeripheralID? = nil, mouse: PeripheralID? = nil, webcam: PeripheralID? = nil) {
        self.keyboard = keyboard
        self.mouse = mouse
        self.webcam = webcam
    }

    private enum CodingKeys: String, CodingKey {
        case keyboard, mouse, webcam
    }

    /// Each role decodes independently so one missing or malformed role cannot
    /// fail the config and disable the displays or the other roles.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyboard = try? container.decodeIfPresent(PeripheralID.self, forKey: .keyboard)
        mouse = try? container.decodeIfPresent(PeripheralID.self, forKey: .mouse)
        webcam = try? container.decodeIfPresent(PeripheralID.self, forKey: .webcam)
    }

    static func isValid(_ id: PeripheralID) -> Bool {
        (1...65535).contains(id.vendorID) && (1...65535).contains(id.productID)
    }

    private var roles: [(PeripheralRole, PeripheralID?)] {
        [(.keyboard, keyboard), (.mouse, mouse), (.webcam, webcam)]
    }

    /// Roles with a usable USB ID. Invalid or missing roles are omitted.
    var byRole: [PeripheralRole: PeripheralID] {
        var result: [PeripheralRole: PeripheralID] = [:]
        for (role, id) in roles {
            guard let id = id, Self.isValid(id) else { continue }
            result[role] = id
        }
        return result
    }

    /// One message per unusable role, for the menu and `--diag`.
    var roleIssues: [PeripheralRole: String] {
        var issues: [PeripheralRole: String] = [:]
        for (role, id) in roles {
            guard let id = id else {
                issues[role] = "is missing or malformed; expected {\"vendorID\": …, \"productID\": …}."
                continue
            }
            guard Self.isValid(id) else {
                issues[role] = "needs a USB VID/PID from 1 through 65535 (vendorID \(id.vendorID), productID \(id.productID)); replace the sample placeholders."
                continue
            }
        }
        return issues
    }
}

/// The user-local config. Generic form:
///
///     {
///       "profiles": [ { "id": "<UUID>", "system": "Windows",
///                       "steps": [ { "deviceID": "<stable id>",
///                                    "kind": "displayInput" | "logitechChannel",
///                                    "value": 27 | null } ],
///                       "expectedDepartures": ["<stable id>"] } ],
///       "alertPreferences": { "<stable device id>": true }
///     }
///
/// A step with `"value": null` (or no `value` key) is unresolved: the profile
/// it belongs to stays disabled until Settings gives it a value. The legacy
/// desk-specific `displays`/`peripherals` blocks remain readable for
/// migration and are preserved verbatim when the file is saved again.
struct Config: Codable {
    var profiles: [SwitchProfile] = []
    /// Per-device alert choices by stable device ID. A missing key inherits
    /// the device category default (keyboards and pointers on, others off).
    var alertPreferences: [String: Bool] = [:]
    var legacyDisplays: [DisplayConfig]?
    var legacyPeripherals: PeripheralsConfig?

    init(
        profiles: [SwitchProfile] = [],
        alertPreferences: [String: Bool] = [:],
        legacyDisplays: [DisplayConfig]? = nil,
        legacyPeripherals: PeripheralsConfig? = nil
    ) {
        self.profiles = profiles
        self.alertPreferences = alertPreferences
        self.legacyDisplays = legacyDisplays
        self.legacyPeripherals = legacyPeripherals
    }

    private enum CodingKeys: String, CodingKey {
        case profiles, alertPreferences, displays, peripherals
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profiles = try container.decodeIfPresent([SwitchProfile].self, forKey: .profiles) ?? []
        alertPreferences = try container.decodeIfPresent(
            [String: Bool].self, forKey: .alertPreferences) ?? [:]
        legacyDisplays = try container.decodeIfPresent(
            [DisplayConfig].self, forKey: .displays)
        // A missing or malformed peripherals block leaves the rest usable;
        // each legacy role then reports its own issue instead of failing.
        legacyPeripherals = (try? container.decodeIfPresent(
            PeripheralsConfig.self, forKey: .peripherals)) ?? nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profiles, forKey: .profiles)
        try container.encode(alertPreferences, forKey: .alertPreferences)
        try container.encodeIfPresent(legacyDisplays, forKey: .displays)
        try container.encodeIfPresent(legacyPeripherals, forKey: .peripherals)
    }

    /// Legacy migration source, empty when the file has no legacy block.
    var displays: [DisplayConfig] { legacyDisplays ?? [] }
    var peripherals: PeripheralsConfig { legacyPeripherals ?? PeripheralsConfig() }

    func display(_ role: DisplayRole) -> DisplayConfig? {
        displays.first { $0.role == role }
    }

    func alertEnabled(for device: DeskDevice) -> Bool {
        alertPreferences[device.id] ?? device.category.defaultNotify
    }

    mutating func bindPendingDevices(in connected: [DeskDevice], controls: [DeviceControl]) -> Bool {
        var changed = false
        for (role, fingerprint) in peripherals.byRole {
            let placeholder = "pending:\(role.rawValue)"
            let replacesStep = profiles.contains { $0.steps.contains { $0.deviceID == placeholder } }
            guard alertPreferences[placeholder] != nil || replacesStep
                    || profiles.contains(where: { $0.expectedDepartures.contains(placeholder) }),
                  let id = DeviceHardware.uniqueDeviceID(vendorID: fingerprint.vendorID,
                                                         productID: fingerprint.productID, in: connected),
                  !id.hasSuffix("-unknown"), !id.hasPrefix("bluetooth:model-") else { continue }
            if replacesStep {
                let channels = controls.filter { $0.device.id == id && $0.kind == .logitechChannel }
                guard role == .mouse, channels.count == 1, DeviceIdentifier.isWritableHIDID(id) else { continue }
            }
            for index in profiles.indices {
                profiles[index].steps = profiles[index].steps.map { step in
                    step.deviceID == placeholder ? SwitchStep(deviceID: id, kind: step.kind, value: step.value) : step
                }
                profiles[index].expectedDepartures = profiles[index].expectedDepartures.map {
                    $0 == placeholder ? id : $0
                }
            }
            if let enabled = alertPreferences.removeValue(forKey: placeholder), alertPreferences[id] == nil {
                alertPreferences[id] = enabled
            }
            changed = true
        }
        return changed
    }
}

// Synthesized decode requires `expectedDepartures` even though the model
// defaults it to empty, so a profile without the key would fail the whole
// config. Decode leniently, but keep `id` required: profile IDs must stay
// durable across loads. An absent optional step `value` needs no help —
// synthesized decode already yields nil (the unresolved form).
extension SwitchProfile {
    init(from decoder: Decoder) throws {
        struct Keys: CodingKey {
            let stringValue: String
            let intValue: Int?
            init?(stringValue: String) { self.stringValue = stringValue; intValue = nil }
            init?(intValue: Int) { stringValue = ""; self.intValue = intValue }
        }
        let container = try decoder.container(keyedBy: Keys.self)
        id = try container.decode(UUID.self, forKey: Keys(stringValue: "id")!)
        system = try container.decode(String.self, forKey: Keys(stringValue: "system")!)
        steps = try container.decodeIfPresent([SwitchStep].self, forKey: Keys(stringValue: "steps")!) ?? []
        expectedDepartures = try container.decodeIfPresent(
            [String].self, forKey: Keys(stringValue: "expectedDepartures")!) ?? []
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
    case paddedSerial(DisplayRole)
    case serialContainsNUL(DisplayRole)
    case emptyDisplayName(DisplayRole)
    case invalidMacInput(DisplayRole, Int)
    case invalidWindowsInput(DisplayRole, Int)
    case duplicateProfileID(UUID)
    case emptyProfileName(UUID)
    case emptyStepDeviceID(UUID)
    case invalidStepValue(UUID, Int)
    case duplicateStepTarget(UUID, String)
    case emptyExpectedDeparture(UUID)
    case emptyAlertPreferenceKey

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
        case .paddedSerial(let role):
            return "\(role.rawValue).serial has leading or trailing whitespace; use the exact EDID serial."
        case .serialContainsNUL(let role):
            return "\(role.rawValue).serial contains a NUL byte; use the exact EDID serial."
        case .emptyDisplayName(let role):
            return "\(role.rawValue).name is empty."
        case .invalidMacInput(let role, let value):
            return "\(role.rawValue).macInput \(value) is not USB-C (27), HDMI 1 (17) or HDMI 2 (18)."
        case .invalidWindowsInput(let role, let value):
            if role == .monitor1 {
                return "monitor1.windowsInput \(value) must be unset, HDMI 1 (17) or HDMI 2 (18)."
            }
            return "monitor2.windowsInput \(value) must be unset or USB-C (27)."
        case .duplicateProfileID(let id):
            return "Two profiles share the id \(id.uuidString)."
        case .emptyProfileName(let id):
            return "Profile \(id.uuidString) has an empty name."
        case .emptyStepDeviceID(let id):
            return "Profile \(id.uuidString) has a step with an empty deviceID."
        case .invalidStepValue(let id, let value):
            return "Profile \(id.uuidString) has a step value \(value); values must be zero or greater (use null while unresolved)."
        case .duplicateStepTarget(let id, let deviceID):
            return "Profile \(id.uuidString) targets \(deviceID) more than once."
        case .emptyExpectedDeparture(let id):
            return "Profile \(id.uuidString) lists an empty expected-departure device ID."
        case .emptyAlertPreferenceKey:
            return "An alert preference has an empty device ID."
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

    /// Atomically writes the config, preserving any legacy blocks verbatim.
    static func save(_ config: Config, to url: URL = defaultURL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    static func validate(_ config: Config) throws {
        // The legacy block is validated only when present, so a generic
        // file without `displays` is fine; a legacy file keeps its old rules.
        if let legacyDisplays = config.legacyDisplays {
            try validateLegacyDisplays(legacyDisplays)
        }

        var profileIDs = Set<UUID>()
        for profile in config.profiles {
            if !profileIDs.insert(profile.id).inserted {
                throw ConfigIssue.duplicateProfileID(profile.id)
            }
            if profile.system.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ConfigIssue.emptyProfileName(profile.id)
            }
            var targets = Set<String>()
            for step in profile.steps {
                let trimmed = step.deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed != step.deviceID {
                    throw ConfigIssue.emptyStepDeviceID(profile.id)
                }
                if let value = step.value, value < 0 {
                    throw ConfigIssue.invalidStepValue(profile.id, value)
                }
                let key = "\(step.deviceID)|\(step.kind.rawValue)"
                if !targets.insert(key).inserted {
                    throw ConfigIssue.duplicateStepTarget(profile.id, step.deviceID)
                }
            }
            for departure in profile.expectedDepartures
            where departure.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ConfigIssue.emptyExpectedDeparture(profile.id)
            }
        }

        for key in config.alertPreferences.keys
        where key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ConfigIssue.emptyAlertPreferenceKey
        }
    }

    private static func validateLegacyDisplays(_ displays: [DisplayConfig]) throws {
        guard displays.count == 2 else {
            throw ConfigIssue.wrongDisplayCount(displays.count)
        }
        for role in DisplayRole.allCases {
            let count = displays.filter { $0.role == role }.count
            if count == 0 { throw ConfigIssue.displayRoleMissing(role) }
            if count > 1 { throw ConfigIssue.duplicateDisplayRole(role) }
        }

        var serials = Set<String>()
        for display in displays {
            if display.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ConfigIssue.emptyDisplayName(display.role)
            }
            let serial = display.serial.trimmingCharacters(in: .whitespacesAndNewlines)
            if serial.isEmpty {
                throw ConfigIssue.emptySerial(display.role)
            }
            // DDC trims at the matching boundary; reject padding so two roles
            // can never resolve to the same physical display.
            guard serial == display.serial else {
                throw ConfigIssue.paddedSerial(display.role)
            }
            guard !serial.utf8.contains(0) else {
                throw ConfigIssue.serialContainsNUL(display.role)
            }
            if !serials.insert(serial).inserted {
                throw ConfigIssue.duplicateSerial(serial)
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
    }
}
