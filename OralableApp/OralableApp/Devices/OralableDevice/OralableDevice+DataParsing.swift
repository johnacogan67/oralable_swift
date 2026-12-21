//
//  OralableDevice+DataParsing.swift
//  OralableApp
//
//  Created: February 2026
//
//  Data parsing methods for OralableDevice.
//  All parsing delegates to OralableCore.BLEDataParser for byte-level parsing.
//  This extension handles converting parsed results into SensorReadings
//  and emitting them through the Combine pipeline.
//

import Foundation
import CoreBluetooth
import OralableCore

// MARK: - Data Parsing

extension OralableDevice {
    private var temperatureDebugLogInterval: TimeInterval { 15.0 }
    private var temperatureDebugChangeThresholdCelsius: Double { 0.5 }

    /// Place a packet on the sample clock when CoreBluetooth delivers several notifies together.
    /// The parser stamps every sample from `Date()` at parse time. Two 20-sample packets parsed
    /// a millisecond apart then occupy the same 400 ms window, and the history batch keeps one row
    /// per millisecond.
    static func resolvedPacketEndTime(
        wallTime: Date,
        sampleCount: Int,
        sampleInterval: TimeInterval,
        frameCounter: UInt32,
        lastFrame: UInt32?,
        lastPacketEnd: Date?,
        lastWallTime: Date?
    ) -> Date {
        guard sampleCount > 0,
              let lastFrame,
              let lastPacketEnd,
              let lastWallTime,
              frameCounter > lastFrame else {
            return wallTime
        }
        let frameDelta = frameCounter - lastFrame
        let expectedInterval = Double(frameDelta) * Double(sampleCount) * sampleInterval
        let wallInterval = wallTime.timeIntervalSince(lastWallTime)
        if wallInterval < expectedInterval * 0.5 {
            return lastPacketEnd.addingTimeInterval(expectedInterval)
        }
        return wallTime
    }

    static func retimedPPGSamples(_ samples: [PPGData], packetEnd: Date) -> [PPGData] {
        let interval = OralableCore.BLEDataParser.ppgSampleInterval
        return samples.enumerated().map { index, sample in
            let offset = Double(samples.count - 1 - index) * interval
            return PPGData(
                red: sample.red,
                ir: sample.ir,
                green: sample.green,
                timestamp: packetEnd.addingTimeInterval(-offset)
            )
        }
    }

    static func retimedAccelSamples(_ samples: [AccelerometerData], packetEnd: Date) -> [AccelerometerData] {
        let interval = OralableCore.BLEDataParser.accelSampleInterval
        return samples.enumerated().map { index, sample in
            let offset = Double(samples.count - 1 - index) * interval
            return AccelerometerData(
                x: sample.x,
                y: sample.y,
                z: sample.z,
                timestamp: packetEnd.addingTimeInterval(-offset)
            )
        }
    }

    // MARK: - PPG Data Parsing

