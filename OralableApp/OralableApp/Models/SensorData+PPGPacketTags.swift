//
//  SensorData+PPGPacketTags.swift
//  OralableApp
//
//  OralableCore SensorData has no PPG frame or gap fields. The live adapter,
//  flush CSV, and Paper A sidecar still need those values, so the app keeps
//  them beside the Core row, keyed by SensorData.id.
//

import Foundation
import OralableCore

/// Frame counter and packet gap for rows the parser accepted.
final class PPGPacketTagStore: @unchecked Sendable {
    static let shared = PPGPacketTagStore()

    private let lock = NSLock()
    private var frames: [UUID: UInt32] = [:]
    private var gaps: [UUID: Int] = [:]
    private var order: [UUID] = []
    /// Two rings plus a flush window. Oldest tags drop first.
    private let cap = 100_000

    private init() {}

    func record(id: UUID, frame: UInt32?, gap: Int?) {
        guard frame != nil || gap != nil else { return }
        lock.lock()
        defer { lock.unlock() }
        if frames[id] == nil && gaps[id] == nil {
            order.append(id)
        }
        if let frame { frames[id] = frame }
        if let gap { gaps[id] = gap }
        while order.count > cap {
            let old = order.removeFirst()
            frames.removeValue(forKey: old)
            gaps.removeValue(forKey: old)
        }
    }

    func frame(for id: UUID) -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        return frames[id]
    }

    func gap(for id: UUID) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return gaps[id]
    }

    /// Test hook. Production code does not clear tags while a night is live.
    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        frames.removeAll()
        gaps.removeAll()
        order.removeAll()
    }
}

extension SensorData {
    /// Hardware PPG frame for this row. Nil when the adapter did not tag it.
    var ppgFrameCounter: UInt32? {
        PPGPacketTagStore.shared.frame(for: id)
    }

    /// Packets skipped before this notify. Nil when the adapter did not tag it.
    var ppgPacketGap: Int? {
        PPGPacketTagStore.shared.gap(for: id)
    }

    /// Same fields as OralableCore, plus the packet tags the flush CSV writes.
    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        ppg: PPGData,
        accelerometer: AccelerometerData,
        temperature: TemperatureData,
        battery: BatteryData,
        heartRate: HeartRateData? = nil,
        spo2: SpO2Data? = nil,
        deviceType: DeviceType = .oralable,
        ppgFrameCounter: UInt32?,
        ppgPacketGap: Int?
    ) {
        self.init(
            id: id,
            timestamp: timestamp,
            ppg: ppg,
            accelerometer: accelerometer,
            temperature: temperature,
            battery: battery,
            heartRate: heartRate,
            spo2: spo2,
            deviceType: deviceType
        )
        PPGPacketTagStore.shared.record(id: id, frame: ppgFrameCounter, gap: ppgPacketGap)
    }
}
