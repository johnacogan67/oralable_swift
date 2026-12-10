//
//  SleepSoundMonitor.swift
//  OralableApp
//
//  Marks snore, grind, or other from the iPhone microphone during a recording
//  the user has agreed to. Stores the time and the label. Does not store the
//  recording. Does not score apnea and does not confirm tooth contact.
//

import AVFoundation
import Foundation

enum SleepSoundLabel: String {
    case snore
    case grind
    case other
}

final class SleepSoundMonitor {
    static let shared = SleepSoundMonitor()
    static let consentKey = "sleepSoundRecordingConsent"

    private let queue = DispatchQueue(label: "mam.sleep-sound")
    private var engine: AVAudioEngine?
    private var fileHandle: FileHandle?
    private var fileURL: URL?
    private var eventCount = 0
    private let maxEvents = 2_000

    private var inEvent = false
    private var eventStart: Date?
    private var loudFrames = 0
    private var quietFrames = 0
    private var lowEnergy = 0.0
    private var highEnergy = 0.0
    private var peakRMS = 0.0
    private var noiseFloor = 0.01
    private var lowpass = 0.0

    private init() {}

    var hasConsent: Bool {
        UserDefaults.standard.bool(forKey: Self.consentKey)
    }

    func setConsent(_ agreed: Bool, sessionActive: Bool) {
        guard agreed else {
            UserDefaults.standard.set(false, forKey: Self.consentKey)
            stop()
            return
        }
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                UserDefaults.standard.set(granted, forKey: Self.consentKey)
                if granted, sessionActive {
                    self?.start()
                } else if !granted {
                    self?.stop()
                }
            }
        }
    }

    func sessionDidStart() {
        guard hasConsent else { return }
        start()
    }

    func sessionDidStop() {
        stop()
    }

    /// Documents CSV for the current local day, if it has at least one label.
    static func shareFileURL() -> URL? {
        let url = fileURL(for: Date())
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return size > 80 ? url : nil
    }

    // MARK: - Capture

    private func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    private func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func startOnQueue() {
        guard engine == nil else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
            try session.setActive(true)
            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { return }
            openFileIfNeeded()
            input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
                self?.consume(buffer)
            }
            engine.prepare()
            try engine.start()
            self.engine = engine
            Logger.shared.info("[SleepSound] Listening. Labels only. No recording is kept.")
        } catch {
            Logger.shared.warning("[SleepSound] Could not start: \(error.localizedDescription)")
            stopOnQueue()
        }
    }

    private func stopOnQueue() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        closeOpenEvent(at: Date())
        try? fileHandle?.close()
        fileHandle = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func consume(_ buffer: AVAudioPCMBuffer) {
        guard let samples = buffer.floatChannelData?.pointee else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        let rate = buffer.format.sampleRate
        let cutoff = 1 - exp(-2 * Double.pi * 250 / rate)
        var sum = 0.0
        var low = 0.0
        var high = 0.0
        var state = lowpass
        for index in 0..<count {
            let sample = Double(samples[index])
            state += cutoff * (sample - state)
            let rest = sample - state
            sum += sample * sample
            low += state * state
            high += rest * rest
        }
        lowpass = state
        let rms = sqrt(sum / Double(count))
        queue.async { [weak self] in
            self?.classifyFrame(rms: rms, low: low, high: high)
        }
    }

    private func classifyFrame(rms: Double, low: Double, high: Double) {
        guard eventCount < maxEvents else { return }
        if !inEvent {
            noiseFloor = 0.98 * noiseFloor + 0.02 * rms
        }
        let startAt = max(noiseFloor * 4, 0.008)
        let now = Date()
        if rms >= startAt {
            loudFrames += 1
            quietFrames = 0
            if !inEvent, loudFrames >= 3 {
                inEvent = true
                eventStart = now
                lowEnergy = 0
                highEnergy = 0
                peakRMS = 0
            }
            if inEvent {
                lowEnergy += low
                highEnergy += high
                peakRMS = max(peakRMS, rms)
            }
        } else {
            loudFrames = 0
            if inEvent {
                quietFrames += 1
                if quietFrames >= 5 {
                    closeOpenEvent(at: now)
                }
            }
        }
    }

    private func closeOpenEvent(at end: Date) {
        guard inEvent, let start = eventStart else {
            inEvent = false
            return
        }
        inEvent = false
        loudFrames = 0
        quietFrames = 0
        let duration = end.timeIntervalSince(start)
        guard duration >= 0.3 else { return }
        let total = lowEnergy + highEnergy
        let lowShare = total > 0 ? lowEnergy / total : 0
        let label: SleepSoundLabel
        if duration >= 0.6, lowShare >= 0.62 {
            label = .snore
        } else if duration <= 2.0, lowShare <= 0.45 {
            label = .grind
        } else {
            label = .other
        }
        let db = 20 * log10(max(peakRMS, 1e-8))
        append(start: start, duration: duration, label: label, peakDB: db)
    }

    // MARK: - File

    private static func fileURL(for date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        let name = "mam_sounds_\(formatter.string(from: date)).csv"
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent(name)
    }

    private func openFileIfNeeded() {
        let url = Self.fileURL(for: Date())
        if fileURL != url {
            try? fileHandle?.close()
            fileHandle = nil
            fileURL = url
        }
        if fileHandle != nil { return }
        if !FileManager.default.fileExists(atPath: url.path) {
            let header = "iso8601_start,duration_s,label,peak_dbfs\n"
            try? header.data(using: .utf8)?.write(to: url)
        }
        fileHandle = try? FileHandle(forWritingTo: url)
        fileHandle?.seekToEndOfFile()
    }

    private func append(start: Date, duration: TimeInterval, label: SleepSoundLabel, peakDB: Double) {
        openFileIfNeeded()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let row = "\(formatter.string(from: start)),\(String(format: "%.2f", duration)),\(label.rawValue),\(String(format: "%.1f", peakDB))\n"
        if let data = row.data(using: .utf8) {
            fileHandle?.write(data)
            eventCount += 1
        }
    }
}
