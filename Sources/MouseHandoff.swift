// MouseHandoff.swift
// HID++ ChangeHost transport for desk handoff.
//
// Ported from workstation-ops `mac/mx-master-handoff/MXMasterHandoff.swift` at
// commit 18ec4186be16acfb5e57fd4b54645549e96d55df, which was reviewed together
// with its synthetic suite. HID++ framing, reply matching, feature probing and
// the single-write bound are unchanged. Targets are matched by the exact
// stable device ID shared with the inventory, never by VID/PID or array index.
// A currently selected channel is a no-op; any other target gets one write.
//
// `info()` and `switchChannel()` block: IOHIDDeviceSetReport has no caller
// timeout. Run them from a bounded headless subprocess of the app binary and
// kill it after `MouseHandoff.maximumRuntimeSeconds`.

import Foundation
import IOKit.hid

let logitechVendorID = 0x046D
let changeHostFeatureID: UInt16 = 0x1814
let directDeviceIndex: UInt8 = 0xFF
let firstSoftwareID: UInt8 = 0x0A

// ---------------------------------------------------------------------------
// HID++ framing
// ---------------------------------------------------------------------------

enum HIDPPReport: UInt8 {
    case short = 0x10
    case long = 0x11

    var length: Int { self == .short ? 7 : 20 }
}

struct HostInfo: Equatable {
    let hosts: Int
    let currentZeroBased: Int
    var currentOneBased: Int { currentZeroBased + 1 }
}

enum HIDPP {
    // Frame layout: report id, device index, feature index,
    // (function << 4) | software id, parameters, zero padding.
    static func frame(reportID: UInt8, deviceIndex: UInt8, featureIndex: UInt8,
                      function: UInt8, softwareID: UInt8, params: [UInt8]) -> [UInt8]? {
        guard let report = HIDPPReport(rawValue: reportID),
              params.count <= report.length - 4 else { return nil }
        var out = [UInt8](repeating: 0, count: report.length)
        out[0] = reportID
        out[1] = deviceIndex
        out[2] = featureIndex
        out[3] = (function << 4) | (softwareID & 0x0F)
        for (i, byte) in params.enumerated() { out[4 + i] = byte }
        return out
    }

    enum Reply {
        case match([UInt8])
        case error(UInt8)
        case unrelated
        case short
    }

    // Match the full request header, including the echoed header in errors.
    // Direct Bluetooth devices sometimes echo device index 0 instead of 0xFF.
    static func classify(_ report: [UInt8], deviceIndex: UInt8, featureIndex: UInt8,
                         function: UInt8, softwareID: UInt8) -> Reply {
        guard report.count >= 5 else { return .short }
        guard let reportType = HIDPPReport(rawValue: report[0]) else { return .unrelated }
        guard report.count >= reportType.length else { return .short }
        let deviceMatches = report[1] == deviceIndex
            || (deviceIndex == directDeviceIndex && report[1] == 0x00)
        guard deviceMatches else { return .unrelated }
        let header = (function << 4) | (softwareID & 0x0F)
        if report[2] == 0xFF {
            guard report.count >= 6 else { return .short }
            return (report[3] == featureIndex && report[4] == header)
                ? .error(report[5]) : .unrelated
        }
        guard report[2] == featureIndex, report[3] == header else { return .unrelated }
        return .match(Array(report[4...]))
    }

    // IRoot getFeature reply: [feature index, feature type, feature version].
    static func featureIndex(from params: [UInt8]) -> UInt8? {
        guard let index = params.first, index != 0 else { return nil }
        return index
    }

    // ChangeHost getHostInfo reply: [host count, current host, zero-based].
    static func hostInfo(from params: [UInt8]) -> HostInfo? {
        guard params.count >= 2 else { return nil }
        let hosts = Int(params[0])
        let current = Int(params[1])
        // Host count and current channel are single bytes. Any positive count
        // is valid; a fresh getHostInfo bounds the channel before a write.
        guard hosts >= 1, current >= 0, current < hosts else { return nil }
        return HostInfo(hosts: hosts, currentZeroBased: current)
    }
}

