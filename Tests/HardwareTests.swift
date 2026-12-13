// HardwareTests.swift
// Synthetic checks for stable identities, inventory grouping, display
// merging, control discovery and step application. No live hardware is read
// or written: every source is scripted.

import Foundation

private struct HardwareTestError: Error {}

private func usbRecord(
    vendorID: Int = 0x04F2,
    productID: Int = 0x2159,
    name: String? = "Perixx Ergo Keyboard",
    serial: String? = nil,
    locationID: Int? = 10,
    deviceClass: Int? = nil,
    classes: Set<Int> = [0x03],
    protocols: Set<Int> = []
) -> USBRecord {
    USBRecord(
        vendorID: vendorID,
        productID: productID,
        product: name,
        serial: serial,
        locationID: locationID,
        deviceClass: deviceClass,
        interfaceClasses: classes,
        interfaceProtocols: protocols)
}

private func hidRecord(
    vendorID: Int = 0x04F2,
    productID: Int = 0x2159,
    name: String? = "Perixx Ergo Keyboard",
    transport: String? = "USB",
    usagePage: Int? = 0x01,
    usage: Int? = 0x06,
    serial: String? = nil,
    deviceAddress: String? = nil,
    locationID: Int? = 10
) -> HIDRecord {
    HIDRecord(
        vendorID: vendorID,
        productID: productID,
        product: name,
        transport: transport,
        usagePage: usagePage,
        usage: usage,
        serial: serial,
        deviceAddress: deviceAddress,
        locationID: locationID)
}

private func bluetoothRecord(
    address: String,
    name: String? = nil,
    majorClass: Int? = nil,
    minorClass: Int? = nil
) -> BluetoothRecord {
    BluetoothRecord(
        address: address, name: name,
        majorClass: majorClass, minorClass: minorClass)
}

private func audioRecord(
    uid: String,
    name: String? = nil,
    transport: String? = "USB",
    input: Int = 0,
    output: Int = 0
) -> AudioRecord {
    AudioRecord(
        uid: uid, name: name, transport: transport,
        inputChannels: input, outputChannels: output)
}

private func identity(
    serial: String? = nil,
    name: String? = "Display",
    fallback: String,
    builtin: Bool = false,
    vendorID: Int? = nil,
    productID: Int? = nil,
    serialNumber: Int? = nil
) -> DisplayIdentity {
    DisplayIdentity(
        serial: serial, name: name, fallback: fallback, builtin: builtin,
        vendorID: vendorID, productID: productID, serialNumber: serialNumber)
}

private func displayProbe(
    _ identity: DisplayIdentity,
    capabilities: String? = nil,
    current: UInt16? = nil,
    error: String? = nil,
    usedCachedInputs: Bool = false
) -> DisplayControlProbe {
    DisplayControlProbe(
        identity: identity, capabilities: capabilities, current: current,
        error: error, usedCachedInputs: usedCachedInputs)
}

private func hidppProbe(
    _ id: String,
    name: String = "MX Master 3",
    category: DeviceCategory = .pointer,
    hosts: Int? = 3,
    current: Int? = 2,
    error: String? = nil
) -> HIDPPProbe {
    HIDPPProbe(
        deviceID: id, name: name, category: category,
        vendorID: 0x046D, productID: 0xB023,
        hosts: hosts, currentOneBased: current, error: error)
}

func runHardwareTests() throws -> Int {
    var t = TestReporter()
    testIdentifierFormats(&t)
    testInventoryComposites(&t)
    testInventoryNoise(&t)
    testDisplayMerging(&t)
    testDisplayInventory(&t)
    try testControls(&t)
    try testApply(&t)
    testChildArguments(&t)
    try testServices(&t)

    print(t.failed == 0
        ? "Hardware: all \(t.passed) checks passed."
        : "Hardware: \(t.failed) of \(t.passed + t.failed) checks FAILED.")
    return t.failed
}

// MARK: - Identifiers

private func testIdentifierFormats(_ t: inout TestReporter) {
    t.equal(DeviceIdentifier.display(serial: "ABC123"), "display:ABC123",
            "display ID uses the EDID serial")
    t.equal(DeviceIdentifier.displayFallback(token: "reg-1f"), "display-inventory:reg-1f",
            "inventory display ID has its own prefix")
    t.equal(DeviceIdentifier.displaySerial(from: "display:ABC123"), "ABC123",
            "a writable display ID yields its serial")
    t.equal(DeviceIdentifier.displaySerial(from: "display-inventory:reg-1f"), nil,
            "an inventory display ID is never writable")
    t.equal(DeviceIdentifier.displaySerial(from: "display:"), nil,
            "an empty display serial is refused")
    t.equal(DeviceIdentifier.displaySerial(from: "display: ABC"), nil,
            "a padded display serial is refused")
    t.equal(DeviceIdentifier.displaySerial(from: "ABC123"), nil,
            "a bare serial is not a display ID")

    t.equal(
        DeviceIdentifier.usb(vendorID: 0x046D, productID: 0xB023, serial: "  ABC 123 ", locationID: 9),
        "usb:046d-b023-abc-123",
        "USB serial is normalized and stable across subsystems")
    t.equal(
        DeviceIdentifier.usb(vendorID: 0x046D, productID: 0xB023, serial: nil, locationID: 0x03100000),
        "usb:046d-b023-port:03100000",
        "USB without a serial is pinned to its port")
    t.equal(
        DeviceIdentifier.usb(vendorID: 0x046D, productID: 0xB023, serial: "ABC\t123", locationID: 9),
        "usb:046d-b023-abc-123",
        "internal whitespace in a serial is normalized")
    t.equal(
        DeviceIdentifier.usb(vendorID: 0x046D, productID: 0xB023, serial: nil, locationID: nil),
        "usb:046d-b023-unknown",
        "USB without serial or port is visibly unknown")

    let first = DeviceIdentifier.hid(
        vendorID: 0x046D, productID: 0xB023, transport: "Bluetooth",
        serial: "AA-BB-CC-DD-EE-FF", deviceAddress: nil, locationID: nil)
    t.equal(first, "bluetooth:aabbccddeeff", "BT address forms the HID identity")
    t.equal(
        DeviceIdentifier.hid(
            vendorID: 0x046D, productID: 0xB023, transport: "Bluetooth Low Energy",
            serial: "aa:bb:cc:dd:ee:ff", deviceAddress: nil, locationID: nil),
        first,
        "BT address punctuation and case normalize to the same identity")
    t.equal(
        DeviceIdentifier.hid(
            vendorID: 0x046D, productID: 0xB023, transport: "Bluetooth",
            serial: nil, deviceAddress: "AA-BB-CC-DD-EE-FF", locationID: nil),
        first,
        "DeviceAddress substitutes for a missing SerialNumber")
    t.equal(
        DeviceIdentifier.hid(
            vendorID: 0x046D, productID: 0xB023, transport: "Bluetooth",
            serial: nil, deviceAddress: nil, locationID: 42),
        "bluetooth:model-046d-b023",
        "BT without an address is model-scoped, not port-scoped")
    t.equal(
        DeviceIdentifier.hid(
            vendorID: 0x046D, productID: 0xB023, transport: "USB",
            serial: "ABC123", deviceAddress: nil, locationID: 9),
        "usb:046d-b023-abc123",
        "USB HID shares the USB serial identity")
    t.equal(DeviceIdentifier.audio(uid: "BuiltInMic"), "audio:BuiltInMic",
            "audio identity uses the CoreAudio UID")

    t.ok(DeviceIdentifier.isWritableHIDID("bluetooth:aabbccddeeff"),
         "a BT address identity is writable")
    t.ok(DeviceIdentifier.isWritableHIDID("bluetooth:my-serial"),
         "a BT serial identity is writable")
    t.ok(DeviceIdentifier.isWritableHIDID("usb:046d-b023-abc123"),
         "a USB serial identity is writable")
    t.ok(DeviceIdentifier.isWritableHIDID("usb:046d-b023-port:03100000"),
         "a pinned USB port identity is writable")
    t.ok(!DeviceIdentifier.isWritableHIDID("bluetooth:model-046d-b023"),
         "a model-scoped BT identity is never writable")
    t.ok(!DeviceIdentifier.isWritableHIDID("usb:046d-b023-unknown"),
         "an unknown USB identity is never writable")
    t.ok(!DeviceIdentifier.isWritableHIDID("hid:046d-b023-unknown"),
         "an unknown HID identity is never writable")
    t.ok(!DeviceIdentifier.isWritableHIDID(""), "an empty HID identity is never writable")
}

