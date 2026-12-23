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

public struct VADDebugSnapshot: Codable, Sendable {
    public let running: Bool
    public let external: Bool
    public let calibrating: Bool
    public let speaking: Bool
    public let avgDb: Float
    public let noiseFloorDb: Float
    public let speechThreshDb: Float
    public let releaseThreshDb: Float
    public let speechElapsedS: Double
    public let silenceElapsedS: Double
    public let vadFrames: UInt64
    public let lastVadFrameMsAgo: Int

    enum CodingKeys: String, CodingKey {
        case running, external, calibrating, speaking
        case avgDb = "avg_db"
        case noiseFloorDb = "noise_floor_db"
        case speechThreshDb = "speech_thresh_db"
        case releaseThreshDb = "release_thresh_db"
        case speechElapsedS = "speech_elapsed_s"
        case silenceElapsedS = "silence_elapsed_s"
        case vadFrames = "vad_frames"
        case lastVadFrameMsAgo = "last_vad_frame_ms_ago"
    }

    public init(
        running: Bool,
        external: Bool,
        calibrating: Bool,
        speaking: Bool,
        avgDb: Float,
        noiseFloorDb: Float,
        speechThreshDb: Float,
        releaseThreshDb: Float,
        speechElapsedS: Double,
        silenceElapsedS: Double,
        vadFrames: UInt64,
        lastVadFrameMsAgo: Int
    ) {
        self.running = running
        self.external = external
        self.calibrating = calibrating
        self.speaking = speaking
        self.avgDb = avgDb
        self.noiseFloorDb = noiseFloorDb
        self.speechThreshDb = speechThreshDb
        self.releaseThreshDb = releaseThreshDb
        self.speechElapsedS = speechElapsedS
        self.silenceElapsedS = silenceElapsedS
        self.vadFrames = vadFrames
        self.lastVadFrameMsAgo = lastVadFrameMsAgo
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
    private var isExternalInputActive = false

    private let stateLock = NSLock()
    private var isSpeaking = false
    private var speechOnsetCandidateAt: Date?
    private var speechStartedAt: Date?
    private var lastVoiceDetectedAt: Date?
    private var lastLevelEmitTime: TimeInterval = 0

    // Adaptive ambient noise-ceiling tracking (P90 of idle frames, ideal for external BLE mics like INMP441)
    private var ambientNoiseFloorDb: Float = -55.0
    private var idleAmbientWindow: [Float] = []
    private let idleAmbientWindowMax = 50 // ~1.0 s @ 20 ms BLE frames
    private var isCalibrating = false
    private var calibrationSamples: [Float] = []
    private let calibrationFrameCount = 14 // ~280 ms @ 20 ms BLE frames
    private var utterancePeakDb: Float = -160.0
    private var consecutiveReleaseVoiceFrames = 0
    private var speakingWindowStartedAt: Date?
    private var speakingWindowMinDb: Float = 0.0
    private var speakingWindowMaxDb: Float = -160.0
    private var lastAvgDb: Float = -160.0
    private var vadFrameCount: UInt64 = 0
    private var lastFrameAt: Date?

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
        engine?.isRunning == true || isExternalInputActive
    }

    public func debugSnapshot() -> VADDebugSnapshot {
        stateLock.lock()
        let now = Date()
        let running = (engine?.isRunning == true || isExternalInputActive)
        let ext = isExternalInputActive
        let cal = isCalibrating
        let spk = isSpeaking
        let avg = lastAvgDb
        let floor = ambientNoiseFloorDb
        let spkThresh = computeSpeechThresholdDb(floorDb: floor)
        let relThresh = computeReleaseThresholdDb(floorDb: floor, peakDb: spk ? utterancePeakDb : -160.0)
        let spkElapsed = spk ? now.timeIntervalSince(speechStartedAt ?? now) : 0.0
        let silElapsed = spk ? now.timeIntervalSince(lastVoiceDetectedAt ?? now) : 0.0
        let frames = vadFrameCount
        let ageMs = lastFrameAt.map { Int(max(0, now.timeIntervalSince($0) * 1000.0)) } ?? -1
        stateLock.unlock()
        return VADDebugSnapshot(
            running: running,
            external: ext,
            calibrating: cal,
            speaking: spk,
            avgDb: avg,
            noiseFloorDb: floor,
            speechThreshDb: spkThresh,
            releaseThreshDb: relThresh,
            speechElapsedS: spkElapsed,
            silenceElapsedS: silElapsed,
            vadFrames: frames,
            lastVadFrameMsAgo: ageMs
        )
    }