// ---------------------------------------------------------------------------
// Device targeting
// ---------------------------------------------------------------------------

struct HIDCandidate {
    let index: Int
    let product: String
    let transport: String
    let vendorID: Int
    let productID: Int
    let usagePage: Int
    let usage: Int
    var serial: String? = nil
    var deviceAddress: String? = nil
    var locationID: Int? = nil
}

// SDK spellings (kIOHIDTransportBluetoothValue / BluetoothLowEnergyValue) plus
// "Bluetooth Low Energy", the spaced value this Mac's live IOHID registry uses.
let bluetoothTransports: Set<String> = [
    "Bluetooth", "BluetoothLowEnergy", "Bluetooth Low Energy",
]

func isBluetoothTransport(_ transport: String?) -> Bool {
    guard let transport else { return false }
    return bluetoothTransports.contains(transport)
}

// Direct Bluetooth Logitech devices may expose HID++ ChangeHost. USB, a
// receiver and other vendors are not HID++ host-switch targets.
func isHIDPPCandidate(_ candidate: HIDCandidate) -> Bool {
    candidate.vendorID == logitechVendorID && isBluetoothTransport(candidate.transport)
}

// Stable identity shared with the inventory. Never the array index.
func hidDeviceID(_ candidate: HIDCandidate) -> String {
    DeviceIdentifier.hid(
        vendorID: candidate.vendorID,
        productID: candidate.productID,
        transport: candidate.transport,
        serial: candidate.serial,
        deviceAddress: candidate.deviceAddress,
        locationID: candidate.locationID)
}

func hidCategory(_ candidate: HIDCandidate) -> DeviceCategory {
    if candidate.usagePage == 0x01 && candidate.usage == 0x06 { return .keyboard }
    if candidate.usagePage == 0x01 && candidate.usage == 0x02 { return .pointer }
    return .bluetooth
}

// The MX Master 3 exposes only a keyboard-shaped top-level collection over
// BLE, so usage alone would report the pointer as a keyboard. Scoped to that
// model; other keyboards from the same vendor keep their usage category.
let knownPointerModels: Set<String> = ["046d-b023"]

func isKnownPointerModel(vendorID: Int, productID: Int) -> Bool {
    knownPointerModels.contains(String(format: "%04x-%04x", vendorID, productID))
}

// ---------------------------------------------------------------------------
// Transport abstraction (real IOHID plus scripted fake for the tests)
// ---------------------------------------------------------------------------

enum SetHostResult {
    case sent                  // driver accepted the report; ChangeHost does not answer
    case rejected(UInt8)       // HID++ error code
    case writeFailed(IOReturn)
}

protocol HIDDeviceSession: AnyObject {
    var reportID: UInt8 { get }
    var featureIndex: UInt8 { get }
    func hostInfo() throws -> HostInfo?
    func setCurrentHost(zeroBased: UInt8) -> SetHostResult
    func close()
}

protocol HIDBackend: AnyObject {
    func candidates() -> [HIDCandidate]
    func open(_ candidate: HIDCandidate) throws -> HIDDeviceSession?
}

struct MouseHandoffError: Error, LocalizedError {
    let message: String
    let code: Int32
    var errorDescription: String? { message }
}

struct HIDOpenError: Error {
    let code: IOReturn
    let duringRequest: Bool
}

struct HIDFeatureRejected: Error {
    let codes: [UInt8]
}

struct HIDRequestRejected: Error {
    let code: UInt8
}

