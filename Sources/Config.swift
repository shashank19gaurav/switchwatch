import Foundation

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
/// it belongs to stays disabled until Settings gives it a value. The old
/// peripheral fingerprints are used only to bind staged local IDs.
struct Config: Codable {
    var profiles: [SwitchProfile] = []
    /// Per-device alert choices by stable device ID. A missing key inherits
    /// the device category default (keyboards and pointers on, others off).
    var alertPreferences: [String: Bool] = [:]
    /// Optional user-assigned labels by stable device ID (e.g. "Monitor 1"),
    /// rendered as "<label> (<productName>)" when distinct from the product name.
    var deviceNames: [String: String] = [:]
    /// Last-seen product names by stable device ID so offline devices keep a
    /// friendly name in Settings and disconnect headers instead of raw keys.
    var cachedProductNames: [String: String] = [:]
    var legacyPeripherals: PeripheralsConfig?

    init(
        profiles: [SwitchProfile] = [],
        alertPreferences: [String: Bool] = [:],
        deviceNames: [String: String] = [:],
        cachedProductNames: [String: String] = [:],
        legacyPeripherals: PeripheralsConfig? = nil
    ) {
        self.profiles = profiles
        self.alertPreferences = alertPreferences
        self.deviceNames = deviceNames
        self.cachedProductNames = cachedProductNames
        self.legacyPeripherals = legacyPeripherals
    }

    private enum CodingKeys: String, CodingKey {
        case profiles, alertPreferences, deviceNames, cachedProductNames, peripherals
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        profiles = try container.decodeIfPresent([SwitchProfile].self, forKey: .profiles) ?? []
        alertPreferences = try container.decodeIfPresent(
            [String: Bool].self, forKey: .alertPreferences) ?? [:]
        deviceNames = try container.decodeIfPresent(
            [String: String].self, forKey: .deviceNames) ?? [:]
        cachedProductNames = try container.decodeIfPresent(
            [String: String].self, forKey: .cachedProductNames) ?? [:]
        // A missing or malformed peripherals block leaves the rest usable;
        // each legacy role then reports its own issue instead of failing.
        legacyPeripherals = (try? container.decodeIfPresent(
            PeripheralsConfig.self, forKey: .peripherals)) ?? nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(profiles, forKey: .profiles)
        try container.encode(alertPreferences, forKey: .alertPreferences)
        if !deviceNames.isEmpty {
            try container.encode(deviceNames, forKey: .deviceNames)
        }
        if !cachedProductNames.isEmpty {
            try container.encode(cachedProductNames, forKey: .cachedProductNames)
        }
        try container.encodeIfPresent(legacyPeripherals, forKey: .peripherals)
    }

    static func isRawDeviceKey(_ value: String) -> Bool {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = [
            "bluetooth:", "usb:", "display:", "display-inventory:",
            "edid:", "audio:", "hid:", "pending:",
        ]
        return prefixes.contains { lower.hasPrefix($0) }
    }

    static func genericFallbackName(for id: String) -> String {
        let lower = id.lowercased()
        if lower.hasPrefix("display:") || lower.hasPrefix("display-inventory:") || lower.hasPrefix("edid:") {
            return "Display"
        }
        if lower.hasPrefix("bluetooth:") { return "Bluetooth Device" }
        if lower.hasPrefix("usb:") { return "USB Device" }
        if lower.hasPrefix("audio:") { return "Audio Device" }
        if lower.hasPrefix("hid:") { return "HID Device" }
        return "Device"
    }

    static func isGenericDeviceName(_ value: String) -> Bool {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "device", "usb device", "bluetooth device", "display", "audio device",
             "audio input", "audio output", "hid device":
            return true
        default:
            return false
        }
    }

    /// Resolves a user-facing label for a device ID, never returning a raw
    /// stable key (e.g. `bluetooth:…`, `usb:…`, `display:…`, `edid:…`).
    /// Prefers a specific product name over a generic placeholder.
    static func friendlyName(
        for id: String,
        productName: String? = nil,
        cachedNames: [String: String] = [:],
        customNames: [String: String] = [:]
    ) -> String {
        func clean(_ raw: String?) -> String? {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !isRawDeviceKey(trimmed) else { return nil }
            return trimmed
        }
        let live = clean(productName)
        let cached = clean(cachedNames[id])
        let product: String?
        if let live, !isGenericDeviceName(live) {
            product = live
        } else if let cached, !isGenericDeviceName(cached) {
            product = cached
        } else {
            product = live ?? cached
        }
        let custom = clean(customNames[id])
        if let custom {
            if let product, !isGenericDeviceName(product),
               custom.caseInsensitiveCompare(product) != .orderedSame {
                return "\(custom) (\(product))"
            }
            return custom
        }
        return product ?? genericFallbackName(for: id)
    }

    static func displayName(
        for id: String,
        productName: String,
        customNames: [String: String]
    ) -> String {
        friendlyName(for: id, productName: productName, cachedNames: [:], customNames: customNames)
    }

    var peripherals: PeripheralsConfig { legacyPeripherals ?? PeripheralsConfig() }

    func alertEnabled(for device: DeskDevice) -> Bool {
        alertPreferences[device.id] ?? device.category.defaultNotify
    }

    mutating func bindPendingDevices(in connected: [DeskDevice], controls: [DeviceControl]) -> Bool {
        var changed = false
        for (role, fingerprint) in peripherals.byRole {
            let placeholder = "pending:\(role.rawValue)"
            let pending = profiles.flatMap(\.steps).filter { $0.deviceID == placeholder }
            guard alertPreferences[placeholder] != nil || !pending.isEmpty
                    || profiles.contains(where: { $0.expectedDepartures.contains(placeholder) }),
                  let id = DeviceHardware.uniqueDeviceID(vendorID: fingerprint.vendorID,
                                                         productID: fingerprint.productID, in: connected),
                  !id.hasSuffix("-unknown"), !id.hasPrefix("bluetooth:model-") else { continue }
            if !pending.isEmpty {
                let channels = controls.filter { $0.device.id == id && $0.kind == .logitechChannel }
                guard role == .mouse, channels.count == 1, DeviceIdentifier.isWritableHIDID(id),
                      pending.allSatisfy({ $0.kind == .logitechChannel }),
                      !profiles.contains(where: { profile in
                          profile.steps.contains { $0.deviceID == placeholder }
                              && profile.steps.contains { $0.deviceID == id && $0.kind == .logitechChannel }
                      }) else { continue }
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
    private static var applicationSupportURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
    }

    static var defaultURL: URL {
        applicationSupportURL
            .appendingPathComponent("SwitchWatch", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    static var legacyURL: URL {
        applicationSupportURL
            .appendingPathComponent("Desk Handoff", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    /// Copies a legacy Desk Handoff config into SwitchWatch's folder only when
    /// no SwitchWatch config exists yet; never overwrites or removes the old file.
    @discardableResult
    static func migrateLegacyIfNeeded(
        from legacy: URL = legacyURL,
        to destination: URL = defaultURL
    ) throws -> Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path),
              fm.fileExists(atPath: legacy.path) else { return false }
        try fm.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: legacy, to: destination)
        return true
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

    /// Atomically writes the config.
    static func save(_ config: Config, to url: URL = defaultURL) throws {
        try validate(config)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic])
    }

    static func validate(_ config: Config) throws {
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
}
