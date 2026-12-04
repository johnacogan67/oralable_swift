//
//  OralableDevice.swift
//  OralableApp
//
//  Created: November 2024
//  UPDATED: February 2026
//
//  Core class declaration for OralableDevice.
//  Contains stored properties, initializer, BLE UUIDs, protocol conformance,
//  connection state machine, and core lifecycle methods.
//
//  Extensions in separate files:
//  - OralableDevice+DataParsing.swift      — PPG, accelerometer, temperature, battery parsing
//  - OralableDevice+CBPeripheralDelegate.swift — CBPeripheralDelegate methods
//  - OralableDevice+Statistics.swift        — Sample rate stats, packet loss tracking, diagnostics
//
//  Original fixes preserved:
//  - Fix 1: Renamed ppgWaveform references to accelerometer (code clarity)
//  - Fix 2: Added proper timestamp calculation for sample timing (accuracy)
//  - Fix 3: Added BLE connection readiness state machine (reliability)
//  - Fix 4: Added AccelerometerConversion utility struct (convenience)
//  - Fix 6: CORRECTED PPG channel order mapping (Red at offset 0, IR at offset 4, Green at offset 8)
//  - Fix 7: Added tgmBatteryCharUUID to characteristic discovery (battery reporting)
//  - Fix 8: CRITICAL - Now uses OralableCore.BLEDataParser for proper frame counter handling (Jan 29, 2026)
//  - Fix 9: Added frame counter tracking for packet loss detection (Jan 29, 2026)
//

import Foundation
import CoreBluetooth
import Combine
import OralableCore

// MARK: - Oralable Device

/// Oralable-specific BLE device implementation
/// Uses OralableCore.BLEDataParser for packet parsing
class OralableDevice: NSObject, BLEDeviceProtocol {

    // MARK: - BLE UUIDs

    // TGM Service
    let tgmServiceUUID = CBUUID(string: BLEConstants.TGM.serviceUUID)

    // Characteristics
    let sensorDataCharUUID = CBUUID(string: BLEConstants.TGM.sensorDataCharUUID)      // PPG
    let accelerometerCharUUID = CBUUID(string: BLEConstants.TGM.accelerometerCharUUID)    // Accelerometer
    let commandCharUUID = CBUUID(string: BLEConstants.TGM.temperatureCharUUID)        // Legacy client name; firmware characteristic is temperature.
    let tgmBatteryCharUUID = CBUUID(string: BLEConstants.TGM.batteryCharUUID)
    let deviceIdCharUUID = CBUUID(string: BLEConstants.TGM.deviceIdCharUUID)
    let firmwareVersionCharUUID = CBUUID(string: BLEConstants.TGM.firmwareVersionCharUUID)
    let ppgRegReadCharUUID = CBUUID(string: BLEConstants.TGM.ppgRegReadCharUUID)
    let ppgRegWriteCharUUID = CBUUID(string: BLEConstants.TGM.ppgRegWriteCharUUID)
    let statusCharUUID = CBUUID(string: BLEConstants.TGM.statusCharUUID)

    /// Firmware diagnostics (`3A0FF00A`–`00C`) on ≥ 1.0.37.
    let firmwareLogCharUUID = CBUUID(string: BLEConstants.TGM.firmwareLogCharUUID)
    let firmwareConfigCharUUID = CBUUID(string: BLEConstants.TGM.firmwareConfigCharUUID)
    let firmwareConfigStateCharUUID = CBUUID(string: BLEConstants.TGM.firmwareConfigStateCharUUID)
    /// Usage model. Missing on firmware before 1.0.86.
    let batteryUsageCharUUID = CBUUID(string: BLEConstants.TGM.batteryUsageCharUUID)

    /// Stagger between CCC enables (matches nRF Connect manual pacing).
    static let cccStaggerShortNs: UInt64 = 300_000_000
    static let cccStaggerLongNs: UInt64 = 500_000_000

    // MARK: - BLE Protocol Properties

    var deviceInfo: DeviceInfo
    var peripheral: CBPeripheral?

    // MARK: - Protocol Required Properties

