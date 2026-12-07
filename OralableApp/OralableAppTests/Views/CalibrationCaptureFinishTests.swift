//
//  CalibrationCaptureFinishTests.swift
//  OralableAppTests
//
//  A finished calibration timer must release the capture even when the clip
//  disconnected and no primary device remains. Otherwise every later overnight
//  row is copied into an uncapped buffer.
//

import XCTest
import OralableCore
@testable import MAMDiagnostics

final class CalibrationCaptureFinishTests: XCTestCase {

    func testFinishWithoutPrimaryDeviceDropsTheWindowAndLaterRows() {
        let processor = SensorDataProcessor(calculator: BioMetricCalculator())
        processor.beginCalibrationOralableCapture()
        processor.appendBatchToHistory([makeRow(offset: 0)])

        let saved = CalibrationCaptureFinish.finish(processor: processor, hasPrimaryDevice: false)

        XCTAssertNil(saved)
        processor.appendBatchToHistory([makeRow(offset: 1), makeRow(offset: 2), makeRow(offset: 3)])
        XCTAssertTrue(processor.endCalibrationOralableCapture().isEmpty)
    }

    func testFinishWithPrimaryDeviceReturnsTheWindowAndStopsLaterRows() {
        let processor = SensorDataProcessor(calculator: BioMetricCalculator())
        processor.beginCalibrationOralableCapture()
        processor.appendBatchToHistory([makeRow(offset: 0), makeRow(offset: 1)])

        let saved = CalibrationCaptureFinish.finish(processor: processor, hasPrimaryDevice: true)

        XCTAssertEqual(saved?.count, 2)
        processor.appendBatchToHistory([makeRow(offset: 2)])
        XCTAssertTrue(processor.endCalibrationOralableCapture().isEmpty)
    }

    func testDisappearAfterStartStillStopsCapture() {
        XCTAssertTrue(CalibrationCaptureFinish.shouldStopOnDisappear(hasStarted: true))
        XCTAssertFalse(CalibrationCaptureFinish.shouldStopOnDisappear(hasStarted: false))
    }

    private func makeRow(offset: TimeInterval) -> SensorData {
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000 + offset)
        return SensorData(
            timestamp: timestamp,
            ppg: PPGData(red: 1000, ir: 2000, green: 3000, timestamp: timestamp),
            accelerometer: AccelerometerData(x: 0, y: 0, z: 0, timestamp: timestamp),
            temperature: TemperatureData(celsius: 36.5, timestamp: timestamp),
            battery: BatteryData(percentage: 80, timestamp: timestamp),
            heartRate: nil,
            spo2: nil,
            deviceType: .oralable
        )
    }
}
