package com.agvoice.android.dictation

enum class DictationSource {
    FLOATING_PILL,
    VOICE_KEYBOARD,
    IN_APP_SANDBOX
}

sealed class DictationState {
    data object Idle : DictationState()
    data class Recording(
        val source: DictationSource,
        val audioLevel: Float = 0f,
        val durationSeconds: Double = 0.0,
        val livePreview: String = ""
    ) : DictationState()

    data class Finalizing(
        val source: DictationSource,
        val livePreview: String = ""
    ) : DictationState()

    data class ResultBanner(
        val text: String,
        val copiedOnly: Boolean = false,
        val autoSent: Boolean = false
    ) : DictationState()

    data class ErrorBanner(
        val message: String
    ) : DictationState()

    val isRecording: Boolean get() = this is Recording
    val isFinalizing: Boolean get() = this is Finalizing
    val isBusy: Boolean get() = this is Recording || this is Finalizing
}
