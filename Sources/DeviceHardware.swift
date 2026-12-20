// DeviceHardware.swift
// Discovery and switching for desk hardware.
//
// Identity is derived only from hardware identity: an EDID serial, a USB or
// Bluetooth serial/address, a pinned USB port, a CoreAudio device UID, or a
// display's CG vendor/model/unit. Array indexes are never identities.
//
// Stable ID formats (lower-case; documented for configs and fingerprints):
//   display:<EDID AN serial>                     writable DDC target
//   display-inventory:<token>                    inventory only, never written
//   usb:<vid>-<pid>-<serial>                     USB device with a serial
//   usb:<vid>-<pid>-port:<locationID>            USB device pinned to its port
//   bluetooth:<address-or-serial>                Bluetooth HID identity
//   bluetooth:model-<vid>-<pid>                  no BT address; model-scoped
//   hid:<vid>-<pid>-unknown                      no serial and no port
//   audio:<CoreAudio device UID>                 standalone audio device
//
// DDC and HID++ work runs in a bounded child of the signed executable. This
// type only orchestrates the children and pure inventory/controls logic.

import CoreAudio
import CoreGraphics
import Foundation
import IOBluetooth
import IOKit

// MARK: - Stable identifiers

enum DeviceIdentifier {
    static let displayPrefix = "display:"
    static let displayFallbackPrefix = "display-inventory:"

    static func display(serial: String) -> String {
        displayPrefix + serial
    }

    static func displayFallback(token: String) -> String {
        displayFallbackPrefix + token
    }

    /// The EDID serial a writable `display:` identifier names, or nil for an
    /// inventory-only identifier. A fallback identifier can never be written.
    static func displaySerial(from identifier: String) -> String? {
        guard identifier.hasPrefix(displayPrefix) else { return nil }
        let serial = String(identifier.dropFirst(displayPrefix.count))
        guard !serial.isEmpty,
              serial == serial.trimmingCharacters(in: .whitespacesAndNewlines),
              !serial.utf8.contains(0) else { return nil }
        return serial
    }

    static func usb(vendorID: Int, productID: Int, serial: String?, locationID: Int?) -> String {
        let base = "usb:\(hex(vendorID))-\(hex(productID))"
        if let serial = identityToken(serial) {
            return "\(base)-\(serial)"
        }
        if let locationID = locationID, locationID != 0 {
            return "\(base)-port:\(hex(locationID, width: 8))"
        }
        return "\(base)-unknown"
    }

    static func hid(
        vendorID: Int,
        productID: Int,
        transport: String?,
        serial: String?,
        deviceAddress: String?,
        locationID: Int?
    ) -> String {
        if isBluetoothTransport(transport) {
            if let raw = identityToken(serial) ?? identityToken(deviceAddress) {
                if let address = bluetoothAddress(raw) {
                    return "bluetooth:\(address)"
                }
                return "bluetooth:\(raw)"
            }
            // Shortcut: a BT device with no address property is model-scoped;
            // two identical models collapse into one row and the ID is never
            // writable. IOHID LocationID is not documented as persistent on
            // the Bluetooth transport, so it is not used as a fallback.
            return "bluetooth:model-\(hex(vendorID))-\(hex(productID))"
        }
        if let serial = identityToken(serial) {
            return "usb:\(hex(vendorID))-\(hex(productID))-\(serial)"
        }
        if let locationID = locationID, locationID != 0 {
            return "usb:\(hex(vendorID))-\(hex(productID))-port:\(hex(locationID, width: 8))"
        }
        return "hid:\(hex(vendorID))-\(hex(productID))-unknown"
    }

    static func audio(uid: String) -> String {
        "audio:" + uid
    }

    /// A HID++ target must have a persistent identity: a Bluetooth address or
    /// serial, or a USB serial/port. Model-scoped and unknown identities are
    /// inventory-only, so a lookalike can never inherit a saved target.
    static func isWritableHIDID(_ identifier: String) -> Bool {
        if identifier.hasPrefix("bluetooth:") {
            let token = identifier.dropFirst("bluetooth:".count)
            return !token.isEmpty && !token.hasPrefix("model-")
        }
        if identifier.hasPrefix("usb:") {
            return !identifier.hasSuffix("-unknown")
                && identifier.count > "usb:".count + 2
        }
        return false
    }

    static func hex(_ value: Int, width: Int = 4) -> String {
        String(format: "%0\(width)x", value)
    }

    static func identityToken(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let words = raw.lowercased().split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return nil }
        return words.joined(separator: "-")
    }

    /// Lower-case 12-hex-digit Bluetooth address, or nil for a non-MAC serial.
    static func bluetoothAddress(_ raw: String) -> String? {
        let hex = raw.lowercased().filter { $0.isHexDigit }
        return hex.count == 12 ? hex : nil
    }
}

// MARK: - Raw registry records

struct USBRecord: Equatable {
    var vendorID: Int
    var productID: Int
    var product: String?
    var serial: String?
    var locationID: Int?
    /// `bDeviceClass`. A hub has no interface records of its own.
    var deviceClass: Int? = nil
    var interfaceClasses: Set<Int> = []
    var interfaceProtocols: Set<Int> = []
}

struct HIDRecord: Equatable {
    var vendorID: Int
    var productID: Int
    var product: String?
    var transport: String?
    var usagePage: Int?
    var usage: Int?
    var serial: String?
    var deviceAddress: String?
    var locationID: Int?
}

struct AudioRecord: Equatable {
    var uid: String
    var name: String?
    var transport: String?
    var inputChannels: Int
    var outputChannels: Int
}

/// A paired and connected Bluetooth device seen through IOBluetooth, used only
/// to fill inventory rows for devices that have no HID or audio interface.
struct BluetoothRecord: Equatable {
    var address: String
    var name: String?
    /// Major and minor classes from the class-of-device field. Phones are
    /// Continuity noise; pointing peripherals are represented through HID.
    var majorClass: Int? = nil
    var minorClass: Int? = nil
}

struct RegistrySnapshot: Equatable {
    var usb: [USBRecord] = []
    var hid: [HIDRecord] = []
    var audio: [AudioRecord] = []
    var bluetooth: [BluetoothRecord] = []
}

/// Child output for one display's control discovery. Capability and current
/// reads fail independently; a display with a writable serial still yields a
/// control with fallback choices and an unknown current value.
struct DisplayControlProbe: Codable, Equatable {
    let identity: DisplayIdentity
    let capabilities: String?
    let current: UInt16?
    let error: String?
    /// True when the helper skipped the capabilities read because the
    /// parent's confirmed entry matched its fresh inventory exactly. The
    /// parent then reuses the cached inputs even if the current-input read
    /// failed (which is reported in `error`, never swallowed).
    var usedCachedInputs = false

