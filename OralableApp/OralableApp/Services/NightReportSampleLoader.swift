//
//  NightReportSampleLoader.swift
//  OralableApp
//
//  Rebuilds a session sample stream from memory-flush CSVs + RAM history + session file
//  for overnight night-report classification (SensorDataProcessor keeps only ~10k RAM rows).
//

import Foundation
import OralableCore

enum NightReportSampleLoader {

    /// Load samples overlapping `[sessionStart, sessionEnd]` from flush CSVs, live history, and optional session CSV.
    static func load(
        sessionStart: Date,
        sessionEnd: Date,
        liveHistory: [SensorData],
        sessionFileURL: URL? = nil,
        flushDirectory: URL = ApplicationSupportPaths.memoryFlushDirectory
    ) -> [NightReportSample] {
        var samples: [NightReportSample] = []

        // 1) Memory flush CSVs (ResearchRawDataExport format)
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: flushDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in urls where url.pathExtension.lowercased() == "csv" {
                samples.append(contentsOf: parseResearchCSV(at: url, start: sessionStart, end: sessionEnd))
            }
        }

        // 1b) Seen-sample files. Used when the flush CSVs are missing after a restart.
        if samples.count < 10 {
            let seenStart = sessionStart
            let seenEnd = sessionEnd
            for row in SeenSampleArchive.loadAlignedSamples() where row.time >= seenStart && row.time <= seenEnd {
                samples.append(
                    NightReportSample(
                        timestamp: row.time,
                        ir: row.ir,
                        accelX: row.ax,
                        accelY: row.ay,
                        accelZ: row.az,
                        spo2: .nan,
                        temperature: .nan,
                        heartRateBpm: .nan,
                        hrvMs: .nan
                    )
                )
            }
        }

        // 2) Live RAM history
        for s in liveHistory where s.timestamp >= sessionStart && s.timestamp <= sessionEnd {
            samples.append(NightReportSample(sensor: s))
        }

        // 3) Session data file fallback
        if let sessionFileURL {
            samples.append(contentsOf: parseResearchCSV(at: sessionFileURL, start: sessionStart, end: sessionEnd))
            // Also try ShareView-style session CSVs with looser column names
            if samples.isEmpty {
                samples.append(contentsOf: parseLooseSessionCSV(at: sessionFileURL, start: sessionStart, end: sessionEnd))
            }
        }