// MARK: - Inventory

private func testInventoryComposites(_ t: inout TestReporter) {
    // Perixx: one USB device with keyboard, mouse and vendor collections.
    let keyboard = RegistrySnapshot(
        usb: [usbRecord(protocols: [1])],
        hid: [
            hidRecord(usage: 6),
            hidRecord(usage: 2),
            hidRecord(usagePage: 0xFF05, usage: 1),
        ])
    let keyboardRows = DeviceHardware.buildInventory(displays: [], registry: keyboard)
    t.equal(keyboardRows.count, 1, "a USB keyboard composite is one row")
    t.equal(keyboardRows.first?.category, .keyboard,
            "the HID interface protocol keeps a keyboard a keyboard")
    t.equal(keyboardRows.first?.id, "usb:04f2-2159-port:0000000a",
            "the USB keyboard uses its pinned port identity")
    t.equal(keyboardRows.first?.name, "Perixx Ergo Keyboard", "the USB product name is used")

    // Brio: UVC video plus a USB microphone, matched without a serial.
    let brio = RegistrySnapshot(
        usb: [usbRecord(
            vendorID: 0x046D, productID: 0x094C,
            name: "Logitech BRIO", locationID: 20,
            classes: [0x0E, 0x01])],
        audio: [audioRecord(
            uid: "AppleUSBAudioEngine:Logitech:Logitech BRIO:0:2",
            name: "Logitech BRIO", input: 1)])
    let brioRows = DeviceHardware.buildInventory(displays: [], registry: brio)
    t.equal(brioRows.count, 1, "a webcam with a microphone is one row")
    t.equal(brioRows.first?.category, .webcam, "the composite is a webcam")

    // USB headset: audio input and output fold into one row.
    let headset = RegistrySnapshot(
        usb: [usbRecord(
            vendorID: 0x046D, productID: 0x0A38,
            name: "Jabra Speak", locationID: 21, classes: [0x01])],
        audio: [audioRecord(
            uid: "AppleUSBAudioEngine:Jabra:Jabra Speak:0:2",
            name: "Jabra Speak", input: 1, output: 2)])
    let headsetRows = DeviceHardware.buildInventory(displays: [], registry: headset)
    t.equal(headsetRows.count, 1, "a duplex USB headset is one row")
    t.equal(headsetRows.first?.category, .audioOutput,
            "a duplex headset is primarily an output row")

    // Serial-based audio matching is preferred over product names.
    let serialHeadset = RegistrySnapshot(
        usb: [usbRecord(
            vendorID: 0x1234, productID: 0x0001,
            name: "Headset", serial: "ABC12345",
            locationID: 22, classes: [0x01])],
        audio: [audioRecord(
            uid: "AppleUSBAudioEngine:Vendor:Headset:ABC12345:2",
            name: "Headset", output: 2)])
    let serialRows = DeviceHardware.buildInventory(displays: [], registry: serialHeadset)
    t.equal(serialRows.count, 1, "audio folds by the USB serial in its UID")
    t.equal(serialRows.first?.category, .audioOutput, "the serial-matched row is an output")

    // MX Master: several HID collections, one pointer row.
    let mouse = RegistrySnapshot(hid: [
        hidRecord(
            vendorID: 0x046D, productID: 0xB023, name: "MX Master 3",
            transport: "Bluetooth Low Energy", usage: 6,
            serial: "AA-BB-CC-DD-EE-FF", locationID: nil),
        hidRecord(
            vendorID: 0x046D, productID: 0xB023, name: "MX Master 3",
            transport: "Bluetooth Low Energy", usage: 2,
            serial: "AA-BB-CC-DD-EE-FF", locationID: nil),
    ])
    let mouseRows = DeviceHardware.buildInventory(displays: [], registry: mouse)
    t.equal(mouseRows.count, 1, "a Bluetooth mouse's collections are one row")
    t.equal(mouseRows.first?.category, .pointer,
            "a pointer collection makes the Bluetooth device a pointer")
    t.equal(mouseRows.first?.id, "bluetooth:aabbccddeeff",
            "the BT mouse uses its address identity")

    // USB mouse with a keyboard collection and mouse interface protocol.
    let usbMouse = RegistrySnapshot(
        usb: [usbRecord(
            vendorID: 0x046D, productID: 0xB023, name: "MX Master 3",
            serial: "ABC123", locationID: 23, protocols: [2])],
        hid: [
            hidRecord(
                vendorID: 0x046D, productID: 0xB023, name: "MX Master 3",
                usage: 6, serial: "ABC123", locationID: 23),
            hidRecord(
                vendorID: 0x046D, productID: 0xB023, name: "MX Master 3",
                usage: 2, serial: "ABC123", locationID: 23),
        ])
    let usbMouseRows = DeviceHardware.buildInventory(displays: [], registry: usbMouse)
    t.equal(usbMouseRows.count, 1, "a USB mouse composite is one row")
    t.equal(usbMouseRows.first?.category, .pointer,
            "the USB HID protocol keeps a mouse a mouse")

    // Standalone CoreAudio devices.
    let audioOnly = RegistrySnapshot(audio: [
        audioRecord(uid: "BuiltInMicrophoneDevice", name: "Mac Microphone",
                    transport: "Built-in", input: 1),
        audioRecord(uid: "BuiltInSpeakerDevice", name: "Mac Speakers",
                    transport: "Built-in", output: 2),
        audioRecord(uid: "", name: "No UID", input: 1),
    ])
    let audioRows = DeviceHardware.buildInventory(displays: [], registry: audioOnly)
    t.equal(audioRows.count, 2, "standalone audio devices each get a row")
    t.ok(audioRows.contains { $0.id == "audio:BuiltInMicrophoneDevice" && $0.category == .audioInput },
         "the microphone is an audio input row")
    t.ok(audioRows.contains { $0.id == "audio:BuiltInSpeakerDevice" && $0.category == .audioOutput },
         "the speakers are an audio output row")

    // Connected Bluetooth devices with no HID or audio row of their own.
    let btOnly = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(bluetooth: [
            bluetoothRecord(address: "11-22-33-44-55-66", name: "Speaker"),
            bluetoothRecord(address: "11:22:33:44:55:66", name: "Speaker duplicate"),
        ]))
    t.equal(btOnly.count, 1, "Bluetooth-only devices dedupe by normalized address")
    t.equal(btOnly.first?.id, "bluetooth:112233445566",
            "the normalized address is the row identity")
    t.equal(btOnly.first?.category, .bluetooth,
            "a device with no HID or audio interface is a Bluetooth row")

    let btWithHID = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(hid: [
            hidRecord(
                vendorID: 0x046D, productID: 0xB023, name: "MX Master 3",
                transport: "Bluetooth Low Energy", usage: 2,
                serial: "AA-BB-CC-DD-EE-FF", locationID: nil),
        ], bluetooth: [
            bluetoothRecord(address: "AA-BB-CC-DD-EE-FF", name: "MX Master 3"),
        ]))
    t.equal(btWithHID.count, 1, "a HID Bluetooth device is not duplicated")
    t.equal(btWithHID.first?.category, .pointer,
            "the HID row keeps its category")

    let btAudio = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(
            audio: [audioRecord(
                uid: "00-11-22-33-44-55:37:2", name: "Headphones",
                transport: "Bluetooth", output: 2)],
            bluetooth: [
                bluetoothRecord(address: "00:11:22:33:44:55", name: "Headphones"),
            ]))
    t.equal(btAudio.count, 1, "an audio Bluetooth device is not duplicated")
    t.equal(btAudio.first?.category, .audioOutput,
            "the audio row keeps its category")

    let badBT = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(bluetooth: [
            bluetoothRecord(address: "not-an-address", name: "Unknown"),
        ]))
    t.ok(badBT.isEmpty, "an unparseable Bluetooth address is skipped")

    // First-run legacy VID/PID resolution.
    let oneMatch = [
        DeskDevice(id: "bluetooth:aabbccddeeff", name: "MX", category: .pointer,
                   vendorID: 0x046D, productID: 0xB023),
        DeskDevice(id: "usb:04f2-2159-port:0000000a", name: "Keyboard",
                   category: .keyboard, vendorID: 0x04F2, productID: 0x2159),
    ]
    t.equal(
        DeviceHardware.uniqueDeviceID(vendorID: 0x046D, productID: 0xB023, in: oneMatch),
        "bluetooth:aabbccddeeff",
        "a unique VID/PID resolves to one stable ID")
    t.equal(
        DeviceHardware.uniqueDeviceID(vendorID: 0x046D, productID: 0xB023, in: oneMatch + oneMatch),
        nil,
        "two lookalikes never resolve")
    t.equal(
        DeviceHardware.uniqueDeviceID(vendorID: 0x1234, productID: 0x5678, in: oneMatch),
        nil,
        "an absent VID/PID never resolves")

    // Deterministic ordering.
    t.equal(DeviceHardware.buildInventory(displays: [], registry: mouse), mouseRows,
            "inventory order is deterministic")
}

