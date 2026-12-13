//
//  NightArchiveWindowTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics

final class NightArchiveWindowTests: XCTestCase {

    private func flushFile(_ date: Date) -> URL {
        URL(fileURLWithPath: "/tmp/oralable_processor_flush_\(Int(date.timeIntervalSince1970)).csv")
    }

    func testSelectLatestNightFilesDropsThePreviousNight() {
        let newest = Date(timeIntervalSince1970: 1_765_800_000)
        let recent = newest.addingTimeInterval(-6 * 3600)
        let previous = newest.addingTimeInterval(-(NightArchive.latestNightSpan + NightArchive.flushBatchLookback + 3600))
        let selected = NightArchive.selectLatestNightFiles([
            flushFile(previous),
            flushFile(newest),
            flushFile(recent)
        ])
        XCTAssertEqual(
            selected.map(\.lastPathComponent),
            [flushFile(recent).lastPathComponent, flushFile(newest).lastPathComponent]
        )
    }

    func testArchiveThatStartsOnAnEarlierNightMustBeRebuilt() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("night-archive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let newest = Date(timeIntervalSince1970: 1_765_800_000)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let archive = dir.appendingPathComponent("night.csv")
        let flush = flushFile(newest)

        let oldStart = newest.addingTimeInterval(-36 * 3600)
        try "Timestamp,Device_Type\n\(formatter.string(from: oldStart)),MAM\n"
            .write(to: archive, atomically: true, encoding: .utf8)
        XCTAssertTrue(NightArchive.archivePredatesSelectedFlushes(archive: archive, flushFiles: [flush]))

        let sameNight = newest.addingTimeInterval(-30)
        try "Timestamp,Device_Type\n\(formatter.string(from: sameNight)),MAM\n"
            .write(to: archive, atomically: true, encoding: .utf8)
        XCTAssertFalse(NightArchive.archivePredatesSelectedFlushes(archive: archive, flushFiles: [flush]))
    }
}