    /// Parse PPG sensor data using OralableCore.BLEDataParser
    func parseSensorData(_ data: Data) {
        // Update packet statistics
        packetsReceived += 1
        bytesReceived += data.count

        let notificationTime = Date()

        if let lastTime = lastPacketTime {
            let interval = notificationTime.timeIntervalSince(lastTime)
            #if DEBUG
            // 20-sample BLE packets at 50 Hz naturally arrive around 0.40 s.
            // Only flag intervals that are meaningfully late.
            if interval > 0.8 {
                Logger.shared.debug("[OralableDevice] ⚠️ Large packet interval: \(String(format: "%.3f", interval))s")
            }
            #endif
        }
        lastPacketTime = notificationTime

        // Use OralableCore.BLEDataParser for parsing (handles frame counter)
        guard let result = OralableCore.BLEDataParser.parsePPGPacket(data, notificationTime: notificationTime) else {
            Logger.shared.warning("[OralableDevice] ⚠️ Failed to parse PPG packet (\(data.count) bytes)")
            return
        }

        let frameCounter = result.frameCounter
        let packetEnd = Self.resolvedPacketEndTime(
            wallTime: notificationTime,
            sampleCount: result.samples.count,
            sampleInterval: OralableCore.BLEDataParser.ppgSampleInterval,
            frameCounter: frameCounter,
            lastFrame: lastPPGFrameCounter,
            lastPacketEnd: lastPPGPacketEndTime,
            lastWallTime: lastPPGWallTime
        )
        lastPPGPacketEndTime = packetEnd
        lastPPGWallTime = notificationTime
        let samples = Self.retimedPPGSamples(result.samples, packetEnd: packetEnd)

        // Packets skipped before this notify. A backwards counter (including a reset to 0) is -1.
        var packetGap = 0
        if let lastFrame = lastPPGFrameCounter {
            let expectedFrame = lastFrame + 1
            if frameCounter != expectedFrame {
                if frameCounter > lastFrame {
                    packetGap = Int(frameCounter - expectedFrame)
                    ppgPacketsLost += packetGap
                } else {
                    packetGap = -1
                }
                Logger.shared.warning("[OralableDevice] PPG frame gap: expected \(expectedFrame), got \(frameCounter), gap \(packetGap) (total lost: \(ppgPacketsLost))")
            }
        }
        lastPPGFrameCounter = frameCounter
        SeenSampleLog.shared.appendPPG(samples: samples, frame: frameCounter, packetGap: packetGap)

        // Update sample rate stats
        sampleRateStats.recordPacket(time: notificationTime, frameCounter: frameCounter)

        // Convert PPGData to SensorReadings
        var readings: [SensorReading] = []
        readings.reserveCapacity(samples.count * 3)

        let deviceId = peripheral?.identifier.uuidString

        var latestRed: SensorReading?
        var latestIR: SensorReading?
        var latestGreen: SensorReading?

        for sample in samples {
            let redReading = SensorReading(
                sensorType: .ppgRed,
                value: Double(sample.red),
                timestamp: sample.timestamp,
                deviceId: deviceId,
                frameNumber: frameCounter,
                ppgPacketGap: packetGap
            )

            let irReading = SensorReading(
                sensorType: .ppgInfrared,
                value: Double(sample.ir),
                timestamp: sample.timestamp,
                deviceId: deviceId,
                frameNumber: frameCounter,
                ppgPacketGap: packetGap
            )

            let greenReading = SensorReading(
                sensorType: .ppgGreen,
                value: Double(sample.green),
                timestamp: sample.timestamp,
                deviceId: deviceId,
                frameNumber: frameCounter,
                ppgPacketGap: packetGap
            )

            readings.append(redReading)
            readings.append(irReading)
            readings.append(greenReading)

            latestRed = redReading
            latestIR = irReading
            latestGreen = greenReading
        }

        ppgSampleCount += samples.count

        // Emit batch
        if !readings.isEmpty {
            readingsBatchSubject.send(readings)
        }

        #if DEBUG
        if packetsReceived % 50 == 0 {
            Logger.shared.debug("[OralableDevice] PPG stats: \(samples.count) samples, frame \(frameCounter), total \(ppgSampleCount) samples, \(String(format: "%.1f", sampleRateStats.recentPacketsPerSecond)) pkt/s")
        }
        #endif

        // Single latestReadings update per packet at end of method (minimizes Combine churn)
        if let r = latestRed { latestReadings[.ppgRed] = r }
        if let i = latestIR { latestReadings[.ppgInfrared] = i }
        if let g = latestGreen { latestReadings[.ppgGreen] = g }
    }

    // MARK: - Accelerometer Data Parsing

