// Peripherals.swift
// Presence and macOS product names for the configured keyboard, mouse and
// webcam. Reads IOKit registry properties only: no HID device is opened and no
// capture session is started, so polling this once per second is inert.
//
// Keyboard: exact VID/PID, USB transport, and the HID keyboard usage (page 1,
// usage 6). The Perixx Ergo Keyboard also exposes a mouse collection (1/2) and
// a vendor collection; those must not count. The USB check keeps a Bluetooth
// device that advertises keyboard usage from filling the keyboard role.
// Mouse: exact VID/PID and a Bluetooth transport, regardless of HID usage. The
// MX Master 3 reports keyboard usage 1/6, so usage cannot identify it.
// Webcam: a USB Video interface (bInterfaceClass 14) whose parent USB device
// carries the exact VID/PID.

import Foundation
import IOKit

enum PeripheralRole: String, CaseIterable, Codable {
    case keyboard
    case mouse
    case webcam
}

struct PeripheralID: Codable {
    let vendorID: Int
    let productID: Int
}

struct PeripheralHIDRecord: Equatable {
    let vendorID: Int?
    let productID: Int?
    let product: String?
    let transport: String?
    let usagePage: Int?
    let usage: Int?
}

struct PeripheralUSBVideoRecord: Equatable {
    let interfaceClass: Int?
    let vendorID: Int?
    let productID: Int?
    let product: String?
}

enum PeripheralSnapshotError: Error, LocalizedError {
    case enumerationFailed(String, kern_return_t)

    var errorDescription: String? {
        switch self {
        case .enumerationFailed(let className, let code):
            let hex = String(format: "0x%08X", UInt32(bitPattern: code))
            return "Could not enumerate \(className) (IOReturn \(hex))."
        }
    }
}

enum Peripherals {
    // USB-IF interface class 14 is USB Video (UVC).
    private static let videoInterfaceClass = 0x0E
    private static let keyboardUsagePage = 0x01
    private static let keyboardUsage = 0x06

    /// Present roles from the live IORegistry, keyed by role, with the product
    /// name macOS reports. Roles whose configured device is absent are omitted.
    static func snapshot(expected: [PeripheralRole: PeripheralID]) throws -> [PeripheralRole: String] {
        guard !expected.isEmpty else { return [:] }
        return classify(
            hid: try hidRecords(),
            usbVideo: try usbVideoRecords(),
            expected: expected)
    }

    static func classify(hid: [PeripheralHIDRecord],
                         usbVideo: [PeripheralUSBVideoRecord],
                         expected: [PeripheralRole: PeripheralID]) -> [PeripheralRole: String] {
        var present: [PeripheralRole: String] = [:]
        for role in PeripheralRole.allCases {
            guard let id = expected[role] else { continue }
            if let name = match(role, id: id, hid: hid, usbVideo: usbVideo) {
                present[role] = name
            }
        }
        return present
    }

    private static func match(_ role: PeripheralRole, id: PeripheralID,
                              hid: [PeripheralHIDRecord],
                              usbVideo: [PeripheralUSBVideoRecord]) -> String? {
        switch role {
        case .keyboard:
            let matching = hid.filter {
                $0.vendorID == id.vendorID
                    && $0.productID == id.productID
                    && $0.transport == "USB"
                    && $0.usagePage == keyboardUsagePage
                    && $0.usage == keyboardUsage
            }
            return hidName(matching)
        case .mouse:
            let matching = hid.filter {
                $0.vendorID == id.vendorID
                    && $0.productID == id.productID
                    && isBluetoothTransport($0.transport)
            }
            return hidName(matching)
        case .webcam:
            guard let record = usbVideo.first(where: {
                $0.interfaceClass == videoInterfaceClass
                    && $0.vendorID == id.vendorID
                    && $0.productID == id.productID
            }) else { return nil }
            return displayName(record.product)
        }
    }

    private static func hidName(_ records: [PeripheralHIDRecord]) -> String? {
        guard !records.isEmpty else { return nil }
        return records.compactMap { $0.product }.first { !$0.isEmpty } ?? displayName(nil)
    }

    private static func displayName(_ product: String?) -> String {
        guard let product, !product.isEmpty else { return "(unnamed)" }
        return product
    }

    // -----------------------------------------------------------------------
    // Read-only registry enumeration
    // -----------------------------------------------------------------------

    private static func hidRecords() throws -> [PeripheralHIDRecord] {
        var records: [PeripheralHIDRecord] = []
        for entry in try entries(matching: "IOHIDDevice") {
            defer { IOObjectRelease(entry) }
            records.append(PeripheralHIDRecord(
                vendorID: intProperty(entry, "VendorID"),
                productID: intProperty(entry, "ProductID"),
                product: stringProperty(entry, "Product"),
                transport: stringProperty(entry, "Transport"),
                usagePage: intProperty(entry, "PrimaryUsagePage"),
                usage: intProperty(entry, "PrimaryUsage")))
        }
        return records
    }

    private static func usbVideoRecords() throws -> [PeripheralUSBVideoRecord] {
        var records: [PeripheralUSBVideoRecord] = []
        for entry in try entries(matching: "IOUSBHostInterface") {
            defer { IOObjectRelease(entry) }
            guard intProperty(entry, "bInterfaceClass") == videoInterfaceClass else { continue }
            // Identity and name belong to the USB device, not the interface.
            var parent: io_registry_entry_t = 0
            let status = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            if status == KERN_SUCCESS, parent != 0 {
                defer { IOObjectRelease(parent) }
                records.append(PeripheralUSBVideoRecord(
                    interfaceClass: videoInterfaceClass,
                    vendorID: intProperty(parent, "idVendor"),
                    productID: intProperty(parent, "idProduct"),
                    product: stringProperty(parent, "USB Product Name")))
            }
        }
        return records
    }

    private static func entries(matching className: String) throws -> [io_registry_entry_t] {
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(
            kIOMainPortDefault, IOServiceMatching(className), &iterator)
        guard status == KERN_SUCCESS else {
            throw PeripheralSnapshotError.enumerationFailed(className, status)
        }
        defer { IOObjectRelease(iterator) }
        var entries: [io_registry_entry_t] = []
        while true {
            let entry = IOIteratorNext(iterator)
            if entry == 0 { break }
            entries.append(entry)
        }
        guard IOIteratorIsValid(iterator) != 0 else {
            entries.forEach { IOObjectRelease($0) }
            throw PeripheralSnapshotError.enumerationFailed(className, kIOReturnNotReady)
        }
        return entries
    }

    private static func intProperty(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (value as? NSNumber)?.intValue
    }

    private static func stringProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return value as? String
    }
}