        samples.sort { $0.timestamp < $1.timestamp }
        return dedupe(samples)
    }

    /// Flush files come from the shared cache. Live tail and the session file are still applied here.
    static func loadUsingCache(
        sessionStart: Date,
        sessionEnd: Date,
        liveHistory: [SensorData],
        sessionFileURL: URL? = nil
    ) async -> [NightReportSample] {
        var samples = await FlushCSVCache.shared.rows(from: sessionStart, through: sessionEnd).map(nightSample(from:))
        if samples.count < 10 {
            for row in SeenSampleArchive.loadAlignedSamples() where row.time >= sessionStart && row.time <= sessionEnd {
                samples.append(
                    NightReportSample(
                        timestamp: row.time,
                        ir: row.ir,
                        accelX: row.ax,
                        accelY: row.ay,
                        accelZ: row.az,
                        spo2: .nan,
                        temperature: .nan,
                        heartRateBpm: .nan,
                        hrvMs: .nan
                    )
                )
            }
        }
        for sample in liveHistory where sample.timestamp >= sessionStart && sample.timestamp <= sessionEnd {
            samples.append(NightReportSample(sensor: sample))
        }
        if let sessionFileURL {
            samples.append(contentsOf: parseResearchCSV(at: sessionFileURL, start: sessionStart, end: sessionEnd))
            if samples.isEmpty {
                samples.append(contentsOf: parseLooseSessionCSV(at: sessionFileURL, start: sessionStart, end: sessionEnd))
            }
        }
        samples.sort { $0.timestamp < $1.timestamp }
        return dedupe(samples)
    }

    private static func nightSample(from row: FlushCSVRow) -> NightReportSample {
        NightReportSample(
            timestamp: row.time,
            ir: row.ir.isFinite ? row.ir : 0,
            accelX: row.ax.isFinite ? row.ax : 0,
            accelY: row.ay.isFinite ? row.ay : 0,
            accelZ: row.az.isFinite ? row.az : 0,
            spo2: row.spo2,
            temperature: row.temperature,
            heartRateBpm: row.heartRate,
            hrvMs: row.hrv
        )
    }

    // MARK: - Parsers

    static func parseResearchCSV(at url: URL, start: Date, end: Date) -> [NightReportSample] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parseResearchCSV(content: content, start: start, end: end)
    }

    /// Public for unit tests — ResearchRawDataExport header.
    static func parseResearchCSV(content: String, start: Date, end: Date) -> [NightReportSample] {
        let lines = content.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        guard lines.count > 1 else { return [] }
        let header = lines[0].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let map = Dictionary(uniqueKeysWithValues: header.enumerated().map { ($1, $0) })

        guard let tsIdx = map["iso8601_timestamp"] ?? map["timestamp"],
              let irIdx = map["ir"] ?? map["ambient_ir_raw"] else {
            return []
        }
        let axIdx = map["accel_x"]
        let ayIdx = map["accel_y"]
        let azIdx = map["accel_z"]
        let spo2Idx = map["spo2_percent"]
        let hrIdx = map["heart_rate_bpm"]
        let hrvIdx = map["hrv_ms"]
        let tempIdx = map["temp_c"]
            ?? map["temp_celsius"]
            ?? map["temperature"]
            ?? map["temp"]
            ?? map["temperature_c"]

        var out: [NightReportSample] = []
        out.reserveCapacity(lines.count - 1)
        for line in lines.dropFirst() {
            let cols = splitCSV(line)
            guard tsIdx < cols.count, irIdx < cols.count else { continue }
            guard let ts = FlushTimestamp.parse(Substring(cols[tsIdx])) else { continue }
            if ts < start || ts > end { continue }
            let ir = Double(cols[irIdx]) ?? 0
            let ax = axIdx.flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? 0
            let ay = ayIdx.flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? 0
            let az = azIdx.flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? 0
            let spo2 = spo2Idx.flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? .nan
            let hr = hrIdx.flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? .nan
            let hrv = hrvIdx.flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? .nan
            let tempRaw = tempIdx.flatMap { $0 < cols.count ? Double(cols[$0]) : nil }
            let temperature = (tempRaw?.isFinite == true && (tempRaw ?? 0) > 0) ? tempRaw! : Double.nan
            out.append(
                NightReportSample(
                    timestamp: ts,
                    ir: ir,
                    accelX: ax,
                    accelY: ay,
                    accelZ: az,
                    spo2: spo2,
                    temperature: temperature,
                    heartRateBpm: hr,
                    hrvMs: hrv
                )
            )
        }
        return out
    }

    private static func parseLooseSessionCSV(at url: URL, start: Date, end: Date) -> [NightReportSample] {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let lines = content.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        guard lines.count > 1 else { return [] }
        let header = lines[0].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        let map = Dictionary(uniqueKeysWithValues: header.enumerated().map { ($1, $0) })
        let tsKey = ["iso8601_timestamp", "timestamp", "time", "datetime"].first { map[$0] != nil }
        let irKey = ["ir", "ppg_ir", "infrared", "ambient_ir_raw"].first { map[$0] != nil }
        guard let tsKey, let irKey, let tsIdx = map[tsKey], let irIdx = map[irKey] else { return [] }

        var out: [NightReportSample] = []
        for line in lines.dropFirst() {
            let cols = splitCSV(line)
            guard tsIdx < cols.count, irIdx < cols.count else { continue }
            guard let ts = FlushTimestamp.parse(Substring(cols[tsIdx])) else { continue }
            if ts < start || ts > end { continue }
            let tempRaw = map["temp_c"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil }
                ?? map["temp_celsius"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil }
                ?? map["temperature"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil }
                ?? map["temp"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil }
            let temperature = (tempRaw?.isFinite == true && (tempRaw ?? 0) > 0) ? tempRaw! : Double.nan
            out.append(
                NightReportSample(
                    timestamp: ts,
                    ir: Double(cols[irIdx]) ?? 0,
                    accelX: map["accel_x"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? 0,
                    accelY: map["accel_y"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? 0,
                    accelZ: map["accel_z"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? 0,
                    spo2: map["spo2_percent"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil }
                        ?? map["spo2"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil }
                        ?? .nan,
                    temperature: temperature,
                    heartRateBpm: map["heart_rate_bpm"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? .nan,
                    hrvMs: map["hrv_ms"].flatMap { $0 < cols.count ? Double(cols[$0]) : nil } ?? .nan
                )
            )
        }
        return out
    }

    private static func splitCSV(_ line: String) -> [String] {
        // Research export is simple CSV without embedded commas in fields.
        line.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func dedupe(_ samples: [NightReportSample]) -> [NightReportSample] {
        guard !samples.isEmpty else { return [] }
        var out: [NightReportSample] = []
        out.reserveCapacity(samples.count)
        var lastT: TimeInterval = -1
        for s in samples {
            let t = s.timestamp.timeIntervalSince1970
            if lastT >= 0, abs(t - lastT) < 0.005 { continue }
            out.append(s)
            lastT = t
        }
        return out
    }
}
