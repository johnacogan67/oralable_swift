//
//  ShareView.swift
//  OralableApp
//
//  Data export and sharing screen.
//
//  Features:
//  - Export sensor data to CSV format
//  - Export events to CSV format (event-based recording)
//  - Share via iOS share sheet (AirDrop, Files, etc.)
//  - Export file history display
//  - Data summary (record count, date range)
//
//  Export Options:
//  - Columns based on enabled dashboard cards
//  - Timestamp, PPG, Accelerometer, Temperature, HR, SpO2
//  - Filename includes user ID and timestamp
//
//  Future: Professional sharing via CloudKit (when enabled)
//
//  Updated: December 13, 2025 - Changed Export to Share terminology
//  Updated: January 12, 2026 - Added event-based export option
//

import SwiftUI
import Foundation
import UniformTypeIdentifiers
import OralableCore

/// Export type for sharing data
enum ExportType: String, CaseIterable {
    case events = "Events Only"
    case continuous = "All Samples"

    var description: String {
        switch self {
        case .events:
            return "Export detected events (smaller file)"
        case .continuous:
            return "Export all sensor samples (larger file)"
        }
    }
}

struct ShareView: View {
    @EnvironmentObject var designSystem: DesignSystem
    @EnvironmentObject var sharedDataManager: SharedDataManager
    @EnvironmentObject var dependencies: AppDependencies
    @ObservedObject var sensorDataProcessor: SensorDataProcessor
    @ObservedObject var deviceManager: DeviceManager
    @ObservedObject private var featureFlags = FeatureFlags.shared
    @ObservedObject private var eventSettings = EventSettings.shared

    @State private var shareCode: String = ""
    @State private var isGeneratingCode = false
    @State private var showCopiedFeedback = false
    @State private var showingFileExporter = false
    @State private var exportDocument: CSVDocument?
    @State private var exportFilename = "mam_export.csv"
    @State private var showError = false
    @State private var errorMessage = ""
    @State private var isSharing = false
    @State private var shareProgress: String = ""
    @State private var exportType: ExportType = .events
    @State private var overnightReport: OvernightNightReportBuilder.Result?
    @State private var isPreparingNight = false
    @State private var isExportingNight = false
    @State private var nightLoad: Task<OvernightNightReportBuilder.Result, Never>?
    @State private var nightToken = 0

