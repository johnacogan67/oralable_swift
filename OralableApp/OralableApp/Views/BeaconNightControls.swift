//
//  BeaconNightControls.swift
//  OralableApp
//
//  Seat line, Start Night (30 s couple + worn), and morning sliders.
//

import SwiftUI
import OralableCore

struct BeaconNightControls: View {
    @EnvironmentObject var designSystem: DesignSystem
    @EnvironmentObject var deviceManager: DeviceManager
    @EnvironmentObject var recordingSessionManager: RecordingSessionManager
    @EnvironmentObject var dependencies: AppDependencies

    var startEnabled: Bool = true
    var disabledReason: String? = nil

    @State private var nightArmed = false
    @State private var checkingSeat = false
    @State private var secondsLeft = 30
    @State private var showSeatRetry = false
    @State private var showMorning = false
    @State private var seatTask: Task<Void, Never>?

    @State private var jawSoreness: Double = 0
    @State private var morningHeadache: Double = 0
    @State private var sleepRestfulness: Double = 5

    var body: some View {
        VStack(alignment: .leading, spacing: designSystem.spacing.sm) {
            Text(deviceManager.beaconSeatLocked ? "Seat: LOCKED" : "Seat: open")
                .font(designSystem.typography.headline)
                .foregroundColor(
                    deviceManager.beaconSeatLocked
                        ? designSystem.colors.success
                        : designSystem.colors.textPrimary
                )
            Text(seatDetail)
                .font(designSystem.typography.caption)
                .foregroundColor(designSystem.colors.textSecondary)

            if nightArmed {
                Button {
                    showMorning = true
                } label: {
                    Label("Finish Night", systemImage: "sunrise.fill")
                        .font(designSystem.typography.labelMedium)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(designSystem.colors.primaryBlack)
                        .foregroundColor(designSystem.colors.primaryWhite)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            } else {
                Button {
                    beginStartNight()
                } label: {
                    Label(
                        checkingSeat ? "Checking seat… \(secondsLeft)s" : "Start Night",
                        systemImage: "moon.stars.fill"
                    )
                    .font(designSystem.typography.labelMedium)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(startEnabled ? designSystem.colors.success.opacity(0.2) : designSystem.colors.gray200)
                    .foregroundColor(startEnabled ? designSystem.colors.textPrimary : designSystem.colors.textDisabled)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(!startEnabled || checkingSeat)
            }

            if let disabledReason, !startEnabled {
                Text(disabledReason)
                    .font(designSystem.typography.caption)
                    .foregroundColor(designSystem.colors.textSecondary)
            }
        }
        .onDisappear {
            seatTask?.cancel()
        }
        .alert("Seat not locked", isPresented: $showSeatRetry) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Start Night waited 30 seconds. The clip is not seated. It needs couple 2 and the worn flag. Reseat it on the temple and try again. The night was not started.")
        }
        .sheet(isPresented: $showMorning) {
            morningSheet
        }
    }

    private var seatDetail: String {
        let couple = deviceManager.beaconCoupleRaw.map(String.init) ?? "—"
        let worn = deviceManager.primaryFirmwareDeviceStatus?.worn == true ? "worn" : "not worn"
        return "couple \(couple) · \(worn)"
    }

    private func beginStartNight() {
        seatTask?.cancel()
        checkingSeat = true
        secondsLeft = 30
        let started = Date()
        seatTask = Task { @MainActor in
            while Date().timeIntervalSince(started) < 30 {
                if deviceManager.beaconSeatLocked {
                    deviceManager.applyWornPlacementForBodySession()
                    nightArmed = true
                    checkingSeat = false
                    Logger.shared.info("[BeaconNight] Start Night — seat locked, worn placement set")
                    return
                }
                secondsLeft = max(0, 30 - Int(Date().timeIntervalSince(started)))
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
            }
            checkingSeat = false
            showSeatRetry = true
            Logger.shared.info("[BeaconNight] Start Night timed out — night not started")
        }
    }

    private var morningSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: designSystem.spacing.lg) {
                sliderRow(title: "Jaw soreness", value: $jawSoreness)
                sliderRow(title: "Morning headache", value: $morningHeadache)
                sliderRow(title: "Sleep restfulness", value: $sleepRestfulness)
                Spacer()
            }
            .padding(designSystem.spacing.lg)
            .navigationTitle("Morning check-in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showMorning = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveMorning() }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func sliderRow(title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(title)  \(Int(value.wrappedValue)) / 10")
                .font(designSystem.typography.bodySmall)
                .foregroundColor(designSystem.colors.textPrimary)
            Slider(value: value, in: 0...10, step: 1)
        }
    }

    private func saveMorning() {
        let checkIn = BeaconMorningCheckIn(
            jawSoreness: jawSoreness,
            morningHeadache: morningHeadache,
            sleepRestfulness: sleepRestfulness,
            savedAt: Date()
        )
        let sessionStart = deviceManager.automaticRecordingSession?.sessionStartTime
        do {
            let pod = deviceManager.primaryMAMDeviceId().flatMap { DeviceType.podLabel(decimalId: $0) }
            let url = try BeaconNightFiles.save(checkIn, sessionStart: sessionStart, podName: pod)
            Logger.shared.info("[BeaconNight] Saved \(url.lastPathComponent)")
        } catch {
            Logger.shared.warning("[BeaconNight] metadata.json failed: \(error.localizedDescription)")
        }
        recordingSessionManager.recordMorningCheckIn(checkIn)
        dependencies.sensorDataProcessor.flushLiveHistoryToTempFileIfNonEmpty()
        SeenSampleLog.shared.flush()
        deviceManager.automaticRecordingSession?.endSession()
        Task { await FlushCSVCache.shared.warm() }
        nightArmed = false
        showMorning = false
    }
}