    /// Parse accelerometer data using OralableCore.BLEDataParser
    func parseAccelerometerData(_ data: Data) {
        let notificationTime = Date()

        // Use OralableCore.BLEDataParser for parsing (handles frame counter)
        guard let result = OralableCore.BLEDataParser.parseAccelerometerPacket(data, notificationTime: notificationTime) else {
            Logger.shared.warning("[OralableDevice] ⚠️ Failed to parse accelerometer packet (\(data.count) bytes)")
            return
        }

        let frameCounter = result.frameCounter
        let packetEnd = Self.resolvedPacketEndTime(
            wallTime: notificationTime,
            sampleCount: result.samples.count,
            sampleInterval: OralableCore.BLEDataParser.accelSampleInterval,
            frameCounter: frameCounter,
            lastFrame: lastAccelFrameCounter,
            lastPacketEnd: lastAccelPacketEndTime,
            lastWallTime: lastAccelWallTime
        )
        lastAccelPacketEndTime = packetEnd
        lastAccelWallTime = notificationTime
        let samples = Self.retimedAccelSamples(result.samples, packetEnd: packetEnd)

        // Track frame counter for packet loss detection
        var packetGap = 0
        if let lastFrame = lastAccelFrameCounter {
            let expectedFrame = lastFrame + 1
            if frameCounter != expectedFrame && frameCounter != 0 {
                let lost = frameCounter > expectedFrame ? Int(frameCounter - expectedFrame) : 0
                packetGap = lost
                accelPacketsLost += lost
                Logger.shared.warning("[OralableDevice] Accel frame gap: expected \(expectedFrame), got \(frameCounter), lost ~\(lost) packets")
            }
        }
        lastAccelFrameCounter = frameCounter
        SeenSampleLog.shared.appendAccel(samples: samples, frame: frameCounter, packetGap: packetGap)

        // Convert AccelerometerData to SensorReadings
        var readings: [SensorReading] = []
        readings.reserveCapacity(samples.count * 3)

        let deviceId = peripheral?.identifier.uuidString

        var latestX: SensorReading?
        var latestY: SensorReading?
        var latestZ: SensorReading?

        for sample in samples {
            let xReading = SensorReading(
                sensorType: .accelerometerX,
                value: Double(sample.x),
                timestamp: sample.timestamp,
                deviceId: deviceId,
                frameNumber: frameCounter
            )

            let yReading = SensorReading(
                sensorType: .accelerometerY,
                value: Double(sample.y),
                timestamp: sample.timestamp,
                deviceId: deviceId,
                frameNumber: frameCounter
            )

            let zReading = SensorReading(
                sensorType: .accelerometerZ,
                value: Double(sample.z),
                timestamp: sample.timestamp,
                deviceId: deviceId,
                frameNumber: frameCounter
            )

            readings.append(xReading)
            readings.append(yReading)
            readings.append(zReading)

            latestX = xReading
            latestY = yReading
            latestZ = zReading
        }

        if let x = latestX { latestReadings[.accelerometerX] = x }
        if let y = latestY { latestReadings[.accelerometerY] = y }
        if let z = latestZ { latestReadings[.accelerometerZ] = z }

        // Emit batch
        if !readings.isEmpty {
            readingsBatchSubject.send(readings)
        }
    }

    // MARK: - Temperature Data Parsing

    /// Parse temperature data using OralableCore.BLEDataParser
    func parseTemperature(_ data: Data) {
        let notificationTime = Date()

        // Use OralableCore.BLEDataParser for parsing
        guard let result = OralableCore.BLEDataParser.parseTemperaturePacket(data) else {
            Logger.shared.warning("[OralableDevice] ⚠️ Failed to parse temperature packet (\(data.count) bytes)")
            return
        }

        let tempCelsius = result.temperatureCelsius
        SeenSampleLog.shared.appendTemperature(celsius: tempCelsius, frame: result.frameCounter, at: notificationTime)

        if shouldEmitTemperatureDebugLog(tempCelsius) {
            Logger.shared.debug("[OralableDevice] 🌡️ Temperature: \(String(format: "%.2f", tempCelsius))°C")
        }

        let reading = SensorReading(
            sensorType: .temperature,
            value: tempCelsius,
            timestamp: notificationTime,
            deviceId: peripheral?.identifier.uuidString,
            frameNumber: result.frameCounter
        )

        latestReadings[.temperature] = reading
        readingsBatchSubject.send([reading])
    }