    var deviceType: DeviceType { .oralable }
    var name: String { deviceInfo.name }
    var connectionState: DeviceConnectionState { deviceInfo.connectionState }
    var isConnected: Bool { peripheral?.state == .connected }
    var signalStrength: Int? { deviceInfo.signalStrength }
    var firmwareVersion: String? { deviceInfo.firmwareVersion }
    var hardwareVersion: String? { nil }

    var supportedSensors: [SensorType] {
        [.ppgRed, .ppgInfrared, .ppgGreen, .accelerometerX, .accelerometerY, .accelerometerZ, .temperature, .battery]
    }

    let readingsSubject = PassthroughSubject<SensorReading, Never>()
    var sensorReadings: AnyPublisher<SensorReading, Never> {
        readingsSubject.eraseToAnyPublisher()
    }

    let readingsBatchSubject = PassthroughSubject<[SensorReading], Never>()
    var sensorReadingsBatch: AnyPublisher<[SensorReading], Never> {
        readingsBatchSubject.eraseToAnyPublisher()
    }

    @Published var latestReadings: [SensorType: SensorReading] = [:]
    @Published var batteryLevel: Int?
    @Published var batteryMillivolts: Int?
    @Published var batteryUsageEstimate: BatteryUsageEstimate?
    @Published var firmwareDeviceStatus: TGMDeviceStatus?
    @Published var deviceIdValue: UInt64?

    // MARK: - Service & Characteristic References

    var tgmService: CBService?
    var sensorDataCharacteristic: CBCharacteristic?
    var accelerometerCharacteristic: CBCharacteristic?
    var commandCharacteristic: CBCharacteristic?
    var tgmBatteryCharacteristic: CBCharacteristic?
    var deviceIdCharacteristic: CBCharacteristic?
    var statusCharacteristic: CBCharacteristic?
    var ppgRegWriteCharacteristic: CBCharacteristic?
    var firmwareVersionCharacteristic: CBCharacteristic?
    var firmwareLogCharacteristic: CBCharacteristic?
    var firmwareConfigCharacteristic: CBCharacteristic?
    var firmwareConfigStateCharacteristic: CBCharacteristic?
    var batteryUsageCharacteristic: CBCharacteristic?
    var batteryLevelCharacteristic: CBCharacteristic?

    // MARK: - Connection State Machine (Fix 3)

    struct NotificationReadiness: OptionSet {
        let rawValue: Int

        static let ppgData = NotificationReadiness(rawValue: 1 << 0)
        static let accelerometer = NotificationReadiness(rawValue: 1 << 1)
        static let temperature = NotificationReadiness(rawValue: 1 << 2)
        static let battery = NotificationReadiness(rawValue: 1 << 3)
        static let status = NotificationReadiness(rawValue: 1 << 4)

        static let allRequired: NotificationReadiness = [.ppgData, .accelerometer, .status, .battery]
        static let all: NotificationReadiness = [.ppgData, .accelerometer, .temperature, .battery, .status]
    }

    var notificationReadiness: NotificationReadiness = []

    var isConnectionReady: Bool {
        notificationReadiness.contains(.allRequired)
    }

    // MARK: - Continuations for Async/Await

    var serviceDiscoveryContinuation: CheckedContinuation<Void, Error>?
    var characteristicDiscoveryContinuation: CheckedContinuation<Void, Error>?
    var notificationEnableContinuation: CheckedContinuation<Void, Error>?
    var connectionReadyContinuation: CheckedContinuation<Void, Never>?
    var accelerometerNotificationContinuation: CheckedContinuation<Void, Error>?
    var statusNotificationContinuation: CheckedContinuation<Void, Error>?
    var batteryNotificationContinuation: CheckedContinuation<Void, Error>?
    var batteryUsageNotificationContinuation: CheckedContinuation<Void, Error>?
    var temperatureNotificationContinuation: CheckedContinuation<Void, Error>?
    var writeCompletionContinuation: CheckedContinuation<Void, Error>?
    var firmwareReadContinuation: CheckedContinuation<String, Error>?
    var deviceIdReadContinuation: CheckedContinuation<UInt64, Error>?
    var firmwareConfigStateReadContinuation: CheckedContinuation<Data, Error>?

    // MARK: - Frame Counter Tracking (Fix 9)

