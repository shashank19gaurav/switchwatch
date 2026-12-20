// SwitchWatch DDC/CI transport for external displays on Apple Silicon.
//
// IOAVService is private IOKit API. The symbols are resolved at runtime and
// checked, so a missing entry point surfaces as a diagnostic instead of a
// launch failure.
//
// DDC/CI framing, IOAVService access, and EDID identity parsing are adapted
// from m1ddc (https://github.com/waydabber/m1ddc), Copyright (c) 2021
// waydabber, MIT License. See Licenses/m1ddc.txt.

import Foundation
import IOKit

public struct DisplayIdentity: Codable, Equatable {
    public let serial: String?
    public let name: String?
    public let fallback: String
    public let builtin: Bool
    /// EDID numeric identity, used only to pair a DDC display with its
    /// CoreGraphics row. Not a write target.
    public let vendorID: Int?
    public let productID: Int?
    public let serialNumber: Int?
    /// CoreAudio UID of this display's HDMI/DisplayPort audio endpoint.
    public let audioUID: String?

    public init(
        serial: String?,
        name: String?,
        fallback: String,
        builtin: Bool = false,
        vendorID: Int? = nil,
        productID: Int? = nil,
        serialNumber: Int? = nil,
        audioUID: String? = nil
    ) {
        self.serial = serial
        self.name = name
        self.fallback = fallback
        self.builtin = builtin
        self.vendorID = vendorID
        self.productID = productID
        self.serialNumber = serialNumber
        self.audioUID = audioUID
    }
}

public struct DisplayVolume: Codable, Equatable {
    public let current: UInt16
    public let max: UInt16

    public init(current: UInt16, max: UInt16) {
        self.current = current
        self.max = max
    }
}

/// VCP 0xD6 power mode. MCCS 0x02 standby and 0x03 suspend are both
/// `.standby`; 0x04 DPM off and 0x05 power-button off are both `.off`.
public enum DisplayPowerState: String, Codable, Equatable {
    case on, standby, off, unknown

    init(vcp raw: UInt16) {
        switch raw & 0xFF {
        case 0x01: self = .on
        case 0x02, 0x03: self = .standby
        case 0x04, 0x05: self = .off
        default: self = .unknown
        }
    }
}

/// The only power states SwitchWatch writes.
public enum DisplayPowerTarget: String, Codable, Equatable {
    case on, off

    var state: DisplayPowerState { self == .on ? .on : .off }
    var vcpValue: UInt16 { self == .on ? 0x01 : 0x04 }
}

public enum DDCError: LocalizedError {
    case privateAPIMissing(String)
    case invalidSerial
    case displayNotFound(String)
    case displayAmbiguous(String, Int)
    /// The sink selected by serial is not the panel the caller enumerated;
    /// its capabilities must not be attributed to (or cached under) that panel.
    case identityMismatch(String)
    case communication(IOReturn, String)
    case invalidReply(String)
    case unsupportedVCP(UInt8)
    case verificationFailed(serial: String, expected: UInt16, last: UInt16?)
    /// Power-off was written but the display gave no valid readback afterwards,
    /// which is normal for a panel that drops off DDC when it powers down.
    case powerOffUnverified(serial: String)
    case lockFailed(String)

    public var errorDescription: String? {
        switch self {
        case .privateAPIMissing(let symbol):
            return "IOAVService private API unavailable: \(symbol)"
        case .invalidSerial:
            return "A non-empty display serial is required"
        case .displayNotFound(let serial):
            return "No display reports serial \(serial)"
        case .displayAmbiguous(let serial, let count):
            return "\(count) displays report serial \(serial); refusing to guess"
        case .identityMismatch(let serial):
            return "Display \(serial) changed between enumeration and capabilities read; refusing to attribute its inputs"
        case .communication(let code, let context):
            return "DDC \(context) failed (IOReturn 0x\(String(format: "%08X", code)))"
        case .invalidReply(let context):
            return "No valid DDC reply during \(context)"
        case .unsupportedVCP(let code):
            return "Display does not support VCP 0x\(String(format: "%02X", code))"
        case .verificationFailed(let serial, let expected, let last):
            let observed = last.map { " (last readback 0x\(String(format: "%04X", $0)))" } ?? " (no readback)"
            return "Display \(serial) did not confirm the requested value \(expected)\(observed)"
        case .powerOffUnverified(let serial):
            return "Power-off sent to display \(serial); it stopped answering, so the result is unverified"
        case .lockFailed(let reason):
            return "DDC exchange lock failed: \(reason)"
        }
    }
}

// A connection to one display. Tests substitute a fake connection to exercise
// the set sequence without hardware.
struct DDCExchange {
    let readInput: () throws -> UInt16
    let writeInput: (UInt8) throws -> Void
}