    // Custom decode so an older helper (which never emits the flag) still
    // decodes in a newer parent; encoding stays synthesized.
    private enum CodingKeys: String, CodingKey {
        case identity, capabilities, current, error, usedCachedInputs
    }

    init(
        identity: DisplayIdentity,
        capabilities: String?,
        current: UInt16?,
        error: String?,
        usedCachedInputs: Bool = false
    ) {
        self.identity = identity
        self.capabilities = capabilities
        self.current = current
        self.error = error
        self.usedCachedInputs = usedCachedInputs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identity = try container.decode(DisplayIdentity.self, forKey: .identity)
        capabilities = try container.decodeIfPresent(String.self, forKey: .capabilities)
        current = try container.decodeIfPresent(UInt16.self, forKey: .current)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        usedCachedInputs = try container.decodeIfPresent(Bool.self, forKey: .usedCachedInputs) ?? false
    }
}

/// Parent-side cache of successfully parsed display capabilities. Reading a
/// capabilities string costs ~1.2s per monitor over DDC, but its `vcp(60(...))`
/// input list belongs to the monitor's firmware, so a later scan sends the
/// confirmed inputs to the helper, which re-reads its own fresh inventory and
/// skips the read only for the same EDID fingerprint (see
/// `matchesEDIDIdentity`). Reconnects get new registry IDs, so `fallback`/
/// `builtin`/`name`/`audioUID` are deliberately not part of the match.
/// Only confirmed parses are cached; presence, current input and target
/// matching stay fresh.
final class DisplayCapabilityCache {
    private let lock = NSLock()
    private var entries: [String: CachedDisplayInputs] = [:]

    /// Every confirmed entry, keyed by serial, to hand to the helper. The
    /// helper (not the parent's older snapshot) decides reuse against the
    /// inventory it just read, so a reconnect in between cannot skip a read
    /// for a different panel.
    func snapshot() -> [String: CachedDisplayInputs] {
        lock.lock(); defer { lock.unlock() }
        return entries
    }

    func store(identity: DisplayIdentity, inputs: [Int]) {
        guard let serial = identity.serial, !serial.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        entries[serial] = CachedDisplayInputs(identity: identity, inputs: inputs)
    }
}

/// One cached display from the parent: the EDID identity it was parsed from
/// plus the confirmed `vcp(60(...))` inputs. Sent as JSON to the helper,
/// which matches on the EDID fields only (see `canReuseCachedInputs`).
struct CachedDisplayInputs: Codable, Equatable {
    let identity: DisplayIdentity
    let inputs: [Int]
}

extension DisplayIdentity {
    /// Strong EDID fingerprint: serial + vendor + product + numeric serial,
    /// all present. Missing optional fields never count as proof of the
    /// same panel — two different monitors that both fail to report a
    /// serialNumber would otherwise compare equal. Excludes `fallback`
    /// (a per-connection registry ID), `builtin`, `name` and `audioUID`.
    func matchesEDIDIdentity(_ other: DisplayIdentity) -> Bool {
        guard let serial, !serial.isEmpty, serial == other.serial,
              let vendorID, vendorID == other.vendorID,
              let productID, productID == other.productID,
              let serialNumber, serialNumber == other.serialNumber else {
            return false
        }
        return true
    }
}

// MARK: - DeviceHardware

struct DeviceHardware: DeviceHardwareType {
    struct Sources {
        var registry: () throws -> RegistrySnapshot = { RegistrySnapshot() }
        var displays: () throws -> [DisplayIdentity] = { [] }
        var cgDisplays: () -> [DisplayIdentity] = { [] }
        var displayProbes: (_ cached: [String: CachedDisplayInputs]) throws -> [DisplayControlProbe] = { _ in [] }
        var hidppProbes: () throws -> [HIDPPProbe] = { [] }
        var setDisplayInput: (String, UInt8) throws -> Void = { _, _ in }
        var setLogitechChannel: (String, Int) throws -> Void = { _, _ in }
        var readDisplayPower: (String) throws -> DisplayPowerState = { _ in .unknown }
        var setDisplayPower: (String, DisplayPowerTarget) throws -> Void = { _, _ in }

        static func live() -> Sources {
            let ddc = DDCService()
            let hidpp = HIDPPService()
            return Sources(
                registry: { try liveRegistry() },
                displays: { try ddc.displayIdentities() },
                cgDisplays: { liveCGDisplays() },
                displayProbes: { try ddc.controlProbes(cached: $0) },
                hidppProbes: { try hidpp.controls() },
                setDisplayInput: { try ddc.setInput(serial: $0, input: $1) },
                setLogitechChannel: { try hidpp.setChannel(deviceID: $0, channel: $1) },
                readDisplayPower: { try ddc.readPower(serial: $0) },
                setDisplayPower: { try ddc.setPower(serial: $0, power: $1) })
        }
    }

    /// Shared across scans of one app instance; the bounded helper process
    /// exits per call, so the cache must live in the parent.
    let capabilityCache = DisplayCapabilityCache()

    private let sources: Sources

    init() {
        sources = .live()
    }

    init(sources: Sources) {
        self.sources = sources
    }

    // MARK: Inventory

    /// Reads macOS registries and both display sources. CoreGraphics supplies
    /// every online display; DDC identities enrich matched rows and add
    /// displays macOS is not driving. Unmatched CG rows are inventory-only and
    /// can never be a write target.
    func inventory() throws -> [DeskDevice] {
        try peripherals() + displays()
    }

    func peripherals() throws -> [DeskDevice] {
        Self.buildInventory(displays: [], registry: try sources.registry())
    }

    func displaySample() throws -> [DeskDevice] {
        let identities = try sources.displays()
        let displays = Self.mergeDisplays(ddc: identities, cg: sources.cgDisplays())
        return Self.buildInventory(displays: displays, registry: RegistrySnapshot())
    }

    func displays() -> [DeskDevice] {
        if let sample = try? displaySample() { return sample }
        return Self.buildInventory(displays: sources.cgDisplays(), registry: RegistrySnapshot())
    }

    /// Writable external displays are sourced from DDC identities. Inventory-only
    /// CoreGraphics rows never become power targets.
    func writableDisplays() throws -> [DeskDevice] {
        return try sources.displays().compactMap { identity in
            guard !identity.builtin, let serial = identity.serial, Self.validSerial(serial) else { return nil }
            let id = DeviceIdentifier.display(serial: serial)
            return DeskDevice(id: id, name: identity.name ?? "Display", category: .display)
        }
    }

