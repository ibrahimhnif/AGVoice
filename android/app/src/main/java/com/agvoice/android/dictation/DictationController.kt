package com.agvoice.android.dictation

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import androidx.core.content.ContextCompat
import com.agvoice.android.audio.LiveAudioStreamer
import com.agvoice.android.core.GeminiLiveClient
import com.agvoice.android.core.SendTriggerParser
import com.agvoice.android.data.AppSettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch

/**
 * Outcome returned by a dictation delivery handler (IME InputConnection, AccessibilityService, or In-App Sandbox).
 */
enum class DeliveryResult {
    INSERTED,
    SENT,
    COPIED_ONLY,
    FAILED
}

class DictationController(
    private val context: Context,
    private val settings: AppSettings,
    private val geminiClient: GeminiLiveClient
) {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val streamer = LiveAudioStreamer()

    private val _state = MutableStateFlow<DictationState>(DictationState.Idle)
    val state: StateFlow<DictationState> = _state.asStateFlow()

    private var activeSource: DictationSource? = null
    private var activeDeliveryHandler: ((text: String, shouldAutoSend: Boolean) -> DeliveryResult)? = null
    private var finishJob: Job? = null
    private var bannerDismissJob: Job? = null

    fun hasMicPermission(): Boolean =
        ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    fun startDictation(
        source: DictationSource,
        onDeliverText: (text: String, shouldAutoSend: Boolean) -> DeliveryResult
    ): Boolean {
        if (_state.value.isBusy) return false

        if (!hasMicPermission()) {
            showError("Izin Mikrofon belum aktif. Buka AGVoice → Setup.")
            return false
        }

        val apiKey = settings.apiKey.trim()
        if (apiKey.isEmpty()) {
            showError("Gemini API Key belum diisi. Buka AGVoice → Setup.")
            return false
        }

        bannerDismissJob?.cancel()
        finishJob?.cancel()

        val mode = settings.mode
        val modelId = settings.liveModelId
        val vocab = settings.customVocabulary

        return try {
            val pcmSink = geminiClient.beginStreamingSession(
                apiKey = apiKey,
                modelId = modelId,
                mode = mode,
                customVocabulary = vocab,
                onTranscriptUpdate = { preview ->
                    scope.launch {
                        val current = _state.value
                        if (current is DictationState.Recording && current.source == source) {
                            _state.value = current.copy(livePreview = preview)
                        } else if (current is DictationState.Finalizing && current.source == source) {
                            _state.value = current.copy(livePreview = preview)
                        }
                    }
                }
            )

            streamer.onPcmChunk = { chunk ->
                pcmSink(chunk)
            }
            streamer.onAudioLevel = { level, durationSec ->
                val current = _state.value
                if (current is DictationState.Recording && current.source == source) {
                    _state.value = current.copy(
                        audioLevel = level,
                        durationSeconds = durationSec
                    )
                }
            }

            streamer.start()
            activeSource = source
            activeDeliveryHandler = onDeliverText
            _state.value = DictationState.Recording(source = source)
            triggerHaptic(isStart = true)
            true
        } catch (t: Throwable) {
            streamer.stop()
            geminiClient.cancelSession()
            activeSource = null
            activeDeliveryHandler = null
            showError(t.message ?: "Gagal mulai merekam.")
            false
        }
    }

    fun stopAndFinish() {
        val current = _state.value
        if (current !is DictationState.Recording) return

        val source = activeSource ?: current.source
        val deliveryHandler = activeDeliveryHandler
        val mode = settings.mode
        val cleanupModelId = settings.cleanupModelId
        val vocab = settings.customVocabulary
        val apiKey = settings.apiKey

        triggerHaptic(isStart = false)
        val stats = streamer.stop()
        streamer.onPcmChunk = null
        streamer.onAudioLevel = null

        // Discard accidental micro-taps (< 250ms) cleanly without hitting API finalize
        if (stats.durationSeconds < 0.25 && current.livePreview.isBlank()) {
            geminiClient.cancelSession()
            activeSource = null
            activeDeliveryHandler = null
            _state.value = DictationState.Idle
            return
        }

        _state.value = DictationState.Finalizing(
            source = source,
            livePreview = current.livePreview
        )

        finishJob = scope.launch {
            try {
                val rawFinalText = geminiClient.finishSession(
                    mode = mode,
                    cleanupModelId = cleanupModelId,
                    customVocabulary = vocab,
                    apiKey = apiKey
                ).trim()

                activeSource = null
                activeDeliveryHandler = null

                if (rawFinalText.isEmpty()) {
                    _state.value = DictationState.Idle
                    return@launch
                }

                val parsed = SendTriggerParser.parse(
                    transcript = rawFinalText,
                    autoSendEnabled = settings.autoSendEnabled,
                    voiceTriggerEnabled = settings.voiceSendTriggerEnabled
                )

                val finalText = parsed.text
                if (finalText.isEmpty() && !parsed.shouldAutoSend) {
                    _state.value = DictationState.Idle
                    return@launch
                }

                if (finalText.isNotEmpty()) {
                    settings.addHistoryItem(
                        text = finalText,
                        mode = mode,
                        durationSeconds = stats.durationSeconds
                    )
                }

                val outcome = deliveryHandler?.invoke(finalText, parsed.shouldAutoSend) ?: DeliveryResult.FAILED
                val displayText = finalText.ifEmpty { "Sent" }
                when (outcome) {
                    DeliveryResult.SENT -> {
                        showResultBanner(displayText, copiedOnly = false, autoSent = true)
                    }
                    DeliveryResult.INSERTED -> {
                        showResultBanner(displayText, copiedOnly = false, autoSent = false)
                    }
                    DeliveryResult.COPIED_ONLY -> {
                        showResultBanner(displayText, copiedOnly = true, autoSent = false)
                    }
                    DeliveryResult.FAILED -> {
                        if (finalText.isNotEmpty() && settings.copyToClipboardFallback) {
                            copyToClipboard(finalText)
                            showResultBanner(finalText, copiedOnly = true, autoSent = false)
                        } else {
                            showError("Tidak ada kolom teks aktif.")
                        }
                    }
                }
            } catch (t: Throwable) {
                activeSource = null
                activeDeliveryHandler = null
                showError(t.message ?: "Transkripsi gagal.")
            }
        }
    }

    fun cancelDictation() {
        finishJob?.cancel()
        finishJob = null
        bannerDismissJob?.cancel()
        streamer.stop()
        streamer.onPcmChunk = null
        streamer.onAudioLevel = null
        geminiClient.cancelSession()
        activeSource = null
        activeDeliveryHandler = null
        _state.value = DictationState.Idle
    }

    fun copyToClipboard(text: String) {
        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
        cm.setPrimaryClip(ClipData.newPlainText("AGVoice", text))
    }

    private fun showResultBanner(text: String, copiedOnly: Boolean, autoSent: Boolean) {
        _state.value = DictationState.ResultBanner(
            text = text,
            copiedOnly = copiedOnly,
            autoSent = autoSent
        )
        bannerDismissJob?.cancel()
        bannerDismissJob = scope.launch {
            delay(if (copiedOnly) 2200L else 1400L)
            if (_state.value is DictationState.ResultBanner) {
                _state.value = DictationState.Idle
            }
        }
    }

    private fun showError(message: String) {
        _state.value = DictationState.ErrorBanner(message = message)
        bannerDismissJob?.cancel()
        bannerDismissJob = scope.launch {
            delay(3200L)
            if (_state.value is DictationState.ErrorBanner) {
                _state.value = DictationState.Idle
            }
        }
    }

    private fun triggerHaptic(isStart: Boolean) {
        if (!settings.hapticFeedbackEnabled) return
        try {
            val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val vm = context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
                vm?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            } ?: return

            if (!vibrator.hasVibrator()) return
            val durationMs = if (isStart) 24L else 16L
            val amplitude = if (isStart) 110 else 75
            vibrator.vibrate(VibrationEffect.createOneShot(durationMs, amplitude))
        } catch (_: Exception) {
        }
    }
}