    var body: some View {
        NavigationStack {
            List {
                if !featureFlags.vitalsPhaseEnabled {
                    protocolBValidationSection
                }

                if !featureFlags.vitalsPhaseEnabled
                    || featureFlags.requireProtocolASetup
                    || dependencies.sessionHistoryStore.protocolASetupExport != nil {
                    protocolASetupSection
                }

                seenSampleSection

                // Share CSV section - ALWAYS SHOWN
                shareCSVSection

                clinicalTemporalisPDFSection

                // Share with Professional section - CONDITIONAL (CloudKit sharing)
                if featureFlags.showCloudKitShare {
                    shareCodeSection
                    sharedWithSection
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Share")
            .navigationBarTitleDisplayMode(.large)
            .onAppear { refreshOvernightReport() }
            .fileExporter(
                isPresented: $showingFileExporter,
                document: exportDocument,
                contentType: .commaSeparatedText,
                defaultFilename: exportFilename
            ) { result in
                switch result {
                case .success(let url):
                    Logger.shared.info("[ShareView] ✅ Saved to Files: \(url.lastPathComponent)")
                case .failure(let error):
                    errorMessage = error.localizedDescription
                    showError = true
                }
                exportDocument = nil
            }
            .alert("Error", isPresented: $showError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(errorMessage)
            }
        }
        .task {
            // Only generate share code if CloudKit sharing is enabled
            if featureFlags.showCloudKitShare {
                if shareCode.isEmpty {
                    await generateAndSaveShareCode()
                }
                // Refresh shared professionals list
                sharedDataManager.loadSharedProfessionals()

                // Sync current sensor data to CloudKit for professional access
                await sharedDataManager.uploadCurrentDataForSharing()
            }
        }
    }

    // MARK: - Seen samples (parser file)
    private var seenSampleSection: some View {
        Section {
            exportActionRow(
                title: "Share seen-sample file",
                subtitle: "Red, infrared, green, and accel, written as each packet arrives.",
                systemImage: "waveform.path.ecg",
                isBusy: isSharing,
                action: shareSeenSampleFile
            )
        } header: {
            Text("Night file")
        } footer: {
            Text("Send this after a night. Share joins every seen-sample file from the last 24 hours, so a restart does not drop the earlier hours.")
        }
    }

    private func shareSeenSampleFile() {
        Task { @MainActor in
            isSharing = true
            shareProgress = "Preparing..."
            let url = await Task.detached(priority: .userInitiated) {
                SeenSampleLog.shared.fileForNightShare()
            }.value
            isSharing = false
            shareProgress = ""
            guard let url else {
                errorMessage = "No seen-sample file yet. Connect the clip and wait for packets."
                showError = true
                return
            }
            if !SharePresentationSupport.presentShareSheet(items: [url]) {
                errorMessage = "The share sheet did not open. Tap Share seen-sample file again."
                showError = true
            }
        }
    }

    // MARK: - Share CSV Section
    private var shareCSVSection: some View {
        Section {
            // Export type picker
            Picker("Export Type", selection: $exportType) {
                ForEach(ExportType.allCases, id: \.self) { type in
                    Text(type.rawValue).tag(type)
                }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: designSystem.spacing.sm, leading: 0, bottom: designSystem.spacing.sm, trailing: 0))

            exportActionRow(
                title: isSharing ? "Sharing..." : "Share Data as CSV",
                subtitle: isSharing && !shareProgress.isEmpty ? shareProgress : "AirDrop, Mail, WhatsApp, etc.",
                systemImage: "square.and.arrow.up",
                isBusy: isSharing,
                action: shareCSV
            )

            exportActionRow(
                title: "Save CSV to Files",
                subtitle: "Pick iCloud Drive or On My iPhone folder",
                systemImage: "folder",
                isBusy: isSharing,
                action: saveCSVToFiles
            )
        } header: {
            Text("Share")
        } footer: {
            exportFooterText
        }
    }

    private var exportFooterText: Text {
        switch exportType {
        case .events:
            let eventCount = dependencies.dashboardViewModel.currentEventSession?.eventCount ?? 0
            return Text("Export \(eventCount) detected events (fast, small file)")
        case .continuous:
            return Text("Sends seen-sample files from the last 24 hours, including hours written before a restart.")
        }
    }

    // MARK: - Protocol A Setup pack (Setup Mode → General Mode)
    private var protocolASetupSection: some View {
        Section {
            if let record = dependencies.sessionHistoryStore.protocolASetupExport {
                HStack {
                    Text("Latest pack")
                        .foregroundColor(designSystem.colors.textSecondary)
                    Spacer()
                    Text(record.sessionTimestamp)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundColor(designSystem.colors.textPrimary)
                }
                HStack {
                    Text("Samples")
                        .foregroundColor(designSystem.colors.textSecondary)
                    Spacer()
                    Text("\(record.sampleCount)")
                        .font(.system(.body, design: .monospaced))
                }

                exportActionRow(
                    title: isSharing ? "Sharing…" : "Share Protocol A Setup pack",
                    subtitle: "EDF + sidecar (AirDrop, Mail, Files)",
                    systemImage: "square.and.arrow.up",
                    isBusy: isSharing,
                    action: shareProtocolASetupPack
                )

                exportActionRow(
                    title: "Save Protocol A pack to Files",
                    subtitle: "Documents/ProtocolASetup on device",
                    systemImage: "folder",
                    isBusy: isSharing,
                    action: saveProtocolASetupPackToFiles
                )
            } else {
                Text("No Protocol A Setup pack yet. Complete Setup Mode once to create an EDF export.")
                    .font(designSystem.typography.footnote)
                    .foregroundColor(designSystem.colors.textSecondary)
            }
        } header: {
            Text("Protocol A Setup")
        } footer: {
            Text("Training protocol (~6 min). Optional research QC — not required for a Beacon night. Wellness only.")
        }
    }

    private func shareProtocolASetupPack() {
        Task {
            await presentProtocolASetupExport { urls in
                SharePresentationSupport.presentShareSheet(items: urls)
            }
        }
    }

    private func saveProtocolASetupPackToFiles() {
        Task {
            await presentProtocolASetupExport { urls in
                SharePresentationSupport.presentSaveToFiles(urls: urls)
            }
        }
    }

    private func presentProtocolASetupExport(present: @escaping ([URL]) -> Void) async {
        await MainActor.run {
            isSharing = true
            shareProgress = "Loading Protocol A pack…"
        }
        defer {
            Task { @MainActor in
                isSharing = false
                shareProgress = ""
            }
        }
        guard let urls = await MainActor.run(body: {
            dependencies.sessionHistoryStore.protocolASetupShareURLs()
        }), !urls.isEmpty else {
            await MainActor.run {
                errorMessage = "Protocol A Setup files are missing. Re-run Setup or check Files → MAM Diagnostics → ProtocolASetup."
                showError = true
            }
            return
        }
        await MainActor.run {
            Logger.shared.info("[ShareView] Protocol A Setup share \(urls.map(\.lastPathComponent).joined(separator: ", "))")
            present(urls)
        }
    }

    // MARK: - Protocol B validation log (pilot / self_validate.py)
    private var protocolBValidationSection: some View {
        Section {
            Button(action: prepareProtocolBSession) {
                HStack {
                    Image(systemName: "figure.walk.motion")
                        .foregroundColor(designSystem.colors.success)
                        .frame(width: designSystem.spacing.xl)
                    VStack(alignment: .leading, spacing: designSystem.spacing.xxs) {
                        Text("Prepare Protocol B session")
                            .font(designSystem.typography.body)
                            .foregroundColor(designSystem.colors.textPrimary)
                        Text("Sets Worn on temple — pad or tape, then connect")
                            .font(designSystem.typography.footnote)
                            .foregroundColor(designSystem.colors.textSecondary)
                    }
                    Spacer()
                    if featureFlags.protocolBSessionPrepared {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(designSystem.colors.success)
                    }
                }
            }
            .buttonStyle(PlainButtonStyle())

            HStack {
                Text("BLE log lines")
                    .foregroundColor(designSystem.colors.textSecondary)
                Spacer()
                Text("\(NRFConnectBLELogger.shared.lineCount())")
                    .font(.system(.body, design: .monospaced))
            }

            exportActionRow(
                title: isSharing ? "Preparing…" : "Share Protocol B validation log",
                subtitle: "AirDrop, Mail, WhatsApp, etc.",
                systemImage: "square.and.arrow.up",
                isBusy: isSharing,
                action: exportProtocolBValidationLog
            )

            exportActionRow(
                title: "Save Protocol B log to Files",
                subtitle: "Pick iCloud Drive or On My iPhone folder",
                systemImage: "folder",
                isBusy: isSharing,
                action: saveProtocolBValidationLogToFiles
            )
        } header: {
            Text("Protocol B validation")
        } footer: {
            Text("Tap Prepare before each structured session. Do not tap Scan on Devices during recording — it can erase the BLE log. If Share fails, use Save to Files. Exports also remain in the app Documents folder (Files → On My iPhone → MAM Diagnostics).")
        }
    }

    private func exportActionRow(
        title: String,
        subtitle: String,
        systemImage: String,
        isBusy: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack {
                if isBusy {
                    ProgressView()
                        .frame(width: designSystem.spacing.icon, height: designSystem.spacing.icon)
                        .frame(width: designSystem.spacing.xl)
                } else {
                    Image(systemName: systemImage)
                        .font(designSystem.typography.headline)
                        .foregroundColor(designSystem.colors.info)
                        .frame(width: designSystem.spacing.xl)
                }

                VStack(alignment: .leading, spacing: designSystem.spacing.xxs) {
                    Text(title)
                        .font(designSystem.typography.body)
                        .foregroundColor(designSystem.colors.textPrimary)
                    Text(subtitle)
                        .font(designSystem.typography.footnote)
                        .foregroundColor(designSystem.colors.textSecondary)
                }

                Spacer()

                if !isBusy {
                    Image(systemName: "chevron.right")
                        .font(designSystem.typography.buttonSmall)
                        .foregroundColor(designSystem.colors.textTertiary)
                }
            }
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isBusy)
    }