private func testDisplayMerging(_ t: inout TestReporter) {
    let ddc = identity(
        serial: "M1", name: "Dell", fallback: "reg-1",
        vendorID: 4268, productID: 4660, serialNumber: 111)
    let matchingCG = identity(
        name: "Display 4268-4660", fallback: "cg-1",
        vendorID: 4268, productID: 4660, serialNumber: 111)
    let builtin = identity(
        name: "Built-in Display", fallback: "cg-2", builtin: true,
        vendorID: 1552, productID: 41010, serialNumber: 0)

    let merged = DeviceHardware.mergeDisplays(ddc: [ddc], cg: [matchingCG, builtin])
    t.equal(merged.count, 2, "a matched CG row does not duplicate a DDC row")
    t.equal(merged.first?.serial, "M1", "the DDC identity wins its writable serial")
    t.ok(merged.contains { $0.fallback == "cg-2" && $0.builtin },
         "the unmatched built-in display is retained")

    let conflictingCG = identity(
        name: "Another display", fallback: "cg-conflict",
        vendorID: 4268, productID: 4660, serialNumber: 999)
    t.equal(DeviceHardware.mergeDisplays(ddc: [ddc], cg: [conflictingCG]).count, 2,
            "conflicting nonzero serials keep both displays")

    let zeroSerialDDC = identity(
        serial: "M2", name: "Right", fallback: "reg-2",
        vendorID: 4268, productID: 4661, serialNumber: 0)
    let zeroSerialCG = identity(
        name: "Display 4268-4661", fallback: "cg-3",
        vendorID: 4268, productID: 4661, serialNumber: 0)
    let uniqueModel = DeviceHardware.mergeDisplays(ddc: [zeroSerialDDC], cg: [zeroSerialCG])
    t.equal(uniqueModel.count, 1, "zero serials still match by unique vendor/model")

    let unmatchedDDC = identity(
        serial: "M3", name: "Left", fallback: "reg-3",
        vendorID: 1, productID: 2, serialNumber: 3)
    let otherCG = identity(
        name: "Display", fallback: "cg-4",
        vendorID: 9, productID: 8, serialNumber: 7)
    let unmatched = DeviceHardware.mergeDisplays(ddc: [unmatchedDDC], cg: [otherCG])
    t.equal(unmatched.count, 2, "an unmatched DDC display and CG display both remain")

    let cgRows = DeviceHardware.buildInventory(displays: unmatched, registry: RegistrySnapshot())
    t.ok(cgRows.contains { $0.id == "display:M3" }, "the DDC row keeps its writable ID")
    t.ok(!cgRows.contains { $0.id == "display-inventory:cg-4" },
         "a transient external CG display without an EDID serial is ignored")
    t.equal(DeviceIdentifier.displaySerial(from: "display-inventory:cg-4"), nil,
            "a fallback CG identifier can never be written")
}

private func testDisplayInventory(_ t: inout TestReporter) {
    let ddc = identity(serial: "M1", name: "Left", fallback: "reg-1")
    let builtin = identity(
        name: "Built-in Display", fallback: "cg-builtin", builtin: true)
    let externalCG = identity(name: "Display 4268-41587", fallback: "cg-external")

    let hardware = DeviceHardware(sources: .init(
        registry: { RegistrySnapshot() },
        displays: { [ddc] },
        cgDisplays: { [externalCG, builtin] }))
    do {
        let rows = try hardware.inventory()
        t.equal(rows.count, 2, "transient external CG displays without an EDID serial are ignored")
        t.ok(rows.contains { $0.id == "display:M1" }, "the DDC row is writable")
        t.ok(!rows.contains { $0.id == "display-inventory:cg-external" },
             "generic external CG display without EDID serial is dropped")
        t.ok(rows.contains { $0.id == "display-inventory:cg-builtin" },
             "the built-in CG row is retained")
    } catch {
        t.ok(false, "display inventory throws unexpectedly: \(error)")
    }

    let failedDDC = DeviceHardware(sources: .init(
        registry: { RegistrySnapshot() },
        displays: { throw HardwareTestError() },
        cgDisplays: { [externalCG, builtin] }))
    do {
        let rows = try failedDDC.inventory()
        t.equal(rows.count, 1, "a failed DDC scan keeps only built-in CG displays, not generic externals")
        t.ok(rows.allSatisfy { DeviceIdentifier.displaySerial(from: $0.id) == nil },
             "CG fallback display rows are inventory-only")
    } catch {
        t.ok(false, "CG fallback inventory throws unexpectedly: \(error)")
    }

    let failedRegistry = DeviceHardware(sources: .init(
        registry: { throw HardwareTestError() }))
    do {
        _ = try failedRegistry.inventory()
        t.ok(false, "a failed registry read propagates")
    } catch {
        t.ok(true, "a failed registry read propagates")
    }

    let namedSerialLessDDC = DeviceHardware.buildInventory(
        displays: [
            identity(serial: nil, name: "Fixture Studio Display", fallback: "reg-named"),
            identity(serial: nil, name: "Display", fallback: "reg-generic"),
            identity(serial: nil, name: "Display 4268-41587", fallback: "cg-4268"),
        ],
        registry: RegistrySnapshot())
    t.equal(namedSerialLessDDC.map(\.id), ["display-inventory:reg-named"],
            "a named serial-less DDC panel is kept while generic/CG placeholders are dropped")

    let duplicate = DeviceHardware.buildInventory(
        displays: [
            identity(serial: "M1", name: "First", fallback: "reg-1"),
            identity(serial: "M1", name: "Second", fallback: "reg-2"),
        ],
        registry: RegistrySnapshot())
    t.equal(duplicate.count, 2, "a duplicate EDID serial does not merge two panels")
    t.ok(duplicate.contains { $0.id == "display:M1" }, "the first duplicate keeps the serial ID")
    t.ok(duplicate.contains { $0.id == "display-inventory:reg-2" },
         "the second duplicate is demoted to inventory-only")
}

