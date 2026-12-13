//
//  BeaconNightCheckInTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics

final class BeaconNightCheckInTests: XCTestCase {

    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("beacon-night-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testCheckInFromThePreviousMorningIsNotAttachedToTheNextNight() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mondayStart = Date(timeIntervalSince1970: 1_765_700_000)
        let mondaySave = mondayStart.addingTimeInterval(9 * 3600)
        try BeaconNightFiles.save(
            BeaconMorningCheckIn(jawSoreness: 8, morningHeadache: 7, sleepRestfulness: 2, savedAt: mondaySave),
            sessionStart: mondayStart,
            directory: dir
        )

        let tuesdayStart = mondayStart.addingTimeInterval(24 * 3600)
        let tuesdayEnd = tuesdayStart.addingTimeInterval(9 * 3600)
        let match = BeaconNightFiles.matching(nightStart: tuesdayStart, nightEnd: tuesdayEnd, in: dir)
        XCTAssertNil(match)
    }

    func testCheckInSavedForThisNightIsAttached() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let start = Date(timeIntervalSince1970: 1_765_786_400)
        let end = start.addingTimeInterval(9 * 3600)
        let saved = end.addingTimeInterval(20 * 60)
        try BeaconNightFiles.save(
            BeaconMorningCheckIn(jawSoreness: 4, morningHeadache: 1, sleepRestfulness: 6, savedAt: saved),
            sessionStart: start,
            directory: dir
        )

        let match = BeaconNightFiles.matching(nightStart: start, nightEnd: end, in: dir)
        XCTAssertEqual(match?.checkIn.jawSoreness, 4)
        XCTAssertEqual(match?.checkIn.morningHeadache, 1)
        XCTAssertEqual(match?.fileURL.lastPathComponent.contains("metadata.json"), true)
    }

    func testALaterCheckInIsNotReplacedByAnOlderNight() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mondayStart = Date(timeIntervalSince1970: 1_765_700_000)
        let mondayURL = try BeaconNightFiles.save(
            BeaconMorningCheckIn(
                jawSoreness: 8,
                morningHeadache: 7,
                sleepRestfulness: 2,
                savedAt: mondayStart.addingTimeInterval(9 * 3600)
            ),
            sessionStart: mondayStart,
            directory: dir
        )
        let tuesdayStart = mondayStart.addingTimeInterval(24 * 3600)
        let tuesdayURL = try BeaconNightFiles.save(
            BeaconMorningCheckIn(
                jawSoreness: 3,
                morningHeadache: 0,
                sleepRestfulness: 7,
                savedAt: tuesdayStart.addingTimeInterval(9 * 3600)
            ),
            sessionStart: tuesdayStart,
            directory: dir
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000)],
            ofItemAtPath: mondayURL.path
        )
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 2_000)],
            ofItemAtPath: tuesdayURL.path
        )

        let mondayMatch = BeaconNightFiles.matching(
            nightStart: mondayStart,
            nightEnd: mondayStart.addingTimeInterval(9 * 3600),
            in: dir
        )
        XCTAssertNil(mondayMatch)

        let tuesdayMatch = BeaconNightFiles.matching(
            nightStart: tuesdayStart,
            nightEnd: tuesdayStart.addingTimeInterval(9 * 3600),
            in: dir
        )
        XCTAssertEqual(tuesdayMatch?.checkIn.jawSoreness, 3)
    }

    func testSessionThatStartedADayEarlierDoesNotMatchALaterWindow() {
        let start = Date(timeIntervalSince1970: 1_765_800_000)
        let file = BeaconNightMetadataFile(
            checkIn: BeaconMorningCheckIn(
                jawSoreness: 1,
                morningHeadache: 1,
                sleepRestfulness: 5,
                savedAt: start.addingTimeInterval(3600)
            ),
            sessionStart: start.addingTimeInterval(-20 * 3600)
        )
        XCTAssertFalse(file.matches(nightStart: start, nightEnd: start.addingTimeInterval(2 * 3600)))
    }
}
