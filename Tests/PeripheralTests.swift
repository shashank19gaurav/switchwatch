// PeripheralTests.swift
// Hardware-free checks for role/ID decoding and the device classification
// traps on this desk: the keyboard's extra mouse collection, the mouse's
// keyboard usage, and the webcam's USB Video interface.

import Foundation

struct TestReporter {
    private(set) var passed = 0
    private(set) var failed = 0

    mutating func ok(_ condition: Bool, _ label: String) {
        if condition {
            passed += 1
            print("ok \(passed) - \(label)")
        } else {
            fail(label)
        }
    }

    mutating func fail(_ label: String) {
        failed += 1
        print("FAIL - \(label)")
    }

    mutating func equal<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        ok(actual == expected, "\(label) — got \(actual), expected \(expected)")
    }
}

private let perixxID = PeripheralID(vendorID: 0x04F2, productID: 0x2159)
private let mxMasterID = PeripheralID(vendorID: 0x046D, productID: 0xB023)
private let brioID = PeripheralID(vendorID: 0x046D, productID: 0x094C)

private func hidRecord(_ id: PeripheralID, product: String? = nil,
                       transport: String? = "USB",
                       usagePage: Int? = 1, usage: Int? = nil) -> PeripheralHIDRecord {
    PeripheralHIDRecord(vendorID: id.vendorID, productID: id.productID,
                        product: product, transport: transport,
                        usagePage: usagePage, usage: usage)
}

private func videoRecord(_ id: PeripheralID, product: String? = "Brio 100",
                         interfaceClass: Int? = 14) -> PeripheralUSBVideoRecord {
    PeripheralUSBVideoRecord(interfaceClass: interfaceClass,
                             vendorID: id.vendorID, productID: id.productID,
                             product: product)
}

func runPeripheralTests() throws -> Int {
    var t = TestReporter()
    testDecoding(&t)
    testKeyboard(&t)
    testMouse(&t)
    testWebcam(&t)
    testClassification(&t)

    print(t.failed == 0
        ? "Peripherals: all \(t.passed) checks passed."
        : "Peripherals: \(t.failed) of \(t.passed + t.failed) checks FAILED.")
    return t.failed
}

