//
//  DashboardView.swift
//  OralableApp
//
//  Main dashboard displaying real-time sensor data.
//
//  Features:
//  - Device connection status indicator with recording state
//  - PPG sensor card (IR waveform)
//  - Optional metric cards (EMG, Movement, Temperature, HR, SpO2, Battery)
//  - Demo mode banner when using virtual device
//  - Automatic recording status display (no manual button)
//
//  Data Flow:
//  Device → DeviceManager → DashboardViewModel → DashboardView
//
//  Recording:
//  - Recording is automatic - starts on BLE connect, stops on disconnect
//  - State indicator shows: DataStreaming (Black), Positioned (Green), Activity (Red)
//
//  Navigation:
//  - Tapping metric cards navigates to HistoricalView
//  - Profile icon opens ProfileView
//
//  Updated: January 29, 2026 - Removed manual recording button (automatic recording)
//

import SwiftUI
import Charts
import OralableCore

// MARK: - LazyView Helper
struct LazyView<Content: View>: View {
    let build: () -> Content
    init(_ build: @autoclosure @escaping () -> Content) {
        self.build = build
    }
    var body: Content {
        build()
    }
}

struct DashboardView: View {
    @EnvironmentObject var dependencies: AppDependencies
    @EnvironmentObject var designSystem: DesignSystem
    @EnvironmentObject var deviceManagerAdapter: DeviceManagerAdapter
    @EnvironmentObject var deviceManager: DeviceManager
    @EnvironmentObject var appStateManager: AppStateManager
    @EnvironmentObject var dashboardViewModel: DashboardViewModel
    @EnvironmentObject var recordingSessionManager: RecordingSessionManager
    @EnvironmentObject var firstLaunchManager: FirstLaunchManager
    @ObservedObject private var featureFlags = FeatureFlags.shared

    /// When true, Temporalis TFI + HOI chart are omitted (shown in the Health summary strip instead).
    var suppressTemporalisSummary: Bool = false

    /// When true, inserts Apple Health–style summary cards (TFI, SASHB) at the top of this scroll.
    var showAppleHealthSummary: Bool = false

    @State private var showingProfile = false
    @State private var showingDeviceDiscovery = false
    @State private var showingDualProtocolA = false
    @State private var dismissedErrorDescription: String?
    @State private var overnightReport: OvernightNightReportBuilder.Result?

    var body: some View {
        dashboardContent(viewModel: dashboardViewModel)
        .onAppear { refreshOvernightReport() }
        .onChange(of: recordingSessionManager.sessions.map(\.id)) { _ in
            refreshOvernightReport()
        }
        .onChange(of: deviceManager.lastError?.errorDescription) { newErrorDescription in
            // Reset dismissed state when a new different error arrives
            if newErrorDescription != dismissedErrorDescription {
                dismissedErrorDescription = nil
            }
        }
    }

    private func refreshOvernightReport() {
        guard featureFlags.showOvernightHypnogram else {
            overnightReport = nil
            return
        }
        let request = OvernightNightReportBuilder.capture(
            recordingSessionManager: dependencies.recordingSessionManager,
            automaticSessionStart: deviceManager.automaticRecordingSession?.sessionStartTime,
            liveHistory: dependencies.sensorDataProcessor.sensorDataHistory,
            sessionHistoryStore: dependencies.sessionHistoryStore,
            tfiPercent: deviceManagerAdapter.temporalisFatigueIndexPercent
        )
        Task {
            overnightReport = await OvernightNightReportBuilder.buildCached(request)
        }
    }

