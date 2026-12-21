import AVFoundation
import Foundation

/// Low-latency 24 kHz mono Int16 PCM audio player for Gemini Live native audio output,
/// supporting instant barge-in flushing when the user interrupts the assistant.
public final class LiveAudioPlayer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let pcmFormat: AVAudioFormat
    private let lock = NSLock()
    private var isStarted = false
    private var scheduledBufferCount = 0

    public var isPlaying: Bool {
        lock.lock()
        defer { lock.unlock() }
        return scheduledBufferCount > 0
    }

    public init() {
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        )!
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: pcmFormat)
    }

    deinit {
        stop()
    }

    public func startIfNeeded() throws {
        lock.lock()
        defer { lock.unlock() }
        if isStarted && engine.isRunning { return }
        engine.prepare()
        try engine.start()
        if !playerNode.isPlaying {
            playerNode.play()
        }
        isStarted = true
    }

    /// Enqueues a 24 kHz signed 16-bit little-endian mono PCM chunk for gapless playback.
    public func enqueuePCM24k(_ pcm16Data: Data) {
        let frameCount = pcm16Data.count / 2
        guard frameCount > 0 else { return }

        do {
            try startIfNeeded()
        } catch {
            return
        }

        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frameCount)),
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
        scheduledBufferCount += 1
        let needPlay = !playerNode.isPlaying
        lock.unlock()

        if needPlay {
            playerNode.play()
        }

        playerNode.scheduleBuffer(buffer) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.scheduledBufferCount = max(0, self.scheduledBufferCount - 1)
            self.lock.unlock()
        }
    }

    /// Immediately stops & flushes queued audio on user barge-in.
    public func flushForBargeIn() {
        lock.lock()
        scheduledBufferCount = 0
        let running = isStarted && engine.isRunning
        lock.unlock()

        playerNode.stop()
        if running {
            playerNode.play()
        }
    }

    public func stop() {
        lock.lock()
        scheduledBufferCount = 0
        isStarted = false
        lock.unlock()

        playerNode.stop()
        if engine.isRunning {
            engine.stop()
        }
    }
}