    func readDisplayPower(deviceID: String) throws -> DisplayPowerState {
        guard let serial = DeviceIdentifier.displaySerial(from: deviceID) else {
            throw DDCServiceError.childFailed("\(deviceID) is not a writable display identity.")
        }
        return try sources.readDisplayPower(serial)
    }

    func setDisplayPower(deviceID: String, target: DisplayPowerTarget) throws {
        guard let serial = DeviceIdentifier.displaySerial(from: deviceID) else {
            throw DDCServiceError.childFailed("\(deviceID) is not a writable display identity.")
        }
        try sources.setDisplayPower(serial, target)
    }

    /// Pairs each DDC identity with one CoreGraphics display by EDID numeric
    /// identity, so a single DDC panel cannot hide the other CG displays.
    /// A vendor/model fallback requires one candidate on each side and
    /// at least one missing serial.
    static func mergeDisplays(ddc: [DisplayIdentity], cg: [DisplayIdentity]) -> [DisplayIdentity] {
        var used = Set<Int>()
        var merged: [DisplayIdentity] = []
        for identity in ddc {
            let uniqueModel = ddc.filter {
                $0.vendorID == identity.vendorID && $0.productID == identity.productID
            }.count == 1
            if let index = matchCGDisplay(identity, in: cg, excluding: used, allowModelFallback: uniqueModel) {
                used.insert(index)
            }
            merged.append(identity)
        }
        for (index, identity) in cg.enumerated() where !used.contains(index) {
            merged.append(identity)
        }
        return merged
    }

    static func matchCGDisplay(
        _ identity: DisplayIdentity,
        in cg: [DisplayIdentity],
        excluding used: Set<Int>,
        allowModelFallback: Bool
    ) -> Int? {
        guard identity.vendorID != nil, identity.productID != nil else { return nil }
        let matches = cg.indices.filter {
            cg[$0].vendorID == identity.vendorID && cg[$0].productID == identity.productID
        }
        let serial = identity.serialNumber ?? 0
        if serial != 0 {
            let exact = matches.filter { !used.contains($0) && cg[$0].serialNumber == serial }
            if exact.count == 1 { return exact[0] }
        }
        guard allowModelFallback, matches.count == 1, let match = matches.first,
              !used.contains(match), serial == 0 || (cg[match].serialNumber ?? 0) == 0 else { return nil }
        return match
    }

    /// First-run migration only: resolves a legacy VID/PID to a stable ID when
    /// exactly one connected device matches. The result is persisted and used
    /// for later writes; VID/PID alone is never a write target, and two
    /// lookalikes resolve to nil.
    static func uniqueDeviceID(vendorID: Int, productID: Int, in devices: [DeskDevice]) -> String? {
        let matches = devices.filter {
            $0.vendorID == vendorID && $0.productID == productID
        }
        return matches.count == 1 ? matches[0].id : nil
    }