// MARK: - Inventory noise and duplicates

private final class HIDPPFixtureSession: HIDDeviceSession {
    let reportID: UInt8 = 0x11
    let featureIndex: UInt8 = 1
    private let info: HostInfo
    init(info: HostInfo) { self.info = info }
    func hostInfo() throws -> HostInfo? { info }
    func setCurrentHost(zeroBased: UInt8) -> SetHostResult { .sent }
    func close() {}
}

private final class HIDPPFixtureBackend: HIDBackend {
    private let candidate: HIDCandidate
    init(_ candidate: HIDCandidate) { self.candidate = candidate }
    func candidates() -> [HIDCandidate] { [candidate] }
    func open(_ candidate: HIDCandidate) throws -> HIDDeviceSession? {
        HIDPPFixtureSession(info: HostInfo(hosts: 3, currentZeroBased: 0))
    }
}

private func testInventoryNoise(_ t: inout TestReporter) {
    // Two physical displays: distinct EDID identities, one row each. Their
    // DisplayPort/HDMI audio children fold into the display rows.
    let displays = [
        identity(serial: "FIX-A", name: "Fixture Display", fallback: "reg-a"),
        identity(serial: "FIX-B", name: "Fixture Display", fallback: "reg-b"),
    ]
    let audio = RegistrySnapshot(audio: [
        audioRecord(uid: "audio-fixture-dp", name: "Fixture Display",
                    transport: "DisplayPort", output: 2),
        audioRecord(uid: "audio-fixture-hdmi", name: "Fixture Display",
                    transport: "HDMI", output: 2),
        audioRecord(uid: "audio-fixture-speakers", name: "Fixture Speakers",
                    transport: "Built-in", output: 2),
        audioRecord(uid: "audio-fixture-virtual", name: "Fixture Virtual",
                    transport: "Virtual", input: 2, output: 2),
        audioRecord(uid: "audio-fixture-continuity", name: "Fixture Phone Mic",
                    transport: "Continuity", input: 1),
    ])
    let displayRows = DeviceHardware.buildInventory(displays: displays, registry: audio)
    t.equal(displayRows.filter { $0.category == .display }.count, 2,
            "each EDID identity keeps exactly one display row")
    t.ok(!displayRows.contains { $0.id == "audio:audio-fixture-dp" || $0.id == "audio:audio-fixture-hdmi" },
         "display audio children do not add rows")
    t.ok(displayRows.contains { $0.id == "audio:audio-fixture-speakers" },
         "built-in speakers are preserved")
    t.ok(!displayRows.contains { $0.id == "audio:audio-fixture-virtual" },
         "virtual audio is hidden")
    t.ok(!displayRows.contains { $0.id == "audio:audio-fixture-continuity" },
         "Continuity audio is hidden")

    // Hubs and functionless HID interfaces are hidden; real peripherals stay.
    let noise = RegistrySnapshot(
        usb: [
            usbRecord(vendorID: 0x2222, productID: 0x0001, name: "USB2 Hub",
                      locationID: 30, deviceClass: 9, classes: []),
            usbRecord(vendorID: 0x3333, productID: 0x0002, name: "HID Device",
                      locationID: 31, classes: [0x03]),
            usbRecord(vendorID: 0x4444, productID: 0x0003, name: "Fixture Gamepad",
                      serial: "FIX-GAME", locationID: 32, classes: [0x03]),
            usbRecord(vendorID: 0x5555, productID: 0x0004, name: "Fixture Keyboard",
                      locationID: 10, classes: [0x03], protocols: [1]),
        ],
        hid: [hidRecord(vendorID: 0x5555, productID: 0x0004, name: "Fixture Keyboard",
                        locationID: 10)])
    let noiseRows = DeviceHardware.buildInventory(displays: [], registry: noise)
    t.ok(!noiseRows.contains { $0.id.hasPrefix("usb:2222-0001") }, "USB hubs are hidden")
    t.ok(!noiseRows.contains { $0.id.hasPrefix("usb:3333-0002") },
         "generic HID interfaces are hidden")
    t.ok(noiseRows.contains { $0.id.hasPrefix("usb:4444-0003") && $0.category == .usb },
         "a named HID peripheral is preserved")
    t.ok(noiseRows.contains { $0.id == "usb:5555-0004-port:0000000a" && $0.category == .keyboard },
         "the keyboard composite is preserved")

    // One pointer row: the HID serial stays canonical, and the IOBluetooth
    // alias address never becomes a second row. The phone is hidden.
    let mouse = RegistrySnapshot(
        hid: [hidRecord(
            vendorID: 0x046D, productID: 0xB023, name: "Pointer Fixture",
            transport: "Bluetooth Low Energy", usage: 6,
            serial: "FIX-0001", deviceAddress: "11-22-33-44-55-66", locationID: nil)],
        bluetooth: [
            bluetoothRecord(address: "11:22:33:44:55:66", name: "Pointer Fixture"),
            bluetoothRecord(address: "AA:BB:CC:DD:EE:FF", name: "Fixture Speaker", majorClass: 4),
            bluetoothRecord(address: "66:55:44:33:22:11", name: "Fixture Phone", majorClass: 2),
        ])
    let mouseRows = DeviceHardware.buildInventory(displays: [], registry: mouse)
    t.equal(mouseRows.count, 2, "the pointer and speaker are two rows; the phone is hidden")
    t.ok(mouseRows.contains { $0.id == "bluetooth:fix-0001" && $0.category == .pointer },
         "the pointer keeps its serial identity and reports itself as a pointer")
    t.ok(!mouseRows.contains { $0.id == "bluetooth:112233445566" },
         "the IOBluetooth DeviceAddress alias is not a second row")
    t.ok(mouseRows.contains { $0.id == "bluetooth:aabbccddeeff" },
         "a connected speaker is preserved")
    t.ok(!mouseRows.contains { $0.id == "bluetooth:665544332211" },
         "a Continuity phone is hidden")

    // Unclassified BLE (class 0/0) Continuity companions (including NBSP in
    // "Apple\u{00A0}Watch") and wearable-class devices are hidden, while an
    // unrelated class-0 peripheral survives.
    let continuityBLE = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(bluetooth: [
            bluetoothRecord(address: "10:20:30:40:50:60", name: "Fixture\u{2019}s iPhone",
                            majorClass: 0, minorClass: 0),
            bluetoothRecord(address: "10:20:30:40:50:61", name: "Fixture\u{2019}s Apple\u{00A0}Watch",
                            majorClass: 0, minorClass: 0),
            bluetoothRecord(address: "10:20:30:40:50:62", name: "Fixture Wearable",
                            majorClass: 7, minorClass: 1),
            bluetoothRecord(address: "10:20:30:40:50:63", name: "Fixture BLE Peripheral",
                            majorClass: 0, minorClass: 0),
        ]))
    t.equal(continuityBLE.map(\.id), ["bluetooth:102030405063"],
            "unclassified iPhone/Apple Watch and wearables are hidden; unrelated class-0 peripheral stays")

    // An unclassified class-0 BLE alias for a Logitech pointer (e.g. MX Master 3)
    // never adds a second row before or alongside HID discovery.
    let blePointerOnly = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(bluetooth: [
            bluetoothRecord(address: "AA:11:22:33:44:55", name: "MX Master 3",
                            majorClass: 0, minorClass: 0),
        ]))
    t.ok(blePointerOnly.isEmpty, "class-0 BLE MX Master 3 alias alone adds no row")

    let blePointerWithHID = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(
            hid: [hidRecord(
                vendorID: 0x046D, productID: 0xB023, name: "MX Master 3",
                transport: "Bluetooth Low Energy", usage: 2,
                serial: "FIX-MX-SERIAL", deviceAddress: nil, locationID: nil)],
            bluetooth: [
                bluetoothRecord(address: "AA:11:22:33:44:55", name: "MX Master 3",
                                majorClass: 0, minorClass: 0),
            ]))
    t.equal(blePointerWithHID.map(\.id), ["bluetooth:fix-mx-serial"],
            "HID serial owns MX Master 3 without duplicating the IOBluetooth alias")

    // Unambiguous name fallback: one address-less HID row + one non-allowlisted
    // BLE record with the same name dedupes cleanly.
    let singleNameFallback = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(
            hid: [hidRecord(
                vendorID: 0x4444, productID: 0x0009, name: "Fixture Custom Pad",
                transport: "Bluetooth", usagePage: 0x01, usage: 0x05,
                serial: "FIX-CUSTOM-1", deviceAddress: nil, locationID: nil)],
            bluetooth: [
                bluetoothRecord(address: "BB:11:22:33:44:55", name: "Fixture Custom Pad",
                                majorClass: 5, minorClass: 0x02),
            ]))
    t.equal(singleNameFallback.map(\.id), ["bluetooth:fix-custom-1"],
            "unambiguous address-less HID row suppresses its single matching BLE alias")

    // Two identical BLE devices: name fallback is ambiguous, so the second
    // physical unit is never hidden.
    let twoIdenticalPads = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(
            hid: [hidRecord(
                vendorID: 0x4444, productID: 0x0009, name: "Fixture Custom Pad",
                transport: "Bluetooth", usagePage: 0x01, usage: 0x05,
                serial: "FIX-CUSTOM-1", deviceAddress: nil, locationID: nil)],
            bluetooth: [
                bluetoothRecord(address: "BB:11:22:33:44:55", name: "Fixture Custom Pad",
                                majorClass: 5, minorClass: 0x02),
                bluetoothRecord(address: "CC:11:22:33:44:55", name: "Fixture Custom Pad",
                                majorClass: 5, minorClass: 0x02),
            ]))
    t.ok(twoIdenticalPads.contains { $0.id == "bluetooth:cc1122334455" },
         "ambiguous name match never hides a second identical BLE device")

    // A HID serial that is itself a 12-hex Bluetooth address is a known address,
    // so a same-name IOBluetooth record with a different address is a distinct unit.
    let disagreeingAddresses = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(
            hid: [hidRecord(
                vendorID: 0x4444, productID: 0x0009, name: "Fixture Custom Pad",
                transport: "Bluetooth", usagePage: 0x01, usage: 0x05,
                serial: "AA-11-22-33-44-55", deviceAddress: nil, locationID: nil)],
            bluetooth: [
                bluetoothRecord(address: "BB:11:22:33:44:55", name: "Fixture Custom Pad",
                                majorClass: 5, minorClass: 0x02),
            ]))
    t.equal(Set(disagreeingAddresses.map(\.id)),
            Set(["bluetooth:aa1122334455", "bluetooth:bb1122334455"]),
            "disagreeing serial-as-address and IOBluetooth address keep both rows")

    // An alias-only scan that precedes HID discovery adds nothing for a
    // pointing/combo peripheral (Peripheral1 bits 0x20/0x30), so the engine can
    // never retain an alias row the HID sample later replaces. A gamepad
    // (Peripheral2 value 0x02) keeps its row.
    let aliasOnly = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(bluetooth: [
            bluetoothRecord(address: "11:22:33:44:55:66", name: "Pointer Fixture",
                            majorClass: 5, minorClass: 0x20),
            bluetoothRecord(address: "33:44:55:66:77:88", name: "Combo Fixture",
                            majorClass: 5, minorClass: 0x30),
        ]))
    t.ok(aliasOnly.isEmpty, "pointing and combo aliases alone add no row")
    let gamepadOnly = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(bluetooth: [
            bluetoothRecord(address: "22:33:44:55:66:77", name: "Fixture Gamepad",
                            majorClass: 5, minorClass: 0x02),
        ]))
    t.equal(gamepadOnly.count, 1,
            "a class-5 gamepad (minor 0x02) is preserved without HID")

    // When both samples see the device, the verified HID DeviceAddress is the
    // dedupe key for any class.
    let gamepadHID = DeviceHardware.buildInventory(
        displays: [],
        registry: RegistrySnapshot(
            hid: [hidRecord(
                vendorID: 0x4444, productID: 0x0003, name: "Fixture Gamepad",
                transport: "Bluetooth", usagePage: 0x01, usage: 0x05,
                serial: "FIX-PAD", deviceAddress: "22-33-44-55-66-77", locationID: nil)],
            bluetooth: [
                bluetoothRecord(address: "22:33:44:55:66:77", name: "Fixture Gamepad",
                                majorClass: 5, minorClass: 5),
            ]))
    t.equal(gamepadHID.count, 1,
            "the HID DeviceAddress suppresses the peripheral's IOBluetooth alias")

    // Control discovery shares the canonical serial identity and category.
    let backend = HIDPPFixtureBackend(HIDCandidate(
        index: 0, product: "Pointer Fixture", transport: "Bluetooth Low Energy",
        vendorID: 0x046D, productID: 0xB023,
        usagePage: 0x01, usage: 0x06,
        serial: "FIX-0001", deviceAddress: "11-22-33-44-55-66", locationID: nil))
    let probes = MouseHandoff.controls(backend: backend)
    t.equal(probes.first?.deviceID, "bluetooth:fix-0001",
            "the control uses the inventory's serial identity")
    t.equal(probes.first?.category, .pointer,
            "the hidden-usage pointer is a pointer in control discovery")

    // Two same-model panels with distinct EDID numeric serials pair with
    // their CoreGraphics rows even when the CG order is reversed.
    let panels = [
        identity(serial: "FIX-A", name: "Fixture Display", fallback: "reg-a",
                 vendorID: 4268, productID: 4660, serialNumber: 11),
        identity(serial: "FIX-B", name: "Fixture Display", fallback: "reg-b",
                 vendorID: 4268, productID: 4660, serialNumber: 12),
    ]
    let cgPanels = [
        identity(name: "Display 4268-4660", fallback: "cg-b",
                 vendorID: 4268, productID: 4660, serialNumber: 12),
        identity(name: "Display 4268-4660", fallback: "cg-a",
                 vendorID: 4268, productID: 4660, serialNumber: 11),
    ]
    t.equal(DeviceHardware.mergeDisplays(ddc: panels, cg: cgPanels).count, 2,
            "both same-model panels pair with their CG rows in either order")
}

