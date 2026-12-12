import XCTest
@testable import HouseCore

/// Zengge Bluetooth lights: the packets, checked against bytes a real light (IOTWF038,
/// AK001-ZJ21413) took and sent back in December 2026.
final class ZenggeBLETests: XCTestCase {
    func testStatusQueryPacket() {
        XCTAssertEqual(ZenggeBLE.packet(ZenggeBLE.statusQuery, kind: .query, seq: 1),
                       [0x00, 0x01, 0x80, 0x00, 0x00, 0x04, 0x05, 0x0A, 0x81, 0x8A, 0x8B, 0x96])
    }

    func testPower() {
        XCTAssertEqual(ZenggeBLE.power(true), [0x71, 0x23, 0x0F, 0xA3])
        XCTAssertEqual(ZenggeBLE.power(false), [0x71, 0x24, 0x0F, 0xA4])
        XCTAssertEqual(ZenggeBLE.packet(ZenggeBLE.power(true), kind: .command, seq: 7).prefix(8),
                       [0x00, 0x07, 0x80, 0x00, 0x00, 0x04, 0x05, 0x0B])
    }

    func testColor() {
        let zeros = [UInt8](repeating: 0, count: 8)
        XCTAssertEqual(ZenggeBLE.color(hue: 0, saturation: 1, value: 1), [0x3B, 0xA1, 0x00, 0x64, 0x64] + zeros)
        XCTAssertEqual(ZenggeBLE.color(hue: 240, saturation: 1, value: 1), [0x3B, 0xA1, 0x78, 0x64, 0x64] + zeros)
        XCTAssertEqual(ZenggeBLE.color(hue: 30, saturation: 0.6, value: 0.15), [0x3B, 0xA1, 0x0F, 0x3C, 0x0F] + zeros)
        // The light takes value 1…100: switching off is the power command's job.
        XCTAssertEqual(ZenggeBLE.color(hue: 0, saturation: 0, value: 0)[4], 1)
        XCTAssertEqual(ZenggeBLE.color(hue: 359.9, saturation: 1, value: 1)[2], 179)
        XCTAssertEqual(ZenggeBLE.color(hue: -120, saturation: 1, value: 1)[2], 120)
    }

    func testNotificationPayload() {
        let json = Array(#"{"code":0,"payload":"8135236130 40B2050800 0A00F063"}"#.utf8)
        let notification: [UInt8] = [0x04, 0x01, 0x80, 0x00, 0x00, 0x2E, 0x2F, 0x0A] + json
        XCTAssertEqual(ZenggeBLE.payload(ofNotification: notification),
                       [0x81, 0x35, 0x23, 0x61, 0x30, 0x40, 0xB2, 0x05, 0x08, 0x00, 0x0A, 0x00, 0xF0, 0x63])
        XCTAssertNil(ZenggeBLE.payload(ofNotification: Array(notification.prefix(20))))
    }

    func testStatusToPanel() throws {
        let status: [UInt8] = [0x81, 0x35, 0x23, 0x61, 0x30, 0x40, 0xB2, 0x05, 0x08, 0x00, 0x0A, 0x00, 0xF0, 0x63]
        let light = try XCTUnwrap(ZenggeBLE.light(fromStatus: status))
        XCTAssertEqual(light["on"] as? Bool, true)
        XCTAssertEqual(try XCTUnwrap(light["brightness"] as? Double), 0.7, accuracy: 0.01)
        let hsv = try XCTUnwrap(ColorMath.hsv(try XCTUnwrap(light["color"] as? String)))
        XCTAssertTrue(hsv.h > 350 || hsv.h < 10, "red, got hue \(hsv.h)")
        XCTAssertEqual(hsv.v, 1, accuracy: 0.01)

        var off = status
        off[2] = 0x24
        XCTAssertEqual(ZenggeBLE.light(fromStatus: off)?["on"] as? Bool, false)
        XCTAssertNil(ZenggeBLE.light(fromStatus: [0xEA, 0x81, 0x01]))
    }

    func testRecognisesTheLight() {
        XCTAssertTrue(ZenggeBLE.isLight(name: nil, manufacturerData: [0x01, 0x5A, 0x08, 0x65]))
        XCTAssertTrue(ZenggeBLE.isLight(name: "IOTWF038", manufacturerData: nil))
        XCTAssertTrue(ZenggeBLE.isLight(name: "LEDnetWF0123", manufacturerData: nil))
        XCTAssertFalse(ZenggeBLE.isLight(name: "AirPods", manufacturerData: [0x4C, 0x00]))
    }

    func testPanelChangesToCommands() {
        XCTAssertEqual(ZenggeBLE.commands(patch: ["on": false], state: ["on": false]), [ZenggeBLE.power(false)])
        XCTAssertEqual(ZenggeBLE.commands(patch: ["on": true], state: ["on": true]), [ZenggeBLE.power(true)])
        // A colour for a lamp the panel shows on also switches it on, then colours it at its brightness.
        XCTAssertEqual(ZenggeBLE.commands(patch: ["color": "#0000ff"], state: ["on": true, "brightness": 0.5]),
                       [ZenggeBLE.power(true), ZenggeBLE.color(hue: 240, saturation: 1, value: 0.5)])
        // A brightness keeps the colour the lamp has.
        XCTAssertEqual(ZenggeBLE.commands(patch: ["brightness": 0.2, "on": true], state: ["on": true, "color": "#ff0000"]),
                       [ZenggeBLE.power(true), ZenggeBLE.color(hue: 0, saturation: 1, value: 0.2)])
    }
}
