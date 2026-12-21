//
//  BurstPacketTimestampTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics
import OralableCore

final class BurstPacketTimestampTests: XCTestCase {

    func testBurstPacketsStayOnTheSampleClock() {
        let firstWall = Date(timeIntervalSince1970: 1_700_000_000)
        let firstEnd = OralableDevice.resolvedPacketEndTime(
            wallTime: firstWall,
            sampleCount: 20,
            sampleInterval: 0.02,
            frameCounter: 10,
            lastFrame: nil,
            lastPacketEnd: nil,
            lastWallTime: nil
        )
        XCTAssertEqual(firstEnd, firstWall)

        let burstWall = firstWall.addingTimeInterval(0.002)
        let secondEnd = OralableDevice.resolvedPacketEndTime(
            wallTime: burstWall,
            sampleCount: 20,
            sampleInterval: 0.02,
            frameCounter: 11,
            lastFrame: 10,
            lastPacketEnd: firstEnd,
            lastWallTime: firstWall
        )
        XCTAssertEqual(secondEnd.timeIntervalSince(firstEnd), 0.4, accuracy: 0.000_1)

        let thirdEnd = OralableDevice.resolvedPacketEndTime(
            wallTime: burstWall.addingTimeInterval(0.001),
            sampleCount: 20,
            sampleInterval: 0.02,
            frameCounter: 12,
            lastFrame: 11,
            lastPacketEnd: secondEnd,
            lastWallTime: burstWall
        )
        XCTAssertEqual(thirdEnd.timeIntervalSince(secondEnd), 0.4, accuracy: 0.000_1)
    }

    func testOnSchedulePacketKeepsWallTime() {
        let firstWall = Date(timeIntervalSince1970: 1_700_000_100)
        let laterWall = firstWall.addingTimeInterval(0.40)
        let end = OralableDevice.resolvedPacketEndTime(
            wallTime: laterWall,
            sampleCount: 20,
            sampleInterval: 0.02,
            frameCounter: 4,
            lastFrame: 3,
            lastPacketEnd: firstWall,
            lastWallTime: firstWall
        )
        XCTAssertEqual(end, laterWall)
    }

    func testFrameResetUsesWallTime() {
        let wall = Date(timeIntervalSince1970: 1_700_000_200)
        let end = OralableDevice.resolvedPacketEndTime(
            wallTime: wall,
            sampleCount: 20,
            sampleInterval: 0.02,
            frameCounter: 1,
            lastFrame: 40,
            lastPacketEnd: wall.addingTimeInterval(-0.01),
            lastWallTime: wall.addingTimeInterval(-0.01)
        )
        XCTAssertEqual(end, wall)
    }

    func testRetimedBurstPacketsDoNotShareMilliseconds() {
        let wall = Date(timeIntervalSince1970: 1_700_000_300)
        let first = OralableDevice.retimedPPGSamples(
            (0..<20).map { PPGData(red: 1, ir: Int32(1000 + $0), green: 2, timestamp: wall) },
            packetEnd: wall
        )
        let secondEnd = wall.addingTimeInterval(0.4)
        let second = OralableDevice.retimedPPGSamples(
            (0..<20).map { PPGData(red: 1, ir: Int32(2000 + $0), green: 2, timestamp: wall) },
            packetEnd: secondEnd
        )
        let firstMs = Set(first.map { Int(($0.timestamp.timeIntervalSince1970 * 1000).rounded()) })
        let secondMs = Set(second.map { Int(($0.timestamp.timeIntervalSince1970 * 1000).rounded()) })
        XCTAssertEqual(firstMs.count, 20)
        XCTAssertEqual(secondMs.count, 20)
        XCTAssertTrue(firstMs.isDisjoint(with: secondMs))
        XCTAssertEqual(second.first!.timestamp.timeIntervalSince(first.last!.timestamp), 0.02, accuracy: 0.000_1)
    }

    func testHistoryKeepsBothPacketsWhenBurstTimestampsStillMatch() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_400)
        var readings: [MAMDiagnostics.SensorReading] = []
        for frame in [UInt32(7), UInt32(8)] {
            for i in 0..<20 {
                let ts = t0.addingTimeInterval(Double(i) * 0.02)
                let ir = Double(frame) * 1_000 + Double(i)
                for (type, value) in [(SensorType.ppgRed, 1000.0), (.ppgInfrared, ir), (.ppgGreen, 800.0)] {
                    readings.append(MAMDiagnostics.SensorReading(
                        sensorType: type,
                        value: value,
                        timestamp: ts,
                        frameNumber: frame,
                        ppgPacketGap: 0
                    ))
                }
            }
        }
        let rows = DeviceManagerAdapter.oralableSensorDataRows(
            from: readings,
            heartRate: 0,
            heartRateQuality: 0,
            hrvMs: nil,
            spo2: 0,
            spo2Quality: 0,
            temperature: 36.5,
            batteryLevel: 80
        )
        XCTAssertEqual(rows.count, 40)
        XCTAssertEqual(Set(rows.compactMap(\.ppgFrameCounter)), [7, 8])
    }
}