// MARK: - Controls

private func testControls(_ t: inout TestReporter) throws {
    let writable = identity(serial: "M1", name: "Left", fallback: "reg-1",
                            vendorID: 4268, productID: 4660, serialNumber: 111)
    let inventoryOnly = identity(name: "Unknown", fallback: "reg-2")

    let direct = DeviceHardware(sources: .init(displayProbes: { _ in
        [
            displayProbe(writable, capabilities: "vcp(60(0F 11 1B))", current: 0x111B),
            displayProbe(inventoryOnly),
        ]
    }))
    let controls = try direct.controls()
    t.equal(controls.count, 1, "only a display with an EDID serial becomes a control")
    t.equal(controls.first?.device.id, "display:M1", "the control uses the writable ID")
    t.equal(controls.first?.current, 27, "the current input uses the VCP low byte")
    t.equal(controls.first?.choices.map(\.value), [15, 17, 27],
            "capability values provide the choices")
    t.equal(controls.first?.choices.last?.name, "USB-C", "input names are human-readable")

    let fallback = try DeviceHardware(sources: .init(displayProbes: { _ in
        [displayProbe(writable, capabilities: nil, current: 0x1112)]
    })).controls()
    t.equal(fallback.first?.choices.map(\.value), [27, 17, 18, 15, 16],
            "a missing capability list falls back to standard inputs")
    t.equal(fallback.first?.current, 18, "the current value is kept alongside the fallback")
    t.ok(fallback.first?.choices.contains { $0.value == 18 } == true,
         "the current value is part of the fallback choices")

    let totalFailure = try DeviceHardware(sources: .init(
        displayProbes: { _ in [displayProbe(writable, capabilities: nil, current: nil)] }
    )).controls()
    t.equal(totalFailure.first?.choices.map(\.value), [27, 17, 18, 15, 16],
            "a failed probe still preserves the standard input modes")
    t.equal(totalFailure.first?.current, nil, "a failed probe leaves the current unknown")

    let probeFails = DeviceHardware(sources: .init(
        displays: { [writable] },
        displayProbes: { _ in throw HardwareTestError() }
    ))
    let fallbackControls = try probeFails.controls()
    t.equal(fallbackControls.count, 1, "a failed probe scan falls back to the display list")
    t.equal(fallbackControls.first?.choices.map(\.value), [27, 17, 18, 15, 16],
            "the fallback control still offers the standard modes")

    let duplicateProbes = try DeviceHardware(sources: .init(displayProbes: { _ in
        [displayProbe(writable), displayProbe(writable, current: 27)]
    })).controls()
    t.ok(duplicateProbes.isEmpty, "a duplicate display target is dropped, not guessed")

    let hid = try DeviceHardware(sources: .init(hidppProbes: {
        [hidppProbe("bluetooth:aabbccddeeff")]
    })).controls()
    t.equal(hid.count, 1, "a HID++ probe becomes a channel control")
    t.equal(hid.first?.kind, .logitechChannel, "the control is a Logitech channel")
    t.equal(hid.first?.choices.map(\.value), [1, 2, 3], "host count bounds the choices")
    t.equal(hid.first?.current, 2, "the current channel is exposed")

    let modelOnly = try DeviceHardware(sources: .init(hidppProbes: {
        [
            hidppProbe("bluetooth:model-046d-b023"),
            hidppProbe("usb:046d-b023-unknown"),
            hidppProbe("hid:046d-b023-unknown"),
        ]
    })).controls()
    t.ok(modelOnly.isEmpty, "model-only and unknown identities never become controls")

    let genericHosts = try DeviceHardware(sources: .init(hidppProbes: {
        [hidppProbe("bluetooth:aabbccddeeff", hosts: 4, current: 3)]
    })).controls()
    t.equal(genericHosts.first?.choices.map(\.value), [1, 2, 3, 4],
            "a generic byte host count bounds the channel choices")
    t.equal(genericHosts.first?.current, 3, "a generic current channel is accepted")

    let invalidHosts = try DeviceHardware(sources: .init(hidppProbes: {
        [
            hidppProbe("bluetooth:aabbccddeeff", hosts: 0, current: 1),
            hidppProbe("bluetooth:665544332211", hosts: 2, current: 3),
            hidppProbe("bluetooth:112233445566", hosts: nil, current: nil),
        ]
    })).controls()
    t.ok(invalidHosts.isEmpty, "zero, out-of-range and missing host data are skipped")

    let hidFails = DeviceHardware(sources: .init(
        displayProbes: { _ in [displayProbe(writable)] },
        hidppProbes: { throw HardwareTestError() }
    ))
    t.equal(try hidFails.controls().count, 1,
            "a HID++ failure does not remove display controls")
    do {
        _ = try hidFails.controls()
        t.ok(true, "a partial control scan does not throw")
    } catch {
        t.ok(false, "a partial control scan threw: \(error)")
    }

    let bothFail = DeviceHardware(sources: .init(
        displays: { throw HardwareTestError() },
        displayProbes: { _ in throw HardwareTestError() },
        hidppProbes: { throw HardwareTestError() }
    ))
    do {
        _ = try bothFail.controls()
        t.ok(false, "controls() reports a total scan failure")
    } catch {
        t.ok(true, "controls() reports a total scan failure")
    }

    // A failed HID++ probe for a detected mouse is remembered by device ID,
    // so preflight can name the real error instead of a bare "not found".
    let probeErrorHardware = DeviceHardware(sources: .init(
        hidppProbes: {
            [hidppProbe("bluetooth:aabbccddeeff", hosts: nil, current: nil,
                        error: "kIOReturnNotPermitted: HID access denied")]
        }
    ))
    let failedScan = try probeErrorHardware.controlScan()
    t.equal(failedScan.problems["bluetooth:aabbccddeeff"],
            "kIOReturnNotPermitted: HID access denied",
            "a failed HID++ probe error rides with its scan for preflight")
    t.ok(failedScan.controls.isEmpty, "a failed probe yields no mouse control")

    // Capability cache: only a confirmed parse is stored, keyed by the exact
    // identity it came from. The helper re-checks that identity against its
    // own fresh inventory before skipping a read. Reuse needs the full EDID
    // fingerprint (vendor/product/serialNumber), not just a matching serial.
    let cached = DisplayCapabilityCache()
    let panelA = identity(serial: "M1", name: "Left", fallback: "reg-1",
                          vendorID: 4268, productID: 4660, serialNumber: 111)
    t.ok(cached.snapshot().isEmpty, "nothing is reusable before a parse")
    cached.store(identity: panelA, inputs: [15, 17, 27])
    t.equal(cached.snapshot()["M1"]?.inputs, [15, 17, 27],
            "a confirmed parse is stored with its identity")
    t.equal(cached.snapshot()["M1"]?.identity, panelA,
            "the stored identity is the exact connection parsed")

    // End to end: the second scan of the same hardware sends the confirmed
    // entry to the probe source; a skipped read keeps fresh current input.
    var seenCached: [[String: CachedDisplayInputs]] = []
    let cachingHardware = DeviceHardware(sources: .init(
        displays: { [writable] },
        displayProbes: { sent in
            seenCached.append(sent)
            if sent["M1"] != nil {
                return [displayProbe(writable, capabilities: nil, current: 0x1111,
                                      usedCachedInputs: true)]
            }
            return [displayProbe(writable, capabilities: "vcp(60(0F 11 1B))", current: 0x111B)]
        }))
    _ = try cachingHardware.controls()
    let second = try cachingHardware.controls()
    t.equal(seenCached.last?["M1"]?.inputs, [15, 17, 27],
            "the second scan sends confirmed inputs to the probe")
    t.equal(second.first?.choices.map(\.value), [15, 17, 27],
            "a cache hit keeps the confirmed choices")
    t.equal(second.first?.current, 17, "current input stays fresh on a cache hit")

    // A cache hit whose current-input read failed reports the error and
    // keeps the confirmed choices (never a swallowed read).
    let failingCurrent = DeviceHardware(sources: .init(
        displays: { [writable] },
        displayProbes: { sent in
            if sent["M1"] != nil {
                return [displayProbe(writable, capabilities: nil, current: nil,
                                      error: "current input: no reply",
                                      usedCachedInputs: true)]
            }
            return [displayProbe(writable, capabilities: "vcp(60(0F 11 1B))", current: 0x111B)]
        }))
    _ = try failingCurrent.controls()
    let failedCurrent = try failingCurrent.controls()
    t.equal(failedCurrent.first?.choices.map(\.value), [15, 17, 27],
            "a failed current read on a hit keeps confirmed choices")
    t.equal(failedCurrent.first?.current, nil,
            "a failed current read on a hit stays unknown, not swallowed")

    // A failed capabilities read keeps the standard fallback and caches nothing.
    let failedCaps = DeviceHardware(sources: .init(
        displays: { [writable] },
        displayProbes: { _ in
            [displayProbe(writable, capabilities: nil, current: 0x111B,
                          error: "capabilities: no reply")]
        }))
    let failedControls = try failedCaps.controls()
    t.equal(failedControls.first?.choices.map(\.value), [27, 17, 18, 15, 16],
            "a failed capabilities read falls back to standard inputs")
    t.ok(failedCaps.capabilityCache.snapshot().isEmpty,
         "a failed read is never cached as confirmed")

    // The helper's reuse gate, against its own fresh inventory, matches on
    // EDID fields only: a reconnect (new registry fallback, same panel)
    // still reuses, a different EDID product/serialNumber re-reads, and a
    // duplicate serial re-reads.
    let helperCache = ["M1": CachedDisplayInputs(identity: panelA, inputs: [15, 17, 27])]
    let otherPanel = identity(serial: "M2", name: "Right", fallback: "reg-2")
    t.ok(DeviceHardware.canReuseCachedInputs(
        identity: panelA, in: [panelA, otherPanel], cached: helperCache),
         "an exact unique match may reuse cached inputs")
    let reconnectedPanel = identity(serial: "M1", name: "Left", fallback: "reg-99",
                                    vendorID: 4268, productID: 4660, serialNumber: 111)
    t.ok(DeviceHardware.canReuseCachedInputs(
        identity: reconnectedPanel, in: [reconnectedPanel], cached: helperCache),
         "a reconnect (new registry ID, same EDID) still reuses cached inputs")
    let differentPanel = identity(serial: "M1", name: "Left", fallback: "reg-1",
                                  vendorID: 4268, productID: 9999, serialNumber: 7)
    t.ok(!DeviceHardware.canReuseCachedInputs(
        identity: differentPanel, in: [differentPanel], cached: helperCache),
         "a different EDID identity must re-read capabilities")
    let incompletePanel = identity(serial: "M1", name: "Left", fallback: "reg-1")
    t.ok(!DeviceHardware.canReuseCachedInputs(
        identity: incompletePanel, in: [incompletePanel], cached: helperCache),
         "missing EDID fields are not proof of the same panel")
    t.ok(!DeviceHardware.canReuseCachedInputs(
        identity: panelA, in: [panelA, panelA], cached: helperCache),
         "a duplicate serial must re-read capabilities")
}

