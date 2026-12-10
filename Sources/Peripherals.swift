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
    static func entries(matching className: String) throws -> [io_registry_entry_t] {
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

    static func intProperty(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let value = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return (value as? NSNumber)?.intValue
    }

    static func stringProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let value = IORegistryEntryCreateCFProperty(
            entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() else {
            return nil
        }
        return value as? String
    }
}
