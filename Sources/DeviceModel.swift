import Foundation

enum DeviceCategory: String, Codable, Equatable {
    case keyboard, pointer, webcam, audioInput, audioOutput, display, usb, bluetooth

    var defaultNotify: Bool { self == .keyboard || self == .pointer }

    var symbol: String {
        switch self {
        case .keyboard: return "keyboard"
        case .pointer: return "computermouse"
        case .webcam: return "video"
        case .audioInput: return "mic"
        case .audioOutput: return "speaker.wave.2"
        case .display: return "display"
        case .usb: return "cable.connector"
        case .bluetooth: return "dot.radiowaves.left.and.right"
        }
    }
}

struct DeskDevice: Codable, Equatable {
    let id: String
    let name: String
    let category: DeviceCategory
    var vendorID: Int? = nil
    var productID: Int? = nil
}

enum DeviceControlKind: String, Codable, Equatable { case displayInput, logitechChannel }

struct DeviceChoice: Codable, Equatable {
    let value: Int
    let name: String
}

struct DeviceControl: Codable, Equatable {
    let device: DeskDevice
    let kind: DeviceControlKind
    let choices: [DeviceChoice]
    let current: Int?
}

struct SwitchStep: Codable, Equatable {
    let deviceID: String
    let kind: DeviceControlKind
    let value: Int?
}

struct SwitchProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var system: String
    var steps: [SwitchStep]
    var expectedDepartures: [String] = []
}