// MARK: - Apply

private func testApply(_ t: inout TestReporter) throws {
    var displayWrites: [(String, UInt8)] = []
    var channelWrites: [(String, Int)] = []
    let hardware = DeviceHardware(sources: .init(
        setDisplayInput: { displayWrites.append(($0, $1)) },
        setLogitechChannel: { channelWrites.append(($0, $1)) }))

    try hardware.apply(SwitchStep(
        deviceID: "display:M1", kind: .displayInput, value: 27))
    t.equal(displayWrites.count, 1, "a valid display step writes once")
    t.equal(displayWrites.first?.0, "M1", "the display serial is passed exactly")
    t.equal(displayWrites.first?.1, 27, "the display value is passed once")

    do {
        try hardware.apply(SwitchStep(
            deviceID: "display:M1", kind: .displayInput, value: nil))
        t.ok(false, "a nil value is refused")
    } catch DDCServiceError.childFailed(let detail) {
        t.ok(detail.contains("no value"), "a nil value is refused before writing")
    } catch {
        t.ok(false, "a nil value threw \(error)")
    }
    t.equal(displayWrites.count, 1, "a nil value writes nothing")

    for id in ["display-inventory:reg-1", "M1", "display:", "display: M1"] {
        do {
            try hardware.apply(SwitchStep(
                deviceID: id, kind: .displayInput, value: 27))
            t.ok(false, "\(id) is refused as a display target")
        } catch {
            t.ok(true, "\(id) is refused as a display target")
        }
    }
    t.equal(displayWrites.count, 1, "invalid display IDs write nothing")

    do {
        try hardware.apply(SwitchStep(
            deviceID: "display:M1", kind: .displayInput, value: 300))
        t.ok(false, "an out-of-range display value is refused")
    } catch {
        t.ok(true, "an out-of-range display value is refused")
    }
    t.equal(displayWrites.count, 1, "an out-of-range display value writes nothing")

    try hardware.apply(SwitchStep(
        deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: 1))
    t.equal(channelWrites.count, 1, "a valid channel step writes once")
    t.equal(channelWrites.first?.0, "bluetooth:aabbccddeeff",
            "the exact HID++ identity is passed")

    try hardware.apply(SwitchStep(
        deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: 4))
    t.equal(channelWrites.count, 2, "a generic channel above 3 writes once")
    t.equal(channelWrites.last?.1, 4, "the generic channel is passed through")

    for id in [
        "bluetooth:model-046d-b023",
        "usb:046d-b023-unknown",
        "hid:046d-b023-unknown",
        "not-an-id",
    ] {
        do {
            try hardware.apply(SwitchStep(
                deviceID: id, kind: .logitechChannel, value: 1))
            t.ok(false, "\(id) is refused as a HID++ target")
        } catch {
            t.ok(true, "\(id) is refused as a HID++ target")
        }
    }
    t.equal(channelWrites.count, 2, "non-persistent HID++ IDs write nothing")

    for value in [0, 256] {
        do {
            try hardware.apply(SwitchStep(
                deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: value))
            t.ok(false, "channel \(value) is refused")
        } catch {
            t.ok(true, "channel \(value) is refused")
        }
    }
    t.equal(channelWrites.count, 2, "out-of-range channels write nothing")

    let unverifiedDisplay = DeviceHardware(sources: .init(
        setDisplayInput: { _, _ in throw DDCServiceError.unverified("readback 0x1111") }))
    do {
        try unverifiedDisplay.apply(SwitchStep(
            deviceID: "display:M1", kind: .displayInput, value: 27))
        t.ok(false, "an unverified display write throws")
    } catch DDCServiceError.unverified(let detail) {
        t.ok(detail.contains("0x1111"), "the unverified readback is preserved")
    } catch {
        t.ok(false, "an unverified display write threw \(error)")
    }

    let unverifiedChannel = DeviceHardware(sources: .init(
        setLogitechChannel: { _, _ in throw HIDPPServiceError.unverified("helper timed out") }))
    do {
        try unverifiedChannel.apply(SwitchStep(
            deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: 1))
        t.ok(false, "an unverified channel write throws")
    } catch DDCServiceError.unverified(let detail) {
        t.ok(detail.contains("timed out"), "the HID++ unverified detail is preserved")
    } catch {
        t.ok(false, "an unverified channel write threw \(error)")
    }

    let failedChannel = DeviceHardware(sources: .init(
        setLogitechChannel: { _, _ in throw HIDPPServiceError.failed("device rejected") }))
    do {
        try failedChannel.apply(SwitchStep(
            deviceID: "bluetooth:aabbccddeeff", kind: .logitechChannel, value: 1))
        t.ok(false, "a failed channel write throws")
    } catch DDCServiceError.childFailed(let detail) {
        t.ok(detail.contains("rejected"), "the HID++ failure detail is preserved")
    } catch {
        t.ok(false, "a failed channel write threw \(error)")
    }
}

