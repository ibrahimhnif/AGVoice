import AVFoundation
import Foundation

public struct VADRecordedSegment: Sendable {
    public let wavData: Data
    public let durationSeconds: TimeInterval

    public init(wavData: Data, durationSeconds: TimeInterval) {
        self.wavData = wavData
        self.durationSeconds = durationSeconds
    }
}

/// Continuously monitors microphone input locally (zero network cost while silent),
/// detects speech onset with a 400ms pre-roll ring buffer, and emits WAV 16kHz mono segments after a configurable pause.
public final class VADAudioMonitor {
    public var speechThresholdDecibels: Float = -37.0
    public var silenceReleaseDecibels: Float = -42.0
    public var onsetDurationSeconds: TimeInterval = 0.18
    public var silencePauseSeconds: TimeInterval = 1.30
    public var maxSegmentSeconds: TimeInterval = 45.0

    public var onSpeechStarted: (() -> Void)?
    public var onSpeakingPCMChunk: ((Data) -> Void)?
    public var onSegmentComplete: ((VADRecordedSegment) -> Void)?
    public var onAudioLevel: ((Float, Bool, TimeInterval) -> Void)?

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?

    private let stateLock = NSLock()
    private var isSpeaking = false
    private var speechOnsetCandidateAt: Date?
    private var speechStartedAt: Date?
    private var lastVoiceDetectedAt: Date?
    private var lastLevelEmitTime: TimeInterval = 0

    /// 400ms of 16 kHz Int16 mono PCM = 6400 samples * 2 bytes = 12800 bytes
    private let preRollMaxBytes = 12_800
    private let liveChunkByteThreshold = 3200
    private var preRollBuffer = Data()
    private var activeSegmentPCM = Data()
    private var livePendingPCM = Data()

    public init() {}

    deinit {
        stop()
    }

    public var isRunning: Bool {
        engine?.isRunning == true
    }

    public func start() throws {
        guard engine == nil else { return }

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
            throw AudioRecorderError.failedToStart("Failed to construct 16kHz PCM format.")
        }

        guard let audioConverter = AVAudioConverter(from: inputFormat, to: desiredFormat) else {
            throw AudioRecorderError.failedToStart("Failed to create VAD audio converter.")
        }

        self.converter = audioConverter
        self.targetFormat = desiredFormat

        resetInternalBuffers()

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

    public func stop() {
        if let audioEngine = engine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        engine = nil
        converter = nil
        targetFormat = nil
        resetInternalBuffers()
    }

    public func discardActiveSpeech() {
        stateLock.lock()
        isSpeaking = false
        speechOnsetCandidateAt = nil
        speechStartedAt = nil
        lastVoiceDetectedAt = nil
        activeSegmentPCM.removeAll(keepingCapacity: true)
        livePendingPCM.removeAll(keepingCapacity: true)
        stateLock.unlock()
    }

    private func resetInternalBuffers() {
        stateLock.lock()
        isSpeaking = false
        speechOnsetCandidateAt = nil
        speechStartedAt = nil
        lastVoiceDetectedAt = nil
        lastLevelEmitTime = 0
        preRollBuffer.removeAll(keepingCapacity: true)
        activeSegmentPCM.removeAll(keepingCapacity: true)
        livePendingPCM.removeAll(keepingCapacity: true)
        stateLock.unlock()
    }

    private func processInputBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        guard let converter, let targetFormat else { return }