struct DDCVolumeExchange {
    let readVolume: () throws -> DisplayVolume
    let writeVolume: (UInt16) throws -> Void
}

struct DDCPowerExchange {
    let readPower: () throws -> UInt16
    let writePower: (UInt16) throws -> Void
}

public enum DDC {
    // IOAVService takes the I2C chip address, then the sub-address: DDC/CI
    // traffic goes to chip 0x37 at 0x51, EDID comes from chip 0x50 at 0x00.
    static let chipAddress: UInt32 = 0x37
    static let vcpAddress: UInt32 = 0x51
    static let edidChipAddress: UInt32 = 0x50
    static let edidLength = 128
    static let inputVCP: UInt8 = 0x60
    static let volumeVCP: UInt8 = 0x62
    static let powerVCP: UInt8 = 0xD6
    static let readAttempts = 4
    static let readWait: TimeInterval = 0.05
    static let retryWait: TimeInterval = 0.05
    static let readbackAttempts = 6
    static let readbackInterval: TimeInterval = 0.2
    static let capabilitiesOpcode: UInt8 = 0x83
    static let capabilitiesCommand: UInt8 = 0xF3
    static let capabilitiesReply: UInt8 = 0xE3
    static let capabilitiesReadLength = 64
    static let capabilitiesMaxBytes = 4096
    static let capabilitiesMaxPackets = 64

    enum Reply: Equatable {
        case value(UInt16)
        case unsupported
        case invalid
    }

    enum FeatureReply: Equatable {
        case value(current: UInt16, max: UInt16)
        case unsupported
        case invalid
    }

    enum CapabilitiesReply: Equatable {
        case fragment(String)
        case invalid
    }

    // MARK: - Public API

    public static func currentInput(_ raw: UInt16) -> UInt8 {
        UInt8(raw & 0xFF)
    }

    /// Every external display proxy, including one whose EDID cannot be read.
    /// A display without an EDID serial only gets an inventory identity.
    public static func displayIdentities() throws -> [DisplayIdentity] {
        try ExchangeLock.withLock {
            let sinks = try identifiedSinks()
            defer { sinks.forEach { IOObjectRelease($0.proxy) } }
            return sinks.map {
                DisplayIdentity(
                    serial: $0.serial,
                    name: $0.name,
                    fallback: $0.fallback,
                    vendorID: $0.vendorID,
                    productID: $0.productID,
                    serialNumber: $0.serialNumber,
                    audioUID: $0.audioUID)
            }
        }
    }

    /// Reads VCP 0x60 as the full 16-bit word.
    public static func readInput(serial: String) throws -> UInt16 {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        return try ExchangeLock.withLock {
            try withAVService(for: target) { api, av in
                try readVCP(api, av, code: inputVCP)
            }
        }
    }

    /// Reads the monitor's MCCS capabilities string in offset-addressed
    /// fragments. A display that cannot answer makes this throw; callers fall
    /// back to the standard input list. When `expected` is given, the sink
    /// selected by serial must match its EDID identity, so a same-serial
    /// replacement cannot attribute its inputs to the enumerated panel.
    public static func capabilities(
        serial: String,
        expected: DisplayIdentity? = nil
    ) throws -> String {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        return try ExchangeLock.withLock {
            try withAVService(for: target, expected: expected) { api, av in
                try assembleCapabilities { offset in
                    try readCapabilityFragment(api, av, offset: offset)
                }
            }
        }
    }

    /// Skips the write when the low byte already matches, otherwise sends at
    /// most one Set VCP and polls bounded readback until the low byte confirms.
    public static func setInput(serial: String, input: UInt8) throws {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        try ExchangeLock.withLock {
            try runSetSequence(serial: target, input: input, exchange: makeExchange(for: target))
        }
    }

    /// Reads VCP 0x62 (speaker volume) with its maximum.
    public static func readVolume(serial: String) throws -> DisplayVolume {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        return try ExchangeLock.withLock {
            let volume = try makeVolumeExchange(for: target).readVolume()
            guard volume.max > 0 else {
                throw DDCError.invalidReply("read volume (zero max)")
            }
            return volume
        }
    }

    /// Sets VCP 0x62 after validation, then confirms by readback.
    public static func setVolume(serial: String, value: UInt16) throws -> DisplayVolume {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        return try ExchangeLock.withLock {
            try runSetVolumeSequence(
                serial: target, value: value, exchange: makeVolumeExchange(for: target))
        }
    }

    /// Reads VCP 0xD6 power mode.
    public static func readPower(serial: String) throws -> DisplayPowerState {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        return try ExchangeLock.withLock {
            DisplayPowerState(vcp: try makePowerExchange(for: target).readPower())
        }
    }