    static func buildInventory(
        displays: [DisplayIdentity],
        registry: RegistrySnapshot
    ) -> [DeskDevice] {
        var rows: [String: DeskDevice] = [:]

        func upsert(_ device: DeskDevice) {
            guard let existing = rows[device.id] else {
                rows[device.id] = device
                return
            }
            rows[device.id] = DeskDevice(
                id: device.id,
                name: existing.name.isEmpty ? device.name : existing.name,
                category: mergeCategory(existing.category, device.category),
                vendorID: existing.vendorID ?? device.vendorID,
                productID: existing.productID ?? device.productID)
        }

        // Displays. Transient/generic external placeholders (CoreGraphics rows
        // with no EDID serial, or unnamed "Display" / "Display <v>-<p>" rows)
        // are ignored; built-in and named serial-less DDC panels are retained.
        var displayIDs = Set<String>()
        for identity in displays {
            let serial = identity.serial?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id: String
            if let serial, !serial.isEmpty {
                id = DeviceIdentifier.display(serial: serial)
            } else if !isTransientDisplayPlaceholder(identity), !identity.fallback.isEmpty {
                id = DeviceIdentifier.displayFallback(token: identity.fallback)
            } else {
                continue
            }
            let name = displayName(identity.name)
            if displayIDs.contains(id) {
                let fallback = DeviceIdentifier.displayFallback(token: identity.fallback)
                guard !identity.fallback.isEmpty, fallback != id,
                      displayIDs.insert(fallback).inserted else { continue }
                rows[fallback] = DeskDevice(id: fallback, name: name, category: .display)
                continue
            }
            displayIDs.insert(id)
            rows[id] = DeskDevice(id: id, name: name, category: .display)
        }

        let usbDevices = registry.usb.filter { $0.vendorID > 0 && $0.productID > 0 }
        var foldedHID = Set<Int>()
        var foldedAudio = Set<Int>()

        // One row per physical USB composite.
        for usb in usbDevices {
            var keyboard = false
            var pointer = false
            for (index, hid) in registry.hid.enumerated() where !foldedHID.contains(index) {
                guard usbMatches(hid: hid, usb: usb) else { continue }
                foldedHID.insert(index)
                if isKeyboardHID(hid) { keyboard = true }
                if isPointerHID(hid) { pointer = true }
            }

            var audioInput = false
            var audioOutput = false
            for (index, audio) in registry.audio.enumerated() where !foldedAudio.contains(index) {
                guard audioMatches(audio, usb: usb, allUSB: usbDevices) else { continue }
                foldedAudio.insert(index)
                if audio.inputChannels > 0 { audioInput = true }
                if audio.outputChannels > 0 { audioOutput = true }
            }

            // A USB HID interface protocol identifies the primary function:
            // 1 keyboard, 2 mouse. It wins over secondary collections.
            let category: DeviceCategory
            if usb.interfaceProtocols.contains(1) {
                category = .keyboard
            } else if usb.interfaceProtocols.contains(2) {
                category = .pointer
            } else if keyboard {
                category = .keyboard
            } else if pointer {
                category = .pointer
            } else if usb.interfaceClasses.contains(videoInterfaceClass) {
                category = .webcam
            } else if audioOutput {
                category = .audioOutput
            } else if audioInput {
                category = .audioInput
            } else {
                category = .usb
            }
            // Hubs and functionless HID interfaces are desk infrastructure,
            // not peripherals; a named HID device is preserved.
            if category == .usb && (isHub(usb) || isGenericHID(usb)) {
                continue
            }
            upsert(DeskDevice(
                id: DeviceIdentifier.usb(
                    vendorID: usb.vendorID,
                    productID: usb.productID,
                    serial: usb.serial,
                    locationID: usb.locationID),
                name: usb.product ?? "USB Device",
                category: category,
                vendorID: usb.vendorID,
                productID: usb.productID))
        }

        // Bluetooth and other HID interfaces, grouped by stable identity so a
        // device's several top-level collections occupy one row. A pointer
        // collection identifies a Bluetooth pointing device even when it also
        // exposes keyboard usages (as the MX Master does).
        struct HIDGroup {
            var name: String
            var vendorID: Int
            var productID: Int
            var keyboard = false
            var pointer = false
            var bluetooth = false
        }
        var hidGroups: [String: HIDGroup] = [:]
        for (index, hid) in registry.hid.enumerated() where !foldedHID.contains(index) {
            guard hid.vendorID > 0, hid.productID > 0 else { continue }
            let id = DeviceIdentifier.hid(
                vendorID: hid.vendorID,
                productID: hid.productID,
                transport: hid.transport,
                serial: hid.serial,
                deviceAddress: hid.deviceAddress,
                locationID: hid.locationID)
            var group = hidGroups[id] ?? HIDGroup(
                name: hid.product ?? "Device",
                vendorID: hid.vendorID,
                productID: hid.productID)
            group.keyboard = group.keyboard || isKeyboardHID(hid)
            group.pointer = group.pointer || isPointerHID(hid)
            group.bluetooth = group.bluetooth || isBluetoothTransport(hid.transport)
            hidGroups[id] = group
        }
        for (id, group) in hidGroups {
            let category: DeviceCategory
            if group.bluetooth {
                let pointer = group.pointer
                    || isKnownPointerModel(vendorID: group.vendorID, productID: group.productID)
                category = pointer ? .pointer : (group.keyboard ? .keyboard : .bluetooth)
            } else {
                category = group.keyboard ? .keyboard : (group.pointer ? .pointer : .usb)
            }
            upsert(DeskDevice(
                id: id,
                name: group.name,
                category: category,
                vendorID: group.vendorID,
                productID: group.productID))
        }

        // CoreAudio devices that are not part of a USB composite. Display
        // audio (HDMI/DisplayPort) is a child of a display row, and virtual
        // devices are software endpoints; neither is a desk peripheral.
        for (index, audio) in registry.audio.enumerated() where !foldedAudio.contains(index) {
            guard !isNoiseAudio(audio) else { continue }
            let uid = audio.uid.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !uid.isEmpty, audio.inputChannels > 0 || audio.outputChannels > 0 else {
                continue
            }
            let category: DeviceCategory = audio.outputChannels > 0 ? .audioOutput : .audioInput
            upsert(DeskDevice(
                id: DeviceIdentifier.audio(uid: uid),
                name: audio.name ?? (category == .audioOutput ? "Audio Output" : "Audio Input"),
                category: category))
        }

        // Connected Bluetooth devices with no HID or audio interface of their
        // own. An address already represented by a HID row keeps that row; an
        // audio UID that names the address keeps the audio row. Addresses are
        // normalized, and an unparseable address is skipped. A pointing
        // peripheral's alias or a phone never adds a row: HID owns the
        // pointer's canonical identity, so a scan that precedes HID discovery
        // cannot strand a duplicate row that the engine would retain as
        // missing. Other peripherals keep their row until a HID DeviceAddress
        // dedupes it.
        let hidAddresses = Set(registry.hid.compactMap {
            $0.deviceAddress.flatMap(DeviceIdentifier.bluetoothAddress)
        })
        // Name fallback applies only when unambiguous: exactly one address-less
        // Bluetooth HID row and exactly one IOBluetooth record share the token.
        var addresslessHIDByToken: [String: Set<String>] = [:]
        for (index, hid) in registry.hid.enumerated() where !foldedHID.contains(index) {
            guard hid.vendorID > 0, hid.productID > 0,
                  isBluetoothTransport(hid.transport),
                  hid.deviceAddress.flatMap(DeviceIdentifier.bluetoothAddress) == nil,
                  hid.serial.flatMap(DeviceIdentifier.bluetoothAddress) == nil else {
                continue
            }
            let token = productToken(hid.product ?? "")
            guard !token.isEmpty else { continue }
            let id = DeviceIdentifier.hid(
                vendorID: hid.vendorID, productID: hid.productID, transport: hid.transport,
                serial: hid.serial, deviceAddress: hid.deviceAddress, locationID: hid.locationID)
            addresslessHIDByToken[token, default: []].insert(id)
        }
        var btCountByToken: [String: Int] = [:]
        for record in registry.bluetooth where !isHIDAliasClass(record) {
            let token = productToken(record.name ?? "")
            if !token.isEmpty { btCountByToken[token, default: 0] += 1 }
        }
        let unambiguousHIDNameTokens = Set(addresslessHIDByToken.compactMap { token, ids in
            ids.count == 1 && btCountByToken[token] == 1 ? token : nil
        })

        var bluetoothSeen = Set<String>()
        for record in registry.bluetooth {
            guard let address = DeviceIdentifier.bluetoothAddress(record.address),
                  !isHIDAliasClass(record),
                  bluetoothSeen.insert(address).inserted else { continue }
            let id = "bluetooth:\(address)"
            let nameToken = productToken(record.name ?? "")
            guard !hidAddresses.contains(address),
                  rows[id] == nil,
                  (nameToken.isEmpty || !unambiguousHIDNameTokens.contains(nameToken)),
                  !audioMentions(address: address, audio: registry.audio) else {
                continue
            }
            rows[id] = DeskDevice(
                id: id,
                name: record.name ?? "Bluetooth Device",
                category: .bluetooth)
        }

        return rows.values.sorted { left, right in
            let leftRank = categoryRank(left.category)
            let rightRank = categoryRank(right.category)
            if leftRank != rightRank { return leftRank < rightRank }
            let leftName = left.name.lowercased()
            let rightName = right.name.lowercased()
            if leftName != rightName { return leftName < rightName }
            return left.id < right.id
        }
    }

    // MARK: Controls

    /// A single failed source leaves the other controls available. Probe
    /// failures ride along in the same result so a report describes its own
    /// scan, even when the menu refresh scans on another queue.
    func controlScan() throws -> ControlScan {
        var displayError: Error?
        var hidError: Error?
        var found: [DeviceControl] = []
        var problems: [String: String] = [:]
        do {
            found += try makeDisplayControls()
        } catch {
            displayError = error
        }
        do {
            found += try makeHIDPPControls(problems: &problems)
        } catch {
            hidError = error
        }
        if let displayError, hidError != nil {
            throw displayError
        }
        return ControlScan(controls: Self.deduplicated(found), problems: problems)
    }

