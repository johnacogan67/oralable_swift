//
//  OvernightNightReportBuilder.swift
//  OralableApp
//
//  Shared path for Share PDF + in-app state hypnogram (FIG-CO-025 adaptation).
//

import Foundation

/// Builds overnight analysis from the current / latest recording window.
enum OvernightNightReportBuilder {
    /// Minimum wear for overnight **bands** on the morning card.
    nonisolated static let evaluableWearSeconds: TimeInterval = 1 * 3600
    /// Beacon feasibility night (Ed / Paper A wear QC). Do not treat as “insufficient.”
    nonisolated static let beaconFeasibleWearSeconds: TimeInterval = 4 * 3600
    /// Hypnogram figure / band recalibration (Paper A stretch).
    nonisolated static let figureWearSeconds: TimeInterval = 6 * 3600

    struct SessionWindow: Sendable, Equatable {
        var start: Date
        var end: Date
        var sessionFileURL: URL?
    }

    struct Result: Sendable {
        var window: SessionWindow
        var samples: [NightReportSample]
        var analysis: OvernightNightAnalysis?
        var hourlySegments: [HourlyTemporalisSegment]
        var tfiPercent: Double
        /// Developer script. Not a recorded night.
        var isSimulated: Bool = false

        var wearSeconds: TimeInterval {
            analysis?.kpis.wearS ?? max(0, window.end.timeIntervalSince(window.start))
        }

        var isEvaluable: Bool {
            wearSeconds >= OvernightNightReportBuilder.evaluableWearSeconds
        }

        var isBeaconFeasible: Bool {
            wearSeconds >= OvernightNightReportBuilder.beaconFeasibleWearSeconds
        }

        var isFigureQuality: Bool {
            wearSeconds >= OvernightNightReportBuilder.figureWearSeconds
        }

        var wearHoursText: String {
            String(format: "%.1f h worn", wearSeconds / 3600.0)
        }

        var heartSummaryLine: String {
            OvernightNightReportBuilder.heartSummaryLine(from: samples)
        }
    }

    /// Mean and minimum heart rate, plus the median window RMSSD.
    nonisolated static func heartSummaryLine(from samples: [NightReportSample]) -> String {
        let rates = samples.compactMap { sample -> Double? in
            guard sample.heartRateBpm.isFinite, (40...200).contains(sample.heartRateBpm) else { return nil }
            return sample.heartRateBpm
        }
        let variability = samples.compactMap { sample -> Double? in
            guard sample.hrvMs.isFinite, sample.hrvMs > 0 else { return nil }
            return sample.hrvMs
        }.sorted()
        let rateText: String
        if rates.isEmpty {
            rateText = "Heart rate mean/min: —"
        } else {
            let mean = rates.reduce(0, +) / Double(rates.count)
            let minimum = rates.min() ?? mean
            rateText = String(format: "Heart rate mean/min: %.0f/%.0f BPM", mean, minimum)
        }
        let hrvText: String
        if variability.isEmpty {
            hrvText = "RMSSD: —"
        } else {
            let median = variability[variability.count / 2]
            hrvText = String(format: "RMSSD: %.0f ms", median)
        }
        return "\(rateText)   |   \(hrvText)"
    }

    static func resolveSessionWindow(
        currentSession: RecordingSession?,
        automaticSessionStart: Date?,
        sessions: [RecordingSession],
        liveHistory: [SensorData]
    ) -> SessionWindow {
        let simulated = sessions
            .filter {
                $0.status == .completed
                    && $0.tags.contains(SimulatedWornNight.sessionTag)
                    && $0.dataFilePath != nil
                    && $0.endTime != nil
            }
            .max { ($0.endTime ?? $0.startTime) < ($1.endTime ?? $1.startTime) }
        if let simulated, let end = simulated.endTime, let file = simulated.dataFilePath {
            let liveStartedAfter = currentSession.map { $0.startTime > end } ?? false
            if !liveStartedAfter {
                return SessionWindow(start: simulated.startTime, end: end, sessionFileURL: file)
            }
        }
        var start: Date = {
            if let t = currentSession?.startTime { return t }
            if let t = automaticSessionStart { return t }
            if let last = sessions.max(by: { $0.startTime < $1.startTime }) {
                return last.startTime
            }
            if let first = liveHistory.first?.timestamp { return first }
            return Calendar.current.startOfDay(for: Date())
        }()
        // After a restart there is no live session. A night that crossed midnight
        // would otherwise start at today 00:00 and drop the evening flush.
        if currentSession == nil && automaticSessionStart == nil {
            let lookback = Date().addingTimeInterval(-18 * 3600)
            if start > lookback {
                start = lookback
            }
        }
        let end: Date = {
            if let end = currentSession?.endTime { return end }
            if let last = liveHistory.last?.timestamp { return max(last, Date()) }
            return Date()
        }()
        let file = currentSession?.dataFilePath
            ?? sessions
                .filter { $0.dataFilePath != nil }
                .max(by: { $0.startTime < $1.startTime })?
                .dataFilePath
        return SessionWindow(start: start, end: end, sessionFileURL: file)
    }

    /// Live automatic start is lost on Finish Night (`endSession` clears it) and
    /// replaced on relaunch. Keep the earlier persisted start for the same night.
    static func reportAutomaticStart(live: Date?, persisted: Date?) -> Date? {
        switch (live, persisted) {
        case let (live?, persisted?):
            return min(live, persisted)
        case let (live?, nil):
            return live
        case let (nil, persisted?):
            return persisted
        case (nil, nil):
            return nil
        }
    }

    struct Request: Sendable {
        var window: SessionWindow
        var liveHistory: [SensorData]
        var hourlySegments: [HourlyTemporalisSegment]
        var tfiPercent: Double
        var isSimulated: Bool
    }