    /// Reads first and skips the write when already at `power`, otherwise
    /// sends one Set VCP 0xD6 and polls bounded readback.
    public static func setPower(serial: String, power: DisplayPowerTarget) throws {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        try ExchangeLock.withLock {
            try runSetPowerSequence(serial: target, power: power, exchange: makePowerExchange(for: target),
                                    attempts: power == .on ? 12 : readbackAttempts)
        }
    }

    // MARK: - Set sequence

    private static func makeExchange(for serial: String) -> DDCExchange {
        DDCExchange(
            readInput: {
                try withAVService(for: serial) { api, av in
                    try readVCP(api, av, code: inputVCP)
                }
            },
            writeInput: { input in
                try withAVService(for: serial) { api, av in
                    try writeVCP(api, av, code: inputVCP, value: UInt16(input))
                }
            }
        )
    }

    static func runSetSequence(
        serial: String,
        input: UInt8,
        exchange: DDCExchange,
        attempts: Int = readbackAttempts,
        interval: TimeInterval = readbackInterval,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws {
        if currentInput(try exchange.readInput()) == input {
            return
        }
        try exchange.writeInput(input)
        var last: UInt16?
        for _ in 0..<attempts {
            // Every read resolves a fresh, unique service by serial, so polling
            // naturally reacquires after a switch replaces the service.
            sleep(interval)
            if let raw = try? exchange.readInput() {
                last = raw
                if currentInput(raw) == input {
                    return
                }
            }
        }
        throw DDCError.verificationFailed(serial: serial, expected: UInt16(input), last: last)
    }

    private static func makeVolumeExchange(for serial: String) -> DDCVolumeExchange {
        DDCVolumeExchange(
            readVolume: {
                try withAVService(for: serial) { api, av in
                    try readFeature(api, av, code: volumeVCP)
                }
            },
            writeVolume: { value in
                try withAVService(for: serial) { api, av in
                    try writeVCP(api, av, code: volumeVCP, value: value)
                }
            }
        )
    }

    static func runSetVolumeSequence(
        serial: String,
        value: UInt16,
        exchange: DDCVolumeExchange,
        attempts: Int = readbackAttempts,
        interval: TimeInterval = readbackInterval,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws -> DisplayVolume {
        let initial = try exchange.readVolume()
        guard initial.max > 0 else {
            throw DDCError.invalidReply("read volume (zero max)")
        }
        guard value <= initial.max else {
            throw DDCError.invalidReply("volume \(value) exceeds max \(initial.max)")
        }
        if initial.current == value {
            return initial
        }
        try exchange.writeVolume(value)
        var last: UInt16?
        for _ in 0..<attempts {
            sleep(interval)
            if let volume = try? exchange.readVolume() {
                last = volume.current
                if volume.current == value {
                    return volume
                }
            }
        }
        throw DDCError.verificationFailed(serial: serial, expected: value, last: last)
    }

    private static func makePowerExchange(for serial: String) -> DDCPowerExchange {
        DDCPowerExchange(
            readPower: {
                try withAVService(for: serial) { api, av in
                    try readVCP(api, av, code: powerVCP)
                }
            },
            writePower: { value in
                try withAVService(for: serial) { api, av in
                    try writeVCP(api, av, code: powerVCP, value: value)
                }
            }
        )
    }

    /// Power-on succeeds only on a valid `.on` readback. Power-off succeeds on
    /// a valid `.off` readback; if the display answers nothing after the write
    /// it throws `powerOffUnverified` instead of failing outright.
    static func runSetPowerSequence(
        serial: String,
        power: DisplayPowerTarget,
        exchange: DDCPowerExchange,
        attempts: Int = readbackAttempts,
        interval: TimeInterval = readbackInterval,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) throws {
        do {
            if DisplayPowerState(vcp: try exchange.readPower()) == power.state {
                return
            }
        } catch DDCError.invalidReply, DDCError.communication {
            // A powered-down panel may not answer reads; the write still decides.
        }
        try exchange.writePower(power.vcpValue)
        var last: UInt16?
        for _ in 0..<attempts {
            sleep(interval)
            if let raw = try? exchange.readPower() {
                last = raw
                if DisplayPowerState(vcp: raw) == power.state {
                    return
                }
            }
        }
        if power == .off, last == nil {
            throw DDCError.powerOffUnverified(serial: serial)
        }
        throw DDCError.verificationFailed(serial: serial, expected: power.vcpValue, last: last)
    }

    // MARK: - Display matching

    private struct IdentifiedSink {
        let proxy: io_service_t
        let serial: String?
        let name: String?
        let fallback: String
        let vendorID: Int?
        let productID: Int?
        let serialNumber: Int?
        let audioUID: String?
    }

    private static func identifiedSinks() throws -> [IdentifiedSink] {
        let api = try IOAVServiceAPI.functions()
        let proxies = try externalProxies()
        defer { proxies.forEach { IOObjectRelease($0) } }
        var sinks: [IdentifiedSink] = []
        for proxy in proxies {
            var registryID: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(proxy, &registryID)
            var serial: String?
            var name: String?
            var vendorID: Int?
            var productID: Int?
            var serialNumber: Int?
            var audioUID: String?
            if let av = api.create(nil, proxy) {
                defer { releaseIOAVService(av) }
                if let edid = readEDID(api, av) {
                    serial = edidDescriptor(edid, tag: 0xFF)
                    name = edidDescriptor(edid, tag: 0xFC)
                    vendorID = edidVendorID(edid)
                    productID = edidProductID(edid)
                    serialNumber = edidSerialNumber(edid)
                    audioUID = edidAudioUID(edid)
                }
            }
            IOObjectRetain(proxy)
            sinks.append(IdentifiedSink(
                proxy: proxy,
                serial: serial,
                name: name,
                fallback: "reg-\(String(registryID, radix: 16))",
                vendorID: vendorID,
                productID: productID,
                serialNumber: serialNumber,
                audioUID: audioUID
            ))
        }
        return sinks
    }

    private static func externalProxies() throws -> [io_service_t] {
        guard let matching = IOServiceMatching("DCPAVServiceProxy") else {
            throw DDCError.communication(kIOReturnError, "match DCPAVServiceProxy")
        }
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard status == KERN_SUCCESS else {
            throw DDCError.communication(status, "enumerate DCPAVServiceProxy")
        }
        defer { IOObjectRelease(iterator) }

        var proxies: [io_service_t] = []
        while true {
            let proxy = IOIteratorNext(iterator)
            if proxy == 0 { break }
            proxies.append(proxy)
        }
        guard IOIteratorIsValid(iterator) != 0 else {
            proxies.forEach { IOObjectRelease($0) }
            throw DDCError.communication(kIOReturnNotReady, "enumerate DCPAVServiceProxy (registry changed)")
        }
        return proxies.filter { proxy in
            if registryString(proxy, "Location") == "External" { return true }
            IOObjectRelease(proxy)
            return false
        }
    }

    static func uniqueIndex(for serial: String, in serials: [String]) throws -> Int {
        guard !serial.isEmpty else {
            throw DDCError.invalidSerial
        }
        let matches = serials.indices.filter { serials[$0] == serial }
        guard let first = matches.first else {
            throw DDCError.displayNotFound(serial)
        }
        guard matches.count == 1 else {
            throw DDCError.displayAmbiguous(serial, matches.count)
        }
        return first
    }

    private static func withAVService<T>(
        for serial: String,
        expected: DisplayIdentity? = nil,
        _ body: (IOAVFunctions, UnsafeMutableRawPointer) throws -> T
    ) throws -> T {
        guard !serial.isEmpty else {
            throw DDCError.invalidSerial
        }
        let api = try IOAVServiceAPI.functions()
        let sinks = try identifiedSinks()
        defer { sinks.forEach { IOObjectRelease($0.proxy) } }
        let identified = sinks.filter { $0.serial != nil }
        let index = try uniqueIndex(for: serial, in: identified.map { $0.serial! })
        // A same-serial panel swapped in between enumeration and this read
        // must not lend its capabilities to the enumerated panel's cache entry.
        if let expected {
            let selected = identified[index]
            guard selected.vendorID == expected.vendorID,
                  selected.productID == expected.productID,
                  selected.serialNumber == expected.serialNumber else {
                throw DDCError.identityMismatch(serial)
            }
        }
        guard let av = api.create(nil, identified[index].proxy) else {
            throw DDCError.communication(kIOReturnNoDevice, "IOAVServiceCreateWithService")
        }
        defer { releaseIOAVService(av) }
        return try body(api, av)
    }

    private static func registryString(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return value.takeRetainedValue() as? String
    }

    // MARK: - EDID

    static func isEDIDValid(_ edid: [UInt8]) -> Bool {
        guard edid.count >= edidLength else {
            return false
        }
        let header: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]
        guard Array(edid[0..<8]) == header else {
            return false
        }
        var sum: UInt8 = 0
        for index in 0..<edidLength {
            sum = sum &+ edid[index]
        }
        return sum == 0
    }

    // EDID header fields: manufacturer id at 8-9 (big-endian), product code
    // at 10-11 (little-endian), serial number at 12-15 (little-endian).
    static func edidVendorID(_ edid: [UInt8]) -> Int? {
        guard edid.count >= 16 else { return nil }
        return Int(edid[8]) << 8 | Int(edid[9])
    }

    static func edidProductID(_ edid: [UInt8]) -> Int? {
        guard edid.count >= 16 else { return nil }
        return Int(edid[10]) | Int(edid[11]) << 8
    }

    static func edidSerialNumber(_ edid: [UInt8]) -> Int? {
        guard edid.count >= 16 else { return nil }
        return Int(edid[12]) | Int(edid[13]) << 8 | Int(edid[14]) << 16 | Int(edid[15]) << 24
    }

    /// CoreAudio UID macOS builds for a display's HDMI/DP audio endpoint:
    /// EDID bytes 8..11, then 0000-0000, then bytes 16..23, in the UUID
    /// layout 8-4-4-4-12.
    static func edidAudioUID(_ edid: [UInt8]) -> String? {
        guard edid.count >= 24 else { return nil }
        let hex = { (range: Range<Int>) in
            range.map { String(format: "%02X", edid[$0]) }.joined()
        }
        return "\(hex(8..<12))-0000-0000-\(hex(16..<18))-\(hex(18..<24))"
    }

    // 18-byte display descriptors at 54, 72, 90, 108; tag 0xFC is the product
    // name, 0xFF the alphanumeric serial. Text is LF-terminated and space-padded.
    static func edidDescriptor(_ edid: [UInt8], tag: UInt8) -> String? {
        guard edid.count >= edidLength else {
            return nil
        }
        for start in stride(from: 54, through: 108, by: 18) {
            guard edid[start] == 0, edid[start + 1] == 0, edid[start + 2] == 0, edid[start + 3] == tag else {
                continue
            }
            var text: [UInt8] = []
            for index in (start + 5)..<(start + 18) {
                let byte = edid[index]
                if byte == 0x00 || byte == 0x0A {
                    break
                }
                text.append(byte)
            }
            while text.last == 0x20 {
                text.removeLast()
            }
            return text.isEmpty ? nil : String(decoding: text, as: UTF8.self)
        }
        return nil
    }

    private static func readEDID(_ api: IOAVFunctions, _ av: UnsafeMutableRawPointer) -> [UInt8]? {
        // Standard DDC2B EDID read: 128 bytes from chip 0x50 at offset 0.
        var edid = [UInt8](repeating: 0, count: edidLength)
        let result = edid.withUnsafeMutableBytes { buffer in
            api.read(av, edidChipAddress, 0, buffer.baseAddress!, UInt32(edidLength))
        }
        guard result == kIOReturnSuccess, isEDIDValid(edid) else {
            return nil
        }
        return edid
    }

    // MARK: - Frames

    static func getVCPRequest(code: UInt8) -> [UInt8] {
        let address = UInt8(vcpAddress)
        return [0x82, 0x01, code, 0x6E ^ address ^ 0x82 ^ 0x01 ^ code]
    }

    static func setVCPRequest(code: UInt8, value: UInt16) -> [UInt8] {
        let address = UInt8(vcpAddress)
        let high = UInt8(value >> 8)
        let low = UInt8(truncatingIfNeeded: value)
        return [0x84, 0x03, code, high, low, 0x6E ^ address ^ 0x84 ^ 0x03 ^ code ^ high ^ low]
    }

    static func parseVCPReply(_ reply: [UInt8], code: UInt8) -> Reply {
        switch parseVCPFeatureReply(reply, code: code) {
        case .value(let current, _):
            return .value(current)
        case .unsupported:
            return .unsupported
        case .invalid:
            return .invalid
        }
    }

    static func parseVCPFeatureReply(_ reply: [UInt8], code: UInt8) -> FeatureReply {
        let address = UInt8(vcpAddress)
        guard reply.count >= 11,
              reply[0] == 0x6E,
              reply[1] == 0x88 || reply[1] == address,
              reply[2] == 0x02,
              reply[4] == code else {
            return .invalid
        }
        // Some displays return the sub-address instead of the length byte while
        // still checksumming over 0x88.
        var checksum: UInt8 = 0x50 ^ 0x6E ^ 0x88
        for index in 2...9 {
            checksum ^= reply[index]
        }
        guard checksum == reply[10] else {
            return .invalid
        }
        switch reply[3] {
        case 0x00:
            return .value(
                current: UInt16(reply[8]) << 8 | UInt16(reply[9]),
                max: UInt16(reply[6]) << 8 | UInt16(reply[7]))
        case 0x01:
            return .unsupported
        default:
            return .invalid
        }
    }

    // MARK: - Capabilities

    static func capabilitiesRequest(offset: Int) -> [UInt8] {
        let high = UInt8((offset >> 8) & 0xFF)
        let low = UInt8(offset & 0xFF)
        let address = UInt8(vcpAddress)
        return [
            capabilitiesOpcode, capabilitiesCommand, high, low,
            0x6E ^ address ^ capabilitiesOpcode ^ capabilitiesCommand ^ high ^ low,
        ]
    }

    // MCCS capabilities reply payload: 0xE3, echoed 16-bit offset, then the
    // text fragment. The length byte carries 0x80 | payload length.
    static func parseCapabilitiesReply(_ reply: [UInt8], offset: Int) -> CapabilitiesReply {
        guard reply.count >= 6, reply[0] == 0x6E, reply[1] & 0x80 != 0 else {
            return .invalid
        }
        let length = Int(reply[1] & 0x7F)
        guard length >= 3, reply.count >= length + 3 else {
            return .invalid
        }
        var checksum: UInt8 = 0x50 ^ reply[0] ^ reply[1]
        for index in 2..<(2 + length) {
            checksum ^= reply[index]
        }
        guard checksum == reply[length + 2] else {
            return .invalid
        }
        let payload = Array(reply[2..<(2 + length)])
        guard payload[0] == capabilitiesReply else {
            return .invalid
        }
        let echoed = Int(payload[1]) << 8 | Int(payload[2])
        guard echoed == offset else {
            return .invalid
        }
        guard let text = String(bytes: payload[3...], encoding: .utf8) else {
            return .invalid
        }
        return .fragment(text)
    }

    /// Reassembles offset-addressed fragments. A zero-length fragment is the
    /// end marker. Bounds stop a monitor that never terminates.
    static func assembleCapabilities(
        maxBytes: Int = capabilitiesMaxBytes,
        maxPackets: Int = capabilitiesMaxPackets,
        request: (Int) throws -> String
    ) throws -> String {
        var offset = 0
        var text = ""
        var packets = 0
        while true {
            guard packets < maxPackets, offset <= maxBytes else {
                throw DDCError.invalidReply("read capabilities (bounds)")
            }
            let fragment = try request(offset)
            if fragment.isEmpty {
                return text
            }
            text += fragment
            offset += fragment.utf8.count
            packets += 1
            guard text.utf8.count <= maxBytes else {
                throw DDCError.invalidReply("read capabilities (length)")
            }
        }
    }

    /// Supported VCP 0x60 values from `vcp(60(...))` in the capabilities text.
    /// Hex byte values and inclusive `XX..YY` ranges are accepted. Nil means
    /// the capability is absent or has no usable value list; callers then use
    /// the standard fallback list.
    static func inputValues(fromCapabilities capabilities: String) -> [Int]? {
        // MCCS wraps the whole capabilities string in one pair of parentheses:
        // "(prot(monitor)type(lcd)vcp(...))". Unwrap it so vcp is a top-level
        // group; a nested "vcp" inside model(...) is then correctly ignored.
        let chars = unwrappedCapabilities(capabilities)
        guard let content = groupContent(named: "vcp", in: chars) else {
            return nil
        }
        var index = content.lowerBound
        while index < content.upperBound {
            skipCapabilitySeparators(chars, &index, until: content.upperBound)
            guard index < content.upperBound else { break }
            if chars[index] == "(" {
                index = skipCapabilityGroup(chars, from: index)
                continue
            }
            guard let token = readHexToken(chars, &index, until: content.upperBound) else {
                index += 1
                continue
            }
            skipCapabilityWhitespace(chars, &index, until: content.upperBound)
            if index < content.upperBound, chars[index] == "(" {
                let close = skipCapabilityGroup(chars, from: index)
                if token == Int(inputVCP) {
                    let end = min(close - 1, content.upperBound)
                    return parseCapabilityValues(chars, from: index + 1, until: end)
                }
                index = close
            }
        }
        return nil
    }

    private static func readCapabilityFragment(
        _ api: IOAVFunctions,
        _ av: UnsafeMutableRawPointer,
        offset: Int
    ) throws -> String {
        var lastError = DDCError.invalidReply("read capabilities")
        for attempt in 0..<readAttempts {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: retryWait)
            }
            let request = capabilitiesRequest(offset: offset)
            let writeResult = request.withUnsafeBytes { buffer in
                api.write(av, chipAddress, vcpAddress, UnsafeMutableRawPointer(mutating: buffer.baseAddress!), UInt32(buffer.count))
            }
            guard writeResult == kIOReturnSuccess else {
                lastError = .communication(writeResult, "capabilities request")
                continue
            }
            Thread.sleep(forTimeInterval: readWait)
            var reply = [UInt8](repeating: 0, count: capabilitiesReadLength)
            let readResult = reply.withUnsafeMutableBytes { buffer in
                api.read(av, chipAddress, vcpAddress, buffer.baseAddress!, UInt32(buffer.count))
            }
            guard readResult == kIOReturnSuccess else {
                lastError = .communication(readResult, "capabilities reply")
                continue
            }
            switch parseCapabilitiesReply(reply, offset: offset) {
            case .fragment(let text):
                return text
            case .invalid:
                lastError = .invalidReply("read capabilities at offset \(offset)")
            }
        }
        throw lastError
    }

    static func unwrappedCapabilities(_ capabilities: String) -> [Character] {
        let trimmed = Array(capabilities.lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines))
        guard trimmed.first == "(", let last = trimmed.last, last == ")" else {
            return trimmed
        }
        let close = skipCapabilityGroup(trimmed, from: 0)
        guard close == trimmed.count else { return trimmed }
        return Array(trimmed[1..<(trimmed.count - 1)])
    }

    // Finds a top-level `name(` group and returns the content between its
    // parentheses. Nested groups are skipped for the name search.
    static func groupContent(named name: String, in chars: [Character]) -> Range<Int>? {
        let target = Array(name)
        guard !target.isEmpty, chars.count >= target.count else { return nil }
        var depth = 0
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char == "(" {
                depth += 1
                index += 1
                continue
            }
            if char == ")" {
                depth = max(0, depth - 1)
                index += 1
                continue
            }
            if depth == 0, index + target.count <= chars.count,
               Array(chars[index..<(index + target.count)]) == target {
                var probe = index + target.count
                skipCapabilityWhitespace(chars, &probe, until: chars.count)
                if probe < chars.count, chars[probe] == "(" {
                    let close = skipCapabilityGroup(chars, from: probe)
                    let end = min(close - 1, chars.count)
                    guard end > probe + 1 else { return nil }
                    return (probe + 1)..<end
                }
            }
            index += 1
        }
        return nil
    }

    // Returns the index just past the matching ')' (or the end when unmatched).
    private static func skipCapabilityGroup(_ chars: [Character], from openIndex: Int) -> Int {
        guard openIndex < chars.count, chars[openIndex] == "(" else { return openIndex }
        var depth = 0
        var index = openIndex
        while index < chars.count {
            if chars[index] == "(" { depth += 1 }
            if chars[index] == ")" {
                depth -= 1
                if depth == 0 { return index + 1 }
            }
            index += 1
        }
        return chars.count
    }

    private static func parseCapabilityValues(
        _ chars: [Character],
        from start: Int,
        until end: Int
    ) -> [Int]? {
        var values: [Int] = []
        var index = start
        while index < end {
            skipCapabilitySeparators(chars, &index, until: end)
            guard index < end else { break }
            if chars[index] == "(" {
                index = skipCapabilityGroup(chars, from: index)
                continue
            }
            guard let first = readHexToken(chars, &index, until: end) else {
                index += 1
                continue
            }
            skipCapabilityWhitespace(chars, &index, until: end)
            var last = first
            if index + 1 < end, chars[index] == ".", chars[index + 1] == "." {
                index += 2
                skipCapabilityWhitespace(chars, &index, until: end)
                if let second = readHexToken(chars, &index, until: end) {
                    last = second
                }
            }
            if (0...255).contains(first), (0...255).contains(last), first <= last {
                for value in first...last where !values.contains(value) {
                    values.append(value)
                }
            }
        }
        return values.isEmpty ? nil : values
    }

    // Reads 1-4 hex digits; a longer run is not a capability token.
    private static func readHexToken(
        _ chars: [Character],
        _ index: inout Int,
        until end: Int
    ) -> Int? {
        var value = 0
        var digits = 0
        while index < end, chars[index].isHexDigit, digits < 4 {
            value = value << 4 | Int(chars[index].hexDigitValue ?? 0)
            digits += 1
            index += 1
        }
        return digits == 0 ? nil : value
    }

    private static func skipCapabilityWhitespace(
        _ chars: [Character],
        _ index: inout Int,
        until end: Int
    ) {
        while index < end, chars[index].isWhitespace {
            index += 1
        }
    }

    private static func skipCapabilitySeparators(
        _ chars: [Character],
        _ index: inout Int,
        until end: Int
    ) {
        while index < end, chars[index].isWhitespace || chars[index] == "," {
            index += 1
        }
    }

    // MARK: - Exchange

    private static func readVCP(_ api: IOAVFunctions, _ av: UnsafeMutableRawPointer, code: UInt8) throws -> UInt16 {
        try readFeatureValues(api, av, code: code).current
    }

    private static func readFeature(_ api: IOAVFunctions, _ av: UnsafeMutableRawPointer, code: UInt8) throws -> DisplayVolume {
        let values = try readFeatureValues(api, av, code: code)
        return DisplayVolume(current: values.current, max: values.max)
    }

    private static func readFeatureValues(
        _ api: IOAVFunctions,
        _ av: UnsafeMutableRawPointer,
        code: UInt8
    ) throws -> (current: UInt16, max: UInt16) {
        var lastError = DDCError.invalidReply("read VCP 0x\(String(format: "%02X", code))")
        for attempt in 0..<readAttempts {
            if attempt > 0 {
                Thread.sleep(forTimeInterval: retryWait)
            }
            let request = getVCPRequest(code: code)
            let writeResult = request.withUnsafeBytes { buffer in
                api.write(av, chipAddress, vcpAddress, UnsafeMutableRawPointer(mutating: buffer.baseAddress!), UInt32(buffer.count))
            }
            guard writeResult == kIOReturnSuccess else {
                lastError = .communication(writeResult, "read request")
                continue
            }
            Thread.sleep(forTimeInterval: readWait)
            var reply = [UInt8](repeating: 0, count: 12)
            let readResult = reply.withUnsafeMutableBytes { buffer in
                api.read(av, chipAddress, vcpAddress, buffer.baseAddress!, UInt32(buffer.count))
            }
            guard readResult == kIOReturnSuccess else {
                lastError = .communication(readResult, "read reply")
                continue
            }
            switch parseVCPFeatureReply(reply, code: code) {
            case .value(let current, let max):
                return (current, max)
            case .unsupported:
                throw DDCError.unsupportedVCP(code)
            case .invalid:
                lastError = .invalidReply("read VCP 0x\(String(format: "%02X", code))")
            }
        }
        throw lastError
    }

    private static func writeVCP(_ api: IOAVFunctions, _ av: UnsafeMutableRawPointer, code: UInt8, value: UInt16) throws {
        // Send the full frame length unconditionally. m1ddc trims to the last
        // non-zero byte, which drops a checksum byte that happens to be 0x00.
        var request = setVCPRequest(code: code, value: value)
        let result = request.withUnsafeMutableBytes { buffer in
            api.write(av, chipAddress, vcpAddress, buffer.baseAddress!, UInt32(buffer.count))
        }
        guard result == kIOReturnSuccess else {
            throw DDCError.communication(result, "set VCP 0x\(String(format: "%02X", code))")
        }
    }
}