func describeIOKit(_ code: IOReturn) -> String {
    let hex = String(format: "0x%08X", UInt32(bitPattern: code))
    if code == kIOReturnNotPermitted {
        return "kIOReturnNotPermitted (\(hex)): the system denied HID access. "
            + "Input Monitoring may be required for this binary and its parent "
            + "(and some macOS builds also require a privileged HID client). "
            + "This operation does not request, change or bypass permissions."
    }
    if code == kIOReturnNotPrivileged {
        return "kIOReturnNotPrivileged (\(hex)): the system requires a more "
            + "privileged HID client. This operation runs as the invoking user "
            + "and does not escalate."
    }
    if code == kIOReturnNoDevice {
        return "kIOReturnNoDevice (\(hex)): the device is absent or asleep."
    }
    return "IOReturn \(hex)"
}

func formatUsage(_ candidate: HIDCandidate) -> String {
    String(format: "usage 0x%04X:0x%04X", candidate.usagePage, candidate.usage)
}

// A denied or vanished device is terminal; an unsupported report id is not.
func isTerminalFailure(_ code: IOReturn) -> Bool {
    code == kIOReturnNotPermitted || code == kIOReturnNotPrivileged
        || code == kIOReturnNoDevice
}

// Outcome of probing both report ids for feature 0x1814. Every non-success
// path stays distinguishable so a real write error or device rejection is
// never reported as "no response".
enum FeatureProbe: Equatable {
    case found(UInt8)
    case unsupported
    case noResponse
    case failed(IOReturn)
    case rejected([UInt8])
}

enum ProbeAttempt {
    case feature(UInt8)       // valid reply; 0 means the feature is unsupported
    case hidppError(UInt8)
    case writeFailed(IOReturn)
    case noReply
}

func summarizeProbes(_ attempts: [ProbeAttempt]) -> FeatureProbe {
    var terminalFailure: IOReturn?
    var writeFailure: IOReturn?
    var rejections: [UInt8] = []
    var sawUnsupported = false
    for attempt in attempts {
        switch attempt {
        case .feature(let index):
            if index != 0 { return .found(index) }
            sawUnsupported = true
        case .hidppError(let code):
            rejections.append(code)
        case .writeFailed(let code):
            if isTerminalFailure(code) { terminalFailure = code }
            if writeFailure == nil { writeFailure = code }
        case .noReply:
            break
        }
    }
    if let code = terminalFailure { return .failed(code) }
    if !rejections.isEmpty { return .rejected(rejections) }
    if let code = writeFailure { return .failed(code) }
    if sawUnsupported { return .unsupported }
    return .noResponse
}

// Try the long report id, then the short fallback. A terminal failure stops
// immediately: there must be no second probe write after a denial or a
// vanished device.
func probeFeature(_ probe: (UInt8) -> ProbeAttempt) -> FeatureProbe {
    var attempts: [ProbeAttempt] = []
    for report: UInt8 in [HIDPPReport.long.rawValue, HIDPPReport.short.rawValue] {
        let attempt = probe(report)
        if case .writeFailed(let code) = attempt, isTerminalFailure(code) {
            return .failed(code)
        }
        if case .feature(let index) = attempt, index != 0 {
            return .found(index)
        }
        attempts.append(attempt)
    }
    return summarizeProbes(attempts)
}

// Keep the first matching reply or error from a queue-draining callback, so a
// later motion/notification report cannot overwrite it.
struct ReplyCapture {
    private(set) var reply: HIDPP.Reply?

    mutating func consider(result: IOReturn, type: IOHIDReportType,
                           reportID: UInt32, report: [UInt8],
                           deviceIndex: UInt8, featureIndex: UInt8,
                           function: UInt8, softwareID: UInt8) {
        guard reply == nil, result == kIOReturnSuccess,
              type == kIOHIDReportTypeInput,
              !report.isEmpty, report.count <= 64 else { return }
        var bytes = report
        // IOKit is inconsistent about including the report id in the buffer.
        if reportID != 0, bytes[0] != UInt8(truncatingIfNeeded: reportID) {
            bytes.insert(UInt8(truncatingIfNeeded: reportID), at: 0)
        }
        let verdict = HIDPP.classify(
            bytes, deviceIndex: deviceIndex, featureIndex: featureIndex,
            function: function, softwareID: softwareID)
        switch verdict {
        case .match, .error:
            reply = verdict
        case .unrelated, .short:
            break
        }
    }
}

