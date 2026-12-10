// Synthetic checks for the DDC/CI transport. No hardware is touched; the set
// sequence is exercised through a fake exchange.
//
// Returns the number of failed checks (0 means all passed).

#if canImport(DeskHandoff)
@testable import DeskHandoff
#endif

import Foundation

func runDDCTests() throws -> Int {
    var passed = 0
    var failed = 0

    func check(_ condition: Bool, _ label: String) {
        if condition {
            passed += 1
        } else {
            failed += 1
            print("FAIL: \(label)")
        }
    }

    func equal<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
        check(actual == expected, "\(label): got \(actual), expected \(expected)")
    }

    func reply(_ value: UInt16, result: UInt8 = 0x00, code: UInt8 = 0x60, lengthByte: UInt8 = 0x88) -> [UInt8] {
        var bytes: [UInt8] = [
            0x6E, lengthByte, 0x02, result, code, 0x00, 0x00, 0x64,
            UInt8(value >> 8), UInt8(truncatingIfNeeded: value), 0x00, 0x00,
        ]
        var checksum: UInt8 = 0x50 ^ 0x6E ^ 0x88
        for index in 2...9 {
            checksum ^= bytes[index]
        }
        bytes[10] = checksum
        return bytes
    }

    // MARK: Input decoding

    equal(DDC.currentInput(0x1B1B), 0x1B, "0x1B1B low byte is USB-C 27")
    equal(DDC.currentInput(0x1111), 0x11, "0x1111 low byte is HDMI 1 17")
    equal(DDC.currentInput(0x111B), 0x1B, "0x111B uses the low byte")
    equal(DDC.currentInput(0x1B11), 0x11, "0x1B11 uses the low byte")
    equal(DDC.currentInput(0x001B), 0x1B, "single-byte readback uses the low byte")

    // MARK: Requests

    let getRequest = DDC.getVCPRequest(code: 0x60)
    equal(getRequest, [0x82, 0x01, 0x60, 0xDC], "Get VCP 0x60 request")
    equal(getRequest[3], 0x6E ^ 0x51 ^ getRequest[0] ^ getRequest[1] ^ getRequest[2], "Get VCP checksum")

    let setUSB_C = DDC.setVCPRequest(code: 0x60, value: 27)
    equal(setUSB_C, [0x84, 0x03, 0x60, 0x00, 0x1B, 0xC3], "Set VCP 0x60 to 27")
    let setHDMI = DDC.setVCPRequest(code: 0x60, value: 17)
    equal(setHDMI, [0x84, 0x03, 0x60, 0x00, 0x11, 0xC9], "Set VCP 0x60 to 17")
    for request in [setUSB_C, setHDMI] {
        let checksum = request[0] ^ request[1] ^ request[2] ^ request[3] ^ request[4] ^ 0x6E ^ 0x51
        equal(request[5], checksum, "Set VCP checksum")
        equal(request.count, 6, "Set VCP frame keeps its full length")
    }
    let zeroChecksum = DDC.setVCPRequest(code: 0x60, value: 0xD8)
    equal(zeroChecksum[5], 0x00, "Set VCP checksum can be zero")
    equal(zeroChecksum.count, 6, "Zero checksum still sends the full frame")

    // MARK: Replies

    equal(DDC.parseVCPReply(reply(0x1B1B), code: 0x60), .value(0x1B1B), "Parse 0x1B1B reply")
    equal(DDC.parseVCPReply(reply(0x1111), code: 0x60), .value(0x1111), "Parse 0x1111 reply")
    equal(DDC.parseVCPReply(reply(0x1B1B, lengthByte: 0x51), code: 0x60), .value(0x1B1B), "Accept sub-address length byte")
    equal(DDC.parseVCPReply(reply(0x1B1B, result: 0x01), code: 0x60), .unsupported, "Parse unsupported VCP result")

    var badChecksum = reply(0x1B1B)
    badChecksum[10] ^= 0xFF
    equal(DDC.parseVCPReply(badChecksum, code: 0x60), .invalid, "Reject bad checksum")
    equal(DDC.parseVCPReply([0x82, 0x01, 0x60, 0xDC], code: 0x60), .invalid, "Reject echoed request")
    equal(DDC.parseVCPReply(reply(0x1B1B), code: 0x10), .invalid, "Reject reply for another VCP code")
    equal(DDC.parseVCPReply(Array(reply(0x1B1B).dropFirst()), code: 0x60), .invalid, "Reject shifted reply")
    equal(DDC.parseVCPReply(reply(0x1B1B, lengthByte: 0x50), code: 0x60), .invalid, "Reject unknown length byte")
    equal(DDC.parseVCPReply(reply(0x1B1B, result: 0x02), code: 0x60), .invalid, "Reject unknown result code")
    equal(DDC.parseVCPReply([], code: 0x60), .invalid, "Reject empty reply")

    // MARK: EDID

    let edid = syntheticEDID(productName: "DELL S2725QC", serial: "DEMO001")
    check(DDC.isEDIDValid(edid), "Synthetic EDID is valid")
    equal(DDC.edidDescriptor(edid, tag: 0xFF), "DEMO001", "AN serial from EDID descriptor 0xFF")
    equal(DDC.edidDescriptor(edid, tag: 0xFC), "DELL S2725QC", "Product name from EDID descriptor 0xFC")

    let padded = syntheticEDID(productName: nil, serial: "DEMO002   ")
    equal(DDC.edidDescriptor(padded, tag: 0xFF), "DEMO002", "Trim trailing spaces from AN serial")

    var corrupted = edid
    corrupted[127] ^= 0xFF
    check(!DDC.isEDIDValid(corrupted), "Reject EDID with bad checksum")

    let noSerial = syntheticEDID(productName: "DELL S2725QC", serial: nil)
    equal(DDC.edidDescriptor(noSerial, tag: 0xFF), nil, "Missing AN serial descriptor is nil")

    var tooShort = [UInt8](repeating: 0, count: 64)
    tooShort[0] = 0x00
    check(!DDC.isEDIDValid(tooShort), "Reject short EDID")

    // MARK: Serial matching

    let serials = ["DEMO001", "DEMO002"]
    equal(try DDC.uniqueIndex(for: "DEMO002", in: serials), 1, "Unique serial resolves")
    do {
        _ = try DDC.uniqueIndex(for: "OTHER", in: serials)
        check(false, "Unknown serial is rejected")
    } catch DDCError.displayNotFound(let serial) {
        equal(serial, "OTHER", "Unknown serial reports displayNotFound")
    } catch {
        check(false, "Unknown serial raised \(error)")
    }
    do {
        _ = try DDC.uniqueIndex(for: "DEMO001", in: ["DEMO001", "DEMO001"])
        check(false, "Duplicate serial is rejected")
    } catch DDCError.displayAmbiguous(let serial, let count) {
        check(serial == "DEMO001" && count == 2, "Duplicate serial reports displayAmbiguous")
    } catch {
        check(false, "Duplicate serial raised \(error)")
    }
    do {
        _ = try DDC.uniqueIndex(for: "", in: serials)
        check(false, "Empty serial is rejected")
    } catch DDCError.invalidSerial {
        check(true, "Empty serial reports invalidSerial")
    } catch {
        check(false, "Empty serial raised \(error)")
    }

    // MARK: Set sequence

    var writes: [UInt8] = []
    let alreadyCorrect = fakeExchange(read: { 0x1B1B }, write: { writes.append($0) })
    try DDC.runSetSequence(serial: "DEMO001", input: 27, exchange: alreadyCorrect, attempts: 2, interval: 0, sleep: { _ in })
    equal(writes.count, 0, "Already-correct input sends no Set VCP")

    writes.removeAll()
    var reads: [UInt16] = [0x1111, 0x1111, 0x1B1B]
    let confirms = fakeExchange(read: { reads.removeFirst() }, write: { writes.append($0) })
    try DDC.runSetSequence(serial: "DEMO001", input: 27, exchange: confirms, attempts: 3, interval: 0, sleep: { _ in })
    equal(writes, [27], "Switching sends exactly one Set VCP")
    check(reads.isEmpty, "Readback stops as soon as the low byte confirms")

    writes.removeAll()
    var readCalls = 0
    let flaky = fakeExchange(
        read: {
            readCalls += 1
            if readCalls == 1 {
                return 0x1111
            }
            if readCalls == 2 {
                throw DDCError.invalidReply("transient")
            }
            return 0x111B
        },
        write: { writes.append($0) }
    )
    try DDC.runSetSequence(serial: "DEMO001", input: 27, exchange: flaky, attempts: 3, interval: 0, sleep: { _ in })
    equal(writes, [27], "Transient readback failure still sends exactly one Set VCP")
    equal(readCalls, 3, "Readback retries after a failed read")

    writes.removeAll()
    let neverConfirms = fakeExchange(read: { 0x1111 }, write: { writes.append($0) })
    do {
        try DDC.runSetSequence(serial: "DEMO002", input: 27, exchange: neverConfirms, attempts: 2, interval: 0, sleep: { _ in })
        check(false, "Readback timeout throws")
    } catch DDCError.verificationFailed(let serial, let expected, let last) {
        check(serial == "DEMO002" && expected == 27, "Readback timeout reports the target")
        equal(last, 0x1111, "Readback timeout reports the last word")
    } catch {
        check(false, "Readback timeout raised \(error)")
    }
    equal(writes, [27], "Readback timeout still sends exactly one Set VCP")

    print("DDC tests: \(passed) passed, \(failed) failed")
    return failed
}

private func fakeExchange(
    read: @escaping () throws -> UInt16,
    write: @escaping (UInt8) throws -> Void
) -> DDCExchange {
    DDCExchange(readInput: read, writeInput: write)
}

private func syntheticEDID(productName: String?, serial: String?) -> [UInt8] {
    var edid = [UInt8](repeating: 0, count: 128)
    edid.replaceSubrange(0..<8, with: [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])

    var start = 54
    func put(_ text: String, tag: UInt8) {
        let bytes = Array(text.utf8.prefix(12))
        edid[start + 3] = tag
        edid.replaceSubrange((start + 5)..<(start + 5 + bytes.count), with: bytes)
        edid[start + 5 + bytes.count] = 0x0A
        start += 18
    }
    if let productName {
        put(productName, tag: 0xFC)
    }
    if let serial {
        put(serial, tag: 0xFF)
    }

    var sum: UInt8 = 0
    for index in 0..<127 {
        sum = sum &+ edid[index]
    }
    edid[127] = 0 &- sum
    return edid
}
