//
//  DevicePersistenceManager.swift
//  OralableApp
//
//  Manages persistence of remembered devices for auto-reconnect functionality
//

import Foundation
import OralableCore

class DevicePersistenceManager {
    static let shared = DevicePersistenceManager()
    private let rememberedDevicesKey = "rememberedOralableDevices"

    struct RememberedDevice: Codable, Identifiable, Equatable {
        let id: String
        let name: String
        let dateAdded: Date

        static func == (lhs: RememberedDevice, rhs: RememberedDevice) -> Bool {
            return lhs.id == rhs.id
        }
    }

    private init() {}

    func getRememberedDevices() -> [RememberedDevice] {
        guard let data = UserDefaults.standard.data(forKey: rememberedDevicesKey),
              let devices = try? JSONDecoder().decode([RememberedDevice].self, from: data) else {
            return []
        }
        return devices
    }

    func rememberDevice(id: String, name: String) {
        var devices = getRememberedDevices()
        let newDevice = RememberedDevice(id: id, name: name, dateAdded: Date())
        if !devices.contains(where: { $0.id == id }) {
            devices.append(newDevice)
            saveDevices(devices)
            Logger.shared.info("[DevicePersistenceManager] Remembered device: \(name)")
        }
    }

    func forgetAllDevices() {
        UserDefaults.standard.removeObject(forKey: rememberedDevicesKey)
        Logger.shared.info("[DevicePersistenceManager] Forgot every remembered device")
    }

    func forgetDevice(id: String) {
        var devices = getRememberedDevices()
        if let device = devices.first(where: { $0.id == id }) {
            Logger.shared.info("[DevicePersistenceManager] Forgetting device: \(device.name)")
        }
        devices.removeAll { $0.id == id }
        saveDevices(devices)
    }

    func isDeviceRemembered(id: String) -> Bool {
        return getRememberedDevices().contains { $0.id == id }
    }

    /// Check if any Oralable device has been previously paired
    func hasOralableDevicePaired() -> Bool {
        return getRememberedDevices().contains { device in
            DeviceType.isMAMClipName(device.name)
        }
    }

    /// Check if any ANR device has been previously paired
    func hasANRDevicePaired() -> Bool {
        return getRememberedDevices().contains { device in
            device.name.lowercased().contains("anr") || device.name.lowercased().contains("m40")
        }
    }

    /// Get remembered device of a specific type
    func getRememberedDevice(ofType type: DeviceType) -> RememberedDevice? {
        return getRememberedDevices().first { device in
            switch type {
            case .oralable:
                return DeviceType.isMAMClipName(device.name)
            case .anr:
                return device.name.lowercased().contains("anr") || device.name.lowercased().contains("m40")
            case .demo:
                return device.name.lowercased().contains("demo")
            }
        }
    }

    private func saveDevices(_ devices: [RememberedDevice]) {
        if let data = try? JSONEncoder().encode(devices) {
            UserDefaults.standard.set(data, forKey: rememberedDevicesKey)
        }
    }
}
