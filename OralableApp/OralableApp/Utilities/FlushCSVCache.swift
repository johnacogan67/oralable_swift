//
//  FlushCSVCache.swift
//  OralableApp
//
//  One parse of the oralable_processor_flush_*.csv files for Share and the EDF.
//  The ISO8601 formatter, called once per row on the main thread, was the multi-minute hang.
//

import Foundation

struct FlushCSVRow: Sendable {
    var time: Date
    var red: Double
    var ir: Double
    var green: Double
    var ax: Double
    var ay: Double
    var az: Double
    var spo2: Double
    var heartRate: Double
    var hrv: Double
    var temperature: Double
    var frame: UInt32?
    var gap: Int?
}

enum FlushTimestamp {
    /// `2026-12-08T21:27:05.509Z` or `2026-12-08T21:27:05.509+11:00`. No formatter.
    /// The numeric zone is applied. Treating the clock digits as UTC drops the night
    /// from the morning report for anyone not on UTC.
    static func parse(_ text: Substring) -> Date? {
        let bytes = Array(text.utf8)
        guard bytes.count >= 19 else { return nil }
        func number(_ index: Int, _ count: Int) -> Int? {
            var value = 0
            for offset in 0..<count {
                let digit = Int(bytes[index + offset]) - 48
                if digit < 0 || digit > 9 { return nil }
                value = value * 10 + digit
            }
            return value
        }
        guard bytes[4] == 45, bytes[7] == 45, bytes[10] == 84, bytes[13] == 58, bytes[16] == 58 else {
            return nil
        }
        guard let year = number(0, 4),
              let month = number(5, 2),
              let day = number(8, 2),
              let hour = number(11, 2),
              let minute = number(14, 2),
              let second = number(17, 2) else {
            return nil
        }
        var index = 19
        var millis = 0
        if index < bytes.count, bytes[index] == 46 {
            index += 1
            var digits = 0
            while index < bytes.count, digits < 3, let digit = number(index, 1) {
                millis = millis * 10 + digit
                digits += 1
                index += 1
            }
            while digits < 3 {
                millis *= 10
                digits += 1
            }
            while index < bytes.count, bytes[index] >= 48, bytes[index] <= 57 {
                index += 1
            }
        }
        let offset = zoneOffsetSeconds(bytes, index: index)
        guard let offset else { return nil }
        return Date(timeIntervalSince1970: unixSeconds(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second, millis: millis
        ) - Double(offset))
    }

    /// Seconds to subtract from the civil clock. `Z` is 0. `+11:00` is 39600.
    /// Nil when the suffix is not a zone.
    private static func zoneOffsetSeconds(_ bytes: [UInt8], index: Int) -> Int? {
        func number(_ start: Int, _ count: Int) -> Int? {
            var value = 0
            for offset in 0..<count {
                let digit = Int(bytes[start + offset]) - 48
                if digit < 0 || digit > 9 { return nil }
                value = value * 10 + digit
            }
            return value
        }
        if index >= bytes.count { return 0 }
        let mark = bytes[index]
        if mark == 90 || mark == 122 { return 0 }
        guard mark == 43 || mark == 45 else { return nil }
        let sign = mark == 43 ? 1 : -1
        var cursor = index + 1
        guard cursor + 1 < bytes.count, let hours = number(cursor, 2), hours <= 14 else { return nil }
        cursor += 2
        if cursor < bytes.count, bytes[cursor] == 58 { cursor += 1 }
        var minutes = 0
        if cursor < bytes.count, bytes[cursor] >= 48, bytes[cursor] <= 57 {
            guard cursor + 1 < bytes.count, let parsed = number(cursor, 2), parsed < 60 else { return nil }
            minutes = parsed
        }
        return sign * (hours * 3600 + minutes * 60)
    }

    /// Howard Hinnant civil-to-days, then seconds since 1970-01-01 UTC.
    private static func unixSeconds(
        year: Int, month: Int, day: Int,
        hour: Int, minute: Int, second: Int, millis: Int
    ) -> TimeInterval {
        var y = year
        let m = month
        y -= m <= 2 ? 1 : 0
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146097 + doe - 719468
        return Double(days) * 86400
            + Double(hour) * 3600
            + Double(minute) * 60
            + Double(second)
            + Double(millis) / 1000
    }
}

