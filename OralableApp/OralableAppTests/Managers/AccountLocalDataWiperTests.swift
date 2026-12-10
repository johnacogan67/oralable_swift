//
//  AccountLocalDataWiperTests.swift
//  OralableAppTests
//

import XCTest
@testable import MAMDiagnostics

final class AccountLocalDataWiperTests: XCTestCase {

    private var root: URL!
    private var defaults: UserDefaults!
    private let suiteName = "AccountLocalDataWiperTests"

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountLocalDataWiperTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testWipeRemovesNightFilesAndAccountKeysOnly() throws {
        let documents = root.appendingPathComponent("Documents", isDirectory: true)
        let support = root.appendingPathComponent("Application Support", isDirectory: true)
        let caches = root.appendingPathComponent("Caches", isDirectory: true)
        let flush = support.appendingPathComponent("Oralable/MemoryFlush", isDirectory: true)
        let sessions = documents.appendingPathComponent("RecordingSessions", isDirectory: true)
        let protocolA = documents.appendingPathComponent("ProtocolASetup/2026", isDirectory: true)
        let kept = documents.appendingPathComponent("keep-me.txt")
        try FileManager.default.createDirectory(at: flush, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: protocolA, withIntermediateDirectories: true)
        try Data("night".utf8).write(to: flush.appendingPathComponent("oralable_processor_flush_1.csv"))
        try Data("[]".utf8).write(to: documents.appendingPathComponent("recording_sessions.json"))
        try Data("row".utf8).write(to: sessions.appendingPathComponent("session.csv"))
        try Data("edf".utf8).write(to: protocolA.appendingPathComponent("session.edf"))
        try Data("stay".utf8).write(to: kept)

        defaults.set(Data("clips".utf8), forKey: "rememberedOralableDevices")
        defaults.set("2.0.6", forKey: "oralable.lastKnownMAMFirmwareVersion")
        defaults.set(true, forKey: "oralable.hasPairedOralablePrimary")
        defaults.set("leave", forKey: "unrelated.setting")

        let wiper = AccountLocalDataWiper(
            documentsDirectory: documents,
            applicationSupportDirectory: support,
            cachesDirectory: caches,
            defaults: defaults
        )
        wiper.wipe()

        XCTAssertFalse(FileManager.default.fileExists(atPath: flush.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessions.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: documents.appendingPathComponent("recording_sessions.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: documents.appendingPathComponent("ProtocolASetup").path))
        XCTAssertEqual(try String(contentsOf: kept, encoding: .utf8), "stay")
        XCTAssertNil(defaults.data(forKey: "rememberedOralableDevices"))
        XCTAssertNil(defaults.string(forKey: "oralable.lastKnownMAMFirmwareVersion"))
        XCTAssertFalse(defaults.bool(forKey: "oralable.hasPairedOralablePrimary"))
        XCTAssertEqual(defaults.string(forKey: "unrelated.setting"), "leave")
    }
}

@MainActor
final class RecordingSessionEraseTests: XCTestCase {

    func testEraseAllLocalSessionsDropsTheNightList() throws {
        let manager = RecordingSessionManager()
        var session = RecordingSession(
            status: .completed,
            deviceID: "99",
            deviceName: "MAM",
            deviceType: .oralable
        )
        session.endTime = Date()
        session.dataFilePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("session-erase-\(UUID().uuidString).csv")
        try Data("timestamp,value\n".utf8).write(to: session.dataFilePath!)
        XCTAssertTrue(manager.registerCompletedSession(session))

        manager.eraseAllLocalSessions()

        XCTAssertTrue(manager.sessions.isEmpty)
        XCTAssertNil(manager.currentSession)
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.dataFilePath!.path))
        let metadata = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("recording_sessions.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: metadata.path))
    }
}