        // 1. Measure RMS dB from Float32 input
        var avgDb: Float = -160.0
        if let channelData = inputBuffer.floatChannelData?[0] {
            let frameCount = Int(inputBuffer.frameLength)
            if frameCount > 0 {
                var sumSquares: Float = 0
                for i in 0..<frameCount {
                    let s = channelData[i]
                    sumSquares += s * s
                }
                let rms = sqrt(sumSquares / Float(frameCount))
                avgDb = rms > 1e-7 ? 20.0 * log10(rms) : -160.0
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

        let now = Date()
        var didStartSpeech = false
        var liveChunksToEmit: [Data] = []
        var finishedSegment: VADRecordedSegment?
        var shouldEmitLevel = false
        var speakingSnapshot = false
        var elapsedSnapshot: TimeInterval = 0

        stateLock.lock()

        if !isSpeaking {
            // Keep rolling 400ms pre-roll buffer so initial syllables are never clipped
            preRollBuffer.append(pcmData)
            if preRollBuffer.count > preRollMaxBytes {
                preRollBuffer.removeFirst(preRollBuffer.count - preRollMaxBytes)
            }

            if avgDb >= speechThresholdDecibels {
                if let candidate = speechOnsetCandidateAt {
                    if now.timeIntervalSince(candidate) >= onsetDurationSeconds {
                        isSpeaking = true
                        speechStartedAt = candidate
                        lastVoiceDetectedAt = now
                        speechOnsetCandidateAt = nil
                        activeSegmentPCM = preRollBuffer
                        if !preRollBuffer.isEmpty {
                            liveChunksToEmit.append(preRollBuffer)
                        }
                        preRollBuffer.removeAll(keepingCapacity: true)
                        livePendingPCM.removeAll(keepingCapacity: true)
                        didStartSpeech = true
                    }
                } else {
                    speechOnsetCandidateAt = now
                }
            } else {
                speechOnsetCandidateAt = nil
            }
        } else {
            activeSegmentPCM.append(pcmData)
            livePendingPCM.append(pcmData)
            if livePendingPCM.count >= liveChunkByteThreshold {
                liveChunksToEmit.append(livePendingPCM)
                livePendingPCM = Data()
            }

            if avgDb >= silenceReleaseDecibels {
                lastVoiceDetectedAt = now
            }

            let silenceElapsed = now.timeIntervalSince(lastVoiceDetectedAt ?? now)
            let totalDuration = now.timeIntervalSince(speechStartedAt ?? now)

            if silenceElapsed >= silencePauseSeconds || totalDuration >= maxSegmentSeconds {
                if !livePendingPCM.isEmpty {
                    liveChunksToEmit.append(livePendingPCM)
                    livePendingPCM = Data()
                }

                // Trim excess trailing silence while keeping ~250ms natural tail
                let bytesPerSecond = 32_000
                let excessSilenceSec = max(0, silenceElapsed - 0.25)
                let trimBytes = min(Int(excessSilenceSec * Double(bytesPerSecond)) & ~1, max(0, activeSegmentPCM.count - 6400))
                if trimBytes > 0 && activeSegmentPCM.count > trimBytes {
                    activeSegmentPCM.removeLast(trimBytes)
                }

                let finalPCM = activeSegmentPCM
                let duration = Double(finalPCM.count) / Double(bytesPerSecond)

                isSpeaking = false
                speechStartedAt = nil
                lastVoiceDetectedAt = nil
                speechOnsetCandidateAt = nil
                activeSegmentPCM.removeAll(keepingCapacity: true)

                if duration >= 0.35 {
                    let wav = Self.makeWAVData(pcm16Mono: finalPCM, sampleRate: 16_000)
                    finishedSegment = VADRecordedSegment(wavData: wav, durationSeconds: duration)
                }
            }
        }

        let refTime = now.timeIntervalSinceReferenceDate
        if refTime - lastLevelEmitTime >= 0.033 {
            lastLevelEmitTime = refTime
            shouldEmitLevel = true
            speakingSnapshot = isSpeaking
            elapsedSnapshot = isSpeaking ? now.timeIntervalSince(speechStartedAt ?? now) : 0
        }

        stateLock.unlock()

        if didStartSpeech {
            // Invoke synchronously so live session sink is created BEFORE pre-roll PCM chunks are yielded!
            onSpeechStarted?()
        }
        if !liveChunksToEmit.isEmpty {
            let chunkCb = onSpeakingPCMChunk
            for chunk in liveChunksToEmit {
                chunkCb?(chunk)
            }
        }
        if let segment = finishedSegment {
            let cb = onSegmentComplete
            DispatchQueue.main.async { cb?(segment) }
        }
        if shouldEmitLevel {
            let normalized = AudioRecorder.normalizeDecibels(avgDb)
            let cb = onAudioLevel
            DispatchQueue.main.async { cb?(normalized, speakingSnapshot, elapsedSnapshot) }
        }
    }

    public static func makeWAVData(pcm16Mono: Data, sampleRate: UInt32 = 16_000) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(pcm16Mono.count)
        let chunkSize = 36 + dataSize

        var header = Data(capacity: 44 + pcm16Mono.count)
        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(chunkSize, to: &header)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &header)          // PCM subchunk size
        appendLittleEndian(UInt16(1), to: &header)           // AudioFormat = PCM
        appendLittleEndian(numChannels, to: &header)
        appendLittleEndian(sampleRate, to: &header)
        appendLittleEndian(byteRate, to: &header)
        appendLittleEndian(blockAlign, to: &header)
        appendLittleEndian(bitsPerSample, to: &header)
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataSize, to: &header)
        header.append(pcm16Mono)
        return header
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
