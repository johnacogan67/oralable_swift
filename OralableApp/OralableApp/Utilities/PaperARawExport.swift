//
//  PaperARawExport.swift
//  OralableApp
//
//  50 Hz EDF+ of raw red, infrared, green, and accelerometer, plus a gap sidecar.
//  Built from memory-flush CSVs and the live ring. Samples stay in arrival order.
//  A missing packet is a sidecar row, not a filled sample.
//

import Foundation
import OralableCore

enum PaperARawExport {

    struct Pack {
        let edf: URL
        let sidecar: URL
    }

    private struct Row {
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

    /// Night share. Nil when this session's flush files plus the live ring hold under one second.
    /// Only files written during `[start, end]` are packed. Older flush files stay on disk
    /// and must not become samples in this EDF.
    static func writeNightPack(tail: [SensorData], from start: Date, through end: Date) async -> Pack? {
        var rows = await FlushCSVCache.shared.rowsFromFilesOverlapping(from: start, through: end).map { sample in
            Row(
                time: sample.time,
                red: sample.red.isFinite ? sample.red : 0,
                ir: sample.ir.isFinite ? sample.ir : 0,
                green: sample.green.isFinite ? sample.green : 0,
                ax: sample.ax.isFinite ? sample.ax : 0,
                ay: sample.ay.isFinite ? sample.ay : 0,
                az: sample.az.isFinite ? sample.az : 0,
                frame: sample.frame,
                gap: sample.gap
            )
        }
        // Flush CSVs survive a restart. If this session's files are short, use seen samples from the same window.
        if rows.count < Int(EDFExportSpec.sampleRateHz) {
            rows.append(contentsOf: SeenSampleArchive.loadAlignedSamples().compactMap { sample -> Row? in
                guard nightWindowContains(sample.time, from: start, through: end) else { return nil }
                return Row(
                    time: sample.time,
                    red: sample.red,
                    ir: sample.ir,
                    green: sample.green,
                    ax: sample.ax,
                    ay: sample.ay,
                    az: sample.az,
                    frame: sample.frame,
                    gap: sample.gap
                )
            })
        }
        rows.append(contentsOf: tail.filter {
            $0.deviceType == .oralable && nightWindowContains($0.timestamp, from: start, through: end)
        }.map { sample in
            Row(
                time: sample.timestamp,
                red: Double(sample.ppg.red),
                ir: Double(sample.ppg.ir),
                green: Double(sample.ppg.green),
                ax: Double(sample.accelerometer.x),
                ay: Double(sample.accelerometer.y),
                az: Double(sample.accelerometer.z),
                frame: sample.ppgFrameCounter,
                gap: sample.ppgPacketGap
            )
        })
        // Keep file order. Do not sort on the parsed flush clock.
        rows = dedupe(rows)
        guard rows.count >= Int(EDFExportSpec.sampleRateHz) else { return nil }

        let stamp = fileStamp(rows[0].time)
        let dir = FileManager.default.temporaryDirectory
        let edf = dir.appendingPathComponent("MAM_PAPERA_\(stamp).edf")
        let sidecar = dir.appendingPathComponent("MAM_PAPERA_\(stamp).gaps.csv")
        do {
            try write(rows: rows, edf: edf, sidecar: sidecar)
            return Pack(edf: edf, sidecar: sidecar)
        } catch {
            Logger.shared.warning("[PaperARawExport] \(error.localizedDescription)")
            return nil
        }
    }

    /// Test and direct write. Needs at least one second of rows.
    static func write(rows times: [(time: Date, red: Double, ir: Double, green: Double, ax: Double, ay: Double, az: Double, frame: UInt32?, gap: Int?)], edf: URL, sidecar: URL) throws {
        let rows = times.map {
            Row(time: $0.time, red: $0.red, ir: $0.ir, green: $0.green, ax: $0.ax, ay: $0.ay, az: $0.az, frame: $0.frame, gap: $0.gap)
        }
        try write(rows: rows, edf: edf, sidecar: sidecar)
    }

    private static func write(rows: [Row], edf: URL, sidecar: URL) throws {
        guard rows.count >= Int(EDFExportSpec.sampleRateHz) else {
            throw EDFWriterError.durationTooShort
        }
        let channels = [
            EDFChannel(label: EDFExportSpec.channelRed, unit: "counts", samples: rows.map(\.red)),
            EDFChannel(label: EDFExportSpec.channelIR, unit: "counts", samples: rows.map(\.ir)),
            EDFChannel(label: EDFExportSpec.channelGreen, unit: "counts", samples: rows.map(\.green)),
            EDFChannel(label: EDFExportSpec.channelAccX, unit: "raw", samples: rows.map(\.ax)),
            EDFChannel(label: EDFExportSpec.channelAccY, unit: "raw", samples: rows.map(\.ay)),
            EDFChannel(label: EDFExportSpec.channelAccZ, unit: "raw", samples: rows.map(\.az))
        ]
        var notes: [EDFAnnotation] = []
        for (index, row) in rows.enumerated() {
            guard let gap = row.gap, gap != 0 else { continue }
            notes.append(EDFAnnotation(
                onsetSeconds: Double(index) / EDFExportSpec.sampleRateHz,
                text: gap > 0 ? "ppg_gap \(gap)" : "ppg_counter_reset"
            ))
        }
        try EDFWriter.write(
            channels: channels,
            annotations: notes,
            to: edf,
            startDate: rows[0].time,
            patientId: "X X X X",
            recordingId: "PaperA raw 50Hz",
            transducer: "MAM temporalis",
            requireEMG: false
        )
        try writeSidecar(rows: rows, to: sidecar)
    }

    private static func writeSidecar(rows: [Row], to url: URL) throws {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var lines = ["iso8601_timestamp,sample_index,ppg_frame_counter,ppg_packet_gap"]
        for (index, row) in rows.enumerated() {
            guard let gap = row.gap, gap != 0 else { continue }
            let frame = row.frame.map(String.init) ?? ""
            lines.append("\(fmt.string(from: row.time)),\(index),\(frame),\(gap)")
        }
        guard let data = lines.joined(separator: "\n").data(using: .utf8) else {
            throw EDFWriterError.writeFailed("Gap sidecar encoding failed")
        }
        try data.write(to: url, options: .atomic)
    }

    /// Same pad the morning PDF uses around the session window.
    static func nightWindowContains(_ time: Date, from start: Date, through end: Date) -> Bool {
        time >= start.addingTimeInterval(-2) && time <= end.addingTimeInterval(2)
    }

    private static func dedupe(_ rows: [Row]) -> [Row] {
        var out: [Row] = []
        out.reserveCapacity(rows.count)
        var last: Date?
        for row in rows {
            if let last {
                let delta = row.time.timeIntervalSince(last)
                // Only collapse a forward duplicate. A later row with an earlier
                // clock is the live tail, not a second copy of the previous sample.
                if delta >= 0, delta < 0.005 { continue }
            }
            out.append(row)
            last = row.time
        }
        return out
    }

    private static func fileStamp(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        df.dateFormat = "yyyyMMdd_HHmmss"
        return df.string(from: date)
    }
}