    var lastPPGFrameCounter: UInt32?
    var lastAccelFrameCounter: UInt32?
    var ppgPacketsLost: Int = 0
    var accelPacketsLost: Int = 0

    // MARK: - Statistics

    var packetsReceived: Int = 0
    var bytesReceived: Int = 0
    var lastPacketTime: Date?
    var ppgSampleCount: Int = 0
    var lastBatteryParseFailureLogAt: Date?
    var lastTemperatureDebugLogAt: Date?
    var lastTemperatureDebugValue: Double?

    /// Last placement mode successfully written to firmware this connection (skip redundant 00B writes).
    var lastAppliedPlacementMode: FeatureFlags.DevicePlacementMode?

    /// Called after each successful `readRSSI` (e.g. for link-quality summaries in `BLEBackgroundWorker`).
    var linkMetricsHandler: ((UUID, Int) -> Void)?

    /// Called when any GATT value is received (battery/status/PPG) for connection health tracking.
    var linkActivityHandler: ((UUID) -> Void)?

    private var offBodyKeepaliveTask: Task<Void, Never>?

    /// Deferred `00B` conn-param request after link is stable (cancelled on disconnect / rediscovery).
    private var deferredConnParamTask: Task<Void, Never>?

    // MARK: - Sample Rate Verification

    var sampleRateStats = SampleRateStats()

    // MARK: - Initialization

    init(peripheral: CBPeripheral) {
        self.peripheral = peripheral

        // Create device info
        self.deviceInfo = DeviceInfo(
            id: peripheral.identifier,
            type: .oralable,
            name: peripheral.name ?? BLEConstants.TGM.userFacingDeviceName,
            peripheralIdentifier: peripheral.identifier,
            connectionState: .disconnected
        )

        super.init()

        peripheral.delegate = self
    }

    // MARK: - BLEDeviceProtocol Methods

    func connect() async throws {
        Logger.shared.info("[OralableDevice] 🔗 Connect requested")
        deviceInfo.connectionState = .connecting
    }

    func disconnect() async {
        Logger.shared.info("[OralableDevice] 🔌 Disconnect requested")
        deviceInfo.connectionState = .disconnecting
        setOffBodyLinkKeepaliveActive(false)
        cancelDeferredConnParamUpdate()

        // Cancel any pending write continuation to avoid leaked continuations
        if let continuation = writeCompletionContinuation {
            writeCompletionContinuation = nil
            continuation.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        }

        // Reset state
        notificationReadiness = []
        firmwareDeviceStatus = nil
        deviceIdValue = nil
        lastPPGFrameCounter = nil
        lastAccelFrameCounter = nil
        ppgPacketsLost = 0
        accelPacketsLost = 0
        sampleRateStats.reset()
        lastAppliedPlacementMode = nil
    }

    /// Cancel any pending async continuations to prevent hangs on disconnect
    func cancelPendingContinuations() {
        setOffBodyLinkKeepaliveActive(false)
        cancelDeferredConnParamUpdate()
        serviceDiscoveryContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        serviceDiscoveryContinuation = nil
        characteristicDiscoveryContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        characteristicDiscoveryContinuation = nil
        notificationEnableContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        notificationEnableContinuation = nil
        connectionReadyContinuation?.resume()
        connectionReadyContinuation = nil
        accelerometerNotificationContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        accelerometerNotificationContinuation = nil
        statusNotificationContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        statusNotificationContinuation = nil
        batteryNotificationContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        batteryNotificationContinuation = nil
        batteryUsageNotificationContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        batteryUsageNotificationContinuation = nil
        temperatureNotificationContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        temperatureNotificationContinuation = nil
        writeCompletionContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        writeCompletionContinuation = nil
        firmwareReadContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        firmwareReadContinuation = nil
        deviceIdReadContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        deviceIdReadContinuation = nil
        firmwareConfigStateReadContinuation?.resume(throwing: DeviceError.connectionFailed("Device disconnected"))
        firmwareConfigStateReadContinuation = nil
    }

    func isAvailable() -> Bool {
        guard let peripheral = peripheral else { return false }
        return peripheral.state == .connected || peripheral.state == .connecting
    }