// MARK: - Child arguments

private func testChildArguments(_ t: inout TestReporter) {
    t.ok(DeviceHardware.child([]) == nil, "no arguments is not a hardware child")
    t.ok(DeviceHardware.child(["--bogus"]) == nil, "an unknown flag is not a hardware child")
    t.ok(DeviceHardware.child(["--hardware-controls", "extra"]) == nil,
         "a hardware mode with an extra argument is not claimed")
    t.ok(DeviceHardware.child(["--hardware-ddc-set", "M1"]) == nil,
         "a short DDC set is not claimed")
    t.equal(DeviceHardware.child(["--hardware-ddc-set", "M1", "300"]), 2,
            "an out-of-range DDC input is usage")
    t.equal(DeviceHardware.child(["--hardware-ddc-set", " M1", "27"]), 2,
            "a padded DDC serial is usage")
    t.equal(DeviceHardware.child(["--hardware-hidpp-set", "id", "0"]), 2,
            "a zero HID++ channel is usage")
    t.equal(DeviceHardware.child(["--hardware-hidpp-set", "id", "256"]), 2,
            "a channel above the byte range is usage")
    t.equal(DeviceHardware.child(["--hardware-hidpp-set", "bad\nid", "1"]), 2,
            "a malformed HID++ ID is usage")
    t.equal(DeviceHardware.child(["--ddc-set", "M1", "0"]), nil,
            "the retired narrow Set flag is not routed")
}

