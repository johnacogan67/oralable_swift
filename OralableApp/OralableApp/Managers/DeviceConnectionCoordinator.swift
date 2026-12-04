//
//  DeviceConnectionCoordinator.swift
//  OralableApp
//
//  Extracted from DeviceManager.swift - handles BLE device connection lifecycle.
//
//  Responsibilities:
//  - Handling device connected/disconnected callbacks
//  - Service and characteristic discovery flow
//  - Connection and disconnection actions
//  - Demo device connection handling
//  - Reconnection cancellation
//  - Async timeout helper for BLE operations
//

import Foundation
import CoreBluetooth
import Combine
import OralableCore

// MARK: - Device Connection Management

extension DeviceManager {

    // MARK: - Connection Handlers

    // Day 1 & Day 2: Updated to use async discovery flow
    func handleDeviceConnected(peripheral: CBPeripheral) {
        Logger.shared.info("[DeviceManager] Device connected: \(peripheral.name ?? "Unknown")")

        // Keep isConnecting true until discovery reaches .ready / .failed (prevents duplicate Connect taps).

        // Update connection readiness to .connected
        updateDeviceReadiness(peripheral.identifier, to: .connected)

        // Update device info
        if let index = discoveredDevices.firstIndex(where: { $0.peripheralIdentifier == peripheral.identifier }) {
            discoveredDevices[index].connectionState = .connected

            // Add to connected devices if not already there
            if !connectedDevices.contains(where: { $0.id == discoveredDevices[index].id }) {
                connectedDevices.append(discoveredDevices[index])
            }

            // Set as primary if none set
            if primaryDevice == nil {
                primaryDevice = discoveredDevices[index]
            }

            // Remember this device for auto-reconnect
            persistenceManager.rememberDevice(
                id: peripheral.identifier.uuidString,
                name: discoveredDevices[index].name
            )
        }

        // Start RSSI polling for connected peripherals
        let connectedPeripherals = connectedDevices.compactMap { deviceInfo -> CBPeripheral? in
            guard let peripheralId = deviceInfo.peripheralIdentifier else { return nil }
            return devices[peripheralId]?.peripheral
        }
        backgroundWorker.startRSSIPolling(for: connectedPeripherals)

        // Start Day 2 async discovery flow (single-flight per peripheral)
        startDiscoveryFlowIfNeeded(for: peripheral)
    }