// ---------------------------------------------------------------------------
// Real IOHID backend
// ---------------------------------------------------------------------------

final class IOHIDSession: HIDDeviceSession {
    private let device: IOHIDDevice
    private var buffer: UnsafeMutablePointer<UInt8>?
    private let bufferSize = 64
    private var opened = false
    private var scheduled = false
    private var capture = ReplyCapture()
    private var nextSoftwareID = firstSoftwareID
    private var inflightFeature: UInt8 = 0
    private var inflightFunction: UInt8 = 0
    private var inflightSoftwareID: UInt8 = 0

    private(set) var reportID: UInt8 = 0
    private(set) var featureIndex: UInt8 = 0

    init(device: IOHIDDevice) throws {
        self.device = device
        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            throw HIDOpenError(code: result, duringRequest: false)
        }
        let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        storage.initialize(repeating: 0, count: bufferSize)
        buffer = storage
        IOHIDDeviceRegisterInputReportCallback(
            device, storage, CFIndex(bufferSize), inputReportCallback,
            Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(
            device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        opened = true
        scheduled = true
    }

    deinit { close() }

    func close() {
        guard opened else { return }
        if scheduled {
            IOHIDDeviceUnscheduleFromRunLoop(
                device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
            scheduled = false
        }
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        opened = false
        buffer?.deallocate()
        buffer = nil
    }

    fileprivate func receive(result: IOReturn, type: IOHIDReportType,
                             reportID: UInt32, report: UnsafeMutablePointer<UInt8>,
                             length: CFIndex) {
        guard length > 0, length <= 64 else { return }
        // One source callback can drain several queued reports. ReplyCapture
        // classifies each against the in-flight request and keeps only the
        // first matching reply or error.
        capture.consider(
            result: result, type: type, reportID: reportID,
            report: Array(UnsafeBufferPointer(start: report, count: Int(length))),
            deviceIndex: directDeviceIndex, featureIndex: inflightFeature,
            function: inflightFunction, softwareID: inflightSoftwareID)
    }

    private enum SendResult {
        case reply(HIDPP.Reply)
        case noReply
        case writeFailed(IOReturn)
    }

    private func send(feature: UInt8, function: UInt8, params: [UInt8],
                      timeout: TimeInterval) -> SendResult {
        let softwareID = nextSoftwareID
        nextSoftwareID = 0x08 + ((softwareID - 0x08 + 1) % 8)
        guard let frame = HIDPP.frame(
            reportID: reportID, deviceIndex: directDeviceIndex,
            featureIndex: feature, function: function,
            softwareID: softwareID, params: params) else {
            return .writeFailed(kIOReturnBadArgument)
        }
        capture = ReplyCapture()
        inflightFeature = feature
        inflightFunction = function
        inflightSoftwareID = softwareID
        // IOHIDDeviceSetReport is synchronous with no caller timeout. The
        // caller's subprocess watchdog bounds this call.
        let result = frame.withUnsafeBufferPointer { bytes in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(reportID),
                                 bytes.baseAddress!, CFIndex(frame.count))
        }
        guard result == kIOReturnSuccess else { return .writeFailed(result) }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            CFRunLoopRunInMode(CFRunLoopMode.defaultMode, 0.05, true)
            if let reply = capture.reply { return .reply(reply) }
        }
        return .noReply
    }

