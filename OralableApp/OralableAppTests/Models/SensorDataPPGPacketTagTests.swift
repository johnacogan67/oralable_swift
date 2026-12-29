//
//  SensorDataPPGPacketTagTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics
import OralableCore

final class SensorDataPPGPacketTagTests: XCTestCase {

    override func setUp() {
        super.setUp()
        PPGPacketTagStore.shared.removeAll()
    }

    override func tearDown() {
        PPGPacketTagStore.shared.removeAll()
        super.tearDown()
    }

    func testTaggedInitKeepsFrameAndGap() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let sample = SensorData(
            timestamp: t0,
            ppg: PPGData(red: 1000, ir: 200_000, green: 800, timestamp: t0),
            accelerometer: AccelerometerData(x: 1, y: 2, z: 3, timestamp: t0),
            temperature: TemperatureData(celsius: 36.5, timestamp: t0),
            battery: BatteryData(percentage: 90, timestamp: t0),
            deviceType: .oralable,
            ppgFrameCounter: 41,
            ppgPacketGap: 2
        )
        XCTAssertEqual(sample.ppgFrameCounter, 41)
        XCTAssertEqual(sample.ppgPacketGap, 2)
    }

    func testUntaggedCoreInitHasNoPacketTags() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_010)
        let sample = SensorData(
            timestamp: t0,
            ppg: PPGData(red: 1, ir: 2, green: 3, timestamp: t0),
            accelerometer: AccelerometerData(x: 0, y: 0, z: 0, timestamp: t0),
            temperature: TemperatureData(celsius: 36.0, timestamp: t0),
            battery: BatteryData(percentage: 80, timestamp: t0)
        )
        XCTAssertNil(sample.ppgFrameCounter)
        XCTAssertNil(sample.ppgPacketGap)
    }

    func testFlushCSVWritesTaggedFrameAndGap() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_020)
        let sample = SensorData(
            timestamp: t0,
            ppg: PPGData(red: 1000, ir: 200_000, green: 800, timestamp: t0),
            accelerometer: AccelerometerData(x: 1, y: 2, z: 3, timestamp: t0),
            temperature: TemperatureData(celsius: 36.5, timestamp: t0),
            battery: BatteryData(percentage: 90, timestamp: t0),
            deviceType: .oralable,
            ppgFrameCounter: 41,
            ppgPacketGap: 2
        )
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ppg-tag-csv-\(UUID().uuidString).csv")
        try ResearchRawDataExport.writeOralableRaw50HzCSV(samples: [sample], to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.contains(",41,2"))
        try? FileManager.default.removeItem(at: url)
    }

    func testAdapterRowsKeepSharedFrameAndGap() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        var readings: [MAMDiagnostics.SensorReading] = []
        for i in 0..<3 {
            let ts = t0.addingTimeInterval(Double(i) * 0.02)
            for (type, value) in [(SensorType.ppgRed, 1000.0), (.ppgInfrared, 200_000.0), (.ppgGreen, 800.0)] {
                readings.append(MAMDiagnostics.SensorReading(
                    sensorType: type,
                    value: value,
                    timestamp: ts,
                    frameNumber: 7,
                    ppgPacketGap: i == 0 ? 1 : 0
                ))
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
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.map(\.ppgFrameCounter), [7, 7, 7])
        XCTAssertEqual(rows.map(\.ppgPacketGap), [1, 0, 0])
    }
}
