//
//  AccountLocalDataWiper.swift
//  OralableApp
//
//  Deletes wellness files and device identity that account deletion used to leave on the phone.
//

import Foundation

struct AccountLocalDataWiper {
    var fileManager: FileManager = .default
    var documentsDirectory: URL
    var applicationSupportDirectory: URL
    var cachesDirectory: URL
    var defaults: UserDefaults

    static let documentsFolderNames = [
        "RecordingSessions",
        "ProtocolASetup",
        "DualProtocolA",
        "ResearchEDF",
    ]

    static let defaultsKeys = [
        "rememberedOralableDevices",
        "oralable.temporalis_sleep_calibration",
        "oralable.protocol_a_setup_export",
        "oralable.lastKnownMAMFirmwareVersion",
        "oralable.lastKnownMAMConnectedAt",
        "oralable.lastKnownMAMDeviceId",
        "oralable.hasCompletedFirstFit",
        "oralable.hasPairedOralablePrimary",
        "oralable.onboardingTrialSetupMode",
        "oralable.hasCompletedProtocolASetup",
    ]

    static func forCurrentProcess(
        fileManager: FileManager = .default,
        defaults: UserDefaults = .standard
    ) -> AccountLocalDataWiper {
        AccountLocalDataWiper(
            fileManager: fileManager,
            documentsDirectory: fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0],
            applicationSupportDirectory: fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
            cachesDirectory: fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0],
            defaults: defaults
        )
    }

    func wipe() {
        for name in Self.documentsFolderNames {
            remove(documentsDirectory.appendingPathComponent(name, isDirectory: true))
        }
        remove(documentsDirectory.appendingPathComponent("recording_sessions.json"))
        // Memory-flush CSVs and research calibration captures.
        remove(applicationSupportDirectory.appendingPathComponent("Oralable", isDirectory: true))
        remove(cachesDirectory.appendingPathComponent("PilotExports", isDirectory: true))
        remove(cachesDirectory.appendingPathComponent("PilotLogs", isDirectory: true))
        for key in Self.defaultsKeys {
            defaults.removeObject(forKey: key)
        }
    }

    private func remove(_ url: URL) {
        guard fileManager.fileExists(atPath: url.path) else { return }
        do {
            try fileManager.removeItem(at: url)
        } catch {
            Logger.shared.error(
                "[AccountLocalDataWiper] Failed to remove \(url.lastPathComponent): \(error.localizedDescription)"
            )
        }
    }
}