    /// Snapshot the managers on the main thread. The parse and classifier run afterwards, off that thread.
    @MainActor
    static func capture(
        recordingSessionManager: RecordingSessionManager,
        automaticSessionStart: Date?,
        liveHistory: [SensorData],
        sessionHistoryStore: SessionHistoryStore,
        tfiPercent: Double
    ) -> Request {
        let current = recordingSessionManager.currentSession
        let sessions = recordingSessionManager.sessions
        let hourly = Array(sessionHistoryStore.segmentByHour.values).sorted { $0.hourIndex < $1.hourIndex }
        let window = resolveSessionWindow(
            currentSession: current,
            automaticSessionStart: automaticSessionStart,
            sessions: sessions,
            liveHistory: liveHistory
        )
        let simulated = sessions.contains { session in
            session.tags.contains(SimulatedWornNight.sessionTag)
                && session.dataFilePath == window.sessionFileURL
        }
        return Request(
            window: window,
            liveHistory: liveHistory,
            hourlySegments: hourly,
            tfiPercent: tfiPercent,
            isSimulated: simulated
        )
    }

    /// One flush-cache read, then classification. Safe to await from the Share button.
    nonisolated static func buildCached(_ request: Request) async -> Result {
        await Task.detached(priority: .userInitiated) {
            let samples = await NightReportSampleLoader.loadUsingCache(
                sessionStart: request.window.start.addingTimeInterval(-2),
                sessionEnd: request.window.end.addingTimeInterval(2),
                liveHistory: request.liveHistory,
                sessionFileURL: request.window.sessionFileURL
            )
            let analysis = OvernightStateClassifier.analyze(samples)
            return Result(
                window: request.window,
                samples: samples,
                analysis: analysis,
                hourlySegments: request.hourlySegments,
                tfiPercent: request.tfiPercent,
                isSimulated: request.isSimulated
            )
        }.value
    }

    nonisolated static func build(
        window: SessionWindow,
        liveHistory: [SensorData],
        hourlySegments: [HourlyTemporalisSegment],
        tfiPercent: Double
    ) -> Result {
        let samples = NightReportSampleLoader.load(
            sessionStart: window.start.addingTimeInterval(-2),
            sessionEnd: window.end.addingTimeInterval(2),
            liveHistory: liveHistory,
            sessionFileURL: window.sessionFileURL
        )
        let analysis = OvernightStateClassifier.analyze(samples)
        return Result(
            window: window,
            samples: samples,
            analysis: analysis,
            hourlySegments: hourlySegments,
            tfiPercent: tfiPercent
        )
    }

    @MainActor
    static func build(
        recordingSessionManager: RecordingSessionManager,
        automaticSessionStart: Date?,
        liveHistory: [SensorData],
        sessionHistoryStore: SessionHistoryStore,
        tfiPercent: Double
    ) -> Result {
        let request = capture(
            recordingSessionManager: recordingSessionManager,
            automaticSessionStart: automaticSessionStart,
            liveHistory: liveHistory,
            sessionHistoryStore: sessionHistoryStore,
            tfiPercent: tfiPercent
        )
        var result = build(
            window: request.window,
            liveHistory: request.liveHistory,
            hourlySegments: request.hourlySegments,
            tfiPercent: request.tfiPercent
        )
        result.isSimulated = request.isSimulated
        return result
    }
}

// MARK: - Provisional bands (OVERNIGHT_NIGHT_REPORT §2)

enum OvernightBandLevel: String, Sendable {
    case low = "Low"
    case moderate = "Moderate"
    case high = "High"
    case insufficient = "Insufficient data"
}

struct OvernightBandChip: Sendable, Equatable, Identifiable {
    var id: String { label }
    var label: String
    var valueText: String
    var level: OvernightBandLevel
}

enum OvernightBandCalculator {
    nonisolated static func chips(from result: OvernightNightReportBuilder.Result) -> [OvernightBandChip] {
        guard result.isEvaluable, let kpis = result.analysis?.kpis else {
            return [
                OvernightBandChip(label: "Jaw load", valueText: "—", level: .insufficient),
                OvernightBandChip(label: "Oxygen burden", valueText: "—", level: .insufficient),
                OvernightBandChip(label: "Rescue pattern", valueText: "—", level: .insufficient)
            ]
        }
        let wearH = max(1e-6, kpis.wearS / 3600.0)
        let tfi = result.tfiPercent > 0 ? result.tfiPercent : 0
        let oxygenUsable = kpis.spo2Mean.isFinite
        let sashbPerH = oxygenUsable ? kpis.sashb / wearH : .nan
        let rescuePerH = oxygenUsable ? Double(kpis.rescueCount) / wearH : .nan

        let tfiLevel: OvernightBandLevel = tfi < 35 ? .low : (tfi <= 65 ? .moderate : .high)
        let sashbLevel: OvernightBandLevel = !oxygenUsable ? .insufficient : (sashbPerH < 50 ? .low : (sashbPerH <= 200 ? .moderate : .high))
        let rescueLevel: OvernightBandLevel = !oxygenUsable ? .insufficient : (rescuePerH < 1 ? .low : (rescuePerH <= 3 ? .moderate : .high))

        return [
            OvernightBandChip(
                label: "Jaw load",
                valueText: String(format: "TFI %.0f", tfi),
                level: tfiLevel
            ),
            OvernightBandChip(
                label: "Oxygen burden",
                valueText: oxygenUsable ? String(format: "%.0f %%·s/h", sashbPerH) : "—",
                level: sashbLevel
            ),
            OvernightBandChip(
                label: "Rescue pattern",
                valueText: oxygenUsable ? String(format: "%.1f /h", rescuePerH) : "—",
                level: rescueLevel
            )
        ]
    }
}