    // Resolve feature 0x1814 at runtime. BLE uses long reports; short is a
    // bounded fallback for firmware that exposes both. A mixed result (for
    // example no reply on one report id and a write error on the other) keeps
    // the specific failure instead of collapsing to "no response".
    func resolveChangeHost() -> FeatureProbe {
        let probe: [UInt8] = [
            UInt8(changeHostFeatureID >> 8),
            UInt8(changeHostFeatureID & 0xFF),
            0x00,
        ]
        let result = probeFeature { candidateReport in
            reportID = candidateReport
            switch send(feature: 0x00, function: 0x00, params: probe, timeout: 0.4) {
            case .reply(.match(let params)):
                if let index = HIDPP.featureIndex(from: params) {
                    featureIndex = index
                    return .feature(index)
                }
                return .feature(0)
            case .reply(.error(let code)):
                return .hidppError(code)
            case .reply(.unrelated), .reply(.short), .noReply:
                return .noReply
            case .writeFailed(let code):
                return .writeFailed(code)
            }
        }
        if case .found = result { return result }
        reportID = 0
        return result
    }

    func hostInfo() throws -> HostInfo? {
        guard featureIndex != 0 else { return nil }
        switch send(feature: featureIndex, function: 0x00, params: [], timeout: 0.4) {
        case .reply(.match(let params)):
            return HIDPP.hostInfo(from: params)
        case .reply(.error(let code)):
            throw HIDRequestRejected(code: code)
        case .writeFailed(let code):
            throw HIDOpenError(code: code, duringRequest: true)
        default:
            return nil
        }
    }

    func setCurrentHost(zeroBased: UInt8) -> SetHostResult {
        guard featureIndex != 0 else { return .writeFailed(kIOReturnNotReady) }
        switch send(feature: featureIndex, function: 0x01,
                    params: [zeroBased], timeout: 0.25) {
        case .writeFailed(let code):
            return .writeFailed(code)
        case .reply(.error(let code)):
            return .rejected(code)
        case .reply(.match), .reply(.unrelated), .reply(.short), .noReply:
            // ChangeHost tears the link down while executing, so a normal
            // success never answers. The write was sent; it is not confirmed.
            return .sent
        }
    }
}

private let inputReportCallback: IOHIDReportCallback = {
    context, result, _, type, reportID, report, length in
    guard let context else { return }
    let session = Unmanaged<IOHIDSession>.fromOpaque(context).takeUnretainedValue()
    session.receive(result: result, type: type, reportID: reportID,
                    report: report, length: length)
}

final class IOHIDBackend: HIDBackend {
    private let manager: IOHIDManager
    private var devices: [IOHIDDevice] = []
    private var descriptors: [HIDCandidate] = []

    init() {
        manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(manager, nil)
        reload()
    }

    private func reload() {
        devices.removeAll()
        descriptors.removeAll()
        guard let deviceSet = IOHIDManagerCopyDevices(manager) else { return }
        let count = CFSetGetCount(deviceSet)
        guard count > 0 else { return }
        let pointers = UnsafeMutablePointer<UnsafeRawPointer?>.allocate(capacity: count)
        defer { pointers.deallocate() }
        CFSetGetValues(deviceSet, pointers)
        for i in 0..<count {
            guard let pointer = pointers[i] else { continue }
            let device = unsafeBitCast(pointer, to: IOHIDDevice.self)
            let candidate = HIDCandidate(
                index: descriptors.count,
                product: stringProperty(device, kIOHIDProductKey) ?? "(unnamed)",
                transport: stringProperty(device, kIOHIDTransportKey) ?? "",
                vendorID: intProperty(device, kIOHIDVendorIDKey) ?? 0,
                productID: intProperty(device, kIOHIDProductIDKey) ?? 0,
                usagePage: intProperty(device, kIOHIDPrimaryUsagePageKey) ?? 0,
                usage: intProperty(device, kIOHIDPrimaryUsageKey) ?? 0,
                serial: stringProperty(device, kIOHIDSerialNumberKey),
                deviceAddress: stringProperty(device, "DeviceAddress"),
                locationID: intProperty(device, kIOHIDLocationIDKey))
            descriptors.append(candidate)
            devices.append(device)
        }
    }

