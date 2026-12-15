import AVFoundation
import Foundation

public struct RecordedAudio: Sendable {
    public let data: Data
    public let mimeType: String
    public let durationSeconds: TimeInterval
    public let peakDecibels: Float

    public init(data: Data, mimeType: String, durationSeconds: TimeInterval, peakDecibels: Float) {
        self.data = data
        self.mimeType = mimeType
        self.durationSeconds = durationSeconds
        self.peakDecibels = peakDecibels
    }
}

public enum AudioRecorderError: LocalizedError, Equatable {
    case alreadyRecording
    case notRecording
    case failedToStart(String)
    case tooShortOrSilent
    case failedToReadFile

    public var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "Recording is already in progress."
        case .notRecording:
            return "No active recording."
        case .failedToStart(let msg):
            return "Failed to start microphone recording: \(msg)"
        case .tooShortOrSilent:
            return "No speech detected."
        case .failedToReadFile:
            return "Failed to read recorded audio."
        }
    }
}

public final class AudioRecorder {
    public static let minimumDurationSeconds: TimeInterval = 0.35
    public static let minimumPeakDecibels: Float = -48.0

    public var onAudioLevel: ((Float, TimeInterval) -> Void)?

    private var recorder: AVAudioRecorder?
    private var currentFileURL: URL?
    private var startedAt: Date?
    private var maxPeakDecibels: Float = -160.0
    private var meterTimer: Timer?

    public init() {}

    deinit {
        cancelRecording()
    }

    public var isRecording: Bool {
        recorder?.isRecording == true
    }

    public func startRecording() throws {
        guard recorder == nil else {
            throw AudioRecorderError.alreadyRecording
        }

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agvoice-\(UUID().uuidString).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000.0,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        let audioRecorder: AVAudioRecorder
        do {
            audioRecorder = try AVAudioRecorder(url: fileURL, settings: settings)
        } catch {
            throw AudioRecorderError.failedToStart(error.localizedDescription)
        }

        audioRecorder.isMeteringEnabled = true
        guard audioRecorder.prepareToRecord(), audioRecorder.record() else {
            try? FileManager.default.removeItem(at: fileURL)
            throw AudioRecorderError.failedToStart("AVAudioRecorder failed to begin recording.")
        }

        self.recorder = audioRecorder
        self.currentFileURL = fileURL
        self.startedAt = Date()
        self.maxPeakDecibels = -160.0

        startMeteringTimer()
    }

    public func stopRecording() throws -> RecordedAudio {
        guard let audioRecorder = recorder, let fileURL = currentFileURL else {
            throw AudioRecorderError.notRecording
        }

        stopMeteringTimer()
        audioRecorder.updateMeters()
        let finalPeak = audioRecorder.peakPower(forChannel: 0)
        if finalPeak > maxPeakDecibels {
            maxPeakDecibels = finalPeak
        }

        let duration = max(audioRecorder.currentTime, Date().timeIntervalSince(startedAt ?? Date()))
        let recordedPeak = maxPeakDecibels

        audioRecorder.stop()
        self.recorder = nil
        self.currentFileURL = nil
        self.startedAt = nil

        defer {
            try? FileManager.default.removeItem(at: fileURL)
        }

        guard duration >= Self.minimumDurationSeconds, recordedPeak >= Self.minimumPeakDecibels else {
            throw AudioRecorderError.tooShortOrSilent
        }

        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else {
            throw AudioRecorderError.failedToReadFile
        }

        return RecordedAudio(
            data: data,
            mimeType: "audio/mp4",
            durationSeconds: duration,
            peakDecibels: recordedPeak
        )
    }

    public func cancelRecording() {
        stopMeteringTimer()
        if let audioRecorder = recorder {
            audioRecorder.stop()
        }
        if let fileURL = currentFileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
        recorder = nil
        currentFileURL = nil
        startedAt = nil
        maxPeakDecibels = -160.0
    }

    private func startMeteringTimer() {
        stopMeteringTimer()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, let rec = self.recorder, rec.isRecording else { return }
            rec.updateMeters()
            let avg = rec.averagePower(forChannel: 0)
            let peak = rec.peakPower(forChannel: 0)
            if peak > self.maxPeakDecibels {
                self.maxPeakDecibels = peak
            }
            let normalized = Self.normalizeDecibels(avg)
            let elapsed = Date().timeIntervalSince(self.startedAt ?? Date())
            self.onAudioLevel?(normalized, elapsed)
        }
        RunLoop.main.add(timer, forMode: .common)
        self.meterTimer = timer
    }

    private func stopMeteringTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }

    public static func normalizeDecibels(_ decibels: Float) -> Float {
        let minDb: Float = -55.0
        let maxDb: Float = -4.0
        let clamped = min(max(decibels, minDb), maxDb)
        return (clamped - minDb) / (maxDb - minDb)
    }
}