actor FlushCSVCache {
    static let shared = FlushCSVCache()

    private var fingerprint = ""
    private var rows: [FlushCSVRow] = []
    private var inflightKey = ""
    private var inflight: Task<[FlushCSVRow], Never>?

    func warm() async {
        _ = await ensureLoaded()
    }

    func allRows() async -> [FlushCSVRow] {
        await ensureLoaded()
    }

    func rows(from start: Date, through end: Date) async -> [FlushCSVRow] {
        let all = await ensureLoaded()
        guard !all.isEmpty else { return [] }
        let lower = lowerBound(all, start)
        let upper = upperBound(all, end)
        guard lower < upper else { return [] }
        return Array(all[lower..<upper])
    }

    /// Test hook. Does not touch the on-disk cache.
    static func parse(text: String) -> [FlushCSVRow] {
        parseLines(text.split(whereSeparator: \.isNewline))
    }

    private func ensureLoaded() async -> [FlushCSVRow] {
        let key = Self.fingerprint()
        if key == fingerprint { return rows }
        if let inflight, inflightKey == key {
            return await inflight.value
        }
        inflightKey = key
        let job = Task.detached(priority: .userInitiated) {
            Self.readDirectory()
        }
        inflight = job
        let parsed = await job.value
        if inflightKey == key {
            rows = parsed
            fingerprint = key
            inflight = nil
        }
        return parsed
    }

    private static func fingerprint() -> String {
        let dir = ApplicationSupportPaths.memoryFlushDirectory
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.lastPathComponent.hasPrefix("oralable_processor_flush_") && $0.pathExtension == "csv" }
            .map { url in
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return "\(url.lastPathComponent):\(size)"
            }
            .sorted()
            .joined(separator: "|")
    }

    private static func readDirectory() -> [FlushCSVRow] {
        let dir = ApplicationSupportPaths.memoryFlushDirectory
        let urls = ((try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("oralable_processor_flush_") && $0.pathExtension == "csv" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var rows: [FlushCSVRow] = []
        for url in urls {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            rows.append(contentsOf: parseLines(text.split(whereSeparator: \.isNewline)))
        }
        rows.sort { $0.time < $1.time }
        return dedupe(rows)
    }

    private static func parseLines(_ lines: [Substring]) -> [FlushCSVRow] {
        guard let header = lines.first else { return [] }
        let names = header.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        let map = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        guard let tsIdx = map["iso8601_timestamp"], let irIdx = map["ir"] else { return [] }
        let typeIdx = map["device_type"]
        let redIdx = map["red"]
        let greenIdx = map["green"]
        let axIdx = map["accel_x"]
        let ayIdx = map["accel_y"]
        let azIdx = map["accel_z"]
        let spo2Idx = map["spo2_percent"]
        let hrIdx = map["heart_rate_bpm"]
        let hrvIdx = map["hrv_ms"]
        let tempIdx = map["temp_celsius"] ?? map["temp_c"] ?? map["temperature"]
        let frameIdx = map["ppg_frame_counter"]
        let gapIdx = map["ppg_packet_gap"]

        var out: [FlushCSVRow] = []
        out.reserveCapacity(max(0, lines.count - 1))
        for line in lines.dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            if let typeIdx, typeIdx < cols.count {
                let kind = cols[typeIdx].trimmingCharacters(in: .whitespaces).lowercased()
                if kind != "oralable" { continue }
            }
            guard tsIdx < cols.count, let time = FlushTimestamp.parse(cols[tsIdx]) else { continue }
            func num(_ idx: Int?) -> Double {
                guard let idx, idx < cols.count else { return .nan }
                return Double(cols[idx]) ?? .nan
            }
            let temp = num(tempIdx)
            out.append(FlushCSVRow(
                time: time,
                red: num(redIdx),
                ir: num(irIdx),
                green: num(greenIdx),
                ax: num(axIdx),
                ay: num(ayIdx),
                az: num(azIdx),
                spo2: num(spo2Idx),
                heartRate: num(hrIdx),
                hrv: num(hrvIdx),
                temperature: (temp.isFinite && temp > 0) ? temp : .nan,
                frame: frameIdx.flatMap { idx in idx < cols.count ? UInt32(cols[idx]) : nil },
                gap: gapIdx.flatMap { idx in
                    idx < cols.count && !cols[idx].isEmpty ? Int(cols[idx]) : nil
                }
            ))
        }
        return out
    }

    private static func dedupe(_ rows: [FlushCSVRow]) -> [FlushCSVRow] {
        var out: [FlushCSVRow] = []
        out.reserveCapacity(rows.count)
        var last = -Double.greatestFiniteMagnitude
        for row in rows {
            let t = row.time.timeIntervalSince1970
            if t - last < 0.005 { continue }
            out.append(row)
            last = t
        }
        return out
    }

    private func lowerBound(_ rows: [FlushCSVRow], _ time: Date) -> Int {
        var lo = 0
        var hi = rows.count
        let t = time.timeIntervalSince1970
        while lo < hi {
            let mid = (lo + hi) / 2
            if rows[mid].time.timeIntervalSince1970 < t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func upperBound(_ rows: [FlushCSVRow], _ time: Date) -> Int {
        var lo = 0
        var hi = rows.count
        let t = time.timeIntervalSince1970
        while lo < hi {
            let mid = (lo + hi) / 2
            if rows[mid].time.timeIntervalSince1970 <= t { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }
}