    func candidates() -> [HIDCandidate] { descriptors }

    func open(_ candidate: HIDCandidate) throws -> HIDDeviceSession? {
        guard candidate.index >= 0, candidate.index < devices.count else { return nil }
        let session = try IOHIDSession(device: devices[candidate.index])
        switch session.resolveChangeHost() {
        case .found:
            return session
        case .failed(let code):
            session.close()
            throw HIDOpenError(code: code, duringRequest: true)
        case .rejected(let codes):
            session.close()
            throw HIDFeatureRejected(codes: codes)
        case .unsupported, .noResponse:
            session.close()
            return nil
        }
    }
}

private func intProperty(_ device: IOHIDDevice, _ key: String) -> Int? {
    guard let value = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
    if let number = value as? NSNumber { return number.intValue }
    if let number = value as? Int { return number }
    return nil
}

private func stringProperty(_ device: IOHIDDevice, _ key: String) -> String? {
    guard let value = IOHIDDeviceGetProperty(device, key as CFString) else { return nil }
    return value as? String
}

// ---------------------------------------------------------------------------
// Shared discovery
// ---------------------------------------------------------------------------

struct Target {
    let candidate: HIDCandidate
    let session: HIDDeviceSession
}

struct HIDPPProbe: Codable, Equatable {
    let deviceID: String
    let name: String
    let category: DeviceCategory
    let vendorID: Int
    let productID: Int
    let hosts: Int?
    let currentOneBased: Int?
    let error: String?
}

func describeHIDPPError(_ error: Error) -> String {
    if let error = error as? MouseHandoffError { return error.message }
    if let error = error as? HIDOpenError { return describeIOKit(error.code) }
    if error is HIDFeatureRejected {
        return "The device rejected the ChangeHost (0x1814) feature probe."
    }
    if let error = error as? HIDRequestRejected {
        return String(format: "The device rejected getHostInfo with HID++ error 0x%02X.", Int(error.code))
    }
    return String(describing: error)
}

/// Selects one exact candidate for a write. `deviceID` is the stable identity
/// shared with the inventory. Multiple candidates with the same identity are
/// ambiguous for a write (several HID collections cannot be told apart from
/// several devices that report the same serial), so no device is opened.
func selectTarget(_ backend: HIDBackend, deviceID: String?) throws -> Target {
    let candidates = backend.candidates().filter(isHIDPPCandidate)

    if candidates.isEmpty {
        throw MouseHandoffError(
            message: "No connected Bluetooth Logitech HID++ device found. Wake the device "
                + "and confirm it is paired and connected over Bluetooth. "
                + "No device was opened.",
            code: 1)
    }

    let matched: [HIDCandidate]
    if let deviceID = deviceID {
        guard DeviceIdentifier.isWritableHIDID(deviceID) else {
            throw MouseHandoffError(
                message: "\(deviceID) is not a persistent HID++ identity; no device was opened.",
                code: 1)
        }
        matched = candidates.filter { hidDeviceID($0) == deviceID }
        guard !matched.isEmpty else {
            throw MouseHandoffError(
                message: "No connected Bluetooth Logitech device reports the stable ID "
                    + "\"\(deviceID)\". No device was opened.",
                code: 1)
        }
    } else {
        let ids = Set(candidates.map(hidDeviceID).filter(DeviceIdentifier.isWritableHIDID))
        guard !ids.isEmpty else {
            throw MouseHandoffError(
                message: "Logitech Bluetooth devices are present but none reports a "
                    + "persistent identity (serial or address). No device was opened.",
                code: 1)
        }
        guard ids.count == 1, let id = ids.first else {
            let list = ids.sorted().map { "  - \($0)" }.joined(separator: "\n")
            throw MouseHandoffError(
                message: "Found \(ids.count) Logitech Bluetooth identities; provide an exact device ID:\n"
                    + list + "\nNo device was opened.",
                code: 1)
        }
        matched = candidates.filter { hidDeviceID($0) == id }
    }

    if matched.count > 1 {
        let list = matched.map {
            "  - \($0.product) [\(formatUsage($0)), transport \($0.transport)]"
        }.joined(separator: "\n")
        throw MouseHandoffError(
            message: "Found \(matched.count) HID++ candidates with the same stable ID; "
                + "refusing to guess which one to write:\n\(list)\n"
                + "Disconnect or unpair the extra device and retry. No device was opened.",
            code: 1)
    }

    let candidate = matched[0]
    do {
        guard let session = try backend.open(candidate) else {
            throw MouseHandoffError(
                message: "\(candidate.product) is connected over \(candidate.transport), "
                    + "but returned no usable HID++ ChangeHost (0x1814) reply "
                    + "(unsupported or no response). No switch was attempted. "
                    + "Wake the device and retry.",
                code: 1)
        }
        return Target(candidate: candidate, session: session)
    } catch let error as MouseHandoffError {
        throw error
    } catch let openError as HIDOpenError {
        let action = openError.duringRequest
            ? "could not send an HID++ request to" : "could not open"
        throw MouseHandoffError(
            message: "The host switch \(action) \(candidate.product): "
                + describeIOKit(openError.code),
            code: 1)
    } catch let rejected as HIDFeatureRejected {
        let codes = rejected.codes
            .map { String(format: "0x%02X", Int($0)) }
            .joined(separator: ", ")
        throw MouseHandoffError(
            message: "\(candidate.product) rejected the ChangeHost (0x1814) "
                + "feature probe with HID++ error \(codes). No switch was attempted.",
            code: 1)
    } catch {
        throw MouseHandoffError(
            message: "Could not open \(candidate.product): \(error)", code: 1)
    }
}