// MARK: - Subprocess services

private final class HardwareFakeRunner: ProcessRunning {
    var output = ProcessOutput(status: 0, stdout: "", stderr: "")
    var error: Error?
    private(set) var invocations: [(URL, [String])] = []

    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        invocations.append((executable, arguments))
        if let error { throw error }
        return output
    }
}

private func testServices(_ t: inout TestReporter) throws {
    let executable = URL(fileURLWithPath: "/tmp/SwitchWatch")

    let ddcRunner = HardwareFakeRunner()
    let ddc = DDCService(executable: executable, runner: ddcRunner)
    ddcRunner.output = ProcessOutput(status: 0, stdout: """
    [{"serial":"M1","name":"Left","fallback":"reg-1","builtin":false,
      "vendorID":4268,"productID":4660,"serialNumber":111},
     {"serial":null,"name":null,"fallback":"reg-2","builtin":false}]
    """, stderr: "")
    let identities = try ddc.displayIdentities()
    t.equal(identities.count, 2, "DDC display identities decode")
    t.equal(identities.first?.serial, "M1", "the writable serial survives the child")
    t.equal(ddcRunner.invocations.last?.1, ["--hardware-displays"],
            "the display child flag is used")

    ddcRunner.output = ProcessOutput(status: 0, stdout: """
    [{"identity":{"serial":"M1","name":"Left","fallback":"reg-1","builtin":false},
      "capabilities":"vcp(60(11 1B))","current":4379}]
    """, stderr: "")
    let probes = try ddc.controlProbes()
    t.equal(probes.count, 1, "DDC control probes decode")
    t.equal(probes.first?.current, 0x111B, "the raw VCP word survives the child")
    t.equal(ddcRunner.invocations.last?.1, ["--hardware-controls"],
            "the control probe flag is used")

    ddcRunner.output = ProcessOutput(status: 0, stdout: "verified\n", stderr: "")
    let firstSet = ddcRunner.invocations.count
    for input: UInt8 in [15, 16, 19] { try ddc.setInput(serial: "M1", input: input) }
    t.equal(ddcRunner.invocations.dropFirst(firstSet).map { $0.1 },
            [15, 16, 19].map { ["--hardware-ddc-set", "M1", String($0)] },
            "generic input choices route once through the generic Set child")

    ddcRunner.error = ProcessRunError.timedOut(15)
    do {
        try ddc.setInput(serial: "M1", input: 27)
        t.ok(false, "a timed-out DDC set throws")
    } catch DDCServiceError.unverified(let detail) {
        t.ok(detail.contains("timed out"), "a timed-out DDC set is unverified")
    } catch {
        t.ok(false, "a timed-out DDC set threw \(error)")
    }

    ddcRunner.error = nil
    ddcRunner.output = ProcessOutput(status: 3, stdout: "", stderr: "last readback 0x1111\n")
    do {
        try ddc.setInput(serial: "M1", input: 27)
        t.ok(false, "a status-3 DDC set throws")
    } catch DDCServiceError.unverified(let detail) {
        t.ok(detail.contains("0x1111"), "a status-3 DDC set stays unverified")
    } catch {
        t.ok(false, "a status-3 DDC set threw \(error)")
    }

    ddcRunner.output = ProcessOutput(status: 1, stdout: "", stderr: "denied\n")
    do {
        try ddc.setInput(serial: "M1", input: 27)
        t.ok(false, "a failed DDC set throws")
    } catch DDCServiceError.childFailed(let detail) {
        t.ok(detail.contains("denied"), "a failed DDC set is a child failure")
    } catch {
        t.ok(false, "a failed DDC set threw \(error)")
    }

    let hidRunner = HardwareFakeRunner()
    let hid = HIDPPService(executable: executable, runner: hidRunner)
    hidRunner.output = ProcessOutput(status: 0, stdout: """
    [{"deviceID":"bluetooth:aabbccddeeff","name":"MX Master 3","category":"pointer",
      "vendorID":1133,"productID":45091,"hosts":3,"currentOneBased":2}]
    """, stderr: "")
    let hidProbes = try hid.controls()
    t.equal(hidProbes.count, 1, "HID++ control probes decode")
    t.equal(hidProbes.first?.hosts, 3, "the host count survives the child")
    t.equal(hidRunner.invocations.last?.1, ["--hardware-hidpp-controls"],
            "the HID++ control probe flag is used")

    hidRunner.output = ProcessOutput(status: 0, stdout: "sent\n", stderr: "")
    try hid.setChannel(deviceID: "bluetooth:aabbccddeeff", channel: 1)
    t.equal(hidRunner.invocations.last?.1,
            ["--hardware-hidpp-set", "bluetooth:aabbccddeeff", "1"],
            "the HID++ set flag carries the exact ID and channel")

    hidRunner.output = ProcessOutput(status: 0, stdout: "no-op\n", stderr: "")
    try hid.setChannel(deviceID: "bluetooth:aabbccddeeff", channel: 2)
    t.ok(true, "a no-op child result succeeds")

    hidRunner.output = ProcessOutput(status: 0, stdout: "sent\n", stderr: "")
    try hid.setChannel(deviceID: "bluetooth:aabbccddeeff", channel: 4)
    t.equal(hidRunner.invocations.last?.1,
            ["--hardware-hidpp-set", "bluetooth:aabbccddeeff", "4"],
            "a generic fourth channel reaches the child")

    hidRunner.error = ProcessRunError.timedOut(15)
    do {
        try hid.setChannel(deviceID: "bluetooth:aabbccddeeff", channel: 1)
        t.ok(false, "a timed-out HID++ set throws")
    } catch HIDPPServiceError.unverified(let detail) {
        t.ok(detail.contains("timed out"), "a timed-out HID++ set is unverified")
    } catch {
        t.ok(false, "a timed-out HID++ set threw \(error)")
    }

    hidRunner.error = nil
    hidRunner.output = ProcessOutput(status: 1, stdout: "", stderr: "rejected\n")
    do {
        try hid.setChannel(deviceID: "bluetooth:aabbccddeeff", channel: 1)
        t.ok(false, "a failed HID++ set throws")
    } catch HIDPPServiceError.failed(let detail) {
        t.ok(detail.contains("rejected"), "a failed HID++ set is a failure")
    } catch {
        t.ok(false, "a failed HID++ set threw \(error)")
    }

    let count = hidRunner.invocations.count
    do {
        try hid.setChannel(deviceID: "bluetooth:model-046d-b023", channel: 1)
        t.ok(false, "a model-only HID++ ID is refused")
    } catch {
        t.equal(hidRunner.invocations.count, count,
                "a model-only HID++ ID never starts a child")
    }
}