private func testDecoding(_ t: inout TestReporter) {
    t.ok(PeripheralRole(rawValue: "keyboard") == .keyboard, "role keyboard decodes")
    t.ok(PeripheralRole(rawValue: "mouse") == .mouse, "role mouse decodes")
    t.ok(PeripheralRole(rawValue: "webcam") == .webcam, "role webcam decodes")
    t.ok(PeripheralRole(rawValue: "display") == nil, "unknown role is refused")
    t.ok(PeripheralRole.allCases == [.keyboard, .mouse, .webcam],
         "roles cover keyboard, mouse and webcam")

    let json = Data(#"{"vendorID":1133,"productID":45091}"#.utf8)
    if let id = try? JSONDecoder().decode(PeripheralID.self, from: json) {
        t.ok(id.vendorID == 0x046D && id.productID == 0xB023,
             "peripheral id decodes from config JSON")
        t.ok(id.vendorID > 0, "memberwise fields keep their Int type")
    } else {
        t.ok(false, "peripheral id decodes from config JSON")
    }
}

private func testKeyboard(_ t: inout TestReporter) {
    let keyboard = hidRecord(perixxID, product: "Perixx Ergo Keyboard", usage: 6)
    t.ok(Peripherals.classify(hid: [keyboard], usbVideo: [],
                              expected: [.keyboard: perixxID])[.keyboard]
            == "Perixx Ergo Keyboard",
         "keyboard HID usage identifies the keyboard")

    let mouseCollection = hidRecord(perixxID, product: "Perixx Ergo Keyboard", usage: 2)
    t.ok(Peripherals.classify(hid: [mouseCollection], usbVideo: [],
                              expected: [.keyboard: perixxID]).isEmpty,
         "keyboard's mouse collection is not a keyboard")

    let bluetoothKeyboard = hidRecord(perixxID, product: "Perixx Ergo Keyboard",
                                      transport: "Bluetooth Low Energy", usage: 6)
    t.ok(Peripherals.classify(hid: [bluetoothKeyboard], usbVideo: [],
                              expected: [.keyboard: perixxID]).isEmpty,
         "keyboard usage over Bluetooth is not the USB keyboard")

    let vendorCollection = hidRecord(perixxID, product: "Perixx Ergo Keyboard",
                                     usagePage: 0xFF05, usage: 1)
    t.ok(Peripherals.classify(hid: [vendorCollection], usbVideo: [],
                              expected: [.keyboard: perixxID]).isEmpty,
         "keyboard's vendor collection is not a keyboard")

    let wrongUsagePage = hidRecord(perixxID, product: "Perixx Ergo Keyboard",
                                   usagePage: 7, usage: 6)
    t.ok(Peripherals.classify(hid: [wrongUsagePage], usbVideo: [],
                              expected: [.keyboard: perixxID]).isEmpty,
         "keyboard usage under another usage page is refused")

    let otherKeyboard = hidRecord(PeripheralID(vendorID: 0x05AC, productID: 0x0250),
                                  product: "Apple Keyboard", usage: 6)
    t.ok(Peripherals.classify(hid: [otherKeyboard], usbVideo: [],
                              expected: [.keyboard: perixxID]).isEmpty,
         "another keyboard VID/PID is not the configured keyboard")

    let unnamed = hidRecord(perixxID, product: nil, usage: 6)
    t.ok(Peripherals.classify(hid: [unnamed], usbVideo: [],
                              expected: [.keyboard: perixxID])[.keyboard]
            == "(unnamed)",
         "missing product name falls back to (unnamed)")

    let split = hidRecord(perixxID, product: nil, usage: 6)
    let named = hidRecord(perixxID, product: "Perixx Ergo Keyboard", usage: 6)
    t.ok(Peripherals.classify(hid: [split, named], usbVideo: [],
                              expected: [.keyboard: perixxID])[.keyboard]
            == "Perixx Ergo Keyboard",
         "multiple keyboard nodes still yield one named role")
}

private func testMouse(_ t: inout TestReporter) {
    let keyboardUsage = hidRecord(mxMasterID, product: "MX Master 3",
                                  transport: "Bluetooth Low Energy", usage: 6)
    t.ok(Peripherals.classify(hid: [keyboardUsage], usbVideo: [],
                              expected: [.mouse: mxMasterID])[.mouse]
            == "MX Master 3",
         "mouse advertising keyboard usage is still the mouse")

    for transport in ["Bluetooth", "BluetoothLowEnergy", "Bluetooth Low Energy"] {
        let record = hidRecord(mxMasterID, product: "MX Master 3",
                               transport: transport, usage: 2)
        t.ok(Peripherals.classify(hid: [record], usbVideo: [],
                                  expected: [.mouse: mxMasterID])[.mouse]
                == "MX Master 3",
             "mouse transport \"\(transport)\" is accepted")
    }

    let usbCable = hidRecord(mxMasterID, product: "MX Master 3",
                             transport: "USB", usage: 2)
    t.ok(Peripherals.classify(hid: [usbCable], usbVideo: [],
                              expected: [.mouse: mxMasterID]).isEmpty,
         "USB-cabled mouse is not the Bluetooth mouse")

    let unknownTransport = hidRecord(mxMasterID, product: "MX Master 3",
                                     transport: nil, usage: 2)
    t.ok(Peripherals.classify(hid: [unknownTransport], usbVideo: [],
                              expected: [.mouse: mxMasterID]).isEmpty,
         "mouse without a transport property is refused")

    let otherModel = hidRecord(PeripheralID(vendorID: 0x046D, productID: 0xB034),
                               product: "MX Master 3S",
                               transport: "Bluetooth Low Energy", usage: 2)
    t.ok(Peripherals.classify(hid: [otherModel], usbVideo: [],
                              expected: [.mouse: mxMasterID]).isEmpty,
         "another Logitech product id is not the configured mouse")

    let perixxMouseCollection = hidRecord(perixxID, product: "Perixx Ergo Keyboard",
                                          transport: "USB", usage: 2)
    t.ok(Peripherals.classify(hid: [perixxMouseCollection], usbVideo: [],
                              expected: [.mouse: mxMasterID]).isEmpty,
         "keyboard's mouse collection is not the configured mouse")

    t.ok(Peripherals.classify(hid: [keyboardUsage], usbVideo: [],
                              expected: [.keyboard: perixxID])[.keyboard] == nil,
         "the mouse's keyboard usage does not become the keyboard")
}

private func testWebcam(_ t: inout TestReporter) {
    let camera = videoRecord(brioID)
    t.ok(Peripherals.classify(hid: [], usbVideo: [camera],
                              expected: [.webcam: brioID])[.webcam] == "Brio 100",
         "USB Video interface plus parent identity finds the webcam")

    let hidInterface = videoRecord(brioID, interfaceClass: 3)
    t.ok(Peripherals.classify(hid: [], usbVideo: [hidInterface],
                              expected: [.webcam: brioID]).isEmpty,
         "non-video interface is not the webcam")

    let audioInterface = videoRecord(brioID, interfaceClass: 1)
    t.ok(Peripherals.classify(hid: [], usbVideo: [audioInterface],
                              expected: [.webcam: brioID]).isEmpty,
         "audio interface is not the webcam")

    let otherCamera = videoRecord(PeripheralID(vendorID: 0x046D, productID: 0x085E))
    t.ok(Peripherals.classify(hid: [], usbVideo: [otherCamera],
                              expected: [.webcam: brioID]).isEmpty,
         "another camera VID/PID is not the configured webcam")

    let unnamed = videoRecord(brioID, product: nil)
    t.ok(Peripherals.classify(hid: [], usbVideo: [unnamed],
                              expected: [.webcam: brioID])[.webcam] == "(unnamed)",
         "missing webcam product name falls back to (unnamed)")

    let noInterfaceClass = videoRecord(brioID, interfaceClass: nil)
    t.ok(Peripherals.classify(hid: [], usbVideo: [noInterfaceClass],
                              expected: [.webcam: brioID]).isEmpty,
         "missing interface class is refused")
}

private func testClassification(_ t: inout TestReporter) {
    let hid = [
        hidRecord(perixxID, product: "Perixx Ergo Keyboard", usage: 6),
        hidRecord(perixxID, product: "Perixx Ergo Keyboard", usage: 2),
        hidRecord(mxMasterID, product: "MX Master 3",
                  transport: "Bluetooth Low Energy", usage: 6),
        hidRecord(PeripheralID(vendorID: 0x3034, productID: 0x1100),
                  product: "Unrelated", transport: "USB", usage: 2),
    ]
    let usbVideo = [videoRecord(brioID)]
    let expected: [PeripheralRole: PeripheralID] = [
        .keyboard: perixxID, .mouse: mxMasterID, .webcam: brioID,
    ]

    let all = Peripherals.classify(hid: hid, usbVideo: usbVideo, expected: expected)
    t.ok(all == [.keyboard: "Perixx Ergo Keyboard", .mouse: "MX Master 3",
                 .webcam: "Brio 100"],
         "full snapshot returns each role's macOS product name")
    t.ok(all.count == 3, "one entry per present role")

    let missingMouse = Peripherals.classify(
        hid: [hid[0]], usbVideo: usbVideo, expected: expected)
    t.ok(missingMouse == [.keyboard: "Perixx Ergo Keyboard", .webcam: "Brio 100"],
         "an absent device is omitted without failing the snapshot")

    let subset = Peripherals.classify(hid: hid, usbVideo: usbVideo,
                                      expected: [.mouse: mxMasterID])
    t.ok(subset == [.mouse: "MX Master 3"],
         "only expected roles are reported")

    t.ok(Peripherals.classify(hid: hid, usbVideo: usbVideo, expected: [:]).isEmpty,
         "empty expectation yields an empty snapshot")

    let borrowed = Peripherals.classify(
        hid: hid, usbVideo: usbVideo,
        expected: [.keyboard: mxMasterID, .mouse: perixxID, .webcam: mxMasterID])
    t.ok(borrowed.isEmpty,
         "a role's rule refuses another device's identity")

    let empty = try? Peripherals.snapshot(expected: [:])
    t.ok(empty == [:], "public snapshot short-circuits an empty expectation")
}