func readHostInfo(_ session: HIDDeviceSession, product: String) throws -> HostInfo {
    do {
        guard let info = try session.hostInfo() else {
            throw MouseHandoffError(
                message: "Connected, but getHostInfo (0x1814 function 0) did not "
                    + "return a valid reply. No switch was attempted.",
                code: 1)
        }
        return info
    } catch let error as HIDOpenError {
        throw MouseHandoffError(
            message: "Could not send getHostInfo to \(product): "
                + describeIOKit(error.code),
            code: 1)
    } catch let rejected as HIDRequestRejected {
        throw MouseHandoffError(
            message: String(format: "The device rejected getHostInfo "
                + "(0x1814 function 0) with HID++ error 0x%02X. "
                + "No switch was attempted.", Int(rejected.code)),
            code: 1)
    }
}

/// Read-only discovery for the controls list. Each stable identity is probed
/// once; failures are reported per device and never stop the others.
func probeHIDPPControls(_ backend: HIDBackend) -> [HIDPPProbe] {
    var groups: [String: [HIDCandidate]] = [:]
    for candidate in backend.candidates().filter(isHIDPPCandidate) {
        let id = hidDeviceID(candidate)
        // A model-scoped identity has no target that a lookalike could not
        // inherit, so it is inventory-only and never becomes a control.
        guard DeviceIdentifier.isWritableHIDID(id) else { continue }
        groups[id, default: []].append(candidate)
    }

    var probes: [HIDPPProbe] = []
    for id in groups.keys.sorted() {
        guard let candidate = groups[id]?.first else { continue }
        // A pointing device also exposes keyboard usages, so a pointer
        // collection identifies the whole device as the pointer it is. The
        // known pointer models cover firmware that hides the pointer usage.
        let category: DeviceCategory
        if groups[id]?.contains(where: { $0.usagePage == 0x01 && $0.usage == 0x02 }) == true
            || isKnownPointerModel(vendorID: candidate.vendorID, productID: candidate.productID) {
            category = .pointer
        } else {
            category = hidCategory(candidate)
        }
        func probe(hosts: Int?, current: Int?, error: String?) -> HIDPPProbe {
            HIDPPProbe(
                deviceID: id,
                name: candidate.product,
                category: category,
                vendorID: candidate.vendorID,
                productID: candidate.productID,
                hosts: hosts,
                currentOneBased: current,
                error: error)
        }
        do {
            guard let session = try backend.open(candidate) else {
                probes.append(probe(hosts: nil, current: nil,
                                    error: "No usable HID++ ChangeHost (0x1814) reply."))
                continue
            }
            defer { session.close() }
            do {
                guard let info = try session.hostInfo() else {
                    probes.append(probe(hosts: nil, current: nil,
                                        error: "getHostInfo returned no valid reply."))
                    continue
                }
                probes.append(probe(hosts: info.hosts, current: info.currentOneBased, error: nil))
            } catch {
                probes.append(probe(hosts: nil, current: nil,
                                    error: describeHIDPPError(error)))
            }
        } catch {
            probes.append(probe(hosts: nil, current: nil,
                                error: describeHIDPPError(error)))
        }
    }
    return probes
}

