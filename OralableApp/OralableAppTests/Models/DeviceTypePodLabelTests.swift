//
//  DeviceTypePodLabelTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics
import OralableCore

final class DeviceTypePodLabelTests: XCTestCase {
    func testLowSixteenBitsMatchFirmwareName() {
        // Firmware prints MAM-%04X from DEVICEID[0] bits 15..0.
        // 0xD961 is the suffix in the dashboard comment MAM-D961.
        let decimal = String(UInt64(0xD961))
        XCTAssertEqual(DeviceType.podLabel(decimalId: decimal), "MAM-D961")
    }

    func testHighBitsDoNotChangeTheSuffix() {
        let value = (UInt64(0x1234_5678) << 32) | UInt64(0xABCD_D961)
        XCTAssertEqual(DeviceType.podLabel(decimalId: String(value)), "MAM-D961")
    }

    func testWhitespaceIsIgnored() {
        XCTAssertEqual(DeviceType.podLabel(decimalId: "  55649  "), "MAM-D961")
    }

    func testBlankOrNonNumericIdIsRejected() {
        XCTAssertNil(DeviceType.podLabel(decimalId: ""))
        XCTAssertNil(DeviceType.podLabel(decimalId: "MAM-D961"))
        XCTAssertNil(DeviceType.podLabel(decimalId: "-1"))
    }
}
