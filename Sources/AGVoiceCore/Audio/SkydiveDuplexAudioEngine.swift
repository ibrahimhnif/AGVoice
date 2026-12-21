import AVFoundation
import Foundation

/// Resilient duplex audio pipeline for Skydive mode with 3-tier automatic fallback:
/// 1. Single AVAudioEngine with macOS Hardware Voice Processing IO (AEC + AGC) — ideal for shared mic/speaker hardware.
/// 2. Single AVAudioEngine without Voice Processing — handles devices rejecting VoiceProcessingIO (-10875).
/// 3. Split input + output AVAudioEngines — 100% immune to separate USB mic + HDMI/external speaker clock mismatches on Mac mini.
/// Always tracks playback active state + post-playback tail for Speaker Echo Guard gating.
public final class SkydiveDuplexAudioEngine {
    public var onPCMChunk: ((Data) -> Void)?
    public var onAudioLevel: ((Float) -> Void)?

    private var inputEngine: AVAudioEngine?
    private var outputEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var targetInputFormat: AVAudioFormat?
    private let playbackFormat: AVAudioFormat

    private let lock = NSLock()
    private var pendingPCM = Data()
    private let chunkByteThreshold = 3200 // 100ms @ 16kHz Int16 mono
    private var lastLevelEmitTime: TimeInterval = 0
    private var scheduledBuffers: Int = 0
    private var _lastPlaybackEndedAt: Date = .distantPast
    private var _voiceProcessingActive: Bool = false

    public var isRunning: Bool {
        inputEngine?.isRunning == true
    }