    private func shouldEmitTemperatureDebugLog(_ temperatureCelsius: Double) -> Bool {
        let now = Date()
        defer {
            lastTemperatureDebugLogAt = now
            lastTemperatureDebugValue = temperatureCelsius
        }

        guard let lastLoggedAt = lastTemperatureDebugLogAt else { return true }
        if now.timeIntervalSince(lastLoggedAt) >= temperatureDebugLogInterval {
            return true
        }

        if let lastValue = lastTemperatureDebugValue,
           abs(temperatureCelsius - lastValue) >= temperatureDebugChangeThresholdCelsius {
            return true
        }

        return false
    }

    // MARK: - Device Status Parsing

    func parseDeviceStatus(_ data: Data) {
        guard let status = OralableCore.BLEDataParser.parseDeviceStatusPacket(data) else {
            Logger.shared.warning("[OralableDevice] ⚠️ Failed to parse status packet (\(data.count) bytes)")
            return
        }

        firmwareDeviceStatus = status
        let pct = Int(status.batteryPercent)
        batteryLevel = pct

        // Publish so DeviceManagerAdapter → DashboardViewModel top-bar battery updates
        // (status notify alone previously never emitted a .battery reading).
        let reading = SensorReading(
            sensorType: .battery,
            value: Double(pct),
            timestamp: Date(),
            deviceId: peripheral?.identifier.uuidString
        )
        latestReadings[.battery] = reading
        readingsBatchSubject.send([reading])

        Logger.shared.info("[OralableDevice] 📟 Status: worn=\(status.worn) on_dock=\(status.onDock) charge_active=\(status.chargeActive) state=\(status.deviceState) bat=\(status.batteryPercent)%")
    }

    // MARK: - Battery Data Parsing

    /// Parse TGM battery data using OralableCore.BLEDataParser
    func parseBatteryData(_ data: Data) {
        // Prefer OralableCore parsing (expects 4-byte millivolts, validated range).
        var percentage: Int?
        var millivolts: Int32?

        if let mv = OralableCore.BLEDataParser.parseBatteryMillivolts(data) {
            millivolts = mv
            batteryMillivolts = Int(mv)
            percentage = BatteryConversion.voltageToPercentageInt(millivolts: mv)
        } else if let batteryData = OralableCore.BLEDataParser.parseTGMBatteryData(data) {
            percentage = batteryData.percentage
        } else if data.count >= 4 {
            // Fallback: handle endianness / relaxed voltage validation.
            // Firmware spec says battery is 4-byte millivolts; if strict validation fails, decode raw and choose plausible value.
            let bytes = [UInt8](data.prefix(4))
            if bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0 {
                // Some firmwares occasionally emit an all-zero placeholder; ignore silently.
                return
            }

            // Observed in logs: 4-byte payloads like [0B 00 00 00] and [16 00 00 00].
            // Treat these as a padded battery percentage when the upper 3 bytes are zero.
            if bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 0 {
                let pct = Int(bytes[0])
                if (0...100).contains(pct) {
                    percentage = pct
                    // This is a valid interpretation; don't continue into millivolt heuristics.
                } else {
                    return
                }
            }

            let rawLE = UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) | (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
            let rawBE = UInt32(bytes[3]) | (UInt32(bytes[2]) << 8) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[0]) << 24)