    func startDataStream() async throws {
        guard isConnected else {
            throw DeviceError.notConnected("MAM not connected")
        }
        try await enableNotifications()
        try await enableAccelerometerNotifications()
        try await enableTemperatureNotifications()
        await enableBatteryUsageNotificationsIfPresent()
    }

    func stopDataStream() async {
        guard let peripheral = peripheral else { return }
        sensorDataCharacteristic.map { setNotifyValue(false, for: $0, on: peripheral) }
        accelerometerCharacteristic.map { setNotifyValue(false, for: $0, on: peripheral) }
        commandCharacteristic.map { setNotifyValue(false, for: $0, on: peripheral) }
        tgmBatteryCharacteristic.map { setNotifyValue(false, for: $0, on: peripheral) }
        statusCharacteristic.map { setNotifyValue(false, for: $0, on: peripheral) }
    }

    /// Logs nRF Connect–style CCC lines then forwards to CoreBluetooth.
    func setNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic, on peripheral: CBPeripheral) {
        NRFConnectBLELogger.shared.settingNotify(enabled, for: characteristic.uuid.uuidString)
        peripheral.setNotifyValue(enabled, for: characteristic)
    }

    func requestReading(for sensorType: SensorType) async throws -> SensorReading? {
        guard isConnected else {
            throw DeviceError.notConnected("MAM not connected")
        }
        return latestReadings[sensorType]
    }

    func discoverServices() async throws {
        guard let peripheral = peripheral else {
            throw DeviceError.invalidPeripheral("Peripheral is nil")
        }
        guard serviceDiscoveryContinuation == nil else {
            Logger.shared.warning("[OralableDevice] ⚠️ discoverServices called while a previous request is still pending")
            throw DeviceError.deviceBusy
        }

        Logger.shared.info("[OralableDevice] 🔍 Starting service discovery...")

        peripheral.delegate = self

        return try await withCheckedThrowingContinuation { continuation in
            self.serviceDiscoveryContinuation = continuation
            // pcb00003 exposes battery on TGM 004 only (no SIG 180F service).
            peripheral.discoverServices([tgmServiceUUID])
        }
    }

    func discoverCharacteristics() async throws {
        guard let peripheral = peripheral,
              let service = tgmService else {
            throw DeviceError.serviceNotFound("TGM service not found")
        }
        guard characteristicDiscoveryContinuation == nil else {
            Logger.shared.warning("[OralableDevice] ⚠️ discoverCharacteristics called while a previous request is still pending")
            throw DeviceError.deviceBusy
        }

        Logger.shared.info("[OralableDevice] 🔍 Discovering characteristics for TGM service...")
        NRFConnectBLELogger.shared.serviceDiscoveryReturnedNil()

        return try await withCheckedThrowingContinuation { continuation in
            self.characteristicDiscoveryContinuation = continuation
            peripheral.discoverCharacteristics(
                [
                    sensorDataCharUUID,
                    accelerometerCharUUID,
                    commandCharUUID,
                    tgmBatteryCharUUID,
                    deviceIdCharUUID,
                    firmwareVersionCharUUID,
                    ppgRegReadCharUUID,
                    ppgRegWriteCharUUID,
                    statusCharUUID,
                    firmwareLogCharUUID,
                    firmwareConfigCharUUID,
                    firmwareConfigStateCharUUID
                ],
                for: service
            )
        }
    }

    // MARK: - Firmware configuration

    enum FirmwareConfigOpcode: UInt8 {
        case setLedPA = 0x01
        case setStatsPeriodSeconds = 0x02
        case requestConnParamUpdate = 0x03
        case setBatteryIntervalSeconds = 0x04
        case setTempIntervalSeconds = 0x05
        case setStreamEnableMask = 0x06
        case requestStatusSnapshot = 0x07
        case restartConnectProbe = 0x08
        case setUserDeviceMode = 0x09
        case setDebugRebootIntervalSeconds = 0x0A
    }

    /// Matches firmware + FeatureFlags.DevicePlacementMode (FW >= 1.0.62).
    enum UserDeviceMode: UInt8 {
        case auto = 0
        case onCharger = 1
        case offDockIdle = 2
        case worn = 3

        init(_ placement: FeatureFlags.DevicePlacementMode) {
            self = UserDeviceMode(rawValue: placement.rawValue) ?? .auto
        }
    }

    enum FirmwareLedID: UInt8 {
        case green = 0
        case ir = 1
        case red = 2
    }

    /// Best-effort config write. Firmware applies immediately at runtime.
    func writeFirmwareConfig(_ data: Data) throws {
        guard let peripheral, let characteristic = firmwareConfigCharacteristic else {
            throw DeviceError.characteristicNotFound("Firmware config characteristic not found")
        }
        let canWriteWithResponse = characteristic.properties.contains(.write)
        let type: CBCharacteristicWriteType = canWriteWithResponse ? .withResponse : .withoutResponse
        peripheral.writeValue(data, for: characteristic, type: type)
    }

    func setFirmwareLedPA(_ led: FirmwareLedID, pa: UInt8) throws {
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.setLedPA.rawValue, led.rawValue, pa]))
    }

    func setFirmwareStreamStatsPeriodSeconds(_ seconds: UInt8) throws {
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.setStatsPeriodSeconds.rawValue, seconds]))
    }

    func requestFirmwareConnParamUpdate() throws {
        guard firmwareConfigCharacteristic != nil else {
            Logger.shared.debug("[OralableDevice] Skipping conn param update (00B not on this firmware)")
            return
        }
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.requestConnParamUpdate.rawValue]))
    }

    /// Request 10s supervision after the link is stable.
    /// Immediate update during CCC setup can drop iOS; an uncancelled Task from a prior ready
    /// can also fire into a later discovery's CCC window and churn reconnects.
    /// - Parameters:
    ///   - delayNanoseconds: Wait before writing (default 8s). Injectable for tests.
    ///   - traceId: BLETrace fragment for logs.
    ///   - onFire: Optional test seam invoked instead of the firmware write.
    func scheduleDeferredConnParamUpdate(
        delayNanoseconds: UInt64 = 8_000_000_000,
        traceId: String = "",
        onFire: (() -> Void)? = nil
    ) {
        cancelDeferredConnParamUpdate()
        deferredConnParamTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            guard let self else { return }

            if let onFire {
                onFire()
                return
            }

            guard let peripheral = self.peripheral, peripheral.state == .connected else {
                return
            }
            do {
                try self.requestFirmwareConnParamUpdate()
                Logger.shared.info("[OralableDevice][BLETrace \(traceId)] Deferred conn param update (\(delayNanoseconds / 1_000_000)ms post-ready)")
            } catch {
                Logger.shared.warning("[OralableDevice][BLETrace \(traceId)] Deferred conn param update skipped: \(error.localizedDescription)")
            }
        }
    }

    func cancelDeferredConnParamUpdate() {
        deferredConnParamTask?.cancel()
        deferredConnParamTask = nil
    }

    /// Off-body: firmware sends battery/status keepalive every 5s, but iOS may negotiate a short
    /// supervision timeout. Periodic status reads keep ATT traffic flowing (nRF Connect stays up
    /// because the user often reads characteristics manually).
    func setOffBodyLinkKeepaliveActive(_ active: Bool, onDock: Bool = false) {
        offBodyKeepaliveTask?.cancel()
        offBodyKeepaliveTask = nil

        guard active,
              let peripheral,
              let characteristic = statusCharacteristic,
              peripheral.state == .connected else {
            return
        }

        let intervalSeconds: UInt64 = onDock ? 8 : 5
        Logger.shared.info("[OralableDevice] 🔗 Off-body link keepalive started (status read every \(intervalSeconds)s, onDock=\(onDock))")

        offBodyKeepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: intervalSeconds * 1_000_000_000)
                } catch {
                    return
                }
                guard let self,
                      let peripheral = self.peripheral,
                      peripheral.state == .connected,
                      let characteristic = self.statusCharacteristic else {
                    return
                }
                peripheral.readValue(for: characteristic)
            }
        }
    }

    func setFirmwareBatteryIntervalSeconds(_ seconds: UInt8) throws {
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.setBatteryIntervalSeconds.rawValue, seconds]))
    }

    func setFirmwareTempIntervalSeconds(_ seconds: UInt8) throws {
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.setTempIntervalSeconds.rawValue, seconds]))
    }

    /// bit0=PPG, bit1=ACC
    func setFirmwareStreamEnableMask(_ mask: UInt8) throws {
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.setStreamEnableMask.rawValue, mask]))
    }

    func requestFirmwareDiagnosticSnapshot() throws {
        guard firmwareConfigCharacteristic != nil else {
            throw DeviceError.characteristicNotFound("Firmware config characteristic not found")
        }
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.requestStatusSnapshot.rawValue]))
    }

    func restartFirmwareConnectProbe() throws {
        guard firmwareConfigCharacteristic != nil else {
            throw DeviceError.characteristicNotFound("Firmware config characteristic not found")
        }
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.restartConnectProbe.rawValue]))
    }

    /// Explicit placement override (`00B` opcode 0x09). Use when chrsts GPIO is unavailable.
    func setFirmwareUserDeviceMode(_ mode: UserDeviceMode) throws {
        guard firmwareConfigCharacteristic != nil else {
            throw DeviceError.characteristicNotFound("Firmware config characteristic not found")
        }
        try writeFirmwareConfig(Data([FirmwareConfigOpcode.setUserDeviceMode.rawValue, mode.rawValue]))
        Logger.shared.info("[OralableDevice] Set firmware user device mode: \(mode.rawValue)")
    }

    func setFirmwareUserDeviceMode(_ placement: FeatureFlags.DevicePlacementMode) throws {
        if lastAppliedPlacementMode == placement {
            Logger.shared.info("[OralableDevice] Skipping placement write — already applied: \(placement.title)")
            return
        }
        try setFirmwareUserDeviceMode(UserDeviceMode(placement))
        lastAppliedPlacementMode = placement
    }

    /// Bench recovery: warm reboot after `seconds` (0 = disable). FW >= 1.0.63 opcode 0x0A.
    func setFirmwareDebugRebootInterval(seconds: UInt16) throws {
        guard firmwareConfigCharacteristic != nil else {
            throw DeviceError.characteristicNotFound("Firmware config characteristic not found")
        }
        let lo = UInt8(seconds & 0xFF)
        let hi = UInt8((seconds >> 8) & 0xFF)
        try writeFirmwareConfig(Data([
            FirmwareConfigOpcode.setDebugRebootIntervalSeconds.rawValue,
            lo,
            hi
        ]))
        Logger.shared.info("[OralableDevice] Set debug reboot interval: \(seconds)s")
    }

    func enableFirmwareLogNotificationsIfNeeded() {
        guard let peripheral,
              let characteristic = firmwareLogCharacteristic,
              !characteristic.isNotifying else {
            return
        }
        Logger.shared.info("[OralableDevice] 🪵 Enabling firmware log notifications (3A0FF00A)...")
        setNotifyValue(true, for: characteristic, on: peripheral)
    }

    func readFirmwareConfigState() async throws -> Data {
        guard let peripheral,
              let characteristic = firmwareConfigStateCharacteristic else {
            throw DeviceError.characteristicNotFound("Firmware config state characteristic not found")
        }
        guard firmwareConfigStateReadContinuation == nil else {
            throw DeviceError.deviceBusy
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.firmwareConfigStateReadContinuation = continuation
            peripheral.readValue(for: characteristic)
        }
    }

    /// Enable fw-log notify, push snapshot to device + status char, read config state.
    func requestFirmwareDiagnosticsDump() async throws {
        enableFirmwareLogNotificationsIfNeeded()
        try requestFirmwareDiagnosticSnapshot()
        _ = try await readFirmwareConfigState()
    }

    /// TGM battery notify — await CCC complete (Apple/Nordic: one ATT CCC at a time).
    func enableDeferredDiscoverySubscriptions() async throws {
        guard let peripheral = peripheral,
              let characteristic = tgmBatteryCharacteristic else {
            throw DeviceError.characteristicNotFound("Battery characteristic not found")
        }
        guard batteryNotificationContinuation == nil else {
            throw DeviceError.deviceBusy
        }

        Logger.shared.info("[OralableDevice] 🔔 Enabling notifications on battery characteristic (3A0FF004)...")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.batteryNotificationContinuation = continuation
            self.setNotifyValue(true, for: characteristic, on: peripheral)
        }
    }

    /// nRF Connect–aligned staggered CCC enable: battery → status → PPG → ACC → temp.
    /// Each step waits for `didUpdateNotificationState` before the next CCC write.
    func enableNRFAlignedStreamingNotifications() async throws {
        try await Task.sleep(nanoseconds: Self.cccStaggerShortNs)
        try await enableStatusNotifications()
        if FeatureFlags.shared.enableFirmwareLogNotify {
            enableFirmwareLogNotificationsIfNeeded()
        }
        try await Task.sleep(nanoseconds: Self.cccStaggerShortNs)
        try await enableNotifications()
        try await Task.sleep(nanoseconds: Self.cccStaggerLongNs)
        try await enableAccelerometerNotifications()
        try await Task.sleep(nanoseconds: Self.cccStaggerLongNs)
        try await enableTemperatureNotifications()
        try await Task.sleep(nanoseconds: Self.cccStaggerShortNs)
        await enableBatteryUsageNotificationsIfPresent()
    }

    /// Optional. Firmware before 1.0.86 has no `3A0FF00D`. A failure here does not drop the link.
    func enableBatteryUsageNotificationsIfPresent() async {
        guard let peripheral,
              let characteristic = batteryUsageCharacteristic,
              !characteristic.isNotifying else {
            return
        }
        guard batteryUsageNotificationContinuation == nil else { return }
        Logger.shared.info("[OralableDevice] Enabling battery usage notifications (3A0FF00D)...")
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.batteryUsageNotificationContinuation = continuation
                self.setNotifyValue(true, for: characteristic, on: peripheral)
            }
        } catch {
            Logger.shared.warning("[OralableDevice] Battery usage notify skipped: \(error.localizedDescription)")
        }
    }

    /// Reads `3A0FF006` firmware string (must run after characteristic discovery).
    func readFirmwareVersion() async throws -> String {
        guard let peripheral = peripheral,
              let characteristic = firmwareVersionCharacteristic else {
            throw DeviceError.characteristicNotFound("Firmware version characteristic not found")
        }
        guard firmwareReadContinuation == nil else {
            Logger.shared.warning("[OralableDevice] ⚠️ readFirmwareVersion called while a previous read is still pending")
            throw DeviceError.deviceBusy
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.firmwareReadContinuation = continuation
            peripheral.readValue(for: characteristic)
        }
    }

    func readDeviceId() async throws -> UInt64 {
        guard let peripheral = peripheral,
              let characteristic = deviceIdCharacteristic else {
            throw DeviceError.characteristicNotFound("Device ID characteristic not found")
        }
        guard deviceIdReadContinuation == nil else {
            throw DeviceError.deviceBusy
        }

        return try await withCheckedThrowingContinuation { continuation in
            self.deviceIdReadContinuation = continuation
            peripheral.readValue(for: characteristic)
        }
    }

    func enableStatusNotifications() async throws {
        guard let peripheral = peripheral,
              let characteristic = statusCharacteristic else {
            throw DeviceError.characteristicNotFound("Status characteristic not found")
        }
        guard statusNotificationContinuation == nil else {
            throw DeviceError.deviceBusy
        }

        Logger.shared.info("[OralableDevice] 🔔 Enabling notifications on status characteristic (3A0FF009)...")

        return try await withCheckedThrowingContinuation { continuation in
            self.statusNotificationContinuation = continuation
            self.setNotifyValue(true, for: characteristic, on: peripheral)
            peripheral.readValue(for: characteristic)
        }
    }

    func enableNotifications() async throws {
        guard let peripheral = peripheral,
              let characteristic = sensorDataCharacteristic else {
            throw DeviceError.characteristicNotFound("Sensor data characteristic not found")
        }
        guard notificationEnableContinuation == nil else {
            Logger.shared.warning("[OralableDevice] ⚠️ enableNotifications called while a previous request is still pending")
            throw DeviceError.deviceBusy
        }

        Logger.shared.info("[OralableDevice] 🔔 Enabling notifications on sensor data characteristic...")

        return try await withCheckedThrowingContinuation { continuation in
            self.notificationEnableContinuation = continuation
            self.setNotifyValue(true, for: characteristic, on: peripheral)
        }
    }

    // Enable accelerometer notifications (await CCC callback).
    func enableAccelerometerNotifications() async throws {
        guard let peripheral = peripheral,
              let characteristic = accelerometerCharacteristic else {
            throw DeviceError.characteristicNotFound("Accelerometer characteristic not found")
        }
        guard accelerometerNotificationContinuation == nil else {
            throw DeviceError.deviceBusy
        }

        Logger.shared.info("[OralableDevice] 🔔 Enabling notifications on accelerometer characteristic...")

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.accelerometerNotificationContinuation = continuation
            self.setNotifyValue(true, for: characteristic, on: peripheral)
        }
        Logger.shared.info("[OralableDevice] ✅ Accelerometer notifications enabled")
    }

    // Enable temperature notifications on 3A0FF003 (await CCC callback).
    func enableTemperatureNotifications() async throws {
        guard let peripheral = peripheral,
              let characteristic = commandCharacteristic else {
            throw DeviceError.characteristicNotFound("Temperature characteristic not found")
        }
        guard temperatureNotificationContinuation == nil else {
            throw DeviceError.deviceBusy
        }

        Logger.shared.info("[OralableDevice] 🔔 Enabling notifications on temperature characteristic (3A0FF003)...")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.temperatureNotificationContinuation = continuation
            self.setNotifyValue(true, for: characteristic, on: peripheral)
        }
        Logger.shared.info("[OralableDevice] ✅ Temperature notifications enabled")
    }

    /// Wait for connection to be fully ready (all required notifications enabled)
    func waitForConnectionReady() async {
        if isConnectionReady {
            Logger.shared.info("[OralableDevice] Connection already ready")
            return
        }

        Logger.shared.info("[OralableDevice] ⏳ Waiting for connection readiness...")

        await withCheckedContinuation { continuation in
            self.connectionReadyContinuation = continuation
        }

        Logger.shared.info("[OralableDevice] ✅ Connection ready")
    }

    // MARK: - LED Configuration

    /// pcb00003 sets LED PA on worn transition in firmware (`main.c`). Optional manual override via 008.
    func writePPGRegister(_ register: UInt8, value: UInt8) async throws {
        guard let peripheral = peripheral,
              let characteristic = ppgRegWriteCharacteristic else {
            throw DeviceError.characteristicNotFound("PPG register write characteristic not found")
        }
        guard writeCompletionContinuation == nil else {
            throw DeviceError.deviceBusy
        }

        let payload = Data([register, value])
        return try await withCheckedThrowingContinuation { continuation in
            self.writeCompletionContinuation = continuation
            peripheral.writeValue(payload, for: characteristic, type: .withResponse)
        }
    }

    // MARK: - BLEDeviceProtocol - Reading Methods

    func reading(for sensorType: SensorType) -> SensorReading? {
        latestReadings[sensorType]
    }

    func parseData(_ data: Data, from characteristic: CBCharacteristic) -> [SensorReading] {
        // Parsing is handled internally by delegate methods
        []
    }

    func sendCommand(_ command: DeviceCommand) async throws {
        guard let peripheral = peripheral,
              let characteristic = commandCharacteristic else {
            throw DeviceError.characteristicNotFound("Command characteristic not found")
        }
        guard writeCompletionContinuation == nil else {
            Logger.shared.warning("[OralableDevice] ⚠️ sendCommand called while a write is already pending")
            throw DeviceError.deviceBusy
        }

        let commandData = command.rawValue.data(using: .utf8) ?? Data()

        return try await withCheckedThrowingContinuation { continuation in
            self.writeCompletionContinuation = continuation
            peripheral.writeValue(commandData, for: characteristic, type: .withResponse)
        }
    }

    func updateConfiguration(_ config: DeviceConfiguration) async throws {
        Logger.shared.info("[OralableDevice] Configuration update requested")
    }

    func updateDeviceInfo() async throws {
        Logger.shared.info("[OralableDevice] Device info update requested")
    }
}
