// Desk Handoff DDC/CI transport for external displays on Apple Silicon.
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

public struct Display: Codable, Equatable {
    public let serial: String
    public let name: String

    public init(serial: String, name: String) {
        self.serial = serial
        self.name = name
    }
}

public enum DDCError: LocalizedError {
    case privateAPIMissing(String)
    case invalidSerial
    case displayNotFound(String)
    case displayAmbiguous(String, Int)
    case communication(IOReturn, String)
    case invalidReply(String)
    case unsupportedVCP(UInt8)
    case verificationFailed(serial: String, expected: UInt8, last: UInt16?)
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
        case .communication(let code, let context):
            return "DDC \(context) failed (IOReturn 0x\(String(format: "%08X", code)))"
        case .invalidReply(let context):
            return "No valid DDC reply during \(context)"
        case .unsupportedVCP(let code):
            return "Display does not support VCP 0x\(String(format: "%02X", code))"
        case .verificationFailed(let serial, let expected, let last):
            let observed = last.map { " (last readback 0x\(String(format: "%04X", $0)))" } ?? " (no readback)"
            return "Display \(serial) did not confirm input \(expected)\(observed)"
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

public enum DDC {
    // IOAVService takes the I2C chip address, then the sub-address: DDC/CI
    // traffic goes to chip 0x37 at 0x51, EDID comes from chip 0x50 at 0x00.
    static let chipAddress: UInt32 = 0x37
    static let vcpAddress: UInt32 = 0x51
    static let edidChipAddress: UInt32 = 0x50
    static let edidLength = 128
    static let inputVCP: UInt8 = 0x60
    static let readAttempts = 4
    static let readWait: TimeInterval = 0.05
    static let retryWait: TimeInterval = 0.05
    static let readbackAttempts = 6
    static let readbackInterval: TimeInterval = 0.2

    enum Reply: Equatable {
        case value(UInt16)
        case unsupported
        case invalid
    }

    // MARK: - Public API

    public static func currentInput(_ raw: UInt16) -> UInt8 {
        UInt8(raw & 0xFF)
    }

    /// Lists every external DCPAVServiceProxy, including displays macOS is not
    /// driving, identified by the EDID alphanumeric serial.
    public static func displays() throws -> [Display] {
        try ExchangeLock.withLock {
            let sinks = try identifiedSinks()
            defer { sinks.forEach { IOObjectRelease($0.proxy) } }
            return sinks.map { Display(serial: $0.serial, name: $0.name) }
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

    /// Skips the write when the low byte already matches, otherwise sends at
    /// most one Set VCP and polls bounded readback until the low byte confirms.
    public static func setInput(serial: String, input: UInt8) throws {
        let target = serial.trimmingCharacters(in: .whitespacesAndNewlines)
        try ExchangeLock.withLock {
            try runSetSequence(serial: target, input: input, exchange: makeExchange(for: target))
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
        throw DDCError.verificationFailed(serial: serial, expected: input, last: last)
    }

    // MARK: - Display matching

    private struct IdentifiedSink {
        let proxy: io_service_t
        let serial: String
        let name: String
    }

    private static func identifiedSinks() throws -> [IdentifiedSink] {
        let api = try IOAVServiceAPI.functions()
        let proxies = try externalProxies()
        defer { proxies.forEach { IOObjectRelease($0) } }
        var sinks: [IdentifiedSink] = []
        for proxy in proxies {
            guard let av = api.create(nil, proxy) else { continue }
            defer { releaseIOAVService(av) }
            guard let edid = readEDID(api, av), let serial = edidDescriptor(edid, tag: 0xFF) else {
                continue
            }
            IOObjectRetain(proxy)
            sinks.append(IdentifiedSink(
                proxy: proxy,
                serial: serial,
                name: edidDescriptor(edid, tag: 0xFC) ?? "Unknown Display"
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
        _ body: (IOAVFunctions, UnsafeMutableRawPointer) throws -> T
    ) throws -> T {
        guard !serial.isEmpty else {
            throw DDCError.invalidSerial
        }
        let api = try IOAVServiceAPI.functions()
        let sinks = try identifiedSinks()
        defer { sinks.forEach { IOObjectRelease($0.proxy) } }
        let index = try uniqueIndex(for: serial, in: sinks.map(\.serial))
        guard let av = api.create(nil, sinks[index].proxy) else {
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
            return .value(UInt16(reply[8]) << 8 | UInt16(reply[9]))
        case 0x01:
            return .unsupported
        default:
            return .invalid
        }
    }

    // MARK: - Exchange

    private static func readVCP(_ api: IOAVFunctions, _ av: UnsafeMutableRawPointer, code: UInt8) throws -> UInt16 {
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
            switch parseVCPReply(reply, code: code) {
            case .value(let value):
                return value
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