    // Day 2: Async service and characteristic discovery with notification enabling
    func discoverServicesAndCharacteristics(peripheral: CBPeripheral) async {
        guard let device = devices[peripheral.identifier] else {
            Logger.shared.error("[DeviceManager] ❌ Device not found in devices dictionary")
            return
        }

        let traceId = String(peripheral.identifier.uuidString.prefix(8))
        let flowStartedAt = Date()
        Logger.shared.info("[DeviceManager][BLETrace \(traceId)] ▶️ Discovery flow started for \(peripheral.name ?? "Unknown")")

        // Guard against race condition: peripheral may disconnect before this task runs
        guard peripheral.state == .connected else {
            Logger.shared.warning("[DeviceManager][BLETrace \(traceId)] Peripheral disconnected before discovery could start")
            updateDeviceReadiness(peripheral.identifier, to: .disconnected)
            return
        }

        // Clear any prior pending continuations before starting a new flow (reconnect churn safety).
        if let oralableDevice = device as? OralableDevice {
            oralableDevice.cancelPendingContinuations()
        }

        do {
            // Step 1: Discover services (10-second timeout)
            let step1Start = Date()
            Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 1/5 discoverServices() start")
            updateDeviceReadiness(peripheral.identifier, to: .discoveringServices)
            try await withTimeout(seconds: 10) {
                try await device.discoverServices()
            }
            Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 1/5 discoverServices() done in \(Int(Date().timeIntervalSince(step1Start) * 1000))ms")

            guard peripheral.state == .connected else {
                Logger.shared.warning("[DeviceManager][BLETrace \(traceId)] Peripheral disconnected during service discovery")
                updateDeviceReadiness(peripheral.identifier, to: .disconnected)
                return
            }
            updateDeviceReadiness(peripheral.identifier, to: .servicesDiscovered)

            // Step 2: Discover characteristics (10-second timeout)
            let step2Start = Date()
            Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 2/5 discoverCharacteristics() start")
            updateDeviceReadiness(peripheral.identifier, to: .discoveringCharacteristics)
            try await withTimeout(seconds: 10) {
                try await device.discoverCharacteristics()
            }
            Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 2/5 discoverCharacteristics() done in \(Int(Date().timeIntervalSince(step2Start) * 1000))ms")

            guard peripheral.state == .connected else {
                Logger.shared.warning("[DeviceManager][BLETrace \(traceId)] Peripheral disconnected during characteristic discovery")
                updateDeviceReadiness(peripheral.identifier, to: .disconnected)
                return
            }
            updateDeviceReadiness(peripheral.identifier, to: .characteristicsDiscovered)

            // nRF Connect order: device ID (005) → firmware (006) → battery CCC, then streaming CCCs.
            if let oralableDevice = device as? OralableDevice {
                do {
                    let deviceId = try await withTimeout(seconds: 5) {
                        try await oralableDevice.readDeviceId()
                    }
                    Logger.shared.info("[DeviceManager][BLETrace \(traceId)] Device ID: \(deviceId)")
                    noteMAMDeviceId(deviceId)
                } catch {
                    Logger.shared.warning("[DeviceManager][BLETrace \(traceId)] ⚠️ Device ID read skipped: \(error.localizedDescription)")
                }

                let firmwareReadStart = Date()
                Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 3/5 readFirmwareVersion() start")
                let version = try await withTimeout(seconds: 5) {
                    try await oralableDevice.readFirmwareVersion()
                }
                Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 3/5 readFirmwareVersion() done in \(Int(Date().timeIntervalSince(firmwareReadStart) * 1000))ms -> \(version)")
                applyDiscoveredFirmwareVersion(peripheralId: peripheral.identifier, version: version)
                if FirmwareGate.isOralableVersionOutdated(version) {
                    lastError = .firmwareUpdateRequired(
                        requiredMinimum: FirmwareGate.minimumOralableSemanticVersion,
                        reported: version
                    )
                    oralableFirmwareBlockedPeripheralIds.insert(peripheral.identifier)
                    isConnecting = false
                    updateDeviceReadiness(peripheral.identifier, to: .failed("Firmware update required"))
                    bleService?.disconnect(from: peripheral)
                    return
                }
                oralableFirmwareBlockedPeripheralIds.remove(peripheral.identifier)

                // Apply placement before streaming CCCs so bench connects stay in connect-probe / off-body policy.
                do {
                    try resolvePilotPlacementOnConnect(oralable: oralableDevice)
                    Logger.shared.info(
                        "[DeviceManager][BLETrace \(traceId)] Pre-notify placement: \(FeatureFlags.shared.devicePlacementMode.title)"
                    )
                } catch {
                    Logger.shared.warning(
                        "[DeviceManager][BLETrace \(traceId)] ⚠️ Pre-notify placement skipped: \(error.localizedDescription)"
                    )
                }

                // Ask for the long supervision timeout before the notify storm. The firmware
                // request on connect is often still the short iOS default; waiting until 8s
                // after ready never runs if the link dies during discovery.
                do {
                    try oralableDevice.requestFirmwareConnParamUpdate()
                    Logger.shared.info("[DeviceManager][BLETrace \(traceId)] Pre-notify conn param update")
                } catch {
                    Logger.shared.warning(
                        "[DeviceManager][BLETrace \(traceId)] ⚠️ Pre-notify conn param update skipped: \(error.localizedDescription)"
                    )
                }
                try await Task.sleep(nanoseconds: 400_000_000)

                do {
                    try await withTimeout(seconds: 10) {
                        try await oralableDevice.enableDeferredDiscoverySubscriptions()
                    }
                } catch {
                    oralableDevice.cancelPendingContinuations()
                    throw error
                }
            }

            // Step 4: nRF Connect–aligned staggered notifications (battery already enabled).
            let notifyStart = Date()
            Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 4/5 enableNRFAlignedStreamingNotifications() start")
            updateDeviceReadiness(peripheral.identifier, to: .enablingNotifications)

            if let oralableDevice = device as? OralableDevice {
                do {
                    try await withTimeout(seconds: 30) {
                        try await oralableDevice.enableNRFAlignedStreamingNotifications()
                    }
                } catch {
                    oralableDevice.cancelPendingContinuations()
                    throw error
                }
            } else {
                try await withTimeout(seconds: 10) {
                    try await device.enableNotifications()
                }
            }
            Logger.shared.debug("[DeviceManager][BLETrace \(traceId)] Step 4/5 notifications done in \(Int(Date().timeIntervalSince(notifyStart) * 1000))ms")

            if let oralableDevice = device as? OralableDevice {
                scheduleDeferredConnParamUpdate(for: oralableDevice, traceId: traceId)
            }

            guard peripheral.state == .connected else {
                Logger.shared.warning("[DeviceManager][BLETrace \(traceId)] Peripheral disconnected during notification setup")
                updateDeviceReadiness(peripheral.identifier, to: .disconnected)
                return
            }

            // Device is now ready!
            updateDeviceReadiness(peripheral.identifier, to: .ready)
            backgroundWorker.noteLinkReady(for: peripheral.identifier)
            if device is OralableDevice {
                clearStaleConnectionBanner()
            }
            isConnecting = false
            Logger.shared.info("[DeviceManager][BLETrace \(traceId)] ✅ Device fully ready in \(Int(Date().timeIntervalSince(flowStartedAt) * 1000))ms")

            // Automatic recording follows Oralable clinical capture only — ANR/secondary
            // readiness must not start or resume the overnight session.
            if AutomaticRecordingCapturePolicy.shouldStartOrResume(for: device.deviceType) {
                automaticRecordingSession?.onDeviceConnected()
            }

        } catch {
            Logger.shared.error("[DeviceManager][BLETrace \(traceId)] ❌ Discovery failed after \(Int(Date().timeIntervalSince(flowStartedAt) * 1000))ms: \(error.localizedDescription)")
            isConnecting = false
            updateDeviceReadiness(peripheral.identifier, to: .failed(error.localizedDescription))
        }
    }

