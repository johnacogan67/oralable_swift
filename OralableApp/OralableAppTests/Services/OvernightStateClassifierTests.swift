//
//  OvernightStateClassifierTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics

final class OvernightStateClassifierTests: XCTestCase {

    func testFlushTimestampMatchesTheISOFormatter() {
        let raw = "2026-12-08T21:27:05.509Z"
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let expected = formatter.date(from: raw)
        let parsed = FlushTimestamp.parse(Substring(raw))
        XCTAssertEqual(parsed?.timeIntervalSince1970 ?? -1, expected?.timeIntervalSince1970 ?? -2, accuracy: 0.001)
        let csv = """
        device_type,iso8601_timestamp,red,ir,green,accel_x,accel_y,accel_z,spo2_percent,temp_celsius,ppg_packet_gap
        oralable,2026-12-08T21:27:05.509Z,1,316570,2,0,0,16384,98,36.2,0
        oralable,2026-12-08T21:27:05.529Z,1,316000,2,0,0,16384,98,36.2,1
        """
        let rows = FlushCSVCache.parse(text: csv)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].ir, 316570, accuracy: 0.1)
        XCTAssertEqual(rows[1].gap, 1)
        XCTAssertEqual(rows[0].time.timeIntervalSince1970, expected?.timeIntervalSince1970 ?? -2, accuracy: 0.001)
    }

    func testFlushTimestampHonorsNumericOffsets() {
        // 2026-12-08 10:27:05.509 UTC. The flush writer emits the phone's zone, not Z.
        let utc = Date(timeIntervalSince1970: 1_796_725_625.509)
        let plus = FlushTimestamp.parse(Substring("2026-12-08T21:27:05.509+11:00"))
        let minus = FlushTimestamp.parse(Substring("2026-12-08T05:27:05.509-05:00"))
        let compact = FlushTimestamp.parse(Substring("2026-12-08T21:27:05.509+1100"))
        let zulu = FlushTimestamp.parse(Substring("2026-12-08T10:27:05.509Z"))
        XCTAssertEqual(plus?.timeIntervalSince1970 ?? -1, utc.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(minus?.timeIntervalSince1970 ?? -1, utc.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(compact?.timeIntervalSince1970 ?? -1, utc.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(zulu?.timeIntervalSince1970 ?? -1, utc.timeIntervalSince1970, accuracy: 0.001)
    }

    func testResearchCSVOffsetStaysInsideTheRealWindow() {
        let instant = Date(timeIntervalSince1970: 1_796_725_625.509)
        let csv = """
        device_type,iso8601_timestamp,red,ir,ambient_ir_raw,green,accel_x,accel_y,accel_z,temp_celsius,battery_percent,heart_rate_bpm,spo2_percent,is_manual_override
        oralable,2026-12-08T21:27:05.509+11:00,1000,200000,200000,800,0,0,16384,36.5,90,72,98,0
        """
        let kept = NightReportSampleLoader.parseResearchCSV(
            content: csv,
            start: instant.addingTimeInterval(-1),
            end: instant.addingTimeInterval(1)
        )
        XCTAssertEqual(kept.count, 1)
        XCTAssertEqual(kept[0].spo2, 98, accuracy: 0.1)
        XCTAssertEqual(kept[0].timestamp.timeIntervalSince1970, instant.timeIntervalSince1970, accuracy: 0.001)

        let shifted = NightReportSampleLoader.parseResearchCSV(
            content: csv,
            start: instant.addingTimeInterval(11 * 3600 - 1),
            end: instant.addingTimeInterval(11 * 3600 + 1)
        )
        XCTAssertEqual(shifted.count, 0)
    }

    func testClassifyTonicPhasicRescueRecovery() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var samples: [NightReportSample] = []

        // 0–20s quiet baseline (high IR, high SpO2, still)
        for i in 0..<200 {
            let t = t0.addingTimeInterval(Double(i) * 0.1)
            samples.append(
                NightReportSample(
                    timestamp: t,
                    ir: 200_000,
                    accelX: 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 98
                )
            )
        }
        // 20–30s tonic: IR drop, stable motion, SpO2 ok
        for i in 200..<300 {
            let t = t0.addingTimeInterval(Double(i) * 0.1)
            samples.append(
                NightReportSample(
                    timestamp: t,
                    ir: 100_000,
                    accelX: 100,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 97
                )
            )
        }
        // 30–40s phasic: high motion
        for i in 300..<400 {
            let t = t0.addingTimeInterval(Double(i) * 0.1)
            let wobble = Double((i % 5) - 2) * 8_000
            samples.append(
                NightReportSample(
                    timestamp: t,
                    ir: 180_000,
                    accelX: wobble,
                    accelY: wobble * 0.5,
                    accelZ: 16_384,
                    spo2: 96
                )
            )
        }
        // 40–50s rescue: IR drop + low SpO2
        for i in 400..<500 {
            let t = t0.addingTimeInterval(Double(i) * 0.1)
            samples.append(
                NightReportSample(
                    timestamp: t,
                    ir: 90_000,
                    accelX: 50,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 88
                )
            )
        }
        // 50–60s settle toward baseline
        for i in 500..<600 {
            let t = t0.addingTimeInterval(Double(i) * 0.1)
            samples.append(
                NightReportSample(
                    timestamp: t,
                    ir: 170_000 + Double(i - 500) * 200,
                    accelX: 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 95
                )
            )
        }

        guard let analysis = OvernightStateClassifier.analyze(samples, classifyHz: 10, timelineHz: 2) else {
            XCTFail("Expected analysis")
            return
        }

        let states = Set(analysis.timeline.map(\.state))
        XCTAssertTrue(states.contains(.tonic) || analysis.kpis.tonicMin > 0, "Expected tonic load")
        XCTAssertTrue(states.contains(.phasic) || analysis.kpis.phasicMin > 0, "Expected phasic load")
        XCTAssertTrue(analysis.kpis.rescueCount > 0 || states.contains(.rescue), "Expected rescue")
        XCTAssertGreaterThan(analysis.kpis.sashb, 0, "Expected SASHB from SpO2 < 90")
        XCTAssertFalse(analysis.bouts.isEmpty)

        let csv = OvernightStateClassifier.eventCSV(from: analysis)
        XCTAssertTrue(csv.contains("start_s,end_s,duration_s,type"))
        XCTAssertTrue(csv.contains("tonic") || csv.contains("phasic") || csv.contains("rescue"))
    }

    func testResearchCSVRoundTrip() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_100)
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let ts = fmt.string(from: t0)
        let csv = """
        device_type,iso8601_timestamp,red,ir,ambient_ir_raw,green,accel_x,accel_y,accel_z,temp_celsius,battery_percent,heart_rate_bpm,spo2_percent,is_manual_override
        oralable,\(ts),1000,200000,200000,800,0,0,16384,36.5,90,72,98,0
        oralable,\(fmt.string(from: t0.addingTimeInterval(0.1))),1000,150000,150000,800,200,0,16384,36.5,90,72,91,0
        """
        let start = t0.addingTimeInterval(-1)
        let end = t0.addingTimeInterval(2)
        let samples = NightReportSampleLoader.parseResearchCSV(content: csv, start: start, end: end)
        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples[0].ir, 200_000, accuracy: 0.1)
        XCTAssertEqual(samples[1].spo2, 91, accuracy: 0.1)
        XCTAssertEqual(samples[1].accelZ, 16_384, accuracy: 0.1)
        XCTAssertEqual(samples[0].temperature, 36.5, accuracy: 0.01)
        XCTAssertEqual(samples[0].heartRateBpm, 72, accuracy: 0.1)
    }

    func testAmbientTemperatureExcludesWearAndSASHB() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_200)
        var samples: [NightReportSample] = []
        // Rescue-like IR + low SpO2, but ambient temperature → off-skin gate
        for i in 0..<120 {
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.1),
                    ir: 90_000,
                    accelX: 50,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 88,
                    temperature: 25.0
                )
            )
        }
        guard let analysis = OvernightStateClassifier.analyze(samples, classifyHz: 10, timelineHz: 2) else {
            XCTFail("Expected analysis")
            return
        }
        XCTAssertEqual(analysis.kpis.sashb, 0, accuracy: 1e-6)
        XCTAssertEqual(analysis.kpis.wearS, 0, accuracy: 1e-6)
        XCTAssertTrue(analysis.timeline.allSatisfy { $0.state == .quiet })
    }

    func testTempleHeatAt41CStillCountsAsWear() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_400)
        var samples: [NightReportSample] = []
        for i in 0..<80 {
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.1),
                    ir: 370_000,
                    accelX: 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 97,
                    temperature: 41.25
                )
            )
        }
        guard let analysis = OvernightStateClassifier.analyze(samples, classifyHz: 10, timelineHz: 2) else {
            XCTFail("Expected analysis")
            return
        }
        XCTAssertGreaterThan(analysis.kpis.wearS, 5)
    }

    func testInfraredCollapseStopsWearWhileTemperatureIsStillSkin() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_500)
        var samples: [NightReportSample] = []
        for i in 0..<400 {
            let lifted = i >= 200
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.1),
                    ir: lifted ? 85_000 : 380_000,
                    accelX: lifted ? 50 : 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: lifted ? 70 : 97,
                    temperature: 37.0
                )
            )
        }
        guard let analysis = OvernightStateClassifier.analyze(samples, classifyHz: 10, timelineHz: 2) else {
            XCTFail("Expected analysis")
            return
        }
        XCTAssertLessThan(analysis.kpis.wearS, 25)
        XCTAssertGreaterThan(analysis.kpis.wearS, 15)
        let late = analysis.timeline.filter { $0.elapsedS >= 25 }
        XCTAssertFalse(late.isEmpty)
        XCTAssertTrue(late.allSatisfy { $0.state == .quiet })
    }

    func testMissingTemperatureKeepsMacParityPath() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_300)
        var samples: [NightReportSample] = []
        for i in 0..<80 {
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.1),
                    ir: 200_000,
                    accelX: 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 98,
                    temperature: .nan
                )
            )
        }
        for i in 80..<160 {
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.1),
                    ir: 90_000,
                    accelX: 50,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 88,
                    temperature: .nan
                )
            )
        }
        guard let analysis = OvernightStateClassifier.analyze(samples, classifyHz: 10, timelineHz: 2) else {
            XCTFail("Expected analysis")
            return
        }
        XCTAssertGreaterThan(analysis.kpis.wearS, 0)
        XCTAssertGreaterThan(analysis.kpis.sashb, 0)
    }

    func testLoaderMergesTemperatureFromLiveHistory() {
        let t0 = Date()
        let live = (0..<5).map { i -> SensorData in
            let ts = t0.addingTimeInterval(Double(i) * 0.1)
            return SensorData(
                timestamp: ts,
                ppg: PPGData(red: 1000, ir: 180_000, green: 800, timestamp: ts),
                accelerometer: AccelerometerData(x: 0, y: 0, z: 16384, timestamp: ts),
                temperature: TemperatureData(celsius: 34.2, timestamp: ts),
                battery: BatteryData(percentage: 90, timestamp: ts),
                heartRate: nil,
                spo2: SpO2Data(percentage: 97, quality: 0.9, timestamp: ts),
                deviceType: .oralable
            )
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("night_loader_temp_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let samples = NightReportSampleLoader.load(
            sessionStart: t0.addingTimeInterval(-1),
            sessionEnd: t0.addingTimeInterval(5),
            liveHistory: live,
            sessionFileURL: nil,
            flushDirectory: tmp
        )
        XCTAssertEqual(samples.count, 5)
        XCTAssertEqual(samples[0].temperature, 34.2, accuracy: 0.01)
    }

    func testLoaderMergesLiveHistory() {
        let t0 = Date()
        let live = (0..<20).map { i -> SensorData in
            let ts = t0.addingTimeInterval(Double(i) * 0.1)
            return SensorData(
                timestamp: ts,
                ppg: PPGData(red: 1000, ir: 180_000, green: 800, timestamp: ts),
                accelerometer: AccelerometerData(x: 0, y: 0, z: 16384, timestamp: ts),
                temperature: TemperatureData(celsius: 36.5, timestamp: ts),
                battery: BatteryData(percentage: 90, timestamp: ts),
                heartRate: nil,
                spo2: SpO2Data(percentage: 97, quality: 0.9, timestamp: ts),
                deviceType: .oralable
            )
        }
        // Empty flush dir: use temp
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("night_loader_test_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let samples = NightReportSampleLoader.load(
            sessionStart: t0.addingTimeInterval(-1),
            sessionEnd: t0.addingTimeInterval(5),
            liveHistory: live,
            sessionFileURL: nil,
            flushDirectory: tmp
        )
        XCTAssertEqual(samples.count, 20)
        XCTAssertNotNil(OvernightStateClassifier.analyze(samples))
    }

    func testFlooredOxygenDoesNotScoreRescue() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var samples: [NightReportSample] = []
        for i in 0..<150 {
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.1),
                    ir: i < 100 ? 200_000 : 100_000,
                    accelX: 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 60
                )
            )
        }

        guard let analysis = OvernightStateClassifier.analyze(samples) else {
            XCTFail("Expected analysis")
            return
        }

        XCTAssertFalse(analysis.timeline.contains { $0.state == .rescue })
        XCTAssertEqual(analysis.kpis.rescueCount, 0)
        XCTAssertFalse(analysis.kpis.spo2Mean.isFinite)
        XCTAssertEqual(analysis.kpis.sashb, 0, accuracy: 0.001)
        XCTAssertTrue(analysis.kpis.tonicMin > 0)
    }

    func testRadioGapSplitsABout() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var samples: [NightReportSample] = []
        for i in 0..<100 {
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(Double(i) * 0.1),
                    ir: i < 80 ? 200_000 : 100_000,
                    accelX: 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 97
                )
            )
        }
        for i in 0..<20 {
            samples.append(
                NightReportSample(
                    timestamp: t0.addingTimeInterval(40 + Double(i) * 0.1),
                    ir: 100_000,
                    accelX: 0,
                    accelY: 0,
                    accelZ: 16_384,
                    spo2: 97
                )
            )
        }

        guard let analysis = OvernightStateClassifier.analyze(samples) else {
            XCTFail("Expected analysis")
            return
        }

        let tonic = analysis.bouts.filter { $0.state == .tonic }
        XCTAssertGreaterThan(tonic.count, 1)
        XCTAssertTrue(tonic.allSatisfy { $0.durationS < 30 })
    }
}