    public var voiceProcessingActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _voiceProcessingActive
    }

    public var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scheduledBuffers > 0
    }

    /// True while assistant audio is playing OR within the post-playback room-reverb tail window.
    public func isWithinEchoGuardWindow(tailSeconds: TimeInterval = 0.35) -> Bool {
        lock.lock()
        let active = scheduledBuffers > 0
        let endedAt = _lastPlaybackEndedAt
        lock.unlock()
        if active { return true }
        return Date().timeIntervalSince(endedAt) < tailSeconds
    }

    public init() {
        self.playbackFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        )!
    }

    deinit {
        stop()
    }

    public func start(enableVoiceProcessingAEC: Bool = true) throws {
        stop()

        // Tier 1: Unified engine with Apple Hardware Voice Processing AEC
        if enableVoiceProcessingAEC {
            if (try? startUnifiedEngine(useVoiceProcessing: true)) != nil {
                return
            }
            stop()
        }

        // Tier 2: Unified engine without Voice Processing (avoids CoreAudio -10875 on separate mic/speaker)
        if (try? startUnifiedEngine(useVoiceProcessing: false)) != nil {
            return
        }
        stop()

        // Tier 3: Split input + output engines (bulletproof for mismatched USB mic + monitor/HDMI speakers on Mac mini)
        try startSplitEngines()
    }

    private func startUnifiedEngine(useVoiceProcessing: Bool) throws {
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let player = AVAudioPlayerNode()

        if useVoiceProcessing {
            try inputNode.setVoiceProcessingEnabled(true)
            inputNode.isVoiceProcessingBypassed = false
            inputNode.isVoiceProcessingAGCEnabled = true
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)

        let inputFormat = inputNode.outputFormat(forBus: 0)
        try configureInputPipeline(on: inputNode, inputFormat: inputFormat, voiceProcessing: useVoiceProcessing)

        engine.prepare()
        do {
            try engine.start()
            player.play()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AudioRecorderError.failedToStart(error.localizedDescription)
        }

        self.inputEngine = engine
        self.outputEngine = engine
        self.playerNode = player
    }

    private func startSplitEngines() throws {
        let inEngine = AVAudioEngine()
        let inputNode = inEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        try configureInputPipeline(on: inputNode, inputFormat: inputFormat, voiceProcessing: false)

        inEngine.prepare()
        do {
            try inEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw AudioRecorderError.failedToStart(error.localizedDescription)
        }

        let outEngine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        outEngine.attach(player)
        outEngine.connect(player, to: outEngine.mainMixerNode, format: playbackFormat)
        outEngine.prepare()
        do {
            try outEngine.start()
            player.play()
        } catch {
            inEngine.inputNode.removeTap(onBus: 0)
            inEngine.stop()
            throw AudioRecorderError.failedToStart(error.localizedDescription)
        }

        self.inputEngine = inEngine
        self.outputEngine = outEngine
        self.playerNode = player
    }

    private func configureInputPipeline(
        on inputNode: AVAudioInputNode,
        inputFormat: AVAudioFormat,
        voiceProcessing: Bool
    ) throws {
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioRecorderError.failedToStart("No valid microphone input format available.")
        }

        guard let desired16k = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: true
        ) else {
            throw AudioRecorderError.failedToStart("Failed to construct 16kHz PCM format.")
        }

        guard let audioConverter = AVAudioConverter(from: inputFormat, to: desired16k) else {
            throw AudioRecorderError.failedToStart("Failed to create 16kHz audio resampler.")
        }

        lock.lock()
        self.pendingPCM.removeAll(keepingCapacity: true)
        self.scheduledBuffers = 0
        self._lastPlaybackEndedAt = .distantPast
        self._voiceProcessingActive = voiceProcessing
        self.lastLevelEmitTime = 0
        lock.unlock()

        self.converter = audioConverter
        self.targetInputFormat = desired16k

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            self?.processInputBuffer(buffer)
        }
    }

    public func enqueuePCM24k(_ pcm16Data: Data) {
        let frameCount = pcm16Data.count / 2
        guard frameCount > 0, let player = playerNode, outputEngine?.isRunning == true else { return }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let floatChannel = buffer.floatChannelData?[0] else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        pcm16Data.withUnsafeBytes { raw in
            guard let int16Ptr = raw.bindMemory(to: Int16.self).baseAddress else { return }
            let scale: Float = 1.0 / 32768.0
            for i in 0..<frameCount {
                floatChannel[i] = Float(Int16(littleEndian: int16Ptr[i])) * scale
            }
        }

        lock.lock()
        scheduledBuffers += 1
        lock.unlock()

        if !player.isPlaying {
            player.play()
        }

        player.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.scheduledBuffers = max(0, self.scheduledBuffers - 1)
            if self.scheduledBuffers == 0 {
                self._lastPlaybackEndedAt = Date()
            }
            self.lock.unlock()
        }
    }

    public func flushPlaybackForBargeIn() {
        lock.lock()
        scheduledBuffers = 0
        _lastPlaybackEndedAt = Date()
        lock.unlock()

        guard let player = playerNode else { return }
        player.stop()
        if outputEngine?.isRunning == true {
            player.play()
        }
    }

    public func stop() {
        if let inEngine = inputEngine {
            inEngine.inputNode.removeTap(onBus: 0)
            inEngine.stop()
        }
        playerNode?.stop()
        if let outEngine = outputEngine, outEngine !== inputEngine {
            outEngine.stop()
        }

        inputEngine = nil
        outputEngine = nil
        playerNode = nil
        converter = nil
        targetInputFormat = nil

        lock.lock()
        pendingPCM.removeAll(keepingCapacity: false)
        scheduledBuffers = 0
        _voiceProcessingActive = false
        lock.unlock()
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let converter, let targetInputFormat else { return }

        let now = Date().timeIntervalSinceReferenceDate
        if now - lastLevelEmitTime >= 0.04 {
            lastLevelEmitTime = now
            let db = computeDecibels(buffer)
            let normalized = max(0, min(1, (db + 55.0) / 45.0))
            onAudioLevel?(normalized)
        }

        let ratio = targetInputFormat.sampleRate / buffer.format.sampleRate
        let outFrameCapacity = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16)
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetInputFormat, frameCapacity: outFrameCapacity) else {
            return
        }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }

        guard error == nil, status != .error, outBuffer.frameLength > 0,
              let int16Data = outBuffer.int16ChannelData else {
            return
        }

        let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
        let chunk = Data(bytes: int16Data[0], count: byteCount)

        var readyToEmit: Data?
        lock.lock()
        pendingPCM.append(chunk)
        if pendingPCM.count >= chunkByteThreshold {
            readyToEmit = pendingPCM
            pendingPCM = Data()
            pendingPCM.reserveCapacity(chunkByteThreshold * 2)
        }
        lock.unlock()

        if let readyToEmit {
            onPCMChunk?(readyToEmit)
        }
    }

    private func computeDecibels(_ buffer: AVAudioPCMBuffer) -> Float {
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return -160 }
        var sumSq: Double = 0
        if let floatData = buffer.floatChannelData?[0] {
            for i in 0..<frameLength {
                let s = Double(floatData[i])
                sumSq += s * s
            }
        } else if let int16Data = buffer.int16ChannelData?[0] {
            for i in 0..<frameLength {
                let s = Double(int16Data[i]) / 32768.0
                sumSq += s * s
            }
        } else {
            return -160
        }
        let rms = sqrt(sumSq / Double(frameLength))
        return rms > 1e-6 ? Float(20.0 * log10(rms)) : -160
    }
}