    private func makeDisplayControls() throws -> [DeviceControl] {
        let cache = capabilityCache
        // One snapshot per scan: the same dictionary goes to the helper and
        // is looked up for skipped probes. A second scan landing in between
        // (menu refresh vs. preflight) can then never drop this scan's inputs.
        let sent = cache.snapshot()
        let probes: [DisplayControlProbe]
        do {
            probes = try sources.displayProbes(sent)
        } catch {
            // Capability/current discovery failed. The display list itself may
            // still work; fallback choices keep the input modes selectable.
            let identities: [DisplayIdentity]
            do {
                identities = try sources.displays()
            } catch {
                throw error
            }
            probes = identities.map {
                DisplayControlProbe(identity: $0, capabilities: nil, current: nil, error: nil)
            }
        }

        return probes.compactMap { probe in
            guard let serial = probe.identity.serial?
                .trimmingCharacters(in: .whitespacesAndNewlines), !serial.isEmpty else {
                return nil
            }
            // The helper flags a skipped read (unique EDID match); reuse the
            // inputs sent in this scan's snapshot then, even if reading the
            // current input failed and landed in `error`.
            let supported: [Int]
            if probe.usedCachedInputs,
               let cached = sent[serial],
               cached.identity.matchesEDIDIdentity(probe.identity) {
                supported = cached.inputs
            } else if let parsed = probe.capabilities
                .flatMap(DDC.inputValues(fromCapabilities:)), !parsed.isEmpty {
                supported = parsed
                cache.store(identity: probe.identity, inputs: parsed)
            } else {
                supported = []
            }
            let current = probe.current.map { Int(DDC.currentInput($0)) }
            return DeviceControl(
                device: DeskDevice(
                    id: DeviceIdentifier.display(serial: serial),
                    name: probe.identity.name ?? "Display",
                    category: .display),
                kind: .displayInput,
                choices: Self.inputChoices(supported: supported, current: current),
                current: current)
        }
    }

    private func makeHIDPPControls(problems: inout [String: String]) throws -> [DeviceControl] {
        try sources.hidppProbes().compactMap { probe in
            if let error = probe.error, !error.isEmpty,
               DeviceIdentifier.isWritableHIDID(probe.deviceID) {
                problems[probe.deviceID] = error
            }
            guard DeviceIdentifier.isWritableHIDID(probe.deviceID),
                  let hosts = probe.hosts, hosts >= 1,
                  let current = probe.currentOneBased, (1...hosts).contains(current) else {
                return nil
            }
            return DeviceControl(
                device: DeskDevice(
                    id: probe.deviceID,
                    name: probe.name,
                    category: probe.category,
                    vendorID: probe.vendorID,
                    productID: probe.productID),
                kind: .logitechChannel,
                choices: (1...hosts).map { DeviceChoice(value: $0, name: "Channel \($0)") },
                current: current)
        }
    }

    static func deduplicated(_ controls: [DeviceControl]) -> [DeviceControl] {
        func key(_ control: DeviceControl) -> String {
            "\(control.device.id)|\(control.kind.rawValue)"
        }
        var counts: [String: Int] = [:]
        for control in controls {
            counts[key(control), default: 0] += 1
        }
        return controls
            .filter { counts[key($0)] == 1 }
            .sorted { left, right in
                if left.kind != right.kind { return left.kind.rawValue < right.kind.rawValue }
                if left.device.name != right.device.name {
                    return left.device.name < right.device.name
                }
                return left.device.id < right.device.id
            }
    }

    static let standardInputValues = [27, 17, 18, 15, 16]

    static func inputChoices(supported: [Int], current: Int?) -> [DeviceChoice] {
        var values = supported.isEmpty ? standardInputValues : supported
        values = values.filter { (0...255).contains($0) }
        if let current, !values.contains(current) {
            values.append(current)
        }
        return values.map { DeviceChoice(value: $0, name: inputName($0)) }
    }

    static func inputName(_ value: Int) -> String {
        switch value {
        case 1: return "VGA"
        case 2: return "DVI 1"
        case 3: return "DVI 2"
        case 4: return "Composite 1"
        case 5: return "Composite 2"
        case 6: return "S-Video 1"
        case 7: return "S-Video 2"
        case 11: return "Component 1"
        case 12: return "Component 2"
        case 13: return "Component 3"
        case 15: return "DisplayPort 1"
        case 16: return "DisplayPort 2"
        case 17: return "HDMI 1"
        case 18: return "HDMI 2"
        case 19: return "HDMI 3"
        case 27: return "USB-C"
        default: return "Input \(value)"
        }
    }

    // MARK: Apply

    /// Applies one step to an exact target. A display step requires a writable
    /// `display:<EDID serial>` identity; an inventory-only identifier, a nil
    /// value or an unsupported channel is rejected before any child starts.
    func apply(_ step: SwitchStep) throws {
        guard let value = step.value else {
            throw DDCServiceError.childFailed(
                "Step for \(step.deviceID) has no value chosen; nothing was written.")
        }
        switch step.kind {
        case .displayInput:
            guard let serial = DeviceIdentifier.displaySerial(from: step.deviceID) else {
                throw DDCServiceError.childFailed(
                    "\(step.deviceID) is not a writable display identity; nothing was written.")
            }
            guard (0...255).contains(value) else {
                throw DDCServiceError.childFailed(
                    "Display input \(value) is outside 0 through 255; nothing was written.")
            }
            do {
                try sources.setDisplayInput(serial, UInt8(value))
            } catch let error as DDCServiceError {
                throw error
            } catch {
                throw DDCServiceError.childFailed(AppText.describe(error))
            }
        case .logitechChannel:
            guard Self.validDeviceID(step.deviceID),
                  DeviceIdentifier.isWritableHIDID(step.deviceID) else {
                throw DDCServiceError.childFailed(
                    "\(step.deviceID) is not a persistent HID++ target; nothing was written.")
            }
            guard (1...255).contains(value) else {
                throw DDCServiceError.childFailed(
                    "Channel \(value) is outside 1 through 255; nothing was written.")
            }
            do {
                try sources.setLogitechChannel(step.deviceID, value)
            } catch let error as HIDPPServiceError {
                switch error {
                case .unverified(let detail):
                    throw DDCServiceError.unverified(detail)
                case .failed(let detail), .badOutput(let detail):
                    throw DDCServiceError.childFailed(detail)
                }
            } catch {
                throw DDCServiceError.childFailed(AppText.describe(error))
            }
        }
    }