// MARK: - Private IOAVService API

fileprivate typealias IOAVCreateFunction = @convention(c) (UnsafeRawPointer?, io_service_t) -> UnsafeMutableRawPointer?
fileprivate typealias IOAVReadFunction = @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn
fileprivate typealias IOAVWriteFunction = @convention(c) (UnsafeMutableRawPointer, UInt32, UInt32, UnsafeMutableRawPointer, UInt32) -> IOReturn

fileprivate struct IOAVFunctions {
    let create: IOAVCreateFunction
    let read: IOAVReadFunction
    let write: IOAVWriteFunction
}

private enum IOAVServiceAPI {
    static let loaded: Result<IOAVFunctions, DDCError> = {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            return .failure(.privateAPIMissing("IOKit.framework"))
        }
        func symbol<T>(_ name: String) -> T? {
            guard let pointer = dlsym(handle, name) else {
                return nil
            }
            return unsafeBitCast(pointer, to: T.self)
        }
        guard let create: IOAVCreateFunction = symbol("IOAVServiceCreateWithService") else {
            return .failure(.privateAPIMissing("IOAVServiceCreateWithService"))
        }
        guard let read: IOAVReadFunction = symbol("IOAVServiceReadI2C") else {
            return .failure(.privateAPIMissing("IOAVServiceReadI2C"))
        }
        guard let write: IOAVWriteFunction = symbol("IOAVServiceWriteI2C") else {
            return .failure(.privateAPIMissing("IOAVServiceWriteI2C"))
        }
        return .success(IOAVFunctions(create: create, read: read, write: write))
    }()

    static func functions() throws -> IOAVFunctions {
        try loaded.get()
    }
}

// IOAVServiceCreateWithService follows the CF Create rule: the caller releases.
private func releaseIOAVService(_ service: UnsafeMutableRawPointer) {
    Unmanaged<AnyObject>.fromOpaque(service).release()
}

// Serializes a whole DDC exchange in-process and across the app and diagnostic
// processes sharing the same user lock file.
private enum ExchangeLock {
    // Kept at the legacy path so SwitchWatch and any older Desk Handoff build
    // serialize DDC I2C exchanges on the same lock file.
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/Desk Handoff DDC.lock").path
    static let processLock = NSLock()

    static func withLock<T>(_ body: () throws -> T) throws -> T {
        processLock.lock()
        defer { processLock.unlock() }
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else {
            throw DDCError.lockFailed("open lock file, errno \(errno)")
        }
        defer { close(descriptor) }
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else {
                throw DDCError.lockFailed("flock, errno \(errno)")
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw DDCError.lockFailed("another DDC exchange is still running")
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}