            let candidates = [Int(rawLE), Int(rawBE)]
            if percentage == nil, let mv = candidates.first(where: { $0 >= 2000 && $0 <= 5000 }) {
                millivolts = Int32(mv)
                percentage = BatteryConversion.voltageToPercentageInt(millivolts: Int32(mv))
            } else if percentage == nil {
                let now = Date()
                if lastBatteryParseFailureLogAt == nil || now.timeIntervalSince(lastBatteryParseFailureLogAt!) > 30 {
                    let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                    Logger.shared.warning("[OralableDevice] ⚠️ Battery packet decode failed (\(data.count) bytes) raw=[\(hex)] le=\(rawLE) be=\(rawBE)")
                    lastBatteryParseFailureLogAt = now
                }
                return
            }
        } else {
            let now = Date()
            if lastBatteryParseFailureLogAt == nil || now.timeIntervalSince(lastBatteryParseFailureLogAt!) > 30 {
                Logger.shared.warning("[OralableDevice] ⚠️ Battery packet too short (\(data.count) bytes)")
                lastBatteryParseFailureLogAt = now
            }
            return
        }

        guard let percentage else { return }

        // Status notify already carries the firmware gauge. Do not replace it
        // with a second conversion when that percent is present.
        let displayed: Int
        if let status = firmwareDeviceStatus, status.batteryPercent > 0 {
            displayed = Int(status.batteryPercent)
        } else {
            displayed = percentage
        }

        if let mv = millivolts {
            batteryMillivolts = Int(mv)
            let chem = BatteryConversion.chemistryPercentageInt(millivolts: mv)
            Logger.shared.info("[OralableDevice] 🔋 Battery: \(mv)mV gauge=\(percentage)% show=\(displayed)% chem=\(chem)%")
            if percentage == 0 && chem > 0 {
                Logger.shared.warning("[OralableDevice] ⚠️ Soft floor (gauge 0%): chem=\(chem)% — charge on the MAM case")
            } else if BatteryConversion.isCritical(percentage: BatteryConversion.chemistryPercentage(millivolts: mv)) {
                Logger.shared.warning("[OralableDevice] ⚠️ BATTERY CRITICAL: chem=\(chem)% (\(mv)mV)")
            } else if BatteryConversion.needsCharging(percentage: Double(displayed)) {
                Logger.shared.warning("[OralableDevice] ⚠️ Battery low: gauge=\(displayed)% chem=\(chem)%")
            }
        } else {
            Logger.shared.info("[OralableDevice] 🔋 Battery: gauge=\(percentage)% show=\(displayed)%")
            if BatteryConversion.isCritical(percentage: Double(displayed)) {
                Logger.shared.warning("[OralableDevice] ⚠️ BATTERY CRITICAL: \(displayed)%")
            } else if BatteryConversion.needsCharging(percentage: Double(displayed)) {
                Logger.shared.warning("[OralableDevice] ⚠️ Battery low: \(displayed)%")
            }
        }

        batteryLevel = displayed
        SeenSampleLog.shared.appendBattery(percent: displayed, millivolts: millivolts.map(Int.init), at: Date())

        let reading = SensorReading(
            sensorType: .battery,
            value: Double(displayed),
            timestamp: Date(),
            deviceId: peripheral?.identifier.uuidString
        )

        latestReadings[.battery] = reading
        readingsBatchSubject.send([reading])
    }

    func parseBatteryUsage(_ data: Data) {
        guard let estimate = OralableCore.BLEDataParser.parseBatteryUsage(data) else {
            Logger.shared.warning("[OralableDevice] Battery usage packet rejected (\(data.count) bytes)")
            return
        }
        batteryUsageEstimate = estimate
        if estimate.voltageMillivolts > 0 {
            batteryMillivolts = estimate.voltageMillivolts
        }
        Logger.shared.info("[OralableDevice] \(estimate.summary) · \(estimate.voltageMillivolts) mV gauge=\(estimate.gaugePercent)%")
    }

    /// Parse standard battery level using OralableCore.BLEDataParser
    func parseStandardBatteryLevel(_ data: Data) {
        guard let level = OralableCore.BLEDataParser.parseStandardBatteryLevel(data) else {
            Logger.shared.warning("[OralableDevice] ⚠️ Failed to parse standard battery level")
            return
        }

        Logger.shared.info("[OralableDevice] 🔋 Standard Battery Level: \(level)%")

        batteryLevel = level

        let reading = SensorReading(
            sensorType: .battery,
            value: Double(level),
            timestamp: Date(),
            deviceId: peripheral?.identifier.uuidString
        )

        latestReadings[.battery] = reading
        readingsBatchSubject.send([reading])
    }
}
