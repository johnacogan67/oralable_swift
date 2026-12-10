//
//  SeenSampleLog.swift
//  OralableApp
//
//  Append-only file of every sample the parser accepted.
//  Written before the history ring, so a later gate cannot drop the night.
//

import Foundation
import OralableCore

/// One CSV under Documents/SeenSamples. Share reads this file in the morning.
final class SeenSampleLog: @unchecked Sendable {

    static let shared = SeenSampleLog()

    static func samplesDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SeenSamples", isDirectory: true)
    }

    static let header = "kind,iso8601_timestamp,frame,red,ir,green,accel_x,accel_y,accel_z,temp_c,battery_percent,battery_mv,packet_gap\n"

    private let queue = DispatchQueue(label: "mam.seen-sample-log")
    private let directory: URL
    private let formatter: ISO8601DateFormatter
    private var handle: FileHandle?
    private var url: URL?
    private var rowCount = 0
    private var lastWriteErrorAt = Date.distantPast

    init(directory: URL? = nil) {
        self.directory = directory ?? Self.samplesDirectory()
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.formatter = fmt
    }

    func appendPPG(samples: [PPGData], frame: UInt32, packetGap: Int) {
        guard !samples.isEmpty else { return }
        queue.async {
            for sample in samples {
                let line = [
                    "ppg",
                    self.formatter.string(from: sample.timestamp),
                    String(frame),
                    String(sample.red),
                    String(sample.ir),
                    String(sample.green),
                    "", "", "", "", "", "",
                    String(packetGap)
                ].joined(separator: ",") + "\n"
                self.write(line)
            }
        }
    }

    func appendAccel(samples: [AccelerometerData], frame: UInt32, packetGap: Int) {
        guard !samples.isEmpty else { return }
        queue.async {
            for sample in samples {
                let line = [
                    "accel",
                    self.formatter.string(from: sample.timestamp),
                    String(frame),
                    "", "", "",
                    String(sample.x),
                    String(sample.y),
                    String(sample.z),
                    "", "", "",
                    String(packetGap)
                ].joined(separator: ",") + "\n"
                self.write(line)
            }
        }
    }

    func appendTemperature(celsius: Double, frame: UInt32, at time: Date) {
        queue.async {
            let line = [
                "temp",
                self.formatter.string(from: time),
                String(frame),
                "", "", "", "", "", "",
                String(format: "%.3f", celsius),
                "", "", ""
            ].joined(separator: ",") + "\n"
            self.write(line)
        }
    }

    func appendBattery(percent: Int, millivolts: Int?, at time: Date) {
        queue.async {
            let line = [
                "battery",
                self.formatter.string(from: time),
                "",
                "", "", "", "", "", "", "",
                String(percent),
                millivolts.map(String.init) ?? "",
                ""
            ].joined(separator: ",") + "\n"
            self.write(line)
        }
    }

    /// Push buffered bytes to disk. Call before share and when the app backgrounds.
    func flush() {
        queue.sync {
            try? handle?.synchronize()
        }
    }

    /// Nil until the first sample of this launch has been written.
    func fileURL() -> URL? {
        queue.sync { url }
    }

    /// How far back Share looks for seen-sample files. A morning export must
    /// include a file closed overnight, and must leave out the previous night.
    static let nightShareLookback: TimeInterval = 24 * 60 * 60

    /// Seen-sample files modified on or after `start`, oldest first.
    /// The open handle is only the file since the last launch.
    static func nightFileURLs(in directory: URL, since start: Date, alsoIncluding open: URL? = nil) -> [URL] {
        let listed = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var matched: [URL] = []
        var seen = Set<String>()
        func consider(_ url: URL) {
            guard url.pathExtension == "csv", url.lastPathComponent.hasPrefix("mam_seen_") else { return }
            guard seen.insert(url.path).inserted else { return }
            let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if let modified, modified < start { return }
            matched.append(url)
        }
        for url in listed {
            consider(url)
        }
        if let open, FileManager.default.fileExists(atPath: open.path) {
            consider(open)
        }
        return matched.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func nightFileURLs(since start: Date) -> [URL] {
        let open = queue.sync { url }
        return Self.nightFileURLs(in: directory, since: start, alsoIncluding: open)
    }

    /// One CSV for Share. A single file is returned in place. After a relaunch,
    /// the earlier files are concatenated in front of the open one.
    func fileForNightShare() -> URL? {
        flush()
        return combinedNightFile(since: Date().addingTimeInterval(-Self.nightShareLookback))
    }

    func combinedNightFile(since start: Date) -> URL? {
        let urls = nightFileURLs(since: start)
        guard !urls.isEmpty else { return nil }
        if urls.count == 1 { return urls[0] }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("mam_seen_night_\(UUID().uuidString).csv")
        do {
            try Self.writeCombined(urls, to: dest)
            return dest
        } catch {
            Logger.shared.warning("[SeenSampleLog] Could not join night files: \(error.localizedDescription)")
            return nil
        }
    }

    /// One header, then every data row from `urls` in order.
    static func writeCombined(_ urls: [URL], to dest: URL) throws {
        if FileManager.default.fileExists(atPath: dest.path) {
            try FileManager.default.removeItem(at: dest)
        }
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let output = try FileHandle(forWritingTo: dest)
        defer { try? output.close() }
        try output.write(contentsOf: Data(header.utf8))
        for url in urls {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var pending = Data()
            var skippedHeader = false
            while true {
                guard let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
                if skippedHeader {
                    try output.write(contentsOf: chunk)
                    continue
                }
                pending.append(chunk)
                guard let newline = pending.firstIndex(of: 10) else { continue }
                let rest = pending.suffix(from: pending.index(after: newline))
                if !rest.isEmpty {
                    try output.write(contentsOf: rest)
                }
                pending.removeAll(keepingCapacity: true)
                skippedHeader = true
            }
        }
    }

    func writtenRowCount() -> Int {
        queue.sync { rowCount }
    }

    // MARK: - File

    private func write(_ line: String) {
        openIfNeeded()
        guard let data = line.data(using: .utf8), let handle else { return }
        do {
            try handle.write(contentsOf: data)
            rowCount += 1
            if rowCount % 1000 == 0 {
                try handle.synchronize()
            }
        } catch {
            let now = Date()
            if now.timeIntervalSince(lastWriteErrorAt) > 60 {
                lastWriteErrorAt = now
                Logger.shared.warning("[SeenSampleLog] Write failed: \(error.localizedDescription)")
            }
        }
    }

    private func openIfNeeded() {
        if handle != nil { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let stamp = fileStamp.string(from: Date())
            let dest = directory.appendingPathComponent("mam_seen_\(stamp).csv")
            FileManager.default.createFile(atPath: dest.path, contents: Data(SeenSampleLog.header.utf8))
            handle = try FileHandle(forWritingTo: dest)
            try handle?.seekToEnd()
            url = dest
            Logger.shared.info("[SeenSampleLog] Writing \(dest.lastPathComponent)")
        } catch {
            Logger.shared.warning("[SeenSampleLog] Open failed: \(error.localizedDescription)")
        }
    }

    private var fileStamp: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        df.dateFormat = "yyyyMMdd_HHmmss"
        return df
    }()
}