    @ViewBuilder
    private func dashboardContent(viewModel: DashboardViewModel) -> some View {
        let showClinicalOralable = appStateManager.showsOralableClinicalMetrics
        NavigationStack {
            ScrollView {
                VStack(spacing: designSystem.spacing.buttonPadding) {
                    if showAppleHealthSummary, appStateManager.showsOralableClinicalMetrics {
                        appleHealthSummarySection
                    }

                    BeaconNightControls()

                    // Error Banner
                    if let error = deviceManager.lastError,
                       error.errorDescription != dismissedErrorDescription {
                        ErrorBannerView(
                            title: error.errorDescription ?? "Error",
                            message: error.recoverySuggestion ?? "Please try again.",
                            isRecoverable: error.isRecoverable,
                            retryAction: error.isRecoverable ? {
                                Task {
                                    if let target = deviceManager.preferredOralableReconnectTarget() {
                                        try? await deviceManager.connect(to: target)
                                    }
                                }
                                dismissedErrorDescription = error.errorDescription
                            } : nil,
                            dismissAction: {
                                dismissedErrorDescription = error.errorDescription
                            }
                        )
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .animation(.easeInOut(duration: 0.3), value: deviceManager.lastError?.errorDescription)
                    }

                    // Demo Mode Banner
                    if featureFlags.demoModeEnabled {
                        HStack {
                            Image(systemName: "play.circle.fill")
                                .foregroundColor(designSystem.colors.warning)
                            Text("Demo Mode Active")
                                .font(designSystem.typography.caption)
                                .fontWeight(.medium)
                            Spacer()
                            Button("Disable") {
                                featureFlags.demoModeEnabled = false
                            }
                            .font(designSystem.typography.caption)
                            .foregroundColor(designSystem.colors.warning)
                        }
                        .padding(.horizontal, designSystem.spacing.buttonPadding)
                        .padding(.vertical, designSystem.spacing.sm)
                        .background(designSystem.colors.warning.opacity(0.1))
                        .cornerRadius(designSystem.cornerRadius.button)
                    }

                    // BLE Link Quality Banner (RSSI-based)
                    if let warning = viewModel.bleLinkWarning {
                        HStack(alignment: .top, spacing: designSystem.spacing.sm) {
                            Image(systemName: "wifi.exclamationmark")
                                .foregroundColor(designSystem.colors.warning)
                            Text(warning)
                                .font(designSystem.typography.caption)
                                .foregroundColor(designSystem.colors.textPrimary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, designSystem.spacing.buttonPadding)
                        .padding(.vertical, designSystem.spacing.sm)
                        .background(designSystem.colors.warning.opacity(0.12))
                        .cornerRadius(designSystem.cornerRadius.button)
                    }

                    // Dual device connection status indicator (now includes Movement)
                    deviceStatusIndicator(viewModel: viewModel)

                    if featureFlags.showDualProtocolA && !featureFlags.vitalsPhaseEnabled {
                        Button {
                            showingDualProtocolA = true
                        } label: {
                            HStack(spacing: designSystem.spacing.sm) {
                                Image(systemName: "waveform.path.ecg")
                                    .foregroundColor(designSystem.colors.textPrimary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Dual Protocol A")
                                        .font(designSystem.typography.bodySmall)
                                        .fontWeight(.semibold)
                                        .foregroundColor(designSystem.colors.textPrimary)
                                    Text("Research · MAM + ANR · ~6 min cues")
                                        .font(designSystem.typography.caption)
                                        .foregroundColor(designSystem.colors.textSecondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .foregroundColor(designSystem.colors.textTertiary)
                            }
                            .padding(.horizontal, designSystem.spacing.buttonPadding)
                            .padding(.vertical, designSystem.spacing.sm)
                            .background(designSystem.colors.backgroundSecondary)
                            .cornerRadius(designSystem.cornerRadius.button)
                        }
                        .buttonStyle(PlainButtonStyle())
                        .accessibilityLabel("Dual Protocol A research session")
                    }

                    if featureFlags.vitalsPhaseEnabled && viewModel.oralableConnected {
                        VitalsDeviceStatusCard(
                            heartRate: viewModel.heartRate,
                            heartRateQuality: deviceManagerAdapter.heartRateQuality,
                            spo2: viewModel.spO2,
                            spo2Quality: deviceManagerAdapter.spO2Quality,
                            placementMode: featureFlags.devicePlacementMode,
                            rssi: viewModel.bleRSSI
                        )
                    }

                    if featureFlags.showOvernightHypnogram {
                        OvernightMorningCardView(result: overnightReport)
                    }

                    // Recording State Indicator (automatic recording)
                    if viewModel.isConnected && !featureFlags.vitalsPhaseEnabled {
                        RecordingStateIndicator(
                            state: viewModel.currentRecordingState,
                            isCalibrated: viewModel.isCalibrated,
                            calibrationProgress: viewModel.calibrationProgress,
                            eventCount: viewModel.eventCount,
                            duration: viewModel.formattedDuration
                        )
                        .padding(.vertical, designSystem.spacing.sm)
                    }

                    if showClinicalOralable && !suppressTemporalisSummary && !featureFlags.vitalsPhaseEnabled {
                        TFIFatigueGaugeView(valuePercent: deviceManagerAdapter.temporalisFatigueIndexPercent)
                        let hourlySorted = dependencies.sessionHistoryStore.segmentByHour.values.sorted { $0.hourIndex < $1.hourIndex }
                        let chartModel = TemporalisAnalysisChart.build(
                            from: dependencies.sensorDataProcessor.sensorDataHistory,
                            hourlyRescue: hourlySorted,
                            scope: .day
                        )
                        TemporalisAnalysisChart(
                            lineSeries: chartModel.line,
                            rescuePerHour: chartModel.bars,
                            hypoxiaMarkers: chartModel.markers,
                            detailCaption: chartModel.detailCaption
                        )
                    }

                    // PPG Card (Oralable) - Shows IR sensor data
                    NavigationLink(destination: LazyView(
                        HistoricalView(metricType: "IR Activity")
                            .environmentObject(designSystem)
                            .environmentObject(dependencies.recordingSessionManager)
                    )) {
                        HealthMetricCard(
                            icon: "waveform.path.ecg",
                            title: "PPG Sensor",
                            value: viewModel.oralableConnected ? String(format: "%.0f", max(0, viewModel.ppgIRValue)) : "N/A",
                            unit: viewModel.oralableConnected ? "MAM IR" : "Not Connected",
                            color: .purple,
                            sparklineData: viewModel.ppgHistory,
                            showChevron: true
                        )
                    }
                    .buttonStyle(PlainButtonStyle())

                    // EMG Card (ANR M40) - CONDITIONAL
                    if featureFlags.showEMGCard {
                        NavigationLink(destination: LazyView(
                            HistoricalView(metricType: "EMG Activity")
                                .environmentObject(designSystem)
                                .environmentObject(dependencies.recordingSessionManager)
                        )) {
                            HealthMetricCard(
                                icon: "bolt.fill",
                                title: "EMG Sensor",
                                value: viewModel.anrConnected ? String(format: "%.0f", max(0, viewModel.emgValue)) : "N/A",
                                unit: viewModel.anrConnected ? "ANR M40 µV" : "Not Connected",
                                color: .blue,
                                sparklineData: viewModel.emgHistory,
                                showChevron: true
                            )
                        }
                        .buttonStyle(PlainButtonStyle())
                    }

                    if viewModel.oralableConnected && viewModel.anrConnected {
                        NavigationLink(destination: LazyView(
                            HistoricalView(metricType: "EMG Activity")
                                .environmentObject(designSystem)
                                .environmentObject(dependencies.recordingSessionManager)
                        )) {
                            HealthMetricCard(
                                icon: "percent",
                                title: "EMG activity",
                                value: String(format: "%.0f", max(0, viewModel.emgActivityPercent)),
                                unit: "ANR · vs session peak",
                                color: .teal,
                                sparklineData: [],
                                showChevron: true
                            )
                        }
                        .buttonStyle(PlainButtonStyle())
                    }

                    // Movement card - CONDITIONAL - Now shows g-units
                    if featureFlags.showMovementCard {
                        NavigationLink(destination: LazyView(
                            HistoricalView(metricType: "Movement")
                                .environmentObject(designSystem)
                                .environmentObject(dependencies.recordingSessionManager)
                        )) {
                            MovementMetricCard(
                                value: viewModel.isConnected ? formatMovementInG(viewModel: viewModel) : "N/A",
                                unit: viewModel.isConnected ? "g" : "",
                                statusText: viewModel.isConnected ? (viewModel.isMoving ? "Active" : "Still") : "Not Connected",
                                isActive: viewModel.isMoving,
                                isConnected: viewModel.isConnected,
                                sparklineData: Array(viewModel.accelerometerData.suffix(20)),
                                threshold: ThresholdSettings.shared.movementThreshold,
                                showChevron: true
                            )
                        }
                        .buttonStyle(PlainButtonStyle())
                    }

                    // Heart Rate card - CONDITIONAL
                    if featureFlags.showHeartRateCard {
                        HeartRateView(
                            wornStatus: Binding(get: { viewModel.wornStatus }, set: { viewModel.wornStatus = $0 }),
                            heartRateResult: Binding(get: { viewModel.currentHRResult }, set: { viewModel.currentHRResult = $0 })
                        )
                    }

                    // SpO2 card - CONDITIONAL (Oralable REV10 clinical path only)
                    if featureFlags.showSpO2Card && showClinicalOralable {
                        NavigationLink(destination: LazyView(
                            HistoricalView(metricType: "SpO2")
                                .environmentObject(designSystem)
                                .environmentObject(dependencies.recordingSessionManager)
                        )) {
                            HealthMetricCard(
                                icon: "lungs.fill",
                                title: "Blood Oxygen",
                                value: viewModel.spO2 > 0 ? "\(viewModel.spO2)" : "N/A",
                                unit: viewModel.spO2 > 0 ? "%" : "",
                                color: .cyan,
                                sparklineData: [],
                                showChevron: true
                            )
                        }
                        .buttonStyle(PlainButtonStyle())
                    }

                    // Temperature card - CONDITIONAL (with history navigation)
                    if featureFlags.showTemperatureCard {
                        NavigationLink(destination: LazyView(
                            HistoricalView(metricType: "Temperature")
                                .environmentObject(designSystem)
                                .environmentObject(dependencies.recordingSessionManager)
                        )) {
                            HealthMetricCard(
                                icon: "thermometer",
                                title: "Temperature",
                                value: viewModel.temperature > 0 ? String(format: "%.1f", viewModel.temperature) : "N/A",
                                unit: viewModel.temperature > 0 ? "°C" : "",
                                color: .orange,
                                sparklineData: [],
                                showChevron: true
                            )
                        }
                        .buttonStyle(PlainButtonStyle())
                    }

                    // Battery card - CONDITIONAL (no history)
                    if featureFlags.showBatteryCard {
                        HealthMetricCard(
                            icon: batteryIcon(level: viewModel.batteryLevel, charging: viewModel.isCharging),
                            title: "Battery",
                            value: viewModel.batteryLevel > 0 ? "\(Int(viewModel.batteryLevel))" : "N/A",
                            unit: batteryUnit(level: viewModel.batteryLevel),
                            color: batteryColor(level: viewModel.batteryLevel),
                            sparklineData: [],
                            showChevron: false
                        )
                        if let usage = deviceManager.primaryBatteryUsage {
                            Text(usage.summary)
                                .font(designSystem.typography.captionSmall)
                                .foregroundColor(designSystem.colors.textTertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.horizontal, designSystem.spacing.md)
                .padding(.top, designSystem.spacing.sm)
            }
            .background(designSystem.colors.backgroundSecondary)
            .navigationTitle("Dashboard")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: { showingDeviceDiscovery = true }) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(designSystem.typography.body)
                            .foregroundColor(designSystem.colors.textPrimary)
                    }
                    .accessibilityLabel("Manage devices")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: { showingProfile = true }) {
                        Image(systemName: "person.circle")
                            .font(designSystem.typography.h3)
                            .foregroundColor(designSystem.colors.textPrimary)
                    }
                    .accessibilityLabel("Profile")
                }
            }
            .sheet(isPresented: $showingDeviceDiscovery) {
                DeviceDiscoveryView()
                    .environmentObject(deviceManager)
                    .environmentObject(designSystem)
            }
            .sheet(isPresented: $showingProfile) {
                ProfileView()
                    .environmentObject(designSystem)
                    .environmentObject(dependencies.authenticationManager)
                    .environmentObject(dependencies.subscriptionManager)
                    .environmentObject(dependencies)
                    .environmentObject(dependencies.sharedDataManager)
                    .environmentObject(firstLaunchManager)
            }
            .sheet(isPresented: $showingDualProtocolA) {
                DualProtocolASessionView()
                    .environmentObject(deviceManager)
                    .environmentObject(designSystem)
                    .environmentObject(dashboardViewModel)
            }
        }
    }

    // MARK: - Apple Health–style summary (home)

    private var sashbSessionTotal: Double {
        dependencies.sessionHistoryStore.segmentByHour.values.map(\.sashbHypoxicBurden).reduce(0, +)
    }

    @ViewBuilder
    private var appleHealthSummarySection: some View {
        VStack(alignment: .leading, spacing: designSystem.spacing.md) {
            Text(Date(), format: .dateTime.weekday(.wide).month().day())
                .font(designSystem.typography.caption)
                .foregroundColor(designSystem.colors.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text("Summary")
                .font(designSystem.typography.h2)
                .foregroundColor(designSystem.colors.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(alignment: .top, spacing: designSystem.spacing.md) {
                TFIFatigueGaugeView(valuePercent: deviceManagerAdapter.temporalisFatigueIndexPercent)
                    .frame(maxWidth: .infinity)
                hypoxicBurdenSummaryCard
                    .frame(maxWidth: .infinity)
            }
            .fixedSize(horizontal: false, vertical: true)

            NavigationLink {
                HistoricalMetricDetailView()
                    .environmentObject(dependencies)
                    .environmentObject(designSystem)
                    .environmentObject(dependencies.appleHealthManager)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Temporalis HOI")
                            .font(designSystem.typography.labelMedium)
                            .foregroundColor(designSystem.colors.textPrimary)
                        Text("Hour, day, and week trends")
                            .font(designSystem.typography.captionSmall)
                            .foregroundColor(designSystem.colors.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundColor(designSystem.colors.textTertiary)
                }
                .padding(designSystem.spacing.md)
                .background(designSystem.colors.backgroundPrimary)
                .cornerRadius(designSystem.cornerRadius.card)
                .designShadow(.small)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, designSystem.spacing.md)
    }

    private var hypoxicBurdenSummaryCard: some View {
        VStack(alignment: .leading, spacing: designSystem.spacing.sm) {
            HStack {
                Image(systemName: "lungs.fill")
                    .foregroundColor(designSystem.colors.info)
                Text("Hypoxic burden")
                    .font(designSystem.typography.labelMedium)
                    .foregroundColor(designSystem.colors.textPrimary)
            }
            Text(sashbSessionTotal > 0.01 ? String(format: "%.0f", sashbSessionTotal) : "—")
                .font(designSystem.typography.displaySmall)
                .foregroundColor(designSystem.colors.textPrimary)
            Text("SASHB")
                .font(designSystem.typography.caption)
                .foregroundColor(designSystem.colors.textSecondary)
            Text("Integral of SpO₂ below 90% (%·s) this session.")
                .font(designSystem.typography.captionSmall)
                .foregroundColor(designSystem.colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(designSystem.spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(designSystem.colors.backgroundPrimary)
        .cornerRadius(designSystem.cornerRadius.card)
        .designShadow(.small)
    }

    /// `-D961` when the chip id is known, so the wordmark reads MAM-D961.
    private var podNameSuffix: String {
        guard let label = connectedPodLabel, label.count > 3 else { return "" }
        return String(label.dropFirst(3))
    }

    private var connectedPodLabel: String? {
        deviceManager.primaryMAMDeviceId().flatMap { DeviceType.podLabel(decimalId: $0) }
    }

    // MARK: - Device Status Indicator (Simplified - matches Devices screen)
    private func deviceStatusIndicator(viewModel: DashboardViewModel) -> some View {
        let persistenceManager = DevicePersistenceManager.shared

        return VStack(spacing: designSystem.spacing.sm) {
            // Oralable Device - show if connected OR previously paired OR demo mode enabled
            // Only show "Ready" when actually connected (not just when demo mode is enabled)
            if viewModel.oralableConnected || persistenceManager.hasOralableDevicePaired() || featureFlags.demoModeEnabled {
                HStack {
                    Circle()
                        .fill(viewModel.oralableConnected ? designSystem.colors.success : designSystem.colors.gray400)
                        .frame(width: 10, height: 10)

                    MAMNameText(suffix: podNameSuffix)
                        .font(designSystem.typography.bodySmall)

                    Spacer()

                    Text(viewModel.oralableConnected ? "Ready" : "Not Connected")
                        .font(designSystem.typography.bodySmall)
                        .foregroundColor(viewModel.oralableConnected ? designSystem.colors.success : designSystem.colors.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(connectedPodLabel ?? "MAM"), \(viewModel.oralableConnected ? "Ready" : "Not Connected")")
            }

            // ANR M40 Device - only show if previously paired (not in demo mode)
            if !featureFlags.vitalsPhaseEnabled,
               persistenceManager.hasANRDevicePaired() && !featureFlags.demoModeEnabled {
                HStack {
                    Circle()
                        .fill(viewModel.anrConnected ? designSystem.colors.success : designSystem.colors.gray400)
                        .frame(width: 10, height: 10)

                    Text("ANR M40")
                        .font(designSystem.typography.bodySmall)

                    Spacer()

                    Text(viewModel.anrConnected ? "Ready" : "Not Connected")
                        .font(designSystem.typography.bodySmall)
                        .foregroundColor(viewModel.anrConnected ? designSystem.colors.success : designSystem.colors.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("ANR M40 device, \(viewModel.anrConnected ? "Ready" : "Not Connected")")
            }
        }
        .padding(designSystem.spacing.md)
        .background(designSystem.colors.backgroundPrimary)
        .cornerRadius(designSystem.cornerRadius.card)
        .designShadow(.small)
    }

    // MARK: - Helper Functions
    
    private func batteryUnit(level: Double) -> String {
        guard level > 0 else { return "" }
        if let mv = deviceManager.primaryBatteryMillivolts {
            return "% · \(mv) mV"
        }
        return "%"
    }

    private func batteryIcon(level: Double, charging: Bool) -> String {
        if charging { return "battery.100.bolt" }
        if level <= 0 { return "battery.0" }  // N/A or unavailable
        if level > 75 { return "battery.100" }
        if level > 50 { return "battery.75" }
        if level > 25 { return "battery.50" }
        return "battery.25"
    }

    private func batteryColor(level: Double) -> Color {
        if level <= 0 { return designSystem.colors.gray400 }  // N/A or unavailable
        if level < 20 { return designSystem.colors.error }
        if level < 50 { return designSystem.colors.warning }
        return designSystem.colors.success
    }

    /// Calculate and format movement magnitude in g-units
    /// Raw accelerometer values are in LSB units (±2g range = 16384 LSB/g)
    private func formatMovementInG(viewModel: DashboardViewModel) -> String {
        let x = Double(viewModel.accelXRaw)
        let y = Double(viewModel.accelYRaw)
        let z = Double(viewModel.accelZRaw)
        
        // Calculate magnitude and convert to g-units
        // LIS2DTW12 at ±2g has 16384 LSB/g sensitivity
        let magnitude = sqrt(x*x + y*y + z*z) / 16384.0
        
        return String(format: "%.2f", magnitude)
    }

    /// Format movement value for display (legacy - used for variability)
    /// Shows values in K notation for large numbers (e.g., 1.5K instead of 1500)
    private func formatMovementValue(_ value: Double) -> String {
        if value >= 1000 {
            return String(format: "%.1fK", value / 1000)
        } else if value >= 100 {
            return String(format: "%.0f", value)
        } else if value >= 10 {
            return String(format: "%.1f", value)
        } else {
            return String(format: "%.2f", value)
        }
    }
}

// MARK: - Preview
struct DashboardView_Previews: PreviewProvider {
    static var previews: some View {
        let designSystem = DesignSystem()
        let appState = AppStateManager()
        let sensorStore = SensorDataStore()
        let recordingSession = RecordingSessionManager()
        let historicalData = HistoricalDataManager(sensorDataProcessor: SensorDataProcessor.shared)
        let authManager = AuthenticationManager()
        let subscription = SubscriptionManager()
        let device = DeviceManager()
        let sessionHistoryStore = SessionHistoryStore()
        recordingSession.sessionHistoryStore = sessionHistoryStore
        sessionHistoryStore.attach(recordingManager: recordingSession, deviceManager: device)
        let sharedData = SharedDataManager(
            authenticationManager: authManager,
            sensorDataProcessor: SensorDataProcessor.shared
        )

        let dependencies = AppDependencies(
            authenticationManager: authManager,
            recordingSessionManager: recordingSession,
            historicalDataManager: historicalData,
            sensorDataStore: sensorStore,
            subscriptionManager: subscription,
            deviceManager: device,
            sensorDataProcessor: SensorDataProcessor.shared,
            sessionHistoryStore: sessionHistoryStore,
            appStateManager: appState,
            sharedDataManager: sharedData,
            designSystem: designSystem
        )

        return DashboardView()
            .withDependencies(dependencies)
            .environmentObject(designSystem)
            .environmentObject(FirstLaunchManager())
    }
}
