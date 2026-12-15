package com.agvoice.android.audio

import android.annotation.SuppressLint
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.log10
import kotlin.math.max
import kotlin.math.sqrt

data class LiveRecordingStats(
    val durationSeconds: Double,
    val peakDecibels: Float
)

/**
 * Captures 16 kHz, 16-bit signed mono PCM audio via Android AudioRecord and emits 100ms chunks
 * (3200 bytes) in real time along with normalized microphone levels for the waveform HUD.
 */
class LiveAudioStreamer {
    var onPcmChunk: ((ByteArray) -> Unit)? = null
    var onAudioLevel: ((normalizedLevel: Float, durationSeconds: Double) -> Unit)? = null

    private val running = AtomicBoolean(false)
    private var audioRecord: AudioRecord? = null
    private var captureThread: Thread? = null

    @Volatile
    private var startedAtMs: Long = 0L

    @Volatile
    private var maxPeakDb: Float = -160f

    val isRunning: Boolean
        get() = running.get()

    @SuppressLint("MissingPermission")
    fun start() {
        if (!running.compareAndSet(false, true)) {
            return
        }

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE_HZ,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        )
        if (minBuf == AudioRecord.ERROR || minBuf == AudioRecord.ERROR_BAD_VALUE) {
            running.set(false)
            throw IllegalStateException("Microphone does not support 16 kHz mono PCM recording.")
        }

        val bufferSizeBytes = max(minBuf * 2, CHUNK_BYTES * 2)
        val recorder = createAudioRecord(bufferSizeBytes)
        if (recorder == null || recorder.state != AudioRecord.STATE_INITIALIZED) {
            recorder?.release()
            running.set(false)
            throw IllegalStateException("Failed to initialize Android microphone recorder.")
        }

        audioRecord = recorder
        startedAtMs = System.currentTimeMillis()
        maxPeakDb = -160f

        try {
            recorder.startRecording()
        } catch (t: Throwable) {
            recorder.release()
            audioRecord = null
            running.set(false)
            throw IllegalStateException("Failed to start microphone capture: ${t.message}", t)
        }

        val thread = Thread({
            android.os.Process.setThreadPriority(android.os.Process.THREAD_PRIORITY_AUDIO)
            captureLoop(recorder)
        }, "AGVoice-AudioCapture")
        captureThread = thread
        thread.start()
    }

    fun stop(): LiveRecordingStats {
        val wasRunning = running.getAndSet(false)
        val recorder = audioRecord
        audioRecord = null

        if (recorder != null) {
            try {
                if (recorder.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                    recorder.stop()
                }
            } catch (_: Exception) {
            }
            try {
                recorder.release()
            } catch (_: Exception) {
            }
        }

        val thread = captureThread
        captureThread = null
        if (thread != null && thread !== Thread.currentThread()) {
            try {
                thread.join(350L)
            } catch (_: InterruptedException) {
            }
        }

        val duration = if (wasRunning && startedAtMs > 0L) {
            (System.currentTimeMillis() - startedAtMs) / 1000.0
        } else {
            0.0
        }
        return LiveRecordingStats(durationSeconds = duration, peakDecibels = maxPeakDb)
    }

    @SuppressLint("MissingPermission")
    private fun createAudioRecord(bufferSizeBytes: Int): AudioRecord? {
        val sources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.MIC
        )
        for (source in sources) {
            val candidate = try {
                AudioRecord(
                    source,
                    SAMPLE_RATE_HZ,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufferSizeBytes
                )
            } catch (_: Exception) {
                null
            }
            if (candidate != null && candidate.state == AudioRecord.STATE_INITIALIZED) {
                return candidate
            }
            candidate?.release()
        }
        return null
    }

    private fun captureLoop(recorder: AudioRecord) {
        val readBuf = ByteArray(1600) // ~50ms read granularity for responsive waveform
        val pending = ByteArrayOutputStream(CHUNK_BYTES * 2)
        var lastLevelEmitMs = 0L

        while (running.get()) {
            val bytesRead = try {
                recorder.read(readBuf, 0, readBuf.size)
            } catch (_: Exception) {
                break
            }
            if (bytesRead <= 0) {
                if (bytesRead == AudioRecord.ERROR_INVALID_OPERATION || bytesRead == AudioRecord.ERROR_BAD_VALUE) {
                    break
                }
                continue
            }

            pending.write(readBuf, 0, bytesRead)

            // Emit audio meter level ~25-30fps
            val nowMs = System.currentTimeMillis()
            if (nowMs - lastLevelEmitMs >= 35L) {
                lastLevelEmitMs = nowMs
                val db = computeDecibels(readBuf, bytesRead)
                if (db > maxPeakDb) maxPeakDb = db
                val normalized = ((db + 55f) / 45f).coerceIn(0f, 1f)
                val duration = (nowMs - startedAtMs) / 1000.0
                onAudioLevel?.invoke(normalized, duration)
            }

            if (pending.size() >= CHUNK_BYTES) {
                val chunk = pending.toByteArray()
                pending.reset()
                onPcmChunk?.invoke(chunk)
            }
        }

        // Flush any remaining PCM bytes before ending stream
        if (pending.size() > 0) {
            val tail = pending.toByteArray()
            pending.reset()
            onPcmChunk?.invoke(tail)
        }
    }

    private fun computeDecibels(pcmBytes: ByteArray, length: Int): Float {
        val sampleCount = length / 2
        if (sampleCount <= 0) return -160f
        var sumSq = 0.0
        var i = 0
        while (i + 1 < length) {
            val lo = pcmBytes[i].toInt() and 0xFF
            val hi = pcmBytes[i + 1].toInt()
            val sample = ((hi shl 8) or lo).toShort().toDouble() / 32768.0
            sumSq += sample * sample
            i += 2
        }
        val rms = sqrt(sumSq / sampleCount)
        return if (rms > 1e-6) (20.0 * log10(rms)).toFloat() else -160f
    }

    companion object {
        const val SAMPLE_RATE_HZ = 16_000
        // 100ms of 16 kHz mono Int16 PCM = 1600 samples * 2 bytes = 3200 bytes
        const val CHUNK_BYTES = 3200
    }
}