/// One PPG row from a seen-sample file, with the nearest accelerometer sample attached.
struct SeenAlignedSample: Sendable {
    var time: Date
    var red: Double
    var ir: Double
    var green: Double
    var ax: Double
    var ay: Double
    var az: Double
    var frame: UInt32?
    var gap: Int?
}

/// Reads every `mam_seen_*.csv` still on disk after a restart.
enum SeenSampleArchive {
    static func loadAlignedSamples() -> [SeenAlignedSample] {
        let dir = SeenSampleLog.samplesDirectory()
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        let files = urls
            .filter { $0.lastPathComponent.hasPrefix("mam_seen_") && $0.pathExtension == "csv" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var ppg: [SeenAlignedSample] = []
        var acc: [(time: Date, x: Double, y: Double, z: Double)] = []
        for url in files {
            parse(url, ppg: &ppg, acc: &acc)
        }
        ppg.sort { $0.time < $1.time }
        acc.sort { $0.time < $1.time }
        guard !acc.isEmpty else { return ppg }
        var j = 0
        for i in ppg.indices {
            let t = ppg[i].time
            while j + 1 < acc.count,
                  abs(acc[j + 1].time.timeIntervalSince(t)) <= abs(acc[j].time.timeIntervalSince(t)) {
                j += 1
            }
            if abs(acc[j].time.timeIntervalSince(t)) <= 0.04 {
                ppg[i].ax = acc[j].x
                ppg[i].ay = acc[j].y
                ppg[i].az = acc[j].z
            }
        }
        return ppg
    }

    private static func parse(
        _ url: URL,
        ppg: inout [SeenAlignedSample],
        acc: inout [(time: Date, x: Double, y: Double, z: Double)]
    ) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.isEmpty }
        guard let header = lines.first else { return }
        let names = header.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        let map = Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, $0) })
        guard let kindIdx = map["kind"], let tsIdx = map["iso8601_timestamp"] else { return }
        let fmtFrac = ISO8601DateFormatter()
        fmtFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]

        func col(_ cols: [String], _ key: String) -> String {
            guard let idx = map[key], idx < cols.count else { return "" }
            return cols[idx]
        }
        func num(_ cols: [String], _ key: String) -> Double {
            Double(col(cols, key)) ?? 0
        }

        for line in lines.dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false).map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard kindIdx < cols.count, tsIdx < cols.count else { continue }
            guard let time = fmtFrac.date(from: cols[tsIdx]) ?? fmt.date(from: cols[tsIdx]) else { continue }
            switch cols[kindIdx].lowercased() {
            case "ppg":
                let frame = UInt32(col(cols, "frame"))
                let gapText = col(cols, "packet_gap")
                ppg.append(SeenAlignedSample(
                    time: time,
                    red: num(cols, "red"),
                    ir: num(cols, "ir"),
                    green: num(cols, "green"),
                    ax: 0,
                    ay: 0,
                    az: 0,
                    frame: frame,
                    gap: gapText.isEmpty ? nil : Int(gapText)
                ))
            case "accel":
                acc.append((time, num(cols, "accel_x"), num(cols, "accel_y"), num(cols, "accel_z")))
            default:
                break
            }
        }
    }
}