    private func prepareProtocolBSession() {
        deviceManager.prepareProtocolBSession()
    }

    private func exportProtocolBValidationLog() {
        Task {
            await presentProtocolBExport { url in
                SharePresentationSupport.presentShareSheet(items: [url])
            }
        }
    }

    private func saveProtocolBValidationLogToFiles() {
        Task {
            await presentProtocolBExport { url in
                presentSaveToFiles(url)
            }
        }
    }

    private func presentProtocolBExport(present: @escaping (URL) -> Void) async {
        await MainActor.run {
            isSharing = true
            shareProgress = "Writing validation log…"
        }
        defer {
            Task { @MainActor in
                isSharing = false
                shareProgress = ""
            }
        }
        do {
            let url = try ValidationLogExporter.exportNRFConnectLog(
                filename: ValidationLogExporter.pilotFilename()
            )
            await MainActor.run {
                Logger.shared.info("[ShareView] ✅ Protocol B validation log: \(url.lastPathComponent)")
                present(url)
            }
        } catch {
            await MainActor.run {
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    @MainActor
    private func presentSaveToFiles(_ url: URL) {
        // Primary: system file exporter (folder picker). Fallback: document picker from root VC.
        do {
            let content = try String(contentsOf: url, encoding: .utf8)
            exportFilename = url.lastPathComponent
            exportDocument = CSVDocument(csvContent: content)
            DispatchQueue.main.async {
                showingFileExporter = true
            }
        } catch {
            Logger.shared.warning("[ShareView] fileExporter prep failed, using document picker: \(error.localizedDescription)")
            SharePresentationSupport.presentSaveToFiles(urls: [url])
        }
    }

    // MARK: - Clinical Temporalis PDF
    private var clinicalTemporalisPDFSection: some View {
        Section {
            if featureFlags.showOvernightHypnogram {
                VStack(alignment: .leading, spacing: designSystem.spacing.sm) {
                    Text(overnightReport?.isSimulated == true
                        ? "Simulated night. Device labels only — not a recorded night. Not a sleep-apnea index."
                        : "State hypnogram — very useful overnight measure")
                        .font(designSystem.typography.bodySmall)
                        .foregroundColor(designSystem.colors.textSecondary)
                    StateHypnogramView(
                        analysis: overnightReport?.analysis,
                        caption: "In-app adaptation of FIG-CO-025 (TEMPORALIS_20260724)"
                    )
                }
                .listRowInsets(EdgeInsets(
                    top: designSystem.spacing.sm,
                    leading: designSystem.spacing.md,
                    bottom: designSystem.spacing.sm,
                    trailing: designSystem.spacing.md
                ))
            }

            if isPreparingNight || isExportingNight {
                HStack(spacing: designSystem.spacing.sm) {
                    ProgressView()
                    Text(isExportingNight ? "Writing the PDF and EDF" : "Reading the night")
                        .font(designSystem.typography.bodySmall)
                        .foregroundColor(designSystem.colors.textSecondary)
                }
            }

            Button(action: exportClinicalTemporalisPDF) {
                HStack {
                    Image(systemName: "doc.richtext")
                        .foregroundColor(designSystem.colors.info)
                        .frame(width: designSystem.spacing.xl)
                    VStack(alignment: .leading, spacing: designSystem.spacing.xxs) {
                        Text("Export night pack — Clinical Temporalis PDF")
                            .font(designSystem.typography.body)
                            .foregroundColor(designSystem.colors.textPrimary)
                        Text("PDF, 50 Hz EDF+ (red, IR, green, accel), and a frame-gap sidecar. Phone stays linked. Wellness — not a diagnosis.")
                            .font(designSystem.typography.captionSmall)
                            .foregroundColor(designSystem.colors.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .foregroundColor(designSystem.colors.textTertiary)
                }
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(isExportingNight)
        } header: {
            Text("Clinical report")
        }
    }

    private func nightRequest() -> OvernightNightReportBuilder.Request {
        OvernightNightReportBuilder.capture(
            recordingSessionManager: dependencies.recordingSessionManager,
            automaticSessionStart: dependencies.deviceManager.automaticRecordingSession?.sessionStartTime,
            liveHistory: sensorDataProcessor.sensorDataHistory,
            sessionHistoryStore: dependencies.sessionHistoryStore,
            tfiPercent: dependencies.deviceManagerAdapter.temporalisFatigueIndexPercent
        )
    }

    private func refreshOvernightReport() {
        let request = nightRequest()
        isPreparingNight = true
        nightToken += 1
        let token = nightToken
        let task = Task { await OvernightNightReportBuilder.buildCached(request) }
        nightLoad = task
        Task {
            let result = await task.value
            guard token == nightToken else { return }
            overnightReport = result
            isPreparingNight = false
        }
    }

    private func exportClinicalTemporalisPDF() {
        guard !isExportingNight else { return }
        isExportingNight = true
        let request = nightRequest()
        let ready = isPreparingNight ? nil : overnightReport
        let pending = nightLoad
        let tail = sensorDataProcessor.sensorDataHistory
        let shareOn = featureFlags.showCloudKitShare || featureFlags.showShareWithProfessional
        let sync = shareOn ? shareCode.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let patientName = dependencies.authenticationManager.displayName
        let appVersion = Bundle.main.mamAppVersionStamp
        let firmware = dependencies.deviceManager.primaryFirmwareVersion() ?? ""
        let deviceId = dependencies.deviceManager.primaryMAMDeviceId() ?? ""
        var calURL: URL?
        if let name = dependencies.sessionHistoryStore.temporalisSleepCalibration?.rawCalibrationCSVFileName {
            calURL = try? SessionHistoryStore.researchCalibrationURL(fileName: name)
        }
        Task {
            let built: OvernightNightReportBuilder.Result
            if let ready {
                built = ready
            } else if let pending {
                built = await pending.value
            } else {
                built = await OvernightNightReportBuilder.buildCached(request)
            }
            overnightReport = built
            isPreparingNight = false
            let payload = ClinicalReportPayload(
                patient: .loadFromUserDefaults(),
                patientName: patientName,
                dateOfStudy: built.window.start,
                clinicianSyncCode: sync,
                spO2ClenchCorrelation: ClinicalReportGenerator.smokingGunCorrelation(hourly: built.hourlySegments),
                tfiPercent: built.tfiPercent,
                generatedAt: Date(),
                hourlySegments: built.hourlySegments,
                nightAnalysis: built.analysis,
                isSimulated: built.isSimulated,
                appVersion: appVersion,
                firmwareVersion: firmware,
                deviceId: deviceId,
                heartSummary: built.heartSummaryLine,
                morningCheckIn: BeaconNightFiles.latest()
            )
            let samples = built.samples
            let includeEvents = built.analysis != nil
            do {
                var items = try await Task.detached(priority: .userInitiated) {
                    var urls = try ClinicalReportGenerator.writeResearchShareItems(
                        payload: payload,
                        calibrationRawCSV: calURL,
                        includeEventCSV: includeEvents,
                        nightSamples: samples
                    )
                    if let pack = await PaperARawExport.writeNightPack(tail: tail) {
                        urls.append(pack.edf)
                        urls.append(pack.sidecar)
                    }
                    if let seen = SeenSampleLog.shared.fileForNightShare() {
                        urls.append(seen)
                    }
                    return urls
                }.value
                if let meta = BeaconNightFiles.latestFileURL() {
                    items.append(meta)
                }
                let note: String?
                if built.analysis == nil {
                    note = "PDF exported with hourly rollups only. No sample stream found for bout-level charts — keep recording, or wait for memory-flush CSVs."
                } else if !built.isBeaconFeasible {
                    note = "Night pack exported. Wear \(built.wearHoursText). Beacon evaluable is ≥4 h (6 h better). This night still counts for QC if you send the PDF."
                } else {
                    note = nil
                }
                let presented = SharePresentationSupport.presentShareSheet(items: items) {
                    guard let note else { return }
                    errorMessage = note
                    showError = true
                }
                if !presented {
                    errorMessage = "The share sheet did not open. Tap Export night pack again."
                    showError = true
                }
            } catch {
                errorMessage = error.localizedDescription
                showError = true
            }
            isExportingNight = false
        }
    }

    // MARK: - Share Code Section
    private var shareCodeSection: some View {
        Section {
            VStack(alignment: .leading, spacing: designSystem.spacing.buttonPadding) {
                Text("Your Share Code")
                    .font(designSystem.typography.bodySmall)
                    .foregroundColor(designSystem.colors.textSecondary)

                HStack {
                    if isGeneratingCode {
                        ProgressView()
                            .frame(height: 38)
                    } else {
                        Text(shareCode.isEmpty ? "------" : shareCode)
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                            .foregroundColor(designSystem.colors.textPrimary)
                    }

                    Spacer()

                    Button(action: copyShareCode) {
                        Image(systemName: showCopiedFeedback ? "checkmark" : "doc.on.doc")
                            .font(designSystem.typography.headline)
                            .foregroundColor(showCopiedFeedback ? designSystem.colors.success : designSystem.colors.info)
                    }
                    .buttonStyle(PlainButtonStyle())
                    .disabled(shareCode.isEmpty)
                }

                Text("Give this code to your healthcare professional to share your data")
                    .font(designSystem.typography.footnote)
                    .foregroundColor(designSystem.colors.textSecondary)

                // Regenerate button
                Button(action: {
                    Task { await generateAndSaveShareCode() }
                }) {
                    HStack {
                        Image(systemName: "arrow.clockwise")
                        Text("Generate New Code")
                    }
                    .font(designSystem.typography.bodySmall)
                    .foregroundColor(designSystem.colors.info)
                }
                .disabled(isGeneratingCode)
            }
            .padding(.vertical, designSystem.spacing.sm)
        } header: {
            Text("Share with Professional")
        } footer: {
            Text("Code expires in 48 hours")
        }
    }

    // MARK: - Shared With Section
    private var sharedWithSection: some View {
        Section {
            if sharedDataManager.sharedProfessionals.isEmpty {
                Text("No one has access to your data")
                    .foregroundColor(designSystem.colors.textSecondary)
            } else {
                ForEach(sharedDataManager.sharedProfessionals) { professional in
                    HStack {
                        Image(systemName: "person.circle.fill")
                            .font(.system(size: 32))
                            .foregroundColor(designSystem.colors.info)

                        VStack(alignment: .leading, spacing: designSystem.spacing.xxs) {
                            Text(professional.professionalName ?? professional.professionalID)
                                .font(designSystem.typography.body)
                                .foregroundColor(designSystem.colors.textPrimary)

                            Text("Has access")
                                .font(designSystem.typography.footnote)
                                .foregroundColor(designSystem.colors.textSecondary)
                        }

                        Spacer()

                        Button("Remove") {
                            removeConnection(professional)
                        }
                        .font(designSystem.typography.bodySmall)
                        .foregroundColor(designSystem.colors.error)
                    }
                    .padding(.vertical, designSystem.spacing.xs)
                }
            }
        } header: {
            Text("Shared With")
        }
    }

    // MARK: - Actions
    
    private func generateAndSaveShareCode() async {
        await MainActor.run { isGeneratingCode = true }
        
        do {
            let code = try await sharedDataManager.createShareInvitation()
            await MainActor.run {
                shareCode = code
                isGeneratingCode = false
            }
            Logger.shared.info("[ShareView] ✅ Share code created and saved to CloudKit: \(code)")
        } catch {
            Logger.shared.error("[ShareView] ❌ Failed to create share invitation: \(error)")
            await MainActor.run {
                isGeneratingCode = false
                errorMessage = "Failed to create share code: \(error.localizedDescription)"
                showError = true
            }
        }
    }

    private func copyShareCode() {
        UIPasteboard.general.string = shareCode
        showCopiedFeedback = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            showCopiedFeedback = false
        }
    }

    private func removeConnection(_ professional: SharedProfessional) {
        Task {
            try? await sharedDataManager.revokeAccessForProfessional(professionalID: professional.professionalID)
        }
    }

    // MARK: - Share CSV (Optimized)
    private func shareCSV() {
        Task {
            await exportCSV { url in
                SharePresentationSupport.presentShareSheet(items: [url])
            }
        }
    }

    private func saveCSVToFiles() {
        Task {
            await exportCSV { url in
                presentSaveToFiles(url)
            }
        }
    }

    private func exportCSV(present: @escaping (URL) -> Void) async {
        await MainActor.run {
            isSharing = true
            shareProgress = "Preparing..."
        }

        var url: URL? = nil

        switch exportType {
        case .events:
            url = await generateEventCSVFile()
        case .continuous:
            url = await generateCSVFileOptimized()
        }

        await MainActor.run {
            isSharing = false
            shareProgress = ""
            if let url {
                present(url)
            }
        }
    }

    /// Generate CSV file from cached events (fast export)
    private func generateEventCSVFile() async -> URL? {
        let dashboardVM = dependencies.dashboardViewModel

        // Prefer automatic recording session events (StateTransitionEvent) if available.
        if let autoSession = deviceManager.automaticRecordingSession {
            let events = autoSession.getTodayEvents()
            if !events.isEmpty {
                Logger.shared.info("[ShareView] 📊 Starting state-event CSV export with \(events.count) events")

                let csvContent = StateEventCSVExporter.exportToCSV(events: events)
                let fileManager = FileManager.default
                let exportDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Exports", isDirectory: true)
                if !fileManager.fileExists(atPath: exportDirectory.path) {
                    try? fileManager.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
                }

                let dateFormatter = DateFormatter()
                dateFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
                let timestamp = dateFormatter.string(from: Date())
                let filename = "mam_events_state_\(timestamp).csv"
                let fileURL = exportDirectory.appendingPathComponent(filename)

                do {
                    if fileManager.fileExists(atPath: fileURL.path) {
                        try fileManager.removeItem(at: fileURL)
                    }
                    try csvContent.write(to: fileURL, atomically: true, encoding: .utf8)
                    Logger.shared.info("[ShareView] ✅ State-event CSV export complete: \(fileURL.lastPathComponent)")
                    return fileURL
                } catch {
                    Logger.shared.error("[ShareView] ❌ Failed to write state-event CSV: \(error)")
                }
            }
        }

        // Fallback to legacy event session export.
        if let session = dashboardVM.currentEventSession, !session.events.isEmpty {
            let events = session.events
            Logger.shared.info("[ShareView] 📊 Starting legacy event CSV export with \(events.count) events")

            let options = EventCSVExporter.ExportOptions(
                includeTemperature: featureFlags.showTemperatureCard,
                includeHR: featureFlags.showHeartRateCard,
                includeSpO2: featureFlags.showSpO2Card,
                includeSleep: false
            )

            if let url = CSVExportManager.shared.exportEvents(events, options: options) {
                Logger.shared.info("[ShareView] ✅ Legacy event CSV export complete: \(url.lastPathComponent)")
                return url
            }
        }

        await MainActor.run {
            errorMessage = "No events to export yet. Try clenching/grinding for a few seconds after calibration."
            showError = true
        }
        return nil
    }

    /// Optimized CSV generation using array join instead of string concatenation
    /// This is O(n) instead of O(n²) for string operations
    /// Only exports columns for metrics that have visible dashboard cards
    private func generateCSVFileOptimized() async -> URL? {
        // Join every seen-sample file from the last 24 hours. fileURL() is only this launch.
        if let seen = await Task.detached(priority: .userInitiated, operation: {
            SeenSampleLog.shared.fileForNightShare()
        }).value {
            Logger.shared.info("[ShareView] CSV share from seen-sample night file: \(seen.lastPathComponent)")
            return seen
        }

        // Spill the live ring, then build the Documents file from every flush plus the tail.
        await AutoFlushService.shared.flushNow()
        let tail = await MainActor.run { sensorDataProcessor.sensorDataHistory }
        if let archived = NightArchive.writeHistoryCSV(tail: tail, force: true) {
            Logger.shared.info("[ShareView] CSV share from night archive: \(archived.lastPathComponent)")
            return archived
        }

        // Snapshot history on the main actor to avoid racing the UI/Combine thread.
        let sensorData = await MainActor.run { sensorDataProcessor.sensorDataHistory }
        let totalCount = sensorData.count

        guard totalCount > 0 else {
            await MainActor.run {
                errorMessage = "No data to share"
                showError = true
            }
            return nil
        }

        Logger.shared.info("[ShareView] 📊 Starting CSV share with \(totalCount) records")
        let startTime = Date()

        // Get current feature flag settings for conditional columns
        let includeMovement = featureFlags.showMovementCard
        let includeTemperature = featureFlags.showTemperatureCard
        let includeHeartRate = featureFlags.showHeartRateCard
        let includeBattery = featureFlags.showBatteryCard

        // Build header based on enabled features
        var headerParts = ["Timestamp", "Device_Type", "EMG", "PPG_IR", "Raw_Ambient_IR", "PPG_Red", "PPG_Green"]
        if includeMovement {
            headerParts.append(contentsOf: ["Accel_X", "Accel_Y", "Accel_Z"])
        }
        if includeTemperature {
            headerParts.append("Temperature")
        }
        if includeBattery {
            headerParts.append("Battery")
        }
        if includeHeartRate {
            headerParts.append("Heart_Rate")
        }

        let dateFormatter = ISO8601DateFormatter()

        // Get user identifier (first 8 chars of Apple ID for brevity)
        // User ID is persisted in UserDefaults by AuthenticationManager
        let userIdentifier: String
        if let userID = UserDefaults.standard.string(forKey: "userID"), !userID.isEmpty {
            // Use first 8 characters of the Apple ID user identifier
            userIdentifier = String(userID.prefix(8))
        } else {
            // Fallback for guest users or unauthenticated state
            userIdentifier = "guest"
        }

        let fileName = "mam_data_\(userIdentifier)_\(Int(Date().timeIntervalSince1970)).csv"

        // Save to Documents directory (for History view to find)
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fileURL = documentsURL.appendingPathComponent(fileName)

        do {
            await MainActor.run { shareProgress = "Writing file..." }

            // Stream to disk to reduce peak memory and avoid blocking the main thread.
            FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: nil)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }

            if let headerData = (headerParts.joined(separator: ",") + "\n").data(using: .utf8) {
                handle.write(headerData)
            }

            let progressEvery = 5000
            var processedCount = 0

            for data in sensorData {
                let timestamp = dateFormatter.string(from: data.timestamp)

                // Device type determines which columns get data
                let deviceTypeName: String
                let emgValue: Int32
                let ppgIRValue: Int32

                switch data.deviceType {
                case .anr:
                    deviceTypeName = "ANR M40"
                    emgValue = data.ppg.ir
                    ppgIRValue = 0
                case .oralable:
                    deviceTypeName = "MAM"
                    emgValue = 0
                    ppgIRValue = data.ppg.ir
                case .demo:
                    deviceTypeName = "Demo"
                    emgValue = 0
                    ppgIRValue = data.ppg.ir
                }

                var rowParts: [String] = [
                    timestamp,
                    deviceTypeName,
                    String(emgValue),
                    String(ppgIRValue),
                    String(ppgIRValue),
                    String(data.ppg.red),
                    String(data.ppg.green)
                ]

                if includeMovement {
                    rowParts.append(contentsOf: [
                        String(data.accelerometer.x),
                        String(data.accelerometer.y),
                        String(data.accelerometer.z)
                    ])
                }
                if includeTemperature {
                    rowParts.append(String(data.temperature.celsius))
                }
                if includeBattery {
                    rowParts.append(String(data.battery.percentage))
                }
                if includeHeartRate {
                    let heartRate = data.heartRate?.bpm ?? 0
                    rowParts.append(String(heartRate))
                }

                if let rowData = (rowParts.joined(separator: ",") + "\n").data(using: .utf8) {
                    handle.write(rowData)
                }

                processedCount += 1
                if processedCount % progressEvery == 0 {
                    let progress = Double(processedCount) / Double(totalCount) * 100
                    await MainActor.run {
                        shareProgress = "Processing \(processedCount)/\(totalCount) (\(Int(progress))%)"
                    }
                    await Task.yield()
                }
            }

            let elapsed = Date().timeIntervalSince(startTime)
            let columnCount = headerParts.count
            Logger.shared.info("[ShareView] ✅ CSV share complete: \(fileName) | \(totalCount) records | \(columnCount) columns | \(String(format: "%.2f", elapsed))s")

            return fileURL
        } catch {
            Logger.shared.error("[ShareView] ❌ Failed to create CSV: \(error.localizedDescription)")
            await MainActor.run {
                errorMessage = "Failed to save CSV: \(error.localizedDescription)"
                showError = true
            }
            return nil
        }
    }
}

extension Bundle {
    var mamAppVersionStamp: String {
        let short = infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(short) (\(build))"
    }
}

// MARK: - CSV Document for File Export
struct CSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }

    var csvContent: String

    init(csvContent: String) {
        self.csvContent = csvContent
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let string = String(data: data, encoding: .utf8) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        csvContent = string
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let data = csvContent.data(using: .utf8) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return FileWrapper(regularFileWithContents: data)
    }
}