// ---------------------------------------------------------------------------
// Facade
// ---------------------------------------------------------------------------

enum HIDPPSwitchOutcome: String {
    case sent = "sent"
    case noOp = "no-op"
}

enum MouseHandoff {
    /// The app runs these calls in a headless subprocess of its own binary and
    /// kills it after this long. IOHIDDeviceSetReport has no caller timeout.
    static let maximumRuntimeSeconds: TimeInterval = 15

    /// Read-only host count and current one-based channel.
    static func info(deviceID: String? = nil, backend: HIDBackend = IOHIDBackend()) throws -> HostInfo {
        let target = try selectTarget(backend, deviceID: deviceID)
        defer { target.session.close() }
        return try readHostInfo(target.session, product: target.candidate.product)
    }

    /// Sends one setCurrentHost for `channelOneBased`, after re-reading the
    /// channel count and current channel. The target is matched by its exact
    /// stable ID. A currently selected channel is a no-op. A normal return
    /// means the driver accepted the one write; device confirmation is not
    /// observable because ChangeHost tears the link down.
    static func switchChannel(
        deviceID: String,
        channelOneBased: Int,
        backend: HIDBackend = IOHIDBackend()
    ) throws -> HIDPPSwitchOutcome {
        guard (1...255).contains(channelOneBased) else {
            throw MouseHandoffError(
                message: "Channel \(channelOneBased) is outside 1 through 255. "
                    + "No host change was sent.",
                code: 1)
        }
        let target = try selectTarget(backend, deviceID: deviceID)
        defer { target.session.close() }

        let info = try readHostInfo(target.session, product: target.candidate.product)
        guard channelOneBased <= info.hosts else {
            throw MouseHandoffError(
                message: "\(target.candidate.product) reports \(info.hosts) host "
                    + "channel(s); channel \(channelOneBased) is unavailable. "
                    + "No host change was sent.",
                code: 1)
        }
        if info.currentOneBased == channelOneBased {
            return .noOp
        }

        // Exactly one write. No reply is normal; the write is sent once and
        // never retried.
        switch target.session.setCurrentHost(
            zeroBased: UInt8(channelOneBased - 1)) {
        case .sent:
            return .sent
        case .rejected(let code):
            throw MouseHandoffError(
                message: String(format: "The device rejected setCurrentHost with "
                    + "HID++ error 0x%02X. No channel change was confirmed.", Int(code)),
                code: 1)
        case .writeFailed(let code):
            throw MouseHandoffError(
                message: "The HID write failed (\(describeIOKit(code))). "
                    + "No channel change was confirmed.",
                code: 1)
        }
    }

    /// Read-only probes for controls discovery.
    static func controls(backend: HIDBackend = IOHIDBackend()) -> [HIDPPProbe] {
        probeHIDPPControls(backend)
    }
}
