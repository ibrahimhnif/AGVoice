import AVFoundation
import Foundation

public struct LiveRecordingStats: Sendable {
    public let durationSeconds: TimeInterval
    public let peakDecibels: Float
}

/// Captures microphone audio via AVAudioEngine and streams 16 kHz, 16-bit signed PCM mono chunks in real time.
public final class LiveAudioStreamer {
    public var onPCMChunk: ((Data) -> Void)?
    public var onAudioLevel: ((Float, TimeInterval) -> Void)?

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var startedAt: Date?
    private var maxPeakDecibels: Float = -160.0
    private var lastLevelEmitTime: TimeInterval = 0

    private let bufferLock = NSLock()
    private var pendingPCM = Data()
    /// 100 ms of 16 kHz mono Int16 PCM = 1600 samples * 2 bytes = 3200 bytes.
    private let chunkByteThreshold = 3200

    public init() {}

    deinit {
        stop()
    }

    public var isRunning: Bool {
        engine?.isRunning == true
    }

    public func start() throws {
        guard engine == nil else {
            throw AudioRecorderError.alreadyRecording
        }

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioRecorderError.failedToStart("No valid microphone input format available.")
        }

        guard let desiredFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            throw AudioRecorderError.failedToStart("Failed to construct 16kHz PCM audio format.")
        }

        guard let audioConverter = AVAudioConverter(from: inputFormat, to: desiredFormat) else {
            throw AudioRecorderError.failedToStart("Failed to create audio resampler to 16kHz PCM.")
        }

        self.converter = audioConverter
        self.targetFormat = desiredFormat
        self.startedAt = Date()
        self.maxPeakDecibels = -160.0
        self.lastLevelEmitTime = 0
        bufferLock.lock()
        self.pendingPCM.removeAll(keepingCapacity: true)
        bufferLock.unlock()

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            self.converter = nil
            self.targetFormat = nil
            throw AudioRecorderError.failedToStart(error.localizedDescription)
        }

        self.engine = audioEngine
    }

    @discardableResult
    public func stop() -> LiveRecordingStats {
        let duration = startedAt.map { Date().timeIntervalSince($0) } ?? 0
        let peak = maxPeakDecibels

        if let audioEngine = engine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        engine = nil
        converter = nil
        targetFormat = nil
        startedAt = nil

        // Flush any remaining PCM bytes
        bufferLock.lock()
        let remaining = pendingPCM
        pendingPCM.removeAll(keepingCapacity: false)
        bufferLock.unlock()
        if !remaining.isEmpty {
            onPCMChunk?(remaining)
        }

        return LiveRecordingStats(durationSeconds: duration, peakDecibels: peak)
    }

    public func cancel() {
        if let audioEngine = engine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        engine = nil
        converter = nil
        targetFormat = nil
        startedAt = nil
        bufferLock.lock()
        pendingPCM.removeAll(keepingCapacity: false)
        bufferLock.unlock()
    }

    private func processInputBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        guard let converter, let targetFormat else { return }

        // 1. Compute live dB level from Float32 input samples
        if let channelData = inputBuffer.floatChannelData?[0] {
            let frameCount = Int(inputBuffer.frameLength)
            if frameCount > 0 {
                var sumSquares: Float = 0
                var peakSample: Float = 0
                for i in 0..<frameCount {
                    let s = channelData[i]
                    sumSquares += s * s
                    let a = abs(s)
                    if a > peakSample { peakSample = a }
                }
                let rms = sqrt(sumSquares / Float(frameCount))
                let avgDb = rms > 1e-7 ? 20.0 * log10(rms) : -160.0
                let peakDb = peakSample > 1e-7 ? 20.0 * log10(peakSample) : -160.0
                if peakDb > maxPeakDecibels {
                    maxPeakDecibels = peakDb
                }

                let now = Date().timeIntervalSinceReferenceDate
                if now - lastLevelEmitTime >= 0.033 {
                    lastLevelEmitTime = now
                    let normalized = AudioRecorder.normalizeDecibels(avgDb)
                    let elapsed = startedAt.map { Date().timeIntervalSince($0) } ?? 0
                    let levelCallback = onAudioLevel
                    DispatchQueue.main.async {
                        levelCallback?(normalized, elapsed)
                    }
                }
            }
        }

        // 2. Resample to 16 kHz Int16 mono PCM
        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio) + 64
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outputBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil, outputBuffer.frameLength > 0,
              let int16Ptr = outputBuffer.int16ChannelData?[0] else {
            return
        }

        let byteCount = Int(outputBuffer.frameLength) * MemoryLayout<Int16>.size
        let pcmData = Data(bytes: int16Ptr, count: byteCount)

        var chunkToEmit: Data?
        bufferLock.lock()
        pendingPCM.append(pcmData)
        if pendingPCM.count >= chunkByteThreshold {
            chunkToEmit = pendingPCM
            pendingPCM = Data()
        }
        bufferLock.unlock()

        if let chunkToEmit {
            onPCMChunk?(chunkToEmit)
        }
    }
}