    private func startDiscoveryFlowIfNeeded(for peripheral: CBPeripheral) {
        let id = peripheral.identifier

        // If a discovery task is already running, do not start another.
        if let existing = discoveryFlowTasks[id], !existing.isCancelled {
            Logger.shared.warning("[DeviceManager][BLETrace \(String(id.uuidString.prefix(8)))] ⚠️ Discovery already in progress - skipping duplicate start")
            return
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.discoverServicesAndCharacteristics(peripheral: peripheral)
            await MainActor.run {
                self.discoveryFlowTasks[id] = nil
            }
        }
        discoveryFlowTasks[id] = task
    }

    /// A drop sets `lastError` for the banner. Reconnect used to leave that banner up.
    /// Clear only link-down errors once an Oralable is ready again.
    func clearStaleConnectionBanner() {
        switch lastError {
        case .connectionLost, .disconnected, .connectionFailed, .notConnected:
            Logger.shared.info("[DeviceManager] Link ready; clearing stale connection banner")
            lastError = nil
        default:
            break
        }
    }

    func handleDeviceDisconnected(peripheral: CBPeripheral, error: Error?) {
        if let error = error {
            Logger.shared.warning("[DeviceManager] Device disconnected with error: \(error.localizedDescription)")
            lastError = .connectionLost
        } else {
            Logger.shared.info("[DeviceManager] Device disconnected: \(peripheral.name ?? "Unknown")")
        }

        isConnecting = false

        if let oralable = devices[peripheral.identifier] as? OralableDevice {
            backgroundWorker.setDeviceOffBody(false, for: peripheral.identifier)
        }
        if primaryDevice?.peripheralIdentifier == peripheral.identifier {
            primaryFirmwareDeviceStatus = nil
            primaryBatteryMillivolts = nil
            primaryBatteryUsage = nil
        }

        // Update readiness state
        updateDeviceReadiness(peripheral.identifier, to: .disconnected)

        // Cancel any in-flight discovery flow task and clear pending continuations.
        discoveryFlowTasks[peripheral.identifier]?.cancel()
        discoveryFlowTasks[peripheral.identifier] = nil
        if let device = devices[peripheral.identifier] as? OralableDevice {
            device.cancelPendingContinuations()
        }

        // Update device states
        if let index = discoveredDevices.firstIndex(where: { $0.peripheralIdentifier == peripheral.identifier }) {
            discoveredDevices[index].connectionState = .disconnected
        }

        connectedDevices.removeAll { $0.peripheralIdentifier == peripheral.identifier }

        if primaryDevice?.peripheralIdentifier == peripheral.identifier {
            primaryDevice = connectedDevices.first
        }

        // Pause automatic recording only when no Oralable remains ready. A secondary ANR
        // (or secondary Oralable) drop must not gate processSensorData / expire the session
        // while the clinical primary is still streaming.
        syncAutomaticRecordingAfterDisconnect()

        // Reconnection handling is centralized in BLEBackgroundWorker's BLE event subscription.
        // Avoid invoking worker handlers here to prevent duplicate reconnection scheduling.
    }

    /// Whether any Oralable peripheral is fully ready for clinical capture.
    func hasReadyOralableDevice() -> Bool {
        AutomaticRecordingCapturePolicy.hasReadyOralable(
            connectedDevices: connectedDevices,
            readiness: deviceReadiness
        )
    }