    // MARK: Child modes

    /// Hidden child entry points. Nil means "not a hardware child", so Headless
    /// keeps ownership of public arguments and GUI launch.
    static func child(_ arguments: [String]) -> Int32? {
        guard let command = arguments.first else { return nil }
        switch command {
        case "--hardware-displays" where arguments.count == 1:
            return runChild {
                try writeJSON(DDC.displayIdentities())
            }
        case "--hardware-controls" where arguments.count == 1:
            return runChild {
                try writeJSON(displayControlProbes(cached: [:]))
            }
        case "--hardware-controls-cached" where arguments.count == 2:
            guard let data = arguments[1].data(using: .utf8),
                  let cached = try? JSONDecoder().decode(
                    [String: CachedDisplayInputs].self, from: data) else {
                return childUsage()
            }
            return runChild {
                try writeJSON(displayControlProbes(cached: cached))
            }
        case "--hardware-hidpp-controls" where arguments.count == 1:
            return runChild {
                try writeJSON(MouseHandoff.controls())
            }
        case "--hardware-ddc-set" where arguments.count == 3:
            guard validSerial(arguments[1]),
                  let input = Int(arguments[2]), (0...255).contains(input) else {
                return childUsage()
            }
            return runChild {
                try DDC.setInput(serial: arguments[1], input: UInt8(input))
                print("verified")
            }
        case "--hardware-ddc-volume-get" where arguments.count == 2:
            guard validSerial(arguments[1]) else {
                return childUsage()
            }
            return runChild {
                try writeJSON(DDC.readVolume(serial: arguments[1]))
            }
        case "--hardware-ddc-volume-set" where arguments.count == 3:
            guard validSerial(arguments[1]),
                  let value = Int(arguments[2]), (0...65535).contains(value) else {
                return childUsage()
            }
            return runChild {
                try writeJSON(DDC.setVolume(serial: arguments[1], value: UInt16(value)))
            }
        case "--hardware-ddc-power-get" where arguments.count == 2:
            guard validSerial(arguments[1]) else {
                return childUsage()
            }
            return runChild {
                try writeJSON(DDC.readPower(serial: arguments[1]))
            }
        case "--hardware-ddc-power-set" where arguments.count == 3:
            guard validSerial(arguments[1]),
                  let power = DisplayPowerTarget(rawValue: arguments[2]) else {
                return childUsage()
            }
            return runChild {
                try DDC.setPower(serial: arguments[1], power: power)
                print("verified")
            }
        case "--hardware-hidpp-set" where arguments.count == 3:
            guard validDeviceID(arguments[1]),
                  let channel = Int(arguments[2]), (1...255).contains(channel) else {
                return childUsage()
            }
            return runChild {
                let outcome = try MouseHandoff.switchChannel(
                    deviceID: arguments[1], channelOneBased: channel)
                print(outcome.rawValue)
            }
        default:
            return nil
        }
    }

    /// Whether the helper may skip the capabilities read for `identity`: the
    /// cached entry exists, its serial is unique in the fresh inventory, and
    /// the EDID identity matches the panel it was parsed from. Matching on
    /// EDID fields (not the per-connection registry `fallback`) keeps the
    /// cache warm across a switch away and back.
    static func canReuseCachedInputs(
        identity: DisplayIdentity,
        in freshIdentities: [DisplayIdentity],
        cached: [String: CachedDisplayInputs]
    ) -> Bool {
        guard let serial = identity.serial, !serial.isEmpty,
              freshIdentities.filter({ $0.serial == serial }).count == 1,
              let entry = cached[serial] else {
            return false
        }
        return entry.identity.matchesEDIDIdentity(identity)
    }

    /// Probes every display the helper just found. A cached entry skips the
    /// capabilities read only per `canReuseCachedInputs`; anything else falls
    /// back to a fresh read. Current input is read (and reported) the same
    /// way on both paths.

    static func displayControlProbes(
        cached: [String: CachedDisplayInputs]
    ) throws -> [DisplayControlProbe] {
        let identities = try DDC.displayIdentities()
        return identities.map { identity in
            guard let serial = identity.serial, !serial.isEmpty else {
                return DisplayControlProbe(
                    identity: identity, capabilities: nil, current: nil, error: nil)
            }
            var capabilities: String?
            var current: UInt16?
            var errors: [String] = []
            let reusable = canReuseCachedInputs(
                identity: identity, in: identities, cached: cached)
            if !reusable {
                do {
                    capabilities = try DDC.capabilities(serial: serial, expected: identity)
                } catch {
                    errors.append("capabilities: \(AppText.describe(error))")
                }
            }
            do {
                current = try DDC.readInput(serial: serial)
            } catch {
                errors.append("current input: \(AppText.describe(error))")
            }
            return DisplayControlProbe(
                identity: identity,
                capabilities: capabilities,
                current: current,
                error: errors.isEmpty ? nil : errors.joined(separator: "; "),
                usedCachedInputs: reusable)
        }
    }

    private static func runChild(_ body: () throws -> Void) -> Int32 {
        do {
            try body()
            return 0
        } catch {
            writeChildError(AppText.describe(error))
            if let error = error as? DDCServiceError, case .unverified = error { return 3 }
            if let error = error as? DDCError, case .verificationFailed = error { return 3 }
            if let error = error as? DDCError, case .powerOffUnverified = error { return 4 }
            return 1
        }
    }

