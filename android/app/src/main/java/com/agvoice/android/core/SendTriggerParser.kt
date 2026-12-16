package com.agvoice.android.core

data class SendTriggerResult(
    val text: String,
    val shouldAutoSend: Boolean,
    val triggeredByVoice: Boolean
)

/**
 * Detects explicit trailing voice send commands (e.g. "kirim sekarang", "kirim aja", "send now")
 * and strips the command phrase cleanly while deciding whether to auto-send.
 */
object SendTriggerParser {
    private val triggerPhrases: List<String> = listOf(
        "kirim sekarang",
        "langsung kirim",
        "kirim aja",
        "kirim ya",
        "send now",
        "send it"
    )

    fun parse(
        transcript: String,
        autoSendEnabled: Boolean,
        voiceTriggerEnabled: Boolean
    ): SendTriggerResult {
        val trimmed = transcript.trim()
        if (trimmed.isEmpty()) {
            return SendTriggerResult(
                text = "",
                shouldAutoSend = false,
                triggeredByVoice = false
            )
        }

        if (voiceTriggerEnabled) {
            val normalizedNoTrailingPunct = trimmed
                .lowercase()
                .trimEnd { !it.isLetterOrDigit() }

            for (phrase in triggerPhrases) {
                if (normalizedNoTrailingPunct == phrase) {
                    // User spoke ONLY the send cue -> trigger send on whatever is already in the box
                    return SendTriggerResult(
                        text = "",
                        shouldAutoSend = true,
                        triggeredByVoice = true
                    )
                }

                if (normalizedNoTrailingPunct.endsWith(" $phrase")) {
                    val stripped = stripTrailingPhrase(trimmed, phrase)
                    return SendTriggerResult(
                        text = stripped,
                        shouldAutoSend = true,
                        triggeredByVoice = true
                    )
                }
            }
        }

        return SendTriggerResult(
            text = trimmed,
            shouldAutoSend = autoSendEnabled,
            triggeredByVoice = false
        )
    }

    private fun stripTrailingPhrase(original: String, phrase: String): String {
        val withoutEndPunct = original.trimEnd { !it.isLetterOrDigit() }
        val lower = withoutEndPunct.lowercase()
        if (!lower.endsWith(phrase) || withoutEndPunct.length <= phrase.length) {
            return original.trim()
        }
        val cutIndex = withoutEndPunct.length - phrase.length
        return withoutEndPunct
            .substring(0, cutIndex)
            .trimEnd { it.isWhitespace() || it == ',' || it == ';' || it == ':' || it == '-' }
            .trim()
    }
}
