//
//  BeaconNightCheckIn.swift
//  OralableApp
//
//  Morning sliders for a Beacon night. Saved on the session and as metadata.json.
//

import Foundation

struct BeaconMorningCheckIn: Codable, Equatable, Sendable {
    var jawSoreness: Double
    var morningHeadache: Double
    var sleepRestfulness: Double
    var savedAt: Date
}

struct BeaconNightMetadataFile: Codable, Equatable, Sendable {
    var kind: String
    var sessionStart: Date?
    var jawSoreness: Double
    var morningHeadache: Double
    var sleepRestfulness: Double
    var savedAt: Date
    var podName: String?

    init(checkIn: BeaconMorningCheckIn, sessionStart: Date?, podName: String? = nil) {
        kind = "BeaconMorningCheckIn"
        self.sessionStart = sessionStart
        jawSoreness = checkIn.jawSoreness
        morningHeadache = checkIn.morningHeadache
        sleepRestfulness = checkIn.sleepRestfulness
        savedAt = checkIn.savedAt
        self.podName = podName
    }

    var checkIn: BeaconMorningCheckIn {
        BeaconMorningCheckIn(
            jawSoreness: jawSoreness,
            morningHeadache: morningHeadache,
            sleepRestfulness: sleepRestfulness,
            savedAt: savedAt
        )
    }

    /// These sliders belong on a report whose night is `[start, end]`.
    /// A later export must not reprint an earlier morning.
    func matches(nightStart: Date, nightEnd: Date) -> Bool {
        let latestSave = nightEnd.addingTimeInterval(BeaconNightFiles.checkInGraceAfterEnd)
        guard savedAt >= nightStart, savedAt <= latestSave else { return false }
        if let sessionStart {
            if sessionStart > nightEnd { return false }
            if sessionStart < nightStart.addingTimeInterval(-BeaconNightFiles.checkInSessionLead) {
                return false
            }
        }
        return true
    }
}

enum BeaconNightFiles {
    /// Sliders saved after the clip came off still belong to that night.
    static let checkInGraceAfterEnd: TimeInterval = 12 * 3600
    /// The recorded session can start before the report window when the window was tightened.
    static let checkInSessionLead: TimeInterval = 12 * 3600

    struct Match {
        var checkIn: BeaconMorningCheckIn
        var fileURL: URL
    }

    static func directory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BeaconNights", isDirectory: true)
    }

    @discardableResult
    static func save(
        _ checkIn: BeaconMorningCheckIn,
        sessionStart: Date?,
        podName: String? = nil,
        directory: URL? = nil
    ) throws -> URL {
        let dir = directory ?? self.directory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = fileStamp(checkIn.savedAt)
        let url = dir.appendingPathComponent("BeaconNight_\(stamp)_metadata.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(BeaconNightMetadataFile(checkIn: checkIn, sessionStart: sessionStart, podName: podName))
        try data.write(to: url, options: .atomic)
        return url
    }

    static func latestFileURL(in directory: URL? = nil) -> URL? {
        let dir = directory ?? self.directory()
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls
            .filter { $0.lastPathComponent.hasSuffix("_metadata.json") }
            .max { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l < r
            }
    }

    /// The newest check-in, if it was saved for this night. An older file is not substituted.
    static func matching(nightStart: Date, nightEnd: Date, in directory: URL? = nil) -> Match? {
        guard let url = latestFileURL(in: directory),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file = try? decoder.decode(BeaconNightMetadataFile.self, from: data),
              file.matches(nightStart: nightStart, nightEnd: nightEnd) else { return nil }
        return Match(checkIn: file.checkIn, fileURL: url)
    }

    static func latest() -> BeaconMorningCheckIn? {
        guard let url = latestFileURL(),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(BeaconNightMetadataFile.self, from: data))?.checkIn
    }

    private static func fileStamp(_ date: Date) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.current
        df.dateFormat = "yyyyMMdd_HHmmss"
        return df.string(from: date)
    }
}
