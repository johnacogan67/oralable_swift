//
//  PaperAExportTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics
import OralableCore

final class PaperAExportTests: XCTestCase {

    func testRawCSVCarriesFrameCounterAndGap() throws {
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("paper-a-csv-\(UUID().uuidString).csv")
        try ResearchRawDataExport.writeOralableRaw50HzCSV(samples: [sample], to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("device_type,iso8601_timestamp,red,ir,ambient_ir_raw,green,accel_x,accel_y,accel_z,temp_celsius,battery_percent,heart_rate_bpm,spo2_percent,is_manual_override,hrv_ms,ppg_frame_counter,ppg_packet_gap"))
        XCTAssertTrue(text.contains(",41,2"))
        try? FileManager.default.removeItem(at: url)
    }

    func testSharedFrameCounterDoesNotCollapseSamples() {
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
        XCTAssertEqual(rows.map(\.ppg.ir), [Int32(200_000), Int32(200_000), Int32(200_000)])
    }

    func testSmallOrNegativeInfraredIsStillStored() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_150)
        let readings = [SensorType.ppgRed, .ppgInfrared, .ppgGreen].map { type in
            MAMDiagnostics.SensorReading(
                sensorType: type,
                value: type == .ppgInfrared ? -20 : 50,
                timestamp: t0,
                frameNumber: 3,
                ppgPacketGap: 0
            )
        }
        let rows = DeviceManagerAdapter.oralableSensorDataRows(
            from: readings,
            heartRate: 0,
            heartRateQuality: 0,
            hrvMs: nil,
            spo2: 0,
            spo2Quality: 0,
            temperature: 0,
            batteryLevel: 0
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].ppg.ir, -20)
    }

    func testSeenSampleLogWritesParserRows() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("seen-log-\(UUID().uuidString)", isDirectory: true)
        let log = SeenSampleLog(directory: dir)
        let t0 = Date(timeIntervalSince1970: 1_700_000_300)
        log.appendPPG(
            samples: [PPGData(red: 10, ir: -5, green: 7, timestamp: t0)],
            frame: 9,
            packetGap: 2
        )
        log.appendAccel(
            samples: [AccelerometerData(x: 1, y: 2, z: 3, timestamp: t0)],
            frame: 9,
            packetGap: 0
        )
        log.flush()
        let url = try XCTUnwrap(log.fileURL())
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix(SeenSampleLog.header))
        XCTAssertTrue(text.contains("ppg,"))
        XCTAssertTrue(text.contains(",10,-5,7,"))
        XCTAssertTrue(text.contains("accel,"))
        XCTAssertTrue(text.contains(",1,2,3,"))
        XCTAssertEqual(log.writtenRowCount(), 2)
        try? FileManager.default.removeItem(at: dir)
    }

    func testEDFAndGapSidecar() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_200)
        var rows: [(time: Date, red: Double, ir: Double, green: Double, ax: Double, ay: Double, az: Double, frame: UInt32?, gap: Int?)] = []
        for i in 0..<50 {
            rows.append((
                t0.addingTimeInterval(Double(i) * 0.02),
                1000,
                200_000,
                800,
                0,
                0,
                16384,
                UInt32(10 + (i / 20)),
                i == 20 ? 3 : 0
            ))
        }
        let dir = FileManager.default.temporaryDirectory
        let edf = dir.appendingPathComponent("paper-a-\(UUID().uuidString).edf")
        let side = dir.appendingPathComponent("paper-a-\(UUID().uuidString).gaps.csv")
        try PaperARawExport.write(rows: rows, edf: edf, sidecar: side)
        let header = try Data(contentsOf: edf).prefix(256)
        let headerText = String(data: header, encoding: .ascii) ?? ""
        XCTAssertTrue(headerText.contains("EDF+C"))
        let sideText = try String(contentsOf: side, encoding: .utf8)
        XCTAssertTrue(sideText.hasPrefix("iso8601_timestamp,sample_index,ppg_frame_counter,ppg_packet_gap"))
        XCTAssertTrue(sideText.contains(",20,11,3"))
        try? FileManager.default.removeItem(at: edf)
        try? FileManager.default.removeItem(at: side)
    }

    func testNightShareKeepsEarlierLaunchAndDropsThePreviousNight() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("seen-night-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let header = SeenSampleLog.header
        let earlier = dir.appendingPathComponent("mam_seen_20261210_010000.csv")
        let later = dir.appendingPathComponent("mam_seen_20261210_040000.csv")
        let previous = dir.appendingPathComponent("mam_seen_20261209_070000.csv")
        let other = dir.appendingPathComponent("notes.csv")
        try Data((header + "ppg,2026-12-10T01:00:00.000Z,1,1,2,3,,,,,,,0\n").utf8).write(to: earlier)
        try Data((header + "ppg,2026-12-10T04:00:00.000Z,2,4,5,6,,,,,,,0\n").utf8).write(to: later)
        try Data((header + "ppg,2026-12-09T07:00:00.000Z,3,7,8,9,,,,,,,0\n").utf8).write(to: previous)
        try Data("nope\n".utf8).write(to: other)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-36 * 60 * 60)],
            ofItemAtPath: previous.path
        )

        let urls = SeenSampleLog.nightFileURLs(
            in: dir,
            since: Date().addingTimeInterval(-SeenSampleLog.nightShareLookback)
        )
        XCTAssertEqual(
            urls.map(\.lastPathComponent),
            ["mam_seen_20261210_010000.csv", "mam_seen_20261210_040000.csv"]
        )

        let combined = dir.appendingPathComponent("combined.csv")
        try SeenSampleLog.writeCombined(urls, to: combined)
        let text = try String(contentsOf: combined, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "kind,iso8601_timestamp").count - 1, 1)
        XCTAssertTrue(text.contains(",1,2,3,"))
        XCTAssertTrue(text.contains(",4,5,6,"))
        XCTAssertFalse(text.contains(",7,8,9,"))
    }

    func testSavedNightStartIsNotPulledBackEighteenHours() {
        let nightStart = Date().addingTimeInterval(-8 * 3600)
        let session = RecordingSession(startTime: nightStart, status: .completed)
        let window = OvernightNightReportBuilder.resolveSessionWindow(
            currentSession: nil,
            automaticSessionStart: nil,
            sessions: [session],
            liveHistory: []
        )
        XCTAssertEqual(window.start.timeIntervalSince1970, nightStart.timeIntervalSince1970, accuracy: 0.001)
    }

    func testPaperACuesMatchTheNovemberScript() {
        XCTAssertEqual(PaperACues.sessionDurationSeconds, 300)
        XCTAssertEqual(PaperACues.cue(at: 60).text, "FIVE sync taps — firm, rhythmic taps on housing")
        XCTAssertEqual(PaperACues.cue(at: 100).text, "MVC 1 — maximum clench, hold 5 s")
        XCTAssertEqual(PaperACues.cue(at: 105).endSeconds - PaperACues.cue(at: 105).startSeconds, 30)
        XCTAssertEqual(PaperACues.cue(at: 205).text, "25% clench — about a quarter of maximum, hold 5 s")
        XCTAssertEqual(PaperACues.cue(at: 225).text, "50% clench — about half of maximum, hold 5 s")
        XCTAssertEqual(PaperACues.cue(at: 245).text, "75% clench — about three quarters of maximum, hold 5 s")
        XCTAssertEqual(PaperACues.cue(at: 299).text, "SPEECH — read a short passage aloud")
        let covered = PaperACues.cues.reduce(0.0) { $0 + ($1.endSeconds - $1.startSeconds) }
        XCTAssertEqual(covered, 300)
    }
}