    private static func writeJSON<T: Encodable>(_ value: T) throws {
        let data = try JSONEncoder().encode(value)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func childUsage() -> Int32 {
        writeChildError("Invalid hardware helper arguments")
        return 2
    }

    private static func writeChildError(_ message: String) {
        FileHandle.standardError.write(Data("Hardware error: \(message)\n".utf8))
    }

    private static func validSerial(_ serial: String) -> Bool {
        !serial.isEmpty
            && serial == serial.trimmingCharacters(in: .whitespacesAndNewlines)
            && !serial.utf8.contains(0)
    }

    static func validDeviceID(_ id: String) -> Bool {
        !id.isEmpty
            && id == id.trimmingCharacters(in: .whitespacesAndNewlines)
            && id.utf8.count <= 256
            && !id.utf8.contains(0)
            && !id.contains(where: { $0.isWhitespace || $0.isNewline })
            && id.unicodeScalars.allSatisfy {
                !CharacterSet.controlCharacters.contains($0)
            }
    }

    // MARK: - Pure classification

    static func isKeyboardHID(_ hid: HIDRecord) -> Bool {
        hid.usagePage == 0x01 && hid.usage == 0x06
    }

    static func isPointerHID(_ hid: HIDRecord) -> Bool {
        hid.usagePage == 0x01 && hid.usage == 0x02
    }

    static func isUSBTransport(_ transport: String?) -> Bool {
        guard let transport else { return false }
        return transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "usb"
    }

    static func usbMatches(hid: HIDRecord, usb: USBRecord) -> Bool {
        guard isUSBTransport(hid.transport) else { return false }
        if let hidLocation = hid.locationID, hidLocation != 0,
           let usbLocation = usb.locationID, usbLocation != 0,
           hidLocation == usbLocation {
            return true
        }
        if let hidSerial = DeviceIdentifier.identityToken(hid.serial),
           let usbSerial = DeviceIdentifier.identityToken(usb.serial),
           hidSerial == usbSerial {
            return true
        }
        return false
    }

    static func audioMatches(_ audio: AudioRecord, usb: USBRecord, allUSB: [USBRecord]) -> Bool {
        guard audio.transport?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "usb" else {
            return false
        }
        let uid = audio.uid.lowercased()
        let components = Set(uid.split(separator: ":").map {
            String($0).trimmingCharacters(in: .whitespaces)
        })
        if let serial = DeviceIdentifier.identityToken(usb.serial), serial.count >= 4,
           components.contains(serial) {
            let sameSerial = allUSB.filter {
                DeviceIdentifier.identityToken($0.serial) == serial
            }.count
            return sameSerial == 1
        }
        guard let product = usb.product, usb.interfaceClasses.contains(audioInterfaceClass) else {
            return false
        }
        let token = productToken(product)
        guard token.count >= 4 else { return false }
        let normalizedUID = uid.filter { $0.isLetter || $0.isNumber }
        guard normalizedUID.contains(token) else { return false }
        return allUSB.filter { productToken($0.product ?? "") == token }.count == 1
    }

    static func productToken(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Display audio is a child of a display row; virtual and Continuity
    /// endpoints are not desk peripherals.
    static func isNoiseAudio(_ audio: AudioRecord) -> Bool {
        let transport = audio.transport?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return transport == "displayport" || transport == "hdmi"
            || transport == "virtual" || transport == "continuity"
    }

    static func isHub(_ usb: USBRecord) -> Bool {
        usb.deviceClass == hubClass || usb.interfaceClasses.contains(hubClass)
    }

    /// A USB HID interface with no keyboard/pointer protocol and a generic
    /// product name is a placeholder, not a peripheral.
    static func isGenericHID(_ usb: USBRecord) -> Bool {
        guard usb.interfaceClasses == Set([hidInterfaceClass]),
              usb.interfaceProtocols.isEmpty else { return false }
        switch productToken(usb.product ?? "") {
        case "", "hiddevice", "usbdevice": return true
        default: return false
        }
    }

    static func isHIDAliasClass(_ record: BluetoothRecord) -> Bool {
        if record.majorClass == Int(kBluetoothDeviceClassMajorPhone)
            || record.majorClass == Int(kBluetoothDeviceClassMajorWearable) {
            return true
        }
        // Continuity companions and BLE HID pointers/keyboards report
        // unclassified BLE class 0/0; HID owns those pointers' canonical IDs.
        if isUnclassifiedBluetoothClass(record)
            && (isContinuityCompanionName(record.name) || isKnownBLEHIDAliasName(record.name)) {
            return true
        }
        guard record.majorClass == Int(kBluetoothDeviceClassMajorPeripheral),
              let minor = record.minorClass else { return false }
        // Peripheral1 pointing/combo bits occupy bits 5..4 of the 6-bit minor class.
        let subtype = minor & 0x30
        return subtype == Int(kBluetoothDeviceClassMinorPeripheral1Pointing)
            || subtype == Int(kBluetoothDeviceClassMinorPeripheral1Combo)
    }

    private static func isUnclassifiedBluetoothClass(_ record: BluetoothRecord) -> Bool {
        guard let major = record.majorClass else { return true }
        return major == Int(kBluetoothDeviceClassMajorMiscellaneous)
            || major == Int(kBluetoothDeviceClassMajorUnclassified)
    }

    private static func isContinuityCompanionName(_ name: String?) -> Bool {
        guard let name else { return false }
        let words = name.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        if words.contains("iphone") { return true }
        return zip(words, words.dropFirst()).contains { $0 == "apple" && $1 == "watch" }
    }

    private static func isKnownBLEHIDAliasName(_ name: String?) -> Bool {
        guard let name else { return false }
        let token = productToken(name)
        let prefixes = [
            "mxmaster", "mxanywhere", "mxvertical", "mxergo", "mxkeys",
            "magicmouse", "magictrackpad", "magickeyboard",
        ]
        return prefixes.contains { token.hasPrefix($0) }
    }

    /// Best effort: a CoreAudio UID for a Bluetooth device usually contains the
    /// device address, with separators. Filtering to hex digits matches either
    /// spelling; a mismatch only risks a duplicate inventory row.
    static func audioMentions(address: String, audio: [AudioRecord]) -> Bool {
        audio.contains { record in
            record.uid.lowercased().filter { $0.isHexDigit }.contains(address)
        }
    }

    static func mergeCategory(_ left: DeviceCategory, _ right: DeviceCategory) -> DeviceCategory {
        categoryRank(left) <= categoryRank(right) ? left : right
    }

    /// Lower rank wins when one physical device also exposes another category.
    static func categoryRank(_ category: DeviceCategory) -> Int {
        switch category {
        case .keyboard: return 0
        case .pointer: return 1
        case .webcam: return 2
        case .audioOutput: return 3
        case .audioInput: return 4
        case .display: return 5
        case .usb: return 6
        case .bluetooth: return 7
        }
    }

    static func displayName(_ name: String?) -> String {
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return "Display"
        }
        return name
    }

    static func isTransientDisplayPlaceholder(_ identity: DisplayIdentity) -> Bool {
        if identity.builtin { return false }
        if identity.fallback.hasPrefix("cg-") { return true }
        let trimmed = identity.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("display") == .orderedSame {
            return true
        }
        if trimmed.lowercased().hasPrefix("display ") {
            let suffix = trimmed.dropFirst("display ".count)
            let parts = suffix.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 && parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) {
                return true
            }
        }
        return false
    }