    /// Pause the automatic session only after the last ready Oralable disappears.
    func syncAutomaticRecordingAfterDisconnect() {
        guard !hasReadyOralableDevice() else { return }
        automaticRecordingSession?.onDeviceDisconnected()
    }

    /// Cancel all ongoing reconnection attempts
    func cancelAllReconnections() {
        backgroundWorker.cancelAllReconnections()
        Logger.shared.debug("[DeviceManager] Cancelled all reconnection attempts via background worker")
    }

    /// Vitals pilot: keep auto-reconnect alive in background when an Oralable clip is remembered.
    var shouldKeepBackgroundReconnect: Bool {
        guard FeatureFlags.shared.vitalsPhaseEnabled else { return false }
        return persistenceManager.getRememberedDevices().contains {
            DeviceType.isMAMClipName($0.name)
        }
    }

    // MARK: - Connection Actions

    /// Poll until a peripheral reaches `.ready` / `.failed` or times out.
    func waitForDeviceReadiness(_ peripheralId: UUID, timeoutSeconds: TimeInterval) async -> ConnectionReadiness {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            let readiness = deviceReadiness[peripheralId] ?? .disconnected
            switch readiness {
            case .ready, .failed:
                return readiness
            default:
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        return deviceReadiness[peripheralId] ?? .disconnected
    }

    // CORRECTED METHOD - Using peripheralIdentifier as dictionary key
    func connect(to deviceInfo: DeviceInfo) async throws {
        Logger.shared.info("[DeviceManager] Connecting to device: \(deviceInfo.name)")

        // Check if this is the demo device
        if deviceInfo.type == .demo {
            Logger.shared.info("[DeviceManager] 🎭 Connecting to demo device")
            isConnecting = true

            // Update device state to connecting
            if let index = discoveredDevices.firstIndex(where: { $0.type == .demo }) {
                discoveredDevices[index].connectionState = .connecting
            }

            // Scan marks the demo device discovered after a delay. A connect tap can
            // land first; playback must still start, and the row must read Ready.
            DemoDataProvider.shared.isDiscovered = true
            DemoDataProvider.shared.simulateConnect()

            // Wait for connection to complete
            try await Task.sleep(nanoseconds: 600_000_000) // 0.6 seconds

            // Move demo device from discovered to connected
            if let index = discoveredDevices.firstIndex(where: { $0.type == .demo }) {
                var connectedDemo = discoveredDevices[index]
                connectedDemo.connectionState = .connected
                connectedDemo.connectionReadiness = .ready

                // Add to connected devices
                if !connectedDevices.contains(where: { $0.type == .demo }) {
                    connectedDevices.append(connectedDemo)
                }
                if let demoId = connectedDemo.peripheralIdentifier {
                    updateDeviceReadiness(demoId, to: .ready)
                }

                // Remove from discovered
                discoveredDevices.remove(at: index)
            }

            isConnecting = false
            Logger.shared.info("[DeviceManager] 🎭 Demo device connected and moved to connectedDevices")
            return
        }

        // CRITICAL FIX: Use peripheralIdentifier, not deviceInfo.id
        guard let peripheralId = deviceInfo.peripheralIdentifier else {
            throw DeviceError.invalidPeripheral("Device has no peripheral identifier")
        }

        guard let device = devices[peripheralId] else {
            Logger.shared.error("[DeviceManager] Device not found in registry")
            throw DeviceError.invalidPeripheral("Device not found in registry")
        }

        guard let peripheral = device.peripheral else {
            throw DeviceError.invalidPeripheral("Device has no peripheral")
        }

        if peripheral.state == .connected {
            Logger.shared.info("[DeviceManager] Already connected to \(deviceInfo.name) — ensuring discovery flow only")
            if isConnecting == false {
                isConnecting = true
            }
            startDiscoveryFlowIfNeeded(for: peripheral)
            return
        }

        if peripheral.state == .connecting {
            if connectAttemptStartedAt[peripheralId] == nil {
                connectAttemptStartedAt[peripheralId] = Date()
            }
            let age = Date().timeIntervalSince(connectAttemptStartedAt[peripheralId] ?? Date())
            if age < 10 {
                Logger.shared.info(
                    "[DeviceManager] Connect already in progress for \(deviceInfo.name) (\(Int(age))s) — leaving it"
                )
                return
            }
            Logger.shared.warning(
                "[DeviceManager] Stale CoreBluetooth connecting state for \(deviceInfo.name) — cancelling and retrying"
            )
            if let central = bleService as? BLECentralManager {
                central.clearPendingConnection(for: peripheralId)
            }
            bleService?.disconnect(from: peripheral)
            try await Task.sleep(nanoseconds: 400_000_000)
        }

        isConnecting = true

        // Update state
        if let index = discoveredDevices.firstIndex(where: { $0.peripheralIdentifier == peripheralId }) {
            discoveredDevices[index].connectionState = .connecting
        }

        updateDeviceReadiness(peripheralId, to: .connecting)

        // Cancel any existing reconnection attempts on manual connect
        backgroundWorker.cancelReconnection(for: peripheralId)
        if isScanning {
            Logger.shared.info("[DeviceManager] 🛑 Stopping scan before connect to reduce discovery pressure")
            stopScanning()
        }

        // Connect via BLE manager
        connectAttemptStartedAt[peripheralId] = Date()
        bleService?.connect(to: peripheral)
    }

    func disconnect(from deviceInfo: DeviceInfo) async {
        Logger.shared.info("[DeviceManager] Disconnecting from device: \(deviceInfo.name)")

        // Check if this is the demo device
        if deviceInfo.type == .demo {
            Logger.shared.info("[DeviceManager] 🎭 Disconnecting from demo device")
            DemoDataProvider.shared.disconnect()

            // Remove from connected devices
            connectedDevices.removeAll { $0.type == .demo }
            Logger.shared.info("[DeviceManager] 🎭 Demo device removed from connectedDevices")
            return
        }

        guard let peripheralId = deviceInfo.peripheralIdentifier,
              let device = devices[peripheralId],
              let peripheral = device.peripheral else {
            Logger.shared.error("[DeviceManager] Device or peripheral not found")
            return
        }

        // Cancel any pending reconnection attempts for this device via background worker
        backgroundWorker.cancelReconnection(for: peripheralId)

        // Cancel pending continuations to prevent hangs
        if let oralableDevice = device as? OralableDevice {
            oralableDevice.cancelPendingContinuations()
        }

        bleService?.disconnect(from: peripheral)

        // Stop data collection
        await device.stopDataCollection()
    }

    func disconnectAll() {
        Logger.shared.info("[DeviceManager] Disconnecting all devices")

        for deviceInfo in connectedDevices {
            Task {
                await disconnect(from: deviceInfo)
            }
        }

        // Also disconnect demo device if connected
        if DemoDataProvider.shared.isConnected {
            Logger.shared.info("[DeviceManager] 🎭 Also disconnecting demo device")
            DemoDataProvider.shared.disconnect()
            DemoDataProvider.shared.resetDiscovery()
            connectedDevices.removeAll { $0.type == .demo }
            discoveredDevices.removeAll { $0.type == .demo }
        }

        // Cancel all reconnection attempts
        cancelAllReconnections()
    }

    /// Disconnect demo device and reset its state (called when demo mode is disabled)
    func disconnectDemoDevice() {
        if DemoDataProvider.shared.isConnected {
            Logger.shared.info("[DeviceManager] 🎭 Disconnecting demo device (demo mode disabled)")
            DemoDataProvider.shared.disconnect()
        }
        DemoDataProvider.shared.resetDiscovery()

        // Remove demo device from both lists
        connectedDevices.removeAll { $0.type == .demo }
        discoveredDevices.removeAll { $0.type == .demo }
    }

    // MARK: - Timeout Helper

    // Day 2: Timeout helper for async operations (safe unwrap fix)
    func withTimeout<T>(seconds: TimeInterval, operation: @escaping () async throws -> T) async throws -> T {
        return try await withThrowingTaskGroup(of: T.self) { group in
            // Add the actual operation
            group.addTask {
                try await operation()
            }

            // Add a timeout task
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw DeviceError.timeout
            }

            // Return the first one to complete (safe unwrap)
            guard let result = try await group.next() else {
                throw DeviceError.timeout
            }
            group.cancelAll()
            return result
        }
    }

    /// Request 10s supervision after the link is stable (immediate update during CCC setup can drop iOS).
    func scheduleDeferredConnParamUpdate(for oralable: OralableDevice, traceId: String) {
        Task { [weak oralable] in
            do {
                try await Task.sleep(nanoseconds: 8_000_000_000)
            } catch {
                return
            }
            guard let oralable,
                  let peripheral = oralable.peripheral,
                  peripheral.state == .connected else {
                return
            }
            do {
                try oralable.requestFirmwareConnParamUpdate()
                Logger.shared.info("[DeviceManager][BLETrace \(traceId)] Deferred conn param update (8s post-ready)")
            } catch {
                Logger.shared.warning("[DeviceManager][BLETrace \(traceId)] Deferred conn param update skipped: \(error.localizedDescription)")
            }
        }
    }
}
