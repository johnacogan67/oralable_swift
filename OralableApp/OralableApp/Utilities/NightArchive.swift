//
//  NightArchive.swift
//  OralableApp
//
//  The live ring keeps about three minutes. The rest sits in Application Support
//  flush files, which History and the share sheet did not read. This writes one
//  row per second into Documents so Mail, WhatsApp, and History can use it.
//

import Foundation
import OralableCore

enum NightArchive {

    /// Flush files stay on disk. The history CSV is the latest night, not every earlier night.
    static let latestNightSpan: TimeInterval = 18 * 3600
    /// The file name is the write time. The ring inside it is about 200 seconds.
    static let flushBatchLookback: TimeInterval = 210

    /// Documents CSV in the History column layout. One row per second.
    /// Returns nil when there is nothing to write and no earlier file.
    @discardableResult
    static func writeHistoryCSV(tail: [SensorData] = [], force: Bool = false) -> URL? {
        let sources = sourceURLs()
        let dest = destinationURL()
        let hasTail = !tail.isEmpty
        if !force, !hasTail, let destDate = modified(dest), let newest = sources.compactMap(modified).max(), destDate >= newest {
            if !archivePredatesSelectedFlushes(archive: dest, flushFiles: sources) {
                return dest
            }
        }
        guard !sources.isEmpty || hasTail else {
            return FileManager.default.fileExists(atPath: dest.path) ? dest : nil
        }

        let temp = dest.appendingPathComponentSibling(".writing")
        do {
            if FileManager.default.fileExists(atPath: temp.path) {
                try FileManager.default.removeItem(at: temp)
            }
            FileManager.default.createFile(atPath: temp.path, contents: nil)
            let handle = try FileHandle(forWritingTo: temp)
            let header = "Timestamp,Device_Type,EMG,PPG_IR,Raw_Ambient_IR,PPG_Red,PPG_Green,Accel_X,Accel_Y,Accel_Z,Temperature,Battery,Heart_Rate\n"
            handle.write(Data(header.utf8))

            var lastSecond = ""
            var rows = 0
            for url in sources {
                rows += writeFlushFile(url, to: handle, lastSecond: &lastSecond)
            }
            rows += writeTail(tail, to: handle, lastSecond: &lastSecond)
            try handle.close()

            guard rows > 0 else {
                try? FileManager.default.removeItem(at: temp)
                return FileManager.default.fileExists(atPath: dest.path) ? dest : nil
            }
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: temp, to: dest)
            Logger.shared.info("[NightArchive] Wrote \(rows) one-second rows → \(dest.lastPathComponent)")
            return dest
        } catch {
            try? FileManager.default.removeItem(at: temp)
            Logger.shared.warning("[NightArchive] Write failed: \(error.localizedDescription)")
            return FileManager.default.fileExists(atPath: dest.path) ? dest : nil
        }
    }

    // MARK: - Sources

    private static func sourceURLs() -> [URL] {
        let dir = ApplicationSupportPaths.memoryFlushDirectory
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let processor = urls
            .filter { $0.lastPathComponent.hasPrefix("oralable_processor_flush_") && $0.pathExtension == "csv" }
        if !processor.isEmpty { return selectLatestNightFiles(processor) }
        let unified = urls
            .filter { $0.lastPathComponent.hasPrefix("oralable_unified_flush_") && $0.pathExtension == "csv" }
        return selectLatestNightFiles(unified)
    }

    /// Keep flush files written within `latestNightSpan` of the newest file, plus one ring of lookback.
    static func selectLatestNightFiles(
        _ urls: [URL],
        span: TimeInterval = latestNightSpan,
        lookback: TimeInterval = flushBatchLookback
    ) -> [URL] {
        let stamped = urls.compactMap { url -> (URL, Date)? in
            guard let written = flushWrittenAt(url) else { return nil }
            return (url, written)
        }
        guard let newest = stamped.map(\.1).max() else { return [] }
        let earliest = newest.addingTimeInterval(-(span + lookback))
        return stamped
            .filter { $0.1 >= earliest }
            .sorted { $0.0.lastPathComponent < $1.0.lastPathComponent }
            .map(\.0)
    }

    static func flushWrittenAt(_ url: URL) -> Date? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard let marker = stem.range(of: "flush_") else { return nil }
        guard let unix = TimeInterval(String(stem[marker.upperBound...])), unix > 1_000_000_000 else { return nil }
        return Date(timeIntervalSince1970: unix)
    }

    /// True when the Documents CSV still starts on a night the selected flush files do not cover.
    static func archivePredatesSelectedFlushes(archive: URL, flushFiles: [URL]) -> Bool {
        guard let earliest = flushFiles.compactMap(flushWrittenAt).min() else { return false }
        guard let first = firstDataTimestamp(archive) else { return false }
        return first < earliest.addingTimeInterval(-(flushBatchLookback + 5))
    }

    private static func firstDataTimestamp(_ url: URL) -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4_096),
              let text = String(data: data, encoding: .utf8) else { return nil }
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard lines.next() != nil, let row = lines.next() else { return nil }
        let timestamp = row.split(separator: ",", omittingEmptySubsequences: false).first ?? ""
        return FlushTimestamp.parse(timestamp)
    }

    private static func destinationURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let userID = UserDefaults.standard.string(forKey: "userID") ?? ""
        let prefix = userID.isEmpty ? "guest" : String(userID.prefix(8))
        return docs.appendingPathComponent("mam_data_\(prefix)_night.csv")
    }

    private static func modified(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    // MARK: - Rows

    private static func writeFlushFile(_ url: URL, to handle: FileHandle, lastSecond: inout String) -> Int {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard let headerLine = lines.next() else { return 0 }
        let header = headerLine.split(separator: ",", omittingEmptySubsequences: false).map { String($0).trimmingCharacters(in: .whitespaces) }
        func idx(_ name: String) -> Int? { header.firstIndex(of: name) }
        guard let timeIdx = idx("iso8601_timestamp"), let irIdx = idx("ir") else { return 0 }
        let redIdx = idx("red")
        let greenIdx = idx("green")
        let ambientIdx = idx("ambient_ir_raw")
        let deviceIdx = idx("device_type")
        let ax = idx("accel_x")
        let ay = idx("accel_y")
        let az = idx("accel_z")
        let tempIdx = idx("temp_celsius")
        let battIdx = idx("battery_percent")
        let hrIdx = idx("heart_rate_bpm")

        var rows = 0
        while let line = lines.next() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard timeIdx < cols.count, irIdx < cols.count else { continue }
            let second = wholeSecondTimestamp(cols[timeIdx])
            guard second != lastSecond else { continue }
            lastSecond = second
            let deviceRaw = deviceIdx.flatMap { $0 < cols.count ? cols[$0] : nil } ?? "Oralable"
            let ir = cols[irIdx]
            let (deviceName, emg, ppgIR) = shareDevice(deviceRaw, ir: ir)
            let red = value(cols, redIdx)
            let green = value(cols, greenIdx)
            let ambient = ambientIdx.flatMap { $0 < cols.count ? cols[$0] : nil }.flatMap { $0.isEmpty ? nil : $0 } ?? ir
            let row = [
                second,
                deviceName,
                emg,
                ppgIR,
                ambient,
                red,
                green,
                value(cols, ax),
                value(cols, ay),
                value(cols, az),
                value(cols, tempIdx),
                value(cols, battIdx, fallback: "0"),
                value(cols, hrIdx, fallback: "0")
            ].joined(separator: ",")
            handle.write(Data((row + "\n").utf8))
            rows += 1
        }
        return rows
    }

    private static func writeTail(_ tail: [SensorData], to handle: FileHandle, lastSecond: inout String) -> Int {
        guard !tail.isEmpty else { return 0 }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var rows = 0
        for sample in tail {
            let second = wholeSecondTimestamp(fmt.string(from: sample.timestamp))
            guard second != lastSecond else { continue }
            lastSecond = second
            let isANR = sample.deviceType == .anr
            let ir = "\(sample.ppg.ir)"
            let row = [
                second,
                isANR ? "ANR M40" : "MAM",
                isANR ? ir : "0",
                isANR ? "0" : ir,
                ir,
                "\(sample.ppg.red)",
                "\(sample.ppg.green)",
                "\(sample.accelerometer.x)",
                "\(sample.accelerometer.y)",
                "\(sample.accelerometer.z)",
                String(format: "%.3f", sample.temperature.celsius),
                "\(sample.battery.percentage)",
                sample.heartRate.map { String(format: "%.0f", $0.bpm) } ?? "0"
            ].joined(separator: ",")
            handle.write(Data((row + "\n").utf8))
            rows += 1
        }
        return rows
    }

    private static func shareDevice(_ raw: String, ir: String) -> (String, String, String) {
        if raw.lowercased().contains("anr") {
            return ("ANR M40", ir, "0")
        }
        return ("MAM", "0", ir)
    }

    private static func value(_ cols: [String], _ index: Int?, fallback: String = "0") -> String {
        guard let index, index < cols.count else { return fallback }
        let text = cols[index].trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? fallback : text
    }

    /// `2026-11-25T02:11:24.123Z` → `2026-11-25T02:11:24Z`, keeping the zone.
    private static func wholeSecondTimestamp(_ timestamp: String) -> String {
        guard let dot = timestamp.firstIndex(of: ".") else { return timestamp }
        let head = timestamp[..<dot]
        let rest = timestamp[timestamp.index(after: dot)...]
        if let zone = rest.firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            return String(head) + String(rest[zone...])
        }
        return String(head) + "Z"
    }
}

private extension URL {
    func appendingPathComponentSibling(_ suffix: String) -> URL {
        deletingLastPathComponent().appendingPathComponent(lastPathComponent + suffix)
    }
}