    /// Starts VAD monitoring for externally supplied 16 kHz mono Int16 LE PCM frames (e.g. BLE Remote mic).
    public func startExternalInput() {
        stop()
        resetInternalBuffers(calibrateNoiseFloor: true)
        isExternalInputActive = true
    }

    /// Feeds a 16 kHz mono Int16 LE PCM frame from an external source (such as BLERemoteManager) into the VAD pipeline.
    public func ingestExternalPCM16kHz(_ pcmData: Data, avgDb: Float, now: Date = Date()) {
        guard isExternalInputActive, !pcmData.isEmpty else { return }
        processPCM16kHz(pcmData, avgDb: avgDb, now: now)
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
        isExternalInputActive = false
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

    private func computeSpeechThresholdDb(floorDb: Float) -> Float {
        // When idle ambient ceiling is noisy (e.g. -36 dB), require +6 dB above ceiling (~ -30 dB)
        return min(-16.0, max(speechThresholdDecibels, floorDb + 6.0))
    }

    private func computeReleaseThresholdDb(floorDb: Float, peakDb: Float) -> Float {
        let ambientRel = floorDb + 3.5
        // Also use speech-relative drop (24 dB below utterance peak, capped at -30 dB) so loud close-mic speech stops cleanly
        let speechRel = (peakDb > -30.0) ? min(-30.0, peakDb - 24.0) : -160.0
        return min(-20.0, max(silenceReleaseDecibels, max(ambientRel, speechRel)))
    }

    private func resetInternalBuffers(calibrateNoiseFloor: Bool = false) {
        stateLock.lock()
        isSpeaking = false
        speechOnsetCandidateAt = nil
        speechStartedAt = nil
        lastVoiceDetectedAt = nil
        lastLevelEmitTime = 0
        ambientNoiseFloorDb = -55.0
        idleAmbientWindow.removeAll(keepingCapacity: true)
        isCalibrating = calibrateNoiseFloor
        calibrationSamples.removeAll(keepingCapacity: true)
        utterancePeakDb = -160.0
        consecutiveReleaseVoiceFrames = 0
        speakingWindowStartedAt = nil
        speakingWindowMinDb = 0.0
        speakingWindowMaxDb = -160.0
        lastAvgDb = -160.0
        vadFrameCount = 0
        lastFrameAt = nil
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
        processPCM16kHz(pcmData, avgDb: avgDb, now: Date())
    }

    private func processPCM16kHz(_ pcmData: Data, avgDb: Float, now: Date) {
        var didStartSpeech = false
        var liveChunksToEmit: [Data] = []
        var finishedSegment: VADRecordedSegment?
        var shouldEmitLevel = false
        var speakingSnapshot = false
        var elapsedSnapshot: TimeInterval = 0

        stateLock.lock()
        lastAvgDb = avgDb
        vadFrameCount &+= 1
        lastFrameAt = now

        // 0. Brief noise-floor calibration right after external mic starts so high-gain rooms never false-trigger
        if isCalibrating {
            preRollBuffer.append(pcmData)
            if preRollBuffer.count > preRollMaxBytes {
                preRollBuffer.removeFirst(preRollBuffer.count - preRollMaxBytes)
            }
            if avgDb > -120.0 {
                calibrationSamples.append(avgDb)
            }
            if calibrationSamples.count >= calibrationFrameCount {
                let sorted = calibrationSamples.sorted()
                // Use 85th percentile of idle calibration frames so oscillating fan/room noise peaks stay below threshold
                let idx = min(sorted.count - 1, max(0, (sorted.count * 85) / 100))
                ambientNoiseFloorDb = max(-65.0, min(-26.0, sorted[idx]))
                idleAmbientWindow = calibrationSamples
                isCalibrating = false
                calibrationSamples.removeAll(keepingCapacity: false)
            }
            let refTime = now.timeIntervalSinceReferenceDate
            if refTime - lastLevelEmitTime >= 0.033 {
                lastLevelEmitTime = refTime
                shouldEmitLevel = true
                speakingSnapshot = false
                elapsedSnapshot = 0
            }
            stateLock.unlock()
            if shouldEmitLevel {
                let normalized = AudioRecorder.normalizeDecibels(avgDb)
                let cb = onAudioLevel
                DispatchQueue.main.async { cb?(normalized, speakingSnapshot, elapsedSnapshot) }
            }
            return
        }

        // Dynamic thresholds: preserve Mac defaults when quiet, auto-raise above noisy external mic ceiling
        let effectiveSpeechDb = computeSpeechThresholdDb(floorDb: ambientNoiseFloorDb)

        if !isSpeaking {
            // Track P85/P90 ambient noise ceiling while idle (excluding candidate speech onset frames)
            if avgDb > -120.0 && avgDb < effectiveSpeechDb {
                idleAmbientWindow.append(avgDb)
                if idleAmbientWindow.count > idleAmbientWindowMax {
                    idleAmbientWindow.removeFirst(idleAmbientWindow.count - idleAmbientWindowMax)
                }
                if idleAmbientWindow.count >= 10 {
                    let sorted = idleAmbientWindow.sorted()
                    let p88 = sorted[min(sorted.count - 1, (sorted.count * 88) / 100)]
                    let targetFloor = max(-65.0, min(-26.0, p88))
                    ambientNoiseFloorDb = ambientNoiseFloorDb * 0.85 + targetFloor * 0.15
                }
            }

            // Keep rolling 400ms pre-roll buffer so initial syllables are never clipped
            preRollBuffer.append(pcmData)
            if preRollBuffer.count > preRollMaxBytes {
                preRollBuffer.removeFirst(preRollBuffer.count - preRollMaxBytes)
            }

            if avgDb >= effectiveSpeechDb {
                if let candidate = speechOnsetCandidateAt {
                    if now.timeIntervalSince(candidate) >= onsetDurationSeconds {
                        isSpeaking = true
                        speechStartedAt = candidate
                        lastVoiceDetectedAt = now
                        speechOnsetCandidateAt = nil
                        utterancePeakDb = avgDb
                        consecutiveReleaseVoiceFrames = 2
                        speakingWindowStartedAt = now
                        speakingWindowMinDb = avgDb
                        speakingWindowMaxDb = avgDb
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

            if avgDb > utterancePeakDb {
                utterancePeakDb = avgDb
            }

            // Anti-stuck safeguard: if background noise rises permanently (e.g. fan/gain change),
            // steady low-variance audio over 1.0s pulls the noise floor up so silence can trigger cleanly.
            if avgDb > -120.0 {
                if avgDb < speakingWindowMinDb { speakingWindowMinDb = avgDb }
                if avgDb > speakingWindowMaxDb { speakingWindowMaxDb = avgDb }
                if let winStart = speakingWindowStartedAt, now.timeIntervalSince(winStart) >= 1.0 {
                    let dynamicRange = speakingWindowMaxDb - speakingWindowMinDb
                    if dynamicRange < 6.0 && speakingWindowMaxDb > ambientNoiseFloorDb + 1.0 {
                        ambientNoiseFloorDb = max(ambientNoiseFloorDb, min(-26.0, speakingWindowMaxDb))
                    }
                    speakingWindowStartedAt = now
                    speakingWindowMinDb = avgDb
                    speakingWindowMaxDb = avgDb
                }
            }

            let updatedReleaseDb = computeReleaseThresholdDb(floorDb: ambientNoiseFloorDb, peakDb: utterancePeakDb)
            // Require 2 consecutive frames (~40 ms) above release threshold so isolated 20 ms ambient spikes cannot reset silence timer
            if avgDb >= updatedReleaseDb {
                consecutiveReleaseVoiceFrames += 1
                if consecutiveReleaseVoiceFrames >= 2 {
                    lastVoiceDetectedAt = now
                }
            } else {
                consecutiveReleaseVoiceFrames = 0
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
                utterancePeakDb = -160.0
                consecutiveReleaseVoiceFrames = 0
                speakingWindowStartedAt = nil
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