    private static let videoInterfaceClass = 0x0E
    private static let audioInterfaceClass = 0x01
    private static let hidInterfaceClass = 0x03
    private static let hubClass = 0x09

    // MARK: - Live registry

    static func liveRegistry() throws -> RegistrySnapshot {
        RegistrySnapshot(
            usb: try liveUSBRecords(),
            hid: try liveHIDRecords(),
            audio: liveAudioRecords(),
            bluetooth: liveBluetoothRecords())
    }

    /// Connected, paired Bluetooth devices. IOBluetooth is best-effort: a
    /// denied or unavailable query yields no rows and never fails inventory.
    /// These rows are inventory-only; nothing is ever written to them.
    static func liveBluetoothRecords() -> [BluetoothRecord] {
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            return []
        }
        var seen = Set<String>()
        var records: [BluetoothRecord] = []
        for device in paired where device.isConnected() {
            guard let raw = device.addressString,
                  let address = DeviceIdentifier.bluetoothAddress(raw),
                  seen.insert(address).inserted else { continue }
            records.append(BluetoothRecord(
                address: address,
                name: device.nameOrAddress,
                majorClass: Int(device.deviceClassMajor),
                minorClass: Int(device.deviceClassMinor)))
        }
        return records
    }

    static func liveUSBRecords() throws -> [USBRecord] {
        var classesByLocation: [Int: Set<Int>] = [:]
        var protocolsByLocation: [Int: Set<Int>] = [:]
        for interface in try Peripherals.entries(matching: "IOUSBHostInterface") {
            defer { IOObjectRelease(interface) }
            guard let interfaceClass = Peripherals.intProperty(interface, "bInterfaceClass") else {
                continue
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(interface, kIOServicePlane, &parent) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(parent) }
            guard let locationID = Peripherals.intProperty(parent, "locationID") else { continue }
            classesByLocation[locationID, default: []].insert(interfaceClass)
            if interfaceClass == hidInterfaceClass,
               let protocolNumber = Peripherals.intProperty(interface, "bInterfaceProtocol"),
               protocolNumber != 0 {
                protocolsByLocation[locationID, default: []].insert(protocolNumber)
            }
        }

        var records: [USBRecord] = []
        for device in try Peripherals.entries(matching: "IOUSBHostDevice") {
            defer { IOObjectRelease(device) }
            guard let vendorID = Peripherals.intProperty(device, "idVendor"),
                  let productID = Peripherals.intProperty(device, "idProduct") else {
                continue
            }
            let locationID = Peripherals.intProperty(device, "locationID")
            records.append(USBRecord(
                vendorID: vendorID,
                productID: productID,
                product: Peripherals.stringProperty(device, "USB Product Name"),
                serial: Peripherals.stringProperty(device, "USB Serial Number"),
                locationID: locationID,
                deviceClass: Peripherals.intProperty(device, "bDeviceClass"),
                interfaceClasses: locationID.flatMap { classesByLocation[$0] } ?? [],
                interfaceProtocols: locationID.flatMap { protocolsByLocation[$0] } ?? []))
        }
        return records
    }

    static func liveHIDRecords() throws -> [HIDRecord] {
        var records: [HIDRecord] = []
        for device in try Peripherals.entries(matching: "IOHIDDevice") {
            defer { IOObjectRelease(device) }
            guard let vendorID = Peripherals.intProperty(device, "VendorID"),
                  let productID = Peripherals.intProperty(device, "ProductID") else {
                continue
            }
            records.append(HIDRecord(
                vendorID: vendorID,
                productID: productID,
                product: Peripherals.stringProperty(device, "Product"),
                transport: Peripherals.stringProperty(device, "Transport"),
                usagePage: Peripherals.intProperty(device, "PrimaryUsagePage"),
                usage: Peripherals.intProperty(device, "PrimaryUsage"),
                serial: Peripherals.stringProperty(device, "SerialNumber"),
                deviceAddress: Peripherals.stringProperty(device, "DeviceAddress"),
                locationID: Peripherals.intProperty(device, "LocationID")))
        }
        return records
    }

    static func liveAudioRecords() -> [AudioRecord] {
        var address = audioAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            guard let uid = audioString(id, selector: kAudioDevicePropertyDeviceUID) else {
                return nil
            }
            return AudioRecord(
                uid: uid,
                name: audioString(id, selector: kAudioObjectPropertyName),
                transport: audioTransport(id),
                inputChannels: audioChannels(id, scope: kAudioObjectPropertyScopeInput),
                outputChannels: audioChannels(id, scope: kAudioObjectPropertyScopeOutput))
        }
    }

    /// CoreGraphics identities. Used for the built-in display and as a
    /// read-only fallback when the DDC display scan fails. The identity token
    /// is vendor/model/unit, never an array index, and is inventory-only.
    static func liveCGDisplays() -> [DisplayIdentity] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else {
            return []
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else {
            return []
        }
        return ids.prefix(Int(count)).compactMap { id in
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let unit = CGDisplayUnitNumber(id)
            let builtin = CGDisplayIsBuiltin(id) != 0
            return DisplayIdentity(
                serial: nil,
                name: builtin ? "Built-in Display" : "Display \(vendor)-\(model)",
                fallback: "cg-\(String(vendor, radix: 16))-\(String(model, radix: 16))-\(unit)",
                builtin: builtin,
                vendorID: Int(vendor),
                productID: Int(model),
                serialNumber: Int(CGDisplaySerialNumber(id)))
        }
    }

    static func audioAddress(
        _ selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
    ) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: element)
    }

    static func audioString(
        _ id: AudioObjectID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = audioAddress(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    private static func audioTransport(_ id: AudioObjectID) -> String? {
        var address = audioAddress(kAudioDevicePropertyTransportType)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        switch value {
        case kAudioDeviceTransportTypeUSB:
            return "USB"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "Bluetooth"
        case kAudioDeviceTransportTypeBuiltIn:
            return "Built-in"
        case kAudioDeviceTransportTypeDisplayPort:
            return "DisplayPort"
        case kAudioDeviceTransportTypeHDMI:
            return "HDMI"
        case kAudioDeviceTransportTypeVirtual:
            return "Virtual"
        case kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless,
             0x6363_6170: // legacy 'ccap' Continuity Capture transport
            return "Continuity"
        default:
            return nil
        }
    }

    static func audioChannels(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var address = audioAddress(kAudioDevicePropertyStreamConfiguration, scope: scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioBufferList>.size) else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let list = UnsafeMutableAudioBufferListPointer(
            raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}
